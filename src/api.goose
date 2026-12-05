import .runtime;
import .engine_convenience;
import .engine_c_administration;
import .engine_c_batch;
import .engine_c_host;
import .engine_cancel;
namespace goossql;

const OK: i32 = 0;
const ROW: i32 = 1;
const DONE: i32 = 2;
const BUSY: i32 = gs_memory::BUSY;
const UNSUPPORTED: i32 = 1002;
const MISUSE: i32 = gs_memory::MISUSE;
const BOOLEAN: u16 = gs_value::BOOLEAN;
const BIGINT: u16 = gs_value::BIGINT;
const DOUBLE: u16 = gs_value::DOUBLE;
const DECIMAL: u16 = gs_value::DECIMAL;
const TEXT: u16 = gs_value::TEXT;
const BLOB: u16 = gs_value::BLOB;
const DATE: u16 = gs_value::DATE;
const TIMESTAMP: u16 = gs_value::TIMESTAMP;

type Type = gs_value::Type;
type Value = gs_value::Value;
type Error = gs_error::Info;
type Count = gs_engine_statement::Count;
type Size = gs_value::SizeResult;
type RuntimeOptions = gs_engine_runtime::Options;
type RuntimeResult = gs_engine_runtime::Result;
type OpenOptions = gs_engine_connection::Options;
type OperationOptions = gs_operation::Options;
type PrepareOptions = gs_statement_options::Options;
type Limits = gs_memory::Limits;
type TransactionState = gs_engine_connection::TransactionState;
type StatementCounters = gs_statement_metrics::SnapshotResult;

const STATE_AUTOCOMMIT: u32 = gs_engine_connection::STATE_AUTOCOMMIT;
const STATE_TRANSACTION: u32 = gs_engine_connection::STATE_TRANSACTION;
const STATE_COMMITTING: u32 = gs_engine_connection::STATE_COMMITTING;
const STATE_CLEANUP_PENDING: u32 = gs_engine_connection::STATE_CLEANUP_PENDING;
const STATE_RETIRED: u32 = gs_engine_connection::STATE_RETIRED;
const STATE_ROLLBACK_ONLY: u32 = gs_engine_connection::STATE_ROLLBACK_ONLY;

struct Capabilities {
    status: i32 = OK, platform: u32 = 0, qualified_durable: bool = false,
    implemented_primitives: u64 = 0, qualified_primitives: u64 = 0
}

// Tokens are reserved to the implementation. The engine validates the runtime,
// object kind and slot generation even when an application copies a handle.
struct Connection { token: gs_runtime::Handle = gs_runtime::Handle {} }
struct Statement { token: gs_runtime::Handle = gs_runtime::Handle {} }
struct ConnectionResult {
    status: i32 = OK, cleanup_status: i32 = OK, connection: Connection = Connection {}, diagnostic: Error = Error {}
}
struct StatementResult { status: i32 = OK, cleanup_status: i32 = OK, statement: Statement = Statement {} }
struct Metadata { status: i32 = OK, descriptor: Type = Type {}, nullable: bool = true, name_bytes: i64 = 0 }
struct Column {
    status: i32 = OK, descriptor: Type = Type {}, is_null: bool = true,
    integer: i64 = 0, real: f64 = 0.0, bytes: i64 = 0
}

fn init(options: RuntimeOptions = RuntimeOptions {}) -> RuntimeResult { return gs_engine_runtime::initialize(options); }
fn shutdown() -> RuntimeResult { return gs_engine_runtime::shutdown(); }
fn capabilities() -> Capabilities {
    let guarded = gs_engine_connection::check_access(); if guarded != OK { return Capabilities { status: guarded }; }
    var out = gs_native::Capabilities {}; var error = gs_native::Error {};
    let status = gs_host::sql_native(gs_native::capabilities(out,error));
    if status != OK { return Capabilities { status: status }; }
    return Capabilities { platform: out.platform, qualified_durable: out.qualified_durable != 0,
        implemented_primitives: out.implemented_primitives, qualified_primitives: out.qualified_primitives };
}
fn open_result(handle: gs_runtime::Handle, info: Error) -> ConnectionResult {
    return ConnectionResult { status: info.status, cleanup_status: info.cleanup_status,
        connection: Connection { token: handle }, diagnostic: info };
}
fn create_at(directory: const u8[:], name: const u8[:], options: OpenOptions = OpenOptions {}) -> ConnectionResult {
    let opened = gs_engine_c_administration::open_created(directory,name,options);
    return open_result(opened.handle,opened.info);
}
fn open_memory(options: OpenOptions = OpenOptions {}) -> ConnectionResult {
    let opened = gs_engine_connection::open_memory(options);
    return open_result(opened.handle,gs_engine_connection::operation_info(opened,gs_error::OPEN));
}
fn open_at(directory: const u8[:], name: const u8[:], options: OpenOptions = OpenOptions {}) -> ConnectionResult {
    let opened = gs_engine_connection::open_at(directory,name,options);
    return open_result(opened.handle,gs_engine_connection::operation_info(opened,gs_error::OPEN));
}
fn close(connection: Connection&, options: OperationOptions = OperationOptions {}) -> ConnectionResult {
    let closed = gs_engine_connection::close(connection.token,options);
    return open_result(connection.token,gs_engine_connection::operation_info(closed,gs_error::CLOSE));
}
fn transaction_state(connection: Connection) -> TransactionState { return gs_engine_connection::transaction_state(connection.token); }
fn get_limits(connection: Connection, output: Limits&) -> i32 { return gs_engine_connection::get_limits(connection.token,output); }
fn set_limits(connection: Connection, limits: Limits) -> i32 { return gs_engine_connection::set_limits(connection.token,limits); }
fn prepare(connection: Connection, sql: const u8[:]) -> StatementResult {
    let prepared = gs_engine_statement::prepare(connection.token,sql);
    return StatementResult { status: prepared.status, cleanup_status: prepared.cleanup_status, statement: Statement { token: prepared.handle } };
}
fn prepare(connection: Connection, sql: const u8[:], options: PrepareOptions) -> StatementResult {
    let prepared = gs_engine_statement::prepare_with_options(connection.token,sql,options);
    return StatementResult { status: prepared.status, cleanup_status: prepared.cleanup_status, statement: Statement { token: prepared.handle } };
}
fn bind(statement: Statement, index: i64, value: Value) -> i32 { return gs_engine_statement::bind(statement.token,index,value); }
fn bind(statement: Statement, name: const u8[:], value: Value) -> i32 { return gs_engine_statement::bind_name(statement.token,name,value); }
fn step(statement: Statement) -> i32 { return gs_engine_statement::step(statement.token); }
fn reset(statement: Statement) -> i32 { return gs_engine_statement::reset(statement.token); }
fn clear_bindings(statement: Statement) -> i32 { return gs_engine_statement::clear_bindings(statement.token); }
fn finalize(statement: Statement&) -> StatementResult {
    let closed = gs_engine_statement::finalize(statement.token);
    return StatementResult { status: closed.status, cleanup_status: closed.cleanup_status, statement: statement };
}
fn parameter_count(statement: Statement) -> Count { return gs_engine_statement::parameter_count(statement.token); }
fn column_count(statement: Statement) -> Count { return gs_engine_statement::column_count(statement.token); }
fn affected_rows(statement: Statement) -> Count { return gs_engine_statement::affected_rows(statement.token); }
fn statement_counters(statement: Statement) -> StatementCounters { return gs_engine_statement::counters(statement.token); }
fn execute(statement: Statement) -> Count {
    let result = gs_engine_convenience::execute(statement.token);
    return Count { status: result.status, count: result.affected_rows };
}

// Only a size query or an exact-size copy is permitted. Return no pool
// reference: storage stays valid in the caller after reset, step or finalize.
fn copy_metadata(value: gs_engine_statement::Metadata, output: u8[:]) -> Metadata {
    if value.status != OK { return Metadata { status: value.status }; }
    let copied = gs_error::copy(value.name,output);
    return Metadata { status: copied.status, descriptor: value.descriptor, nullable: value.nullable, name_bytes: copied.bytes };
}
fn parameter(statement: Statement, index: i64, name: u8[:]) -> Metadata {
    return copy_metadata(gs_engine_statement::parameter(statement.token,index),name);
}
fn column_metadata(statement: Statement, index: i64, name: u8[:]) -> Metadata {
    return copy_metadata(gs_engine_statement::column_metadata(statement.token,index),name);
}
fn column(statement: Statement, index: i64) -> Column {
    var empty: u8[0] = [];
    return column(statement,index,empty);
}
fn column(statement: Statement, index: i64, output: u8[:]) -> Column {
    let result = gs_engine_statement::column(statement.token,index);
    if result.status != OK { return Column { status: result.status }; }
    let value = result.value; let bytes = value.bytes.len;
    if output.len != 0 {
        if output.len != bytes { return Column { status: MISUSE, bytes: bytes }; }
        output.move_from(value.bytes);
    }
    return Column { descriptor: value.descriptor, is_null: value.is_null, integer: value.integer, real: value.real, bytes: bytes };
}
fn error_info(statement: Statement) -> Error { return gs_engine_statement::error_info(statement.token); }
fn error_info(connection: Connection) -> Error {
    let guarded = gs_engine_connection::check_access();
    if guarded != OK { return Error { status: guarded }; }
    return gs_runtime::diagnostic(gs_engine_runtime::runtime,connection.token,gs_runtime::CONNECTION);
}
fn error_message_copy(statement: Statement, output: u8[:]) -> Size {
    let copied = gs_engine_statement::error_message_copy(statement.token,output);
    return Size { status: copied.status, bytes: copied.bytes };
}
fn error_message_copy(connection: Connection, output: u8[:]) -> Size {
    let guarded = gs_engine_connection::check_access(); if guarded != OK { return Size { status: guarded }; }
    if gs_runtime::typed_index(gs_engine_runtime::runtime,connection.token,gs_runtime::CONNECTION) < 0 {
        return Size { status: MISUSE };
    }
    let info = gs_runtime::diagnostic(gs_engine_runtime::runtime,connection.token,gs_runtime::CONNECTION);
    let copied = gs_error::copy(gs_error::message(info.status,info.subcode),output);
    return Size { status: copied.status, bytes: copied.bytes };
}

const CONSTRAINT: i32 = gs_catalog::CONSTRAINT;
const EFFECT_UNCHANGED: i32 = gs_recovery::UNCHANGED;
const EFFECT_STATEMENT_ROLLED_BACK: i32 = gs_recovery::STATEMENT_ROLLED_BACK;
const EFFECT_TRANSACTION_ROLLED_BACK: i32 = gs_recovery::TRANSACTION_ROLLED_BACK;
const EFFECT_TRANSACTION_OPEN: i32 = gs_recovery::TRANSACTION_OPEN;
const EFFECT_COMMITTED: i32 = gs_recovery::COMMITTED;
const EFFECT_RETIRED: i32 = gs_recovery::RETIRED;
const EFFECT_UNKNOWN: i32 = gs_recovery::UNKNOWN;
const ATOMIC: u32 = gs_engine_convenience::ATOMIC;
const EACH_AUTOCOMMIT: u32 = gs_engine_convenience::EACH_AUTOCOMMIT;
struct ParameterSet { values: const Value[:] = [] }
struct ManyResult {
    status: i32 = OK, cleanup_status: i32 = OK, failed_index: u64 = 18446744073709551615,
    completed: u64 = 0, affected_rows: u64 = 0
}
fn bind_values(statement: gs_runtime::Handle, values: const Value[:]) -> i32 {
    let expected = gs_engine_statement::parameter_count(statement); if expected.status != OK { return expected.status; }
    if values.len as u64 != expected.count { return MISUSE; }
    let i = gs_engine_statement::context_index(statement); if i < 0 { return MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[i];
    for k in values.len {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
        let status = gs_engine_statement::bind(statement,k + 1,values[k]);
        if status != OK { return status; }
    }
    return OK;
}
fn bind_row(statement: gs_runtime::Handle, sets: const ParameterSet[:], row: u64) -> i32 {
    return bind_values(statement,sets[row as i64].values);
}
fn bind_query_input(statement: gs_runtime::Handle, values: const Value[:], row: u64) -> i32 {
    assert(row == 0);
    return bind_values(statement,values);
}
fn query(connection: Connection, sql: const u8[:], values: const Value[:] = []) -> StatementResult {
    let result = gs_engine_convenience::query(connection.token,sql,values,bind_query_input);
    return StatementResult { status: result.status, cleanup_status: result.cleanup_status, statement: Statement { token: result.handle } };
}
fn execute_many(statement: Statement, sets: const ParameterSet[:], mode: u32 = ATOMIC) -> ManyResult {
    let result = gs_engine_convenience::execute_many(statement.token,sets,sets.len as u64,mode,bind_row);
    return ManyResult { status: result.status, cleanup_status: result.cleanup_status, failed_index: result.failed_index,
        completed: result.completed, affected_rows: result.affected_rows };
}

type AdministrationOptions = gs_c_administration_state::Options;
type IntegrityReport = gs_integrity::Result;
const INTEGRITY_QUICK: u8 = gs_integrity::QUICK;
const INTEGRITY_FULL: u8 = gs_integrity::FULL;
struct BackupJob { token: gs_runtime::Handle = gs_runtime::Handle {} }
struct IntegrityResult {
    status: i32 = OK, cleanup_status: i32 = OK, cleanup: BackupJob = BackupJob {}, report: IntegrityReport = IntegrityReport {}
}
fn integrity_check(connection: Connection, options: AdministrationOptions = AdministrationOptions {}) -> IntegrityResult {
    let r = gs_engine_c_administration::remember(connection.token,gs_engine_c_administration::integrity_check(connection.token,options));
    return IntegrityResult { status: r.status, cleanup_status: r.cleanup_status,
        cleanup: BackupJob { token: r.job }, report: r.integrity };
}
fn retry_job_cleanup(job: BackupJob&) -> i32 {
    let index = gs_engine_c_administration::job_index(job.token);
    if index < 0 { return MISUSE; }
    let connection = gs_c_administration_state::directory.records[index].connection;
    return gs_engine_c_administration::remember(connection,gs_engine_c_administration::retry_job(job.token)).status;
}
fn retry_cleanup(connection: Connection, operation: OperationOptions = OperationOptions {}) -> i32 {
    return gs_engine_c_administration::remember(connection.token,gs_engine_c_administration::retry_cleanup(connection.token,operation)).status;
}

type BackupManifest = gs_backup::Manifest;
const BACKUP_COPYING: i32 = gs_backup::COPYING;
const BACKUP_READY_TO_PUBLISH: i32 = gs_backup::READY_TO_PUBLISH;
struct BackupResult {
    status: i32 = OK, cleanup_status: i32 = OK, job: BackupJob = BackupJob {},
    state: i32 = 0, effect: i32 = 0, copied_pages: u64 = 0, total_pages: u64 = 0,
    manifest: BackupManifest = BackupManifest {}, has_manifest: bool = false, cleanup_pending: bool = false
}
fn backup_result(r: const gs_c_administration_state::Result&) -> BackupResult {
    let b .= r.backup;
    let recovery = r.recovery.status != 0 || r.recovery.effect != gs_recovery::UNCHANGED;
    return BackupResult { status: r.status, cleanup_status: r.cleanup_status, job: BackupJob { token: r.job },
        state: b.state, effect: if recovery { r.recovery.effect } else { b.effect }, copied_pages: b.copied, total_pages: b.total,
        manifest: b.manifest, has_manifest: b.has_manifest, cleanup_pending: b.cleanup_pending || (recovery && r.recovery.cleanup_pending) };
}
fn backup_begin(connection: Connection, directory: const u8[:], name: const u8[:],
    options: AdministrationOptions = AdministrationOptions {}) -> BackupResult {
    let result = gs_engine_c_administration::remember(connection.token,
        gs_engine_c_administration::backup_begin(connection.token,directory,name,options));
    return backup_result(result);
}
fn backup(connection: Connection, directory: const u8[:], name: const u8[:],
    options: AdministrationOptions = AdministrationOptions {}) -> BackupResult {
    let result = gs_engine_c_administration::remember(connection.token,
        gs_engine_c_administration::backup(connection.token,directory,name,options));
    return backup_result(result);
}
fn restore_begin(connection: Connection, directory: const u8[:], name: const u8[:], manifest: BackupManifest? = null,
    options: AdministrationOptions = AdministrationOptions {}) -> BackupResult {
    guard manifest else {
        let empty = BackupManifest {};
        let result = gs_engine_c_administration::remember(connection.token,
        gs_engine_c_administration::restore_begin(connection.token,directory,name,false,empty,options));
        return backup_result(result);
    }
    let result = gs_engine_c_administration::remember(connection.token,
        gs_engine_c_administration::restore_begin(connection.token,directory,name,true,manifest,options));
    return backup_result(result);
}
fn restore(connection: Connection, directory: const u8[:], name: const u8[:], manifest: BackupManifest? = null,
    options: AdministrationOptions = AdministrationOptions {}) -> BackupResult {
    guard manifest else {
        let empty = BackupManifest {};
        let result = gs_engine_c_administration::remember(connection.token,
        gs_engine_c_administration::restore(connection.token,directory,name,false,empty,options));
        return backup_result(result);
    }
    let result = gs_engine_c_administration::remember(connection.token,
        gs_engine_c_administration::restore(connection.token,directory,name,true,manifest,options));
    return backup_result(result);
}
fn compact_to(connection: Connection, directory: const u8[:], name: const u8[:],
    options: AdministrationOptions = AdministrationOptions {}) -> BackupResult {
    let result = gs_engine_c_administration::remember(connection.token,
        gs_engine_c_administration::compact_to(connection.token,directory,name,options));
    return backup_result(result);
}
fn backup_progress(job: BackupJob) -> BackupResult {
    let result = gs_engine_c_administration::backup_progress(job.token);
    return backup_result(result);
}
fn backup_step(job: BackupJob, pages: u64) -> BackupResult {
    let index = gs_engine_c_administration::job_index(job.token);
    if index < 0 { return BackupResult { status: MISUSE }; }
    let connection = gs_c_administration_state::directory.records[index].connection;
    let result = gs_engine_c_administration::remember(connection,gs_engine_c_administration::backup_step(job.token,pages));
    return backup_result(result);
}
fn backup_finish(job: BackupJob&) -> BackupResult {
    let index = gs_engine_c_administration::job_index(job.token);
    if index < 0 { return BackupResult { status: MISUSE }; }
    let connection = gs_c_administration_state::directory.records[index].connection;
    let result = gs_engine_c_administration::remember(connection,gs_engine_c_administration::backup_finish(job.token));
    return backup_result(result);
}
fn backup_cancel(job: BackupJob&) -> BackupResult {
    let index = gs_engine_c_administration::job_index(job.token);
    if index < 0 { return BackupResult { status: MISUSE }; }
    let connection = gs_c_administration_state::directory.records[index].connection;
    let result = gs_engine_c_administration::remember(connection,gs_engine_c_administration::backup_cancel(job.token));
    return backup_result(result);
}

// These are standard Arrow C Data Interface carriers, not Goossql-owned
// statement buffers. The releaser never touches the Goose runtime.
type ArrowSchema = gs_arrow_native::Schema;
type ArrowArray = gs_arrow_native::Array;
struct ArrowBatch { schema: ArrowSchema = ArrowSchema {}, array: ArrowArray = ArrowArray {} }
struct ArrowResult {
    status: i32 = OK, cleanup_status: i32 = OK, rows: u64 = 0, required: u64 = 0, available: u64 = 0
}
type ArrowMemoryStats = gs_arrow_native::Stats;
fn step_batch(statement: Statement, max_rows: u64, byte_budget: u64, output: ArrowBatch&) -> ArrowResult {
    let result = gs_engine_c_batch::step_batch(statement.token,max_rows,byte_budget,output.schema,output.array,
        gs_engine_statement::step_for_batch);
    return ArrowResult { status: result.status, cleanup_status: result.cleanup_status, rows: result.rows,
        required: result.required, available: result.available };
}
fn release_arrow(batch: ArrowBatch&) -> i32 { return gs_arrow_native::release_export(batch.schema,batch.array); }
fn arrow_export_stats(out: ArrowMemoryStats&) -> i32 { return gs_engine_c_batch::export_memory_stats(out).status; }
fn set_arrow_export_limit(bytes: u64) -> i32 { return gs_engine_c_batch::set_export_limit(bytes).status; }

// Native callback records use goossql_host.h. The engine copies the
// validated metadata; callback code and context remain host-owned.
type NativeHostDefinition = gs_host_native::Definition;
struct ScalarFunction { token: gs_runtime::Handle = gs_runtime::Handle {} }
struct TableFunction { token: gs_runtime::Handle = gs_runtime::Handle {} }
struct HostRegistration<T> { status: i32 = OK, cleanup_status: i32 = OK, handle: T }
fn register_scalar(connection: Connection, name: const u8[:],
    definition: const NativeHostDefinition&) -> HostRegistration<ScalarFunction> {
    let result = gs_engine_c_host::register_scalar(connection.token,name,definition);
    return HostRegistration<ScalarFunction> { status: result.status, cleanup_status: result.cleanup_status,
        handle: ScalarFunction { token: result.handle } };
}
fn register_table_function(connection: Connection, name: const u8[:],
    definition: const NativeHostDefinition&) -> HostRegistration<TableFunction> {
    let result = gs_engine_c_host::register_table_function(connection.token,name,definition);
    return HostRegistration<TableFunction> { status: result.status, cleanup_status: result.cleanup_status,
        handle: TableFunction { token: result.handle } };
}
fn unregister(function: ScalarFunction&) -> HostRegistration<ScalarFunction> {
    let result = gs_engine_c_host::unregister_scalar(function.token);
    return HostRegistration<ScalarFunction> { status: result.status, cleanup_status: result.cleanup_status, handle: function };
}
fn unregister(function: TableFunction&) -> HostRegistration<TableFunction> {
    let result = gs_engine_c_host::unregister_table_function(function.token);
    return HostRegistration<TableFunction> { status: result.status, cleanup_status: result.cleanup_status, handle: function };
}

const CANCELLED: i32 = gs_work::CANCELLED;
struct CancelToken { token: u64 = 0 }
fn cancel_token_create(output: CancelToken&) -> i32 { return gs_engine_cancel::create(output.token); }
fn cancel_token_destroy(token: CancelToken&) -> i32 { return gs_engine_cancel::destroy(token.token); }
fn cancel_generation(token: CancelToken) -> Count {
    var generation: u64 = 0;
    let status = gs_engine_cancel::generation(token.token,generation);
    return Count { status: status, count: generation };
}
fn cancel_reset(token: CancelToken) -> Count {
    var generation: u64 = 0;
    let status = gs_engine_cancel::reset(token.token,generation);
    return Count { status: status, count: generation };
}
fn cancel_request(token: CancelToken, expected_generation: u64) { gs_native::cancel_request(token.token,expected_generation); }
fn use_cancel_token(options: OperationOptions&, token: CancelToken) { options.cancel_token = token.token; }
fn set_temporary_directory(connection: Connection, path: const u8[:]) -> i32 {
    return gs_engine_connection::authorize_temporary_directory(connection.token,path);
}

const MEMORY_CLEAN: i32 = gs_memory::CLEAN;
const MEMORY_DIRTY: i32 = gs_memory::DIRTY;
const MEMORY_QUERY: i32 = gs_memory::QUERY;
const MEMORY_METADATA: i32 = gs_memory::METADATA;
const MEMORY_PRIVATE_DATABASE: i32 = gs_memory::PRIVATE_DB;
const MEMORY_EXPORT: i32 = gs_memory::EXPORT;
struct MemoryStats {
    live: u64[gs_memory::CATEGORY_COUNT] = [0;gs_memory::CATEGORY_COUNT],
    retained: u64[gs_memory::CATEGORY_COUNT] = [0;gs_memory::CATEGORY_COUNT],
    pending: u64[gs_memory::CATEGORY_COUNT] = [0;gs_memory::CATEGORY_COUNT],
    grants: u64[gs_memory::CATEGORY_COUNT] = [0;gs_memory::CATEGORY_COUNT],
    runtime_retained: u64 = 0, runtime_peak: u64 = 0, runtime_limit: u64 = 0
}
fn memory_stats(connection: Connection, out: MemoryStats&) -> i32 {
    return gs_engine_connection::memory_stats(connection.token,out.live,out.retained,out.pending,out.grants,
        out.runtime_retained,out.runtime_peak,out.runtime_limit);
}
