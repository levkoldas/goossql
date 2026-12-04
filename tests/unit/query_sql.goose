import goossql from "../../src";
import goossql.query_compile;
import query_execute_fixture from "../fixtures";

fn query(sql: const u8[:], expected: const gs_value::Value[:], error: i32 = 0, subcode: u32 = 0) {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,8401,0) == 0);
    let owner = gs_memory::open(broker,gs_memory::Limits {}).handle; assert(owner.broker != 0);
    var lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,16777216,lease).status == 0);
    {
        var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {};
        var workspace = gs_query_compile::Workspace {}; var plan = gs_relational::Plan {};
        var hosts = gs_query_catalog::Hosts {}; let entries: gs_catalog::Entry[0] = [];
        let schema = gs_catalog::View { entries: entries, bytes: "" };
        let prepared = gs_query_compile::prepare(sql,schema,hosts,workspace,ast,scalar,plan,broker,lease);
        if prepared.status != 0 { print(sql," prepare=",prepared.status," at=",prepared.start); }
        assert(prepared.status == 0);
        var sources = gs_query_execute_fixture::Sources {};
        gs_query_execute_fixture::execute(plan,sources,expected,1,error,false,-1,false,subcode);
    }
    assert(gs_host::release(broker,lease) == 0 && gs_memory::close(broker,owner) == 0);
}
fn main() {
    query("SELECT 1+2",[gs_query_execute_fixture::integer(3)]);
    query("SELECT CASE WHEN TRUE THEN 7 ELSE CAST('bad' AS BIGINT) END",[gs_query_execute_fixture::integer(7)]);
    query("SELECT (SELECT 1)",[gs_query_execute_fixture::integer(1)]);
    query("SELECT (SELECT 1 WHERE FALSE)",[gs_query_execute_fixture::missing()]);
    query("SELECT (SELECT 1 UNION ALL SELECT 2)",gs_query_execute_fixture::NO_VALUES,gs_value::RANGE,gs_query_execute::SCALAR_CARDINALITY);
    query("SELECT COUNT(*)",[gs_query_execute_fixture::integer(1)]);
    query("SELECT SUM(x) FROM (SELECT 1 AS x UNION ALL SELECT 2) q",[gs_query_execute_fixture::integer(3)]);
    query("SELECT ROW_NUMBER() OVER(ORDER BY x) FROM (SELECT 1 AS x UNION ALL SELECT 2) q",[gs_query_execute_fixture::integer(1),gs_query_execute_fixture::integer(2)]);
    query("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<3) SELECT x FROM n",[gs_query_execute_fixture::integer(1),gs_query_execute_fixture::integer(2),gs_query_execute_fixture::integer(3)]);
    print("parsed SQL, typed lowering and physical operator scenarios passed");
}
