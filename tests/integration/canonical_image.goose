import os;
import goossql from "../../src";
import goossql.engine_statement;

fn command(connection: gs_runtime::Handle, sql: const u8[:]) {
    let prepared = gs_engine_statement::prepare(connection,sql);
    assert(prepared.status == 0);
    var statement = prepared.handle;
    assert(gs_engine_statement::step(statement) == 2 && gs_engine_statement::finalize(statement).status == 0);
}

fn canonical(connection: gs_runtime::Handle) {
    command(connection,"CREATE TABLE document(id BIGINT PRIMARY KEY, title TEXT, data BLOB, doubled BIGINT GENERATED ALWAYS AS (id*2) STORED, title_bytes BIGINT GENERATED ALWAYS AS (OCTET_LENGTH(title)) VIRTUAL)");
    command(connection,"CREATE TABLE audit(document_id BIGINT, doubled BIGINT)");
    command(connection,"CREATE TRIGGER log_document AFTER INSERT ON document FOR EACH ROW BEGIN INSERT INTO audit VALUES (NEW.id,NEW.doubled); END");
    let prepared = gs_engine_statement::prepare(connection,"INSERT INTO document(id,title,data) VALUES (1,'café',?)");
    assert(prepared.status == 0); var inserting = prepared.handle;
    let data: u8[6200] = [170;6200];
    assert(gs_engine_statement::bind(inserting,1,gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: data[..] }) == 0);
    assert(gs_engine_statement::step(inserting) == 2 && gs_engine_statement::finalize(inserting).status == 0);
    command(connection,"INSERT INTO document(id,title) VALUES (2,'retained')");
    command(connection,"ALTER TABLE document ADD COLUMN active BOOLEAN DEFAULT TRUE");
    command(connection,"INSERT INTO document(id,title,data,active) VALUES (3,'hidden',X'00ff',FALSE)");
    command(connection,"CREATE INDEX visible_docs ON document(id+1) INCLUDE(title,doubled,id,active) WHERE active");
    command(connection,"CREATE VIEW docs AS SELECT id,title,doubled FROM document WHERE active");
    command(connection,"CREATE TABLE typed(id BIGINT,flag BOOLEAN,ratio DOUBLE,amount DECIMAL(18,2),text_value TEXT,bytes_value BLOB,day_value DATE,time_value TIMESTAMP,link BIGINT REFERENCES document(id) DEFERRABLE INITIALLY DEFERRED)");
    command(connection,"CREATE INDEX typed_order ON typed(flag,ratio,amount,text_value,bytes_value,day_value,time_value,id) INCLUDE(link)");
    command(connection,"BEGIN");
    command(connection,"INSERT INTO typed VALUES(-9223372036854775808,TRUE,-0.0e0,CAST(-0.01 AS DECIMAL(18,2)),'é',X'00ff',DATE '0001-01-01',TIMESTAMP '1969-12-31T23:59:59.999999Z',4)");
    command(connection,"INSERT INTO document(id,title) VALUES (4,'deferred parent')");
    command(connection,"INSERT INTO typed VALUES(9223372036854775807,FALSE,-1.25e0,CAST(9999999999999999.99 AS DECIMAL(18,2)),'é',X'',DATE '9999-12-31',TIMESTAMP '9999-12-31T23:59:59.999999Z',NULL)");
    command(connection,"INSERT INTO typed VALUES(0,NULL,NULL,NULL,NULL,NULL,NULL,NULL,1)");
    command(connection,"COMMIT");
    command(connection,"CREATE TABLE cover_churn(id BIGINT,k BIGINT,inc TEXT,ballast BLOB)");
    command(connection,"CREATE INDEX cover_churn_idx ON cover_churn(k,id) INCLUDE(inc)");
    let wide = gs_engine_statement::prepare(connection,"INSERT INTO cover_churn VALUES(1,1,'before',?)");
    assert(wide.status == 0); var wide_insert = wide.handle;
    assert(gs_engine_statement::bind(wide_insert,1,gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: data[..] }) == 0);
    assert(gs_engine_statement::step(wide_insert) == 2 && gs_engine_statement::finalize(wide_insert).status == 0);
    command(connection,"UPDATE cover_churn SET inc='updated after payload-only mutation' WHERE id=1");
    let loads = gs_engine_statement::prepare(connection,"INSERT INTO cover_churn WITH RECURSIVE q(i) AS (SELECT 2 UNION ALL SELECT i+1 FROM q WHERE i<9) SELECT i,1,?,NULL FROM q");
    assert(loads.status == 0); var loading = loads.handle;
    let text: u8[1000] = [120;1000];
    assert(gs_engine_statement::bind(loading,1,gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: text[..] }) == 0);
    assert(gs_engine_statement::step(loading) == 2 && gs_engine_statement::finalize(loading).status == 0);
    command(connection,"ANALYZE audit");
}

fn main() {
    assert(gs_engine_runtime::initialize().status == 0);
    let opened = gs_engine_connection::open_memory(); assert(opened.status == 0);
    var connection = opened.handle;
    let arguments = args();
    if arguments.len == 1 { canonical(connection); }
    else { for sql in arguments[1..] { command(connection,sql); } }

    // Read an idle private pager's actual committed bytes. This fixture does
    // not open a writable native database or enable a native adapter.
    let context = gs_engine_connection::context_index(connection); assert(context >= 0);
    let c .= gs_engine_runtime::connections.contexts[context];
    assert(gs_engine_connection::begin(c,gs_operation::Options {}) == 0 && gs_engine_connection::set_operation(c) == 0);
    let db = c.database; assert(!gs_engine_runtime::pager.databases[db].active);
    let state = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,db);
    assert(state.status == 0 && state.state.page_count <= 256);
    var page: u8[4096] = [0;4096];
    for id in state.state.page_count {
        assert(gs_pager::read(gs_engine_runtime::pager,gs_engine_runtime::broker,db,id,page) == 0);
        write_stdout(page);
    }
    assert(gs_engine_connection::close(connection).status == 0 && gs_engine_runtime::shutdown().status == 0);
}
