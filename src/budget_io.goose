import .native_budget;
import .work;
namespace gs_budget_io;

// Borrowed for the complete recovery/commit call; none of these owners may move
// or expire while the adapter exists. The tracker must already be attached to
// its dedicated native-registry broker account (native_budget.goose).
struct Adapter {
    broker: gs_memory::Broker&,
    tracker: gs_native_budget::Tracker&,
    budget: gs_native::IOBudget&,
    accounting_failure: gs_native_budget::Result = gs_native_budget::Result {},
    pending_handle: u64 = 0
}

// Recovery's primitive protocol has only native status/Error carriers. Preserve
// the first full accounting failure here, including BOTH native and secondary
// diagnostics and admission required/available bytes. Never encode accounting
// data into platform error fields. A secondary failure MUST be IO, even after
// native NOT_FOUND: otherwise recovery would accept an unreconciled open as an
// absent journal. Ordinary native failures retain their exact status and error.
// The owner must inspect accounting_failure on return. If tracker.in_flight,
// resolve its cause and call gs_native_budget::reconcile, never repeat the native
// operation. Then close pending_handle through this adapter before releasing it.
fn protocol(adapter: Adapter&, result: gs_native_budget::Result, error: gs_native::Error&) -> i32 {
    error = result.error;
    if result.status == 0 && result.secondary_status == 0 { return gs_native::OK; }
    if (result.native_status == 0 || result.secondary_status != 0) &&
       adapter.accounting_failure.status == 0 && adapter.accounting_failure.secondary_status == 0 {
        adapter.accounting_failure = result;
    }
    if result.secondary_status != 0 { return gs_native::IO; }
    if result.native_status != 0 { return result.native_status; }
    if result.status == gs_memory::LIMIT { return gs_native::EXHAUSTED; }
    return gs_native::IO;
}
fn qualified(adapter: Adapter&, error: gs_native::Error&) -> bool, i32 {
    var capabilities = gs_native::Capabilities {};
    let status = gs_native::capabilities(capabilities,error);
    return capabilities.qualified_durable == 1, status;
}
fn directory_qualified(adapter: Adapter&, directory: u64, error: gs_native::Error&) -> bool, i32 {
    let adapter_ok, status = qualified(adapter,error);
    if status != 0 || !adapter_ok { return false, status; }
    var dir_ok: u32 = 0;
    let dir_status = gs_native::directory_durable_qualified(directory,dir_ok,error);
    return dir_status == 0 && dir_ok == 1, dir_status;
}
fn read(adapter: Adapter&, file: u64, output: u8[:], offset: u64) -> gs_native::TransferResult {
    return gs_native::read_all(file,output,offset,adapter.budget);
}
fn write(adapter: Adapter&, file: u64, input: const u8[:], offset: u64) -> gs_native::TransferResult {
    return gs_native::write_all(file,input,offset,adapter.budget);
}
// Explicit producer protocol: staging and marker writes are journal bytes,
// independent of their temporary/canonical name and including failed prefixes.
fn write_journal(adapter: Adapter&, file: u64, input: const u8[:], offset: u64) -> gs_native::TransferResult {
    let transfer = write(adapter,file,input,offset);
    gs_work::count(adapter.budget.journal_bytes_written,transfer.bytes);
    return transfer;
}
// Peak-admit -> exactly one native constructor -> reconcile, including failures.
// Registry growth is O(capacity) only when native storage grows; the adapter
// itself uses O(1) space and performs no allocation. See design §§14, 18, 19.
fn open(adapter: Adapter&, directory: u64, name: const u8[:], writable: bool) -> gs_native::OpenResult {
    if adapter.pending_handle != 0 {
        return gs_native::OpenResult { status: gs_native::BUSY };
    }
    var opened = gs_native::OpenResult {};
    let result = gs_native_budget::open_existing(adapter.broker,adapter.tracker,directory,name,writable,opened.handle);
    opened.status = protocol(adapter,result,opened.error);
    if opened.status != 0 && opened.handle != 0 { adapter.pending_handle = opened.handle; }
    return opened;
}
fn temp_create(adapter: Adapter&, directory: u64, name: u8[:], length: i64&) -> gs_native::OpenResult {
    if adapter.pending_handle != 0 {
        return gs_native::OpenResult { status: gs_native::BUSY };
    }
    var opened = gs_native::OpenResult {};
    let result = gs_native_budget::create_temp(adapter.broker,adapter.tracker,directory,name,length,opened.handle);
    opened.status = protocol(adapter,result,opened.error);
    if opened.status != 0 && opened.handle != 0 { adapter.pending_handle = opened.handle; }
    return opened;
}
// Cleanup needs no reservation, even at a fully occupied broker cap. Native
// close's handle mutation is authoritative even if subsequent accounting fails.
fn close(adapter: Adapter&, handle: u64&, error: gs_native::Error&) -> i32 {
    let previous = handle;
    let result = gs_native_budget::close(adapter.broker,adapter.tracker,handle);
    if handle == 0 && adapter.pending_handle == previous { adapter.pending_handle = 0; }
    return protocol(adapter,result,error);
}
fn file_info(adapter: Adapter&, file: u64, out: gs_native::FileInfo&, error: gs_native::Error&) -> i32 {
    return gs_native::file_identity(file,out,error);
}
// Only an actual sync is bracketed, not the encompassing commit/recovery call.
// Failed starts prevent the sync; failed ending clocks propagate after a
// successful sync. A failed native sync retains its exact primary diagnostic.
fn sync(adapter: Adapter&, handle: u64, directory: bool, error: gs_native::Error&) -> i32 {
    var start: u64 = 0; var end: u64 = 0;
    let begun = gs_native::monotonic_clock(start,error);
    if begun != 0 { return begun; }
    gs_work::count(adapter.budget.sync_operations);
    let status = if directory { gs_native::directory_sync(handle,error) } else { gs_native::file_sync(handle,error) };
    if status != 0 { return status; }
    let ended = gs_native::monotonic_clock(end,error);
    if ended != 0 { return ended; }
    if end < start { error = gs_native::Error { code: gs_native::INVALID }; return gs_native::INVALID; }
    gs_work::count(adapter.budget.sync_ns,end - start);
    return 0;
}
fn sync_file(adapter: Adapter&, file: u64, error: gs_native::Error&) -> i32 {
    return sync(adapter,file,false,error);
}
fn sync_directory(adapter: Adapter&, directory: u64, error: gs_native::Error&) -> i32 {
    return sync(adapter,directory,true,error);
}
fn truncate(adapter: Adapter&, file: u64, length: u64, error: gs_native::Error&) -> i32 {
    return gs_native::truncate(file,length,error);
}
fn publish(adapter: Adapter&, directory: u64, source: const u8[:], destination: const u8[:], error: gs_native::Error&) -> i32 {
    return gs_native::publish(directory,source,destination,error);
}
fn unlink(adapter: Adapter&, directory: u64, name: const u8[:], error: gs_native::Error&) -> i32 {
    return gs_native::unlink(directory,name,error);
}
fn random(adapter: Adapter&, output: u8[:], error: gs_native::Error&) -> i32 {
    return gs_native::random_bytes(output,error);
}
fn mask_cancellation(adapter: Adapter&, masked: bool) { adapter.budget.mask_cancellation = masked; }

// Backup uses the same accounted constructors and transfer budget as recovery.
fn create(adapter: Adapter&, directory: u64, name: const u8[:]) -> gs_native::OpenResult {
    if adapter.pending_handle != 0 { return gs_native::OpenResult { status: gs_native::BUSY }; }
    var opened = gs_native::OpenResult {};
    let result = gs_native_budget::create_exclusive(adapter.broker,adapter.tracker,directory,name,opened.handle);
    opened.status = protocol(adapter,result,opened.error);
    if opened.status != 0 && opened.handle != 0 { adapter.pending_handle = opened.handle; }
    return opened;
}
fn lock(adapter: Adapter&, file: u64, error: gs_native::Error&) -> i32 {
    return gs_native::lock_exclusive(file,error);
}
fn replace(adapter: Adapter&, directory: u64, source: const u8[:], destination: const u8[:], error: gs_native::Error&) -> i32 {
    return gs_native::replace(directory,source,destination,error);
}
// Work polling needs only the scalar cancellation capability, not native
// registry/broker ownership. Keep root-heavy adapters out of VM/sort contexts.
fn poll_budget(budget: const gs_native::IOBudget&) -> i32 {
    if budget.cancel_token == 0 || budget.mask_cancellation { return 0; }
    var requested: u32 = 0; var error = gs_native::Error {};
    let status = gs_native::cancel_poll(budget.cancel_token,requested,error);
    if status != 0 { return 1012; }
    return if requested != 0 { 1010 } else { 0 };
}
fn poll(adapter: Adapter&) -> i32 { return poll_budget(adapter.budget); }
