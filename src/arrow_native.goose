import .arrow;
import .ffi;
import .native;
namespace gs_arrow_native;

// Native C callbacks remain opaque integers: Goose never invokes them, and no
// foreign release enters Goose. All pointer carriers below have checked 64-bit
// C layouts. Caller owns/reserves every temporary RawColumn before marshalling.
const RAW_COLUMN_BYTES: u64 = 112;
struct Column {
    struct_size: u32 = 112, abi_revision: u32 = gs_ffi::ABI_REVISION,
    descriptor: gs_value::Type = gs_value::Type {}, nullable: u32 = 0, flags: u32 = 0,
    name: gs_ffi::Bytes = gs_ffi::Bytes {}, null_count: u64 = 0,
    validity: gs_ffi::Bytes = gs_ffi::Bytes {}, offsets: gs_ffi::Bytes = gs_ffi::Bytes {},
    data: gs_ffi::Bytes = gs_ffi::Bytes {}, reserved: u64[2] = [0;2]
}
struct Batch {
    struct_size: u32 = 56, abi_revision: u32 = gs_ffi::ABI_REVISION,
    rows: u64 = 0, columns: u64 = 0, column_count: u64 = 0,
    flags: u64 = 0, reserved: u64[2] = [0;2]
}
struct Capacity {
    struct_size: u32 = 48, abi_revision: u32 = gs_ffi::ABI_REVISION,
    schema_bytes: u64 = 0, array_bytes: u64 = 0, total_bytes: u64 = 0,
    reserved: u64[2] = [0;2]
}
struct Stats {
    struct_size: u32 = 72, abi_revision: u32 = gs_ffi::ABI_REVISION,
    retained_bytes: u64 = 0, peak_bytes: u64 = 0, cap_bytes: u64 = 0,
    live_schema_nodes: u64 = 0, live_array_nodes: u64 = 0, export_count: u64 = 0,
    reserved: u64[2] = [0;2]
}
struct Schema {
    format: u64 = 0, name: u64 = 0, metadata: u64 = 0, flags: i64 = 0,
    n_children: i64 = 0, children: u64 = 0, dictionary: u64 = 0,
    release: u64 = 0, private_data: u64 = 0
}
struct Array {
    length: i64 = 0, null_count: i64 = 0, offset: i64 = 0,
    n_buffers: i64 = 0, n_children: i64 = 0, buffers: u64 = 0,
    children: u64 = 0, dictionary: u64 = 0, release: u64 = 0, private_data: u64 = 0
}
extern fn context_required() -> u64 = "gs_arrow_context_required";
extern fn create(cap: u64, admitted: u64, retained_ceiling: u64, out: u64&, error: gs_native::Error&) -> i32 = "goose_sql_arrow_context_create";
extern fn destroy(context: u64&, error: gs_native::Error&) -> i32 = "goose_sql_arrow_context_destroy";
extern fn set_cap(context: u64, cap: u64, error: gs_native::Error&) -> i32 = "goose_sql_arrow_set_cap";
extern fn stats(context: u64, out: Stats&, error: gs_native::Error&) -> i32 = "goose_sql_arrow_memory_stats";
extern fn required(batch: const Batch&, out: Capacity&, error: gs_native::Error&) -> i32 = "goose_sql_arrow_required";
extern fn export_reserved(context: u64, batch: const Batch&, admitted: u64, retained_ceiling: u64,
    schema: Schema&, array: Array&, error: gs_native::Error&) -> i32 = "goose_sql_arrow_export";
extern fn release_export(schema: Schema&, array: Array&) -> i32 = "goose_sql_arrow_release_export";

fn span(source: gs_arrow::Span, payload: const u8[:]) -> gs_ffi::Bytes {
    return gs_ffi::bytes(payload[source.offset..source.offset + source.length]);
}
// layout/columns/payload are successful measure+pack output, not untrusted wire
// input. Native required/export borrow all addresses only until that call ends.
fn marshal<C,F>(fields: const gs_arrow::Field[:], layout: const gs_arrow::Layout&,
    columns: const gs_arrow::Column[:], payload: const u8[:], output: Column[:],
    meter: gs_work::Meter&, context: C&) -> i32 {
    if layout.status != 0 { return layout.status; }
    if layout.fields != fields.len || columns.len != fields.len || output.len != fields.len || layout.bytes != payload.len { return gs_arrow::MISUSE; }
    for c in fields.len {
        if !gs_work::spend(meter,context,1,F) { return meter.status; }
        let source = columns[c];
        output[c] = Column { descriptor: source.descriptor, nullable: source.nullable,
            name: gs_ffi::bytes(fields[c].name), null_count: source.null_count,
            validity: span(source.validity,payload), offsets: span(source.offsets,payload), data: span(source.data,payload) };
    }
    return 0;
}
fn batch(rows: i64, columns: const Column[:]) -> Batch {
    return Batch { rows: rows as u64, columns: gs_ffi::bytes(bytes_of(columns)).data, column_count: columns.len as u64 };
}
