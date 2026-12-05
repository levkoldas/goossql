import goossql from "../../src";
import goossql.literal;

fn decode(sql: const u8[:], bytes: u8[>..]&, negative: bool = false, context: gs_value::Type? = null) -> gs_value::ValueResult {
    var ast = gs_parser::Ast {};
    assert(gs_parser::parse(sql,ast).status == 0);
    for i in ast.nodes.len {
        if ast.nodes[i].kind == gs_parser::LITERAL { return gs_literal::decode(sql,ast,i,bytes,context,negative); }
    }
    assert(false);
    return gs_value::ValueResult { status: 1016 };
}
fn main() {
    var bytes: u8[>..] = [];
    let minimum = decode("SELECT 9223372036854775808",bytes,true);
    assert(minimum.status == 0 && minimum.value.integer == -9223372036854775808);
    assert(decode("SELECT 9223372036854775808",bytes).status == 1005);
    assert(decode("SELECT 9223372036854775809",bytes,true).status == 1005);
    let decimal = decode("SELECT 1.245",bytes);
    assert(decimal.status == 0 && decimal.value.integer == 1245 && decimal.value.descriptor.precision == 4 && decimal.value.descriptor.scale == 3);
    let small = decode("SELECT 0.000000000000000001",bytes);
    assert(small.status == 0 && small.value.integer == 1 && small.value.descriptor.precision == 18 && small.value.descriptor.scale == 18);
    let leading = decode("SELECT 0001.20",bytes);
    assert(leading.status == 0 && leading.value.integer == 120 && leading.value.descriptor.precision == 3 && leading.value.descriptor.scale == 2);
    let real = decode("SELECT 1.25e2",bytes);
    assert(real.status == 0 && real.value.real == 125.0 && real.value.descriptor.tag == gs_value::DOUBLE);
    let boundary_sql = [
        "SELECT 1.00000000000000011102230246251565404236316680908203125e0",
        "SELECT 1.00000000000000011102230246251565404236316680908203126e0",
        "SELECT 2.2250738585072011e-308", "SELECT 2.2250738585072014e-308",
        "SELECT 2.4703282292062327e-324", "SELECT 2.4703282292062328e-324",
        "SELECT 1.7976931348623157e308"
    ];
    let boundary_bits: u64[7] = [
        0x3ff0000000000000, 0x3ff0000000000001,
        0x000fffffffffffff, 0x0010000000000000, 0, 1, 0x7fefffffffffffff
    ];
    for i in boundary_sql.len {
        let rounded = decode(boundary_sql[i],bytes);
        assert(rounded.status == 0 && rounded.value.descriptor.tag == gs_value::DOUBLE &&
            binary::bits_of_f64(rounded.value.real) == boundary_bits[i]);
    }
    assert(decode("SELECT 1e309",bytes).status == 1005);
    let text = decode("SELECT 'it''s 🦆'",bytes);
    assert(text.status == 0 && text.value.bytes == "it's 🦆");
    let blob = decode("SELECT X'00ff01'",bytes);
    assert(blob.status == 0 && blob.value.bytes.len == 3 && blob.value.bytes[1] == 255);
    assert(decode("SELECT DATE '1970-01-01'",bytes).value.integer == 719162);
    assert(decode("SELECT TIMESTAMP '1970-01-01T01:00:00+01:00'",bytes).value.integer == 0);
    assert(decode("SELECT DATE '1900-02-29'",bytes).status == 1005);
    assert(decode("SELECT DATE '2000-01-0''1'",bytes).status == 1005);
    assert(decode("SELECT TIMESTAMP '1970-01-01T00:00:00.000001Z'",bytes).value.integer == 1);
    assert(decode("SELECT NULL",bytes).status == 1004);
    let date_type = gs_value::Type { tag: gs_value::DATE };
    let absent = decode("SELECT NULL",bytes,false,date_type);
    assert(absent.status == 0 && absent.value.is_null && absent.value.descriptor.tag == gs_value::DATE);
    assert(decode("SELECT TRUE",bytes).value.integer == 1);
    assert(decode("SELECT FALSE",bytes).value.integer == 0);
    // Growth retains earlier decoded constants, not references to parser scratch.
    assert(text.value.bytes == "it's 🦆" && blob.value.bytes[1] == 255);
    print("typed SQL literal and minimum-integer scenarios passed");
}
