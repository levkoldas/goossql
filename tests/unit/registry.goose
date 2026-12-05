import goossql from "../../src";
import goossql.registry;
import goossql.database_format;

fn nibble(c: u8) -> u8 { return if c <= '9' { c - '0' } else { c - 'a' + 10 }; }
fn expect_hex(bytes: const u8[:], hex: const u8[:]) {
    assert(bytes.len * 2 == hex.len);
    for i in bytes.len { assert(bytes[i] == nibble(hex[2 * i]) * 16 + nibble(hex[2 * i + 1])); }
}
fn main() {
    // Independent Python hashlib/struct + bitwise CRC32C writer, not the Goose
    // encoder or the production generated constant. A byte change requires an
    // intentional current-contract update, never automatic golden blessing.
    let full = gs_sha256::hash(gs_registry::CANONICAL_BYTES);
    assert(full.status == 0 && gs_registry::CANONICAL_BYTES.len == 22736);
    expect_hex(full.bytes,"b90ab8c026079b00003395fa968a60f85b3bf9d8e09513ebc29102509739029c");
    assert(full.bytes == gs_registry::SHA256);
    let revisions = gs_registry::Revisions {};
    assert(gs_registry::verify_registry(gs_registry::CANONICAL_BYTES,revisions) == 0);
    let digest = gs_registry::digest();
    expect_hex(digest,"b90ab8c026079b00003395fa968a60f8");
    assert(gs_registry::verify_digest(digest,revisions) == 0);
    assert(gs_registry::verify_digest(digest[..15],revisions) == gs_registry::CONTRACT_MISMATCH);
    var changed: u8[22736] = [0;22736];
    for i in changed.len { changed[i] = gs_registry::CANONICAL_BYTES[i]; }
    let positions = [0,11368,22735];
    for position in positions {
        changed[position] ^= 1;
        assert(gs_registry::verify_registry(changed,revisions) == gs_registry::CONTRACT_MISMATCH);
        changed[position] ^= 1;
    }
    assert(gs_registry::verify_registry(changed[..changed.len - 1],revisions) == gs_registry::CONTRACT_MISMATCH);
    for field in 7 {
        var foreign = gs_registry::Revisions {};
        if field == 0 { foreign.format += 1; }
        else if field == 1 { foreign.sql += 1; }
        else if field == 2 { foreign.catalog += 1; }
        else if field == 3 { foreign.key += 1; }
        else if field == 4 { foreign.checksum += 1; }
        else if field == 5 { foreign.schema_expression += 1; }
        else { foreign.statistics += 1; }
        assert(gs_registry::verify_digest(digest,foreign) == gs_registry::CONTRACT_MISMATCH);
        assert(gs_registry::verify_registry(gs_registry::CANONICAL_BYTES,foreign) == gs_registry::CONTRACT_MISMATCH);
    }
    var identity = gs_format::Identity {};
    for i in 16 { identity.uuid[i] = i as u8; }
    var page: u8[4096] = [0;4096];
    assert(gs_format::encode_current_identity(page,identity) == 0);
    expect_hex(page[..128],"4753504701004000000000000000000001000000000000000000000000000000ade6bef9000000000000000000000000ffffffffffffffffffffffffffffffff474f4f534553514c0100000000100000000102030405060708090a0b0c0d0e0f01000000010000000100000001000000b90ab8c026079b00003395fa968a60f8");
    for byte in page[128..] { assert(byte == 0); }
    let page_hash = gs_sha256::hash(page);
    assert(page_hash.status == 0);
    expect_hex(page_hash.bytes,"61b9cfd5c58cae4339f3679a66601a1082a335395ea90f4d0ed87252e2d54f3d");
    let opened = gs_format::decode_current_identity(page);
    assert(opened.status == 0 && opened.identity.uuid == identity.uuid);
    let production = gs_format::production_contract();
    assert(production.digest == digest);
    // Previous statistics prefixes incorrectly shared the table population.
    // Revision 2 is a different current contract, not a compatibility path.
    let previous: u8[16] = [0x14,0x76,0xad,0x81,0xb0,0x37,0x30,0x8e,0xf2,0xf6,0x6d,0x03,0xfe,0x5c,0x40,0x49];
    assert(gs_registry::verify_digest(previous,revisions) == gs_registry::CONTRACT_MISMATCH);
    let without_divide_by_zero: u8[16] = [0xd2,0xbf,0x87,0xb1,0x18,0x96,0x0a,0x47,0xb4,0x2a,0x0b,0x5c,0xfa,0xba,0x2e,0xf0];
    assert(gs_registry::verify_digest(without_divide_by_zero,revisions) == gs_registry::CONTRACT_MISMATCH);
    for i in 16 {
        page[112 + i] ^= 1;
        assert(gs_page::seal_page(page) == 0);
        assert(gs_format::decode_current_identity(page).status == gs_registry::CONTRACT_MISMATCH);
        page[112 + i] ^= 1;
    }
    let offsets = [72,76,96,100,104,108];
    for offset in offsets {
        page[offset] ^= 2;
        assert(gs_page::seal_page(page) == 0);
        assert(gs_format::decode_current_identity(page).status == gs_registry::CONTRACT_MISMATCH);
        page[offset] ^= 2;
    }
    // Foreign-contract fixtures remain independently encodable/decodable, but
    // never pass the production decoder used for real file creation/open.
    let foreign = gs_format::Contract { digest: [17;16] };
    assert(gs_format::encode_identity(page,identity,foreign) == 0);
    assert(gs_format::decode_identity(page,foreign).status == 0);
    assert(gs_format::decode_current_identity(page).status == gs_registry::CONTRACT_MISMATCH);
    assert(gs_format::encode_current_identity(page,identity) == 0);
    page[4095] = 1;
    assert(gs_page::seal_page(page) == 0);
    assert(gs_format::decode_current_identity(page).status == 1013);
    print("canonical registry and production identity golden scenarios passed");
}
