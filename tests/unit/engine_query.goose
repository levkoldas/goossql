import os;
import goossql from "../../src";
import goossql.engine_connection;
import goossql.engine_query;
import goossql.engine_ddl;
import goossql.engine_statement;
import engine_mutation_fixture from "../fixtures";

extern fn definition(provider: u32, out: gs_host_native::Definition&) = "gs_query_source_definition";
extern fn mode(value: u32) = "gs_query_source_mode";
extern fn count(field: u32) -> u64 = "gs_query_source_count";
const TEXT = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
fn integer(n: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: n }; }
fn checked(result: gs_engine_query::Result) { assert(result.diagnostic.status == 0 && result.diagnostic.secondary == 0); }
fn prepare(connection: gs_runtime::Handle, sql: const u8[:], token: u64 = 0) -> gs_statement_pool::Handle {
    let ci = gs_engine_connection::context_index(connection); assert(ci >= 0);
    let pooled = gs_engine_connection::pool_handle(ci); let c .= gs_engine_runtime::connections.contexts[ci];
    let public = gs_runtime::allocate_statement(gs_engine_runtime::runtime,gs_engine_runtime::runtime_accounting,
        gs_engine_runtime::broker,connection,c.session.schema_epoch); assert(public.status == 0);
    let allocated = gs_statement_pool::allocate(gs_engine_runtime::statements,gs_engine_runtime::statement_accounting,
        gs_engine_runtime::broker,pooled.owner); assert(allocated.status == 0);
    let h = allocated.handle; let s .= gs_engine_runtime::statements.contexts[h.index];
    s.public_handle = public.handle; s.connection = pooled; s.kind = gs_parser::QUERY;
    s.work = gs_work::Meter { remaining: 100000000, interval: 1 }; s.polling = gs_polling::Native { token: token };
    s.io = gs_native::IOBudget { cancel_token: token };
    if token != 0 { assert(gs_native::cancel_generation(token,s.polling.generation,s.polling.error) == 0); }
    assert(gs_engine_query::ensure_hosts(pooled) == 0);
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
        let parsed_statement = syntax.statement; let tokens = syntax.tokens.len;
        let prepared = gs_engine_query::prepare_parsed(h,sql,hosts,syntax,workspace,scalar,plan,compilation);
        if prepared.status != 0 { print("prepare=",prepared.status," sql=",sql); } assert(prepared.status == 0);
        assert(syntax.statement == parsed_statement && syntax.tokens.len >= tokens);
    }
    assert(gs_host::release(gs_engine_runtime::broker,lease) == 0);
    return h;
}
fn row(h: gs_statement_pool::Handle) -> gs_statement_pool::View {
    var result = gs_statement_pool::empty(gs_engine_runtime::statements);
    assert(gs_statement_pool::row(gs_engine_runtime::statements,gs_engine_runtime::broker,h,result) == 0); return result;
}
fn reset(h: gs_statement_pool::Handle) {
    checked(gs_engine_query::close(h));
    assert(gs_statement_pool::reset(gs_engine_runtime::statements,gs_engine_runtime::broker,h) == 0);
    gs_engine_runtime::statements.contexts[h.index].work = gs_work::Meter { remaining: 100000000, interval: 1 };
}
fn destroy(h: gs_statement_pool::Handle&, secondary: i32 = 0) {
    let i = h.index; var public = gs_engine_runtime::statements.contexts[i].public_handle;
    let result = gs_engine_query::release(h); assert(result.diagnostic.secondary == secondary);
    assert(!gs_statement_pool::children(gs_engine_runtime::statements.contexts[i]) && !gs_engine_runtime::statements.contexts[i].read_counted);
    assert(gs_statement_pool::release(gs_engine_runtime::statements,gs_engine_runtime::broker,h) == 0);
    assert(gs_runtime::release_statement(gs_engine_runtime::runtime,gs_engine_runtime::broker,public) == 0);
}
fn bind(h: gs_statement_pool::Handle, value: gs_value::Value) {
    let s .= gs_engine_runtime::statements.contexts[h.index];
    assert(gs_bindings::bind_metered(gs_engine_runtime::bindings,gs_engine_runtime::binding_accounting,
        gs_engine_runtime::broker,s.bindings,1,value,s.work,s.polling,gs_polling::poll).status == 0);
}
// Production DDL establishes canonical bindings; physical old-layout rows are
// retained across real ALTER publication, not a codec-only catalog fixture.
fn populate(connection: gs_runtime::Handle, rows: i64) {
    let ci = gs_engine_connection::context_index(connection); assert(ci >= 0); let c .= gs_engine_runtime::connections.contexts[ci];
    let pooled = gs_engine_connection::pool_handle(ci); let db = c.database;
    let table = gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE t(a BIGINT,b TEXT,c DOUBLE,d BOOLEAN,e BLOB)");
    assert(gs_engine_connection::begin(c,gs_operation::Options {}) == 0 && gs_engine_connection::set_operation(c) == 0);
    assert(gs_pager::begin(gs_engine_runtime::pager,gs_engine_runtime::broker,db) == 0);
    assert(gs_pager::begin_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,db) == 0);
    var tree = gs_btree::Tree { db: db, owner: table };
    {
        let bytes = gs_catalog::lookup_id(gs_catalog::view(c.cache),table); let record = gs_catalog::decode(bytes);
        assert(record.status == 0); tree.root = gs_page::read_u64(gs_catalog::data(bytes,record,100),0);
    }
    var metadata: u8[32768] = [0;32768];
    var payload: u8[2048] = [0;2048]; var cell: u8[2048] = [0;2048]; var blob: u8[1100] = [73;1100];
    for n in rows {
        let allocated = gs_catalog::allocate_row_id(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,table,metadata);
        assert(allocated.status == 0 && allocated.id == (n + 1) as u64);
        let values = [integer(n + 1),gs_value::Value { descriptor: TEXT, is_null: false, bytes: "typed café" },
            gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DOUBLE }, is_null: false, real: 1.25 },
            gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, is_null: false, integer: (n + 1) % 2 },
            gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: blob }];
        let size = gs_value::row_size(values); assert(size.status == 0 && gs_value::encode_row(values,payload[..size.bytes]) == 0);
        let bytes, status = gs_btree::row_cell(gs_engine_runtime::pager,gs_engine_runtime::broker,tree,(n + 1) as u64,1,payload[..size.bytes],cell);
        assert(status == 0); gs_integrity_fixture::insert(gs_engine_runtime::pager,gs_engine_runtime::broker,tree,cell[..bytes]);
    }
    assert(gs_catalog::update_physical_root(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,table,tree.root,metadata) == 0);
    gs_engine_connection::copy_operation(c);
    assert(gs_engine_connection::set_operation(c) == 0);
    assert(gs_pager::commit_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,db) == 0 && gs_pager::commit(gs_engine_runtime::pager,gs_engine_runtime::broker,db) == 0);
    gs_engine_connection::copy_operation(c);
    gs_engine_mutation_fixture::ddl(pooled,"ALTER TABLE t ADD COLUMN v BIGINT GENERATED ALWAYS AS(-a) VIRTUAL");
    gs_engine_mutation_fixture::ddl(pooled,"ALTER TABLE t ADD COLUMN added BIGINT DEFAULT 7");
}
fn constants(connection: gs_runtime::Handle) {
    var h = prepare(connection,"SELECT CAST(:x AS BIGINT),CAST(NULL AS BIGINT),'café',CAST(12.34 AS DECIMAL(8,2))"); bind(h,integer(41));
    let plan = gs_engine_runtime::statements.contexts[h.index].plan;
    var stale = h; stale.generation += 1; assert(gs_engine_query::open(stale).diagnostic.status == gs_memory::MISUSE);
    gs_engine_runtime::statements.contexts[h.index].state = gs_statement_pool::READY;
    checked(gs_engine_query::open(h));
    let s .= gs_engine_runtime::statements.contexts[h.index];
    assert(gs_bindings::bind_metered(gs_engine_runtime::bindings,gs_engine_runtime::binding_accounting,
        gs_engine_runtime::broker,s.bindings,1,integer(7),s.work,s.polling,gs_polling::poll).status == gs_memory::BUSY);
    checked(gs_engine_query::pull(h));
    let first = row(h); assert(first.values.len == 4 && first.values[0].integer == 41 && first.values[1].is_null);
    assert(first.values[2].descriptor.tag == gs_value::TEXT && gs_catalog::equal(first.values[2].bytes,"café"));
    assert(first.values[3].descriptor.tag == gs_value::DECIMAL && first.values[3].descriptor.scale == 2 && first.values[3].integer == 1234);
    var other = prepare(connection,"SELECT 'other'"); checked(gs_engine_query::open(other)); checked(gs_engine_query::pull(other));
    assert(gs_catalog::equal(first.values[2].bytes,"café")); assert(gs_engine_query::pull(other).done); destroy(other);
    assert(gs_engine_query::pull(h).done); reset(h); bind(h,integer(99));
    assert(gs_engine_runtime::statements.contexts[h.index].plan.generation == plan.generation);
    checked(gs_engine_query::open(h)); checked(gs_engine_query::pull(h)); assert(row(h).values[0].integer == 99);
    checked(gs_engine_query::close(h)); destroy(h);
}
fn tables(connection: gs_runtime::Handle, rows: i64) {
    let ci = gs_engine_connection::context_index(connection); let c .= gs_engine_runtime::connections.contexts[ci];
    var a = prepare(connection,"SELECT a,v,added,b FROM t ORDER BY a DESC");
    var b = prepare(connection,"SELECT l.a,(SELECT MAX(a) FROM t) FROM t l JOIN t r ON l.a=r.a WHERE l.a<=2 ORDER BY l.a");
    checked(gs_engine_query::open(a)); checked(gs_engine_query::open(b)); assert(c.native.cursors == 2);
    assert(gs_engine_ddl::preflight(gs_engine_connection::pool_handle(ci)) == gs_memory::BUSY);
    let clock = gs_engine_runtime::statements.contexts[a.index].clock.utc_micros; var previous = gs_engine_runtime::statements.contexts[a.index].work.remaining;
    for n in rows {
        checked(gs_engine_query::pull(a)); let values = row(a).values;
        assert(values.len == 4 && values[0].integer == rows - n && values[1].integer == -(rows - n) && values[2].integer == 7);
        assert(gs_catalog::equal(values[3].bytes,"typed café"));
        assert(gs_engine_runtime::statements.contexts[a.index].work.remaining < previous);
        assert(gs_engine_runtime::statements.contexts[a.index].clock.utc_micros == clock);
        previous = gs_engine_runtime::statements.contexts[a.index].work.remaining;
        if n < 2 { checked(gs_engine_query::pull(b)); assert(row(b).values[0].integer == n + 1 && row(b).values[1].integer == rows); }
    }
    assert(gs_engine_query::pull(a).done && c.native.cursors == 1);
    let physical = gs_engine_runtime::statements.contexts[a.index].metrics.value.counters;
    assert(physical.rows_scanned == rows as u64 && physical.decoded_bytes > 0 && physical.key_comparisons > 0 && physical.sort_runs > 0);
    checked(gs_engine_query::close(a));
    assert(gs_engine_runtime::statements.contexts[a.index].metrics.value.counters.rows_scanned == physical.rows_scanned);
    assert(gs_engine_query::pull(b).done && c.native.cursors == 0); destroy(a); destroy(b);
}
fn cancellation(connection: gs_runtime::Handle) {
    var token: u64 = 0; var error = gs_native::Error {};
    assert(gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    var h = prepare(connection,"SELECT a FROM t",token); checked(gs_engine_query::open(h)); checked(gs_engine_query::pull(h));
    let generation = gs_engine_runtime::statements.contexts[h.index].polling.generation; gs_native::cancel_request(token,generation);
    assert(gs_engine_query::pull(h).diagnostic.status == gs_work::CANCELLED);
    assert(!gs_engine_runtime::statements.contexts[h.index].read_counted && gs_engine_runtime::statements.contexts[h.index].cursor.pool == 0);
    destroy(h); assert(gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    h = prepare(connection,"SELECT a FROM t"); checked(gs_engine_query::open(h)); gs_engine_runtime::statements.contexts[h.index].work.remaining = 0;
    assert(gs_engine_query::pull(h).diagnostic.status == gs_work::LIMIT); destroy(h);
}
fn providers(connection: gs_runtime::Handle) {
    let ci = gs_engine_connection::context_index(connection); let pooled = gs_engine_connection::pool_handle(ci);
    assert(gs_engine_query::ensure_hosts(pooled) == 0); let c .= gs_engine_runtime::connections.contexts[ci];
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts); assert(hi >= 0);
    var provider = gs_host_native::Definition {}; var scalar = gs_host_native::Definition {}; definition(1,provider); definition(0,scalar);
    scalar.metadata.null_policy = gs_host_native::STRICT;
    let p = gs_host::register(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,gs_engine_runtime::tracker,provider,gs_host::Activity {});
    let f = gs_host::register(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,gs_engine_runtime::tracker,scalar,gs_host::Activity {});
    assert(p.status == 0 && f.status == 0); mode(0);
    var h = prepare(connection,"SELECT echo(s),n FROM p() ORDER BY n NULLS LAST"); let begins = count(0); let ends = count(2);
    checked(gs_engine_query::open(h));
    for n in 3 { checked(gs_engine_query::pull(h)); let values = row(h).values;
        if n < 2 { assert(gs_catalog::equal(values[0].bytes,if n == 0 { "echo:abc" } else { "echo:xyz" })); } else { assert(values[0].is_null); } }
    assert(gs_engine_query::pull(h).done && count(0) == begins + 1 && count(2) == ends + 1);
    assert(gs_engine_runtime::statements.contexts[h.index].metrics.value.counters.rows_scanned == 3);
    destroy(h);
    mode(2); h = prepare(connection,"SELECT n FROM p()"); checked(gs_engine_query::open(h));
    let failed = gs_engine_query::pull(h); assert(failed.diagnostic.status == 1012 && failed.diagnostic.secondary == 1012 && count(2) == 1);
    // Identical numeric categories are still two independent callback errors.
    assert(failed.diagnostic.subcode == 91 && failed.diagnostic.secondary_subcode == 92);
    let closed = gs_engine_query::close(h);
    assert(closed.diagnostic.status == 1012 && closed.diagnostic.subcode == 91);
    assert(closed.diagnostic.secondary == 1012 && closed.diagnostic.secondary_subcode == 92 && count(2) == 1);
    let s .= gs_engine_runtime::statements.contexts[h.index]; assert(s.diagnostic.object == 901);
    assert(gs_catalog::equal(gs_vector_pool::items(s.message),"source callback error")); destroy(h,1012); mode(0);
    // The public mutation path must keep both callback packets through undo.
    mode(2);
    let prepared = gs_engine_statement::prepare(connection,"INSERT INTO t(a) SELECT n FROM p()");
    assert(prepared.status == 0); var mutation = prepared.handle;
    assert(gs_engine_statement::step(mutation) == 1012);
    let info = gs_engine_statement::error_info(mutation);
    assert(info.status == 1012 && info.subcode == 91 && info.object == 901 && info.host_code == 1012);
    assert(info.cleanup_status == 1012 && info.secondary_subcode == 92);
    assert(info.native_status == 0 && info.secondary_native_status == 0);
    assert(info.rollback_status == 0 && info.restore_status == 0 && info.thaw_status == 0);
    assert(info.effect == gs_recovery::TRANSACTION_ROLLED_BACK && count(2) == 1);
    assert(gs_engine_statement::finalize(mutation).status == 0 && mutation.object_id == 0); mode(0);
    h = prepare(connection,"SELECT a FROM t");
    assert(gs_host::unregister(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,gs_engine_runtime::tracker,p.id,gs_host::Activity {}).status == 0);
    assert(gs_engine_query::open(h).diagnostic.status == gs_schema_ddl::SCHEMA_CHANGED && !gs_engine_runtime::statements.contexts[h.index].read_counted); destroy(h);
    assert(gs_host::unregister(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,gs_engine_runtime::tracker,f.id,gs_host::Activity {}).status == 0);
}
fn native(path: const u8[:], source: gs_runtime::Handle, rows: i64) {
    let ci = gs_engine_connection::context_index(source); let c .= gs_engine_runtime::connections.contexts[ci]; let db = c.database;
    var directory: u64 = 0; var error = gs_native::Error {};
    assert(gs_native_budget::open_directory(gs_engine_runtime::broker,gs_engine_runtime::tracker,path,directory).status == 0);
    var name: u8[41] = [0;41]; var length: i64 = 0; var file: u64 = 0;
    assert(gs_native_budget::create_temp(gs_engine_runtime::broker,gs_engine_runtime::tracker,directory,name,length,file).status == 0);
    let state = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,db); assert(state.status == 0); var page: u8[4096] = [0;4096];
    for id in state.state.page_count {
        assert(gs_pager::read(gs_engine_runtime::pager,gs_engine_runtime::broker,db,id,page) == 0);
        assert(gs_native::write_all(file,page,id * 4096).status == 0);
    }
    assert(gs_native::file_sync(file,error) == 0 && gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,file).status == 0);
    var opened = gs_engine_connection::open_at(path,name,gs_engine_connection::Options { readonly: true, clean_frames: 2 });
    assert(opened.status == 0); var connection = opened.handle;
    var h = prepare(connection,"SELECT a,e FROM t ORDER BY a DESC"); let initial = gs_engine_runtime::statements.contexts[h.index].io.calls_left;
    checked(gs_engine_query::open(h,gs_query_execute::Options { memory_bytes: 4096, expression_bytes: 4096, temp_parent: directory }));
    var previous = initial;
    for n in rows {
        checked(gs_engine_query::pull(h)); let values = row(h).values;
        assert(values[0].integer == rows - n && values[1].bytes.len == 1100 && values[1].bytes[0] == 73);
        assert(gs_engine_runtime::statements.contexts[h.index].io.calls_left <= previous); previous = gs_engine_runtime::statements.contexts[h.index].io.calls_left;
        if n == 0 { assert(gs_engine_runtime::runs.runs[gs_engine_runtime::statements.contexts[h.index].spill.index].active && previous < initial); }
    }
    assert(gs_engine_query::pull(h).done);
    let physical = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters;
    assert(physical.rows_scanned == rows as u64 && physical.cache_hits > 0 && physical.cache_misses > 0);
    assert(physical.spill_bytes_written > 0 && physical.spill_bytes_read > 0 && physical.sort_runs > 1);
    destroy(h);
    h = prepare(connection,"SELECT a,e FROM t ORDER BY a DESC"); gs_engine_runtime::statements.contexts[h.index].io.calls_left = 0;
    let start = gs_engine_query::open(h,gs_query_execute::Options { memory_bytes: 4096, expression_bytes: 4096, temp_parent: directory });
    let exhausted = if start.diagnostic.status != 0 { start } else { gs_engine_query::pull(h) };
    assert(exhausted.diagnostic.status == gs_memory::LIMIT && gs_engine_runtime::statements.contexts[h.index].io.calls_left == 0); destroy(h);
    assert(gs_engine_connection::close(connection).status == 0);
    var lock: u8[48] = [0;48]; lock[..41].move_from(name[..]); lock[41..].move_from(".gslock");
    assert(gs_native::unlink(directory,name,error) == 0 && gs_native::unlink(directory,lock,error) == 0);
    assert(gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,directory).status == 0);
}
fn main() {
    assert(gs_engine_runtime::initialize().status == 0); var connection = gs_engine_connection::open_memory().handle;
    assert(connection.object_id != 0); populate(connection,64); constants(connection); tables(connection,64); cancellation(connection); providers(connection);
    let arguments = args(); if arguments.len == 2 { native(arguments[1],connection,64); } else { assert(arguments.len == 1); }
    assert(gs_engine_connection::close(connection).status == 0 && gs_engine_runtime::runtime.count == 0);
    assert(gs_engine_runtime::shutdown().status == 0); print("prepared query leaves: real memory/native sources, typed output, provider callbacks, reset, cancellation and shared spill IO");
}
