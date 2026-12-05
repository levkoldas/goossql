import os;
import testfs from "../../validation/model";
import goossql from "../../src";
import goossql.compaction;
import compaction_fixture from "../fixtures";
import compaction_fixture.compaction_fixture;

fn destination_unchanged(fs: gs_testfs::VirtualFS&) {
    var old: u8[9] = [0;9]; assert(gs_testfs::durable_read(fs,"dest",old,0).bytes == 9 && old == "unchanged");
}
fn inspect_image(adapter: gs_backup_fixture::Adapter&, source: gs_backup::Source&, file: u64, bytes: u64, s: gs_compaction::Scratch, wrong_stored: bool, statistics: bool) {
    let decoded = gs_compaction::read_state(adapter,source,file,bytes,s.writer.io); assert(decoded.status == 0);
    let state = decoded.state; assert(state.next_object_id == (if statistics { 20 } else { 19 }));
    assert(state.application_version == 0x123456789 && state.catalog_generation == 7 && state.statistics_generation == (if statistics { 12 } else { 11 }));
    assert(state.free_head == gs_page::NULL_PAGE);
    var catalog = gs_compaction_scan::Cursor { file: file, pages: state.page_count, sequence: state.sequence, owner: 1, kind: gs_page::TREE_CATALOG };
    assert(gs_compaction_scan::start(adapter,source,catalog,s.catalog_page,state.catalog_root) == 0 && !catalog.ended);
    let r = gs_compaction::record(adapter,source,catalog,s); assert(r.status == 0 && r.id == 16);
    assert(gs_page::read_u64(gs_catalog::data(s.record,r,101),0) == 35 && gs_page::read_u32(gs_catalog::data(s.record,r,102),0) == 2);
    let root = gs_page::read_u64(gs_catalog::data(s.record,r,100),0);
    var tree = gs_compaction_scan::Cursor { file: file, pages: state.page_count, sequence: state.sequence, owner: 16, kind: gs_page::TREE_TABLE };
    assert(gs_compaction_scan::start(adapter,source,tree,s.tree_page,root) == 0);
    var row: u8[4096] = [0;4096]; var values: gs_value::Value[6] = [gs_value::Value {};6];
    for i in 8 {
        assert(!tree.ended); let cell = gs_compaction_scan::cell(tree,s.tree_page); let h = gs_tree_page::decode_cell(cell,tree.header);
        assert(h.numeric_key == ((i + 1) * 3) as u64 && h.layout_version == 1 + (i % 2) as u32);
        let payload = gs_compaction_scan::payload(adapter,source,tree,cell,row,s.writer.io); assert(payload.status == 0);
        let directory = gs_value::validate_directory(row[..payload.bytes]); assert(directory.status == 0 && directory.fields == 6);
        for field in 6 { let decoded = gs_value::decode_field(row[..payload.bytes],directory,field,
                if field == 5 { gs_value::Type {} } else { gs_integrity_fixture::TYPES[field] });
            assert(decoded.status == 0); values[field] = decoded.value; }
        assert(values[0].integer == ((i + 1) * 3) as i64 && values[4].bytes.len == 1100);
        assert(values[5].integer == (if wrong_stored && i == 0 { -777 } else { -((i + 1) * 3) as i64 }));
        assert(gs_compaction_scan::advance(adapter,source,tree,s.tree_page) == 0);
    }
    assert(tree.ended);
}
fn emit_pages(fs: const gs_testfs::VirtualFS&, name: const u8[:], length: u64) {
    let digits = "0123456789abcdef";
    var bytes: u8[4096] = [0;4096]; var hex: u8[8192] = [0;8192];
    for i in length / 4096 {
        let read = gs_testfs::durable_read(fs,name,bytes,i * 4096);
        assert(read.status == 0 && read.bytes == 4096);
        for j in bytes.len {
            hex[2 * j] = digits[(bytes[j] >> 4) as i64];
            hex[2 * j + 1] = digits[(bytes[j] & 15) as i64];
        }
        print("COMPACTION_PAGE ",name," ",i," ",hex[..]);
    }
}

fn scenario(p: gs_backup::Pool&, accounting: gs_backup::Accounting&, broker: gs_memory::Broker&, owner: gs_memory::Handle, which: i32, emit: bool) {
    var receipts = gs_pager::Receipts {}; var lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,4194304,lease).status == 0);
    {
        var pager = gs_pager::Store {}; let image = gs_compaction_fixture::create(pager,broker,owner,8,which == 1,which == 2,which == 17 || which == 18);
        if which == 18 {
            var state = gs_pager::state(pager,broker,image.db).state; state.statistics_generation = 18446744073709551615;
            let frame = gs_integrity_fixture::frame(pager,image.db,1); assert(gs_format::encode_state(pager.frames[frame].bytes,state) == 0);
            pager.databases[image.db].committed_state = state;
        }
        if which == 15 {
            let first = gs_btree::edge(pager,broker,image.table,false); assert(first.status == 0);
            let frame = gs_integrity_fixture::frame(pager,image.db,first.cursor.leaf);
            gs_page::write_u64(pager.frames[frame].bytes,56,gs_page::NULL_PAGE); assert(gs_page::seal_page(pager.frames[frame].bytes) == 0);
        }
        if which == 16 {
            let frame = gs_integrity_fixture::frame(pager,image.db,image.table.root); let slot = gs_tree_page::slot_at(pager.frames[frame].bytes,0);
            let key = gs_page::read_u64(pager.frames[frame].bytes,slot.offset + 12);
            gs_page::write_u64(pager.frames[frame].bytes,slot.offset + 12,key + 1); assert(gs_page::seal_page(pager.frames[frame].bytes) == 0);
        }
        var fs = gs_testfs::VirtualFS {}; let bytes = gs_compaction_fixture::export_model(pager,broker,image.db,fs);
        var adapter = gs_backup_fixture::Adapter { fs: fs }; var error = gs_native::Error {};
        let opened = adapter.open(1,"main",false); assert(opened.status == 0);
        let lock = adapter.create(1,"main.gslock"); assert(lock.status == 0 && adapter.lock(lock.handle,error) == 0 && adapter.lock(opened.handle,error) == 0);
        assert(gs_testfs::seed(fs,"dest","unchanged") == 0);
        let committed = gs_pager::state(pager,broker,image.db).state;
        var source = gs_backup_fixture::source(opened.handle,"main",61,700 + which as u64); source.bytes = bytes; source.sequence = committed.sequence;
        source.work = gs_work::Meter { remaining: 1000000000 };
        let destination = gs_backup::Destination { directory: 1, name: "dest" };
        var catalog_page: u8[4096] = [0;4096]; var tree_page: u8[4096] = [0;4096]; var cell: u8[2048] = [0;2048]; var record: u8[16384] = [0;16384];
        var roots: gs_compaction::Root[8] = [gs_compaction::Root {};8]; var page: u8[4096] = [0;4096]; var io: u8[4096] = [0;4096];
        var previous: u8[2048] = [0;2048]; var separator: u8[1032] = [0;1032]; var entry: u8[1044] = [0;1044];
        let scratch = gs_compaction::Scratch { catalog_page: catalog_page, tree_page: tree_page, cell: cell, record: record, roots: roots,
            writer: gs_private_image::Scratch { page: page, io: io, previous: previous, separator: separator, entry: entry } };
        assert(gs_compaction::requirements(scratch) <= lease.capacity);
        source.write_active = true; assert(gs_compaction::begin(p,accounting,broker,owner,adapter,source,destination).status == gs_backup::MISUSE); source.write_active = false;
        source.cursor_active = true; assert(gs_compaction::begin(p,accounting,broker,owner,adapter,source,destination).status == gs_backup::MISUSE); source.cursor_active = false;
        let alias = gs_compaction::begin(p,accounting,broker,owner,adapter,source,gs_backup::Destination { directory: 1, name: "main" });
        assert(alias.status == gs_backup::MISUSE && alias.subcode == gs_backup::ALIAS);
        assert(gs_testfs::seed(fs,"dest.gsjournal","pending") == 0);
        assert(gs_compaction::begin(p,accounting,broker,owner,adapter,source,destination).status == gs_backup::RECOVERY_REQUIRED);
        assert(adapter.unlink(1,"dest.gsjournal",error) == 0);
        var result = gs_compaction::begin(p,accounting,broker,owner,adapter,source,destination); assert(result.status == 0);
        var handle = result.handle; var stale = handle;
        assert(gs_compaction::begin(p,accounting,broker,owner,adapter,source,destination).subcode == gs_backup::BUSY_BACKUP_ACTIVE);
        assert(gs_backup::step(p,broker,adapter,source,handle,1).status == gs_backup::MISUSE);
        var full = gs_compaction_fixture::Full {}; var built = gs_compaction::Built {};
        if which == 3 || which == 7 || which == 8 { adapter.cancelled = true; }
        if which == 5 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_WRITE,gs_testfs::PARTIAL_WRITE,100) == 0); }
        if which == 6 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_READ,gs_testfs::FAIL_BEFORE,0) == 0); }
        if which == 7 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_CLOSE,gs_testfs::FAIL_BEFORE,0) == 0); }
        if which == 8 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_UNLINK,gs_testfs::FAIL_BEFORE,0) == 0); }
        if which == 13 { source.work.remaining = 1; }
        result = gs_compaction::build(p,broker,adapter,source,handle,scratch,lease,if which == 4 { 12288 } else { 131072 },built);
        if which == 3 || which == 4 || which == 5 || which == 6 || which == 7 || which == 8 || which == 13 || which == 15 || which == 16 || which == 18 {
            assert(result.status != 0 && result.effect == gs_backup::UNCHANGED && full.calls == 0);
            if which == 7 || which == 8 { assert(result.cleanup_pending && source.active_job != 0 && handle.id != 0); adapter.cancelled = false;
                result = gs_compaction::cancel(p,broker,adapter,source,handle); assert(result.status == 1010 && !result.cleanup_pending); }
            assert(handle.id == 0 && source.active_job == 0); destination_unchanged(fs);
        } else {
            assert(result.status == 0 && result.state == gs_backup::READY_TO_PUBLISH && built.status == 0 && built.source_hash == built.image_hash);
            assert(built.objects == 3 && built.rows == 8 && built.entries == 4 && built.bytes < bytes && built.discarded_statistics == (if which == 17 { 1 } else { 0 }));
            destination_unchanged(fs); let file = p.jobs[handle.index].temp_file;
            inspect_image(adapter,source,file,built.bytes,scratch,which == 1,which == 17);
            if which == 9 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_PUBLISH,gs_testfs::PUBLISH_UNCERTAIN,0) == 0); }
            if which == 10 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_PUBLISH,gs_testfs::FAIL_BEFORE,0) == 0); }
            if which == 11 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_SYNC_DIRECTORY,gs_testfs::DIRECTORY_UNCERTAIN,0) == 0); }
            if which == 12 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_SYNC_FILE,gs_testfs::FAIL_BEFORE,0) == 0); }
            if which == 14 { adapter.cancelled = true; }
            result = gs_compaction::finish(p,broker,adapter,source,handle,full,gs_compaction_fixture::full);
            if which == 1 || which == 2 { assert(result.status == gs_page::CORRUPT && full.calls == 1);
                assert(full.code == (if which == 1 { gs_integrity::ROW } else { gs_integrity::INDEX })); destination_unchanged(fs); }
            else if which == 12 || which == 14 { assert(result.status != 0 && result.effect == gs_backup::UNCHANGED); destination_unchanged(fs); }
            else if which >= 9 && which <= 11 {
                assert(result.status != 0 && result.state == gs_backup::UNKNOWN && result.effect == gs_backup::UNKNOWN_EFFECT && result.requires_validation && handle.id != 0);
                assert(gs_compaction::cancel(p,broker,adapter,source,handle).state == gs_backup::UNKNOWN);
                assert(gs_testfs::arm(fs,0,gs_testfs::OP_READ,gs_testfs::FAIL_BEFORE,0) == 0);
                result = gs_compaction::inspect(p,broker,adapter,source,handle,full,gs_compaction_fixture::full);
                // An unchanged destination is identified without reading it.
                if which != 10 { assert(result.state == gs_backup::UNKNOWN && result.cleanup_pending); }
                if handle.id != 0 { result = gs_compaction::inspect(p,broker,adapter,source,handle,full,gs_compaction_fixture::full); }
                if which == 10 { assert(result.effect == gs_backup::UNCHANGED); destination_unchanged(fs); }
                else { assert(result.status == 0 && result.effect == gs_backup::REPLACED && result.has_manifest); }
            } else { assert(result.status == 0 && result.state == gs_backup::PUBLISHED && result.has_manifest && full.calls == 1 && full.rows == 8 && full.entries == 4); }
            if emit { emit_pages(fs,"main",bytes); emit_pages(fs,"dest",built.bytes); }
            assert(handle.id == 0 && source.active_job == 0 && !fs.masked);
        }
        assert(gs_compaction::cancel(p,broker,adapter,source,stale).status == gs_backup::MISUSE);
        for i in fs.trace_length { let event = fs.trace[i]; assert(event.operation != gs_testfs::OP_WRITE || event.file != opened.handle); }
        var token = opened.handle; assert(adapter.close(token,error) == 0); token = lock.handle; assert(adapter.close(token,error) == 0);
        assert(gs_pager::retire(pager,broker,receipts) == 0);
    }
    assert(gs_pager::finish_after_scope(receipts,broker) == 0 && gs_host::release(broker,lease) == 0);
}
fn opposite(p: gs_backup::Pool&, accounting: gs_backup::Accounting&, broker: gs_memory::Broker&, owner: gs_memory::Handle) {
    var fs = gs_testfs::VirtualFS {}; var adapter = gs_backup_fixture::Adapter { fs: fs }; var error = gs_native::Error {};
    var bytes: u8[12288] = [0;12288]; gs_backup_fixture::initial(bytes,33); assert(gs_testfs::seed(fs,"left",bytes) == 0);
    gs_backup_fixture::initial(bytes,44); assert(gs_testfs::seed(fs,"right",bytes) == 0);
    let left = adapter.open(1,"left",true); let right = adapter.open(1,"right",true); let ll = adapter.create(1,"left.gslock"); let rl = adapter.create(1,"right.gslock");
    assert(left.status == 0 && right.status == 0 && ll.status == 0 && rl.status == 0);
    assert(adapter.lock(left.handle,error) == 0 && adapter.lock(right.handle,error) == 0 && adapter.lock(ll.handle,error) == 0 && adapter.lock(rl.handle,error) == 0);
    var ls = gs_backup_fixture::source(left.handle,"left",33,1001); var rs = gs_backup_fixture::source(right.handle,"right",44,1002);
    assert(gs_compaction::begin(p,accounting,broker,owner,adapter,ls,gs_backup::Destination { directory: 1, name: "right" }).status == gs_backup::BUSY);
    assert(gs_compaction::begin(p,accounting,broker,owner,adapter,rs,gs_backup::Destination { directory: 1, name: "left" }).status == gs_backup::BUSY);
    assert(ls.active_job == 0 && rs.active_job == 0);
    var token = left.handle; assert(adapter.close(token,error) == 0); token = right.handle; assert(adapter.close(token,error) == 0);
    token = ll.handle; assert(adapter.close(token,error) == 0); token = rl.handle; assert(adapter.close(token,error) == 0);
}
fn bulk_tail() {
    var fs = gs_testfs::VirtualFS {}; var adapter = gs_backup_fixture::Adapter { fs: fs }; var error = gs_native::Error {};
    assert(gs_testfs::seed(fs,"scratch","") == 0); var file = adapter.open(1,"scratch",true); assert(file.status == 0);
    var source = gs_backup::Source { connection_id: 1, directory: 1, file: 0, name: "unused", uuid: [1;16], sequence: 7, bytes: 12288,
        contract: gs_format::production_contract(), work: gs_work::Meter { remaining: 1000000000 } };
    var image = gs_private_image::Image { file: file.handle, sequence: 7, byte_limit: 131072 }; var bulk = gs_private_image::Bulk {};
    var page: u8[4096] = [0;4096]; var io: u8[4096] = [0;4096]; var previous: u8[2048] = [0;2048];
    var separator: u8[1032] = [0;1032]; var entry: u8[1044] = [0;1044];
    let scratch = gs_private_image::Scratch { page: page, io: io, previous: previous, separator: separator, entry: entry };
    assert(gs_private_image::start(image,bulk,scratch,16,gs_page::TREE_INDEX) == 0);
    var key: u8[1021] = [73;1021]; var included: u8[900] = [42;900]; var cell: u8[2000] = [0;2000];
    let descriptor = gs_value::Type { tag: gs_value::BLOB };
    let values = [gs_value::Value { descriptor: descriptor, is_null: false, bytes: included }]; let size = gs_value::row_size(values); assert(size.status == 0);
    for i in 10 {
        key[0] = (65 + i) as u8; let terms = [gs_key::Term { value: gs_value::Value { descriptor: descriptor, is_null: false, bytes: key } }];
        assert(gs_key::size(terms).bytes == 1024 && gs_key::encode(terms,cell[16..1040]) == 0);
        gs_page::write_u16(cell,0,1024); gs_page::write_u64(cell,4,(i + 1) as u64); gs_page::write_u32(cell,12,size.bytes as u32);
        assert(gs_value::encode_row(values,cell[1040..1040 + size.bytes]) == 0);
        assert(gs_private_image::append(adapter,source,image,bulk,scratch,cell[..1040 + size.bytes]) == 0);
    }
    assert(gs_private_image::finish(adapter,source,image,bulk,scratch) == 0 && bulk.leaves == 5);
    assert(gs_private_image::read(adapter,source,file.handle,io,bulk.root,image.next_page).status == 0);
    let root = gs_tree_page::validate_page(io,bulk.root,7,gs_page::TREE_INDEX,16); assert(root.status == 0 && root.header.level == 2 && root.header.item_count == 1);
    var cursor = gs_compaction_scan::Cursor { file: file.handle, pages: image.next_page, sequence: 7, owner: 16, kind: gs_page::TREE_INDEX };
    assert(gs_compaction_scan::start(adapter,source,cursor,io,bulk.root) == 0);
    for i in 10 { assert(!cursor.ended); let decoded = gs_tree_page::decode_cell(gs_compaction_scan::cell(cursor,io),cursor.header);
        assert(decoded.status == 0 && decoded.row_id == (i + 1) as u64 && gs_compaction_scan::advance(adapter,source,cursor,io) == 0); }
    assert(cursor.ended && adapter.close(file.handle,error) == 0 && adapter.unlink(1,"scratch",error) == 0);
}
fn main() {
    let arguments = args(); let emit = arguments.len == 2 && arguments[1] == "--emit-images";
    assert(arguments.len == 1 || emit);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,8901,0) == 0); var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var accounting = gs_backup::Accounting {};
    var limited = gs_memory::open(broker,gs_memory::Limits { metadata: 4096 }).handle; var denied = gs_host::Lease {};
    assert(gs_host::admit(broker,limited,gs_memory::METADATA,4194304,denied).status == gs_memory::LIMIT && !denied.active);
    assert(gs_memory::close(broker,limited) == 0);
    { var pool = gs_backup::Pool {}; assert(gs_backup::init(pool,accounting,broker,owner,8902) == 0);
        if emit {
            scenario(pool,accounting,broker,owner,0,true);
        } else {
            for i in 19 { scenario(pool,accounting,broker,owner,i as i32,false); }
            opposite(pool,accounting,broker,owner); bulk_tail();
        }
        assert(gs_backup::retire(pool,accounting,broker) == 0); }
    gs_compaction_fixture::close_full();
    assert(gs_backup::finish_after_scope(accounting,broker) == 0 && gs_memory::close(broker,owner) == 0);
    print("bounded compaction preserves actual rows/layouts/stored values/indexes/counters and publication failures");
}
