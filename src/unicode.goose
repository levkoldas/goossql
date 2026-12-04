import .work;
namespace goossql;

// RFC 3629 sections 3-4: shortest-form encodings of Unicode scalar values.
// https://www.rfc-editor.org/rfc/rfc3629#section-4
// Decoding uses O(1) time/space; validation uses O(n) time and O(1) space.
// Neither operation allocates, replaces malformed bytes, or normalizes text.
struct UTF8DecodeResult { status: i32, value: i64, offset: i64 }
struct UTF8Result { status: i32, offset: i64, count: i64 }

// Decode exactly one scalar at a byte offset. On success offset is the next
// byte; on invalid UTF-8 (1004), offset is the supplied sequence start and
// value is not meaningful. An offset outside [0, bytes.len) is invalid too.
fn utf8_decode(bytes: const u8[:], offset: i64) -> UTF8DecodeResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return utf8_decode_metered(bytes,offset,meter,context,gs_work::uninterrupted);
}
fn utf8_decode_metered<C,F>(bytes: const u8[:], offset: i64, meter: gs_work::Meter&, context: C&) -> UTF8DecodeResult {
    if offset < 0 || offset >= bytes.len {
        return UTF8DecodeResult { 1004, 0, offset };
    }
    if !gs_work::spend(meter,context,1,F) { return UTF8DecodeResult { meter.status, 0, offset }; }
    let lead = bytes[offset];
    if lead <= 0x7f { return UTF8DecodeResult { 0, lead, offset + 1 }; }

    let width: i64;
    let minimum: i64;
    var scalar: i64;
    if lead >= 0xc2 && lead <= 0xdf {
        width = 2;
        minimum = 0x80;
        scalar = lead & 0x1f;
    } else if lead >= 0xe0 && lead <= 0xef {
        width = 3;
        minimum = 0x800;
        scalar = lead & 0x0f;
    } else if lead >= 0xf0 && lead <= 0xf4 {
        width = 4;
        minimum = 0x10000;
        scalar = lead & 0x07;
    } else {
        return UTF8DecodeResult { 1004, 0, offset };
    }

    // Subtract before comparing to avoid overflowing offset + width.
    if bytes.len - offset < width { return UTF8DecodeResult { 1004, 0, offset }; }
    for i in 1..width {
        if !gs_work::spend(meter,context,1,F) { return UTF8DecodeResult { meter.status, 0, offset }; }
        let tail = bytes[offset + i];
        if tail < 0x80 || tail > 0xbf { return UTF8DecodeResult { 1004, 0, offset }; }
        scalar = scalar * 64 + (tail & 0x3f);
    }
    if scalar < minimum || scalar > 0x10ffff || (scalar >= 0xd800 && scalar <= 0xdfff) {
        return UTF8DecodeResult { 1004, 0, offset };
    }
    return UTF8DecodeResult { 0, scalar, offset + width };
}

// Success: offset == bytes.len, count is the Unicode scalar count. Failure:
// offset is the start byte of the first malformed sequence, and count is
// the number of complete valid scalars before it. U+0000 is valid TEXT.
fn utf8_validate(bytes: const u8[:]) -> UTF8Result {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return utf8_validate_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn utf8_validate_metered<C,F>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> UTF8Result {
    var offset: i64 = 0;
    var count: i64 = 0;
    while offset < bytes.len {
        let decoded = utf8_decode_metered(bytes,offset,meter,context,F);
        if decoded.status != 0 { return UTF8Result { decoded.status, decoded.offset, count }; }
        offset = decoded.offset;
        count += 1;
    }
    return UTF8Result { 0, offset, count };
}
