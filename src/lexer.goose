import .work;
import .unicode;
import .error;
namespace gs_lexer;

const END: i32 = 0;
const IDENTIFIER: i32 = 256;
const QUOTED_IDENTIFIER: i32 = 257;
const STRING: i32 = 258;
const BLOB: i32 = 259;
const INTEGER: i32 = 260;
const DECIMAL: i32 = 261;
const DOUBLE: i32 = 262;
const POSITIONAL: i32 = 263;
const NAMED: i32 = 264;
const LESS_EQUAL: i32 = 265;
const GREATER_EQUAL: i32 = 266;
const NOT_EQUAL: i32 = 267;
const CONCAT: i32 = 268;
const SYNTAX: i32 = 1001;
const LIMIT: i32 = 1011;

// decoded_bytes occupies the former alignment padding; tokens remain 24 bytes.
// Strings/identifiers count unescaped UTF-8 bytes, BLOBs decoded payload bytes.
struct Token { kind: i32, decoded_bytes: i32, start: i64, end: i64 }
struct LexResult {
    status: i32 = 0,
    start: i64 = 0,
    end: i64 = 0,
    subcode: u32 = 0
}
struct LexLimits {
    sql_bytes: i64 = 1048576,
    identifier_bytes: i64 = 128,
    tokens: i64 = 262144
}

fn ascii_letter(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
}
fn digit(c: u8) -> bool { return c >= '0' && c <= '9'; }
fn hex_digit(c: u8) -> bool {
    return digit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}
fn identifier_byte(c: u8) -> bool { return ascii_letter(c) || digit(c); }
fn whitespace(c: u8) -> bool {
    return c == ' ' || c == 9 || c == 10 || c == 11 || c == 12 || c == 13;
}

// One forward maximal-munch scan, O(input bytes), O(tokens) caller-owned space.
// Maximal munch follows https://craftinginterpreters.com/scanning.html
// Token spans refer to immutable input; no token copies or keyword hash table.
fn lex(source: const u8[:], tokens: Token[>..]&, limits: LexLimits) -> LexResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return lex_metered(source,tokens,limits,meter,context,gs_work::uninterrupted);
}
fn lex_metered<C,Poll>(source: const u8[:], tokens: Token[>..]&, limits: LexLimits,
                       meter: gs_work::Meter&, context: C&) -> LexResult {
    if meter.status != 0 { return LexResult { status: meter.status }; }
    if limits.sql_bytes < 0 || limits.sql_bytes > 1048576 ||
       limits.identifier_bytes < 1 || limits.identifier_bytes > 1024 || limits.tokens < 1 {
        return LexResult { status: 1016 };
    }
    if source.len > limits.sql_bytes { return LexResult { status: LIMIT, end: source.len }; }
    let valid = goossql::utf8_validate_metered(source,meter,context,Poll);
    if valid.status != 0 {
        return LexResult { status: if meter.status != 0 { meter.status } else { SYNTAX },
            start: valid.offset, end: valid.offset + 1,
            subcode: if meter.status == 0 { gs_error::SYNTAX_INVALID_UTF8 } else { 0 } };
    }
    var position: i64 = 0;
    while position < source.len {
        if !gs_work::spend(meter,context,1,Poll) { return LexResult { meter.status, position, position }; }
        let start = position;
        let c = source[position];
        if c == 0 { return LexResult { SYNTAX, start, start + 1 }; }
        if whitespace(c) { position += 1; continue; }
        if c == '-' && position + 1 < source.len && source[position + 1] == '-' {
            position += 2;
            while position < source.len && source[position] != 10 {
                if !gs_work::spend(meter,context,1,Poll) { return LexResult { meter.status, position, position }; }
                if source[position] == 0 { return LexResult { SYNTAX, position, position + 1 }; }
                position += 1;
            }
            continue;
        }
        if c == '/' && position + 1 < source.len && source[position + 1] == '*' {
            position += 2;
            var closed = false;
            while position < source.len {
                if !gs_work::spend(meter,context,1,Poll) { return LexResult { meter.status, position, position }; }
                if source[position] == 0 { return LexResult { SYNTAX, position, position + 1 }; }
                if source[position] == '*' && position + 1 < source.len && source[position + 1] == '/' {
                    position += 2;
                    closed = true;
                    break;
                }
                position += 1;
            }
            if !closed { return LexResult { SYNTAX, start, source.len }; }
            continue;
        }
        if tokens.len >= limits.tokens { return LexResult { LIMIT, start, start + 1 }; }
        var kind: i32 = c as i32;
        var decoded_length: i32 = 0;
        let blob = (c == 'x' || c == 'X') && position + 1 < source.len && source[position + 1] == '\'';
        if c == '\'' || c == '"' || blob {
            let quote: u8 = if c == '"' { '"' } else { '\'' };
            kind = if blob { BLOB } else if quote == '"' { QUOTED_IDENTIFIER } else { STRING };
            position += if blob { 2 } else { 1 };
            var closed = false;
            while position < source.len {
                if !gs_work::spend(meter,context,1,Poll) { return LexResult { meter.status, position, position }; }
                let value = source[position];
                if value == 0 { return LexResult { SYNTAX, position, position + 1 }; }
                if value == quote {
                    position += 1;
                    if !blob && position < source.len && source[position] == quote {
                        decoded_length += 1;
                        position += 1;
                        continue;
                    }
                    closed = true;
                    break;
                }
                if blob && !hex_digit(value) { return LexResult { SYNTAX, position, position + 1 }; }
                decoded_length += 1;
                position += 1;
            }
            if !closed { return LexResult { SYNTAX, start, source.len }; }
            if blob && decoded_length % 2 != 0 { return LexResult { SYNTAX, start, position }; }
            if blob { decoded_length /= 2; }
            if kind == QUOTED_IDENTIFIER {
                if decoded_length == 0 { return LexResult { SYNTAX, start, position }; }
                if decoded_length > limits.identifier_bytes { return LexResult { LIMIT, start, position }; }
            }
        } else if ascii_letter(c) {
            kind = IDENTIFIER;
            position += 1;
            while position < source.len && identifier_byte(source[position]) {
                if !gs_work::spend(meter,context,1,Poll) { return LexResult { meter.status, position, position }; }
                position += 1;
            }
            if position - start > limits.identifier_bytes { return LexResult { LIMIT, start, position }; }
        } else if digit(c) || (c == '.' && position + 1 < source.len && digit(source[position + 1])) {
            kind = INTEGER;
            while position < source.len && digit(source[position]) {
                if !gs_work::spend(meter,context,1,Poll) { return LexResult { meter.status, position, position }; }
                position += 1;
            }
            if position < source.len && source[position] == '.' {
                kind = DECIMAL;
                position += 1;
                while position < source.len && digit(source[position]) {
                    if !gs_work::spend(meter,context,1,Poll) { return LexResult { meter.status, position, position }; }
                    position += 1;
                }
            }
            if position < source.len && (source[position] == 'e' || source[position] == 'E') {
                kind = DOUBLE;
                position += 1;
                if position < source.len && (source[position] == '+' || source[position] == '-') { position += 1; }
                let exponent_start = position;
                while position < source.len && digit(source[position]) {
                    if !gs_work::spend(meter,context,1,Poll) { return LexResult { meter.status, position, position }; }
                    position += 1;
                }
                if position == exponent_start { return LexResult { SYNTAX, start, position }; }
            }
            if position < source.len && (identifier_byte(source[position]) || source[position] == '.') {
                return LexResult { SYNTAX, start, position + 1 };
            }
        } else if c == ':' {
            kind = NAMED;
            position += 1;
            if position == source.len || !ascii_letter(source[position]) {
                return LexResult { SYNTAX, start, position };
            }
            position += 1;
            while position < source.len && identifier_byte(source[position]) {
                if !gs_work::spend(meter,context,1,Poll) { return LexResult { meter.status, position, position }; }
                position += 1;
            }
            if position - start - 1 > limits.identifier_bytes { return LexResult { LIMIT, start, position }; }
        } else if c == '?' {
            kind = POSITIONAL;
            position += 1;
        } else {
            position += 1;
            if c == '<' && position < source.len && source[position] == '=' {
                kind = LESS_EQUAL; position += 1;
            } else if c == '>' && position < source.len && source[position] == '=' {
                kind = GREATER_EQUAL; position += 1;
            } else if c == '<' && position < source.len && source[position] == '>' {
                kind = NOT_EQUAL; position += 1;
            } else if c == '!' && position < source.len && source[position] == '=' {
                kind = NOT_EQUAL; position += 1;
            } else if c == '|' && position < source.len && source[position] == '|' {
                kind = CONCAT; position += 1;
            } else if !(c == '(' || c == ')' || c == ',' || c == '.' || c == ';' ||
                        c == '+' || c == '-' || c == '*' || c == '/' || c == '%' ||
                        c == '=' || c == '<' || c == '>') {
                return LexResult { SYNTAX, start, position };
            }
        }
        tokens.push(Token { kind, decoded_length, start, position });
    }
    if tokens.len >= limits.tokens { return LexResult { LIMIT, source.len, source.len }; }
    tokens.push(Token { END, 0, source.len, source.len });
    return LexResult {};
}
