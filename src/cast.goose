import std;
import binary;
import .value;
import .decimal;
import .calendar;
import .unicode;
import .work;
namespace gs_cast;

// PDF section 10: explicit casts and assignment are separate operations.
// Text grammar follows RFC 3339 section 5.6 and RFC 3629 section 4:
// https://www.rfc-editor.org/rfc/rfc3339#section-5.6
// https://www.rfc-editor.org/rfc/rfc3629#section-4
// Goose v2026.4 docs/stdlib.md, Strings: parse_flt is correctly rounded;
// plain format produces the shortest binary64 round-trip representation.
// All variable-size results borrow input or caller scratch, never local storage.
const TYPE: i32 = 1004;
const RANGE: i32 = 1005;
const LIMIT: i32 = 1011;
struct CastResult { status: i32 = 0, value: gs_value::Value = gs_value::Value {}, required: i64 = 0, subcode: u32 = 0 }
struct RenderResult { status: i32 = 0, required: i64 = 0 }

fn identical(a: gs_value::Type, b: gs_value::Type) -> bool {
    return a.tag == b.tag && a.precision == b.precision && a.scale == b.scale && a.collation == b.collation;
}
fn decimal(value: gs_value::Value) -> goossql::Decimal {
    return goossql::Decimal { value.integer,value.descriptor.precision,value.descriptor.scale };
}
fn assign(value: gs_value::Value, target: gs_value::Type) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return assign_metered(value,target,meter,context,gs_work::uninterrupted);
}
fn assign_metered<Ctx,Poll>(value: gs_value::Value, target: gs_value::Type, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    if !gs_value::valid_type(target) { return gs_value::ValueResult { status: TYPE }; }
    let validation = gs_value::validation_metered(value,meter,context,Poll);
    if validation.status != 0 { return gs_value::ValueResult { status: validation.status, subcode: validation.subcode }; }
    if value.is_null { return gs_value::ValueResult { value: gs_value::Value { descriptor: target } }; }
    if identical(value.descriptor,target) { return gs_value::ValueResult { value: value }; }
    if value.descriptor.tag != gs_value::BIGINT || target.tag != gs_value::DECIMAL {
        return gs_value::ValueResult { status: TYPE };
    }
    let converted = goossql::decimal_from_bigint(value.integer,target.precision,target.scale);
    if converted.status != 0 { return gs_value::ValueResult { status: converted.status }; }
    return gs_value::ValueResult { value: gs_value::Value {
        descriptor: target, is_null: false, integer: converted.value.coefficient
    } };
}
fn digits(magnitude: u64) -> i64 {
    var remaining = magnitude;
    var count: i64 = 1;
    while remaining >= 10 { remaining /= 10; count += 1; }
    return count;
}
fn write_digits(output: u8[:], magnitude: u64) {
    var remaining = magnitude;
    for i in output.len {
        output[output.len - 1 - i] = '0' + (remaining % 10) as u8;
        remaining /= 10;
    }
}
fn write_date(output: u8[:], ordinal: i64) {
    let civil = gs_calendar::civil(ordinal).value;
    write_digits(output[..4],civil.year as u64);
    output[4] = '-';
    write_digits(output[5..7],civil.month as u64);
    output[7] = '-';
    write_digits(output[8..10],civil.day as u64);
}
fn timestamp_day(micros: i64) -> i64 {
    var day = micros / gs_calendar::DAY_MICROS;
    if micros < 0 && micros % gs_calendar::DAY_MICROS != 0 { day -= 1; }
    return day + gs_calendar::UNIX_DAY;
}
// The caller is told the complete size before any output is written. The
// bounded 32-byte double builder covers sign, 17 digits, point and exponent;
// other renderers write directly to caller memory. O(1) time/space, no heap.
fn render_validated(value: gs_value::Value, output: u8[:]) -> RenderResult {
    let tag = value.descriptor.tag;
    if tag == gs_value::DOUBLE {
        var text: u8[..32] = [];
        format(text,if value.real == 0.0 { 0.0 } else { value.real });
        if output.len < text.len { return RenderResult { LIMIT,text.len }; }
        for i in text.len { output[i] = text[i]; }
        return RenderResult { required: text.len };
    }
    if tag == gs_value::BOOLEAN {
        let text = if value.integer == 0 { "false" } else { "true" };
        if output.len < text.len { return RenderResult { LIMIT,text.len }; }
        for i in text.len { output[i] = text[i]; }
        return RenderResult { required: text.len };
    }
    if tag == gs_value::BIGINT || tag == gs_value::DECIMAL {
        var magnitude = goossql::decimal_magnitude(value.integer);
        let scale: i64 = if tag == gs_value::DECIMAL { value.descriptor.scale } else { 0 };
        let count = digits(magnitude);
        let padded = if count > scale { count } else { scale + 1 };
        let negative: i64 = if value.integer < 0 { 1 } else { 0 };
        let required = padded + negative + (if scale > 0 { 1 } else { 0 });
        if output.len < required { return RenderResult { LIMIT,required }; }
        if negative != 0 { output[0] = '-'; }
        for i in required - negative {
            let position = required - 1 - i;
            if scale > 0 && i == scale { output[position] = '.'; }
            else { output[position] = '0' + (magnitude % 10) as u8; magnitude /= 10; }
        }
        return RenderResult { required: required };
    }
    if tag == gs_value::DATE || tag == gs_value::TIMESTAMP {
        let required: i64 = if tag == gs_value::DATE { 10 } else { 27 };
        if output.len < required { return RenderResult { LIMIT,required }; }
        if tag == gs_value::DATE { write_date(output[..10],value.integer); }
        else {
            write_date(output[..10],timestamp_day(value.integer));
            let time = value.integer % gs_calendar::DAY_MICROS;
            output[10] = 'T';
            write_digits(output[11..13],(time / 3600000000) as u64);
            output[13] = ':';
            write_digits(output[14..16],(time / 60000000 % 60) as u64);
            output[16] = ':';
            write_digits(output[17..19],(time / 1000000 % 60) as u64);
            output[19] = '.';
            write_digits(output[20..26],(time % 1000000) as u64);
            output[26] = 'Z';
        }
        return RenderResult { required: required };
    }
    return RenderResult { status: TYPE };
}
fn ascii_equal(text: const u8[:], word: const u8[:]) -> bool {
    if text.len != word.len { return false; }
    for i in text.len {
        var c = text[i];
        if c >= 'A' && c <= 'Z' { c += 32; }
        if c != word[i] { return false; }
    }
    return true;
}
// Strict numeric scanners: O(text.len) time, O(1) storage, no native scan
// receives unbounded input. False leaves syntax/range separate from meter.status.
fn parse_bigint_metered<Ctx,Poll>(text: const u8[:], meter: gs_work::Meter&, context: Ctx&) -> i64, bool {
    if meter.status != 0 { return 0, false; }
    var offset: i64 = 0;
    var negative = false;
    if text.len > 0 && (text[0] == '+' || text[0] == '-') {
        negative = text[0] == '-'; offset = 1;
    }
    if offset == text.len { return 0, false; }
    // Accumulate negatively: MIN has no positive signed counterpart.
    let minimum: i64 = -9223372036854775808;
    var value: i64 = 0;
    while offset < text.len {
        if !gs_work::spend(meter,context,1,Poll) { return 0, false; }
        let c = text[offset];
        if c < '0' || c > '9' { return 0, false; }
        let digit = (c - '0') as i64;
        if value < (minimum + digit) / 10 { return 0, false; }
        value = value * 10 - digit;
        offset += 1;
    }
    if !negative {
        if value == minimum { return 0, false; }
        value = -value;
    }
    return value, true;
}
// Every binary64 rounding midpoint is an integer times 2^-1075. Its
// terminating decimal has <=768 significant digits (54 binary numerator
// bits plus 1075 powers of five). Keeping 800 digits and one sticky digit
// therefore preserves its side of every midpoint, including exact ties.
// The stdlib's correctly-rounded parser sees <=824 bytes, never the payload.
// IEEE 754 binary64 layout: https://docs.oracle.com/cd/E19059-01/stud.10/819-0499/ncg_math.html
fn parse_double_metered<Ctx,Poll>(text: const u8[:], meter: gs_work::Meter&, context: Ctx&) -> f64, bool {
    if meter.status != 0 { return 0.0, false; }
    if text.len > gs_value::MAX_VALUE_BYTES { meter.status = LIMIT; return 0.0, false; }
    var canonical: u8[..824] = [];
    var offset: i64 = 0;
    var negative = false;
    if text.len > 0 && (text[0] == '+' || text[0] == '-') {
        negative = text[0] == '-'; offset = 1;
    }
    canonical.push(if negative { '-' } else { '+' });
    var point = false;
    var any_digit = false;
    var fractional: i64 = 0;
    var significant: i64 = 0;
    var kept: i64 = 0;
    var sticky = false;
    while offset < text.len {
        if !gs_work::spend(meter,context,1,Poll) { return 0.0, false; }
        let c = text[offset];
        if c == '.' && !point { point = true; offset += 1; continue; }
        if c < '0' || c > '9' { break; }
        any_digit = true;
        if point { fractional += 1; }
        if c != '0' || significant != 0 {
            significant += 1;
            if kept < 800 { canonical.push(c); kept += 1; }
            else if c != '0' { sticky = true; }
        }
        offset += 1;
    }
    if !any_digit { return 0.0, false; }
    var exponent: i64 = 0;
    if offset < text.len && (text[offset] == 'e' || text[offset] == 'E') {
        offset += 1;
        var exponent_negative = false;
        if offset < text.len && (text[offset] == '+' || text[offset] == '-') {
            exponent_negative = text[offset] == '-'; offset += 1;
        }
        let start = offset;
        // More than the payload's length cannot be cancelled by its point.
        let bound = text.len + 1000;
        while offset < text.len {
            if !gs_work::spend(meter,context,1,Poll) { return 0.0, false; }
            let c = text[offset];
            if c < '0' || c > '9' { return 0.0, false; }
            if exponent < bound { exponent = exponent * 10 + (c - '0') as i64; }
            offset += 1;
        }
        if offset == start { return 0.0, false; }
        if exponent_negative { exponent = -exponent; }
    }
    if offset != text.len { return 0.0, false; }
    if significant == 0 { return 0.0, true; }
    exponent -= fractional;
    let order = exponent + significant - 1;
    if order > 308 { return 0.0, false; }
    if order < -324 { return 0.0, true; }
    exponent += significant - kept;
    if sticky { canonical.push('1'); exponent -= 1; }
    canonical.push('e');
    format_int(canonical,exponent,10,0,'0');
    // Bounded numerical conversion, independent of the original input length.
    if !gs_work::spend(meter,context,1,Poll) { return 0.0, false; }
    let value, valid = parse_flt(canonical);
    if !valid || (binary::bits_of_f64(value) >> 52) & 0x7ff == 0x7ff { return 0.0, false; }
    return if value == 0.0 { 0.0 } else { value }, true;
}
// Scratch is used only for scalar-to-TEXT rendering. On LIMIT required gives
// the exact necessary capacity and scratch is untouched; success slices only
// its initialized prefix. Identity and TEXT/BLOB conversions borrow input.
fn cast(value: gs_value::Value, target: gs_value::Type, scratch: u8[:]) -> CastResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return cast_metered(value,target,scratch,meter,context,gs_work::uninterrupted);
}
fn cast_metered<Ctx,Poll>(value: gs_value::Value, target: gs_value::Type, scratch: u8[:], meter: gs_work::Meter&, context: Ctx&) -> CastResult {
    if meter.status != 0 { return CastResult { status: meter.status }; }
    if !gs_value::valid_type(target) { return CastResult { status: TYPE }; }
    let validation = gs_value::validation_metered(value,meter,context,Poll);
    if validation.status != 0 { return CastResult { status: validation.status, subcode: validation.subcode }; }
    var result = gs_value::Value { descriptor: target, is_null: value.is_null };
    if value.is_null { return CastResult { value: result }; }
    let source = value.descriptor.tag;
    let destination = target.tag;
    if identical(value.descriptor,target) { return CastResult { value: value }; }
    if destination == gs_value::TEXT {
        if source == gs_value::BLOB {
            let validated = gs_value::text_validation_metered(value.bytes,meter,context,Poll);
            if validated.status != 0 { return CastResult { status: validated.status, subcode: validated.subcode }; }
            result.bytes = value.bytes;
            return CastResult { value: result };
        }
        let rendered = render_validated(value,scratch);
        if rendered.status != 0 { return CastResult { status: rendered.status, required: rendered.required }; }
        result.bytes = scratch[..rendered.required];
        return CastResult { value: result, required: rendered.required };
    }
    if source == gs_value::TEXT {
        if destination == gs_value::BLOB { result.bytes = value.bytes; }
        else if destination == gs_value::BOOLEAN {
            if ascii_equal(value.bytes,"true") { result.integer = 1; }
            else if ascii_equal(value.bytes,"false") { result.integer = 0; }
            else { return CastResult { status: RANGE }; }
        } else if destination == gs_value::BIGINT {
            let integer, valid = parse_bigint_metered(value.bytes,meter,context,Poll);
            if meter.status != 0 { return CastResult { status: meter.status }; }
            if !valid { return CastResult { status: RANGE }; }
            result.integer = integer;
        } else if destination == gs_value::DOUBLE {
            let real, valid = parse_double_metered(value.bytes,meter,context,Poll);
            if meter.status != 0 { return CastResult { status: meter.status }; }
            if !valid || (binary::bits_of_f64(real) >> 52) & 0x7ff == 0x7ff { return CastResult { status: RANGE }; }
            result.real = if real == 0.0 { 0.0 } else { real };
        } else if destination == gs_value::DECIMAL {
            let converted = goossql::decimal_parse_metered(value.bytes,target.precision,target.scale,meter,context,Poll);
            if meter.status != 0 { return CastResult { status: meter.status }; }
            if converted.status != 0 { return CastResult { status: RANGE }; }
            result.integer = converted.value.coefficient;
        } else {
            let converted = if destination == gs_value::DATE { gs_calendar::parse_date(value.bytes) }
                else { gs_calendar::parse_timestamp(value.bytes) };
            if converted.status != 0 { return CastResult { status: RANGE }; }
            result.integer = converted.value;
        }
        return CastResult { value: result };
    }
    if destination == gs_value::DECIMAL {
        var converted = goossql::DecimalResult {};
        if source == gs_value::BIGINT || source == gs_value::BOOLEAN {
            converted = goossql::decimal_from_bigint(value.integer,target.precision,target.scale);
        } else if source == gs_value::DOUBLE {
            converted = goossql::decimal_from_double(value.real,target.precision,target.scale);
        } else if source == gs_value::DECIMAL {
            converted = goossql::decimal_rescale(decimal(value),target.precision,target.scale);
        } else { return CastResult { status: TYPE }; }
        if converted.status != 0 { return CastResult { status: converted.status }; }
        result.integer = converted.value.coefficient;
        return CastResult { value: result };
    }
    if destination == gs_value::BIGINT {
        if source == gs_value::BOOLEAN { result.integer = value.integer; }
        else if source == gs_value::DOUBLE {
            // BIGINT_MAX rounds to 2^63 in binary64. The upper test MUST be
            // exclusive against 2^63, before native truncating conversion.
            if value.real < -9223372036854775808.0 || value.real >= 9223372036854775808.0 {
                return CastResult { status: RANGE };
            }
            result.integer = value.real as! i64;
        } else if source == gs_value::DECIMAL {
            var divisor: i64 = 1;
            for i in value.descriptor.scale { divisor *= 10; }
            result.integer = value.integer / divisor;
        } else { return CastResult { status: TYPE }; }
        return CastResult { value: result };
    }
    if destination == gs_value::BOOLEAN && source == gs_value::BIGINT {
        if value.integer != 0 && value.integer != 1 { return CastResult { status: RANGE }; }
        result.integer = value.integer;
        return CastResult { value: result };
    }
    if destination == gs_value::DOUBLE {
        if source == gs_value::BIGINT || source == gs_value::BOOLEAN { result.real = value.integer; }
        else if source == gs_value::DECIMAL {
            // Parsing exact fixed-scale decimal avoids two binary roundings
            // from first converting the coefficient and then dividing it.
            var text: u8[32] = [0;32];
            let rendered = render_validated(value,text);
            if rendered.status != 0 { return CastResult { status: rendered.status }; }
            let real, valid = parse_flt(text[..rendered.required]);
            if !valid { return CastResult { status: RANGE }; }
            result.real = real;
        } else { return CastResult { status: TYPE }; }
        return CastResult { value: result };
    }
    if source == gs_value::DATE && destination == gs_value::TIMESTAMP {
        result.integer = (value.integer - gs_calendar::UNIX_DAY) * gs_calendar::DAY_MICROS;
        return CastResult { value: result };
    }
    if source == gs_value::TIMESTAMP && destination == gs_value::DATE {
        result.integer = timestamp_day(value.integer);
        return CastResult { value: result };
    }
    return CastResult { status: TYPE };
}
