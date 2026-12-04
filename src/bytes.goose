import .work;
namespace gs_bytes;

fn matches(bytes: const u8[:], offset: i64, expected: const u8[:]) -> bool {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return matches_metered(bytes,offset,expected,meter,context,gs_work::uninterrupted);
}
fn matches_metered<C,F>(bytes: const u8[:], offset: i64, expected: const u8[:],
                       meter: gs_work::Meter&, context: C&) -> bool {
    if offset < 0 || offset > bytes.len || expected.len > bytes.len - offset { return false; }
    for i in expected.len {
        if !gs_work::spend(meter,context,1,F) { return false; }
        if bytes[offset + i] != expected[i] { return false; }
    }
    return true;
}
// The supported native ABIs use flat 64-bit byte addresses (platform/ffi.c).
// Compare ordered start-address differences, not end addresses, to avoid wrap:
// https://cmu-sei.github.io/secure-coding-standards/sei-cert-c-coding-standard/rules/integers-int/int30-c
// O(1) time/storage, with no pointer dereference, allocation or native I/O.
extern fn address_raw(byte: const u8&) -> u64 = "goose_sql_native_address";
fn overlaps(a: const u8[:], b: const u8[:]) -> bool {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return overlaps_metered(a,b,meter,context,gs_work::uninterrupted);
}
fn overlaps_metered<C,F>(a: const u8[:], b: const u8[:], meter: gs_work::Meter&, context: C&) -> bool {
    if a.len == 0 || b.len == 0 { return false; }
    if !gs_work::spend(meter,context,1,F) { return false; }
    let first = address_raw(a[0]); let second = address_raw(b[0]);
    return if first <= second { second - first < a.len as u64 } else { first - second < b.len as u64 };
}
