import goossql from "../../src";
import goossql.page;
import goossql.value;
import goossql.key;
import goossql.tree_page;
import goossql.equivalence;

// Test-only export root: no alternate production storage implementation.
export fn goose_sql_model_encode_page(bytes: u8[:], type_id: u16,
    page_id: u64, owner_id: u64, sequence: u64, flags: u32,
    lower: u16, upper: u16, count: u16, level: u16, aux0: u64, aux1: u64) -> i32 {
    let header = gs_page::Header {
        type_id: type_id, page_id: page_id, owner_id: owner_id,
        sequence: sequence, flags: flags, lower: lower, upper: upper,
        item_count: count, level: level, auxiliary_zero: aux0, auxiliary_one: aux1
    };
    return gs_page::encode_common_header(bytes, header);
}
export fn goose_sql_model_decode_page(bytes: const u8[:], page_id: u64, sequence: u64) -> i32 {
    return gs_page::validate_common_page(bytes, page_id, sequence).status;
}
export fn goose_sql_model_intervals(bytes: const u8[:]) -> i32 {
    return gs_page::validate_slotted_intervals(bytes);
}
// Test input is NOT a persisted row/key: fixed 40-byte scalar records plus a
// separate byte arena. SQL values are constructed directly, so paired codec
// mistakes cannot cancel in a decode-then-encode identity test. PDF §§15/31:
// production offset-directory writing is O(fields + payload), projected reads
// O(1) after directory validation; key writing is O(encoded bytes).
struct ModelSource { metadata: const u8[:], payload: const u8[:] }
fn model_value(source: ModelSource, index: i64) -> gs_value::ValueResult {
    if index < 0 || index >= source.metadata.len / 40 { return gs_value::ValueResult { status: 1016 }; }
    let bytes = source.metadata[index * 40..index * 40 + 40];
    if bytes[8] > 1 || bytes[9] > 1 { return gs_value::ValueResult { status: 1016 }; }
    let start: i64 = gs_page::read_u32(bytes,32); let length: i64 = gs_page::read_u32(bytes,36);
    if start > source.payload.len || length > source.payload.len - start { return gs_value::ValueResult { status: 1016 }; }
    return gs_value::ValueResult { value: gs_value::Value {
        descriptor: gs_value::Type { gs_page::read_u16(bytes,0),bytes[2],bytes[3],gs_page::read_u32(bytes,4) },
        is_null: bytes[8] == 1, integer: gs_page::read_u64(bytes,16) as! i64,
        real: binary::f64_of_bits(gs_page::read_u64(bytes,24)),
        bytes: source.payload[start..start + length]
    } };
}
export fn goose_sql_model_encode_row(metadata: const u8[:], payload: const u8[:], output: u8[:]) -> i32 {
    if metadata.len % 40 != 0 { return 1016; }
    let source = ModelSource { metadata,payload };
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let size = gs_value::row_size_source_metered(metadata.len / 40,source,meter,context,gs_work::uninterrupted,model_value);
    if size.status != 0 { return size.status; } if size.bytes != output.len { return 1016; }
    return gs_value::encode_validated_source_metered(metadata.len / 40,source,output,meter,context,gs_work::uninterrupted,model_value);
}
export fn goose_sql_model_encode_key(metadata: const u8[:], payload: const u8[:], output: u8[:]) -> i32 {
    if metadata.len % 40 != 0 || metadata.len / 40 > 32 { return 1016; }
    let source = ModelSource { metadata,payload }; let count = metadata.len / 40;
    var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32];
    for i in count {
        let read = model_value(source,i); if read.status != 0 { return read.status; }
        terms[i] = gs_key::Term { value: read.value, descending: metadata[i * 40 + 9] == 1 };
    }
    return gs_key::encode(terms[..count],output);
}
// Same independently constructed pair flows through ordering, all SQL NULL
// modes and the production typed hash. Byte-key generation is a separate call.
export fn goose_sql_model_compare_pair(a_meta: const u8[:], a_bytes: const u8[:], b_meta: const u8[:], b_bytes: const u8[:], out: u8[:]) -> i32 {
    if a_meta.len == 0 || a_meta.len != b_meta.len || a_meta.len % 40 != 0 || a_meta.len / 40 > 32 || out.len != 24 { return 1016; }
    let count = a_meta.len / 40;
    let a = ModelSource { a_meta,a_bytes }; let b = ModelSource { b_meta,b_bytes };
    var left: gs_value::Value[32] = [gs_value::Value {};32]; var right: gs_value::Value[32] = [gs_value::Value {};32];
    var policy: gs_equivalence::SortOrder[32] = [gs_equivalence::SortOrder {};32];
    for i in count {
        let l = model_value(a,i); if l.status != 0 { return l.status; }
        let r = model_value(b,i); if r.status != 0 { return r.status; }
        left[i] = l.value; right[i] = r.value;
        policy[i] = gs_equivalence::SortOrder { a_meta[40 * i + 9] == 1,a_meta[40 * i + 10] == 1 };
    }
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let order = gs_equivalence::order_row_metered(left[..count],right[..count],policy[..count],meter,context,gs_work::uninterrupted);
    if order.status != 0 { return order.status; }
    gs_page::write_u32(out,0,order.order as! u32);
    for mode in gs_equivalence::PREDICATE..gs_equivalence::UNIQUE + 1 {
        let result = gs_equivalence::equal_row_metered(left[..count],right[..count],mode,meter,context,gs_work::uninterrupted);
        if result.status != 0 { return result.status; }
        out[3 + mode] = result.truth;
    }
    let first = gs_equivalence::hash_row_metered(left[..count],31,47,meter,context,gs_work::uninterrupted);
    let second = gs_equivalence::hash_row_metered(right[..count],31,47,meter,context,gs_work::uninterrupted);
    if first.status != 0 || second.status != 0 { return if first.status != 0 { first.status } else { second.status }; }
    out[7] = (if first.has_null { 1 } else { 0 }) | (if second.has_null { 2 } else { 0 });
    gs_page::write_u64(out,8,first.value); gs_page::write_u64(out,16,second.value);
    return 0;
}

fn publish_model_value(value: gs_value::Value, is_null: u8&, integer: i64&, real: f64&, length: i64&) {
    is_null = if value.is_null { 1 } else { 0 }; integer = value.integer; real = value.real; length = value.bytes.len;
}
fn copy_model_bytes(value: gs_value::Value, output: u8[:]) -> i32 {
    if value.bytes.len > output.len { return 1011; }
    for i in value.bytes.len { output[i] = value.bytes[i]; } return 0;
}
export fn goose_sql_model_decode_row_field(bytes: const u8[:], index: i64,
    tag: u16, precision: u8, scale: u8, collation: u32,
    is_null: u8&, integer: i64&, real: f64&, output: u8[:], length: i64&) -> i32 {
    let directory = gs_value::validate_directory(bytes); if directory.status != 0 { return directory.status; }
    let value = gs_value::decode_field(bytes,directory,index,gs_value::Type { tag,precision,scale,collation });
    if value.status != 0 { return value.status; }
    let copied = copy_model_bytes(value.value,output); if copied != 0 { return copied; }
    publish_model_value(value.value,is_null,integer,real,length); return 0;
}
export fn goose_sql_model_decode_key_term(bytes: const u8[:], start: i64,
    tag: u16, precision: u8, scale: u8, collation: u32, descending: u8,
    is_null: u8&, integer: i64&, real: f64&, output: u8[:], length: i64&, next: i64&) -> i32 {
    if descending > 1 { return 1016; }
    let value = gs_key::decode_term(bytes,start,gs_value::Type { tag,precision,scale,collation },descending == 1,output);
    if value.status != 0 { return value.status; }
    // Variable key bytes already occupy the caller's decode scratch.
    publish_model_value(value.value,is_null,integer,real,length); next = value.next; return 0;
}
export fn goose_sql_model_encode_separator(prefix: const u8[:], row_id: u64, output: u8[:]) -> i32 {
    if prefix.len < 1 || prefix.len > gs_key::MAX_KEY_BYTES || !gs_tree_page::valid_row_id(row_id) || output.len != prefix.len + 8 { return 1016; }
    let cell = gs_tree_page::Cell { row_id: row_id, key_length: prefix.len };
    gs_tree_page::write_separator(output,prefix,cell,gs_page::TREE_INDEX); return 0;
}
export fn goose_sql_model_decode_separator(bytes: const u8[:], row_id: u64&, key_length: i64&) -> i32 {
    let header = gs_page::Header { type_id: gs_page::INTERNAL, page_id: 2, flags: gs_page::TREE_INDEX, level: 1 };
    let cell = gs_tree_page::decode_cell(bytes,header); if cell.status != 0 { return cell.status; }
    row_id = cell.row_id; key_length = cell.key_length; return 0;
}
fn main() {}
