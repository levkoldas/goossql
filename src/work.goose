namespace gs_work;

// PDF §8; periodic VM interruption baseline:
// https://www.sqlite.org/c3ref/progress_handler.html
// Unlike opcode-only callbacks, every variable kernel shares the countdown.
// Charge at the actual loop step, never for a future payload. Static poll
// specializations keep deterministic kernels independent of the C runtime.
// O(units / interval + 1) polls, O(1) storage; no stored function values.
const CANCELLED: i32 = 1010;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
// Physical events travel with the SAME serialized work meter through pager and
// source handoffs. They are pending deltas, not connection/global totals.
// Scans count successful physical table-row fetches (including real rereads)
// and consumed provider rows, not output-buffer retries or intermediate spools.
// Probes count index-root searches/edge descents. Comparisons count composite
// search/order/equality invocations, not bytes visited within one comparison.
// Decode counts scalar payload/key-codec bytes; spill includes framing/index/
// manifest bytes actually transferred, including partial failed transfers.
// Partitions count created hash child buckets; runs count produced sorted
// memory/spill/merge runs, never arbitrary temporary row-store segments.
// Logical mutation bytes count canonical NEW images for successfully applied
// INSERT/UPDATE and OLD images for DELETE, including later rollback work.
// Coalesced active-row actions do not apply a change and contribute nothing.
struct Physical {
    rows_scanned: u64 = 0,
    index_probes: u64 = 0,
    key_comparisons: u64 = 0,
    decoded_bytes: u64 = 0,
    cache_hits: u64 = 0,
    cache_misses: u64 = 0,
    spill_bytes_written: u64 = 0,
    spill_bytes_read: u64 = 0,
    hash_partitions: u64 = 0,
    sort_runs: u64 = 0,
    logical_mutation_bytes: u64 = 0
}
fn count(counter: u64&, delta: u64 = 1) {
    counter = if delta > 18446744073709551615 - counter { 18446744073709551615 } else { counter + delta };
}
struct Meter {
    remaining: u64 = 0,
    interval: u64 = 1024,
    until_poll: u64 = 0,
    status: i32 = 0,
    physical: Physical = Physical {}
}
struct Pure {}
fn uninterrupted(context: Pure&) -> i32 { return 0; }
fn poll<C,F>(meter: Meter&, context: C&) -> bool {
    if meter.status != 0 { return false; }
    if meter.interval < 1 || meter.interval > 1024 { meter.status = MISUSE; return false; }
    meter.status = F(context);
    if meter.status != 0 { return false; }
    meter.until_poll = meter.interval;
    return true;
}
fn spend<C,F>(meter: Meter&, context: C&, units: u64) -> bool {
    if meter.status != 0 { return false; }
    if meter.interval < 1 || meter.interval > 1024 { meter.status = MISUSE; return false; }
    // Callers admit one bounded algorithm step (at most 1024 units). Larger
    // chunks would poll without doing work between checks and are misuse.
    if units > 1024 { meter.status = MISUSE; return false; }
    if units > meter.remaining { meter.status = LIMIT; return false; }
    if meter.until_poll < units && !poll(meter,context,F) { return false; }
    meter.remaining -= units;
    meter.until_poll = if units >= meter.until_poll { 0 } else { meter.until_poll - units };
    return true;
}
fn unlimited() -> Meter { return Meter { remaining: 18446744073709551615 }; }
