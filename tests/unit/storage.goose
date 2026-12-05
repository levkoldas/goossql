import goossql from "../../src";
import goossql.pager;
import goossql.btree;

fn new_database(s: gs_pager::Store&, broker: gs_memory::Broker&, memory: u64, dirty: u64) -> i64 {
    let identity = gs_format::Identity { uuid: [37;16] };
    let contract = gs_format::Contract { digest: [83;16] };
    let owner = gs_memory::open(broker,gs_memory::Limits { total: gs_memory::MAX_LIMIT, private_db: memory, dirty: dirty });
    assert(owner.status == 0);
    let made = gs_pager::create(s, broker, owner.handle, identity, contract, memory, dirty);
    assert(made.status == 0);
    let d .= s.databases[made.index];
    assert(d.page_slots == 3 && d.page_count == 3 && d.bucket_count == 8);
    assert(d.memory_retained == gs_pager::DATABASE_CHARGE +
        3 * (gs_pager::FRAME_CHARGE + gs_pager::SLOT_CHARGE) + 8 * gs_pager::BUCKET_CHARGE);
    assert(d.memory_retained < memory && d.dirty_retained == 0);
    return made.index;
}
fn start(s: gs_pager::Store&, broker: gs_memory::Broker&, db: i64) { assert(gs_pager::begin_statement(s, broker, db) == 0); }
fn finish(s: gs_pager::Store&, broker: gs_memory::Broker&, db: i64) { assert(gs_pager::commit_statement(s, broker, db) == 0); }
fn make_tree(s: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, owner: u64, kind: u32) -> gs_btree::Tree {
    start(s, broker, db); let made = gs_btree::create(s, broker, db, owner, kind); assert(made.status == 0); finish(s, broker, db); return made.tree;
}
fn insert_cell(s: gs_pager::Store&, broker: gs_memory::Broker&, t: gs_btree::Tree&, cell: const u8[:]) -> i32 {
    let status, root = gs_btree::insert(s, broker,t,cell);
    if status == 0 { t.root = root; }
    return status;
}
fn erase_cell(s: gs_pager::Store&, broker: gs_memory::Broker&, t: gs_btree::Tree&, cell: const u8[:]) -> i32 {
    let status, root = gs_btree::erase(s, broker,t,cell);
    if status == 0 { t.root = root; }
    return status;
}
fn numeric_cell(output: u8[:], key: u64, payload: i64) -> i64 {
    for &byte in output { byte = 0; }
    gs_page::write_u64(output, 0, key); gs_page::write_u32(output, 8, payload as u32);
    gs_page::write_u32(output, 12, payload as u32); gs_page::write_u64(output, 16, gs_page::NULL_PAGE);
    gs_page::write_u32(output, 24, 1);
    for i in payload { output[32 + i] = ((key + i as u64) % 251) as u8; }
    return 32 + payload;
}
fn index_cell(output: u8[:], key: u64, row: u64, key_length: i64, included: i64) -> i64 {
    for &byte in output { byte = 0; }
    gs_page::write_u16(output, 0, key_length as u16); gs_page::write_u64(output, 4, row);
    gs_page::write_u32(output, 12, included as u32);
    // Canonical BLOB term: marker, nonzero bytes, terminator. Four leading
    // payload bytes establish the independently known numeric key order.
    output[16] = 1;
    for i in 1..key_length - 2 { output[16 + i] = 0x61; }
    for i in 4 { output[17 + i] = (1 + ((key >> (8 * (3 - i))) & 127)) as u8; }
    for i in included { output[16 + key_length + i] = (row % 251) as u8; }
    return 16 + key_length + included;
}
fn count_private_free(s: gs_pager::Store&, broker: gs_memory::Broker&, db: i64) -> i64 {
    var count: i64 = 0; var index = s.databases[db].private_free;
    while index >= 0 { count += 1; assert(count <= s.frames.len); index = s.frames[index].next; }
    return count;
}
fn no_private_leaks(s: gs_pager::Store&, broker: gs_memory::Broker&, db: i64) {
    let d = s.databases[db]; assert(!d.active && !d.statement && d.undo == -1 && d.marks == -1 && d.dirty_head == -1);
    var slot = d.head;
    while slot >= 0 { assert(s.pages[slot].overlay == -1 && !s.pages[slot].dirty); slot = s.pages[slot].next; }
    var marks: u64 = 0; var next = d.free_marks;
    while next >= 0 { marks += 1; assert(marks <= s.marks.len as u64); next = s.marks[next].next; }
    assert(count_private_free(s, broker, db) as u64 * gs_pager::FRAME_CHARGE + marks * gs_pager::MARK_CHARGE == d.dirty_retained);
    let usage = gs_pager::stats(s, db);
    assert(usage.status == 0 && usage.dirty_live == 0);
    assert(usage.memory_live <= usage.memory_retained && usage.memory_retained <= d.memory_limit && usage.dirty_retained <= d.dirty_limit);
}
fn scan_numeric(s: gs_pager::Store&, broker: gs_memory::Broker&, t: const gs_btree::Tree&, expected: const bool[:], reverse: bool, combined: bool) {
    let first = gs_btree::edge(s, broker, t, reverse); var cursor = first.cursor; var count: i64 = 0;
    for present in expected { if present { count += 1; } }
    if count == 0 { assert(first.status == gs_btree::NOT_FOUND); return; }
    assert(first.status == 0); var output: u8[2048] = [0;2048]; var visited: i64 = 0;
    for i in expected.len {
        let index = if reverse { expected.len - i - 1 } else { i };
        if !expected[index] { continue; }
        let item = if combined && visited > 0 { gs_btree::advance_current(s,broker,t,cursor,reverse,output) }
            else { gs_btree::current(s,broker,t,cursor,output) };
        assert(item.status == 0); cursor = item.cursor;
        assert(gs_page::read_u64(output, 0) == (index + 1) as u64);
        let payload: i64 = gs_page::read_u32(output, 8); assert(item.length == 32 + payload);
        for j in payload { assert(output[32 + j] == (((index + 1 + j) % 251) as u8)); }
        visited += 1;
        if !combined {
            assert(gs_btree::advance(s,broker,t,cursor,reverse) == (if visited == count { gs_btree::NOT_FOUND } else { 0 }));
        }
    }
    if combined {
        assert(gs_btree::advance_current(s,broker,t,cursor,reverse,output).status == gs_btree::NOT_FOUND);
    }
}
fn check_numeric(s: gs_pager::Store&, broker: gs_memory::Broker&, t: const gs_btree::Tree&, expected: const bool[:]) {
    for combined in [false,true] {
        scan_numeric(s,broker,t,expected,false,combined);
        scan_numeric(s,broker,t,expected,true,combined);
    }
    var probe: u8[1056] = [0;1056]; var output: u8[2048] = [0;2048];
    for i in expected.len {
        let size = numeric_cell(probe, (i + 1) as u64, 0);
        let found = gs_btree::lookup(s, broker, t, probe[..size], output);
        assert(found.status == (if expected[i] { 0 } else { gs_btree::NOT_FOUND }));
    }
}
fn numeric_mutation(s: gs_pager::Store&, broker: gs_memory::Broker&, t: gs_btree::Tree&, key: i64, insert: bool) -> i32 {
    var cell: u8[1056] = [0;1056]; let length = numeric_cell(cell, key as u64, if insert { 900 } else { 0 });
    return if insert { insert_cell(s, broker,t,cell[..length]) } else { erase_cell(s, broker,t,cell[..length]) };
}
fn model_transactions(s: gs_pager::Store&, broker: gs_memory::Broker&, first: i64, second: i64) {
    assert(gs_pager::begin(s, broker, first) == 0); assert(gs_pager::begin(s, broker, second) == 0);
    var a = make_tree(s, broker, first, 16, gs_page::TREE_TABLE); var b = make_tree(s, broker, second, 16, gs_page::TREE_TABLE);
    assert(a.root == b.root);
    var expected: bool[1024] = [false;1024]; var independent: bool[1024] = [false;1024];
    // Enough sorted rows to force leaf AND parent splits even with densely
    // packed right-edge leaves; retain the three-level tree assertion below.
    start(s, broker, first);
    for i in expected.len { assert(numeric_mutation(s, broker, a, i + 1, true) == 0); expected[i] = true; }
    finish(s, broker, first);
    var root: u8[4096] = [0;4096]; assert(gs_pager::read(s, broker, first, a.root, root) == 0);
    assert(gs_page::read_u16(root, 46) >= 2);
    start(s, broker, second); assert(numeric_mutation(s, broker, b, 8, true) == 0); independent[7] = true; finish(s, broker, second);
    assert(gs_pager::commit(s, broker, first) == 0); assert(gs_pager::commit(s, broker, second) == 0);
    no_private_leaks(s, broker, first); no_private_leaks(s, broker, second);
    assert(gs_pager::begin(s, broker, first) == 0); assert(gs_pager::savepoint(s, broker, first, 10) == 0);
    let outer = expected; let outer_root = a.root;
    for i in 96 { start(s, broker, first); assert(numeric_mutation(s, broker, a, i * 3 + 1, false) == 0); expected[i * 3] = false; finish(s, broker, first); }
    assert(gs_pager::savepoint(s, broker, first, 10) == 0); let inner = expected; let inner_root = a.root;
    var random: i64 = 17;
    for step in 160 {
        random = (random * 48271) % 2147483647; let index = random % expected.len;
        let original_root = a.root;
        start(s, broker, first); assert(numeric_mutation(s, broker, a, index + 1, !expected[index]) == 0);
        if step % 5 == 0 { assert(gs_pager::rollback_statement(s, broker, first) == 0); a.root = original_root; }
        else { finish(s, broker, first); expected[index] = !expected[index]; }
    }
    check_numeric(s, broker, a, expected); check_numeric(s, broker, b, independent);
    let allocated_frames = s.frames.len; let allocated_marks = s.marks.len;
    assert(gs_pager::rollback_to(s, broker, first, 10) == 0); expected = inner; a.root = inner_root;
    assert(s.frames.len == allocated_frames && s.marks.len == allocated_marks);
    check_numeric(s, broker, a, expected);
    // The named inner mark survives rollback; RELEASE removes only that match.
    assert(gs_pager::rollback_to(s, broker, first, 10) == 0); assert(gs_pager::release(s, broker, first, 10) == 0);
    assert(gs_pager::rollback_to(s, broker, first, 10) == 0); expected = outer; a.root = outer_root;
    check_numeric(s, broker, a, expected); assert(gs_pager::release(s, broker, first, 10) == 0);
    // Failure after real structural mutation restores its complete page image.
    let before_failure = a.root;
    start(s, broker, first); assert(numeric_mutation(s, broker, a, 1, false) == 0);
    assert(numeric_mutation(s, broker, a, 2, true) == gs_btree::CONSTRAINT);
    assert(gs_pager::rollback_statement(s, broker, first) == 0); a.root = before_failure; check_numeric(s, broker, a, expected);
    assert(gs_pager::savepoint(s, broker, first, 99) == 0);
    start(s, broker, first);
    for i in expected.len { assert(numeric_mutation(s, broker, a, i + 1, false) == 0); expected[i] = false; }
    finish(s, broker, first); check_numeric(s, broker, a, expected);
    assert(gs_pager::read(s, broker, first, a.root, root) == 0);
    assert(gs_page::read_u16(root, 4) == gs_page::LEAF && gs_page::read_u16(root, 44) == 0);
    assert(gs_pager::rollback_to(s, broker, first, 99) == 0); expected = outer; a.root = outer_root; check_numeric(s, broker, a, expected);
    assert(gs_pager::release(s, broker, first, 99) == 0);
    // Committed before-images remain unchanged while frozen final images differ.
    start(s, broker, first); assert(numeric_mutation(s, broker, a, 1, false) == 0); finish(s, broker, first); expected[0] = false;
    var before: u8[4096] = [0;4096]; assert(gs_pager::before_image(s, broker, first, 1, before) == 0);
    let sequence = gs_page::read_u64(before, 64); assert(gs_pager::freeze(s, broker, first) == 0);
    assert(gs_pager::begin_statement(s, broker, first) == gs_pager::MISUSE);
    var image: u8[4096] = [0;4096]; var after: u64 = 0; var images: i64 = 0;
    loop {
        let item = gs_pager::frozen_image(s, broker, first, after, image); assert(item.status == 0);
        if item.page_id == gs_page::NULL_PAGE { break; }
        assert(gs_page::validate_common_page(image, item.page_id, sequence + 1).status == 0);
        assert(gs_page::read_u64(image, 24) == (sequence + 1)); after = item.page_id + 1; images += 1;
    }
    assert(images >= 2); assert(gs_pager::before_image(s, broker, first, 1, image) == 0);
    for i in before.len { assert(before[i] == image[i]); }
    let frozen_frames = s.frames.len;
    assert(gs_pager::thaw(s, broker, first) == 0 && s.frames.len == frozen_frames);
    assert(gs_pager::state(s, broker, first).state.sequence == sequence);
    check_numeric(s, broker, a, expected);
    assert(gs_pager::freeze(s, broker, first) == 0);
    let borrowed = gs_pager::frozen_image(s, broker, first, 0, image);
    assert(borrowed.status == 0 && borrowed.page_id == 1);
    assert(gs_page::read_u64(image, 64) == (sequence + 1));
    assert(gs_pager::publish(s, broker, first) == 0); no_private_leaks(s, broker, first); check_numeric(s, broker, a, expected);
    let committed_root = a.root;
    // Repeated unprotected statements reuse superseded versions, not leak them.
    let capacity = s.databases[first].dirty_retained;
    assert(gs_pager::begin(s, broker, first) == 0);
    for i in 64 {
        start(s, broker, first); assert(numeric_mutation(s, broker, a, 8, false) == 0); assert(numeric_mutation(s, broker, a, 8, true) == 0); finish(s, broker, first);
    }
    assert(s.databases[first].dirty_retained == capacity);
    assert(gs_pager::rollback(s, broker, first) == 0); a.root = committed_root; no_private_leaks(s, broker, first); check_numeric(s, broker, a, expected);
    check_numeric(s, broker, b, independent);
}
fn overflow_and_freelist(s: gs_pager::Store&, broker: gs_memory::Broker&, db: i64) {
    assert(gs_pager::begin(s, broker, db) == 0); var tree = make_tree(s, broker, db, 44, gs_page::TREE_TABLE);
    var payload: u8[12000] = [0;12000]; for i in payload.len { payload[i] = (i % 251) as u8; }
    var cell: u8[1056] = [0;1056]; start(s, broker, db);
    let length, status = gs_btree::row_cell(s, broker, tree, 7, 1, payload, cell); assert(status == 0);
    assert(insert_cell(s, broker, tree, cell[..length]) == 0); finish(s, broker, db);
    var returned: u8[12000] = [0;12000]; let size, read = gs_btree::read_row(s, broker, tree, cell[..length], returned);
    assert(read == 0 && size == payload.len); for i in payload.len { assert(returned[i] == payload[i]); }
    let count = gs_pager::state(s, broker, db).state.page_count;
    assert(gs_pager::savepoint(s, broker, db, 1) == 0); start(s, broker, db);
    assert(erase_cell(s, broker, tree, cell[..length]) == 0); finish(s, broker, db);
    assert(gs_pager::state(s, broker, db).state.free_head != gs_page::NULL_PAGE);
    assert(gs_pager::rollback_to(s, broker, db, 1) == 0);
    let restored, restored_status = gs_btree::read_row(s, broker, tree, cell[..length], returned); assert(restored_status == 0 && restored == payload.len);
    assert(gs_pager::release(s, broker, db, 1) == 0);
    start(s, broker, db); assert(erase_cell(s, broker, tree, cell[..length]) == 0);
    let rebuilt, built = gs_btree::row_cell(s, broker, tree, 7, 1, payload, cell); assert(built == 0);
    assert(insert_cell(s, broker, tree, cell[..rebuilt]) == 0); finish(s, broker, db);
    assert(gs_pager::state(s, broker, db).state.page_count == count);
    assert(gs_pager::commit(s, broker, db) == 0); no_private_leaks(s, broker, db);
    // More than one free trunk, sorted entries, then complete allocation reuse.
    assert(gs_pager::begin(s, broker, db) == 0); var ids: u64[520] = [0;520]; var page: u8[4096] = [0;4096]; start(s, broker, db);
    for i in ids.len {
        let allocated = gs_pager::allocate(s, broker, db); assert(allocated.status == 0); ids[i] = allocated.page_id;
        for &byte in page { byte = 0; }
        let header = gs_page::Header { type_id: gs_page::LEAF, page_id: ids[i], owner_id: 80,
            sequence: gs_pager::state(s, broker, db).state.sequence, flags: gs_page::TREE_TABLE, lower: 64, upper: 4096 };
        gs_page::encode_common_header(page, header);
        assert(gs_pager::write(s, broker, db, ids[i], page) == 0);
    }
    for i in ids.len { assert(gs_pager::free_page(s, broker, db, ids[(i * 33) % ids.len]) == 0); }
    let high = gs_pager::state(s, broker, db).state.page_count; var seen: bool[520] = [false;520];
    for i in ids.len {
        let allocated = gs_pager::allocate(s, broker, db); assert(allocated.status == 0); var found = false;
        for j in ids.len { if allocated.page_id == ids[j] { assert(!seen[j]); seen[j] = true; found = true; break; } }
        assert(found);
    }
    assert(gs_pager::state(s, broker, db).state.page_count == high); assert(gs_pager::state(s, broker, db).state.free_head == gs_page::NULL_PAGE);
    assert(gs_pager::rollback_statement(s, broker, db) == 0); assert(gs_pager::rollback(s, broker, db) == 0); no_private_leaks(s, broker, db);
}
struct BulkFeed { scratch: u8[:], at: u64 = 0, duplicate: bool = false }
fn next_bulk(feed: BulkFeed&) -> gs_btree::BulkItem {
    if feed.at == 32 { return gs_btree::BulkItem { end: true }; }
    let key = if feed.at == 31 && feed.duplicate { 30 as u64 } else { feed.at };
    feed.at += 1;
    let length = index_cell(feed.scratch,key,key+1,1024,960);
    assert(length == 2000);
    return gs_btree::BulkItem { bytes: feed.scratch[..length] };
}
fn index_and_bulk(s: gs_pager::Store&, broker: gs_memory::Broker&, db: i64) {
    assert(gs_pager::begin(s, broker, db) == 0); var tree = make_tree(s, broker, db, 66, gs_page::TREE_INDEX);
    var cell: u8[2048] = [0;2048]; var out: u8[2048] = [0;2048]; start(s, broker, db);
    for i in 128 { let length = index_cell(cell, (i / 2) as u64, (i + 1) as u64, 1024, 960); assert(length == 2000); assert(insert_cell(s, broker, tree, cell[..length]) == 0); }
    finish(s, broker, db);
    let first = gs_btree::edge(s, broker, tree, false); assert(first.status == 0); var cursor = first.cursor;
    var small: u8[1999] = [255;1999];
    let incomplete = gs_btree::advance_current(s,broker,tree,cursor,false,small);
    assert(incomplete.status == gs_btree::LIMIT && incomplete.length == 2000);
    for byte in small { assert(byte == 255); }
    let retried = gs_btree::advance_current(s,broker,tree,cursor,false,out);
    assert(retried.status == 0 && gs_page::read_u64(out,4) == 2);
    let exact_bytes = index_cell(cell,0,2,1024,960);
    let short_lookup = gs_btree::lookup(s,broker,tree,cell[..exact_bytes],small);
    assert(short_lookup.status == gs_btree::LIMIT && short_lookup.length == exact_bytes);
    for byte in small { assert(byte == 255); }
    let exact_lookup = gs_btree::lookup(s,broker,tree,cell[..exact_bytes],out);
    assert(exact_lookup.status == 0 && exact_lookup.length == exact_bytes);
    for byte in exact_bytes { assert(out[byte] == cell[byte]); }
    let missing = index_cell(cell,0,991,1024,0);
    let missing_lookup = gs_btree::lookup(s,broker,tree,cell[..missing],small);
    assert(missing_lookup.status == gs_btree::NOT_FOUND && missing_lookup.length == 0);
    for byte in small { assert(byte == 255); }
    for i in 128 {
        let found = gs_btree::current(s, broker, tree, cursor, out); assert(found.status == 0 && found.length == 2000);
        assert(gs_page::read_u64(out, 4) == (i + 1) as u64);
        assert(gs_btree::advance(s, broker, tree, cursor, false) == (if i == 127 { gs_btree::NOT_FOUND } else { 0 }));
    }
    let saved_index_root = tree.root;
    assert(gs_pager::savepoint(s, broker, db, 1) == 0); start(s, broker, db);
    for i in 128 { let length = index_cell(cell, (i / 2) as u64, (i + 1) as u64, 1024, 0); assert(erase_cell(s, broker, tree, cell[..length]) == 0); }
    finish(s, broker, db); assert(gs_btree::edge(s, broker, tree, false).status == gs_btree::NOT_FOUND);
    assert(gs_pager::rollback_to(s, broker, db, 1) == 0); tree.root = saved_index_root;
    assert(gs_btree::edge(s, broker, tree, true).status == 0); assert(gs_pager::release(s, broker, db, 1) == 0);
    let seed = make_tree(s,broker,db,67,gs_page::TREE_INDEX);
    let before_build = gs_pager::state(s,broker,db);
    assert(before_build.status == 0 && gs_btree::edge(s,broker,seed,false).status == gs_btree::NOT_FOUND);
    // The final item duplicates the previous full key, after leaf pages have
    // been staged. Rollback must restore the seed and all allocation state.
    var feed = BulkFeed { scratch: cell, duplicate: true };
    start(s,broker,db);
    let rejected = gs_btree::bulk_build_stream(s,broker,seed,feed,next_bulk);
    assert(rejected.status == gs_btree::CONSTRAINT &&
        gs_pager::state(s,broker,db).state.page_count > before_build.state.page_count);
    assert(gs_pager::rollback_statement(s,broker,db) == 0);
    assert(gs_pager::state(s,broker,db).state.page_count == before_build.state.page_count);
    assert(gs_btree::edge(s,broker,seed,false).status == gs_btree::NOT_FOUND);
    feed.at = 0; feed.duplicate = false;
    start(s, broker, db); let bulk = gs_btree::bulk_build_stream(s,broker,seed,feed,next_bulk); assert(bulk.status == 0); finish(s, broker, db);
    let last = gs_btree::edge(s, broker, bulk.tree, true); assert(last.status == 0); cursor = last.cursor;
    for i in 32 {
        assert(gs_btree::current(s, broker, bulk.tree, cursor, out).status == 0); assert(gs_page::read_u64(out, 4) == (32 - i) as u64);
        assert(gs_btree::advance(s, broker, bulk.tree, cursor, true) == (if i == 31 { gs_btree::NOT_FOUND } else { 0 }));
    }
    // Mixed short/long separators exercise minimum growth during deletion.
    var variable = make_tree(s, broker, db, 68, gs_page::TREE_INDEX); start(s, broker, db);
    for i in 80 {
        let length = index_cell(cell, i as u64, (i + 1) as u64, if i % 2 == 0 { 16 } else { 1024 }, 900);
        assert(insert_cell(s, broker, variable, cell[..length]) == 0);
    }
    finish(s, broker, db); assert(gs_pager::savepoint(s, broker, db, 22) == 0); start(s, broker, db);
    let saved_variable_root = variable.root;
    for i in 40 {
        let length = index_cell(cell, (2 * i) as u64, (2 * i + 1) as u64, 16, 0);
        assert(erase_cell(s, broker, variable, cell[..length]) == 0);
    }
    finish(s, broker, db);
    for i in 40 {
        let length = index_cell(cell, (2 * i + 1) as u64, (2 * i + 2) as u64, 1024, 0);
        assert(gs_btree::lookup(s, broker, variable, cell[..length], out).status == 0);
    }
    assert(gs_pager::rollback_to(s, broker, db, 22) == 0); variable.root = saved_variable_root; assert(gs_pager::release(s, broker, db, 22) == 0);
    // Catalog keys use numeric ObjectIds, not signed row keys or byte ordering.
    var catalog = gs_btree::Tree { db: db, root: 2, owner: 1, kind: gs_page::TREE_CATALOG };
    start(s, broker, db); let length = numeric_cell(cell, 256, 8); assert(insert_cell(s, broker, catalog, cell[..length]) == 0); finish(s, broker, db);
    assert(gs_btree::lookup(s, broker, catalog, cell[..length], out).status == 0);
    assert(gs_pager::rollback(s, broker, db) == 0); no_private_leaks(s, broker, db);
}
fn exhausted_budget(s: gs_pager::Store&, broker: gs_memory::Broker&) {
    let db = new_database(s, broker, 1048576, 4 * gs_pager::FRAME_CHARGE);
    assert(gs_pager::begin(s, broker, db) == 0); var t = make_tree(s, broker, db, 16, gs_page::TREE_TABLE);
    assert(gs_pager::commit(s, broker, db) == 0); assert(gs_pager::begin(s, broker, db) == 0);
    let original_root = t.root;
    start(s, broker, db); var failed = false;
    for i in 64 {
        let status = numeric_mutation(s, broker, t, i + 1, true);
        if status != 0 { assert(status == gs_pager::LIMIT); failed = true; break; }
    }
    assert(failed); let frames = s.frames.len; let retained = s.databases[db].dirty_retained;
    assert(gs_pager::rollback_statement(s, broker, db) == 0);
    t.root = original_root;
    assert(s.frames.len == frames && s.databases[db].dirty_retained == retained);
    assert(gs_btree::edge(s, broker, t, false).status == gs_btree::NOT_FOUND);
    assert(gs_pager::rollback(s, broker, db) == 0); no_private_leaks(s, broker, db);
}
fn cursor_and_catalog_roots(s: gs_pager::Store&, broker: gs_memory::Broker&) {
    let db = new_database(s, broker,1048576,1048576);
    assert(gs_pager::begin(s, broker,db) == 0 && gs_pager::savepoint(s, broker,db,1) == 0);
    var tree = gs_btree::Tree { db: db, root: 2, owner: 1, kind: gs_page::TREE_CATALOG };
    var cell: u8[1056] = [0;1056]; var output: u8[1056] = [0;1056];
    start(s, broker,db);
    for i in 2 {
        let length = numeric_cell(cell,(16 + i) as u64,900);
        assert(insert_cell(s, broker,tree,cell[..length]) == 0);
    }
    let before_mutation = gs_btree::edge(s, broker,tree,false);
    assert(before_mutation.status == 0);
    for i in 2..8 {
        let length = numeric_cell(cell,(16 + i) as u64,900);
        assert(insert_cell(s, broker,tree,cell[..length]) == 0);
        assert(gs_pager::state(s, broker,db).state.catalog_root == tree.root);
    }
    assert(tree.root != 2);
    assert(gs_btree::current(s, broker,tree,before_mutation.cursor,output).status == gs_btree::MISUSE);
    var stale = before_mutation.cursor;
    assert(gs_btree::advance(s, broker,tree,stale,false) == gs_btree::MISUSE);
    assert(gs_btree::advance_current(s,broker,tree,stale,false,output).status == gs_btree::MISUSE);
    finish(s, broker,db);
    let saved_root = tree.root;
    assert(gs_pager::savepoint(s, broker,db,7) == 0);
    start(s, broker,db); let first_length = numeric_cell(cell,16,0);
    assert(erase_cell(s, broker,tree,cell[..first_length]) == 0); finish(s, broker,db);
    let before_rollback = gs_btree::edge(s, broker,tree,false);
    assert(before_rollback.status == 0);
    assert(gs_pager::rollback_to(s, broker,db,7) == 0);
    tree.root = gs_pager::state(s, broker,db).state.catalog_root;
    assert(tree.root == saved_root);
    assert(gs_btree::current(s, broker,tree,before_rollback.cursor,output).status == gs_btree::MISUSE);
    start(s, broker,db);
    for i in 8 {
        let length = numeric_cell(cell,(16 + i) as u64,0);
        assert(erase_cell(s, broker,tree,cell[..length]) == 0);
        assert(gs_pager::state(s, broker,db).state.catalog_root == tree.root);
    }
    assert(tree.root != saved_root && gs_btree::edge(s, broker,tree,false).status == gs_btree::NOT_FOUND);
    assert(gs_pager::rollback_statement(s, broker,db) == 0);
    tree.root = gs_pager::state(s, broker,db).state.catalog_root; assert(tree.root == saved_root);
    assert(gs_pager::rollback_to(s, broker,db,1) == 0);
    tree.root = gs_pager::state(s, broker,db).state.catalog_root;
    assert(tree.root == 2 && gs_btree::edge(s, broker,tree,false).status == gs_btree::NOT_FOUND);
    assert(gs_pager::rollback(s, broker,db) == 0); no_private_leaks(s, broker,db);
    s.databases[db].view_generation = gs_pager::MAX_U64 - 1;
    assert(gs_pager::begin(s, broker,db) == 0); start(s, broker,db);
    let length = numeric_cell(cell,16,0); assert(insert_cell(s, broker,tree,cell[..length]) == 0);
    assert(gs_btree::edge(s, broker,tree,false).status == gs_btree::LIMIT);
    assert(gs_pager::rollback_statement(s, broker,db) == 0 && gs_pager::rollback(s, broker,db) == 0);
    assert(s.databases[db].view_generation == gs_pager::MAX_U64);
}
fn corrupt_free_entries(s: gs_pager::Store&, broker: gs_memory::Broker&) {
    for scenario in 7 {
        let db = new_database(s, broker,1048576,1048576);
        assert(gs_pager::begin(s, broker,db) == 0);
        let a = make_tree(s, broker,db,16,gs_page::TREE_TABLE);
        let b = make_tree(s, broker,db,17,gs_page::TREE_TABLE);
        let c = make_tree(s, broker,db,18,gs_page::TREE_TABLE);
        let victim = make_tree(s, broker,db,19,gs_page::TREE_TABLE);
        start(s, broker,db);
        assert(gs_pager::free_page(s, broker,db,a.root) == 0);
        assert(gs_pager::free_page(s, broker,db,b.root) == 0);
        assert(gs_pager::free_page(s, broker,db,c.root) == 0); finish(s, broker,db);
        var trunk: u8[4096] = [0;4096]; var original: u8[4096] = [0;4096];
        var state: u8[4096] = [0;4096]; var after: u8[4096] = [0;4096];
        assert(gs_pager::read(s, broker,db,a.root,trunk) == 0);
        assert(gs_pager::read(s, broker,db,victim.root,original) == 0);
        assert(gs_pager::read(s, broker,db,1,state) == 0);
        if scenario == 0 { gs_page::write_u64(trunk,72,1); }
        if scenario == 1 { gs_page::write_u64(trunk,72,victim.root); }
        if scenario == 2 { gs_page::write_u64(trunk,72,gs_pager::state(s, broker,db).state.page_count); }
        if scenario == 3 { gs_page::write_u64(trunk,72,b.root); }
        if scenario == 4 { gs_page::write_u64(trunk,64,c.root); gs_page::write_u64(trunk,72,b.root); }
        if scenario == 5 { gs_page::write_u64(trunk,72,a.root); }
        if scenario == 6 { trunk[80] = 1; }
        assert(gs_page::seal_page(trunk) == 0);
        start(s, broker,db); assert(gs_pager::write(s, broker,db,a.root,trunk) == 0);
        let frames = s.frames.len;
        assert(gs_pager::allocate(s, broker,db).status == gs_pager::CORRUPT);
        assert(s.frames.len == frames);
        assert(gs_pager::read(s, broker,db,victim.root,after) == 0 && after == original);
        assert(gs_pager::read(s, broker,db,1,after) == 0 && after == state);
        assert(gs_pager::read(s, broker,db,a.root,after) == 0 && after == trunk);
        assert(gs_pager::rollback_statement(s, broker,db) == 0 && gs_pager::rollback(s, broker,db) == 0);
        no_private_leaks(s, broker,db);
    }
}
fn retained_reopen(broker: gs_memory::Broker&, receipts: gs_pager::Receipts&) {
    var store = gs_pager::Store {};
    let limits = gs_memory::Limits { total: gs_memory::MAX_LIMIT, private_db: 1048576, dirty: 1048576 };
    var owner = gs_memory::open(broker,limits); assert(owner.status == 0);
    let identity = gs_format::Identity { uuid: [71;16] }; let contract = gs_format::production_contract();
    var retained: u64 = 0; var frame_count: i64 = 0; var slot_count: i64 = 0;
    for iteration in 32 {
        if iteration != 0 { owner = gs_memory::open(broker,limits); assert(owner.status == 0); }
        let made = gs_pager::create(store,broker,owner.handle,identity,contract,1048576,1048576);
        assert(made.status == 0 && made.index == 0 && store.databases.len == 1);
        assert(gs_pager::state(store,broker,0).state.page_count == 3);
        var initial_catalog: u8[4096] = [0;4096]; assert(gs_pager::read(store,broker,0,2,initial_catalog) == 0);
        assert(gs_format::zero(initial_catalog[64..]));
        assert(gs_pager::begin(store,broker,0) == 0); let tree = make_tree(store,broker,0,16,gs_page::TREE_TABLE);
        if iteration == 0 {
            let before = gs_pager::state(store,broker,0);
            let limited = gs_work::Meter { remaining: 100 }; let polling = gs_polling::Native {}; let io = gs_native::IOBudget {};
            assert(gs_pager::set_operation(store,0,limited,polling,io) == 0);
            assert(gs_pager::commit(store,broker,0) == gs_pager::LIMIT);
            let failed = gs_pager::operation(store,0); assert(failed.work.status == gs_pager::LIMIT && failed.work.remaining == 0);
            let unlimited = gs_work::unlimited();
            assert(gs_pager::set_operation(store,0,unlimited,polling,io) == 0);
            let after = gs_pager::state(store,broker,0);
            assert(after.status == 0 && after.state.sequence == before.state.sequence && after.state.page_count == before.state.page_count);
            assert(store.databases[0].active && !store.databases[0].frozen);
        }
        assert(gs_pager::commit(store,broker,0) == 0);
        assert(gs_btree::node(store,broker,tree,tree.root).status == 0);
        assert(gs_pager::close(store,broker,0) == 0 && gs_memory::close(broker,owner.handle) == 0);
        if iteration == 0 { retained = broker.retained; frame_count = store.frames.len; slot_count = store.pages.len; }
        else { assert(broker.retained == retained && store.frames.len == frame_count && store.pages.len == slot_count); }
    }
    assert(gs_pager::retire(store,broker,receipts) == 0);
}

fn catalog_fixed_field(store: gs_pager::Store&, broker: gs_memory::Broker&) {
    let db = new_database(store,broker,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT);
    let tree = gs_btree::Tree { db: db, root: 2, owner: gs_page::SYSTEM_OWNER, kind: gs_page::TREE_CATALOG };
    var original: u8[6100] = [0;6100]; for i in original.len { original[i] = (i % 251) as u8; }
    var cell: u8[1056] = [0;1056]; var probe: u8[32] = [0;32];
    gs_page::write_u64(probe,0,16); gs_page::write_u64(probe,16,gs_page::NULL_PAGE); gs_page::write_u32(probe,24,1);
    assert(gs_pager::begin(store,broker,db) == 0); start(store,broker,db);
    let length,built = gs_btree::row_cell(store,broker,tree,16,1,original,cell); assert(built == 0);
    let inserted,root = gs_btree::insert(store,broker,tree,cell[..length]); assert(inserted == 0 && root == tree.root);
    finish(store,broker,db); assert(gs_pager::commit(store,broker,db) == 0);
    let before = gs_pager::state(store,broker,db).state;
    var expected: u8[6100] = original;
    var actual: u8[6100] = [0;6100];
    fn verify(wanted: const u8[:]) {
        let row = gs_btree::lookup(store,broker,tree,probe,cell); assert(row.status == 0);
        let bytes,status = gs_btree::read_row(store,broker,tree,cell[..row.length],actual);
        assert(status == 0 && bytes == wanted.len && actual[..] == wanted);
        let state = gs_pager::state(store,broker,db).state;
        assert(state.catalog_root == before.catalog_root && state.free_head == before.free_head &&
            state.page_count == before.page_count);
    }
    assert(gs_pager::begin(store,broker,db) == 0); start(store,broker,db);
    // Inline, a split at the inline boundary, a split between overflow
    // pages and an update wholly inside the second overflow page.
    for offset in [7,1020,5052,5600] {
        let old = gs_page::read_u64(expected,offset); let new = old ^ 18446744073709551615;
        assert(gs_btree::patch_catalog_u64(store,broker,tree,probe,16,1,expected.len,offset,old,new) == 0);
        gs_page::write_u64(expected,offset,new);
    }
    finish(store,broker,db); assert(gs_pager::commit(store,broker,db) == 0); verify(expected);

    assert(gs_pager::begin(store,broker,db) == 0); start(store,broker,db);
    let previous = gs_page::read_u64(expected,5052);
    // Only the old byte in the second physical page differs. Statement undo
    // must restore the first page as well as keeping the second unchanged.
    assert(gs_btree::patch_catalog_u64(store,broker,tree,probe,16,1,expected.len,5052,
        previous ^ (1 as u64 << 63),0) == gs_btree::CORRUPT);
    assert(gs_pager::rollback_statement(store,broker,db) == 0); verify(expected);
    assert(gs_pager::rollback(store,broker,db) == 0 && gs_pager::close(store,broker,db) == 0);
}

fn transactional_state(store: gs_pager::Store&, broker: gs_memory::Broker&) {
    let db = new_database(store,broker,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT);
    assert(bytes_of(store.databases[db..db + 1]).len as u64 <= gs_pager::DATABASE_CHARGE);
    assert(gs_pager::begin(store,broker,db) == 0);
    start(store,broker,db);
    var current = gs_format::State { application_version: 11 };
    assert(gs_pager::put_state(store,broker,db,current) == 0);
    assert(gs_pager::state(store,broker,db).state.application_version == 11);
    var wire: u8[4096] = [0;4096];
    current.application_version = 21;
    assert(gs_format::encode_state(wire,current) == 0 && gs_pager::write(store,broker,db,1,wire) == 0);
    assert(gs_pager::state(store,broker,db).state.application_version == 21);
    // Replacing a checked state in the *same* overlay frame must invalidate it
    // even when the generic common-page check accepts the raw sealed image.
    wire[256] = 1; assert(gs_page::seal_page(wire) == 0);
    assert(gs_pager::write(store,broker,db,1,wire) == 0);
    assert(gs_pager::state(store,broker,db).status == gs_pager::CORRUPT);
    assert(gs_pager::rollback_statement(store,broker,db) == 0);
    assert(gs_pager::state(store,broker,db).state.application_version == 0);

    start(store,broker,db);
    assert(gs_pager::put_state(store,broker,db,current) == 0); finish(store,broker,db);
    assert(gs_pager::savepoint(store,broker,db,1) == 0);
    start(store,broker,db); current.application_version = 22;
    assert(gs_pager::put_state(store,broker,db,current) == 0); finish(store,broker,db);
    assert(gs_pager::freeze(store,broker,db) == 0);
    assert(gs_pager::state(store,broker,db).state.sequence == 1);
    assert(gs_pager::thaw(store,broker,db) == 0);
    let thawed = gs_pager::state(store,broker,db);
    assert(thawed.status == 0 && thawed.state.sequence == 0 && thawed.state.application_version == 22);
    assert(gs_pager::rollback_to(store,broker,db,1) == 0);
    assert(gs_pager::state(store,broker,db).state.application_version == 21);
    assert(gs_pager::commit(store,broker,db) == 0);
    assert(gs_pager::before_image(store,broker,db,1,wire) == 0);
    let published = gs_format::decode_state(wire,12288);
    assert(published.status == 0 && published.state.sequence == 1 && published.state.application_version == 21);
    assert(gs_pager::close(store,broker,db) == 0);
}

fn fixture(broker: gs_memory::Broker&, receipts: gs_pager::Receipts&) {
    var store = gs_pager::Store {};
    let a = new_database(store, broker, gs_pager::MEMORY_DEFAULT, gs_pager::DIRTY_DEFAULT);
    let b = new_database(store, broker, gs_pager::MEMORY_DEFAULT, gs_pager::DIRTY_DEFAULT);
    model_transactions(store, broker, a, b); overflow_and_freelist(store, broker, b); index_and_bulk(store, broker, b); exhausted_budget(store, broker);
    cursor_and_catalog_roots(store, broker); corrupt_free_entries(store, broker);
    catalog_fixed_field(store,broker);
    transactional_state(store,broker);
    assert(gs_pager::retire(store,broker,receipts) == 0);
}
fn main() {
    var broker = gs_memory::Broker {};
    assert(gs_memory::init(broker,8101,0) == 0);
    var receipts = gs_pager::Receipts {};
    fixture(broker,receipts);
    assert(gs_pager::finish_after_scope(receipts,broker) == 0);
    var reused = gs_pager::Receipts {};
    retained_reopen(broker,reused);
    assert(gs_pager::finish_after_scope(reused,broker) == 0);
    print("private paged storage transaction and ordered-map scenarios passed");
}
