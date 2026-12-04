import .work;
import .native;

namespace gs_statement_metrics;

// PDF §23. SQLite's per-statement counters and reset semantics:
// https://www.sqlite.org/c3ref/stmt_status.html
// SQLite PROFILE reports elapsed nanoseconds without requiring SQL logging:
// https://www.sqlite.org/c3ref/c_trace.html
// This carrier owns no clock, SQL text, heap storage, or executor hooks. The
// caller supplies nanosecond timestamps from one monotonic clock per reset.
// All operations use fixed O(1) time/storage; arithmetic saturates before add.
const VERSION: u32 = 1;
const MISUSE: i32 = 1016;
const PREPARE: i32 = 0;
const EXECUTION: i32 = 1;
const SYNC: i32 = 2;
const CLEANUP: i32 = 3;
const MAX: u64 = 18446744073709551615;

struct Counters {
    rows_scanned: u64 = 0,
    rows_emitted: u64 = 0,
    index_probes: u64 = 0,
    key_comparisons: u64 = 0,
    decoded_bytes: u64 = 0,
    cache_hits: u64 = 0,
    cache_misses: u64 = 0,
    peak_live_bytes: u64 = 0,
    peak_retained_bytes: u64 = 0,
    spill_bytes_written: u64 = 0,
    spill_bytes_read: u64 = 0,
    hash_partitions: u64 = 0,
    sort_runs: u64 = 0,
    work_units: u64 = 0,
    native_read_bytes: u64 = 0,
    native_write_bytes: u64 = 0,
    sync_operations: u64 = 0,
    journal_bytes_written: u64 = 0,
    logical_mutation_bytes: u64 = 0
}

// timings_ns is indexed by PREPARE, EXECUTION, SYNC, CLEANUP. Only completed
// intervals contribute; active intervals are explicitly visible in snapshot.
struct Snapshot {
    version: u32 = VERSION,
    epoch: u64 = 0,
    counters: Counters = Counters {},
    timings_ns: u64[4] = [0;4],
    active: bool[4] = [false;4]
}
struct Carrier {
    value: Snapshot = Snapshot {},
    starts: u64[4] = [0;4],
    last_timestamp: u64 = 0,
    has_timestamp: bool = false,
    workspace_live: u64 = 0, workspace_retained: u64 = 0
}
struct SnapshotResult { status: i32 = 0, value: Snapshot = Snapshot {} }

fn saturated_add(a: u64, b: u64) -> u64 {
    if b > MAX - a { return MAX; }
    return a + b;
}
fn maximum(a: u64, b: u64) -> u64 { return if a > b { a } else { b }; }

// Supply actual event deltas, not repeatedly sampled cumulative counters.
// Peak observations are absolute byte high-water values, never deltas.
fn record(carrier: Carrier&, delta: Counters) {
    carrier.value.counters.rows_scanned = saturated_add(carrier.value.counters.rows_scanned,delta.rows_scanned);
    carrier.value.counters.rows_emitted = saturated_add(carrier.value.counters.rows_emitted,delta.rows_emitted);
    carrier.value.counters.index_probes = saturated_add(carrier.value.counters.index_probes,delta.index_probes);
    carrier.value.counters.key_comparisons = saturated_add(carrier.value.counters.key_comparisons,delta.key_comparisons);
    carrier.value.counters.decoded_bytes = saturated_add(carrier.value.counters.decoded_bytes,delta.decoded_bytes);
    carrier.value.counters.cache_hits = saturated_add(carrier.value.counters.cache_hits,delta.cache_hits);
    carrier.value.counters.cache_misses = saturated_add(carrier.value.counters.cache_misses,delta.cache_misses);
    carrier.value.counters.peak_live_bytes = maximum(carrier.value.counters.peak_live_bytes,delta.peak_live_bytes);
    carrier.value.counters.peak_retained_bytes = maximum(carrier.value.counters.peak_retained_bytes,delta.peak_retained_bytes);
    carrier.value.counters.spill_bytes_written = saturated_add(carrier.value.counters.spill_bytes_written,delta.spill_bytes_written);
    carrier.value.counters.spill_bytes_read = saturated_add(carrier.value.counters.spill_bytes_read,delta.spill_bytes_read);
    carrier.value.counters.hash_partitions = saturated_add(carrier.value.counters.hash_partitions,delta.hash_partitions);
    carrier.value.counters.sort_runs = saturated_add(carrier.value.counters.sort_runs,delta.sort_runs);
    carrier.value.counters.work_units = saturated_add(carrier.value.counters.work_units,delta.work_units);
    carrier.value.counters.native_read_bytes = saturated_add(carrier.value.counters.native_read_bytes,delta.native_read_bytes);
    carrier.value.counters.native_write_bytes = saturated_add(carrier.value.counters.native_write_bytes,delta.native_write_bytes);
    carrier.value.counters.sync_operations = saturated_add(carrier.value.counters.sync_operations,delta.sync_operations);
    carrier.value.counters.journal_bytes_written = saturated_add(carrier.value.counters.journal_bytes_written,delta.journal_bytes_written);
    carrier.value.counters.logical_mutation_bytes = saturated_add(carrier.value.counters.logical_mutation_bytes,delta.logical_mutation_bytes);
}

// Drain only the authoritative statement meter, after a leaf/pager handoff has
// returned it. Never drain a stale pager copy: the next enter overwrites that
// copy with this meter. Work/timing/peaks/output rows belong to the frontend.
fn drain_work(carrier: Carrier&, meter: gs_work::Meter&) {
    let p .= meter.physical; let c .= carrier.value.counters;
    c.rows_scanned = saturated_add(c.rows_scanned,p.rows_scanned);
    c.index_probes = saturated_add(c.index_probes,p.index_probes);
    c.key_comparisons = saturated_add(c.key_comparisons,p.key_comparisons);
    c.decoded_bytes = saturated_add(c.decoded_bytes,p.decoded_bytes);
    c.cache_hits = saturated_add(c.cache_hits,p.cache_hits);
    c.cache_misses = saturated_add(c.cache_misses,p.cache_misses);
    c.spill_bytes_written = saturated_add(c.spill_bytes_written,p.spill_bytes_written);
    c.spill_bytes_read = saturated_add(c.spill_bytes_read,p.spill_bytes_read);
    c.hash_partitions = saturated_add(c.hash_partitions,p.hash_partitions);
    c.sort_runs = saturated_add(c.sort_runs,p.sort_runs);
    c.logical_mutation_bytes = saturated_add(c.logical_mutation_bytes,p.logical_mutation_bytes);
    meter.physical = gs_work::Physical {};
}

// Actual native deltas and completed sync durations follow the canonical IO
// handoff independently of VM work. Never drain stale cloned pager budgets.
fn drain_io(carrier: Carrier&, io: gs_native::IOBudget&) {
    carrier.value.timings_ns[SYNC] = saturated_add(carrier.value.timings_ns[SYNC],io.sync_ns);
    let c .= carrier.value.counters;
    c.native_read_bytes = saturated_add(c.native_read_bytes,io.native_read_bytes);
    c.native_write_bytes = saturated_add(c.native_write_bytes,io.native_write_bytes);
    c.sync_operations = saturated_add(c.sync_operations,io.sync_operations);
    c.journal_bytes_written = saturated_add(c.journal_bytes_written,io.journal_bytes_written);
    io.native_read_bytes = 0; io.native_write_bytes = 0;
    io.sync_operations = 0; io.journal_bytes_written = 0;
    io.sync_ns = 0;
}

// Aggregate a detached snapshot once. Active intervals contribute only their
// previously completed totals; clock state is never imported across carriers.
fn aggregate(carrier: Carrier&, source: Snapshot) -> i32 {
    if source.version != VERSION { return MISUSE; }
    record(carrier,source.counters);
    for i in 0..4 {
        carrier.value.timings_ns[i] = saturated_add(carrier.value.timings_ns[i],source.timings_ns[i]);
    }
    return 0;
}

// Different phases may overlap. A phase cannot nest itself. Invalid calls
// leave all state unchanged, including the clock watermark. Equal times work.
fn begin(carrier: Carrier&, phase: i32, timestamp_ns: u64) -> i32 {
    if phase < PREPARE || phase > CLEANUP { return MISUSE; }
    if carrier.value.active[phase] { return MISUSE; }
    if carrier.has_timestamp && timestamp_ns < carrier.last_timestamp { return MISUSE; }
    carrier.starts[phase] = timestamp_ns;
    carrier.value.active[phase] = true;
    carrier.last_timestamp = timestamp_ns;
    carrier.has_timestamp = true;
    return 0;
}
fn end(carrier: Carrier&, phase: i32, timestamp_ns: u64) -> i32 {
    if phase < PREPARE || phase > CLEANUP { return MISUSE; }
    if !carrier.value.active[phase] { return MISUSE; }
    if timestamp_ns < carrier.last_timestamp { return MISUSE; }
    carrier.value.timings_ns[phase] = saturated_add(carrier.value.timings_ns[phase],timestamp_ns - carrier.starts[phase]);
    carrier.value.active[phase] = false;
    carrier.starts[phase] = 0;
    carrier.last_timestamp = timestamp_ns;
    return 0;
}

// Reset explicitly discards active intervals and permits a new clock origin.
fn reset(carrier: Carrier&) {
    let epoch = saturated_add(carrier.value.epoch,1);
    carrier = Carrier { workspace_live: carrier.workspace_live, workspace_retained: carrier.workspace_retained };
    carrier.value.epoch = epoch;
}

// Fixed structured retrieval: no JSON encoding, variable output, SQL text,
// buffer allocation, or partial output. Caller admits one bounded copy through
// the shared work meter. On failure the returned value is not a snapshot.
fn snapshot<C,F>(carrier: Carrier&, meter: gs_work::Meter&, context: C&) -> SnapshotResult {
    if !gs_work::spend(meter,context,1,F) { return SnapshotResult { status: meter.status }; }
    return SnapshotResult { value: carrier.value };
}
