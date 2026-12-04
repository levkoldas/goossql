import std;
import binary;
import goossql from "../../src";
import goossql.cast;
import goossql.value;
import goossql.calendar;
import goossql.work;

fn descriptor(tag: u16) -> gs_value::Type {
    return gs_value::Type {
        tag: tag, precision: if tag == gs_value::DECIMAL { 18 } else { 0 },
        scale: if tag == gs_value::DECIMAL { 2 } else { 0 },
        collation: if tag == gs_value::TEXT { 1 } else { 0 }
    };
}
fn integer(tag: u16, number: i64) -> gs_value::Value {
    return gs_value::Value { descriptor: descriptor(tag), is_null: false, integer: number };
}
fn real(number: f64) -> gs_value::Value {
    return gs_value::Value { descriptor: descriptor(gs_value::DOUBLE), is_null: false, real: number };
}
fn text(bytes: const u8[:]) -> gs_value::Value {
    return gs_value::Value { descriptor: descriptor(gs_value::TEXT), is_null: false, bytes: bytes };
}
fn fixed(coefficient: i64, precision: u8, scale: u8) -> gs_value::Value {
    return gs_value::Value {
        descriptor: gs_value::Type { tag: gs_value::DECIMAL, precision: precision, scale: scale },
        is_null: false, integer: coefficient
    };
}
fn sample(source: u16, destination: u16) -> gs_value::Value {
    if source == gs_value::DOUBLE { return real(1.25); }
    if source == gs_value::TEXT {
        if destination == gs_value::BOOLEAN { return text("TrUe"); }
        if destination == gs_value::BIGINT { return text("-12"); }
        if destination == gs_value::DOUBLE { return text("+1.25e2"); }
        if destination == gs_value::DECIMAL { return text("1.245"); }
        if destination == gs_value::DATE { return text("2000-02-29"); }
        if destination == gs_value::TIMESTAMP { return text("1970-01-01T01:00:00+01:00"); }
        return text("value");
    }
    if source == gs_value::BLOB {
        return gs_value::Value { descriptor: descriptor(source), is_null: false, bytes: "bytes" };
    }
    if source == gs_value::DECIMAL { return integer(source,125); }
    if source == gs_value::DATE { return integer(source,719162); }
    return integer(source,1);
}
fn expect_text(value: gs_value::Value, expected: const u8[:]) {
    var scratch: u8[64] = [0xa5;64];
    let result = gs_cast::cast(value,descriptor(gs_value::TEXT),scratch);
    assert(result.status == 0 && !result.value.is_null);
    assert(result.value.bytes == expected && result.required == expected.len);
    assert(result.value.descriptor.tag == gs_value::TEXT && result.value.descriptor.collation == 1);
    for i in expected.len..scratch.len { assert(scratch[i] == 0xa5); }
    // Every insufficient capacity returns the full size without partial writes.
    for capacity in expected.len {
        var short: u8[64] = [0xa5;64];
        let failed = gs_cast::cast(value,descriptor(gs_value::TEXT),short[..capacity]);
        assert(failed.status == 1011 && failed.required == expected.len);
        for byte in short { assert(byte == 0xa5); }
    }
    var exact: u8[64] = [0xa5;64];
    assert(gs_cast::cast(value,descriptor(gs_value::TEXT),exact[..expected.len]).status == 0);
}
fn expect_integer(value: gs_value::Value, target: gs_value::Type, expected: i64) {
    var scratch: u8[0] = [];
    let result = gs_cast::cast(value,target,scratch);
    assert(result.status == 0 && result.value.integer == expected && !result.value.is_null);
    assert(gs_cast::identical(result.value.descriptor,target));
}
fn expect_range(bytes: const u8[:], target: u16) {
    var scratch: u8[0] = [];
    assert(gs_cast::cast(text(bytes),descriptor(target),scratch).status == 1005);
}
struct NumericCancel { polls: i64 = 0, stop: i64 = 70, status: i32 = 1010 }
fn numeric_cancel(script: NumericCancel&) -> i32 {
    script.polls += 1;
    return if script.polls == script.stop { script.status } else { 0 };
}
fn numeric_cancellation_cases() {
    var source: u8[8192] = ['0';8192];
    var scratch: u8[0] = [];
    var meter = gs_work::unlimited(); meter.interval = 128;
    var script = NumericCancel {};
    // The first 64 polls validate TEXT; cancellation occurs in numeric parsing.
    assert(gs_cast::cast_metered(text(source),descriptor(gs_value::BIGINT),scratch,meter,script,numeric_cancel).status == 1010);
    assert(script.polls == 70 && meter.status == 1010);
    meter = gs_work::unlimited(); meter.interval = 128;
    script = NumericCancel {};
    assert(gs_cast::cast_metered(text(source),descriptor(gs_value::DOUBLE),scratch,meter,script,numeric_cancel).status == 1010);
    assert(script.polls == 70);
    meter = gs_work::unlimited(); meter.interval = 128;
    script = NumericCancel { stop: 134 };
    assert(gs_cast::cast_metered(text(source),descriptor(gs_value::DECIMAL),scratch,meter,script,numeric_cancel).status == 1010);
    assert(script.polls == 134);
    meter = gs_work::unlimited(); meter.interval = 128;
    script = NumericCancel { status: 1009 };
    assert(gs_cast::cast_metered(text(source),descriptor(gs_value::DECIMAL),scratch,meter,script,numeric_cancel).status == 1009);
    meter = gs_work::Meter { remaining: 9000, interval: 128 };
    script = NumericCancel { stop: 1000000 };
    assert(gs_cast::cast_metered(text(source),descriptor(gs_value::DOUBLE),scratch,meter,script,numeric_cancel).status == 1011);
    assert(meter.status == 1011);
    // A nonzero digit beyond bounded scratch still moves an exact halfway
    // decimal above its binary64 midpoint, rather than being silently dropped.
    let halfway = "1.00000000000000011102230246251565404236316680908203125";
    for i in halfway.len { source[i] = halfway[i]; }
    source[8191] = '1';
    let rounded = gs_cast::cast(text(source),descriptor(gs_value::DOUBLE),scratch);
    assert(rounded.status == 0 && binary::bits_of_f64(rounded.value.real) == 0x3ff0000000000001);
    var balanced: u8[8197] = ['0';8197];
    balanced[1] = '.'; balanced[8191] = '1';
    balanced[8192] = 'e'; balanced[8193] = '8'; balanced[8194] = '1'; balanced[8195] = '9'; balanced[8196] = '0';
    let exact = gs_cast::cast(text(balanced),descriptor(gs_value::DOUBLE),scratch);
    assert(exact.status == 0 && exact.value.real == 1.0);
}
fn main() {
    numeric_cancellation_cases();
    var scratch: u8[64] = [0;64];
    // Each bit denotes one explicitly supported destination, in tag order.
    let supported: u16[8] = [31,31,30,30,255,48,208,208];
    for source in 1..9 {
        for destination in 1..9 {
            let target = descriptor(destination as u16);
            let input = sample(source as u16,destination as u16);
            let result = gs_cast::cast(input,target,scratch);
            let allowed = (supported[source - 1] & (1 as u16 << (destination - 1))) != 0;
            assert(result.status == (if allowed { 0 } else { 1004 }));
            if allowed {
                assert(!result.value.is_null && gs_cast::identical(result.value.descriptor,target));
                assert(gs_value::validate(result.value) == 0);
            }
            let assigned = gs_cast::assign(input,target);
            let assignable = source == destination || (source == gs_value::BIGINT && destination == gs_value::DECIMAL);
            assert(assigned.status == (if assignable { 0 } else { 1004 }));
            if assignable { assert(gs_cast::identical(assigned.value.descriptor,target)); }
            let null_value = gs_value::Value { descriptor: descriptor(source as u16) };
            let null_cast = gs_cast::cast(null_value,target,scratch);
            let null_assign = gs_cast::assign(null_value,target);
            assert(null_cast.status == 0 && null_cast.value.is_null);
            assert(null_assign.status == 0 && null_assign.value.is_null);
            assert(gs_cast::identical(null_cast.value.descriptor,target));
            assert(gs_cast::identical(null_assign.value.descriptor,target));
        }
    }
    let bigint = descriptor(gs_value::BIGINT);
    let decimal = descriptor(gs_value::DECIMAL);
    let boolean = descriptor(gs_value::BOOLEAN);
    let floating = descriptor(gs_value::DOUBLE);
    let date = descriptor(gs_value::DATE);
    let timestamp = descriptor(gs_value::TIMESTAMP);
    let min = -9223372036854775808;
    let max = 9223372036854775807;
    expect_integer(text("-9223372036854775808"),bigint,min);
    expect_integer(text("+9223372036854775807"),bigint,max);
    expect_integer(text("-0"),bigint,0);
    expect_integer(text("0000123"),bigint,123);
    expect_integer(text("TRUE"),boolean,1);
    expect_integer(text("FaLsE"),boolean,0);
    expect_integer(integer(gs_value::BOOLEAN,0),bigint,0);
    expect_integer(integer(gs_value::BOOLEAN,1),decimal,100);
    expect_integer(integer(gs_value::BIGINT,0),boolean,0);
    expect_integer(integer(gs_value::BIGINT,1),boolean,1);
    assert(gs_cast::cast(integer(gs_value::BIGINT,-1),boolean,scratch).status == 1005);
    assert(gs_cast::cast(integer(gs_value::BIGINT,2),boolean,scratch).status == 1005);
    for bytes in ["", "+", "-", " 7", "7 ", "7\n", "1,000", "1.0", "1e0", "0x10", "9223372036854775808", "-9223372036854775809"] {
        expect_range(bytes,gs_value::BIGINT);
    }
    for bytes in ["", "1", "0", " true", "false ", "+true", "truth", "trué"] { expect_range(bytes,gs_value::BOOLEAN); }
    for bytes in ["", "+", "-", ".", "1e", "1e+", "1e-", "1e2x", " 1", "1 ", "1,2", "nan", "NaN", "inf", "-Infinity", "0x1p0", "1e309", "-1e309"] {
        expect_range(bytes,gs_value::DOUBLE);
    }
    for bytes in ["", "+", "-", ".", " 1", "1 ", "1,2", "1e0", "1.2.3", "99999999999999999"] {
        expect_range(bytes,gs_value::DECIMAL);
    }
    let embedded: u8[3] = ['1',0,'2'];
    expect_range(embedded,gs_value::BIGINT);
    expect_range(embedded,gs_value::DOUBLE);
    expect_range(embedded,gs_value::DECIMAL);
    expect_integer(text(".125"),decimal,12);
    expect_integer(text("1.245"),decimal,124);
    expect_integer(text("1.255"),decimal,126);
    expect_integer(text("-1.245"),decimal,-124);
    expect_integer(text("-1.255"),decimal,-126);
    expect_integer(text("+1."),decimal,100);
    expect_integer(fixed(1245,4,3),decimal,124);
    expect_integer(fixed(1255,4,3),decimal,126);
    expect_integer(fixed(-1255,4,3),decimal,-126);
    expect_integer(fixed(-199,3,2),bigint,-1);
    expect_integer(fixed(199,3,2),bigint,1);
    expect_integer(fixed(999999999999999999,18,0),bigint,999999999999999999);
    expect_integer(fixed(-999999999999999999,18,0),bigint,-999999999999999999);
    let small_decimal = gs_value::Type { tag: gs_value::DECIMAL, precision: 3, scale: 2 };
    assert(gs_cast::cast(text("9.995"),small_decimal,scratch).status == 1005);
    assert(gs_cast::cast(fixed(9995,4,3),small_decimal,scratch).status == 1005);
    assert(gs_cast::cast(integer(gs_value::BIGINT,max),decimal,scratch).status == 1005);
    assert(gs_cast::cast(integer(gs_value::BIGINT,min),decimal,scratch).status == 1005);
    let assigned = gs_cast::assign(integer(gs_value::BIGINT,9999999999999999),decimal);
    assert(assigned.status == 0 && assigned.value.integer == 999999999999999900);
    assert(gs_cast::assign(integer(gs_value::BIGINT,10000000000000000),decimal).status == 1005);
    assert(gs_cast::assign(integer(gs_value::BIGINT,-10000000000000000),decimal).status == 1005);
    assert(gs_cast::assign(fixed(100,3,2),decimal).status == 1004);
    assert(gs_cast::assign(fixed(10,18,1),decimal).status == 1004);
    assert(gs_cast::assign(fixed(0,18,1),decimal).status == 1004);
    expect_integer(fixed(100,3,2),decimal,100);
    expect_integer(fixed(10,18,1),decimal,100);
    expect_integer(real(1.99),bigint,1);
    expect_integer(real(-1.99),bigint,-1);
    expect_integer(real(-0.99),bigint,0);
    expect_integer(real(-9223372036854775808.0),bigint,min);
    expect_integer(real(binary::f64_of_bits(0x43dfffffffffffff)),bigint,9223372036854774784);
    assert(gs_cast::cast(real(9223372036854775808.0),bigint,scratch).status == 1005);
    assert(gs_cast::cast(real(binary::f64_of_bits(0xc3e0000000000001)),bigint,scratch).status == 1005);
    assert(gs_cast::cast(real(1e100),bigint,scratch).status == 1005);
    expect_integer(real(0.125),decimal,12);
    expect_integer(real(0.375),decimal,38);
    expect_integer(real(-0.125),decimal,-12);
    expect_integer(real(-0.375),decimal,-38);
    // Binary64 2.675 is below the decimal halfway point, unlike its short text.
    expect_integer(real(2.675),decimal,267);
    expect_integer(text("2.675"),decimal,268);
    expect_integer(real(binary::f64_of_bits(1)),decimal,0);
    expect_integer(real(binary::f64_of_bits(0x8000000000000001)),decimal,0);
    assert(gs_cast::cast(real(1e100),decimal,scratch).status == 1005);
    assert(gs_cast::cast(real(9.999),small_decimal,scratch).status == 1005);
    let rounded = gs_cast::cast(integer(gs_value::BIGINT,max),floating,scratch);
    assert(rounded.status == 0 && rounded.value.real == 9223372036854775808.0);
    let precise = gs_cast::cast(fixed(100000000000000005,18,17),floating,scratch);
    assert(precise.status == 0 && precise.value.real == 1.0);
    let parsed = gs_cast::cast(text("+.5e+2"),floating,scratch);
    assert(parsed.status == 0 && parsed.value.real == 50.0);
    assert(gs_cast::cast(text("-1e-99999"),floating,scratch).value.real == 0.0);
    expect_text(integer(gs_value::BOOLEAN,0),"false");
    expect_text(integer(gs_value::BOOLEAN,1),"true");
    expect_text(integer(gs_value::BIGINT,min),"-9223372036854775808");
    expect_text(integer(gs_value::BIGINT,max),"9223372036854775807");
    expect_text(integer(gs_value::BIGINT,0),"0");
    expect_text(fixed(12,5,3),"0.012");
    expect_text(fixed(-12,5,3),"-0.012");
    expect_text(fixed(0,18,18),"0.000000000000000000");
    expect_text(fixed(-999999999999999999,18,18),"-0.999999999999999999");
    expect_text(fixed(100,3,2),"1.00");
    expect_text(fixed(123,3,0),"123");
    expect_text(real(1.0),"1.0");
    expect_text(real(-0.0),"0.0");
    let float_bits: u64[12] = [1,0x8000000000000001,0x0010000000000000,0x000fffffffffffff,
        0x3fb999999999999a,0x3ff0000000000001,0x3fefffffffffffff,0x433fffffffffffff,
        0x43e0000000000000,0x7fefffffffffffff,0xffefffffffffffff,0x8000000000000000];
    for bits in float_bits {
        var output: u8[32] = [0;32];
        let rendered = gs_cast::cast(real(binary::f64_of_bits(bits)),descriptor(gs_value::TEXT),output);
        assert(rendered.status == 0 && rendered.required <= 32);
        let reparsed = gs_cast::cast(rendered.value,floating,scratch);
        assert(reparsed.status == 0);
        assert(binary::bits_of_f64(reparsed.value.real) == (if bits == 0x8000000000000000 { 0 } else { bits }));
    }
    expect_integer(text("0001-01-01"),date,0);
    expect_integer(text("9999-12-31"),date,3652058);
    expect_integer(text("2000-02-29"),date,gs_calendar::date(2000,2,29).value);
    for bytes in ["0000-01-01", "10000-01-01", "1900-02-29", "2024-04-31", "2024-1-01", "2024-01-01 ", " 2024-01-01"] {
        expect_range(bytes,gs_value::DATE);
    }
    expect_integer(text("1970-01-01T01:00:00+01:00"),timestamp,0);
    expect_integer(text("1969-12-31T23:00:00-01:00"),timestamp,0);
    expect_integer(text("1970-01-01t00:00:00.1z"),timestamp,100000);
    expect_integer(text("1970-01-01T00:30:00+01:00"),timestamp,-1800000000);
    expect_integer(text("0001-01-01T00:00:00Z"),timestamp,gs_calendar::FIRST_TIMESTAMP);
    expect_integer(text("9999-12-31T23:59:59.999999Z"),timestamp,gs_calendar::LAST_TIMESTAMP);
    for bytes in ["1970-01-01T00:00:00", "1970-01-01 00:00:00Z", "1970-01-01T24:00:00Z", "1970-01-01T00:00:60Z",
        "1970-01-01T00:00:00.Z", "1970-01-01T00:00:00.1234567Z", "1970-01-01T00:00:00+24:00", "1970-01-01T00:00:00+00:60",
        "1970-01-01T00:00:00Zx", "0001-01-01T00:00:00+00:01", "9999-12-31T23:59:59-00:01", "1900-02-29T00:00:00Z"] {
        expect_range(bytes,gs_value::TIMESTAMP);
    }
    expect_integer(integer(gs_value::DATE,0),timestamp,gs_calendar::FIRST_TIMESTAMP);
    expect_integer(integer(gs_value::DATE,3652058),timestamp,253402214400000000);
    expect_integer(integer(gs_value::DATE,719162),timestamp,0);
    expect_integer(integer(gs_value::TIMESTAMP,-1),date,719161);
    expect_integer(integer(gs_value::TIMESTAMP,-86400000000),date,719161);
    expect_integer(integer(gs_value::TIMESTAMP,-86400000001),date,719160);
    expect_integer(integer(gs_value::TIMESTAMP,0),date,719162);
    expect_integer(integer(gs_value::TIMESTAMP,86399999999),date,719162);
    expect_integer(integer(gs_value::TIMESTAMP,gs_calendar::FIRST_TIMESTAMP),date,0);
    expect_integer(integer(gs_value::TIMESTAMP,gs_calendar::LAST_TIMESTAMP),date,3652058);
    expect_text(integer(gs_value::DATE,0),"0001-01-01");
    expect_text(integer(gs_value::DATE,3652058),"9999-12-31");
    expect_text(integer(gs_value::TIMESTAMP,-1),"1969-12-31T23:59:59.999999Z");
    expect_text(integer(gs_value::TIMESTAMP,0),"1970-01-01T00:00:00.000000Z");
    expect_text(integer(gs_value::TIMESTAMP,100000),"1970-01-01T00:00:00.100000Z");
    expect_text(integer(gs_value::TIMESTAMP,gs_calendar::FIRST_TIMESTAMP),"0001-01-01T00:00:00.000000Z");
    expect_text(integer(gs_value::TIMESTAMP,gs_calendar::LAST_TIMESTAMP),"9999-12-31T23:59:59.999999Z");
    let zone = gs_cast::cast(text("2000-01-01T01:02:03.000004+02:30"),timestamp,scratch);
    assert(zone.status == 0);
    expect_text(zone.value,"1999-12-31T22:32:03.000004Z");
    let utf8: u8[8] = [0,0x41,0xc3,0xa9,0xf0,0x9f,0x98,0x80];
    let blob = gs_cast::cast(text(utf8),descriptor(gs_value::BLOB),scratch);
    assert(blob.status == 0 && blob.value.bytes == utf8);
    let decoded = gs_cast::cast(blob.value,descriptor(gs_value::TEXT),scratch[..0]);
    assert(decoded.status == 0 && decoded.value.bytes == utf8);
    let malformed: u8[4][5] = [[0xc0,0x80,0,0],[0xed,0xa0,0x80,0],[0xf4,0x90,0x80,0x80],[0x80,0,0,0],[0xe2,0x82,0,0]];
    for bytes in malformed {
        let invalid = gs_value::Value { descriptor: descriptor(gs_value::BLOB), is_null: false, bytes: bytes };
        assert(gs_cast::cast(invalid,descriptor(gs_value::TEXT),scratch).status == 1004);
        assert(gs_cast::cast(invalid,descriptor(gs_value::BLOB),scratch).status == 0);
    }
    let nonfinite: u64[3] = [0x7ff0000000000000,0xfff0000000000000,0x7ff8000000000000];
    for bits in nonfinite {
        assert(gs_cast::cast(real(binary::f64_of_bits(bits)),bigint,scratch).status == 1005);
        assert(gs_cast::assign(real(binary::f64_of_bits(bits)),floating).status == 1005);
    }
    assert(gs_cast::cast(integer(gs_value::DATE,-1),date,scratch).status == 1005);
    assert(gs_cast::cast(integer(gs_value::TIMESTAMP,gs_calendar::LAST_TIMESTAMP + 1),timestamp,scratch).status == 1005);
    let invalid_target = gs_value::Type { tag: gs_value::DECIMAL, precision: 0 };
    assert(gs_cast::cast(text("1"),invalid_target,scratch).status == 1004);
    assert(gs_cast::assign(gs_value::Value {},invalid_target).status == 1004);
    print("explicit cast and exact assignment scenarios passed");
}
