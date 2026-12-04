import goossql from "../../src";
import goossql.engine_connection;
import goossql.engine_ddl;
import goossql.engine_query;
import goossql.engine_mutation;
import .integrity_fixture;
namespace gs_engine_mutation_fixture;

fn integer(n: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: n }; }
fn pooled(connection: gs_runtime::Handle) -> gs_connection_pool::Handle {
    let i = gs_engine_connection::context_index(connection); assert(i >= 0); return gs_engine_connection::pool_handle(i);
}
fn begin(connection: gs_connection_pool::Handle) {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(gs_engine_connection::begin(c,gs_operation::Options {}) == 0 && gs_engine_connection::set_operation(c) == 0);
    if !gs_engine_runtime::pager.databases[c.database].active { assert(gs_pager::begin(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0); }
    assert(gs_pager::begin_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    gs_engine_connection::copy_operation(c);
}
fn complete(h: gs_statement_pool::Handle, commit: bool = true) {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    assert(!s.read_counted && c.native.cursors == 0);
    assert(gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io) == 0);
    assert(gs_pager::commit_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    if commit {
        let checked = gs_engine_mutation::validate_deferred(s.connection,s.work,s.polling,s.io); assert(checked.status == 0);
        assert(gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io) == 0);
        assert(gs_pager::commit(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    }
    let operation = gs_pager::operation(gs_engine_runtime::pager,c.database); s.work = operation.work; s.io = operation.io;
    assert(gs_engine_mutation::activate(h).diagnostic.status == 0);
}
fn restore(connection: gs_connection_pool::Handle, transaction: bool = true) {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(gs_pager::rollback_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    if transaction { assert(gs_pager::rollback(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0); }
    assert(gs_engine_connection::begin(c,gs_operation::Options {}) == 0 && gs_engine_connection::set_operation(c) == 0);
    assert(gs_catalog::restore_visibility(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,c.verify,gs_schema_verify::verify) == 0);
    gs_engine_connection::copy_operation(c);
}
fn allocate(connection: gs_runtime::Handle, sql: const u8[:], query: bool = false) -> gs_statement_pool::Handle {
    let connection_handle = pooled(connection); let c .= gs_engine_runtime::connections.contexts[connection_handle.index];
    let public = gs_runtime::allocate_statement(gs_engine_runtime::runtime,gs_engine_runtime::runtime_accounting,gs_engine_runtime::broker,
        connection,c.session.schema_epoch); assert(public.status == 0);
    let allocated = gs_statement_pool::allocate(gs_engine_runtime::statements,gs_engine_runtime::statement_accounting,
        gs_engine_runtime::broker,connection_handle.owner); assert(allocated.status == 0);
    let h = allocated.handle; let s .= gs_engine_runtime::statements.contexts[h.index]; s.public_handle = public.handle; s.connection = connection_handle;
    s.work = gs_work::Meter { remaining: 100000000, interval: 1 }; s.polling = gs_polling::Native {}; s.io = gs_native::IOBudget {};
    assert(gs_engine_query::ensure_hosts(connection_handle) == 0);
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts); assert(hi >= 0);
    var lease = gs_host::Lease {}; assert(gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,16777216,lease).status == 0);
    {
        var hosts = gs_query_catalog::Hosts {}; var scratch: u8[65536] = [0;65536];
        for entry in gs_engine_runtime::hosts.contexts[hi].entries {
            if !entry.active { continue; }
            assert(gs_query_catalog::append_host(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,
                gs_host::Id { gs_engine_runtime::hosts.contexts[hi].identity,entry.object },gs_host::align_buffer(scratch),lease,lease,
                hosts,s.work,s.polling,gs_polling::poll) == 0);
        }
        var compilation = lease; compilation.capacity -= hosts.charged + scratch.len as u64;
        var syntax = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {}; var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {};
        var limits = gs_parser::ParseLimits {}; limits.metadata_bytes = compilation.capacity;
        assert(gs_parser::parse_metered(sql,syntax,limits,s.work,s.polling,gs_polling::poll).status == 0);
        s.kind = syntax.nodes[syntax.statement].kind;
        var prepared = gs_binder::Diagnostic {};
        if query { prepared = gs_engine_query::prepare_parsed(h,sql,hosts,syntax,workspace,scalar,plan,compilation); }
        else { prepared = gs_engine_mutation::prepare_parsed(h,sql,hosts,syntax,workspace,scalar,plan,compilation); }
        if prepared.status != 0 { print("prepare=",prepared.status," sql=",sql); } assert(prepared.status == 0);
    }
    assert(gs_host::release(gs_engine_runtime::broker,lease) == 0); return h;
}
fn bind(h: gs_statement_pool::Handle, ordinal: i64, value: gs_value::Value) {
    let s .= gs_engine_runtime::statements.contexts[h.index];
    assert(gs_bindings::bind_metered(gs_engine_runtime::bindings,gs_engine_runtime::binding_accounting,gs_engine_runtime::broker,
        s.bindings,ordinal,value,s.work,s.polling,gs_polling::poll).status == 0);
}
fn row(h: gs_statement_pool::Handle) -> gs_statement_pool::View {
    var result = gs_statement_pool::empty(gs_engine_runtime::statements);
    assert(gs_statement_pool::row(gs_engine_runtime::statements,gs_engine_runtime::broker,h,result) == 0); return result;
}
fn destroy(h: gs_statement_pool::Handle&, query: bool = false) {
    let s .= gs_engine_runtime::statements.contexts[h.index]; var public = s.public_handle;
    if query { let released = gs_engine_query::release(h); assert(released.diagnostic.secondary == 0); }
    else { let released = gs_engine_mutation::release(h); assert(released.diagnostic.secondary == 0); }
    assert(!gs_statement_pool::children(s));
    assert(gs_statement_pool::release(gs_engine_runtime::statements,gs_engine_runtime::broker,h) == 0);
    assert(gs_runtime::release_statement(gs_engine_runtime::runtime,gs_engine_runtime::broker,public) == 0);
}
fn ddl(connection: gs_connection_pool::Handle, sql: const u8[:]) -> u64 {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(gs_engine_connection::begin(c,gs_operation::Options {}) == 0);
    var lease = gs_host::Lease {}; assert(gs_host::admit(gs_engine_runtime::broker,connection.owner,gs_memory::METADATA,8388608,lease).status == 0);
    var handle = gs_ddl_store::Handle {};
    {
        var ast = gs_parser::Ast {}; var json = gs_json::JsonWorkspace {}; var blueprint = gs_schema_ddl::Blueprint {};
        let parsed = gs_parser::parse_metered(sql,ast,gs_parser::ParseLimits {},c.work,c.polling,gs_polling::poll);
        if parsed.status != 0 { print("DDL parse status=",parsed.status," sql=",sql); }
        assert(parsed.status == 0);
        var pool: u8[131072] = [0;131072]; var records: u8[131072] = [0;131072]; var offsets: i64[65] = [0;65];
        var columns: gs_schema_ddl::Column[16] = [gs_schema_ddl::Column {};16]; var constraints: gs_schema_ddl::Constraint[16] = [gs_schema_ddl::Constraint {};16];
        var indexes: gs_schema_ddl::Index[16] = [gs_schema_ddl::Index {};16]; var dependencies: gs_schema_ddl::Dependency[64] = [gs_schema_ddl::Dependency {};64];
        var bindings: gs_schema_compile::Binding[16] = [gs_schema_compile::Binding {};16]; var names: gs_binder::ColumnBinding[16] = [gs_binder::ColumnBinding { name: "" };16];
        var defined: bool[2048] = [false;2048]; var arena: u8[32768] = [0;32768];
        var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4095] = [0;4095];
        var atoms: u8[32768] = [0;32768]; var children: u32[4096] = [0;4096]; var literal: u8[8192] = [0;8192];
        let schema = gs_catalog::view(c.cache);
        var compiler = gs_schema_ddl::Compiler { sql: sql, ast: ast, json: json, schema: schema, next_object: c.session.next_object,
            options: gs_binder::Options {}, scratch: gs_schema_ddl::Scratch { pool: pool, records: records, offsets: offsets, columns: columns,
                constraints: constraints, indexes: indexes, dependencies: dependencies, bindings: bindings, names: names, defined: defined, arena: arena,
                lower: gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: literal } } };
        let prepared = gs_schema_ddl::prepare_metered(compiler,blueprint,c.session,gs_engine_runtime::broker,lease,c.work,c.polling,gs_polling::poll);
        if prepared.status != 0 { print("ddl=",prepared.status," sql=",sql); } assert(prepared.status == 0);
        let installed = gs_ddl_store::install_metered(gs_engine_runtime::ddl,gs_engine_runtime::ddl_accounting,gs_engine_runtime::broker,connection.owner,
            gs_schema_ddl::view(blueprint),c.work,c.polling,gs_polling::poll); assert(installed.status == 0); handle = installed.handle;
    }
    assert(gs_host::release(gs_engine_runtime::broker,lease) == 0); begin(connection);
    let clock = gs_builtin::StatementClock {};
    let executed = gs_engine_ddl::execute(connection,handle,c.work,c.polling,c.io,clock);
    if executed.status != 0 { print("execute ddl=",executed.status," sql=",sql); } assert(executed.status == 0 && executed.cleanup_status == 0);
    assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,handle) == 0);
    assert(gs_engine_connection::set_operation(c) == 0);
    assert(gs_pager::commit_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0 && gs_pager::commit(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    gs_engine_connection::copy_operation(c); return executed.object;
}
fn trigger(connection: gs_connection_pool::Handle, sql: const u8[:]) {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(gs_engine_connection::begin(c,gs_operation::Options {}) == 0);
    var leases: gs_host::Lease[3] = [gs_host::Lease {};3];
    for i in 3 { assert(gs_host::admit(gs_engine_runtime::broker,connection.owner,gs_memory::METADATA,if i == 1 { 16777216 as u64 } else { 1048576 as u64 },leases[i]).status == 0); }
    var output: u8[65536] = [0;65536]; var length: i64 = 0;
    {
        var declaration = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {}; var syntax = gs_parser::Ast {};
        var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {}; var canonical = gs_query_canonical::Canonical {}; var hosts = gs_query_catalog::Hosts {};
        var buffers = gs_schema_binding::Buffers { sql: [0;8192], columns: [0;4096], dependencies: [0;4096], name: [0;1024] };
        var storage = gs_schema_binding::TriggerStorage {
            mutation: gs_mutation_compile::Storage { columns: [gs_mutation_compile::Column {};16], requests: [gs_binder::Request { node: -1 };128],
                assignments: [gs_mutation_compile::Assignment {};32], values: [gs_mutation_compile::Input {};128], outputs: [gs_mutation_compile::Output {};16],
                insert_columns: [0;16], conflict_columns: [0;16], references: [gs_query_catalog::Binding {};256], traversal: [0;4096] },
            references: [gs_query_catalog::Binding {};512], access: [0;512], when_bindings: [gs_schema_compile::Binding {};32], expression: [0;16384],
            nodes: [gs_schema_expression::Node {};4096], edges: [0;4095], atoms: [0;16384], children: [0;4096], literal: [0;8192] };
        let schema = gs_catalog::view(c.cache);
        let bound = gs_schema_binding::compile_trigger_metered(sql,schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,
            gs_query_compile::Options {},gs_engine_runtime::broker,leases[0],leases[1],leases[2],c.work,c.polling,gs_polling::poll);
        assert(bound.diagnostic.status == 0);
        var fields: gs_catalog::Field[10] = [gs_catalog::Field {};10]; var pool: u8[32768] = [0;32768]; var used: i64 = 0;
        let id = c.session.next_object;
        gs_integrity_fixture::put(fields,0,pool,used,1,buffers.name[..bound.name_bytes]);
        gs_integrity_fixture::number(fields,1,pool,used,2,id - 15); gs_integrity_fixture::number(fields,2,pool,used,3,1,4);
        gs_integrity_fixture::put(fields,3,pool,used,4,canonical.sql); gs_integrity_fixture::put(fields,4,pool,used,5,buffers.dependencies[..bound.dependency_bytes]);
        gs_integrity_fixture::number(fields,5,pool,used,140,bound.object); gs_integrity_fixture::number(fields,6,pool,used,141,bound.event as u64,2);
        var count: i64 = 7;
        if bound.when_bytes != 0 { gs_integrity_fixture::put(fields,count,pool,used,142,storage.expression[..bound.when_bytes]); count += 1; }
        gs_integrity_fixture::put(fields,count,pool,used,143,canonical.sql[bound.body_start..bound.body_start + bound.body_bytes]); count += 1;
        gs_integrity_fixture::put(fields,count,pool,used,144,canonical.manifest); count += 1;
        let encoded = gs_catalog::encode(gs_catalog::TRIGGER,id,fields[..count],pool[..used],output); assert(encoded.status == 0); length = encoded.bytes;
    }
    for i in 3 { assert(gs_host::release(gs_engine_runtime::broker,leases[2 - i]) == 0); }
    begin(connection); let offsets = [0 as i64,length]; let clock = gs_builtin::StatementClock {};
    let published = gs_engine_ddl::publish(connection,output[..length],offsets,c.work,c.polling,c.io,clock);
    assert(published.status == 0 && published.cleanup_status == 0);
    assert(gs_engine_connection::set_operation(c) == 0);
    assert(gs_pager::commit_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0 && gs_pager::commit(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    gs_engine_connection::copy_operation(c);
}
fn execute(connection: gs_runtime::Handle, sql: const u8[:], commit: bool = true) -> gs_statement_pool::Handle {
    let h = allocate(connection,sql); let c = pooled(connection); begin(c);
    let result = gs_engine_mutation::execute(h);
    if result.diagnostic.status != 0 { print("mutation=",result.diagnostic.status," subcode=",result.diagnostic.subcode," sql=",sql); }
    assert(result.diagnostic.status == 0 && result.diagnostic.secondary == 0); complete(h,commit); return h;
}
fn scalar(connection: gs_runtime::Handle, sql: const u8[:]) -> i64 {
    var h = allocate(connection,sql,true); assert(gs_engine_query::open(h).diagnostic.status == 0);
    assert(gs_engine_query::pull(h).diagnostic.status == 0); let value = row(h).values[0].integer;
    assert(gs_engine_query::pull(h).done); destroy(h,true); return value;
}
