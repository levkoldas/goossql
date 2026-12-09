import std;

namespace goossql;

// Bounds-before-operation arithmetic, O(1) time and space with no allocation.
// CERT INT32-C (addition, subtraction and sign-partitioned multiplication):
// https://cmu-sei.github.io/secure-coding-standards/sei-cert-c-coding-standard/rules/integers-int/int32-c
let BIGINT_MIN = -9223372036854775808;
let BIGINT_MAX = 9223372036854775807;

// value is meaningful only when status is zero; 1005 is RANGE.
struct IntegerResult { status: i32, value: i64 }

fn bigint_add(a: i64, b: i64) -> IntegerResult {
    if b > 0 && a > BIGINT_MAX - b { return IntegerResult { 1005, 0 }; }
    if b < 0 && a < BIGINT_MIN - b { return IntegerResult { 1005, 0 }; }
    return IntegerResult { 0, a + b };
}

fn bigint_sub(a: i64, b: i64) -> IntegerResult {
    if b > 0 && a < BIGINT_MIN + b { return IntegerResult { 1005, 0 }; }
    if b < 0 && a > BIGINT_MAX + b { return IntegerResult { 1005, 0 }; }
    return IntegerResult { 0, a - b };
}

fn bigint_mul(a: i64, b: i64) -> IntegerResult {
    if a >= -3037000499 && a <= 3037000499 && b >= -3037000499 && b <= 3037000499 {
        return IntegerResult { 0, a * b };
    }
    if a > 0 {
        if b > 0 {
            if a > BIGINT_MAX / b { return IntegerResult { 1005, 0 }; }
        } else {
            if b < BIGINT_MIN / a { return IntegerResult { 1005, 0 }; }
        }
    } else {
        if b > 0 {
            if a < BIGINT_MIN / b { return IntegerResult { 1005, 0 }; }
        } else {
            if a != 0 && b < BIGINT_MAX / a { return IntegerResult { 1005, 0 }; }
        }
    }
    return IntegerResult { 0, a * b };
}

fn bigint_neg(a: i64) -> IntegerResult {
    if a == BIGINT_MIN { return IntegerResult { 1005, 0 }; }
    return IntegerResult { 0, -a };
}

fn bigint_abs(a: i64) -> IntegerResult {
    if a < 0 { return bigint_neg(a); }
    return IntegerResult { 0, a };
}

fn bigint_div(a: i64, b: i64) -> IntegerResult {
    if b == 0 { return IntegerResult { 1005, 0 }; }
    if a == BIGINT_MIN && b == -1 { return IntegerResult { 1005, 0 }; }
    return IntegerResult { 0, a / b };
}

fn bigint_rem(a: i64, b: i64) -> IntegerResult {
    if b == 0 { return IntegerResult { 1005, 0 }; }
    // std's rem is truncating, unlike Goose's Euclidean %. It also handles
    // MIN % -1 without evaluating the unrepresentable quotient.
    return IntegerResult { 0, rem(a, b) };
}
