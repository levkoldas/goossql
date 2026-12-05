import goossql from "../../src";
import goossql.table_schema_pool;
import analyze_fixture from "../fixtures";

// Catalog backing and flat pools share the outer lifetime. The prepare call's
// parser/plan/temporary descriptor wrappers have gone before consume reads rows.
struct Interrupt { pool: gs_table_schema_pool::Pool&, observed: bool = false }
fn stop_after_install(c: Interrupt&) -> i32 {
    for i in c.pool.slots.len {
        if !c.pool.slots[i].active { continue; }
        for descriptor in gs_vector_pool::items(c.pool.contexts[i].descriptors) {
            if descriptor.ready { c.observed = true; return gs_work::CANCELLED; }
        }
    }
    return 0;
}
fn active(programs: const gs_schema_program::Pool&) -> i64 {
    var count: i64 = 0; for slot in programs.slots { if slot.active { count += 1; } } return count;
}
fn second_table(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64) {
    assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
    let made = gs_btree::create(pager,broker,db,19,gs_page::TREE_TABLE); assert(made.status == 0);
    var original: u8[4096] = [0;4096]; let length = gs_integrity_fixture::table_record(original,made.tree.root,0);
    let old = gs_catalog::decode(original[..length]); assert(old.status == 0);
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var payload: u8[4096] = [0;4096]; var used: i64 = 0;
    let tags = [1 as u16,2,3,4,5,100,101,102,103,104,105];
    for i in tags.len {
        if tags[i] == 1 { gs_integrity_fixture::put(fields,i,payload,used,tags[i],"other"); }
        else if tags[i] == 2 { gs_integrity_fixture::number(fields,i,payload,used,tags[i],4); }
        else if tags[i] == 4 { gs_integrity_fixture::put(fields,i,payload,used,tags[i],"CREATE TABLE other(a BIGINT,b TEXT,c DOUBLE,d BOOLEAN,e BLOB)"); }
        else { gs_integrity_fixture::put(fields,i,payload,used,tags[i],gs_catalog::data(original[..length],old,tags[i])); }
    }
    var encoded: u8[4096] = [0;4096]; let record = gs_catalog::encode(gs_catalog::TABLE,19,fields,payload[..used],encoded); assert(record.status == 0);
    let opened = gs_catalog::tree(pager,broker,db); assert(opened.status == 0); var catalog = opened.tree;
    var cell: u8[8192] = [0;8192]; let size, status = gs_btree::row_cell(pager,broker,catalog,19,gs_catalog::TABLE as u32,encoded[..record.bytes],cell);
    assert(status == 0); gs_integrity_fixture::insert(pager,broker,catalog,cell[..size]);
    var state = gs_pager::state(pager,broker,db); assert(state.status == 0); state.state.catalog_root = catalog.root; state.state.next_object_id = 20;
    assert(gs_pager::put_state(pager,broker,db,state.state) == 0);
    assert(gs_pager::commit_statement(pager,broker,db) == 0 && gs_pager::commit(pager,broker,db) == 0);
}
fn consume(pager: gs_pager::Store&, broker: gs_memory::Broker&, programs: gs_schema_program::Pool&,
    table: const gs_table_schema::Descriptor&) {
    var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
    assert(table.ready && table.object == 16 && table.storage.bindings.len == 7 && table.storage.targets.len == 1);
    let first = gs_integrity_io::edge(pager,broker,table.tree,false,meter,pure,gs_work::uninterrupted); assert(first.status == 0);
    var cell: u8[8192] = [0;8192]; var payload: u8[8192] = [0;8192];
    let found = gs_integrity_io::current(pager,broker,table.tree,first.cursor,cell,meter,pure,gs_work::uninterrupted); assert(found.status == 0);
    let cell_header = gs_btree::probe_header(table.tree);
    let header = gs_tree_page::decode_cell(cell[..found.length],cell_header); assert(header.status == 0 && header.layout_version == 1);
    let size, read = gs_integrity_io::read_row(pager,broker,table.tree,cell[..found.length],payload,meter,pure,gs_work::uninterrupted); assert(read == 0);
    let index = gs_table_schema::layout(table,header.layout_version,meter,pure,gs_work::uninterrupted); assert(index >= 0);
    let physical = table.storage.layouts[index];
    let layout = gs_row_layout::Layout { version: physical.version, stored_fields: physical.fields, bindings: table.storage.bindings,
        defaults: table.storage.defaults, ordinals: table.storage.ordinals[physical.start..physical.start + table.storage.bindings.len] };
    var row: gs_value::Value[7] = [gs_value::Value {};7];
    assert(gs_row_layout::decode_metered(layout,payload[..size],row,meter,pure,gs_work::uninterrupted).status == 0);
    assert(!row[0].is_null && row[0].integer == 1 && row[5].is_null && !row[6].is_null && row[6].integer == 7);
    var registers: gs_value::Value[64] = [gs_value::Value {};64]; var defined: bool[64] = [false;64]; var arena: u8[8192] = [0;8192];
    let json: gs_json::Budget? = null; let clock = gs_builtin::StatementClock {};
    assert(gs_generated_row::evaluate_metered(programs,broker,table.storage.targets,table.storage.order,row,registers,defined,arena,json,clock,meter,pure,gs_work::uninterrupted).status == 0);
    assert(!row[5].is_null && row[5].integer == -1 && row[6].integer == 7);
    for i in table.storage.bindings.len { assert(table.storage.bindings[i].column_id == (i + 1) as u64); }
}
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9960,0) == 0);
    var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var metadata = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,4194304,metadata).status == 0);
    var receipts = gs_table_schema_pool::Accounting {}; var program_receipts = gs_schema_program::Accounting {}; var pager_receipts = gs_pager::Receipts {};
    {
        var pager = gs_pager::Store {}; let db = gs_analyze_fixture::create(pager,broker,owner,2); second_table(pager,broker,db);
        var entries: gs_catalog::Entry[16] = [gs_catalog::Entry {};16]; var bytes: u8[131072] = [0;131072];
        var cache = gs_catalog::Cache { entries: entries, bytes: bytes }; var session = gs_catalog::Session {};
        var pure = gs_work::Pure {}; assert(gs_catalog::open(pager,broker,db,session,cache,pure,gs_analyze_fixture::verify_schema) == 0);
        let schema = gs_catalog::view(cache);
        var programs = gs_schema_program::Pool {}; var pool = gs_table_schema_pool::Pool {};
        assert(gs_schema_program::init(programs,program_receipts,broker,owner,9961) == 0 && gs_table_schema_pool::init(pool,receipts,broker,owner,9962) == 0);
        var meter = gs_work::unlimited(); var handle = gs_table_schema_pool::Handle {};
        {
            // Neither this temporary ID array nor a compiler AST is retained.
            let objects = [16 as u64,19];
            let prepared = gs_table_schema_pool::prepare_metered(pool,receipts,broker,owner,schema,db,session.schema_epoch,objects,pager,programs,program_receipts,meter,pure,gs_work::uninterrupted);
            assert(prepared.status == 0 && prepared.cleanup_status == 0); handle = prepared.handle;
        }
        assert(active(programs) == 1 && gs_table_schema_pool::retire(pool,receipts,broker) == gs_memory::BUSY);
        {
            var view = gs_table_schema_pool::empty(pool); assert(gs_table_schema_pool::view(pool,broker,handle,view) == 0 && view.descriptors.len == 2);
            assert(view.descriptors[1].object == 19 && view.descriptors[1].storage.bindings.len == 5 && view.descriptors[1].storage.targets.len == 0);
            consume(pager,broker,programs,view.descriptors[0]);
            var wrong = handle; wrong.owner.generation += 1;
            assert(gs_table_schema_pool::view(pool,broker,wrong,view) == gs_memory::MISUSE);
        }
        var simultaneous = gs_table_schema_pool::prepare_metered(pool,receipts,broker,owner,schema,db,session.schema_epoch,[16 as u64],pager,programs,program_receipts,meter,pure,gs_work::uninterrupted);
        assert(simultaneous.status == 0 && active(programs) == 2);
        assert(gs_table_schema_pool::release(pool,programs,broker,simultaneous.handle) == 0 && active(programs) == 1);
        let stale = handle; assert(gs_table_schema_pool::release(pool,programs,broker,handle) == 0 && active(programs) == 0);
        var empty = gs_table_schema_pool::empty(pool); assert(gs_table_schema_pool::view(pool,broker,stale,empty) == gs_memory::MISUSE);
        var warmed: i64 = 0;
        for attempt in 5 {
            var result = gs_table_schema_pool::prepare_metered(pool,receipts,broker,owner,schema,db,session.schema_epoch,[16 as u64,19],pager,programs,program_receipts,meter,pure,gs_work::uninterrupted);
            assert(result.status == 0 && result.handle.generation != stale.generation);
            {
                var view = gs_table_schema_pool::empty(pool); assert(gs_table_schema_pool::view(pool,broker,result.handle,view) == 0);
                consume(pager,broker,programs,view.descriptors[0]);
            }
            assert(gs_table_schema_pool::release(pool,programs,broker,result.handle) == 0 && active(programs) == 0);
            let retained = pool.descriptors_index.entries.len + pool.bindings_index.entries.len + pool.defaults_index.entries.len +
                pool.columns_index.entries.len + pool.layouts_index.entries.len + pool.ordinals_index.entries.len + pool.targets_index.entries.len + pool.order_index.entries.len + pool.slots.len;
            if attempt == 0 { warmed = retained; } else { assert(retained == warmed); }
        }
        var interrupted = Interrupt { pool: pool }; var cancelled = gs_work::Meter { remaining: 1000000, interval: 1 };
        let failure = gs_table_schema_pool::prepare_metered(pool,receipts,broker,owner,schema,db,session.schema_epoch,[16 as u64,19],pager,programs,program_receipts,cancelled,interrupted,stop_after_install);
        assert(interrupted.observed && failure.status == gs_work::CANCELLED && failure.cleanup_status == 0 && failure.handle.pool == 0 && active(programs) == 0);
        let missing = gs_table_schema_pool::prepare_metered(pool,receipts,broker,owner,schema,db,session.schema_epoch,[999 as u64],pager,programs,program_receipts,meter,pure,gs_work::uninterrupted);
        assert(missing.status == gs_catalog::NAME && missing.handle.pool == 0);
        var exhausted = gs_work::Meter { remaining: 0 };
        let denied = gs_table_schema_pool::prepare_metered(pool,receipts,broker,owner,schema,db,session.schema_epoch,[16 as u64],pager,programs,program_receipts,exhausted,pure,gs_work::uninterrupted);
        assert(denied.status == gs_work::LIMIT && denied.handle.pool == 0 && active(programs) == 0);
        assert(gs_table_schema_pool::retire(pool,receipts,broker) == 0 && gs_schema_program::retire(programs,program_receipts,broker) == 0);
        assert(gs_pager::close(pager,broker,db) == 0 && gs_pager::retire(pager,broker,pager_receipts) == 0);
    }
    assert(gs_table_schema_pool::finish_after_scope(receipts,broker) == 0 && gs_schema_program::finish_after_scope(program_receipts,broker) == 0 && gs_pager::finish_after_scope(pager_receipts,broker) == 0);
    assert(gs_host::release(broker,metadata) == 0);
    let counters = broker.accounts[owner.index].counters[gs_memory::METADATA];
    assert(counters.live == 0 && counters.retained == broker.accounts[owner.index].metadata_floor);
    assert(gs_memory::close(broker,owner) == 0);
    print("pooled catalog descriptors retain default/layout/virtual state, reject stale views and clean failed prepares");
}
