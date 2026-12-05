import goossql from "../../src";
import goossql.row_layout;

fn integer(n: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: n }; }
fn main() {
    let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    // Catalog declaration positions/names may change; only stable IDs select
    // physical fields. Column9 is retained solely to decode an older layout.
    let bindings = [gs_schema_compile::Binding { object_id: 16, column_id: 2 },
        gs_schema_compile::Binding { object_id: 16, column_id: 5, descriptor: text },
        gs_schema_compile::Binding { object_id: 16, column_id: 9 }];
    let defaults = [integer(0),gs_value::Value { descriptor: text, is_null: false, bytes: "added default" },integer(0)];
    var header: u8[32] = [0;32]; gs_page::write_u32(header,0,1); gs_page::write_u16(header,4,2);
    gs_page::write_u64(header,8,9); gs_page::write_u64(header,16,2);
    var ordinals: i64[3] = [0;3]; var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let prepared = gs_row_layout::prepare_metered(header[..24],1,0,16,bindings,defaults,ordinals,meter,context,gs_work::uninterrupted);
    assert(prepared.status == 0);
    let old = gs_row_layout::Layout { version: prepared.version, stored_fields: prepared.stored_fields,
        bindings: bindings, defaults: defaults, ordinals: ordinals };
    let values = [integer(99),integer(22)]; var bytes: u8[256] = [0;256];
    let size = gs_value::row_size(values); assert(size.status == 0 && gs_value::encode_row(values,bytes[..size.bytes]) == 0);
    var output: gs_value::Value[3] = [gs_value::Value {};3];
    assert(gs_row_layout::decode_metered(old,bytes[..size.bytes],output,meter,context,gs_work::uninterrupted).status == 0);
    assert(output[0].integer == 22 && output[1].bytes == "added default" && output[2].integer == 99);
    // A later layout explicitly stores NULL for the added column: absence and
    // stored NULL are different, and stale output values cannot leak forward.
    gs_page::write_u32(header,0,2); gs_page::write_u16(header,4,3);
    gs_page::write_u64(header,8,2); gs_page::write_u64(header,16,5); gs_page::write_u64(header,24,9);
    let current = gs_row_layout::prepare_metered(header,2,0,16,bindings,defaults,ordinals,meter,context,gs_work::uninterrupted);
    assert(current.status == 0);
    let next = gs_row_layout::Layout { version: current.version, stored_fields: current.stored_fields,
        bindings: bindings, defaults: defaults, ordinals: ordinals };
    let second = [integer(23),gs_value::Value { descriptor: text },integer(100)]; let second_size = gs_value::row_size(second);
    assert(second_size.status == 0 && gs_value::encode_row(second,bytes[..second_size.bytes]) == 0);
    assert(gs_row_layout::decode_metered(next,bytes[..second_size.bytes],output,meter,context,gs_work::uninterrupted).status == 0);
    assert(output[0].integer == 23 && output[1].is_null && output[1].descriptor.tag == gs_value::TEXT && output[2].integer == 100);
    var scratch_ordinals: i64[3] = [0;3];
    gs_page::write_u64(header,24,5);
    assert(gs_row_layout::prepare_metered(header,2,0,16,bindings,defaults,scratch_ordinals,meter,context,gs_work::uninterrupted).status == gs_schema_expression::CORRUPT);
    gs_page::write_u64(header,24,44);
    assert(gs_row_layout::prepare_metered(header,2,0,16,bindings,defaults,scratch_ordinals,meter,context,gs_work::uninterrupted).status == gs_schema_expression::CORRUPT);
    gs_page::write_u64(header,24,9);
    assert(gs_row_layout::prepare_metered(header,3,0,16,bindings,defaults,scratch_ordinals,meter,context,gs_work::uninterrupted).status == gs_schema_expression::CORRUPT);
    var limited = gs_work::Meter { remaining: 1 };
    assert(gs_row_layout::prepare_metered(header,2,0,16,bindings,defaults,scratch_ordinals,limited,context,gs_work::uninterrupted).status == gs_work::LIMIT);
    // Row directories alone do not license a different durable layout.
    let narrow = [integer(1)]; let narrow_size = gs_value::row_size(narrow);
    assert(narrow_size.status == 0 && gs_value::encode_row(narrow,bytes[..narrow_size.bytes]) == 0);
    assert(gs_row_layout::decode_metered(next,bytes[..narrow_size.bytes],output,meter,context,gs_work::uninterrupted).status == gs_schema_expression::CORRUPT);
    let needed = [true,false,false];
    assert(gs_value::encode_row(second,bytes[..second_size.bytes]) == 0);
    assert(gs_row_layout::decode_metered(next,bytes[..second_size.bytes],output,meter,context,needed,gs_work::uninterrupted).status == 0);
    assert(output[0].integer == 23 && !output[0].is_null);
    // The selected BIGINT span still lies within the row. The later,
    // unselected offset must nevertheless be checked.
    assert(gs_page::write_u32(bytes,20,0xffffffff) == 0);
    assert(gs_row_layout::decode_metered(next,bytes[..second_size.bytes],output,meter,context,needed,gs_work::uninterrupted).status ==
        gs_schema_expression::CORRUPT);
    print("durable row layout: stable-ID permutation, absent defaults, stored NULL, corrupt layouts and metered preparation passed");
}
