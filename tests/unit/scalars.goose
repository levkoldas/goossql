import goossql from "../../src";
import goossql.integer;
import goossql.unicode;
import goossql.bytes;
import goossql.work;

fn expect_integer(result: goossql::IntegerResult, status: i32, value: i64) {
    assert(result.status == status);
    if status == 0 { assert(result.value == value); }
}

fn test_integer_boundaries() {
    let lo = -9223372036854775808;
    let hi = 9223372036854775807;
    expect_integer(goossql::bigint_add(hi, 0), 0, hi);
    expect_integer(goossql::bigint_add(lo, 0), 0, lo);
    expect_integer(goossql::bigint_add(hi, 1), 1005, 0);
    expect_integer(goossql::bigint_add(1, hi), 1005, 0);
    expect_integer(goossql::bigint_add(lo, -1), 1005, 0);
    expect_integer(goossql::bigint_add(-1, lo), 1005, 0);
    expect_integer(goossql::bigint_add(hi, hi), 1005, 0);
    expect_integer(goossql::bigint_add(lo, lo), 1005, 0);
    expect_integer(goossql::bigint_add(lo, hi), 0, -1);
    expect_integer(goossql::bigint_add(hi, lo), 0, -1);
    expect_integer(goossql::bigint_add(lo, 1), 0, lo + 1);
    expect_integer(goossql::bigint_add(hi, -1), 0, hi - 1);

    expect_integer(goossql::bigint_sub(hi, 0), 0, hi);
    expect_integer(goossql::bigint_sub(lo, 0), 0, lo);
    expect_integer(goossql::bigint_sub(hi, -1), 1005, 0);
    expect_integer(goossql::bigint_sub(lo, 1), 1005, 0);
    expect_integer(goossql::bigint_sub(0, lo), 1005, 0);
    expect_integer(goossql::bigint_sub(hi, lo), 1005, 0);
    expect_integer(goossql::bigint_sub(lo, hi), 1005, 0);
    expect_integer(goossql::bigint_sub(lo, lo), 0, 0);
    expect_integer(goossql::bigint_sub(hi, hi), 0, 0);
    expect_integer(goossql::bigint_sub(-1, lo), 0, hi);
    expect_integer(goossql::bigint_sub(0, hi), 0, -hi);
    expect_integer(goossql::bigint_sub(lo, -1), 0, lo + 1);

    expect_integer(goossql::bigint_mul(hi, 0), 0, 0);
    expect_integer(goossql::bigint_mul(lo, 0), 0, 0);
    expect_integer(goossql::bigint_mul(0, lo), 0, 0);
    expect_integer(goossql::bigint_mul(0, 0), 0, 0);
    expect_integer(goossql::bigint_mul(lo, 1), 0, lo);
    expect_integer(goossql::bigint_mul(1, lo), 0, lo);
    expect_integer(goossql::bigint_mul(hi, 1), 0, hi);
    expect_integer(goossql::bigint_mul(hi, -1), 0, -hi);
    expect_integer(goossql::bigint_mul(-1, hi), 0, -hi);
    expect_integer(goossql::bigint_mul(lo, -1), 1005, 0);
    expect_integer(goossql::bigint_mul(-1, lo), 1005, 0);
    expect_integer(goossql::bigint_mul(lo, lo), 1005, 0);
    expect_integer(goossql::bigint_mul(hi, hi), 1005, 0);
    expect_integer(goossql::bigint_mul(hi, 2), 1005, 0);
    expect_integer(goossql::bigint_mul(2, hi), 1005, 0);
    expect_integer(goossql::bigint_mul(lo, 2), 1005, 0);
    expect_integer(goossql::bigint_mul(2, lo), 1005, 0);
    expect_integer(goossql::bigint_mul(-hi, -2), 1005, 0);
    expect_integer(goossql::bigint_mul(-2, -hi), 1005, 0);
    expect_integer(goossql::bigint_mul(-4611686018427387904, 2), 0, lo);
    expect_integer(goossql::bigint_mul(2, -4611686018427387904), 0, lo);
    expect_integer(goossql::bigint_mul(-4611686018427387905, 2), 1005, 0);
    expect_integer(goossql::bigint_mul(2, -4611686018427387905), 1005, 0);
    expect_integer(goossql::bigint_mul(-4611686018427387904, -2), 1005, 0);
    expect_integer(goossql::bigint_mul(-4611686018427387903, -2), 0, hi - 1);
    expect_integer(goossql::bigint_mul(3037000499, 3037000499), 0, 9223372030926249001);
    expect_integer(goossql::bigint_mul(-3037000499, -3037000499), 0, 9223372030926249001);
    expect_integer(goossql::bigint_mul(3037000500, 3037000500), 1005, 0);
    expect_integer(goossql::bigint_mul(-3037000500, 3037000500), 1005, 0);
    expect_integer(goossql::bigint_mul(3037000500, -3037000500), 1005, 0);
    expect_integer(goossql::bigint_mul(-3037000500, -3037000500), 1005, 0);

    expect_integer(goossql::bigint_neg(lo), 1005, 0);
    expect_integer(goossql::bigint_neg(hi), 0, -hi);
    expect_integer(goossql::bigint_neg(-hi), 0, hi);
    expect_integer(goossql::bigint_neg(0), 0, 0);
    expect_integer(goossql::bigint_abs(lo), 1005, 0);
    expect_integer(goossql::bigint_abs(lo + 1), 0, hi);
    expect_integer(goossql::bigint_abs(hi), 0, hi);
    expect_integer(goossql::bigint_abs(0), 0, 0);

    expect_integer(goossql::bigint_div(lo, -1), 1005, 0);
    expect_integer(goossql::bigint_div(lo, 0), 1005, 0);
    expect_integer(goossql::bigint_div(hi, 0), 1005, 0);
    expect_integer(goossql::bigint_div(0, 0), 1005, 0);
    expect_integer(goossql::bigint_div(lo, lo), 0, 1);
    expect_integer(goossql::bigint_div(hi, lo), 0, 0);
    expect_integer(goossql::bigint_div(-1, lo), 0, 0);
    expect_integer(goossql::bigint_div(lo, hi), 0, -1);
    expect_integer(goossql::bigint_div(lo, 1), 0, lo);
    expect_integer(goossql::bigint_div(lo, 2), 0, -4611686018427387904);
    expect_integer(goossql::bigint_div(lo, -2), 0, 4611686018427387904);
    expect_integer(goossql::bigint_div(-7, 3), 0, -2);
    expect_integer(goossql::bigint_div(7, -3), 0, -2);
    expect_integer(goossql::bigint_div(-7, -3), 0, 2);

    expect_integer(goossql::bigint_rem(lo, -1), 0, 0);
    expect_integer(goossql::bigint_rem(lo, 0), 1005, 0);
    expect_integer(goossql::bigint_rem(hi, 0), 1005, 0);
    expect_integer(goossql::bigint_rem(0, 0), 1005, 0);
    expect_integer(goossql::bigint_rem(lo, lo), 0, 0);
    expect_integer(goossql::bigint_rem(hi, lo), 0, hi);
    expect_integer(goossql::bigint_rem(-1, lo), 0, -1);
    expect_integer(goossql::bigint_rem(lo, hi), 0, -1);
    expect_integer(goossql::bigint_rem(lo, 1), 0, 0);
    expect_integer(goossql::bigint_rem(lo, -3), 0, -2);
    expect_integer(goossql::bigint_rem(-7, 3), 0, -1);
    expect_integer(goossql::bigint_rem(7, -3), 0, 1);
    expect_integer(goossql::bigint_rem(-7, -3), 0, -1);
}

fn test_small_integers() {
    for ai in 65 {
        let a = ai - 32;
        expect_integer(goossql::bigint_neg(a), 0, -a);
        expect_integer(goossql::bigint_abs(a), 0, if a < 0 { -a } else { a });
        for bi in 65 {
            let b = bi - 32;
            expect_integer(goossql::bigint_add(a, b), 0, a + b);
            expect_integer(goossql::bigint_sub(a, b), 0, a - b);
            expect_integer(goossql::bigint_mul(a, b), 0, a * b);
            if b != 0 {
                let q = a / b;
                let r = a - q * b;
                expect_integer(goossql::bigint_div(a, b), 0, q);
                expect_integer(goossql::bigint_rem(a, b), 0, r);
                assert(r == 0 || (r < 0) == (a < 0));
                assert(q * b + r == a);
            } else {
                expect_integer(goossql::bigint_div(a, b), 1005, 0);
                expect_integer(goossql::bigint_rem(a, b), 1005, 0);
            }
        }
    }
}

fn expect_utf8(bytes: const u8[:], status: i32, offset: i64, count: i64) {
    let result = goossql::utf8_validate(bytes);
    assert(result.status == status);
    assert(result.offset == offset);
    assert(result.count == count);
}

fn expect_decode(bytes: const u8[:], start: i64, status: i32, value: i64, next: i64) {
    let result = goossql::utf8_decode(bytes, start);
    assert(result.status == status);
    assert(result.offset == next);
    if status == 0 { assert(result.value == value); }
}

fn test_utf8_boundaries() {
    expect_utf8("", 0, 0, 0);
    expect_utf8("hello", 0, 5, 5);
    expect_utf8("A¢€😀", 0, 10, 4);
    expect_utf8("é", 0, 2, 1);
    expect_utf8("é", 0, 3, 2);
    let nul: u8[3] = [65, 0, 66];
    expect_utf8(nul, 0, 3, 3);
    expect_decode(nul, 1, 0, 0, 2);
    expect_decode("A¢€😀", 1, 0, 0xa2, 3);
    expect_decode("A¢€😀", 3, 0, 0x20ac, 6);
    expect_decode("A¢€😀", 6, 0, 0x1f600, 10);
    expect_decode("A¢€😀", 2, 1004, 0, 2);
    expect_decode("", 0, 1004, 0, 0);
    expect_decode("A", -1, 1004, 0, -1);
    expect_decode("A", 1, 1004, 0, 1);
    expect_decode("A", 9223372036854775807, 1004, 0, 9223372036854775807);
    expect_decode("A", -9223372036854775808, 1004, 0, -9223372036854775808);

    let bom: u8[3] = [0xef, 0xbb, 0xbf];
    let noncharacter: u8[3] = [0xef, 0xbf, 0xbf];
    let last: u8[4] = [0xf4, 0x8f, 0xbf, 0xbf];
    expect_utf8(bom, 0, 3, 1);
    expect_utf8(noncharacter, 0, 3, 1);
    expect_utf8(last, 0, 4, 1);

    let overlong2: u8[2] = [0xc0, 0x80];
    let overlong3: u8[3] = [0xe0, 0x9f, 0xbf];
    let overlong4: u8[4] = [0xf0, 0x8f, 0xbf, 0xbf];
    let surrogate_first: u8[3] = [0xed, 0xa0, 0x80];
    let surrogate_last: u8[3] = [0xed, 0xbf, 0xbf];
    let above_last: u8[4] = [0xf4, 0x90, 0x80, 0x80];
    let forbidden_lead: u8[4] = [0xf5, 0x80, 0x80, 0x80];
    let obsolete5: u8[5] = [0xf8, 0x88, 0x80, 0x80, 0x80];
    let obsolete6: u8[6] = [0xfc, 0x84, 0x80, 0x80, 0x80, 0x80];
    let cesu8: u8[6] = [0xed, 0xa0, 0xbd, 0xed, 0xb8, 0x80];
    expect_utf8(overlong2, 1004, 0, 0);
    expect_utf8(overlong3, 1004, 0, 0);
    expect_utf8(overlong4, 1004, 0, 0);
    expect_utf8(surrogate_first, 1004, 0, 0);
    expect_utf8(surrogate_last, 1004, 0, 0);
    expect_utf8(above_last, 1004, 0, 0);
    expect_utf8(forbidden_lead, 1004, 0, 0);
    expect_utf8(obsolete5, 1004, 0, 0);
    expect_utf8(obsolete6, 1004, 0, 0);
    expect_utf8(cesu8, 1004, 0, 0);

    let sequence2: u8[2] = [0xdf, 0xbf];
    let sequence3: u8[3] = [0xef, 0xbf, 0xbf];
    let sequence4: u8[4] = [0xf4, 0x8f, 0xbf, 0xbf];
    for length in 1..2 { expect_utf8(sequence2[..length], 1004, 0, 0); }
    for length in 1..3 { expect_utf8(sequence3[..length], 1004, 0, 0); }
    for length in 1..4 { expect_utf8(sequence4[..length], 1004, 0, 0); }
    let prefix_error: u8[7] = [0, 0xc2, 0xa2, 0xe2, 0x82, 0xac, 0xff];
    let prefix_truncated: u8[6] = [0xc2, 0xa2, 65, 0xf0, 0x90, 0x80];
    let bad_tail: u8[4] = [0xf0, 0x90, 65, 0x80];
    expect_utf8(prefix_error, 1004, 6, 3);
    expect_utf8(prefix_truncated, 1004, 3, 2);
    expect_utf8(bad_tail, 1004, 0, 0);
}

// All one- and two-byte inputs, with expectations from RFC 3629's byte
// grammar rather than a second decoder.
fn test_short_utf8_inputs() {
    var bytes: u8[2] = [0, 0];
    for first in 256 {
        bytes[0] = first as u8;
        if first <= 0x7f {
            expect_utf8(bytes[..1], 0, 1, 1);
            expect_decode(bytes[..1], 0, 0, first, 1);
        } else {
            expect_utf8(bytes[..1], 1004, 0, 0);
        }
        for second in 256 {
            bytes[1] = second as u8;
            if first <= 0x7f && second <= 0x7f {
                expect_utf8(bytes, 0, 2, 2);
            } else if first >= 0xc2 && first <= 0xdf && second >= 0x80 && second <= 0xbf {
                expect_utf8(bytes, 0, 2, 1);
            } else if first <= 0x7f {
                expect_utf8(bytes, 1004, 1, 1);
            } else {
                expect_utf8(bytes, 1004, 0, 0);
            }
        }
    }
}

// Independently encode every Unicode scalar; include U+0000, noncharacters,
// and the exact boundaries around the surrogate gap and encoding widths.
fn test_all_unicode_scalars() {
    var bytes: u8[4] = [0, 0, 0, 0];
    for scalar in 0x110000 {
        if scalar < 0xd800 || scalar > 0xdfff {
            let width: i64;
            if scalar < 0x80 {
                width = 1;
                bytes[0] = scalar as u8;
            } else if scalar < 0x800 {
                width = 2;
                bytes[0] = (0xc0 + scalar / 64) as u8;
                bytes[1] = (0x80 + scalar % 64) as u8;
            } else if scalar < 0x10000 {
                width = 3;
                bytes[0] = (0xe0 + scalar / 4096) as u8;
                bytes[1] = (0x80 + scalar / 64 % 64) as u8;
                bytes[2] = (0x80 + scalar % 64) as u8;
            } else {
                width = 4;
                bytes[0] = (0xf0 + scalar / 262144) as u8;
                bytes[1] = (0x80 + scalar / 4096 % 64) as u8;
                bytes[2] = (0x80 + scalar / 64 % 64) as u8;
                bytes[3] = (0x80 + scalar % 64) as u8;
            }
            expect_decode(bytes[..width], 0, 0, scalar, width);
            expect_utf8(bytes[..width], 0, width, 1);
        }
    }
}

// Exercise every constrained second-byte boundary and every possible
// continuation byte at each position, including malformed final bytes.
fn test_multibyte_utf8_grammar() {
    for lead in 0xe0..0xf0 {
        for second in 256 {
            let bytes: u8[3] = [lead as u8, second as u8, 0x80];
            let valid = if lead == 0xe0 {
                second >= 0xa0 && second <= 0xbf
            } else if lead == 0xed {
                second >= 0x80 && second <= 0x9f
            } else {
                second >= 0x80 && second <= 0xbf
            };
            if valid { expect_utf8(bytes, 0, 3, 1); }
            else { expect_utf8(bytes, 1004, 0, 0); }
        }
    }
    for lead in 0xf0..0xf5 {
        for second in 256 {
            let bytes: u8[4] = [lead as u8, second as u8, 0x80, 0x80];
            let valid = if lead == 0xf0 {
                second >= 0x90 && second <= 0xbf
            } else if lead == 0xf4 {
                second >= 0x80 && second <= 0x8f
            } else {
                second >= 0x80 && second <= 0xbf
            };
            if valid { expect_utf8(bytes, 0, 4, 1); }
            else { expect_utf8(bytes, 1004, 0, 0); }
        }
    }
    for position in 1..3 {
        for byte in 256 {
            let bytes: u8[3] = [0xe1, 0x80, 0x80];
            bytes[position] = byte as u8;
            if byte >= 0x80 && byte <= 0xbf { expect_utf8(bytes, 0, 3, 1); }
            else { expect_utf8(bytes, 1004, 0, 0); }
        }
    }
    for position in 1..4 {
        for byte in 256 {
            let bytes: u8[4] = [0xf1, 0x80, 0x80, 0x80];
            bytes[position] = byte as u8;
            if byte >= 0x80 && byte <= 0xbf { expect_utf8(bytes, 0, 4, 1); }
            else { expect_utf8(bytes, 1004, 0, 0); }
        }
    }
}

struct ScalarCancel { polls: i64 = 0, stop: i64 = 3, status: i32 = 1010 }
fn scalar_cancel(script: ScalarCancel&) -> i32 {
    script.polls += 1;
    return if script.polls == script.stop { script.status } else { 0 };
}
fn test_scalar_cancellation() {
    let bytes: u8[8192] = ['a';8192];
    var other: u8[8192] = ['a';8192];
    var meter = gs_work::unlimited(); meter.interval = 128;
    var script = ScalarCancel {};
    let validated = goossql::utf8_validate_metered(bytes,meter,script,scalar_cancel);
    assert(validated.status == 1010 && validated.offset == 256 && validated.count == 256);
    assert(script.polls == 3 && meter.status == 1010);
    meter = gs_work::unlimited(); meter.interval = 128;
    script = ScalarCancel {};
    assert(!gs_bytes::matches_metered(bytes,0,other,meter,script,scalar_cancel));
    assert(meter.status == 1010 && script.polls == 3);
    meter = gs_work::Meter { remaining: 256, interval: 128 };
    script = ScalarCancel { stop: 1000000 };
    assert(!gs_bytes::matches_metered(bytes,0,other,meter,script,scalar_cancel));
    assert(meter.status == 1011);
}
fn main() {
    test_scalar_cancellation();
    test_integer_boundaries();
    test_small_integers();
    test_utf8_boundaries();
    test_short_utf8_inputs();
    test_multibyte_utf8_grammar();
    test_all_unicode_scalars();
    print("scalar tests passed");
}
