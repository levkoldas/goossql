import goossql from "../../src";
import goossql.statement_metrics;
import goossql.work;

struct Cancel {}
fn cancelled(context: Cancel&) -> i32 { return gs_work::CANCELLED; }

fn main() {
    counters_and_aggregation();
    clocks_and_reset();
    bounded_snapshot();
    physical_handoffs();
    print("statement metrics retain bounded versioned values and validate caller clocks");
}

fn counters_and_aggregation() {
    var carrier = gs_statement_metrics::Carrier {};
    let delta = gs_statement_metrics::Counters {
        rows_scanned: 1, rows_emitted: 2, index_probes: 3, key_comparisons: 4,
        decoded_bytes: 5, cache_hits: 6, cache_misses: 7, peak_live_bytes: 8,
        peak_retained_bytes: 9, spill_bytes_written: 10, spill_bytes_read: 11,
        hash_partitions: 12, sort_runs: 13, work_units: 14,
        native_read_bytes: 15, native_write_bytes: 16, sync_operations: 17, journal_bytes_written: 18,
        logical_mutation_bytes: 19
    };
    gs_statement_metrics::record(carrier,delta);
    gs_statement_metrics::record(carrier,delta);
    let c = carrier.value.counters;
    assert(c.rows_scanned == 2 && c.rows_emitted == 4 && c.index_probes == 6);
    assert(c.key_comparisons == 8 && c.decoded_bytes == 10);
    assert(c.cache_hits == 12 && c.cache_misses == 14);
    assert(c.peak_live_bytes == 8 && c.peak_retained_bytes == 9);
    assert(c.spill_bytes_written == 20 && c.spill_bytes_read == 22);
    assert(c.hash_partitions == 24 && c.sort_runs == 26 && c.work_units == 28);
    assert(c.native_read_bytes == 30 && c.native_write_bytes == 32 && c.sync_operations == 34 && c.journal_bytes_written == 36);
    assert(c.logical_mutation_bytes == 38);
    var source = gs_statement_metrics::Snapshot {};
    let max = gs_statement_metrics::MAX;
    source.counters = gs_statement_metrics::Counters {
        rows_scanned: max, rows_emitted: max, index_probes: max, key_comparisons: max,
        decoded_bytes: max, cache_hits: max, cache_misses: max, peak_live_bytes: 3,
        peak_retained_bytes: 4, spill_bytes_written: max, spill_bytes_read: max,
        hash_partitions: max, sort_runs: max, work_units: max,
        native_read_bytes: max, native_write_bytes: max, sync_operations: max, journal_bytes_written: max,
        logical_mutation_bytes: max
    };
    source.timings_ns = [max;4];
    assert(gs_statement_metrics::aggregate(carrier,source) == 0);
    assert(gs_statement_metrics::aggregate(carrier,source) == 0);
    let s = carrier.value.counters;
    assert(s.rows_scanned == max && s.rows_emitted == max && s.index_probes == max);
    assert(s.key_comparisons == max && s.decoded_bytes == max);
    assert(s.cache_hits == max && s.cache_misses == max);
    assert(s.peak_live_bytes == 8 && s.peak_retained_bytes == 9);
    assert(s.spill_bytes_written == max && s.spill_bytes_read == max);
    assert(s.hash_partitions == max && s.sort_runs == max && s.work_units == max);
    assert(s.native_read_bytes == max && s.native_write_bytes == max && s.sync_operations == max && s.journal_bytes_written == max);
    assert(s.logical_mutation_bytes == max);
    for i in 0..4 { assert(carrier.value.timings_ns[i] == max); }
    source.version = 2;
    source.counters.peak_live_bytes = max;
    assert(gs_statement_metrics::aggregate(carrier,source) == gs_statement_metrics::MISUSE);
    assert(carrier.value.counters.peak_live_bytes == 8);
    assert(gs_statement_metrics::saturated_add(max - 1,1) == max);
    assert(gs_statement_metrics::saturated_add(max,1) == max);
}

fn clocks_and_reset() {
    var carrier = gs_statement_metrics::Carrier {};
    assert(gs_statement_metrics::begin(carrier,-1,0) == gs_statement_metrics::MISUSE);
    assert(gs_statement_metrics::end(carrier,4,0) == gs_statement_metrics::MISUSE);
    assert(gs_statement_metrics::end(carrier,0,0) == gs_statement_metrics::MISUSE);
    assert(gs_statement_metrics::begin(carrier,0,100) == 0);
    assert(gs_statement_metrics::begin(carrier,0,200) == gs_statement_metrics::MISUSE);
    assert(carrier.last_timestamp == 100);
    assert(gs_statement_metrics::begin(carrier,1,110) == 0);
    assert(gs_statement_metrics::end(carrier,0,109) == gs_statement_metrics::MISUSE);
    assert(carrier.value.active[0] && carrier.value.timings_ns[0] == 0);
    assert(gs_statement_metrics::end(carrier,0,120) == 0);
    assert(gs_statement_metrics::end(carrier,1,130) == 0);
    assert(carrier.value.timings_ns[0] == 20 && carrier.value.timings_ns[1] == 20);
    assert(gs_statement_metrics::begin(carrier,2,129) == gs_statement_metrics::MISUSE);
    assert(gs_statement_metrics::begin(carrier,2,130) == 0);
    assert(gs_statement_metrics::end(carrier,2,130) == 0);
    assert(gs_statement_metrics::begin(carrier,3,131) == 0);
    assert(gs_statement_metrics::end(carrier,3,140) == 0);
    assert(carrier.value.timings_ns[2] == 0 && carrier.value.timings_ns[3] == 9);
    assert(gs_statement_metrics::begin(carrier,0,140) == 0);
    assert(gs_statement_metrics::end(carrier,0,150) == 0);
    assert(carrier.value.timings_ns[0] == 30);
    assert(gs_statement_metrics::begin(carrier,1,150) == 0);
    gs_statement_metrics::reset(carrier);
    assert(carrier.value.version == gs_statement_metrics::VERSION && carrier.value.epoch == 1);
    assert(!carrier.has_timestamp && carrier.value.counters.rows_scanned == 0);
    assert(carrier.value.counters.native_read_bytes == 0 && carrier.value.counters.native_write_bytes == 0);
    assert(carrier.value.counters.sync_operations == 0 && carrier.value.counters.journal_bytes_written == 0);
    assert(carrier.value.counters.logical_mutation_bytes == 0);
    for i in 0..4 { assert(!carrier.value.active[i] && carrier.value.timings_ns[i] == 0); }
    assert(gs_statement_metrics::begin(carrier,0,0) == 0);
    assert(gs_statement_metrics::end(carrier,0,gs_statement_metrics::MAX) == 0);
    assert(gs_statement_metrics::begin(carrier,0,gs_statement_metrics::MAX) == 0);
    assert(gs_statement_metrics::end(carrier,0,gs_statement_metrics::MAX) == 0);
    assert(carrier.value.timings_ns[0] == gs_statement_metrics::MAX);
}

fn bounded_snapshot() {
    var carrier = gs_statement_metrics::Carrier {};
    gs_statement_metrics::record(carrier,gs_statement_metrics::Counters { rows_scanned: 7, logical_mutation_bytes: 23 });
    var context = gs_work::Pure {};
    var meter = gs_work::Meter { remaining: 1 };
    let first = gs_statement_metrics::snapshot(carrier,meter,context,gs_work::uninterrupted);
    assert(first.status == 0 && first.value.counters.rows_scanned == 7 && meter.remaining == 0);
    gs_statement_metrics::reset(carrier);
    assert(first.value.counters.rows_scanned == 7 && first.value.epoch == 0);
    assert(first.value.counters.logical_mutation_bytes == 23 && carrier.value.counters.logical_mutation_bytes == 0);
    let exhausted = gs_statement_metrics::snapshot(carrier,meter,context,gs_work::uninterrupted);
    assert(exhausted.status == gs_work::LIMIT);
    var cancel = Cancel {};
    var cancelled_meter = gs_work::Meter { remaining: 1 };
    let stopped = gs_statement_metrics::snapshot(carrier,cancelled_meter,cancel,cancelled);
    assert(stopped.status == gs_work::CANCELLED && cancelled_meter.remaining == 1);
    assert(carrier.value.epoch == 1);
}

fn physical_handoffs() {
    var carrier = gs_statement_metrics::Carrier {};
    var meter = gs_work::Meter { remaining: 17, status: gs_work::CANCELLED };
    meter.physical = gs_work::Physical {
        rows_scanned: 1, index_probes: 2, key_comparisons: 3, decoded_bytes: 4,
        cache_hits: 5, cache_misses: 6, spill_bytes_written: 7, spill_bytes_read: 8,
        hash_partitions: 9, sort_runs: 10, logical_mutation_bytes: 11
    };
    gs_statement_metrics::drain_work(carrier,meter);
    gs_statement_metrics::drain_work(carrier,meter);
    let c = carrier.value.counters;
    assert(c.rows_scanned == 1 && c.index_probes == 2 && c.key_comparisons == 3 && c.decoded_bytes == 4);
    assert(c.cache_hits == 5 && c.cache_misses == 6 && c.spill_bytes_written == 7 && c.spill_bytes_read == 8);
    assert(c.hash_partitions == 9 && c.sort_runs == 10);
    assert(c.logical_mutation_bytes == 11 && meter.physical.logical_mutation_bytes == 0);
    assert(c.rows_emitted == 0 && c.work_units == 0 && c.peak_live_bytes == 0 && c.peak_retained_bytes == 0);
    assert(meter.remaining == 17 && meter.status == gs_work::CANCELLED);
    gs_work::count(meter.physical.rows_scanned,gs_statement_metrics::MAX);
    gs_work::count(meter.physical.rows_scanned);
    gs_work::count(meter.physical.logical_mutation_bytes,gs_statement_metrics::MAX);
    gs_statement_metrics::drain_work(carrier,meter);
    assert(carrier.value.counters.rows_scanned == gs_statement_metrics::MAX);
    assert(carrier.value.counters.logical_mutation_bytes == gs_statement_metrics::MAX);
    var io = gs_native::IOBudget { calls_left: 3, cancel_token: 7, mask_cancellation: true, sync_ns: 19,
        native_read_bytes: 23, native_write_bytes: 29, sync_operations: 5, journal_bytes_written: 11 };
    gs_statement_metrics::drain_io(carrier,io);
    gs_statement_metrics::drain_io(carrier,io);
    assert(carrier.value.timings_ns[gs_statement_metrics::SYNC] == 19 && io.sync_ns == 0 && io.calls_left == 3);
    assert(carrier.value.counters.native_read_bytes == 23 && carrier.value.counters.native_write_bytes == 29);
    assert(carrier.value.counters.sync_operations == 5 && carrier.value.counters.journal_bytes_written == 11);
    assert(io.native_read_bytes == 0 && io.native_write_bytes == 0 && io.sync_operations == 0 && io.journal_bytes_written == 0);
    assert(io.cancel_token == 7 && io.mask_cancellation);
    io.native_read_bytes = gs_statement_metrics::MAX; io.native_write_bytes = gs_statement_metrics::MAX;
    io.sync_operations = gs_statement_metrics::MAX; io.journal_bytes_written = gs_statement_metrics::MAX;
    gs_statement_metrics::drain_io(carrier,io);
    assert(carrier.value.counters.native_read_bytes == gs_statement_metrics::MAX && carrier.value.counters.native_write_bytes == gs_statement_metrics::MAX);
    assert(carrier.value.counters.sync_operations == gs_statement_metrics::MAX && carrier.value.counters.journal_bytes_written == gs_statement_metrics::MAX);
    gs_statement_metrics::reset(carrier);
    gs_statement_metrics::drain_io(carrier,io);
    assert(carrier.value.counters.native_read_bytes == 0 && carrier.value.counters.native_write_bytes == 0);
    assert(carrier.value.counters.sync_operations == 0 && carrier.value.counters.journal_bytes_written == 0);
    assert(carrier.value.counters.logical_mutation_bytes == 0);
}
