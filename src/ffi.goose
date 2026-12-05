import binary;
import .value;
import .work;
import .bytes;
namespace gs_ffi;

const ABI_REVISION: u32 = 2;
const MISUSE: i32 = 1016;
// Goose extern structs must be flat. C pointers occupy opaque u64 slots on the
// supported 64-bit ABIs; they are NEVER dereferenced by Goose or retained beyond
// the documented native owner. platform/ffi.c checks the native ABI sizes.
struct Bytes { data: u64 = 0, size: u64 = 0 }
struct Value {
    descriptor: gs_value::Type = gs_value::Type {},
    is_null: u32 = 1, reserved: u32 = 0,
    integer: i64 = 0, real: f64 = 0.0, bytes: Bytes = Bytes {}
}
struct Field {
    descriptor: gs_value::Type = gs_value::Type {},
    nullable: u32 = 1, reserved: u32 = 0, name: Bytes = Bytes {}
}
struct ColumnView {
    descriptor: gs_value::Type = gs_value::Type {},
    integers: Bytes = Bytes {}, reals: Bytes = Bytes {}, bytes: Bytes = Bytes {},
    offsets: Bytes = Bytes {}, validity: Bytes = Bytes {}
}
struct BatchView {
    struct_size: u32 = 32, abi_revision: u32 = ABI_REVISION,
    rows: u64 = 0, column_count: u64 = 0, columns: u64 = 0
}
extern fn little_endian() -> u32 = "goose_sql_native_little_endian";
extern fn native_alignment() -> u32 = "goose_sql_native_alignment";

// The source must remain live and unchanged until the native consumer returns.
// bytes_of(flat_array) supplies the same zero-copy view for typed pointer fields.
fn bytes(source: const u8[:]) -> Bytes {
    if source.len == 0 { return Bytes {}; }
    return Bytes { data: gs_bytes::address_raw(source[0]), size: source.len as u64 };
}
fn scalar(source: gs_value::Value) -> Value {
    var result = Value { descriptor: source.descriptor, is_null: if source.is_null { 1 } else { 0 } };
    if source.is_null { return result; }
    let tag = source.descriptor.tag;
    if tag == gs_value::TEXT || tag == gs_value::BLOB { result.bytes = bytes(source.bytes); }
    else if tag == gs_value::DOUBLE { result.real = source.real; }
    else { result.integer = source.integer; }
    return result;
}
struct View { status: i32 = 0, bytes: const u8[:] = "" }
// Recover only a slice of caller-owned storage, never an arbitrary foreign
// pointer. Native result builders copy into this storage before returning.
fn recover(source: Bytes, storage: const u8[:]) -> View {
    if source.size == 0 { return View { bytes: storage[..0] }; }
    if source.data == 0 || source.size > storage.len as u64 { return View { status: MISUSE }; }
    let base = gs_bytes::address_raw(storage[0]);
    if source.data < base { return View { status: MISUSE }; }
    let offset = source.data - base;
    if offset > storage.len as u64 || source.size > storage.len as u64 - offset { return View { status: MISUSE }; }
    return View { bytes: storage[(offset as i64)..((offset + source.size) as i64)] };
}
fn scalar(source: Value, storage: const u8[:]) -> gs_value::ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return scalar_metered(source,storage,meter,context,gs_work::uninterrupted);
}
fn scalar_metered<C,F>(source: Value, storage: const u8[:], meter: gs_work::Meter&, context: C&) -> gs_value::ValueResult {
    if source.is_null > 1 || source.reserved != 0 || !gs_value::valid_type(source.descriptor) {
        return gs_value::ValueResult { status: MISUSE };
    }
    let tag = source.descriptor.tag;
    let variable = tag == gs_value::TEXT || tag == gs_value::BLOB;
    if (source.is_null != 0 || variable || tag == gs_value::DOUBLE) && source.integer != 0 {
        return gs_value::ValueResult { status: MISUSE };
    }
    if (source.is_null != 0 || tag != gs_value::DOUBLE) && binary::bits_of_f64(source.real) != 0 {
        return gs_value::ValueResult { status: MISUSE };
    }
    if (source.is_null != 0 || !variable) && (source.bytes.data != 0 || source.bytes.size != 0) {
        return gs_value::ValueResult { status: MISUSE };
    }
    var result = gs_value::Value { descriptor: source.descriptor, is_null: source.is_null != 0,
        integer: source.integer, real: source.real };
    if !result.is_null && variable {
        let copied = recover(source.bytes,storage);
        if copied.status != 0 { return gs_value::ValueResult { status: copied.status }; }
        result.bytes = copied.bytes;
    }
    return gs_value::ValueResult { status: gs_value::validate_metered(result,meter,context,F), value: result };
}
