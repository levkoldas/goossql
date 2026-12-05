import os;
import goossql from "../../src";
import goossql.api;

fn command(connection: goossql::Connection, sql: const u8[:]) {
    let prepared = goossql::prepare(connection,sql); assert(prepared.status == goossql::OK);
    var statement = prepared.statement;
    assert(goossql::execute(statement).status == goossql::OK);
    assert(goossql::finalize(statement).status == goossql::OK);
}
fn rows(connection: goossql::Connection) -> i64 {
    let queried = goossql::query(connection,"SELECT COUNT(*) FROM item"); assert(queried.status == goossql::ROW);
    var statement = queried.statement;
    let count = goossql::column(statement,0); assert(count.status == goossql::OK && !count.is_null);
    assert(goossql::step(statement) == goossql::DONE);
    let counters = goossql::statement_counters(statement);
    assert(counters.status == goossql::OK && counters.value.counters.rows_emitted == 1);
    assert(goossql::finalize(statement).status == goossql::OK);
    return count.integer;
}
fn typed_inputs(connection: goossql::Connection) {
    command(connection,"CREATE TABLE item (id BIGINT PRIMARY KEY, name TEXT NOT NULL)");
    let prepared = goossql::prepare(connection,"INSERT INTO item VALUES (?, ?)"); assert(prepared.status == goossql::OK);
    var insert = prepared.statement;
    let id = goossql::Type { tag: goossql::BIGINT };
    var name: u8[0] = [];
    let text = goossql::parameter(insert,2,name).descriptor;
    let one = goossql::Value { descriptor: id, is_null: false, integer: 1 };
    let utf8 = goossql::Value { descriptor: text, is_null: false, bytes: "café" };
    let values = [one,utf8];
    let sets = [goossql::ParameterSet { values: values },goossql::ParameterSet { values: values }];
    let atomic = goossql::execute_many(insert,sets);
    let error = goossql::error_info(insert);
    assert(atomic.status == goossql::CONSTRAINT && atomic.completed == 1 && atomic.failed_index == 1);
    assert(error.status == goossql::CONSTRAINT && error.effect == goossql::EFFECT_TRANSACTION_ROLLED_BACK);
    assert(rows(connection) == 0);
    assert(goossql::reset(insert) == goossql::OK);
    let each = goossql::execute_many(insert,sets,goossql::EACH_AUTOCOMMIT);
    assert(each.status == goossql::CONSTRAINT && each.completed == 1 && each.failed_index == 1 && rows(connection) == 1);
    assert(goossql::finalize(insert).status == goossql::OK);
    let sql = "SELECT name FROM item WHERE id = ?";
    let mismatch = goossql::query(connection,sql);
    assert(mismatch.status == goossql::MISUSE && goossql::error_info(connection).status == goossql::MISUSE);
    let key = [one];
    let queried = goossql::query(connection,sql,key); assert(queried.status == goossql::ROW);
    var statement = queried.statement;
    var output: u8[5] = [0;5];
    assert(goossql::column(statement,0,output).status == goossql::OK && output == "café");
    assert(goossql::finalize(statement).status == goossql::OK);
    let rejected = goossql::query(connection,"DELETE FROM item");
    assert(rejected.status == goossql::MISUSE && rows(connection) == 1);
    let before = goossql::transaction_state(connection);
    assert(before.status == goossql::OK && before.state == goossql::STATE_AUTOCOMMIT);
    command(connection,"BEGIN");
    let during = goossql::transaction_state(connection);
    assert(during.status == goossql::OK && during.state == goossql::STATE_TRANSACTION);
    command(connection,"ROLLBACK");
    assert(goossql::transaction_state(connection).state == goossql::STATE_AUTOCOMMIT);
}

fn administration(connection: goossql::Connection, directory: const u8[:], capabilities: goossql::Capabilities) {
    command(connection,"CREATE INDEX item_name ON item(name)");
    let quick = goossql::integrity_check(connection,goossql::AdministrationOptions { integrity: goossql::INTEGRITY_QUICK });
    assert(quick.status == goossql::OK && quick.report.pages_read >= 3 && quick.report.rows_checked == 0);
    let full = goossql::integrity_check(connection);
    assert(full.status == goossql::OK && full.report.rows_checked >= 1 && full.report.index_entries >= 1);
    var invalid = full.cleanup;
    assert(goossql::retry_job_cleanup(invalid) == goossql::MISUSE);
    assert(goossql::backup_step(invalid,1).status == goossql::MISUSE);
    assert(goossql::backup_progress(invalid).status == goossql::MISUSE);
    assert(goossql::backup_finish(invalid).status == goossql::MISUSE);
    assert(goossql::backup_cancel(invalid).status == goossql::MISUSE);
    let unbacked = goossql::backup_begin(connection,directory,"backup.gs");
    assert(unbacked.status == goossql::MISUSE && unbacked.job.token.object_id == 0);
    let unsupported = goossql::backup(connection,directory,"backup.gs");
    assert(unsupported.status == goossql::MISUSE && unsupported.job.token.object_id == 0);
    assert(goossql::compact_to(connection,directory,"compact.gs").status == goossql::MISUSE);
    assert(goossql::restore_begin(connection,directory,"restored.gs").status == goossql::MISUSE);
    assert(goossql::restore(connection,directory,"restored.gs").status == goossql::MISUSE);
    let invalid_path = goossql::create_at(directory,"../escape.gs");
    assert(invalid_path.status == goossql::MISUSE && invalid_path.diagnostic.status == goossql::MISUSE);
    let result = goossql::create_at(directory,"facade-test.gs");
    var native = result.connection;
    if capabilities.qualified_durable {
        assert(result.status == goossql::OK);
        command(native,"CREATE TABLE t(id BIGINT PRIMARY KEY)");
        assert(goossql::close(native).status == goossql::OK);
        var path: u8[>..] = [];
        path.append(directory); path.append("/facade-test.gs");
        assert(delete_file(path));
        path.append(".gslock"); assert(delete_file(path));
    } else {
        assert(result.status == goossql::UNSUPPORTED && result.diagnostic.status == goossql::UNSUPPORTED);
        if native.token.object_id != 0 { assert(goossql::close(native).status == goossql::OK); }
    }
}

extern fn verify_and_release(schema: goossql::ArrowSchema&, array: goossql::ArrowArray&) -> i32 = "goossql_fixture_verify_and_release";

extern fn host_definition(provider: u32, out: goossql::NativeHostDefinition&) = "gs_query_source_definition";
extern fn host_count(field: u32) -> u64 = "gs_query_source_count";
fn host(connection: goossql::Connection) {
    var scalar_definition = goossql::NativeHostDefinition {};
    host_definition(0,scalar_definition);
    let created = goossql::register_scalar(connection,"echo",scalar_definition); assert(created.status == goossql::OK);
    var scalar = created.handle;
    let echoed = goossql::query(connection,"SELECT echo('é')"); assert(echoed.status == goossql::ROW);
    var statement = echoed.statement; var text: u8[7] = [0;7];
    assert(goossql::column(statement,0,text).status == goossql::OK && text == "echo:é");
    assert(goossql::finalize(statement).status == goossql::OK);
    assert(goossql::unregister(scalar).status == goossql::OK);
    assert(goossql::unregister(scalar).status == goossql::MISUSE);

    var provider_definition = goossql::NativeHostDefinition {};
    host_definition(1,provider_definition);
    let registered = goossql::register_table_function(connection,"p",provider_definition);
    assert(registered.status == goossql::OK); var provider = registered.handle;
    let active = goossql::query(connection,"SELECT n FROM p()"); assert(active.status == goossql::ROW);
    statement = active.statement;
    let first = goossql::column(statement,0);
    assert(first.status == goossql::OK && !first.is_null && first.integer == 1);
    assert(host_count(0) == 1 && host_count(2) == 0);
    assert(goossql::unregister(provider).status == goossql::BUSY);
    assert(goossql::step(statement) == goossql::ROW && goossql::column(statement,0).is_null);
    assert(goossql::finalize(statement).status == goossql::OK && host_count(2) == 1);
    assert(goossql::unregister(provider).status == goossql::OK);
}

fn arrow(connection: goossql::Connection, batch: goossql::ArrowBatch&) {
    let prepared = goossql::prepare(connection,"SELECT id,name FROM item ORDER BY id");
    assert(prepared.status == goossql::OK); var statement = prepared.statement;
    let first = goossql::step_batch(statement,8,4096,batch);
    assert(first.status == goossql::ROW && first.rows == 1);
    assert(goossql::release_arrow(batch) == goossql::OK);
    assert(goossql::reset(statement) == goossql::OK);
    let second = goossql::step_batch(statement,8,4096,batch);
    assert(second.status == goossql::ROW && second.rows == 1);
    assert(goossql::step_batch(statement,8,4096,batch).status == goossql::MISUSE);
    assert(goossql::finalize(statement).status == goossql::OK);
}

fn cancellation(connection: goossql::Connection) {
    var token = goossql::CancelToken {};
    assert(goossql::cancel_token_create(token) == goossql::OK);
    let first = goossql::cancel_generation(token); assert(first.status == goossql::OK && first.count != 0);
    goossql::cancel_request(token,first.count);
    var options = goossql::PrepareOptions {};
    goossql::use_cancel_token(options.operation,token);
    let rejected = goossql::prepare(connection,"SELECT 1",options);
    assert(rejected.status == goossql::CANCELLED && rejected.statement.token.object_id == 0);
    let next = goossql::cancel_reset(token); assert(next.status == goossql::OK && next.count != first.count);
    goossql::cancel_request(token,first.count);
    let ready = goossql::prepare(connection,"SELECT 2",options); assert(ready.status == goossql::OK);
    var statement = ready.statement;
    assert(goossql::cancel_token_destroy(token) == goossql::BUSY);
    assert(goossql::step(statement) == goossql::ROW && goossql::column(statement,0).integer == 2);
    assert(goossql::finalize(statement).status == goossql::OK);
    assert(goossql::cancel_token_destroy(token) == goossql::OK);
}

fn main() {
    assert(goossql::init().status == goossql::OK);
    let opened = goossql::open_memory(); assert(opened.status == goossql::OK);
    var connection = opened.connection;
    var limits = goossql::Limits {};
    assert(goossql::get_limits(connection,limits) == goossql::OK);
    limits.query += 65536;
    assert(goossql::set_limits(connection,limits) == goossql::OK);
    var readback = goossql::Limits {};
    assert(goossql::get_limits(connection,readback) == goossql::OK && readback.query == limits.query);
    let caps = goossql::capabilities();
    assert(caps.status == goossql::OK && caps.implemented_primitives != 0);
    assert((caps.qualified_primitives & caps.implemented_primitives) == caps.qualified_primitives);
    let refused = goossql::prepare(connection,"SELECT 1.0 / 2.0");
    assert(refused.status == goossql::UNSUPPORTED && refused.statement.token.object_id == 0);
    let expected_hint = "Use DECIMAL_DIV(a,b,literal_scale) for DECIMAL division";
    var hint: u8[..] = [..expected_hint.len]; hint.resize(expected_hint.len,0);
    let copied = goossql::error_message_copy(connection,hint);
    assert(copied.status == goossql::OK && copied.bytes == expected_hint.len && hint == expected_hint);
    let prepared = goossql::prepare(connection,"SELECT CAST(:text AS TEXT) AS payload",goossql::PrepareOptions {});
    assert(prepared.status == goossql::OK); var statement = prepared.statement;
    assert(goossql::parameter_count(statement).count == 1);
    var name: u8[4] = [0;4];
    let parameter = goossql::parameter(statement,1,name);
    assert(parameter.status == goossql::OK && parameter.descriptor.tag == goossql::TEXT && name == "text");
    var original: u8[3] = ['A',195,169];
    let descriptor = parameter.descriptor;
    assert(goossql::bind(statement,"text",goossql::Value { descriptor: descriptor, is_null: false, bytes: original }) == goossql::OK);
    original[0] = 'B';
    assert(goossql::step(statement) == goossql::ROW);
    assert(goossql::close(connection).status == goossql::BUSY);
    for bit in 64 {
        let mask = 1 as u64 << bit;
        for field in 2 {
            var forged = statement;
            if field == 0 { forged.token.runtime_id ^= mask; } else { forged.token.object_id ^= mask; }
            var blocked: u8[3] = [7;3];
            assert(goossql::column(forged,0,blocked).status == goossql::MISUSE &&
                blocked[0] == 7 && blocked[1] == 7 && blocked[2] == 7);
            assert(goossql::reset(forged) == goossql::MISUSE && goossql::finalize(forged).status == goossql::MISUSE);
        }
    }
    var statement_as_connection = goossql::Connection { token: statement.token };
    assert(goossql::close(statement_as_connection).status == goossql::MISUSE);
    var short: u8[2] = [9;2];
    let refused = goossql::column(statement,0,short);
    assert(refused.status == goossql::MISUSE && refused.bytes == 3 && short[0] == 9 && short[1] == 9);
    var bytes: u8[3] = [0;3];
    let value = goossql::column(statement,0,bytes);
    assert(value.status == goossql::OK && value.descriptor.tag == goossql::TEXT && !value.is_null && bytes == "Aé");
    assert(goossql::step(statement) == goossql::DONE);
    assert(goossql::reset(statement) == goossql::OK);
    assert(goossql::step(statement) == goossql::ROW);
    assert(goossql::column(statement,0,bytes).status == goossql::OK && bytes == "Aé");
    assert(goossql::step(statement) == goossql::DONE);
    assert(goossql::reset(statement) == goossql::OK && goossql::clear_bindings(statement) == goossql::OK);
    assert(goossql::step(statement) == goossql::MISUSE);
    let stale = statement;
    assert(goossql::finalize(statement).status == goossql::OK);
    assert(goossql::step(stale) == goossql::MISUSE && bytes == "Aé");
    var invalid = stale; invalid.token.object_id = 18446744073709551615;
    assert(goossql::reset(invalid) == goossql::MISUSE);
    typed_inputs(connection);
    let argv = args(); assert(argv.len == 2);
    administration(connection,argv[1],caps);
    cancellation(connection);
    assert(goossql::set_temporary_directory(connection,argv[1]) == goossql::OK);
    var usage = goossql::MemoryStats {};
    assert(goossql::memory_stats(connection,usage) == goossql::OK && usage.live[goossql::MEMORY_PRIVATE_DATABASE] != 0);
    host(connection);
    var batch = goossql::ArrowBatch {};
    arrow(connection,batch);
    assert(goossql::close(connection).status == goossql::OK);
    assert(goossql::get_limits(connection,readback) == goossql::MISUSE);
    assert(goossql::shutdown().status == goossql::BUSY);
    assert(verify_and_release(batch.schema,batch.array) == goossql::OK);
    assert(goossql::shutdown().status == goossql::OK);
    print("Goose API copied bindings/rows, exact-size rejection, busy close, stale handles, typed query, administration, provider and Arrow ownership passed");
}
