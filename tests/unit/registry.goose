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
    assert(full.status == 0 && gs_registry::CANONICAL_BYTES.len == 22642);
    expect_hex(full.bytes,"d2bf87b118960a47b42a0b5cfaba2ef0dc63bf7da5952ab2d35ffa0cd264874d");
    assert(full.bytes == gs_registry::SHA256);
    let revisions = gs_registry::Revisions {};
    assert(gs_registry::verify_registry(gs_registry::CANONICAL_BYTES,revisions) == 0);
    let digest = gs_registry::digest();
    expect_hex(digest,"d2bf87b118960a47b42a0b5cfaba2ef0");
    assert(gs_registry::verify_digest(digest,revisions) == 0);
    assert(gs_registry::verify_digest(digest[..15],revisions) == gs_registry::CONTRACT_MISMATCH);
    var changed: u8[22642] = [0;22642];
    for i in changed.len { changed[i] = gs_registry::CANONICAL_BYTES[i]; }
    let positions = [0,11321,22641];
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
    expect_hex(page[..128],"47535047010040000000000000000000010000000000000000000000000000008d41698d000000000000000000000000ffffffffffffffffffffffffffffffff474f4f534553514c0100000000100000000102030405060708090a0b0c0d0e0f01000000010000000100000001000000d2bf87b118960a47b42a0b5cfaba2ef0");
    for byte in page[128..] { assert(byte == 0); }
    let page_hash = gs_sha256::hash(page);
    assert(page_hash.status == 0);
    expect_hex(page_hash.bytes,"72160b8f169071ad93460403c582d4e8f95e6e2c811b472a3c70c2003fe87899");
    let opened = gs_format::decode_current_identity(page);
    assert(opened.status == 0 && opened.identity.uuid == identity.uuid);
    let production = gs_format::production_contract();
    assert(production.digest == digest);
    // Previous statistics prefixes incorrectly shared the table population.
    // Revision 2 is a different current contract, not a compatibility path.
    let previous: u8[16] = [0x14,0x76,0xad,0x81,0xb0,0x37,0x30,0x8e,0xf2,0xf6,0x6d,0x03,0xfe,0x5c,0x40,0x49];
    assert(gs_registry::verify_digest(previous,revisions) == gs_registry::CONTRACT_MISMATCH);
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
