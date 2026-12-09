import binary;
import .value;
import .cast;
import .decimal;
import .wide;
import .equivalence;
import .work;
namespace gs_aggregate;

// PDF §§10,11,22: this is a contribution kernel, NOT relational grouping.
// Caller evaluates FILTER first (only TRUE contributes), and for DISTINCT
// deduplicates normalized non-NULL contributions with shared hash/spill state.
// No state contains a pointer/slice. State is flat, storable ordinary metadata;
// serialization must use a versioned codec, not a native struct memory image.
const COUNT_STAR: u8 = 1;
const COUNT: u8 = 2;
const SUM: u8 = 3;
const AVG: u8 = 4;
const MIN: u8 = 5;
const MAX: u8 = 6;
const TYPE: i32 = 1004;
const RANGE: i32 = 1005;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const MAX_COUNT: u64 = 9223372036854775807;
// A permanent zero-sized owner supplies empty mutable views without storage or
// mutable elements. Nonempty extrema still require caller-admitted buffers.
var EMPTY_STORAGE: u8[0] = [];
struct State {
    active: bool = false, kind: u8 = COUNT_STAR,
    input: gs_value::Type = gs_value::Type {},
    exact: goossql::DecimalSum = goossql::DecimalSum {},
    total: f64 = 0.0, correction: f64 = 0.0,
    best_integer: i64 = 0, best_real: f64 = 0.0,
    best_bytes: i64 = 0, best_slot: u8 = 0
}
struct Initialized { status: i32 = 0, state: State = State {} }
// The two buffers must be disjoint, caller-owned, broker-admitted, and remain
// alive across all calls. Never resize/reuse the active slot. inspect tells the
// caller how large the INACTIVE slot must be before add. Cancellation or LIMIT
// while copying can dirty only that inactive slot: replacement is failure atomic.
// finish/best borrow the selected owned buffer. Consume/copy that result before
// any later mutation; a subsequent replacement may reuse the former best slot.
// Numeric states and empty extrema need no byte buffers.
struct Storage { first: u8[:] = EMPTY_STORAGE, second: u8[:] = EMPTY_STORAGE }
struct Admission { status: i32 = 0, contributes: bool = false, replaces: bool = false, required: i64 = 0, slot: u8 = 0 }
fn initialize(kind: u8, input: gs_value::Type) -> Initialized {
    if kind < COUNT_STAR || kind > MAX { return Initialized { status: MISUSE }; }
    if !gs_value::valid_type(input) { return Initialized { status: TYPE }; }
    if (kind == SUM || kind == AVG) && input.tag != gs_value::BIGINT && input.tag != gs_value::DECIMAL && input.tag != gs_value::DOUBLE {
        return Initialized { status: TYPE };
    }
    return Initialized { state: State { active: true, kind: kind, input: input,
        exact: goossql::DecimalSum { scale: input.scale } } };
}
fn result_type(state: const State&) -> gs_value::Type {
    if state.kind == COUNT_STAR || state.kind == COUNT || (state.kind == SUM && state.input.tag == gs_value::BIGINT) { return gs_value::Type {}; }
    if state.kind == AVG && state.input.tag == gs_value::BIGINT { return gs_value::Type { tag: gs_value::DOUBLE }; }
    if (state.kind == SUM || state.kind == AVG) && state.input.tag == gs_value::DECIMAL {
        return gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: state.input.scale };
    }
    return state.input;
}
fn best(state: const State&, storage: Storage) -> gs_value::ValueResult {
    var value = gs_value::Value { descriptor: state.input, is_null: state.exact.count == 0,
        integer: state.best_integer, real: state.best_real };
    if !value.is_null && state.best_bytes != 0 && (state.input.tag == gs_value::TEXT || state.input.tag == gs_value::BLOB) {
        let bytes = if state.best_slot == 0 { storage.first } else { storage.second };
        if state.best_slot > 1 || state.best_bytes < 0 || state.best_bytes > bytes.len { return gs_value::ValueResult { status: MISUSE }; }
        value.bytes = bytes[..state.best_bytes];
    }
    return gs_value::ValueResult { value: value };
}
fn inspect_metered<C,Poll>(state: const State&, value: gs_value::Value, filter: u8, storage: Storage,
                          meter: gs_work::Meter&, context: C&) -> Admission {
    if !gs_work::spend(meter,context,64,Poll) { return Admission { status: meter.status }; }
    if !state.active || state.kind < COUNT_STAR || state.kind > MAX || filter > gs_equivalence::UNKNOWN { return Admission { status: MISUSE }; }
    if filter != gs_equivalence::TRUE { return Admission {}; }
    if state.kind != COUNT_STAR {
        if !gs_cast::identical(value.descriptor,state.input) { return Admission { status: TYPE }; }
        if value.is_null { return Admission {}; }
        let valid = gs_value::validate_metered(value,meter,context,Poll);
        if valid != 0 { return Admission { status: valid }; }
    }
    if state.exact.count >= MAX_COUNT { return Admission { status: RANGE }; }
    var result = Admission { contributes: true };
    if state.kind == MIN || state.kind == MAX {
        result.replaces = state.exact.count == 0;
        if !result.replaces {
            let old = best(state,storage);
            if old.status != 0 { return Admission { status: old.status }; }
            let comparison = gs_equivalence::compare_metered(value,old.value,meter,context,Poll);
            if comparison.status != 0 { return Admission { status: comparison.status }; }
            result.replaces = if state.kind == MIN { comparison.order < 0 } else { comparison.order > 0 };
        }
        if result.replaces && (state.input.tag == gs_value::TEXT || state.input.tag == gs_value::BLOB) {
            result.required = value.bytes.len;
            result.slot = 1 - state.best_slot;
        }
    }
    return result;
}
// Signed magnitude change: at most BIGINT_MAX contributions of magnitude 2^63,
// hence <2^126. Range is checked only at SUM finalization, never per i64 prefix.
// O(1) fixed-limb time/storage; caller supplies the true removed contribution.
fn exact_change(sum: goossql::DecimalSum&, coefficient: i64, removing: bool) -> i32 {
    if (removing && sum.count == 0) || (!removing && sum.count >= MAX_COUNT) { return RANGE; }
    let mag = goossql::decimal_magnitude(coefficient);
    let negative = (coefficient < 0) != removing;
    if sum.magnitude.limbs[2] == 0 && sum.magnitude.limbs[3] == 0 &&
       sum.magnitude.limbs[4] == 0 && sum.magnitude.limbs[5] == 0 &&
       sum.magnitude.limbs[6] == 0 && sum.magnitude.limbs[7] == 0 {
        let cur = sum.magnitude.limbs[0] | (sum.magnitude.limbs[1] as u64 << 32);
        let count = if removing { sum.count - 1 } else { sum.count + 1 };
        if negative == sum.negative {
            if cur <= 18446744073709551615 - mag {
                let next = cur + mag;
                if count == 0 && next != 0 { return MISUSE; }
                sum.magnitude.limbs[0] = next as! u32;
                sum.magnitude.limbs[1] = (next >> 32) as u32;
                sum.negative = negative && next != 0;
                sum.count = count;
                return 0;
            }
        } else {
            let next = if cur >= mag { cur - mag } else { mag - cur };
            let next_neg = if cur >= mag { sum.negative } else { negative };
            if count == 0 && next != 0 { return MISUSE; }
            sum.magnitude.limbs[0] = next as! u32;
            sum.magnitude.limbs[1] = (next >> 32) as u32;
            sum.negative = next_neg && next != 0;
            sum.count = count;
            return 0;
        }
    }
    let magnitude = goossql::wide_from_u64(mag);
    var next = goossql::WideResult {};
    var sign = sum.negative;
    if negative == sign { next = goossql::wide_add(sum.magnitude,magnitude); }
    else if goossql::wide_compare(sum.magnitude,magnitude) >= 0 { next = goossql::wide_sub(sum.magnitude,magnitude); }
    else { next = goossql::wide_sub(magnitude,sum.magnitude); sign = negative; }
    if next.status != 0 || goossql::wide_bits(next.value) > 126 { return RANGE; }
    let count = if removing { sum.count - 1 } else { sum.count + 1 };
    if count == 0 && !goossql::wide_is_zero(next.value) { return MISUSE; }
    sum.magnitude = next.value; sum.negative = sign && !goossql::wide_is_zero(next.value); sum.count = count;
    return 0;
}
fn add_count_batch(state: State&, count: u64) -> i32 {
    if !state.active || (state.kind != COUNT_STAR && state.kind != COUNT) { return MISUSE; }
    if count > MAX_COUNT - state.exact.count { return RANGE; }
    state.exact.count += count;
    return 0;
}
fn add_bigint_fast(state: State&, value: i64) -> i32 {
    if state.exact.count >= MAX_COUNT { return RANGE; }
    if state.kind == COUNT_STAR || state.kind == COUNT { state.exact.count += 1; return 0; }
    if state.kind == SUM || state.kind == AVG { return exact_change(state.exact,value,false); }
    if state.kind == MIN {
        if state.exact.count == 0 || value < state.best_integer { state.best_integer = value; }
        state.exact.count += 1; return 0;
    }
    if state.kind == MAX {
        if state.exact.count == 0 || value > state.best_integer { state.best_integer = value; }
        state.exact.count += 1; return 0;
    }
    return MISUSE;
}
fn finite(value: f64) -> bool { return (binary::bits_of_f64(value) >> 52) & 2047 != 2047; }
fn magnitude(value: f64) -> f64 { return if value < 0.0 { -value } else { value }; }
// Neumaier's improved Kahan-Babuska summation (1974):
// t=s+x; c += |s|>=|x| ? (s-t)+x : (x-t)+s; s=t; result=s+c.
// https://onlinelibrary.wiley.com/doi/10.1002/zamm.19740540106
// Author's scan: https://arnold-neumaier.at/scan/01.pdf
// O(N) arithmetic, O(1) numeric state. Do not reassociate/enable fast-math.
// Each selected intermediate is checked, including the subtraction and c update.
fn compensated_add(state: State&, value: f64) -> i32 {
    let total = state.total + value;
    if !finite(total) { return RANGE; }
    let delta = if magnitude(state.total) >= magnitude(value) { state.total - total } else { value - total };
    if !finite(delta) { return RANGE; }
    let error = if magnitude(state.total) >= magnitude(value) { delta + value } else { delta + state.total };
    if !finite(error) { return RANGE; }
    let correction = state.correction + error;
    if !finite(correction) { return RANGE; }
    state.total = total; state.correction = correction; state.exact.count += 1;
    return 0;
}
fn add_metered<C,Poll>(state: State&, value: gs_value::Value, filter: u8, storage: Storage,
                      meter: gs_work::Meter&, context: C&) -> i32 {
    let admission = inspect_metered(state,value,filter,storage,meter,context,Poll);
    if admission.status != 0 || !admission.contributes { return admission.status; }
    if state.kind == COUNT_STAR || state.kind == COUNT { state.exact.count += 1; return 0; }
    if state.kind == MIN || state.kind == MAX {
        if admission.replaces {
            if state.input.tag == gs_value::TEXT || state.input.tag == gs_value::BLOB {
                if admission.required != 0 {
                    let destination = if admission.slot == 0 { storage.first } else { storage.second };
                    if destination.len < admission.required { return LIMIT; }
                    for i in admission.required {
                        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                        destination[i] = value.bytes[i];
                    }
                }
                state.best_slot = admission.slot; state.best_bytes = admission.required;
            }
            state.best_integer = value.integer;
            state.best_real = if value.real == 0.0 { 0.0 } else { value.real };
        }
        state.exact.count += 1;
        return 0;
    }
    if state.input.tag == gs_value::DECIMAL { return goossql::decimal_sum_add(state.exact,gs_cast::decimal(value)); }
    if state.input.tag == gs_value::BIGINT { return exact_change(state.exact,value.integer,false); }
    return compensated_add(state,value.real);
}
// Exact inverse only. Floating and MIN/MAX callers use recomputation/deques,
// never unstable floating subtraction. FILTER/null/type rules match add.
fn remove_metered<C,Poll>(state: State&, value: gs_value::Value, filter: u8,
                         meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,64,Poll) { return meter.status; }
    if !state.active || filter > gs_equivalence::UNKNOWN || state.kind < COUNT_STAR || state.kind > AVG { return MISUSE; }
    if filter != gs_equivalence::TRUE { return 0; }
    if state.kind != COUNT_STAR {
        if !gs_cast::identical(value.descriptor,state.input) { return TYPE; }
        if value.is_null { return 0; }
        let status = gs_value::validate_metered(value,meter,context,Poll);
        if status != 0 { return status; }
    }
    if state.exact.count == 0 { return MISUSE; }
    if state.kind == COUNT_STAR || state.kind == COUNT { state.exact.count -= 1; return 0; }
    if state.input.tag == gs_value::DOUBLE { return MISUSE; }
    return exact_change(state.exact,value.integer,true);
}
// Correctly round the exact signed sum/count to binary64 (not two separately
// rounded floating conversions). Ratios from BIGINT averages lie in [2^-63,2^63].
// Normalize to 53 bits, divide exactly, compare remainder with denominator-r,
// and round halfway to an even significand. O(1) bounded wide scratch/arithmetic.
fn bigint_average(sum: const goossql::DecimalSum&) -> gs_value::ValueResult {
    var value = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DOUBLE }, is_null: false };
    if goossql::wide_is_zero(sum.magnitude) { return gs_value::ValueResult { value: value }; }
    let denominator = goossql::wide_from_u64(sum.count);
    var exponent = goossql::wide_bits(sum.magnitude) - goossql::wide_bits(denominator);
    if exponent >= 0 {
        let scaled = goossql::wide_shift_left(denominator,exponent);
        if scaled.status != 0 { return gs_value::ValueResult { status: scaled.status }; }
        if goossql::wide_compare(sum.magnitude,scaled.value) < 0 { exponent -= 1; }
    } else {
        let scaled = goossql::wide_shift_left(sum.magnitude,-exponent);
        if scaled.status != 0 { return gs_value::ValueResult { status: scaled.status }; }
        if goossql::wide_compare(scaled.value,denominator) < 0 { exponent -= 1; }
    }
    var numerator = sum.magnitude;
    var divisor = denominator;
    if exponent <= 52 {
        let scaled = goossql::wide_shift_left(numerator,52 - exponent);
        if scaled.status != 0 { return gs_value::ValueResult { status: scaled.status }; }
        numerator = scaled.value;
    } else {
        let scaled = goossql::wide_shift_left(divisor,exponent - 52);
        if scaled.status != 0 { return gs_value::ValueResult { status: scaled.status }; }
        divisor = scaled.value;
    }
    let division = goossql::wide_div(numerator,divisor);
    if division.status != 0 { return gs_value::ValueResult { status: division.status }; }
    let quotient, status = goossql::wide_to_u64(division.quotient);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    let complement = goossql::wide_sub(divisor,division.remainder);
    if complement.status != 0 { return gs_value::ValueResult { status: complement.status }; }
    let order = goossql::wide_compare(division.remainder,complement.value);
    var significand = quotient;
    if order > 0 || (order == 0 && (significand & 1) != 0) { significand += 1; }
    if significand == 9007199254740992 { significand >>= 1; exponent += 1; }
    let bits = (if sum.negative { 9223372036854775808 as u64 } else { 0 as u64 }) |
        ((exponent + 1023) as u64 << 52) | (significand - 4503599627370496);
    value.real = binary::f64_of_bits(bits);
    return gs_value::ValueResult { value: value };
}
fn finish_metered<C,Poll>(state: const State&, storage: Storage, meter: gs_work::Meter&, context: C&) -> gs_value::ValueResult {
    if !gs_work::spend(meter,context,1024,Poll) { return gs_value::ValueResult { status: meter.status }; }
    if !state.active || state.kind < COUNT_STAR || state.kind > MAX { return gs_value::ValueResult { status: MISUSE }; }
    if state.exact.count > MAX_COUNT { return gs_value::ValueResult { status: RANGE }; }
    var value = gs_value::Value { descriptor: result_type(state) };
    if state.kind == COUNT_STAR || state.kind == COUNT {
        value.is_null = false; value.integer = state.exact.count as i64;
        return gs_value::ValueResult { value: value };
    }
    if state.exact.count == 0 { return gs_value::ValueResult { value: value }; }
    if state.kind == MIN || state.kind == MAX { return best(state,storage); }
    value.is_null = false;
    if state.input.tag == gs_value::DECIMAL {
        let result = if state.kind == SUM { goossql::decimal_sum_finish(state.exact) } else { goossql::decimal_avg_finish(state.exact) };
        if result.status != 0 { return gs_value::ValueResult { status: result.status }; }
        value.integer = result.value.coefficient;
    } else if state.input.tag == gs_value::BIGINT {
        if state.kind == AVG { return bigint_average(state.exact); }
        let integer, status = goossql::wide_to_u64(state.exact.magnitude);
        if status != 0 || integer > (if state.exact.negative { 9223372036854775808 as u64 } else { MAX_COUNT }) { return gs_value::ValueResult { status: RANGE }; }
        value.integer = if state.exact.negative { -((integer - (integer >> 63)) as i64) - (integer >> 63) as i64 } else { integer as i64 };
    } else {
        let total = state.total + state.correction;
        if !finite(total) { return gs_value::ValueResult { status: RANGE }; }
        value.real = if state.kind == AVG { total / state.exact.count } else { total };
        if !finite(value.real) { return gs_value::ValueResult { status: RANGE }; }
        if value.real == 0.0 { value.real = 0.0; }
    }
    return gs_value::ValueResult { value: value };
}
fn finish_fast(state: const State&) -> gs_value::ValueResult {
    if !state.active || state.kind < COUNT_STAR || state.kind > MAX { return gs_value::ValueResult { status: MISUSE }; }
    if state.exact.count > MAX_COUNT { return gs_value::ValueResult { status: RANGE }; }
    var value = gs_value::Value { descriptor: result_type(state) };
    if state.kind == COUNT_STAR || state.kind == COUNT {
        value.is_null = false; value.integer = state.exact.count as i64;
        return gs_value::ValueResult { value: value };
    }
    if state.exact.count == 0 { return gs_value::ValueResult { value: value }; }
    if state.kind == MIN || state.kind == MAX {
        value.is_null = false; value.integer = state.best_integer; value.real = state.best_real;
        return gs_value::ValueResult { value: value };
    }
    value.is_null = false;
    if state.input.tag == gs_value::DECIMAL {
        let result = if state.kind == SUM { goossql::decimal_sum_finish(state.exact) } else { goossql::decimal_avg_finish(state.exact) };
        if result.status != 0 { return gs_value::ValueResult { status: result.status }; }
        value.integer = result.value.coefficient;
    } else if state.input.tag == gs_value::BIGINT {
        if state.kind == AVG { return bigint_average(state.exact); }
        let integer, status = goossql::wide_to_u64(state.exact.magnitude);
        if status != 0 || integer > (if state.exact.negative { 9223372036854775808 as u64 } else { MAX_COUNT }) { return gs_value::ValueResult { status: RANGE }; }
        value.integer = if state.exact.negative { -((integer - (integer >> 63)) as i64) - (integer >> 63) as i64 } else { integer as i64 };
    } else {
        let total = state.total + state.correction;
        if !finite(total) { return gs_value::ValueResult { status: RANGE }; }
        value.real = if state.kind == AVG { total / state.exact.count } else { total };
        if !finite(value.real) { return gs_value::ValueResult { status: RANGE }; }
        if value.real == 0.0 { value.real = 0.0; }
    }
    return gs_value::ValueResult { value: value };
}
fn inspect(state: const State&, value: gs_value::Value, filter: u8, storage: Storage) -> Admission {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return inspect_metered(state,value,filter,storage,meter,context,gs_work::uninterrupted);
}
fn add(state: State&, value: gs_value::Value, filter: u8, storage: Storage) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return add_metered(state,value,filter,storage,meter,context,gs_work::uninterrupted);
}
fn remove(state: State&, value: gs_value::Value, filter: u8) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return remove_metered(state,value,filter,meter,context,gs_work::uninterrupted);
}
fn finish(state: const State&, storage: Storage) -> gs_value::ValueResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return finish_metered(state,storage,meter,context,gs_work::uninterrupted);
}
