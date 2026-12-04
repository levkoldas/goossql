import std;
import .cast;
import .parser;
import .value;
import .decimal;
import .calendar;
namespace gs_literal;

fn word_metered<C,Poll>(source: const u8[:], token: gs_lexer::Token, text: const u8[:],
                        meter: gs_work::Meter&, poll_context: C&) -> bool {
    if token.start < 0 || token.end > source.len || token.end - token.start != text.len { return false; }
    for i in text.len {
        if !gs_work::spend(meter,poll_context,1,Poll) { return false; }
        if gs_parser::lower(source[token.start + i]) != text[i] { return false; }
    }
    return true;
}
// Negative accumulation accepts the minimum signed value without ever negating
// it. O(digits) time/O(1) scratch; bounds precede every multiply/subtract.
fn integer_metered<C,Poll>(source: const u8[:], negative: bool, meter: gs_work::Meter&, poll_context: C&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    if source.len == 0 { return gs_value::ValueResult { status: 1001 }; }
    let minimum: i64 = if negative { -9223372036854775808 } else { -9223372036854775807 };
    var coefficient: i64 = 0;
    for byte in source {
        if !gs_work::spend(meter,poll_context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
        if byte < '0' || byte > '9' { return gs_value::ValueResult { status: 1001 }; }
        let digit: i64 = byte - '0';
        if coefficient < minimum / 10 { return gs_value::ValueResult { status: 1005 }; }
        coefficient *= 10;
        if coefficient < minimum + digit { return gs_value::ValueResult { status: 1005 }; }
        coefficient -= digit;
    }
    return gs_value::ValueResult { value: gs_value::Value {
        is_null: false, integer: if negative { coefficient } else { -coefficient }
    } };
}
// Scratch is caller-owned prepare storage, not statement result storage. The
// binder must reserve its capacity and copy retained constants into plan slabs.
fn decode_metered<C,Poll>(source: const u8[:], ast: gs_parser::Ast&, node: i64, bytes: u8[>..]&, context: gs_value::Type?,
          negative: bool, meter: gs_work::Meter&, poll_context: C&) -> gs_value::ValueResult {
    if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
    if node < 0 || node >= ast.nodes.len || ast.nodes[node].kind != gs_parser::LITERAL {
        return gs_value::ValueResult { status: 1016 };
    }
    let index = ast.nodes[node].token;
    if index < 0 || index >= ast.tokens.len { return gs_value::ValueResult { status: 1016 }; }
    let token = ast.tokens[index];
    if token.start < 0 || token.end > source.len || token.end <= token.start { return gs_value::ValueResult { status: 1016 }; }
    let text = source[token.start..token.end];
    var result = gs_value::Value { is_null: false };
    if token.kind == gs_lexer::INTEGER { return integer_metered(text,negative,meter,poll_context,Poll); }
    if token.kind == gs_lexer::DECIMAL {
        var precision: i64 = 0;
        var scale: i64 = 0;
        var fraction = false;
        for byte in text {
            if !gs_work::spend(meter,poll_context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
            if byte == '.' { fraction = true; }
            else {
                if precision > 0 || byte != '0' { precision += 1; }
                if fraction { scale += 1; }
            }
        }
        // Smallest coefficient precision retaining the written fractional scale.
        // Leading zeros do not consume precision; DECIMAL(18,18) is usable.
        // https://learn.microsoft.com/en-us/sql/t-sql/data-types/decimal-and-numeric-transact-sql
        if precision < scale { precision = scale; }
        if precision == 0 { precision = 1; }
        if precision < 1 || precision > 18 { return gs_value::ValueResult { status: 1005 }; }
        let parsed = goossql::decimal_parse_metered(text,precision,scale,meter,poll_context,Poll);
        if parsed.status != 0 { return gs_value::ValueResult { status: parsed.status }; }
        result.descriptor = gs_value::Type { tag: gs_value::DECIMAL, precision: precision as u8, scale: scale as u8 };
        result.integer = if negative { -parsed.value.coefficient } else { parsed.value.coefficient };
    } else if token.kind == gs_lexer::DOUBLE {
        let real, valid = gs_cast::parse_double_metered(text,meter,poll_context,Poll);
        if !valid { return gs_value::ValueResult { status: if meter.status != 0 { meter.status } else { 1005 } }; }
        result.descriptor = gs_value::Type { tag: gs_value::DOUBLE };
        result.real = if real == 0.0 { 0.0 } else if negative { -real } else { real };
    } else {
        if negative { return gs_value::ValueResult { status: 1004 }; }
        if word_metered(source,token,"null",meter,poll_context,Poll) {
            guard context else { return gs_value::ValueResult { status: 1004 }; }
            if !gs_value::valid_type(context) { return gs_value::ValueResult { status: 1004 }; }
            return gs_value::ValueResult { value: gs_value::Value { descriptor: context } };
        }
        if word_metered(source,token,"true",meter,poll_context,Poll) || word_metered(source,token,"false",meter,poll_context,Poll) {
            result.descriptor = gs_value::Type { tag: gs_value::BOOLEAN };
            result.integer = if word_metered(source,token,"true",meter,poll_context,Poll) { 1 } else { 0 };
        } else if token.kind == gs_lexer::STRING {
            let start = bytes.len;
            let status = gs_parser::decode_metered(source,token,bytes,meter,poll_context,Poll);
            if status != 0 { return gs_value::ValueResult { status: status }; }
            result.descriptor = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
            result.bytes = bytes[start..];
        } else if token.kind == gs_lexer::BLOB {
            let start = bytes.len;
            if text.len < 3 || (text.len - 3) % 2 != 0 { return gs_value::ValueResult { status: 1001 }; }
            for i in (text.len - 3) / 2 {
                if !gs_work::spend(meter,poll_context,2,Poll) { return gs_value::ValueResult { status: meter.status }; }
                let high = ascii::hex_value(text[2 + i * 2]);
                let low = ascii::hex_value(text[3 + i * 2]);
                if high < 0 || low < 0 { return gs_value::ValueResult { status: 1001 }; }
                bytes.push((high * 16 + low) as u8);
            }
            result.descriptor = gs_value::Type { tag: gs_value::BLOB };
            result.bytes = bytes[start..];
        } else if word_metered(source,token,"date",meter,poll_context,Poll) || word_metered(source,token,"timestamp",meter,poll_context,Poll) {
            if index + 1 >= ast.tokens.len || ast.tokens[index + 1].kind != gs_lexer::STRING {
                return gs_value::ValueResult { status: 1001 };
            }
            let quoted = ast.tokens[index + 1];
            if quoted.start < 0 || quoted.end > source.len || quoted.end - quoted.start < 2 {
                return gs_value::ValueResult { status: 1016 };
            }
            // A valid ISO/RFC3339 payload contains no quote, so doubled quotes
            // cannot produce a valid temporal literal. No unescape copy needed.
            let payload = source[quoted.start + 1..quoted.end - 1];
            let date = word_metered(source,token,"date",meter,poll_context,Poll);
            if meter.status != 0 { return gs_value::ValueResult { status: meter.status }; }
            // The supported RFC3339 grammar has at most 32 bytes (six fractional
            // digits plus signed offset). Bound the calendar's fraction scan.
            if payload.len > 32 { return gs_value::ValueResult { status: 1005 }; }
            if !gs_work::spend(meter,poll_context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
            let parsed = if date { gs_calendar::parse_date(payload) } else { gs_calendar::parse_timestamp(payload) };
            if parsed.status != 0 { return gs_value::ValueResult { status: parsed.status }; }
            result.descriptor = gs_value::Type { tag: if date { gs_value::DATE } else { gs_value::TIMESTAMP } };
            result.integer = parsed.value;
        } else { return gs_value::ValueResult { status: if meter.status != 0 { meter.status } else { 1001 } }; }
    }
    let status = gs_value::validate_metered(result,meter,poll_context,Poll);
    return gs_value::ValueResult { status: status, value: result };
}

fn integer(source: const u8[:], negative: bool) -> gs_value::ValueResult {
    var meter = gs_work::unlimited(); var poll_context = gs_work::Pure {};
    return integer_metered(source,negative,meter,poll_context,gs_work::uninterrupted);
}
fn decode(source: const u8[:], ast: gs_parser::Ast&, node: i64, bytes: u8[>..]&, context: gs_value::Type? = null,
          negative: bool = false) -> gs_value::ValueResult {
    var meter = gs_work::unlimited(); var poll_context = gs_work::Pure {};
    return decode_metered(source,ast,node,bytes,context,negative,meter,poll_context,gs_work::uninterrupted);
}

fn word(source: const u8[:], token: gs_lexer::Token, text: const u8[:]) -> bool {
    var meter = gs_work::unlimited(); var poll_context = gs_work::Pure {};
    return word_metered(source,token,text,meter,poll_context,gs_work::uninterrupted);
}
