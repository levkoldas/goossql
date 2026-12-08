import .work;
namespace gs_native;

const OK: i32 = 0;
const INVALID: i32 = 1;
const RANGE: i32 = 2;
const IO: i32 = 3;
const BUSY: i32 = 4;
const EXISTS: i32 = 5;
const NOT_FOUND: i32 = 6;
const UNSUPPORTED: i32 = 7;
const NOMEM: i32 = 8;
const INTERRUPTED: i32 = 9;
const EXHAUSTED: i32 = 10;
const WRONG_THREAD: i32 = 11;
const ABI_REVISION: u32 = 1;
const DEFAULT_METADATA_CEILING: u64 = 33554432;
struct Error { code: i32 = 0, platform_code: u32 = 0, cleanup_platform_code: u32 = 0, reserved: u32 = 0 }
struct Capabilities {
    abi_revision: u32 = 0, platform: u32 = 0,
    implemented_primitives: u64 = 0, qualified_primitives: u64 = 0,
    qualified_durable: u32 = 0, reserved: u32 = 0
}
struct FileInfo { volume: u64 = 0, file_high: u64 = 0, file_low: u64 = 0, link_count: u64 = 0, size: u64 = 0 }
// Flat exact-current C carriers: no Goose references cross this boundary.
struct MemoryPlan {
    struct_size: u32 = 72, abi_revision: u32 = ABI_REVISION,
    retained_bytes: u64 = 0, incremental_peak_bytes: u64 = 0,
    retained_after_bytes: u64 = 0, resource_capacity_after: u64 = 0,
    live_resources_after: u64 = 0, live_tokens_after: u64 = 0,
    reserved: u64[2] = [0;2]
}
struct MemoryStats {
    struct_size: u32 = 80, abi_revision: u32 = ABI_REVISION,
    retained_bytes: u64 = 0, peak_bytes: u64 = 0, ceiling_bytes: u64 = 0,
    live_bytes: u64 = 0, resource_capacity: u64 = 0,
    live_resources: u64 = 0, live_tokens: u64 = 0,
    reserved: u64[2] = [0;2]
}
struct OpenResult { status: i32 = 0, handle: u64 = 0, error: Error = Error {} }
struct TransferResult { status: i32 = 0, bytes: u64 = 0, error: Error = Error {}, cancelled: bool = false }
// Pending actual native event deltas travel with the serialized operation.
// Drain only the authoritative budget after its pager/leaf handoff returns.
struct IOBudget {
    calls_left: u64 = 100000000, cancel_token: u64 = 0, mask_cancellation: bool = false,
    sync_ns: u64 = 0, native_read_bytes: u64 = 0, native_write_bytes: u64 = 0,
    sync_operations: u64 = 0, journal_bytes_written: u64 = 0
}

fn before_transfer(budget: IOBudget&, error: Error&) -> i32, bool {
    if budget.calls_left == 0 { return EXHAUSTED, false; }
    budget.calls_left -= 1;
    if budget.cancel_token != 0 && !budget.mask_cancellation {
        var requested: u32 = 0;
        let status = cancel_poll(budget.cancel_token,requested,error);
        if status != OK { return status, false; }
        if requested != 0 { return INTERRUPTED, true; }
    }
    return OK, false;
}

extern fn init(error: Error&) -> i32 = "goose_sql_native_init";
extern fn shutdown(error: Error&) -> i32 = "goose_sql_native_shutdown";
extern fn runtime_identity(out: u64&, error: Error&) -> i32 = "goose_sql_native_runtime_identity";
extern fn capabilities(out: Capabilities&, error: Error&) -> i32 = "goose_sql_native_get_capabilities";
extern fn directory_durable_qualified(directory: u64, out: u32&, error: Error&) -> i32 = "goose_sql_native_directory_durable_qualified";
extern fn cancel_token_required() -> u64 = "gs_native_cancel_token_required";
extern fn memory_plan(additional_resources: u64, additional_tokens: u64, out: MemoryPlan&, error: Error&) -> i32 = "goose_sql_native_memory_plan";
extern fn memory_stats(out: MemoryStats&, error: Error&) -> i32 = "goose_sql_native_memory_stats";
extern fn set_metadata_ceiling(bytes: u64, error: Error&) -> i32 = "goose_sql_native_set_metadata_ceiling";
extern fn open_directory_raw(path: const u8&, length: u64, out: u64&, error: Error&) -> i32 = "goose_sql_native_open_directory";
extern fn open_existing_raw(directory: u64, name: const u8&, length: u64, access: u32, out: u64&, error: Error&) -> i32 = "goose_sql_native_open_existing";
extern fn create_exclusive_raw(directory: u64, name: const u8&, length: u64, out: u64&, error: Error&) -> i32 = "goose_sql_native_create_exclusive";
extern fn close(handle: u64&, error: Error&) -> i32 = "goose_sql_native_close";
extern fn pread_raw(file: u64, buffer: u8&, length: u64, offset: u64, actual: u64&, error: Error&) -> i32 = "goose_sql_native_pread";
extern fn pwrite_raw(file: u64, buffer: const u8&, length: u64, offset: u64, actual: u64&, error: Error&) -> i32 = "goose_sql_native_pwrite";
extern fn truncate(file: u64, size: u64, error: Error&) -> i32 = "goose_sql_native_truncate";
extern fn file_sync(file: u64, error: Error&) -> i32 = "goose_sql_native_file_sync";
extern fn directory_sync(directory: u64, error: Error&) -> i32 = "goose_sql_native_directory_sync";
extern fn publish_raw(directory: u64, source: const u8&, source_length: u64, destination: const u8&, destination_length: u64, error: Error&) -> i32 = "goose_sql_native_atomic_publish_no_replace";
extern fn replace_raw(directory: u64, source: const u8&, source_length: u64, destination: const u8&, destination_length: u64, error: Error&) -> i32 = "goose_sql_native_atomic_replace";
extern fn unlink_raw(directory: u64, name: const u8&, length: u64, error: Error&) -> i32 = "goose_sql_native_unlink";
extern fn file_identity(file: u64, out: FileInfo&, error: Error&) -> i32 = "goose_sql_native_file_identity";
extern fn lock_shared(file: u64, error: Error&) -> i32 = "goose_sql_native_lock_shared";
extern fn lock_exclusive(file: u64, error: Error&) -> i32 = "goose_sql_native_lock_exclusive";
extern fn unlock(file: u64, error: Error&) -> i32 = "goose_sql_native_unlock";
extern fn random_raw(buffer: u8&, length: u64, error: Error&) -> i32 = "goose_sql_native_random_bytes";
extern fn temp_raw(directory: u64, name: u8&, capacity: u64, length: u64&, out: u64&, error: Error&) -> i32 = "goose_sql_native_secure_temp_create";
extern fn monotonic_clock(out: u64&, error: Error&) -> i32 = "goose_sql_native_monotonic_clock";
extern fn utc_clock(out: i64&, error: Error&) -> i32 = "goose_sql_native_utc_clock";
extern fn thread_identity() -> u64 = "gs_native_thread_identity";
extern fn cancel_create(out: u64&, error: Error&) -> i32 = "goose_sql_native_cancel_token_create";
extern fn cancel_generation(token: u64, out: u64&, error: Error&) -> i32 = "goose_sql_native_cancel_generation";
extern fn cancel_reset(token: u64, out: u64&, error: Error&) -> i32 = "goose_sql_native_cancel_reset";
extern fn cancel_request(token: u64, generation: u64) = "goose_sql_native_cancel_request";
extern fn cancel_poll(token: u64, out: u32&, error: Error&) -> i32 = "goose_sql_native_cancel_poll";
extern fn cancel_destroy(token: u64&, error: Error&) -> i32 = "goose_sql_native_cancel_token_destroy";

fn open_directory(path: const u8[:]) -> OpenResult {
    if path.len == 0 { return OpenResult { status: INVALID }; }
    var result = OpenResult {};
    result.status = open_directory_raw(path[0],path.len as u64,result.handle,result.error);
    return result;
}
fn open_existing(directory: u64, name: const u8[:], writable: bool) -> OpenResult {
    if name.len == 0 { return OpenResult { status: INVALID }; }
    var result = OpenResult {};
    result.status = open_existing_raw(directory,name[0],name.len as u64,if writable { 1 } else { 0 },result.handle,result.error);
    return result;
}
fn create_exclusive(directory: u64, name: const u8[:]) -> OpenResult {
    if name.len == 0 { return OpenResult { status: INVALID }; }
    var result = OpenResult {};
    result.status = create_exclusive_raw(directory,name[0],name.len as u64,result.handle,result.error);
    return result;
}
// Positioned completion loops belong to Goose, not the native adapter. Every
// positive short transfer advances both source and offset; zero progress is IO.
// EOF remains distinguishable to a page caller, which maps it to CORRUPT.
fn read_all(file: u64, output: u8[:], offset: u64) -> TransferResult {
    var budget = IOBudget {};
    return read_all(file,output,offset,budget);
}
fn read_all(file: u64, output: u8[:], offset: u64, budget: IOBudget&) -> TransferResult {
    var result = TransferResult {};
    if offset > 9223372036854775807 || output.len as u64 > 9223372036854775807 - offset {
        return TransferResult { status: RANGE };
    }
    while result.bytes < output.len as u64 {
        result.status, result.cancelled = before_transfer(budget,result.error);
        if result.status != OK { return result; }
        var actual: u64 = 0;
        result.status = pread_raw(file,output[result.bytes as i64],output.len as u64 - result.bytes,offset + result.bytes,actual,result.error);
        if actual > output.len as u64 - result.bytes { result.status = IO; return result; }
        result.bytes += actual;
        gs_work::count(budget.native_read_bytes,actual);
        if result.status == INTERRUPTED { continue; }
        if result.status != OK { return result; }
        if actual == 0 { return result; }
    }
    return result;
}
fn write_all(file: u64, input: const u8[:], offset: u64) -> TransferResult {
    var budget = IOBudget {};
    return write_all(file,input,offset,budget);
}
fn write_all(file: u64, input: const u8[:], offset: u64, budget: IOBudget&) -> TransferResult {
    var result = TransferResult {};
    if offset > 9223372036854775807 || input.len as u64 > 9223372036854775807 - offset {
        return TransferResult { status: RANGE };
    }
    while result.bytes < input.len as u64 {
        result.status, result.cancelled = before_transfer(budget,result.error);
        if result.status != OK { return result; }
        var actual: u64 = 0;
        result.status = pwrite_raw(file,input[result.bytes as i64],input.len as u64 - result.bytes,offset + result.bytes,actual,result.error);
        if actual > input.len as u64 - result.bytes { result.status = IO; return result; }
        result.bytes += actual;
        gs_work::count(budget.native_write_bytes,actual);
        if result.status == INTERRUPTED { continue; }
        if result.status != OK { return result; }
        if actual == 0 { result.status = IO; return result; }
    }
    return result;
}
fn publish(directory: u64, source: const u8[:], destination: const u8[:], error: Error&) -> i32 {
    if source.len == 0 || destination.len == 0 { return INVALID; }
    return publish_raw(directory,source[0],source.len as u64,destination[0],destination.len as u64,error);
}
fn replace(directory: u64, source: const u8[:], destination: const u8[:], error: Error&) -> i32 {
    if source.len == 0 || destination.len == 0 { return INVALID; }
    return replace_raw(directory,source[0],source.len as u64,destination[0],destination.len as u64,error);
}
fn unlink(directory: u64, name: const u8[:], error: Error&) -> i32 {
    if name.len == 0 { return INVALID; }
    return unlink_raw(directory,name[0],name.len as u64,error);
}
fn random_bytes(output: u8[:], error: Error&) -> i32 {
    if output.len == 0 { return OK; }
    return random_raw(output[0],output.len as u64,error);
}
fn create_temp(directory: u64, name: u8[:], length: i64&) -> OpenResult {
    if name.len < 41 { return OpenResult { status: RANGE }; }
    var result = OpenResult {};
    var count: u64 = 0;
    result.status = temp_raw(directory,name[0],name.len as u64,count,result.handle,result.error);
    if count > name.len as u64 { result.status = IO; } else { length = count as i64; }
    return result;
}
