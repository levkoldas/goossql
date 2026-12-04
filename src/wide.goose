namespace goossql;

// Fixed unsigned base-2^32 magnitude, least-significant limb first. No allocation.
// Classical carry/borrow, schoolbook product and radix-2 long division:
// https://janmr.com/posts/implementing-multiple-precision-arithmetic-part-2/
// For L limbs: compare/add/sub O(L), mul O(L^2), division O(32 L^2),
// scratch O(L). Here L=8; every overflow/underflow and zero divisor is RANGE.
struct Wide { limbs: u32[8] = [0; 8] }
struct WideResult { status: i32 = 0, value: Wide = Wide {} }
struct WideDivision { status: i32 = 0, quotient: Wide = Wide {}, remainder: Wide = Wide {} }

fn wide_from_u64(value: u64) -> Wide {
    var result = Wide {};
    result.limbs[0] = value as! u32;
    result.limbs[1] = (value >> 32) as u32;
    return result;
}
fn wide_is_zero(a: const Wide&) -> bool {
    for limb in a.limbs { if limb != 0 { return false; } }
    return true;
}
fn wide_compare(a: const Wide&, b: const Wide&) -> i32 {
    for j in 8 {
        let i = 7 - j;
        if a.limbs[i] < b.limbs[i] { return -1; }
        if a.limbs[i] > b.limbs[i] { return 1; }
    }
    return 0;
}
fn wide_bits(a: const Wide&) -> i64 {
    for j in 8 {
        let i = 7 - j;
        var limb = a.limbs[i];
        if limb != 0 {
            var n = 0;
            while limb != 0 { limb >>= 1; n += 1; }
            return i * 32 + n;
        }
    }
    return 0;
}
fn wide_add(a: const Wide&, b: const Wide&) -> WideResult {
    var result = WideResult {};
    var carry: u64 = 0;
    for i in 8 {
        let v = a.limbs[i] as u64 + b.limbs[i] as u64 + carry;
        result.value.limbs[i] = v as! u32;
        carry = v >> 32;
    }
    if carry != 0 { return WideResult { status: 1005 }; }
    return result;
}
fn wide_sub(a: const Wide&, b: const Wide&) -> WideResult {
    if wide_compare(a, b) < 0 { return WideResult { status: 1005 }; }
    var result = WideResult {};
    var borrow: u64 = 0;
    for i in 8 {
        let av = a.limbs[i] as u64;
        let bv = b.limbs[i] as u64 + borrow;
        result.value.limbs[i] = (av - bv) as! u32;
        borrow = if av < bv { 1 } else { 0 };
    }
    return result;
}
fn wide_mul(a: const Wide&, b: const Wide&) -> WideResult {
    var result = WideResult {};
    for i in 8 {
        if a.limbs[i] != 0 {
            var carry: u64 = 0;
            for j in 8 - i {
                let v = a.limbs[i] as u64 * b.limbs[j] as u64
                    + result.value.limbs[i + j] as u64 + carry;
                result.value.limbs[i + j] = v as! u32;
                carry = v >> 32;
            }
            if carry != 0 { return WideResult { status: 1005 }; }
            for j in i { if b.limbs[8 - i + j] != 0 { return WideResult { status: 1005 }; } }
        }
    }
    return result;
}
fn wide_shift_left(a: const Wide&, count: i64) -> WideResult {
    if count < 0 { return WideResult { status: 1005 }; }
    var result = WideResult {};
    if wide_is_zero(a) { return result; }
    if count > 256 - wide_bits(a) { return WideResult { status: 1005 }; }
    let words = count / 32;
    let bits = count % 32;
    for i in 8 - words {
        result.value.limbs[i + words] |= a.limbs[i] << bits;
        if bits != 0 && i + words + 1 < 8 {
            result.value.limbs[i + words + 1] |= a.limbs[i] >> (32 - bits);
        }
    }
    return result;
}
fn wide_shift_right(a: const Wide&, count: i64) -> WideResult {
    if count < 0 { return WideResult { status: 1005 }; }
    var result = WideResult {};
    if count >= 256 { return result; }
    let words = count / 32;
    let bits = count % 32;
    for i in 8 - words {
        result.value.limbs[i] = a.limbs[i + words] >> bits;
        if bits != 0 && i + words + 1 < 8 {
            result.value.limbs[i] |= a.limbs[i + words + 1] << (32 - bits);
        }
    }
    return result;
}
fn wide_div(a: const Wide&, b: const Wide&) -> WideDivision {
    if wide_is_zero(b) { return WideDivision { status: 1005 }; }
    var result = WideDivision { remainder: a };
    if wide_compare(a, b) < 0 { return result; }
    var bit = wide_bits(a) - wide_bits(b);
    let shifted = wide_shift_left(b, bit);
    if shifted.status != 0 { return WideDivision { status: shifted.status }; }
    var divisor = shifted.value;
    while bit >= 0 {
        if wide_compare(result.remainder, divisor) >= 0 {
            let difference = wide_sub(result.remainder, divisor);
            if difference.status != 0 { return WideDivision { status: difference.status }; }
            result.remainder = difference.value;
            result.quotient.limbs[bit / 32] |= (1 as u32) << (bit % 32);
        }
        if bit != 0 {
            let half = wide_shift_right(divisor, 1);
            if half.status != 0 { return WideDivision { status: half.status }; }
            divisor = half.value;
        }
        bit -= 1;
    }
    return result;
}
fn wide_pow10(exponent: i64) -> WideResult {
    if exponent < 0 || exponent > 77 { return WideResult { status: 1005 }; }
    var result = WideResult { value: wide_from_u64(1) };
    let ten = wide_from_u64(10);
    for i in exponent {
        let product = wide_mul(result.value, ten);
        if product.status != 0 { return product; }
        result = product;
    }
    return result;
}
fn wide_to_u64(a: const Wide&) -> u64, i32 {
    for i in 6 { if a.limbs[i + 2] != 0 { return 0, 1005; } }
    return a.limbs[0] as u64 | (a.limbs[1] as u64 << 32), 0;
}
