import goossql from "../../src";
import goossql.json_value;
import goossql.work;

fn decimal(source: const u8[:], precision: i64, scale: i64, expected: i64) {
    var workspace = gs_json::JsonWorkspace {};
    let result = gs_json_value::json_value_decimal(source,"",workspace,precision,scale);
    assert(result.status == 0 && !result.value.is_null && result.value.integer == expected);
    assert(result.value.descriptor.precision == precision && result.value.descriptor.scale == scale);
}
struct ConversionCancel { polls: i64 = 0 }
fn conversion_cancel(context: ConversionCancel&) -> i32 {
    context.polls += 1;
    return if context.polls == 2 { 1010 } else { 0 };
}
fn conversion_cancellation() {
    var source: u8[>..] = [];
    source.append("1.");
    for i in 4096 { source.push('1'); }
    let number = gs_json::JsonNumber { first: 0, last: source.len, digits: 4097, exponent: -4096 };
    var meter = gs_work::unlimited(); var context = ConversionCancel {};
    let converted = gs_json_value::decimal_number_metered(source,number,18,2,meter,context,conversion_cancel);
    assert(converted.status == 1010 && context.polls == 2);
    var workspace = gs_json::JsonWorkspace {};
    meter = gs_work::unlimited(); context = ConversionCancel {};
    assert(gs_json_value::json_value_double_metered(source,"",workspace,gs_json::JsonLimits {},false,false,meter,context,conversion_cancel).status == 1010);
}
fn main() {
    decimal("1.245",4,2,124);
    decimal("1.255",4,2,126);
    decimal("-1.255",4,2,-126);
    decimal("1.234500e+2",6,2,12345);
    decimal("0.000000000000000005",18,18,5);
    decimal("0.0000000000000000005",18,18,0);
    decimal("0.0000000000000000015",18,18,2);
    decimal("5e-999999999999999999999999999999",18,18,0);
    decimal("0e9999999999999999999999999999999",18,18,0);
    decimal("9.99499999999999999999999999999",3,2,999);
    var workspace = gs_json::JsonWorkspace {};
    assert(gs_json_value::json_value_decimal("9.995","",workspace,3,2).status == 1005);
    assert(gs_json_value::json_value_decimal("1e9999999999999999999","",workspace,18,0).status == 1005);
    assert(gs_json_value::json_value_decimal("null","",workspace,18,2).value.is_null);
    assert(gs_json_value::json_value_decimal("{}","/missing",workspace,18,2).value.is_null);
    assert(gs_json_value::json_value_decimal("\"1\"","",workspace,18,2).status == 1004);
    assert(gs_json_value::json_value_double("1e309","",workspace).status == 1005);
    let real = gs_json_value::json_value_double("1.25","",workspace);
    assert(real.status == 0 && real.value.real == 1.25 && !real.value.is_null);
    let zero = gs_json_value::json_value_double("-0","",workspace);
    assert(zero.status == 0 && binary::bits_of_f64(zero.value.real) == 0);
    conversion_cancellation();
    print("JSON exact decimal and finite double integration passed");
}
