import std;
import binary;
import goossql from "../../src";
import goossql.wide;
import goossql.decimal;
import goossql.work;

fn dec(coefficient: i64, precision: i64, scale: i64) -> goossql::Decimal {
    let result = goossql::decimal_make(coefficient, precision, scale);
    assert(result.status == 0);
    return result.value;
}
fn expect(result: goossql::DecimalResult, coefficient: i64, precision: i64, scale: i64) {
    assert(result.status == 0);
    assert(result.value.coefficient == coefficient);
    assert(result.value.precision == precision);
    assert(result.value.scale == scale);
}
fn expect_order(a: goossql::Decimal, b: goossql::Decimal, order: i32) {
    let result = goossql::decimal_compare(a, b);
    assert(result.status == 0 && result.order == order);
}
fn rounded(numerator: i64, denominator: i64) -> i64 {
    var quotient = numerator / denominator;
    let remainder = rem(numerator, denominator);
    let magnitude = if remainder < 0 { -remainder } else { remainder };
    if magnitude * 2 > denominator || (magnitude * 2 == denominator && rem(quotient, 2) != 0) {
        quotient += if numerator < 0 { -1 } else { 1 };
    }
    return quotient;
}
fn test_wide() {
    let zero = goossql::wide_from_u64(0);
    let one = goossql::wide_from_u64(1);
    var maximum = goossql::Wide { limbs: [4294967295; 8] };
    assert(goossql::wide_bits(maximum) == 256);
    assert(goossql::wide_is_zero(zero));
    assert(goossql::wide_add(maximum, one).status == 1005);
    assert(goossql::wide_sub(zero, one).status == 1005);
    assert(goossql::wide_mul(maximum, one).status == 0);
    assert(goossql::wide_mul(maximum, zero).status == 0);
    let two = goossql::wide_from_u64(2);
    assert(goossql::wide_mul(maximum, two).status == 1005);
    assert(goossql::wide_div(one, zero).status == 1005);
    assert(goossql::wide_shift_left(one, -1).status == 1005);
    assert(goossql::wide_shift_right(one, -1).status == 1005);
    assert(goossql::wide_shift_left(one, 256).status == 1005);
    assert(goossql::wide_shift_left(zero, 9223372036854775807).status == 0);
    let empty_shift = goossql::wide_shift_right(maximum, 256);
    assert(empty_shift.status == 0 && goossql::wide_is_zero(empty_shift.value));
    let equal = goossql::wide_div(maximum, maximum);
    assert(equal.status == 0 && goossql::wide_compare(equal.quotient, one) == 0);
    assert(goossql::wide_is_zero(equal.remainder));
    for bit in 256 {
        let power = goossql::wide_shift_left(one, bit);
        assert(power.status == 0 && goossql::wide_bits(power.value) == bit + 1);
        let back = goossql::wide_shift_right(power.value, bit);
        assert(back.status == 0 && goossql::wide_compare(back.value, one) == 0);
        let before = goossql::wide_sub(power.value, one);
        assert(before.status == 0);
        let restored = goossql::wide_add(before.value, one);
        assert(restored.status == 0 && goossql::wide_compare(restored.value, power.value) == 0);
        let division = goossql::wide_div(maximum, power.value);
        assert(division.status == 0);
        assert(goossql::wide_compare(division.remainder, power.value) < 0);
        let product = goossql::wide_mul(division.quotient, power.value);
        assert(product.status == 0);
        let sum = goossql::wide_add(product.value, division.remainder);
        assert(sum.status == 0 && goossql::wide_compare(sum.value, maximum) == 0);
    }
    // Schoolbook multiplication carry chains, low and high truncated limbs.
    for i in 256 {
        let a = goossql::wide_shift_left(one, i);
        for j in 256 {
            let b = goossql::wide_shift_left(one, j);
            let product = goossql::wide_mul(a.value, b.value);
            if i + j >= 256 { assert(product.status == 1005); }
            else {
                let expected = goossql::wide_shift_left(one, i + j);
                assert(product.status == 0 && goossql::wide_compare(product.value, expected.value) == 0);
            }
        }
    }
    for n in 100 {
        let a = goossql::wide_from_u64(n as u64);
        for d in 99 {
            let divisor = d + 1;
            let b = goossql::wide_from_u64(divisor as u64);
            let result = goossql::wide_div(a, b);
            assert(result.status == 0);
            let quotient, qst = goossql::wide_to_u64(result.quotient);
            let remainder, rst = goossql::wide_to_u64(result.remainder);
            assert(qst == 0 && rst == 0);
            assert(quotient == (n / divisor) as u64 && remainder == (n % divisor) as u64);
        }
    }
    var power: u64 = 1;
    for p in 20 {
        let result = goossql::wide_pow10(p);
        assert(result.status == 0);
        let small, status = goossql::wide_to_u64(result.value);
        assert(status == 0 && small == power);
        if p < 19 { power *= 10; }
    }
    let largest_power = goossql::wide_pow10(77);
    assert(largest_power.status == 0 && goossql::wide_bits(largest_power.value) == 256);
    let too_large, conversion_status = goossql::wide_to_u64(largest_power.value);
    assert(too_large == 0 && conversion_status == 1005);
    assert(goossql::wide_pow10(-1).status == 1005);
    assert(goossql::wide_pow10(78).status == 1005);
    let large_division = goossql::wide_div(maximum, largest_power.value);
    assert(large_division.status == 0);
    let recomposed_product = goossql::wide_mul(large_division.quotient, largest_power.value);
    assert(recomposed_product.status == 0);
    let recomposed = goossql::wide_add(recomposed_product.value, large_division.remainder);
    assert(recomposed.status == 0 && goossql::wide_compare(recomposed.value, maximum) == 0);
    let half_max = goossql::Wide { limbs: [4294967295, 4294967295, 4294967295, 4294967295, 0, 0, 0, 0] };
    let square = goossql::wide_mul(half_max, half_max);
    assert(square.status == 0 && square.value.limbs[0] == 1);
    for i in 3 { assert(square.value.limbs[i + 1] == 0); }
    assert(square.value.limbs[4] == 4294967294);
    for i in 3 { assert(square.value.limbs[i + 5] == 4294967295); }
    let ten = goossql::wide_from_u64(10);
    assert(goossql::wide_mul(largest_power.value, ten).status == 1005);
    maximum.limbs[0] = 0;
    let low = goossql::wide_sub(maximum, one);
    assert(low.status == 0 && low.value.limbs[0] == 4294967295);
}
fn test_domains() {
    for p in 22 {
        for s in 22 {
            let valid = p >= 1 && p <= 18 && s <= p;
            let result = goossql::decimal_make(0, p, s);
            assert((result.status == 0) == valid);
        }
    }
    assert(goossql::decimal_make(0, 18, -1).status == 1004);
    assert(goossql::decimal_make(0, -9223372036854775808, 0).status == 1004);
    assert(goossql::decimal_make(0, 9223372036854775807, 0).status == 1004);
    var power: i64 = 1;
    for p0 in 18 {
        let p = p0 + 1;
        power *= 10;
        for scale in p + 1 {
            expect(goossql::decimal_make(power - 1, p, scale), power - 1, p, scale);
            expect(goossql::decimal_make(1 - power, p, scale), 1 - power, p, scale);
            assert(goossql::decimal_make(power, p, scale).status == 1005);
            assert(goossql::decimal_make(-power, p, scale).status == 1005);
        }
    }
    assert(goossql::decimal_make(-9223372036854775808, 18, 0).status == 1005);
    assert(goossql::decimal_make(9223372036854775807, 18, 0).status == 1005);
    expect(goossql::decimal_from_bigint(999999999999999999, 18, 0), 999999999999999999, 18, 0);
    expect(goossql::decimal_from_bigint(-999999999999999999, 18, 0), -999999999999999999, 18, 0);
    expect(goossql::decimal_from_bigint(1, 18, 17), 100000000000000000, 18, 17);
    assert(goossql::decimal_from_bigint(1, 18, 18).status == 1005);
    assert(goossql::decimal_from_bigint(-9223372036854775808, 18, 0).status == 1005);
    assert(goossql::decimal_from_bigint(9223372036854775807, 18, 0).status == 1005);
    expect(goossql::decimal_assign(dec(1, 3, 1), 3, 1), 1, 3, 1);
    assert(goossql::decimal_assign(dec(1, 3, 1), 4, 1).status == 1004);
    assert(goossql::decimal_assign(dec(1, 3, 1), 3, 2).status == 1004);
    let invalid = goossql::Decimal { 100, 1, 0 };
    assert(goossql::decimal_add(invalid, dec(0, 1, 0)).status == 1005);
    assert(goossql::decimal_sub(dec(0, 1, 0), invalid).status == 1005);
    assert(goossql::decimal_mul(invalid, invalid).status == 1005);
    assert(goossql::decimal_div(invalid, invalid, 0).status == 1005);
    assert(goossql::decimal_compare(invalid, invalid).status == 1005);
    assert(goossql::decimal_rescale(invalid, 18, 0).status == 1005);
}
fn test_arithmetic() {
    for ai in 199 {
        let a = ai - 99;
        for bi in 199 {
            let b = bi - 99;
            expect(goossql::decimal_add(dec(a, 2, 0), dec(b, 2, 0)), a + b, 3, 0);
            expect(goossql::decimal_sub(dec(a, 2, 0), dec(b, 2, 0)), a - b, 3, 0);
            expect(goossql::decimal_mul(dec(a, 2, 0), dec(b, 2, 0)), a * b, 4, 0);
            let order: i32 = if a < b { -1 } else if a > b { 1 } else { 0 };
            expect_order(dec(a, 2, 0), dec(b * 10, 3, 1), order);
        }
    }
    expect(goossql::decimal_add(dec(999, 3, 2), dec(1, 1, 0)), 1099, 4, 2);
    expect(goossql::decimal_sub(dec(-999, 3, 2), dec(1, 1, 0)), -1099, 4, 2);
    expect(goossql::decimal_add(dec(999999999999999999, 18, 18), dec(-1, 1, 0)), -1, 18, 18);
    expect(goossql::decimal_sub(dec(999999999999999999, 18, 0), dec(999999999999999999, 18, 0)), 0, 18, 0);
    assert(goossql::decimal_add(dec(999999999999999999, 18, 0), dec(1, 1, 0)).status == 1005);
    assert(goossql::decimal_sub(dec(-999999999999999999, 18, 0), dec(1, 1, 0)).status == 1005);
    expect(goossql::decimal_mul(dec(999999999, 9, 9), dec(999999999, 9, 9)), 999999998000000001, 18, 18);
    assert(goossql::decimal_mul(dec(1, 10, 10), dec(1, 9, 9)).status == 1004);
    assert(goossql::decimal_mul(dec(999999999999999999, 18, 0), dec(2, 1, 0)).status == 1005);
    expect_order(dec(1, 1, 0), dec(999999999999999999, 18, 18), 1);
    expect_order(dec(-1, 1, 0), dec(-999999999999999999, 18, 18), -1);
    expect_order(dec(0, 1, 0), dec(0, 18, 18), 0);
    for ai in 199 {
        let a = ai - 99;
        for bi in 17 {
            let b = bi + 1;
            expect(goossql::decimal_div(dec(a, 2, 0), dec(b, 2, 0), 0), rounded(a, b), 18, 0);
            expect(goossql::decimal_div(dec(a, 2, 0), dec(-b, 2, 0), 0), rounded(-a, b), 18, 0);
        }
    }
    expect(goossql::decimal_div(dec(1, 1, 0), dec(3, 1, 0), 18), 333333333333333333, 18, 18);
    expect(goossql::decimal_div(dec(2, 1, 0), dec(3, 1, 0), 18), 666666666666666667, 18, 18);
    expect(goossql::decimal_div(dec(-2, 1, 0), dec(3, 1, 0), 18), -666666666666666667, 18, 18);
    expect(goossql::decimal_div(dec(1, 18, 18), dec(2, 1, 0), 18), 0, 18, 18);
    expect(goossql::decimal_div(dec(3, 18, 18), dec(2, 1, 0), 18), 2, 18, 18);
    expect(goossql::decimal_div(dec(999999999999999999, 18, 18), dec(999999999999999999, 18, 0), 0), 0, 18, 0);
    assert(goossql::decimal_div(dec(999999999999999999, 18, 0), dec(1, 18, 18), 18).status == 1005);
    assert(goossql::decimal_div(dec(1, 1, 0), dec(0, 1, 0), 0).status == 1005);
    assert(goossql::decimal_div(dec(1, 1, 0), dec(1, 1, 0), -1).status == 1004);
    assert(goossql::decimal_div(dec(1, 1, 0), dec(1, 1, 0), 19).status == 1004);
}
fn test_rescale_and_parse() {
    for i in 19991 {
        let coefficient = i - 9995;
        expect(goossql::decimal_rescale(dec(coefficient, 4, 2), 4, 1), rounded(coefficient, 10), 4, 1);
    }
    expect(goossql::decimal_rescale(dec(995, 3, 2), 4, 1), 100, 4, 1);
    assert(goossql::decimal_rescale(dec(995, 3, 2), 2, 1).status == 1005);
    expect(goossql::decimal_rescale(dec(985, 3, 2), 2, 1), 98, 2, 1);
    expect(goossql::decimal_rescale(dec(-985, 3, 2), 2, 1), -98, 2, 1);
    expect(goossql::decimal_rescale(dec(0, 1, 0), 18, 18), 0, 18, 18);
    assert(goossql::decimal_rescale(dec(1, 1, 0), 18, 18).status == 1005);
    expect(goossql::decimal_parse("+00012.3400", 6, 2), 1234, 6, 2);
    expect(goossql::decimal_parse("-.5", 1, 0), 0, 1, 0);
    expect(goossql::decimal_parse("5.", 1, 0), 5, 1, 0);
    expect(goossql::decimal_parse("2.5", 1, 0), 2, 1, 0);
    expect(goossql::decimal_parse("3.5", 1, 0), 4, 1, 0);
    expect(goossql::decimal_parse("-2.5", 1, 0), -2, 1, 0);
    expect(goossql::decimal_parse("-3.5", 1, 0), -4, 1, 0);
    expect(goossql::decimal_parse("0.50000000000000000000000000000000000000000000000000000000000000001", 1, 0), 1, 1, 0);
    expect(goossql::decimal_parse("0.49999999999999999999999999999999999999999999999999999999999999999", 1, 0), 0, 1, 0);
    expect(goossql::decimal_parse("0000000000000000000000000000000000000000000000000000000000000000001", 1, 0), 1, 1, 0);
    expect(goossql::decimal_parse("-0.000", 18, 18), 0, 18, 18);
    expect(goossql::decimal_parse("999999999999999999.4", 18, 0), 999999999999999999, 18, 0);
    assert(goossql::decimal_parse("999999999999999999.5", 18, 0).status == 1005);
    assert(goossql::decimal_parse("-999999999999999999.5", 18, 0).status == 1005);
    assert(goossql::decimal_parse("1", 18, 18).status == 1005);
    let bad: const u8[:][20] = ["", "+", "-", ".", "+.", "1..0", "1e0", "1E0", " 1", "1 ", "\t1", "1\n", "1,0", "nan", "inf", "0x1", "--1", "1+2", "1\0", "\xc3\xa9"];
    for text in bad { assert(goossql::decimal_parse(text, 18, 0).status == 1001); }
}
fn test_binary64() {
    expect(goossql::decimal_from_double(2.675, 3, 2), 267, 3, 2);
    expect(goossql::decimal_from_double(-2.675, 3, 2), -267, 3, 2);
    expect(goossql::decimal_from_double(1.005, 3, 2), 100, 3, 2);
    expect(goossql::decimal_from_double(0.1, 18, 18), 100000000000000006, 18, 18);
    expect(goossql::decimal_from_double(-0.1, 18, 18), -100000000000000006, 18, 18);
    expect(goossql::decimal_from_double(0.3, 18, 18), 299999999999999989, 18, 18);
    expect(goossql::decimal_from_double(0.5, 1, 0), 0, 1, 0);
    expect(goossql::decimal_from_double(1.5, 1, 0), 2, 1, 0);
    expect(goossql::decimal_from_double(2.5, 1, 0), 2, 1, 0);
    expect(goossql::decimal_from_double(-1.5, 1, 0), -2, 1, 0);
    expect(goossql::decimal_from_double(binary::f64_of_bits(4602678819172646911), 1, 0), 0, 1, 0);
    expect(goossql::decimal_from_double(binary::f64_of_bits(4602678819172646913), 1, 0), 1, 1, 0);
    expect(goossql::decimal_from_double(binary::f64_of_bits(1), 18, 18), 0, 18, 18);
    expect(goossql::decimal_from_double(binary::f64_of_bits(4503599627370495), 18, 18), 0, 18, 18);
    expect(goossql::decimal_from_double(binary::f64_of_bits(4503599627370496), 18, 18), 0, 18, 18);
    expect(goossql::decimal_from_double(binary::f64_of_bits(9223372036854775808), 18, 18), 0, 18, 18);
    expect(goossql::decimal_from_double(999999999999999872.0, 18, 0), 999999999999999872, 18, 0);
    assert(goossql::decimal_from_double(1000000000000000000.0, 18, 0).status == 1005);
    assert(goossql::decimal_from_double(binary::f64_of_bits(9218868437227405311), 18, 0).status == 1005);
    assert(goossql::decimal_from_double(binary::f64_of_bits(9218868437227405312), 18, 0).status == 1005);
    assert(goossql::decimal_from_double(binary::f64_of_bits(18442240474082181120), 18, 0).status == 1005);
    assert(goossql::decimal_from_double(binary::f64_of_bits(9221120237041090561), 18, 0).status == 1005);
    // For every target scale, generate exact dyadic halfway values n/2.
    for scale in 19 {
        for n in 19 {
            let source = (n - 9) as f64 / 2.0;
            if scale == 0 {
                expect(goossql::decimal_from_double(source, 18, scale), rounded(n - 9, 2), 18, scale);
            } else if scale <= 17 {
                var factor: i64 = 5;
                for j in scale - 1 { factor *= 10; }
                expect(goossql::decimal_from_double(source, 18, scale), (n - 9) * factor, 18, scale);
            } else if n - 9 >= -1 && n - 9 <= 1 {
                expect(goossql::decimal_from_double(source, 18, scale), (n - 9) * 500000000000000000, 18, scale);
            } else { assert(goossql::decimal_from_double(source, 18, scale).status == 1005); }
        }
    }
}
fn test_exact_sums() {
    let maximum = dec(999999999999999999, 18, 0);
    let minimum = dec(-999999999999999999, 18, 0);
    var sum = goossql::DecimalSum {};
    assert(goossql::decimal_sum_add(sum, maximum) == 0);
    assert(goossql::decimal_sum_add(sum, maximum) == 0);
    assert(goossql::decimal_sum_finish(sum).status == 1005);
    expect(goossql::decimal_avg_finish(sum), 999999999999999999, 18, 0);
    assert(goossql::decimal_sum_add(sum, minimum) == 0);
    expect(goossql::decimal_sum_finish(sum), 999999999999999999, 18, 0);
    assert(goossql::decimal_sum_add(sum, minimum) == 0);
    expect(goossql::decimal_sum_finish(sum), 0, 18, 0);
    assert(!sum.negative);
    var reverse = goossql::DecimalSum {};
    assert(goossql::decimal_sum_add(reverse, minimum) == 0);
    assert(goossql::decimal_sum_add(reverse, minimum) == 0);
    assert(goossql::decimal_sum_add(reverse, maximum) == 0);
    assert(goossql::decimal_sum_add(reverse, maximum) == 0);
    expect(goossql::decimal_sum_finish(reverse), 0, 18, 0);
    for n in 19 {
        var average = goossql::DecimalSum { scale: 1 };
        assert(goossql::decimal_sum_add(average, dec(n - 9, 2, 1)) == 0);
        assert(goossql::decimal_sum_add(average, dec(0, 2, 1)) == 0);
        expect(goossql::decimal_avg_finish(average), rounded(n - 9, 2), 18, 1);
    }
    var full = goossql::DecimalSum { count: 9223372036854775807 };
    assert(goossql::decimal_sum_add(full, maximum) == 1005);
    assert(full.count == 9223372036854775807 && goossql::wide_is_zero(full.magnitude));
    var wrong_scale = goossql::DecimalSum { scale: 1 };
    assert(goossql::decimal_sum_add(wrong_scale, maximum) == 1004);
    assert(wrong_scale.count == 0);
    assert(goossql::decimal_avg_finish(wrong_scale).status == 1005);
}
struct DecimalCancel { polls: i64 = 0, stop: i64 = 70, status: i32 = 1010 }
fn decimal_cancel(script: DecimalCancel&) -> i32 {
    script.polls += 1;
    return if script.polls == script.stop { script.status } else { 0 };
}
fn test_parse_cancellation() {
    var text: u8[8192] = ['0';8192]; text[1] = '.';
    var meter = gs_work::unlimited(); meter.interval = 128;
    var script = DecimalCancel {};
    // Full grammar validation consumes 64 polls. Stop in coefficient/guard/sticky
    // processing, not merely before or after the long parser invocation.
    assert(goossql::decimal_parse_metered(text,18,2,meter,script,decimal_cancel).status == 1010);
    assert(script.polls == 70 && meter.status == 1010);
    assert(goossql::decimal_parse_metered(text,18,2,meter,script,decimal_cancel).status == 1010);
    assert(script.polls == 70);
    meter = gs_work::unlimited(); meter.interval = 128;
    script = DecimalCancel { status: 1009 };
    assert(goossql::decimal_parse_metered(text,18,2,meter,script,decimal_cancel).status == 1009);
    meter = gs_work::Meter { remaining: 9000, interval: 128 };
    script = DecimalCancel { stop: 1000000 };
    assert(goossql::decimal_parse_metered(text,18,2,meter,script,decimal_cancel).status == 1011);
    assert(meter.status == 1011);
    expect(goossql::decimal_parse(text,18,2),0,18,2);
}
fn main() {
    test_parse_cancellation();
    test_wide();
    test_domains();
    test_arithmetic();
    test_rescale_and_parse();
    test_binary64();
    test_exact_sums();
    print("decimal unit tests passed");
}
