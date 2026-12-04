import goossql from "../../src";
import goossql.ddl_store;
import goossql.schema_verify;

// Fixed scratch belongs to each compiler/execution scope, never to the store.
struct Workspace {
    pool: u8[131072] = [0;131072], records: u8[131072] = [0;131072], offsets: i64[65] = [0;65],
    columns: gs_schema_ddl::Column[16] = [gs_schema_ddl::Column {};16],
    constraints: gs_schema_ddl::Constraint[16] = [gs_schema_ddl::Constraint {};16], indexes: gs_schema_ddl::Index[16] = [gs_schema_ddl::Index {};16],
    dependencies: gs_schema_ddl::Dependency[64] = [gs_schema_ddl::Dependency {};64], bindings: gs_schema_compile::Binding[16] = [gs_schema_compile::Binding {};16],
    names: gs_binder::ColumnBinding[16] = [gs_binder::ColumnBinding { name: "" };16], defined: bool[2048] = [false;2048], arena: u8[32768] = [0;32768],
    nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096], edges: u32[4095] = [0;4095],
    atoms: u8[32768] = [0;32768], children: u32[4096] = [0;4096], literal: u8[8192] = [0;8192]
}
fn scratch(w: Workspace&) -> gs_schema_ddl::Scratch {
    return gs_schema_ddl::Scratch { pool: w.pool, records: w.records, offsets: w.offsets, columns: w.columns,
        constraints: w.constraints, indexes: w.indexes, dependencies: w.dependencies, bindings: w.bindings, names: w.names,
        defined: w.defined, arena: w.arena, lower: gs_schema_lower::Scratch { nodes: w.nodes, edges: w.edges, atoms: w.atoms, children: w.children, literal: w.literal } };
}
fn prepare(sql: const u8[:], schema: gs_catalog::View, session: const gs_catalog::Session&, output: gs_schema_ddl::Blueprint&,
    b: gs_memory::Broker&, lease: gs_host::Lease) {
    var ast = gs_parser::Ast {}; var json = gs_json::JsonWorkspace {}; var w = Workspace {};
    var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
    assert(gs_parser::parse_metered(sql,ast,gs_parser::ParseLimits {},meter,pure,gs_work::uninterrupted).status == 0);
    var c = gs_schema_ddl::Compiler { sql: sql, ast: ast, json: json, schema: schema, scratch: scratch(w),
        next_object: session.next_object, options: gs_binder::Options {} };
    assert(gs_schema_ddl::prepare_metered(c,output,session,b,lease,meter,pure,gs_work::uninterrupted).status == 0);
    assert(output.ready && c.written == 0 && output.pool.len < w.pool.len && output.columns.len < w.columns.len);
}
fn detached(sql: const u8[:], schema: gs_catalog::View, session: const gs_catalog::Session&, p: gs_ddl_store::Pool&, a: gs_ddl_store::Accounting&,
    b: gs_memory::Broker&, owner: gs_memory::Handle, lease: gs_host::Lease) -> gs_ddl_store::Handle {
    var blueprint = gs_schema_ddl::Blueprint {}; prepare(sql,schema,session,blueprint,b,lease);
    var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
    let result = gs_ddl_store::install_metered(p,a,b,owner,gs_schema_ddl::view(blueprint),meter,pure,gs_work::uninterrupted);
    assert(result.status == 0); return result.handle;
}
struct Interrupt { calls: i64 = 0 }
fn interrupted(c: Interrupt&) -> i32 { c.calls += 1; return if c.calls == 4 { gs_work::CANCELLED } else { 0 }; }
fn edges(p: gs_ddl_store::Pool&, a: gs_ddl_store::Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    other: gs_memory::Handle, schema: gs_catalog::View, session: const gs_catalog::Session&, lease: gs_host::Lease) {
    var source = gs_schema_ddl::Blueprint {};
    prepare("CREATE TABLE cached(a BIGINT DEFAULT 7,b BIGINT GENERATED ALWAYS AS(a+1) STORED,CHECK(b>0),UNIQUE(a))",schema,session,source,b,lease);
    var pure = gs_work::Pure {};
    // Interruption occurs after slot and byte capacity admission and copying.
    var cancel = Interrupt {}; var cancelled_work = gs_work::Meter { remaining: 1000000, interval: 1 };
    let cancelled = gs_ddl_store::install_metered(p,a,b,owner,gs_schema_ddl::view(source),cancelled_work,cancel,interrupted);
    assert(cancelled.status == gs_work::CANCELLED && cancelled.cleanup_status == 0 && cancelled.handle.index == -1 && cancel.calls == 4);
    assert(p.slots.len == 1 && p.byte_registry.allocations.len == 2 && p.byte_registry.active == 0);
    var meter = gs_work::unlimited();
    // This owner can admit a slot but no payload region; cleanup retains it.
    let denied = gs_ddl_store::install_metered(p,a,b,other,gs_schema_ddl::view(source),meter,pure,gs_work::uninterrupted);
    assert(denied.status == gs_memory::LIMIT && denied.cleanup_status == 0 && denied.handle.index == -1);
    assert(b.accounts[other.index].counters[gs_memory::METADATA].live == 0 && p.byte_registry.active == 0);
    assert(gs_memory::set_limits(b,other,gs_memory::Limits {}) == 0);
    var retried = gs_ddl_store::install_metered(p,a,b,other,gs_schema_ddl::view(source),meter,pure,gs_work::uninterrupted);
    assert(retried.status == 0);
    let stale = retried.handle;
    assert(gs_ddl_store::release(p,b,retried.handle) == 0);
    var first = gs_ddl_store::install_metered(p,a,b,owner,gs_schema_ddl::view(source),meter,pure,gs_work::uninterrupted);
    var second = gs_ddl_store::install_metered(p,a,b,other,gs_schema_ddl::view(source),meter,pure,gs_work::uninterrupted);
    assert(first.status == 0 && second.status == 0 && first.handle.index != second.handle.index);
    assert(gs_ddl_store::retire(p,a,b) == gs_memory::BUSY);
    {
        var output = gs_ddl_store::empty(p); assert(gs_ddl_store::view(p,b,first.handle,output) == 0);
        assert(output.ready && output.pool.len == source.pool.len && output.columns.len == 2 && output.constraints.len == 2 && output.indexes.len == 1 && output.allocations.len == 2);
        for column in output.columns { assert(column.ast == -1); }
        for constraint in output.constraints { assert(constraint.ast == -1); }
        assert(gs_ddl_store::view(p,b,stale,output) == gs_memory::MISUSE && output.ready);
        var foreign = first.handle; foreign.owner = other;
        assert(gs_ddl_store::view(p,b,foreign,output) == gs_memory::MISUSE);
        foreign = first.handle; foreign.pool += 1;
        assert(gs_ddl_store::view(p,b,foreign,output) == gs_memory::MISUSE);
        foreign = first.handle; foreign.generation += 1;
        assert(gs_ddl_store::view(p,b,foreign,output) == gs_memory::MISUSE);
    }
    var rejected = stale; assert(gs_ddl_store::release(p,b,rejected) == gs_memory::MISUSE);
    rejected = first.handle; rejected.owner = other;
    assert(gs_ddl_store::release(p,b,rejected) == gs_memory::MISUSE);
    assert(gs_ddl_store::release(p,b,first.handle) == 0 && gs_ddl_store::release(p,b,second.handle) == 0);
    let retained = b.retained; let slots = p.slots.len; let chunks = p.byte_registry.allocations.len;
    for i in 1000 {
        var installed = gs_ddl_store::install_metered(p,a,b,owner,gs_schema_ddl::view(source),meter,pure,gs_work::uninterrupted);
        assert(installed.status == 0);
        {
            var output = gs_ddl_store::empty(p); assert(gs_ddl_store::view(p,b,installed.handle,output) == 0);
            assert(gs_catalog::equal(output.pool,source.pool) && output.columns.len == source.columns.len && output.session.generation == session.generation);
        }
        assert(gs_ddl_store::release(p,b,installed.handle) == 0);
        assert(b.retained == retained && p.slots.len == slots && p.byte_registry.allocations.len == chunks);
    }
}
// Empty physical trees need no row migration, but their actual ownership,
// type and empty leaf contents are validated before canonical publication.
fn empty_physical(c: gs_schema_verify::Context&, pager: gs_pager::Store&, b: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, old: const u8[:], bytes: const u8[:], phases: u32) -> i32 {
    if bytes.len == 0 || (phases & gs_catalog::RETIRE_STORAGE) != 0 { return gs_catalog::MISUSE; }
    let record = gs_catalog::decode(bytes); if record.status != 0 { return record.status; }
    let target = if record.kind == gs_catalog::CONSTRAINT_OBJECT {
        gs_catalog::lookup_id(schema,gs_page::read_u64(gs_catalog::data(bytes,record,121),0))
    } else { bytes };
    let tr = gs_catalog::decode(target); if tr.status != 0 { return tr.status; }
    if tr.kind != gs_catalog::TABLE && tr.kind != gs_catalog::INDEX { return gs_catalog::FORMAT_UNSUPPORTED; }
    let root = gs_page::read_u64(gs_catalog::data(target,tr,if tr.kind == gs_catalog::TABLE { 100 } else { 111 }),0);
    let tree = gs_btree::Tree { db: db, root: root, owner: tr.id, kind: if tr.kind == gs_catalog::TABLE { gs_page::TREE_TABLE } else { gs_page::TREE_INDEX } };
    let node = gs_btree::node(pager,b,tree,root); if node.status != 0 { return node.status; }
    return if node.header.type_id == gs_page::LEAF && node.header.item_count == 0 { 0 } else { gs_catalog::CONSTRAINT };
}
fn publish(p: gs_ddl_store::Pool&, b: gs_memory::Broker&, h: gs_ddl_store::Handle, pager: gs_pager::Store&,
    session: gs_catalog::Session&, cache: gs_catalog::Cache&, lease: gs_host::Lease, verification: gs_schema_verify::Context&) {
    var w = Workspace {}; var json = gs_json::JsonWorkspace {}; var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
    var result = gs_schema_ddl::Result {};
    {
        var input = gs_ddl_store::empty(p); assert(gs_ddl_store::view(p,b,h,input) == 0);
        let current = gs_catalog::view(cache);
        var stale = session; stale.schema_epoch += 1;
        let initial = gs_pager::state(pager,b,session.db); assert(initial.status == 0);
        assert(gs_schema_ddl::materialize_metered(input,stale,current,pager,b,scratch(w),json,lease,meter,pure,gs_work::uninterrupted).status == gs_schema_ddl::SCHEMA_CHANGED);
        let unchanged = gs_pager::state(pager,b,session.db); assert(unchanged.status == 0 && unchanged.state.page_count == initial.state.page_count);
        result = gs_schema_ddl::materialize_metered(input,session,current,pager,b,scratch(w),json,lease,meter,pure,gs_work::uninterrupted);
        assert(result.status == 0 && result.records == 4);
    }
    assert(gs_catalog::publish(pager,b,session,cache,w.records[..result.bytes],w.offsets[..result.records + 1],verification,empty_physical,gs_schema_verify::verify) == 0);
}
fn partial_init(b: gs_memory::Broker&) {
    var owner = gs_memory::open(b,gs_memory::Limits { metadata: gs_memory::ACCOUNT_CHARGE + gs_memory::RESERVATION_CHARGE + 3 * gs_vector_pool::ROOT_CHARGE }).handle;
    assert(owner.index >= 0); var a = gs_ddl_store::Accounting {};
    {
        var p = gs_ddl_store::Pool {};
        assert(gs_ddl_store::init(p,a,b,owner,9933) == gs_memory::LIMIT && !p.ready);
        assert(gs_ddl_store::retire(p,a,b) == 0);
    }
    assert(gs_ddl_store::finish_after_scope(a,b) == 0 && gs_memory::close(b,owner) == 0);
}
fn main() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,9930,0) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits { metadata: 134217728 }).handle;
    var other = gs_memory::open(b,gs_memory::Limits { metadata: gs_memory::ACCOUNT_CHARGE + gs_memory::RESERVATION_CHARGE + gs_ddl_store::SLOT_CHARGE }).handle;
    assert(owner.index >= 0 && other.index >= 0); partial_init(b);
    var lease = gs_host::Lease {}; assert(gs_host::admit(b,owner,gs_memory::METADATA,16777216,lease).status == 0);
    var a = gs_ddl_store::Accounting {}; var receipts = gs_pager::Receipts {};
    {
        var p = gs_ddl_store::Pool {}; assert(gs_ddl_store::init(p,a,b,owner,9931) == 0);
        var pager = gs_pager::Store {};
        let identity = gs_format::Identity { uuid: [99;16] }; let contract = gs_format::production_contract();
        let made = gs_pager::create(pager,b,owner,identity,contract,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT);
        assert(made.status == 0); let db = made.index;
        var entries: gs_catalog::Entry[64] = [gs_catalog::Entry {};64]; var bytes: u8[262144] = [0;262144];
        var cache = gs_catalog::Cache { entries: entries, bytes: bytes }; var session = gs_catalog::Session {};
        var verification = gs_schema_verify::Context { config: gs_schema_verify::Config { pool_bytes: 131072, value_bytes: 32768 } };
        assert(gs_catalog::open(pager,b,db,session,cache,verification,gs_schema_verify::verify) == 0);
        { let schema = gs_catalog::view(cache); edges(p,a,b,owner,other,schema,session,lease); }
        var prepared = gs_ddl_store::Handle {}; var independent = gs_ddl_store::Handle {};
        {
            let schema = gs_catalog::view(cache);
            prepared = detached("CREATE TABLE persisted(a BIGINT DEFAULT 7,b BIGINT GENERATED ALWAYS AS(a+1) STORED,CHECK(b>0),UNIQUE(a))",schema,session,p,a,b,owner,lease);
            independent = detached("CREATE TABLE independent(a BIGINT)",schema,session,p,a,b,other,lease);
        }
        // Both original Blueprint roots, parsers and semantic scratch are dead.
        assert(gs_pager::begin(pager,b,db) == 0 && gs_pager::begin_statement(pager,b,db) == 0);
        publish(p,b,prepared,pager,session,cache,lease,verification);
        assert(session.next_object == 20 && session.schema_epoch > 1);
        assert(gs_pager::commit_statement(pager,b,db) == 0 && gs_pager::commit(pager,b,db) == 0);
        {
            let schema = gs_catalog::view(cache); let table = gs_catalog::lookup_id(schema,16); let record = gs_catalog::decode(table);
            assert(record.status == 0 && gs_catalog::data(table,record,1) == "persisted");
            var output = gs_ddl_store::empty(p); assert(gs_ddl_store::view(p,b,independent,output) == 0 && output.columns.len == 1);
        }
        assert(gs_ddl_store::release(p,b,prepared) == 0 && gs_ddl_store::release(p,b,independent) == 0);
        assert(gs_ddl_store::retire(p,a,b) == 0 && gs_pager::retire(pager,b,receipts) == 0);
    }
    assert(gs_ddl_store::finish_after_scope(a,b) == 0 && gs_pager::finish_after_scope(receipts,b) == 0);
    assert(gs_host::release(b,lease) == 0);
    for account in b.accounts { assert(account.counters[gs_memory::METADATA].retained == account.metadata_floor && account.counters[gs_memory::METADATA].live == 0); }
    assert(gs_memory::close(b,other) == 0 && gs_memory::close(b,owner) == 0);
    print("DDL semantic store preserves detached SQL, publishes, rejects stale handles, cleans interrupted admission, and stabilizes 1000 reuses");
}
