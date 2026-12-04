import .page;
import .sha256;
import .database_format;
import .bytes;
namespace gs_journal;

const PAGE_BYTES: u64 = 4096;
const RECORD_BYTES: u64 = 4112;
struct Header {
    uuid: u8[16] = [0;16],
    nonce: u8[16] = [0;16],
    original_bytes: u64 = 12288,
    original_sequence: u64 = 0,
    proposed_sequence: u64 = 1,
    records: u64 = 1,
    body_bytes: u64 = 12288
}
struct Envelope {
    status: i32 = 0,
    header: Header = Header {},
    body_hash: u8[32] = [0;32],
    committed: bool = false,
    final_bytes: u64 = 0
}
struct SizeResult { status: i32 = 0, bytes: u64 = 0 }
fn body_size(records: u64) -> SizeResult {
    // Bound by both signed file offsets and SHA-256's 64-bit bit count.
    if records > (2305843009213693951 - 12287) / RECORD_BYTES { return SizeResult { status: 1011 }; }
    let unaligned = PAGE_BYTES + records * RECORD_BYTES;
    return SizeResult { bytes: ((unaligned + PAGE_BYTES - 1) / PAGE_BYTES) * PAGE_BYTES };
}
fn header_valid(header: const Header&) -> bool {
    let size = body_size(header.records);
    return size.status == 0 && size.bytes == header.body_bytes && header.records >= 1 &&
        header.original_bytes >= 12288 && header.original_bytes <= 9223372036854775807 &&
        header.original_bytes % PAGE_BYTES == 0 && header.records < header.original_bytes / PAGE_BYTES &&
        header.original_sequence != 18446744073709551615 && header.proposed_sequence == header.original_sequence + 1;
}
fn put(bytes: u8[:], offset: i64, value: const u8[:]) {
    for i in value.len { bytes[offset + i] = value[i]; }
}
fn crc_zero(bytes: const u8[:], offset: i64) -> u32 {
    var state: u32 = 0xffffffff;
    for i in bytes.len { state = gs_page::crc32c_byte(state,if i >= offset && i < offset + 4 { 0 } else { bytes[i] }); }
    return state ^ 0xffffffff;
}
fn encode_header(output: u8[:], header: const Header&) -> i32 {
    if output.len != 4096 { return 1016; }
    if !header_valid(header) { return 1013; }
    for &byte in output { byte = 0; }
    put(output,0,"GSJOUR01"); put(output,8,header.uuid); put(output,24,header.nonce);
    gs_page::write_u64(output,40,header.original_bytes);
    gs_page::write_u64(output,48,header.original_sequence);
    gs_page::write_u64(output,56,header.proposed_sequence);
    gs_page::write_u64(output,64,header.records);
    gs_page::write_u64(output,72,header.body_bytes);
    gs_page::write_u32(output,80,4096);
    gs_page::write_u32(output,84,crc_zero(output,84));
    return 0;
}
fn encode_record(output: u8[:], page_id: u64, image: const u8[:]) -> i32 {
    if output.len != 4112 || image.len != 4096 { return 1016; }
    if page_id < 1 || page_id == gs_page::NULL_PAGE { return 1013; }
    gs_page::write_u64(output,0,page_id);
    gs_page::write_u32(output,8,gs_page::crc32c(image));
    gs_page::write_u32(output,12,0);
    put(output,16,image);
    return 0;
}
fn encode_seal(output: u8[:], header: const Header&, hash: const u8[:]) -> i32 {
    if output.len != 4096 || hash.len != 32 { return 1016; }
    if !header_valid(header) { return 1013; }
    for &byte in output { byte = 0; }
    put(output,0,"GSPREP01"); put(output,8,header.nonce);
    gs_page::write_u64(output,24,header.body_bytes);
    gs_page::write_u64(output,32,header.records);
    put(output,40,hash);
    gs_page::write_u32(output,72,crc_zero(output,72));
    return 0;
}
fn encode_marker(output: u8[:], header: const Header&, hash: const u8[:], final_bytes: u64) -> i32 {
    if output.len != 4096 || hash.len != 32 { return 1016; }
    if !header_valid(header) || final_bytes < header.original_bytes || final_bytes > 9223372036854775807 ||
       final_bytes % PAGE_BYTES != 0 { return 1013; }
    for &byte in output { byte = 0; }
    put(output,0,"GSCOMT01"); put(output,8,header.nonce); put(output,24,hash);
    gs_page::write_u64(output,56,header.proposed_sequence);
    gs_page::write_u64(output,64,final_bytes);
    gs_page::write_u32(output,72,crc_zero(output,72));
    return 0;
}
// Complete immutable validation before any recovery decision. Absent or torn
// marker means rollback only after the entire PREPARED region authenticates.
// O(journal bytes) time/O(1) scratch; callers may stream the same checks in IO.
fn validate(bytes: const u8[:], uuid: const u8[:]) -> Envelope {
    if bytes.len < 8192 || uuid.len != 16 || !gs_bytes::matches(bytes,0,"GSJOUR01") { return Envelope { status: 1013 }; }
    if gs_page::read_u32(bytes,80) != 4096 || crc_zero(bytes[..4096],84) != gs_page::read_u32(bytes,84) ||
       !gs_format::zero(bytes[88..4096]) || !gs_bytes::matches(bytes,8,uuid) { return Envelope { status: 1013 }; }
    var header = Header {
        original_bytes: gs_page::read_u64(bytes,40), original_sequence: gs_page::read_u64(bytes,48),
        proposed_sequence: gs_page::read_u64(bytes,56), records: gs_page::read_u64(bytes,64),
        body_bytes: gs_page::read_u64(bytes,72)
    };
    for i in 16 { header.uuid[i] = bytes[8 + i]; header.nonce[i] = bytes[24 + i]; }
    if !header_valid(header) || header.body_bytes > bytes.len as u64 - PAGE_BYTES { return Envelope { status: 1013 }; }
    let body_end = header.body_bytes as i64;
    if bytes.len - body_end > 8192 { return Envelope { status: 1013 }; }
    let records_end = (PAGE_BYTES + header.records * RECORD_BYTES) as i64;
    if !gs_format::zero(bytes[records_end..body_end]) { return Envelope { status: 1013 }; }
    let seal = bytes[body_end..body_end + 4096];
    if !gs_bytes::matches(seal,0,"GSPREP01") || !gs_bytes::matches(seal,8,header.nonce) ||
       gs_page::read_u64(seal,24) != header.body_bytes || gs_page::read_u64(seal,32) != header.records ||
       crc_zero(seal,72) != gs_page::read_u32(seal,72) || !gs_format::zero(seal[76..]) {
        return Envelope { status: 1013 };
    }
    let hash = gs_sha256::hash(bytes[..body_end]);
    if hash.status != 0 || !gs_bytes::matches(seal,40,hash.bytes) { return Envelope { status: 1013 }; }
    var previous: u64 = 0;
    for i in header.records as i64 {
        let offset = 4096 + i * 4112;
        let page_id = gs_page::read_u64(bytes,offset);
        if page_id <= previous || page_id >= header.original_bytes / PAGE_BYTES ||
           (i == 0 && page_id != 1) || gs_page::read_u32(bytes,offset + 12) != 0 ||
           gs_page::read_u32(bytes,offset + 8) != gs_page::crc32c(bytes[offset + 16..offset + 4112]) {
            return Envelope { status: 1013 };
        }
        previous = page_id;
    }
    var result = Envelope { header: header, body_hash: hash.bytes };
    let tail = bytes[body_end + 4096..];
    if tail.len == 4096 && crc_zero(tail,72) == gs_page::read_u32(tail,72) {
        let final_bytes = gs_page::read_u64(tail,64);
        if !gs_bytes::matches(tail,0,"GSCOMT01") || !gs_bytes::matches(tail,8,header.nonce) || !gs_bytes::matches(tail,24,hash.bytes) ||
           gs_page::read_u64(tail,56) != header.proposed_sequence || final_bytes < header.original_bytes ||
           final_bytes > 9223372036854775807 || final_bytes % PAGE_BYTES != 0 || !gs_format::zero(tail[76..]) {
            return Envelope { status: 1013 };
        }
        result.committed = true;
        result.final_bytes = final_bytes;
    }
    return result;
}
