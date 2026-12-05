import .value;
namespace gs_key;

const MAX_KEY_BYTES: i64 = 1024;
struct Term { value: gs_value::Value, descending: bool = false }
struct DecodedTerm {
    status: i32 = 0,
    value: gs_value::Value = gs_value::Value {},
    next: i64 = 0, subcode: u32 = 0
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
// The same transform serves stored terms and bounded search prefixes. The
// caller supplies a validated scalar; no bytes beyond the prefix are walked.
fn encode_term_prefix(term: Term, output: u8[:]) -> i64, bool {
    if output.len == 0 { return 0,false; }
    let value = term.value;
    let mask: u8 = if term.descending { 255 } else { 0 };
    output[0] = (if value.is_null { 2 as u8 } else { 1 as u8 }) ^ mask;
    if value.is_null { return 1,true; }
    let tag = value.descriptor.tag;
    var offset: i64 = 1;
    if tag == gs_value::TEXT || tag == gs_value::BLOB {
        for byte in value.bytes {
            if offset == output.len { return offset,false; }
            output[offset] = byte ^ mask; offset += 1;
            if byte == 0 {
                if offset == output.len { return offset,false; }
                output[offset] = 255 ^ mask; offset += 1;
            }
        }
        let tail = min(2,output.len - offset);
        for i in tail { output[offset + i] = mask; }
        return offset + tail,tail == 2;
    }
    var raw: u64 = value.integer as! u64;
    if tag == gs_value::DOUBLE {
        raw = binary::bits_of_f64(if value.real == 0.0 { 0.0 } else { value.real });
        raw = if raw >> 63 != 0 { ~raw } else { raw ^ 0x8000000000000000 };
    } else if tag != gs_value::BOOLEAN && tag != gs_value::DATE { raw ^= 0x8000000000000000; }
    let width = gs_value::payload_size(value);
    let count = min(width,output.len - offset);
    for i in count { output[offset + i] = ((raw >> ((width - i - 1) * 8)) as! u8) ^ mask; }
    return offset + count,count == width;
}

// Fixed-width ordered transforms and zero-escape framing are §15's exact
// current codec. O(key bytes) time and O(1) scratch, no allocation.
fn encode(terms: const Term[:], output: u8[:]) -> i32 {
    let required = size(terms);
    if required.status != 0 { return required.status; }
    if output.len != required.bytes { return 1016; }
    var offset: i64 = 0;
    for term in terms {
        let bytes, complete = encode_term_prefix(term,output[offset..]);
        assert(complete);
        offset += bytes;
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
    let validation = gs_value::storage_validation_metered(value,meter,context,Poll);
    if validation.status != 0 { return DecodedTerm { status: validation.status, subcode: validation.subcode }; }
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
