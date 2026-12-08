import os;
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
fn mutation_error(statement: gs_runtime::Handle&, subcode: u32, effect: i32) {
    assert(gs_engine_statement::step(statement) == gs_catalog::CONSTRAINT);
    let info = gs_engine_statement::error_info(statement);
    assert(info.status == gs_catalog::CONSTRAINT && info.subcode == subcode && info.effect == effect);
    assert(info.cleanup_status == 0 && info.rollback_status == 0 && info.restore_status == 0);
    finalized(statement);
}
fn trigger_returning(connection: gs_runtime::Handle) {
    executed(connection,"CREATE TABLE account(id BIGINT PRIMARY KEY)");
    executed(connection,"CREATE TABLE detail(id BIGINT PRIMARY KEY, parent BIGINT REFERENCES account(id) DEFERRABLE INITIALLY DEFERRED, amount BIGINT)");
    executed(connection,"CREATE TABLE audit(id BIGINT, amount BIGINT)");
    executed(connection,"CREATE TRIGGER audit_detail AFTER INSERT ON detail FOR EACH ROW BEGIN INSERT INTO audit VALUES(NEW.id,NEW.amount); UPDATE detail SET amount=NEW.amount+7 WHERE id=NEW.id; END");
    var returning = prepared(connection,"INSERT INTO detail VALUES(1,10,20) RETURNING id,amount");
    mutation_error(returning,gs_error::FOREIGN_KEY,gs_recovery::TRANSACTION_ROLLED_BACK);
    assert(scalar(connection,"SELECT COUNT(*) FROM detail") == 0 && scalar(connection,"SELECT COUNT(*) FROM audit") == 0);
    assert(gs_engine_connection::transaction_state(connection).state == gs_engine_connection::STATE_AUTOCOMMIT);

    executed(connection,"BEGIN");
    returning = prepared(connection,"INSERT INTO detail VALUES(2,10,23) RETURNING id,amount");
    assert(gs_engine_statement::step(returning) == 1 && integer(returning) == 2 && integer(returning,1) == 23);
    assert(gs_engine_statement::affected_rows(returning).count == 1);
    finalized(returning);
    var commit = prepared(connection,"COMMIT");
    mutation_error(commit,gs_error::FOREIGN_KEY,gs_recovery::TRANSACTION_OPEN);
    assert(gs_engine_connection::transaction_state(connection).state == gs_engine_connection::STATE_TRANSACTION);
    assert(scalar(connection,"SELECT amount FROM detail WHERE id=2") == 30);
    assert(scalar(connection,"SELECT amount FROM audit WHERE id=2") == 23);
    executed(connection,"INSERT INTO account VALUES(10)");
    executed(connection,"COMMIT");
    assert(gs_engine_connection::transaction_state(connection).state == gs_engine_connection::STATE_AUTOCOMMIT);
    assert(scalar(connection,"SELECT amount FROM detail WHERE id=2") == 30 && scalar(connection,"SELECT COUNT(*) FROM audit") == 1);
}
fn changes_since_analyze(connection: gs_runtime::Handle, name: const u8[:]) -> u64 {
    let index = gs_engine_connection::context_index(connection); assert(index >= 0);
    let schema = gs_catalog::view(gs_engine_runtime::connections.contexts[index].cache);
    let table = gs_catalog::resolve_name(schema,gs_catalog::Name { bytes: name },gs_catalog::TABLE);
    assert(table.status == 0);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let stats = gs_query_catalog::table_statistics(schema,table.id,meter,context,gs_work::uninterrupted);
    assert(stats.status == 0 && !stats.summary.absent);
    return stats.summary.changes_since_analyze;
}
fn cascade_generated(connection: gs_runtime::Handle) {
    executed(connection,"CREATE TABLE parent_key(k BIGINT PRIMARY KEY)");
    executed(connection,"CREATE TABLE derived_child(p BIGINT REFERENCES parent_key(k) ON UPDATE CASCADE,g BIGINT GENERATED ALWAYS AS (p+100) STORED,v BIGINT GENERATED ALWAYS AS (g*2) VIRTUAL)");
    executed(connection,"CREATE UNIQUE INDEX child_generated ON derived_child(g) INCLUDE (p)");
    executed(connection,"CREATE TABLE generated_log(previous_g BIGINT,updated_g BIGINT,calculated BIGINT)");
    executed(connection,"CREATE TRIGGER generated_update AFTER UPDATE ON derived_child FOR EACH ROW BEGIN INSERT INTO generated_log VALUES(OLD.g,NEW.g,NEW.v); END");
    executed(connection,"INSERT INTO parent_key VALUES(1)");
    executed(connection,"INSERT INTO derived_child(p) VALUES(1)");
    executed(connection,"ANALYZE parent_key");
    executed(connection,"ANALYZE derived_child");
    executed(connection,"ANALYZE generated_log");
    executed(connection,"INSERT INTO parent_key VALUES(1) ON CONFLICT(k) DO NOTHING");
    assert(changes_since_analyze(connection,"parent_key") == 0);
    executed(connection,"BEGIN");
    executed(connection,"SAVEPOINT before_cascade");
    executed(connection,"UPDATE parent_key SET k=9 WHERE k=1");
    assert(scalar(connection,"SELECT v FROM derived_child WHERE g=109 AND p=9") == 218);
    assert(scalar(connection,"SELECT calculated FROM generated_log WHERE previous_g=101 AND updated_g=109") == 218);
    assert(scalar(connection,"SELECT COUNT(*) FROM derived_child WHERE g=101") == 0);
    for name in ["parent_key","derived_child","generated_log"] {
        assert(changes_since_analyze(connection,name) == 1);
    }
    executed(connection,"ROLLBACK TO before_cascade");
    assert(scalar(connection,"SELECT v FROM derived_child WHERE g=101 AND p=1") == 202);
    assert(scalar(connection,"SELECT COUNT(*) FROM derived_child WHERE g=109") == 0);
    assert(scalar(connection,"SELECT COUNT(*) FROM generated_log") == 0);
    for name in ["parent_key","derived_child","generated_log"] {
        assert(changes_since_analyze(connection,name) == 0);
    }
    executed(connection,"RELEASE before_cascade");
    executed(connection,"UPDATE parent_key SET k=3 WHERE k=1");
    executed(connection,"COMMIT");
    assert(scalar(connection,"SELECT v FROM derived_child WHERE g=103 AND p=3") == 206);
    assert(scalar(connection,"SELECT calculated FROM generated_log WHERE previous_g=101 AND updated_g=103") == 206);
    for name in ["parent_key","derived_child","generated_log"] {
        assert(changes_since_analyze(connection,name) == 1);
    }
}
fn partial_membership(connection: gs_runtime::Handle) {
    executed(connection,"CREATE TABLE offers(id BIGINT PRIMARY KEY, price BIGINT, active BOOLEAN, payload BIGINT)");
    executed(connection,"CREATE UNIQUE INDEX live_price ON offers(price+1) INCLUDE (payload) WHERE active");
    executed(connection,"INSERT INTO offers VALUES(1,5,TRUE,11),(2,5,FALSE,22),(3,5,NULL,33)");
    var conflict = prepared(connection,"UPDATE offers SET active=TRUE WHERE id=2");
    mutation_error(conflict,gs_error::UNIQUE,gs_recovery::TRANSACTION_ROLLED_BACK);
    assert(scalar(connection,"SELECT payload FROM offers WHERE active AND price+1=6") == 11);
    executed(connection,"BEGIN");
    executed(connection,"SAVEPOINT membership");
    executed(connection,"UPDATE offers SET active=FALSE WHERE id=1");
    executed(connection,"UPDATE offers SET active=TRUE,payload=26 WHERE id=2");
    assert(scalar(connection,"SELECT payload FROM offers WHERE active AND price+1=6") == 26);
    assert(scalar(connection,"SELECT payload FROM offers WHERE CASE WHEN active THEN price+1 ELSE CAST(NULL AS BIGINT) END=6") == 26);
    conflict = prepared(connection,"UPDATE offers SET active=TRUE WHERE id=3");
    mutation_error(conflict,gs_error::UNIQUE,gs_recovery::STATEMENT_ROLLED_BACK);
    assert(scalar(connection,"SELECT COUNT(*) FROM offers WHERE active IS NULL") == 1);
    executed(connection,"ROLLBACK TO membership");
    assert(scalar(connection,"SELECT payload FROM offers WHERE active AND price+1=6") == 11);
    assert(scalar(connection,"SELECT payload FROM offers WHERE CASE WHEN active THEN price+1 ELSE CAST(NULL AS BIGINT) END=6") == 11);
    executed(connection,"RELEASE membership");
    executed(connection,"COMMIT");
}
fn covering_cells(connection: gs_runtime::Handle) {
    executed(connection,"CREATE TABLE indexed_payload(k BIGINT, payload BLOB, wide BLOB)");
    executed(connection,"CREATE UNIQUE INDEX by_payload_key ON indexed_payload(k DESC) INCLUDE (payload)");
    // 16-byte cell header + 9-byte BIGINT key + 17-byte single-field row
    // directory + 1,958 bytes of payload is exactly 2,000 bytes.
    var blob: u8[1959] = [66;1959];
    var wide: u8[5000] = [77;5000];
    var inserting = prepared(connection,"INSERT INTO indexed_payload VALUES(CAST(? AS BIGINT),CAST(? AS BLOB),CAST(? AS BLOB))");
    var key = gs_value::Value { is_null: false };
    var payload = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: blob[..1958] };
    let wide_value = gs_value::Value { descriptor: payload.descriptor, is_null: false, bytes: wide[..] };
    for i in 3 {
        key.integer = i + 1;
        assert(gs_engine_statement::bind(inserting,1,key) == 0 && gs_engine_statement::bind(inserting,2,payload) == 0 &&
            gs_engine_statement::bind(inserting,3,wide_value) == 0);
        assert(gs_engine_statement::step(inserting) == 2 && gs_engine_statement::reset(inserting) == 0);
    }
    finalized(inserting);
    var options = gs_statement_options::Options {};
    options.execution.hard_row_bytes = 4096; options.execution.expression_bytes = 4096;
    options.source.row_bytes = 4096; options.source.expression_bytes = 4096;
    let covering = gs_engine_statement::prepare_with_options(connection,"SELECT payload,k FROM indexed_payload WHERE k=2",options);
    assert(covering.status == 0); var reading = covering.handle;
    assert(gs_engine_statement::step(reading) == 1 && integer(reading,1) == 2);
    let fetched = gs_engine_statement::column(reading,0);
    assert(fetched.status == 0 && !fetched.value.is_null && fetched.value.bytes == blob[..1958]);
    assert(gs_engine_statement::step(reading) == 2);
    assert(gs_engine_statement::counters(reading).value.counters.index_probes > 0);
    finalized(reading);
    // The noncovered field forces a base-row read exceeding the same bound.
    let uncovered = gs_engine_statement::prepare_with_options(connection,"SELECT wide FROM indexed_payload WHERE k=2",options);
    assert(uncovered.status == 0); reading = uncovered.handle;
    assert(gs_engine_statement::step(reading) == gs_memory::LIMIT);
    let refusal = gs_engine_statement::error_info(reading);
    assert(refusal.subcode == gs_error::ROW_BYTES && refusal.required == 6991 && refusal.available == 4096);
    finalized(reading);
    assert(scalar(connection,"SELECT OCTET_LENGTH(payload) FROM indexed_payload WHERE CASE WHEN k=2 THEN TRUE ELSE FALSE END") == 1958);

    executed(connection,"BEGIN"); executed(connection,"SAVEPOINT before_payload");
    executed(connection,"UPDATE indexed_payload SET payload=X'00ff' WHERE k=2");
    assert(scalar(connection,"SELECT OCTET_LENGTH(payload) FROM indexed_payload WHERE k=2") == 2);
    executed(connection,"ROLLBACK TO before_payload");
    assert(scalar(connection,"SELECT OCTET_LENGTH(payload) FROM indexed_payload WHERE k=2") == 1958);
    executed(connection,"RELEASE before_payload"); executed(connection,"COMMIT");
    var updating = prepared(connection,"UPDATE indexed_payload SET payload=CAST(? AS BLOB) WHERE k=2");
    payload.bytes = blob[..]; assert(gs_engine_statement::bind(updating,1,payload) == 0);
    assert(gs_engine_statement::step(updating) == gs_memory::LIMIT);
    let too_large = gs_engine_statement::error_info(updating);
    assert(too_large.subcode == gs_error::INDEX_CELL && too_large.effect == gs_recovery::TRANSACTION_ROLLED_BACK);
    finalized(updating);
    assert(scalar(connection,"SELECT OCTET_LENGTH(payload) FROM indexed_payload WHERE k=2") == 1958);

    executed(connection,"CREATE INDEX a_partial ON indexed_payload(k) INCLUDE(payload) WHERE k<3");
    executed(connection,"ANALYZE indexed_payload");
    let full = gs_engine_statement::prepare_with_options(connection,"SELECT COUNT(*), SUM(OCTET_LENGTH(payload)) FROM indexed_payload",options);
    assert(full.status == 0); reading = full.handle;
    assert(gs_engine_statement::step(reading) == 1 && integer(reading) == 3 && integer(reading,1) == 3 * 1958);
    assert(gs_engine_statement::step(reading) == 2);
    let scan = gs_engine_statement::counters(reading);
    assert(scan.status == 0 && scan.value.counters.index_probes == 1 && scan.value.counters.rows_scanned == 3);
    finalized(reading);

    let reversed = gs_engine_statement::prepare_with_options(connection,
        "SELECT k FROM indexed_payload WHERE k>=1 AND k<=3 ORDER BY k DESC",options);
    assert(reversed.status == 0); reading = reversed.handle;
    for k in [3,2,1] { assert(gs_engine_statement::step(reading) == 1 && integer(reading) == k); }
    assert(gs_engine_statement::step(reading) == 2);
    let traversal = gs_engine_statement::counters(reading).value.counters;
    assert(traversal.index_probes == 1 && traversal.rows_scanned == 3 && traversal.sort_runs == 0);
    finalized(reading);
}

fn bound_count(connection: gs_runtime::Handle, sql: const u8[:], key: gs_value::Value, expected: i64, probe: bool) {
    var statement = prepared(connection,sql);
    assert(gs_engine_statement::bind(statement,1,key) == 0);
    assert(gs_engine_statement::step(statement) == 1 && integer(statement) == expected);
    assert(gs_engine_statement::step(statement) == 2);
    if probe { assert(gs_engine_statement::counters(statement).value.counters.index_probes > 0); }
    finalized(statement);
}

fn long_index_bounds(connection: gs_runtime::Handle) {
    let operators = ["=", "<", "<=", ">", ">="];
    let oversized = [0,2,2,1,1]; let exactly_full = [1,1,2,1,2];
    let text_type = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let text: u8[1022] = [109;1022];
    let text_edge = gs_value::Value { descriptor: text_type, is_null: false, bytes: text[..1021] };
    let text_bound = gs_value::Value { descriptor: text_type, is_null: false, bytes: text[..] };
    executed(connection,"CREATE TABLE text_bounds(k TEXT)");
    executed(connection,"INSERT INTO text_bounds VALUES ('a'),('z'),(NULL)");
    var statement = prepared(connection,"INSERT INTO text_bounds VALUES (?)");
    assert(gs_engine_statement::bind(statement,1,text_edge) == 0 && gs_engine_statement::step(statement) == 2);
    finalized(statement);
    for descending in 2 {
        executed(connection,if descending == 0 { "CREATE INDEX text_bound ON text_bounds(k ASC)" }
            else { "CREATE INDEX text_bound ON text_bounds(k DESC)" });
        for i in operators.len {
            let op = operators[i];
            bound_count(connection,str("SELECT COUNT(*) FROM text_bounds WHERE k ",op," ?"),text_bound,oversized[i],i != 0);
            bound_count(connection,str("SELECT COUNT(*) FROM text_bounds WHERE CASE WHEN k ",op," ? THEN TRUE ELSE FALSE END"),text_bound,oversized[i],false);
            bound_count(connection,str("SELECT COUNT(*) FROM text_bounds WHERE k ",op," ?"),text_edge,exactly_full[i],true);
        }
        executed(connection,"DROP INDEX text_bound");
    }

    // The prefix from the first term plus the second's encodings fills the
    // endpoint in the middle of a two-byte zero escape. Adjacent g=2 rows
    // must not leak across the synthesized cutoff.
    executed(connection,"CREATE TABLE blob_bounds(g BIGINT, k BLOB)");
    executed(connection,"CREATE INDEX blob_bound ON blob_bounds(g, k DESC)");
    executed(connection,"INSERT INTO blob_bounds VALUES (1,X'61'),(2,X'61'),(1,NULL)");
    var key_edge: u8[507] = [0;507]; key_edge[0] = 109; key_edge[506] = 49;
    var key_bound: u8[508] = [0;508]; key_bound[0] = 109;
    let blob_type = gs_value::Type { tag: gs_value::BLOB };
    statement = prepared(connection,"INSERT INTO blob_bounds VALUES (1,?)");
    assert(gs_engine_statement::bind(statement,1,gs_value::Value { descriptor: blob_type, is_null: false, bytes: key_edge[..] }) == 0);
    assert(gs_engine_statement::step(statement) == 2); finalized(statement);
    let bound = gs_value::Value { descriptor: blob_type, is_null: false, bytes: key_bound[..] };
    let expected = [0,1,1,1,1];
    for i in operators.len {
        bound_count(connection,str("SELECT COUNT(*) FROM blob_bounds WHERE g=1 AND k ",operators[i]," ?"),bound,expected[i],i != 0);
        bound_count(connection,str("SELECT COUNT(*) FROM blob_bounds WHERE CASE WHEN g=1 AND k ",operators[i]," ? THEN TRUE ELSE FALSE END"),bound,expected[i],false);
    }
}

fn ordered_values(connection: gs_runtime::Handle, sql: const u8[:], rows: const i64[:], scanned: u64, index_order: bool, reference: bool) {
    var options = gs_statement_options::Options {}; options.execution.reference = reference;
    let query = gs_engine_statement::prepare_with_options(connection,sql,options);
    if query.status != 0 { print(sql," ordered prepare=",query.status); }
    assert(query.status == 0); var reading = query.handle;
    for expected in rows {
        let next = gs_engine_statement::step(reading);
        if next != 1 { print(sql," ordered step=",next); }
        assert(next == 1 && integer(reading) == expected);
    }
    assert(gs_engine_statement::step(reading) == 2);
    let measured = gs_engine_statement::counters(reading);
    assert(measured.status == 0); let counters = measured.value.counters;
    let ordered = if reference { counters.index_probes == 0 } else { (counters.sort_runs == 0) == index_order };
    if counters.rows_scanned != scanned || !ordered {
        print(sql," reference=",reference," scanned=",counters.rows_scanned," sort runs=",counters.sort_runs," index probes=",counters.index_probes);
    }
    assert(counters.rows_scanned == scanned && ordered);
    if index_order { assert(counters.index_probes == 1); }
    finalized(reading);
}

fn ordered_indexes(connection: gs_runtime::Handle) {
    executed(connection,"CREATE TABLE ordered_rows(g BIGINT,k BIGINT,id BIGINT,extra BIGINT)");
    executed(connection,"CREATE INDEX ix_ordered ON ordered_rows(g,k DESC,id) INCLUDE(extra)");
    executed(connection,"INSERT INTO ordered_rows VALUES(1,9,19,1),(1,NULL,10,1),(2,30,20,1),(NULL,40,40,1),(1,5,15,1),(1,7,17,1),(NULL,42,42,1)");
    let first = "SELECT id FROM ordered_rows WHERE g=1 ORDER BY k DESC,id LIMIT 2";
    ordered_values(connection,first,[10,19],2,true,false);
    ordered_values(connection,first,[10,19],7,false,true);
    let reverse = "SELECT id FROM ordered_rows WHERE g=1 AND k>=5 AND k<9 ORDER BY k ASC,id DESC LIMIT 1 OFFSET 1";
    ordered_values(connection,reverse,[17],2,true,false);
    ordered_values(connection,reverse,[17],7,false,true);
    let full = "SELECT id FROM ordered_rows ORDER BY g DESC,k ASC,id DESC LIMIT 2";
    ordered_values(connection,full,[40,42],2,true,false);
    ordered_values(connection,full,[40,42],7,false,true);
    ordered_values(connection,"SELECT id FROM ordered_rows WHERE g IS NULL ORDER BY k ASC,id DESC",[40,42],2,true,false);
    ordered_values(connection,"SELECT id FROM ordered_rows WHERE g=1 ORDER BY g DESC NULLS LAST,k DESC,id LIMIT 1",[10],1,true,false);
    ordered_values(connection,"SELECT id FROM ordered_rows WHERE g=1 ORDER BY k DESC NULLS LAST,id LIMIT 1",[19],4,false,false);
    ordered_values(connection,"SELECT id FROM ordered_rows WHERE g=1 ORDER BY k ASC,id ASC LIMIT 1",[15],4,false,false);
    ordered_values(connection,"SELECT id FROM ordered_rows ORDER BY k DESC,id LIMIT 2",[10,42],7,false,false);
    var empty = prepared(connection,"SELECT id FROM ordered_rows WHERE g=4 ORDER BY k ASC,id DESC");
    assert(gs_engine_statement::step(empty) == 2); finalized(empty);
    // Sorting must not become lazy when projection might raise an error.
    var failing = prepared(connection,"SELECT id,10/(id-20) FROM ordered_rows ORDER BY g,k DESC,id LIMIT 1");
    assert(gs_engine_statement::step(failing) == gs_expression::RANGE); finalized(failing);
}

fn index_call_arity(connection: gs_runtime::Handle) {
    executed(connection,"CREATE TABLE call_arity(id BIGINT,s TEXT)");
    executed(connection,"INSERT INTO call_arity VALUES(1,'a'),(2,'ab'),(3,'abc'),(4,NULL),(5,'b')");
    executed(connection,"CREATE INDEX call_short ON call_arity(SUBSTRING(s,1))");
    assert(scalar(connection,"SELECT COUNT(*) FROM call_arity WHERE SUBSTRING(s,1,1)='a'") == 3);
    assert(scalar(connection,"SELECT COUNT(*) FROM call_arity WHERE SUBSTRING(s,1)='a'") == 1);
    executed(connection,"DROP INDEX call_short");
    executed(connection,"CREATE INDEX call_partial ON call_arity(id) WHERE SUBSTRING(s,1)='a'");
    assert(scalar(connection,"SELECT COUNT(*) FROM call_arity WHERE SUBSTRING(s,1,1)='a' AND id>=1") == 3);
    assert(scalar(connection,"SELECT COUNT(*) FROM call_arity WHERE SUBSTRING(s,1)='a' AND id>=1") == 1);
}

fn between_indexes(connection: gs_runtime::Handle) {
    // The DESC key runs backward here; both included endpoints must survive
    // while another group, NULL and k=9 do not enter the interval.
    let sql = "SELECT id FROM ordered_rows WHERE g=1 AND k BETWEEN 5 AND 7 ORDER BY k ASC,id DESC";
    ordered_values(connection,sql,[15,17],2,true,false);
    ordered_values(connection,sql,[15,17],7,false,true);
    ordered_values(connection,"SELECT id FROM ordered_rows WHERE g=1 AND k NOT BETWEEN 5 AND 7 ORDER BY k ASC,id DESC",[19],4,true,false);
    var bound = prepared(connection,"SELECT id FROM ordered_rows WHERE g=1 AND k BETWEEN ? AND ? ORDER BY k ASC,id DESC");
    let five = gs_value::Value { is_null: false, integer: 5 }; let seven = gs_value::Value { is_null: false, integer: 7 };
    assert(gs_engine_statement::bind(bound,1,five) == 0 && gs_engine_statement::bind(bound,2,seven) == 0);
    assert(gs_engine_statement::step(bound) == 1 && integer(bound) == 15);
    assert(gs_engine_statement::step(bound) == 1 && integer(bound) == 17 && gs_engine_statement::step(bound) == 2);
    assert(gs_engine_statement::counters(bound).value.counters.rows_scanned == 2);
    assert(gs_engine_statement::reset(bound) == 0);
    assert(gs_engine_statement::bind(bound,1,seven) == 0 && gs_engine_statement::bind(bound,2,five) == 0);
    assert(gs_engine_statement::step(bound) == 2 && gs_engine_statement::counters(bound).value.counters.rows_scanned == 0);
    assert(gs_engine_statement::reset(bound) == 0);
    assert(gs_engine_statement::bind(bound,1,gs_value::Value {}) == 0);
    assert(gs_engine_statement::step(bound) == 2 && gs_engine_statement::counters(bound).value.counters.rows_scanned == 0);
    finalized(bound);

    executed(connection,"CREATE TABLE partial_bounds(k BIGINT)");
    executed(connection,"INSERT INTO partial_bounds VALUES(1),(2),(3),(4),(5),(NULL)");
    executed(connection,"CREATE INDEX partial_range ON partial_bounds(k) WHERE k>=2 AND k IS NOT NULL");
    ordered_values(connection,"SELECT k FROM partial_bounds WHERE k BETWEEN 2 AND 4 ORDER BY k",[2,3,4],3,true,false);
    ordered_values(connection,"SELECT k FROM partial_bounds WHERE k BETWEEN 1 AND 4 ORDER BY k",[1,2,3,4],6,false,false);
}

fn or_index_union(connection: gs_runtime::Handle) {
    executed(connection,"CREATE TABLE disjoint_keys(a BIGINT,b BIGINT,v BIGINT)");
    executed(connection,"INSERT INTO disjoint_keys VALUES(1,7,42),(1,8,42),(2,7,42),(3,8,99),(NULL,7,43),(NULL,NULL,91)");
    executed(connection,"CREATE INDEX disjoint_a ON disjoint_keys(a)");
    executed(connection,"CREATE INDEX disjoint_b ON disjoint_keys(b) WHERE b IS NOT NULL");
    let overlap = "SELECT v FROM disjoint_keys WHERE a=1 OR b=7 ORDER BY v";
    // 5 index hits, then 4 distinct base rows, three with equal output.
    ordered_values(connection,overlap,[42,42,42,43],9,false,false);
    ordered_values(connection,overlap,[42,42,42,43],6,false,true);
    ordered_values(connection,"SELECT v FROM disjoint_keys WHERE a=1 OR b IS NULL ORDER BY v",[42,42,91],6,false,false);
    ordered_values(connection,"SELECT v FROM disjoint_keys WHERE a=1 OR v=91 ORDER BY v",[42,42,91],6,false,false);
    ordered_values(connection,"SELECT v FROM disjoint_keys WHERE a=1 OR b=7 OR a=10 OR a=11 OR a=12 OR a=13 OR a=14 OR a=15 ORDER BY v",
        [42,42,42,43],9,false,false);
    ordered_values(connection,"SELECT v FROM disjoint_keys WHERE a=1 OR b=7 OR a=10 OR a=11 OR a=12 OR a=13 OR a=14 OR a=15 OR a=16 ORDER BY v",
        [42,42,42,43],6,false,false);
    var parameters = prepared(connection,"SELECT COUNT(*) FROM disjoint_keys WHERE a=? OR b=?");
    let one = gs_value::Value { is_null: false, integer: 1 }; let seven = gs_value::Value { is_null: false, integer: 7 };
    assert(gs_engine_statement::bind(parameters,1,one) == 0 && gs_engine_statement::bind(parameters,2,seven) == 0);
    assert(gs_engine_statement::step(parameters) == 1 && integer(parameters) == 4 && gs_engine_statement::step(parameters) == 2);
    assert(gs_engine_statement::reset(parameters) == 0);
    assert(gs_engine_statement::bind(parameters,1,gs_value::Value {}) == 0);
    assert(gs_engine_statement::step(parameters) == 1 && integer(parameters) == 3 && gs_engine_statement::step(parameters) == 2);
    assert(gs_engine_statement::reset(parameters) == 0);
    assert(gs_engine_statement::bind(parameters,2,gs_value::Value {}) == 0);
    assert(gs_engine_statement::step(parameters) == 1 && integer(parameters) == 0 && gs_engine_statement::step(parameters) == 2);
    assert(gs_engine_statement::counters(parameters).value.counters.rows_scanned == 0);
    finalized(parameters);
    var fallible = prepared(connection,"SELECT v FROM disjoint_keys WHERE a=1 OR b=7 AND 1/(a-2)>0 ORDER BY v");
    assert(gs_engine_statement::step(fallible) == gs_value::RANGE);
    finalized(fallible);
    executed(connection,"CREATE TABLE disjoint_updated(v BIGINT)");
    executed(connection,"INSERT INTO disjoint_updated SELECT v FROM disjoint_keys WHERE a=1 OR b=7");
    assert(scalar(connection,"SELECT COUNT(*) FROM disjoint_updated WHERE v=42") == 3);
}

fn or_index_union_spill(connection: gs_runtime::Handle, parent: const u8[:]) {
    executed(connection,"CREATE TABLE spill_or(a BIGINT,b BIGINT)");
    executed(connection,"INSERT INTO spill_or WITH RECURSIVE ids(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM ids WHERE i<260) SELECT i,i%2 FROM ids");
    executed(connection,"CREATE INDEX spill_a ON spill_or(a)");
    executed(connection,"CREATE INDEX spill_b ON spill_or(b)");
    let sql = "SELECT COUNT(*),SUM(a) FROM spill_or WHERE a<=220 OR b=1";
    let ci = gs_engine_connection::context_index(connection);
    assert(gs_engine_connection::set_temporary_directory(connection,parent).status == 0);
    var options = gs_engine_runtime::connections.contexts[ci].statement_options;
    options.execution.memory_bytes = 4096;
    let query = gs_engine_statement::prepare_with_options(connection,sql,options);
    assert(query.status == 0); var reading = query.handle;
    let next = gs_engine_statement::step(reading);
    if next != 1 { print("OR spill step=",next); }
    assert(next == 1 && integer(reading) == 240 && integer(reading,1) == 29110);
    assert(gs_engine_statement::step(reading) == 2);
    let counters = gs_engine_statement::counters(reading).value.counters;
    assert(counters.rows_scanned == 590 && counters.spill_bytes_written > 0 && counters.spill_bytes_read > 0);
    finalized(reading);
    assert(gs_engine_connection::set_temporary_directory(connection,"").status == 0);
    print("OR access: spilled row identities match exact count and sum; all scratch files removed");
}

fn nullable_id(statement: gs_runtime::Handle, column: i64, expected: i64) {
    let result = gs_engine_statement::column(statement,column);
    assert(result.status == 0 && result.value.descriptor.tag == gs_value::BIGINT);
    if expected == 0 { assert(result.value.is_null); }
    else { assert(!result.value.is_null && result.value.integer == expected); }
}

fn hash_join_sql(connection: gs_runtime::Handle, parent: const u8[:]) {
    executed(connection,"CREATE TABLE hash_left(id BIGINT PRIMARY KEY, bucket BIGINT, code BIGINT)");
    executed(connection,"CREATE TABLE hash_right(id BIGINT PRIMARY KEY, bucket BIGINT, code BIGINT)");
    executed(connection,"INSERT INTO hash_left WITH RECURSIVE ids(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM ids WHERE i<72) SELECT i,CASE WHEN i<=64 THEN i%8 ELSE NULL END,i%3 FROM ids");
    executed(connection,"INSERT INTO hash_right WITH RECURSIVE ids(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM ids WHERE i<96) SELECT i,CASE WHEN i<=80 THEN i%8 ELSE NULL END,i%3 FROM ids");
    var expected: i64[3] = [0;3]; var right_matched: bool[96] = [false;96];
    var bag: i64[2][384] = [[0,0];384];
    for a in 72 {
        var any = false;
        for z in 96 {
            if a < 64 && z < 80 && a <= z && a % 24 == z % 24 {
                any = true; right_matched[z] = true;
                bag[expected[0]] = [a + 1,z + 1];
                expected[0] += 1; expected[1] += a + 1; expected[2] += z + 1;
            }
        }
        if !any { bag[expected[0]] = [a + 1,0]; expected[0] += 1; expected[1] += a + 1; }
    }
    for z in 96 {
        if !right_matched[z] { bag[expected[0]] = [0,z + 1]; expected[0] += 1; expected[2] += z + 1; }
    }
    let sql = "SELECT COUNT(*),SUM(COALESCE(a.id,0)),SUM(COALESCE(b.id,0)) FROM hash_left a FULL JOIN hash_right b ON b.bucket=a.bucket AND a.id<=b.id AND a.code=b.code";
    let pairs = "SELECT a.id,b.id FROM hash_left a FULL JOIN hash_right b ON b.bucket=a.bucket AND a.id<=b.id AND a.code=b.code ORDER BY a.id NULLS LAST,b.id NULLS LAST";
    if parent.len != 0 { assert(gs_engine_connection::set_temporary_directory(connection,parent).status == 0); }
    let ci = gs_engine_connection::context_index(connection);
    var optimized: u64 = 0;
    for mode in (if parent.len == 0 { 2 } else { 3 }) {
        var options = gs_engine_runtime::connections.contexts[ci].statement_options;
        options.execution.reference = mode == 1;
        if mode == 2 { options.execution.memory_bytes = 4096; }
        let query = gs_engine_statement::prepare_with_options(connection,sql,options);
        assert(query.status == 0); var reading = query.handle;
        let status = gs_engine_statement::step(reading);
        if status != 1 { print("SQL hash FULL JOIN mode=",mode," status=",status); }
        assert(status == 1);
        for k in expected.len { assert(integer(reading,k) == expected[k]); }
        assert(gs_engine_statement::step(reading) == 2);
        let counters = gs_engine_statement::counters(reading).value.counters;
        if mode == 0 { optimized = counters.work_units; }
        if mode == 1 { assert(optimized < counters.work_units); }
        if mode == 2 { assert(counters.hash_partitions > 0 && counters.spill_bytes_written > 0 && counters.spill_bytes_read > 0); }
        finalized(reading);

        let ordered = gs_engine_statement::prepare_with_options(connection,pairs,options);
        assert(ordered.status == 0); reading = ordered.handle;
        for expected_pair in bag[..expected[0]] {
            assert(gs_engine_statement::step(reading) == 1);
            nullable_id(reading,0,expected_pair[0]); nullable_id(reading,1,expected_pair[1]);
        }
        assert(gs_engine_statement::step(reading) == 2);
        let physical = gs_engine_statement::counters(reading).value.counters;
        if mode == 2 { assert(physical.hash_partitions > 0 && physical.spill_bytes_written > 0 && physical.spill_bytes_read > 0); }
        finalized(reading);
    }
    if parent.len != 0 { assert(gs_engine_connection::set_temporary_directory(connection,"").status == 0); }
    print("public SQL hash FULL JOIN: duplicates, NULLs, composite residual, scan reference, and authorized partitioning passed");
}

fn reordered_join_sql(connection: gs_runtime::Handle) {
    executed(connection,"CREATE TABLE order_a(id BIGINT,k BIGINT)");
    executed(connection,"CREATE TABLE order_b(id BIGINT,k BIGINT)");
    executed(connection,"CREATE TABLE order_c(id BIGINT)");
    executed(connection,"INSERT INTO order_a WITH RECURSIVE q(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM q WHERE i<48) SELECT i,7 FROM q");
    executed(connection,"INSERT INTO order_b SELECT id,k FROM order_a");
    executed(connection,"INSERT INTO order_c VALUES(3),(NULL)");
    executed(connection,"ANALYZE order_a"); executed(connection,"ANALYZE order_b"); executed(connection,"ANALYZE order_c");
    let sql = "SELECT a.*,b.*,c.* FROM order_a a JOIN order_b b ON a.k=b.k JOIN order_c c ON b.id=c.id ORDER BY a.id";
    let ci = gs_engine_connection::context_index(connection);
    var optimized: u64 = 0;
    for mode in 4 {
        var options = gs_engine_runtime::connections.contexts[ci].statement_options;
        options.execution.reference = mode == 1;
        if mode == 2 { options.query.join_search.work = 0; }
        if mode == 3 { options.query.join_search.work = 32; }
        let query = gs_engine_statement::prepare_with_options(connection,sql,options);
        assert(query.status == 0); var reading = query.handle;
        for i in 48 {
            assert(gs_engine_statement::step(reading) == 1);
            let expected: i64[5] = [i + 1,7,3,7,3];
            for j in expected.len { assert(integer(reading,j) == expected[j]); }
        }
        assert(gs_engine_statement::step(reading) == 2);
        let counters = gs_engine_statement::counters(reading).value.counters;
        if mode == 0 { optimized = counters.work_units; }
        else { assert(optimized < counters.work_units); }
        finalized(reading);
    }
    print("reordered SQL join preserves column order, bag rows and NULLs against original and reference plans");
}

fn ordered_join_sql(connection: gs_runtime::Handle) {
    executed(connection,"CREATE TABLE sortable_join(id BIGINT,k BIGINT,probe BIGINT)");
    executed(connection,"CREATE INDEX sortable_key ON sortable_join(k,id) INCLUDE(probe)");
    executed(connection,"CREATE TABLE sorted_probe(id BIGINT PRIMARY KEY,target BIGINT)");
    executed(connection,"CREATE TABLE sorted_tail(id BIGINT PRIMARY KEY)");
    executed(connection,"INSERT INTO sortable_join WITH RECURSIVE q(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM q WHERE i<64) SELECT i,CASE WHEN i>56 THEN NULL ELSE i%8 END,1+i%8 FROM q");
    executed(connection,"INSERT INTO sorted_probe VALUES(1,8),(2,7),(3,6),(4,5),(5,4),(6,3),(7,2),(8,1)");
    executed(connection,"INSERT INTO sorted_tail SELECT id FROM sorted_probe");
    executed(connection,"ANALYZE sortable_join"); executed(connection,"ANALYZE sorted_probe"); executed(connection,"ANALYZE sorted_tail");
    let sql = "SELECT a.id AS item,b.id,c.id FROM sorted_probe b JOIN sorted_tail c ON b.target=c.id JOIN sortable_join a ON a.probe=b.id ORDER BY a.k DESC,item DESC LIMIT 3 OFFSET 3";
    let ci = gs_engine_connection::context_index(connection);
    var optimized: u64 = 0;
    for mode in 2 {
        var options = gs_engine_runtime::connections.contexts[ci].statement_options;
        options.execution.reference = mode == 1;
        let query = gs_engine_statement::prepare_with_options(connection,sql,options);
        assert(query.status == 0); var reading = query.handle;
        for i in 3 {
            let id = 61 - i; let probe = 1 + id % 8;
            assert(gs_engine_statement::step(reading) == 1);
            assert(integer(reading,0) == id && integer(reading,1) == probe && integer(reading,2) == 9 - probe);
        }
        assert(gs_engine_statement::step(reading) == 2);
        let count = gs_engine_statement::counters(reading).value.counters.rows_scanned;
        if mode == 0 { optimized = count; } else { assert(optimized < count); }
        finalized(reading);
    }
    print("ordered join LIMIT/OFFSET returns the same nullable multi-key prefix as the reference sort, visiting fewer rows");
}

fn stored_index_projection(connection: gs_runtime::Handle) {
    executed(connection,"CREATE TABLE expr_cover(g BIGINT,payload BLOB,note BIGINT)");
    executed(connection,"CREATE INDEX stored_prefix ON expr_cover(g,SUBSTRING(payload,1,8) DESC) INCLUDE(note)");
    var insertion = prepared(connection,"INSERT INTO expr_cover VALUES(1,?,17)");
    var bytes: u8[7000] = [81;7000];
    bytes[0] = 0; bytes[7] = 255;
    let payload = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: bytes[..] };
    assert(gs_engine_statement::bind(insertion,1,payload) == 0);
    assert(gs_engine_statement::step(insertion) == 2); finalized(insertion);
    executed(connection,"INSERT INTO expr_cover VALUES(2,NULL,9)");
    let exact = "SELECT SUBSTRING(payload,1,8),SUBSTRING(payload,1,8),note FROM expr_cover WHERE g=1 AND note>0";
    for mode in 2 {
        var options = gs_statement_options::Options {}; options.execution.reference = mode != 0;
        if mode == 0 {
            options.execution.hard_row_bytes = 4096; options.execution.expression_bytes = 4096;
            options.source.row_bytes = 4096; options.source.expression_bytes = 4096;
        }
        let result = gs_engine_statement::prepare_with_options(connection,exact,options);
        assert(result.status == 0); var reading = result.handle;
        let stepped = gs_engine_statement::step(reading);
        if stepped != 1 { print(exact," reference=",mode," step=",stepped); }
        assert(stepped == 1 && integer(reading,2) == 17);
        for i in 2 {
            let value = gs_engine_statement::column(reading,i);
            assert(value.status == 0 && !value.value.is_null && value.value.descriptor.tag == gs_value::BLOB &&
                value.value.bytes == bytes[..8]);
        }
        assert(gs_engine_statement::step(reading) == 2);
        let counters = gs_engine_statement::counters(reading).value.counters;
        assert(counters.index_probes == (if mode == 0 { 1 } else { 0 }));
        if mode == 0 {
            assert(counters.rows_scanned == 1);
            let mismatches = [
                "SELECT SUBSTRING(payload,1,7) FROM expr_cover WHERE g=1",
                "SELECT SUBSTRING(payload,1,8) FROM expr_cover WHERE g=1 AND OCTET_LENGTH(payload)>0",
                "SELECT SUBSTRING(payload,1,8),payload FROM expr_cover WHERE g=1"
            ];
            for sql in mismatches {
                let fallback = gs_engine_statement::prepare_with_options(connection,sql,options);
                assert(fallback.status == 0); var ordinary = fallback.handle;
                assert(gs_engine_statement::step(ordinary) == gs_memory::LIMIT); finalized(ordinary);
            }
            let nullable = gs_engine_statement::prepare_with_options(connection,
                "SELECT SUBSTRING(payload,1,8) FROM expr_cover WHERE g=2",options);
            assert(nullable.status == 0); var null_row = nullable.handle;
            assert(gs_engine_statement::step(null_row) == 1);
            let value = gs_engine_statement::column(null_row,0);
            assert(value.status == 0 && value.value.descriptor.tag == gs_value::BLOB && value.value.is_null);
            assert(gs_engine_statement::step(null_row) == 2); finalized(null_row);
        }
        finalized(reading);
    }

    executed(connection,"INSERT INTO expr_cover VALUES(1,X'0102030405060708',5),(1,NULL,41)");
    let ascending = "SELECT note FROM expr_cover WHERE g=1 ORDER BY SUBSTRING(payload,1,8) ASC LIMIT 1";
    ordered_values(connection,ascending,[17],1,true,false);
    ordered_values(connection,ascending,[17],4,false,true);
    ordered_values(connection,"SELECT note FROM expr_cover WHERE g=1 ORDER BY SUBSTRING(payload,1,8) DESC LIMIT 1",[41],1,true,false);
    ordered_values(connection,"SELECT note FROM expr_cover WHERE g=1 ORDER BY SUBSTRING(payload,1,8) ASC NULLS FIRST LIMIT 1",[41],3,false,false);
    var fallible = prepared(connection,"SELECT note,1/(note-5) FROM expr_cover WHERE g=1 ORDER BY SUBSTRING(payload,1,8) ASC LIMIT 1");
    assert(gs_engine_statement::step(fallible) == gs_expression::RANGE); finalized(fallible);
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
    assert(gs_engine_statement::step_for_batch(statement,1) == 1);
    assert(gs_engine_statement::column(statement,0).status == gs_memory::MISUSE);
    assert(gs_engine_statement::step(statement) == gs_memory::MISUSE);
    assert(gs_engine_statement::step_for_batch(statement,1) == 2); finalized(statement);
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
    trigger_returning(connection);
    cascade_generated(connection);
    partial_membership(connection);
    covering_cells(connection);
    long_index_bounds(connection);
    ordered_indexes(connection);
    between_indexes(connection);
    index_call_arity(connection);
    stored_index_projection(connection);
    or_index_union(connection);
    let arguments = args();
    if arguments.len == 2 { or_index_union_spill(connection,arguments[1]); } else { assert(arguments.len == 1); }
    hash_join_sql(connection,if arguments.len == 2 { arguments[1] } else { "" });
    reordered_join_sql(connection);
    ordered_join_sql(connection);
    assert(gs_engine_connection::close(connection).status == 0 && connection.object_id == 0);
    assert(gs_engine_runtime::shutdown().status == 0);
    print("unified SQL prepare/bind/step/reset/finalize, committed RETURNING, busy readers, duplicate savepoints, batch guard, EXPLAIN, ANALYZE and epoch diagnostics: ok");
    print("partial-index membership undo, generated cascade undo, and trigger RETURNING with deferred commit failure and repair: ok");
    print("covering interval projection, split, payload-only rollback, and 2000/2001-byte cell boundary: ok");
    print("oversized index search endpoints match forced scans for TEXT and composite BLOB: ok");
    print("ordered index traversal matches reference sorts; exact NULL placement, reverse intervals and projection errors: ok");
    print("expression search and partial-index proof reject a different built-in input arity: ok");
    print("BETWEEN: inclusive composite intervals, null and reversed bindings, and partial-index implication: ok");
    print("expression-index projections use exact cached BLOB values and fall back for uncovered expressions and residuals: ok");
    print("OR access: distinct physical row identities, equal SQL rows, NULL bindings, bounded expansion and INSERT SELECT: ok");
}
