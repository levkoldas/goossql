import binary;
import .wide;
import .work;

namespace goossql;

// PDF section 10. Coefficients are canonical signed i64; zero has no sign.
// All APIs validate caller-created records. Status: TYPE=1004, RANGE=1005,
// SYNTAX=1001. A result payload is meaningful only when status is zero.
struct Decimal { coefficient: i64 = 0, precision: i64 = 1, scale: i64 = 0 }
struct DecimalResult { status: i32 = 0, value: Decimal = Decimal {} }
struct DecimalComparison { status: i32 = 0, order: i32 = 0 }

fn decimal_type_valid(precision: i64, scale: i64) -> bool {
    return precision >= 1 && precision <= 18 && scale >= 0 && scale <= precision;
}
fn decimal_limit(precision: i64) -> u64 {
    var power: u64 = 1;
    for i in precision { power *= 10; }
    return power - 1;
}
fn decimal_magnitude(coefficient: i64) -> u64 {
    if coefficient < 0 { return (-(coefficient + 1)) as u64 + 1; }
    return coefficient as u64;
}
fn decimal_validate(value: Decimal) -> i32 {
    if !decimal_type_valid(value.precision, value.scale) { return 1004; }
    if decimal_magnitude(value.coefficient) > decimal_limit(value.precision) { return 1005; }
    return 0;
}
fn decimal_make(coefficient: i64, precision: i64, scale: i64) -> DecimalResult {
    let value = Decimal { coefficient, precision, scale };
    let status = decimal_validate(value);
    if status != 0 { return DecimalResult { status: status }; }
    return DecimalResult { value: value };
}
fn decimal_finish(magnitude: const Wide&, negative: bool, precision: i64, scale: i64) -> DecimalResult {
    if !decimal_type_valid(precision, scale) { return DecimalResult { status: 1004 }; }
    let coefficient, status = wide_to_u64(magnitude);
    if status != 0 || coefficient > decimal_limit(precision) { return DecimalResult { status: 1005 }; }
    let signed = coefficient as i64;
    return DecimalResult { value: Decimal { if negative { -signed } else { signed }, precision, scale } };
}
fn decimal_scaled_magnitude(value: Decimal, scale: i64) -> WideResult {
    if scale < value.scale { return WideResult { status: 1004 }; }
    let factor = wide_pow10(scale - value.scale);
    if factor.status != 0 { return factor; }
    let magnitude = wide_from_u64(decimal_magnitude(value.coefficient));
    return wide_mul(magnitude, factor.value);
}
// Compare r with d-r instead of computing 2r, so rounding cannot overflow.
// IEEE layout and nearest-even: Oracle Numerical Computation Guide, 2.1/2.2.3.
// https://docs.oracle.com/cd/E19059-01/stud.10/819-0499/ncg_math.html
fn decimal_round_ratio(numerator: const Wide&, denominator: const Wide&, negative: bool,
                       precision: i64, scale: i64) -> DecimalResult {
    let division = wide_div(numerator, denominator);
    if division.status != 0 { return DecimalResult { status: division.status }; }
    let complement = wide_sub(denominator, division.remainder);
    if complement.status != 0 { return DecimalResult { status: complement.status }; }
    let order = wide_compare(division.remainder, complement.value);
    if order > 0 || (order == 0 && (division.quotient.limbs[0] & 1) != 0) {
        let one = wide_from_u64(1);
        let rounded = wide_add(division.quotient, one);
        if rounded.status != 0 { return DecimalResult { status: rounded.status }; }
        return decimal_finish(rounded.value, negative, precision, scale);
    }
    return decimal_finish(division.quotient, negative, precision, scale);
}
fn decimal_rescale(value: Decimal, precision: i64, scale: i64) -> DecimalResult {
    let status = decimal_validate(value);
    if status != 0 { return DecimalResult { status: status }; }
    if !decimal_type_valid(precision, scale) { return DecimalResult { status: 1004 }; }
    if scale >= value.scale {
        let aligned = decimal_scaled_magnitude(value, scale);
        if aligned.status != 0 { return DecimalResult { status: aligned.status }; }
        return decimal_finish(aligned.value, value.coefficient < 0, precision, scale);
    }
    let numerator = wide_from_u64(decimal_magnitude(value.coefficient));
    let denominator = wide_pow10(value.scale - scale);
    if denominator.status != 0 { return DecimalResult { status: denominator.status }; }
    return decimal_round_ratio(numerator, denominator.value, value.coefficient < 0, precision, scale);
}
// Assignment is exact, unlike explicit rescaling casts. Different declared
// decimal types are TYPE even when their numeric values happen to fit.
fn decimal_assign(value: Decimal, precision: i64, scale: i64) -> DecimalResult {
    let status = decimal_validate(value);
    if status != 0 { return DecimalResult { status: status }; }
    if !decimal_type_valid(precision, scale) || value.precision != precision || value.scale != scale {
        return DecimalResult { status: 1004 };
    }
    return DecimalResult { value: value };
}
fn decimal_from_bigint(value: i64, precision: i64, scale: i64) -> DecimalResult {
    if !decimal_type_valid(precision, scale) { return DecimalResult { status: 1004 }; }
    let magnitude = wide_from_u64(decimal_magnitude(value));
    let factor = wide_pow10(scale);
    if factor.status != 0 { return DecimalResult { status: factor.status }; }
    let product = wide_mul(magnitude, factor.value);
    if product.status != 0 { return DecimalResult { status: product.status }; }
    return decimal_finish(product.value, value < 0, precision, scale);
}
fn decimal_add_sub(a: Decimal, b: Decimal, subtract: bool) -> DecimalResult {
    let ast = decimal_validate(a);
    if ast != 0 { return DecimalResult { status: ast }; }
    let bst = decimal_validate(b);
    if bst != 0 { return DecimalResult { status: bst }; }
    let scale = if a.scale > b.scale { a.scale } else { b.scale };
    let ai = a.precision - a.scale;
    let bi = b.precision - b.scale;
    let digits = (if ai > bi { ai } else { bi }) + scale + 1;
    let precision = if digits > 18 { 18 } else { digits };
    let av = decimal_scaled_magnitude(a, scale);
    if av.status != 0 { return DecimalResult { status: av.status }; }
    let bv = decimal_scaled_magnitude(b, scale);
    if bv.status != 0 { return DecimalResult { status: bv.status }; }
    let an = a.coefficient < 0;
    let bn = (b.coefficient < 0) != subtract;
    if an == bn {
        let sum = wide_add(av.value, bv.value);
        if sum.status != 0 { return DecimalResult { status: sum.status }; }
        return decimal_finish(sum.value, an, precision, scale);
    }
    if wide_compare(av.value, bv.value) >= 0 {
        let difference = wide_sub(av.value, bv.value);
        if difference.status != 0 { return DecimalResult { status: difference.status }; }
        return decimal_finish(difference.value, an, precision, scale);
    }
    let difference = wide_sub(bv.value, av.value);
    if difference.status != 0 { return DecimalResult { status: difference.status }; }
    return decimal_finish(difference.value, bn, precision, scale);
}
fn decimal_add(a: Decimal, b: Decimal) -> DecimalResult { return decimal_add_sub(a, b, false); }
fn decimal_sub(a: Decimal, b: Decimal) -> DecimalResult { return decimal_add_sub(a, b, true); }
fn decimal_mul(a: Decimal, b: Decimal) -> DecimalResult {
    let ast = decimal_validate(a);
    if ast != 0 { return DecimalResult { status: ast }; }
    let bst = decimal_validate(b);
    if bst != 0 { return DecimalResult { status: bst }; }
    let scale = a.scale + b.scale;
    if scale > 18 { return DecimalResult { status: 1004 }; }
    let digits = a.precision + b.precision;
    let precision = if digits > 18 { 18 } else { digits };
    let av = wide_from_u64(decimal_magnitude(a.coefficient));
    let bv = wide_from_u64(decimal_magnitude(b.coefficient));
    let product = wide_mul(av, bv);
    if product.status != 0 { return DecimalResult { status: product.status }; }
    return decimal_finish(product.value, (a.coefficient < 0) != (b.coefficient < 0), precision, scale);
}
fn decimal_compare(a: Decimal, b: Decimal) -> DecimalComparison {
    let ast = decimal_validate(a);
    if ast != 0 { return DecimalComparison { status: ast }; }
    let bst = decimal_validate(b);
    if bst != 0 { return DecimalComparison { status: bst }; }
    if a.coefficient < 0 && b.coefficient >= 0 { return DecimalComparison { order: -1 }; }
    if a.coefficient >= 0 && b.coefficient < 0 { return DecimalComparison { order: 1 }; }
    let scale = if a.scale > b.scale { a.scale } else { b.scale };
    let av = decimal_scaled_magnitude(a, scale);
    if av.status != 0 { return DecimalComparison { status: av.status }; }
    let bv = decimal_scaled_magnitude(b, scale);
    if bv.status != 0 { return DecimalComparison { status: bv.status }; }
    let order = wide_compare(av.value, bv.value);
    return DecimalComparison { order: if a.coefficient < 0 { -order } else { order } };
}
fn decimal_div(a: Decimal, b: Decimal, scale: i64) -> DecimalResult {
    let ast = decimal_validate(a);
    if ast != 0 { return DecimalResult { status: ast }; }
    let bst = decimal_validate(b);
    if bst != 0 { return DecimalResult { status: bst }; }
    if scale < 0 || scale > 18 { return DecimalResult { status: 1004 }; }
    if b.coefficient == 0 { return DecimalResult { status: 1005 }; }
    let av = wide_from_u64(decimal_magnitude(a.coefficient));
    let bv = wide_from_u64(decimal_magnitude(b.coefficient));
    let exponent = b.scale + scale - a.scale;
    if exponent >= 0 {
        let factor = wide_pow10(exponent);
        if factor.status != 0 { return DecimalResult { status: factor.status }; }
        let numerator = wide_mul(av, factor.value);
        if numerator.status != 0 { return DecimalResult { status: numerator.status }; }
        return decimal_round_ratio(numerator.value, bv, (a.coefficient < 0) != (b.coefficient < 0), 18, scale);
    }
    let factor = wide_pow10(-exponent);
    if factor.status != 0 { return DecimalResult { status: factor.status }; }
    let denominator = wide_mul(bv, factor.value);
    if denominator.status != 0 { return DecimalResult { status: denominator.status }; }
    return decimal_round_ratio(av, denominator.value, (a.coefficient < 0) != (b.coefficient < 0), 18, scale);
}

// O(text.len), O(1) scratch. First validate the entire strict grammar; retain
// only target-scale digits plus guard/sticky, so arbitrarily long fractions
// do not overflow bounded scratch or lose their halfway information.
fn decimal_parse(text: const u8[:], precision: i64, scale: i64) -> DecimalResult {
    var meter = gs_work::unlimited();
    var context = gs_work::Pure {};
    return decimal_parse_metered(text,precision,scale,meter,context,gs_work::uninterrupted);
}
fn decimal_parse_metered<Ctx,Poll>(text: const u8[:], precision: i64, scale: i64,
        meter: gs_work::Meter&, context: Ctx&) -> DecimalResult {
    if meter.status != 0 { return DecimalResult { status: meter.status }; }
    if !decimal_type_valid(precision, scale) { return DecimalResult { status: 1004 }; }
    if text.len == 0 { return DecimalResult { status: 1001 }; }
    var start = 0;
    let negative = text[0] == '-';
    if negative || text[0] == '+' { start = 1; }
    var point = false;
    var digit = false;
    for i in text.len - start {
        if !gs_work::spend(meter,context,1,Poll) { return DecimalResult { status: meter.status }; }
        let c = text[start + i];
        if c == '.' && !point { point = true; }
        else if c >= '0' && c <= '9' { digit = true; }
        else { return DecimalResult { status: 1001 }; }
    }
    if !digit { return DecimalResult { status: 1001 }; }
    let limit = decimal_limit(precision);
    var magnitude: u64 = 0;
    var fractional = false;
    var kept = 0;
    var rounding_digit: u8 = 0;
    var discarded = false;
    var sticky = false;
    for i in text.len - start {
        if !gs_work::spend(meter,context,1,Poll) { return DecimalResult { status: meter.status }; }
        let c = text[start + i];
        if c == '.' { fractional = true; }
        else {
            let d = (c - '0') as u64;
            if !fractional || kept < scale {
                if magnitude > (limit - d) / 10 { return DecimalResult { status: 1005 }; }
                magnitude = magnitude * 10 + d;
                if fractional { kept += 1; }
            } else if !discarded { rounding_digit = d as u8; discarded = true; }
            else if d != 0 { sticky = true; }
        }
    }
    for i in scale - kept {
        if magnitude > limit / 10 { return DecimalResult { status: 1005 }; }
        magnitude *= 10;
    }
    if rounding_digit > 5 || (rounding_digit == 5 && (sticky || (magnitude & 1) != 0)) {
        if magnitude == limit { return DecimalResult { status: 1005 }; }
        magnitude += 1;
    }
    let wide = wide_from_u64(magnitude);
    return decimal_finish(wide, negative, precision, scale);
}

// Exact binary64 conversion: m * 2^e * 10^s = (m * 5^s) * 2^(e+s).
// The product has at most 95 bits for s<=18. Exponents below -255 round
// to zero without constructing their denominator; positive overflow is RANGE.
// O(18 L^2 + 256 L) time and O(L) scratch, L=8, no floating arithmetic.
fn decimal_from_double(value: f64, precision: i64, scale: i64) -> DecimalResult {
    if !decimal_type_valid(precision, scale) { return DecimalResult { status: 1004 }; }
    let bits = binary::bits_of_f64(value);
    let negative = (bits >> 63) != 0;
    let exponent_bits = ((bits >> 52) & 2047) as i64;
    if exponent_bits == 2047 { return DecimalResult { status: 1005 }; }
    var mantissa = bits & 4503599627370495;
    var exponent = -1074;
    if exponent_bits != 0 { mantissa |= 4503599627370496; exponent = exponent_bits - 1075; }
    var numerator = wide_from_u64(mantissa);
    let five = wide_from_u64(5);
    for i in scale {
        let product = wide_mul(numerator, five);
        if product.status != 0 { return DecimalResult { status: product.status }; }
        numerator = product.value;
    }
    exponent += scale;
    if exponent >= 0 {
        let shifted = wide_shift_left(numerator, exponent);
        if shifted.status != 0 { return DecimalResult { status: shifted.status }; }
        return decimal_finish(shifted.value, negative, precision, scale);
    }
    if exponent <= -256 { return DecimalResult { value: Decimal { 0, precision, scale } }; }
    let one = wide_from_u64(1);
    let denominator = wide_shift_left(one, -exponent);
    if denominator.status != 0 { return DecimalResult { status: denominator.status }; }
    return decimal_round_ratio(numerator, denominator.value, negative, precision, scale);
}

// Exact signed sum. Supported count and 18-digit coefficients imply a maximum
// magnitude below 2^123, within the PDF's signed-128 accumulation requirement.
// Mutation is atomic on error; null filtering belongs to the aggregate caller.
struct DecimalSum { magnitude: Wide = Wide {}, negative: bool = false, count: u64 = 0, scale: i64 = 0 }
fn decimal_sum_add(sum: DecimalSum&, value: Decimal) -> i32 {
    let status = decimal_validate(value);
    if status != 0 { return status; }
    if sum.scale < 0 || sum.scale > 18 || value.scale != sum.scale { return 1004; }
    if sum.count >= 9223372036854775807 { return 1005; }
    if wide_bits(sum.magnitude) > 123 { return 1005; }
    let magnitude = wide_from_u64(decimal_magnitude(value.coefficient));
    let negative = value.coefficient < 0;
    var next = WideResult {};
    var next_negative = sum.negative;
    if sum.negative == negative { next = wide_add(sum.magnitude, magnitude); }
    else if wide_compare(sum.magnitude, magnitude) >= 0 { next = wide_sub(sum.magnitude, magnitude); }
    else { next = wide_sub(magnitude, sum.magnitude); next_negative = negative; }
    if next.status != 0 { return next.status; }
    if wide_bits(next.value) > 123 { return 1005; }
    sum.magnitude = next.value;
    sum.negative = next_negative && !wide_is_zero(next.value);
    sum.count += 1;
    return 0;
}
fn decimal_sum_finish(sum: const DecimalSum&) -> DecimalResult {
    if sum.scale < 0 || sum.scale > 18 { return DecimalResult { status: 1004 }; }
    if sum.count > 9223372036854775807 { return DecimalResult { status: 1005 }; }
    return decimal_finish(sum.magnitude, sum.negative, 18, sum.scale);
}
fn decimal_avg_finish(sum: const DecimalSum&) -> DecimalResult {
    if sum.scale < 0 || sum.scale > 18 { return DecimalResult { status: 1004 }; }
    if sum.count == 0 || sum.count > 9223372036854775807 { return DecimalResult { status: 1005 }; }
    let count = wide_from_u64(sum.count);
    return decimal_round_ratio(sum.magnitude, count, sum.negative, 18, sum.scale);
}
