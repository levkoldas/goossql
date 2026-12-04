import goossql from "../../src";
import query_execute_fixture from "../fixtures";

fn pull(run: gs_temporary::Run&, quota: gs_temporary::Quota&, handle: gs_query_execute::CursorHandle,
    sources: gs_query_execute_fixture::Sources&, expected: i64, done: bool = false, error: i32 = 0) {
    var tracker = gs_native_budget::Tracker {}; var meter = gs_work::unlimited(); var io = gs_native::IOBudget {};
    let clock = gs_builtin::StatementClock {}; let parameters: const gs_value::Value[:] = gs_query_execute_fixture::engine_parameters[..0];
    let row = gs_query_execute::step(gs_query_execute_fixture::engine_broker,gs_query_execute_fixture::engine_accounting,gs_query_execute_fixture::engine_slab,tracker,run,quota,
        gs_query_execute_fixture::engine_rows,gs_query_execute_fixture::engine_hashes,gs_query_execute_fixture::engine_sorts,gs_query_execute_fixture::engine_executions.contexts[handle.index],
        gs_query_execute_fixture::engine_views[handle.index],parameters,gs_query_execute_fixture::engine_json,clock,meter,sources,io,gs_query_execute_fixture::open,gs_query_execute_fixture::next,gs_query_execute_fixture::close,gs_query_execute_fixture::call,gs_query_execute_fixture::poll);
    assert(row.diagnostic.status == error);
    if error != 0 { return; }
    assert(row.done == done); if done { return; }
    let directory = gs_value::validate_directory(row.bytes); assert(directory.status == 0 && directory.fields == 1);
    let value = gs_value::decode_field(row.bytes,directory,0,gs_value::Type {});
    assert(value.status == 0 && !value.value.is_null && value.value.integer == expected);
}
fn main() {
    gs_query_execute_fixture::ensure_engine(); let b .= gs_query_execute_fixture::engine_broker;
    var sources = gs_query_execute_fixture::Sources {};
    assert(gs_query_execute_fixture::table(sources,[gs_query_execute_fixture::integer(1),gs_query_execute_fixture::integer(2),gs_query_execute_fixture::integer(3)],1) == 1);
    assert(gs_query_execute_fixture::table(sources,[gs_query_execute_fixture::integer(10),gs_query_execute_fixture::integer(20),gs_query_execute_fixture::integer(30)],1) == 2);
    assert(gs_query_execute_fixture::table(sources,[gs_query_execute_fixture::integer(100),gs_query_execute_fixture::integer(200),gs_query_execute_fixture::integer(300)],1) == 3);
    var plan = gs_relational::Plan {}; let field = gs_query_execute_fixture::field(plan); plan.root = gs_query_execute_fixture::scan(plan,1,[field]);
    for id in plan.ids { sources.ids.push(id); }
    var owners: gs_memory::Handle[3] = [gs_memory::Handle {};3];
    var plans: gs_plan_store::Handle[3] = [gs_plan_store::Handle {};3];
    var cursors: gs_query_execute::CursorHandle[3] = [gs_query_execute::CursorHandle {};3];
    var quotas: gs_temporary::Quota[3] = [gs_temporary::Quota {};3];
    var runs: gs_temporary::RunHandle[3] = [gs_temporary::RunHandle {};3];
    for i in 2 {
        owners[i] = gs_memory::open(b,gs_memory::Limits {}).handle; assert(owners[i].broker != 0);
        let run = gs_temporary::allocate_run(gs_query_execute_fixture::engine_runs,gs_query_execute_fixture::engine_run_accounting,b,owners[i]);
        assert(run.status == 0); runs[i] = run.handle;
        assert(gs_temporary::init_quota(b,owners[i],quotas[i],8500 + i as u64,0) == 0);
        plan.sources[0].object_id = (i + 1) as u64; let compiled = gs_relational::view(plan);
        let installed = gs_plan_store::install(gs_query_execute_fixture::engine_plans,b,owners[i],compiled); assert(installed.status == 0); plans[i] = installed.handle;
        let allocated = gs_query_execute::allocate_runtime(gs_query_execute_fixture::engine_executions,gs_query_execute_fixture::engine_accounting,b,owners[i]);
        assert(allocated.status == 0); cursors[i] = allocated.handle;
        while gs_query_execute_fixture::engine_views.len <= cursors[i].index { gs_query_execute_fixture::engine_views.push(gs_plan_store::empty(gs_query_execute_fixture::engine_plans)); }
        assert(gs_plan_store::view(gs_query_execute_fixture::engine_plans,b,plans[i],gs_query_execute_fixture::engine_views[cursors[i].index]) == 0);
        assert(gs_query_execute::initialize(b,gs_query_execute_fixture::engine_accounting,gs_query_execute_fixture::engine_executions.contexts[cursors[i].index],owners[i],gs_query_execute_fixture::next_identity(),
            gs_query_execute::Options {},gs_query_execute_fixture::engine_views[cursors[i].index]) == 0);
    }
    let a: gs_temporary::Run& = gs_query_execute_fixture::engine_runs.runs[runs[0].index];
    let z: gs_temporary::Run& = gs_query_execute_fixture::engine_runs.runs[runs[1].index];
    pull(a,quotas[0],cursors[0],sources,1); pull(z,quotas[1],cursors[1],sources,10);
    pull(a,quotas[0],cursors[0],sources,2); pull(z,quotas[1],cursors[1],sources,20);
    var tracker = gs_native_budget::Tracker {}; var meter = gs_work::unlimited(); var io = gs_native::IOBudget {};
    let closed = gs_query_execute::close(b,gs_query_execute_fixture::engine_slab,tracker,a,quotas[0],gs_query_execute_fixture::engine_rows,gs_query_execute_fixture::engine_hashes,gs_query_execute_fixture::engine_sorts,
        gs_query_execute_fixture::engine_executions.contexts[cursors[0].index],sources,meter,io,gs_query_execute_fixture::close,gs_query_execute_fixture::poll); assert(closed.status == 0);
    let stale = cursors[0];
    assert(gs_query_execute::release_runtime(gs_query_execute_fixture::engine_executions,b,cursors[0]) == 0);
    assert(gs_plan_store::release(gs_query_execute_fixture::engine_plans,b,plans[0]) == 0);
    let stale_run = runs[0];
    assert(gs_temporary::release_run(gs_query_execute_fixture::engine_runs,b,runs[0]) == 0);
    assert(gs_temporary::close_quota(b,owners[0],quotas[0]) == 0 && gs_memory::close(b,owners[0]) == 0);
    owners[2] = gs_memory::open(b,gs_memory::Limits {}).handle; assert(owners[2].broker != 0);
    assert(gs_temporary::init_quota(b,owners[2],quotas[2],8502,0) == 0);
    let run = gs_temporary::allocate_run(gs_query_execute_fixture::engine_runs,gs_query_execute_fixture::engine_run_accounting,b,owners[2]);
    assert(run.status == 0); runs[2] = run.handle;
    assert(runs[2].index == stale_run.index && gs_temporary::run_index(gs_query_execute_fixture::engine_runs,b,stale_run) < 0);
    let c: gs_temporary::Run& = gs_query_execute_fixture::engine_runs.runs[runs[2].index];
    plan.sources[0].object_id = 3; let compiled = gs_relational::view(plan);
    let installed = gs_plan_store::install(gs_query_execute_fixture::engine_plans,b,owners[2],compiled); assert(installed.status == 0); plans[2] = installed.handle;
    let allocated = gs_query_execute::allocate_runtime(gs_query_execute_fixture::engine_executions,gs_query_execute_fixture::engine_accounting,b,owners[2]);
    assert(allocated.status == 0); cursors[2] = allocated.handle;
    assert(cursors[2].index == stale.index && gs_query_execute::runtime_index(gs_query_execute_fixture::engine_executions,b,stale) < 0);
    assert(gs_plan_store::view(gs_query_execute_fixture::engine_plans,b,plans[2],gs_query_execute_fixture::engine_views[cursors[2].index]) == 0);
    assert(gs_query_execute::initialize(b,gs_query_execute_fixture::engine_accounting,gs_query_execute_fixture::engine_executions.contexts[cursors[2].index],owners[2],gs_query_execute_fixture::next_identity(),
        gs_query_execute::Options {},gs_query_execute_fixture::engine_views[cursors[2].index]) == 0);
    pull(c,quotas[2],cursors[2],sources,100);
    sources.cancelled = true; pull(c,quotas[2],cursors[2],sources,0,false,gs_work::CANCELLED); sources.cancelled = false;
    assert(gs_query_execute::reset(b,gs_query_execute_fixture::engine_executions.contexts[cursors[2].index],gs_query_execute_fixture::next_identity()) == 0);
    pull(c,quotas[2],cursors[2],sources,100); pull(z,quotas[1],cursors[1],sources,30); pull(z,quotas[1],cursors[1],sources,0,true);
    pull(c,quotas[2],cursors[2],sources,200); pull(c,quotas[2],cursors[2],sources,300); pull(c,quotas[2],cursors[2],sources,0,true);
    for i in 1..3 {
        assert(gs_query_execute::release_runtime(gs_query_execute_fixture::engine_executions,b,cursors[i]) == 0);
        assert(gs_plan_store::release(gs_query_execute_fixture::engine_plans,b,plans[i]) == 0);
        assert(gs_temporary::release_run(gs_query_execute_fixture::engine_runs,b,runs[i]) == 0);
        assert(gs_temporary::close_quota(b,owners[i],quotas[i]) == 0);
        assert(gs_memory::live_total(b.accounts[owners[i].index]) == 0 && gs_memory::close(b,owners[i]) == 0);
    }
    assert(sources.opens == 4 && sources.closes == 4);
    print("interleaved executor cursors: early finalize, slot reuse, cancellation and reset passed");
}
