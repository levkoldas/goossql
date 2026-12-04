import .page;
import .value;
import .bytes;
import .work;
namespace gs_spill_format;

// PDF §22, private temporary format, NOT a durable interchange contract.
// CRC reference: RFC 3720 §12.1/B.4, implemented once in gs_page.
// Every scalar is little endian. All addresses are file/block-relative.
// Header: magic[8], version:u16, kind:u16, header_bytes:u32, nonce[16],
// operator:u64, schema:u64, ordinal:u64, rows:u64, payload_bytes:u64,
// CRC32C:u32 (hashed as zero), reserved-zero[20].
const HEADER: i64 = 96;
const VERSION: u16 = 1;
const DATA: u16 = 1;
const END: u16 = 2;
const INDEX: u16 = 3;
const MANIFEST: u16 = 4;
const OWNED_FILE: u16 = 5;
const CORRUPT: i32 = 1013;
const MISUSE: i32 = 1016;
const MAX_PAYLOAD: i64 = gs_value::MAX_ROW_BYTES + 4;
const INDEX_ROWS: u64 = 256;
const INDEX_ENTRY: i64 = 24;
const INDEX_PAYLOAD: i64 = 6144;
const INDEX_BYTES: i64 = HEADER + INDEX_PAYLOAD;
struct Identity { nonce: u8[16] = [0;16], operator_id: u64 = 0, schema: u64 = 0 }
struct Header {
    identity: Identity = Identity {}, kind: u16 = DATA,
    ordinal: u64 = 0, rows: u64 = 0, payload: u64 = 0
}
struct Decoded { status: i32 = 0, header: Header = Header {} }
struct Row { status: i32 = 0, offset: i64 = 0, length: i64 = 0 }
fn same(a: const Identity&, b: const Identity&) -> bool {
    return a.nonce == b.nonce && a.operator_id == b.operator_id && a.schema == b.schema;
}
fn encode_header(output: u8[:], h: const Header&) -> i32 {
    if output.len != HEADER || h.kind < DATA || h.kind > OWNED_FILE || h.payload > MAX_PAYLOAD as u64 { return MISUSE; }
    for &byte in output { byte = 0; }
    for i in 8 { output[i] = "GSSPILL1"[i]; }
    gs_page::write_u16(output,8,VERSION); gs_page::write_u16(output,10,h.kind);
    gs_page::write_u32(output,12,HEADER as u32);
    for i in 16 { output[16 + i] = h.identity.nonce[i]; }
    gs_page::write_u64(output,32,h.identity.operator_id); gs_page::write_u64(output,40,h.identity.schema);
    gs_page::write_u64(output,48,h.ordinal); gs_page::write_u64(output,56,h.rows);
    gs_page::write_u64(output,64,h.payload);
    return 0;
}
fn decode_header(bytes: const u8[:], expected: const Identity&, ordinal: u64) -> Decoded {
    if bytes.len != HEADER || !gs_bytes::matches(bytes,0,"GSSPILL1") ||
       gs_page::read_u16(bytes,8) != VERSION || gs_page::read_u32(bytes,12) != HEADER { return Decoded { status: CORRUPT }; }
    var h = Header { kind: gs_page::read_u16(bytes,10), ordinal: gs_page::read_u64(bytes,48),
        rows: gs_page::read_u64(bytes,56), payload: gs_page::read_u64(bytes,64) };
    for i in 16 { h.identity.nonce[i] = bytes[16 + i]; }
    h.identity.operator_id = gs_page::read_u64(bytes,32); h.identity.schema = gs_page::read_u64(bytes,40);
    if h.kind < DATA || h.kind > OWNED_FILE || h.payload > MAX_PAYLOAD as u64 || !same(h.identity,expected) || h.ordinal != ordinal {
        return Decoded { status: CORRUPT };
    }
    for i in 76..HEADER { if bytes[i] != 0 { return Decoded { status: CORRUPT }; } }
    if h.kind == END && (h.rows != 0 || h.payload != 0) { return Decoded { status: CORRUPT }; }
    if h.kind == DATA && (h.rows == 0 || h.rows > h.payload / 16) { return Decoded { status: CORRUPT }; }
    if h.kind == INDEX && (h.rows == 0 || h.rows > INDEX_ROWS || h.payload != INDEX_PAYLOAD as u64) { return Decoded { status: CORRUPT }; }
    return Decoded { header: h };
}
fn checksum_metered<C,Poll>(header: const u8[:], payload: const u8[:], meter: gs_work::Meter&, context: C&) -> u32, i32 {
    if header.len != HEADER { return 0, CORRUPT; }
    let state, status = gs_page::crc32c_update_metered(0xffffffff,header,72,meter,context,Poll);
    if status != 0 { return 0,status; }
    let final_state, final_status = gs_page::crc32c_update_metered(state,payload,-1,meter,context,Poll);
    return final_state ^ 0xffffffff,final_status;
}
fn seal_metered<C,Poll>(header: u8[:], payload: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    let crc, status = checksum_metered(header,payload,meter,context,Poll);
    if status != 0 { return status; }
    return gs_page::write_u32(header,72,crc);
}
fn validate_metered<C,Poll>(header: const u8[:], payload: const u8[:], expected: const Identity&, ordinal: u64,
                          meter: gs_work::Meter&, context: C&) -> Decoded {
    let decoded = decode_header(header,expected,ordinal);
    if decoded.status != 0 { return decoded; }
    if decoded.header.payload != payload.len as u64 { return Decoded { status: CORRUPT }; }
    let crc, status = checksum_metered(header,payload,meter,context,Poll);
    if status != 0 { return Decoded { status: status }; }
    if crc != gs_page::read_u32(header,72) { return Decoded { status: CORRUPT }; }
    if decoded.header.kind == DATA {
        var offset: i64 = 0;
        for i in decoded.header.rows as i64 {
            if !gs_work::spend(meter,context,1,Poll) { return Decoded { status: meter.status }; }
            let row = row_at(payload,offset);
            if row.status != 0 { return Decoded { status: row.status }; }
            let directory = gs_value::validate_directory_metered(payload[row.offset..row.offset + row.length],meter,context,Poll);
            if directory.status != 0 { return Decoded { status: directory.status }; }
            offset = row.offset + row.length;
        }
        if offset != payload.len { return Decoded { status: CORRUPT }; }
    }
    if decoded.header.kind == INDEX {
        let padding = (decoded.header.rows * INDEX_ENTRY as u64) as i64;
        for i in padding..payload.len {
            if !gs_work::spend(meter,context,1,Poll) { return Decoded { status: meter.status }; }
            if payload[i] != 0 { return Decoded { status: CORRUPT }; }
        }
    }
    return decoded;
}
fn row_at(payload: const u8[:], offset: i64) -> Row {
    if !gs_page::contains(payload,offset,4) { return Row { status: CORRUPT }; }
    let length: i64 = gs_page::read_u32(payload,offset);
    if length < 12 || length > gs_value::MAX_ROW_BYTES || !gs_page::contains(payload,offset + 4,length) { return Row { status: CORRUPT }; }
    return Row { offset: offset + 4, length: length };
}
