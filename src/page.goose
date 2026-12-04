import .work;
namespace gs_page;

const OK: i32 = 0;
const CORRUPT: i32 = 1013;
const FORMAT_UNSUPPORTED: i32 = 1014;
const PAGE_BYTES = 4096;
const HEADER_BYTES = 64;
const NULL_PAGE: u64 = 18446744073709551615;
const SYSTEM_OWNER: u64 = 1;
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
    let value, status = read_uint_le(bytes, offset, 2);
    return value as u16, status;
}
fn read_u32(bytes: const u8[:], offset: i64) -> u32, i32 {
    let value, status = read_uint_le(bytes, offset, 4);
    return value as u32, status;
}
fn read_u64(bytes: const u8[:], offset: i64) -> u64, i32 {
    return read_uint_le(bytes, offset, 8);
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
    return write_uint_le(bytes, offset, 2, value);
}
fn write_u32(bytes: u8[:], offset: i64, value: u32) -> i32 {
    return write_uint_le(bytes, offset, 4, value);
}
fn write_u64(bytes: u8[:], offset: i64, value: u64) -> i32 {
    return write_uint_le(bytes, offset, 8, value);
}
fn write_i32(bytes: u8[:], offset: i64, value: i32) -> i32 {
    return write_u32(bytes, offset, value as! u32);
}
fn write_i64(bytes: u8[:], offset: i64, value: i64) -> i32 {
    return write_u64(bytes, offset, value as! u64);
}

// CRC-32C/Castagnoli: RFC 3720 section 12.1 and Appendix B.4.
// https://www.rfc-editor.org/rfc/rfc3720#section-12.1
// Reflected polynomial 0x82f63b78; init/xor-out both 0xffffffff.
// Bitwise implementation: O(8*n) time, O(1) space, no allocation or table setup.
fn crc32c_byte(var state: u32, byte: u8) -> u32 {
    state ^= byte;
    for bit in 8 {
        if state & 1 != 0 { state = (state >> 1) ^ 0x82f63b78; }
        else { state >>= 1; }
    }
    return state;
}
fn crc32c(bytes: const u8[:]) -> u32 {
    var state: u32 = 0xffffffff;
    for byte in bytes { state = crc32c_byte(state, byte); }
    return state ^ 0xffffffff;
}

// Streaming CRC-32C reuses the same byte kernel. state is the unfinalized
// accumulator (initially 0xffffffff); finalize once with xor 0xffffffff.
// zero_offset=-1 hashes every byte, otherwise exactly four bytes are zeroed.
// O(bytes) time/O(1) space; cancellation is checked for each admitted byte.
fn crc32c_update_metered<C,Poll>(var state: u32, bytes: const u8[:], zero_offset: i64,
                                meter: gs_work::Meter&, context: C&) -> u32, i32 {
    if zero_offset != -1 && !contains(bytes,zero_offset,4) { return state, CORRUPT; }
    for i in bytes.len {
        if !gs_work::spend(meter,context,1,Poll) { return state, meter.status; }
        state = crc32c_byte(state,if zero_offset >= 0 && i >= zero_offset && i - zero_offset < 4 { 0 } else { bytes[i] });
    }
    return state, OK;
}

// Hash the checksum field as zero without copying or mutating the page.
fn page_checksum(bytes: const u8[:]) -> u32, i32 {
    if bytes.len != PAGE_BYTES { return 0, CORRUPT; }
    var state: u32 = 0xffffffff;
    for i in 32 { state = crc32c_byte(state, bytes[i]); }
    for i in 4 { state = crc32c_byte(state, 0); }
    for i in 36..PAGE_BYTES { state = crc32c_byte(state, bytes[i]); }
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
        } else if h.owner_id < 16 || h.owner_id == NULL_PAGE { return CORRUPT; }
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
            if h.owner_id != SYSTEM_OWNER && (h.owner_id < 16 || h.owner_id == NULL_PAGE) { return CORRUPT; }
            if h.item_count > PAGE_BYTES - HEADER_BYTES || !data_pointer(h.auxiliary_zero, h.page_id) || h.auxiliary_one == 0 || h.auxiliary_one == NULL_PAGE {
                return CORRUPT;
            }
            if h.owner_id != SYSTEM_OWNER && h.auxiliary_one > 9223372036854775807 { return CORRUPT; }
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
    // All following scalar accesses are within the already bounded 4096 bytes.
    let checksum = page_checksum(bytes);
    if checksum != read_u32(bytes, 32) { return DecodedHeader { status: CORRUPT }; }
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
