import .engine_statement;
import .error;
import .ffi;
import .engine_c_exports;
import .engine_c_host;
import .engine_c_administration;
import .c_trace;
import .engine_c_convenience;
import .engine_c_batch;
import .c_api_native;
namespace gs_c_api;

// Private compiler ABI. Only platform/public.c includes its generated header.
// Public records never alias these compiler-defined layouts.
struct OpenConfig {
    clean: u64 = 33554432, dirty: u64 = 67108864, query: u64 = 33554432,
    metadata: u64 = 33554432, private_db: u64 = 268435456, total: u64 = 201326592,
    memory_bytes: u64 = 268435456, dirty_bytes: u64 = 67108864,
    clean_frames: i64 = 256, pin_capacity: i64 = 64,
    readonly: u32 = 0, immutable: u32 = 0,
    catalog_bytes: u64 = 33554432, temp_bytes: u64 = 1073741824,
    temp_descriptors: u64 = gs_temporary::DEFAULT_DESCRIPTORS,
    work_units: u64 = 100000000, poll_interval: u64 = 1024,
    io_calls: u64 = 100000000, cancel_token: u64 = 0, deadline_ns: u64 = 0,
    compilation_bytes: u64 = 8388608, execution_bytes: i64 = 262144,
    allowed_capabilities: u64 = 0, allow_external_effects: u32 = 0,
    sql_bytes: i64 = 1048576, identifier_bytes: i64 = 128,
    parse_tokens: i64 = 262144, parse_nodes: i64 = 262144, parse_edges: i64 = 262144, parse_nesting: i64 = 256,
    compilation_work: i64 = 16777216, bind_nodes: i64 = 262144, bind_instructions: i64 = 1048576,
    constant_bytes: i64 = 16777216, bind_nesting: i64 = 256,
    row_bytes: i64 = gs_value::MAX_ROW_BYTES, expression_bytes: i64 = 65536, execution_nesting: i64 = 64,
    recursive_rows: u64 = 1000000, recursive_iterations: u64 = 1000, merge_fan_in: i64 = 16,
    provider_batch_rows: i64 = 1024, provider_batch_bytes: i64 = 262144, provider_error_bytes: i64 = 65536,
    scalar_arguments: i64 = 1024, max_result_bytes: u64 = 1048576, max_error_bytes: u64 = 65536
}
fn operation(c: const OpenConfig&) -> gs_operation::Options {
    return gs_operation::Options { work_units: c.work_units, poll_interval: c.poll_interval,
        io_calls: c.io_calls, cancel_token: c.cancel_token, deadline_ns: c.deadline_ns };
}
fn configure_statement(c: const OpenConfig&, out: gs_statement_options::Options&) {
    out.operation = operation(c); out.compilation_bytes = c.compilation_bytes;
    out.query.parse.sql_bytes = c.sql_bytes; out.query.parse.identifier_bytes = c.identifier_bytes;
    out.query.parse.tokens = c.parse_tokens; out.query.parse.nodes = c.parse_nodes;
    out.query.parse.edges = c.parse_edges; out.query.parse.nesting = c.parse_nesting;
    out.query.scalar.work = c.compilation_work; out.query.scalar.nodes = c.bind_nodes;
    out.query.scalar.instructions = c.bind_instructions; out.query.scalar.constant_bytes = c.constant_bytes;
    out.query.scalar.nesting = c.bind_nesting;
    out.execution.memory_bytes = c.execution_bytes; out.execution.hard_row_bytes = c.row_bytes;
    out.execution.expression_bytes = c.expression_bytes; out.execution.nesting = c.execution_nesting;
    out.execution.recursive_rows = c.recursive_rows; out.execution.recursive_iterations = c.recursive_iterations;
    out.execution.merge_fan_in = c.merge_fan_in;
    out.source.row_bytes = c.row_bytes; out.source.expression_bytes = c.expression_bytes;
    out.source.batch_rows = c.provider_batch_rows; out.source.batch_bytes = c.provider_batch_bytes;
    out.source.error_bytes = c.provider_error_bytes; out.source.scalar_arguments = c.scalar_arguments;
    out.policy.allowed_capabilities = c.allowed_capabilities; out.policy.allow_external_effects = c.allow_external_effects;
    out.policy.max_result_bytes = c.max_result_bytes; out.policy.max_error_bytes = c.max_error_bytes;
}
fn options(c: const OpenConfig&) -> gs_engine_connection::Options {
    var result = gs_engine_connection::Options {};
    result.limits = gs_memory::Limits { clean: c.clean, dirty: c.dirty, query: c.query,
        metadata: c.metadata, private_db: c.private_db, total: c.total };
    result.memory_bytes = c.memory_bytes; result.dirty_bytes = c.dirty_bytes;
    result.clean_frames = c.clean_frames; result.pin_capacity = c.pin_capacity;
    result.readonly = c.readonly != 0; result.immutable = c.immutable != 0;
    result.catalog_bytes = c.catalog_bytes; result.temp_bytes = c.temp_bytes;
    result.temp_descriptors = c.temp_descriptors; result.operation = operation(c);
    configure_statement(c,result.statement);
    return result;
}
fn handle(runtime: u64, object: u64) -> gs_runtime::Handle { return gs_runtime::Handle { runtime_id: runtime, object_id: object }; }
export fn goose_sql_initialize(runtime_limit: u64, native_metadata: u64, export_bytes: u64, out: gs_error::Info&) -> i32 {
    let result = gs_engine_runtime::initialize(gs_engine_runtime::Options { runtime_limit: runtime_limit, native_metadata: native_metadata });
    out = gs_error::Info { status: result.status, phase: gs_error::OPEN, cleanup_status: result.cleanup_status,
        native_status: result.native_status, platform_code: result.error.platform_code, native_cleanup_code: result.error.cleanup_platform_code };
    if result.status != 0 { return result.status; }
    let configured = gs_engine_c_exports::set_limit(gs_engine_runtime::broker,export_bytes); out.status = configured.status;
    out.required = configured.required; out.available = configured.available; return out.status;
}
export fn goose_sql_shutdown(out: gs_error::Info&) -> i32 {
    // A failed initialization may already have completed native retirement.
    // C still owns the Goose program and disposes it only after this returns.
    if gs_engine_runtime::control.phase == gs_engine_runtime::RETIRED && !gs_engine_runtime::control.native_active {
        out = gs_error::Info { phase: gs_error::CLEANUP }; return 0;
    }
    let result = gs_engine_runtime::shutdown();
    out = gs_error::Info { status: result.status, phase: gs_error::CLEANUP, cleanup_status: result.cleanup_status,
        native_status: result.native_status, platform_code: result.error.platform_code, native_cleanup_code: result.error.cleanup_platform_code };
    return result.status;
}
fn connection_info(result: gs_engine_connection::Result, phase: u32) -> gs_error::Info {
    var out = gs_error::Info { status: result.status, phase: phase, cleanup_status: result.cleanup_status,
        native_status: result.native_status, platform_code: result.error.platform_code, native_cleanup_code: result.error.cleanup_platform_code };
    if out.native_status == 0 && result.polling.native_status != 0 {
        out.native_status = result.polling.native_status; out.platform_code = result.polling.error.platform_code;
    }
    if out.native_status == 0 {
        out.native_status = result.file.native.native_status; out.platform_code = result.file.native.error.platform_code;
        out.native_cleanup_code = result.file.native.error.cleanup_platform_code;
    }
    if result.file.recovery.status != 0 || result.file.recovery.effect != gs_recovery::UNCHANGED {
        out.effect = result.file.recovery.effect;
        if out.native_status == 0 { out.native_status = result.file.recovery.native_status; out.platform_code = result.file.recovery.error.platform_code; }
    }
    if out.cleanup_status == 0 { out.cleanup_status = result.file.cleanup_status; }
    out.secondary_native_status = result.cleanup_file.native.native_status;
    out.secondary_platform_code = result.cleanup_file.native.error.platform_code;
    return out;
}
fn remember_connection(h: gs_runtime::Handle, info: gs_error::Info) -> i32 {
    if h.object_id == 0 { return 0; }
    return gs_runtime::remember(gs_engine_runtime::runtime,h,gs_runtime::CONNECTION,info);
}
export fn goose_sql_open_memory(config: const OpenConfig&, runtime: u64&, object: u64&, out: gs_error::Info&) -> i32 {
    let result = gs_engine_connection::open_memory(options(config));
    runtime = result.handle.runtime_id; object = result.handle.object_id; out = connection_info(result,gs_error::OPEN);
    let stored = remember_connection(result.handle,out); return if result.status != 0 { result.status } else { stored };
}
export fn goose_sql_open_at(directory: const u8[:], name: const u8[:], config: const OpenConfig&, runtime: u64&, object: u64&, out: gs_error::Info&) -> i32 {
    let result = gs_engine_connection::open_at(directory,name,options(config));
    runtime = result.handle.runtime_id; object = result.handle.object_id; out = connection_info(result,gs_error::OPEN);
    let stored = remember_connection(result.handle,out); return if result.status != 0 { result.status } else { stored };
}
export fn goose_sql_close(runtime: u64&, object: u64&, out: gs_error::Info&) -> i32 {
    var h = handle(runtime,object); let result = gs_engine_connection::close(h);
    runtime = h.runtime_id; object = h.object_id; out = connection_info(result,gs_error::CLOSE);
    let stored = remember_connection(h,out); return if result.status != 0 { result.status } else { stored };
}
export fn goose_sql_bind(runtime: u64, object: u64, parameter: u32, descriptor: gs_value::Type,
    is_null: u32, integer: i64, real: f64, payload: const u8[:]) -> i32 {
    if is_null > 1 { return gs_memory::MISUSE; }
    return gs_engine_statement::bind(handle(runtime,object),parameter as i64,
        gs_value::Value { descriptor: descriptor, is_null: is_null != 0, integer: integer, real: real, bytes: payload });
}
export fn goose_sql_reset(runtime: u64, object: u64) -> i32 { return gs_engine_statement::reset(handle(runtime,object)); }
export fn goose_sql_clear_bindings(runtime: u64, object: u64) -> i32 { return gs_engine_statement::clear_bindings(handle(runtime,object)); }
export fn goose_sql_finalize(runtime: u64&, object: u64&) -> i32 {
    var h = handle(runtime,object); let result = gs_engine_statement::finalize(h);
    runtime = h.runtime_id; object = h.object_id; return result.status;
}
export fn goose_sql_column(runtime: u64, object: u64, index: u32, out: gs_ffi::Value&) -> i32 {
    let result = gs_engine_statement::column(handle(runtime,object),index as i64);
    if result.status == 0 { out = gs_ffi::scalar(result.value); } return result.status;
}
export fn goose_sql_parameter_count(runtime: u64, object: u64, out: u64&) -> i32 {
    let result = gs_engine_statement::parameter_count(handle(runtime,object));
    if result.status == 0 { out = result.count; } return result.status;
}
export fn goose_sql_column_count(runtime: u64, object: u64, out: u64&) -> i32 {
    let result = gs_engine_statement::column_count(handle(runtime,object));
    if result.status == 0 { out = result.count; } return result.status;
}
export fn goose_sql_affected_rows(runtime: u64, object: u64, out: u64&) -> i32 {
    let result = gs_engine_statement::affected_rows(handle(runtime,object));
    if result.status == 0 { out = result.count; } return result.status;
}
export fn goose_sql_parameter_type(runtime: u64, object: u64, index: u32, out: gs_value::Type&) -> i32 {
    let result = gs_engine_statement::parameter(handle(runtime,object),index as i64);
    if result.status == 0 { out = result.descriptor; } return result.status;
}
export fn goose_sql_column_type(runtime: u64, object: u64, index: u32, out: gs_value::Type&) -> i32 {
    let result = gs_engine_statement::column_metadata(handle(runtime,object),index as i64);
    if result.status == 0 { out = result.descriptor; } return result.status;
}
export fn goose_sql_parameter_name(runtime: u64, object: u64, index: u32, output: u8[:], required: u64&) -> i32 {
    let result = gs_engine_statement::parameter(handle(runtime,object),index as i64);
    if result.status != 0 { return result.status; }
    let copied = gs_error::copy(result.name,output); required = copied.bytes as u64; return copied.status;
}
export fn goose_sql_column_name(runtime: u64, object: u64, index: u32, output: u8[:], required: u64&) -> i32 {
    let result = gs_engine_statement::column_metadata(handle(runtime,object),index as i64);
    if result.status != 0 { return result.status; }
    let copied = gs_error::copy(result.name,output); required = copied.bytes as u64; return copied.status;
}
export fn goose_sql_cancel_create(out: u64&) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    let result = gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,out);
    return gs_host::status_of(result,0);
}
fn token_busy(token: u64, inactive: bool) -> bool {
    for i in gs_engine_runtime::statements.slots.len {
        if !gs_engine_runtime::statements.slots[i].active { continue; }
        let s .= gs_engine_runtime::statements.contexts[i];
        if s.operation.cancel_token == token && (inactive || s.state == gs_statement_pool::ROW ||
            s.read_counted || s.write_pending || s.returning_active || s.cursor.pool != 0 || s.spill.pool != 0) { return true; }
    }
    if inactive {
        for i in gs_engine_runtime::connections.slots.len {
            if gs_engine_runtime::connections.slots[i].active &&
               gs_engine_runtime::connections.contexts[i].statement_options.operation.cancel_token == token { return true; }
        }
    }
    for record in gs_c_administration_state::directory.records {
        if record.active && record.polling.token == token { return true; }
    }
    return false;
}
export fn goose_sql_cancel_reset(token: u64, generation: u64&) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    if token == 0 { return gs_memory::MISUSE; }
    if token_busy(token,false) { return gs_memory::BUSY; }
    var error = gs_native::Error {};
    return gs_host::sql_native(gs_native::cancel_reset(token,generation,error));
}
export fn goose_sql_cancel_destroy(token: u64&) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    if token == 0 { return gs_memory::MISUSE; }
    if token_busy(token,true) { return gs_memory::BUSY; }
    let result = gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token);
    return gs_host::status_of(result,0);
}
export fn goose_sql_register(runtime: u64, object: u64, name: const u8[:], definition: const gs_host_native::Definition&,
    provider: u32, out_runtime: u64&, out_object: u64&) -> i32 {
    let result = if provider == 0 { gs_engine_c_host::register_scalar(handle(runtime,object),name,definition) }
        else { gs_engine_c_host::register_table_function(handle(runtime,object),name,definition) };
    out_runtime = result.handle.runtime_id; out_object = result.handle.object_id; return result.status;
}
export fn goose_sql_unregister(runtime: u64&, object: u64&, provider: u32) -> i32 {
    var h = handle(runtime,object);
    let result = if provider == 0 { gs_engine_c_host::unregister_scalar(h) } else { gs_engine_c_host::unregister_table_function(h) };
    runtime = h.runtime_id; object = h.object_id; return result.status;
}
export fn goose_sql_get_limits(runtime: u64, object: u64, out: gs_memory::Limits&) -> i32 {
    let i = gs_engine_connection::context_index(handle(runtime,object)); if i < 0 { return gs_memory::MISUSE; }
    let owner = gs_engine_connection::pool_handle(i).owner;
    out = gs_engine_runtime::broker.accounts[owner.index].limits; return 0;
}
export fn goose_sql_set_limits(runtime: u64, object: u64, limits: gs_memory::Limits) -> i32 {
    let i = gs_engine_connection::context_index(handle(runtime,object)); if i < 0 { return gs_memory::MISUSE; }
    return gs_memory::set_limits(gs_engine_runtime::broker,gs_engine_connection::pool_handle(i).owner,limits);
}
export fn goose_sql_memory_stats(runtime: u64, object: u64, live: u64[:], retained: u64[:],
    pending: u64[:], grants: u64[:], runtime_retained: u64&, runtime_peak: u64&, runtime_limit: u64&) -> i32 {
    if live.len != 6 || retained.len != 6 || pending.len != 6 || grants.len != 6 { return gs_memory::MISUSE; }
    let i = gs_engine_connection::context_index(handle(runtime,object)); if i < 0 { return gs_memory::MISUSE; }
    let owner = gs_engine_connection::pool_handle(i).owner;
    let a .= gs_engine_runtime::broker.accounts[owner.index];
    for category in gs_memory::CATEGORY_COUNT {
        live[category] = a.counters[category].live;
        retained[category] = a.counters[category].retained;
        pending[category] = a.counters[category].pending;
        grants[category] = a.counters[category].grants;
    }
    runtime_retained = gs_engine_runtime::broker.retained;
    runtime_peak = gs_engine_runtime::broker.peak;
    runtime_limit = gs_engine_runtime::broker.runtime_limit; return 0;
}
export fn goose_sql_transaction_state(runtime: u64, object: u64, out: u32&) -> i32 {
    let i = gs_engine_connection::context_index(handle(runtime,object)); if i < 0 { return gs_memory::MISUSE; }
    let c .= gs_engine_runtime::connections.contexts[i];
    if !gs_pager::valid(gs_engine_runtime::pager,c.database) { out = 3; return 0; }
    if c.retiring || gs_engine_runtime::pager.databases[c.database].retired { out = 4; return 0; }
    if c.transaction.pool == 0 { out = 0; return 0; }
    let ti = gs_transaction_pool::index(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction);
    if ti < 0 { return gs_memory::MISUSE; }
    let state .= gs_engine_runtime::transactions.slots[ti].state;
    out = if state.retired { 4 } else if state.committing { 2 } else if state.visibility_pending { 3 }
        else if state.rollback_only { 5 } else if state.active { 1 } else { 0 };
    return 0;
}
fn administration_options(runtime: u64, object: u64, config: const OpenConfig&, integrity: u32,
    pages: u64, sort_bytes: i64, bitmap_bytes: i64, byte_limit: u64) -> gs_c_administration_state::Options {
    let ci = gs_engine_connection::context_index(handle(runtime,object));
    let parent = if ci >= 0 { gs_engine_runtime::connections.contexts[ci].statement_options.execution.temp_parent } else { 0 as u64 };
    return gs_c_administration_state::Options { operation: operation(config), integrity: integrity as u8,
        pages_per_step: pages, temp_parent: parent, sort_bytes: sort_bytes, bitmap_bytes: bitmap_bytes, byte_limit: byte_limit };
}
fn retain_administration(connection: gs_runtime::Handle, result: gs_c_administration_state::Result) -> gs_c_administration_state::Result {
    let backup = result.backup;
    var info = gs_error::Info { status: result.status, subcode: backup.subcode as u32,
        phase: gs_error::COPY, effect: backup.effect, cleanup_status: result.cleanup_status,
        native_status: backup.native_status, platform_code: backup.error.platform_code,
        native_cleanup_code: backup.cleanup_error.platform_code };
    if result.status == gs_memory::BUSY {
        if backup.subcode == gs_backup::BUSY_BACKUP_ACTIVE { info.subcode = gs_error::BACKUP; }
        else if backup.subcode == gs_backup::ALIAS { info.subcode = gs_error::LOCK; }
    }
    if result.recovery.status != 0 || result.recovery.effect != gs_recovery::UNCHANGED {
        info.effect = result.recovery.effect; info.phase = gs_error::CLEANUP;
        info.secondary_platform_code = result.recovery.secondary_error.platform_code;
        if info.cleanup_status == 0 { info.cleanup_status = result.recovery.secondary_status; }
        if info.native_status == 0 {
            info.native_status = result.recovery.native_status; info.platform_code = result.recovery.error.platform_code;
            info.native_cleanup_code = result.recovery.error.cleanup_platform_code;
        }
    }
    if info.native_status == 0 && result.integrity.native_status != 0 {
        info.native_status = result.integrity.native_status; info.platform_code = result.integrity.native_error.platform_code;
    }
    if info.native_status == 0 && result.accounting.native_status != 0 {
        info.native_status = result.accounting.native_status; info.platform_code = result.accounting.error.platform_code;
    }
    if info.native_status == 0 && result.polling.native_status != 0 {
        info.native_status = result.polling.native_status; info.platform_code = result.polling.error.platform_code;
    }
    var retained = result;
    if gs_runtime::connection_index(gs_engine_runtime::runtime,connection) >= 0 {
        let status = gs_runtime::remember(gs_engine_runtime::runtime,connection,gs_runtime::CONNECTION,info);
        if status != 0 { if retained.status == 0 { retained.status = status; } else if retained.cleanup_status == 0 { retained.cleanup_status = status; } }
    }
    if result.job.object_id != 0 && gs_runtime::child_index(gs_engine_runtime::runtime,result.job,gs_runtime::BACKUP) >= 0 {
        let status = gs_runtime::remember(gs_engine_runtime::runtime,result.job,gs_runtime::BACKUP,info);
        if status != 0 { if retained.status == 0 { retained.status = status; } else if retained.cleanup_status == 0 { retained.cleanup_status = status; } }
    }
    return retained;
}
export fn goose_sql_administration(action: u32, runtime: u64, object: u64, directory: const u8[:], name: const u8[:],
    config: const OpenConfig&, integrity: u32, pages: u64, sort_bytes: i64, bitmap_bytes: i64, byte_limit: u64,
    manifest_address: u64, progress_address: u64, integrity_address: u64, out_runtime: u64&, out_object: u64&) -> i32 {
    if integrity != 1 && integrity != 2 { return gs_memory::MISUSE; }
    let connection = handle(runtime,object);
    let opts = administration_options(runtime,object,config,integrity,pages,sort_bytes,bitmap_bytes,byte_limit);
    var manifest = gs_backup::Manifest {}; var out = gs_c_administration_state::Result {};
    if manifest_address != 0 { out.status = gs_c_api_native::read_manifest(manifest_address,manifest); }
    if out.status == 0 {
        if action == 1 { out = gs_engine_c_administration::backup_begin(connection,directory,name,opts); }
        else if action == 2 { out = gs_engine_c_administration::restore_begin(connection,directory,name,manifest_address != 0,manifest,opts); }
        else if action == 3 { out = gs_engine_c_administration::backup(connection,directory,name,opts); }
        else if action == 4 { out = gs_engine_c_administration::restore(connection,directory,name,manifest_address != 0,manifest,opts); }
        else if action == 5 { out = gs_engine_c_administration::compact_to(connection,directory,name,opts); }
        else if action == 6 { out = gs_engine_c_administration::integrity_check(connection,opts); }
        else { return gs_memory::MISUSE; }
    }
    out_runtime = out.job.runtime_id; out_object = out.job.object_id;
    var copied: i32 = 0;
    if progress_address != 0 { copied = gs_c_api_native::write_progress(out,progress_address); }
    if integrity_address != 0 {
        let checked = gs_c_api_native::write_integrity(out,integrity_address);
        if copied == 0 { copied = checked; }
    }
    if copied != 0 { if out.status == 0 { out.status = copied; } else if out.cleanup_status == 0 { out.cleanup_status = copied; } }
    out = retain_administration(connection,out); return out.status;
}
export fn goose_sql_backup_operation(action: u32, runtime: u64&, object: u64&, pages: u64) -> i32 {
    var out = gs_c_administration_state::Result {};
    var job = handle(runtime,object); let ti = gs_runtime::child_index(gs_engine_runtime::runtime,job,gs_runtime::BACKUP);
    if ti < 0 { return gs_memory::MISUSE; }
    let connection = handle(runtime,gs_engine_runtime::runtime.slots[ti].connection_token);
    if action == 1 { out = gs_engine_c_administration::backup_step(job,pages); }
    else if action == 3 { out = gs_engine_c_administration::backup_finish(job); }
    else if action == 4 { out = gs_engine_c_administration::backup_cancel(job); }
    else if action == 5 { out = gs_engine_c_administration::retry_job(job); }
    else { return gs_memory::MISUSE; }
    runtime = job.runtime_id; object = job.object_id; out = retain_administration(connection,out); return out.status;
}
export fn goose_sql_backup_progress(runtime: u64, object: u64, address: u64) -> i32 {
    let out = gs_engine_c_administration::backup_progress(handle(runtime,object));
    let copied = gs_c_api_native::write_progress(out,address);
    return if out.status != 0 { out.status } else { copied };
}
export fn goose_sql_retry_cleanup(runtime: u64, object: u64, config: const OpenConfig&) -> i32 {
    let connection = handle(runtime,object);
    let result = gs_engine_c_administration::retry_cleanup(connection,operation(config));
    return retain_administration(connection,result).status;
}
export fn goose_sql_open_create(directory: const u8[:], name: const u8[:], config: const OpenConfig&,
    runtime: u64&, object: u64&, out: gs_error::Info&) -> i32 {
    let opts = options(config); let allocated = gs_engine_connection::allocate(opts);
    runtime = allocated.handle.runtime_id; object = allocated.handle.object_id;
    out = connection_info(allocated,gs_error::OPEN);
    if allocated.status != 0 { return allocated.status; }
    var created = gs_engine_c_administration::create_at(allocated.handle,directory,name,
        gs_c_administration_state::Options { operation: operation(config) });
    created = retain_administration(allocated.handle,created);
    out = gs_runtime::diagnostic(gs_engine_runtime::runtime,allocated.handle,gs_runtime::CONNECTION); out.phase = gs_error::OPEN;
    if created.status != 0 || created.job.object_id != 0 {
        if created.job.object_id == 0 {
            let failed = gs_engine_connection::failed(allocated.handle,gs_engine_connection::Result {
                status: created.status, cleanup_status: created.cleanup_status, native_status: out.native_status,
                error: gs_native::Error { code: out.native_status, platform_code: out.platform_code } });
            runtime = failed.handle.runtime_id; object = failed.handle.object_id;
            if out.cleanup_status == 0 { out.cleanup_status = failed.cleanup_status; }
        } else if out.status == 0 { out.status = gs_memory::BUSY; }
        return out.status;
    }
    let ci = gs_engine_connection::context_index(allocated.handle);
    let opened = gs_engine_connection::native_open(ci,directory,name,opts);
    if opened.status != 0 {
        let failed = gs_engine_connection::failed(allocated.handle,opened);
        runtime = failed.handle.runtime_id; object = failed.handle.object_id; out = connection_info(failed,gs_error::OPEN); return failed.status;
    }
    let c .= gs_engine_runtime::connections.contexts[ci]; gs_engine_connection::copy_operation(c);
    let status = gs_engine_connection::open_catalog(ci,opts.catalog_bytes);
    if status != 0 {
        let failed = gs_engine_connection::failed(allocated.handle,gs_engine_connection::diagnostics(c,status));
        runtime = failed.handle.runtime_id; object = failed.handle.object_id; out = connection_info(failed,gs_error::OPEN); return failed.status;
    }
    return 0;
}
export fn goose_sql_set_trace(callback: u64, context: u64) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    return gs_c_trace::configure(callback,context);
}
export fn goose_sql_prepare(runtime: u64, object: u64, sql: const u8[:], out_runtime: u64&, out_object: u64&) -> i32 {
    let result = gs_engine_statement::prepare(handle(runtime,object),sql);
    out_runtime = result.handle.runtime_id; out_object = result.handle.object_id; return result.status;
}
export fn goose_sql_prepare_with_options(runtime: u64, object: u64, sql: const u8[:], config: const OpenConfig&,
    out_runtime: u64&, out_object: u64&) -> i32 {
    let ci = gs_engine_connection::context_index(handle(runtime,object)); if ci < 0 { return gs_memory::MISUSE; }
    var opts = gs_engine_runtime::connections.contexts[ci].statement_options;
    configure_statement(config,opts);
    let result = gs_engine_statement::prepare_with_options(handle(runtime,object),sql,opts);
    out_runtime = result.handle.runtime_id; out_object = result.handle.object_id; return result.status;
}
export fn goose_sql_step(runtime: u64, object: u64) -> i32 { return gs_engine_statement::step(handle(runtime,object)); }
export fn goose_sql_bind_name(runtime: u64, object: u64, name: const u8[:], descriptor: gs_value::Type,
    is_null: u32, integer: i64, real: f64, payload: const u8[:]) -> i32 {
    if is_null > 1 { return gs_memory::MISUSE; }
    return gs_engine_c_convenience::bind_name(handle(runtime,object),name,
        gs_value::Value { descriptor: descriptor, is_null: is_null != 0, integer: integer, real: real, bytes: payload });
}
export fn goose_sql_error_info(runtime: u64, object: u64, kind: i32, out: gs_error::Info&) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    let h = handle(runtime,object); if gs_runtime::typed_index(gs_engine_runtime::runtime,h,kind) < 0 { return gs_memory::MISUSE; }
    out = gs_runtime::diagnostic(gs_engine_runtime::runtime,h,kind); return 0;
}
export fn goose_sql_error_message_copy(runtime: u64, object: u64, kind: i32, output: u8[:], required: u64&) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    let h = handle(runtime,object); if gs_runtime::typed_index(gs_engine_runtime::runtime,h,kind) < 0 { return gs_memory::MISUSE; }
    let result = if kind == gs_runtime::STATEMENT { gs_engine_statement::error_message_copy(h,output) }
        else { gs_error::copy(gs_error::message(gs_runtime::diagnostic(gs_engine_runtime::runtime,h,kind).status),output) };
    required = result.bytes as u64; return result.status;
}
export fn goose_sql_step_batch(runtime: u64, object: u64, max_rows: u64, byte_budget: u64,
    schema: gs_arrow_native::Schema&, array: gs_arrow_native::Array&) -> i32 {
    return gs_engine_c_batch::step_batch(handle(runtime,object),max_rows,byte_budget,schema,array,gs_engine_statement::step_for_batch).status;
}
export fn goose_sql_export_stats(out: gs_arrow_native::Stats&) -> i32 { return gs_engine_c_batch::export_memory_stats(out).status; }
export fn goose_sql_set_export_limit(bytes: u64) -> i32 { return gs_engine_c_batch::set_export_limit(bytes).status; }
export fn goose_sql_execute(runtime: u64, object: u64, affected: u64&) -> i32 {
    let result = gs_engine_c_convenience::execute(handle(runtime,object),gs_engine_statement::step);
    affected = result.affected_rows; return result.status;
}
export fn goose_sql_execute_many(runtime: u64, object: u64, pointer: u64, count: u64, mode: u32,
    failed: u64&, completed: u64&, affected: u64&, cleanup: i32&) -> i32 {
    let h = handle(runtime,object); let si = gs_engine_statement::context_index(h); if si < 0 { return gs_memory::MISUSE; }
    var context = gs_engine_execution::context(gs_engine_runtime::statements.contexts[si].connection);
    let result = gs_engine_c_convenience::execute_many(h,pointer,count,if mode == 0 { gs_engine_c_convenience::ATOMIC } else { mode },context,gs_engine_statement::step,
        gs_engine_execution::deferred,gs_engine_execution::verify);
    var info = gs_runtime::diagnostic(gs_engine_runtime::runtime,h,gs_runtime::STATEMENT);
    if mode != gs_engine_c_convenience::EACH_AUTOCOMMIT &&
       (result.transaction.status != 0 || result.transaction.effect != gs_recovery::UNCHANGED || result.transaction.cleanup_status != 0) {
        let projected = gs_engine_execution::transaction(result.transaction,context,gs_error::EXECUTE);
        info.effect = projected.effect;
        if info.subcode == 0 { info.subcode = projected.subcode; }
        if info.object == 0 { info.object = projected.object; }
        if info.constraint == 0 { info.constraint = projected.constraint; info.row = projected.row; }
        if info.native_status == 0 { info.native_status = projected.native_status; info.platform_code = projected.platform_code; }
        if info.native_cleanup_code == 0 { info.native_cleanup_code = projected.native_cleanup_code; }
        if info.cleanup_status == 0 { info.cleanup_status = projected.cleanup_status; }
        if info.rollback_status == 0 { info.rollback_status = projected.rollback_status; }
        if info.restore_status == 0 { info.restore_status = projected.restore_status; }
        if info.thaw_status == 0 { info.thaw_status = projected.thaw_status; }
        if info.secondary_native_status == 0 {
            info.secondary_native_status = projected.secondary_native_status;
            info.secondary_platform_code = projected.secondary_platform_code;
        }
    }
    info.status = result.status; info.phase = gs_error::EXECUTE;
    if info.cleanup_status == 0 { info.cleanup_status = result.cleanup_status; }
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,h,gs_runtime::STATEMENT,info);
    failed = result.failed_index; completed = result.completed; affected = result.affected_rows;
    cleanup = if result.cleanup_status != 0 { result.cleanup_status } else { remembered };
    return if result.status != 0 { result.status } else { remembered };
}
export fn goose_sql_query(runtime: u64, object: u64, sql: const u8[:], pointer: u64, out_runtime: u64&, out_object: u64&) -> i32 {
    let prepared = gs_engine_statement::prepare(handle(runtime,object),sql);
    out_runtime = prepared.handle.runtime_id; out_object = prepared.handle.object_id;
    if prepared.status != 0 { return prepared.status; }
    let columns = gs_engine_statement::column_count(prepared.handle);
    var status = if columns.status != 0 { columns.status } else if columns.count == 0 { gs_memory::MISUSE } else { 0 };
    if status == 0 { status = gs_engine_c_convenience::bind_input(prepared.handle,pointer,0); }
    if status == 0 { status = gs_engine_statement::step(prepared.handle); }
    if status >= 1001 {
        var info = gs_engine_statement::error_info(prepared.handle);
        if info.status != status { info = gs_error::Info { status: status, phase: gs_error::BIND }; }
        var h = prepared.handle; let ended = gs_engine_statement::finalize(h);
        if info.cleanup_status == 0 { info.cleanup_status = ended.status; }
        let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle(runtime,object),gs_runtime::CONNECTION,info);
        out_runtime = h.runtime_id; out_object = h.object_id;
        if remembered != 0 { return remembered; }
        if h.object_id != 0 {
            let stored = gs_runtime::remember(gs_engine_runtime::runtime,h,gs_runtime::STATEMENT,info);
            if stored != 0 { return stored; }
        }
    }
    return status;
}
export fn goose_sql_statement_counters(runtime: u64, object: u64, out: gs_statement_metrics::Snapshot&) -> i32 {
    let si = gs_engine_statement::context_index(handle(runtime,object)); if si < 0 { return gs_memory::MISUSE; }
    let begun = gs_engine_statement::begin_budget(si); if begun != 0 { return begun; }
    let s .= gs_engine_runtime::statements.contexts[si];
    let result = gs_statement_metrics::snapshot(s.metrics,s.work,s.polling,gs_polling::poll);
    if result.status == 0 { out = result.value; } return result.status;
}
export fn goose_sql_build_info(format: u32&, sql: u32&, catalog: u32&, key: u32&, checksum: u32&,
    schema: u32&, statistics: u32&, canonical: u64&, hash: u8[:]) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    if hash.len != 32 { return gs_memory::MISUSE; }
    format = gs_registry::FORMAT_REVISION; sql = gs_registry::SQL_REVISION;
    catalog = gs_registry::CATALOG_REVISION; key = gs_registry::KEY_REVISION;
    checksum = gs_registry::CHECKSUM_REVISION; schema = gs_registry::SCHEMA_EXPRESSION_REVISION;
    statistics = gs_registry::STATISTICS_REVISION; canonical = gs_registry::CANONICAL_LENGTH as u64;
    for i in 32 { hash[i] = gs_registry::SHA256[i]; } return 0;
}
export fn goose_sql_set_temporary_directory(runtime: u64, object: u64, path: const u8[:]) -> i32 {
    let h = handle(runtime,object); let ci = gs_engine_connection::context_index(h);
    if ci < 0 { return gs_memory::MISUSE; }
    let c .= gs_engine_runtime::connections.contexts[ci];
    let begun = gs_engine_connection::begin(c,c.statement_options.operation); if begun != 0 { return begun; }
    let result = gs_engine_connection::set_temporary_directory(h,path);
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,h,gs_runtime::CONNECTION,
        gs_error::Info { status: result.status, phase: gs_error::OPEN, cleanup_status: result.cleanup_status,
            native_status: result.native_status, platform_code: result.error.platform_code,
            native_cleanup_code: result.error.cleanup_platform_code });
    return if result.status != 0 { result.status } else { remembered };
}
export fn goose_sql_status_message(status: i32, output: u8[:], required: u64&) -> i32 {
    let result = gs_error::copy(gs_error::message(status),output); required = result.bytes as u64; return result.status;
}
