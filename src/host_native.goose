import .ffi;
import .native;
namespace gs_host_native;

// Exact platform/host.h carriers on supported 64-bit ABIs. All foreign pointers
// and callbacks are opaque words, never Goose references or function values.
const SCALAR: u32 = 1;
const PROVIDER: u32 = 2;
const CALL_ON_NULL: u32 = 0;
const STRICT: u32 = 1;
const END_DONE: u32 = 1;
const END_ERROR: u32 = 2;
const END_CANCEL: u32 = 3;
const END_RESET: u32 = 4;
struct Config {
    struct_size: u32 = 40, abi_revision: u32 = gs_ffi::ABI_REVISION,
    registration_capacity: u32 = 1, snapshot_capacity: u32 = 0,
    metadata_bytes_per_registration: u64 = 0, memory_budget: u64 = 0, reserved: u64 = 0
}
struct Metadata {
    struct_size: u32 = 104, abi_revision: u32 = gs_ffi::ABI_REVISION,
    kind: u32 = 0, volatility: u32 = 0, external_effects: u32 = 0, null_policy: u32 = 0,
    required_capabilities: u64 = 0, name: gs_ffi::Bytes = gs_ffi::Bytes {},
    argument_count: u64 = 0, arguments: u64 = 0,
    result_type: gs_value::Type = gs_value::Type { tag: 0 },
    column_count: u64 = 0, columns: u64 = 0, estimated_rows: u64 = 0, estimated_bytes: u64 = 0
}
struct Definition {
    struct_size: u32 = 160, abi_revision: u32 = gs_ffi::ABI_REVISION,
    metadata: Metadata = Metadata {}, context: u64 = 0,
    scalar: u64 = 0, begin: u64 = 0, next_batch: u64 = 0, end: u64 = 0, reserved: u64 = 0
}
struct Policy {
    struct_size: u32 = 40, abi_revision: u32 = gs_ffi::ABI_REVISION,
    allowed_capabilities: u64 = 0, allow_external_effects: u32 = 0, reserved: u32 = 0,
    max_result_bytes: u64 = 1048576, max_error_bytes: u64 = 65536
}
struct Storage {
    struct_size: u32 = 24, abi_revision: u32 = gs_ffi::ABI_REVISION, data: u64 = 0, capacity: u64 = 0
}
struct Error {
    struct_size: u32 = 48, abi_revision: u32 = gs_ffi::ABI_REVISION, code: i32 = 0, subcode: u32 = 0,
    object_id: u64 = 0, message: gs_ffi::Bytes = gs_ffi::Bytes {}, reserved: u64 = 0
}
struct Result {
    struct_size: u32 = 144, abi_revision: u32 = gs_ffi::ABI_REVISION,
    value: gs_ffi::Value = gs_ffi::Value {}, code: i32 = 0, subcode: u32 = 0,
    object_id: u64 = 0, required_bytes: u64 = 0, message: gs_ffi::Bytes = gs_ffi::Bytes {},
    host_code: i32 = 0, cleanup_code: i32 = 0, cleanup_host_code: i32 = 0,
    cleanup_subcode: u32 = 0, cleanup_object_id: u64 = 0, cleanup_required_bytes: u64 = 0,
    cleanup_message: gs_ffi::Bytes = gs_ffi::Bytes {}
}
struct BatchResult {
    struct_size: u32 = 48, abi_revision: u32 = gs_ffi::ABI_REVISION,
    batch: gs_ffi::BatchView = gs_ffi::BatchView {}, required_bytes: u64 = 0
}
struct Stats {
    struct_size: u32 = 88, abi_revision: u32 = gs_ffi::ABI_REVISION,
    retained_bytes: u64 = 0, peak_bytes: u64 = 0, epoch: u64 = 0,
    registrations: u64 = 0, snapshots: u64 = 0, callbacks: u64 = 0,
    retired_registrations: u64 = 0, retired_snapshots: u64 = 0,
    active_executions: u64 = 0, active_cursors: u64 = 0
}
extern fn allocation_size(config: const Config&, bytes: u64&) -> i32 = "goose_sql_host_allocation_size";
extern fn create(config: const Config&, out: u64&, error: gs_native::Error&) -> i32 = "goose_sql_host_create";
extern fn destroy(context: u64&) -> i32 = "goose_sql_host_destroy";
extern fn stats(context: u64, out: Stats&) -> i32 = "goose_sql_host_get_stats";
extern fn epoch(context: u64, out: u64&) -> i32 = "goose_sql_host_epoch";
extern fn activity(context: u64, executions: u64, cursors: u64) -> i32 = "gs_host_set_activity";
extern fn register(context: u64, definition: const Definition&, out: u64&) -> i32 = "goose_sql_host_register";
extern fn unregister(context: u64, id: u64) -> i32 = "gs_host_unregister";
extern fn lookup(context: u64, kind: u32, name: gs_ffi::Bytes, count: u64, arguments: u64, out: u64&) -> i32 = "goose_sql_host_lookup";
extern fn describe(context: u64, id: u64, out: Metadata&) -> i32 = "goose_sql_host_describe";
extern fn metadata_required(metadata: const Metadata&, bytes: u64&) -> i32 = "goose_sql_host_metadata_required";
extern fn describe_copy(context: u64, id: u64, storage: const Storage&, out: Metadata&, required: u64&) -> i32 = "goose_sql_host_describe_copy";
extern fn check_call(context: u64, id: u64, kind: u32, count: u64, arguments: u64, policy: const Policy&, out: Metadata&) -> i32 = "goose_sql_host_check_call";
extern fn api_guard() -> i32 = "gs_host_api_guard";
extern fn invoke(context: u64, id: u64, count: u64, arguments: u64, policy: const Policy&, storage: const Storage&, out: Result&) -> i32 = "goose_sql_host_invoke";
extern fn snapshot_begin(context: u64, id: u64, count: u64, arguments: u64, policy: const Policy&, storage: const Storage&, out: Result&, snapshot: u64&) -> i32 = "goose_sql_host_snapshot_begin";
extern fn snapshot_next(context: u64, snapshot: u64, rows: u64, budget: u64, policy: const Policy&, storage: const Storage&, batch: BatchResult&, errors: const Storage&, out: Result&) -> i32 = "goose_sql_host_snapshot_next";
extern fn snapshot_end(context: u64, snapshot: u64&, reason: u32, primary: i32, policy: const Policy&, storage: const Storage&, out: Result&) -> i32 = "goose_sql_host_snapshot_end";
fn storage(bytes: u8[:]) -> Storage {
    let view = gs_ffi::bytes(bytes);
    return Storage { data: view.data, capacity: view.size };
}
