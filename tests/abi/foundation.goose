import goossql from "../../src";
import goossql.integer;
import goossql.unicode;
import goossql.page;
import goossql.sha256;

// Internal compiler/FFI feasibility probe, not the Goose SQL public ABI.
export fn goose_sql_probe_add(a: i64, b: i64, out: i64&) -> i32 {
    let result = goossql::bigint_add(a,b);
    if result.status == 0 { out = result.value; }
    return result.status;
}
export fn goose_sql_probe_crc(bytes: const u8[:]) -> u32 { return gs_page::crc32c(bytes); }
export fn goose_sql_probe_utf8(bytes: const u8[:]) -> i32 { return goossql::utf8_validate(bytes).status; }
export fn goose_sql_probe_sha256(bytes: const u8[:], out: u8[32]&) -> i32 {
    let result = gs_sha256::hash(bytes);
    if result.status == 0 { out = result.bytes; }
    return result.status;
}
fn main() {}
