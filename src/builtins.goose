import .value;
import .integer;
import .decimal;
import .calendar;
import .unicode;
import .bytes;
import .work;
import .error;
import std;
namespace gs_builtin;

// Specification §10. Results borrow an input or the supplied output prefix;
// no scratch reference escapes. Output may be larger than required. Mutable
// output must be disjoint from inputs; aliasing is rejected before any writes.
// All ordinary arguments are already evaluated; CASE/COALESCE/NULLIF evaluation
// and literal-scale enforcement belong to binding/execution, not this kernel.
const TYPE: i32 = 1004;
const RANGE: i32 = 1005;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const YEAR: u8 = 1;
const MONTH: u8 = 2;
const DAY: u8 = 3;
const HOUR: u8 = 4;
const MINUTE: u8 = 5;
const SECOND: u8 = 6;
const MICROSECOND: u8 = 7;

fn descriptor(tag: u16) -> gs_value::Type {
    return gs_value::Type { tag: tag, collation: if tag == gs_value::TEXT { 1 } else { 0 } };
}
fn null_result(result_type: gs_value::Type) -> gs_value::ValueResult {
    return gs_value::ValueResult { value: gs_value::Value { descriptor: result_type } };
}
fn integer_result(result_type: gs_value::Type, value: i64) -> gs_value::ValueResult {
    return gs_value::ValueResult { value: gs_value::Value { descriptor: result_type, is_null: false, integer: value } };
}
fn bytes_result(result_type: gs_value::Type, bytes: const u8[:]) -> gs_value::ValueResult {
    return gs_value::ValueResult { value: gs_value::Value { descriptor: result_type, is_null: false, bytes: bytes } };
}
fn require(value: gs_value::Value, tag: u16) -> i32 {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return require_metered(value,tag,meter,context,gs_work::uninterrupted);
}
fn require_metered<Ctx,Poll>(value: gs_value::Value, tag: u16, meter: gs_work::Meter&, context: Ctx&) -> i32 {
    if meter.status != 0 { return meter.status; }
    if value.descriptor.tag != tag { return TYPE; }
    return gs_value::validate_metered(value,meter,context,Poll);
}
fn require_bytes(value: gs_value::Value) -> i32 {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return require_bytes_metered(value,meter,context,gs_work::uninterrupted);
}
fn require_bytes_metered<Ctx,Poll>(value: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> i32 {
    if meter.status != 0 { return meter.status; }
    if value.descriptor.tag != gs_value::TEXT && value.descriptor.tag != gs_value::BLOB { return TYPE; }
    return gs_value::validate_metered(value,meter,context,Poll);
}
fn require_numeric(value: gs_value::Value) -> i32 {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return require_numeric_metered(value,meter,context,gs_work::uninterrupted);
}
fn require_numeric_metered<Ctx,Poll>(value: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> i32 {
    if meter.status != 0 { return meter.status; }
    if value.descriptor.tag != gs_value::BIGINT && value.descriptor.tag != gs_value::DOUBLE &&
       value.descriptor.tag != gs_value::DECIMAL { return TYPE; }
    return gs_value::validate_metered(value,meter,context,Poll);
}
fn as_decimal(value: gs_value::Value) -> goossql::Decimal {
    return goossql::Decimal { value.integer, value.descriptor.precision, value.descriptor.scale };
}
fn decimal_result(result: goossql::DecimalResult) -> gs_value::ValueResult {
    if result.status != 0 { return gs_value::ValueResult { status: result.status }; }
    return integer_result(gs_value::Type { tag: gs_value::DECIMAL,
        precision: result.value.precision as u8, scale: result.value.scale as u8 },result.value.coefficient);
}
fn output_status(output: u8[:], size: i64, a: const u8[:], b: const u8[:] = "", c: const u8[:] = "") -> i32 {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return output_status_metered(output,size,a,b,c,meter,context,gs_work::uninterrupted);
}
fn output_status_metered<Ctx,Poll>(output: u8[:], size: i64, a: const u8[:], b: const u8[:], c: const u8[:], meter: gs_work::Meter&, context: Ctx&) -> i32 {
    if meter.status != 0 { return meter.status; }
    if size > gs_value::MAX_VALUE_BYTES || output.len < size { return LIMIT; }
    let used = output[..size];
    let aa = gs_bytes::overlaps_metered(used,a,meter,context,Poll);
    if meter.status != 0 { return meter.status; }
    if aa { return MISUSE; }
    let ab = gs_bytes::overlaps_metered(used,b,meter,context,Poll);
    if meter.status != 0 { return meter.status; }
    if ab { return MISUSE; }
    let ac = gs_bytes::overlaps_metered(used,c,meter,context,Poll);
    if meter.status != 0 { return meter.status; }
    if ac { return MISUSE; }
    return 0;
}
fn abs(value: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return abs_metered(value,meter,context,gs_work::uninterrupted);
}
fn abs_metered<Ctx,Poll>(value: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let status = require_numeric_metered(value,meter,context,Poll);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    if value.is_null { return null_result(value.descriptor); }
    var result = value;
    if value.descriptor.tag == gs_value::DOUBLE {
        if result.real < 0.0 { result.real = -result.real; }
        if result.real == 0.0 { result.real = 0.0; }
    } else {
        let positive = goossql::bigint_abs(value.integer);
        if positive.status != 0 { return gs_value::ValueResult { status: positive.status }; }
        result.integer = positive.value;
    }
    return gs_value::ValueResult { value: result };
}
fn sign(value: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return sign_metered(value,meter,context,gs_work::uninterrupted);
}
fn sign_metered<Ctx,Poll>(value: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let status = require_numeric_metered(value,meter,context,Poll);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    let result_type = descriptor(gs_value::BIGINT);
    if value.is_null { return null_result(result_type); }
    let negative = if value.descriptor.tag == gs_value::DOUBLE { value.real < 0.0 } else { value.integer < 0 };
    let positive = if value.descriptor.tag == gs_value::DOUBLE { value.real > 0.0 } else { value.integer > 0 };
    return integer_result(result_type,if negative { -1 } else if positive { 1 } else { 0 });
}
// ROUND uses precision 18, permitting any declared result scale from 0 to 18.
// Rescaling uses the exact half-even coefficient kernel, never binary floats.
fn round(value: gs_value::Value, scale: i64) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return round_metered(value,scale,meter,context,gs_work::uninterrupted);
}
fn round_metered<Ctx,Poll>(value: gs_value::Value, scale: i64, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let status = require_metered(value,gs_value::DECIMAL,meter,context,Poll);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    if scale < 0 || scale > 18 { return gs_value::ValueResult { status: TYPE }; }
    let result_type = gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: scale as u8 };
    if value.is_null { return null_result(result_type); }
    return decimal_result(goossql::decimal_rescale(as_decimal(value),18,scale));
}
fn decimal_div(a: gs_value::Value, b: gs_value::Value, scale: i64) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return decimal_div_metered(a,b,scale,meter,context,gs_work::uninterrupted);
}
fn decimal_div_metered<Ctx,Poll>(a: gs_value::Value, b: gs_value::Value, scale: i64, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let ast = require_metered(a,gs_value::DECIMAL,meter,context,Poll);
    let bst = require_metered(b,gs_value::DECIMAL,meter,context,Poll);
    if ast != 0 || bst != 0 { return gs_value::ValueResult { status: if ast != 0 { ast } else { bst } }; }
    if scale < 0 || scale > 18 { return gs_value::ValueResult { status: TYPE }; }
    let result_type = gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: scale as u8 };
    if a.is_null || b.is_null { return null_result(result_type); }
    if b.integer == 0 { return gs_value::ValueResult { status: RANGE, subcode: gs_error::DIVIDE_BY_ZERO }; }
    return decimal_result(goossql::decimal_div(as_decimal(a),as_decimal(b),scale));
}
fn length(value: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return length_metered(value,meter,context,gs_work::uninterrupted);
}
fn length_metered<Ctx,Poll>(value: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    if (value.descriptor.tag != gs_value::TEXT && value.descriptor.tag != gs_value::BLOB) ||
       !gs_value::valid_type(value.descriptor) { return gs_value::ValueResult { status: TYPE }; }
    let result_type = descriptor(gs_value::BIGINT);
    if value.is_null { return null_result(result_type); }
    if value.bytes.len > gs_value::MAX_VALUE_BYTES { return gs_value::ValueResult { status: LIMIT }; }
    if value.descriptor.tag == gs_value::BLOB { return integer_result(result_type,value.bytes.len); }
    let validated = goossql::utf8_validate_metered(value.bytes,meter,context,Poll);
    if validated.status != 0 { return gs_value::ValueResult { status: validated.status }; }
    return integer_result(result_type,validated.count);
}
fn octet_length(value: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return octet_length_metered(value,meter,context,gs_work::uninterrupted);
}
fn octet_length_metered<Ctx,Poll>(value: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let status = require_bytes_metered(value,meter,context,Poll);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    if value.is_null { return null_result(descriptor(gs_value::BIGINT)); }
    return integer_result(descriptor(gs_value::BIGINT),value.bytes.len);
}
fn substring(value: gs_value::Value, start: gs_value::Value,
             count: gs_value::Value = gs_value::Value { is_null: false, integer: 9223372036854775807 }) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return substring_metered(value,start,count,meter,context,gs_work::uninterrupted);
}
fn substring_metered<Ctx,Poll>(value: gs_value::Value, start: gs_value::Value, count: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let vst = require_bytes_metered(value,meter,context,Poll);
    let sst = require_metered(start,gs_value::BIGINT,meter,context,Poll);
    let cst = require_metered(count,gs_value::BIGINT,meter,context,Poll);
    if vst != 0 || sst != 0 || cst != 0 {
        return gs_value::ValueResult { status: if vst != 0 { vst } else if sst != 0 { sst } else { cst } };
    }
    if value.is_null || start.is_null || count.is_null { return null_result(value.descriptor); }
    if start.integer < 1 || count.integer < 0 { return gs_value::ValueResult { status: RANGE }; }
    var first: i64 = 0;
    var last: i64 = 0;
    if value.descriptor.tag == gs_value::BLOB {
        first = if start.integer - 1 < value.bytes.len { start.integer - 1 } else { value.bytes.len };
        last = first + (if count.integer < value.bytes.len - first { count.integer } else { value.bytes.len - first });
    } else {
        var index: i64 = 1;
        while first < value.bytes.len && index < start.integer {
            let decoded = goossql::utf8_decode_metered(value.bytes,first,meter,context,Poll);
            if decoded.status != 0 { return gs_value::ValueResult { status: decoded.status }; }
            first = decoded.offset;
            index += 1;
        }
        last = first;
        var taken: i64 = 0;
        while last < value.bytes.len && taken < count.integer {
            let decoded = goossql::utf8_decode_metered(value.bytes,last,meter,context,Poll);
            if decoded.status != 0 { return gs_value::ValueResult { status: decoded.status }; }
            last = decoded.offset;
            taken += 1;
        }
    }
    return bytes_result(value.descriptor,value.bytes[first..last]);
}
// Byte matching is scalar-aligned for valid UTF-8: no leading byte can equal
// a continuation byte. NUL is an ordinary byte, not a string terminator.
fn position(needle: gs_value::Value, haystack: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return position_metered(needle,haystack,meter,context,gs_work::uninterrupted);
}
fn position_metered<Ctx,Poll>(needle: gs_value::Value, haystack: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let nst = require_bytes_metered(needle,meter,context,Poll);
    if nst != 0 { return gs_value::ValueResult { status: nst }; }
    let hst = require_bytes_metered(haystack,meter,context,Poll);
    if hst != 0 { return gs_value::ValueResult { status: hst }; }
    if needle.descriptor.tag != haystack.descriptor.tag { return gs_value::ValueResult { status: TYPE }; }
    let result_type = descriptor(gs_value::BIGINT);
    if needle.is_null || haystack.is_null { return null_result(result_type); }
    var offset: i64 = 0;
    var index: i64 = 1;
    loop {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
        let found = gs_bytes::matches_metered(haystack.bytes,offset,needle.bytes,meter,context,Poll);
        if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
        if found { return integer_result(result_type,index); }
        if offset == haystack.bytes.len { break; }
        if haystack.descriptor.tag == gs_value::TEXT {
            let decoded = goossql::utf8_decode_metered(haystack.bytes,offset,meter,context,Poll);
            if decoded.status != 0 { return gs_value::ValueResult { status: decoded.status }; }
            offset = decoded.offset;
        } else { offset += 1; }
        index += 1;
    }
    return integer_result(result_type,0);
}
fn ascii_case(value: gs_value::Value, output: u8[:], uppercase: bool) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return ascii_case_metered(value,output,uppercase,meter,context,gs_work::uninterrupted);
}
fn ascii_case_metered<Ctx,Poll>(value: gs_value::Value, output: u8[:], uppercase: bool, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let status = require_metered(value,gs_value::TEXT,meter,context,Poll);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    if value.is_null { return null_result(value.descriptor); }
    let ost = output_status_metered(output,value.bytes.len,value.bytes,"","",meter,context,Poll);
    if ost != 0 { return gs_value::ValueResult { status: ost }; }
    for i in value.bytes.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }

        let c = value.bytes[i];
        output[i] = if uppercase && c >= 'a' && c <= 'z' { c - 32 }
            else if !uppercase && c >= 'A' && c <= 'Z' { c + 32 } else { c };
    }
    return bytes_result(value.descriptor,output[..value.bytes.len]);
}
fn lower(value: gs_value::Value, output: u8[:]) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return lower_metered(value,output,meter,context,gs_work::uninterrupted);
}
fn lower_metered<Ctx,Poll>(value: gs_value::Value, output: u8[:], meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; } return ascii_case_metered(value,output,false,meter,context,Poll); }
fn upper(value: gs_value::Value, output: u8[:]) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return upper_metered(value,output,meter,context,gs_work::uninterrupted);
}
fn upper_metered<Ctx,Poll>(value: gs_value::Value, output: u8[:], meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; } return ascii_case_metered(value,output,true,meter,context,Poll); }
fn trim(value: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return trim_metered(value,meter,context,gs_work::uninterrupted);
}
fn trim_metered<Ctx,Poll>(value: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let status = require_metered(value,gs_value::TEXT,meter,context,Poll);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    if value.is_null { return null_result(value.descriptor); }
    var first: i64 = 0;
    var last = value.bytes.len;
    while first < last && value.bytes[first] == ' ' {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
        first += 1;
    }
    while last > first && value.bytes[last - 1] == ' ' {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
        last -= 1;
    }
    return bytes_result(value.descriptor,value.bytes[first..last]);
}
fn replace(value: gs_value::Value, needle: gs_value::Value, replacement: gs_value::Value, output: u8[:]) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return replace_metered(value,needle,replacement,output,meter,context,gs_work::uninterrupted);
}
fn replace_metered<Ctx,Poll>(value: gs_value::Value, needle: gs_value::Value, replacement: gs_value::Value, output: u8[:], meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let vst = require_metered(value,gs_value::TEXT,meter,context,Poll);
    if vst != 0 { return gs_value::ValueResult { status: vst }; }
    let nst = require_metered(needle,gs_value::TEXT,meter,context,Poll);
    if nst != 0 { return gs_value::ValueResult { status: nst }; }
    let rst = require_metered(replacement,gs_value::TEXT,meter,context,Poll);
    if rst != 0 { return gs_value::ValueResult { status: rst }; }
    if value.is_null || needle.is_null || replacement.is_null { return null_result(value.descriptor); }
    if needle.bytes.len == 0 { return gs_value::ValueResult { status: RANGE }; }
    var size: i64 = 0;
    var offset: i64 = 0;
    while offset < value.bytes.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }

        let found = gs_bytes::matches_metered(value.bytes,offset,needle.bytes,meter,context,Poll);
        if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
        let added = if found { replacement.bytes.len } else { 1 };
        if added > gs_value::MAX_VALUE_BYTES - size { return gs_value::ValueResult { status: LIMIT }; }
        size += added;
        offset += if found { needle.bytes.len } else { 1 };
    }
    let ost = output_status_metered(output,size,value.bytes,needle.bytes,replacement.bytes,meter,context,Poll);
    if ost != 0 { return gs_value::ValueResult { status: ost }; }
    offset = 0;
    var written: i64 = 0;
    while offset < value.bytes.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }

        let found = gs_bytes::matches_metered(value.bytes,offset,needle.bytes,meter,context,Poll);
        if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
        if found {
            for byte in replacement.bytes {
                if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
                output[written] = byte; written += 1;
            }
            offset += needle.bytes.len;
        } else { output[written] = value.bytes[offset]; written += 1; offset += 1; }
    }
    return bytes_result(value.descriptor,output[..size]);
}
fn concat(a: gs_value::Value, b: gs_value::Value, output: u8[:]) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return concat_metered(a,b,output,meter,context,gs_work::uninterrupted);
}
fn concat_metered<Ctx,Poll>(a: gs_value::Value, b: gs_value::Value, output: u8[:], meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let ast = require_metered(a,gs_value::TEXT,meter,context,Poll);
    if ast != 0 { return gs_value::ValueResult { status: ast }; }
    let bst = require_metered(b,gs_value::TEXT,meter,context,Poll);
    if bst != 0 { return gs_value::ValueResult { status: bst }; }
    if a.is_null || b.is_null { return null_result(a.descriptor); }
    let size = a.bytes.len + b.bytes.len;
    let ost = output_status_metered(output,size,a.bytes,b.bytes,"",meter,context,Poll);
    if ost != 0 { return gs_value::ValueResult { status: ost }; }
    for i in a.bytes.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
         output[i] = a.bytes[i]; }
    for i in b.bytes.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
         output[a.bytes.len + i] = b.bytes[i]; }
    return bytes_result(a.descriptor,output[..size]);
}
fn hex(value: gs_value::Value, output: u8[:]) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return hex_metered(value,output,meter,context,gs_work::uninterrupted);
}
fn hex_metered<Ctx,Poll>(value: gs_value::Value, output: u8[:], meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let status = require_metered(value,gs_value::BLOB,meter,context,Poll);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    let result_type = descriptor(gs_value::TEXT);
    if value.is_null { return null_result(result_type); }
    let size = value.bytes.len * 2;
    let ost = output_status_metered(output,size,value.bytes,"","",meter,context,Poll);
    if ost != 0 { return gs_value::ValueResult { status: ost }; }
    let digits = "0123456789abcdef";
    for i in value.bytes.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }

        output[i * 2] = digits[(value.bytes[i] >> 4) as i64];
        output[i * 2 + 1] = digits[(value.bytes[i] & 15) as i64];
    }
    return bytes_result(result_type,output[..size]);
}
fn unhex(value: gs_value::Value, output: u8[:]) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return unhex_metered(value,output,meter,context,gs_work::uninterrupted);
}
fn unhex_metered<Ctx,Poll>(value: gs_value::Value, output: u8[:], meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let status = require_metered(value,gs_value::TEXT,meter,context,Poll);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    let result_type = descriptor(gs_value::BLOB);
    if value.is_null { return null_result(result_type); }
    if value.bytes.len % 2 != 0 { return gs_value::ValueResult { status: RANGE }; }
    for byte in value.bytes {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
         if ascii::hex_value(byte) < 0 { return gs_value::ValueResult { status: RANGE }; } }
    let size = value.bytes.len / 2;
    let ost = output_status_metered(output,size,value.bytes,"","",meter,context,Poll);
    if ost != 0 { return gs_value::ValueResult { status: ost }; }
    for i in size {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
         output[i] = (ascii::hex_value(value.bytes[i * 2]) * 16 + ascii::hex_value(value.bytes[i * 2 + 1])) as u8; }
    return bytes_result(result_type,output[..size]);
}
fn temporal_binary(a: gs_value::Value, b: gs_value::Value, timestamp: bool, difference: bool) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return temporal_binary_metered(a,b,timestamp,difference,meter,context,gs_work::uninterrupted);
}
fn temporal_binary_metered<Ctx,Poll>(a: gs_value::Value, b: gs_value::Value, timestamp: bool, difference: bool, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    let tag = if timestamp { gs_value::TIMESTAMP } else { gs_value::DATE };
    let ast = require_metered(a,tag,meter,context,Poll);
    let bst = require_metered(b,if difference { tag } else { gs_value::BIGINT },meter,context,Poll);
    if ast != 0 || bst != 0 { return gs_value::ValueResult { status: if ast != 0 { ast } else { bst } }; }
    let result_type = descriptor(if difference { gs_value::BIGINT } else { tag });
    if a.is_null || b.is_null { return null_result(result_type); }
    let result = if timestamp {
        if difference { gs_calendar::timestamp_diff_micros(a.integer,b.integer) }
        else { gs_calendar::timestamp_add_micros(a.integer,b.integer) }
    } else {
        if difference { gs_calendar::date_diff_days(a.integer,b.integer) }
        else { gs_calendar::date_add_days(a.integer,b.integer) }
    };
    if result.status != 0 { return gs_value::ValueResult { status: result.status }; }
    return integer_result(result_type,result.value);
}
fn date_add_days(value: gs_value::Value, delta: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return date_add_days_metered(value,delta,meter,context,gs_work::uninterrupted);
}
fn date_add_days_metered<Ctx,Poll>(value: gs_value::Value, delta: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; } return temporal_binary_metered(value,delta,false,false,meter,context,Poll); }
fn date_diff_days(first: gs_value::Value, second: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return date_diff_days_metered(first,second,meter,context,gs_work::uninterrupted);
}
fn date_diff_days_metered<Ctx,Poll>(first: gs_value::Value, second: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; } return temporal_binary_metered(first,second,false,true,meter,context,Poll); }
fn timestamp_add_micros(value: gs_value::Value, delta: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return timestamp_add_micros_metered(value,delta,meter,context,gs_work::uninterrupted);
}
fn timestamp_add_micros_metered<Ctx,Poll>(value: gs_value::Value, delta: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; } return temporal_binary_metered(value,delta,true,false,meter,context,Poll); }
fn timestamp_diff_micros(first: gs_value::Value, second: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return timestamp_diff_micros_metered(first,second,meter,context,gs_work::uninterrupted);
}
fn timestamp_diff_micros_metered<Ctx,Poll>(first: gs_value::Value, second: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; } return temporal_binary_metered(first,second,true,true,meter,context,Poll); }
fn extract(field: u8, value: gs_value::Value) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return extract_metered(field,value,meter,context,gs_work::uninterrupted);
}
fn extract_metered<Ctx,Poll>(field: u8, value: gs_value::Value, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    if value.descriptor.tag != gs_value::DATE && value.descriptor.tag != gs_value::TIMESTAMP {
        return gs_value::ValueResult { status: TYPE };
    }
    let status = gs_value::validate_metered(value,meter,context,Poll);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    if field < YEAR || field > MICROSECOND || (value.descriptor.tag == gs_value::DATE && field > DAY) {
        return gs_value::ValueResult { status: TYPE };
    }
    let result_type = descriptor(gs_value::BIGINT);
    if value.is_null { return null_result(result_type); }
    var ordinal = value.integer;
    var within: i64 = 0;
    if value.descriptor.tag == gs_value::TIMESTAMP {
        // Goose % is Euclidean: floor division is required before the epoch.
        within = value.integer % gs_calendar::DAY_MICROS;
        ordinal = (value.integer - within) / gs_calendar::DAY_MICROS + gs_calendar::UNIX_DAY;
    }
    if field >= HOUR {
        let component = if field == HOUR { within / 3600000000 }
            else if field == MINUTE { within / 60000000 % 60 }
            else if field == SECOND { within / 1000000 % 60 } else { within % 1000000 };
        return integer_result(result_type,component);
    }
    let civil = gs_calendar::civil(ordinal);
    if civil.status != 0 { return gs_value::ValueResult { status: civil.status }; }
    return integer_result(result_type,if field == YEAR { civil.value.year } else if field == MONTH { civil.value.month } else { civil.value.day });
}

// The platform adapter captures wall-clock UTC once at statement start. A
// snapshot never reads a clock, and an uninitialized snapshot is MISUSE rather
// than a fabricated epoch. Persistent-schema eligibility is a binder decision.
struct StatementClock { initialized: bool = false, utc_micros: i64 = 0 }
fn capture_statement_clock(clock: StatementClock&, utc_micros: i64) -> i32 {
    if clock.initialized { return MISUSE; }
    if utc_micros < gs_calendar::FIRST_TIMESTAMP || utc_micros > gs_calendar::LAST_TIMESTAMP { return RANGE; }
    clock.utc_micros = utc_micros;
    clock.initialized = true;
    return 0;
}
fn current_timestamp(clock: const StatementClock&) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return current_timestamp_metered(clock,meter,context,gs_work::uninterrupted);
}
fn current_timestamp_metered<Ctx,Poll>(clock: const StatementClock&, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    if !clock.initialized { return gs_value::ValueResult { status: MISUSE }; }
    let result = integer_result(descriptor(gs_value::TIMESTAMP),clock.utc_micros);
    let status = gs_value::validate_metered(result.value,meter,context,Poll);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    return result;
}

struct Work { remaining: u64 = 0 }
fn charge(work: Work&, units: u64) -> bool {
    if units > work.remaining { return false; }
    work.remaining -= units;
    return true;
}
// Prefix DP, adapted from the wildcard recurrence (SQL %/*, _/?):
// https://codebricks.io/blog/wildcard-matching
// D[j,i] means pattern tokens [0,j) match text scalars [0,i).
// Literal/_ uses D[j-1,i-1]; % uses D[j-1,i] OR D[j,i-1]. These
// exhaust respectively consuming one, zero, or one-more scalars, proving the
// recurrence by prefix induction. Save the old diagonal for one-row updates.
// O(text bytes + pattern bytes + n*m) time, O(n+1) caller bytes, no recursion.
// Work preflights validation and all DP cells before scratch writes, preserving
// its exact budget contract. Live Meter exhaustion/cancellation may leave a
// partially initialized scratch prefix; no result borrows it on failure.
fn like(value: gs_value::Value, pattern: gs_value::Value, escape: gs_value::Value,
        use_escape: bool, scratch: u8[:], work: Work&) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return like_metered(value,pattern,escape,use_escape,scratch,work,meter,context,gs_work::uninterrupted);
}
fn like_metered<Ctx,Poll>(value: gs_value::Value, pattern: gs_value::Value, escape: gs_value::Value,
        use_escape: bool, scratch: u8[:], work: Work&, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    if value.descriptor.tag != gs_value::TEXT || pattern.descriptor.tag != gs_value::TEXT ||
       (use_escape && escape.descriptor.tag != gs_value::TEXT) { return gs_value::ValueResult { status: TYPE }; }
    if !gs_value::valid_type(value.descriptor) || !gs_value::valid_type(pattern.descriptor) ||
       (use_escape && !gs_value::valid_type(escape.descriptor)) { return gs_value::ValueResult { status: TYPE }; }
    let result_type = descriptor(gs_value::BOOLEAN);
    if value.is_null || pattern.is_null || (use_escape && escape.is_null) { return null_result(result_type); }
    if value.bytes.len > gs_value::MAX_VALUE_BYTES || pattern.bytes.len > gs_value::MAX_VALUE_BYTES ||
       (use_escape && escape.bytes.len > gs_value::MAX_VALUE_BYTES) { return gs_value::ValueResult { status: LIMIT }; }
    // Work retains the public deterministic preflight contract. Meter charges
    // only actual validation, alias checks, token scans and initialized DP cells.
    let bytes = value.bytes.len + pattern.bytes.len + (if use_escape { escape.bytes.len } else { 0 });
    if !charge(work,(bytes * 4 + 1) as u64) { return gs_value::ValueResult { status: LIMIT }; }
    let text = goossql::utf8_validate_metered(value.bytes,meter,context,Poll);
    if text.status != 0 { return gs_value::ValueResult { status: text.status }; }
    let pat = goossql::utf8_validate_metered(pattern.bytes,meter,context,Poll);
    if pat.status != 0 { return gs_value::ValueResult { status: pat.status }; }
    var escape_scalar: i64 = -1;
    if use_escape {
        let esc = goossql::utf8_validate_metered(escape.bytes,meter,context,Poll);
        if esc.status != 0 { return gs_value::ValueResult { status: esc.status }; }
        if esc.count != 1 { return gs_value::ValueResult { status: RANGE }; }
        escape_scalar = goossql::utf8_decode(escape.bytes,0).value;
    }
    var tokens: i64 = 0;
    var offset: i64 = 0;
    while offset < pattern.bytes.len {
        let token = goossql::utf8_decode_metered(pattern.bytes,offset,meter,context,Poll);
        if token.status != 0 { return gs_value::ValueResult { status: token.status }; }
        offset = token.offset;
        if token.value == escape_scalar {
            if offset == pattern.bytes.len { return gs_value::ValueResult { status: RANGE }; }
            let escaped = goossql::utf8_decode_metered(pattern.bytes,offset,meter,context,Poll);
            if escaped.status != 0 { return gs_value::ValueResult { status: escaped.status }; }
            offset = escaped.offset;
        }
        tokens += 1;
    }
    let scalars = text.count;
    let cells = (tokens + 1) as u64 * (scalars + 1) as u64;
    if !charge(work,cells) { return gs_value::ValueResult { status: LIMIT }; }
    if scratch.len < scalars + 1 { return gs_value::ValueResult { status: LIMIT }; }
    let used = scratch[..scalars + 1];
    let av = gs_bytes::overlaps_metered(used,value.bytes,meter,context,Poll);
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    if av { return gs_value::ValueResult { status: MISUSE }; }
    let ap = gs_bytes::overlaps_metered(used,pattern.bytes,meter,context,Poll);
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    if ap { return gs_value::ValueResult { status: MISUSE }; }
    if use_escape {
        let ae = gs_bytes::overlaps_metered(used,escape.bytes,meter,context,Poll);
        if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
        if ae { return gs_value::ValueResult { status: MISUSE }; }
    }
    for i in used.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
        scratch[i] = 0;
    }
    scratch[0] = 1;
    offset = 0;
    while offset < pattern.bytes.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
        var token = goossql::utf8_decode_metered(pattern.bytes,offset,meter,context,Poll);
        if token.status != 0 { return gs_value::ValueResult { status: token.status }; }
        offset = token.offset;
        let escaped = token.value == escape_scalar;
        if escaped {
            token = goossql::utf8_decode_metered(pattern.bytes,offset,meter,context,Poll);
            if token.status != 0 { return gs_value::ValueResult { status: token.status }; }
            offset = token.offset;
        }
        let percent = !escaped && token.value == '%';
        let underscore = !escaped && token.value == '_';
        var diagonal = scratch[0];
        if !percent { scratch[0] = 0; }
        var text_offset: i64 = 0;
        for i in 1..scalars + 1 {
            if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
            let text_scalar = goossql::utf8_decode_metered(value.bytes,text_offset,meter,context,Poll);
            if text_scalar.status != 0 { return gs_value::ValueResult { status: text_scalar.status }; }
            text_offset = text_scalar.offset;
            let previous = scratch[i];
            let matched = if percent { previous != 0 || scratch[i - 1] != 0 }
                else { diagonal != 0 && (underscore || token.value == text_scalar.value) };
            scratch[i] = if matched { 1 } else { 0 };
            diagonal = previous;
        }
    }
    return integer_result(result_type,if scratch[scalars] != 0 { 1 } else { 0 });
}
