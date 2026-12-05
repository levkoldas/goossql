import binary;
import goossql from "../../src";
import goossql.window;
import goossql.work;

const EMPTY_VALUES: gs_value::Value[0] = [];
const EMPTY_FILTERS: u8[0] = [];
const EMPTY_PEERS: gs_window::Peer[0] = [];
fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn real(value: f64) -> gs_value::Value { return gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DOUBLE }, is_null: false, real: value }; }
struct Source {
    values: const gs_value::Value[:] = EMPTY_VALUES, filters: const u8[:] = EMPTY_FILTERS, peers: const gs_window::Peer[:] = EMPTY_PEERS,
    reads: i64 = 0, peer_reads: i64 = 0, fail_at: i64 = -1,
    first: u8[32] = [0;32], second: u8[32] = [0;32]
}
// Deliberately evicts byte payloads on every same-slot seek. Window deque
// comparisons must use both independent slots, and Emit must own its output.
fn read<C,Poll>(source: Source&, row: i64, slot: i64, meter: gs_work::Meter&, context: C&) -> gs_window::Contribution {
    if !gs_work::spend(meter,context,1,Poll) { return gs_window::Contribution { status: meter.status }; }
    if row == source.fail_at { return gs_window::Contribution { status: 1013 }; }
    assert(row >= 0 && row < source.values.len && slot >= 0 && slot <= 1);
    source.reads += 1;
    var value = source.values[row];
    if !value.is_null && (value.descriptor.tag == gs_value::TEXT || value.descriptor.tag == gs_value::BLOB) {
        let destination = if slot == 0 { source.first[..] } else { source.second[..] };
        assert(value.bytes.len <= destination.len);
        for i in value.bytes.len {
            if !gs_work::spend(meter,context,1,Poll) { return gs_window::Contribution { status: meter.status }; }
            destination[i] = value.bytes[i];
        }
        value.bytes = destination[..value.bytes.len];
    }
    return gs_window::Contribution { value: value, filter: if source.filters.len == 0 { 1 as u8 } else { source.filters[row] } };
}
fn peer<C,Poll>(source: Source&, row: i64, meter: gs_work::Meter&, context: C&) -> gs_window::Peer {
    if !gs_work::spend(meter,context,1,Poll) { return gs_window::Peer { status: meter.status }; }
    source.peer_reads += 1;
    if source.peers.len == 0 { return gs_window::Peer { start: 0, end: source.values.len }; }
    return source.peers[row];
}
struct Results { values: gs_value::Value[16] = [gs_value::Value {};16], bytes: u8[512] = [0;512], used: i64 = 0, written: i64 = 0 }
fn emit<C,Poll>(output: Results&, row: i64, value: gs_value::Value, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    assert(row == output.written && row < output.values.len);
    var owned = gs_value::Value { descriptor: value.descriptor, is_null: value.is_null,
        integer: value.integer, real: value.real };
    if !value.is_null && (value.descriptor.tag == gs_value::TEXT || value.descriptor.tag == gs_value::BLOB) {
        assert(value.bytes.len <= output.bytes.len - output.used);
        for i in value.bytes.len {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            output.bytes[output.used + i] = value.bytes[i];
        }
        owned.bytes = output.bytes[output.used..output.used + value.bytes.len]; output.used += value.bytes.len;
    }
    output.values[row] = owned; output.written += 1; return 0;
}
fn rows(start: u8, start_offset: i64, end: u8, end_offset: i64) -> gs_window::Frame {
    return gs_window::Frame { mode: gs_window::ROWS,
        start: gs_window::Bound { kind: start, offset: start_offset }, end: gs_window::Bound { kind: end, offset: end_offset } };
}
fn run(source: Source&, output: Results&, kind: u8, input: gs_value::Type, frame: gs_window::Frame, deque: i64[:]) -> i32 {
    var first: u8[32] = [0;32]; var second: u8[32] = [0;32];
    return gs_window::aggregate(source,output,source.values.len,kind,input,frame,
        gs_aggregate::Storage { first: first[..], second: second[..] },deque,gs_window::Limits {},read,peer,emit);
}
fn expect(output: const Results&, values: const i64[:]) {
    assert(output.written == values.len);
    for i in values.len { assert(!output.values[i].is_null && output.values[i].integer == values[i]); }
}
fn peer_complete_and_ranks() {
    let values = [integer(1),integer(2),integer(3),integer(4)];
    let peers = [gs_window::Peer { start: 0, end: 2, dense: 1 },gs_window::Peer { start: 0, end: 2, dense: 1 },
        gs_window::Peer { start: 2, end: 4, dense: 2 },gs_window::Peer { start: 2, end: 4, dense: 2 }];
    var source = Source { values: values, peers: peers }; var output = Results {}; var deque: i64[4] = [0;4];
    assert(run(source,output,gs_aggregate::SUM,gs_value::Type {},gs_window::Frame {},deque) == 0);
    let expected: i64[4] = [3,3,10,10]; expect(output,expected);
    assert(source.reads == 4 && source.peer_reads == 2);
    output = Results {}; source.reads = 0; source.peer_reads = 0;
    assert(run(source,output,gs_aggregate::SUM,gs_value::Type {},gs_window::Frame { mode: gs_window::WHOLE },deque) == 0);
    let total: i64[4] = [10,10,10,10]; expect(output,total); assert(source.reads == 4 && source.peer_reads == 0);
    output = Results {}; source.reads = 0;
    assert(run(source,output,gs_aggregate::SUM,gs_value::Type {},rows(gs_window::UNBOUNDED_PRECEDING,0,gs_window::UNBOUNDED_FOLLOWING,0),deque) == 0);
    expect(output,total); assert(source.reads == 4);
    output = Results {}; source.peer_reads = 0;
    assert(gs_window::ranking(source,output,4,gs_window::RANK,gs_window::Limits {},peer,emit) == 0);
    let ranks: i64[4] = [1,1,3,3]; expect(output,ranks); assert(source.peer_reads == 2);
    output = Results {}; source.peer_reads = 0;
    assert(gs_window::ranking(source,output,4,gs_window::DENSE_RANK,gs_window::Limits {},peer,emit) == 0);
    let dense: i64[4] = [1,1,2,2]; expect(output,dense); assert(source.peer_reads == 2);
    output = Results {}; source.peer_reads = 0;
    assert(gs_window::ranking(source,output,4,gs_window::ROW_NUMBER,gs_window::Limits {},peer,emit) == 0);
    let positions: i64[4] = [1,2,3,4]; expect(output,positions); assert(source.peer_reads == 0);
}
fn clipped_empty_exact() {
    let values = [integer(1),integer(2),integer(3),integer(4)];
    var source = Source { values: values }; var output = Results {}; var deque: i64[4] = [0;4];
    let frame = rows(gs_window::PRECEDING,1,gs_window::FOLLOWING,1);
    assert(run(source,output,gs_aggregate::SUM,gs_value::Type {},frame,deque) == 0);
    let sums: i64[4] = [3,6,9,7]; expect(output,sums);
    output = Results {};
    assert(run(source,output,gs_aggregate::AVG,gs_value::Type {},frame,deque) == 0);
    let means: f64[4] = [1.5,2.0,3.0,3.5];
    for i in 4 { assert(!output.values[i].is_null && output.values[i].real == means[i]); }
    output = Results {};
    let empty = rows(gs_window::PRECEDING,1,gs_window::PRECEDING,2);
    assert(run(source,output,gs_aggregate::COUNT_STAR,gs_value::Type {},empty,deque) == 0);
    let zero: i64[4] = [0;4]; expect(output,zero);
    output = Results {};
    assert(run(source,output,gs_aggregate::SUM,gs_value::Type {},empty,deque) == 0);
    for i in 4 { assert(output.values[i].is_null && output.values[i].descriptor.tag == gs_value::BIGINT); }
    let maximum: i64 = 9223372036854775807;
    let high_values = [integer(maximum),integer(maximum),integer(-maximum)];
    source = Source { values: high_values }; output = Results {};
    assert(run(source,output,gs_aggregate::SUM,gs_value::Type {},rows(gs_window::CURRENT,0,gs_window::CURRENT,0),deque) == 0);
    let high_expected: i64[3] = [maximum,maximum,-maximum]; expect(output,high_expected);
    let filters: u8[4] = [1,0,2,1];
    source = Source { values: values, filters: filters }; output = Results {};
    assert(run(source,output,gs_aggregate::SUM,gs_value::Type {},frame,deque) == 0);
    let filtered: i64[4] = [1,1,4,4]; expect(output,filtered);
    let nil_values = [integer(1),gs_value::Value {},integer(3),gs_value::Value {}];
    source = Source { values: nil_values }; output = Results {};
    assert(run(source,output,gs_aggregate::COUNT,gs_value::Type {},frame,deque) == 0);
    let counts: i64[4] = [1,2,1,1]; expect(output,counts);
    output = Results {};
    assert(run(source,output,gs_aggregate::COUNT_STAR,gs_value::Type {},frame,deque) == 0);
    let star: i64[4] = [2,3,3,2]; expect(output,star);
    let decimal_type = gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: 2 };
    let decimals = [gs_value::Value { descriptor: decimal_type, is_null: false, integer: -1 },
        gs_value::Value { descriptor: decimal_type, is_null: false, integer: -2 },
        gs_value::Value { descriptor: decimal_type, is_null: false, integer: -3 },
        gs_value::Value { descriptor: decimal_type, is_null: false, integer: -4 }];
    source = Source { values: decimals }; output = Results {};
    assert(run(source,output,gs_aggregate::AVG,decimal_type,rows(gs_window::PRECEDING,1,gs_window::CURRENT,0),deque) == 0);
    let rounded: i64[4] = [-1,-2,-2,-4]; expect(output,rounded);
    for i in 4 { assert(gs_cast::identical(output.values[i].descriptor,decimal_type)); }
}
fn deque_duplicates_and_bytes() {
    let values = [integer(2),integer(2),integer(3),integer(1),integer(1),integer(4)];
    var source = Source { values: values }; var output = Results {}; var deque: i64[3] = [0;3];
    let frame = rows(gs_window::PRECEDING,2,gs_window::CURRENT,0);
    assert(run(source,output,gs_aggregate::MIN,gs_value::Type {},frame,deque) == 0);
    let minima: i64[6] = [2,2,2,1,1,1]; expect(output,minima);
    output = Results {};
    assert(run(source,output,gs_aggregate::MAX,gs_value::Type {},frame,deque) == 0);
    let maxima: i64[6] = [2,2,3,3,3,4]; expect(output,maxima);
    let increasing = [integer(1),integer(2),integer(3),integer(4)];
    source = Source { values: increasing }; output = Results {};
    assert(run(source,output,gs_aggregate::MIN,gs_value::Type {},frame,deque[..1]) == 1011);
    assert(output.written == 1);
    let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let strings = [gs_value::Value { descriptor: text, is_null: false, bytes: "bb" },
        gs_value::Value { descriptor: text, is_null: false, bytes: "aa" },
        gs_value::Value { descriptor: text, is_null: false, bytes: "cc" },
        gs_value::Value { descriptor: text, is_null: false, bytes: "dd" }];
    source = Source { values: strings }; output = Results {};
    assert(run(source,output,gs_aggregate::MIN,text,rows(gs_window::PRECEDING,1,gs_window::CURRENT,0),deque) == 0);
    assert(output.values[0].bytes == "bb" && output.values[1].bytes == "aa" && output.values[2].bytes == "aa" && output.values[3].bytes == "cc");
    output = Results {};
    assert(run(source,output,gs_aggregate::MAX,text,gs_window::Frame { mode: gs_window::WHOLE },deque) == 0);
    for i in 4 { assert(output.values[i].bytes == "dd"); }
}
fn offsets_and_boundaries() {
    let values = [integer(10),integer(20),integer(30)]; var source = Source { values: values }; var output = Results {};
    assert(gs_window::offset(source,output,3,gs_window::LAG,1,gs_value::Type {},integer(-1),gs_window::Limits {},read,emit) == 0);
    let lag: i64[3] = [-1,10,20]; expect(output,lag);
    output = Results {};
    assert(gs_window::offset(source,output,3,gs_window::LEAD,1,gs_value::Type {},integer(-1),gs_window::Limits {},read,emit) == 0);
    let lead: i64[3] = [20,30,-1]; expect(output,lead);
    output = Results {};
    assert(gs_window::offset(source,output,3,gs_window::LAG,0,gs_value::Type {},gs_value::Value {},gs_window::Limits {},read,emit) == 0);
    let identity: i64[3] = [10,20,30]; expect(output,identity);
    let kinds: u8[2] = [gs_window::LAG,gs_window::LEAD];
    for kind in kinds {
        output = Results {};
        assert(gs_window::offset(source,output,3,kind,9223372036854775807,gs_value::Type {},integer(-1),gs_window::Limits {},read,emit) == 0);
        let fallback: i64[3] = [-1;3]; expect(output,fallback);
        output = Results {};
        assert(gs_window::offset(source,output,3,kind,-1,gs_value::Type {},integer(-1),gs_window::Limits {},read,emit) == 1005 && output.written == 0);
    }
    let last: i64 = 9223372036854775806;
    let frame = rows(gs_window::FOLLOWING,9223372036854775807,gs_window::UNBOUNDED_FOLLOWING,0);
    let clipped = gs_window::rows_interval(frame,last,9223372036854775807,gs_window::Limits {});
    assert(clipped.status == 0 && clipped.start == 9223372036854775807 && clipped.end == clipped.start);
    assert(gs_window::rows_interval(rows(gs_window::UNBOUNDED_PRECEDING,0,gs_window::PRECEDING,9223372036854775807),0,3,gs_window::Limits {}).end == 0);
    assert(gs_window::validate_frame(rows(gs_window::CURRENT,0,gs_window::PRECEDING,0)) == 1004);
    assert(gs_window::validate_frame(rows(gs_window::PRECEDING,-1,gs_window::CURRENT,0)) == 1005);
}
struct Script { calls: i64 = 0, stop: i64 = 2, status: i32 = 1010 }
fn poll(script: Script&) -> i32 { script.calls += 1; return if script.calls == script.stop { script.status } else { 0 }; }
fn floating_limits_and_errors() {
    let values = [real(1e16),real(1.0),real(-1e16),real(3.0)];
    var source = Source { values: values }; var output = Results {}; var deque: i64[3] = [0;3];
    let frame = rows(gs_window::PRECEDING,2,gs_window::CURRENT,0);
    assert(run(source,output,gs_aggregate::SUM,real(0.0).descriptor,frame,deque) == 0);
    assert(output.values[2].real == 1.0 && output.values[3].real == -9999999999999996.0);
    assert(source.reads == 9); // 1+2+3+3, not subtractive floating state.
    output = Results {}; source.reads = 0;
    var meter = gs_work::Meter { remaining: 1000000, interval: 1 }; var script = Script {};
    assert(gs_window::aggregate_metered(source,output,4,gs_aggregate::SUM,real(0.0).descriptor,frame,gs_aggregate::Storage {},deque,
        gs_window::Limits {},meter,script,read,peer,emit,poll) == 1010);
    assert(script.calls == 2 && output.written == 0);
    output = Results {}; var pure = gs_work::Pure {};
    meter = gs_work::Meter { remaining: 100 };
    assert(gs_window::aggregate_metered(source,output,4,gs_aggregate::SUM,real(0.0).descriptor,frame,gs_aggregate::Storage {},deque,
        gs_window::Limits {},meter,pure,read,peer,emit,gs_work::uninterrupted) == 1011);
    output = Results {}; meter = gs_work::unlimited();
    assert(gs_window::aggregate_metered(source,output,4,gs_aggregate::SUM,real(0.0).descriptor,frame,gs_aggregate::Storage {},deque,
        gs_window::Limits { max_frame_rows: 1 },meter,pure,read,peer,emit,gs_work::uninterrupted) == 1011 && output.written == 1);
    source.fail_at = 0; output = Results {};
    assert(run(source,output,gs_aggregate::SUM,real(0.0).descriptor,frame,deque) == 1013 && output.written == 0);
}
// Independent small-coordinate reference exercises every legal ROWS category
// and both offset directions, including frames clipped wholly off either end.
fn reference_endpoint(kind: u8, offset: i64, row: i64, end: bool) -> i64 {
    var position = row;
    if kind == gs_window::UNBOUNDED_PRECEDING { position = -100; }
    else if kind == gs_window::UNBOUNDED_FOLLOWING { position = 100; }
    else if kind == gs_window::PRECEDING { position -= offset; }
    else if kind == gs_window::FOLLOWING { position += offset; }
    if end { position += 1; }
    return if position < 0 { 0 } else if position > 4 { 4 } else { position };
}
fn all_rows_endpoints() {
    let values = [integer(-1),integer(2),integer(2),integer(-4)];
    let kinds: u8[6] = [gs_aggregate::COUNT_STAR,gs_aggregate::COUNT,gs_aggregate::SUM,gs_aggregate::AVG,gs_aggregate::MIN,gs_aggregate::MAX];
    var source = Source { values: values }; var output = Results {}; var deque: i64[4] = [0;4];
    for start_kind in 1..5 {
        for end_kind in 2..6 {
            if start_kind <= end_kind {
                for start_offset in 6 {
                    for end_offset in 6 {
                        let start = start_kind as u8; let end = end_kind as u8;
                        let before = if start == gs_window::PRECEDING || start == gs_window::FOLLOWING { start_offset } else { 0 };
                        let after = if end == gs_window::PRECEDING || end == gs_window::FOLLOWING { end_offset } else { 0 };
                        let frame = rows(start,before,end,after);
                        for kind in kinds {
                            output = Results {};
                            // An unbounded start never needs a deque, even when
                            // the inclusive end trails or leads the output row.
                            let scratch = if start == gs_window::UNBOUNDED_PRECEDING { deque[..0] } else { deque[..] };
                            assert(run(source,output,kind,gs_value::Type {},frame,scratch) == 0 && output.written == 4);
                            for row in 4 {
                                let low = reference_endpoint(start,before,row,false);
                                let high = reference_endpoint(end,after,row,true);
                                let count = if high > low { high - low } else { 0 };
                                let actual = output.values[row];
                                if kind == gs_aggregate::COUNT_STAR || kind == gs_aggregate::COUNT {
                                    assert(!actual.is_null && actual.integer == count);
                                } else if count == 0 { assert(actual.is_null); }
                                else {
                                    var sum: i64 = 0; var minimum: i64 = 100; var maximum: i64 = -100;
                                    for index in low..high {
                                        let value = values[index].integer; sum += value;
                                        if value < minimum { minimum = value; }
                                        if value > maximum { maximum = value; }
                                    }
                                    assert(!actual.is_null);
                                    if kind == gs_aggregate::SUM { assert(actual.integer == sum); }
                                    else if kind == gs_aggregate::AVG { assert(actual.real == sum as f64 / count as f64); }
                                    else if kind == gs_aggregate::MIN { assert(actual.integer == minimum); }
                                    else { assert(actual.integer == maximum); }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
fn main() { peer_complete_and_ranks(); clipped_empty_exact(); deque_duplicates_and_bytes(); offsets_and_boundaries(); floating_limits_and_errors(); all_rows_endpoints(); }
