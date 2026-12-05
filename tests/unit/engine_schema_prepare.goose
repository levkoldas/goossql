import goossql from "../../src";
import goossql.engine_connection;
import goossql.engine_schema_prepare;
import goossql.engine_administration;

// Only detached statement handles cross this function. User SQL, all parsers,
// binders and compiler roots die before a real pager statement starts.
fn prepare(connection: gs_connection_pool::Handle, sql: const u8[:], expected: i32 = 0, exhausted: bool = false) -> gs_statement_pool::Handle {
    let allocated = gs_statement_pool::allocate(gs_engine_runtime::statements,gs_engine_runtime::statement_accounting,gs_engine_runtime::broker,connection.owner);
    assert(allocated.status == 0); let h = allocated.handle; let s .= gs_engine_runtime::statements.contexts[h.index];
    s.connection = connection; assert(gs_operation::begin(s.work,s.polling,s.io,gs_operation::Options {}) == 0);
    let c .= gs_engine_runtime::connections.contexts[connection.index]; let schema = gs_catalog::view(c.cache);
    let need = gs_schema_binding::capacity_metered(sql.len,0,schema,gs_query_compile::Options {},s.work,s.polling,gs_polling::poll);
    assert(need.status == 0); var lease = gs_host::Lease {};
    let compilation_bytes = max(need.parser_bytes,1048576 + sql.len as u64 * 1024 + schema.bytes.len as u64 * 8);
    assert(gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,compilation_bytes,lease).status == 0);
    let next = c.session.next_object; let generation = c.session.generation; let epoch = c.session.schema_epoch;
    {
        var syntax = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {}; var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {};
        var hosts = gs_query_catalog::Hosts {};
        assert(gs_schema_binding::parse_metered(sql,syntax,gs_query_compile::Options {},gs_engine_runtime::broker,lease,s.work,s.polling,gs_polling::poll).status == 0);
        s.kind = syntax.nodes[syntax.statement].kind;
        if exhausted { s.work.remaining = 0; }
        let compiled = if s.kind == gs_parser::ANALYZE {
            gs_engine_administration::prepare_parsed(h,sql,hosts,syntax,workspace,scalar,plan,lease)
        } else { gs_engine_schema_prepare::prepare_parsed(h,sql,hosts,syntax,lease) };
        if compiled.status != expected {
            print("schema prepare=",compiled.status," expected=",expected," node=",compiled.node," span=",compiled.start,":",compiled.end);
        }
        assert(compiled.status == expected);
        if expected != 0 { assert(s.ddl.pool == 0); }
        assert(c.session.next_object == next && c.session.generation == generation && c.session.schema_epoch == epoch);
        assert(!gs_engine_runtime::pager.databases[c.database].statement);
    }
    assert(gs_host::release(gs_engine_runtime::broker,lease) == 0); return h;
}
fn release(h: gs_statement_pool::Handle&) {
    let s .= gs_engine_runtime::statements.contexts[h.index];
    if s.ddl.pool != 0 { assert(gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,s.ddl) == 0); }
    assert(gs_statement_pool::release(gs_engine_runtime::statements,gs_engine_runtime::broker,h) == 0);
}
fn operation(h: gs_statement_pool::Handle) {
    let s .= gs_engine_runtime::statements.contexts[h.index];
    assert(gs_pager::set_operation(gs_engine_runtime::pager,gs_engine_runtime::connections.contexts[s.connection.index].database,s.work,s.polling,s.io) == 0);
}
fn copy(h: gs_statement_pool::Handle) {
    let s .= gs_engine_runtime::statements.contexts[h.index];
    let op = gs_pager::operation(gs_engine_runtime::pager,gs_engine_runtime::connections.contexts[s.connection.index].database);
    s.work = op.work; s.polling = op.polling; s.io = op.io;
}
fn run(h: gs_statement_pool::Handle, committed: bool = true, expected: i32 = 0, denied: bool = false, exhausted: bool = false) -> gs_engine_ddl::Result {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    assert(gs_operation::begin(s.work,s.polling,s.io,gs_operation::Options {}) == 0); operation(h);
    assert(gs_pager::begin(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    assert(gs_pager::begin_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0); copy(h);
    var blocked = gs_host::Lease {};
    if denied {
        let available = gs_memory::available(gs_engine_runtime::broker,h.owner,gs_memory::METADATA); assert(available > 1024);
        assert(gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,available - 1024,blocked).status == 0);
    }
    if exhausted { s.work.remaining = 0; }
    let result = gs_engine_ddl::execute(s.connection,s.ddl,s.work,s.polling,s.io,s.clock,s.ddl_spill,s.execution_options);
    if result.status != expected { print("execute=",result.status," expected=",expected," object=",result.object); }
    assert(result.status == expected && result.cleanup_status == 0);
    if blocked.active { assert(gs_host::release(gs_engine_runtime::broker,blocked) == 0); }
    if expected == 0 && committed {
        operation(h); assert(gs_pager::commit_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
        assert(gs_pager::commit(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0); copy(h);
    } else {
        assert(gs_operation::begin(s.work,s.polling,s.io,gs_operation::Options {}) == 0); operation(h);
        assert(gs_pager::rollback_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
        assert(gs_pager::rollback(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
        assert(gs_catalog::restore_visibility(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,c.verify,gs_schema_verify::verify) == 0); copy(h);
    }
    return result;
}
fn execute(connection: gs_connection_pool::Handle, sql: const u8[:]) -> u64 {
    var h = prepare(connection,sql); let result = run(h); release(h); return result.object;
}
fn verify_all(connection: gs_connection_pool::Handle) {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    assert(gs_engine_connection::begin(c,gs_operation::Options {}) == 0); assert(gs_engine_connection::set_operation(c) == 0);
    let schema = gs_catalog::view(c.cache);
    for entry in schema.entries {
        if entry.kind == gs_catalog::STATISTICS { continue; }
        assert(gs_schema_verify::verify(c.verify,gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,schema,schema.bytes[entry.offset..entry.offset + entry.length]) == 0);
    }
    gs_engine_connection::copy_operation(c);
}
fn analyze(connection: gs_connection_pool::Handle, sql: const u8[:] = "ANALYZE t") {
    var h = prepare(connection,sql); let s .= gs_engine_runtime::statements.contexts[h.index];
    let c .= gs_engine_runtime::connections.contexts[connection.index]; operation(h);
    assert(gs_pager::begin(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    assert(gs_pager::begin_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0); copy(h);
    let result = gs_engine_administration::analyze(h); assert(result.status == 0 && result.cleanup_status == 0);
    operation(h); assert(gs_pager::commit_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0);
    assert(gs_pager::commit(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0); release(h);
}
fn main() {
    assert(gs_engine_runtime::initialize().status == 0);
    var public = gs_engine_connection::open_memory().handle; assert(public.object_id != 0);
    let connection = gs_engine_connection::pool_handle(gs_engine_connection::context_index(public));
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    let table = execute(connection,"CREATE TABLE t(a BIGINT, spare BIGINT, CONSTRAINT pk PRIMARY KEY(a))");
    execute(connection,"CREATE TABLE log(a BIGINT)");
    let view = execute(connection,"CREATE VIEW v(result) AS SELECT a FROM t");
    let trigger = execute(connection,"CREATE TRIGGER tr AFTER UPDATE ON t FOR EACH ROW WHEN (OLD.a <> NEW.a) BEGIN INSERT INTO log(a) VALUES(NEW.a); END");
    execute(connection,"CREATE INDEX ix ON t((a+1) DESC) INCLUDE(spare) WHERE a>0");
    execute(connection,"ALTER TABLE t ADD COLUMN g BIGINT GENERATED ALWAYS AS(a+1) STORED");
    execute(connection,"ALTER TABLE t ADD CONSTRAINT removable UNIQUE(spare)");
    execute(connection,"ALTER TABLE t DROP CONSTRAINT removable");
    execute(connection,"ALTER TABLE t RENAME COLUMN a TO renamed");
    execute(connection,"ALTER TABLE t RENAME TO renamed_table"); verify_all(connection);
    { let schema = gs_catalog::view(c.cache); assert(gs_catalog::lookup_id(schema,view).len != 0 && gs_catalog::lookup_id(schema,trigger).len != 0); }
    var dependent = prepare(connection,"DROP TABLE renamed_table"); run(dependent,false,gs_catalog::NAME); release(dependent);
    execute(connection,"DROP TRIGGER tr"); execute(connection,"DROP VIEW v");
    execute(connection,"DROP INDEX ix"); execute(connection,"ALTER TABLE renamed_table DROP COLUMN spare");
    execute(connection,"ALTER TABLE renamed_table RENAME TO t");
    // §12: visible-schema rollback invalidates detached IR, even after reset.
    var repeated = prepare(connection,"CREATE TABLE reusable(a BIGINT DEFAULT 7)");
    let first = run(repeated,false);
    run(repeated,false,gs_schema_ddl::SCHEMA_CHANGED); release(repeated);
    repeated = prepare(connection,"CREATE TABLE reusable(a BIGINT DEFAULT 7)");
    let second = run(repeated); assert(first.object == second.object); release(repeated);
    var noop = prepare(connection,"CREATE TABLE IF NOT EXISTS t(a BIGINT)"); assert(run(noop).effects == 0); release(noop);
    var missing = prepare(connection,"DROP VIEW IF EXISTS missing"); assert(run(missing).effects == 0); release(missing);
    // Actual ANALYZE consumes an ID without invalidating the schema epoch.
    var pending = prepare(connection,"CREATE TABLE future(a BIGINT GENERATED ALWAYS AS(b+1) STORED, b BIGINT, UNIQUE(b), FOREIGN KEY(b) REFERENCES future(b))");
    let epoch = c.session.schema_epoch; let generation = c.session.generation; let next = c.session.next_object;
    analyze(connection); assert(c.session.schema_epoch == epoch && c.session.generation == generation && c.session.next_object > next);
    let rebased = run(pending); assert(rebased.object > next); release(pending); verify_all(connection);
    var pending_view = prepare(connection,"CREATE VIEW future_view AS SELECT renamed FROM t");
    // A second target gets a new real statistics object as well.
    analyze(connection,"ANALYZE log");
    let before_view = c.session.next_object; let made_view = run(pending_view); assert(made_view.object == before_view); release(pending_view);
    var stale = prepare(connection,"CREATE TABLE stale(a BIGINT)"); execute(connection,"CREATE TABLE epoch_change(a BIGINT)");
    run(stale,false,gs_schema_ddl::SCHEMA_CHANGED); release(stale);
    var busy = prepare(connection,"DROP TABLE reusable"); c.native.cursors = 1; run(busy,false,gs_memory::BUSY); c.native.cursors = 0; release(busy);
    var readonly = prepare(connection,"CREATE VIEW forbidden AS SELECT renamed FROM t"); c.native.readonly = true;
    run(readonly,false,1008); c.native.readonly = false; release(readonly);
    var cancelled = prepare(connection,"CREATE TABLE cancelled(a BIGINT)"); run(cancelled,false,gs_work::LIMIT,false,true); release(cancelled);
    var denied = prepare(connection,"CREATE VIEW denied AS SELECT renamed FROM t"); run(denied,false,gs_memory::LIMIT,true); release(denied);
    var rejected = prepare(connection,"CREATE TABLE bad(a BIGINT DEFAULT CAST(? AS BIGINT))",gs_binder::TYPE); release(rejected);
    rejected = prepare(connection,"CREATE VIEW bad AS SELECT CAST(? AS BIGINT)",gs_binder::TYPE); release(rejected);
    rejected = prepare(connection,"CREATE VIEW bad(x,y) AS SELECT renamed FROM t",gs_binder::TYPE); release(rejected);
    rejected = prepare(connection,"CREATE VIEW bad AS SELECT renamed,renamed FROM t",gs_binder::NAME); release(rejected);
    rejected = prepare(connection,"CREATE TRIGGER bad AFTER INSERT ON t FOR EACH ROW BEGIN INSERT INTO log(a) VALUES(OLD.renamed); END",gs_binder::NAME); release(rejected);
    rejected = prepare(connection,"CREATE TABLE exhausted(a BIGINT)",gs_work::LIMIT,true); release(rejected);
    // More than fixture16 columns and a default payload larger than fixture8192.
    {
        var sql: u8[>..] = [];
        for byte in "CREATE TABLE wide(" { sql.push(byte); }
        for i in 24 { if i != 0 { sql.push(','); } sql.push('a' + i as u8); for byte in " BIGINT DEFAULT 1" { sql.push(byte); } }
        for byte in ",payload TEXT DEFAULT '" { sql.push(byte); }
        for i in 9000 { sql.push('x'); } for byte in "')" { sql.push(byte); }
        execute(connection,sql);
    }
    verify_all(connection);
    var root: u64 = 0;
    { let bytes = gs_catalog::lookup_id(gs_catalog::view(c.cache),table); let record = gs_catalog::decode(bytes); root = gs_page::read_u64(gs_catalog::data(bytes,record,100),0); }
    execute(connection,"DROP VIEW future_view"); execute(connection,"DROP TABLE t");
    let retired = gs_pager::page_header(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,root,true);
    assert(retired.status == 0 && (retired.header.type_id == gs_page::FREE || retired.header.type_id == gs_page::FREE_TRUNK));
    assert(gs_engine_connection::close(public).status == 0); assert(gs_engine_runtime::shutdown().status == 0);
    print("production parsed schema preparation, detached reuse, canonical publication, ANALYZE fixups and retirement passed");
}
