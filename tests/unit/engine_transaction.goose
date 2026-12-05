import os;
import goossql from "../../src";
import goossql.engine_connection;
import goossql.engine_transaction;
import goossql.engine_ddl;
import goossql.mutation_constraints;

struct Fixture { connection: gs_connection_pool::Handle, verify: gs_schema_verify::Context = gs_schema_verify::Context {} }
fn checked(result: gs_engine_transaction::Result) {
    assert(result.status == 0 && result.cleanup_status == 0 && result.rollback_status == 0 && result.restore_status == 0 && result.thaw_status == 0 && !result.retired);
}
fn verify(f: Fixture&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, bytes: const u8[:]) -> i32 {
    return gs_schema_verify::verify(f.verify,pager,broker,db,schema,bytes);
}
fn deferred(f: Fixture&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, schema: const gs_catalog::View&) -> i32 {
    let d .= pager.databases[db]; var meter = d.work;
    var loader = gs_pager::Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    var values: gs_value::Value[32] = [gs_value::Value {};32];
    var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32]; var decoded: u8[32768] = [0;32768];
    let result = gs_mutation_constraints::validate_metered(schema,db,gs_mutation_constraints::DEFERRED,pager,broker,values,terms,decoded,meter,loader,gs_pager::poll_loader);
    d.work = meter; return result.status;
}
fn operation(f: Fixture&, options: gs_operation::Options = gs_operation::Options {}) {
    let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    assert(gs_operation::begin(c.work,c.polling,c.io,options) == 0);
}
fn attach(connection: gs_runtime::Handle) -> Fixture {
    let ci = gs_engine_connection::context_index(connection); assert(ci >= 0); let pooled = gs_engine_connection::pool_handle(ci);
    let c .= gs_engine_runtime::connections.contexts[ci];
    let created = gs_transaction_pool::allocate(gs_engine_runtime::transactions,gs_engine_runtime::transaction_accounting,gs_engine_runtime::broker,pooled.owner);
    assert(created.status == 0); c.transaction = created.handle; return Fixture { connection: pooled };
}
fn begin(f: Fixture&) {
    operation(f); let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    checked(gs_engine_transaction::begin(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io));
}
fn begin_write(f: Fixture&) {
    operation(f); let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    checked(gs_engine_transaction::begin_write(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io));
}
fn finish(f: Fixture&) -> gs_engine_transaction::Result {
    let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    return gs_engine_transaction::finish_write(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,
        gs_engine_runtime::tracker,c.work,c.polling,c.io,f,deferred,verify);
}
fn commit(f: Fixture&) -> gs_engine_transaction::Result {
    operation(f); let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    return gs_engine_transaction::commit(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,
        gs_engine_runtime::tracker,c.work,c.polling,c.io,f,deferred,verify);
}
fn rollback(f: Fixture&) {
    operation(f); let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    checked(gs_engine_transaction::rollback(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io,f,verify));
}
fn save(f: Fixture&, bytes: const u8[:]) {
    operation(f); let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    checked(gs_engine_transaction::savepoint(gs_engine_runtime::transactions,gs_engine_runtime::transaction_accounting,gs_engine_runtime::broker,
        c.transaction,c,gs_engine_runtime::pager,gs_catalog::Name { bytes: bytes },c.work,c.polling,c.io));
}
fn rollback_to(f: Fixture&, bytes: const u8[:]) {
    operation(f); let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    checked(gs_engine_transaction::rollback_to(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,
        gs_catalog::Name { bytes: bytes },c.work,c.polling,c.io,f,verify));
}
fn release(f: Fixture&, bytes: const u8[:]) {
    operation(f); let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    checked(gs_engine_transaction::release(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,
        gs_catalog::Name { bytes: bytes },c.work,c.polling,c.io));
}
fn change(f: Fixture&, value: u64) {
    let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    var state = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database); assert(state.status == 0);
    state.state.statistics_generation = value;
    assert(gs_pager::put_state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,state.state) == 0);
    gs_engine_connection::copy_operation(c);
}
fn visible(f: Fixture&) -> u64 {
    operation(f); let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    assert(gs_engine_connection::set_operation(c) == 0);
    let state = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database); assert(state.status == 0);
    gs_engine_connection::copy_operation(c); return state.state.statistics_generation;
}
fn fail(f: Fixture&, status: i32) -> gs_engine_transaction::Result {
    let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    return gs_engine_transaction::fail_write(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,
        c.work,c.polling,c.io,f,gs_engine_transaction::Result { status: status },verify);
}
// Ordinary parser/compiler/blueprint storage; every compiler owner is gone
// before its prepared physical leaf executes. No test verifier attests SQL.
fn prepare(f: Fixture&, sql: const u8[:]) -> gs_ddl_store::Handle {
    let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    var lease = gs_host::Lease {}; assert(gs_host::admit(gs_engine_runtime::broker,f.connection.owner,gs_memory::METADATA,8388608,lease).status == 0);
    var handle = gs_ddl_store::Handle {};
    {
        var ast = gs_parser::Ast {}; let json: gs_json::Budget? = null; var blueprint = gs_schema_ddl::Blueprint {};
        assert(gs_parser::parse_metered(sql,ast,gs_parser::ParseLimits {},c.work,c.polling,gs_polling::poll).status == 0);
        var pool: u8[131072] = [0;131072]; var records: u8[131072] = [0;131072]; var offsets: i64[65] = [0;65];
        var columns: gs_schema_ddl::Column[16] = [gs_schema_ddl::Column {};16]; var constraints: gs_schema_ddl::Constraint[16] = [gs_schema_ddl::Constraint {};16];
        var indexes: gs_schema_ddl::Index[16] = [gs_schema_ddl::Index {};16]; var dependencies: gs_schema_ddl::Dependency[64] = [gs_schema_ddl::Dependency {};64];
        var bindings: gs_schema_compile::Binding[16] = [gs_schema_compile::Binding {};16]; var names: gs_binder::ColumnBinding[16] = [gs_binder::ColumnBinding { name: "" };16];
        var defined: bool[2048] = [false;2048]; var arena: u8[32768] = [0;32768];
        var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4095] = [0;4095];
        var atoms: u8[32768] = [0;32768]; var children: u32[4096] = [0;4096]; var literal: u8[8192] = [0;8192];
        let schema = gs_catalog::view(c.cache);
        var compiler = gs_schema_ddl::Compiler { sql: sql, ast: ast, json: json, schema: schema,
            scratch: gs_schema_ddl::Scratch { pool: pool, records: records, offsets: offsets, columns: columns,
                constraints: constraints, indexes: indexes, dependencies: dependencies, bindings: bindings, names: names, defined: defined, arena: arena,
                lower: gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: literal } },
            options: gs_binder::Options {}, next_object: c.session.next_object };
        assert(gs_schema_ddl::prepare_metered(compiler,blueprint,c.session,gs_engine_runtime::broker,lease,c.work,c.polling,gs_polling::poll).status == 0);
        let installed = gs_ddl_store::install_metered(gs_engine_runtime::ddl,gs_engine_runtime::ddl_accounting,gs_engine_runtime::broker,f.connection.owner,
            gs_schema_ddl::view(blueprint),c.work,c.polling,gs_polling::poll);
        assert(installed.status == 0 && installed.cleanup_status == 0); handle = installed.handle;
    }
    assert(gs_host::release(gs_engine_runtime::broker,lease) == 0); return handle;
}
fn ddl(f: Fixture&, sql: const u8[:]) -> u64 {
    operation(f); let c .= gs_engine_runtime::connections.contexts[f.connection.index]; var prepared = prepare(f,sql);
    checked(gs_engine_transaction::begin_write(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io));
    let clock = gs_builtin::StatementClock {};
    var spill = gs_schema_migrate::IndexSpill {};
    let result = gs_engine_ddl::execute(f.connection,prepared,c.work,c.polling,c.io,clock,spill);
    assert(result.status == 0 && result.cleanup_status == 0);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,prepared) == 0); checked(finish(f)); return result.object;
}
fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
// Populate both the genuine two-column row tree and every SQL-built index.
// This deliberately uses storage primitives rather than a fake deferred result.
fn insert(f: Fixture&, table: u64, a: i64, parent: gs_value::Value) -> gs_engine_transaction::Result {
    begin_write(f); let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    var payload: u8[1024] = [0;1024]; var cell: u8[2048] = [0;2048];
    let row = gs_catalog::allocate_row_id(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,table); assert(row.status == 0);
    gs_engine_connection::copy_operation(c);
    var ids: u64[4] = [0;4]; var selected: u64[4] = [0;4]; var count: i64 = 0;
    {
        let schema = gs_catalog::view(c.cache);
        for entry in schema.entries {
            if entry.kind != gs_catalog::INDEX { continue; }
            let bytes = gs_catalog::lookup_id(schema,entry.id); let record = gs_catalog::decode(bytes); assert(record.status == 0);
            if gs_page::read_u64(gs_catalog::data(bytes,record,110),0) != table { continue; }
            let terms = gs_catalog::data(bytes,record,112); var list = gs_catalog::list(terms,32); assert(list.count == 1);
            let term = gs_catalog::next(terms,list); assert(term.length == 24 && count < ids.len);
            ids[count] = entry.id; selected[count] = gs_page::read_u64(terms,term.offset + 16); count += 1;
        }
    }
    assert(count == 2);
    {
        let schema = gs_catalog::view(c.cache); var meter = c.work; var pure = gs_work::Pure {};
        let loaded = gs_mutation_constraints::tree(schema,c.database,table,meter,pure,gs_work::uninterrupted); assert(loaded.status == 0);
        c.work = meter; assert(gs_engine_connection::set_operation(c) == 0);
        let values = [integer(a),parent]; let size = gs_value::row_size(values); assert(size.status == 0 && gs_value::encode_row(values,payload[..size.bytes]) == 0);
        let length, built = gs_btree::row_cell(gs_engine_runtime::pager,gs_engine_runtime::broker,loaded.tree,row.id,1,payload[..size.bytes],cell); assert(built == 0);
        let status, root = gs_btree::insert(gs_engine_runtime::pager,gs_engine_runtime::broker,loaded.tree,cell[..length]); assert(status == 0);
        assert(gs_catalog::update_physical_root(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,table,root) == 0);
        gs_engine_connection::copy_operation(c);
    }
    for i in count {
        let schema = gs_catalog::view(c.cache); var meter = c.work; var pure = gs_work::Pure {};
        let loaded = gs_mutation_constraints::tree(schema,c.database,ids[i],meter,pure,gs_work::uninterrupted); assert(loaded.status == 0);
        c.work = meter; assert(gs_engine_connection::set_operation(c) == 0);
        let terms = [gs_key::Term { value: if selected[i] == 1 { integer(a) } else { parent } }];
        let size = gs_key::size(terms); assert(size.status == 0); for j in 16 { cell[j] = 0; }
        gs_page::write_u16(cell,0,size.bytes as u16); gs_page::write_u64(cell,4,row.id);
        assert(gs_key::encode(terms,cell[16..16 + size.bytes]) == 0);
        let status, root = gs_btree::insert(gs_engine_runtime::pager,gs_engine_runtime::broker,loaded.tree,cell[..16 + size.bytes]); assert(status == 0);
        assert(gs_catalog::update_physical_root(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,ids[i],root) == 0);
        gs_engine_connection::copy_operation(c);
    }
    return finish(f);
}
fn memory() {
    let options = gs_engine_connection::Options { limits: gs_memory::Limits { metadata: 268435456, total: 536870912 } };
    var public = gs_engine_connection::open_memory(options).handle; assert(public.object_id != 0); var f = attach(public);
    let c .= gs_engine_runtime::connections.contexts[f.connection.index]; let db = c.database;
    let initial_sequence = gs_engine_runtime::pager.databases[db].committed_sequence;
    begin(f); checked(commit(f)); assert(gs_engine_runtime::pager.databases[db].committed_sequence == initial_sequence);
    begin(f); begin_write(f); change(f,1); checked(finish(f));
    { var source: u8[3] = ['D','U','P']; save(f,source); }
    begin_write(f); change(f,2); checked(finish(f)); save(f,"dup");
    begin_write(f); change(f,3); checked(finish(f)); save(f,"younger");
    rollback_to(f,"dup"); assert(visible(f) == 2); release(f,"dup"); rollback_to(f,"dup"); assert(visible(f) == 1);
    release(f,"dup"); checked(commit(f)); assert(visible(f) == 1);
    begin_write(f); change(f,9); let aborted = fail(f,gs_catalog::CONSTRAINT);
    assert(aborted.status == gs_catalog::CONSTRAINT && aborted.cleanup_status == 0 && aborted.effect == gs_recovery::TRANSACTION_ROLLED_BACK && visible(f) == 1);
    begin(f); begin_write(f); change(f,4); checked(finish(f)); begin_write(f); change(f,8);
    let preserved = fail(f,gs_catalog::CONSTRAINT); assert(preserved.status == gs_catalog::CONSTRAINT && preserved.cleanup_status == 0 && preserved.effect == gs_recovery::STATEMENT_ROLLED_BACK && visible(f) == 4);
    rollback(f); assert(visible(f) == 1);
    operation(f); c.native.cursors = 1;
    assert(gs_engine_transaction::begin(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io).status == gs_memory::BUSY);
    assert(!gs_engine_runtime::pager.databases[db].active); c.native.cursors = 0; c.native.backup = 1;
    assert(gs_engine_transaction::begin_write(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io).status == gs_memory::BUSY);
    assert(!gs_engine_runtime::pager.databases[db].active); c.native.backup = 0;
    begin(f); save(f,"schema"); let before = c.session.schema_epoch;
    ddl(f,"CREATE TABLE transient(a BIGINT)"); let temporary = c.session.schema_epoch; assert(temporary > before);
    operation(f); var stale_ddl = prepare(f,"CREATE TABLE stale(a BIGINT)");
    rollback_to(f,"schema"); assert(c.session.schema_epoch > temporary && c.cache.count == 0);
    begin_write(f);
    let stale_clock = gs_builtin::StatementClock {};
    var spill = gs_schema_migrate::IndexSpill {};
    let stale_result = gs_engine_ddl::execute(f.connection,stale_ddl,c.work,c.polling,c.io,stale_clock,spill);
    assert(stale_result.status == gs_schema_ddl::SCHEMA_CHANGED);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,stale_ddl) == 0);
    let stale_failure = fail(f,stale_result.status); assert(stale_failure.status == gs_schema_ddl::SCHEMA_CHANGED && stale_failure.cleanup_status == 0);
    release(f,"schema"); rollback(f);
    let table = ddl(f,"CREATE TABLE t(a BIGINT UNIQUE,p BIGINT REFERENCES t(a) DEFERRABLE INITIALLY DEFERRED)");
    begin(f); checked(insert(f,table,1,integer(2))); let sequence = gs_engine_runtime::pager.databases[db].committed_sequence;
    let rejected = commit(f); assert(rejected.status == gs_catalog::CONSTRAINT && rejected.effect == gs_recovery::TRANSACTION_OPEN && !rejected.rollback_only && !rejected.retired);
    assert(gs_engine_runtime::pager.databases[db].active && gs_engine_runtime::pager.databases[db].committed_sequence == sequence);
    checked(insert(f,table,2,gs_value::Value {})); checked(commit(f));
    let implicit_rejected = insert(f,table,3,integer(999));
    assert(implicit_rejected.status == gs_catalog::CONSTRAINT && implicit_rejected.effect == gs_recovery::TRANSACTION_ROLLED_BACK &&
        implicit_rejected.cleanup_status == 0 && !gs_engine_runtime::pager.databases[db].active);
    begin(f); save(f,"fk"); checked(insert(f,table,3,integer(99))); rollback_to(f,"fk"); release(f,"fk"); checked(commit(f));
    operation(f,gs_operation::Options { work_units: 64 });
    checked(gs_engine_transaction::begin_write(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io));
    change(f,10); var exhausted_page: u8[4096] = [0;4096];
    let exhausted = gs_pager::read(gs_engine_runtime::pager,gs_engine_runtime::broker,db,2,exhausted_page); assert(exhausted == gs_work::LIMIT);
    gs_engine_connection::copy_operation(c);
    let interrupted = fail(f,exhausted);
    assert(interrupted.status == gs_work::LIMIT && interrupted.restore_status == gs_work::LIMIT && interrupted.cleanup_pending && !interrupted.retired && !gs_engine_runtime::pager.databases[db].active);
    operation(f);
    checked(gs_engine_transaction::retry_visibility(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io,f,verify));
    assert(visible(f) == 1);
    begin(f); assert(gs_engine_transaction::mark_rollback_only(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction) == 0);
    assert(commit(f).status == gs_memory::MISUSE); rollback(f);
    operation(f,gs_operation::Options { work_units: 0 });
    assert(gs_engine_transaction::begin(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io).status == gs_work::LIMIT);
    assert(!gs_engine_runtime::pager.databases[db].active);
    var token: u64 = 0; var error = gs_native::Error {}; var generation: u64 = 0;
    assert(gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    operation(f,gs_operation::Options { cancel_token: token }); assert(gs_native::cancel_generation(token,generation,error) == 0); gs_native::cancel_request(token,generation);
    assert(gs_engine_transaction::begin(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io).status == gs_work::CANCELLED);
    assert(!gs_engine_runtime::pager.databases[db].active && gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    operation(f); let stale = c.transaction;
    assert(gs_transaction_pool::release(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction) == 0);
    let retained = gs_engine_runtime::broker.retained;
    for cycle in 1000 {
        let created = gs_transaction_pool::allocate(gs_engine_runtime::transactions,gs_engine_runtime::transaction_accounting,gs_engine_runtime::broker,f.connection.owner); assert(created.status == 0);
        c.transaction = created.handle; assert(gs_transaction_pool::index(gs_engine_runtime::transactions,gs_engine_runtime::broker,stale) < 0);
        begin(f); save(f,"a"); save(f,"b"); release(f,"a"); checked(commit(f));
        assert(gs_transaction_pool::release(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction) == 0 && gs_engine_runtime::broker.retained == retained);
    }
    assert(gs_engine_connection::close(public).status == 0);
}
fn native_readonly(path: const u8[:]) {
    var error = gs_native::Error {}; var directory: u64 = 0;
    assert(gs_native_budget::open_directory(gs_engine_runtime::broker,gs_engine_runtime::tracker,path,directory).status == 0);
    var name: u8[41] = [0;41]; var length: i64 = 0; var file: u64 = 0;
    assert(gs_native_budget::create_temp(gs_engine_runtime::broker,gs_engine_runtime::tracker,directory,name,length,file).status == 0 && length == name.len);
    var identity = gs_format::Identity {}; assert(gs_native::random_bytes(identity.uuid,error) == 0);
    var page: u8[4096] = [0;4096]; assert(gs_format::encode_current_identity(page,identity) == 0 && gs_native::write_all(file,page,0).status == 0);
    let state = gs_format::State {}; assert(gs_format::encode_state(page,state) == 0 && gs_native::write_all(file,page,4096).status == 0);
    for &byte in page { byte = 0; }
    let header = gs_page::Header { type_id: gs_page::LEAF, page_id: 2, owner_id: 1, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 };
    assert(gs_page::encode_common_header(page,header) == 0 && gs_native::write_all(file,page,8192).status == 0);
    assert(gs_native::file_sync(file,error) == 0 && gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,file).status == 0);
    let opened = gs_engine_connection::open_at(path,name,gs_engine_connection::Options { readonly: true }); assert(opened.status == 0);
    var public = opened.handle; var f = attach(public); let c .= gs_engine_runtime::connections.contexts[f.connection.index];
    begin(f); assert(!gs_engine_runtime::pager.databases[c.database].active); save(f,"dup"); save(f,"dup"); rollback_to(f,"dup"); release(f,"dup"); rollback_to(f,"dup"); release(f,"dup"); checked(commit(f));
    begin(f); rollback(f); operation(f);
    assert(gs_engine_transaction::begin_write(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io).status == 1008);
    assert(!gs_engine_runtime::pager.databases[c.database].active && gs_engine_runtime::pager.databases[c.database].committed_sequence == 0);
    assert(gs_engine_connection::close(public).status == 0);
    var capabilities = gs_native::Capabilities {}; assert(gs_native::capabilities(capabilities,error) == 0);
    if capabilities.qualified_durable == 0 { let rejected = gs_engine_connection::open_at(path,name); assert(rejected.status == 1002 && rejected.handle.object_id == 0); }
    var lock_name: u8[48] = [0;48]; lock_name[..41].move_from(name[..]); lock_name[41..].move_from(".gslock");
    assert(gs_native::unlink(directory,name,error) == 0 && gs_native::unlink(directory,lock_name,error) == 0);
    assert(gs_native::directory_sync(directory,error) == 0 && gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,directory).status == 0);
}
fn main() {
    assert(gs_engine_runtime::initialize().status == 0); let arguments = args();
    if arguments.len == 1 { memory(); } else { assert(arguments.len == 2); native_readonly(arguments[1]); }
    assert(gs_engine_runtime::runtime.count == 0 && gs_engine_runtime::broker.pending == 0);
    assert(gs_engine_runtime::shutdown().status == 0 && gs_memory::runtime_live(gs_engine_runtime::broker) == 0);
    print("transaction coordinator: real undo, duplicate names, schema epochs, deferred repair, budgets, readonly and retained reuse");
}
