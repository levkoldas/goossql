import goossql from "../../src";
import goossql.query_order;
import goossql.equivalence;
import goossql.work;
namespace gs_query_order_fixture;

const TYPES: gs_value::Type[2] = [gs_value::Type {},gs_value::Type { tag: gs_value::TEXT, collation: 1 }];
const KEYS: gs_query_order::Key[2] = [gs_query_order::Key { descending: true, nulls_first: true },gs_query_order::Key { column: 1 }];
const EMPTY_ROWS: gs_query_order::Row[0] = [];
const EMPTY_KEYS: gs_query_order::Key[0] = [];
const COLUMNS: i64[2] = [0,1];
const INTEGER_COLUMN: i64[1] = [0];
const EMPTY_COLUMNS: i64[0] = [];

// Actual canonical row encoding, not encoded-byte surrogates or comparison mocks.
fn encode(integer: i64, nil: bool, text: const u8[:], sequence: u64, storage: u8[:]) -> gs_query_order::Row {
    let values: gs_value::Value[2] = [gs_value::Value { is_null: nil, integer: integer },
        gs_value::Value { descriptor: TYPES[1], is_null: false, bytes: text }];
    let size = gs_value::row_size(values);
    assert(size.status == 0 && size.bytes <= storage.len);
    assert(gs_value::encode_row(values,storage[..size.bytes]) == 0);
    return gs_query_order::Row { bytes: storage[..size.bytes], sequence: sequence };
}
struct Source {
    first: const gs_query_order::Row[:] = EMPTY_ROWS,
    second: const gs_query_order::Row[:] = EMPTY_ROWS,
    positions: i64[3] = [0;3], fail_run: i64 = -1, fail_at: i64 = -1
}
struct Results { sequences: u64[16] = [0;16], written: i64 = 0, fail_at: i64 = -1 }
fn read<C,Poll>(source: Source&, run: i64, meter: gs_work::Meter&, context: C&) -> gs_query_order::Next {
    if !gs_work::spend(meter,context,1,Poll) { return gs_query_order::Next { status: meter.status }; }
    assert(run >= 0 && run < 3);
    let index = source.positions[run];
    if run == source.fail_run && index == source.fail_at { return gs_query_order::Next { status: 1013 }; }
    let rows = if run == 0 { source.first } else if run == 1 { source.second } else { EMPTY_ROWS[..] };
    if index == rows.len { return gs_query_order::Next { end: true }; }
    source.positions[run] += 1;
    return gs_query_order::Next { row: rows[index] };
}
fn emit<C,Poll>(output: Results&, row: gs_query_order::Row, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    if output.written == output.fail_at { return 1009; }
    assert(output.written < output.sequences.len);
    output.sequences[output.written] = row.sequence; output.written += 1;
    return 0;
}
struct Interrupt { calls: i64 = 0, stop: i64 = 1 }
fn interrupted(context: Interrupt&) -> i32 {
    context.calls += 1;
    return if context.calls == context.stop { 1010 } else { 0 };
}
fn exercise() {
    var bytes: u8[384] = [0;384];
    let nil = encode(0,true,"n",0,bytes[..64]);
    let negative = encode(-9,false,"z",1,bytes[64..128]);
    let b = encode(2,false,"b",2,bytes[128..192]);
    let a = encode(2,false,"a",3,bytes[192..256]);
    let duplicate = encode(2,false,"a",4,bytes[256..320]);
    let high = encode(7,false,"a\0λ",5,bytes[320..]);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let null_first = gs_query_order::compare(nil.bytes,high.bytes,TYPES,KEYS,0,5,meter,context,gs_work::uninterrupted);
    assert(null_first.status == 0 && null_first.order == -1);
    let null_last: gs_query_order::Key[1] = [gs_query_order::Key { descending: true, nulls_first: false }];
    let last = gs_query_order::compare(nil.bytes,high.bytes,TYPES,null_last,0,5,meter,context,gs_work::uninterrupted);
    assert(last.status == 0 && last.order == 1);
    let signed_order = gs_query_order::compare(negative.bytes,high.bytes,TYPES,KEYS,1,5,meter,context,gs_work::uninterrupted);
    assert(signed_order.status == 0 && signed_order.order == 1);
    let tie = gs_query_order::compare(a.bytes,duplicate.bytes,TYPES,KEYS,3,4,meter,context,gs_work::uninterrupted);
    assert(tie.status == 0 && tie.order == -1);
    assert(gs_query_order::compare(a.bytes,duplicate.bytes,TYPES,KEYS,4,3,meter,context,gs_work::uninterrupted).order == 1);
    assert(gs_query_order::compare(a.bytes,duplicate.bytes,TYPES,KEYS,3,3,meter,context,gs_work::uninterrupted).order == 0);
    assert(gs_query_order::compare(high.bytes,negative.bytes,TYPES,EMPTY_KEYS,8,9,meter,context,gs_work::uninterrupted).order == -1);
    assert(gs_query_order::compare(high.bytes,negative.bytes,TYPES,EMPTY_KEYS,18446744073709551615,0,meter,context,gs_work::uninterrupted).order == 1);
    assert(gs_query_order::equal_all(a.bytes,duplicate.bytes,TYPES,meter,context,gs_work::uninterrupted).truth == gs_equivalence::TRUE);
    assert(gs_query_order::equal_all(a.bytes,b.bytes,TYPES,meter,context,gs_work::uninterrupted).truth == gs_equivalence::FALSE);
    assert(gs_query_order::equal_all(nil.bytes,nil.bytes,TYPES,meter,context,gs_work::uninterrupted).truth == gs_equivalence::TRUE);
    assert(gs_query_order::match_keys(nil.bytes,nil.bytes,TYPES,TYPES,COLUMNS,COLUMNS,gs_equivalence::PREDICATE,meter,context,gs_work::uninterrupted).truth == gs_equivalence::UNKNOWN);
    assert(gs_query_order::match_keys(nil.bytes,nil.bytes,TYPES,TYPES,COLUMNS,COLUMNS,gs_equivalence::GROUPING,meter,context,gs_work::uninterrupted).truth == gs_equivalence::TRUE);
    assert(gs_query_order::match_keys(nil.bytes,nil.bytes,TYPES,TYPES,COLUMNS,COLUMNS,gs_equivalence::UNIQUE,meter,context,gs_work::uninterrupted).truth == gs_equivalence::FALSE);
    assert(gs_query_order::match_keys(nil.bytes,negative.bytes,TYPES,TYPES,COLUMNS,COLUMNS,gs_equivalence::PREDICATE,meter,context,gs_work::uninterrupted).truth == gs_equivalence::FALSE);
    var scratch: gs_value::Value[2] = [gs_value::Value {};2];
    let ha = gs_query_order::hash(a.bytes,TYPES,COLUMNS,scratch,1,2,meter,context,gs_work::uninterrupted);
    let hd = gs_query_order::hash(duplicate.bytes,TYPES,COLUMNS,scratch,1,2,meter,context,gs_work::uninterrupted);
    assert(ha.status == 0 && hd.status == 0 && ha.value == hd.value && !ha.has_null);
    let hn = gs_query_order::hash(nil.bytes,TYPES,COLUMNS,scratch,1,2,meter,context,gs_work::uninterrupted);
    assert(hn.status == 0 && hn.has_null);
    let empty = gs_query_order::hash(a.bytes,TYPES,EMPTY_COLUMNS,scratch,1,2,meter,context,gs_work::uninterrupted);
    let empty_values: gs_value::Value[0] = [];
    let expected_empty = gs_equivalence::hash_row_metered(empty_values,1,2,meter,context,gs_work::uninterrupted);
    assert(empty.status == 0 && empty.value == expected_empty.value);
    var rows: gs_query_order::Row[6] = [duplicate,negative,nil,high,a,b];
    assert(gs_query_order::sort(rows,TYPES,KEYS,meter,context,gs_work::uninterrupted) == 0);
    let expected: u64[6] = [0,5,3,4,2,1];
    for i in rows.len { assert(rows[i].sequence == expected[i]); }
    // Equal keys deliberately cross run boundaries. Both duplicates survive,
    // with original sequence rather than run number deciding their order.
    let first: gs_query_order::Row[3] = [nil,duplicate,negative];
    let second: gs_query_order::Row[3] = [high,a,b];
    var source = Source { first: first, second: second }; var output = Results {};
    var heap: gs_query_order::Head[3] = [gs_query_order::Head {};3];
    assert(gs_query_order::merge(source,output,3,heap,TYPES,KEYS,meter,context,read,emit,gs_work::uninterrupted) == 0);
    assert(output.written == 6);
    for i in 6 { assert(output.sequences[i] == expected[i]); }
    source = Source {}; output = Results {};
    assert(gs_query_order::merge(source,output,0,heap,TYPES,KEYS,meter,context,read,emit,gs_work::uninterrupted) == 0 && output.written == 0);
    source = Source { first: first, second: second, fail_run: 1, fail_at: 1 }; output = Results {};
    assert(gs_query_order::merge(source,output,2,heap,TYPES,KEYS,meter,context,read,emit,gs_work::uninterrupted) == 1013);
    source = Source { first: first, second: second }; output = Results { fail_at: 2 };
    assert(gs_query_order::merge(source,output,2,heap,TYPES,KEYS,meter,context,read,emit,gs_work::uninterrupted) == 1009 && output.written == 2);
    let bad_key: gs_query_order::Key[1] = [gs_query_order::Key { column: 2 }];
    assert(gs_query_order::compare(a.bytes,a.bytes,TYPES,bad_key,0,0,meter,context,gs_work::uninterrupted).status == gs_query_order::MISUSE);
    assert(gs_query_order::compare(a.bytes[..8],a.bytes,TYPES,KEYS,0,0,meter,context,gs_work::uninterrupted).status == gs_value::CORRUPT);
    assert(gs_query_order::hash(a.bytes,TYPES,COLUMNS,scratch[..1],1,2,meter,context,gs_work::uninterrupted).status == gs_query_order::MISUSE);
    assert(gs_query_order::match_keys(a.bytes,a.bytes,TYPES,TYPES,COLUMNS,INTEGER_COLUMN,gs_equivalence::GROUPING,meter,context,gs_work::uninterrupted).status == gs_query_order::MISUSE);
    assert(gs_query_order::merge(source,output,65,heap,TYPES,KEYS,meter,context,read,emit,gs_work::uninterrupted) == gs_query_order::MISUSE);
    meter = gs_work::Meter { remaining: 0 };
    assert(gs_query_order::sort(rows,TYPES,KEYS,meter,context,gs_work::uninterrupted) == 1011);
    meter = gs_work::unlimited(); var interrupt = Interrupt {};
    assert(gs_query_order::sort(rows,TYPES,KEYS,meter,interrupt,interrupted) == 1010 && interrupt.calls == 1);
    meter = gs_work::unlimited(); interrupt = Interrupt {};
    assert(gs_query_order::hash(a.bytes,TYPES,COLUMNS,scratch,1,2,meter,interrupt,interrupted).status == 1010);
    meter = gs_work::unlimited(); interrupt = Interrupt {};
    assert(gs_query_order::merge(source,output,2,heap,TYPES,KEYS,meter,interrupt,read,emit,interrupted) == 1010);
}
fn normalized_decimal() {
    let left_type: gs_value::Type[1] = [gs_value::Type { tag: gs_value::DECIMAL, precision: 3, scale: 1 }];
    let right_type: gs_value::Type[1] = [gs_value::Type { tag: gs_value::DECIMAL, precision: 4, scale: 2 }];
    let left: gs_value::Value[1] = [gs_value::Value { descriptor: left_type[0], is_null: false, integer: 12 }];
    let right: gs_value::Value[1] = [gs_value::Value { descriptor: right_type[0], is_null: false, integer: 120 }];
    var a: u8[25] = [0;25]; var b: u8[25] = [0;25];
    assert(gs_value::encode_row(left,a) == 0 && gs_value::encode_row(right,b) == 0);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let equal = gs_query_order::match_keys(a,b,left_type,right_type,INTEGER_COLUMN,INTEGER_COLUMN,gs_equivalence::PREDICATE,meter,context,gs_work::uninterrupted);
    assert(equal.status == 0 && equal.truth == gs_equivalence::TRUE);
    var scratch: gs_value::Value[1] = [gs_value::Value {}];
    let ha = gs_query_order::hash(a,left_type,INTEGER_COLUMN,scratch,1,2,meter,context,gs_work::uninterrupted);
    let hb = gs_query_order::hash(b,right_type,INTEGER_COLUMN,scratch,1,2,meter,context,gs_work::uninterrupted);
    assert(ha.status == 0 && hb.status == 0 && ha.value == hb.value);
}
// A legal physical row exceeds the visible SQL schema limit when hidden keys
// are appended. Exercise wide schema, key, projection and hash scratch slices.
fn physical_schema() {
    var types: gs_value::Type[1025] = [gs_value::Type {};1025];
    var values: gs_value::Value[1025] = [gs_value::Value {};1025];
    var columns: i64[1025] = [0;1025];
    var keys: gs_query_order::Key[1025] = [gs_query_order::Key {};1025];
    for i in columns.len { columns[i] = i; keys[i] = gs_query_order::Key { column: i }; }
    values[1024] = gs_value::Value { is_null: false, integer: 1 };
    var left: u8[4249] = [0;4249]; var right: u8[4249] = [0;4249];
    assert(gs_value::encode_row(values,left) == 0);
    values[1024].integer = 2;
    assert(gs_value::encode_row(values,right) == 0);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let order = gs_query_order::compare(left,right,types,keys,0,1,meter,context,gs_work::uninterrupted);
    assert(order.status == 0 && order.order == -1);
    let grouped = gs_query_order::equal_all(left,left,types,meter,context,gs_work::uninterrupted);
    assert(grouped.status == 0 && grouped.truth == gs_equivalence::TRUE);
    let matched = gs_query_order::match_keys(left,left,types,types,columns,columns,gs_equivalence::GROUPING,meter,context,gs_work::uninterrupted);
    assert(matched.status == 0 && matched.truth == gs_equivalence::TRUE);
    var scratch: gs_value::Value[1025] = [gs_value::Value {};1025];
    let hashed = gs_query_order::hash(right,types,columns,scratch,1,2,meter,context,gs_work::uninterrupted);
    let expected = gs_equivalence::hash_row_metered(values,1,2,meter,context,gs_work::uninterrupted);
    assert(hashed.status == 0 && expected.status == 0 && hashed.value == expected.value && hashed.has_null);
    var rows: gs_query_order::Row[2] = [gs_query_order::Row { bytes: right, sequence: 1 },gs_query_order::Row { bytes: left, sequence: 0 }];
    assert(gs_query_order::sort(rows,types,keys,meter,context,gs_work::uninterrupted) == 0 && rows[0].sequence == 0);
    meter = gs_work::unlimited(); var interrupt = Interrupt { stop: 2 };
    assert(gs_query_order::compare(left,right,types,keys,0,1,meter,interrupt,interrupted).status == 1010 && interrupt.calls == 2);
}
fn run() { exercise(); normalized_decimal(); physical_schema(); }
