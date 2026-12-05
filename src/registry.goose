import .sha256;
namespace gs_registry;

// PDF design revision 3 §§15,30-31. This binds selected persisted codecs, not
// a claim that the remaining SQL engine is complete. Bytes are embedded exactly
// once, without runtime file IO, normalization, allocation or per-open hashing.
const CANONICAL_BYTES = embed_file("contract.registry");
const CONTRACT_MISMATCH: i32 = 1014; // FORMAT_UNSUPPORTED, exact-contract mismatch.
// Regenerate this block: python3 validation/decoder/registry.py --emit
// Verify it at build time: python3 validation/decoder/registry.py --check
// BEGIN GENERATED REGISTRY CONSTANTS
const FORMAT_REVISION: u32 = 1;
const SQL_REVISION: u32 = 1;
const CATALOG_REVISION: u32 = 1;
const KEY_REVISION: u32 = 1;
const CHECKSUM_REVISION: u32 = 1;
const SCHEMA_EXPRESSION_REVISION: u32 = 1;
const STATISTICS_REVISION: u32 = 2;
const CANONICAL_LENGTH: i64 = 22736;
const SHA256: u8[32] = [
    0xb9,0x0a,0xb8,0xc0,0x26,0x07,0x9b,0x00,
    0x00,0x33,0x95,0xfa,0x96,0x8a,0x60,0xf8,
    0x5b,0x3b,0xf9,0xd8,0xe0,0x95,0x13,0xeb,
    0xc2,0x91,0x02,0x50,0x97,0x39,0x02,0x9c
];
// END GENERATED REGISTRY CONSTANTS

struct Revisions {
    format: u32 = FORMAT_REVISION,
    sql: u32 = SQL_REVISION,
    catalog: u32 = CATALOG_REVISION,
    key: u32 = KEY_REVISION,
    checksum: u32 = CHECKSUM_REVISION,
    schema_expression: u32 = SCHEMA_EXPRESSION_REVISION,
    statistics: u32 = STATISTICS_REVISION
}
fn current_revisions(revisions: const Revisions&) -> bool {
    return revisions.format == FORMAT_REVISION && revisions.sql == SQL_REVISION &&
        revisions.catalog == CATALOG_REVISION && revisions.key == KEY_REVISION &&
        revisions.checksum == CHECKSUM_REVISION && revisions.schema_expression == SCHEMA_EXPRESSION_REVISION &&
        revisions.statistics == STATISTICS_REVISION;
}
fn digest() -> u8[16] {
    var result: u8[16] = [0;16];
    for i in 16 { result[i] = SHA256[i]; }
    return result;
}
fn verify_digest(bytes: const u8[:], revisions: const Revisions&) -> i32 {
    if bytes.len != 16 || !current_revisions(revisions) { return CONTRACT_MISMATCH; }
    for i in 16 { if bytes[i] != SHA256[i] { return CONTRACT_MISMATCH; } }
    return 0;
}
// Tooling/conformance check only; production opens use the generated prefix.
// SHA-256 (RFC 6234 §6.2): O(bytes) time, O(1) scratch, no allocation/copy.
// https://www.rfc-editor.org/rfc/rfc6234#section-6.2
fn verify_registry(bytes: const u8[:], revisions: const Revisions&) -> i32 {
    if bytes.len != CANONICAL_LENGTH || !current_revisions(revisions) { return CONTRACT_MISMATCH; }
    let hash = gs_sha256::hash(bytes);
    if hash.status != 0 { return hash.status; }
    return if hash.bytes == SHA256 { 0 } else { CONTRACT_MISMATCH };
}
