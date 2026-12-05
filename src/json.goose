import .unicode;
import .integer;
import .work;
import .memory;
import .prefix;
import .error;

namespace gs_json;

// RFC 8259 §§2,4-7 and RFC 6901 §§3-4:
// https://www.rfc-editor.org/rfc/rfc8259
// https://www.rfc-editor.org/rfc/rfc6901
// Iterative offset tree; nesting never consumes the host call stack. Parsing is
// O(bytes + duplicate-name comparisons), selection O(nodes + pointer bytes).
// Duplicate detection deliberately uses bounded exact comparisons rather than
// an unkeyed attacker-controlled hash. Every comparison consumes work. Storage
// is O(nodes + decoded bytes), plus a fixed 256-frame (8192-byte) stack.
// The local workspace allowance and external meter admit each traversal step
// together; long tokens, duplicate comparisons and pointer walks remain live.
const OBJECT: i32 = 1;
const ARRAY: i32 = 2;
const STRING: i32 = 3;
const NUMBER: i32 = 4;
const BOOLEAN: i32 = 5;
const NULL: i32 = 6;
const TYPE: i32 = 1004;
const RANGE: i32 = 1005;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const INVALID_JSON: i32 = gs_error::TYPE_INVALID_JSON as i32;
const INVALID_POINTER: i32 = gs_error::TYPE_INVALID_JSON_POINTER as i32;
const JSON_KIND: i32 = gs_error::TYPE_JSON_KIND as i32;

struct JsonLimits {
    document_bytes: i64 = 16777216,
    nodes: i64 = 262144,
    decoded_bytes: i64 = 16777216,
    work: i64 = 134217728,
    storage_bytes: i64 = 67108864,
    nesting: i64 = 256
}
struct JsonNode {
    kind: i32 = 0,
    start: i64 = 0,
    end: i64 = 0,
    first: i64 = -1,
    last: i64 = -1,
    next: i64 = -1,
    name_start: i64 = 0,
    name_end: i64 = 0,
    text_start: i64 = 0,
    text_end: i64 = 0
}
struct Frame {
    node: i64 = 0,
    state: i32 = 0,
    name_start: i64 = 0,
    name_end: i64 = 0
}
// Decimal coefficient digits are source[first..last), ignoring a decimal point.
// They contain neither leading nor trailing zeroes; value is their signed
// integer times 10^exponent. Zero has digits == 0. Exponents saturate beyond
// document length + 64, which suffices for every BIGINT/DECIMAL(<=18,<=18)
// conversion without allocating zero-filled buffers. exponent_clamped records
// that fact; DOUBLE consumers must use the original validated [start,end) span.
struct JsonNumber {
    negative: bool = false,
    first: i64 = 0,
    last: i64 = 0,
    digits: i64 = 0,
    exponent: i64 = 0,
    exponent_clamped: bool = false
}
struct JsonResult {
    status: i32 = 0,
    subcode: i32 = 0,
    offset: i64 = 0,
    is_null: bool = false,
    boolean: bool = false,
    integer: i64 = 0,
    kind: i32 = 0,
    start: i64 = 0,
    end: i64 = 0,
    node: i64 = -1,
    number: JsonNumber = JsonNumber {}
}
// Workspace belongs to one operation; its offset tree is meaningful only for
// the exact immutable external source passed to parse. Results expire on reuse.
// Backing lengths are the high-water marks within one evaluation. SQL borrows
// the current connection's broker, then drops scratch before handing any
// result to the next opcode. Only the standalone codec retains its buffers.
const STACK_CHARGE: i64 = 8192;
const NODE_CHARGE: i64 = 80;
struct Budget {
    broker: gs_memory::Broker&, owner: gs_memory::Handle,
    allocated: u64 = 0, charged: u64 = 0
}
root struct JsonWorkspace {
    nodes: JsonNode[>..] = [],
    text: u8[>..] = [],
    token: u8[>..] = [],
    budget: Budget? = null,
    work_left: i64 = 0,
    node_count: i64 = 0, text_count: i64 = 0, token_count: i64 = 0,
    storage_left: i64 = 0,
    storage_subcode: u32 = 0
}

// Flat elements grow in place on Goose's data stacks. Admit before every new
// span, reusing a small reservation credit to avoid a broker call per byte.
fn charge(w: JsonWorkspace&, bytes: i64) -> bool {
    let budget = w.budget;
    if budget == null { return true; }
    let wanted = budget.allocated + bytes as u64;
    if wanted > budget.charged {
        let missing = wanted - budget.charged;
        let available = gs_memory::available(budget.broker,budget.owner,gs_memory::QUERY);
        if missing > available { w.storage_subcode = gs_error::QUERY_MEMORY; return false; }
        let extra = min(available,max(missing,4096));
        var reservation = gs_memory::reserve(budget.broker,budget.owner,gs_memory::QUERY,extra,extra);
        if reservation.status != 0 {
            assert(reservation.status == gs_memory::LIMIT);
            w.storage_subcode = reservation.subcode;
            return false;
        }
        let committed = gs_memory::commit(budget.broker,reservation.handle);
        assert(committed == 0);
        budget.charged += extra;
    }
    budget.allocated = wanted;
    return true;
}
// The opcode's owning frame must have ended before returning capacity.
fn release(budget: Budget?) {
    if budget == null || budget.charged == 0 { return; }
    let released = gs_memory::release_live(budget.broker,budget.owner,gs_memory::QUERY,budget.charged);
    assert(released == 0);
    let discarded = gs_memory::discard_retained(budget.broker,budget.owner,gs_memory::QUERY,budget.charged);
    assert(discarded == 0);
    budget.charged = 0; budget.allocated = 0;
}

fn error(status: i32, subcode: i32, offset: i64) -> JsonResult {
    return JsonResult { status: status, subcode: subcode, offset: offset };
}
fn spend_metered<Ctx,Poll>(w: JsonWorkspace&, amount: i64, meter: gs_work::Meter&, context: Ctx&) -> bool {
    if meter.status != 0 { return false; }
    if amount > w.work_left { meter.status = LIMIT; return false; }
    if !gs_work::spend(meter, context, amount as u64, Poll) { return false; }
    w.work_left -= amount;
    return true;
}
fn work_status(meter: gs_work::Meter&) -> i32 {
    return if meter.status != 0 { meter.status } else { LIMIT };
}
fn storage_error(w: const JsonWorkspace&, meter: gs_work::Meter&, offset: i64) -> JsonResult {
    if meter.status != 0 { return error(meter.status, 0, offset); }
    return error(LIMIT, w.storage_subcode as i32, offset);
}
fn digit(c: u8) -> bool { return c >= '0' && c <= '9'; }
fn whitespace(c: u8) -> bool { return c == ' ' || c == 9 || c == 10 || c == 13; }
fn hex(c: u8) -> i64 {
    if c >= '0' && c <= '9' { return c - '0'; }
    if c >= 'a' && c <= 'f' { return c - 'a' + 10; }
    if c >= 'A' && c <= 'F' { return c - 'A' + 10; }
    return -1;
}
fn skip_space_metered<Ctx,Poll>(source: const u8[:], position: i64&, w: JsonWorkspace&, meter: gs_work::Meter&, context: Ctx&) -> bool {
    while position < source.len && whitespace(source[position]) {
        if !spend_metered(w, 1, meter, context, Poll) { return false; }
        position += 1;
    }
    return true;
}
fn put_text(w: JsonWorkspace&, c: u8, limits: JsonLimits) -> bool {
    if w.text_count >= limits.decoded_bytes || w.storage_left < 1 { return false; }
    if w.text_count == w.text.len && !charge(w,1) { return false; }
    gs_prefix::append(w.text,w.text_count,c);
    w.storage_left -= 1;
    return true;
}
fn put_scalar(w: JsonWorkspace&, scalar: i64, limits: JsonLimits) -> bool {
    if scalar < 0x80 { return put_text(w, scalar as u8, limits); }
    if scalar < 0x800 {
        return put_text(w, (0xc0 + scalar / 64) as u8, limits) &&
               put_text(w, (0x80 + scalar % 64) as u8, limits);
    }
    if scalar < 0x10000 {
        return put_text(w, (0xe0 + scalar / 4096) as u8, limits) &&
               put_text(w, (0x80 + scalar / 64 % 64) as u8, limits) &&
               put_text(w, (0x80 + scalar % 64) as u8, limits);
    }
    return put_text(w, (0xf0 + scalar / 262144) as u8, limits) &&
           put_text(w, (0x80 + scalar / 4096 % 64) as u8, limits) &&
           put_text(w, (0x80 + scalar / 64 % 64) as u8, limits) &&
           put_text(w, (0x80 + scalar % 64) as u8, limits);
}
fn hex4_metered<Ctx,Poll>(source: const u8[:], position: i64&, w: JsonWorkspace&, meter: gs_work::Meter&, context: Ctx&) -> i64 {
    if source.len - position < 4 { return -1; }
    var value: i64 = 0;
    for i in 4 {
        if !spend_metered(w, 1, meter, context, Poll) { return -1; }
        let h = hex(source[position + i]);
        if h < 0 { return -1; }
        value = value * 16 + h;
    }
    position += 4;
    return value;
}
// Decodes directly into the bounded workspace. Both raw UTF-8 and escaped
// surrogate pairs produce the same scalar sequence for key equality.
fn string_token_metered<Ctx,Poll>(source: const u8[:], position: i64&, w: JsonWorkspace&, limits: JsonLimits, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    let start = position;
    let decoded_start = w.text_count;
    position += 1;
    while position < source.len {
        if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
        let c = source[position];
        if c == '"' {
            position += 1;
            return JsonResult { start: decoded_start, end: w.text_count };
        }
        if c < 0x20 { return error(TYPE, INVALID_JSON, position); }
        if c == '\\' {
            position += 1;
            if position == source.len { return error(TYPE, INVALID_JSON, position); }
            if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
            let escaped = source[position];
            position += 1;
            var scalar: i64 = 0;
            if escaped == '"' || escaped == '\\' || escaped == '/' { scalar = escaped; }
            else if escaped == 'b' { scalar = 8; }
            else if escaped == 'f' { scalar = 12; }
            else if escaped == 'n' { scalar = 10; }
            else if escaped == 'r' { scalar = 13; }
            else if escaped == 't' { scalar = 9; }
            else if escaped == 'u' {
                scalar = hex4_metered(source, position, w, meter, context, Poll);
                if meter.status != 0 { return error(meter.status, 0, position); }
                if scalar < 0 { return error(TYPE, INVALID_JSON, position); }
                if scalar >= 0xd800 && scalar <= 0xdbff {
                    if source.len - position < 6 || source[position] != '\\' || source[position + 1] != 'u' {
                        return error(TYPE, INVALID_JSON, position);
                    }
                    if !spend_metered(w, 2, meter, context, Poll) { return error(work_status(meter), 0, position); }
                    position += 2;
                    let low = hex4_metered(source, position, w, meter, context, Poll);
                    if meter.status != 0 { return error(meter.status, 0, position); }
                    if low < 0xdc00 || low > 0xdfff { return error(TYPE, INVALID_JSON, position); }
                    scalar = 0x10000 + (scalar - 0xd800) * 1024 + low - 0xdc00;
                } else if scalar >= 0xdc00 && scalar <= 0xdfff {
                    return error(TYPE, INVALID_JSON, position);
                }
            } else { return error(TYPE, INVALID_JSON, position - 1); }
            if !put_scalar(w, scalar, limits) { return storage_error(w,meter,position); }
        } else {
            let decoded = goossql::utf8_decode(source, position);
            if decoded.status != 0 { return error(TYPE, INVALID_JSON, position); }
            if !spend_metered(w, decoded.offset - position - 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
            while position < decoded.offset {
                if !put_text(w, source[position], limits) { return storage_error(w,meter,position); }
                position += 1;
            }
        }
    }
    return error(TYPE, INVALID_JSON, start);
}
fn number_token_metered<Ctx,Poll>(source: const u8[:], position: i64&, w: JsonWorkspace&, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    let start = position;
    if source[position] == '-' { position += 1; }
    if position == source.len { return error(TYPE, INVALID_JSON, start); }
    if source[position] == '0' { position += 1; }
    else {
        if source[position] < '1' || source[position] > '9' { return error(TYPE, INVALID_JSON, position); }
        while position < source.len && digit(source[position]) {
            if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
            position += 1;
        }
    }
    if position < source.len && source[position] == '.' {
        position += 1;
        let first = position;
        while position < source.len && digit(source[position]) {
            if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
            position += 1;
        }
        if position == first { return error(TYPE, INVALID_JSON, position); }
    }
    if position < source.len && (source[position] == 'e' || source[position] == 'E') {
        position += 1;
        if position < source.len && (source[position] == '+' || source[position] == '-') { position += 1; }
        let first = position;
        while position < source.len && digit(source[position]) {
            if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
            position += 1;
        }
        if position == first { return error(TYPE, INVALID_JSON, position); }
    }
    return JsonResult {};
}
fn literal_metered<Ctx,Poll>(source: const u8[:], position: i64&, expected: const u8[:], w: JsonWorkspace&, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    if source.len - position < expected.len { return error(TYPE, INVALID_JSON, position); }
    for i in expected.len {
        if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position + i); }
        if source[position + i] != expected[i] { return error(TYPE, INVALID_JSON, position + i); }
    }
    position += expected.len;
    return JsonResult {};
}
fn duplicate_metered<Ctx,Poll>(w: JsonWorkspace&, parent: i64, start: i64, end: i64, offset: i64, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    var child = w.nodes[parent].first;
    while child >= 0 {
        if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, offset); }
        let previous = w.nodes[child];
        if end - start == previous.name_end - previous.name_start {
            var same = true;
            for i in end - start {
                if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, offset); }
                if w.text[start + i] != w.text[previous.name_start + i] { same = false; break; }
            }
            if same { return error(TYPE, INVALID_JSON, offset); }
        }
        child = previous.next;
    }
    return JsonResult {};
}

fn parse_metered<Ctx,Poll>(source: const u8[:], w: JsonWorkspace&, limits: JsonLimits, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    w.node_count = 0; w.text_count = 0; w.token_count = 0;
    w.storage_subcode = 0;
    if limits.document_bytes < 0 || limits.document_bytes > 16777216 ||
       limits.nodes < 1 || limits.nodes > 262144 || limits.decoded_bytes < 0 ||
       limits.decoded_bytes > 16777216 || limits.work < 0 || limits.storage_bytes < 0 ||
       limits.nesting < 0 || limits.nesting > 256 { return error(MISUSE, 0, 0); }
    w.work_left = limits.work;
    w.storage_left = limits.storage_bytes;
    if source.len > limits.document_bytes || w.storage_left < STACK_CHARGE || !charge(w,STACK_CHARGE) {
        return storage_error(w,meter,0);
    }
    w.storage_left -= STACK_CHARGE;
    var stack: Frame[256] = [Frame {}; 256];
    var depth: i64 = 0;
    var position: i64 = 0;
    loop {
        if !skip_space_metered(source, position, w, meter, context, Poll) || !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
        if depth == 0 && w.node_count > 0 {
            if position != source.len { return error(TYPE, INVALID_JSON, position); }
            return JsonResult { kind: w.nodes[0].kind, start: w.nodes[0].start, end: w.nodes[0].end, node: 0 };
        }
        var parent: i64 = -1;
        var name_start: i64 = 0;
        var name_end: i64 = 0;
        if depth > 0 {
            parent = stack[depth - 1].node;
            let container_kind = w.nodes[parent].kind;
            let state = stack[depth - 1].state;
            if position == source.len { return error(TYPE, INVALID_JSON, position); }
            let close: u8 = if container_kind == OBJECT { '}' } else { ']' };
            // State 0 is an empty container, 1 a completed value, 2 a required
            // next member/value after comma, and 3 an object value after colon.
            if (state == 0 || state == 1) && source[position] == close {
                position += 1;
                w.nodes[parent].end = position;
                depth -= 1;
                continue;
            }
            if state == 1 {
                if source[position] != ',' { return error(TYPE, INVALID_JSON, position); }
                position += 1;
                stack[depth - 1].state = 2;
                continue;
            }
            if container_kind == OBJECT && state != 3 {
                if source[position] != '"' { return error(TYPE, INVALID_JSON, position); }
                let name_offset = position;
                let name = string_token_metered(source, position, w, limits, meter, context, Poll);
                if name.status != 0 { return name; }
                let unique = duplicate_metered(w, parent, name.start, name.end, name_offset, meter, context, Poll);
                if unique.status != 0 { return unique; }
                if !skip_space_metered(source, position, w, meter, context, Poll) { return error(work_status(meter), 0, position); }
                if position == source.len || source[position] != ':' { return error(TYPE, INVALID_JSON, position); }
                position += 1;
                stack[depth - 1].name_start = name.start;
                stack[depth - 1].name_end = name.end;
                stack[depth - 1].state = 3;
                continue;
            }
            name_start = stack[depth - 1].name_start;
            name_end = stack[depth - 1].name_end;
        }
        if position == source.len { return error(TYPE, INVALID_JSON, position); }
        if w.node_count >= limits.nodes || w.storage_left < NODE_CHARGE { return error(work_status(meter), 0, position); }
        var node = JsonNode { start: position, name_start: name_start, name_end: name_end };
        let c = source[position];
        var token = JsonResult {};
        if c == '{' || c == '[' {
            node.kind = if c == '{' { OBJECT } else { ARRAY };
            if depth >= limits.nesting { return error(work_status(meter), 0, position); }
            position += 1;
        } else if c == '"' {
            node.kind = STRING;
            token = string_token_metered(source, position, w, limits, meter, context, Poll);
            node.text_start = token.start;
            node.text_end = token.end;
        } else if c == '-' || digit(c) {
            node.kind = NUMBER;
            token = number_token_metered(source, position, w, meter, context, Poll);
        } else if c == 't' {
            node.kind = BOOLEAN;
            token = literal_metered(source, position, "true", w, meter, context, Poll);
        } else if c == 'f' {
            node.kind = BOOLEAN;
            token = literal_metered(source, position, "false", w, meter, context, Poll);
        } else if c == 'n' {
            node.kind = NULL;
            token = literal_metered(source, position, "null", w, meter, context, Poll);
        } else { return error(TYPE, INVALID_JSON, position); }
        if token.status != 0 { return token; }
        node.end = position;
        let index = w.node_count;
        if index == w.nodes.len && !charge(w,NODE_CHARGE) { return storage_error(w,meter,position); }
        gs_prefix::append(w.nodes,w.node_count,node);
        w.storage_left -= NODE_CHARGE;
        if parent >= 0 {
            let last = w.nodes[parent].last;
            if last < 0 { w.nodes[parent].first = index; }
            else { w.nodes[last].next = index; }
            w.nodes[parent].last = index;
            stack[depth - 1].state = 1;
        }
        if node.kind == OBJECT || node.kind == ARRAY {
            stack[depth] = Frame { node: index };
            depth += 1;
        }
    }
}

fn type_name(kind: i32) -> const u8[:] {
    if kind == OBJECT { return "object"; }
    if kind == ARRAY { return "array"; }
    if kind == STRING { return "string"; }
    if kind == NUMBER { return "number"; }
    if kind == BOOLEAN { return "boolean"; }
    if kind == NULL { return "null"; }
    return "";
}
// Requires a successful parse of source into w. Even after a missing path all
// remaining pointer tokens are checked, so malformed escapes never become FALSE.
fn select_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    if w.node_count == 0 { return error(MISUSE, 0, 0); }
    if pointer.len > limits.document_bytes { return error(work_status(meter), 0, 0); }
    var validated: i64 = 0;
    while validated < pointer.len {
        let valid = goossql::utf8_decode(pointer, validated);
        if valid.status != 0 { return error(TYPE, INVALID_POINTER, validated); }
        if !spend_metered(w, valid.offset - validated, meter, context, Poll) { return error(work_status(meter), 0, validated); }
        validated = valid.offset;
    }
    if pointer.len > 0 && pointer[0] != '/' { return error(TYPE, INVALID_POINTER, 0); }
    var selected: i64 = 0;
    var position: i64 = 0;
    while position < pointer.len {
        if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
        position += 1;
        // Return the previous token's requested storage charge before reuse.
        w.storage_left += w.token_count;
        w.token_count = 0;
        while position < pointer.len && pointer[position] != '/' {
            if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
            let offset = position;
            var c = pointer[position];
            position += 1;
            if c == '~' {
                if position == pointer.len || (pointer[position] != '0' && pointer[position] != '1') {
                    return error(TYPE, INVALID_POINTER, offset);
                }
                if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
                c = if pointer[position] == '0' { '~' } else { '/' };
                position += 1;
            }
            if w.token_count >= limits.decoded_bytes - w.text_count || w.storage_left < 1 {
                return error(work_status(meter), 0, offset);
            }
            if w.token_count == w.token.len && !charge(w,1) { return storage_error(w,meter,offset); }
            gs_prefix::append(w.token,w.token_count,c);
            w.storage_left -= 1;
        }
        if selected < 0 { continue; }
        let node = w.nodes[selected];
        selected = -1;
        if node.kind == OBJECT {
            var child = node.first;
            while child >= 0 {
                if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
                let candidate = w.nodes[child];
                if candidate.name_end - candidate.name_start == w.token_count {
                    var same = true;
                    for i in w.token_count {
                        if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
                        if w.text[candidate.name_start + i] != w.token[i] { same = false; break; }
                    }
                    if same { selected = child; break; }
                }
                child = candidate.next;
            }
        } else if node.kind == ARRAY {
            var index: i64 = 0;
            var numeric = w.token_count > 0 && !(w.token_count > 1 && w.token[0] == '0');
            for c in w.token[..w.token_count] {
                if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
                if !digit(c) || index > (goossql::BIGINT_MAX - 9) / 10 { numeric = false; break; }
                index = index * 10 + c - '0';
            }
            if numeric {
                var child = node.first;
                while child >= 0 && index > 0 {
                    if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
                    child = w.nodes[child].next;
                    index -= 1;
                }
                selected = child;
            }
        }
    }
    if selected < 0 { return JsonResult { is_null: true }; }
    let node = w.nodes[selected];
    return JsonResult { kind: node.kind, start: node.start, end: node.end, node: selected };
}

fn json_valid_metered<Ctx,Poll>(source: const u8[:], w: JsonWorkspace&, limits: JsonLimits, document_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    if document_is_null { return JsonResult { is_null: true }; }
    let parsed = parse_metered(source, w, limits, meter, context, Poll);
    if parsed.status == TYPE && parsed.subcode == INVALID_JSON { return JsonResult {}; }
    if parsed.status != 0 { return parsed; }
    return JsonResult { boolean: true };
}
fn json_query_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits, document_is_null: bool, pointer_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    if document_is_null || pointer_is_null { return JsonResult { is_null: true }; }
    let parsed = parse_metered(source, w, limits, meter, context, Poll);
    if parsed.status != 0 { return parsed; }
    return select_metered(source, pointer, w, limits, meter, context, Poll);
}
fn json_exists_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits, document_is_null: bool, pointer_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    let result = json_query_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, Poll);
    if result.status != 0 { return result; }
    if document_is_null || pointer_is_null { return result; }
    return JsonResult { boolean: !result.is_null };
}
fn json_type_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits, document_is_null: bool, pointer_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    return json_query_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, Poll);
}
fn value_selection_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, kind: i32, limits: JsonLimits, document_is_null: bool, pointer_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    var result = json_query_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, Poll);
    if result.status != 0 || result.is_null { return result; }
    if result.kind == NULL { result.is_null = true; return result; }
    if result.kind != kind { return error(TYPE, JSON_KIND, result.start); }
    return result;
}
// Decoded TEXT is borrowed as w.text[result.start..result.end]; no second copy.
fn json_value_text_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits, document_is_null: bool, pointer_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    var result = value_selection_metered(source, pointer, w, STRING, limits, document_is_null, pointer_is_null, meter, context, Poll);
    if result.status != 0 || result.is_null { return result; }
    result.start = w.nodes[result.node].text_start;
    result.end = w.nodes[result.node].text_end;
    return result;
}
fn json_value_boolean_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits, document_is_null: bool, pointer_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    var result = value_selection_metered(source, pointer, w, BOOLEAN, limits, document_is_null, pointer_is_null, meter, context, Poll);
    if result.status == 0 && !result.is_null { result.boolean = source[result.start] == 't'; }
    return result;
}

// Exact validated number span and coefficient/exponent representation, shared
// with DECIMAL conversion. This is not a DECIMAL or DOUBLE scalar conversion.
fn json_number_token_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits, document_is_null: bool, pointer_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    var result = value_selection_metered(source, pointer, w, NUMBER, limits, document_is_null, pointer_is_null, meter, context, Poll);
    if result.status != 0 || result.is_null { return result; }
    var number = JsonNumber {};
    var position = result.start;
    if source[position] == '-' { number.negative = true; position += 1; }
    var fraction: i64 = 0;
    var after_point = false;
    var trailing: i64 = 0;
    while position < result.end && source[position] != 'e' && source[position] != 'E' {
        if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
        let c = source[position];
        if c == '.' { after_point = true; position += 1; continue; }
        if after_point { fraction += 1; }
        if c != '0' {
            if number.digits == 0 { number.first = position; }
            number.last = position + 1;
            number.digits += trailing + 1;
            trailing = 0;
        } else if number.digits > 0 { trailing += 1; }
        position += 1;
    }
    var exponent: i64 = 0;
    var negative_exponent = false;
    let bound = source.len + 64;
    if position < result.end {
        position += 1;
        if source[position] == '+' || source[position] == '-' {
            negative_exponent = source[position] == '-';
            position += 1;
        }
        while position < result.end {
            if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, position); }
            let d: i64 = source[position] - '0';
            if exponent > (bound - d) / 10 {
                exponent = bound;
                number.exponent_clamped = true;
            } else { exponent = exponent * 10 + d; }
            position += 1;
        }
    }
    if negative_exponent { exponent = -exponent; }
    if number.digits > 0 { number.exponent = exponent - fraction + trailing; }
    else { number.negative = false; number.exponent_clamped = false; }
    result.number = number;
    return result;
}
fn json_value_bigint_metered<Ctx,Poll>(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits, document_is_null: bool, pointer_is_null: bool, meter: gs_work::Meter&, context: Ctx&) -> JsonResult {
    var result = json_number_token_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, Poll);
    if result.status != 0 || result.is_null { return result; }
    let number = result.number;
    if number.digits == 0 { return result; }
    if number.exponent < 0 || number.exponent_clamped || number.digits + number.exponent > 19 {
        return error(RANGE, 0, result.start);
    }
    // Accumulate negative to admit -9223372036854775808 without negating it.
    let minimum = if number.negative { goossql::BIGINT_MIN } else { -goossql::BIGINT_MAX };
    var value: i64 = 0;
    for i in number.first..number.last {
        if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, i); }
        if source[i] == '.' { continue; }
        let d: i64 = source[i] - '0';
        if value < minimum / 10 { return error(RANGE, 0, result.start); }
        value *= 10;
        if value < minimum + d { return error(RANGE, 0, result.start); }
        value -= d;
    }
    for i in number.exponent {
        if !spend_metered(w, 1, meter, context, Poll) { return error(work_status(meter), 0, result.start); }
        if value < minimum / 10 { return error(RANGE, 0, result.start); }
        value *= 10;
    }
    result.integer = if number.negative { value } else { -value };
    return result;
}

fn parse(source: const u8[:], w: JsonWorkspace&, limits: JsonLimits = JsonLimits {}) -> JsonResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return parse_metered(source, w, limits, meter, context, gs_work::uninterrupted);
}
fn select(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits = JsonLimits {}) -> JsonResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return select_metered(source, pointer, w, limits, meter, context, gs_work::uninterrupted);
}
fn json_valid(source: const u8[:], w: JsonWorkspace&, limits: JsonLimits = JsonLimits {}, document_is_null: bool = false) -> JsonResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return json_valid_metered(source, w, limits, document_is_null, meter, context, gs_work::uninterrupted);
}
fn json_query(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits = JsonLimits {}, document_is_null: bool = false, pointer_is_null: bool = false) -> JsonResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return json_query_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, gs_work::uninterrupted);
}
fn json_exists(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits = JsonLimits {}, document_is_null: bool = false, pointer_is_null: bool = false) -> JsonResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return json_exists_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, gs_work::uninterrupted);
}
fn json_type(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits = JsonLimits {}, document_is_null: bool = false, pointer_is_null: bool = false) -> JsonResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return json_type_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, gs_work::uninterrupted);
}
fn json_value_text(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits = JsonLimits {}, document_is_null: bool = false, pointer_is_null: bool = false) -> JsonResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return json_value_text_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, gs_work::uninterrupted);
}
fn json_value_boolean(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits = JsonLimits {}, document_is_null: bool = false, pointer_is_null: bool = false) -> JsonResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return json_value_boolean_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, gs_work::uninterrupted);
}
fn json_number_token(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits = JsonLimits {}, document_is_null: bool = false, pointer_is_null: bool = false) -> JsonResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return json_number_token_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, gs_work::uninterrupted);
}
fn json_value_bigint(source: const u8[:], pointer: const u8[:], w: JsonWorkspace&, limits: JsonLimits = JsonLimits {}, document_is_null: bool = false, pointer_is_null: bool = false) -> JsonResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return json_value_bigint_metered(source, pointer, w, limits, document_is_null, pointer_is_null, meter, context, gs_work::uninterrupted);
}
