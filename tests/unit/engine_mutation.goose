import os;
import goossql from "../../src";
import goossql.engine_connection;
import goossql.engine_query;
import goossql.engine_ddl;
import goossql.engine_mutation;
import engine_mutation_fixture from "../fixtures";

fn checked(result: gs_engine_mutation::Result) { assert(result.diagnostic.status == 0 && result.diagnostic.secondary == 0); }
fn drain(h: gs_statement_pool::Handle, first: i64, second: i64 = -1, third: i64 = -1) {
    checked(gs_engine_mutation::pull(h)); let values = gs_engine_mutation_fixture::row(h).values;
    assert(values[0].integer == first);
    if second >= 0 { assert(values[1].integer == second); } if third >= 0 { assert(values[2].integer == third); }
    assert(gs_engine_mutation::pull(h).done);
}
recursive fn nested_workspace(workspace: gs_mutation_workspace::Workspace&, accounting: gs_mutation_workspace::Accounting&,
    parent_span: gs_relational::Span, count: i64, depth: i64, meter: gs_work::Meter&, polling: gs_polling::Native&) {
    if depth == 0 { return; }
    let byte_counts: i64[10] = [count,0,0,0,0,0,0,0,0,0];
    let value_counts: i64[10] = [count,0,0,0,0,0,0,0,0,0];
    let expected = workspace.depth;
    let frame,status = gs_mutation_workspace::enter(workspace,accounting,gs_engine_runtime::broker,byte_counts,value_counts,count,meter,polling);
    assert(status == 0 && frame == expected);
    let parent = gs_mutation_workspace::row_values(workspace,parent_span); let first .= parent[0];
    assert(gs_catalog::equal(parent[0].bytes,"outer") && parent[1].integer == 9);
    nested_workspace(workspace,accounting,parent_span,count * 2,depth - 1,meter,polling);
    assert(first .== gs_mutation_workspace::row_values(workspace,parent_span)[0]);
    assert(gs_catalog::equal(parent[0].bytes,"outer") && parent[1].integer == 9);
    assert(gs_mutation_workspace::leave(workspace,gs_engine_runtime::broker,frame) == 0);
}
fn workspace_regions(connection: gs_runtime::Handle) {
    let owner = gs_engine_mutation_fixture::pooled(connection).owner;
    let available = gs_memory::available(gs_engine_runtime::broker,owner,gs_memory::QUERY);
    var accounting = gs_mutation_workspace::Accounting {}; var meter = gs_work::unlimited();
    var polling = gs_polling::Native {}; var payload: u8[] = "outer";
    {
        var workspace = gs_mutation_workspace::Workspace {};
        assert(gs_mutation_workspace::init(workspace,accounting,gs_engine_runtime::broker,owner) == 0);
        var byte_counts: i64[10] = [3,0,0,0,0,0,0,0,0,0];
        var value_counts: i64[10] = [2,0,0,0,0,0,0,0,0,0];
        let frame,status = gs_mutation_workspace::enter(workspace,accounting,gs_engine_runtime::broker,byte_counts,value_counts,2,meter,polling);
        assert(status == 0 && frame == 0);
        let parent_span = gs_mutation_workspace::value_span(workspace,frame,0);
        let parent = gs_mutation_workspace::row_values(workspace,parent_span); let first .= parent[0];
        parent[0] = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: payload };
        parent[1] = gs_engine_mutation_fixture::integer(9);
        let encoded = gs_mutation_workspace::bytes(workspace,frame,0); encoded[0] = 11; encoded[1] = 12; encoded[2] = 13;
        let terms = gs_mutation_workspace::terms(workspace,frame); terms[0].value = parent[0];
        // Only the actual owner and numeric spans cross the recursive boundary.
        // Parent views and their byte origins survive growth of every arena.
        nested_workspace(workspace,accounting,parent_span,8,6,meter,polling);
        assert(first .== gs_mutation_workspace::row_values(workspace,parent_span)[0]);
        assert(gs_catalog::equal(parent[0].bytes,"outer") && parent[1].integer == 9);
        assert(encoded[0] == 11 && encoded[2] == 13 && gs_catalog::equal(terms[0].value.bytes,"outer"));
        assert(gs_mutation_workspace::grow_bytes(workspace,accounting,gs_engine_runtime::broker,frame,0,17,meter,polling) == 0);
        let grown = gs_mutation_workspace::bytes(workspace,frame,0);
        assert(grown.len == 17 && grown[0] == 11 && grown[1] == 12 && grown[2] == 13 && grown[16] == 0);
        assert(gs_mutation_workspace::leave(workspace,gs_engine_runtime::broker,frame) == 0);
        let high = workspace.value_storage.values.len; let chunks = workspace.value_index.entries.len;
        byte_counts[0] = 3; value_counts[0] = 2;
        let sibling,reused = gs_mutation_workspace::enter(workspace,accounting,gs_engine_runtime::broker,byte_counts,value_counts,2,meter,polling);
        assert(reused == 0 && sibling == frame);
        assert(workspace.value_storage.values.len == high && workspace.value_index.entries.len == chunks);
        let reset = gs_mutation_workspace::values(workspace,sibling,0);
        assert(reset[0].is_null && reset[0].bytes.len == 0 && reset[1].integer == 0);
        assert(gs_mutation_workspace::terms(workspace,sibling)[0].value.bytes.len == 0);
        assert(gs_mutation_workspace::leave(workspace,gs_engine_runtime::broker,sibling) == 0);
        // Exhaust work after one initialization batch. Its admitted partial
        // extent stays owned and charged through retirement, not leaked.
        byte_counts[0] = 0; value_counts[0] = 8192; meter = gs_work::Meter { remaining: 1100 };
        let charged = accounting.payload.capacity;
        let interrupted,limited = gs_mutation_workspace::enter(workspace,accounting,gs_engine_runtime::broker,byte_counts,value_counts,0,meter,polling);
        assert(limited == gs_work::LIMIT && interrupted == 0);
        assert(workspace.value_storage.values.len == high + 1024 && accounting.payload.capacity > charged);
        assert(gs_mutation_workspace::leave(workspace,gs_engine_runtime::broker,interrupted) == 0);
        assert(gs_mutation_workspace::retire(workspace,accounting,gs_engine_runtime::broker) == 0);
        assert(accounting.payload.active && accounting.frames.active);
    }
    assert(gs_mutation_workspace::finish_after_scope(accounting,gs_engine_runtime::broker) == 0);
    assert(gs_memory::available(gs_engine_runtime::broker,owner,gs_memory::QUERY) == available);
}
fn ordinary(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE t(a BIGINT DEFAULT 7,b BIGINT NOT NULL DEFAULT 3,g BIGINT GENERATED ALWAYS AS(a+b) STORED,v BIGINT GENERATED ALWAYS AS(g*2) VIRTUAL,CONSTRAINT uq UNIQUE(a),CHECK(b>0))");
    var h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO t(a,b) VALUES(:a,:b) RETURNING a,g,v");
    gs_engine_mutation_fixture::bind(h,1,gs_engine_mutation_fixture::integer(1)); gs_engine_mutation_fixture::bind(h,2,gs_engine_mutation_fixture::integer(3));
    let original = gs_engine_runtime::statements.contexts[h.index].plan;
    gs_engine_mutation_fixture::begin(pooled); checked(gs_engine_mutation::execute(h));
    let s .= gs_engine_runtime::statements.contexts[h.index];
    assert(s.state != gs_statement_pool::ROW && !s.read_counted && gs_engine_runtime::connections.contexts[pooled.index].native.cursors == 0);
    assert(s.metrics.value.counters.index_probes > 0 && s.metrics.value.counters.key_comparisons > 0 && s.metrics.value.counters.decoded_bytes > 0);
    assert(s.metrics.value.counters.logical_mutation_bytes == 61);
    assert(gs_engine_mutation::pull(h).diagnostic.status == gs_memory::MISUSE);
    gs_engine_mutation_fixture::complete(h); assert(s.read_counted);
    assert(gs_engine_ddl::preflight(pooled) == gs_memory::BUSY); drain(h,1,4,8);
    checked(gs_engine_mutation::close(h)); assert(gs_statement_pool::reset(gs_engine_runtime::statements,gs_engine_runtime::broker,h) == 0);
    assert(s.metrics.value.counters.logical_mutation_bytes == 0);
    s.work = gs_work::Meter { remaining: 100000000, interval: 1 };
    gs_engine_mutation_fixture::bind(h,1,gs_engine_mutation_fixture::integer(2)); gs_engine_mutation_fixture::bind(h,2,gs_engine_mutation_fixture::integer(4));
    assert(s.plan.generation == original.generation);
    gs_engine_mutation_fixture::begin(pooled); checked(gs_engine_mutation::execute(h)); gs_engine_mutation_fixture::complete(h); drain(h,2,6,12);
    gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO t DEFAULT VALUES RETURNING a,g,v"); drain(h,7,10,20); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO t(a,b) SELECT a+20,b FROM t WHERE a<3 ORDER BY a RETURNING a");
    checked(gs_engine_mutation::pull(h)); assert(gs_engine_mutation_fixture::row(h).values[0].integer == 21);
    checked(gs_engine_mutation::pull(h)); assert(gs_engine_mutation_fixture::row(h).values[0].integer == 22); assert(gs_engine_mutation::pull(h).done); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"UPDATE t SET a=a+100,b=b+1 WHERE a<3 RETURNING a,g,v");
    assert(gs_engine_runtime::statements.contexts[h.index].metrics.value.counters.rows_scanned > 0);
    checked(gs_engine_mutation::pull(h)); let first = gs_engine_mutation_fixture::row(h).values; assert(first[0].integer == 101 && first[1].integer == 105 && first[2].integer == 210);
    checked(gs_engine_mutation::pull(h)); assert(gs_engine_mutation_fixture::row(h).values[0].integer == 102); assert(gs_engine_mutation::pull(h).done); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"DELETE FROM t WHERE a=7 RETURNING a"); drain(h,7); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM t") == 4);
    // Both unique candidates are physically written before statement-final
    // validation fails. No RETURNING row may escape; caller undo restores roots.
    h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO t(a,b) VALUES(50,1),(101,2) RETURNING a"); gs_engine_mutation_fixture::begin(pooled);
    assert(gs_engine_mutation::execute(h).diagnostic.status == gs_catalog::CONSTRAINT);
    assert(gs_engine_runtime::statements.contexts[h.index].metrics.value.counters.logical_mutation_bytes == 122);
    let unique_diagnostic = gs_engine_runtime::statements.contexts[h.index].diagnostic;
    assert(unique_diagnostic.query.subcode == gs_error::UNIQUE);
    assert(unique_diagnostic.query.secondary == 0);
    assert(unique_diagnostic.object != 0 && unique_diagnostic.constraint != 0 && unique_diagnostic.object != unique_diagnostic.constraint && unique_diagnostic.row != 0);
    assert(gs_engine_runtime::statements.contexts[h.index].state != gs_statement_pool::ROW);
    gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM t WHERE a=50") == 0);
    let invalid_sql = ["INSERT INTO t(a,b) VALUES(50,0)","INSERT INTO t(a,b) VALUES(50,NULL)"];
    let invalid_subcodes = [gs_error::CHECK,gs_error::NOT_NULL];
    for i in invalid_sql.len {
        h = gs_engine_mutation_fixture::allocate(connection,invalid_sql[i]); gs_engine_mutation_fixture::begin(pooled);
        let invalid = gs_engine_mutation::execute(h);
        assert(invalid.diagnostic.status == gs_catalog::CONSTRAINT && invalid.diagnostic.subcode == invalid_subcodes[i]);
        assert(invalid.diagnostic.secondary == 0);
        let diagnostic = gs_engine_runtime::statements.contexts[h.index].diagnostic;
        assert(diagnostic.object != 0 && diagnostic.constraint != 0 && diagnostic.object != diagnostic.constraint);
        gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    }
    // Scalar execution already records its primary before the eager barrier.
    // Successful close and workspace retirement must not echo it as cleanup.
    h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO t(a,b) VALUES(50,1/CAST(:zero AS BIGINT))");
    gs_engine_mutation_fixture::bind(h,1,gs_engine_mutation_fixture::integer(0)); gs_engine_mutation_fixture::begin(pooled);
    let arithmetic = gs_engine_mutation::execute(h);
    assert(arithmetic.diagnostic.status == gs_expression::RANGE && arithmetic.diagnostic.secondary == 0);
    let arithmetic_closed = gs_engine_mutation::close(h);
    assert(arithmetic_closed.diagnostic.status == gs_expression::RANGE && arithmetic_closed.diagnostic.secondary == 0);
    gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO t(a,b) VALUES(101,8),(101,9) ON CONFLICT(a) DO UPDATE SET b=excluded.b RETURNING b"); gs_engine_mutation_fixture::begin(pooled);
    let duplicate = gs_engine_mutation::execute(h);
    assert(duplicate.diagnostic.status == gs_catalog::CONSTRAINT && duplicate.diagnostic.subcode == gs_error::UPSERT_CARDINALITY);
    assert(duplicate.diagnostic.secondary == 0);
    let cardinality_diagnostic = gs_engine_runtime::statements.contexts[h.index].diagnostic;
    assert(cardinality_diagnostic.object != 0 && cardinality_diagnostic.constraint == 0 && cardinality_diagnostic.row != 0);
    gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT b FROM t WHERE a=101") == 4);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO t(a,b) VALUES(101,9) ON CONFLICT(a) DO UPDATE SET b=excluded.b WHERE excluded.b>t.b RETURNING g");
    drain(h,110); gs_engine_mutation_fixture::destroy(h);
    var reader = gs_engine_mutation_fixture::allocate(connection,"SELECT a FROM t",true); assert(gs_engine_query::open(reader).diagnostic.status == 0);
    h = gs_engine_mutation_fixture::allocate(connection,"DELETE FROM t");
    assert(gs_engine_mutation::execute(h).diagnostic.status == gs_memory::BUSY); gs_engine_mutation_fixture::destroy(h);
    gs_engine_mutation_fixture::destroy(reader,true);
}
fn wide_rows(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE wide_rows(id BIGINT PRIMARY KEY,body TEXT)");
    var payload: u8[5000] = ['x';5000];
    for phase in 3 {
        let sql = if phase == 0 { "INSERT INTO wide_rows VALUES(1,:body) RETURNING body" }
            else if phase == 1 { "UPDATE wide_rows SET body=:body WHERE id=1 RETURNING body" }
            else { "DELETE FROM wide_rows WHERE id=1 RETURNING body" };
        var h = gs_engine_mutation_fixture::allocate(connection,sql);
        if phase < 2 {
            payload[0] = if phase == 0 { 'x' } else { 'y' };
            gs_engine_mutation_fixture::bind(h,1,gs_value::Value {
                descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: payload });
        }
        gs_engine_mutation_fixture::begin(pooled); checked(gs_engine_mutation::execute(h));
        gs_engine_mutation_fixture::complete(h); checked(gs_engine_mutation::pull(h));
        let row = gs_engine_mutation_fixture::row(h);
        assert(row.values.len == 1 && row.values[0].descriptor.tag == gs_value::TEXT && !row.values[0].is_null &&
            gs_catalog::equal(row.values[0].bytes,payload));
        assert(gs_engine_mutation::pull(h).done); gs_engine_mutation_fixture::destroy(h);
    }
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM wide_rows") == 0);
}
fn upsert_scratch(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE upsert_scratch(k BIGINT PRIMARY KEY,b TEXT)");
    var payload: u8[150000] = ['x';150000];
    var h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO upsert_scratch VALUES(1,:wide),(2,'small')");
    gs_engine_mutation_fixture::bind(h,1,gs_value::Value {
        descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: payload });
    let setup .= gs_engine_runtime::statements.contexts[h.index];
    setup.execution_options.expression_bytes = 262144;
    gs_engine_mutation_fixture::begin(pooled); checked(gs_engine_mutation::execute(h));
    gs_engine_mutation_fixture::complete(h); gs_engine_mutation_fixture::destroy(h);

    // A 150000-byte unrelated row must not size the workspace for key 2.
    h = gs_engine_mutation_fixture::allocate(connection,
        "INSERT INTO upsert_scratch VALUES(2,'next') ON CONFLICT(k) DO UPDATE SET b=excluded.b RETURNING OCTET_LENGTH(b)");
    let limited .= gs_engine_runtime::statements.contexts[h.index];
    limited.work.remaining = 750000;
    gs_engine_mutation_fixture::begin(pooled); checked(gs_engine_mutation::execute(h));
    gs_engine_mutation_fixture::complete(h); drain(h,4); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT OCTET_LENGTH(b) FROM upsert_scratch WHERE k=1") == 150000);

    h = gs_engine_mutation_fixture::execute(connection,
        "INSERT INTO upsert_scratch VALUES(1,'y') ON CONFLICT(k) DO UPDATE SET b=excluded.b WHERE OCTET_LENGTH(upsert_scratch.b)=150000 RETURNING OCTET_LENGTH(b)");
    drain(h,1); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO upsert_scratch VALUES(2,'ignored') ON CONFLICT(k) DO NOTHING");
    gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT OCTET_LENGTH(b) FROM upsert_scratch WHERE k=2") == 4);
}
fn foreign_keys(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection); let c .= gs_engine_runtime::connections.contexts[pooled.index];
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE p(k BIGINT PRIMARY KEY)");
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE c(k BIGINT REFERENCES p(k) ON DELETE CASCADE ON UPDATE CASCADE)");
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE n(k BIGINT REFERENCES p(k) ON DELETE SET NULL)");
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE r(k BIGINT REFERENCES p(k) ON DELETE RESTRICT)");
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE d(k BIGINT REFERENCES p(k) DEFERRABLE INITIALLY DEFERRED)");
    var h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO p VALUES(1),(2)"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO c VALUES(999)"); gs_engine_mutation_fixture::begin(pooled);
    let dangling = gs_engine_mutation::execute(h);
    assert(dangling.diagnostic.status == gs_catalog::CONSTRAINT && dangling.diagnostic.subcode == gs_error::FOREIGN_KEY);
    assert(dangling.diagnostic.secondary == 0);
    let dangling_info = gs_engine_runtime::statements.contexts[h.index].diagnostic;
    assert(dangling_info.object != 0 && dangling_info.constraint != 0 && dangling_info.row != 0);
    gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO c VALUES(1),(1)"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"UPDATE p SET k=3 WHERE k=1"); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM c WHERE k=3") == 2);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO n VALUES(3)"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO r VALUES(3)"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::allocate(connection,"DELETE FROM p WHERE k=3"); gs_engine_mutation_fixture::begin(pooled);
    let restricted = gs_engine_mutation::execute(h);
    assert(restricted.diagnostic.status == gs_catalog::CONSTRAINT && restricted.diagnostic.subcode == gs_error::FOREIGN_KEY);
    assert(restricted.diagnostic.secondary == 0);
    gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM c WHERE k=3") == 2);
    h = gs_engine_mutation_fixture::execute(connection,"DELETE FROM r WHERE k=3"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"DELETE FROM p WHERE k=3"); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM c") == 0 && gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM n WHERE k IS NULL") == 1);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO d VALUES(999)",false); gs_engine_mutation_fixture::destroy(h);
    let deferred = gs_engine_mutation::validate_deferred(pooled,c.work,c.polling,c.io);
    assert(deferred.status == gs_catalog::CONSTRAINT && deferred.subcode == gs_error::FOREIGN_KEY && deferred.object != 0 && deferred.constraint != 0 && deferred.row != 0);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO p VALUES(999)",false); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation::validate_deferred(pooled,c.work,c.polling,c.io).status == 0);
    assert(gs_engine_connection::set_operation(c) == 0 && gs_pager::commit(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database) == 0); gs_engine_connection::copy_operation(c);
}
fn incremental_constraints(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE journal_parent(k BIGINT PRIMARY KEY)");
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE journal_child(k BIGINT REFERENCES journal_parent(k))");
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE journal_plain(k BIGINT)");
    var h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO journal_parent VALUES(1),(2)");
    gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO journal_child VALUES(1)");
    gs_engine_mutation_fixture::destroy(h);
    // An unrelated insert must not acquire one FK parent probe per existing
    // child. Compare growth, not an arbitrary implementation work total.
    h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO journal_plain VALUES(1)");
    gs_engine_mutation_fixture::begin(pooled); checked(gs_engine_mutation::execute(h));
    gs_statement_metrics::drain_work(gs_engine_runtime::statements.contexts[h.index].metrics,gs_engine_runtime::statements.contexts[h.index].work);
    let small = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters.index_probes;
    gs_engine_mutation_fixture::complete(h); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,
        "INSERT INTO journal_child WITH RECURSIVE q(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM q WHERE n<128) SELECT 1 FROM q");
    gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO journal_plain VALUES(2)");
    gs_engine_mutation_fixture::begin(pooled); checked(gs_engine_mutation::execute(h));
    gs_statement_metrics::drain_work(gs_engine_runtime::statements.contexts[h.index].metrics,gs_engine_runtime::statements.contexts[h.index].work);
    let large = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters.index_probes;
    assert(large == small);
    gs_engine_mutation_fixture::complete(h); gs_engine_mutation_fixture::destroy(h);
    // Parent-side NO ACTION must still see children that this statement never
    // edits, with the child's portable diagnostic, and rollback leaves no log.
    h = gs_engine_mutation_fixture::allocate(connection,"DELETE FROM journal_parent WHERE k=1");
    gs_engine_mutation_fixture::begin(pooled);
    let missing = gs_engine_mutation::execute(h); let info = gs_engine_runtime::statements.contexts[h.index].diagnostic;
    assert(missing.diagnostic.status == gs_catalog::CONSTRAINT && missing.diagnostic.subcode == gs_error::FOREIGN_KEY);
    assert(info.object != 0 && info.constraint != 0 && info.row != 0 && missing.diagnostic.secondary == 0);
    gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    // Replacement by a different RowId preserves the referenced value.
    gs_engine_mutation_fixture::trigger(pooled,
        "CREATE TRIGGER journal_replace AFTER DELETE ON journal_parent FOR EACH ROW BEGIN INSERT INTO journal_parent VALUES(OLD.k); END");
    h = gs_engine_mutation_fixture::execute(connection,"DELETE FROM journal_parent WHERE k=1"); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM journal_child WHERE k=1") == 129);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE journal_repair(k BIGINT PRIMARY KEY,p BIGINT REFERENCES journal_parent(k))");
    gs_engine_mutation_fixture::trigger(pooled,
        "CREATE TRIGGER journal_fix AFTER INSERT ON journal_repair FOR EACH ROW BEGIN UPDATE journal_repair SET p=1 WHERE k=NEW.k; END");
    // The obsolete NEW FK key is invalid, but its exact (key,RowId) no longer
    // survives. Recursive bodies must not validate the outer statement early.
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO journal_repair VALUES(1,999)"); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT p FROM journal_repair WHERE k=1") == 1);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE journal_vanish(k BIGINT UNIQUE)");
    gs_engine_mutation_fixture::trigger(pooled,
        "CREATE TRIGGER journal_remove AFTER INSERT ON journal_vanish FOR EACH ROW BEGIN DELETE FROM journal_vanish WHERE k=NEW.k; END");
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO journal_vanish VALUES(1),(1)"); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM journal_vanish") == 0);
    // Forward self references, final-state unique swaps, and deleting both
    // sides of a self reference all share one outer journal.
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE journal_self(k BIGINT PRIMARY KEY,p BIGINT REFERENCES journal_self(k))");
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO journal_self VALUES(1,2),(2,1)"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"UPDATE journal_self SET k=3-k,p=3-p"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"DELETE FROM journal_self"); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM journal_self") == 0);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE journal_compound(a BIGINT,b TEXT,PRIMARY KEY(a,b))");
    // Reuse a longer UNIQUE child index. NULL in its non-FK suffix must not
    // exempt a non-null FK prefix; NULL in either FK term does exempt it.
    gs_engine_mutation_fixture::ddl(pooled,
        "CREATE TABLE journal_suffix(a BIGINT,b TEXT,extra BIGINT,UNIQUE(a,b,extra),FOREIGN KEY(a,b) REFERENCES journal_compound(a,b))");
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO journal_compound VALUES(1,'x')"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO journal_suffix VALUES(1,'x',NULL),(NULL,'ignored',1),(999,NULL,1)");
    gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO journal_suffix VALUES(999,'x',NULL)");
    gs_engine_mutation_fixture::begin(pooled); let suffix = gs_engine_mutation::execute(h);
    assert(suffix.diagnostic.status == gs_catalog::CONSTRAINT && suffix.diagnostic.subcode == gs_error::FOREIGN_KEY);
    gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::allocate(connection,"DELETE FROM journal_compound WHERE a=1");
    gs_engine_mutation_fixture::begin(pooled); let referenced = gs_engine_mutation::execute(h);
    assert(referenced.diagnostic.status == gs_catalog::CONSTRAINT && referenced.diagnostic.subcode == gs_error::FOREIGN_KEY);
    gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"DELETE FROM journal_suffix WHERE a=1"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"DELETE FROM journal_compound WHERE a=1"); gs_engine_mutation_fixture::destroy(h);
}
fn triggers(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE audit(k BIGINT,marker BIGINT)");
    // Three executable bodies across two declarations require three admitted
    // cleanup slots; CASE/END does not delimit a body statement.
    gs_engine_mutation_fixture::trigger(pooled,"CREATE TRIGGER audit_first AFTER INSERT ON t FOR EACH ROW BEGIN INSERT INTO audit(k,marker) SELECT NEW.a,1; INSERT INTO audit(k,marker) VALUES(CASE WHEN NEW.a>0 THEN NEW.a ELSE 0 END,3); END");
    gs_engine_mutation_fixture::trigger(pooled,"CREATE TRIGGER audit_second AFTER INSERT ON t FOR EACH ROW WHEN(NEW.a>0) BEGIN INSERT INTO audit(k,marker) VALUES(NEW.a,2); END");
    var h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO t(a,b) VALUES(500,1),(501,2) RETURNING a");
    checked(gs_engine_mutation::pull(h)); assert(gs_engine_mutation_fixture::row(h).values[0].integer == 500);
    checked(gs_engine_mutation::pull(h)); assert(gs_engine_mutation_fixture::row(h).values[0].integer == 501); assert(gs_engine_mutation::pull(h).done); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM audit") == 6);
    var read = gs_engine_mutation_fixture::allocate(connection,"SELECT marker FROM audit",true); assert(gs_engine_query::open(read).diagnostic.status == 0);
    let markers = [1 as i64,3,2];
    for i in 6 { assert(gs_engine_query::pull(read).diagnostic.status == 0); assert(gs_engine_mutation_fixture::row(read).values[0].integer == markers[i % 3]); }
    assert(gs_engine_query::pull(read).done); gs_engine_mutation_fixture::destroy(read,true);
    // A later body exceeds the shared action counter AFTER the parent and
    // first body have written. Rollback must remove both actual writes.
    h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO t(a,b) VALUES(700,1) RETURNING a"); gs_engine_mutation_fixture::begin(pooled);
    assert(gs_engine_mutation::execute_with_options(h,gs_engine_mutation::Options { action_limit: 1 }).diagnostic.status == gs_memory::LIMIT);
    gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM t WHERE a=700") == 0);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM audit WHERE k=700") == 0);
}
fn recursive_text(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE text_parent(k TEXT PRIMARY KEY)");
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE text_child(k TEXT PRIMARY KEY REFERENCES text_parent(k) ON DELETE CASCADE ON UPDATE CASCADE)");
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE text_grandchild(k TEXT REFERENCES text_child(k) ON DELETE CASCADE ON UPDATE CASCADE)");
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE text_audit(old_key TEXT,new_key TEXT,payload TEXT)");
    var h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO text_parent VALUES('first'),('second')"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO text_child(k) SELECT k FROM text_parent"); gs_engine_mutation_fixture::destroy(h);
    h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO text_grandchild SELECT k FROM text_child"); gs_engine_mutation_fixture::destroy(h);
    // Older physical child rows omit payload: cascade decoding must borrow
    // the execution-owned default through the nested trigger invocation.
    gs_engine_mutation_fixture::ddl(pooled,"ALTER TABLE text_child ADD COLUMN payload TEXT DEFAULT 'kept'");
    gs_engine_mutation_fixture::trigger(pooled,"CREATE TRIGGER text_changes AFTER UPDATE ON text_child FOR EACH ROW BEGIN INSERT INTO text_audit SELECT OLD.k,NEW.k,NEW.payload; END");
    h = gs_engine_mutation_fixture::allocate(connection,"UPDATE text_parent SET k=k||:suffix RETURNING k");
    gs_engine_mutation_fixture::bind(h,1,gs_value::Value {
        descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: "-changed" });
    gs_engine_mutation_fixture::begin(pooled); checked(gs_engine_mutation::execute(h)); gs_engine_mutation_fixture::complete(h);
    for i in 2 {
        checked(gs_engine_mutation::pull(h));
        let values = gs_engine_mutation_fixture::row(h).values;
        assert(gs_catalog::equal(values[0].bytes,if i == 0 { "first-changed" } else { "second-changed" }));
    }
    assert(gs_engine_mutation::pull(h).done); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM text_grandchild WHERE k IN('first-changed','second-changed')") == 2);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM text_audit WHERE new_key=old_key||'-changed' AND payload='kept'") == 2);
    h = gs_engine_mutation_fixture::execute(connection,"DELETE FROM text_parent"); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM text_child") == 0);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM text_grandchild") == 0);
}
fn retired_cleanup(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection); let c .= gs_engine_runtime::connections.contexts[pooled.index];
    var h = gs_engine_mutation_fixture::execute(connection,"INSERT INTO audit(k,marker) VALUES(9999,0) RETURNING k");
    assert(gs_engine_runtime::statements.contexts[h.index].returning_active && c.native.cursors == 1);
    c.retiring = true; gs_engine_runtime::statements.contexts[h.index].retiring = true;
    assert(gs_engine_query::statement_index(h) < 0 && gs_engine_query::statement_index(h,true) == h.index);
    var stale = h; stale.generation += 1; assert(gs_engine_query::statement_index(stale,true) < 0);
    assert(gs_engine_mutation::pull(h).diagnostic.status == gs_memory::MISUSE);
    gs_engine_mutation_fixture::destroy(h); assert(c.native.cursors == 0); c.retiring = false;
    var reader = gs_engine_mutation_fixture::allocate(connection,"SELECT k FROM audit",true);
    assert(gs_engine_query::open(reader).diagnostic.status == 0 && c.native.cursors == 1);
    c.retiring = true; gs_engine_runtime::statements.contexts[reader.index].retiring = true;
    assert(gs_engine_query::pull(reader).diagnostic.status == gs_memory::MISUSE);
    gs_engine_mutation_fixture::destroy(reader,true); assert(c.native.cursors == 0); c.retiring = false;
}
fn limits(connection: gs_runtime::Handle) {
    let pooled = gs_engine_mutation_fixture::pooled(connection);
    var h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO t(a,b) VALUES(800,1)");
    let s .= gs_engine_runtime::statements.contexts[h.index]; var token: u64 = 0; var error = gs_native::Error {};
    assert(gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    s.polling.token = token; s.io.cancel_token = token; assert(gs_native::cancel_generation(token,s.polling.generation,error) == 0); gs_native::cancel_request(token,s.polling.generation);
    gs_engine_mutation_fixture::begin(pooled); assert(gs_engine_mutation::execute(h).diagnostic.status == gs_work::CANCELLED);
    gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    assert(gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO t(a,b) VALUES(801,1)"); gs_engine_mutation_fixture::begin(pooled);
    let available = gs_memory::available(gs_engine_runtime::broker,pooled.owner,gs_memory::METADATA); var blocked = gs_host::Lease {};
    assert(available > 1024 && gs_host::admit(gs_engine_runtime::broker,pooled.owner,gs_memory::METADATA,available - 1024,blocked).status == 0);
    assert(gs_engine_mutation::execute(h).diagnostic.status == gs_memory::LIMIT);
    assert(gs_host::release(gs_engine_runtime::broker,blocked) == 0); gs_engine_mutation_fixture::restore(pooled); gs_engine_mutation_fixture::destroy(h);
    assert(gs_engine_mutation_fixture::scalar(connection,"SELECT COUNT(*) FROM t WHERE a>=800") == 0);
}
fn spilling(connection: gs_runtime::Handle, path: const u8[:]) {
    let pooled = gs_engine_mutation_fixture::pooled(connection); var directory: u64 = 0;
    assert(gs_native_budget::open_directory(gs_engine_runtime::broker,gs_engine_runtime::tracker,path,directory).status == 0);
    gs_engine_mutation_fixture::ddl(pooled,
        "CREATE TABLE journal_spill(k BIGINT PRIMARY KEY,p BIGINT REFERENCES journal_parent(k))");
    // Both NEW unique and FK entries exceed the same 4 KiB spool allowance;
    // validation reads the sealed spill using this statement's consumed IO.
    var h = gs_engine_mutation_fixture::allocate(connection,"INSERT INTO journal_spill(k,p) WITH RECURSIVE q(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM q WHERE n<128) SELECT n,1 FROM q RETURNING k");
    let s .= gs_engine_runtime::statements.contexts[h.index];
    s.execution_options = gs_query_execute::Options { memory_bytes: 4096, expression_bytes: 4096, temp_parent: directory };
    let initial = s.io.calls_left; gs_engine_mutation_fixture::begin(pooled); checked(gs_engine_mutation::execute(h));
    assert(gs_engine_runtime::runs.runs[s.spill.index].active && s.io.calls_left < initial && !s.read_counted);
    assert(s.metrics.value.counters.spill_bytes_written > 0 && s.metrics.value.counters.spill_bytes_read > 0);
    let clock = s.clock.utc_micros; let after_selection = s.work.remaining; gs_engine_mutation_fixture::complete(h);
    var previous = s.io.calls_left;
    for i in 128 {
        checked(gs_engine_mutation::pull(h)); assert(gs_engine_mutation_fixture::row(h).values[0].integer == i + 1);
        assert(s.io.calls_left <= previous && s.work.remaining < after_selection && s.clock.utc_micros == clock); previous = s.io.calls_left;
    }
    assert(gs_engine_mutation::pull(h).done); gs_engine_mutation_fixture::destroy(h);
    assert(gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,directory).status == 0);
}
fn main() {
    assert(gs_engine_runtime::initialize().status == 0); var connection = gs_engine_connection::open_memory().handle; assert(connection.object_id != 0);
    workspace_regions(connection); ordinary(connection); wide_rows(connection); upsert_scratch(connection); foreign_keys(connection); incremental_constraints(connection);
    triggers(connection); recursive_text(connection); limits(connection); retired_cleanup(connection);
    let arguments = args(); if arguments.len == 2 { spilling(connection,arguments[1]); } else { assert(arguments.len == 1); }
    assert(gs_engine_connection::close(connection).status == 0 && gs_engine_runtime::runtime.count == 0);
    assert(gs_engine_runtime::shutdown().status == 0);
    print("persisted parsed DML, physical roots/indexes, RETURNING activation, reuse, rollback, UPSERT, FK actions/deferred repair and real triggers");
}
