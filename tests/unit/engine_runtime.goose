import os;
import goossql from "../../src";
import goossql.engine_runtime;

fn main() {
    let arguments = args();
    let limited = arguments.len == 2 && arguments[1] == "limited";
    let result = gs_engine_runtime::initialize(gs_engine_runtime::Options { runtime_limit: if limited { 4096 } else { 0 } });
    if limited {
        assert(result.status == gs_memory::LIMIT && result.cleanup_status == 0);
        assert(gs_engine_runtime::control.phase == gs_engine_runtime::RETIRED && !gs_engine_runtime::control.native_active);
        assert(gs_memory::runtime_live(gs_engine_runtime::broker) == 0);
    } else {
        assert(result.status == 0 && gs_engine_runtime::usable());
        assert(gs_engine_runtime::control.identity != 0 && gs_engine_runtime::runtime.identity == gs_engine_runtime::control.identity);
        assert(gs_engine_runtime::initialize().status == gs_memory::MISUSE);
        var connection = gs_runtime::allocate_connection(gs_engine_runtime::runtime,gs_engine_runtime::runtime_accounting,gs_engine_runtime::broker).handle;
        assert(connection.object_id != 0);
        assert(gs_engine_runtime::shutdown().status == gs_memory::BUSY && gs_engine_runtime::usable());
        assert(gs_runtime::release_connection(gs_engine_runtime::runtime,gs_engine_runtime::broker,connection) == 0);
        var token: u64 = 0;
        assert(gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
        assert(gs_engine_runtime::shutdown().status == gs_memory::BUSY && gs_engine_runtime::usable());
        assert(!gs_engine_runtime::executions.closed && !gs_engine_runtime::bindings.closed && !gs_engine_runtime::runtime.closed);
        assert(gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
        assert(gs_engine_runtime::shutdown().status == 0);
        assert(gs_engine_runtime::control.phase == gs_engine_runtime::RETIRED && !gs_engine_runtime::control.native_active);
        assert(gs_memory::runtime_live(gs_engine_runtime::broker) == 0 && gs_engine_runtime::broker.pending == 0);
        // These GLOBAL physical owners have not died yet. Do not discard their
        // retained accounting before generated main eventually calls goose_exit.
        assert(gs_engine_runtime::broker.retained > 0);
    }
    assert(!gs_engine_runtime::usable() && gs_engine_runtime::initialize().status == gs_memory::MISUSE);
    var identity: u64 = 123; var error = gs_native::Error {};
    assert(gs_native::runtime_identity(identity,error) == gs_native::INVALID && identity == 123);
    print("engine owner-thread startup, BUSY preflight, failure unwind and retained-root retirement passed");
}
