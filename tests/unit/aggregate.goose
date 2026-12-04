import binary;
import goossql from "../../src";
import goossql.aggregate;
import goossql.work;

fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn real(value: f64) -> gs_value::Value { return gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DOUBLE }, is_null: false, real: value }; }
fn decimal(value: i64, scale: u8) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: scale }, is_null: false, integer: value };
}
fn state(kind: u8, descriptor: gs_value::Type) -> gs_aggregate::State {
    let result = gs_aggregate::initialize(kind,descriptor); assert(result.status == 0); return result.state;
}
fn integers() {
    let maximum: i64 = 9223372036854775807;
    let minimum: i64 = -9223372036854775808;
    let sequences: i64[3][6] = [
        [maximum,1,-maximum], [maximum,-maximum,1], [1,maximum,-maximum],
        [1,-maximum,maximum], [-maximum,maximum,1], [-maximum,1,maximum]
    ];
    for values in sequences {
        var sum = state(gs_aggregate::SUM,gs_value::Type {});
        for value in values { assert(gs_aggregate::add(sum,integer(value),1,gs_aggregate::Storage {}) == 0); }
        let result = gs_aggregate::finish(sum,gs_aggregate::Storage {});
        assert(result.status == 0 && !result.value.is_null && result.value.integer == 1);
    }
    var sum = state(gs_aggregate::SUM,gs_value::Type {});
    let values: i64[5] = [maximum,maximum,-maximum,-maximum,7];
    for value in values { assert(gs_aggregate::add(sum,integer(value),1,gs_aggregate::Storage {}) == 0); }
    assert(gs_aggregate::finish(sum,gs_aggregate::Storage {}).value.integer == 7);
    sum = state(gs_aggregate::SUM,gs_value::Type {});
    assert(gs_aggregate::add(sum,integer(maximum),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::add(sum,integer(1),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::finish(sum,gs_aggregate::Storage {}).status == 1005);
    assert(gs_aggregate::add(sum,integer(-1),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::finish(sum,gs_aggregate::Storage {}).value.integer == maximum);
    sum = state(gs_aggregate::SUM,gs_value::Type {});
    assert(gs_aggregate::add(sum,integer(minimum),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::finish(sum,gs_aggregate::Storage {}).value.integer == minimum);
    assert(gs_aggregate::add(sum,integer(-1),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::finish(sum,gs_aggregate::Storage {}).status == 1005);
    var avg = state(gs_aggregate::AVG,gs_value::Type {});
    assert(gs_aggregate::add(avg,integer(maximum),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::add(avg,integer(minimum),1,gs_aggregate::Storage {}) == 0);
    let mean = gs_aggregate::finish(avg,gs_aggregate::Storage {});
    assert(mean.status == 0 && mean.value.descriptor.tag == gs_value::DOUBLE && mean.value.real == -0.5);
    avg = state(gs_aggregate::AVG,gs_value::Type {});
    // Exact sum is 2^53+1; rounding the sum before division yields a different
    // binary64 from rounding the exact rational (2^53+1)/3 = 3002399751580331.
    assert(gs_aggregate::add(avg,integer(9007199254740992),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::add(avg,integer(1),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::add(avg,integer(0),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::finish(avg,gs_aggregate::Storage {}).value.real == 3002399751580331.0);
    avg = state(gs_aggregate::AVG,gs_value::Type {});
    assert(gs_aggregate::add(avg,integer(1),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::add(avg,integer(0),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::add(avg,integer(0),1,gs_aggregate::Storage {}) == 0);
    assert(binary::bits_of_f64(gs_aggregate::finish(avg,gs_aggregate::Storage {}).value.real) == 0x3fd5555555555555);
}
fn decimals() {
    let pairs: i64[2][4] = [[-1,-2],[-2,-3],[1,2],[2,3]];
    let expected: i64[4] = [-2,-2,2,2];
    for i in 4 {
        var avg = state(gs_aggregate::AVG,decimal(0,2).descriptor);
        for value in pairs[i] { assert(gs_aggregate::add(avg,decimal(value,2),1,gs_aggregate::Storage {}) == 0); }
        let result = gs_aggregate::finish(avg,gs_aggregate::Storage {});
        assert(result.status == 0 && result.value.integer == expected[i]);
        assert(result.value.descriptor.tag == gs_value::DECIMAL && result.value.descriptor.precision == 18 && result.value.descriptor.scale == 2);
    }
    var sum = state(gs_aggregate::SUM,decimal(0,0).descriptor);
    assert(gs_aggregate::add(sum,decimal(999999999999999999,0),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::add(sum,decimal(1,0),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::finish(sum,gs_aggregate::Storage {}).status == 1005);
    assert(gs_aggregate::remove(sum,decimal(1,0),1) == 0);
    let result = gs_aggregate::finish(sum,gs_aggregate::Storage {});
    assert(result.status == 0 && result.value.integer == 999999999999999999);
}
fn doubles() {
    let kinds: u8[2] = [gs_aggregate::SUM,gs_aggregate::AVG];
    for kind in kinds {
        var sum = state(kind,real(0.0).descriptor);
        let values: f64[3] = [1e16,1.0,-1e16];
        for value in values { assert(gs_aggregate::add(sum,real(value),1,gs_aggregate::Storage {}) == 0); }
        let result = gs_aggregate::finish(sum,gs_aggregate::Storage {});
        assert(result.status == 0 && result.value.real == (if kind == gs_aggregate::SUM { 1.0 } else { 1.0 / 3.0 }));
    }
    var sum = state(gs_aggregate::SUM,real(0.0).descriptor);
    let largest = binary::f64_of_bits(0x7fefffffffffffff);
    assert(gs_aggregate::add(sum,real(largest),1,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::add(sum,real(largest),1,gs_aggregate::Storage {}) == 1005);
    assert(sum.exact.count == 1 && sum.total == largest && sum.correction == 0.0);
    assert(gs_aggregate::add(sum,real(binary::f64_of_bits(0x7ff0000000000000)),1,gs_aggregate::Storage {}) == 1005);
    assert(gs_aggregate::add(sum,real(binary::f64_of_bits(0x7ff0000000000000)),0,gs_aggregate::Storage {}) == 0);
    assert(sum.exact.count == 1);
    sum = state(gs_aggregate::SUM,real(0.0).descriptor);
    assert(gs_aggregate::add(sum,real(-0.0),1,gs_aggregate::Storage {}) == 0);
    assert(binary::bits_of_f64(gs_aggregate::finish(sum,gs_aggregate::Storage {}).value.real) == 0);
}
fn empties_filters_counts() {
    let types: gs_value::Type[3] = [gs_value::Type {},real(0.0).descriptor,decimal(0,3).descriptor];
    let kinds: u8[6] = [gs_aggregate::COUNT_STAR,gs_aggregate::COUNT,gs_aggregate::SUM,gs_aggregate::AVG,gs_aggregate::MIN,gs_aggregate::MAX];
    for descriptor in types {
        for kind in kinds {
            var sum = state(kind,descriptor);
            let empty = gs_aggregate::finish(sum,gs_aggregate::Storage {});
            assert(empty.status == 0 && gs_cast::identical(empty.value.descriptor,gs_aggregate::result_type(sum)));
            assert(empty.value.is_null == (kind != gs_aggregate::COUNT_STAR && kind != gs_aggregate::COUNT));
            assert(empty.value.integer == 0);
            let nil = gs_value::Value { descriptor: descriptor };
            assert(gs_aggregate::add(sum,nil,0,gs_aggregate::Storage {}) == 0);
            assert(gs_aggregate::add(sum,nil,2,gs_aggregate::Storage {}) == 0);
            assert(gs_aggregate::add(sum,nil,1,gs_aggregate::Storage {}) == 0);
            assert(sum.exact.count == (if kind == gs_aggregate::COUNT_STAR { 1 as u64 } else { 0 as u64 }));
        }
    }
    var count = state(gs_aggregate::COUNT_STAR,gs_value::Type {});
    count.exact.count = 9223372036854775807;
    assert(gs_aggregate::add(count,integer(0),1,gs_aggregate::Storage {}) == 1005);
    assert(gs_aggregate::finish(count,gs_aggregate::Storage {}).value.integer == 9223372036854775807);
    assert(gs_aggregate::add(count,integer(0),0,gs_aggregate::Storage {}) == 0);
    assert(gs_aggregate::initialize(gs_aggregate::AVG,gs_value::Type { tag: gs_value::TEXT, collation: 1 }).status == 1004);
}
struct Script { polls: i64 = 0, stop: i64 = 1, status: i32 = 1010 }
fn poll(script: Script&) -> i32 { script.polls += 1; return if script.polls == script.stop { script.status } else { 0 }; }
fn owned_text() {
    let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    var source: u8[3] = ['b','b','b'];
    var first: u8[16] = [0;16]; var second: u8[16] = [0;16];
    let storage = gs_aggregate::Storage { first: first[..], second: second[..] };
    var sum = state(gs_aggregate::MIN,text);
    let value = gs_value::Value { descriptor: text, is_null: false, bytes: source };
    let initial = gs_aggregate::inspect(sum,value,1,storage);
    assert(initial.status == 0 && initial.required == 3 && initial.slot == 1 && initial.replaces);
    assert(gs_aggregate::add(sum,value,1,storage) == 0);
    source[0] = 'z'; source[1] = 'z'; source[2] = 'z';
    assert(gs_aggregate::finish(sum,storage).value.bytes == "bbb");
    let replacement = gs_value::Value { descriptor: text, is_null: false, bytes: "aaaaaaaaaa" };
    let admission = gs_aggregate::inspect(sum,replacement,1,storage);
    assert(admission.required == 10 && admission.slot == 0 && admission.replaces);
    let short = gs_aggregate::Storage { first: first[..2], second: second[..] };
    assert(gs_aggregate::add(sum,replacement,1,short) == 1011);
    assert(gs_aggregate::finish(sum,storage).value.bytes == "bbb" && sum.exact.count == 1);
    // Measure admission work, then exhaust the budget after three bytes of
    // inactive-slot copy. Active owned best remains intact.
    var pure = gs_work::Pure {};
    var measuring = gs_work::unlimited();
    assert(gs_aggregate::inspect_metered(sum,replacement,1,storage,measuring,pure,gs_work::uninterrupted).status == 0);
    let admission_work = 18446744073709551615 - measuring.remaining;
    var meter = gs_work::Meter { remaining: admission_work + 3 };
    assert(gs_aggregate::add_metered(sum,replacement,1,storage,meter,pure,gs_work::uninterrupted) == 1011);
    assert(first[0] == 'a' && first[2] == 'a');
    assert(gs_aggregate::finish(sum,storage).value.bytes == "bbb" && sum.exact.count == 1);
    var script = Script { stop: 9223372036854775807 };
    measuring = gs_work::Meter { remaining: 10000, interval: 1 };
    assert(gs_aggregate::inspect_metered(sum,replacement,1,storage,measuring,script,poll).status == 0);
    let admission_polls = script.polls;
    script = Script { stop: admission_polls + 4 };
    meter = gs_work::Meter { remaining: 10000, interval: 1 };
    assert(gs_aggregate::add_metered(sum,replacement,1,storage,meter,script,poll) == 1010);
    assert(script.polls == admission_polls + 4 && gs_aggregate::finish(sum,storage).value.bytes == "bbb");
    assert(gs_aggregate::add(sum,replacement,1,storage) == 0);
    assert(gs_aggregate::finish(sum,storage).value.bytes == "aaaaaaaaaa");
    let final = gs_value::Value { descriptor: text, is_null: false, bytes: "a" };
    assert(gs_aggregate::add(sum,final,1,storage) == 0);
    assert(gs_aggregate::finish(sum,storage).value.bytes == "a" && sum.best_slot == 1);
}
fn main() { integers(); decimals(); doubles(); empties_filters_counts(); owned_text(); }
