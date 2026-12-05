import goossql from "../../src";
import goossql.compaction;
import goossql.integrity_logical;
import goossql.integrity_backup;
import goossql.budget_io;
import .backup_fixture;
import .integrity_fixture;
namespace gs_compaction_fixture;

const BIGINT: gs_value::Type = gs_value::Type {};
const TABLE_SQL = "CREATE TABLE \"t\" (\"a\" BIGINT CONSTRAINT \"nn\" NOT NULL, \"b\" TEXT, \"c\" DOUBLE, \"d\" BOOLEAN, \"e\" BLOB, \"g\" BIGINT GENERATED ALWAYS AS ((-\"a\")) STORED)";
fn table_record(output: u8[:], root: u64, count: u64) -> i64 {
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var pool: u8[8192] = [0;8192]; var used: i64 = 0;
    gs_integrity_fixture::put(fields,0,pool,used,1,"t"); gs_integrity_fixture::number(fields,1,pool,used,2,1);
    gs_integrity_fixture::number(fields,2,pool,used,3,1,4);
    gs_integrity_fixture::put(fields,3,pool,used,4,TABLE_SQL);
    let empty: u8[4] = [0;4]; gs_integrity_fixture::put(fields,4,pool,used,5,empty);
    gs_integrity_fixture::number(fields,5,pool,used,100,root); gs_integrity_fixture::number(fields,6,pool,used,101,count * 3 + 11);
    gs_integrity_fixture::number(fields,7,pool,used,102,2,4);
    var columns: u8[2048] = [0;2048]; gs_page::write_u32(columns,0,6); var offset: i64 = 4;
    var generated: u8[512] = [0;512]; let generated_length = gs_integrity_fixture::expression(generated,1,true);
    for i in 6 {
        let name: u8 = if i == 5 { 'g' } else { ('a' + i) as u8 };
        let size = 37 + (if i == 5 { generated_length } else { 0 });
        gs_page::write_u32(columns,offset,size as u32); offset += 4; gs_page::write_u64(columns,offset,(i + 1) as u64);
        assert(gs_value::encode_type(if i == 5 { BIGINT } else { gs_integrity_fixture::TYPES[i] },columns[offset + 12..offset + 20]) == 0);
        gs_page::write_u32(columns,offset + 20,1); columns[offset + 24] = name;
        if i == 5 { columns[offset + 29] = 1; gs_page::write_u32(columns,offset + 33,generated_length as u32);
            columns[offset + 37..offset + 37 + generated_length].move_from(generated[..generated_length]); }
        offset += size;
    }
    gs_integrity_fixture::put(fields,8,pool,used,103,columns[..offset]);
    var layouts: u8[124] = [0;124]; gs_page::write_u32(layouts,0,2);
    for i in 2 { let at = 4 + 60 * i; gs_page::write_u32(layouts,at,56); gs_page::write_u32(layouts,at + 4,(i + 1) as u32);
        gs_page::write_u16(layouts,at + 8,6); for c in 6 { gs_page::write_u64(layouts,at + 12 + 8 * c,(c + 1) as u64); } }
    gs_integrity_fixture::put(fields,9,pool,used,104,layouts);
    var constraints: u8[12] = [0;12]; gs_page::write_u32(constraints,0,1); gs_page::write_u64(constraints,4,18);
    gs_integrity_fixture::put(fields,10,pool,used,105,constraints);
    let encoded = gs_catalog::encode(gs_catalog::TABLE,16,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn constraint_record(output: u8[:]) -> i64 {
    var fields: gs_catalog::Field[9] = [gs_catalog::Field {};9]; var pool: u8[1024] = [0;1024]; var used: i64 = 0;
    gs_integrity_fixture::put(fields,0,pool,used,1,"nn"); gs_integrity_fixture::number(fields,1,pool,used,2,3);
    gs_integrity_fixture::number(fields,2,pool,used,3,1,4); gs_integrity_fixture::put(fields,3,pool,used,4,TABLE_SQL);
    var deps: u8[60] = [0;60]; gs_page::write_u32(deps,0,2);
    for i in 2 { let at = 4 + 28 * i; gs_page::write_u32(deps,at,24); gs_page::write_u64(deps,at + 4,16);
        gs_page::write_u64(deps,at + 12,if i == 0 { gs_page::NULL_PAGE } else { 1 });
        gs_page::write_u32(deps,at + 20,if i == 0 { gs_catalog::STRUCTURAL } else { gs_catalog::READ | gs_catalog::STRUCTURAL }); }
    gs_integrity_fixture::put(fields,4,pool,used,5,deps); gs_integrity_fixture::number(fields,5,pool,used,120,1,2);
    gs_integrity_fixture::number(fields,6,pool,used,121,16);
    var columns: u8[12] = [0;12]; gs_page::write_u32(columns,0,1); gs_page::write_u64(columns,4,1);
    gs_integrity_fixture::put(fields,7,pool,used,122,columns); let empty: u8[0] = []; gs_integrity_fixture::put(fields,8,pool,used,123,empty);
    let encoded = gs_catalog::encode(gs_catalog::CONSTRAINT_OBJECT,18,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn statistics_record(output: u8[:]) -> i64 {
    var fields: gs_catalog::Field[9] = [gs_catalog::Field {};9]; var pool: u8[2048] = [0;2048]; var used: i64 = 0;
    gs_integrity_fixture::put(fields,0,pool,used,1,"t_statistics"); gs_integrity_fixture::number(fields,1,pool,used,2,4);
    gs_integrity_fixture::number(fields,2,pool,used,3,1,4); gs_integrity_fixture::put(fields,3,pool,used,4,"ANALYZE t");
    let empty: u8[4] = [0;4]; gs_integrity_fixture::put(fields,4,pool,used,5,empty);
    gs_integrity_fixture::number(fields,5,pool,used,150,16); gs_integrity_fixture::number(fields,6,pool,used,151,2,4);
    gs_integrity_fixture::number(fields,7,pool,used,152,1);
    var metadata: u8[64] = [0;64]; metadata[..8].move_from("GSSTAT02"); gs_page::write_u32(metadata,8,1);
    gs_page::write_u64(metadata,16,4096); gs_page::write_u64(metadata,40,1);
    let values = [gs_value::Value { is_null: false, integer: 0 },gs_value::Value { is_null: false, integer: 0 },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: empty },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: metadata }];
    var payload: u8[256] = [0;256]; let size = gs_value::row_size(values); assert(size.status == 0);
    assert(gs_value::encode_row(values,payload[..size.bytes]) == 0); gs_integrity_fixture::put(fields,8,pool,used,153,payload[..size.bytes]);
    let encoded = gs_catalog::encode(gs_catalog::STATISTICS,19,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn create(pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle, count: i64, wrong_stored: bool = false, wrong_index: bool = false, statistics: bool = false) -> gs_integrity_fixture::Image {
    let identity = gs_format::Identity { uuid: [61;16] }; let contract = gs_format::production_contract();
    let made = gs_pager::create(pager,broker,owner,identity,contract,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT);
    assert(made.status == 0); let db = made.index; assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
    let mt = gs_btree::create(pager,broker,db,16,gs_page::TREE_TABLE); let mi = gs_btree::create(pager,broker,db,17,gs_page::TREE_INDEX);
    assert(mt.status == 0 && mi.status == 0); var table = mt.tree; var index = mi.tree;
    var blob: u8[1100] = [73;1100]; var bytes: u8[2048] = [0;2048]; var cell: u8[2048] = [0;2048];
    for i in count {
        let id = ((i + 1) * 3) as u64;
        let values = [gs_value::Value { is_null: false, integer: id as i64 },
            gs_value::Value { descriptor: gs_integrity_fixture::TYPES[1], is_null: false, bytes: "typed café" },
            gs_value::Value { descriptor: gs_integrity_fixture::TYPES[2], is_null: false, real: 1.25 },
            gs_value::Value { descriptor: gs_integrity_fixture::TYPES[3], is_null: false, integer: if id % 2 == 0 { 1 } else { 0 } },
            gs_value::Value { descriptor: gs_integrity_fixture::TYPES[4], is_null: false, bytes: blob },
            gs_value::Value { is_null: false, integer: if wrong_stored && i == 0 { -777 } else { -(id as i64) } }];
        let size = gs_value::row_size(values); assert(size.status == 0 && gs_value::encode_row(values,bytes[..size.bytes]) == 0);
        let length, encoded = gs_btree::row_cell(pager,broker,table,id,1 + (i % 2) as u32,bytes[..size.bytes],cell);
        assert(encoded == 0); gs_integrity_fixture::insert(pager,broker,table,cell[..length]);
        if id % 2 == 0 { let length = gs_integrity_fixture::index_cell(cell,if wrong_index && i == 1 { 999 } else { id },-(id as i64));
            gs_integrity_fixture::insert(pager,broker,index,cell[..length]); }
    }
    var catalog = gs_btree::Tree { db: db, root: 2, owner: 1, kind: gs_page::TREE_CATALOG }; var record: u8[8192] = [0;8192];
    let records = if statistics { 4 } else { 3 };
    for i in records {
        let length = if i == 0 { table_record(record,table.root,count as u64) } else if i == 1 { gs_integrity_fixture::index_record(record,index.root) }
            else if i == 2 { constraint_record(record) } else { statistics_record(record) };
        let cell_length, status = gs_btree::row_cell(pager,broker,catalog,(16 + i) as u64,if i == 3 { 6 } else { (i + 1) as u32 },record[..length],cell);
        assert(status == 0); gs_integrity_fixture::insert(pager,broker,catalog,cell[..cell_length]);
    }
    let free = gs_btree::create(pager,broker,db,32,gs_page::TREE_TABLE); assert(free.status == 0 && gs_pager::free_page(pager,broker,db,free.tree.root) == 0);
    var state = gs_pager::state(pager,broker,db).state; state.catalog_root = catalog.root; state.next_object_id = if statistics { 20 } else { 19 };
    state.application_version = 0x123456789; state.catalog_generation = 7; state.statistics_generation = 11;
    assert(gs_pager::put_state(pager,broker,db,state) == 0 && gs_pager::commit_statement(pager,broker,db) == 0 && gs_pager::commit(pager,broker,db) == 0);
    return gs_integrity_fixture::Image { db,table,index,free.tree.root };
}
fn export_model(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, fs: gs_testfs::VirtualFS&) -> u64 {
    let state = gs_pager::state(pager,broker,db); assert(state.status == 0 && state.state.page_count <= 32);
    var bytes: u8[131072] = [0;131072];
    for id in state.state.page_count { assert(gs_pager::read(pager,broker,db,id,bytes[((id * 4096) as i64)..(((id + 1) * 4096) as i64)]) == 0); }
    assert(gs_testfs::seed(fs,"main",bytes[..(state.state.page_count * 4096) as i64]) == 0);
    return state.state.page_count * 4096;
}
// Fixture import, not production attachment: every authenticated actual file
// page is admitted into a private pager, then the unmodified production FULL
// physical/logical checker proves ownership, separators, generated values,
// NOT NULL, unique partial-expression index and INCLUDE equivalence. The hook
// never treats a stored digest, caller assertion, or source-text match as proof.
fn import_image<A>(adapter: A&, file: u64, manifest: const gs_backup::Manifest&, pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle) -> i64 {
    let identity = gs_format::Identity { uuid: manifest.backup_uuid }; let contract = gs_format::Contract { digest: manifest.registry };
    let created = gs_pager::create(pager,broker,owner,identity,contract,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT);
    assert(created.status == 0); let db = created.index;
    for id in manifest.file_bytes / 4096 {
        let slot = gs_pager::ensure_page(pager,broker,db,id); assert(slot.status == 0);
        if pager.pages[slot.index].committed < 0 { let acquired = gs_pager::acquire(pager,broker,db,true); assert(acquired.status == 0); pager.pages[slot.index].committed = acquired.index; }
        let frame = pager.pages[slot.index].committed;
        let read = gs_backup::exact_read(adapter,file,pager.frames[frame].bytes,id * 4096,gs_backup::VALIDATION); assert(read.status == 0);
    }
    let state_slot = gs_pager::lookup(pager,db,1); let frame = pager.pages[state_slot].committed;
    let decoded = gs_format::decode_state(pager.frames[frame].bytes,manifest.file_bytes); assert(decoded.status == 0);
    pager.databases[db].committed_state = decoded.state; pager.databases[db].committed_sequence = decoded.state.sequence;
    pager.databases[db].committed_count = decoded.state.page_count; return db;
}
struct Full { calls: u64 = 0, rows: u64 = 0, entries: u64 = 0, code: u32 = 0 }
// Native fixture adapters borrow full_io; all references held by External must
// share the program lifetime of its pools, including the nested Run vector view.
var full_broker = gs_memory::Broker {};
var full_owner = gs_memory::Handle {};
var full_programs = gs_schema_program::Pool {};
var full_program_accounting = gs_schema_program::Accounting {};
var full_slab = gs_slab::Pool {};
var full_rows = gs_query_rows::Pool {};
var full_sorter = gs_query_sort::Cursor {};
var full_runs = gs_temporary::RunPool {};
var full_run_accounting = gs_temporary::RunAccounting {};
var full_tracker = gs_native_budget::Tracker {};
var full_quota = gs_temporary::Quota {};
var full_io = gs_native::IOBudget {};
fn initialize_full() {
    if full_broker.identity != 0 { assert(full_owner.broker != 0); return; }
    assert(gs_memory::init(full_broker,8801,0) == 0);
    full_owner = gs_memory::open(full_broker,gs_memory::Limits {}).handle; assert(full_owner.broker != 0);
    assert(gs_schema_program::init(full_programs,full_program_accounting,full_broker,full_owner,8802) == 0);
    assert(gs_slab::init(full_slab,full_broker,8803) == 0);
    assert(gs_temporary::init_pool(full_runs,full_run_accounting,full_broker,full_owner,8804) == 0);
    assert(gs_temporary::init_quota(full_broker,full_owner,full_quota,8805,0) == 0);
}
fn close_full() {
    if full_broker.identity == 0 { return; }
    assert(gs_temporary::close_quota(full_broker,full_owner,full_quota) == 0);
    assert(gs_temporary::retire_pool(full_runs,full_run_accounting,full_broker) == 0);
    assert(gs_schema_program::retire(full_programs,full_program_accounting,full_broker) == 0);
    assert(gs_memory::runtime_live(full_broker) == 0 && full_broker.pending == 0);
    assert(gs_memory::close(full_broker,full_owner) == 0);
    // No finish_after_scope: these physical GLOBAL owners still exist.
    assert(full_broker.retained > 0);
}
fn full_image<A,C,Poll>(adapter: A&, file: u64, manifest: const gs_backup::Manifest&, meter: gs_work::Meter&, context: Full&,
    native_attachment: bool, io: gs_native::IOBudget&, polling_context: C&) -> i32 {
    context.calls += 1;
    initialize_full();
    var pager_receipts = gs_pager::Receipts {};
    var physical_lease = gs_host::Lease {}; var logical_lease = gs_host::Lease {};
    assert(gs_host::admit(full_broker,full_owner,gs_memory::METADATA,4194304,physical_lease).status == 0);
    assert(gs_host::admit(full_broker,full_owner,gs_memory::METADATA,4194304,logical_lease).status == 0);
    var result = gs_integrity::Result {};
    {
        var pager = gs_pager::Store {}; var db: i64 = -1;
        if !native_attachment { db = import_image(adapter,file,manifest,pager,full_broker,full_owner); }
        var allocated = gs_temporary::allocate_run(full_runs,full_run_accounting,full_broker,full_owner); assert(allocated.status == 0);
        let run: gs_temporary::Run& = full_runs.runs[allocated.handle.index];
        let external = gs_query_sort::Workspace { slab: full_slab, tracker: full_tracker, run: run, quota: full_quota, rows: full_rows, sorter: full_sorter,
            io: io, owner: full_owner, runtime: 8806, invocation: 1, options: gs_query_sort::Options { memory_bytes: 262144, hard_row_bytes: 4096 } };
        var page: u8[4096] = [0;4096]; var other: u8[4096] = [0;4096]; var previous: u8[2048] = [0;2048];
        var stack: gs_integrity::Frame[64] = [gs_integrity::Frame {};64]; var marks: u8[512] = [0;512];
        var entries: gs_catalog::Entry[8] = [gs_catalog::Entry {};8]; var catalog_bytes: u8[8192] = [0;8192]; var cache = gs_catalog::Cache { entries: entries, bytes: catalog_bytes };
        var physical = gs_integrity::Scratch { page: page, other: other, previous: previous, stack: stack, ownership: gs_integrity_ownership::State { bitmap: marks } };
        var bindings: gs_schema_compile::Binding[8] = [gs_schema_compile::Binding {};8]; var columns: gs_integrity_logical::Column[8] = [gs_integrity_logical::Column {};8];
        var ordinals: i64[8] = [0;8]; var targets: gs_generated_row::Target[8] = [gs_generated_row::Target {};8]; var mapping: i64[8] = [0;8];
        var nodes: gs_generated_row::Node[8] = [gs_generated_row::Node {};8]; var order: i64[8] = [0;8]; var defined: bool[64] = [false;64];
        var cell: u8[2048] = [0;2048]; var found: u8[2048] = [0;2048]; var row_bytes: u8[4096] = [0;4096]; var arena: u8[8192] = [0;8192];
        var key: u8[1024] = [0;1024]; var previous_key: u8[1024] = [0;1024]; var key_decode: u8[1024] = [0;1024]; var include_bytes: u8[2000] = [0;2000];
        var scratch = gs_integrity_logical::Scratch { bindings: bindings, columns: columns, ordinals: ordinals, targets: targets, mapping: mapping,
            nodes: nodes, order: order, defined: defined, cell: cell, found: found, row_bytes: row_bytes, arena: arena, key: key,
            previous_key: previous_key, key_decode: key_decode, include_bytes: include_bytes };
        var defaults: gs_value::Value[8] = [gs_value::Value {};8]; var row: gs_value::Value[8] = [gs_value::Value {};8]; var registers: gs_value::Value[64] = [gs_value::Value {};64];
        var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32]; var included: gs_value::Value[8] = [gs_value::Value {};8];
        let json: gs_json::Budget? = null; var comparison = gs_integrity_logical::Comparison {};
        if native_attachment {
            var polling = gs_polling::Native {}; var attachment = gs_integrity_backup::Attachment {};
            result = gs_integrity_backup::verify(pager,full_broker,full_owner,adapter,file,manifest,
                gs_integrity_backup::Options { cache_identity: 8807, key0: 13, key1: 31 },attachment,polling,io,physical_lease,logical_lease,
                cache,physical,scratch,defaults,row,registers,terms,included,full_programs,full_program_accounting,json,external,comparison,meter,polling_context,Poll);
            assert(attachment.db < 0);
        } else {
            let contract = gs_format::Contract { digest: manifest.registry };
            result = gs_integrity_logical::full(pager,full_broker,db,contract,physical_lease,logical_lease,cache,physical,
                scratch,defaults,row,registers,terms,included,full_programs,full_program_accounting,json,external,comparison,meter,polling_context,Poll);
        }
        assert(result.cleanup_status == 0 && comparison.input.runtime == 0 && comparison.sorted.runtime == 0 && !run.active && full_quota.used == 0);
        context.rows = result.rows_checked; context.entries = result.index_entries; context.code = result.finding.code;
        assert(gs_temporary::release_run(full_runs,full_broker,allocated.handle) == 0);
        assert(gs_pager::retire(pager,full_broker,pager_receipts) == 0);
    }
    assert(gs_host::release(full_broker,logical_lease) == 0 && gs_host::release(full_broker,physical_lease) == 0);
    assert(gs_pager::finish_after_scope(pager_receipts,full_broker) == 0);
    return result.status;
}
fn full(adapter: gs_backup_fixture::Adapter&, file: u64, manifest: const gs_backup::Manifest&, meter: gs_work::Meter&, context: Full&) -> i32 {
    var polling = gs_backup_fixture::poll_state(adapter);
    return full_image(adapter,file,manifest,meter,context,false,full_io,polling,gs_backup_fixture::advance_poll);
}
fn native_full(adapter: gs_budget_io::Adapter&, file: u64, manifest: const gs_backup::Manifest&, meter: gs_work::Meter&, context: Full&) -> i32 {
    // Use the actual owner, not the opaque Adapter& field's shorter lifetime
    // bound: that bound would shorten every reference bundled into External.
    // The native fixture constructs adapter with budget: full_io.
    return full_image(adapter,file,manifest,meter,context,true,full_io,full_io,gs_budget_io::poll_budget);
}
