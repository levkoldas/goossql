import goossql from "../../src";
import goossql.engine_connection;
import goossql.engine_administration;
import engine_mutation_fixture from "../fixtures";

extern fn definition(provider: u32, out: gs_host_native::Definition&) = "gs_query_source_definition";
extern fn mode(value: u32) = "gs_query_source_mode";
extern fn count(field: u32) -> u64 = "gs_query_source_count";
fn contains(bytes: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > bytes.len { return false; }
    for i in bytes.len - needle.len + 1 { if gs_bytes::matches(bytes,i,needle) { return true; } } return false;
}
fn prepare(connection: gs_runtime::Handle, sql: const u8[:]) -> gs_statement_pool::Handle {
    let pooled = gs_engine_mutation_fixture::pooled(connection); let c .= gs_engine_runtime::connections.contexts[pooled.index];
    let public = gs_runtime::allocate_statement(gs_engine_runtime::runtime,gs_engine_runtime::runtime_accounting,
        gs_engine_runtime::broker,connection,c.session.schema_epoch); assert(public.status == 0);
    let allocated = gs_statement_pool::allocate(gs_engine_runtime::statements,gs_engine_runtime::statement_accounting,
        gs_engine_runtime::broker,pooled.owner); assert(allocated.status == 0);
    let h = allocated.handle; let s .= gs_engine_runtime::statements.contexts[h.index];
    s.public_handle = public.handle; s.connection = pooled;
    assert(gs_operation::begin(s.work,s.polling,s.io,gs_operation::Options {}) == 0);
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
        let prepared = gs_engine_administration::prepare_parsed(h,sql,hosts,syntax,workspace,scalar,plan,compilation);
        if prepared.status != 0 { print("administrative prepare=",prepared.status," sql=",sql); } assert(prepared.status == 0);
    }
    assert(gs_host::release(gs_engine_runtime::broker,lease) == 0); return h;
}
fn destroy(h: gs_statement_pool::Handle&) {
    let s .= gs_engine_runtime::statements.contexts[h.index]; var public = s.public_handle;
    let cleaned = gs_engine_mutation::release(h); assert(cleaned.diagnostic.secondary == 0);
    if s.ddl.pool != 0 { assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,s.ddl) == 0); }
    assert(!gs_statement_pool::children(s));
    assert(gs_statement_pool::release(gs_engine_runtime::statements,gs_engine_runtime::broker,h) == 0);
    assert(gs_runtime::release_statement(gs_engine_runtime::runtime,gs_engine_runtime::broker,public) == 0);
}
fn reset(h: gs_statement_pool::Handle) {
    assert(gs_engine_query::close(h).diagnostic.secondary == 0);
    assert(gs_statement_pool::reset(gs_engine_runtime::statements,gs_engine_runtime::broker,h) == 0);
    let s .= gs_engine_runtime::statements.contexts[h.index];
    assert(gs_operation::begin(s.work,s.polling,s.io,gs_operation::Options {}) == 0);
}
fn begin(h: gs_statement_pool::Handle) {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    assert(gs_engine_administration::preflight(h) == 0);
    assert(gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io) == 0);
    if !gs_engine_runtime::pager.databases[c.database].active { assert(gs_pager::begin(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0); }
    assert(gs_pager::begin_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    let operation = gs_pager::operation(gs_engine_runtime::pager,c.database); s.work = operation.work; s.polling = operation.polling; s.io = operation.io;
}
fn commit(h: gs_statement_pool::Handle) {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    assert(gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io) == 0);
    assert(gs_pager::commit_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    assert(gs_pager::commit(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    let operation = gs_pager::operation(gs_engine_runtime::pager,c.database); s.work = operation.work; s.polling = operation.polling; s.io = operation.io;
}
fn generation(connection: gs_connection_pool::Handle) -> u64 {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(gs_engine_connection::begin(c,gs_operation::Options {}) == 0 && gs_engine_connection::set_operation(c) == 0);
    let state = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database); assert(state.status == 0);
    gs_engine_connection::copy_operation(c); return state.state.statistics_generation;
}
fn report(h: gs_statement_pool::Handle) -> gs_statement_pool::View {
    let result = gs_engine_administration::step_explain(h);
    if result.diagnostic.status != 0 || result.done {
        let s .= gs_engine_runtime::statements.contexts[h.index];
        print("explain report status=",result.diagnostic.status," done=",result.done," handle=",h.index," kind=",s.kind," inner=",s.explain_metadata.statement_kind,
            " state=",s.state," read=",s.read_counted," cursor=",s.cursor.pool," spill=",s.spill.pool," schemas=",s.schemas.pool);
    }
    assert(result.diagnostic.status == 0 && !result.done);
    return gs_engine_mutation_fixture::row(h);
}
fn analysis(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection); let c .= gs_engine_runtime::connections.contexts[pooled.index];
    var explanation = prepare(connection,"EXPLAIN (FORMAT JSON) SELECT a,v FROM t WHERE a>1 ORDER BY a");
    let saved = gs_engine_runtime::statements.contexts[explanation.index].explain_metadata;
    assert(saved.statistics_absent && saved.statistics_generation == generation(pooled));
    var h = prepare(connection,"ANALYZE t"); let epoch = c.session.schema_epoch;
    assert(gs_engine_administration::column_count(h) == 0);
    c.native.readonly = true; assert(gs_engine_administration::preflight(h) == gs_analyze::READONLY); c.native.readonly = false;
    assert(generation(pooled) == saved.statistics_generation);
    begin(h); let analyzed = gs_engine_administration::analyze(h,gs_statistics::Config { sample_rows: 2, seed: 1999 });
    if analyzed.status != 0 { print("analyze=",analyzed.status," cleanup=",analyzed.cleanup_status); }
    assert(analyzed.status == 0 && analyzed.cleanup_status == 0 && analyzed.statistics_generation > saved.statistics_generation);
    assert(gs_engine_runtime::pager.databases[c.database].active && gs_engine_runtime::pager.databases[c.database].statement);
    assert(c.session.schema_epoch == epoch); commit(h);
    var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
    let schema = gs_catalog::view(c.cache);
    let stored = gs_query_catalog::table_statistics(schema,gs_engine_runtime::statements.contexts[h.index].administration_target,meter,pure,gs_work::uninterrupted);
    assert(stored.status == 0 && stored.summary.total_rows == 3 && stored.summary.sampled_rows == 2 && stored.summary.seed == 1999 && !stored.summary.stale);
    let row = report(explanation); assert(row.values.len == 1 && row.values[0].descriptor.tag == gs_value::TEXT);
    assert(contains(row.values[0].bytes,"statistics_absent") && contains(row.values[0].bytes,"\"executed\":false"));
    assert(gs_engine_runtime::statements.contexts[explanation.index].explain_metadata.statistics_generation == saved.statistics_generation);
    assert(c.native.cursors == 1 && gs_engine_administration::preflight(h) != 0);
    reset(h); assert(gs_engine_administration::preflight(h) == gs_memory::BUSY);
    assert(gs_engine_administration::step_explain(explanation).done && c.native.cursors == 0);
    reset(explanation); assert(report(explanation).values.len == 1);
    assert(gs_engine_runtime::statements.contexts[explanation.index].explain_metadata.statistics_absent);
    assert(gs_engine_administration::step_explain(explanation).done); destroy(explanation);
    let before = generation(pooled); begin(h);
    let changed = gs_engine_administration::analyze(h,gs_statistics::Config { sample_rows: 3, seed: 2000 });
    assert(changed.status == 0 && changed.statistics_generation > before);
    // The caller can still roll back successful leaf work: no internal COMMIT.
    gs_engine_mutation_fixture::restore(pooled); assert(generation(pooled) == before);
    reset(h); begin(h); gs_engine_runtime::statements.contexts[h.index].work.remaining = 0;
    let exhausted = gs_engine_administration::analyze(h); assert(exhausted.status == gs_work::LIMIT);
    gs_engine_mutation_fixture::restore(pooled); assert(generation(pooled) == before); destroy(h);
}
fn explanations(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection); let c .= gs_engine_runtime::connections.contexts[pooled.index];
    var first = prepare(connection,"EXPLAIN (FORMAT JSON) SELECT CAST(:p AS BIGINT) FROM t");
    gs_engine_mutation_fixture::bind(first,1,gs_engine_mutation_fixture::integer(7));
    assert(gs_engine_administration::column_count(first) == 1 && gs_engine_administration::column_count(first) != 3);
    assert(gs_catalog::equal(gs_engine_administration::column_name(first,0),"QUERY PLAN"));
    assert(gs_engine_administration::column_type(first,0).tag == gs_value::TEXT);
    let first_row = report(first); let bytes = first_row.values[0].bytes;
    var lease = gs_host::Lease {}; assert(gs_host::admit(gs_engine_runtime::broker,pooled.owner,gs_memory::QUERY,262144,lease).status == 0);
    {
        var output: u8[131072] = [91;131072]; var empty: u8[0] = []; var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
        let sized = gs_statement_pool::copy_metered(bytes,empty,meter,pure,gs_work::uninterrupted); assert(sized.status == 0 && sized.bytes == bytes.len);
        let short = gs_statement_pool::copy_metered(bytes,output[..bytes.len - 1],meter,pure,gs_work::uninterrupted);
        assert(short.status == gs_memory::MISUSE && short.bytes == bytes.len); for byte in output { assert(byte == 91); }
        let copied = gs_statement_pool::copy_metered(bytes,output[..bytes.len],meter,pure,gs_work::uninterrupted);
        assert(copied.status == 0 && gs_catalog::equal(output[..bytes.len],bytes));
        var second = prepare(connection,"EXPLAIN (FORMAT TEXT) SELECT a FROM t"); assert(report(second).values.len == 1 && c.native.cursors == 2);
        assert(gs_catalog::equal(bytes,output[..bytes.len])); destroy(second); assert(c.native.cursors == 1);
    }
    assert(gs_host::release(gs_engine_runtime::broker,lease) == 0);
    assert(gs_engine_administration::step_explain(first).done); reset(first);
    gs_engine_mutation_fixture::bind(first,1,gs_engine_mutation_fixture::integer(9)); assert(report(first).values.len == 1); destroy(first);
    let before = generation(pooled);
    var administrative = prepare(connection,"EXPLAIN (FORMAT JSON) ANALYZE t");
    assert(contains(report(administrative).values[0].bytes,"\"executed\":false")); destroy(administrative); assert(generation(pooled) == before);
    administrative = prepare(connection,"EXPLAIN (FORMAT JSON) CREATE TABLE never_created(x BIGINT)");
    assert(contains(report(administrative).values[0].bytes,"never_created")); destroy(administrative);
    var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
    let schema = gs_catalog::view(c.cache);
    assert(gs_catalog::resolve_name_metered(schema,gs_catalog::Name { bytes: "never_created" },gs_catalog::TABLE,0,meter,pure,gs_work::uninterrupted).status == gs_catalog::NOT_FOUND);
    administrative = prepare(connection,"EXPLAIN (FORMAT JSON) DELETE FROM t WHERE a=1");
    assert(contains(report(administrative).values[0].bytes,"\"executed\":false")); destroy(administrative); assert(generation(pooled) == before);
}
fn providers(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection); assert(gs_engine_query::ensure_hosts(pooled) == 0);
    let c .= gs_engine_runtime::connections.contexts[pooled.index];
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts); assert(hi >= 0);
    var provider = gs_host_native::Definition {}; var scalar = gs_host_native::Definition {}; definition(1,provider); definition(0,scalar);
    let p = gs_host::register(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,gs_engine_runtime::tracker,provider,gs_host::Activity {});
    let f = gs_host::register(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,gs_engine_runtime::tracker,scalar,gs_host::Activity {});
    assert(p.status == 0 && f.status == 0); mode(2);
    var h = prepare(connection,"EXPLAIN (FORMAT JSON) SELECT echo(s),n FROM p() ORDER BY n");
    assert(contains(report(h).values[0].bytes,"PROVIDER"));
    assert(count(0) == 0 && count(1) == 0 && count(2) == 0 && count(4) == 0); destroy(h); mode(0);
    assert(gs_host::unregister(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,gs_engine_runtime::tracker,p.id,gs_host::Activity {}).status == 0);
    assert(gs_host::unregister(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,gs_engine_runtime::tracker,f.id,gs_host::Activity {}).status == 0);
}
fn cancellation(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection); let before = generation(pooled);
    var token: u64 = 0;
    assert(gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    var h = prepare(connection,"ANALYZE t"); begin(h);
    let s .= gs_engine_runtime::statements.contexts[h.index];
    assert(gs_operation::begin(s.work,s.polling,s.io,gs_operation::Options { cancel_token: token }) == 0);
    gs_native::cancel_request(token,s.polling.generation);
    assert(gs_engine_administration::analyze(h).status == gs_work::CANCELLED);
    gs_engine_mutation_fixture::restore(pooled); assert(generation(pooled) == before); destroy(h);
    assert(gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    token = 0; assert(gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    h = prepare(connection,"EXPLAIN SELECT a FROM t"); let cancelled .= gs_engine_runtime::statements.contexts[h.index];
    assert(gs_operation::begin(cancelled.work,cancelled.polling,cancelled.io,gs_operation::Options { cancel_token: token }) == 0);
    gs_native::cancel_request(token,cancelled.polling.generation);
    assert(gs_engine_administration::step_explain(h).diagnostic.status == gs_work::CANCELLED);
    assert(cancelled.state == gs_statement_pool::ERROR && cancelled.values.len == 0 && !cancelled.read_counted);
    destroy(h); assert(gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
}
// Corrupt only an actual on-disk canonical spelling inside the caller's undo
// frame, after preparation. The semantic tree remains -a while SQL becomes +a.
// ANALYZE writes its statistics then mandatory canonical reload detects this
// real mismatch. No fake validation callback can manufacture the late error.
fn late_error(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection); let c .= gs_engine_runtime::connections.contexts[pooled.index];
    let before = generation(pooled); var h = prepare(connection,"ANALYZE t"); begin(h);
    let s .= gs_engine_runtime::statements.contexts[h.index]; let object = s.administration_target;
    var lease = gs_host::Lease {}; assert(gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::QUERY,131072,lease).status == 0);
    {
        var record: u8[65536] = [0;65536]; var cell: u8[2048] = [0;2048]; var key: u8[32] = [0;32];
        let source = gs_catalog::lookup_id(gs_catalog::view(c.cache),object); assert(source.len < record.len);
        record[..source.len].move_from(source); let decoded = gs_catalog::decode(record[..source.len]); assert(decoded.status == 0);
        let sql = gs_catalog::field(decoded,4); var patched = false;
        for i in sql.offset..sql.offset + sql.length - 1 {
            if record[i] == '-' { record[i] = '+'; patched = true; break; }
        }
        assert(patched && gs_catalog::decode(record[..source.len]).status == 0);
        assert(gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io) == 0);
        let opened = gs_catalog::tree(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database); assert(opened.status == 0); var tree = opened.tree;
        gs_catalog::probe(object,key); let erased, root = gs_btree::erase(gs_engine_runtime::pager,gs_engine_runtime::broker,tree,key);
        assert(erased == 0); tree.root = root;
        let length, built = gs_btree::row_cell(gs_engine_runtime::pager,gs_engine_runtime::broker,tree,object,gs_catalog::TABLE as u32,record[..source.len],cell);
        assert(built == 0); let inserted, published = gs_btree::insert(gs_engine_runtime::pager,gs_engine_runtime::broker,tree,cell[..length]);
        assert(inserted == 0);
        let state = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database); assert(state.status == 0);
        var changed = state.state; changed.catalog_root = published;
        assert(gs_pager::put_state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,changed) == 0);
        let operation = gs_pager::operation(gs_engine_runtime::pager,c.database); s.work = operation.work; s.polling = operation.polling; s.io = operation.io;
    }
    assert(gs_host::release(gs_engine_runtime::broker,lease) == 0);
    let failed = gs_engine_administration::analyze(h); assert(failed.status != 0 && failed.cleanup_status == 0);
    assert(gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io) == 0);
    let staged = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database);
    assert(staged.status == 0 && staged.state.statistics_generation > before);
    assert(s.state == gs_statement_pool::ERROR && s.values.len == 0 && s.schemas.pool == 0);
    gs_engine_mutation_fixture::restore(pooled); assert(generation(pooled) == before); destroy(h);
}
fn all_tables(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection);
    let empty = gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE empty_table(a BIGINT)");
    let c .= gs_engine_runtime::connections.contexts[pooled.index]; let epoch = c.session.schema_epoch; let before = generation(pooled);
    var h = prepare(connection,"ANALYZE"); assert(gs_engine_runtime::statements.contexts[h.index].explain_metadata.target_count == 2);
    begin(h); let result = gs_engine_administration::analyze(h);
    assert(result.status == 0 && result.cleanup_status == 0 && result.statistics_generation == before + 2);
    commit(h); assert(c.session.schema_epoch == epoch);
    var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
    let schema = gs_catalog::view(c.cache);
    let statistics = gs_query_catalog::table_statistics(schema,empty,meter,pure,gs_work::uninterrupted);
    assert(statistics.status == 0 && !statistics.summary.absent && statistics.summary.total_rows == 0 &&
        statistics.summary.sampled_rows == 0 && statistics.summary.leaf_pages == 1 && statistics.summary.logical_bytes == 0);
    destroy(h);
}
fn main() {
    assert(gs_engine_runtime::initialize().status == 0); var connection = gs_engine_connection::open_memory().handle;
    let pooled = gs_engine_mutation_fixture::pooled(connection);
    var empty = prepare(connection,"ANALYZE"); begin(empty);
    assert(gs_engine_administration::analyze(empty).status == 0); commit(empty); destroy(empty);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE t(a BIGINT,b TEXT,v BIGINT GENERATED ALWAYS AS(-a) VIRTUAL)");
    gs_engine_mutation_fixture::ddl(pooled,"CREATE INDEX ix ON t(a) INCLUDE(b) WHERE a>1");
    var inserted = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO t(a,b) VALUES(1,'one'),(2,'two'),(3,'three')");
    gs_engine_mutation_fixture::begin(pooled); assert(gs_engine_mutation::execute(inserted).diagnostic.status == 0);
    gs_engine_mutation_fixture::complete(inserted); gs_engine_mutation_fixture::destroy(inserted);
    analysis(connection); late_error(connection); explanations(connection); providers(connection); cancellation(connection); all_tables(connection);
    assert(gs_engine_runtime::connections.contexts[pooled.index].native.cursors == 0);
    for slot in gs_engine_runtime::administrative_payload.slots { assert(!slot.active); }
    assert(gs_engine_connection::close(connection).status == 0 && gs_engine_runtime::shutdown().status == 0);
    print("engine administration: real table statistics, caller rollback, stable EXPLAIN metadata, owned exact typed reports and zero provider callbacks");
}
