import .compaction_scan;
import .host;
import .parser;
namespace gs_compaction;

// PDF §23: committed source -> bounded private image -> ordered logical hash
// equivalence -> mandatory real FULL checker -> qualified sync/publication.
// Bulk loading is cited in private_image. SHA-256 framing follows RFC 6234:
// https://www.rfc-editor.org/rfc/rfc6234#section-6.2 . O(live bytes + page *
// height) work/I/O and O(one catalog record + fixed pages + catalog roots) RAM.
// No SQL expressions are reevaluated in the copy path. In particular, STORED
// generated values, retained old layouts/defaults/tombstones and exact RowIds
// survive unchanged. Existing sorted index leaves are bulk-loaded, not blindly
// trusted: Full MUST derive expected entries and check all indexes/constraints.
// Statistics are advisory and discarded; their exact physical leaf counts no
// longer describe a repacked image. Statistics generation advances once only.
struct Root { object: u64 = 0, kind: u16 = 0, page: u64 = gs_page::NULL_PAGE }
struct Scratch {
    catalog_page: u8[:], tree_page: u8[:], cell: u8[:], record: u8[:], roots: Root[:],
    writer: gs_private_image::Scratch
}
struct Built {
    status: i32 = 0, bytes: u64 = 0, objects: u64 = 0, rows: u64 = 0, entries: u64 = 0, discarded_statistics: u64 = 0,
    source_hash: u8[32] = [0;32], image_hash: u8[32] = [0;32],
    failure: gs_backup::Result = gs_backup::Result {}
}
fn poll<A>(adapter: A&) -> i32 { return adapter.poll(); }
fn requirements(s: Scratch) -> u64 {
    return 2097152 + gs_parser::array_storage(s.catalog_page.len,0 as u8) + gs_parser::array_storage(s.tree_page.len,0 as u8) +
        gs_parser::array_storage(s.cell.len,0 as u8) + gs_parser::array_storage(s.record.len,0 as u8) +
        gs_parser::array_storage(s.roots.len,Root {}) + gs_parser::array_storage(s.writer.page.len,0 as u8) +
        gs_parser::array_storage(s.writer.io.len,0 as u8) + gs_parser::array_storage(s.writer.previous.len,0 as u8) +
        gs_parser::array_storage(s.writer.separator.len,0 as u8) + gs_parser::array_storage(s.writer.entry.len,0 as u8);
}
fn valid_scratch(s: Scratch) -> bool {
    if s.catalog_page.len != 4096 || s.tree_page.len != 4096 || s.cell.len < 2048 || s.record.len == 0 ||
       s.record.len > gs_catalog::MAX_RECORD_BYTES || s.roots.len > gs_catalog::MAX_OBJECTS || s.writer.page.len != 4096 ||
       s.writer.io.len != 4096 || s.writer.previous.len < 2048 || s.writer.separator.len < 1032 || s.writer.entry.len < 1044 { return false; }
    let slices = [s.catalog_page,s.tree_page,s.cell,s.record,s.writer.page,s.writer.io,s.writer.previous,s.writer.separator,s.writer.entry];
    for i in slices.len { for j in i { if gs_bytes::overlaps(slices[i],slices[j]) { return false; } } }
    return true;
}
fn read_state<A>(adapter: A&, source: gs_backup::Source&, file: u64, bytes: u64, io: u8[:]) -> gs_format::StateResult {
    let read = gs_private_image::read(adapter,source,file,io,1,bytes / 4096);
    if read.status != 0 { return gs_format::StateResult { status: read.status }; }
    return gs_format::decode_state(io,bytes);
}
fn record<A>(adapter: A&, source: gs_backup::Source&, cursor: const gs_compaction_scan::Cursor&, s: Scratch) -> gs_catalog::Record {
    let bytes = gs_compaction_scan::cell(cursor,s.catalog_page);
    let decoded = gs_tree_page::decode_cell(bytes,cursor.header); if decoded.status != 0 { return gs_catalog::Record { status: decoded.status }; }
    let loaded = gs_compaction_scan::payload(adapter,source,cursor,bytes,s.record,s.writer.io);
    if loaded.status != 0 { return gs_catalog::Record { status: loaded.status }; }
    let r = gs_catalog::decode_metered(s.record[..loaded.bytes],source.work,adapter,poll);
    if r.status != 0 { return r; }
    if r.id != decoded.numeric_key || r.kind != decoded.layout_version { return gs_catalog::Record { status: gs_backup::CORRUPT }; }
    return r;
}
fn record_length(cursor: const gs_compaction_scan::Cursor&, page: const u8[:]) -> i64 {
    return gs_tree_page::decode_cell(gs_compaction_scan::cell(cursor,page),cursor.header).logical_length;
}
fn root_field(r: const gs_catalog::Record&) -> gs_catalog::Span { return gs_catalog::field(r,if r.kind == gs_catalog::TABLE { 100 } else { 111 }); }
fn copy_tree<A>(adapter: A&, source: gs_backup::Source&, image: gs_private_image::Image&, input: gs_format::State,
    object: u64, kind: u32, root: u64, s: Scratch, result: Built&) -> gs_btree::TreeResult {
    var cursor = gs_compaction_scan::Cursor { file: source.file, pages: input.page_count, sequence: input.sequence, owner: object, kind: kind };
    var status = gs_compaction_scan::start(adapter,source,cursor,s.tree_page,root); if status != 0 { return gs_btree::TreeResult { status: status }; }
    var bulk = gs_private_image::Bulk {}; status = gs_private_image::start(image,bulk,s.writer,object,kind);
    if status != 0 { return gs_btree::TreeResult { status: status }; }
    while !cursor.ended {
        let bytes = gs_compaction_scan::cell(cursor,s.tree_page);
        if bytes.len > s.cell.len { return gs_btree::TreeResult { status: 1011 }; }
        s.cell[..bytes.len].move_from(bytes);
        status = gs_compaction_scan::repack(adapter,source,cursor,s.cell[..bytes.len],image,s.writer.io);
        if status != 0 { return gs_btree::TreeResult { status: status }; }
        status = gs_private_image::append(adapter,source,image,bulk,s.writer,s.cell[..bytes.len]); if status != 0 { return gs_btree::TreeResult { status: status }; }
        if kind == gs_page::TREE_INDEX { result.entries += 1; } else { result.rows += 1; }
        status = gs_compaction_scan::advance(adapter,source,cursor,s.tree_page); if status != 0 { return gs_btree::TreeResult { status: status }; }
    }
    status = gs_private_image::finish(adapter,source,image,bulk,s.writer);
    return gs_btree::TreeResult { status: status, tree: gs_btree::Tree { root: bulk.root, owner: object, kind: kind } };
}
// Digest framing is versioned and unambiguous: fixed state; for each ObjectId,
// kind/id/record-length + catalog record (only physical root replaced by zero),
// then table rows in RowId order or full index cells in key/RowId order. Numeric
// row frames contain RowId/layout/logical length followed by reconstructed
// payload, never an overflow pointer or inline-split choice. Tree/end counts
// distinguish missing/extra/empty trees. All nonstatistics semantic fields,
// next-row counters, constraints, triggers and canonical bindings are hashed.
fn hash_tree<A>(adapter: A&, source: gs_backup::Source&, file: u64, state: gs_format::State, owner: u64, kind: u32,
    root: u64, s: Scratch, hash: gs_sha256::State&) -> i32 {
    var cursor = gs_compaction_scan::Cursor { file: file, pages: state.page_count, sequence: state.sequence, owner: owner, kind: kind };
    var status = gs_compaction_scan::start(adapter,source,cursor,s.tree_page,root); if status != 0 { return status; }
    var count: u64 = 0; var frame: u8[24] = [0;24];
    while !cursor.ended {
        let bytes = gs_compaction_scan::cell(cursor,s.tree_page); let cell = gs_tree_page::decode_cell(bytes,cursor.header);
        if cell.status != 0 { return cell.status; }
        status = gs_backup::hash_update(adapter,source,hash,"E"); if status != 0 { return status; }
        if kind == gs_page::TREE_INDEX {
            gs_page::write_u64(frame,0,bytes.len as u64);
            status = gs_backup::hash_update(adapter,source,hash,frame[..8]); if status != 0 { return status; }
            status = gs_backup::hash_update(adapter,source,hash,bytes); if status != 0 { return status; }
        } else {
            gs_page::write_u64(frame,0,cell.numeric_key); gs_page::write_u32(frame,8,cell.layout_version);
            gs_page::write_u64(frame,12,cell.logical_length as u64);
            status = gs_backup::hash_update(adapter,source,hash,frame[..20]); if status != 0 { return status; }
            status = gs_backup::hash_update(adapter,source,hash,bytes[cell.payload_offset..cell.payload_offset + cell.payload_length]); if status != 0 { return status; }
            var offset = cell.payload_length; var next = cell.first_overflow;
            while offset < cell.logical_length {
                let size = min(4032,cell.logical_length - offset);
                let checked = gs_compaction_scan::overflow(adapter,source,cursor,s.writer.io,next,cell.numeric_key,size); if checked.status != 0 { return checked.status; }
                status = gs_backup::hash_update(adapter,source,hash,s.writer.io[64..64 + size]); if status != 0 { return status; }
                offset += size; next = checked.header.auxiliary_zero;
            }
            if next != gs_page::NULL_PAGE { return gs_backup::CORRUPT; }
        }
        count += 1; status = gs_compaction_scan::advance(adapter,source,cursor,s.tree_page); if status != 0 { return status; }
    }
    status = gs_backup::hash_update(adapter,source,hash,"T"); if status != 0 { return status; }
    gs_page::write_u64(frame,0,count); return gs_backup::hash_update(adapter,source,hash,frame[..8]);
}
fn logical_hash<A>(adapter: A&, source: gs_backup::Source&, file: u64, bytes: u64, s: Scratch) -> gs_sha256::Digest {
    let decoded = read_state(adapter,source,file,bytes,s.writer.io); if decoded.status != 0 { return gs_sha256::Digest { status: decoded.status }; }
    let state = decoded.state; var hash = gs_sha256::State {}; var frame: u8[48] = [0;48];
    let magic = "GSCMP001"; frame[..8].move_from(magic);
    gs_page::write_u64(frame,8,state.sequence); gs_page::write_u64(frame,16,state.next_object_id);
    gs_page::write_u64(frame,24,state.catalog_generation); gs_page::write_u64(frame,32,state.application_version);
    var status = gs_backup::hash_update(adapter,source,hash,frame[..40]); if status != 0 { return gs_sha256::Digest { status: status }; }
    var cursor = gs_compaction_scan::Cursor { file: file, pages: state.page_count, sequence: state.sequence, owner: 1, kind: gs_page::TREE_CATALOG };
    status = gs_compaction_scan::start(adapter,source,cursor,s.catalog_page,state.catalog_root); if status != 0 { return gs_sha256::Digest { status: status }; }
    var count: u64 = 0; var visited: u64 = 0;
    while !cursor.ended {
        visited += 1; if visited > gs_catalog::MAX_OBJECTS { return gs_sha256::Digest { status: 1011 }; }
        let r = record(adapter,source,cursor,s); if r.status != 0 { return gs_sha256::Digest { status: r.status }; }
        if r.kind != gs_catalog::STATISTICS {
            status = gs_backup::hash_update(adapter,source,hash,"O"); if status != 0 { return gs_sha256::Digest { status: status }; }
            let length = record_length(cursor,s.catalog_page); var physical_root = gs_page::NULL_PAGE;
            if r.kind == gs_catalog::TABLE || r.kind == gs_catalog::INDEX {
                let field = root_field(r); physical_root = gs_page::read_u64(s.record,field.offset); gs_page::write_u64(s.record,field.offset,0);
            }
            gs_page::write_u64(frame,0,r.kind as u64); gs_page::write_u64(frame,8,r.id); gs_page::write_u64(frame,16,length as u64);
            status = gs_backup::hash_update(adapter,source,hash,frame[..24]); if status != 0 { return gs_sha256::Digest { status: status }; }
            status = gs_backup::hash_update(adapter,source,hash,s.record[..length]); if status != 0 { return gs_sha256::Digest { status: status }; }
            if physical_root != gs_page::NULL_PAGE {
                status = hash_tree(adapter,source,file,state,r.id,if r.kind == gs_catalog::TABLE { gs_page::TREE_TABLE } else { gs_page::TREE_INDEX },physical_root,s,hash);
                if status != 0 { return gs_sha256::Digest { status: status }; }
            }
            count += 1;
        }
        status = gs_compaction_scan::advance(adapter,source,cursor,s.catalog_page); if status != 0 { return gs_sha256::Digest { status: status }; }
    }
    status = gs_backup::hash_update(adapter,source,hash,"Z"); if status != 0 { return gs_sha256::Digest { status: status }; }
    gs_page::write_u64(frame,0,count); status = gs_backup::hash_update(adapter,source,hash,frame[..8]);
    if status != 0 { return gs_sha256::Digest { status: status }; } return gs_backup::hash_finish(adapter,source,hash);
}
fn construct<A>(adapter: A&, source: gs_backup::Source&, file: u64, uuid: u8[16], byte_limit: u64, s: Scratch) -> Built {
    var result = Built {}; var image = gs_private_image::Image { file: file, sequence: source.sequence, byte_limit: byte_limit };
    if !valid_scratch(s) || byte_limit < 12288 || byte_limit > 9223372036854775807 || gs_format::zero(uuid) ||
       gs_bytes::matches(uuid,0,source.uuid) || source.bytes < 12288 || source.bytes % 4096 != 0 || !source.locks_held ||
       source.write_active || source.cursor_active || source.cleanup_pending || source.retired { return Built { status: gs_backup::MISUSE }; }
    var error = gs_native::Error {}; var input_info = gs_native::FileInfo {}; var output_info = gs_native::FileInfo {};
    var checked = adapter.file_info(source.file,input_info,error);
    if checked == 0 { checked = adapter.file_info(file,output_info,error); }
    if checked != 0 { let failure = gs_backup::native_failure(checked,error,gs_backup::PREFLIGHT); return Built { status: failure.status, failure: failure }; }
    if gs_backup::same_file(input_info,output_info) { return Built { status: gs_backup::MISUSE }; }
    if input_info.size != source.bytes || input_info.link_count != 1 || output_info.link_count != 1 || output_info.size != 0 { return Built { status: gs_backup::CORRUPT }; }
    let identity_read = gs_private_image::read(adapter,source,source.file,s.writer.io,0,source.bytes / 4096);
    if identity_read.status != 0 { return Built { status: identity_read.status, failure: identity_read }; }
    let identity_check = gs_format::decode_identity(s.writer.io,source.contract);
    if identity_check.status != 0 { return Built { status: identity_check.status }; }
    if !gs_bytes::matches(identity_check.identity.uuid,0,source.uuid) { return Built { status: gs_backup::CORRUPT }; }
    let decoded = read_state(adapter,source,source.file,source.bytes,s.writer.io); if decoded.status != 0 { return Built { status: decoded.status }; }
    let original = decoded.state; if original.sequence != source.sequence { return Built { status: gs_backup::CORRUPT }; }
    // Reserve page 2 for the first catalog leaf so user table/index roots
    // always satisfy the catalog contract (root PageId >= 3) and empty
    // databases still have catalog_root == 2 and page_count == 3.
    let catalog_first = gs_private_image::allocate(image);
    if catalog_first.status != 0 { return Built { status: catalog_first.status, failure: image.failure }; }
    var cursor = gs_compaction_scan::Cursor { file: source.file, pages: original.page_count, sequence: original.sequence, owner: 1, kind: gs_page::TREE_CATALOG };
    var status = gs_compaction_scan::start(adapter,source,cursor,s.catalog_page,original.catalog_root); if status != 0 { return Built { status: status }; }
    var roots: i64 = 0; var visited: u64 = 0;
    while !cursor.ended {
        visited += 1; if visited > gs_catalog::MAX_OBJECTS { return Built { status: 1011 }; }
        let r = record(adapter,source,cursor,s); if r.status != 0 { return Built { status: r.status }; }
        if r.kind == gs_catalog::STATISTICS { result.discarded_statistics += 1; }
        else { result.objects += 1; }
        if r.kind == gs_catalog::TABLE || r.kind == gs_catalog::INDEX {
            if roots >= s.roots.len { return Built { status: 1011 }; }
            let field = root_field(r); let root = gs_page::read_u64(s.record,field.offset);
            let copied = copy_tree(adapter,source,image,original,r.id,if r.kind == gs_catalog::TABLE { gs_page::TREE_TABLE } else { gs_page::TREE_INDEX },root,s,result);
            if copied.status != 0 { return Built { status: copied.status, failure: image.failure }; }
            s.roots[roots] = Root { r.id,r.kind,copied.tree.root }; roots += 1;
        }
        status = gs_compaction_scan::advance(adapter,source,cursor,s.catalog_page); if status != 0 { return Built { status: status }; }
    }
    if result.discarded_statistics != 0 && original.statistics_generation == 18446744073709551615 { return Built { status: 1011 }; }
    cursor = gs_compaction_scan::Cursor { file: source.file, pages: original.page_count, sequence: original.sequence, owner: 1, kind: gs_page::TREE_CATALOG };
    status = gs_compaction_scan::start(adapter,source,cursor,s.catalog_page,original.catalog_root); if status != 0 { return Built { status: status }; }
    var catalog = gs_private_image::Bulk {}; status = gs_private_image::start_at(image,catalog,s.writer,1,gs_page::TREE_CATALOG,catalog_first.page);
    if status != 0 { return Built { status: status }; } var at: i64 = 0;
    while !cursor.ended {
        let r = record(adapter,source,cursor,s); if r.status != 0 { return Built { status: r.status }; }
        if r.kind != gs_catalog::STATISTICS {
            let length = record_length(cursor,s.catalog_page);
            if r.kind == gs_catalog::TABLE || r.kind == gs_catalog::INDEX {
                if at >= roots || s.roots[at].object != r.id || s.roots[at].kind != r.kind { return Built { status: gs_backup::CORRUPT }; }
                let field = root_field(r); gs_page::write_u64(s.record,field.offset,s.roots[at].page); at += 1;
            }
            let cell = gs_compaction_scan::record_cell(adapter,source,image,r.id,r.kind,s.record[..length],s.cell,s.writer.io);
            if cell.status != 0 { return Built { status: cell.status, failure: image.failure }; }
            status = gs_private_image::append(adapter,source,image,catalog,s.writer,s.cell[..cell.bytes]); if status != 0 { return Built { status: status, failure: image.failure }; }
        }
        status = gs_compaction_scan::advance(adapter,source,cursor,s.catalog_page); if status != 0 { return Built { status: status }; }
    }
    if at != roots { return Built { status: gs_backup::CORRUPT }; }
    status = gs_private_image::finish(adapter,source,image,catalog,s.writer); if status != 0 { return Built { status: status, failure: image.failure }; }
    var state = original; state.catalog_root = catalog.root; state.free_head = gs_page::NULL_PAGE; state.page_count = image.next_page;
    if result.discarded_statistics != 0 { state.statistics_generation += 1; }
    status = gs_format::encode_state(s.writer.io,state); if status != 0 { return Built { status: status }; }
    status = gs_private_image::write(adapter,source,image,1,s.writer.io); if status != 0 { return Built { status: status, failure: image.failure }; }
    let identity = gs_format::Identity { uuid: uuid }; status = gs_format::encode_identity(s.writer.io,identity,source.contract);
    if status != 0 { return Built { status: status }; }
    status = gs_private_image::write(adapter,source,image,0,s.writer.io); if status != 0 { return Built { status: status, failure: image.failure }; }
    result.bytes = image.next_page * 4096;
    let reread = read_state(adapter,source,file,result.bytes,s.writer.io); if reread.status != 0 { return Built { status: reread.status }; }
    let actual = reread.state;
    if actual.sequence != original.sequence || actual.next_object_id != original.next_object_id || actual.application_version != original.application_version ||
       actual.catalog_generation != original.catalog_generation || actual.statistics_generation != state.statistics_generation ||
       actual.catalog_root != catalog.root || actual.page_count != image.next_page || actual.free_head != gs_page::NULL_PAGE { return Built { status: gs_backup::CORRUPT }; }
    let before = logical_hash(adapter,source,source.file,source.bytes,s); if before.status != 0 { return Built { status: before.status }; }
    let after = logical_hash(adapter,source,file,result.bytes,s); if after.status != 0 { return Built { status: after.status }; }
    if !gs_bytes::matches(before.bytes,0,after.bytes) { return Built { status: gs_backup::CORRUPT }; }
    result.source_hash = before.bytes; result.image_hash = after.bytes; return result;
}
// Parent contracts: Source is the actual committed connection snapshot, lifetime
// file+namespace locks stay held, and active_job blocks writes/DDL/transaction
// control/close (and another backup/compaction). No active result cursor/write.
// Source/adapter share cancellation and operation budgets. Scratch's METADATA
// lease and physical backing survive build; no slice or scratch pointer escapes.
// Full(adapter,file,manifest,work,context) must use the real FULL logical checker
// plus canonical view/trigger verifier, quota external sorting and correct root
// lifetimes (integrity_backup::verify is the native attachment implementation).
// Finish/cancel/inspect reuse backup ownership and UNKNOWN inspection exactly;
// no rename retry and no qualification override. Native qualified0 stays0.
fn begin<A>(p: gs_backup::Pool&, a: gs_backup::Accounting&, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, source: gs_backup::Source&, destination: gs_backup::Destination) -> gs_backup::Result {
    return gs_backup::private_begin(p,a,broker,owner,adapter,source,destination);
}
fn build<A>(p: gs_backup::Pool&, broker: gs_memory::Broker&, adapter: A&, source: gs_backup::Source&,
    handle: gs_backup::Handle&, s: Scratch, lease: gs_host::Lease, byte_limit: u64, report: Built&) -> gs_backup::Result {
    let i = gs_backup::index(p,broker,source,handle); if i < 0 { return gs_backup::Result { status: gs_backup::MISUSE }; }
    if !p.jobs[i].private_builder || p.jobs[i].state != gs_backup::COPYING || !valid_scratch(s) || byte_limit < 12288 || byte_limit > 9223372036854775807 ||
       lease.category != gs_memory::METADATA || !gs_memory::same(lease.owner,p.jobs[i].owner) || !gs_host::lease_valid(broker,lease,requirements(s)) {
        return gs_backup::Result { status: gs_backup::MISUSE };
    }
    report = construct(adapter,source,p.jobs[i].temp_file,p.jobs[i].manifest.backup_uuid,byte_limit,s);
    if report.status != 0 {
        var failure = report.failure; if failure.status == 0 { failure = gs_backup::Result { status: report.status, phase: gs_backup::COPY }; }
        return gs_backup::failed(p,broker,adapter,source,handle,failure);
    }
    let unchanged = gs_backup::source_header(adapter,source,p.jobs[i]);
    if unchanged.status != 0 { return gs_backup::failed(p,broker,adapter,source,handle,unchanged); }
    let ready = gs_backup::private_complete(p,broker,adapter,source,handle,report.bytes);
    if ready.status != 0 { return gs_backup::failed(p,broker,adapter,source,handle,ready); } return ready;
}
fn finish<A,C,Full>(p: gs_backup::Pool&, broker: gs_memory::Broker&, adapter: A&, source: gs_backup::Source&,
    handle: gs_backup::Handle&, context: C&) -> gs_backup::Result {
    return gs_backup::finish(p,broker,adapter,source,handle,context,Full);
}
fn cancel<A>(p: gs_backup::Pool&, broker: gs_memory::Broker&, adapter: A&, source: gs_backup::Source&, handle: gs_backup::Handle&) -> gs_backup::Result {
    return gs_backup::cancel(p,broker,adapter,source,handle);
}
fn inspect<A,C,Full>(p: gs_backup::Pool&, broker: gs_memory::Broker&, adapter: A&, source: gs_backup::Source&,
    handle: gs_backup::Handle&, context: C&) -> gs_backup::Result {
    return gs_backup::resolve_unknown(p,broker,adapter,source,handle,context,Full);
}
