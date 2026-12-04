import goossql from "../../src";
import goossql.spill_format;
import goossql.value;
import goossql.page;
import goossql.work;

const GOLDEN_HEADER: u8[96] = [
    71,83,83,80,73,76,76,49,1,0,1,0,96,0,0,0,
    0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,
    8,7,6,5,4,3,2,1,24,23,22,21,20,19,18,17,
    9,0,0,0,0,0,0,0,2,0,0,0,0,0,0,0,
    53,0,0,0,0,0,0,0,102,129,88,225,0,0,0,0,
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
];
const GOLDEN_BODY: u8[53] = [
    25,0,0,0,1,0,0,0,8,0,0,0,0,0,0,0,8,0,0,0,0,7,0,0,0,0,0,0,0,
    20,0,0,0,1,0,0,0,3,0,0,0,0,0,0,0,3,0,0,0,0,97,98,99
];
fn identity() -> gs_spill_format::Identity {
    return gs_spill_format::Identity {
        nonce: [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15],
        operator_id: 0x0102030405060708, schema: 0x1112131415161718
    };
}
fn seal(header: u8[:], body: const u8[:]) {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    assert(gs_spill_format::seal_metered(header,body,meter,context,gs_work::uninterrupted) == 0);
}
fn validate(header: const u8[:], body: const u8[:]) -> gs_spill_format::Decoded {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    let expected = identity();
    return gs_spill_format::validate_metered(header,body,expected,9,meter,context,gs_work::uninterrupted);
}
fn golden_multiple_rows() {
    let integer_values = [gs_value::Value { is_null: false, integer: 7 }];
    let text_type = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let text_values = [gs_value::Value { descriptor: text_type, is_null: false, bytes: "abc" }];
    var body: u8[53] = [255;53];
    assert(gs_page::write_u32(body,0,25) == 0);
    assert(gs_value::encode_row(integer_values,body[4..29]) == 0);
    assert(gs_page::write_u32(body,29,20) == 0);
    assert(gs_value::encode_row(text_values,body[33..]) == 0);
    assert(body == GOLDEN_BODY);
    let h = gs_spill_format::Header { identity: identity(), kind: gs_spill_format::DATA,
        ordinal: 9, rows: 2, payload: 53 };
    var header: u8[96] = [255;96];
    assert(gs_spill_format::encode_header(header,h) == 0);
    for i in 72..96 { assert(header[i] == 0); }
    seal(header,body);
    // CRC32C 0xe1588166 was independently calculated by normal-polynomial
    // long division (0x1edc6f41), reversing each input byte and final state.
    assert(header == GOLDEN_HEADER);
    let decoded = validate(header,body);
    assert(decoded.status == 0 && decoded.header.kind == gs_spill_format::DATA);
    assert(decoded.header.rows == 2 && decoded.header.payload == 53 && decoded.header.ordinal == 9);
    let expected = identity();
    assert(gs_spill_format::same(decoded.header.identity,expected));
    let first = gs_spill_format::row_at(body,0);
    let second = gs_spill_format::row_at(body,first.offset + first.length);
    assert(first.status == 0 && first.offset == 4 && first.length == 25);
    assert(second.status == 0 && second.offset == 33 && second.length == 20);
    let integer_row = body[first.offset..first.offset + first.length];
    let text_row = body[second.offset..second.offset + second.length];
    let integer = gs_value::decode_field(integer_row,gs_value::validate_directory(integer_row),0,gs_value::Type {});
    let text = gs_value::decode_field(text_row,gs_value::validate_directory(text_row),0,text_type);
    assert(integer.status == 0 && !integer.value.is_null && integer.value.integer == 7);
    assert(text.status == 0 && !text.value.is_null && text.value.bytes == "abc");
    seal(header,body);
    assert(header == GOLDEN_HEADER);
}
fn corrupt_headers() {
    // Resealing isolates structural and identity checks from CRC rejection.
    let offsets: i64[12] = [0,8,10,12,16,32,40,48,56,64,76,95];
    for offset in offsets {
        var header = GOLDEN_HEADER;
        header[offset] ^= 0x80;
        seal(header,GOLDEN_BODY);
        assert(validate(header,GOLDEN_BODY).status == gs_spill_format::CORRUPT);
    }
    for rows in 4 {
        if rows == 2 { continue; }
        var header = GOLDEN_HEADER;
        assert(gs_page::write_u64(header,56,rows as u64) == 0);
        seal(header,GOLDEN_BODY);
        assert(validate(header,GOLDEN_BODY).status == gs_spill_format::CORRUPT);
    }
    for offset in 72..76 {
        var header = GOLDEN_HEADER;
        header[offset] ^= 1;
        assert(validate(header,GOLDEN_BODY).status == gs_spill_format::CORRUPT);
    }
    var meter = gs_work::unlimited();
    var pure = gs_work::Pure {};
    var wrong = identity();
    wrong.nonce[15] ^= 1;
    assert(gs_spill_format::validate_metered(GOLDEN_HEADER,GOLDEN_BODY,wrong,9,meter,pure,gs_work::uninterrupted).status == gs_spill_format::CORRUPT);
    let expected = identity();
    assert(gs_spill_format::validate_metered(GOLDEN_HEADER,GOLDEN_BODY,expected,10,meter,pure,gs_work::uninterrupted).status == gs_spill_format::CORRUPT);
}
fn corrupt_bodies_and_lengths() {
    for offset in 53 {
        var body = GOLDEN_BODY;
        body[offset] ^= 1;
        assert(validate(GOLDEN_HEADER,body).status == gs_spill_format::CORRUPT);
    }
    // Valid CRCs must not bless broken row framing or row directories.
    let offsets: i64[8] = [0,3,6,12,20,29,35,45];
    for offset in offsets {
        var header = GOLDEN_HEADER;
        var body = GOLDEN_BODY;
        body[offset] ^= 0x80;
        seal(header,body);
        assert(validate(header,body).status == gs_spill_format::CORRUPT);
    }
    for length in 96 {
        assert(validate(GOLDEN_HEADER[..length],GOLDEN_BODY).status == gs_spill_format::CORRUPT);
    }
    for length in 53 {
        let body = GOLDEN_BODY[..length];
        assert(validate(GOLDEN_HEADER,body).status == gs_spill_format::CORRUPT);
        var header = GOLDEN_HEADER;
        assert(gs_page::write_u64(header,64,length as u64) == 0);
        seal(header,body);
        assert(validate(header,body).status == gs_spill_format::CORRUPT);
    }
    var longer: u8[54] = [0;54];
    for i in 53 { longer[i] = GOLDEN_BODY[i]; }
    assert(validate(GOLDEN_HEADER,longer).status == gs_spill_format::CORRUPT);
    var header = GOLDEN_HEADER;
    assert(gs_page::write_u64(header,64,54) == 0);
    seal(header,longer);
    assert(validate(header,longer).status == gs_spill_format::CORRUPT);
    assert(gs_spill_format::row_at(GOLDEN_BODY,-1).status == gs_spill_format::CORRUPT);
    assert(gs_spill_format::row_at(GOLDEN_BODY,53).status == gs_spill_format::CORRUPT);
}
struct Cancellation { calls: u64 = 0, stop_at: u64 = 1 }
fn cancel(context: Cancellation&) -> i32 {
    context.calls += 1;
    return if context.calls >= context.stop_at { gs_work::CANCELLED } else { 0 };
}
fn cancellation() {
    let expected = identity();
    // Stop within the header, within payload hashing, and after CRC before rows.
    let stops: u64[3] = [1,97,150];
    for stop in stops {
        var meter = gs_work::Meter { remaining: 10000, interval: 1 };
        var context = Cancellation { stop_at: stop };
        let decoded = gs_spill_format::validate_metered(GOLDEN_HEADER,GOLDEN_BODY,expected,9,meter,context,cancel);
        assert(decoded.status == gs_work::CANCELLED && meter.status == gs_work::CANCELLED);
        assert(context.calls == stop && meter.remaining == 10000 - (stop - 1));
    }
    let seal_stops: u64[2] = [1,97];
    for stop in seal_stops {
        var header = GOLDEN_HEADER;
        var meter = gs_work::Meter { remaining: 10000, interval: 1 };
        var context = Cancellation { stop_at: stop };
        assert(gs_spill_format::seal_metered(header,GOLDEN_BODY,meter,context,cancel) == gs_work::CANCELLED);
        assert(header == GOLDEN_HEADER && context.calls == stop);
        assert(meter.remaining == 10000 - (stop - 1));
    }
}
fn main() {
    golden_multiple_rows();
    corrupt_headers();
    corrupt_bodies_and_lengths();
    cancellation();
    print("versioned checked multi-row spill DATA codec scenarios passed");
}
