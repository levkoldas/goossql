import binary;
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
    var payload: u8[2048] = [0;2048]; var cell: u8[2048] = [0;2048]; var blob: u8[1100] = [73;1100];
    for n in rows {
        let allocated = gs_catalog::allocate_row_id(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,table);
        assert(allocated.status == 0 && allocated.id == (n + 1) as u64);
        let values = [integer(n + 1),gs_value::Value { descriptor: TEXT, is_null: false, bytes: "typed café" },
            gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DOUBLE }, is_null: false, real: 1.25 },
            gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, is_null: false, integer: (n + 1) % 2 },
            gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: blob }];
        let size = gs_value::row_size(values); assert(size.status == 0 && gs_value::encode_row(values,payload[..size.bytes]) == 0);
        let bytes, status = gs_btree::row_cell(gs_engine_runtime::pager,gs_engine_runtime::broker,tree,(n + 1) as u64,1,payload[..size.bytes],cell);
        assert(status == 0);
        let inserted,root = gs_btree::insert(gs_engine_runtime::pager,gs_engine_runtime::broker,tree,cell[..bytes]);
        assert(inserted == 0); tree.root = root;
    }
    assert(gs_catalog::update_physical_root(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,table,tree.root) == 0);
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
fn fill_mask_table(connection: gs_runtime::Handle) {
    let ci = gs_engine_connection::context_index(connection);
    let pooled = gs_engine_connection::pool_handle(ci);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE wave_scan(n BIGINT,gate BOOLEAN,ballast BLOB)");
    let inserted = gs_engine_statement::prepare(connection,
        "INSERT INTO wave_scan SELECT a,CASE WHEN a%7=0 THEN CAST(NULL AS BOOLEAN) ELSE d END,CASE WHEN a=31 THEN e ELSE X'' END FROM t");
    assert(inserted.status == 0); var statement = inserted.handle;
    assert(gs_engine_statement::step(statement) == gs_host::DONE);
    assert(gs_engine_statement::finalize(statement).status == 0);
    gs_engine_mutation_fixture::ddl(pooled,"ALTER TABLE wave_scan ADD COLUMN era BIGINT DEFAULT 7");
}
fn fill_fixed_domains(connection: gs_runtime::Handle) {
    let i = gs_engine_connection::context_index(connection);
    gs_engine_mutation_fixture::ddl(gs_engine_connection::pool_handle(i),
        "CREATE TABLE wave_domains(a DOUBLE,b DECIMAL(6,2),d DATE,t TIMESTAMP)");
    let insert = gs_engine_statement::prepare(connection,
        "INSERT INTO wave_domains VALUES (4.9406564584124654e-324,CAST(2.50 AS DECIMAL(6,2)),DATE '0001-01-01',TIMESTAMP '1969-12-31T23:59:59.999999Z'),(1.25e0,CAST(-0.01 AS DECIMAL(6,2)),DATE '9999-12-31',TIMESTAMP '1970-01-01T00:00:00Z'),(NULL,NULL,NULL,NULL),(1.0e308,CAST(0 AS DECIMAL(6,2)),NULL,NULL)");
    assert(insert.status == 0); var h = insert.handle;
    assert(gs_engine_statement::step(h) == gs_host::DONE && gs_engine_statement::finalize(h).status == 0);
}
fn fixed_domain_lanes(connection: gs_runtime::Handle) {
    for reference in [false,true] {
        let options = gs_query_execute::Options { reference: reference };
        for mode in 2 {
            let sql = if mode == 0 { "SELECT a+a,-b,d,t,d<=d,t=t FROM wave_domains" }
                else { "SELECT a+a,-b,d,t,d<=d,t=t FROM wave_domains WHERE CASE WHEN a>1.0e307 THEN FALSE ELSE TRUE END" };
            var h = prepare(connection,sql); checked(gs_engine_query::open(h,options));
            for i in 3 {
                checked(gs_engine_query::pull(h)); let values = row(h).values;
                assert(values.len == 6 && values[0].descriptor.tag == gs_value::DOUBLE &&
                    values[1].descriptor.tag == gs_value::DECIMAL && values[1].descriptor.scale == 2 &&
                    values[2].descriptor.tag == gs_value::DATE && values[3].descriptor.tag == gs_value::TIMESTAMP);
                for field in values { assert(field.is_null == (i == 2)); }
                if i != 2 {
                    assert(binary::bits_of_f64(values[0].real) == (if i == 0 { 2 } else { binary::bits_of_f64(2.5) }));
                    assert(values[1].integer == (if i == 0 { -250 } else { 1 }));
                    assert(values[2].integer == (if i == 0 { 0 } else { 3652058 }));
                    assert(values[3].integer == (if i == 0 { -1 } else { 0 }));
                    assert(values[4].descriptor.tag == gs_value::BOOLEAN && values[4].integer == 1 &&
                        values[5].descriptor.tag == gs_value::BOOLEAN && values[5].integer == 1);
                }
            }
            let end = gs_engine_query::pull(h);
            if mode == 0 { assert(!end.done && end.diagnostic.status == gs_expression::RANGE); }
            else { checked(end); assert(end.done); }
            destroy(h);
        }
    }
}
fn populate_byte_lanes(connection: gs_runtime::Handle) {
    let i = gs_engine_connection::context_index(connection);
    let pooled = gs_engine_connection::pool_handle(i);
    gs_engine_mutation_fixture::ddl(pooled,"CREATE TABLE wave_bytes(n BIGINT,s TEXT,b BLOB)");
    for sql in [
        "INSERT INTO wave_bytes VALUES(1,'café',X'00ff'),(2,'',X''),(3,NULL,NULL)",
        "INSERT INTO wave_bytes SELECT 4,'overflow',CAST(HEX(e)||HEX(e)||HEX(e)||HEX(e) AS BLOB) FROM t WHERE a=1"
    ] {
        let prepared = gs_engine_statement::prepare(connection,sql);
        assert(prepared.status == 0); var h = prepared.handle;
        assert(gs_engine_statement::step(h) == gs_host::DONE && gs_engine_statement::finalize(h).status == 0);
    }
    gs_engine_mutation_fixture::ddl(pooled,"ALTER TABLE wave_bytes ADD COLUMN era TEXT DEFAULT 'historical α'");
    let prepared = gs_engine_statement::prepare(connection,"INSERT INTO wave_bytes VALUES(5,'actual',X'07','current')");
    assert(prepared.status == 0); var h = prepared.handle;
    assert(gs_engine_statement::step(h) == gs_host::DONE && gs_engine_statement::finalize(h).status == 0);
}
fn stored_byte_lanes(connection: gs_runtime::Handle) {
    for reference in [false,true] {
        var h = prepare(connection,"SELECT n,CASE WHEN b=X'00ff' THEN s ELSE era END,b,era FROM wave_bytes WHERE b<>X'' OR b IS NULL");
        checked(gs_engine_query::open(h,gs_query_execute::Options { reference: reference }));
        for n in [1,3,4,5] {
            checked(gs_engine_query::pull(h)); let values = row(h).values;
            assert(values.len == 4 && values[0].integer == n && values[1].descriptor.tag == gs_value::TEXT &&
                values[2].descriptor.tag == gs_value::BLOB && values[3].descriptor.tag == gs_value::TEXT);
            let era = if n == 5 { "current" } else { "historical α" };
            assert(!values[1].is_null && gs_catalog::equal(values[1].bytes,if n == 1 { "café" } else { era }));
            assert(!values[3].is_null && gs_catalog::equal(values[3].bytes,era));
            assert(values[2].is_null == (n == 3));
            if n == 1 {
                assert(values[2].bytes.len == 2 && values[2].bytes[0] == 0 && values[2].bytes[1] == 255);
                let physical = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters;
                assert(physical.rows_scanned == (if reference { 1 } else { 3 }));
            } else if n == 4 {
                assert(values[2].bytes.len == 8800);
                for i in values[2].bytes.len { assert(values[2].bytes[i] == (if i % 2 == 0 { '4' } else { '9' })); }
            } else if n == 5 { assert(values[2].bytes.len == 1 && values[2].bytes[0] == 7); }
        }
        assert(gs_engine_query::pull(h).done); destroy(h);
        // The second expression fails on row 2 before the first expression
        // fails on row 3. Rejecting row 2 exposes row 3's separate RANGE.
        for mode in 5 {
            let sql = if mode == 0 {
                "SELECT n,CAST(CASE WHEN n=3 THEN 'bad' ELSE '10' END AS BIGINT),CAST(CASE WHEN n=1 THEN CAST(s AS BLOB) WHEN n=2 THEN X'ff' ELSE b END AS TEXT) FROM wave_bytes"
            } else if mode == 1 {
                "SELECT n,CAST(CASE WHEN n=3 THEN 'bad' ELSE '10' END AS BIGINT),CAST(CASE WHEN n=1 THEN CAST(s AS BLOB) WHEN n=2 THEN X'ff' ELSE b END AS TEXT) FROM wave_bytes WHERE n<>2"
            } else if mode == 2 {
                "SELECT n,CAST(CASE WHEN n=3 THEN 'bad' ELSE '10' END AS BIGINT),CAST(CASE WHEN n=1 THEN CAST(s AS BLOB) WHEN n=2 THEN X'ff' ELSE b END AS TEXT) FROM wave_bytes WHERE n=1"
            } else if mode == 3 {
                "SELECT n,10,s FROM wave_bytes WHERE CASE WHEN n=1 THEN TRUE ELSE CAST(b AS TEXT)=s END"
            } else {
                "SELECT n,10,s FROM wave_bytes WHERE CASE WHEN n=1 THEN TRUE WHEN n=2 THEN CAST(X'ff' AS TEXT)=s ELSE FALSE END"
            };
            h = prepare(connection,sql);
            checked(gs_engine_query::open(h,gs_query_execute::Options { reference: reference }));
            checked(gs_engine_query::pull(h)); let first = row(h).values;
            assert(first[0].integer == 1 && first[1].descriptor.tag == gs_value::BIGINT && first[1].integer == 10 &&
                first[2].descriptor.tag == gs_value::TEXT && gs_catalog::equal(first[2].bytes,"café"));
            let physical = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters;
            assert(physical.rows_scanned == (if reference { 1 } else { 3 }));
            if mode == 3 {
                // Empty BLOB is valid empty TEXT, and typed NULL compares
                // UNKNOWN. The overflow row does not equal its text label.
                checked(gs_engine_query::pull(h)); assert(row(h).values[0].integer == 2);
                assert(gs_engine_query::pull(h).done);
            } else {
                let result = gs_engine_query::pull(h);
                if mode == 0 || mode == 4 {
                    assert(result.diagnostic.status == gs_expression::TYPE && result.diagnostic.subcode == gs_error::TYPE_INVALID_UTF8);
                } else if mode == 1 {
                    assert(result.diagnostic.status == gs_expression::RANGE && result.diagnostic.subcode == 0);
                } else { checked(result); assert(result.done); }
            }
            destroy(h);
        }
    }
}
fn table_masks(connection: gs_runtime::Handle) {
    let typed = "SELECT n,gate FROM wave_scan WHERE CASE WHEN n%8=7 AND era=7 THEN COALESCE(gate,FALSE) ELSE FALSE END";
    var work: u64[3] = [0;3]; var logical: u64[3] = [0;3];
    for i in 3 {
        let options = gs_query_execute::Options { reference: i == 2 };
        var h = prepare(connection,typed); checked(gs_engine_query::open(h,options));
        let s .= gs_engine_runtime::statements.contexts[h.index]; let start = s.work.remaining;
        // Every row fits 4 KiB. This tighter cap disables masking, not
        // projection pruning, for a comparison with the same physical plan.
        let source = gs_query_source::Options { row_bytes: if i == 1 { 4096 } else { gs_value::MAX_ROW_BYTES } };
        for wanted in [15,23,31,39,47,55] {
            checked(gs_engine_query::pull(h,source));
            let values = row(h).values;
            assert(values.len == 2 && !values[0].is_null && values[0].integer == wanted &&
                values[1].descriptor.tag == gs_value::BOOLEAN && !values[1].is_null && values[1].integer == 1);
        }
        let finished = gs_engine_query::pull(h,source); checked(finished); assert(finished.done);
        let counters = s.metrics.value.counters;
        assert(counters.rows_scanned == 64 && counters.index_probes == 0 && counters.spill_bytes_written == 0);
        work[i] = start - s.work.remaining; logical[i] = counters.decoded_bytes;
        destroy(h);
    }
    for reference in [false,true] {
        let options = gs_query_execute::Options { reference: reference };
        for sql in [
            "SELECT n FROM wave_scan WHERE CASE WHEN n=1 THEN TRUE WHEN n=2 THEN 1/(n-2)>0 ELSE FALSE END",
            "SELECT n FROM wave_scan WHERE CASE WHEN n=1 THEN TRUE WHEN n=2 THEN 1/(n-2)>0 ELSE FALSE END LIMIT 1",
            "SELECT n FROM wave_scan WHERE CASE WHEN n=1 THEN TRUE WHEN n=2 THEN 1/(n-2)>0 ELSE FALSE END LIMIT 2"] {
            var h = prepare(connection,sql); checked(gs_engine_query::open(h,options));
            checked(gs_engine_query::pull(h)); assert(row(h).values[0].integer == 1);
            let result = gs_engine_query::pull(h);
            if sql[sql.len - 1] == '1' { checked(result); assert(result.done); }
            else { assert(!result.done && result.diagnostic.status == gs_expression::RANGE && result.diagnostic.subcode == gs_error::DIVIDE_BY_ZERO); }
            destroy(h);
        }
        for crosses in [false,true] {
            let sql = if crosses { "SELECT 100/(n-7),n FROM wave_scan WHERE n%2=1 LIMIT 3 OFFSET 1" }
                else { "SELECT 100/(n-7),n FROM wave_scan WHERE n%2=1 LIMIT 2 OFFSET 1" };
            var h = prepare(connection,sql); checked(gs_engine_query::open(h,options));
            for n in [3,5] {
                checked(gs_engine_query::pull(h)); let values = row(h).values;
                assert(values[0].integer == 100 / (n - 7) && values[1].integer == n);
            }
            let stopped = gs_engine_query::pull(h);
            let count = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters.rows_scanned;
            if crosses { assert(!stopped.done && stopped.diagnostic.status == gs_expression::RANGE && stopped.diagnostic.subcode == gs_error::DIVIDE_BY_ZERO && count == 7); }
            else { checked(stopped); assert(stopped.done && count == 5); }
            destroy(h);
        }
        for crosses in [false,true] {
            let sql = if crosses {
                "SELECT q.amount,q.n FROM (SELECT 100/(n-9) AS amount,n FROM wave_scan WHERE n%2=1 LIMIT 8 OFFSET 1) q LIMIT 3 OFFSET 1"
            } else {
                "SELECT q.amount,q.n FROM (SELECT 100/(n-9) AS amount,n FROM wave_scan WHERE n%2=1 LIMIT 8 OFFSET 1) q LIMIT 2 OFFSET 1"
            };
            var h = prepare(connection,sql); checked(gs_engine_query::open(h,options));
            for n in [5,7] {
                checked(gs_engine_query::pull(h)); let values = row(h).values;
                assert(values[0].integer == 100 / (n - 9) && values[1].integer == n);
                if n == 5 && !crosses {
                    let prefix = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters.rows_scanned;
                    assert(prefix == (if reference { 5 } else { 6 }));
                }
            }
            let stopped = gs_engine_query::pull(h);
            let count = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters.rows_scanned;
            if crosses { assert(!stopped.done && stopped.diagnostic.status == gs_expression::RANGE && stopped.diagnostic.subcode == gs_error::DIVIDE_BY_ZERO && count == 9); }
            else { checked(stopped); assert(stopped.done && count == 7); }
            destroy(h);
        }
        var empty = prepare(connection,"SELECT q.amount FROM (SELECT 100/(n-3) AS amount FROM wave_scan WHERE n%2=1 LIMIT 1) q LIMIT 2 OFFSET 1");
        checked(gs_engine_query::open(empty,options));
        let done = gs_engine_query::pull(empty); checked(done); assert(done.done);
        assert(gs_engine_runtime::statements.contexts[empty.index].metrics.value.counters.rows_scanned == 1);
        destroy(empty);
    }
    for reference in [false,true] {
        let options = gs_query_execute::Options { reference: reference };
        var h = prepare(connection,"SELECT -n,NOT gate FROM wave_scan");
        checked(gs_engine_query::open(h,options));
        for n in 1..65 {
            checked(gs_engine_query::pull(h)); let values = row(h).values;
            assert(values.len == 2 && !values[0].is_null && values[0].integer == -n &&
                values[1].descriptor.tag == gs_value::BOOLEAN && values[1].is_null == (n % 7 == 0));
            if !values[1].is_null { assert(values[1].integer == 1 - n % 2); }
        }
        assert(gs_engine_query::pull(h).done); destroy(h);

        // The projection would divide by zero at row two if evaluated before WHERE.
        h = prepare(connection,"SELECT 100/(n-2),-n FROM wave_scan WHERE CASE WHEN n=2 THEN FALSE ELSE n<=4 END");
        checked(gs_engine_query::open(h,options));
        for n in [1,3,4] {
            checked(gs_engine_query::pull(h)); let values = row(h).values;
            assert(values.len == 2 && values[0].integer == 100 / (n - 2) && values[1].integer == -n);
        }
        assert(gs_engine_query::pull(h).done); destroy(h);

        // The second expression fails earlier in row order than the first.
        // Then put an even later failure in the filter itself.
        for sql in [
            "SELECT 100/(n-4),100/(n-3) FROM wave_scan WHERE CASE WHEN n<=4 THEN TRUE ELSE FALSE END",
            "SELECT 100/(n-4),100/(n-3) FROM wave_scan WHERE CASE WHEN n=5 THEN 1/(n-5)>0 ELSE n<6 END"] {
            h = prepare(connection,sql); checked(gs_engine_query::open(h,options));
            for n in [1,2] {
                checked(gs_engine_query::pull(h)); let values = row(h).values;
                assert(values.len == 2 && values[0].integer == 100 / (n - 4) && values[1].integer == 100 / (n - 3));
            }
            assert(gs_engine_query::pull(h).diagnostic.status == gs_expression::RANGE);
            destroy(h);
        }
    }
    print("typed table filter work/decoded bytes: ",work[0],"/",logical[0],", scalar ",work[1],"/",logical[1],
        ", reference ",work[2],"/",logical[2]);
    assert(work[0] < work[1] && logical[0] < logical[2]);
    var token: u64 = 0;
    assert(gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    var h = prepare(connection,typed,token); checked(gs_engine_query::open(h)); checked(gs_engine_query::pull(h));
    assert(row(h).values[0].integer == 15);
    let s .= gs_engine_runtime::statements.contexts[h.index]; gs_native::cancel_request(token,s.polling.generation);
    assert(gs_engine_query::pull(h).diagnostic.status == gs_work::CANCELLED && s.cursor.pool == 0 && !s.read_counted);
    destroy(h); assert(gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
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
fn providers(connection: gs_runtime::Handle, parent: const u8[:]) {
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

    // Four external rows exceed the operator's soft grant together, but each
    // fits independently and a single-pass query needs no replay directory.
    let streaming = gs_query_execute::Options { memory_bytes: 4096 };
    mode(6); h = prepare(connection,"SELECT n,s,b FROM p()");
    checked(gs_engine_query::open(h,streaming));
    for i in 4 {
        checked(gs_engine_query::pull(h)); let fields = row(h).values;
        assert(fields[0].integer == i + 10 && !fields[1].is_null && fields[1].bytes.len == 1300);
        assert(fields[2].descriptor.tag == gs_value::BLOB && !fields[2].is_null && fields[2].bytes.len == 0);
        for character in fields[1].bytes { assert(character == 'a' + i as u8); }
    }
    assert(gs_engine_query::pull(h).done && count(0) == 1 && count(1) == 2 && count(2) == 1 &&
        count(3) == gs_host_native::END_DONE as u64);
    let streamed = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters;
    assert(streamed.spill_bytes_written == 0 && streamed.spill_bytes_read == 0);
    destroy(h);
    mode(6); h = prepare(connection,"SELECT n FROM p() WHERE n>=11 LIMIT 2 OFFSET 1");
    checked(gs_engine_query::open(h,streaming));
    for i in 2 { checked(gs_engine_query::pull(h)); assert(row(h).values[0].integer == 12 + i); }
    assert(gs_engine_query::pull(h).done && count(0) == 1 && count(1) == 1 && count(2) == 1 &&
        count(3) == gs_host_native::END_RESET as u64);
    destroy(h); mode(0);
    for crosses in [false,true] {
        mode(6);
        let sql = if crosses { "SELECT 20/(n-13) FROM p() WHERE n>=11 LIMIT 2 OFFSET 1" }
            else { "SELECT 20/(n-13) FROM p() WHERE n>=11 LIMIT 1 OFFSET 1" };
        h = prepare(connection,sql);
        checked(gs_engine_query::open(h,streaming));
        checked(gs_engine_query::pull(h)); assert(row(h).values[0].integer == -20);
        let stopped = gs_engine_query::pull(h);
        if crosses { assert(!stopped.done && stopped.diagnostic.status == gs_expression::RANGE); }
        else {
            checked(stopped); assert(stopped.done &&
                gs_engine_runtime::statements.contexts[h.index].metrics.value.counters.rows_scanned == 3);
        }
        assert(count(0) == 1 && count(1) == 1 && count(2) == 1);
        destroy(h);
    }
    mode(0);

    mode(8); h = prepare(connection,"SELECT n,s FROM p() WHERE CASE WHEN n<14 THEN FALSE ELSE COALESCE(n>15,FALSE) END");
    checked(gs_engine_query::open(h,streaming));
    for i in 2 {
        checked(gs_engine_query::pull(h)); let fields = row(h).values;
        assert(fields[0].integer == 16 + i && fields[1].bytes.len == 1300);
        for byte in fields[1].bytes { assert(byte == 'c' + i as u8); }
    }
    assert(gs_engine_query::pull(h).done && count(0) == 1 && count(1) == 3 && count(2) == 1 &&
        count(3) == gs_host_native::END_DONE as u64);
    destroy(h);

    // The configured source cap applies even to a row rejected by WHERE.
    // A 1,300-byte value fits the feed and format, but not the projected row.
    let small_rows = gs_query_source::Options { row_bytes: 1024 };
    for reference in [false,true] {
        mode(6); h = prepare(connection,"SELECT s FROM p() WHERE n<0");
        checked(gs_engine_query::open(h,gs_query_execute::Options { reference: reference }));
        let failed = gs_engine_query::pull(h,small_rows);
        assert(failed.diagnostic.status == gs_value::LIMIT && count(0) == 1 && count(1) == 1 &&
            count(2) == 1 && count(3) == gs_host_native::END_ERROR as u64);
        // Scalar reference carries the unused, empty BLOB's directory entry.
        let required: u64 = if reference { 1333 } else { 1329 };
        assert(failed.diagnostic.subcode == gs_error::ROW_BYTES &&
            failed.diagnostic.required == required && failed.diagnostic.available == 1024);
        destroy(h);
    }

    let masked_sql = "SELECT n FROM p() WHERE CASE WHEN n<1024 THEN COALESCE(n<0,FALSE) ELSE COALESCE(n>=2048,TRUE) END";
    for width in [256,512,1024,2048] {
        let source = gs_query_source::Options { batch_rows: width };
        for reference in [false,true] {
            mode(9); h = prepare(connection,masked_sql);
            checked(gs_engine_query::open(h,gs_query_execute::Options { reference: reference }));
            for value in 2053 {
                if value % 5 != 0 && value < 2048 { continue; }
                checked(gs_engine_query::pull(h,source)); let field = row(h).values[0];
                assert(field.descriptor.tag == gs_value::BIGINT && field.is_null == (value % 5 == 0));
                if !field.is_null { assert(field.integer == value); }
            }
            assert(gs_engine_query::pull(h,source).done && count(0) == 1 &&
                count(1) == ((2053 + width - 1) / width + 1) as u64 && count(2) == 1);
            let counters = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters;
            assert(counters.rows_scanned == 2053 && counters.spill_bytes_written == 0 && counters.spill_bytes_read == 0);
            destroy(h);
        }
    }
    for reference in [false,true] {
        mode(9);
        h = prepare(connection,"SELECT n FROM p() WHERE CASE WHEN n=3 THEN TRUE ELSE COALESCE(12/(n-3)>0,FALSE) END");
        checked(gs_engine_query::open(h,gs_query_execute::Options { reference: reference }));
        for n in 3..16 {
            if n % 5 == 0 { continue; }
            checked(gs_engine_query::pull(h)); assert(row(h).values[0].integer == n);
        }
        assert(gs_engine_query::pull(h).done && count(0) == 1 && count(2) == 1 &&
            count(3) == gs_host_native::END_DONE as u64);
        destroy(h);
        mode(9);
        h = prepare(connection,"SELECT n FROM p() WHERE CASE WHEN n<=2 THEN TRUE ELSE COALESCE(12/(n-3)>0,FALSE) END");
        checked(gs_engine_query::open(h,gs_query_execute::Options { reference: reference }));
        for n in 1..3 { checked(gs_engine_query::pull(h)); assert(row(h).values[0].integer == n); }
        let failed = gs_engine_query::pull(h);
        assert(failed.diagnostic.status == gs_expression::RANGE && count(0) == 1 && count(1) == 1 &&
            count(2) == 1 && count(3) == gs_host_native::END_ERROR as u64);
        destroy(h);
    }
    for reference in [false,true] {
        let options = gs_query_execute::Options { reference: reference };
        mode(0); h = prepare(connection,"SELECT -n,n=1 FROM p()");
        checked(gs_engine_query::open(h,options));
        for n in [1,0,3] {
            checked(gs_engine_query::pull(h)); let values = row(h).values;
            assert(values.len == 2 && values[0].is_null == (n == 0) &&
                values[1].descriptor.tag == gs_value::BOOLEAN && values[1].is_null == (n == 0));
            if n != 0 { assert(values[0].integer == -n && values[1].integer == (if n == 1 { 1 } else { 0 })); }
        }
        assert(gs_engine_query::pull(h).done && count(0) == 1 && count(1) == 2 && count(2) == 1);
        destroy(h);

        mode(0); h = prepare(connection,"SELECT 9/(n-1),n=3 FROM p() WHERE CASE WHEN n=3 THEN TRUE ELSE FALSE END");
        checked(gs_engine_query::open(h,options)); checked(gs_engine_query::pull(h));
        let result = row(h).values; assert(result.len == 2 && result[0].integer == 4 && result[1].integer == 1);
        assert(gs_engine_query::pull(h).done && count(0) == 1 && count(1) == 2 && count(2) == 1);
        destroy(h);
    }
    // Keep original provider rows 0 and 2; output references must follow
    // the original physical lane, not the compacted selection ordinal.
    for reference in [false,true] {
        let options = gs_query_execute::Options { reference: reference };
        for filtered in [false,true] {
            mode(0);
            h = prepare(connection,if filtered {
                "SELECT CASE WHEN b=X'ff00' THEN s ELSE 'constant' END,CASE WHEN n=3 THEN b ELSE X'00ff' END,s,b FROM p() WHERE s<'xyz' OR b=X'07'"
            } else {
                "SELECT CASE WHEN b=X'ff00' THEN s ELSE 'constant' END,CASE WHEN n=3 THEN b ELSE X'00ff' END,s,b FROM p()"
            });
            checked(gs_engine_query::open(h,options));
            for i in 3 {
                if filtered && i == 1 { continue; }
                checked(gs_engine_query::pull(h)); let values = row(h).values;
                assert(values.len == 4 && values[0].descriptor.tag == gs_value::TEXT &&
                    values[1].descriptor.tag == gs_value::BLOB && values[2].descriptor.tag == gs_value::TEXT &&
                    values[3].descriptor.tag == gs_value::BLOB &&
                    !values[0].is_null && !values[1].is_null && values[2].is_null == (i == 1) && !values[3].is_null);
                let constant: u8[2] = [0,255]; let raw: u8[2] = [255,0]; let tail: u8[1] = [7];
                assert(gs_catalog::equal(values[0].bytes,if i == 0 { "abc" } else { "constant" }));
                assert(gs_catalog::equal(values[1].bytes,if i == 2 { tail[..] } else { constant[..] }));
                assert(gs_catalog::equal(values[2].bytes,if i == 0 { "abc" } else if i == 1 { "" } else { "xyz" }));
                assert(gs_catalog::equal(values[3].bytes,if i == 0 { raw[..] } else if i == 1 { "" } else { tail[..] }));
                if i == 0 {
                    let counters = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters;
                    assert(counters.rows_scanned == (if reference { 1 } else { 3 }));
                }
            }
            assert(gs_engine_query::pull(h).done && count(0) == 1 && count(1) == 2 && count(2) == 1 &&
                count(3) == gs_host_native::END_DONE as u64);
            destroy(h);
        }
    }

    // Calibrate the work to reach the first callback on the scalar path.
    // Work spent filtering later rows must not suppress that earlier callback.
    let with_callback = "SELECT echo(s) FROM p() WHERE CASE WHEN n<1000 THEN COALESCE(n>0,FALSE) ELSE COALESCE(n=2048,FALSE) END";
    var prefix_work: u64 = 0;
    for bounded in [false,true] {
        mode(9); h = prepare(connection,with_callback);
        let s .= gs_engine_runtime::statements.contexts[h.index];
        if bounded { s.work = gs_work::Meter { remaining: prefix_work, interval: 1 }; }
        let available = s.work.remaining;
        checked(gs_engine_query::open(h));
        let source = gs_query_source::Options { row_bytes: gs_value::MAX_ROW_BYTES - (if bounded { 0 } else { 1 }) };
        checked(gs_engine_query::pull(h,source)); let value = row(h).values[0];
        assert(value.descriptor.tag == gs_value::TEXT && !value.is_null && gs_catalog::equal(value.bytes,"echo:"));
        assert(count(0) == 1 && count(1) == 1 && count(4) == 1);
        if !bounded { prefix_work = available - s.work.remaining; }
        destroy(h);
        assert(count(2) == 1 && count(4) == 1);
    }
    mode(0);
    if parent.len != 0 {
        assert(gs_engine_connection::set_temporary_directory(connection,parent).status == 0);
        let live = gs_engine_runtime::tracker.live;
        let options = gs_query_execute::Options { memory_bytes: 4096, temp_parent: c.temporary_directory };
        mode(6);
        h = prepare(connection,"SELECT a,n,s FROM t CROSS JOIN p() WHERE a<=3 ORDER BY a,n");
        checked(gs_engine_query::open(h,options));
        for i in 12 {
            checked(gs_engine_query::pull(h));
            let values = row(h).values;
            assert(values[0].integer == i / 4 + 1 && values[1].integer == i % 4 + 10);
            assert(!values[2].is_null && values[2].bytes.len == 1300 &&
                values[2].bytes[0] == 'a' + (i % 4) as u8 && values[2].bytes[1299] == values[2].bytes[0]);
        }
        assert(gs_engine_query::pull(h).done && count(0) == 1 && count(1) == 2 && count(2) == 1 &&
            count(3) == gs_host_native::END_DONE as u64);
        let successful = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters;
        assert(successful.spill_bytes_written > 0 && successful.spill_bytes_read > 0);
        destroy(h);

        mode(7);
        h = prepare(connection,"SELECT n,s,b FROM p() ORDER BY n");
        checked(gs_engine_query::open(h,options));
        let failed = gs_engine_query::pull(h);
        assert(failed.diagnostic.status == 1012 && failed.diagnostic.subcode == 91 &&
            failed.diagnostic.secondary == 0 && count(0) == 1 && count(1) == 2 && count(2) == 1 &&
            count(3) == gs_host_native::END_ERROR as u64);
        let rejected = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters;
        assert(rejected.spill_bytes_written > 0 && rejected.rows_emitted == 0);
        destroy(h);
        assert(count(2) == 1 && c.quota.used == 0 && c.quota.descriptor_used == 0 &&
            gs_engine_runtime::tracker.live == live);
        assert(gs_engine_connection::set_temporary_directory(connection,"").status == 0);
        mode(0);
    }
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
    table_masks(connection);
    fixed_domain_lanes(connection);
    stored_byte_lanes(connection);
    h = prepare(connection,"SELECT a,e FROM t ORDER BY a DESC"); gs_engine_runtime::statements.contexts[h.index].io.calls_left = 0;
    let start = gs_engine_query::open(h,gs_query_execute::Options { memory_bytes: 4096, expression_bytes: 4096, temp_parent: directory });
    let exhausted = if start.diagnostic.status != 0 { start } else { gs_engine_query::pull(h) };
    assert(exhausted.diagnostic.status == gs_memory::LIMIT && gs_engine_runtime::statements.contexts[h.index].io.calls_left == 0); destroy(h);
    assert(gs_engine_connection::close(connection).status == 0);
    var lock: u8[48] = [0;48]; lock[..41].move_from(name[..]); lock[41..].move_from(".gslock");
    assert(gs_native::unlink(directory,name,error) == 0 && gs_native::unlink(directory,lock,error) == 0);
    assert(gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,directory).status == 0);
}
fn indexed_join(connection: gs_runtime::Handle, rows: i64) {
    let ci = gs_engine_connection::context_index(connection); assert(ci >= 0);
    gs_engine_mutation_fixture::ddl(gs_engine_connection::pool_handle(ci),"CREATE UNIQUE INDEX t_a ON t(a)");
    let sql = "SELECT l.a,r.a FROM t AS l LEFT JOIN t AS r ON r.a=l.a AND r.a<3 ORDER BY l.a";
    for reference in [false,true] {
        var h = prepare(connection,sql);
        checked(gs_engine_query::open(h,gs_query_execute::Options { reference: reference }));
        for i in rows {
            checked(gs_engine_query::pull(h)); let values = row(h).values;
            assert(!values[0].is_null && values[0].integer == i + 1);
            assert(values[1].descriptor.tag == gs_value::BIGINT && values[1].is_null == (i >= 2));
            if !values[1].is_null { assert(values[1].integer == i + 1); }
        }
        assert(gs_engine_query::pull(h).done);
        let probes = gs_engine_runtime::statements.contexts[h.index].metrics.value.counters.index_probes;
        assert(if reference { probes == 0 } else { probes >= rows as u64 });
        destroy(h);
    }
}
fn main() {
    assert(gs_engine_runtime::initialize().status == 0); var connection = gs_engine_connection::open_memory().handle;
    let arguments = args(); assert(arguments.len == 1 || arguments.len == 2);
    assert(connection.object_id != 0); populate(connection,64); constants(connection); tables(connection,64); cancellation(connection);
    fill_mask_table(connection); table_masks(connection);
    fill_fixed_domains(connection); fixed_domain_lanes(connection);
    populate_byte_lanes(connection); stored_byte_lanes(connection);
    providers(connection,if arguments.len == 2 { arguments[1] } else { "" });
    if arguments.len == 2 { native(arguments[1],connection,64); }
    indexed_join(connection,64);
    assert(gs_engine_connection::close(connection).status == 0 && gs_engine_runtime::runtime.count == 0);
    assert(gs_engine_runtime::shutdown().status == 0); print("prepared query leaves: real memory/native sources, typed output, provider callbacks, reset, cancellation and shared spill IO");
}
