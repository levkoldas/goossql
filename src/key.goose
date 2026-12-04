import .value;
namespace gs_key;

const MAX_KEY_BYTES: i64 = 1024;
struct Term { value: gs_value::Value, descending: bool = false }
struct DecodedTerm {
    status: i32 = 0,
    value: gs_value::Value = gs_value::Value {},
    next: i64 = 0
}
fn term_size(term: Term) -> gs_value::SizeResult {
    let status = gs_value::validate(term.value);
    if status != 0 { return gs_value::SizeResult { status: status }; }
    if term.value.is_null { return gs_value::SizeResult { bytes: 1 }; }
    let tag = term.value.descriptor.tag;
    var size: i64 = 1;
    if tag == gs_value::TEXT || tag == gs_value::BLOB {
        size += 2;
        for byte in term.value.bytes {
            size += if byte == 0 { 2 } else { 1 };
            if size > MAX_KEY_BYTES { return gs_value::SizeResult { status: 1011 }; }
        }
    } else { size += gs_value::payload_size(term.value); }
    return gs_value::SizeResult { bytes: size };
}
fn size(terms: const Term[:]) -> gs_value::SizeResult {
    if terms.len < 1 || terms.len > 32 { return gs_value::SizeResult { status: 1011 }; }
    var bytes: i64 = 0;
    for term in terms {
        let part = term_size(term);
        if part.status != 0 { return part; }
        if part.bytes > MAX_KEY_BYTES - bytes { return gs_value::SizeResult { status: 1011 }; }
        bytes += part.bytes;
    }
    return gs_value::SizeResult { bytes: bytes };
}
// Fixed-width ordered transforms and zero-escape framing are §15's exact
// current codec. O(key bytes) time and O(1) scratch, no allocation.
fn encode(terms: const Term[:], output: u8[:]) -> i32 {
    let required = size(terms);
    if required.status != 0 { return required.status; }
    if output.len != required.bytes { return 1016; }
    var offset: i64 = 0;
    for term in terms {
        let start = offset;
        let value = term.value;
        output[offset] = if value.is_null { 2 } else { 1 };
        offset += 1;
        if !value.is_null {
            let tag = value.descriptor.tag;
            if tag == gs_value::TEXT || tag == gs_value::BLOB {
                for byte in value.bytes {
                    output[offset] = byte; offset += 1;
                    if byte == 0 { output[offset] = 255; offset += 1; }
                }
                output[offset] = 0; output[offset + 1] = 0; offset += 2;
            } else {
                var raw: u64 = value.integer as! u64;
                if tag == gs_value::DOUBLE {
                    raw = binary::bits_of_f64(if value.real == 0.0 { 0.0 } else { value.real });
                    raw = if raw >> 63 != 0 { ~raw } else { raw ^ 0x8000000000000000 };
                } else if tag != gs_value::BOOLEAN && tag != gs_value::DATE { raw ^= 0x8000000000000000; }
                let width = gs_value::payload_size(value);
                for i in width { output[offset + i] = (raw >> ((width - i - 1) * 8)) as! u8; }
                offset += width;
            }
        }
        if term.descending { for i in start..offset { output[i] = ~output[i]; } }
    }
    return 0;
}
fn decoded_byte(byte: u8, descending: bool) -> u8 { return if descending { ~byte } else { byte }; }
fn decode_term(bytes: const u8[:], start: i64, descriptor: gs_value::Type,
               descending: bool, scratch: u8[:]) -> DecodedTerm {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return decode_term_metered(bytes,start,descriptor,descending,scratch,meter,context,gs_work::uninterrupted);
}
fn decode_term_metered<C,Poll>(bytes: const u8[:], start: i64, descriptor: gs_value::Type,
               descending: bool, scratch: u8[:], meter: gs_work::Meter&, context: C&) -> DecodedTerm {
    if !gs_work::spend(meter,context,1,Poll) { return DecodedTerm { status: meter.status }; }
    if bytes.len > MAX_KEY_BYTES || start < 0 || start >= bytes.len { return DecodedTerm { status: 1013 }; }
    if !gs_value::valid_type(descriptor) { return DecodedTerm { status: 1014 }; }
    let marker = decoded_byte(bytes[start],descending);
    gs_work::count(meter.physical.decoded_bytes);
    var value = gs_value::Value { descriptor: descriptor };
    if marker == 2 { return DecodedTerm { value: value, next: start + 1 }; }
    if marker != 1 { return DecodedTerm { status: 1013 }; }
    value.is_null = false;
    var position = start + 1;
    let tag = descriptor.tag;
    if tag == gs_value::TEXT || tag == gs_value::BLOB {
        var length: i64 = 0;
        var complete = false;
        while position < bytes.len {
            if !gs_work::spend(meter,context,1,Poll) { return DecodedTerm { status: meter.status }; }
            let byte = decoded_byte(bytes[position],descending);
            gs_work::count(meter.physical.decoded_bytes);
            position += 1;
            if byte == 0 {
                if position == bytes.len { return DecodedTerm { status: 1013 }; }
                if !gs_work::spend(meter,context,1,Poll) { return DecodedTerm { status: meter.status }; }
                let escaped = decoded_byte(bytes[position],descending);
                gs_work::count(meter.physical.decoded_bytes);
                position += 1;
                if escaped == 0 { complete = true; break; }
                if escaped != 255 { return DecodedTerm { status: 1013 }; }
            }
            if length == scratch.len { return DecodedTerm { status: 1011 }; }
            scratch[length] = byte;
            length += 1;
        }
        if !complete { return DecodedTerm { status: 1013 }; }
        value.bytes = scratch[..length];
    } else {
        let width: i64 = if tag == gs_value::BOOLEAN { 1 } else if tag == gs_value::DATE { 4 } else { 8 };
        if width > bytes.len - position { return DecodedTerm { status: 1013 }; }
        if !gs_work::spend(meter,context,width as u64,Poll) { return DecodedTerm { status: meter.status }; }
        var raw: u64 = 0;
        for i in width { raw = (raw << 8) | decoded_byte(bytes[position + i],descending); }
        gs_work::count(meter.physical.decoded_bytes,width as u64);
        position += width;
        if tag == gs_value::DOUBLE {
            raw = if raw >> 63 != 0 { raw ^ 0x8000000000000000 } else { ~raw };
            if raw == 0x8000000000000000 { return DecodedTerm { status: 1013 }; }
            value.real = binary::f64_of_bits(raw);
        } else {
            if tag != gs_value::BOOLEAN && tag != gs_value::DATE { raw ^= 0x8000000000000000; }
            value.integer = raw as! i64;
        }
    }
    let status = gs_value::validate_metered(value,meter,context,Poll);
    if status != 0 { return DecodedTerm { status: if meter.status != 0 { meter.status } else { 1013 } }; }
    return DecodedTerm { value: value, next: position };
}
// Lexicographic bytes implement order only for the same declared key schema.
fn compare(left: const u8[:], right: const u8[:]) -> i32 {
    let common = if left.len < right.len { left.len } else { right.len };
    for i in common {
        if left[i] < right[i] { return -1; }
        if left[i] > right[i] { return 1; }
    }
    return if left.len < right.len { -1 } else if left.len > right.len { 1 } else { 0 };
}

fn compare_metered(left: const u8[:], right: const u8[:], meter: gs_work::Meter&) -> i32 {
    gs_work::count(meter.physical.key_comparisons);
    return compare(left,right);
}
