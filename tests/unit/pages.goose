import goossql from "../../src";
import goossql.page;

fn expect_page(bytes: const u8[:], page_id: u64, sequence: u64, status: i32) {
    assert(gs_page::validate_common_page(bytes, page_id, sequence).status == status);
}
fn replace_u16(bytes: u8[:], offset: i64, value: u16) {
    assert(gs_page::write_u16(bytes, offset, value) == 0);
    assert(gs_page::seal_page(bytes) == 0);
}
fn replace_u32(bytes: u8[:], offset: i64, value: u32) {
    assert(gs_page::write_u32(bytes, offset, value) == 0);
    assert(gs_page::seal_page(bytes) == 0);
}
fn replace_u64(bytes: u8[:], offset: i64, value: u64) {
    assert(gs_page::write_u64(bytes, offset, value) == 0);
    assert(gs_page::seal_page(bytes) == 0);
}

fn scalar_checks() {
    var bytes: u8[24] = [0; 24];
    assert(gs_page::write_u16(bytes, 1, 0xabcd) == 0);
    assert(bytes[1] == 0xcd && bytes[2] == 0xab);
    assert(gs_page::write_u32(bytes, 3, 0x89abcdef) == 0);
    assert(bytes[3] == 0xef && bytes[4] == 0xcd && bytes[5] == 0xab && bytes[6] == 0x89);
    assert(gs_page::write_u64(bytes, 7, 0x0123456789abcdef) == 0);
    assert(bytes[7] == 0xef && bytes[14] == 1);
    let short, short_status = gs_page::read_u16(bytes, 1);
    let word, word_status = gs_page::read_u32(bytes, 3);
    let wide, wide_status = gs_page::read_u64(bytes, 7);
    assert(short_status == 0 && short == 0xabcd);
    assert(word_status == 0 && word == 0x89abcdef);
    assert(wide_status == 0 && wide == 0x0123456789abcdef);
    assert(gs_page::write_i64(bytes, 16, -9223372036854775808) == 0);
    let signed, signed_status = gs_page::read_i64(bytes, 16);
    assert(signed_status == 0 && signed == -9223372036854775808);
    assert(bytes[16] == 0 && bytes[23] == 0x80);
    assert(gs_page::write_i32(bytes, 16, -1) == 0);
    let signed_word, signed_word_status = gs_page::read_i32(bytes, 16);
    assert(signed_word_status == 0 && signed_word == -1);
    let negative_value, negative = gs_page::read_u64(bytes, -1);
    let huge_value, huge = gs_page::read_u64(bytes, 9223372036854775807);
    let truncated_value, truncated = gs_page::read_u16(bytes, 23);
    let end_value, end = gs_page::read_u32(bytes, 24);
    assert(negative_value == 0 && huge_value == 0 && truncated_value == 0 && end_value == 0);
    assert(negative == gs_page::CORRUPT && huge == gs_page::CORRUPT);
    assert(truncated == gs_page::CORRUPT && end == gs_page::CORRUPT);
    bytes[23] = 0x5a;
    assert(gs_page::write_u16(bytes, 23, 0xffff) == gs_page::CORRUPT);
    assert(bytes[23] == 0x5a);
    assert(gs_page::write_u64(bytes, -1, 0) == gs_page::CORRUPT);
    assert(gs_page::write_u64(bytes, 9223372036854775807, 0) == gs_page::CORRUPT);
    assert(gs_page::write_uint_le(bytes, 0, 1, 256) == gs_page::CORRUPT);
    assert(bytes[0] == 0);
    let invalid_value, bad_width = gs_page::read_uint_le(bytes, 0, 9);
    assert(invalid_value == 0 && bad_width == gs_page::CORRUPT);
    assert(!gs_page::contains(bytes, 0, -1));
}

fn checksum_checks() {
    assert(gs_page::crc32c("") == 0);
    assert(gs_page::crc32c("123456789") == 0xe3069283);
    // Independent RFC 3720 Appendix B.4 vectors, digest bytes read little-endian.
    let zeroes: u8[32] = [0; 32];
    let ones: u8[32] = [0xff; 32];
    var ascending: u8[32] = [0; 32];
    var descending: u8[32] = [0; 32];
    for i in 32 { ascending[i] = i as u8; descending[i] = (31 - i) as u8; }
    assert(gs_page::crc32c(zeroes) == 0x8a9136aa);
    assert(gs_page::crc32c(ones) == 0x62a8ab43);
    assert(gs_page::crc32c(ascending) == 0x46dd794e);
    assert(gs_page::crc32c(descending) == 0x113fdb5c);
    var page: u8[4096] = [0; 4096];
    let header = gs_page::Header {};
    assert(gs_page::encode_common_header(page, header) == 0);
    let first, status = gs_page::page_checksum(page);
    assert(status == 0 && first == gs_page::read_u32(page, 32));
    // The stored checksum does not feed back into the computed checksum.
    page[32] ^= 0xff;
    assert(gs_page::page_checksum(page) == first);
    expect_page(page, 2, 0, gs_page::CORRUPT);
    assert(gs_page::seal_page(page) == 0);
    expect_page(page, 2, 0, 0);
    page[4000] ^= 1;
    expect_page(page, 2, 0, gs_page::CORRUPT);
    let short_checksum, short_status = gs_page::page_checksum(page[..4095]);
    assert(short_checksum == 0 && short_status == gs_page::CORRUPT);
    assert(gs_page::seal_page(page[..4095]) == gs_page::CORRUPT);
}

fn canonical_header_checks() {
    var page: u8[4096] = [0; 4096];
    let header = gs_page::Header {};
    assert(gs_page::encode_common_header(page, header) == 0);
    // Explicit fixture: GSPG, FREE=7, header=64, page=2, system owner=1,
    // sequence/flags/bounds/count/level=0, both unused pointers all ones.
    let prefix: u8[32] = [
        0x47, 0x53, 0x50, 0x47, 7, 0, 64, 0,
        2, 0, 0, 0, 0, 0, 0, 0,
        1, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0
    ];
    for i in 32 { assert(page[i] == prefix[i]); }
    for i in 36..48 { assert(page[i] == 0); }
    for i in 48..64 { assert(page[i] == 0xff); }
    for i in 64..4096 { assert(page[i] == 0); }
    let result = gs_page::validate_common_page(page, 2, 0);
    assert(result.status == 0 && result.header.type_id == gs_page::FREE);
    assert(result.header.owner_id == 1 && result.header.auxiliary_zero == gs_page::NULL_PAGE);
    expect_page(page, 3, 0, gs_page::CORRUPT);
    expect_page(page[..4095], 2, 0, gs_page::CORRUPT);
    assert(gs_page::encode_common_header(page[..4095], header) == gs_page::CORRUPT);
    var invalid = header;
    invalid.flags = 1;
    assert(gs_page::encode_common_header(page, invalid) == gs_page::FORMAT_UNSUPPORTED);
    assert(page[36] == 0);
    expect_page(page, 2, 0, 0);
    replace_u16(page, 4, 8);
    expect_page(page, 2, 0, gs_page::FORMAT_UNSUPPORTED);
    replace_u16(page, 4, gs_page::FREE);
    replace_u16(page, 6, 65);
    expect_page(page, 2, 0, gs_page::FORMAT_UNSUPPORTED);
    replace_u16(page, 6, 64);
    replace_u32(page, 36, 0x80000000);
    expect_page(page, 2, 0, gs_page::FORMAT_UNSUPPORTED);
    replace_u32(page, 36, 0);
    replace_u64(page, 48, 0);
    expect_page(page, 2, 0, gs_page::CORRUPT);
    replace_u64(page, 48, gs_page::NULL_PAGE);
    replace_u64(page, 16, 16);
    expect_page(page, 2, 0, gs_page::CORRUPT);
    replace_u64(page, 16, 1);
    replace_u16(page, 40, 64);
    expect_page(page, 2, 0, gs_page::CORRUPT);
    replace_u16(page, 40, 0);
    replace_u16(page, 44, 1);
    expect_page(page, 2, 0, gs_page::CORRUPT);
    replace_u16(page, 44, 0);
    page[0] = 'X';
    assert(gs_page::seal_page(page) == 0);
    expect_page(page, 2, 0, gs_page::CORRUPT);
}

fn page_kind_checks() {
    var page: u8[4096] = [0; 4096];
    var h = gs_page::Header { type_id: gs_page::IDENTITY, page_id: 0 };
    assert(gs_page::encode_common_header(page, h) == 0);
    // Common validation deliberately does not claim this zero payload is a DB identity.
    expect_page(page, 0, 10, 0);
    replace_u64(page, 24, 1);
    expect_page(page, 0, 10, gs_page::CORRUPT);
    h = gs_page::Header { type_id: gs_page::STATE, page_id: 1, sequence: 9 };
    assert(gs_page::encode_common_header(page, h) == 0);
    expect_page(page, 1, 9, 0);
    expect_page(page, 1, 8, gs_page::CORRUPT);
    h = gs_page::Header { type_id: gs_page::FREE_TRUNK, page_id: 3, item_count: 504, auxiliary_zero: 4 };
    assert(gs_page::encode_common_header(page, h) == 0);
    expect_page(page, 3, 0, 0);
    replace_u16(page, 44, 505);
    expect_page(page, 3, 0, gs_page::CORRUPT);
    h = gs_page::Header { type_id: gs_page::OVERFLOW, page_id: 4, owner_id: 16, item_count: 4032, auxiliary_one: 1 };
    assert(gs_page::encode_common_header(page, h) == 0);
    expect_page(page, 4, 0, 0);
    replace_u16(page, 44, 4033);
    expect_page(page, 4, 0, gs_page::CORRUPT);
    replace_u16(page, 44, 4032);
    replace_u64(page, 48, 4);
    expect_page(page, 4, 0, gs_page::CORRUPT);
    h = gs_page::Header { type_id: gs_page::OVERFLOW, page_id: 4, item_count: 1, auxiliary_one: gs_page::OBJECT_ID_EXHAUSTED - 1 };
    assert(gs_page::encode_common_header(page, h) == 0);
    expect_page(page, 4, 0, 0);
    page[64] = 0xff;
    assert(gs_page::seal_page(page) == 0);
    expect_page(page, 4, 0, 0); // The last used byte is unrestricted.
    page[65] = 0xff;
    assert(gs_page::seal_page(page) == 0);
    expect_page(page, 4, 0, gs_page::CORRUPT);
    page[65] = 0;
    assert(gs_page::seal_page(page) == 0);
    h.auxiliary_one = gs_page::OBJECT_ID_EXHAUSTED;
    assert(gs_page::encode_common_header(page, h) == gs_page::CORRUPT);
    expect_page(page, 4, 0, 0);
    replace_u64(page, 56, h.auxiliary_one);
    expect_page(page, 4, 0, gs_page::CORRUPT);
    replace_u64(page, 56, 15);
    expect_page(page, 4, 0, gs_page::CORRUPT);
    h = gs_page::Header { type_id: gs_page::LEAF, page_id: 5, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 };
    assert(gs_page::encode_common_header(page, h) == 0);
    expect_page(page, 5, 0, 0);
    assert(gs_page::validate_slotted_intervals(page) == 0);
    replace_u16(page, 46, 1);
    expect_page(page, 5, 0, gs_page::CORRUPT);
    h = gs_page::Header { type_id: gs_page::INTERNAL, page_id: 6, owner_id: 16, flags: gs_page::TREE_INDEX, lower: 64, upper: 4096, level: 1, auxiliary_zero: 5 };
    assert(gs_page::encode_common_header(page, h) == 0);
    expect_page(page, 6, 0, 0);
    replace_u64(page, 56, 0);
    expect_page(page, 6, 0, gs_page::CORRUPT);
}

struct IntervalPoll { calls: u64 = 0, cancel_at: u64 = 0 }
fn interval_poll(context: IntervalPoll&) -> i32 {
    context.calls += 1;
    return if context.cancel_at != 0 && context.calls == context.cancel_at { gs_work::CANCELLED } else { 0 };
}
fn metered_intervals(page: const u8[:]) {
    // One header step, two directory slots and three touched bitmap words.
    for remaining in 6 {
        var context = IntervalPoll {}; var meter = gs_work::Meter { remaining: remaining as u64, interval: 1 };
        assert(gs_page::validate_slotted_intervals_metered(page,meter,context,interval_poll) == gs_work::LIMIT);
        assert(meter.remaining == 0 && context.calls == remaining as u64);
    }
    var context = IntervalPoll {}; var meter = gs_work::Meter { remaining: 6, interval: 1 };
    assert(gs_page::validate_slotted_intervals_metered(page,meter,context,interval_poll) == 0);
    assert(meter.remaining == 0 && context.calls == 6);
    for stop in 1..7 {
        context = IntervalPoll { cancel_at: stop as u64 }; meter = gs_work::Meter { remaining: 6, interval: 1 };
        assert(gs_page::validate_slotted_intervals_metered(page,meter,context,interval_poll) == gs_work::CANCELLED);
        assert(context.calls == stop as u64);
    }
}
fn interval_checks() {
    var page: u8[4096] = [0; 4096];
    let h = gs_page::Header {
        type_id: gs_page::LEAF, page_id: 2, owner_id: 16,
        flags: gs_page::TREE_TABLE, lower: 72, upper: 4016, item_count: 2
    };
    // Logical slot order need not match physical payload order.
    assert(gs_page::write_u16(page, 64, 4064) == 0);
    assert(gs_page::write_u16(page, 66, 32) == 0);
    assert(gs_page::write_u16(page, 68, 4016) == 0);
    assert(gs_page::write_u16(page, 70, 48) == 0);
    assert(gs_page::encode_common_header(page, h) == 0);
    expect_page(page, 2, 0, 0);
    assert(gs_page::validate_slotted_intervals(page) == 0);
    metered_intervals(page);
    replace_u16(page, 68, 4020);
    assert(gs_page::validate_slotted_intervals(page) == gs_page::CORRUPT);
    replace_u16(page, 68, 4016);
    replace_u16(page, 64, 4080);
    assert(gs_page::validate_slotted_intervals(page) == gs_page::CORRUPT);
    replace_u16(page, 64, 4064);
    replace_u16(page, 68, 4000);
    assert(gs_page::validate_slotted_intervals(page) == gs_page::CORRUPT);
    replace_u16(page, 68, 4016);
    replace_u16(page, 66, 31);
    assert(gs_page::validate_slotted_intervals(page) == gs_page::CORRUPT);
    replace_u16(page, 66, 32);
    replace_u16(page, 40, 68);
    assert(gs_page::validate_slotted_intervals(page) == gs_page::CORRUPT);
    replace_u16(page, 40, 72);
    replace_u16(page, 42, 70);
    assert(gs_page::validate_slotted_intervals(page) == gs_page::CORRUPT);
    replace_u16(page, 42, 4000);
    assert(gs_page::validate_slotted_intervals(page) == gs_page::CORRUPT);
    replace_u16(page, 42, 4016);
    replace_u16(page, 44, 65535);
    assert(gs_page::validate_slotted_intervals(page) == gs_page::CORRUPT);
    expect_page(page, 2, 0, gs_page::CORRUPT);
    replace_u16(page, 44, 2);
    replace_u32(page, 36, 4);
    assert(gs_page::validate_slotted_intervals(page) == gs_page::FORMAT_UNSUPPORTED);
    replace_u32(page, 36, gs_page::TREE_TABLE);
    // Adjacent cells spanning bitmap words, including the exact end of the page.
    replace_u16(page, 42, 4000);
    replace_u16(page, 68, 4000);
    replace_u16(page, 70, 64);
    assert(gs_page::validate_slotted_intervals(page) == 0);
    assert(gs_page::validate_slotted_intervals(page[..4095]) == gs_page::CORRUPT);
    let empty = gs_page::Header { type_id: gs_page::LEAF, owner_id: 16, flags: gs_page::TREE_INDEX, lower: 64, upper: 4096 };
    assert(gs_page::encode_common_header(page, empty) == 0);
    assert(gs_page::validate_slotted_intervals(page) == 0);
    replace_u16(page, 42, 4095);
    assert(gs_page::validate_slotted_intervals(page) == gs_page::CORRUPT);
}

fn main() {
    scalar_checks();
    checksum_checks();
    canonical_header_checks();
    page_kind_checks();
    interval_checks();
    print("page scalar, CRC32C, header and interval checks passed");
}
