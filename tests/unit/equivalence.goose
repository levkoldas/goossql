import binary;
import goossql from "../../src";
import goossql.equivalence;
import goossql.work;

struct Script { polls: u64 = 0, stop: u64 = 2, status: i32 = 1010 }
fn poll(script: Script&) -> i32 {
    script.polls += 1;
    return if script.polls == script.stop { script.status } else { 0 };
}
fn cancellation() {
    let input: u8[8192] = [97;8192];
    let blob = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: input };
    let text = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: input };
    var meter = gs_work::Meter { remaining: 100000 };
    var script = Script {};
    assert(gs_equivalence::compare_metered(blob,blob,meter,script,poll).status == 1010);
    assert(script.polls == 2 && meter.remaining < 100000 && meter.remaining >= 98976);
    assert(gs_equivalence::equal_metered(blob,blob,gs_equivalence::GROUPING,meter,script,poll).status == 1010);
    assert(script.polls == 2);
    meter = gs_work::Meter { remaining: 100000 }; script = Script {};
    assert(gs_equivalence::compare_metered(text,text,meter,script,poll).status == 1010);
    let row: gs_value::Value[1] = [blob];
    let policies: gs_equivalence::SortOrder[1] = [gs_equivalence::SortOrder {}];
    meter = gs_work::Meter { remaining: 100000 }; script = Script {};
    assert(gs_equivalence::equal_row_metered(row,row,gs_equivalence::GROUPING,meter,script,poll).status == 1010);
    meter = gs_work::Meter { remaining: 100000 }; script = Script {};
    assert(gs_equivalence::order_row_metered(row,row,policies,meter,script,poll).status == 1010);
    meter = gs_work::Meter { remaining: 100000 }; script = Script {};
    assert(gs_equivalence::hash_row_metered(row,1,2,meter,script,poll).status == 1010);
    meter = gs_work::Meter { remaining: 100000 }; script = Script { status: 1012 };
    assert(gs_equivalence::hash_row_metered(row,1,2,meter,script,poll).status == 1012);
    meter = gs_work::Meter { remaining: 100000 }; script = Script { stop: 1000 };
    let hash = gs_equivalence::hash_row_metered(row,1,2,meter,script,poll);
    var remaining: u64 = 100000;
    assert(hash.status == 0 && hash.value == gs_equivalence::hash_row(row,1,2,remaining).value);
    assert(meter.remaining == remaining);
    meter = gs_work::Meter { remaining: 1023 }; script = Script { stop: 1000 };
    assert(gs_equivalence::compare_metered(blob,blob,meter,script,poll).status == 1011 && meter.remaining == 0);
}

fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn decimal(value: i64, precision: u8, scale: u8) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DECIMAL, precision: precision, scale: scale }, is_null: false, integer: value };
}
fn hashed(value: gs_value::Value) -> gs_equivalence::HashResult {
    let values: gs_value::Value[1] = [value]; var work: u64 = 100000000;
    return gs_equivalence::hash_row(values,0x0706050403020100,0x0f0e0d0c0b0a0908,work);
}
fn scalar_modes() {
    let nil = gs_value::Value {};
    let seven = integer(7);
    assert(gs_equivalence::equal(nil,nil,gs_equivalence::PREDICATE).truth == gs_equivalence::UNKNOWN);
    assert(gs_equivalence::equal(nil,nil,gs_equivalence::GROUPING).truth == gs_equivalence::TRUE);
    assert(gs_equivalence::equal(nil,nil,gs_equivalence::UNIQUE).truth == gs_equivalence::FALSE);
    assert(gs_equivalence::equal(nil,seven,gs_equivalence::PREDICATE).truth == gs_equivalence::UNKNOWN);
    assert(gs_equivalence::equal(nil,seven,gs_equivalence::GROUPING).truth == gs_equivalence::FALSE);
    assert(gs_equivalence::equal(seven,seven,gs_equivalence::UNIQUE).truth == gs_equivalence::TRUE);
    assert(gs_equivalence::equal(seven,seven,0).status == gs_equivalence::MISUSE);
    let truth = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, is_null: false, integer: 1 };
    assert(gs_equivalence::equal(truth,integer(1),gs_equivalence::GROUPING).status == gs_equivalence::TYPE);
    let first = gs_equivalence::SortOrder { nulls_first: true };
    let descending_last = gs_equivalence::SortOrder { descending: true };
    assert(gs_equivalence::order(nil,seven,first).order == -1);
    assert(gs_equivalence::order(nil,seven,descending_last).order == 1);
    assert(gs_equivalence::order(integer(1),seven,descending_last).order == 1);
}
fn canonical_numbers() {
    let one = decimal(1,1,0); let expected = hashed(one);
    assert(expected.status == 0 && !expected.has_null);
    var coefficient: i64 = 1;
    for scale in 18 {
        let value = decimal(coefficient,(scale + 1) as u8,scale as u8);
        assert(gs_equivalence::compare(one,value).order == 0);
        assert(hashed(value).value == expected.value);
        let zero = decimal(0,(scale + 1) as u8,scale as u8);
        assert(hashed(zero).value == hashed(decimal(0,1,0)).value);
        var nil = value; nil.is_null = true;
        var other = one; other.is_null = true;
        assert(gs_equivalence::equal(nil,other,gs_equivalence::GROUPING).truth == gs_equivalence::TRUE);
        assert(hashed(nil).value == hashed(other).value && hashed(nil).has_null);
        if scale != 17 { coefficient *= 10; }
    }
    assert(gs_equivalence::compare(decimal(-123,3,2),decimal(-12,2,1)).order == -1);
    let positive = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DOUBLE }, is_null: false, real: 0.0 };
    let negative = gs_value::Value { descriptor: positive.descriptor, is_null: false, real: binary::f64_of_bits(0x8000000000000000) };
    assert(gs_equivalence::equal(positive,negative,gs_equivalence::GROUPING).truth == gs_equivalence::TRUE);
    assert(hashed(positive).value == hashed(negative).value);
    let infinite = gs_value::Value { descriptor: positive.descriptor, is_null: false, real: binary::f64_of_bits(0x7ff0000000000000) };
    assert(hashed(infinite).status == 1005);
    assert(gs_equivalence::compare(infinite,positive).status == 1005);
}
fn composite_modes() {
    let a: gs_value::Value[2] = [gs_value::Value {},integer(1)];
    let b: gs_value::Value[2] = [integer(7),integer(2)];
    let c: gs_value::Value[2] = [integer(7),integer(1)];
    var work: u64 = 100000000;
    assert(gs_equivalence::equal_row(a,b,gs_equivalence::PREDICATE,work).truth == gs_equivalence::FALSE);
    assert(gs_equivalence::equal_row(a,c,gs_equivalence::PREDICATE,work).truth == gs_equivalence::UNKNOWN);
    assert(gs_equivalence::equal_row(a,a,gs_equivalence::GROUPING,work).truth == gs_equivalence::TRUE);
    assert(gs_equivalence::equal_row(a,a,gs_equivalence::UNIQUE,work).truth == gs_equivalence::FALSE);
    let empty: gs_value::Value[0] = [];
    assert(gs_equivalence::equal_row(empty,empty,gs_equivalence::PREDICATE,work).truth == gs_equivalence::TRUE);
    let policies: gs_equivalence::SortOrder[2] = [gs_equivalence::SortOrder { nulls_first: true },gs_equivalence::SortOrder {}];
    assert(gs_equivalence::order_row(a,b,policies,work).order == -1);
    work = 127;
    assert(gs_equivalence::equal_row(c,c,gs_equivalence::GROUPING,work).status == gs_equivalence::LIMIT);
    work = 0;
    assert(gs_equivalence::hash_row(a,1,2,work).status == gs_equivalence::LIMIT);
}
fn binary_text() {
    let descriptor = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let a = gs_value::Value { descriptor: descriptor, is_null: false, bytes: "a\0b" };
    let b = gs_value::Value { descriptor: descriptor, is_null: false, bytes: "a\0c" };
    assert(gs_equivalence::compare(a,b).order == -1);
    assert(gs_equivalence::equal(a,a,gs_equivalence::GROUPING).truth == gs_equivalence::TRUE);
    let original = hashed(a); assert(original.status == 0);
    let changed_seed: gs_value::Value[1] = [a]; var work: u64 = 100000000;
    let result = gs_equivalence::hash_row(changed_seed,1,2,work);
    assert(result.status == 0 && result.value != original.value);
    let malformed: u8[1] = [255];
    let bad = gs_value::Value { descriptor: descriptor, is_null: false, bytes: malformed };
    assert(hashed(bad).status == gs_equivalence::TYPE);
    assert(gs_equivalence::compare(a,bad).status == gs_equivalence::TYPE);
    work = 64;
    assert(gs_equivalence::hash_row(changed_seed,1,2,work).status == gs_equivalence::LIMIT);
}
fn main() {
    cancellation();
    scalar_modes(); canonical_numbers(); composite_modes(); binary_text();
    print("SQL predicate/group/unique equality, ordering and canonical keyed-hash scenarios passed");
}
