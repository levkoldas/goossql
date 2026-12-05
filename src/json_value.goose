import binary;
import .json;
import .decimal;
import .value;
import .work;
import .cast;
namespace gs_json_value;

// Convert the validated significant decimal digits directly. Keeping at most
// 18 coefficient digits plus guard/sticky makes exponent size irrelevant to
// storage; O(significant source bytes), O(1) scratch, exact half-even rounding.
fn decimal_number_metered<Ctx,Poll>(source: const u8[:], number: gs_json::JsonNumber, precision: i64, scale: i64, meter: gs_work::Meter&, context: Ctx&) -> goossql::DecimalResult {
    if !goossql::decimal_type_valid(precision,scale) { return goossql::DecimalResult { status: 1004 }; }
    if number.digits == 0 { return goossql::decimal_make(0,precision,scale); }
    let kept = number.digits + number.exponent + scale;
    if kept > precision { return goossql::DecimalResult { status: 1005 }; }
    if kept < 0 { return goossql::decimal_make(0,precision,scale); }
    var coefficient: i64 = 0;
    var index: i64 = 0;
    var rounding_digit: i64 = 0;
    var sticky = false;
    for i in number.first..number.last {
        if !gs_work::spend(meter,context,1,Poll) { return goossql::DecimalResult { status: meter.status }; }
        if source[i] == '.' { continue; }
        let digit: i64 = source[i] - '0';
        if index < kept { coefficient = coefficient * 10 + digit; }
        else if index == kept { rounding_digit = digit; }
        else if digit != 0 { sticky = true; }
        index += 1;
    }
    for i in index..kept {
        if !gs_work::spend(meter,context,1,Poll) { return goossql::DecimalResult { status: meter.status }; }
        coefficient *= 10;
    }
    if rounding_digit > 5 || (rounding_digit == 5 && (sticky || coefficient % 2 != 0)) { coefficient += 1; }
    if number.negative { coefficient = -coefficient; }
    return goossql::decimal_make(coefficient,precision,scale);
}
fn json_value_decimal_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], workspace: gs_json::JsonWorkspace&,
                      precision: i64, scale: i64, limits: gs_json::JsonLimits,
                      document_is_null: bool, pointer_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    if !goossql::decimal_type_valid(precision,scale) { return gs_value::ValueResult { status: 1004 }; }
    let descriptor = gs_value::Type { tag: gs_value::DECIMAL, precision: precision as u8, scale: scale as u8 };
    let result = gs_json::json_number_token_metered(source,pointer,workspace,limits,document_is_null,pointer_is_null,meter,context,Poll);
    if result.status != 0 { return gs_value::ValueResult { status: result.status, subcode: result.subcode as u32 }; }
    if result.is_null { return gs_value::ValueResult { value: gs_value::Value { descriptor: descriptor } }; }
    let converted = decimal_number_metered(source,result.number,precision,scale,meter,context,Poll);
    if converted.status != 0 { return gs_value::ValueResult { status: converted.status }; }
    return gs_value::ValueResult { value: gs_value::Value {
        descriptor: descriptor, is_null: false, integer: converted.value.coefficient
    } };
}
fn json_value_double_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], workspace: gs_json::JsonWorkspace&,
                     limits: gs_json::JsonLimits, document_is_null: bool,
                     pointer_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> gs_value::ValueResult {
    let descriptor = gs_value::Type { tag: gs_value::DOUBLE };
    let result = gs_json::json_number_token_metered(source,pointer,workspace,limits,document_is_null,pointer_is_null,meter,context,Poll);
    if result.status != 0 { return gs_value::ValueResult { status: result.status, subcode: result.subcode as u32 }; }
    if result.is_null { return gs_value::ValueResult { value: gs_value::Value { descriptor: descriptor } }; }
    let real, valid = gs_cast::parse_double_metered(source[result.start..result.end],meter,context,Poll);
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    if !valid || (binary::bits_of_f64(real) >> 52) & 0x7ff == 0x7ff { return gs_value::ValueResult { status: 1005 }; }
    return gs_value::ValueResult { value: gs_value::Value {
        descriptor: descriptor, is_null: false, real: if real == 0.0 { 0.0 } else { real }
    } };
}

fn decimal_number(source: const u8[:], number: gs_json::JsonNumber, precision: i64, scale: i64) -> goossql::DecimalResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return decimal_number_metered(source, number, precision, scale, meter, context, gs_work::uninterrupted);
}
fn json_value_decimal(source: const u8[:], pointer: const u8[:], workspace: gs_json::JsonWorkspace&,
                      precision: i64, scale: i64, limits: gs_json::JsonLimits = gs_json::JsonLimits {},
                      document_is_null: bool = false, pointer_is_null: bool = false) -> gs_value::ValueResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return json_value_decimal_metered(source, pointer, workspace, precision, scale, limits, document_is_null, pointer_is_null, meter, context, gs_work::uninterrupted);
}
fn json_value_double(source: const u8[:], pointer: const u8[:], workspace: gs_json::JsonWorkspace&,
                     limits: gs_json::JsonLimits = gs_json::JsonLimits {}, document_is_null: bool = false,
                     pointer_is_null: bool = false) -> gs_value::ValueResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return json_value_double_metered(source, pointer, workspace, limits, document_is_null, pointer_is_null, meter, context, gs_work::uninterrupted);
}
