import binary;
import .value;
import .cast;
import .decimal;
import .siphash;
import .page;
import .work;
namespace gs_equivalence;

// SQL equality modes: PDF §§10–11,22. Keep comparison and hash normalization
// coherent, as required for cross-type operator families:
// https://www.postgresql.org/docs/18/xindex.html#XINDEX-OPFAMILY
// Keyed streaming SipHash-2-4 follows https://cr.yp.to/siphash/siphash-20120918.pdf.
// Scalar compare is O(input bytes), O(1) space; exact decimal scratch is bounded.
// Composite operations are O(components + input bytes), O(1) auxiliary space,
// allocate nothing, and admit each byte/field step at its actual traversal.
const TYPE: i32 = 1004;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const PREDICATE: i32 = 1;
const GROUPING: i32 = 2;
const UNIQUE: i32 = 3;
const FALSE: u8 = 0;
const TRUE: u8 = 1;
const UNKNOWN: u8 = 2;
struct Comparison { status: i32 = 0, order: i32 = 0 }
struct Equality { status: i32 = 0, truth: u8 = FALSE }
struct HashResult { status: i32 = 0, value: u64 = 0, has_null: bool = false }
struct SortOrder { descending: bool = false, nulls_first: bool = false }

fn compatible(a: gs_value::Type, b: gs_value::Type) -> bool {
    return gs_value::valid_type(a) && gs_value::valid_type(b) && a.tag == b.tag &&
        (a.tag == gs_value::DECIMAL || gs_cast::identical(a,b));
}
fn compare_metered<C,Poll>(a: gs_value::Value, b: gs_value::Value, meter: gs_work::Meter&, context: C&) -> Comparison {
    if !gs_work::spend(meter,context,64,Poll) { return Comparison { status: meter.status }; }
    if !compatible(a.descriptor,b.descriptor) || a.is_null || b.is_null { return Comparison { status: TYPE }; }
    let ast = gs_value::validate_metered(a,meter,context,Poll);
    if ast != 0 { return Comparison { status: ast }; }
    let bst = gs_value::validate_metered(b,meter,context,Poll);
    if bst != 0 { return Comparison { status: bst }; }
    let tag = a.descriptor.tag;
    if tag == gs_value::DECIMAL {
        let result = goossql::decimal_compare(gs_cast::decimal(a),gs_cast::decimal(b));
        return Comparison { status: result.status, order: result.order };
    }
    if tag == gs_value::TEXT || tag == gs_value::BLOB {
        let count = if a.bytes.len < b.bytes.len { a.bytes.len } else { b.bytes.len };
        for i in count {
            if !gs_work::spend(meter,context,1,Poll) { return Comparison { status: meter.status }; }
            if a.bytes[i] != b.bytes[i] { return Comparison { order: if a.bytes[i] < b.bytes[i] { -1 } else { 1 } }; }
        }
        return Comparison { order: if a.bytes.len < b.bytes.len { -1 } else if a.bytes.len > b.bytes.len { 1 } else { 0 } };
    }
    if tag == gs_value::DOUBLE { return Comparison { order: if a.real < b.real { -1 } else if a.real > b.real { 1 } else { 0 } }; }
    return Comparison { order: if a.integer < b.integer { -1 } else if a.integer > b.integer { 1 } else { 0 } };
}
fn equal_metered<C,Poll>(a: gs_value::Value, b: gs_value::Value, mode: i32, meter: gs_work::Meter&, context: C&) -> Equality {
    if !gs_work::spend(meter,context,64,Poll) { return Equality { status: meter.status }; }
    if mode < PREDICATE || mode > UNIQUE { return Equality { status: MISUSE }; }
    if !compatible(a.descriptor,b.descriptor) { return Equality { status: TYPE }; }
    if a.is_null || b.is_null {
        return Equality { truth: if mode == PREDICATE { UNKNOWN }
            else if mode == GROUPING && a.is_null && b.is_null { TRUE } else { FALSE } };
    }
    let result = compare_metered(a,b,meter,context,Poll);
    return Equality { status: result.status, truth: if result.order == 0 { TRUE } else { FALSE } };
}
fn order_metered<C,Poll>(a: gs_value::Value, b: gs_value::Value, policy: SortOrder, meter: gs_work::Meter&, context: C&) -> Comparison {
    if !gs_work::spend(meter,context,64,Poll) { return Comparison { status: meter.status }; }
    if !compatible(a.descriptor,b.descriptor) { return Comparison { status: TYPE }; }
    if a.is_null || b.is_null {
        if a.is_null && b.is_null { return Comparison {}; }
        return Comparison { order: if a.is_null == policy.nulls_first { -1 } else { 1 } };
    }
    var result = compare_metered(a,b,meter,context,Poll);
    if policy.descending { result.order = -result.order; }
    return result;
}
// Fixed scalar admission covers bounded type/decimal arithmetic. Variable work
// is admitted by validation, byte comparison, and streaming hashing themselves.
fn equal_row_metered<C,Poll>(a: const gs_value::Value[:], b: const gs_value::Value[:], mode: i32, meter: gs_work::Meter&, context: C&) -> Equality {
    if a.len != b.len || mode < PREDICATE || mode > UNIQUE { return Equality { status: MISUSE }; }
    if meter.status != 0 { return Equality { status: meter.status }; }
    if a.len == 0 && !gs_work::poll(meter,context,Poll) { return Equality { status: meter.status }; }
    var unknown = false;
    for i in a.len {
        let result = equal_metered(a[i],b[i],mode,meter,context,Poll);
        if result.status != 0 || result.truth == FALSE { return result; }
        if result.truth == UNKNOWN { unknown = true; }
    }
    return Equality { truth: if unknown { UNKNOWN } else { TRUE } };
}
fn order_row_metered<C,Poll>(a: const gs_value::Value[:], b: const gs_value::Value[:], policies: const SortOrder[:], meter: gs_work::Meter&, context: C&) -> Comparison {
    if a.len != b.len || a.len != policies.len { return Comparison { status: MISUSE }; }
    if meter.status != 0 { return Comparison { status: meter.status }; }
    if a.len == 0 && !gs_work::poll(meter,context,Poll) { return Comparison { status: meter.status }; }
    for i in a.len {
        let result = order_metered(a[i],b[i],policies[i],meter,context,Poll);
        if result.status != 0 || result.order != 0 { return result; }
    }
    return Comparison {};
}
// Ephemeral hash framing, not an on-disk key codec: domain+component count,
// then a 16-byte tag/null/normalized-scale/length header and scalar payload.
// Decimal precision is irrelevant to equality; remove exact trailing zeroes.
// Null decimals have scale zero. Finite doubles canonicalize both signed zeros.
// Length framing separates arbitrary embedded zero bytes and adjacent terms.
// Callers use has_null to exclude ordinary equijoin/unique candidates, while
// grouping retains them. They must still check typed equality after every hit.
fn hash_row_metered<C,Poll>(values: const gs_value::Value[:], key0: u64, key1: u64, meter: gs_work::Meter&, context: C&) -> HashResult {
    var state = gs_siphash::create(key0,key1);
    let domain_status = gs_siphash::update_metered(state,"GSKEY01",meter,context,Poll);
    if domain_status != 0 { return HashResult { status: domain_status }; }
    var word: u8[8] = [0;8];
    gs_page::write_u64(word,0,values.len as u64);
    let count_status = gs_siphash::update_metered(state,word,meter,context,Poll);
    if count_status != 0 { return HashResult { status: count_status }; }
    var has_null = false;
    for value in values {
        if !gs_work::spend(meter,context,64,Poll) { return HashResult { status: meter.status }; }
        let valid = gs_value::validate_metered(value,meter,context,Poll);
        if valid != 0 { return HashResult { status: valid }; }
        var header: u8[16] = [0;16];
        header[0] = value.descriptor.tag as u8;
        var length: i64 = 0;
        let variable = value.descriptor.tag == gs_value::TEXT || value.descriptor.tag == gs_value::BLOB;
        if value.is_null { header[1] = 1; has_null = true; }
        else {
            length = if variable { value.bytes.len } else { 8 };
            var coefficient = value.integer;
            if value.descriptor.tag == gs_value::DECIMAL {
                var scale = value.descriptor.scale;
                while scale > 0 && coefficient % 10 == 0 { coefficient /= 10; scale -= 1; }
                header[2] = scale;
            }
            let raw = if value.descriptor.tag == gs_value::DOUBLE {
                binary::bits_of_f64(if value.real == 0.0 { 0.0 } else { value.real })
            } else { coefficient as! u64 };
            gs_page::write_u64(word,0,raw);
        }
        gs_page::write_u64(header,8,length as u64);
        let header_status = gs_siphash::update_metered(state,header,meter,context,Poll);
        if header_status != 0 { return HashResult { status: header_status }; }
        if !value.is_null {
            let status = if variable { gs_siphash::update_metered(state,value.bytes,meter,context,Poll) }
                else { gs_siphash::update_metered(state,word,meter,context,Poll) };
            if status != 0 { return HashResult { status: status }; }
        }
    }
    let result = gs_siphash::finish_metered(state,meter,context,Poll);
    return HashResult { status: result.status, value: result.value, has_null: has_null };
}
fn compare(a: gs_value::Value, b: gs_value::Value) -> Comparison {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return compare_metered(a,b,meter,context,gs_work::uninterrupted);
}
fn equal(a: gs_value::Value, b: gs_value::Value, mode: i32) -> Equality {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return equal_metered(a,b,mode,meter,context,gs_work::uninterrupted);
}
fn order(a: gs_value::Value, b: gs_value::Value, policy: SortOrder) -> Comparison {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return order_metered(a,b,policy,meter,context,gs_work::uninterrupted);
}
fn equal_row(a: const gs_value::Value[:], b: const gs_value::Value[:], mode: i32, remaining: u64&) -> Equality {
    var meter = gs_work::Meter { remaining: remaining }; var context = gs_work::Pure {};
    let result = equal_row_metered(a,b,mode,meter,context,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
fn order_row(a: const gs_value::Value[:], b: const gs_value::Value[:], policies: const SortOrder[:], remaining: u64&) -> Comparison {
    var meter = gs_work::Meter { remaining: remaining }; var context = gs_work::Pure {};
    let result = order_row_metered(a,b,policies,meter,context,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
fn hash_row(values: const gs_value::Value[:], key0: u64, key1: u64, remaining: u64&) -> HashResult {
    var meter = gs_work::Meter { remaining: remaining }; var context = gs_work::Pure {};
    let result = hash_row_metered(values,key0,key1,meter,context,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
