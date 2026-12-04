import goossql from "../../src";
import goossql.host;
import query_execute_fixture from "../fixtures";

var current = gs_plan_store::empty(gs_query_execute_fixture::engine_plans);
const TEXT = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
fn evaluate(runtime: gs_query_execute::Runtime&, tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&, quota: gs_temporary::Quota&,
    sources: gs_query_execute_fixture::Sources&, expression_id: i64, fields: const i64[:], values: const gs_value::Value[:], output: u8[:],
    meter: gs_work::Meter&, io: gs_native::IOBudget&, clock: const gs_builtin::StatementClock&) -> gs_query_execute::ScalarResult {
    return gs_query_execute::expression(gs_query_execute_fixture::engine_broker,gs_query_execute_fixture::engine_accounting,
        gs_query_execute_fixture::engine_slab,tracker,run,quota,gs_query_execute_fixture::engine_rows,
        gs_query_execute_fixture::engine_hashes,gs_query_execute_fixture::engine_sorts,runtime,current,expression_id,fields,values,
        runtime.values[..0],output,gs_query_execute_fixture::engine_json,clock,meter,sources,io,
        gs_query_execute_fixture::open,gs_query_execute_fixture::next,gs_query_execute_fixture::close,gs_query_execute_fixture::call,gs_query_execute_fixture::poll);
}
fn scenario(source_rows: bool) {
    let broker .= gs_query_execute_fixture::engine_broker;
    var owner = gs_memory::open(broker,gs_memory::Limits {}).handle; assert(owner.broker != 0);
    var metadata = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,16777216,metadata).status == 0);
    {
        var sources = gs_query_execute_fixture::Sources {}; var plan = gs_relational::Plan {};
        var tracker = gs_native_budget::Tracker {}; var io = gs_native::IOBudget {}; var meter = gs_work::unlimited();
        let clock = gs_builtin::StatementClock { initialized: true };
        let label = gs_query_execute_fixture::field(plan,TEXT); let target = gs_query_execute_fixture::field(plan);
        let inside = gs_query_execute_fixture::field(plan);
        let object = gs_query_execute_fixture::table(sources,[gs_query_execute_fixture::integer(1),gs_query_execute_fixture::integer(2)],1);
        let scan = gs_query_execute_fixture::scan(plan,object,[inside]); plan.nodes[scan].kind = gs_relational::PROVIDER;
        let predicate = gs_query_execute_fixture::comparison(plan,inside,target,gs_expression::LESS);
        let columns = plan.nodes[scan].fields;
        plan.nodes.push(gs_relational::Node { kind: gs_relational::FILTER, left: scan, spec: predicate, fields: columns, required: columns });
        plan.subqueries.push(gs_relational::Subquery { root: plan.nodes.len - 1 });
        let scalar = gs_query_execute_fixture::deferred(plan,gs_relational::SUBQUERY_INPUT,0,gs_value::Type {});
        let text = gs_query_execute_fixture::input(plan,label); let integer = gs_query_execute_fixture::input(plan,target);
        plan.root = if source_rows { scan } else { -1 };
        for id in plan.ids { sources.ids.push(id); }
        let candidate = gs_relational::view(plan);
        let installed = gs_plan_store::install(gs_query_execute_fixture::engine_plans,broker,owner,candidate);
        assert(installed.status == 0); var plan_handle = installed.handle;
        assert(gs_plan_store::view(gs_query_execute_fixture::engine_plans,broker,plan_handle,current) == 0);
        let leased = gs_query_execute::allocate_runtime(gs_query_execute_fixture::engine_executions,gs_query_execute_fixture::engine_accounting,broker,owner);
        assert(leased.status == 0); var execution_handle = leased.handle;
        var run_lease = gs_temporary::allocate_run(gs_query_execute_fixture::engine_runs,gs_query_execute_fixture::engine_run_accounting,broker,owner);
        assert(run_lease.status == 0);
        let runtime .= gs_query_execute_fixture::engine_executions.contexts[execution_handle.index];
        let run .= gs_query_execute_fixture::engine_runs.runs[run_lease.handle.index];
        var quota = gs_temporary::Quota {}; assert(gs_temporary::init_quota(broker,owner,quota,8502,0) == 0);
        assert(gs_query_execute::initialize_expressions_metered(broker,gs_query_execute_fixture::engine_accounting,runtime,owner,
            gs_query_execute_fixture::next_identity(),gs_query_execute::Options {},current,meter,sources,gs_query_execute_fixture::poll) == 0);
        if source_rows {
            var count: i64 = 0;
            loop {
                let row = gs_query_execute::step_source(broker,gs_query_execute_fixture::engine_accounting,gs_query_execute_fixture::engine_slab,
                    tracker,run,quota,gs_query_execute_fixture::engine_rows,gs_query_execute_fixture::engine_hashes,gs_query_execute_fixture::engine_sorts,
                    runtime,current,runtime.values[..0],gs_query_execute_fixture::engine_json,clock,meter,sources,io,
                    gs_query_execute_fixture::open,gs_query_execute_fixture::next,gs_query_execute_fixture::close,gs_query_execute_fixture::call,gs_query_execute_fixture::poll);
                assert(row.diagnostic.status == 0);
                if row.done { break; } count += 1;
            }
            assert(count == 2 && runtime.active && !runtime.ended);
        }
        var payload: u8[3] = ['a','b','c']; var output: u8[64] = [0;64]; var other: u8[64] = [0;64];
        let fields = [target,label];
        let supplied = [gs_query_execute_fixture::integer(2),gs_value::Value { descriptor: TEXT, is_null: false, bytes: payload }];
        let copied = evaluate(runtime,tracker,run,quota,sources,text,fields,supplied,output,meter,io,clock);
        assert(copied.diagnostic.status == 0 && copied.bytes_used == 3 && copied.value.bytes == "abc");
        payload[0] = 'z'; assert(copied.value.bytes == "abc");
        let one = evaluate(runtime,tracker,run,quota,sources,scalar,fields,supplied,other,meter,io,clock);
        if one.diagnostic.status != 0 || one.value.is_null || one.value.integer != 1 {
            print("scalar source=",source_rows," status=",one.diagnostic.status," null=",one.value.is_null," integer=",one.value.integer," subcode=",one.diagnostic.subcode);
        }
        assert(one.diagnostic.status == 0 && !one.value.is_null && one.value.integer == 1);
        let none = evaluate(runtime,tracker,run,quota,sources,scalar,[target],[gs_query_execute_fixture::integer(1)],other,meter,io,clock);
        assert(none.diagnostic.status == 0 && none.value.is_null && copied.value.bytes == "abc");
        assert(sources.opens == 1 && sources.closes == 1);
        let omitted = evaluate(runtime,tracker,run,quota,sources,integer,[label],[gs_value::Value { descriptor: TEXT, is_null: false, bytes: "different" }],other,meter,io,clock);
        assert(omitted.diagnostic.status == gs_query_execute::MISUSE && runtime.ended && !runtime.active);
        assert(gs_query_execute::close(broker,gs_query_execute_fixture::engine_slab,tracker,run,quota,gs_query_execute_fixture::engine_rows,
            gs_query_execute_fixture::engine_hashes,gs_query_execute_fixture::engine_sorts,runtime,sources,meter,io,
            gs_query_execute_fixture::close,gs_query_execute_fixture::poll).status == gs_query_execute::MISUSE);
        assert(gs_query_execute::release_runtime(gs_query_execute_fixture::engine_executions,broker,execution_handle) == 0);
        assert(gs_temporary::release_run(gs_query_execute_fixture::engine_runs,broker,run_lease.handle) == 0);
        assert(gs_temporary::close_quota(broker,owner,quota) == 0 && gs_plan_store::release(gs_query_execute_fixture::engine_plans,broker,plan_handle) == 0);
    }
    assert(gs_host::release(broker,metadata) == 0 && gs_memory::close(broker,owner) == 0);
}
fn main() {
    gs_query_execute_fixture::ensure_engine(); scenario(false); scenario(true);
    print("mutation scalar bindings, correlated provider replay, copied output and source snapshot lifetime passed");
}
