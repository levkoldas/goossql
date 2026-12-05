import goossql from "../../src";
import goossql.engine_connection;
import goossql.engine_ddl;

// Every AST/compiler owner dies here, before the caller starts its write
// statement. The retained handle owns only the relocatable semantic blueprint.
fn prepare(connection: gs_connection_pool::Handle, sql: const u8[:]) -> gs_ddl_store::Handle {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(!gs_engine_runtime::pager.databases[c.database].statement);
    var lease = gs_host::Lease {}; assert(gs_host::admit(gs_engine_runtime::broker,connection.owner,gs_memory::METADATA,8388608,lease).status == 0);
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
        let prepared = gs_schema_ddl::prepare_metered(compiler,blueprint,c.session,gs_engine_runtime::broker,lease,c.work,c.polling,gs_polling::poll);
        assert(prepared.status == 0 && blueprint.ready && compiler.written == 0);
        let installed = gs_ddl_store::install_metered(gs_engine_runtime::ddl,gs_engine_runtime::ddl_accounting,gs_engine_runtime::broker,connection.owner,
            gs_schema_ddl::view(blueprint),c.work,c.polling,gs_polling::poll);
        assert(installed.status == 0 && installed.cleanup_status == 0); handle = installed.handle;
    }
    assert(gs_host::release(gs_engine_runtime::broker,lease) == 0); return handle;
}
fn begin(connection: gs_connection_pool::Handle) {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(gs_engine_connection::begin(c,gs_operation::Options {}) == 0);
}
fn statement(connection: gs_connection_pool::Handle) {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(gs_engine_connection::set_operation(c) == 0);
    if !gs_engine_runtime::pager.databases[c.database].active { assert(gs_pager::begin(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0); }
    assert(gs_pager::begin_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    gs_engine_connection::copy_operation(c);
}
fn committed(connection: gs_connection_pool::Handle) {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(gs_engine_connection::set_operation(c) == 0);
    assert(gs_pager::commit_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    assert(gs_pager::commit(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    gs_engine_connection::copy_operation(c);
    // A fresh session/cache reopens the real committed catalog, independently
    // of both the publication callback and the connection's retained cache.
    var lease = gs_host::Lease {};
    let charge = 65536 + c.cache.used as u64 * 2 + c.cache.count as u64 * 128;
    assert(gs_host::admit(gs_engine_runtime::broker,connection.owner,gs_memory::METADATA,charge,lease).status == 0);
    {
        var entries = gs_schema_verify::filled_metered(c.cache.count,gs_catalog::Entry {},c.work,c.polling,gs_polling::poll);
        var bytes = gs_schema_verify::filled_metered(c.cache.used,0 as u8,c.work,c.polling,gs_polling::poll);
        var fresh = gs_catalog::Cache { entries: entries, bytes: bytes }; var session = gs_catalog::Session {};
        assert(gs_engine_connection::set_operation(c) == 0);
        assert(gs_catalog::open(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,session,fresh,c.verify,gs_schema_verify::verify) == 0);
        assert(session.generation == c.session.generation && session.next_object == c.session.next_object && fresh.count == c.cache.count);
        let stored = gs_catalog::view(fresh); let retained = gs_catalog::view(c.cache);
        for entry in stored.entries {
            assert(gs_catalog::equal(gs_catalog::lookup_id(stored,entry.id),gs_catalog::lookup_id(retained,entry.id)));
        }
        gs_engine_connection::copy_operation(c);
    }
    assert(gs_host::release(gs_engine_runtime::broker,lease) == 0);
}
fn restored(connection: gs_connection_pool::Handle) {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(gs_pager::rollback_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    assert(gs_pager::rollback(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    assert(gs_engine_connection::begin(c,gs_operation::Options {}) == 0);
    assert(gs_engine_connection::set_operation(c) == 0);
    assert(gs_catalog::restore_visibility(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,c.verify,gs_schema_verify::verify) == 0);
    gs_engine_connection::copy_operation(c); assert(c.cache.valid && !c.session.visibility_dirty);
}
fn execute(connection: gs_connection_pool::Handle, sql: const u8[:]) -> u64 {
    let c .= gs_engine_runtime::connections.contexts[connection.index]; begin(connection);
    var blueprint = prepare(connection,sql); statement(connection); let clock = gs_builtin::StatementClock {};
    var spill = gs_schema_migrate::IndexSpill {};
    let result = gs_engine_ddl::execute(connection,blueprint,c.work,c.polling,c.io,clock,spill);
    if result.status != 0 { print(sql," status=",result.status," object=",result.object," constraint=",result.constraint); }
    assert(result.status == 0 && result.cleanup_status == 0 && result.effects == 1);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,blueprint) == 0);
    committed(connection); return result.object;
}
fn integer(value: i64) -> gs_value::Value { return gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BIGINT }, is_null: false, integer: value }; }
fn rows(connection: gs_connection_pool::Handle, table: u64) {
    let c .= gs_engine_runtime::connections.contexts[connection.index]; begin(connection); statement(connection);
    var encoded: u8[8192] = [0;8192]; var cell: u8[2048] = [0;2048]; var payload: u8[5000] = ['x';5000];
    for i in 3 {
        let id = gs_catalog::allocate_row_id(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,table); assert(id.status == 0 && id.id == (i + 1) as u64);
        let schema = gs_catalog::view(c.cache); var pure = gs_work::Pure {};
        var local = gs_work::Meter { remaining: 1000000 };
        let loaded = gs_mutation_constraints::tree(schema,c.database,table,local,pure,gs_work::uninterrupted); assert(loaded.status == 0);
        let values = [integer(i + 1),integer(i + 2),gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: payload },integer(9)];
        let size = gs_value::row_size(values); assert(size.status == 0);
        assert(gs_value::encode_row(values,encoded[..size.bytes]) == 0);
        let length, made = gs_btree::row_cell(gs_engine_runtime::pager,gs_engine_runtime::broker,loaded.tree,id.id,1,encoded[..size.bytes],cell); assert(made == 0);
        let inserted, root = gs_btree::insert(gs_engine_runtime::pager,gs_engine_runtime::broker,loaded.tree,cell[..length]); assert(inserted == 0);
        var roundtrip: u8[8192] = [0;8192]; let work_before = gs_engine_runtime::pager.databases[c.database].work.remaining;
        let read_bytes, read = gs_btree::read_row(gs_engine_runtime::pager,gs_engine_runtime::broker,loaded.tree,cell[..length],roundtrip);
        assert(read == 0 && read_bytes == size.bytes && gs_catalog::equal(roundtrip[..read_bytes],encoded[..size.bytes]));
        assert(gs_engine_runtime::pager.databases[c.database].work.remaining <= work_before - read_bytes as u64);
        assert(gs_catalog::update_physical_root(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,table,root) == 0);
    }
    gs_engine_connection::copy_operation(c); committed(connection);
}
fn independent(connection: gs_connection_pool::Handle, table: u64, expected_layout: u32) {
    let c .= gs_engine_runtime::connections.contexts[connection.index]; begin(connection); assert(gs_engine_connection::set_operation(c) == 0);
    let schema = gs_catalog::view(c.cache); let bytes = gs_catalog::lookup_id(schema,table); let record = gs_catalog::decode(bytes);
    assert(record.status == 0 && gs_page::read_u64(gs_catalog::data(bytes,record,101),0) == 4 && gs_page::read_u32(gs_catalog::data(bytes,record,102),0) == expected_layout);
    var context = gs_engine_ddl::Context { connection: connection, epoch: c.session.schema_epoch, verify: c.verify };
    // The same production validator is exercised outside publish with genuine
    // stored rows; no attestation bit or permissive callback participates.
    assert(gs_pager::begin(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    assert(gs_pager::begin_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    assert(gs_engine_ddl::validate(context,gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,schema,bytes[..0],bytes,gs_catalog::VALIDATE_ROWS) == 0);
    assert(gs_engine_ddl::close_spill(connection,context.spill,c.io).status == 0);
    assert(gs_pager::rollback_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    assert(gs_pager::rollback(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    gs_engine_connection::copy_operation(c);
}
fn free_pages(connection: gs_connection_pool::Handle) -> u64 {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    let state = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database); assert(state.status == 0);
    var next = state.state.free_head; var count: u64 = 0; var page: u8[4096] = [0;4096];
    while next != gs_page::NULL_PAGE {
        let decoded = gs_pager::validate_free_trunk(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,next,state.state,page); assert(decoded.status == 0);
        count += 1 + decoded.header.item_count; assert(count <= state.state.page_count); next = decoded.header.auxiliary_zero;
    }
    gs_engine_connection::copy_operation(c); return count;
}
fn corrupt_index(connection: gs_connection_pool::Handle, table: u64, object: u64) {
    let c .= gs_engine_runtime::connections.contexts[connection.index]; begin(connection); statement(connection);
    {
        let schema = gs_catalog::view(c.cache); var pure = gs_work::Pure {}; var meter = gs_work::Meter { remaining: 1000000 };
        let loaded = gs_mutation_constraints::tree(schema,c.database,object,meter,pure,gs_work::uninterrupted); assert(loaded.status == 0);
        let first = gs_btree::edge(gs_engine_runtime::pager,gs_engine_runtime::broker,loaded.tree,false); assert(first.status == 0);
        var cell: u8[2048] = [0;2048]; let current = gs_btree::current(gs_engine_runtime::pager,gs_engine_runtime::broker,loaded.tree,first.cursor,cell); assert(current.status == 0);
        let erased, root = gs_btree::erase(gs_engine_runtime::pager,gs_engine_runtime::broker,loaded.tree,cell[..current.length]); assert(erased == 0 && root == loaded.tree.root);
        let bytes = gs_catalog::lookup_id(schema,table);
        var context = gs_engine_ddl::Context { connection: connection, epoch: c.session.schema_epoch, verify: c.verify };
        assert(gs_engine_ddl::validate(context,gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,schema,bytes[..0],bytes,gs_catalog::VALIDATE_ROWS) == gs_catalog::CORRUPT);
        assert(gs_engine_ddl::close_spill(connection,context.spill,c.io).status == 0);
    }
    restored(connection);
}
fn late_rewrite_failure(connection: gs_connection_pool::Handle, table: u64) {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    begin(connection);
    var ddl = prepare(connection,"ALTER TABLE t ADD COLUMN calc BIGINT GENERATED ALWAYS AS(CASE WHEN a=3 THEN 1/(a-3) ELSE b*2 END) STORED");
    statement(connection);
    let before = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database); assert(before.status == 0);
    var spill = gs_schema_migrate::IndexSpill {}; let clock = gs_builtin::StatementClock {};
    let failed = gs_engine_ddl::execute(connection,ddl,c.work,c.polling,c.io,clock,spill);
    assert(failed.status == gs_expression::RANGE && failed.subcode == gs_error::DIVIDE_BY_ZERO && failed.cleanup_status == 0 && failed.row == 3);
    let staged = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database);
    assert(staged.status == 0 && staged.state.page_count > before.state.page_count);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,ddl) == 0);
    restored(connection);
    let after = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database);
    assert(after.status == 0 && after.state.page_count == before.state.page_count && after.state.free_head == before.state.free_head);
    independent(connection,table,1);
}
fn main() {
    assert(gs_engine_runtime::initialize().status == 0);
    let options = gs_engine_connection::Options { limits: gs_memory::Limits { metadata: 268435456, total: 536870912 } };
    var public = gs_engine_connection::open_memory(options).handle; assert(public.object_id != 0);
    let index = gs_engine_connection::context_index(public); let connection = gs_engine_connection::pool_handle(index);
    let c .= gs_engine_runtime::connections.contexts[index];
    let table = execute(connection,"CREATE TABLE t(a BIGINT, b BIGINT GENERATED ALWAYS AS(a+1) STORED, payload BLOB, spare BIGINT, CHECK(b>0))");
    rows(connection,table);
    let index_id = execute(connection,"CREATE INDEX expr ON t((a+2) DESC) INCLUDE(b) WHERE a>1"); assert(index_id > table);
    independent(connection,table,1);
    corrupt_index(connection,table,index_id); independent(connection,table,1);
    late_rewrite_failure(connection,table);
    execute(connection,"ALTER TABLE t ADD COLUMN calc BIGINT GENERATED ALWAYS AS(b*2) STORED"); independent(connection,table,2);
    execute(connection,"ALTER TABLE t RENAME COLUMN a TO renamed"); independent(connection,table,2);
    execute(connection,"ALTER TABLE t DROP COLUMN spare"); independent(connection,table,3);
    execute(connection,"ALTER TABLE t ADD CONSTRAINT removable UNIQUE(renamed)");
    var constraint_id: u64 = 0; var backing_id: u64 = 0; var backing_root: u64 = 0;
    {
        let schema = gs_catalog::view(c.cache);
        let resolved = gs_catalog::resolve_name(schema,gs_catalog::Name { bytes: "removable" },gs_catalog::CONSTRAINT_OBJECT,table); assert(resolved.status == 0);
        constraint_id = resolved.id; let bytes = gs_catalog::lookup_id(schema,constraint_id); let record = gs_catalog::decode(bytes);
        backing_id = gs_page::read_u64(gs_catalog::data(bytes,record,123),0);
        let encoded = gs_catalog::lookup_id(schema,backing_id); let index_record = gs_catalog::decode(encoded);
        backing_root = gs_page::read_u64(gs_catalog::data(encoded,index_record,111),0);
    }
    let drop_generation = c.session.generation; let drop_epoch = c.session.schema_epoch; let drop_next = c.session.next_object;
    execute(connection,"ALTER TABLE t DROP CONSTRAINT removable");
    assert(c.session.generation == drop_generation + 1 && c.session.schema_epoch == drop_epoch + 1 && c.session.next_object == drop_next);
    {
        let schema = gs_catalog::view(c.cache); assert(gs_catalog::lookup_id(schema,constraint_id).len == 0 && gs_catalog::lookup_id(schema,backing_id).len == 0);
        let retired = gs_pager::page_header(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,backing_root,true);
        assert(retired.status == 0 && (retired.header.type_id == gs_page::FREE || retired.header.type_id == gs_page::FREE_TRUNK));
    }
    gs_engine_connection::copy_operation(c); independent(connection,table,3);
    let parent = execute(connection,"CREATE TABLE parent(a BIGINT, b BIGINT, g BIGINT GENERATED ALWAYS AS(a+1) STORED, CONSTRAINT pk PRIMARY KEY(a), CHECK(g>0), FOREIGN KEY(b) REFERENCES parent(a))");
    let child = execute(connection,"CREATE TABLE child(a BIGINT REFERENCES parent(a))"); assert(child > parent);
    begin(connection); var blocked_drop = prepare(connection,"ALTER TABLE parent DROP CONSTRAINT pk"); statement(connection);
    let blocked_clock = gs_builtin::StatementClock {};
    var spill = gs_schema_migrate::IndexSpill {};
    assert(gs_engine_ddl::execute(connection,blocked_drop,c.work,c.polling,c.io,blocked_clock,spill).status == gs_catalog::NAME);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,blocked_drop) == 0); restored(connection);
    { let schema = gs_catalog::view(c.cache); assert(gs_catalog::resolve_name(schema,gs_catalog::Name { bytes: "pk" },gs_catalog::CONSTRAINT_OBJECT,parent).status == 0); }
    begin(connection); var stale = prepare(connection,"CREATE TABLE stale(a BIGINT)");
    execute(connection,"CREATE TABLE epoch_change(a BIGINT)"); statement(connection);
    let clock = gs_builtin::StatementClock {}; let before = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database);
    let rejected = gs_engine_ddl::execute(connection,stale,c.work,c.polling,c.io,clock,spill); assert(rejected.status == gs_schema_ddl::SCHEMA_CHANGED);
    let after = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database); assert(after.state.page_count == before.state.page_count && after.state.next_object_id == before.state.next_object_id);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,stale) == 0); restored(connection);
    begin(connection); var invalid = prepare(connection,"ALTER TABLE t ADD COLUMN required BIGINT NOT NULL"); statement(connection);
    let failed = gs_engine_ddl::execute(connection,invalid,c.work,c.polling,c.io,clock,spill);
    assert(failed.status == gs_catalog::CONSTRAINT && failed.subcode == gs_error::NOT_NULL && failed.object == table && failed.constraint != 0 && failed.row != 0);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,invalid) == 0); restored(connection); independent(connection,table,3);
    let invalid_sql = ["CREATE UNIQUE INDEX duplicates ON t((renamed-renamed))","ALTER TABLE t ADD CONSTRAINT impossible CHECK(renamed<0)",
        "ALTER TABLE t ADD CONSTRAINT dangling FOREIGN KEY(renamed) REFERENCES parent(a)"];
    let invalid_subcodes = [gs_error::UNIQUE,gs_error::CHECK,gs_error::FOREIGN_KEY];
    for i in invalid_sql.len {
        begin(connection); var blueprint = prepare(connection,invalid_sql[i]); statement(connection);
        let diagnostic = gs_engine_ddl::execute(connection,blueprint,c.work,c.polling,c.io,clock,spill);
        assert(diagnostic.status == gs_catalog::CONSTRAINT && diagnostic.subcode == invalid_subcodes[i] && diagnostic.object != 0 && diagnostic.row != 0);
        if i != 0 { assert(diagnostic.object == table && diagnostic.constraint != 0 && diagnostic.object != diagnostic.constraint); }
        else { assert(diagnostic.constraint == 0 && diagnostic.object != table); }
        assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,blueprint) == 0); restored(connection);
    }
    begin(connection); var cyclic = prepare(connection,"CREATE TABLE cyclic(a BIGINT GENERATED ALWAYS AS(b+1) STORED,b BIGINT GENERATED ALWAYS AS(a+1) STORED)");
    statement(connection);
    let cycle = gs_engine_ddl::execute(connection,cyclic,c.work,c.polling,c.io,clock,spill);
    assert(cycle.status == gs_catalog::CONSTRAINT && cycle.subcode == gs_error::GENERATED_CYCLE && cycle.object != 0 && cycle.constraint == 0 && cycle.row == 0);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,cyclic) == 0); restored(connection);
    begin(connection); var cancelled = prepare(connection,"CREATE TABLE cancelled(a BIGINT)"); statement(connection); c.work.remaining = 0;
    assert(gs_engine_ddl::execute(connection,cancelled,c.work,c.polling,c.io,clock,spill).status == gs_work::LIMIT);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,cancelled) == 0); restored(connection);
    begin(connection); var denied = prepare(connection,"CREATE TABLE denied(a BIGINT)"); statement(connection);
    let available = gs_memory::available(gs_engine_runtime::broker,connection.owner,gs_memory::METADATA);
    assert(available > 1048576); var blocked = gs_host::Lease {};
    assert(gs_host::admit(gs_engine_runtime::broker,connection.owner,gs_memory::METADATA,available - 1024,blocked).status == 0);
    assert(gs_engine_ddl::execute(connection,denied,c.work,c.polling,c.io,clock,spill).status == gs_memory::LIMIT);
    assert(gs_host::release(gs_engine_runtime::broker,blocked) == 0);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,denied) == 0); restored(connection);
    var token: u64 = 0; var generation: u64 = 0; var error = gs_native::Error {};
    assert(gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    assert(gs_engine_connection::begin(c,gs_operation::Options { cancel_token: token }) == 0);
    var interrupted = prepare(connection,"CREATE TABLE interrupted(a BIGINT)"); statement(connection);
    assert(gs_native::cancel_generation(token,generation,error) == 0); gs_native::cancel_request(token,generation);
    assert(gs_engine_ddl::execute(connection,interrupted,c.work,c.polling,c.io,clock,spill).status == gs_work::CANCELLED);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,interrupted) == 0); restored(connection);
    assert(gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    begin(connection); statement(connection); c.native.cursors = 1;
    assert(gs_engine_ddl::drop(connection,table,c.work,c.polling,c.io,clock).status == gs_memory::BUSY); c.native.cursors = 0; restored(connection);
    begin(connection); statement(connection);
    assert(gs_engine_ddl::drop(connection,parent,c.work,c.polling,c.io,clock).status == gs_catalog::NAME); restored(connection);
    begin(connection); statement(connection);
    let free_before = free_pages(connection);
    assert(gs_engine_ddl::drop(connection,table,c.work,c.polling,c.io,clock).status == 0);
    assert(free_pages(connection) >= free_before + 5); committed(connection);
    { let schema = gs_catalog::view(c.cache); assert(gs_catalog::lookup_id(schema,table).len == 0 && gs_catalog::lookup_id(schema,index_id).len == 0 && gs_catalog::lookup_id(schema,child).len != 0); }
    assert(gs_engine_connection::close(public).status == 0);
    assert(gs_engine_runtime::shutdown().status == 0);
    print("stored-blueprint physical DDL publication, equivalence, rollback and retirement passed");
}
