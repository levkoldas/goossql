import .catalog;
import .integrity_ownership;
import .host;
import .integrity_io;
namespace gs_integrity;

const QUICK: u8 = 1;
const FULL: u8 = 2;
const HEADER: u32 = 1;
const TREE: u32 = 2;
const SEPARATOR: u32 = 3;
const SIBLING: u32 = 4;
const OWNERSHIP: u32 = 5;
const OVERFLOW: u32 = 6;
const FREELIST: u32 = 7;
const CATALOG: u32 = 8;
const ROW: u32 = 9;
const INDEX: u32 = 10;
const CONSTRAINT: u32 = 11;
const SCRATCH_BASE: u64 = 2097152;
struct Finding {
    code: u32 = 0, page_id: u64 = gs_page::NULL_PAGE, object_id: u64 = 0, row_id: u64 = 0,
    detail: u8[96] = [0;96], detail_bytes: i64 = 0
}
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, finding: Finding = Finding {},
    pages_read: u64 = 0, rows_checked: u64 = 0, index_entries: u64 = 0,
    native_status: i32 = 0, native_error: gs_native::Error = gs_native::Error {}, subcode: u32 = 0
}
struct Frame { page: u64 = gs_page::NULL_PAGE, child: i64 = -1, level: i64 = -1 }
struct Scratch {
    page: u8[:], other: u8[:], previous: u8[:], stack: Frame[:],
    ownership: gs_integrity_ownership::State
}
fn fail(result: Result&, status: i32, code: u32, page: u64, object: u64, row: u64,
        detail: const u8[:], subcode: u32 = 0) -> i32 {
    result.status = status; result.subcode = subcode;
    result.finding = Finding { code: code, page_id: page, object_id: object, row_id: row };
    let n = min(detail.len,result.finding.detail.len);
    result.finding.detail[..n].move_from(detail[..n]); result.finding.detail_bytes = n; return status;
}
fn read<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, id: u64,
    bytes: u8[:], result: Result&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return fail(result,meter.status,HEADER,id,0,0,"page work or cancellation"); }
    let state = pager.databases[db].committed_state;
    if id >= state.page_count { return fail(result,gs_page::CORRUPT,HEADER,id,0,0,"page reference outside file"); }
    let status = gs_integrity_io::read(pager,broker,db,id,bytes,meter,context,Poll);
    result.pages_read += 1;
    if status != 0 {
        result.native_status = pager.databases[db].native_status; result.native_error = pager.databases[db].native_error;
        return fail(result,status,HEADER,id,0,0,"page read, checksum, sequence or header");
    } return 0;
}
fn claim<C,Poll>(broker: gs_memory::Broker&, external: gs_query_sort::Workspace, scratch: Scratch&,
    result: Result&, id: u64, object: u64, row: u64, meter: gs_work::Meter&, context: C&) -> i32 {
    let status = gs_integrity_ownership::visit(broker,external,scratch.ownership,id,meter,context,Poll);
    return if status == 0 { 0 } else { fail(result,status,OWNERSHIP,id,object,row,"cycle, duplicate ownership or reference limit") };
}
fn overflow<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, external: gs_query_sort::Workspace,
    scratch: Scratch&, result: Result&, tree: gs_btree::Tree, cell: gs_tree_page::Cell,
    meter: gs_work::Meter&, context: C&) -> i32 {
    var remaining: i64 = cell.logical_length - cell.payload_length; var id = cell.first_overflow;
    while remaining > 0 {
        var status = claim(broker,external,scratch,result,id,tree.owner,cell.numeric_key,meter,context,Poll);
        if status != 0 { return status; }
        status = read(pager,broker,tree.db,id,scratch.other,result,meter,context,Poll); if status != 0 { return status; }
        let h = gs_page::validate_common_page(scratch.other,id,pager.databases[tree.db].committed_sequence).header;
        let size = min(remaining,4032);
        if h.type_id != gs_page::OVERFLOW || h.owner_id != tree.owner || h.auxiliary_one != cell.numeric_key || h.item_count != size {
            return fail(result,gs_page::CORRUPT,OVERFLOW,id,tree.owner,cell.numeric_key,"overflow kind, owner, row or length");
        }
        remaining -= size; id = h.auxiliary_zero;
    }
    return if id == gs_page::NULL_PAGE { 0 } else { fail(result,gs_page::CORRUPT,OVERFLOW,id,tree.owner,cell.numeric_key,"overflow chain exceeds logical length") };
}
// Iterative ordered DFS; levels strictly decrease, hence malformed tree cycles
// terminate before revisiting an ancestor. Bitmap/external-sort ownership also
// detects cross-tree aliases. CLRS §22.3 DFS, Bayer/McCreight B+ trees:
// https://doi.org/10.1007/BF00288683 . O(P*H + key bytes) reads, H<=64,
// O(H + one page + one previous cell) traversal scratch; no recursive ROOT SCC.
fn walk<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, external: gs_query_sort::Workspace,
    tree: gs_btree::Tree, scratch: Scratch&, result: Result&, meter: gs_work::Meter&, context: C&) -> i32 {
    var depth: i64 = 0; scratch.stack[0] = Frame { page: tree.root };
    var previous_leaf = gs_page::NULL_PAGE; var expected_next = gs_page::NULL_PAGE; var previous_length: i64 = 0;
    let leaf_header = gs_page::Header { type_id: gs_page::LEAF, flags: tree.kind };
    while depth >= 0 {
        let frame .= scratch.stack[depth]; let id = frame.page;
        var status = read(pager,broker,tree.db,id,scratch.page,result,meter,context,Poll); if status != 0 { return status; }
        let decoded = gs_tree_page::validate_page(scratch.page,id,pager.databases[tree.db].committed_sequence,tree.kind,tree.owner);
        if decoded.status != 0 { return fail(result,decoded.status,TREE,id,tree.owner,0,"cell bounds, keys, tree kind or owner"); }
        let h = decoded.header;
        if h.level >= gs_btree::MAX_HEIGHT || (frame.level >= 0 && h.level != frame.level) {
            return fail(result,gs_page::CORRUPT,TREE,id,tree.owner,0,"invalid tree level");
        }
        if frame.child == -1 {
            status = claim(broker,external,scratch,result,id,tree.owner,0,meter,context,Poll); if status != 0 { return status; }
            if h.type_id == gs_page::LEAF {
                if h.auxiliary_zero != previous_leaf || (previous_leaf != gs_page::NULL_PAGE && expected_next != id) ||
                   (h.item_count == 0 && id != tree.root) {
                    return fail(result,gs_page::CORRUPT,SIBLING,id,tree.owner,0,"leaf adjacency differs from tree order");
                }
                for i in h.item_count {
                    let slot = gs_tree_page::slot_at(scratch.page,i); let bytes = scratch.page[slot.offset..slot.offset + slot.length];
                    let cell = gs_tree_page::decode_cell(bytes,h);
                    if previous_length > 0 && gs_tree_page::compare_cells(scratch.previous[..previous_length],leaf_header,bytes,h) >= 0 {
                        return fail(result,gs_page::CORRUPT,SIBLING,id,tree.owner,cell.row_id,"nonincreasing leaf boundary");
                    }
                    if tree.kind != gs_page::TREE_INDEX {
                        status = overflow(pager,broker,external,scratch,result,tree,cell,meter,context,Poll); if status != 0 { return status; }
                    }
                    scratch.previous[..slot.length].move_from(bytes); previous_length = slot.length;
                }
                previous_leaf = id; expected_next = h.auxiliary_one; depth -= 1; continue;
            }
            if h.item_count == 0 { return fail(result,gs_page::CORRUPT,TREE,id,tree.owner,0,"empty internal node"); }
            frame.child = 0;
        }
        if frame.child > h.item_count { depth -= 1; continue; }
        let position = frame.child; frame.child += 1;
        let child = gs_btree::child_at(scratch.page,h,position);
        if position > 0 {
            let slot = gs_tree_page::slot_at(scratch.page,position - 1);
            let cell = gs_tree_page::decode_cell(scratch.page[slot.offset..slot.offset + slot.length],h);
            let size, minimum_status = gs_integrity_io::minimum(pager,broker,tree,child,scratch.other[..1032],meter,context,Poll);
            if minimum_status != 0 { return fail(result,minimum_status,SEPARATOR,child,tree.owner,0,"right subtree minimum unavailable"); }
            let expected = scratch.page[slot.offset + 12..slot.offset + slot.length];
            if size != expected.len || !gs_bytes::matches(scratch.other[..size],0,expected) {
                return fail(result,gs_page::CORRUPT,SEPARATOR,id,tree.owner,cell.row_id,"separator differs from right subtree minimum");
            }
        }
        if depth + 1 >= scratch.stack.len || depth + 1 >= gs_btree::MAX_HEIGHT {
            return fail(result,gs_page::CORRUPT,TREE,id,tree.owner,0,"tree height exceeds format limit");
        }
        depth += 1; scratch.stack[depth] = Frame { page: child, level: h.level - 1 };
    }
    return if expected_next == gs_page::NULL_PAGE { 0 } else { fail(result,gs_page::CORRUPT,SIBLING,previous_leaf,tree.owner,0,"last leaf has successor") };
}
fn free_pages<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    external: gs_query_sort::Workspace, scratch: Scratch&, result: Result&, meter: gs_work::Meter&, context: C&) -> i32 {
    var id = pager.databases[db].committed_state.free_head;
    while id != gs_page::NULL_PAGE {
        var status = claim(broker,external,scratch,result,id,1,0,meter,context,Poll); if status != 0 { return status; }
        status = read(pager,broker,db,id,scratch.page,result,meter,context,Poll); if status != 0 { return status; }
        let h = gs_page::validate_common_page(scratch.page,id,pager.databases[db].committed_sequence).header;
        if h.type_id != gs_page::FREE_TRUNK { return fail(result,gs_page::CORRUPT,FREELIST,id,1,0,"free-list link is not a trunk"); }
        for i in h.item_count {
            let free_id = gs_page::read_u64(scratch.page,64 + 8 * i);
            if i > 0 && free_id <= gs_page::read_u64(scratch.page,56 + 8 * i) {
                return fail(result,gs_page::CORRUPT,FREELIST,id,1,0,"free-list IDs are not strictly increasing");
            }
            status = claim(broker,external,scratch,result,free_id,1,0,meter,context,Poll); if status != 0 { return status; }
            status = read(pager,broker,db,free_id,scratch.other,result,meter,context,Poll); if status != 0 { return status; }
            if gs_page::read_u16(scratch.other,4) != gs_page::FREE || !gs_format::zero(scratch.other[64..]) {
                return fail(result,gs_page::CORRUPT,FREELIST,free_id,1,0,"free-list member is not an empty free page");
            }
        }
        if !gs_format::zero(scratch.page[64 + 8 * h.item_count..]) { return fail(result,gs_page::CORRUPT,FREELIST,id,1,0,"nonzero trunk padding"); }
        id = h.auxiliary_zero;
    } return 0;
}
// Catalog is loaded from durable rows, not trusted cached caller metadata.
// Canonical view/trigger binding verification remains the SQL binder's boundary;
// this checker validates every typed catalog record and dependency itself.
fn load_catalog<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, cache: gs_catalog::Cache&,
    scratch: Scratch&, result: Result&, meter: gs_work::Meter&, context: C&) -> i32 {
    cache.valid = false; cache.count = 0; cache.used = 0;
    let st = pager.databases[db].committed_state;
    let tree = gs_btree::Tree { db: db, root: st.catalog_root, owner: 1, kind: gs_page::TREE_CATALOG };
    let cell_header = gs_btree::probe_header(tree);
    let first = gs_integrity_io::edge(pager,broker,tree,false,meter,context,Poll); var cursor = first.cursor; var status = first.status; var previous: u64 = 0;
    while status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if cache.count >= cache.entries.len || cache.count >= gs_catalog::MAX_OBJECTS { return gs_catalog::LIMIT; }
        let found = gs_integrity_io::current(pager,broker,tree,cursor,scratch.previous,meter,context,Poll); if found.status != 0 { return found.status; }
        let cell = gs_tree_page::decode_cell(scratch.previous[..found.length],cell_header);
        if cell.numeric_key <= previous || cell.numeric_key >= st.next_object_id { return gs_page::CORRUPT; }
        previous = cell.numeric_key;
        let length, decoded = gs_integrity_io::read_row(pager,broker,tree,scratch.previous[..found.length],cache.bytes[cache.used..],meter,context,Poll);
        if decoded != 0 { return decoded; }
        let bytes = cache.bytes[cache.used..cache.used + length]; let record = gs_catalog::decode_metered(bytes,meter,context,Poll);
        if record.status != 0 { return record.status; }
        if record.id != cell.numeric_key || cell.layout_version != record.kind || gs_page::read_u64(gs_catalog::data(bytes,record,2),0) != record.id - 15 { return gs_page::CORRUPT; }
        cache.entries[cache.count] = gs_catalog::Entry { record.id,record.kind,cache.used,length }; cache.count += 1; cache.used += length;
        status = gs_integrity_io::advance(pager,broker,tree,cursor,false,meter,context,Poll);
    }
    if status != gs_btree::NOT_FOUND { return status; }
    // Integrity reports invalid stored schemas as corruption, not SQL constraints.
    let validated = gs_catalog::validate_cache_metered(cache,meter,context,Poll); status = validated.status;
    if status == gs_catalog::CONSTRAINT || status == gs_catalog::NAME { status = gs_page::CORRUPT; }
    if status == 0 { cache.valid = true; cache.generation = st.catalog_generation; } return status;
}
// Lease MUST be admitted before allocating scratch/catalog backing and remain
// live until that backing is destroyed. Source locks/schema pins are caller-held
// throughout; no concurrent DML/DDL, cursor, commit, rollback or cache invalidation.
// QUICK checks all physical pages and root reachability; FULL additionally proves
// complete ownership, tree ordering, separators and overflow/free-list lengths.
// For FULL SQL data checks call integrity_logical.check after this succeeds.
fn physical<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, mode: u8,
    contract: gs_format::Contract, lease: gs_host::Lease, cache: gs_catalog::Cache&, scratch: Scratch&,
    external: gs_query_sort::Workspace, meter: gs_work::Meter&, context: C&) -> Result {
    var result = Result {};
    if !gs_pager::valid(pager,db) || (mode != QUICK && mode != FULL) || pager.databases[db].active ||
       pager.databases[db].statement || pager.databases[db].frozen || pager.databases[db].cleanup_pending ||
       scratch.page.len != 4096 || scratch.other.len != 4096 || scratch.previous.len < 2048 || scratch.stack.len < 64 ||
       !gs_memory::same(lease.owner,pager.databases[db].owner) {
        result.status = gs_memory::MISUSE; return result;
    }
    let needed = SCRATCH_BASE + cache.entries.len as u64 * 32 + cache.bytes.len as u64 + scratch.ownership.bitmap.len as u64 +
        scratch.page.len as u64 + scratch.other.len as u64 + scratch.previous.len as u64 + scratch.stack.len as u64 * 32;
    if !gs_host::lease_valid(broker,lease,needed) { result.status = gs_memory::LIMIT; return result; }
    cache.valid = false;
    let st = pager.databases[db].committed_state;
    var bytes = st.page_count * 4096;
    if pager.databases[db].native {
        var info = gs_native::FileInfo {}; var error = gs_native::Error {};
        let status = gs_native::file_identity(pager.databases[db].file,info,error);
        if status != 0 { result.status = gs_host::sql_native(status); result.native_status = status; result.native_error = error; return result; }
        bytes = info.size;
    }
    var status = read(pager,broker,db,0,scratch.page,result,meter,context,Poll); if status != 0 { return result; }
    let identity = gs_format::decode_identity(scratch.page,contract);
    if identity.status != 0 { fail(result,identity.status,HEADER,0,1,0,"database identity or registry contract"); return result; }
    status = read(pager,broker,db,1,scratch.page,result,meter,context,Poll); if status != 0 { return result; }
    let state = gs_format::decode_state(scratch.page,bytes);
    if state.status != 0 || state.state.sequence != st.sequence || state.state.page_count != st.page_count || state.state.catalog_root != st.catalog_root || state.state.free_head != st.free_head {
        fail(result,if state.status != 0 { state.status } else { gs_page::CORRUPT },HEADER,1,1,0,"file length or committed state differs"); return result;
    }
    for id in 2..st.page_count as i64 {
        status = read(pager,broker,db,id as u64,scratch.page,result,meter,context,Poll); if status != 0 { return result; }
        let type_id = gs_page::read_u16(scratch.page,4);
        if type_id == gs_page::LEAF || type_id == gs_page::INTERNAL {
            let checked = gs_tree_page::checked_page(scratch.page);
            if checked.status != 0 { fail(result,checked.status,TREE,id as u64,gs_page::read_u64(scratch.page,16),0,"tree page bounds or order"); return result; }
        }
    }
    // Walking the catalog precedes catalog cursor traversal: a corrupt sibling
    // cycle cannot send the catalog loader into an unbounded scan.
    status = gs_integrity_ownership::begin(broker,external,scratch.ownership,st.page_count);
    if status == 0 { status = gs_integrity_ownership::clear(scratch.ownership,meter,context,Poll); }
    if status == 0 { status = claim(broker,external,scratch,result,0,1,0,meter,context,Poll); }
    if status == 0 { status = claim(broker,external,scratch,result,1,1,0,meter,context,Poll); }
    if status == 0 { status = walk(pager,broker,external,gs_btree::Tree { db: db, root: st.catalog_root, owner: 1, kind: gs_page::TREE_CATALOG },scratch,result,meter,context,Poll); }
    if status == 0 { status = load_catalog(pager,broker,db,cache,scratch,result,meter,context,Poll); }
    if status == 0 {
        for i in cache.count {
            let e = cache.entries[i]; if e.kind != gs_catalog::TABLE && e.kind != gs_catalog::INDEX { continue; }
            let record_bytes = cache.bytes[e.offset..e.offset + e.length]; let record = gs_catalog::decode_metered(record_bytes,meter,context,Poll);
            if record.status != 0 { status = record.status; break; }
            let root = gs_page::read_u64(gs_catalog::data(record_bytes,record,if e.kind == gs_catalog::TABLE { 100 } else { 111 }),0);
            let tree = gs_btree::Tree { db: db, root: root, owner: e.id, kind: if e.kind == gs_catalog::TABLE { gs_page::TREE_TABLE } else { gs_page::TREE_INDEX } };
            if mode == QUICK { status = gs_integrity_io::node(pager,broker,tree,root,meter,context,Poll).status; }
            else { status = walk(pager,broker,external,tree,scratch,result,meter,context,Poll); }
            if status != 0 { break; }
        }
    }
    if status == 0 && mode == FULL { status = free_pages(pager,broker,db,external,scratch,result,meter,context,Poll); }
    if status == 0 && mode == FULL {
        status = gs_integrity_ownership::finish(broker,external,scratch.ownership,meter,context,Poll);
        if status != 0 { fail(result,status,OWNERSHIP,scratch.ownership.bad_page,0,0,"unreachable allocation or duplicate ownership"); }
    }
    if status != 0 && result.status == 0 { fail(result,status,CATALOG,st.catalog_root,1,0,"catalog records, roots or dependencies"); }
    if scratch.ownership.diagnostic.status != 0 {
        result.native_status = scratch.ownership.diagnostic.native_status; result.native_error = scratch.ownership.diagnostic.error;
    }
    result.cleanup_status = gs_integrity_ownership::close(broker,external,scratch.ownership);
    if result.status == 0 { result.status = result.cleanup_status; }
    return result;
}
