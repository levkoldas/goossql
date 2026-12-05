import binary;
import goossql from "../../src";
import goossql.builtins;
import goossql.work;

fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn text(bytes: const u8[:]) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::TEXT), is_null: false, bytes: bytes };
}
fn blob(bytes: const u8[:]) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::BLOB), is_null: false, bytes: bytes };
}
fn temporal(tag: u16, value: i64) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_builtin::descriptor(tag), is_null: false, integer: value };
}
fn decimal(value: i64, precision: u8, scale: u8) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DECIMAL, precision: precision, scale: scale },
        is_null: false, integer: value };
}
fn real(value: f64) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::DOUBLE), is_null: false, real: value };
}
fn expect_integer(result: gs_value::ValueResult, expected: i64) {
    assert(result.status == 0 && !result.value.is_null && result.value.integer == expected);
    assert(gs_value::validate(result.value) == 0);
}
fn expect_bytes(result: gs_value::ValueResult, expected: const u8[:], tag: u16) {
    assert(result.status == 0 && !result.value.is_null && result.value.bytes == expected);
    assert(result.value.descriptor.tag == tag && gs_value::validate(result.value) == 0);
}
fn expect_null(result: gs_value::ValueResult, expected: gs_value::Type) {
    assert(result.status == 0 && result.value.is_null);
    assert(result.value.descriptor.tag == expected.tag && result.value.descriptor.precision == expected.precision &&
        result.value.descriptor.scale == expected.scale && result.value.descriptor.collation == expected.collation);
}
fn numeric_cases() {
    expect_integer(gs_builtin::abs(integer(-7)),7);
    assert(gs_builtin::abs(integer(-9223372036854775808)).status == 1005);
    expect_integer(gs_builtin::abs(decimal(-999999999999999999,18,18)),999999999999999999);
    assert(gs_builtin::abs(decimal(100,2,0)).status == 1005);
    assert(gs_builtin::abs(real(-2.5)).value.real == 2.5);
    assert(binary::bits_of_f64(gs_builtin::abs(real(-0.0)).value.real) == 0);
    assert(gs_builtin::abs(real(binary::f64_of_bits(0x7ff0000000000000))).status == 1005);
    assert(gs_builtin::sign(real(binary::f64_of_bits(0x7ff8000000000000))).status == 1005);
    expect_integer(gs_builtin::sign(integer(-9223372036854775808)),-1);
    expect_integer(gs_builtin::sign(integer(9223372036854775807)),1);
    expect_integer(gs_builtin::sign(integer(0)),0);
    expect_integer(gs_builtin::sign(real(-0.0)),0);
    expect_integer(gs_builtin::sign(real(-0.25)),-1);
    expect_integer(gs_builtin::sign(decimal(1,18,18)),1);
    assert(gs_builtin::abs(text("1")).status == 1004);
    expect_integer(gs_builtin::round(decimal(125,3,2),1),12);
    expect_integer(gs_builtin::round(decimal(135,3,2),1),14);
    expect_integer(gs_builtin::round(decimal(-125,3,2),1),-12);
    expect_integer(gs_builtin::round(decimal(-135,3,2),1),-14);
    expect_integer(gs_builtin::round(decimal(999,3,2),0),10);
    expect_integer(gs_builtin::round(decimal(1,1,0),17),100000000000000000);
    assert(gs_builtin::round(decimal(1,1,0),18).status == 1005);
    assert(gs_builtin::round(decimal(1,1,0),-1).status == 1004);
    assert(gs_builtin::round(decimal(1,1,0),19).status == 1004);
    assert(gs_builtin::round(integer(1),0).status == 1004);
    let quotient = gs_builtin::decimal_div(decimal(1,1,0),decimal(8,1,0),2);
    expect_integer(quotient,12);
    assert(quotient.value.descriptor.precision == 18 && quotient.value.descriptor.scale == 2);
    expect_integer(gs_builtin::decimal_div(decimal(3,1,0),decimal(8,1,0),2),38);
    expect_integer(gs_builtin::decimal_div(decimal(-3,1,0),decimal(8,1,0),2),-38);
    let zero = gs_builtin::decimal_div(decimal(1,1,0),decimal(0,1,0),2);
    assert(zero.status == 1005 && zero.subcode == gs_error::DIVIDE_BY_ZERO);
    assert(gs_builtin::decimal_div(decimal(1,1,0),decimal(1,1,0),19).status == 1004);
    let nil_decimal = gs_value::Value { descriptor: decimal(0,3,2).descriptor };
    expect_null(gs_builtin::abs(nil_decimal),nil_decimal.descriptor);
    expect_null(gs_builtin::sign(nil_decimal),gs_builtin::descriptor(gs_value::BIGINT));
    let rounded_type = gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: 4 };
    expect_null(gs_builtin::round(nil_decimal,4),rounded_type);
    expect_null(gs_builtin::decimal_div(nil_decimal,decimal(0,1,0),4),rounded_type);
    expect_null(gs_builtin::decimal_div(decimal(1,1,0),nil_decimal,4),rounded_type);
}
fn byte_cases() {
    var output: u8[64] = [0xcc;64];
    let sequence: u8[9] = ['A',0xc2,0xa2,0,0xf0,0x9f,0x98,0x80,'Z'];
    let source = text(sequence);
    expect_integer(gs_builtin::length(source),5);
    expect_integer(gs_builtin::octet_length(source),9);
    expect_integer(gs_builtin::length(blob(sequence)),9);
    expect_integer(gs_builtin::octet_length(blob(sequence)),9);
    expect_integer(gs_builtin::length(text("")),0);
    expect_bytes(gs_builtin::substring(source,integer(2),integer(3)),sequence[1..8],gs_value::TEXT);
    expect_bytes(gs_builtin::substring(source,integer(4)),sequence[4..],gs_value::TEXT);
    expect_bytes(gs_builtin::substring(source,integer(1),integer(9223372036854775807)),sequence,gs_value::TEXT);
    expect_bytes(gs_builtin::substring(source,integer(9223372036854775807),integer(3)),"",gs_value::TEXT);
    expect_bytes(gs_builtin::substring(source,integer(6),integer(1)),"",gs_value::TEXT);
    expect_bytes(gs_builtin::substring(source,integer(2),integer(0)),"",gs_value::TEXT);
    expect_bytes(gs_builtin::substring(blob(sequence),integer(2),integer(3)),sequence[1..4],gs_value::BLOB);
    assert(gs_builtin::substring(source,integer(0),integer(1)).status == 1005);
    assert(gs_builtin::substring(source,integer(-9223372036854775808),integer(1)).status == 1005);
    assert(gs_builtin::substring(source,integer(1),integer(-1)).status == 1005);
    assert(gs_builtin::substring(source,text("1"),integer(1)).status == 1004);
    expect_integer(gs_builtin::position(text(sequence[4..8]),source),4);
    expect_integer(gs_builtin::position(blob(sequence[4..8]),blob(sequence)),5);
    expect_integer(gs_builtin::position(text(sequence[3..4]),source),3);
    expect_integer(gs_builtin::position(text(""),source),1);
    expect_integer(gs_builtin::position(text(""),text("")),1);
    expect_integer(gs_builtin::position(text("q"),source),0);
    expect_integer(gs_builtin::position(text("long"),text("lo")),0);
    assert(gs_builtin::position(blob("A"),source).status == 1004);
    expect_bytes(gs_builtin::lower(text("Az ÉÖ"),output),"az ÉÖ",gs_value::TEXT);
    expect_bytes(gs_builtin::upper(text("aZ éö"),output),"AZ éö",gs_value::TEXT);
    expect_bytes(gs_builtin::lower(source,output),"a¢\0😀z",gs_value::TEXT);
    expect_bytes(gs_builtin::trim(text("  \t x\n  ")),"\t x\n",gs_value::TEXT);
    expect_bytes(gs_builtin::trim(text(" \0 ")),"\0",gs_value::TEXT);
    expect_bytes(gs_builtin::trim(text("   ")),"",gs_value::TEXT);
    expect_bytes(gs_builtin::trim(text(" x "))," x ",gs_value::TEXT);
    assert(gs_builtin::trim(blob(" ")).status == 1004);
    expect_bytes(gs_builtin::replace(text("aaaaa"),text("aa"),text("b"),output),"bba",gs_value::TEXT);
    expect_bytes(gs_builtin::replace(text("a¢¢z"),text("¢"),text("😀"),output),"a😀😀z",gs_value::TEXT);
    expect_bytes(gs_builtin::replace(text("x\0x"),text("\0"),text(""),output),"xx",gs_value::TEXT);
    expect_bytes(gs_builtin::replace(text("abc"),text("x"),text("z"),output),"abc",gs_value::TEXT);
    expect_bytes(gs_builtin::replace(text(""),text("x"),text("z"),output),"",gs_value::TEXT);
    assert(gs_builtin::replace(text(""),text(""),text("x"),output).status == 1005);
    expect_bytes(gs_builtin::concat(text("x\0"),text("¢😀"),output),"x\0¢😀",gs_value::TEXT);
    expect_bytes(gs_builtin::concat(text(""),text(""),output),"",gs_value::TEXT);
    let binary_bytes: u8[4] = [0,15,128,255];
    expect_bytes(gs_builtin::hex(blob(binary_bytes),output),"000f80ff",gs_value::TEXT);
    expect_bytes(gs_builtin::unhex(text("000F80fF"),output),binary_bytes,gs_value::BLOB);
    expect_bytes(gs_builtin::hex(blob(""),output),"",gs_value::TEXT);
    expect_bytes(gs_builtin::unhex(text(""),output),"",gs_value::BLOB);
    assert(gs_builtin::unhex(text("0"),output).status == 1005);
    assert(gs_builtin::unhex(text("0x"),output).status == 1005);
    assert(gs_builtin::unhex(text("00 0"),output).status == 1005);
    assert(gs_builtin::unhex(text("é"),output).status == 1005);
    assert(gs_builtin::unhex(text("0\0"),output).status == 1005);
    assert(gs_builtin::hex(text("a"),output).status == 1004);
    var small: u8[2] = [0xcc;2];
    assert(gs_builtin::lower(text("ABC"),small).status == 1011);
    assert(gs_builtin::upper(text("abc"),small).status == 1011);
    assert(gs_builtin::concat(text("a"),text("bc"),small).status == 1011);
    assert(gs_builtin::replace(text("aa"),text("a"),text("bb"),small).status == 1011);
    assert(gs_builtin::hex(blob("ab"),small).status == 1011);
    assert(gs_builtin::unhex(text("001122"),small).status == 1011);
    assert(gs_builtin::unhex(text("00zz"),small).status == 1005);
    assert(small[0] == 0xcc && small[1] == 0xcc);
    var alias: u8[4] = ['a','b','c','d'];
    assert(gs_builtin::lower(text(alias),alias).status == 1016);
    assert(gs_builtin::concat(text(alias[..2]),text("cd"),alias).status == 1016);
    assert(gs_builtin::replace(text(alias),text("a"),text("b"),alias).status == 1016);
    assert(gs_builtin::hex(blob(alias[..2]),alias).status == 1016);
    assert(gs_builtin::unhex(text(alias),alias).status == 1016);
    assert(alias == "abcd");
    let malformed: u8[2] = [0xc0,0x80];
    assert(gs_builtin::length(text(malformed)).status == 1004);
    assert(gs_builtin::lower(text(malformed),small).status == 1004);
    assert(gs_builtin::replace(text("a"),text(malformed),text("b"),small).status == 1004);
    assert(small[0] == 0xcc && small[1] == 0xcc);
    let nil_text = gs_value::Value { descriptor: source.descriptor };
    let nil_blob = gs_value::Value { descriptor: blob("").descriptor };
    let nil_integer = gs_value::Value {};
    expect_null(gs_builtin::length(nil_text),nil_integer.descriptor);
    expect_null(gs_builtin::octet_length(nil_blob),nil_integer.descriptor);
    expect_null(gs_builtin::substring(nil_text,integer(0),integer(-1)),nil_text.descriptor);
    expect_null(gs_builtin::substring(source,nil_integer,integer(1)),nil_text.descriptor);
    expect_null(gs_builtin::substring(source,integer(1),nil_integer),nil_text.descriptor);
    expect_null(gs_builtin::position(nil_text,source),nil_integer.descriptor);
    expect_null(gs_builtin::position(source,nil_text),nil_integer.descriptor);
    expect_null(gs_builtin::lower(nil_text,small),nil_text.descriptor);
    expect_null(gs_builtin::upper(nil_text,small),nil_text.descriptor);
    expect_null(gs_builtin::trim(nil_text),nil_text.descriptor);
    expect_null(gs_builtin::replace(nil_text,text(""),text("x"),small),nil_text.descriptor);
    expect_null(gs_builtin::replace(source,nil_text,text("x"),small),nil_text.descriptor);
    expect_null(gs_builtin::replace(source,text("a"),nil_text,small),nil_text.descriptor);
    expect_null(gs_builtin::concat(nil_text,source,small),nil_text.descriptor);
    expect_null(gs_builtin::concat(source,nil_text,small),nil_text.descriptor);
    expect_null(gs_builtin::hex(nil_blob,small),nil_text.descriptor);
    expect_null(gs_builtin::unhex(nil_text,small),nil_blob.descriptor);
    assert(small[0] == 0xcc && small[1] == 0xcc);
}
fn temporal_cases() {
    let first_day = temporal(gs_value::DATE,0);
    let last_day = temporal(gs_value::DATE,3652058);
    expect_integer(gs_builtin::date_add_days(first_day,integer(3652058)),3652058);
    expect_integer(gs_builtin::date_add_days(last_day,integer(-3652058)),0);
    assert(gs_builtin::date_add_days(first_day,integer(-1)).status == 1005);
    assert(gs_builtin::date_add_days(last_day,integer(1)).status == 1005);
    assert(gs_builtin::date_add_days(first_day,integer(-9223372036854775808)).status == 1005);
    assert(gs_builtin::date_add_days(last_day,integer(9223372036854775807)).status == 1005);
    expect_integer(gs_builtin::date_diff_days(last_day,first_day),3652058);
    expect_integer(gs_builtin::date_diff_days(first_day,last_day),-3652058);
    let first = temporal(gs_value::TIMESTAMP,gs_calendar::FIRST_TIMESTAMP);
    let last = temporal(gs_value::TIMESTAMP,gs_calendar::LAST_TIMESTAMP);
    let span = gs_calendar::LAST_TIMESTAMP - gs_calendar::FIRST_TIMESTAMP;
    expect_integer(gs_builtin::timestamp_add_micros(first,integer(span)),last.integer);
    expect_integer(gs_builtin::timestamp_add_micros(last,integer(-span)),first.integer);
    expect_integer(gs_builtin::timestamp_diff_micros(last,first),span);
    expect_integer(gs_builtin::timestamp_diff_micros(first,last),-span);
    assert(gs_builtin::timestamp_add_micros(first,integer(-1)).status == 1005);
    assert(gs_builtin::timestamp_add_micros(last,integer(1)).status == 1005);
    assert(gs_builtin::timestamp_add_micros(first,integer(-9223372036854775808)).status == 1005);
    assert(gs_builtin::timestamp_add_micros(last,integer(9223372036854775807)).status == 1005);
    assert(gs_builtin::date_diff_days(first_day,first).status == 1004);
    assert(gs_builtin::date_add_days(temporal(gs_value::DATE,-1),integer(1)).status == 1005);
    expect_integer(gs_builtin::extract(gs_builtin::YEAR,first_day),1);
    expect_integer(gs_builtin::extract(gs_builtin::YEAR,last_day),9999);
    expect_integer(gs_builtin::extract(gs_builtin::MONTH,last_day),12);
    expect_integer(gs_builtin::extract(gs_builtin::DAY,last_day),31);
    let before_epoch = temporal(gs_value::TIMESTAMP,-1);
    expect_integer(gs_builtin::extract(gs_builtin::YEAR,before_epoch),1969);
    expect_integer(gs_builtin::extract(gs_builtin::MONTH,before_epoch),12);
    expect_integer(gs_builtin::extract(gs_builtin::DAY,before_epoch),31);
    expect_integer(gs_builtin::extract(gs_builtin::HOUR,before_epoch),23);
    expect_integer(gs_builtin::extract(gs_builtin::MINUTE,before_epoch),59);
    expect_integer(gs_builtin::extract(gs_builtin::SECOND,before_epoch),59);
    expect_integer(gs_builtin::extract(gs_builtin::MICROSECOND,before_epoch),999999);
    expect_integer(gs_builtin::extract(gs_builtin::DAY,temporal(gs_value::TIMESTAMP,-86400000000)),31);
    expect_integer(gs_builtin::extract(gs_builtin::HOUR,temporal(gs_value::TIMESTAMP,-86400000000)),0);
    expect_integer(gs_builtin::extract(gs_builtin::YEAR,first),1);
    expect_integer(gs_builtin::extract(gs_builtin::MICROSECOND,last),999999);
    assert(gs_builtin::extract(gs_builtin::HOUR,first_day).status == 1004);
    assert(gs_builtin::extract(0,last).status == 1004);
    assert(gs_builtin::extract(8,last).status == 1004);
    assert(gs_builtin::extract(gs_builtin::YEAR,integer(1)).status == 1004);
    let nil_date = gs_value::Value { descriptor: first_day.descriptor };
    let nil_timestamp = gs_value::Value { descriptor: first.descriptor };
    let nil_integer = gs_value::Value {};
    expect_null(gs_builtin::date_add_days(nil_date,integer(1)),nil_date.descriptor);
    expect_null(gs_builtin::date_add_days(first_day,nil_integer),nil_date.descriptor);
    expect_null(gs_builtin::date_diff_days(nil_date,last_day),nil_integer.descriptor);
    expect_null(gs_builtin::date_diff_days(first_day,nil_date),nil_integer.descriptor);
    expect_null(gs_builtin::timestamp_add_micros(nil_timestamp,integer(1)),nil_timestamp.descriptor);
    expect_null(gs_builtin::timestamp_add_micros(first,nil_integer),nil_timestamp.descriptor);
    expect_null(gs_builtin::timestamp_diff_micros(nil_timestamp,last),nil_integer.descriptor);
    expect_null(gs_builtin::timestamp_diff_micros(first,nil_timestamp),nil_integer.descriptor);
    expect_null(gs_builtin::extract(gs_builtin::YEAR,nil_date),nil_integer.descriptor);
    var clock = gs_builtin::StatementClock {};
    assert(gs_builtin::current_timestamp(clock).status == 1016);
    assert(gs_builtin::capture_statement_clock(clock,gs_calendar::FIRST_TIMESTAMP - 1) == 1005);
    assert(!clock.initialized);
    assert(gs_builtin::capture_statement_clock(clock,-1) == 0);
    expect_integer(gs_builtin::current_timestamp(clock),-1);
    expect_integer(gs_builtin::current_timestamp(clock),-1);
    assert(gs_builtin::capture_statement_clock(clock,42) == 1016);
    expect_integer(gs_builtin::current_timestamp(clock),-1);
    clock.utc_micros = gs_calendar::LAST_TIMESTAMP + 1;
    assert(gs_builtin::current_timestamp(clock).status == 1005);
}
fn like_case(source: const u8[:], pattern: const u8[:], expected: i64,
             escape: const u8[:] = "", use_escape: bool = false) {
    var scratch: u8[64] = [0xcc;64];
    var work = gs_builtin::Work { remaining: 100000 };
    let result = gs_builtin::like(text(source),text(pattern),text(escape),use_escape,scratch,work);
    expect_integer(result,expected);
    assert(result.value.descriptor.tag == gs_value::BOOLEAN);
    assert(work.remaining < 100000);
}
fn like_cases() {
    like_case("","",1);
    like_case("","%%%",1);
    like_case("","_",0);
    like_case("a","",0);
    like_case("a","_",1);
    like_case("a","__",0);
    like_case("abc","a%c",1);
    like_case("abc","a%d",0);
    like_case("ab","a%%b",1);
    like_case("aaaaab","%a%a%a%a%c",0);
    like_case("aaaaab","%a%a%a%a%b",1);
    like_case("É","é",0);
    like_case("¢😀\0","___",1);
    like_case("¢😀\0","__",0);
    like_case("¢😀\0","¢%\0",1);
    like_case("%_!","!%!_!!",1,"!",true);
    like_case("a%","a¢%",1,"¢",true);
    like_case("😀","😀😀",1,"😀",true);
    like_case("%","%%",1,"%",true);
    like_case("_","__",1,"_",true);
    like_case("\0","\0\0",1,"\0",true);
    like_case("a\\b","a\\b",1);
    var scratch: u8[16] = [0xcc;16];
    var work = gs_builtin::Work { remaining: 100000 };
    assert(gs_builtin::like(text("a"),text("a!"),text("!"),true,scratch,work).status == 1005);
    assert(gs_builtin::like(text("a"),text("a"),text(""),true,scratch,work).status == 1005);
    assert(gs_builtin::like(text("a"),text("a"),text("ab"),true,scratch,work).status == 1005);
    assert(gs_builtin::like(blob("a"),text("a"),text(""),false,scratch,work).status == 1004);
    let malformed: u8[1] = [0xff];
    assert(gs_builtin::like(text(malformed),text("%"),text(""),false,scratch,work).status == 1004);
    assert(gs_builtin::like(text("a"),text(malformed),text(""),false,scratch,work).status == 1004);
    assert(gs_builtin::like(text("a"),text("a"),text(malformed),true,scratch,work).status == 1004);
    for byte in scratch { assert(byte == 0xcc); }
    work.remaining = 0;
    assert(gs_builtin::like(text("a"),text("%"),text(""),false,scratch,work).status == 1011);
    work.remaining = 20;
    assert(gs_builtin::like(text("aaaa"),text("____"),text(""),false,scratch,work).status == 1011);
    work.remaining = 100000;
    assert(gs_builtin::like(text("aaaa"),text("____"),text(""),false,scratch[..4],work).status == 1011);
    for byte in scratch { assert(byte == 0xcc); }
    var alias: u8[4] = ['a','b','c','d'];
    assert(gs_builtin::like(text(alias[..3]),text("%"),text(""),false,alias,work).status == 1016);
    assert(alias == "abcd");
    let nil_text = gs_value::Value { descriptor: text("").descriptor };
    let bool_type = gs_builtin::descriptor(gs_value::BOOLEAN);
    work.remaining = 0;
    expect_null(gs_builtin::like(nil_text,text("%"),text(""),false,scratch,work),bool_type);
    expect_null(gs_builtin::like(text("a"),nil_text,text(""),false,scratch,work),bool_type);
    expect_null(gs_builtin::like(text("a"),text("a"),nil_text,true,scratch,work),bool_type);
    // Exact deterministic budget: 4*(1+1)+1 validation units, then 2*2 cells.
    work.remaining = 13;
    expect_integer(gs_builtin::like(text("a"),text("_"),nil_text,false,scratch,work),1);
    assert(work.remaining == 0);
    work.remaining = 12;
    scratch[0] = 0xcc;
    assert(gs_builtin::like(text("a"),text("_"),text(""),false,scratch,work).status == 1011);
    assert(scratch[0] == 0xcc);
}
struct CancelScript {
    observed: const u8[:] = "",
    offset: i64 = 0,
    expected: u8 = 0,
    polls: i64 = 0,
    stop: i64 = 0,
    status: i32 = 1010
}
fn cancel_script(script: CancelScript&) -> i32 {
    script.polls += 1;
    if (script.stop != 0 && script.polls == script.stop) ||
       (script.observed.len != 0 && script.observed[script.offset] == script.expected) { return script.status; }
    return 0;
}
fn live_cancellation_cases() {
    var source: u8[8192] = ['A';8192];
    var output: u8[8192] = [0xcc;8192];
    var meter = gs_work::unlimited();
    meter.interval = 128;
    var script = CancelScript { observed: output, offset: 1024, expected: 'a' };
    let lowered = gs_builtin::lower_metered(text(source),output,meter,script,cancel_script);
    assert(lowered.status == 1010 && meter.status == 1010);
    assert(output[1024] == 'a' && output[2048] == 0xcc);
    let polls = script.polls;
    assert(gs_builtin::upper_metered(text(source),output,meter,script,cancel_script).status == 1010);
    assert(script.polls == polls);
    // Cancellation inside the LIKE DP row, after all validation/alias/init work.
    var scratch: u8[8193] = [0xcc;8193];
    var work = gs_builtin::Work { remaining: 1000000 };
    meter = gs_work::unlimited(); meter.interval = 128;
    script = CancelScript { observed: scratch, offset: 1024, expected: 1 };
    assert(gs_builtin::like_metered(text(source),text("%"),text(""),false,scratch,work,meter,script,cancel_script).status == 1010);
    assert(scratch[1024] == 1 && scratch[2048] == 0);
    // A mismatch helper must not turn cancellation/native errors into absence.
    meter = gs_work::unlimited(); meter.interval = 32;
    script = CancelScript { stop: 2 };
    assert(gs_builtin::position_metered(blob(source[..4096]),blob(source),meter,script,cancel_script).status == 1010);
    meter = gs_work::unlimited(); meter.interval = 32;
    script = CancelScript { stop: 2, status: 1009 };
    assert(gs_builtin::position_metered(blob(source[..4096]),blob(source),meter,script,cancel_script).status == 1009);
    meter = gs_work::Meter { remaining: 32, interval: 32 };
    script = CancelScript {};
    assert(gs_builtin::position_metered(blob(source[..4096]),blob(source),meter,script,cancel_script).status == 1011);
    assert(meter.status == 1011);
}
fn main() {
    live_cancellation_cases();
    numeric_cases();
    byte_cases();
    temporal_cases();
    like_cases();
    print("core scalar builtin boundary scenarios passed");
}
