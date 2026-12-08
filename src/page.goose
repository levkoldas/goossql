import .work;
namespace gs_page;

const OK: i32 = 0;
const CORRUPT: i32 = 1013;
const FORMAT_UNSUPPORTED: i32 = 1014;
const PAGE_BYTES = 4096;
const HEADER_BYTES = 64;
const NULL_PAGE: u64 = 18446744073709551615;
const SYSTEM_OWNER: u64 = 1;
const OBJECT_ID_EXHAUSTED: u64 = 18446744073709551614;
const IDENTITY: u16 = 1;
const STATE: u16 = 2;
const INTERNAL: u16 = 3;
const LEAF: u16 = 4;
const OVERFLOW: u16 = 5;
const FREE_TRUNK: u16 = 6;
const FREE: u16 = 7;
// Current-contract assignments: flags are a tree-kind enum, not a bit set.
// Catalog and other system pages share reserved ObjectId 1; user IDs start at 16.
const TREE_TABLE: u32 = 1;
const TREE_INDEX: u32 = 2;
const TREE_CATALOG: u32 = 3;

fn valid_object_id(id: u64) -> bool { return id >= 16 && id < OBJECT_ID_EXHAUSTED; }
fn valid_next_object_id(id: u64) -> bool { return id >= 16 && id <= OBJECT_ID_EXHAUSTED; }

struct Header {
    type_id: u16 = FREE,
    page_id: u64 = 2,
    owner_id: u64 = SYSTEM_OWNER,
    sequence: u64 = 0,
    flags: u32 = 0,
    lower: u16 = 0,
    upper: u16 = 0,
    item_count: u16 = 0,
    level: u16 = 0,
    auxiliary_zero: u64 = NULL_PAGE,
    auxiliary_one: u64 = NULL_PAGE
}
struct DecodedHeader { status: i32 = OK, header: Header = Header {} }

// Subtraction after the offset checks avoids overflowing offset + width.
fn contains(bytes: const u8[:], offset: i64, width: i64) -> bool {
    return offset >= 0 && width >= 0 && offset <= bytes.len && width <= bytes.len - offset;
}

fn read_uint_le(bytes: const u8[:], offset: i64, width: i64) -> u64, i32 {
    if width < 1 || width > 8 || !contains(bytes, offset, width) { return 0, CORRUPT; }
    var value: u64 = 0;
    for i in width { value |= (bytes[offset + i] as u64) << (8 * i); }
    return value, OK;
}

fn write_uint_le(bytes: u8[:], offset: i64, width: i64, value: u64) -> i32 {
    if width < 1 || width > 8 || !contains(bytes, offset, width) { return CORRUPT; }
    if width < 8 && value >> (width * 8) != 0 { return CORRUPT; }
    for i in width { bytes[offset + i] = (value >> (8 * i)) as! u8; }
    return OK;
}

fn read_u16(bytes: const u8[:], offset: i64) -> u16, i32 {
    if !contains(bytes, offset, 2) { return 0, CORRUPT; }
    let value: u16 = bytes[offset] | ((bytes[offset + 1] as u16) << 8);
    return value, OK;
}
fn read_u32(bytes: const u8[:], offset: i64) -> u32, i32 {
    if !contains(bytes, offset, 4) { return 0, CORRUPT; }
    let value: u32 = bytes[offset] | ((bytes[offset + 1] as u32) << 8) |
        ((bytes[offset + 2] as u32) << 16) | ((bytes[offset + 3] as u32) << 24);
    return value, OK;
}
fn read_u64(bytes: const u8[:], offset: i64) -> u64, i32 {
    if !contains(bytes, offset, 8) { return 0, CORRUPT; }
    let value: u64 = bytes[offset] | ((bytes[offset + 1] as u64) << 8) |
        ((bytes[offset + 2] as u64) << 16) | ((bytes[offset + 3] as u64) << 24) |
        ((bytes[offset + 4] as u64) << 32) | ((bytes[offset + 5] as u64) << 40) |
        ((bytes[offset + 6] as u64) << 48) | ((bytes[offset + 7] as u64) << 56);
    return value, OK;
}
fn read_i32(bytes: const u8[:], offset: i64) -> i32, i32 {
    let value, status = read_u32(bytes, offset);
    return value as! i32, status;
}
fn read_i64(bytes: const u8[:], offset: i64) -> i64, i32 {
    let value, status = read_u64(bytes, offset);
    return value as! i64, status;
}
fn write_u16(bytes: u8[:], offset: i64, value: u16) -> i32 {
    if !contains(bytes, offset, 2) { return CORRUPT; }
    bytes[offset] = value as! u8;
    bytes[offset + 1] = (value >> 8) as! u8;
    return OK;
}
fn write_u32(bytes: u8[:], offset: i64, value: u32) -> i32 {
    if !contains(bytes, offset, 4) { return CORRUPT; }
    bytes[offset] = value as! u8;
    bytes[offset + 1] = (value >> 8) as! u8;
    bytes[offset + 2] = (value >> 16) as! u8;
    bytes[offset + 3] = (value >> 24) as! u8;
    return OK;
}
fn write_u64(bytes: u8[:], offset: i64, value: u64) -> i32 {
    if !contains(bytes, offset, 8) { return CORRUPT; }
    bytes[offset] = value as! u8;
    bytes[offset + 1] = (value >> 8) as! u8;
    bytes[offset + 2] = (value >> 16) as! u8;
    bytes[offset + 3] = (value >> 24) as! u8;
    bytes[offset + 4] = (value >> 32) as! u8;
    bytes[offset + 5] = (value >> 40) as! u8;
    bytes[offset + 6] = (value >> 48) as! u8;
    bytes[offset + 7] = (value >> 56) as! u8;
    return OK;
}
fn write_i32(bytes: u8[:], offset: i64, value: i32) -> i32 {
    return write_u32(bytes, offset, value as! u32);
}
fn write_i64(bytes: u8[:], offset: i64, value: i64) -> i32 {
    return write_u64(bytes, offset, value as! u64);
}
// Chunked byte copy using move_from with exact work-meter semantics (draining
// remaining work to 0 on LIMIT, bounded by poll interval).
fn copy_bytes_metered<C,Poll>(dst: u8[:], src: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if dst.len < src.len { return CORRUPT; }
    let step: i64 = if meter.interval > 0 && meter.interval < 256 { meter.interval as i64 } else { 256 };
    var offset: i64 = 0;
    while offset < src.len {
        let chunk = min(src.len - offset, step);
        if meter.remaining < chunk as u64 {
            if meter.remaining > 0 {
                let tail = meter.remaining as i64;
                if !gs_work::spend(meter,context,meter.remaining,Poll) { return meter.status; }
                dst[offset..offset + tail].move_from(src[offset..offset + tail]);
            }
            gs_work::spend(meter,context,1,Poll);
            return meter.status;
        }
        if !gs_work::spend(meter,context,chunk as u64,Poll) { return meter.status; }
        dst[offset..offset + chunk].move_from(src[offset..offset + chunk]);
        offset += chunk;
    }
    return OK;
}

// CRC-32C/Castagnoli: RFC 3720 section 12.1 and Appendix B.4.
// https://www.rfc-editor.org/rfc/rfc3720#section-12.1
// Precomputed one-byte remainders for reflected polynomial 0x82f63b78.
// Initial/final XOR are both 0xffffffff. A read-only 1 KiB table cuts
// eight bit steps to one byte step without copying or changing admission.
const CRC32C_TABLE: u32[256] = [
    0x00000000,0xf26b8303,0xe13b70f7,0x1350f3f4,0xc79a971f,0x35f1141c,0x26a1e7e8,0xd4ca64eb,
    0x8ad958cf,0x78b2dbcc,0x6be22838,0x9989ab3b,0x4d43cfd0,0xbf284cd3,0xac78bf27,0x5e133c24,
    0x105ec76f,0xe235446c,0xf165b798,0x030e349b,0xd7c45070,0x25afd373,0x36ff2087,0xc494a384,
    0x9a879fa0,0x68ec1ca3,0x7bbcef57,0x89d76c54,0x5d1d08bf,0xaf768bbc,0xbc267848,0x4e4dfb4b,
    0x20bd8ede,0xd2d60ddd,0xc186fe29,0x33ed7d2a,0xe72719c1,0x154c9ac2,0x061c6936,0xf477ea35,
    0xaa64d611,0x580f5512,0x4b5fa6e6,0xb93425e5,0x6dfe410e,0x9f95c20d,0x8cc531f9,0x7eaeb2fa,
    0x30e349b1,0xc288cab2,0xd1d83946,0x23b3ba45,0xf779deae,0x05125dad,0x1642ae59,0xe4292d5a,
    0xba3a117e,0x4851927d,0x5b016189,0xa96ae28a,0x7da08661,0x8fcb0562,0x9c9bf696,0x6ef07595,
    0x417b1dbc,0xb3109ebf,0xa0406d4b,0x522bee48,0x86e18aa3,0x748a09a0,0x67dafa54,0x95b17957,
    0xcba24573,0x39c9c670,0x2a993584,0xd8f2b687,0x0c38d26c,0xfe53516f,0xed03a29b,0x1f682198,
    0x5125dad3,0xa34e59d0,0xb01eaa24,0x42752927,0x96bf4dcc,0x64d4cecf,0x77843d3b,0x85efbe38,
    0xdbfc821c,0x2997011f,0x3ac7f2eb,0xc8ac71e8,0x1c661503,0xee0d9600,0xfd5d65f4,0x0f36e6f7,
    0x61c69362,0x93ad1061,0x80fde395,0x72966096,0xa65c047d,0x5437877e,0x4767748a,0xb50cf789,
    0xeb1fcbad,0x197448ae,0x0a24bb5a,0xf84f3859,0x2c855cb2,0xdeeedfb1,0xcdbe2c45,0x3fd5af46,
    0x7198540d,0x83f3d70e,0x90a324fa,0x62c8a7f9,0xb602c312,0x44694011,0x5739b3e5,0xa55230e6,
    0xfb410cc2,0x092a8fc1,0x1a7a7c35,0xe811ff36,0x3cdb9bdd,0xceb018de,0xdde0eb2a,0x2f8b6829,
    0x82f63b78,0x709db87b,0x63cd4b8f,0x91a6c88c,0x456cac67,0xb7072f64,0xa457dc90,0x563c5f93,
    0x082f63b7,0xfa44e0b4,0xe9141340,0x1b7f9043,0xcfb5f4a8,0x3dde77ab,0x2e8e845f,0xdce5075c,
    0x92a8fc17,0x60c37f14,0x73938ce0,0x81f80fe3,0x55326b08,0xa759e80b,0xb4091bff,0x466298fc,
    0x1871a4d8,0xea1a27db,0xf94ad42f,0x0b21572c,0xdfeb33c7,0x2d80b0c4,0x3ed04330,0xccbbc033,
    0xa24bb5a6,0x502036a5,0x4370c551,0xb11b4652,0x65d122b9,0x97baa1ba,0x84ea524e,0x7681d14d,
    0x2892ed69,0xdaf96e6a,0xc9a99d9e,0x3bc21e9d,0xef087a76,0x1d63f975,0x0e330a81,0xfc588982,
    0xb21572c9,0x407ef1ca,0x532e023e,0xa145813d,0x758fe5d6,0x87e466d5,0x94b49521,0x66df1622,
    0x38cc2a06,0xcaa7a905,0xd9f75af1,0x2b9cd9f2,0xff56bd19,0x0d3d3e1a,0x1e6dcdee,0xec064eed,
    0xc38d26c4,0x31e6a5c7,0x22b65633,0xd0ddd530,0x0417b1db,0xf67c32d8,0xe52cc12c,0x1747422f,
    0x49547e0b,0xbb3ffd08,0xa86f0efc,0x5a048dff,0x8ecee914,0x7ca56a17,0x6ff599e3,0x9d9e1ae0,
    0xd3d3e1ab,0x21b862a8,0x32e8915c,0xc083125f,0x144976b4,0xe622f5b7,0xf5720643,0x07198540,
    0x590ab964,0xab613a67,0xb831c993,0x4a5a4a90,0x9e902e7b,0x6cfbad78,0x7fab5e8c,0x8dc0dd8f,
    0xe330a81a,0x115b2b19,0x020bd8ed,0xf0605bee,0x24aa3f05,0xd6c1bc06,0xc5914ff2,0x37faccf1,
    0x69e9f0d5,0x9b8273d6,0x88d28022,0x7ab90321,0xae7367ca,0x5c18e4c9,0x4f48173d,0xbd23943e,
    0xf36e6f75,0x0105ec76,0x12551f82,0xe03e9c81,0x34f4f86a,0xc69f7b69,0xd5cf889d,0x27a40b9e,
    0x79b737ba,0x8bdcb4b9,0x988c474d,0x6ae7c44e,0xbe2da0a5,0x4c4623a6,0x5f16d052,0xad7d5351
];
extern fn crc32c_raw(state: u32, data: const u8&, length: u64) -> u32 = "goose_sql_crc32c_slice";
fn crc32c_byte(state: u32, byte: u8) -> u32 {
    return CRC32C_TABLE[(state ^ byte) & 0xff] ^ (state >> 8);
}
// Hardware-accelerated Castagnoli CRC-32C (SSE4.2 / ARMv8 CRC32 with portable
// C table fallback in platform/ffi.c); bit-identical to crc32c_byte.
fn crc32c_slice(state: u32, bytes: const u8[:]) -> u32 {
    if bytes.len == 0 { return state; }
    return crc32c_raw(state, bytes[0], bytes.len as u64);
}
fn crc32c(bytes: const u8[:]) -> u32 {
    return crc32c_slice(0xffffffff, bytes) ^ 0xffffffff;
}

// Streaming CRC-32C reuses the slicing-by-4 kernel. state is the unfinalized
// accumulator (initially 0xffffffff); finalize once with xor 0xffffffff.
// zero_offset=-1 hashes every byte, otherwise exactly four bytes are zeroed.
// O(bytes) time/O(1) space; work is admitted in bounded chunks <= poll interval.
fn crc32c_range_metered<C,Poll>(var state: u32, bytes: const u8[:],
                                meter: gs_work::Meter&, context: C&) -> u32, i32 {
    let step: i64 = if meter.interval > 0 && meter.interval < 256 { meter.interval as i64 } else { 256 };
    var offset: i64 = 0;
    while offset < bytes.len {
        let chunk = min(bytes.len - offset, step);
        if meter.remaining < chunk as u64 {
            if meter.remaining > 0 {
                let tail = meter.remaining as i64;
                if !gs_work::spend(meter,context,meter.remaining,Poll) { return state, meter.status; }
                state = crc32c_slice(state, bytes[offset..offset + tail]);
                offset += tail;
            }
            gs_work::spend(meter,context,1,Poll);
            return state, meter.status;
        }
        if !gs_work::spend(meter,context,chunk as u64,Poll) { return state, meter.status; }
        state = crc32c_slice(state, bytes[offset..offset + chunk]);
        offset += chunk;
    }
    return state, OK;
}
fn crc32c_update_metered<C,Poll>(var state: u32, bytes: const u8[:], zero_offset: i64,
                                meter: gs_work::Meter&, context: C&) -> u32, i32 {
    if zero_offset != -1 && !contains(bytes,zero_offset,4) { return state, CORRUPT; }
    if zero_offset < 0 { return crc32c_range_metered(state, bytes, meter, context, Poll); }
    let before, status = crc32c_range_metered(state, bytes[..zero_offset], meter, context, Poll);
    if status != OK { return before, status; }
    state = before;
    for i in 4 {
        if !gs_work::spend(meter,context,1,Poll) { return state, meter.status; }
        state = crc32c_byte(state, 0);
    }
    return crc32c_range_metered(state, bytes[zero_offset + 4..], meter, context, Poll);
}

// Hash the checksum field as zero without copying or mutating the page.
fn page_checksum(bytes: const u8[:]) -> u32, i32 {
    if bytes.len != PAGE_BYTES { return 0, CORRUPT; }
    var state = crc32c_slice(0xffffffff, bytes[..32]);
    let zero: u8[4] = [0; 4];
    state = crc32c_slice(state, zero);
    state = crc32c_slice(state, bytes[36..PAGE_BYTES]);
    return state ^ 0xffffffff, OK;
}
fn seal_page(bytes: u8[:]) -> i32 {
    let checksum, status = page_checksum(bytes);
    if status != OK { return status; }
    return write_u32(bytes, 32, checksum);
}

fn data_pointer(pointer: u64, page_id: u64) -> bool {
    return pointer == NULL_PAGE || (pointer >= 2 && pointer != page_id);
}

// Structural common-header validation only: does not authenticate database
// identity, registry digest, catalog, referenced pages or cell key ordering.
fn validate_header_fields(h: const Header&, physical_page_id: u64, committed_sequence: u64) -> i32 {
    if h.type_id < IDENTITY || h.type_id > FREE { return FORMAT_UNSUPPORTED; }
    let tree = h.type_id == INTERNAL || h.type_id == LEAF;
    if tree {
        if h.flags != TREE_TABLE && h.flags != TREE_INDEX && h.flags != TREE_CATALOG {
            return FORMAT_UNSUPPORTED;
        }
    } else if h.flags != 0 { return FORMAT_UNSUPPORTED; }
    if h.page_id == NULL_PAGE || h.page_id != physical_page_id || h.sequence > committed_sequence {
        return CORRUPT;
    }
    if h.type_id == IDENTITY {
        if h.page_id != 0 || h.sequence != 0 { return CORRUPT; }
    } else if h.type_id == STATE {
        if h.page_id != 1 { return CORRUPT; }
    } else if h.page_id < 2 { return CORRUPT; }
    if tree {
        if h.flags == TREE_CATALOG {
            if h.owner_id != SYSTEM_OWNER { return CORRUPT; }
        } else if !valid_object_id(h.owner_id) { return CORRUPT; }
        let count: i64 = h.item_count;
        let expected_lower = HEADER_BYTES + 4 * count;
        if expected_lower > PAGE_BYTES || h.lower != expected_lower || h.upper < h.lower || h.upper > PAGE_BYTES {
            return CORRUPT;
        }
        if h.type_id == LEAF {
            if h.level != 0 || !data_pointer(h.auxiliary_zero, h.page_id) || !data_pointer(h.auxiliary_one, h.page_id) {
                return CORRUPT;
            }
        } else {
            if h.level == 0 || h.auxiliary_zero == NULL_PAGE || !data_pointer(h.auxiliary_zero, h.page_id) || h.auxiliary_one != NULL_PAGE {
                return CORRUPT;
            }
        }
    } else {
        if h.lower != 0 || h.upper != 0 || h.level != 0 { return CORRUPT; }
        if h.type_id == OVERFLOW {
            if h.owner_id != SYSTEM_OWNER && !valid_object_id(h.owner_id) { return CORRUPT; }
            if h.item_count > PAGE_BYTES - HEADER_BYTES || !data_pointer(h.auxiliary_zero, h.page_id) {
                return CORRUPT;
            }
            let key = h.auxiliary_one;
            if (if h.owner_id == SYSTEM_OWNER { !valid_object_id(key) } else { key == 0 || key > 9223372036854775807 }) { return CORRUPT; }
        } else {
            if h.owner_id != SYSTEM_OWNER || h.auxiliary_one != NULL_PAGE { return CORRUPT; }
            if h.type_id == FREE_TRUNK {
                if h.item_count > (PAGE_BYTES - HEADER_BYTES) / 8 || !data_pointer(h.auxiliary_zero, h.page_id) { return CORRUPT; }
            } else if h.item_count != 0 || h.auxiliary_zero != NULL_PAGE { return CORRUPT; }
        }
    }
    return OK;
}

fn validate_common_page(bytes: const u8[:], physical_page_id: u64, committed_sequence: u64) -> DecodedHeader {
    if bytes.len != PAGE_BYTES { return DecodedHeader { status: CORRUPT }; }
    if bytes[0] != 'G' || bytes[1] != 'S' || bytes[2] != 'P' || bytes[3] != 'G' {
        return DecodedHeader { status: CORRUPT };
    }
    let checksum = page_checksum(bytes);
    if checksum != read_u32(bytes, 32) { return DecodedHeader { status: CORRUPT }; }
    let decoded = decode_checksummed_header(bytes,physical_page_id,committed_sequence);
    if decoded.status != OK { return decoded; }
    for byte in bytes[overflow_payload_end(bytes)..] {
        if byte != 0 { return DecodedHeader { status: CORRUPT }; }
    }
    return decoded;
}

// Before structural validation, the on-disk count is untrusted. Clamping only
// bounds the checksum loop; decode_checksummed_header still rejects bad counts.
fn overflow_payload_end(bytes: const u8[:]) -> i64 {
    return if read_u16(bytes,4) == OVERFLOW { min(PAGE_BYTES,HEADER_BYTES + read_u16(bytes,44) as i64) } else { PAGE_BYTES };
}

// The caller has already checked length, magic and CRC.
fn decode_checksummed_header(bytes: const u8[:], physical_page_id: u64, committed_sequence: u64) -> DecodedHeader {
    if read_u16(bytes, 6) != HEADER_BYTES { return DecodedHeader { status: FORMAT_UNSUPPORTED }; }
    let h = Header {
        type_id: read_u16(bytes, 4),
        page_id: read_u64(bytes, 8),
        owner_id: read_u64(bytes, 16),
        sequence: read_u64(bytes, 24),
        flags: read_u32(bytes, 36),
        lower: read_u16(bytes, 40),
        upper: read_u16(bytes, 42),
        item_count: read_u16(bytes, 44),
        level: read_u16(bytes, 46),
        auxiliary_zero: read_u64(bytes, 48),
        auxiliary_one: read_u64(bytes, 56)
    };
    return DecodedHeader { validate_header_fields(h, physical_page_id, committed_sequence), h };
}

// Writes only the header and checksum; the caller owns payload canonicalization.
// Validation happens before any write, so an invalid header leaves bytes intact.
fn encode_common_header(bytes: u8[:], h: const Header&) -> i32 {
    if bytes.len != PAGE_BYTES { return CORRUPT; }
    let status = validate_header_fields(h, h.page_id, h.sequence);
    if status != OK { return status; }
    bytes[0] = 'G'; bytes[1] = 'S'; bytes[2] = 'P'; bytes[3] = 'G';
    write_u16(bytes, 4, h.type_id);
    write_u16(bytes, 6, HEADER_BYTES);
    write_u64(bytes, 8, h.page_id);
    write_u64(bytes, 16, h.owner_id);
    write_u64(bytes, 24, h.sequence);
    write_u32(bytes, 36, h.flags);
    write_u16(bytes, 40, h.lower);
    write_u16(bytes, 42, h.upper);
    write_u16(bytes, 44, h.item_count);
    write_u16(bytes, 46, h.level);
    write_u64(bytes, 48, h.auxiliary_zero);
    write_u64(bytes, 56, h.auxiliary_one);
    return seal_page(bytes);
}

// Separately useful interval validation; checksum/identity/keys are NOT checked.
// The packed region must be covered exactly once. A fixed 512-byte occupancy
// bitmap detects overlap in O(page_words + slots) time without heap allocation.
fn validate_slotted_intervals(bytes: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return validate_slotted_intervals_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn validate_slotted_intervals_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if bytes.len != PAGE_BYTES { return CORRUPT; }
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let type_id = read_u16(bytes, 4);
    if type_id != INTERNAL && type_id != LEAF { return CORRUPT; }
    let flags = read_u32(bytes, 36);
    if flags != TREE_TABLE && flags != TREE_INDEX && flags != TREE_CATALOG { return FORMAT_UNSUPPORTED; }
    let count: i64 = read_u16(bytes, 44);
    let lower: i64 = read_u16(bytes, 40);
    let upper: i64 = read_u16(bytes, 42);
    if lower != HEADER_BYTES + 4 * count || lower > PAGE_BYTES || upper < lower || upper > PAGE_BYTES {
        return CORRUPT;
    }
    let minimum: i64 = if type_id == INTERNAL { 12 } else if flags == TREE_INDEX { 16 } else { 32 };
    var occupied: u64[64] = [0; 64];
    var used: i64 = 0;
    for slot in count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let start: i64 = read_u16(bytes, HEADER_BYTES + 4 * slot);
        let length: i64 = read_u16(bytes, HEADER_BYTES + 4 * slot + 2);
        if length < minimum || start < upper || start > PAGE_BYTES || length > PAGE_BYTES - start {
            return CORRUPT;
        }
        let end = start + length;
        let first_word = start / 64;
        let last_word = (end - 1) / 64;
        for word in first_word..last_word + 1 {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let low = if word == first_word { start % 64 } else { 0 };
            let high = if word == last_word { (end - 1) % 64 } else { 63 };
            let all: u64 = 18446744073709551615;
            let mask = (all << low) & (all >> (63 - high));
            if occupied[word] & mask != 0 { return CORRUPT; }
            occupied[word] |= mask;
        }
        used += length;
    }
    if used != PAGE_BYTES - upper { return CORRUPT; }
    return OK;
}
