import .runtime;
import .connection_io;
import .query_source;
import .query_compile;
import .host_pool;
import .bindings;
import .plan_store;
import .connection_pool;
import .ddl_store;
import .mutation_store;
import .statement_pool;
import .table_schema_pool;
import .transaction_pool;
import .engine_c_exports;
import .engine_c_batch_storage;
import .c_administration_state;
import .c_trace;
namespace gs_engine_runtime;

// PDF §§5,8: one owner thread and one program-lifetime set of flat typed pools.
// Public dispatch borrows these roots directly, never through an opaque carrier.
// Logical retirement does not pretend to free globals: the C owner must invoke
// goose_exit only AFTER shutdown returns and no Goose frame remains active.
const COLD: u8 = 0;
const STARTING: u8 = 1;
const READY: u8 = 2;
const RETIRING: u8 = 3;
const RETIRED: u8 = 4;
struct Options { runtime_limit: u64 = 0, native_metadata: u64 = 33554432 }
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, native_status: i32 = 0,
    error: gs_native::Error = gs_native::Error {}
}
struct Control {
    phase: u8 = COLD, thread: u64 = 0, identity: u64 = 0, native_active: bool = false,
    metadata: gs_memory::Handle = gs_memory::Handle {}, native_owner: gs_memory::Handle = gs_memory::Handle {}
}
var control = Control {};
var broker = gs_memory::Broker {};
var runtime = gs_runtime::Runtime {};
var runtime_accounting = gs_runtime::Accounting {};
var tracker = gs_native_budget::Tracker {};
var pager = gs_pager::Store {};
var pager_receipts = gs_pager::Receipts {};
var executions = gs_query_execute::Pool {};
var execution_accounting = gs_query_execute::Accounting {};
var runs = gs_temporary::RunPool {};
var run_accounting = gs_temporary::RunAccounting {};
var slab = gs_slab::Pool {};
var rows = gs_query_rows::Pool {};
var hashes = gs_query_join::HashIndex {};
var sorts = gs_query_sort::Cursor {};
var plans = gs_plan_store::Store {};
// Refreshed from its immutable handle before EVERY execution operation. The
// owner-thread/reentry guard keeps this header unchanged while the VM runs;
// payloads remain owned by plans, never by an operation-local wrapper.
var current_plan = gs_plan_store::empty(plans);
var plan_receipts = gs_plan_store::Receipts {};
var json = gs_json::JsonWorkspace {};
var sources = gs_query_source::Pool {};
var source_accounting = gs_query_source::Accounting {};
var programs = gs_schema_program::Pool {};
var program_accounting = gs_schema_program::Accounting {};
var hosts = gs_host_pool::Pool {};
var host_accounting = gs_host_pool::Accounting {};
var bindings = gs_bindings::Pool {};
var binding_accounting = gs_bindings::Accounting {};
var connections = gs_connection_pool::Pool {};
var connection_accounting = gs_connection_pool::Accounting {};
var ddl = gs_ddl_store::Pool {};
var ddl_accounting = gs_ddl_store::Accounting {};
var mutations = gs_mutation_store::Pool {};
var mutation_accounting = gs_mutation_store::Accounting {};
var statements = gs_statement_pool::Pool {};
var statement_accounting = gs_statement_pool::Accounting {};
var table_schemas = gs_table_schema_pool::Pool {};
var table_schema_accounting = gs_table_schema_pool::Accounting {};
var transactions = gs_transaction_pool::Pool {};
var transaction_accounting = gs_transaction_pool::Accounting {};
var administrative_payload = gs_slab::Pool {};

fn guarded() -> bool { return control.thread != 0 && control.thread == gs_native::thread_identity(); }
fn usable() -> bool { return control.phase == READY && guarded() && gs_host_native::api_guard() == 0 && gs_c_trace::guarded_status() == 0; }
fn native_result(status: i32, error: gs_native::Error) -> Result {
    let native = gs_native_budget::Result { status: status, native_status: status, error: error };
    return Result { status: gs_host::status_of(native,0), native_status: status, error: error };
}
fn shutdown() -> Result {
    if !guarded() || control.phase == COLD || control.phase == RETIRED { return Result { status: gs_memory::MISUSE }; }
    let traced = gs_c_trace::guarded_status(); if traced != 0 { return Result { status: traced }; }
    if control.phase != RETIRING {
        if runtime.count != 0 { return Result { status: gs_memory::BUSY }; }
        if gs_c_trace::registered() { return Result { status: gs_memory::BUSY }; }
        let exported = gs_engine_c_exports::shutdown(broker,tracker);
        if exported.status != 0 { return Result { status: gs_host::sql_native(exported.status), cleanup_status: exported.cleanup_status,
            native_status: exported.native.native_status, error: exported.error }; }
        // All active statements, registrations, snapshots and detached exports
        // have live broker charges. Only the runtime directory root may remain.
        let root_live = if runtime.identity != 0 && !runtime.closed { gs_runtime::ROOT_CHARGE } else { 0 as u64 };
        if broker.identity != 0 && (broker.pending != 0 || gs_memory::runtime_live(broker) > root_live) {
            return Result { status: gs_memory::BUSY };
        }
        if control.native_active {
            var stats = gs_native::MemoryStats {}; var error = gs_native::Error {};
            let status = gs_native::memory_stats(stats,error); if status != 0 { return native_result(status,error); }
            if stats.live_resources != 0 || stats.live_tokens != 0 { return Result { status: gs_memory::BUSY }; }
        }
        control.phase = RETIRING;
    }
    var status: i32 = 0;
    status = gs_engine_c_batch_storage::retire(broker); if status != 0 { return Result { status: status }; }
    if gs_c_administration_state::directory.identity != 0 && !gs_c_administration_state::directory.closed {
        status = gs_c_administration_state::retire(broker); if status != 0 { return Result { status: status }; }
    }
    if statements.identity != 0 && !statements.closed {
        status = gs_statement_pool::retire(statements,statement_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if table_schemas.identity != 0 && !table_schemas.closed {
        status = gs_table_schema_pool::retire(table_schemas,table_schema_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if transactions.identity != 0 && !transactions.closed {
        status = gs_transaction_pool::retire(transactions,transaction_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if connections.identity != 0 && !connections.closed {
        status = gs_connection_pool::retire(connections,connection_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if ddl.identity != 0 && !ddl.closed {
        status = gs_ddl_store::retire(ddl,ddl_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if mutations.identity != 0 && !mutations.closed {
        status = gs_mutation_store::retire(mutations,mutation_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if bindings.identity != 0 && !bindings.closed {
        status = gs_bindings::retire(bindings,binding_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if hosts.identity != 0 && !hosts.closed {
        status = gs_host_pool::retire(hosts,host_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if sources.identity != 0 && !sources.closed {
        status = gs_query_source::retire(sources,source_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if programs.identity != 0 && !programs.closed {
        status = gs_schema_program::retire(programs,program_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if executions.identity != 0 && !executions.closed {
        status = gs_query_execute::retire_pool(executions,execution_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if runs.identity != 0 && !runs.closed {
        status = gs_temporary::retire_pool(runs,run_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if plans.identity != 0 && !plans.closed {
        status = gs_plan_store::retire(plans,broker,plan_receipts); if status != 0 { return Result { status: status }; }
    }
    if broker.identity != 0 && !pager.retired {
        status = gs_pager::retire(pager,broker,pager_receipts); if status != 0 { return Result { status: status }; }
    }
    if runtime.identity != 0 && !runtime.closed {
        status = gs_runtime::retire(runtime,runtime_accounting,broker); if status != 0 { return Result { status: status }; }
    }
    if control.native_active {
        if tracker.active {
            let closed = gs_native_budget::shutdown(broker,tracker);
            if closed.status != 0 { return Result { status: gs_host::status_of(closed,0), native_status: closed.native_status, error: closed.error }; }
        } else {
            var error = gs_native::Error {}; let closed = gs_native::shutdown(error);
            if closed != 0 { return native_result(closed,error); }
        }
        control.native_active = false;
    }
    if control.native_owner.broker != 0 {
        status = gs_memory::close(broker,control.native_owner); if status != 0 { return Result { status: status }; }
    }
    if control.metadata.broker != 0 {
        status = gs_memory::close(broker,control.metadata); if status != 0 { return Result { status: status }; }
    }
    control.phase = RETIRED; return Result {};
}
fn failed(primary: Result) -> Result {
    let cleanup = shutdown(); var result = primary; result.cleanup_status = cleanup.status; return result;
}
fn initialize(options: Options = Options {}) -> Result {
    if control.phase != COLD { return Result { status: gs_memory::MISUSE }; }
    control.thread = gs_native::thread_identity(); control.phase = STARTING;
    var error = gs_native::Error {};
    var status = gs_native::init(error);
    if status != 0 { control.phase = RETIRED; return native_result(status,error); }
    control.native_active = true;
    status = gs_native::runtime_identity(control.identity,error); if status != 0 { return failed(native_result(status,error)); }
    status = gs_native::set_metadata_ceiling(options.native_metadata,error); if status != 0 { return failed(native_result(status,error)); }
    status = gs_memory::init(broker,control.identity,options.runtime_limit); if status != 0 { return failed(Result { status: status }); }
    let limits = gs_memory::Limits { total: gs_memory::MAX_LIMIT, metadata: gs_memory::MAX_LIMIT };
    let metadata = gs_memory::open(broker,limits); if metadata.status != 0 { return failed(Result { status: metadata.status }); }
    control.metadata = metadata.handle;
    let native = gs_memory::open(broker,limits); if native.status != 0 { return failed(Result { status: native.status }); }
    control.native_owner = native.handle;
    let attached = gs_native_budget::attach(broker,tracker,control.native_owner);
    if attached.status != 0 { return failed(Result { status: gs_host::status_of(attached,0), native_status: attached.native_status, error: attached.error }); }
    var secrets: u8[16] = [0;16]; status = gs_native::random_bytes(secrets,error);
    if status != 0 { return failed(native_result(status,error)); }
    status = gs_runtime::init(runtime,runtime_accounting,broker,control.metadata,control.identity,gs_page::read_u64(secrets,0),gs_page::read_u64(secrets,8));
    if status != 0 { return failed(Result { status: status }); }
    status = gs_slab::init(slab,broker,100001); if status != 0 { return failed(Result { status: status }); }
    status = gs_plan_store::init(plans,broker,control.metadata,100002).status; if status != 0 { return failed(Result { status: status }); }
    status = gs_query_execute::init_pool(executions,execution_accounting,broker,control.metadata,100003); if status != 0 { return failed(Result { status: status }); }
    status = gs_temporary::init_pool(runs,run_accounting,broker,control.metadata,100004); if status != 0 { return failed(Result { status: status }); }
    status = gs_query_source::init(sources,source_accounting,broker,control.metadata,100005); if status != 0 { return failed(Result { status: status }); }
    status = gs_schema_program::init(programs,program_accounting,broker,control.metadata,100006); if status != 0 { return failed(Result { status: status }); }
    status = gs_host_pool::init(hosts,host_accounting,broker,control.metadata,100007); if status != 0 { return failed(Result { status: status }); }
    status = gs_bindings::init(bindings,binding_accounting,broker,control.metadata,100008); if status != 0 { return failed(Result { status: status }); }
    status = gs_connection_pool::init(connections,connection_accounting,broker,control.metadata,100009); if status != 0 { return failed(Result { status: status }); }
    status = gs_ddl_store::init(ddl,ddl_accounting,broker,control.metadata,100010); if status != 0 { return failed(Result { status: status }); }
    status = gs_mutation_store::init(mutations,mutation_accounting,broker,control.metadata,100011); if status != 0 { return failed(Result { status: status }); }
    status = gs_statement_pool::init(statements,statement_accounting,broker,control.metadata,100012); if status != 0 { return failed(Result { status: status }); }
    status = gs_table_schema_pool::init(table_schemas,table_schema_accounting,broker,control.metadata,100013); if status != 0 { return failed(Result { status: status }); }
    status = gs_transaction_pool::init(transactions,transaction_accounting,broker,control.metadata,100014); if status != 0 { return failed(Result { status: status }); }
    status = gs_slab::init(administrative_payload,broker,100015); if status != 0 { return failed(Result { status: status }); }
    status = gs_c_administration_state::initialize(broker,control.metadata,100016); if status != 0 { return failed(Result { status: status }); }
    control.phase = READY; return Result {};
}
