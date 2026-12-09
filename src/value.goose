import binary;
import .page;
import .unicode;
import .work;
import .error;
namespace gs_value;

const BOOLEAN: u16 = 1;
const BIGINT: u16 = 2;
const DOUBLE: u16 = 3;
const DECIMAL: u16 = 4;
const TEXT: u16 = 5;
const BLOB: u16 = 6;
const DATE: u16 = 7;
const TIMESTAMP: u16 = 8;
const MAX_VALUE_BYTES: i64 = 16777216;
const MAX_ROW_BYTES: i64 = 33554432;
// Generic execution rows can include hidden keys and concatenated join inputs.
// SQL table/result schemas remain capped at 1024 by their schema validators;
// this codec's existing u16 header is the internal representation bound.
const MAX_ROW_FIELDS: i64 = 65535;
const CORRUPT: i32 = 1013;
const TYPE: i32 = 1004;
const RANGE: i32 = 1005;
const LIMIT: i32 = 1011;

struct Type {
    tag: u16 = BIGINT,
    precision: u8 = 0,
    scale: u8 = 0,
    collation: u32 = 0
}
struct Value {
    descriptor: Type = Type {},
    is_null: bool = true,
    integer: i64 = 0,
    real: f64 = 0.0,
    bytes: const u8[:] = ""
}
struct ValueResult { status: i32 = 0, value: Value = Value {}, subcode: u32 = 0 }
struct SizeResult { status: i32 = 0, bytes: i64 = 0 }
struct RowDirectory {
    status: i32 = 0,
    fields: i64 = 0,
    bitmap: i64 = 0,
    values: i64 = 0
}

fn valid_type(descriptor: Type) -> bool {
    if descriptor.tag < BOOLEAN || descriptor.tag > TIMESTAMP { return false; }
    if descriptor.tag == DECIMAL {
        if descriptor.precision < 1 || descriptor.precision > 18 || descriptor.scale > descriptor.precision { return false; }
    } else if descriptor.precision != 0 || descriptor.scale != 0 { return false; }
    return descriptor.collation == (if descriptor.tag == TEXT { 1 } else { 0 });
}
fn coefficient_limit(precision: u8) -> i64 {
    var power: i64 = 1;
    for i in precision { power *= 10; }
    return power - 1;
}
fn validate(value: Value) -> i32 {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return validate_metered(value,meter,context,gs_work::uninterrupted);
}
fn validate_metered<C,F>(value: Value, meter: gs_work::Meter&, context: C&) -> i32 {
    return validation_metered(value,meter,context,F).status;
}
fn text_validation_metered<C,F>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> gs_error::Code {
    let validation = goossql::utf8_validate_metered(bytes,meter,context,F);
    return gs_error::Code { status: validation.status,
        subcode: if validation.status != 0 && meter.status == 0 { gs_error::TYPE_INVALID_UTF8 } else { 0 } };
}
fn validation_metered<C,F>(value: Value, meter: gs_work::Meter&, context: C&) -> gs_error::Code {
    if !gs_work::spend(meter,context,1,F) { return gs_error::Code { status: meter.status }; }
    if !valid_type(value.descriptor) { return gs_error::Code { status: TYPE }; }
    if value.is_null { return gs_error::Code {}; }
    let tag = value.descriptor.tag;
    if tag == BOOLEAN && (value.integer < 0 || value.integer > 1) { return gs_error::Code { status: RANGE }; }
    if tag == DOUBLE && (binary::bits_of_f64(value.real) >> 52) & 0x7ff == 0x7ff { return gs_error::Code { status: RANGE }; }
    if tag == DECIMAL {
        let limit = coefficient_limit(value.descriptor.precision);
        if value.integer < -limit || value.integer > limit { return gs_error::Code { status: RANGE }; }
    }
    if tag == DATE && (value.integer < 0 || value.integer > 3652058) { return gs_error::Code { status: RANGE }; }
    if tag == TIMESTAMP && (value.integer < -62135596800000000 || value.integer > 253402300799999999) { return gs_error::Code { status: RANGE }; }
    if tag == TEXT || tag == BLOB {
        if value.bytes.len > MAX_VALUE_BYTES { return gs_error::Code { status: LIMIT }; }
        if tag == TEXT { return text_validation_metered(value.bytes,meter,context,F); }
    }
    return gs_error::Code {};
}
// Only persisted bytes turn a failed scalar validation into corruption.
fn storage_validation_metered<C,F>(value: Value, meter: gs_work::Meter&, context: C&) -> gs_error::Code {
    let validation = validation_metered(value,meter,context,F);
    if validation.status == 0 || meter.status != 0 { return validation; }
    return gs_error::Code { status: CORRUPT,
        subcode: if validation.subcode == gs_error::TYPE_INVALID_UTF8 { gs_error::CORRUPT_INVALID_UTF8 } else { 0 } };
}
fn payload_size(value: Value) -> i64 {
    if value.is_null { return 0; }
    let tag = value.descriptor.tag;
    return if tag == BOOLEAN { 1 } else if tag == DATE { 4 }
        else if tag == TEXT || tag == BLOB { value.bytes.len } else { 8 };
}
fn scalar_size(value: Value) -> SizeResult {
    let status = validate(value);
    if status != 0 { return SizeResult { status: status }; }
    return SizeResult { bytes: payload_size(value) };
}
fn encode_scalar(value: Value, output: u8[:]) -> i32 {
    let size = scalar_size(value);
    if size.status != 0 { return size.status; }
    if size.bytes != output.len { return 1016; }
    return encode_validated_scalar(value,output);
}
fn encode_validated_scalar(value: Value, output: u8[:]) -> i32 {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return encode_validated_scalar_metered(value,output,meter,context,gs_work::uninterrupted);
}
fn encode_validated_scalar_metered<C,Poll>(value: Value, output: u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    if value.is_null { return 0; }
    let tag = value.descriptor.tag;
    if tag == TEXT || tag == BLOB {
        for i in output.len {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            output[i] = value.bytes[i];
        }
        return 0;
    }
    let raw = if tag == DOUBLE { binary::bits_of_f64(if value.real == 0.0 { 0.0 } else { value.real }) }
        else { value.integer as! u64 };
    if !gs_work::spend(meter,context,output.len as u64,Poll) { return meter.status; }
    return gs_page::write_uint_le(output,0,output.len,raw);
}
fn decode_scalar(descriptor: Type, is_null: bool, bytes: const u8[:]) -> ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return decode_scalar_metered(descriptor,is_null,bytes,meter,context,gs_work::uninterrupted);
}
fn decode_scalar_metered<C,Poll>(descriptor: Type, is_null: bool, bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> ValueResult {
    if descriptor.tag == BIGINT && descriptor.precision == 0 && descriptor.scale == 0 && descriptor.collation == 0 {
        if is_null {
            if !gs_work::spend(meter,context,1,Poll) { return ValueResult { status: meter.status }; }
            if bytes.len != 0 { return ValueResult { status: CORRUPT }; }
            return ValueResult { value: Value { descriptor: descriptor, is_null: true } };
        }
        if bytes.len != 8 {
            if !gs_work::spend(meter,context,1,Poll) { return ValueResult { status: meter.status }; }
            return ValueResult { status: CORRUPT };
        }
        if !gs_work::spend(meter,context,9,Poll) { return ValueResult { status: meter.status }; }
        gs_work::count(meter.physical.decoded_bytes,8);
        return ValueResult { value: Value { descriptor: descriptor, is_null: false, integer: gs_page::read_u64(bytes,0) as! i64 } };
    }
    if !gs_work::spend(meter,context,1,Poll) { return ValueResult { status: meter.status }; }
    if !valid_type(descriptor) { return ValueResult { status: 1014 }; }
    var value = Value { descriptor: descriptor, is_null: is_null };
    if is_null {
        if bytes.len != 0 { return ValueResult { status: CORRUPT }; }
        return ValueResult { value: value };
    }
    if descriptor.tag == TEXT || descriptor.tag == BLOB { value.bytes = bytes; }
    else {
        let expected: i64 = if descriptor.tag == BOOLEAN { 1 } else if descriptor.tag == DATE { 4 } else { 8 };
        if bytes.len != expected { return ValueResult { status: CORRUPT }; }
        if !gs_work::spend(meter,context,expected as u64,Poll) { return ValueResult { status: meter.status }; }
        let raw, status = gs_page::read_uint_le(bytes,0,expected);
        if status != 0 { return ValueResult { status: CORRUPT }; }
        if descriptor.tag == DOUBLE {
            value.real = binary::f64_of_bits(raw);
            if value.real == 0.0 { value.real = 0.0; }
        } else { value.integer = raw as! i64; }
    }
    let validation = storage_validation_metered(value,meter,context,Poll);
    if validation.status != 0 { return ValueResult { status: validation.status, subcode: validation.subcode }; }
    gs_work::count(meter.physical.decoded_bytes,bytes.len as u64);
    return ValueResult { value: value };
}
fn encode_type(descriptor: Type, output: u8[:]) -> i32 {
    if !valid_type(descriptor) { return TYPE; }
    if output.len != 8 { return 1016; }
    gs_page::write_u16(output,0,descriptor.tag);
    output[2] = descriptor.precision;
    output[3] = descriptor.scale;
    gs_page::write_u32(output,4,descriptor.collation);
    return 0;
}
fn decode_type(bytes: const u8[:]) -> Type, i32 {
    if bytes.len != 8 { return Type {}, CORRUPT; }
    let descriptor = Type { gs_page::read_u16(bytes,0), bytes[2], bytes[3], gs_page::read_u32(bytes,4) };
    return descriptor, if valid_type(descriptor) { 0 } else { 1014 };
}
fn row_prefix_size(fields: i64) -> i64 {
    if fields < 0 || fields > MAX_ROW_FIELDS { return -1; }
    return 8 + (fields + 1) * 4 + (fields + 7) / 8;
}
fn row_size(values: const Value[:]) -> SizeResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return row_size_metered(values,meter,context,gs_work::uninterrupted);
}
fn row_size_metered<C,F>(values: const Value[:], meter: gs_work::Meter&, context: C&) -> SizeResult {
    return row_size_source_metered(values.len,values,meter,context,F,direct_row_value);
}
fn direct_row_value(values: const Value[:], index: i64) -> ValueResult { return ValueResult { value: values[index] }; }
// A stable source supplies one validated/borrowed scalar at a time. The same
// canonical codec serves arrays and projected provider vectors without an
// allocated Value directory: O(fields + payload bytes), O(1) auxiliary space.
fn row_size_source_metered<C,Poll,S,Read>(fields: i64, source: S, meter: gs_work::Meter&, context: C&) -> SizeResult {
    var size = row_prefix_size(fields);
    if size < 0 { return SizeResult { status: LIMIT }; }
    for index in fields {
        let fetched = Read(source,index); if fetched.status != 0 { return SizeResult { status: fetched.status }; }
        let status = validate_metered(fetched.value,meter,context,Poll);
        if status != 0 { return SizeResult { status: status }; }
        let bytes = payload_size(fetched.value);
        if bytes > MAX_ROW_BYTES - size { return SizeResult { status: LIMIT }; }
        size += bytes;
    }
    return SizeResult { bytes: size };
}
fn encode_row(values: const Value[:], output: u8[:]) -> i32 {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return encode_row_metered(values,output,meter,context,gs_work::uninterrupted);
}
fn encode_row_metered<C,Poll>(values: const Value[:], output: u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    let size = row_size_metered(values,meter,context,Poll);
    if size.status != 0 { return size.status; }
    if output.len != size.bytes { return 1016; }
    return encode_validated_row_metered(values,output,meter,context,Poll);
}
// values must remain immutable after successful row_size_metered validation.
// This avoids a second UTF8/domain scan when a caller first sizes its admitted
// destination. Bounds are checked here too; this helper cannot forge a slice.
fn encode_validated_row_metered<C,Poll>(values: const Value[:], output: u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    return encode_validated_source_metered(values.len,values,output,meter,context,Poll,direct_row_value);
}
// Source descriptors and values must remain immutable between sizing and this
// write, exactly as for the array adapter above. Read failures are propagated.
fn encode_validated_source_metered<C,Poll,S,Read>(fields: i64, source: S, output: u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    let prefix = row_prefix_size(fields);
    if prefix < 0 || output.len < prefix || output.len > MAX_ROW_BYTES { return 1016; }
    let bitmap = 8 + (fields + 1) * 4;
    let start = bitmap + (fields + 7) / 8;
    if !gs_work::spend(meter,context,8,Poll) { return meter.status; }
    gs_page::write_u16(output,0,fields as u16);
    gs_page::write_u16(output,2,0);
    gs_page::write_u32(output,4,(output.len - start) as u32);
    for i in bitmap..start {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        output[i] = 0;
    }
    var offset: i64 = 0;
    for i in fields {
        if !gs_work::spend(meter,context,5,Poll) { return meter.status; }
        gs_page::write_u32(output,8 + i * 4,offset as u32);
        let fetched = Read(source,i); if fetched.status != 0 { return fetched.status; }
        let value = fetched.value;
        if value.is_null { output[bitmap + i / 8] |= 1 as u8 << (i % 8); }
        let scalar_bytes = payload_size(value);
        if scalar_bytes > output.len - start - offset { return 1016; }
        let status = encode_validated_scalar_metered(value,output[start + offset..start + offset + scalar_bytes],meter,context,Poll);
        if status != 0 { return status; }
        offset += scalar_bytes;
    }
    if offset != output.len - start { return 1016; }
    if !gs_work::spend(meter,context,4,Poll) { return meter.status; }
    gs_page::write_u32(output,8 + fields * 4,offset as u32);
    return 0;
}
// Validating the entire directory once gives O(1) projected field location.
// O(fields) time/O(1) scratch; field payloads are validated on projection.
fn validate_directory(bytes: const u8[:]) -> RowDirectory {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return validate_directory_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn validate_directory_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> RowDirectory {
    if !gs_work::spend(meter,context,1,Poll) { return RowDirectory { status: meter.status }; }
    if bytes.len < 12 || bytes.len > MAX_ROW_BYTES { return RowDirectory { status: CORRUPT }; }
    let fields: i64 = gs_page::read_u16(bytes,0);
    if gs_page::read_u16(bytes,2) != 0 { return RowDirectory { status: CORRUPT }; }
    let bitmap = 8 + (fields + 1) * 4;
    let values = bitmap + (fields + 7) / 8;
    if values > bytes.len { return RowDirectory { status: CORRUPT }; }
    let value_bytes: i64 = gs_page::read_u32(bytes,4);
    if value_bytes != bytes.len - values || gs_page::read_u32(bytes,8) != 0 { return RowDirectory { status: CORRUPT }; }
    var previous: i64 = 0;
    for i in fields {
        if !gs_work::spend(meter,context,5,Poll) { return RowDirectory { status: meter.status }; }
        let next: i64 = gs_page::read_u32(bytes,12 + i * 4);
        if next < previous || next > value_bytes { return RowDirectory { status: CORRUPT }; }
        if bytes[bitmap + i / 8] & (1 as u8 << (i % 8)) != 0 && next != previous {
            return RowDirectory { status: CORRUPT };
        }
        previous = next;
    }
    if previous != value_bytes { return RowDirectory { status: CORRUPT }; }
    if fields % 8 != 0 && bytes[values - 1] >> (fields % 8) != 0 { return RowDirectory { status: CORRUPT }; }
    return RowDirectory { 0,fields,bitmap,values };
}
fn decode_field(bytes: const u8[:], directory: RowDirectory, index: i64, descriptor: Type) -> ValueResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return decode_field_metered(bytes,directory,index,descriptor,meter,context,gs_work::uninterrupted);
}
fn decode_field_metered<C,Poll>(bytes: const u8[:], directory: RowDirectory, index: i64, descriptor: Type, meter: gs_work::Meter&, context: C&) -> ValueResult {
    return decode_located_metered(bytes,directory,index,descriptor,meter,context,Poll).result;
}
// The offset belongs to the same authenticated scalar that was decoded.
// Table windows can retain a span into their owned overflow row without
// reading the directory twice or copying the overflow payload again.
struct LocatedField { result: ValueResult = ValueResult {}, offset: i64 = -1 }
fn decode_located_metered<C,Poll>(bytes: const u8[:], directory: RowDirectory, index: i64,
    descriptor: Type, meter: gs_work::Meter&, context: C&) -> LocatedField {
    if !gs_work::spend(meter,context,1,Poll) { return LocatedField { result: ValueResult { status: meter.status } }; }
    if directory.status != 0 || directory.fields < 0 || directory.fields > MAX_ROW_FIELDS ||
       index < 0 || index >= directory.fields { return LocatedField { result: ValueResult { status: CORRUPT } }; }
    // Directory is ordinary metadata, not an unchecked capability. Check every
    // computed range again so callers cannot forge it into an out-of-bounds read.
    if directory.bitmap != 8 + (directory.fields + 1) * 4 ||
       directory.values != directory.bitmap + (directory.fields + 7) / 8 || directory.values > bytes.len ||
       !gs_page::contains(bytes,8 + index * 4,8) { return LocatedField { result: ValueResult { status: CORRUPT } }; }
    let start: i64 = gs_page::read_u32(bytes,8 + index * 4);
    let end: i64 = gs_page::read_u32(bytes,12 + index * 4);
    if start > end || end > bytes.len - directory.values { return LocatedField { result: ValueResult { status: CORRUPT } }; }
    let is_null = bytes[directory.bitmap + index / 8] & (1 as u8 << (index % 8)) != 0;
    let offset = directory.values + start;
    return LocatedField { result: decode_scalar_metered(descriptor,is_null,bytes[offset..directory.values + end],meter,context,Poll),
        offset: offset };
}
