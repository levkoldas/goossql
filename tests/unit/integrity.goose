import goossql from "../../src";
import goossql.integrity_logical;
import integrity_fixture from "../fixtures";

struct Script { status: i32 = 0 }
fn poll(script: Script&) -> i32 { return script.status; }
fn check(pager: gs_pager::Store&, broker: gs_memory::Broker&, image: gs_integrity_fixture::Image,
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, external: gs_query_sort::Workspace,
    bitmap: bool = true, remaining: u64 = 18446744073709551615, poll_status: i32 = 0) -> gs_integrity::Result {
    var physical_lease = gs_host::Lease {}; var logical_lease = gs_host::Lease {};
    assert(gs_host::admit(broker,external.owner,gs_memory::METADATA,4194304,physical_lease).status == 0);
    assert(gs_host::admit(broker,external.owner,gs_memory::METADATA,4194304,logical_lease).status == 0);
    var result = gs_integrity::Result {};
    {
        var page: u8[4096] = [0;4096]; var other: u8[4096] = [0;4096]; var previous: u8[2048] = [0;2048];
        var stack: gs_integrity::Frame[64] = [gs_integrity::Frame {};64]; var marks: u8[512] = [0;512];
        var entries: gs_catalog::Entry[8] = [gs_catalog::Entry {};8]; var catalog_bytes: u8[8192] = [0;8192];
        var cache = gs_catalog::Cache { entries: entries, bytes: catalog_bytes };
        var physical = gs_integrity::Scratch { page: page, other: other, previous: previous, stack: stack,
            ownership: gs_integrity_ownership::State { bitmap: marks[..if bitmap { marks.len } else { 0 }] } };
        var bindings: gs_schema_compile::Binding[8] = [gs_schema_compile::Binding {};8];
        var columns: gs_integrity_logical::Column[8] = [gs_integrity_logical::Column {};8]; var ordinals: i64[8] = [0;8];
        var targets: gs_generated_row::Target[8] = [gs_generated_row::Target {};8]; var mapping: i64[8] = [0;8];
        var nodes: gs_generated_row::Node[8] = [gs_generated_row::Node {};8]; var order: i64[8] = [0;8];
        var defined: bool[64] = [false;64]; var cell: u8[2048] = [0;2048]; var found: u8[2048] = [0;2048];
        var row_bytes: u8[4096] = [0;4096]; var arena: u8[8192] = [0;8192]; var key: u8[1024] = [0;1024];
        var previous_key: u8[1024] = [0;1024]; var key_decode: u8[1024] = [0;1024]; var include_bytes: u8[2000] = [0;2000];
        var scratch = gs_integrity_logical::Scratch { bindings: bindings, columns: columns, ordinals: ordinals, targets: targets,
            mapping: mapping, nodes: nodes, order: order, defined: defined, cell: cell, found: found, row_bytes: row_bytes,
            arena: arena, key: key, previous_key: previous_key, key_decode: key_decode, include_bytes: include_bytes };
        var defaults: gs_value::Value[8] = [gs_value::Value {};8]; var row: gs_value::Value[8] = [gs_value::Value {};8];
        var registers: gs_value::Value[64] = [gs_value::Value {};64]; var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32];
        var included: gs_value::Value[8] = [gs_value::Value {};8]; let json: gs_json::Budget? = null;
        var comparison = gs_integrity_logical::Comparison {}; var meter = gs_work::Meter { remaining: remaining }; var script = Script { status: poll_status };
        result = gs_integrity_logical::full(pager,broker,image.db,gs_format::production_contract(),physical_lease,logical_lease,cache,physical,
            scratch,defaults,row,registers,terms,included,programs,accounting,json,external,comparison,meter,script,poll);
        assert(result.cleanup_status == 0 && comparison.input.runtime == 0 && comparison.sorted.runtime == 0);
        assert(physical.ownership.input.runtime == 0 && physical.ownership.sorted.runtime == 0);
        assert(result.finding.detail_bytes <= 96);
    }
    assert(gs_host::release(broker,logical_lease) == 0); assert(gs_host::release(broker,physical_lease) == 0);
    return result;
}
fn scenarios(pager: gs_pager::Store&, broker: gs_memory::Broker&, image: gs_integrity_fixture::Image,
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, external: gs_query_sort::Workspace) {
    let clean = check(pager,broker,image,programs,accounting,external);
    assert(clean.status == 0 && clean.rows_checked == 160 && clean.index_entries == 80);
    let sorted = check(pager,broker,image,programs,accounting,external,false);
    assert(sorted.status == 0 && sorted.rows_checked == 160 && sorted.index_entries == 80);
    let limited = check(pager,broker,image,programs,accounting,external,true,1); assert(limited.status == gs_work::LIMIT);
    let cancelled = check(pager,broker,image,programs,accounting,external,true,18446744073709551615,gs_work::CANCELLED);
    assert(cancelled.status == gs_work::CANCELLED);
    let fault = check(pager,broker,image,programs,accounting,external,true,18446744073709551615,1012); assert(fault.status == 1012);
    pager.databases[image.db].work = gs_work::unlimited();
    let first = gs_btree::edge(pager,broker,image.table,false); assert(first.status == 0);
    let leaf = first.cursor.leaf; let frame = gs_integrity_fixture::frame(pager,image.db,leaf);
    var saved: u8[4096] = [0;4096]; saved[..].move_from(pager.frames[frame].bytes[..]);
    pager.frames[frame].bytes[100] ^= 1;
    let crc = check(pager,broker,image,programs,accounting,external); assert(crc.status == gs_page::CORRUPT && crc.finding.code == gs_integrity::HEADER);
    pager.frames[frame].bytes[..].move_from(saved[..]);
    gs_page::write_u64(pager.frames[frame].bytes,56,gs_page::NULL_PAGE); gs_page::seal_page(pager.frames[frame].bytes);
    let sibling = check(pager,broker,image,programs,accounting,external); assert(sibling.status == gs_page::CORRUPT && sibling.finding.code == gs_integrity::SIBLING);
    pager.frames[frame].bytes[..].move_from(saved[..]);
    gs_page::write_u64(pager.frames[frame].bytes,16,17); gs_page::seal_page(pager.frames[frame].bytes);
    let owner = check(pager,broker,image,programs,accounting,external); assert(owner.status == gs_page::CORRUPT && owner.finding.code == gs_integrity::TREE);
    pager.frames[frame].bytes[..].move_from(saved[..]);
    let h = gs_tree_page::checked_page(saved).header; assert(h.item_count >= 2);
    let one = gs_tree_page::slot_at(saved,0); let two = gs_tree_page::slot_at(saved,1);
    let overflow = gs_page::read_u64(saved,one.offset + 16);
    gs_page::write_u64(pager.frames[frame].bytes,two.offset + 16,overflow); gs_page::seal_page(pager.frames[frame].bytes);
    let alias = check(pager,broker,image,programs,accounting,external); assert(alias.status == gs_page::CORRUPT && alias.finding.code == gs_integrity::OWNERSHIP);
    pager.frames[frame].bytes[..].move_from(saved[..]);
    let overflow_frame = gs_integrity_fixture::frame(pager,image.db,overflow); var overflow_saved: u8[4096] = [0;4096]; overflow_saved[..].move_from(pager.frames[overflow_frame].bytes[..]);
    // Extend a short payload by one already-zero byte: valid padding, invalid
    // length for the row. This must reach the chain-level diagnostic.
    let used = gs_page::read_u16(overflow_saved,44); assert(used < 4032);
    gs_page::write_u16(pager.frames[overflow_frame].bytes,44,used + 1); gs_page::seal_page(pager.frames[overflow_frame].bytes);
    let overflow_bad = check(pager,broker,image,programs,accounting,external); assert(overflow_bad.status == gs_page::CORRUPT && overflow_bad.finding.code == gs_integrity::OVERFLOW);
    pager.frames[overflow_frame].bytes[..].move_from(overflow_saved[..]);
    gs_page::write_u64(pager.frames[overflow_frame].bytes,48,leaf); gs_page::seal_page(pager.frames[overflow_frame].bytes);
    let chain = check(pager,broker,image,programs,accounting,external); assert(chain.status == gs_page::CORRUPT);
    pager.frames[overflow_frame].bytes[..].move_from(overflow_saved[..]);
    let root_frame = gs_integrity_fixture::frame(pager,image.db,image.table.root); var root_saved: u8[4096] = [0;4096]; root_saved[..].move_from(pager.frames[root_frame].bytes[..]);
    assert(gs_page::read_u16(root_saved,4) == gs_page::INTERNAL); let separator = gs_tree_page::slot_at(root_saved,0);
    gs_page::write_u64(pager.frames[root_frame].bytes,separator.offset + 12,gs_page::read_u64(root_saved,separator.offset + 12) + 1); gs_page::seal_page(pager.frames[root_frame].bytes);
    let separation = check(pager,broker,image,programs,accounting,external); assert(separation.status == gs_page::CORRUPT && separation.finding.code == gs_integrity::SEPARATOR);
    pager.frames[root_frame].bytes[..].move_from(root_saved[..]);
    let free_head = pager.databases[image.db].committed_state.free_head; let free_frame = gs_integrity_fixture::frame(pager,image.db,free_head);
    var free_saved: u8[4096] = [0;4096]; free_saved[..].move_from(pager.frames[free_frame].bytes[..]); assert(gs_page::read_u16(free_saved,44) > 0);
    gs_page::write_u64(pager.frames[free_frame].bytes,64,leaf); gs_page::seal_page(pager.frames[free_frame].bytes);
    let free_alias = check(pager,broker,image,programs,accounting,external); assert(free_alias.status == gs_page::CORRUPT && free_alias.finding.code == gs_integrity::OWNERSHIP);
    pager.frames[free_frame].bytes[..].move_from(free_saved[..]);
    gs_page::write_u64(pager.frames[free_frame].bytes,48,free_head); gs_page::seal_page(pager.frames[free_frame].bytes);
    let free_cycle = check(pager,broker,image,programs,accounting,external); assert(free_cycle.status == gs_page::CORRUPT);
    pager.frames[free_frame].bytes[..].move_from(free_saved[..]);
    gs_page::write_u16(pager.frames[free_frame].bytes,44,0); for i in 64..4096 { pager.frames[free_frame].bytes[i] = 0; } gs_page::seal_page(pager.frames[free_frame].bytes);
    let orphan = check(pager,broker,image,programs,accounting,external); assert(orphan.status == gs_page::CORRUPT && orphan.finding.code == gs_integrity::OWNERSHIP);
    pager.frames[free_frame].bytes[..].move_from(free_saved[..]);
    pager.databases[image.db].work = gs_work::unlimited(); let index_first = gs_btree::edge(pager,broker,image.index,false); assert(index_first.status == 0);
    let index_frame = gs_integrity_fixture::frame(pager,image.db,index_first.cursor.leaf); var index_saved: u8[4096] = [0;4096]; index_saved[..].move_from(pager.frames[index_frame].bytes[..]);
    let ih = gs_tree_page::checked_page(index_saved).header; let last = gs_tree_page::slot_at(index_saved,ih.item_count - 1); var repack: u8[4096] = [0;4096];
    assert(gs_tree_page::remove(pager.frames[index_frame].bytes,repack,ih.item_count - 1) == 0);
    let missing = check(pager,broker,image,programs,accounting,external); assert(missing.status == gs_page::CORRUPT && missing.finding.code == gs_integrity::INDEX);
    pager.frames[index_frame].bytes[..].move_from(index_saved[..]);
    pager.frames[index_frame].bytes[last.offset + 24] += 1; gs_page::seal_page(pager.frames[index_frame].bytes);
    let expression = check(pager,broker,image,programs,accounting,external); assert(expression.status == gs_page::CORRUPT && expression.finding.code == gs_integrity::INDEX);
    pager.frames[index_frame].bytes[..].move_from(index_saved[..]);
    pager.frames[index_frame].bytes[last.offset + last.length - 1] ^= 1; gs_page::seal_page(pager.frames[index_frame].bytes);
    let include = check(pager,broker,image,programs,accounting,external); assert(include.status == gs_page::CORRUPT && include.finding.code == gs_integrity::INDEX);
    pager.frames[index_frame].bytes[..].move_from(index_saved[..]);
    let first_slot = gs_tree_page::slot_at(index_saved,0); var duplicate: u8[2048] = [0;2048]; duplicate[..first_slot.length].move_from(index_saved[first_slot.offset..first_slot.offset + first_slot.length]);
    gs_page::write_u64(duplicate,4,999); assert(gs_tree_page::insert(pager.frames[index_frame].bytes,repack,duplicate[..first_slot.length],1) == 0);
    let unique = check(pager,broker,image,programs,accounting,external); assert(unique.status == gs_page::CORRUPT && unique.finding.code == gs_integrity::INDEX);
    pager.frames[index_frame].bytes[..].move_from(index_saved[..]);
    pager.databases[image.db].work = gs_work::unlimited(); let index_last = gs_btree::edge(pager,broker,image.index,true); assert(index_last.status == 0);
    let tail_frame = gs_integrity_fixture::frame(pager,image.db,index_last.cursor.leaf); var tail_saved: u8[4096] = [0;4096]; tail_saved[..].move_from(pager.frames[tail_frame].bytes[..]);
    let tail_header = gs_tree_page::checked_page(tail_saved).header; let excluded_length = gs_integrity_fixture::index_cell(duplicate,1,-1);
    assert(gs_tree_page::insert(pager.frames[tail_frame].bytes,repack,duplicate[..excluded_length],tail_header.item_count) == 0);
    let extra = check(pager,broker,image,programs,accounting,external); assert(extra.status == gs_page::CORRUPT && extra.finding.code == gs_integrity::INDEX);
    pager.frames[tail_frame].bytes[..].move_from(tail_saved[..]);
    let catalog_frame = gs_integrity_fixture::frame(pager,image.db,pager.databases[image.db].committed_state.catalog_root);
    var catalog_saved: u8[4096] = [0;4096]; catalog_saved[..].move_from(pager.frames[catalog_frame].bytes[..]);
    let table_slot = gs_tree_page::slot_at(catalog_saved,0); let table_payload = catalog_saved[table_slot.offset + 32..table_slot.offset + table_slot.length];
    let table_record = gs_catalog::decode(table_payload); assert(table_record.status == 0 && table_record.id == 16);
    let next_id = gs_catalog::field(table_record,101);
    gs_page::write_u64(pager.frames[catalog_frame].bytes,table_slot.offset + 32 + next_id.offset,1); gs_page::seal_page(pager.frames[catalog_frame].bytes);
    let monotonic = check(pager,broker,image,programs,accounting,external); assert(monotonic.status == gs_page::CORRUPT && monotonic.finding.code == gs_integrity::ROW);
    pager.frames[catalog_frame].bytes[..].move_from(catalog_saved[..]);
    let final = check(pager,broker,image,programs,accounting,external); assert(final.status == 0);
    let live = gs_memory::runtime_live(broker); let retained = broker.retained;
    for repeat in 8 { assert(check(pager,broker,image,programs,accounting,external).status == 0); assert(gs_memory::runtime_live(broker) == live && broker.retained == retained && broker.pending == 0); }
}
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,3601,0) == 0);
    var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var pager_receipts = gs_pager::Receipts {}; var program_accounting = gs_schema_program::Accounting {}; var temporary_accounting = gs_temporary::RunAccounting {};
    {
        var pager = gs_pager::Store {}; var programs = gs_schema_program::Pool {}; assert(gs_schema_program::init(programs,program_accounting,broker,owner,3602) == 0);
        var slab = gs_slab::Pool {}; assert(gs_slab::init(slab,broker,3603) == 0); var rows = gs_query_rows::Pool {}; var sorter = gs_query_sort::Cursor {};
        var temporary_pool = gs_temporary::RunPool {}; assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,broker,owner,3604) == 0);
        var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,broker,owner); assert(temporary_lease.status == 0);
        let run: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
        var tracker = gs_native_budget::Tracker {}; var quota = gs_temporary::Quota {}; assert(gs_temporary::init_quota(broker,owner,quota,3605,0) == 0);
        var io = gs_native::IOBudget {};
        let external = gs_query_sort::Workspace { slab: slab, tracker: tracker, run: run, quota: quota, rows: rows, sorter: sorter,
            io: io, owner: owner, runtime: 3606, invocation: 1, options: gs_query_sort::Options { memory_bytes: 262144, hard_row_bytes: 4096 } };
        let image = gs_integrity_fixture::create(pager,broker,owner,160); scenarios(pager,broker,image,programs,program_accounting,external);
        assert(!run.active && quota.used == 0); assert(gs_temporary::release_run(temporary_pool,broker,temporary_lease.handle) == 0);
        assert(gs_temporary::close_quota(broker,owner,quota) == 0); assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,broker) == 0);
        assert(gs_schema_program::retire(programs,program_accounting,broker) == 0); assert(gs_pager::retire(pager,broker,pager_receipts) == 0);
    }
    assert(gs_pager::finish_after_scope(pager_receipts,broker) == 0); assert(gs_schema_program::finish_after_scope(program_accounting,broker) == 0);
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,broker) == 0); assert(gs_memory::runtime_live(broker) == 0 && broker.pending == 0);
    assert(gs_memory::close(broker,owner) == 0); print("integrity physical, VM logical, ownership and bounded cleanup scenarios passed");
}
