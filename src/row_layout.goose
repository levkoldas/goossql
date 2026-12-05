import .schema_compile;
namespace gs_row_layout;

// Durable layout ordinals are not current catalog positions. Resolve stable IDs
// once, then overlay physical fields onto current typed defaults for each row.
// https://en.cppreference.com/cpp/algorithm/lower_bound
// Preparation: O(columns + physical fields * log(columns) + default bytes).
// Decode: O(columns + row bytes), caller-owned output, no allocation.
// Virtual generated columns must be evaluated after this physical/default
// overlay; ordinals==-1 records absence, never a computed virtual result.
struct Layout {
    version: u32, stored_fields: i64,
    bindings: const gs_schema_compile::Binding[:], defaults: const gs_value::Value[:], ordinals: const i64[:]
}
struct Prepared { status: i32 = 0, version: u32 = 0, stored_fields: i64 = 0 }
fn prepare_metered<C,Poll>(encoded: const u8[:], expected_version: u32, scope: u16, object: u64,
    bindings: const gs_schema_compile::Binding[:], defaults: const gs_value::Value[:], ordinals: i64[:],
    meter: gs_work::Meter&, context: C&) -> Prepared {
    if !gs_work::poll(meter,context,Poll) { return Prepared { status: meter.status }; }
    if expected_version == 0 || scope > 2 || !gs_page::valid_object_id(object) ||
       bindings.len > 1024 || defaults.len != bindings.len || ordinals.len != bindings.len {
        return Prepared { status: gs_schema_expression::MISUSE };
    }
    if encoded.len < 8 { return Prepared { status: gs_schema_expression::CORRUPT }; }
    let version = gs_page::read_u32(encoded,0); let fields: i64 = gs_page::read_u16(encoded,4);
    if gs_page::read_u16(encoded,6) != 0 { return Prepared { status: gs_schema_expression::FORMAT_UNSUPPORTED }; }
    if version != expected_version || fields > bindings.len || encoded.len != 8 + fields * 8 {
        return Prepared { status: gs_schema_expression::CORRUPT };
    }
    for i in bindings.len {
        if !gs_work::spend(meter,context,1,Poll) { return Prepared { status: meter.status }; }
        let binding = bindings[i];
        if binding.scope != scope || binding.object_id != object || binding.column_id == 0 || binding.column_id == gs_page::NULL_PAGE ||
           !gs_value::valid_type(binding.descriptor) || !gs_cast::identical(binding.descriptor,defaults[i].descriptor) ||
           (i > 0 && gs_schema_compile::compare(bindings[i - 1],scope,object,binding.column_id) >= 0) {
            return Prepared { status: gs_schema_expression::MISUSE };
        }
        let valid = gs_value::validate_metered(defaults[i],meter,context,Poll);
        if valid != 0 { return Prepared { status: valid }; }
        ordinals[i] = -1;
    }
    for i in fields {
        let id = gs_page::read_u64(encoded,8 + i * 8);
        let index = gs_schema_compile::find_binding_metered(bindings,scope,object,id,meter,context,Poll);
        if meter.status != 0 { return Prepared { status: meter.status }; }
        if index < 0 || ordinals[index] >= 0 { return Prepared { status: gs_schema_expression::CORRUPT }; }
        ordinals[index] = i;
    }
    return Prepared { version: version, stored_fields: fields };
}
const all_fields: bool[0] = [];
// Both scalar and vector scans use the same retained-layout field semantics.
// The caller has authenticated the layout and checked the complete directory.
fn field_metered<C,Poll>(layout: Layout, encoded: const u8[:], directory: gs_value::RowDirectory,
    column: i64, meter: gs_work::Meter&, context: C&) -> gs_value::LocatedField {
    let ordinal = layout.ordinals[column];
    if ordinal < -1 || ordinal >= layout.stored_fields {
        return gs_value::LocatedField { result: gs_value::ValueResult { status: gs_schema_expression::MISUSE } };
    }
    if ordinal == -1 { return gs_value::LocatedField { result: gs_value::ValueResult { value: layout.defaults[column] } }; }
    return gs_value::decode_located_metered(encoded,directory,ordinal,layout.bindings[column].descriptor,meter,context,Poll);
}
// Input/default byte views must outlive the output row. A failed decode never
// publishes a row; callers must discard the partially written scratch values.
// A scan supplies the closure of projected/virtual inputs; other consumers
// decode every typed payload. Always validate the entire physical directory.
fn decode_metered<C,Poll>(layout: Layout, encoded: const u8[:], output: gs_value::Value[:],
    meter: gs_work::Meter&, context: C&, needed: const bool[:] = all_fields) -> gs_error::Code {
    if layout.version == 0 || layout.stored_fields < 0 || layout.stored_fields > layout.bindings.len ||
       output.len != layout.bindings.len || layout.defaults.len != output.len || layout.ordinals.len != output.len ||
       (needed.len != 0 && needed.len != output.len) {
        return gs_error::Code { status: gs_schema_expression::MISUSE };
    }
    let directory = gs_value::validate_directory_metered(encoded,meter,context,Poll);
    if directory.status != 0 { return gs_error::Code { status: directory.status }; }
    if directory.fields != layout.stored_fields { return gs_error::Code { status: gs_schema_expression::CORRUPT }; }
    for i in output.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_error::Code { status: meter.status }; }
        if needed.len != 0 && !needed[i] {
            // Generated programs receive a schema-shaped input bank. The
            // marked dependency closure is the only part their code can read.
            output[i] = gs_value::Value { descriptor: layout.bindings[i].descriptor }; continue;
        }
        let decoded = field_metered(layout,encoded,directory,i,meter,context,Poll).result;
        if decoded.status != 0 { return gs_error::Code { status: decoded.status, subcode: decoded.subcode }; }
        output[i] = decoded.value;
    }
    return gs_error::Code {};
}
