import .runtime;
import .statement_metrics;
namespace gs_c_trace;

const BEFORE_PREPARE: u32 = 1;
const AFTER_PREPARE: u32 = 2;
const BEFORE_STEP: u32 = 3;
const AFTER_STEP: u32 = 4;
const BEFORE_RESET: u32 = 5;
const AFTER_RESET: u32 = 6;
const BEFORE_FINALIZE: u32 = 7;
const AFTER_FINALIZE: u32 = 8;
struct State { callback: u64 = 0, context: u64 = 0, in_callback: bool = false }
var state = State {};
extern fn invoke(callback: u64, context: u64, event: u32, kind: i32, runtime: u64, object: u64,
    status: i32, rows_scanned: u64, rows_emitted: u64, work_units: u64, peak_live: u64, peak_retained: u64,
    native_read_bytes: u64, native_write_bytes: u64, sync_operations: u64, journal_bytes_written: u64,
    logical_mutation_bytes: u64) -> i32 = "goose_sql_public_trace";
fn guarded_status() -> i32 { return if state.in_callback { gs_memory::MISUSE } else { 0 }; }
fn registered() -> bool { return state.callback != 0; }
fn configure(callback: u64, context: u64) -> i32 {
    if state.in_callback || (callback == 0 && context != 0) { return gs_memory::MISUSE; }
    state.callback = callback; state.context = context; return 0;
}
// Metadata only by construction: this module cannot retain SQL, values, or any
// borrowed engine reference. The native callback borrows its fixed event packet.
fn emit(handle: gs_runtime::Handle, kind: i32, event: u32, status: i32,
    metrics: const gs_statement_metrics::Carrier&) -> i32 {
    if state.in_callback || event < BEFORE_PREPARE || event > AFTER_FINALIZE { return gs_memory::MISUSE; }
    if state.callback == 0 { return 0; }
    state.in_callback = true;
    let counters = metrics.value.counters;
    let result = invoke(state.callback,state.context,event,kind,handle.runtime_id,handle.object_id,status,
        counters.rows_scanned,counters.rows_emitted,counters.work_units,counters.peak_live_bytes,counters.peak_retained_bytes,
        counters.native_read_bytes,counters.native_write_bytes,counters.sync_operations,counters.journal_bytes_written,
        counters.logical_mutation_bytes);
    state.in_callback = false; return result;
}
