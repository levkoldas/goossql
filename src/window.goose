import .aggregate;
import .value;
import .cast;
import .equivalence;
import .work;
namespace gs_window;

// PDF §§11,22. These kernels operate on an already sorted, seekable partition,
// not SQL expressions or plans. All callbacks are static specializations:
// Read(accessor,index,slot,meter,context,Poll) -> Contribution. Slots 0 and 1
// have independent lifetimes: a value remains valid until the next Read into
// that slot. This permits two admitted seek buffers over a spill-backed spool.
// PeerAt(accessor,index,meter,context,Poll) -> Peer. Peer boundaries/dense ranks
// are computed ONCE by the caller from all typed ORDER BY terms, or spooled;
// no ORDER BY means one peer [0,rows), dense=1. PeerAt must not rescan a group.
// Emit(output,index,value,meter,context,Poll) -> i32 consumes/copies the value
// before returning, admits any retained output and meters all copied bytes.
// Read/PeerAt meter their I/O/bytes and preserve native/cancellation statuses.
// A nonzero return aborts the invocation; emitted partial output is discarded
// by the owning statement. No callback may mutate the partition during a run.
const ROW_NUMBER: u8 = 1;
const RANK: u8 = 2;
const DENSE_RANK: u8 = 3;
const LAG: u8 = 4;
const LEAD: u8 = 5;
const UNBOUNDED_PRECEDING: u8 = 1;
const PRECEDING: u8 = 2;
const CURRENT: u8 = 3;
const FOLLOWING: u8 = 4;
const UNBOUNDED_FOLLOWING: u8 = 5;
const ROWS: u8 = 1;
const RANGE_PEERS: u8 = 2;
const WHOLE: u8 = 3;
const TYPE: i32 = 1004;
const RANGE: i32 = 1005;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
struct Contribution { status: i32 = 0, value: gs_value::Value = gs_value::Value {}, filter: u8 = gs_equivalence::TRUE }
struct Peer { status: i32 = 0, start: i64 = 0, end: i64 = 0, dense: i64 = 1 }
struct Bound { kind: u8 = CURRENT, offset: i64 = 0 }
struct Frame {
    mode: u8 = RANGE_PEERS,
    start: Bound = Bound { kind: UNBOUNDED_PRECEDING },
    end: Bound = Bound {}
}
struct Interval { status: i32 = 0, start: i64 = 0, end: i64 = 0 }
// Both limits are mandatory execution metadata, established before any output.
// Meter.remaining is the shared work limit. Deque capacity is caller-admitted;
// a full deque returns LIMIT BEFORE writing another element. Storage is needed
// only by whole/prefix MIN/MAX; deque MIN/MAX retains stable row ordinals only.
struct Limits { max_rows: i64 = 9223372036854775807, max_frame_rows: i64 = 9223372036854775807 }
fn valid_rows(rows: i64, limits: Limits) -> i32 {
    if rows < 0 || limits.max_rows < 0 || limits.max_frame_rows < 0 { return MISUSE; }
    return if rows > limits.max_rows { LIMIT } else { 0 };
}
fn validate_frame(frame: Frame) -> i32 {
    if frame.mode == WHOLE || frame.mode == RANGE_PEERS {
        // The ONLY RANGE mode is UNBOUNDED PRECEDING through current peers.
        if frame.start.kind != UNBOUNDED_PRECEDING || frame.end.kind != CURRENT || frame.start.offset != 0 || frame.end.offset != 0 { return TYPE; }
        return 0;
    }
    if frame.mode != ROWS { return TYPE; }
    if frame.start.kind < UNBOUNDED_PRECEDING || frame.start.kind > FOLLOWING ||
       frame.end.kind < PRECEDING || frame.end.kind > UNBOUNDED_FOLLOWING || frame.start.kind > frame.end.kind { return TYPE; }
    if frame.start.offset < 0 || frame.end.offset < 0 { return RANGE; }
    if (frame.start.kind != PRECEDING && frame.start.kind != FOLLOWING && frame.start.offset != 0) ||
       (frame.end.kind != PRECEDING && frame.end.kind != FOLLOWING && frame.end.offset != 0) { return TYPE; }
    return 0;
}
// Compute clipped exclusive endpoints without row+offset or offset+1 overflow.
fn endpoint(bound: Bound, row: i64, rows: i64, end: bool) -> i64 {
    if bound.kind == UNBOUNDED_PRECEDING { return 0; }
    if bound.kind == UNBOUNDED_FOLLOWING { return rows; }
    if bound.kind == CURRENT { return row + (if end { 1 } else { 0 }); }
    if bound.kind == PRECEDING {
        if bound.offset > row { return 0; }
        return row - bound.offset + (if end { 1 } else { 0 });
    }
    if bound.offset >= rows - row { return rows; }
    return row + bound.offset + (if end { 1 } else { 0 });
}
fn rows_interval(frame: Frame, row: i64, rows: i64, limits: Limits) -> Interval {
    let valid = validate_frame(frame);
    if valid != 0 { return Interval { status: valid }; }
    let count_status = valid_rows(rows,limits);
    if count_status != 0 { return Interval { status: count_status }; }
    if frame.mode != ROWS || row < 0 || row >= rows { return Interval { status: MISUSE }; }
    let start = endpoint(frame.start,row,rows,false);
    let last = endpoint(frame.end,row,rows,true);
    let end = if last < start { start } else { last };
    if end - start > limits.max_frame_rows { return Interval { status: LIMIT }; }
    return Interval { start: start, end: end };
}
fn peer_valid(peer: Peer, row: i64, rows: i64) -> bool {
    return peer.start >= 0 && peer.start <= row && peer.end > row && peer.end <= rows && peer.dense >= 1 && peer.dense <= peer.start + 1;
}
fn ranking_metered<A,O,C,PeerAt,Emit,Poll>(accessor: A&, output: O&, rows: i64, kind: u8, limits: Limits,
                                        meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let valid = valid_rows(rows,limits);
    if valid != 0 { return valid; }
    if kind < ROW_NUMBER || kind > DENSE_RANK { return MISUSE; }
    var row: i64 = 0;
    var previous_dense: i64 = 0;
    while row < rows {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        var peer = Peer { start: row, end: row + 1, dense: row + 1 };
        if kind != ROW_NUMBER {
            peer = PeerAt(accessor,row,meter,context,Poll);
            if peer.status != 0 { return peer.status; }
            if !peer_valid(peer,row,rows) || peer.start != row || peer.dense != previous_dense + 1 { return MISUSE; }
            previous_dense = peer.dense;
        }
        while row < peer.end {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let rank = if kind == ROW_NUMBER { row + 1 } else if kind == RANK { peer.start + 1 } else { peer.dense };
            let status = Emit(output,row,gs_value::Value { is_null: false, integer: rank },meter,context,Poll);
            if status != 0 { return status; }
            row += 1;
        }
    }
    return 0;
}
fn offset_metered<A,O,C,Read,Emit,Poll>(accessor: A&, output: O&, rows: i64, kind: u8, offset: i64,
                                     input: gs_value::Type, fallback: gs_value::Value, limits: Limits,
                                     meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let valid = valid_rows(rows,limits);
    if valid != 0 { return valid; }
    if kind != LAG && kind != LEAD { return MISUSE; }
    if offset < 0 { return RANGE; }
    if !gs_cast::identical(input,fallback.descriptor) { return TYPE; }
    let default_status = gs_value::validate_metered(fallback,meter,context,Poll);
    if default_status != 0 { return default_status; }
    for row in rows {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let outside = if kind == LAG { offset > row } else { offset >= rows - row };
        var value = fallback;
        if !outside {
            let index = if kind == LAG { row - offset } else { row + offset };
            let selected = Read(accessor,index,0,meter,context,Poll);
            if selected.status != 0 { return selected.status; }
            value = selected.value;
            if !gs_cast::identical(input,value.descriptor) { return TYPE; }
            let status = gs_value::validate_metered(value,meter,context,Poll);
            if status != 0 { return status; }
        }
        let status = Emit(output,row,value,meter,context,Poll);
        if status != 0 { return status; }
    }
    return 0;
}
fn add_rows<A,C,Read,Poll>(accessor: A&, state: gs_aggregate::State&, start: i64, end: i64, storage: gs_aggregate::Storage,
                         meter: gs_work::Meter&, context: C&) -> i32 {
    for row in start..end {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let contribution = Read(accessor,row,0,meter,context,Poll);
        if contribution.status != 0 { return contribution.status; }
        let status = gs_aggregate::add_metered(state,contribution.value,contribution.filter,storage,meter,context,Poll);
        if status != 0 { return status; }
    }
    return 0;
}
// Whole: O(N) contributions and one finalization, O(1) numeric state.
// Prefix: O(N) contributions; RANGE finalizes once AFTER the complete peer,
// then emits that result for every peer. Never recomputes peers per output.
fn prefix_metered<A,O,C,Read,PeerAt,Emit,Poll>(accessor: A&, output: O&, rows: i64, kind: u8, input: gs_value::Type,
        frame: Frame, storage: gs_aggregate::Storage, limits: Limits, meter: gs_work::Meter&, context: C&) -> i32 {
    let initialized = gs_aggregate::initialize(kind,input);
    if initialized.status != 0 { return initialized.status; }
    var state = initialized.state;
    if frame.mode == WHOLE || (frame.mode == ROWS && frame.start.kind == UNBOUNDED_PRECEDING && frame.end.kind == UNBOUNDED_FOLLOWING) {
        if rows > limits.max_frame_rows { return LIMIT; }
        let added = add_rows(accessor,state,0,rows,storage,meter,context,Read,Poll);
        if added != 0 { return added; }
        let result = gs_aggregate::finish_metered(state,storage,meter,context,Poll);
        if result.status != 0 { return result.status; }
        for row in rows {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let status = Emit(output,row,result.value,meter,context,Poll);
            if status != 0 { return status; }
        }
        return 0;
    }
    var row: i64 = 0;
    var added_through: i64 = 0;
    var previous_dense: i64 = 0;
    while row < rows {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        var end = row + 1;
        if frame.mode == ROWS {
            end = endpoint(frame.end,row,rows,true);
        } else {
            let peer = PeerAt(accessor,row,meter,context,Poll);
            if peer.status != 0 { return peer.status; }
            if !peer_valid(peer,row,rows) || peer.start != row || peer.dense != previous_dense + 1 { return MISUSE; }
            previous_dense = peer.dense; end = peer.end;
        }
        if end > limits.max_frame_rows { return LIMIT; }
        let added = add_rows(accessor,state,added_through,end,storage,meter,context,Read,Poll);
        if added != 0 { return added; }
        added_through = end;
        let result = gs_aggregate::finish_metered(state,storage,meter,context,Poll);
        if result.status != 0 { return result.status; }
        let emit_end = if frame.mode == ROWS { row + 1 } else { end };
        while row < emit_end {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let status = Emit(output,row,result.value,meter,context,Poll);
            if status != 0 { return status; }
            row += 1;
        }
    }
    return 0;
}
// Exact bounded ROWS uses add/remove, O(N) contributions, O(1) numeric state.
fn exact_rows_metered<A,O,C,Read,Emit,Poll>(accessor: A&, output: O&, rows: i64, kind: u8, input: gs_value::Type,
        frame: Frame, limits: Limits, meter: gs_work::Meter&, context: C&) -> i32 {
    let initialized = gs_aggregate::initialize(kind,input);
    if initialized.status != 0 { return initialized.status; }
    var state = initialized.state;
    var low: i64 = 0; var high: i64 = 0;
    for row in rows {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let interval = rows_interval(frame,row,rows,limits);
        if interval.status != 0 { return interval.status; }
        while low < interval.start && low < high {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let contribution = Read(accessor,low,0,meter,context,Poll);
            if contribution.status != 0 { return contribution.status; }
            let status = gs_aggregate::remove_metered(state,contribution.value,contribution.filter,meter,context,Poll);
            if status != 0 { return status; }
            low += 1;
        }
        if high < interval.start { low = interval.start; high = interval.start; }
        let added = add_rows(accessor,state,high,interval.end,gs_aggregate::Storage {},meter,context,Read,Poll);
        if added != 0 { return added; }
        high = interval.end;
        let result = gs_aggregate::finish_metered(state,gs_aggregate::Storage {},meter,context,Poll);
        if result.status != 0 { return result.status; }
        let status = Emit(output,row,result.value,meter,context,Poll);
        if status != 0 { return status; }
    }
    return 0;
}
fn ring_index(head: i64, offset: i64, capacity: i64) -> i64 {
    return if offset >= capacity - head { offset - (capacity - head) } else { head + offset };
}
// Lemire-style monotone candidate deque: each ordinal enters/exits at most once,
// O(N) typed comparisons, O(frame candidates) caller storage, no retained values.
// Equal candidates replace earlier ordinals, so duplicate eviction is correct.
// https://arxiv.org/abs/cs/0610046 (streaming maximum/minimum filter).
fn extrema_rows_metered<A,O,C,Read,Emit,Poll>(accessor: A&, output: O&, rows: i64, kind: u8, input: gs_value::Type,
        frame: Frame, deque: i64[:], limits: Limits, meter: gs_work::Meter&, context: C&) -> i32 {
    var head: i64 = 0; var count: i64 = 0; var high: i64 = 0;
    for row in rows {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let interval = rows_interval(frame,row,rows,limits);
        if interval.status != 0 { return interval.status; }
        while count != 0 && deque[head] < interval.start {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            head = ring_index(head,1,deque.len); count -= 1;
        }
        if high < interval.start { high = interval.start; }
        while high < interval.end {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let candidate = Read(accessor,high,0,meter,context,Poll);
            if candidate.status != 0 { return candidate.status; }
            if candidate.filter > gs_equivalence::UNKNOWN { return MISUSE; }
            if candidate.filter == gs_equivalence::TRUE {
                if !gs_cast::identical(candidate.value.descriptor,input) { return TYPE; }
                if !candidate.value.is_null {
                    let valid = gs_value::validate_metered(candidate.value,meter,context,Poll);
                    if valid != 0 { return valid; }
                    while count != 0 {
                        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                        let last = ring_index(head,count - 1,deque.len);
                        let previous = Read(accessor,deque[last],1,meter,context,Poll);
                        if previous.status != 0 { return previous.status; }
                        let comparison = gs_equivalence::compare_metered(candidate.value,previous.value,meter,context,Poll);
                        if comparison.status != 0 { return comparison.status; }
                        let removes = if kind == gs_aggregate::MIN { comparison.order <= 0 } else { comparison.order >= 0 };
                        if !removes { break; }
                        count -= 1;
                    }
                    if count == deque.len { return LIMIT; }
                    deque[ring_index(head,count,deque.len)] = high; count += 1;
                }
            }
            high += 1;
        }
        var value = gs_value::Value { descriptor: input };
        if count != 0 {
            let selected = Read(accessor,deque[head],0,meter,context,Poll);
            if selected.status != 0 { return selected.status; }
            value = selected.value;
        }
        let status = Emit(output,row,value,meter,context,Poll);
        if status != 0 { return status; }
    }
    return 0;
}
// Floating sliding reference: recompute Neumaier from the complete clipped
// frame. No removal/subtraction. O(sum frame lengths), O(1) numeric state;
// work/frame limits bound the rescan and cancellation is checked every row.
fn rescan_metered<A,O,C,Read,Emit,Poll>(accessor: A&, output: O&, rows: i64, kind: u8, input: gs_value::Type,
        frame: Frame, storage: gs_aggregate::Storage, limits: Limits, meter: gs_work::Meter&, context: C&) -> i32 {
    for row in rows {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let interval = rows_interval(frame,row,rows,limits);
        if interval.status != 0 { return interval.status; }
        let initialized = gs_aggregate::initialize(kind,input);
        if initialized.status != 0 { return initialized.status; }
        var state = initialized.state;
        let added = add_rows(accessor,state,interval.start,interval.end,storage,meter,context,Read,Poll);
        if added != 0 { return added; }
        let result = gs_aggregate::finish_metered(state,storage,meter,context,Poll);
        if result.status != 0 { return result.status; }
        let status = Emit(output,row,result.value,meter,context,Poll);
        if status != 0 { return status; }
    }
    return 0;
}
fn aggregate_metered<A,O,C,Read,PeerAt,Emit,Poll>(accessor: A&, output: O&, rows: i64, kind: u8, input: gs_value::Type,
        frame: Frame, storage: gs_aggregate::Storage, deque: i64[:], limits: Limits,
        meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let row_status = valid_rows(rows,limits);
    if row_status != 0 { return row_status; }
    let frame_status = validate_frame(frame);
    if frame_status != 0 { return frame_status; }
    let initialized = gs_aggregate::initialize(kind,input);
    if initialized.status != 0 { return initialized.status; }
    if frame.mode != ROWS || frame.start.kind == UNBOUNDED_PRECEDING {
        return prefix_metered(accessor,output,rows,kind,input,frame,storage,limits,meter,context,Read,PeerAt,Emit,Poll);
    }
    if kind == gs_aggregate::MIN || kind == gs_aggregate::MAX {
        return extrema_rows_metered(accessor,output,rows,kind,input,frame,deque,limits,meter,context,Read,Emit,Poll);
    }
    if kind == gs_aggregate::COUNT_STAR || kind == gs_aggregate::COUNT || input.tag != gs_value::DOUBLE {
        return exact_rows_metered(accessor,output,rows,kind,input,frame,limits,meter,context,Read,Emit,Poll);
    }
    return rescan_metered(accessor,output,rows,kind,input,frame,storage,limits,meter,context,Read,Emit,Poll);
}
// Pure entry points use precisely the same callback/metered algorithms. Pure
// callbacks accept gs_work::Pure and the static uninterrupted poll function.
fn aggregate<A,O,Read,PeerAt,Emit>(accessor: A&, output: O&, rows: i64, kind: u8, input: gs_value::Type,
        frame: Frame, storage: gs_aggregate::Storage, deque: i64[:], limits: Limits) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return aggregate_metered(accessor,output,rows,kind,input,frame,storage,deque,limits,meter,context,Read,PeerAt,Emit,gs_work::uninterrupted);
}
fn ranking<A,O,PeerAt,Emit>(accessor: A&, output: O&, rows: i64, kind: u8, limits: Limits) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return ranking_metered(accessor,output,rows,kind,limits,meter,context,PeerAt,Emit,gs_work::uninterrupted);
}
fn offset<A,O,Read,Emit>(accessor: A&, output: O&, rows: i64, kind: u8, distance: i64,
        input: gs_value::Type, fallback: gs_value::Value, limits: Limits) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return offset_metered(accessor,output,rows,kind,distance,input,fallback,limits,meter,context,Read,Emit,gs_work::uninterrupted);
}
