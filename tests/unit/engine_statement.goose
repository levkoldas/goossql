import goossql from "../../src";
import goossql.engine_statement;

fn prepared(connection: gs_runtime::Handle, sql: const u8[:]) -> gs_runtime::Handle {
    let result = gs_engine_statement::prepare(connection,sql);
    if result.status != 0 { print("prepare status=",result.status," cleanup=",result.cleanup_status," sql=",sql); }
    assert(result.status == 0 && result.handle.object_id != 0); return result.handle;
}
fn finalized(handle: gs_runtime::Handle&) {
    let result = gs_engine_statement::finalize(handle);
    assert(result.status == 0 && handle.object_id == 0);
}
fn executed(connection: gs_runtime::Handle, sql: const u8[:]) {
    var statement = prepared(connection,sql); let status = gs_engine_statement::step(statement);
    if status != 2 { print("execute status=",status," sql=",sql); }
    assert(status == 2); finalized(statement);
}
fn integer(statement: gs_runtime::Handle, column: i64 = 0) -> i64 {
    let value = gs_engine_statement::column(statement,column);
    assert(value.status == 0 && !value.value.is_null && value.value.descriptor.tag == gs_value::BIGINT); return value.value.integer;
}
fn scalar(connection: gs_runtime::Handle, sql: const u8[:]) -> i64 {
    var statement = prepared(connection,sql); assert(gs_engine_statement::step(statement) == 1);
    let value = integer(statement); assert(gs_engine_statement::step(statement) == 2); finalized(statement); return value;
}
fn main() {
    assert(gs_engine_runtime::initialize().status == 0);
    let opened = gs_engine_connection::open_memory(); assert(opened.status == 0); var connection = opened.handle;
    executed(connection,"CREATE TABLE t(a BIGINT PRIMARY KEY,b BIGINT DEFAULT 7)");
    var statement = prepared(connection,"INSERT INTO t(a) VALUES(CAST(:a AS BIGINT)) RETURNING a,b");
    let value = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BIGINT }, is_null: false, integer: 3 };
    assert(gs_engine_statement::step(statement) == gs_memory::MISUSE);
    assert(gs_engine_statement::bind(statement,1,value) == 0);
    assert(gs_engine_statement::step(statement) == 1 && integer(statement) == 3 && integer(statement,1) == 7);
    assert(gs_engine_statement::affected_rows(statement).count == 1);
    assert(gs_engine_statement::bind(statement,1,value) == gs_memory::BUSY);
    assert(gs_engine_statement::error_info(statement).status == gs_memory::BUSY);
    assert(scalar(connection,"SELECT count(*) FROM t") == 1);
    var blocked = prepared(connection,"DELETE FROM t");
    assert(gs_engine_statement::step(blocked) == gs_memory::BUSY); finalized(blocked);
    assert(gs_engine_statement::step(statement) == 2);
    assert(gs_engine_statement::step(statement) == gs_memory::MISUSE);
    assert(gs_engine_statement::reset(statement) == 0);
    assert(gs_engine_statement::step(statement) == gs_catalog::CONSTRAINT);
    let error = gs_engine_statement::error_info(statement);
    assert(error.status == gs_catalog::CONSTRAINT && error.object != 0 && error.constraint != 0);
    assert(error.subcode == gs_error::UNIQUE && error.row != 0);
    assert(error.cleanup_status == 0 && error.rollback_status == 0 && error.restore_status == 0 && error.thaw_status == 0);
    assert(error.effect == gs_recovery::TRANSACTION_ROLLED_BACK);
    var empty: u8[0] = []; let message = gs_engine_statement::error_message_copy(statement,empty);
    assert(message.status == 0 && message.bytes > 0); finalized(statement);
    executed(connection,"BEGIN"); executed(connection,"SAVEPOINT same"); executed(connection,"INSERT INTO t(a) VALUES(4)");
    executed(connection,"SAVEPOINT same"); executed(connection,"INSERT INTO t(a) VALUES(5)");
    executed(connection,"ROLLBACK TO same"); assert(scalar(connection,"SELECT count(*) FROM t") == 2);
    executed(connection,"RELEASE same"); executed(connection,"ROLLBACK TO same");
    assert(scalar(connection,"SELECT count(*) FROM t") == 1); executed(connection,"COMMIT");
    statement = prepared(connection,"SELECT l.a AS preserved,r.a AS extended,l.a+1 AS computed FROM t l LEFT JOIN t r ON FALSE");
    assert(!gs_engine_statement::column_metadata(statement,0).nullable);
    assert(gs_engine_statement::column_metadata(statement,1).nullable);
    assert(gs_engine_statement::column_metadata(statement,2).nullable); finalized(statement);
    statement = prepared(connection,"SELECT CAST(:value AS BIGINT)");
    assert(gs_engine_statement::parameter(statement,1).nullable); finalized(statement);
    statement = prepared(connection,"SELECT a FROM t");
    assert(gs_engine_statement::step_for_batch(statement) == 1);
    assert(gs_engine_statement::column(statement,0).status == gs_memory::MISUSE);
    assert(gs_engine_statement::step(statement) == gs_memory::MISUSE);
    assert(gs_engine_statement::step_for_batch(statement) == 2); finalized(statement);
    statement = prepared(connection,"EXPLAIN SELECT a FROM t");
    assert(gs_engine_statement::column_count(statement).count == 1);
    assert(gs_engine_statement::column_metadata(statement,0).descriptor.tag == gs_value::TEXT);
    assert(!gs_engine_statement::column_metadata(statement,0).nullable);
    assert(gs_engine_statement::step(statement) == 1);
    assert(gs_engine_statement::column(statement,0).value.descriptor.tag == gs_value::TEXT);
    assert(gs_engine_statement::step(statement) == 2); finalized(statement);
    executed(connection,"ANALYZE t");
    statement = prepared(connection,"SELECT a FROM t"); executed(connection,"ALTER TABLE t ADD COLUMN c BIGINT DEFAULT 9");
    assert(gs_engine_statement::step(statement) == gs_schema_ddl::SCHEMA_CHANGED); finalized(statement);
    let invalid = gs_engine_statement::prepare(connection,"SELECT FROM");
    assert(invalid.status == 1001 && invalid.handle.object_id == 0);
    assert(gs_runtime::diagnostic(gs_engine_runtime::runtime,connection,gs_runtime::CONNECTION).status == 1001);
    assert(gs_engine_connection::close(connection).status == 0 && connection.object_id == 0);
    assert(gs_engine_runtime::shutdown().status == 0);
    print("unified SQL prepare/bind/step/reset/finalize, committed RETURNING, busy readers, duplicate savepoints, batch guard, EXPLAIN, ANALYZE and epoch diagnostics: ok");
}
