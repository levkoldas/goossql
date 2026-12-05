import .expression;
import .literal;
import .hash_table;
import .siphash;
import .bytes;
import .aggregate;
import .error;
namespace gs_binder;

// Constraint propagation and typed register lowering, PDF §§9–11,20,24.
// Lexical lookup follows SQL nearest-scope rules:
// https://www.postgresql.org/docs/current/queries-table-expressions.html
// Lazy branches follow https://www.postgresql.org/docs/current/functions-conditional.html
// No constant evaluation except lexical literals. Each propagation pass costs
// O(reached AST edges + name candidates + parameter spelling comparisons).
// At most nodes+parameters+1 passes, charged against caller work; lowering is
// O(reached AST + emitted instructions + constant bytes), O(plan size) storage.
const NAME: i32 = 1003;
const TYPE: i32 = 1004;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const QUERY: u8 = 0;
const SCHEMA: u8 = 1;
const DEFAULT: u8 = 2;
const IMMUTABLE: u8 = 0;
const STABLE: u8 = 1;
const VOLATILE: u8 = 2;
struct Effects {
    volatility: u8 = IMMUTABLE,
    may_error: bool = false,
    external_effects: bool = false,
    row_dependent: bool = false,
    parameter_dependent: bool = false,
    schema_safe: bool = true
}
// Names/qualifiers are decoded canonical SQL identifiers. depth=0 is local;
// larger depth is farther out. index addresses the VM's flat input column view.
struct ColumnBinding {
    name: const u8[:],
    qualifier: const u8[:] = "",
    depth: i64 = 0,
    index: i64 = 0,
    descriptor: gs_value::Type = gs_value::Type {}
}
// A relational operand retains its AST occurrence and VM input slot. Derived
// signatures participate in the SAME constraint propagation as scalar parents:
// preparing MIN(:x)+1 must infer :x before publishing its input descriptor.
const INPUT_READY: u8 = 0;
const INPUT_SAME: u8 = 1;
const INPUT_SUM: u8 = 2;
const INPUT_AVG: u8 = 3;
const INPUT_COUNT: u8 = 4;
// Constraint-only external symbol. Its metadata may be unresolved while other
// expressions determine parameters; context cannot invent its result type.
// Such a mapping can never pass final validation or produce executable code.
const INPUT_VARIABLE: u8 = 5;
// FULL JOIN USING only: the merged value may widen DECIMAL scale exactly.
// Both original descriptors remain unchanged; ordinary COALESCE stays exact.
const INPUT_JOIN_COALESCE: u8 = 6;
struct NodeColumn {
    node: i64,
    index: i64,
    descriptor: gs_value::Type = gs_value::Type { tag: 0 },
    effects: Effects = Effects { row_dependent: true, schema_safe: false },
    rule: u8 = INPUT_READY,
    argument: i64 = -1,
    alternate: i64 = -1
}
const EMPTY_MAPPINGS: NodeColumn[0] = [];
struct Request {
    node: i64,
    context: gs_value::Type = gs_value::Type { tag: 0 },
    assignment: bool = false
}
struct Options {
    mode: u8 = QUERY,
    work: i64 = 16777216,
    nodes: i64 = 262144,
    instructions: i64 = 1048576,
    constant_bytes: i64 = 16777216,
    nesting: i64 = 256,
    // Runtime supplies its secret; deterministic zero keys are useful in tests.
    hash_key0: u64 = 0,
    hash_key1: u64 = 0
}
struct Diagnostic { status: i32 = 0, node: i64 = -1, start: i64 = 0, end: i64 = 0, work_used: i64 = 0, subcode: u32 = 0, object: u64 = 0 }
struct Parameter {
    name_start: i64 = 0,
    name_end: i64 = 0,
    descriptor: gs_value::Type = gs_value::Type { tag: 0 },
    fallback: gs_value::Type = gs_value::Type { tag: 0 },
    fallback_conflict: bool = false
}
struct Bound {
    descriptor: gs_value::Type = gs_value::Type { tag: 0 },
    column: i64 = -1,
    mapping: i64 = -1,
    unresolved: bool = false,
    parameter: i64 = -1,
    literal_index: i64 = -1,
    function_id: u16 = 0,
    immediate: i64 = 0,
    effects: Effects = Effects {},
    reached: bool = false
}
struct Constant {
    descriptor: gs_value::Type = gs_value::Type {},
    is_null: bool = true,
    integer: i64 = 0,
    real: f64 = 0.0,
    start: i64 = 0,
    end: i64 = 0
}
struct Expression {
    node: i64,
    start: i64,
    end: i64,
    descriptor: gs_value::Type,
    effects: Effects
}
root struct Plan {
    bound_ready: bool = false,
    bound: Bound[>..] = [],
    parameters: Parameter[>..] = [],
    parameter_types: gs_value::Type[>..] = [],
    column_types: gs_value::Type[>..] = [],
    constants: Constant[>..] = [],
    bytes: u8[>..] = [],
    names: u8[>..] = [],
    parameter_control: u8[>..] = [],
    parameter_hashes: u64[>..] = [],
    parameter_payloads: u64[>..] = [],
    instructions: gs_expression::Instruction[>..] = [],
    register_types: gs_value::Type[>..] = [],
    expressions: Expression[>..] = []
}
struct Binder {
    source: const u8[:],
    ast: gs_parser::Ast&,
    plan: Plan&,
    columns: const ColumnBinding[:],
    mappings: const NodeColumn[:] = EMPTY_MAPPINGS,
    literal_values: const gs_value::Value[:],
    options: Options,
    initial: u64,
    reserve: u64 = 0,
    diagnostic: Diagnostic = Diagnostic {},
    changed: bool = false,
    depth: i64 = 0,
    collecting_fallbacks: bool = false,
    cast_defaults_ready: bool = false,
    cast_context: bool = false,
    base: i64 = 0
}
fn unknown() -> gs_value::Type { return gs_value::Type { tag: 0 }; }
fn known(t: gs_value::Type) -> bool { return t.tag != 0; }
fn combine(a: Effects, b: Effects) -> Effects {
    return Effects { volatility: if a.volatility > b.volatility { a.volatility } else { b.volatility },
        may_error: a.may_error || b.may_error, external_effects: a.external_effects || b.external_effects,
        row_dependent: a.row_dependent || b.row_dependent, parameter_dependent: a.parameter_dependent || b.parameter_dependent,
        schema_safe: a.schema_safe && b.schema_safe };
}
fn fail<C,Poll>(b: Binder&, status: i32, id: i64, meter: gs_work::Meter&, poll_context: C&) {
    if b.diagnostic.status != 0 { return; }
    b.diagnostic = Diagnostic { status: if meter.status != 0 { meter.status } else { status }, node: id };
    if id >= 0 && id < b.ast.nodes.len {
        b.diagnostic.start = b.ast.nodes[id].start;
        b.diagnostic.end = b.ast.nodes[id].end;
    }
}
// Admission caps this phase without replacing the caller's cumulative ledger
// or countdown. The excluded allowance is restored exactly once by finished.
fn allowance<C,Poll>(b: Binder&, meter: gs_work::Meter&, poll_context: C&) {
    let maximum = b.options.work as u64;
    if meter.remaining > maximum { b.reserve = meter.remaining - maximum; meter.remaining = maximum; }
    b.initial = meter.remaining;
    if meter.status != 0 { fail(b,meter.status,-1,meter,poll_context,Poll); }
}
fn spend<C,Poll>(b: Binder&, count: i64, id: i64, meter: gs_work::Meter&, poll_context: C&) -> bool {
    if b.diagnostic.status != 0 { return false; }
    if count < 0 || count > 1024 { fail(b,MISUSE,id,meter,poll_context,Poll); return false; }
    if !gs_work::spend(meter,poll_context,count as u64,Poll) {
        fail(b,meter.status,id,meter,poll_context,Poll); return false;
    }
    return true;
}
fn finished<C,Poll>(b: Binder&, meter: gs_work::Meter&, poll_context: C&) -> Diagnostic {
    if meter.status != 0 { fail(b,meter.status,-1,meter,poll_context,Poll); }
    var result = b.diagnostic; result.work_used = (b.initial - meter.remaining) as i64;
    meter.remaining += b.reserve;
    return result;
}
fn child<C,Poll>(b: Binder&, id: i64, ordinal: i64, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    if b.diagnostic.status != 0 { return -1; }
    if id < 0 || id >= b.ast.nodes.len { fail(b,MISUSE,id,meter,poll_context,Poll); return -1; }
    var edge = b.ast.nodes[id].first;
    for i in ordinal {
        if edge < 0 { return -1; }
        if edge >= b.ast.edges.len || !spend(b,1,id,meter,poll_context,Poll) { fail(b,MISUSE,id,meter,poll_context,Poll); return -1; }
        edge = b.ast.edges[edge].next;
    }
    if edge < 0 { return -1; }
    if edge >= b.ast.edges.len { fail(b,MISUSE,id,meter,poll_context,Poll); return -1; }
    let result = b.ast.edges[edge].child;
    if result < 0 || result >= b.ast.nodes.len { fail(b,MISUSE,id,meter,poll_context,Poll); return -1; }
    return result;
}
fn word<C,Poll>(b: Binder&, id: i64, text: const u8[:], meter: gs_work::Meter&, poll_context: C&) -> bool {
    if id < 0 || id >= b.ast.nodes.len { return false; }
    let token = b.ast.tokens[b.ast.nodes[id].token];
    if token.kind != gs_lexer::IDENTIFIER { return false; }
    let matched = gs_literal::word_metered(b.source,token,text,meter,poll_context,Poll);
    if meter.status != 0 { fail(b,meter.status,id,meter,poll_context,Poll); }
    return matched;
}
fn identifier<C,Poll>(b: Binder&, id: i64, canonical: const u8[:], meter: gs_work::Meter&, poll_context: C&) -> bool {
    if id < 0 { return false; }
    let token = b.ast.tokens[b.ast.nodes[id].token];
    let quoted = token.kind == gs_lexer::QUOTED_IDENTIFIER;
    if !quoted && token.kind != gs_lexer::IDENTIFIER { return false; }
    var position = token.start + (if quoted { 1 } else { 0 });
    let end = token.end - (if quoted { 1 } else { 0 });
    var index: i64 = 0;
    while position < end {
        if !spend(b,1,id,meter,poll_context,Poll) { return false; }
        let byte = b.source[position];
        if index >= canonical.len || canonical[index] != (if quoted { byte } else { gs_parser::lower(byte) }) { return false; }
        position += 1;
        if quoted && byte == '"' && position < end && b.source[position] == '"' { position += 1; }
        index += 1;
    }
    return index == canonical.len;
}
fn set_type<C,Poll>(b: Binder&, id: i64, descriptor: gs_value::Type, meter: gs_work::Meter&, poll_context: C&) -> gs_value::Type {
    if !known(descriptor) { return b.plan.bound[id].descriptor; }
    let old = b.plan.bound[id].descriptor;
    if b.collecting_fallbacks { return if known(old) { old } else { descriptor }; }
    if known(old) && !gs_cast::identical(old,descriptor) { fail(b,TYPE,id,meter,poll_context,Poll); return old; }
    if !known(old) { b.plan.bound[id].descriptor = descriptor; b.changed = true; }
    return descriptor;
}
fn comparable(a: gs_value::Type, c: gs_value::Type) -> bool {
    return gs_cast::identical(a,c) || (a.tag == gs_value::DECIMAL && c.tag == gs_value::DECIMAL);
}
fn resolve_name<C,Poll>(b: Binder&, id: i64, meter: gs_work::Meter&, poll_context: C&) -> gs_value::Type {
    var name = id;
    var qualifier: i64 = -1;
    if child(b,id,0,meter,poll_context,Poll) >= 0 { qualifier = child(b,id,0,meter,poll_context,Poll); name = child(b,id,1,meter,poll_context,Poll); }
    var nearest: i64 = 9223372036854775807;
    var selected: i64 = -1;
    var ambiguous = false;
    for i in b.columns.len {
        if !spend(b,1,id,meter,poll_context,Poll) { return unknown(); }
        let candidate = b.columns[i];
        if candidate.depth > nearest || !identifier(b,name,candidate.name,meter,poll_context,Poll) ||
           (qualifier >= 0 && !identifier(b,qualifier,candidate.qualifier,meter,poll_context,Poll)) { continue; }
        if candidate.depth < nearest { nearest = candidate.depth; selected = i; ambiguous = false; }
        else { ambiguous = true; }
    }
    if selected < 0 || ambiguous { fail(b,NAME,id,meter,poll_context,Poll); return unknown(); }
    b.plan.bound[id].column = b.columns[selected].index;
    b.plan.bound[id].effects = Effects { row_dependent: true };
    return b.columns[selected].descriptor;
}
fn literal_integer<C,Poll>(b: Binder&, id: i64, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    if id < 0 || b.ast.nodes[id].kind != gs_parser::LITERAL ||
       b.ast.tokens[b.ast.nodes[id].token].kind != gs_lexer::INTEGER { fail(b,TYPE,id,meter,poll_context,Poll); return -1; }
    let token = b.ast.tokens[b.ast.nodes[id].token];
    let value = gs_literal::integer_metered(b.source[token.start..token.end],false,meter,poll_context,Poll);
    if value.status != 0 { fail(b,if meter.status != 0 { meter.status } else { TYPE },id,meter,poll_context,Poll); return -1; }
    return value.value.integer;
}
fn type_name<C,Poll>(b: Binder&, id: i64, meter: gs_work::Meter&, poll_context: C&) -> gs_value::Type {
    var result = unknown();
    if word(b,id,"boolean",meter,poll_context,Poll) { result = gs_builtin::descriptor(gs_value::BOOLEAN); }
    else if word(b,id,"bigint",meter,poll_context,Poll) { result = gs_builtin::descriptor(gs_value::BIGINT); }
    else if word(b,id,"double",meter,poll_context,Poll) { result = gs_builtin::descriptor(gs_value::DOUBLE); }
    else if word(b,id,"text",meter,poll_context,Poll) { result = gs_builtin::descriptor(gs_value::TEXT); }
    else if word(b,id,"blob",meter,poll_context,Poll) { result = gs_builtin::descriptor(gs_value::BLOB); }
    else if word(b,id,"date",meter,poll_context,Poll) { result = gs_builtin::descriptor(gs_value::DATE); }
    else if word(b,id,"timestamp",meter,poll_context,Poll) { result = gs_builtin::descriptor(gs_value::TIMESTAMP); }
    else if word(b,id,"decimal",meter,poll_context,Poll) {
        let precision = literal_integer(b,child(b,id,0,meter,poll_context,Poll),meter,poll_context,Poll);
        let scale = literal_integer(b,child(b,id,1,meter,poll_context,Poll),meter,poll_context,Poll);
        if precision < 1 || precision > 18 || scale < 0 || scale > precision { fail(b,TYPE,id,meter,poll_context,Poll); }
        else { result = gs_value::Type { tag: gs_value::DECIMAL, precision: precision as u8, scale: scale as u8 }; }
    }
    if !known(result) { fail(b,TYPE,id,meter,poll_context,Poll); }
    return result;
}
fn function_id<C,Poll>(b: Binder&, id: i64, meter: gs_work::Meter&, poll_context: C&) -> u16 {
    let names = "abs sign round decimal_div length octet_length substring position lower upper trim replace concat hex unhex date_add_days date_diff_days timestamp_add_micros timestamp_diff_micros extract current_timestamp like";
    var start: i64 = 0;
    var number: u16 = 1;
    while start < names.len {
        var end = start;
        while end < names.len && names[end] != ' ' {
            if !spend(b,1,id,meter,poll_context,Poll) { return 0; }
            end += 1;
        }
        if identifier(b,id,names[start..end],meter,poll_context,Poll) { return number; }
        number += 1; start = end + 1;
    }
    let json_names = "json_valid json_exists json_type json_query json_value_text json_value_bigint json_value_decimal json_value_double json_value_boolean";
    start = 0; number = 24;
    while start < json_names.len {
        var end = start;
        while end < json_names.len && json_names[end] != ' ' {
            if !spend(b,1,id,meter,poll_context,Poll) { return 0; }
            end += 1;
        }
        if identifier(b,id,json_names[start..end],meter,poll_context,Poll) { return number; }
        number += 1; start = end + 1;
    }
    return 0;
}
struct ParameterKeys { names: const u8[:], parameters: const Parameter[:] }
fn parameter_equal<C,Poll>(keys: const ParameterKeys&, spelling: const u8[:], payload: u64,
                           meter: gs_work::Meter&, poll_context: C&) -> bool {
    let item = keys.parameters[payload as i64];
    return item.name_end - item.name_start == spelling.len &&
        gs_bytes::matches_metered(keys.names,item.name_start,spelling,meter,poll_context,Poll);
}
// Reuse the shared keyed flat directory; its view never lives in the owning
// Plan. Fixed maximum load is 1/2, and full spellings disambiguate collisions.
fn intern_parameter<C,Poll>(b: Binder&, spelling: const u8[:], id: i64, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    if b.plan.parameter_control.len == 0 {
        var occurrences: i64 = 0;
        for node in b.ast.nodes {
            if !spend(b,1,id,meter,poll_context,Poll) { return -1; }
            if node.kind == gs_parser::PARAMETER && occurrences < 4096 { occurrences += 1; }
        }
        var capacity: i64 = 16;
        while capacity < occurrences * 2 { capacity *= 2; }
        for i in capacity {
            if !spend(b,1,id,meter,poll_context,Poll) { return -1; }
            b.plan.parameter_control.push(gs_hash_table::EMPTY);
            b.plan.parameter_hashes.push(0);
            b.plan.parameter_payloads.push(0);
        }
    }
    let hashed = gs_siphash::hash_metered(spelling,b.options.hash_key0,b.options.hash_key1,meter,poll_context,Poll);
    if hashed.status != 0 { fail(b,hashed.status,id,meter,poll_context,Poll); return -1; }
    var directory = gs_hash_table::Directory { control: b.plan.parameter_control,
        hashes: b.plan.parameter_hashes, payloads: b.plan.parameter_payloads, count: b.plan.parameters.len };
    let keys = ParameterKeys { names: b.plan.names, parameters: b.plan.parameters };
    let found = gs_hash_table::insert_metered(directory,hashed.value,spelling,b.plan.parameters.len as u64,
        keys,meter,poll_context,parameter_equal,Poll);
    if found.status != 0 { fail(b,found.status,id,meter,poll_context,Poll); return -1; }
    return if found.found { found.payload as i64 } else { b.plan.parameters.len };
}
fn parameter_slot<C,Poll>(b: Binder&, id: i64, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    if b.plan.bound[id].parameter >= 0 { return b.plan.bound[id].parameter; }
    let token = b.ast.tokens[b.ast.nodes[id].token];
    let spelling = if token.kind == gs_lexer::NAMED { b.source[token.start + 1..token.end] } else { "" };
    if token.kind == gs_lexer::NAMED {
        let existing = intern_parameter(b,spelling,id,meter,poll_context,Poll);
        if existing < 0 { return -1; }
        if existing < b.plan.parameters.len { b.plan.bound[id].parameter = existing; return existing; }
    }
    if b.plan.parameters.len >= 4096 { fail(b,LIMIT,id,meter,poll_context,Poll); return -1; }
    let slot = b.plan.parameters.len;
    let start = b.plan.names.len;
    for byte in spelling {
        if !spend(b,1,id,meter,poll_context,Poll) { return -1; }
        b.plan.names.push(byte);
    }
    b.plan.parameters.push(Parameter { name_start: start, name_end: b.plan.names.len });
    b.plan.bound[id].parameter = slot;
    return slot;
}
recursive fn infer<C,Poll>(b: Binder&, id: i64, context: gs_value::Type, meter: gs_work::Meter&, poll_context: C&) -> gs_value::Type {
    if b.diagnostic.status != 0 { return unknown(); }
    if id < 0 || id >= b.ast.nodes.len { fail(b,MISUSE,id,meter,poll_context,Poll); return unknown(); }
    if !spend(b,1,id,meter,poll_context,Poll) { return unknown(); }
    if b.depth >= b.options.nesting { fail(b,LIMIT,id,meter,poll_context,Poll); return unknown(); }
    b.depth += 1;
    b.plan.bound[id].reached = true;
    let result = infer_inner(b,id,context,meter,poll_context,Poll);
    b.depth -= 1;
    return result;
}
recursive fn pair<C,Poll>(b: Binder&, left: i64, right: i64, context: gs_value::Type, exact: bool, meter: gs_work::Meter&, poll_context: C&) -> gs_value::Type {
    var a = infer(b,left,unknown(),meter,poll_context,Poll);
    var c = infer(b,right,if known(a) { a } else { context },meter,poll_context,Poll);
    if !known(a) && known(c) { a = infer(b,left,c,meter,poll_context,Poll); }
    if !known(c) && known(a) { c = infer(b,right,a,meter,poll_context,Poll); }
    if known(a) && known(c) && !(if exact { gs_cast::identical(a,c) } else { comparable(a,c) }) { fail(b,TYPE,right,meter,poll_context,Poll); }
    return if known(a) { a } else { c };
}
recursive fn infer_mapped<C,Poll>(b: Binder&, id: i64, context: gs_value::Type,
        meter: gs_work::Meter&, poll_context: C&) -> gs_value::Type {
    let mapping = b.mappings[b.plan.bound[id].mapping];
    var result = mapping.descriptor;
    var effects = mapping.effects;
    if mapping.rule != INPUT_READY && mapping.rule != INPUT_VARIABLE {
        let hint = if known(b.plan.bound[id].descriptor) { b.plan.bound[id].descriptor } else { context };
        var argument = unknown();
        if mapping.argument >= 0 {
            var input_hint = hint;
            if mapping.rule == INPUT_COUNT || (mapping.rule == INPUT_AVG && hint.tag != gs_value::DECIMAL) {
                input_hint = unknown();
            } else if mapping.rule == INPUT_SUM && hint.tag != gs_value::BIGINT && hint.tag != gs_value::DECIMAL {
                input_hint = unknown();
            }
            if mapping.rule == INPUT_COUNT && b.ast.nodes[mapping.argument].kind == gs_parser::LITERAL &&
               word(b,mapping.argument,"null",meter,poll_context,Poll) { input_hint = gs_value::Type {}; }
            if mapping.rule == INPUT_JOIN_COALESCE {
                // A DECIMAL result does not uniquely constrain either input:
                // a later shared parameter/set constraint can fix another scale.
                let exact_hint = if known(input_hint) && input_hint.tag != gs_value::DECIMAL { input_hint } else { unknown() };
                argument = infer(b,mapping.argument,exact_hint,meter,poll_context,Poll);
                infer(b,mapping.alternate,exact_hint,meter,poll_context,Poll);
                let other = b.plan.bound[mapping.alternate].descriptor;
                if !known(argument) && known(other) && other.tag != gs_value::DECIMAL {
                    argument = infer(b,mapping.argument,other,meter,poll_context,Poll);
                }
                if !known(other) && known(argument) && argument.tag != gs_value::DECIMAL {
                    infer(b,mapping.alternate,argument,meter,poll_context,Poll);
                }
            } else {
                argument = if mapping.rule == INPUT_SAME && mapping.alternate >= 0 {
                    pair(b,mapping.argument,mapping.alternate,input_hint,true,meter,poll_context,Poll)
                } else { infer(b,mapping.argument,input_hint,meter,poll_context,Poll) };
            }
            effects = combine(effects,b.plan.bound[mapping.argument].effects);
            if mapping.alternate >= 0 { effects = combine(effects,b.plan.bound[mapping.alternate].effects); }
        }
        if mapping.rule == INPUT_SAME { result = argument; }
        else if mapping.rule == INPUT_JOIN_COALESCE {
            let alternate = b.plan.bound[mapping.alternate].descriptor;
            result = unknown();
            if known(argument) && known(alternate) {
                if gs_cast::identical(argument,alternate) { result = argument; }
                else if argument.tag == gs_value::DECIMAL && alternate.tag == gs_value::DECIMAL {
                    let scale = max(argument.scale,alternate.scale);
                    let precision = max(argument.precision - argument.scale,alternate.precision - alternate.scale) as i64 + scale as i64;
                    if precision > 18 { fail(b,TYPE,id,meter,poll_context,Poll); return unknown(); }
                    result = gs_value::Type { tag: gs_value::DECIMAL, precision: precision as u8, scale: scale };
                } else { fail(b,TYPE,id,meter,poll_context,Poll); return unknown(); }
            }
        }
        else if mapping.rule == INPUT_COUNT { result = gs_value::Type {}; effects.may_error = true; }
        else if known(argument) {
            let initialized = gs_aggregate::initialize(if mapping.rule == INPUT_SUM { gs_aggregate::SUM } else { gs_aggregate::AVG },argument);
            if initialized.status != 0 { fail(b,initialized.status,id,meter,poll_context,Poll); return unknown(); }
            result = gs_aggregate::result_type(initialized.state); effects.may_error = true;
        }
    }
    // Fixed-result host calls receive separate argument requests with their
    // registered signature contexts. Their reached children still carry the
    // volatility/error/parameter effects; no callback runs during preparation.
    var edge = b.ast.nodes[id].first;
    while edge >= 0 && b.diagnostic.status == 0 {
        if !spend(b,1,id,meter,poll_context,Poll) { return unknown(); }
        let child_id = b.ast.edges[edge].child;
        if b.plan.bound[child_id].reached { effects = combine(effects,b.plan.bound[child_id].effects); }
        edge = b.ast.edges[edge].next;
    }
    let old = b.plan.bound[id].effects;
    if old.volatility != effects.volatility || old.may_error != effects.may_error ||
       old.external_effects != effects.external_effects || old.row_dependent != effects.row_dependent ||
       old.parameter_dependent != effects.parameter_dependent || old.schema_safe != effects.schema_safe { b.changed = true; }
    b.plan.bound[id].effects = effects;
    result = set_type(b,id,result,meter,poll_context,Poll);
    if known(result) && !b.collecting_fallbacks { add_column(b,mapping.index,result,meter,poll_context,Poll); }
    return result;
}
recursive fn infer_inner<C,Poll>(b: Binder&, id: i64, context: gs_value::Type, meter: gs_work::Meter&, poll_context: C&) -> gs_value::Type {
    let node = b.ast.nodes[id];
    var result = unknown();
    var effects = Effects {};
    if b.plan.bound[id].mapping >= 0 { return infer_mapped(b,id,context,meter,poll_context,Poll); }
    if b.plan.bound[id].column >= 0 { return set_type(b,id,b.plan.bound[id].descriptor,meter,poll_context,Poll); }
    if node.kind == gs_parser::LITERAL {
        if word(b,id,"null",meter,poll_context,Poll) { result = if known(b.plan.bound[id].descriptor) { b.plan.bound[id].descriptor } else { context }; }
        else if known(b.plan.bound[id].descriptor) { result = b.plan.bound[id].descriptor; }
        else {
            let token_kind = b.ast.tokens[node.token].kind;
            if token_kind == gs_lexer::STRING { result = gs_builtin::descriptor(gs_value::TEXT); }
            else if token_kind == gs_lexer::BLOB { result = gs_builtin::descriptor(gs_value::BLOB); }
            else {
                let decoded = gs_literal::decode_metered(b.source,b.ast,id,b.plan.bytes,null,false,meter,poll_context,Poll);
                if decoded.status != 0 { fail(b,decoded.status,id,meter,poll_context,Poll); }
                result = decoded.value.descriptor;
            }
        }
    } else if node.kind == gs_parser::PARAMETER {
        let slot = b.plan.bound[id].parameter;
        if slot < 0 { fail(b,MISUSE,id,meter,poll_context,Poll); return unknown(); }
        let prior = b.plan.parameters[slot].descriptor;
        if b.collecting_fallbacks {
            // CAST hints cannot overwrite an independently determined input.
            if !known(prior) && known(context) {
                let hint = b.plan.parameters[slot].fallback;
                if !known(hint) { b.plan.parameters[slot].fallback = context; }
                else if !gs_cast::identical(hint,context) { b.plan.parameters[slot].fallback_conflict = true; }
            }
            result = if known(prior) { prior } else { context };
        } else if b.cast_context && !known(prior) {
            result = unknown();
        } else {
            if known(context) && known(prior) && !gs_cast::identical(prior,context) { fail(b,TYPE,id,meter,poll_context,Poll); }
            result = if known(prior) { prior } else { context };
            if known(result) && !known(prior) { b.plan.parameters[slot].descriptor = result; b.changed = true; }
        }
        effects = Effects { parameter_dependent: true, schema_safe: false };
    } else if node.kind == gs_parser::NAME {
        if word(b,id,"current_timestamp",meter,poll_context,Poll) && child(b,id,0,meter,poll_context,Poll) < 0 {
            result = gs_builtin::descriptor(gs_value::TIMESTAMP);
            b.plan.bound[id].function_id = gs_expression::FN_CURRENT_TIMESTAMP;
            effects = Effects { volatility: STABLE, schema_safe: false };
        } else { result = resolve_name(b,id,meter,poll_context,Poll); effects = b.plan.bound[id].effects; }
    } else if node.kind == gs_parser::CAST_EXPR {
        result = type_name(b,child(b,id,1,meter,poll_context,Poll),meter,poll_context,Poll);
        // CAST is a partial value operation: every typed NULL casts to every
        // supported target. Unsupported non-NULL pairs fail during execution.
        let source_type = infer(b,child(b,id,0,meter,poll_context,Poll),unknown(),meter,poll_context,Poll);
        // Compiler-generated conversions are not declarations of input types.
        // Only source CASTs contribute defaults; all casts still type NULLs.
        if !known(source_type) && ((b.collecting_fallbacks && node.value >= 0) || b.cast_defaults_ready) {
            let previous = b.cast_context; b.cast_context = true;
            infer(b,child(b,id,0,meter,poll_context,Poll),result,meter,poll_context,Poll);
            b.cast_context = previous;
        }
        effects.may_error = true;
    } else if node.kind == gs_parser::UNARY {
        let operand = child(b,id,0,meter,poll_context,Poll);
        if b.diagnostic.status != 0 { return unknown(); }
        let token = b.ast.tokens[node.token];
        if token.kind == '-' && b.ast.nodes[operand].kind == gs_parser::LITERAL &&
           b.ast.tokens[b.ast.nodes[operand].token].kind == gs_lexer::INTEGER {
            if known(b.plan.bound[id].descriptor) { result = b.plan.bound[id].descriptor; }
            else {
                let decoded = gs_literal::decode_metered(b.source,b.ast,operand,b.plan.bytes,null,true,meter,poll_context,Poll);
                if decoded.status != 0 { fail(b,decoded.status,id,meter,poll_context,Poll); }
                result = decoded.value.descriptor;
                b.plan.bound[id].immediate = 1;
            }
        } else {
            result = infer(b,operand,if word(b,id,"not",meter,poll_context,Poll) { gs_expression::boolean_type() } else { context },meter,poll_context,Poll);
            if word(b,id,"not",meter,poll_context,Poll) { if known(result) && result.tag != gs_value::BOOLEAN { fail(b,TYPE,id,meter,poll_context,Poll); } }
            else if token.kind != '(' && known(result) && !gs_expression::numeric(result.tag) { fail(b,TYPE,id,meter,poll_context,Poll); }
            effects.may_error = token.kind == '-';
        }
    } else if node.kind == gs_parser::BINARY { result = infer_binary(b,id,context,meter,poll_context,Poll); effects = b.plan.bound[id].effects; }
    else if node.kind == gs_parser::CALL { result = infer_call(b,id,context,meter,poll_context,Poll); effects = b.plan.bound[id].effects; }
    else if node.kind == gs_parser::CASE_EXPR { result = infer_case(b,id,context,meter,poll_context,Poll); }
    else { fail(b,TYPE,id,meter,poll_context,Poll); }
    if b.diagnostic.status != 0 { return unknown(); }
    var edge = node.first;
    while edge >= 0 && b.diagnostic.status == 0 {
        if !spend(b,1,id,meter,poll_context,Poll) { break; }
        let item = b.ast.edges[edge].child;
        effects = combine(effects,b.plan.bound[item].effects);
        edge = b.ast.edges[edge].next;
    }
    b.plan.bound[id].effects = effects;
    return set_type(b,id,result,meter,poll_context,Poll);
}
recursive fn infer_binary<C,Poll>(b: Binder&, id: i64, context: gs_value::Type, meter: gs_work::Meter&, poll_context: C&) -> gs_value::Type {
    let a = child(b,id,0,meter,poll_context,Poll);
    let c = child(b,id,1,meter,poll_context,Poll);
    let d = child(b,id,2,meter,poll_context,Poll);
    if b.diagnostic.status != 0 { return unknown(); }
    if a < 0 || c < 0 { fail(b,MISUSE,id,meter,poll_context,Poll); return unknown(); }
    let token = b.ast.tokens[b.ast.nodes[id].token];
    let boolean = gs_expression::boolean_type();
    var result = boolean;
    if word(b,id,"and",meter,poll_context,Poll) || word(b,id,"or",meter,poll_context,Poll) {
        let at = infer(b,a,boolean,meter,poll_context,Poll);
        let ct = infer(b,c,boolean,meter,poll_context,Poll);
        if (known(at) && at.tag != gs_value::BOOLEAN) || (known(ct) && ct.tag != gs_value::BOOLEAN) { fail(b,TYPE,id,meter,poll_context,Poll); }
    } else if word(b,id,"is",meter,poll_context,Poll) && b.ast.nodes[id].flags < 2 && word(b,c,"null",meter,poll_context,Poll) {
        infer(b,a,unknown(),meter,poll_context,Poll);
    } else if word(b,id,"between",meter,poll_context,Poll) {
        let common = pair(b,a,c,unknown(),false,meter,poll_context,Poll);
        let dt = infer(b,d,common,meter,poll_context,Poll);
        if known(common) && known(dt) && !comparable(common,dt) { fail(b,TYPE,d,meter,poll_context,Poll); }
        if !known(common) && known(dt) { pair(b,a,c,dt,false,meter,poll_context,Poll); }
    } else if word(b,id,"in",meter,poll_context,Poll) {
        if b.ast.nodes[c].kind != gs_parser::LIST { fail(b,TYPE,id,meter,poll_context,Poll); return boolean; }
        var common = infer(b,a,unknown(),meter,poll_context,Poll);
        var edge = b.ast.nodes[c].first;
        while edge >= 0 && b.diagnostic.status == 0 {
            if !spend(b,1,id,meter,poll_context,Poll) { break; }
            let candidate = b.ast.edges[edge].child;
            let ct = infer(b,candidate,common,meter,poll_context,Poll);
            if !known(common) && known(ct) { common = ct; infer(b,a,common,meter,poll_context,Poll); }
            if known(common) && known(ct) && !comparable(common,ct) { fail(b,TYPE,candidate,meter,poll_context,Poll); }
            b.plan.bound[c].effects = combine(b.plan.bound[c].effects,b.plan.bound[candidate].effects);
            edge = b.ast.edges[edge].next;
        }
        edge = b.ast.nodes[c].first;
        while edge >= 0 && b.diagnostic.status == 0 { if !spend(b,1,id,meter,poll_context,Poll) { break; } infer(b,b.ast.edges[edge].child,common,meter,poll_context,Poll); edge = b.ast.edges[edge].next; }
    } else if word(b,id,"like",meter,poll_context,Poll) || token.kind == gs_lexer::CONCAT {
        let text = gs_builtin::descriptor(gs_value::TEXT);
        let at = infer(b,a,text,meter,poll_context,Poll);
        let ct = infer(b,c,text,meter,poll_context,Poll);
        if (known(at) && !gs_cast::identical(at,text)) || (known(ct) && !gs_cast::identical(ct,text)) { fail(b,TYPE,id,meter,poll_context,Poll); }
        if d >= 0 {
            let dt = infer(b,d,text,meter,poll_context,Poll);
            if known(dt) && !gs_cast::identical(dt,text) { fail(b,TYPE,d,meter,poll_context,Poll); }
            if b.plan.bound[d].effects.row_dependent || b.plan.bound[d].effects.volatility > STABLE { fail(b,TYPE,d,meter,poll_context,Poll); }
        }
        result = if token.kind == gs_lexer::CONCAT { text } else { boolean };
        b.plan.bound[id].effects.may_error = true;
    } else {
        let arithmetic = token.kind == '+' || token.kind == '-' || token.kind == '*' || token.kind == '/' || token.kind == '%';
        let common = pair(b,a,c,if arithmetic { context } else { unknown() },false,meter,poll_context,Poll);
        if b.diagnostic.status != 0 { return unknown(); }
        if arithmetic {
            result = common;
            b.plan.bound[id].effects.may_error = true;
            if known(common) && !gs_expression::numeric(common.tag) { fail(b,TYPE,id,meter,poll_context,Poll); }
            let at = b.plan.bound[a].descriptor;
            let ct = b.plan.bound[c].descriptor;
            if at.tag == gs_value::DECIMAL && ct.tag == gs_value::DECIMAL {
                if token.kind == '/' || token.kind == '%' {
                    fail(b,gs_expression::UNSUPPORTED,id,meter,poll_context,Poll);
                    if token.kind == '/' && b.diagnostic.status == gs_expression::UNSUPPORTED {
                        b.diagnostic.subcode = gs_error::DECIMAL_DIVISION;
                    }
                    return unknown();
                }
                let scale: i64 = if token.kind == '*' { at.scale as i64 + ct.scale as i64 } else { if at.scale > ct.scale { at.scale } else { ct.scale } };
                let ai: i64 = at.precision - at.scale;
                let ci: i64 = ct.precision - ct.scale;
                let precision = if token.kind == '*' { at.precision as i64 + ct.precision as i64 }
                    else { (if ai > ci { ai } else { ci }) + scale + 1 };
                if scale > 18 { fail(b,TYPE,id,meter,poll_context,Poll); }
                else { result = gs_value::Type { tag: gs_value::DECIMAL, precision: (if precision > 18 { 18 } else { precision }) as u8, scale: scale as u8 }; }
            }
        }
    }
    return result;
}
recursive fn infer_case<C,Poll>(b: Binder&, id: i64, context: gs_value::Type, meter: gs_work::Meter&, poll_context: C&) -> gs_value::Type {
    var edge = b.ast.nodes[id].first;
    var operand: i64 = -1;
    if b.ast.nodes[b.ast.edges[edge].child].kind != gs_parser::WHEN_EXPR { operand = b.ast.edges[edge].child; edge = b.ast.edges[edge].next; }
    var common = b.plan.bound[id].descriptor;
    var operand_type = if operand >= 0 { infer(b,operand,unknown(),meter,poll_context,Poll) } else { gs_expression::boolean_type() };
    let first_edge = edge;
    while edge >= 0 && b.diagnostic.status == 0 {
        if !spend(b,1,id,meter,poll_context,Poll) { break; }
        let branch = b.ast.edges[edge].child;
        let otherwise = b.ast.nodes[branch].flags == 1;
        var condition: i64 = -1;
        if !otherwise {
            condition = child(b,branch,0,meter,poll_context,Poll);
            let ct = infer(b,condition,operand_type,meter,poll_context,Poll);
            if b.diagnostic.status != 0 { return unknown(); }
            if operand < 0 && known(ct) && ct.tag != gs_value::BOOLEAN { fail(b,TYPE,condition,meter,poll_context,Poll); }
            if operand >= 0 {
                if !known(operand_type) && known(ct) { operand_type = infer(b,operand,ct,meter,poll_context,Poll); }
                if known(operand_type) && known(ct) && !comparable(operand_type,ct) { fail(b,TYPE,condition,meter,poll_context,Poll); }
            }
        }
        let value = child(b,branch,if otherwise { 0 } else { 1 },meter,poll_context,Poll);
        let vt = infer(b,value,common,meter,poll_context,Poll);
        if b.diagnostic.status != 0 { return unknown(); }
        if !known(common) { common = vt; }
        else if known(vt) && !gs_cast::identical(common,vt) { fail(b,TYPE,value,meter,poll_context,Poll); }
        b.plan.bound[branch].effects = b.plan.bound[value].effects;
        if !otherwise { b.plan.bound[branch].effects = combine(b.plan.bound[branch].effects,b.plan.bound[condition].effects); }
        edge = b.ast.edges[edge].next;
    }
    if !known(common) { common = context; }
    edge = first_edge;
    while edge >= 0 && b.diagnostic.status == 0 {
        if !spend(b,1,id,meter,poll_context,Poll) { break; }
        let branch = b.ast.edges[edge].child;
        infer(b,child(b,branch,if b.ast.nodes[branch].flags == 1 { 0 } else { 1 },meter,poll_context,Poll),common,meter,poll_context,Poll);
        edge = b.ast.edges[edge].next;
    }
    return common;
}
recursive fn infer_call<C,Poll>(b: Binder&, id: i64, context: gs_value::Type, meter: gs_work::Meter&, poll_context: C&) -> gs_value::Type {
    let name = child(b,id,0,meter,poll_context,Poll);
    if b.ast.nodes[id].flags != 0 { fail(b,TYPE,id,meter,poll_context,Poll); return unknown(); }
    var count: i64 = 0;
    var edge = b.ast.edges[b.ast.nodes[id].first].next;
    while edge >= 0 {
        if !spend(b,1,id,meter,poll_context,Poll) { return unknown(); }
        count += 1; edge = b.ast.edges[edge].next;
    }
    let a = child(b,id,1,meter,poll_context,Poll);
    let c = child(b,id,2,meter,poll_context,Poll);
    let d = child(b,id,3,meter,poll_context,Poll);
    if b.diagnostic.status != 0 { return unknown(); }
    if identifier(b,name,"coalesce",meter,poll_context,Poll) {
        if count < 2 { fail(b,TYPE,id,meter,poll_context,Poll); return unknown(); }
        var result = b.plan.bound[id].descriptor;
        edge = b.ast.edges[b.ast.nodes[id].first].next;
        while edge >= 0 && b.diagnostic.status == 0 {
            if !spend(b,1,id,meter,poll_context,Poll) { break; }
            let item = b.ast.edges[edge].child;
            let descriptor = infer(b,item,result,meter,poll_context,Poll);
            if !known(result) { result = descriptor; }
            else if known(descriptor) && !gs_cast::identical(result,descriptor) { fail(b,TYPE,item,meter,poll_context,Poll); }
            edge = b.ast.edges[edge].next;
        }
        if !known(result) { result = context; }
        edge = b.ast.edges[b.ast.nodes[id].first].next;
        while edge >= 0 && b.diagnostic.status == 0 { if !spend(b,1,id,meter,poll_context,Poll) { break; } infer(b,b.ast.edges[edge].child,result,meter,poll_context,Poll); edge = b.ast.edges[edge].next; }
        return result;
    }
    if identifier(b,name,"nullif",meter,poll_context,Poll) {
        if count != 2 { fail(b,TYPE,id,meter,poll_context,Poll); return unknown(); }
        return pair(b,a,c,context,false,meter,poll_context,Poll);
    }
    let function = function_id(b,name,meter,poll_context,Poll);
    if function == 0 { fail(b,NAME,name,meter,poll_context,Poll); return unknown(); }
    b.plan.bound[id].function_id = function;
    var op = gs_expression::Instruction { opcode: gs_expression::CALL, function_id: function };
    var at = unknown();
    var ct = unknown();
    var dt = unknown();
    var expected_count: i64 = 1;
    var result = gs_value::Type {};
    var input_context = unknown();
    if function == gs_expression::FN_CURRENT_TIMESTAMP { expected_count = 0; }
    else if function == gs_expression::FN_JSON_VALUE_DECIMAL { expected_count = 4; }
    else if function == gs_expression::FN_DECIMAL_DIV || function == gs_expression::FN_REPLACE { expected_count = 3; }
    else if function == gs_expression::FN_SUBSTRING || function == gs_expression::FN_LIKE { expected_count = if count == 3 { 3 } else { 2 }; }
    else if function == gs_expression::FN_ROUND || function == gs_expression::FN_POSITION ||
            function == gs_expression::FN_CONCAT || function == gs_expression::FN_EXTRACT ||
            (function >= gs_expression::FN_DATE_ADD_DAYS && function <= gs_expression::FN_TIMESTAMP_DIFF_MICROS) ||
            (function >= gs_expression::FN_JSON_EXISTS && function <= gs_expression::FN_JSON_VALUE_BOOLEAN) { expected_count = 2; }
    if count != expected_count { fail(b,TYPE,id,meter,poll_context,Poll); return unknown(); }
    if function == gs_expression::FN_CURRENT_TIMESTAMP {
        expected_count = 0; result = gs_builtin::descriptor(gs_value::TIMESTAMP);
        b.plan.bound[id].effects = Effects { volatility: STABLE, schema_safe: false };
    } else {
        b.plan.bound[id].effects.may_error = true;
        if function >= gs_expression::FN_JSON_VALID {
            input_context = gs_builtin::descriptor(gs_value::TEXT);
            expected_count = if function == gs_expression::FN_JSON_VALID { 1 } else if function == gs_expression::FN_JSON_VALUE_DECIMAL { 4 } else { 2 };
            result = gs_builtin::descriptor(if function == gs_expression::FN_JSON_VALID || function == gs_expression::FN_JSON_EXISTS ||
                function == gs_expression::FN_JSON_VALUE_BOOLEAN { gs_value::BOOLEAN }
                else if function == gs_expression::FN_JSON_VALUE_BIGINT { gs_value::BIGINT }
                else if function == gs_expression::FN_JSON_VALUE_DOUBLE { gs_value::DOUBLE } else { gs_value::TEXT });
            if function == gs_expression::FN_JSON_VALUE_DECIMAL {
                let precision = literal_integer(b,d,meter,poll_context,Poll);
                let scale = literal_integer(b,child(b,id,4,meter,poll_context,Poll),meter,poll_context,Poll);
                if precision < 1 || precision > 18 || scale < 0 || scale > precision { fail(b,TYPE,id,meter,poll_context,Poll); }
                else { result = gs_value::Type { tag: gs_value::DECIMAL, precision: precision as u8, scale: scale as u8 }; }
            }
        } else if function >= gs_expression::FN_LOWER && function <= gs_expression::FN_CONCAT {
            input_context = gs_builtin::descriptor(gs_value::TEXT);
            result = input_context;
            expected_count = if function == gs_expression::FN_REPLACE { 3 } else if function == gs_expression::FN_CONCAT { 2 } else { 1 };
        } else if function == gs_expression::FN_HEX || function == gs_expression::FN_UNHEX {
            input_context = gs_builtin::descriptor(if function == gs_expression::FN_HEX { gs_value::BLOB } else { gs_value::TEXT });
            result = gs_builtin::descriptor(if function == gs_expression::FN_HEX { gs_value::TEXT } else { gs_value::BLOB });
        } else if function >= gs_expression::FN_DATE_ADD_DAYS && function <= gs_expression::FN_TIMESTAMP_DIFF_MICROS {
            expected_count = 2;
            input_context = gs_builtin::descriptor(if function <= gs_expression::FN_DATE_DIFF_DAYS { gs_value::DATE } else { gs_value::TIMESTAMP });
            result = if function == gs_expression::FN_DATE_ADD_DAYS || function == gs_expression::FN_TIMESTAMP_ADD_MICROS { input_context } else { gs_value::Type {} };
        } else if function == gs_expression::FN_ROUND || function == gs_expression::FN_DECIMAL_DIV {
            expected_count = if function == gs_expression::FN_ROUND { 2 } else { 3 };
            let scale = literal_integer(b,if function == gs_expression::FN_ROUND { c } else { d },meter,poll_context,Poll);
            if scale < 0 || scale > 18 { fail(b,TYPE,id,meter,poll_context,Poll); }
            op.immediate = scale;
            result = gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: (if scale >= 0 && scale <= 18 { scale } else { 0 }) as u8 };
        } else if function == gs_expression::FN_SUBSTRING { expected_count = if count == 3 { 3 } else { 2 }; }
        else if function == gs_expression::FN_POSITION { expected_count = 2; }
        else if function == gs_expression::FN_EXTRACT { expected_count = 2; }
        else if function == gs_expression::FN_LIKE {
            expected_count = if count == 3 { 3 } else { 2 };
            input_context = gs_builtin::descriptor(gs_value::TEXT); result = gs_expression::boolean_type();
            op.immediate = if count == 3 { 1 } else { 0 };
        } else if function == gs_expression::FN_ABS { input_context = context; }
        if function == gs_expression::FN_EXTRACT {
            let fields: const u8[:][7] = ["year","month","day","hour","minute","second","microsecond"];
            for i in fields.len { if identifier(b,a,fields[i],meter,poll_context,Poll) { op.immediate = i + 1; } }
            if op.immediate == 0 { fail(b,TYPE,a,meter,poll_context,Poll); }
            at = infer(b,c,unknown(),meter,poll_context,Poll);
        } else {
            at = infer(b,a,input_context,meter,poll_context,Poll);
            if function == gs_expression::FN_ABS || function == gs_expression::FN_SUBSTRING { result = at; }
            if count >= 2 && function != gs_expression::FN_ROUND {
                var second_context = at;
                if function == gs_expression::FN_SUBSTRING || function == gs_expression::FN_DATE_ADD_DAYS ||
                   function == gs_expression::FN_TIMESTAMP_ADD_MICROS { second_context = gs_value::Type {}; }
                ct = infer(b,c,second_context,meter,poll_context,Poll);
                if !known(at) && known(ct) && (function == gs_expression::FN_POSITION || function == gs_expression::FN_DECIMAL_DIV) { at = infer(b,a,ct,meter,poll_context,Poll); }
            }
            if count >= 3 && (function == gs_expression::FN_SUBSTRING || function == gs_expression::FN_REPLACE || function == gs_expression::FN_LIKE) {
                dt = infer(b,d,if function == gs_expression::FN_SUBSTRING { gs_value::Type {} } else { at },meter,poll_context,Poll);
                if b.diagnostic.status != 0 { return unknown(); }
                op.c = 0;
                if function == gs_expression::FN_LIKE && (b.plan.bound[d].effects.row_dependent ||
                    b.plan.bound[d].effects.volatility > STABLE) { fail(b,TYPE,d,meter,poll_context,Poll); }
            }
        }
    }
    if count != expected_count { fail(b,TYPE,id,meter,poll_context,Poll); }
    b.plan.bound[id].immediate = op.immediate;
    op.descriptor = result;
    if known(at) && (gs_expression::arguments(op) < 2 || known(ct)) && (gs_expression::arguments(op) < 3 || known(dt)) {
        let status = gs_expression::call_type(op,at,ct,dt);
        if status != 0 { fail(b,status,id,meter,poll_context,Poll); }
    } else if function == gs_expression::FN_CURRENT_TIMESTAMP {
        let status = gs_expression::call_type(op,at,ct,dt);
        if status != 0 { fail(b,status,id,meter,poll_context,Poll); }
    }
    return result;
}
fn add_column<C,Poll>(b: Binder&, index: i64, descriptor: gs_value::Type, meter: gs_work::Meter&, poll_context: C&) {
    if index < 0 || index >= b.options.nodes || (known(descriptor) && !gs_value::valid_type(descriptor)) { fail(b,MISUSE,-1,meter,poll_context,Poll); return; }
    while b.plan.column_types.len <= index {
        if !spend(b,1,-1,meter,poll_context,Poll) { return; }
        b.plan.column_types.push(unknown());
    }
    let prior = b.plan.column_types[index];
    if known(prior) && known(descriptor) && !gs_cast::identical(prior,descriptor) { fail(b,TYPE,-1,meter,poll_context,Poll); }
    if known(descriptor) { b.plan.column_types[index] = descriptor; }
}
// Solve concrete constraints before considering any CAST defaults. Collecting
// hints does not publish transient node/column types or choose the first hint.
fn propagate<C,Poll>(b: Binder&, requests: const Request[:], meter: gs_work::Meter&, poll_context: C&) {
    var pass: i64 = 0;
    loop {
        b.changed = false;
        for request in requests {
            if !spend(b,1,request.node,meter,poll_context,Poll) { break; }
            if known(request.context) && !gs_value::valid_type(request.context) { fail(b,TYPE,request.node,meter,poll_context,Poll); break; }
            infer(b,request.node,request.context,meter,poll_context,Poll);
        }
        if b.diagnostic.status != 0 || !b.changed { return; }
        pass += 1;
        if pass > b.ast.nodes.len + b.plan.parameters.len { fail(b,LIMIT,-1,meter,poll_context,Poll); return; }
    }
}
// Metadata discovery must not turn a CAST default into a hard overload choice
// before the caller has supplied every relational occurrence.
fn constrain_hard_metered<C,Poll>(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:], columns: const ColumnBinding[:],
        mappings: const NodeColumn[:], plan: Plan&, options: Options, meter: gs_work::Meter&, poll_context: C&) -> Diagnostic {
    return constrain_phase_metered(source,ast,requests,columns,mappings,plan,options,false,meter,poll_context,Poll);
}
fn constrain_metered<C,Poll>(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:], columns: const ColumnBinding[:],
        mappings: const NodeColumn[:], plan: Plan&, options: Options, meter: gs_work::Meter&, poll_context: C&) -> Diagnostic {
    return constrain_phase_metered(source,ast,requests,columns,mappings,plan,options,true,meter,poll_context,Poll);
}

// Bind all requested expressions in one preparation; lexical parameter slots are
// interned across the complete AST before any expression is visited.
fn constrain_phase_metered<C,Poll>(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:], columns: const ColumnBinding[:],
        mappings: const NodeColumn[:], plan: Plan&, options: Options, cast_defaults: bool, meter: gs_work::Meter&, poll_context: C&) -> Diagnostic {
    plan.bound_ready = false;
    plan.bound.clear(); plan.parameters.clear(); plan.parameter_types.clear(); plan.column_types.clear();
    plan.constants.clear(); plan.bytes.clear(); plan.names.clear();
    plan.parameter_control.clear(); plan.parameter_hashes.clear(); plan.parameter_payloads.clear();
    plan.instructions.clear(); plan.register_types.clear(); plan.expressions.clear();
    let no_literals: gs_value::Value[0] = [];
    var b = Binder { source: source, ast: ast, plan: plan, columns: columns, mappings: mappings,
        literal_values: no_literals, options: options, initial: 0 };
    if options.mode > DEFAULT || options.work < 0 || options.nodes < 1 || options.nodes > 262144 ||
       options.instructions < 1 || options.constant_bytes < 0 || options.constant_bytes > 16777216 ||
       options.nesting < 1 || options.nesting > 256 || ast.nodes.len > options.nodes { return Diagnostic { status: MISUSE }; }
    allowance(b,meter,poll_context,Poll);
    for node in ast.nodes {
        if !spend(b,1,-1,meter,poll_context,Poll) { return finished(b,meter,poll_context,Poll); }
        plan.bound.push(Bound {});
    }
    for i in ast.nodes.len {
        if !spend(b,1,i,meter,poll_context,Poll) { return finished(b,meter,poll_context,Poll); }
        if ast.nodes[i].kind == gs_parser::PARAMETER { parameter_slot(b,i,meter,poll_context,Poll); }
    }
    for column in columns {
        if !spend(b,1,-1,meter,poll_context,Poll) { break; }
        if column.depth < 0 || !gs_value::valid_type(column.descriptor) { fail(b,MISUSE,-1,meter,poll_context,Poll); }
        add_column(b,column.index,column.descriptor,meter,poll_context,Poll);
    }
    for ordinal in mappings.len {
        let mapping = mappings[ordinal];
        if !spend(b,1,mapping.node,meter,poll_context,Poll) { break; }
        if mapping.node < 0 || mapping.node >= ast.nodes.len || mapping.effects.volatility > VOLATILE ||
           mapping.rule > INPUT_JOIN_COALESCE || (mapping.rule == INPUT_READY && !gs_value::valid_type(mapping.descriptor)) ||
           (mapping.rule != INPUT_READY && mapping.rule != INPUT_COUNT && mapping.rule != INPUT_VARIABLE && mapping.argument < 0) ||
           mapping.argument >= ast.nodes.len || mapping.alternate >= ast.nodes.len ||
           mapping.argument < -1 || mapping.alternate < -1 ||
           (mapping.alternate >= 0 && ((mapping.rule != INPUT_SAME && mapping.rule != INPUT_JOIN_COALESCE) || mapping.argument < 0)) ||
           (mapping.rule == INPUT_JOIN_COALESCE && mapping.alternate < 0) {
            fail(b,MISUSE,mapping.node,meter,poll_context,Poll); break;
        }
        if plan.bound[mapping.node].column >= 0 { fail(b,MISUSE,mapping.node,meter,poll_context,Poll); break; }
        add_column(b,mapping.index,mapping.descriptor,meter,poll_context,Poll);
        plan.bound[mapping.node] = Bound { descriptor: mapping.descriptor, column: mapping.index,
            mapping: ordinal, unresolved: mapping.rule == INPUT_VARIABLE, effects: mapping.effects };
    }
    propagate(b,requests,meter,poll_context,Poll);
    if b.diagnostic.status != 0 || !cast_defaults { return finished(b,meter,poll_context,Poll); }
    b.collecting_fallbacks = true;
    for request in requests {
        if !spend(b,1,request.node,meter,poll_context,Poll) { break; }
        infer(b,request.node,request.context,meter,poll_context,Poll);
    }
    b.collecting_fallbacks = false;
    for slot in plan.parameters.len {
        if !spend(b,1,-1,meter,poll_context,Poll) { break; }
        if known(plan.parameters[slot].descriptor) { continue; }
        // Partial relational discovery may reveal a concrete context later.
        // Keep ambiguous defaults unresolved until final bound validation.
        if plan.parameters[slot].fallback_conflict { continue; }
        plan.parameters[slot].descriptor = plan.parameters[slot].fallback;
    }
    if b.diagnostic.status == 0 {
        b.cast_defaults_ready = true;
        propagate(b,requests,meter,poll_context,Poll);
    }
    return finished(b,meter,poll_context,Poll);
}
// Separate propagation from the final complete-type check, as variable SQL
// parameter analysis does in PostgreSQL's parse_param.c:
// https://github.com/postgres/postgres/blob/master/src/backend/parser/parse_param.c
// This reuses the fixed-point algorithm above; validation is O(nodes+parameters
// +input slots+requests), O(1) auxiliary space, with the same work ledger.
fn validate_bound_metered<C,Poll>(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:],
        plan: Plan&, options: Options, meter: gs_work::Meter&, poll_context: C&) -> Diagnostic {
    plan.bound_ready = false; plan.parameter_types.clear(); plan.expressions.clear();
    let no_columns: ColumnBinding[0] = [];
    let no_literals: gs_value::Value[0] = [];
    var b = Binder { source: source, ast: ast, plan: plan, columns: no_columns,
        literal_values: no_literals, options: options, initial: 0 };
    if options.mode > DEFAULT || options.work < 0 || plan.bound.len != ast.nodes.len { return Diagnostic { status: MISUSE }; }
    allowance(b,meter,poll_context,Poll);
    for descriptor in plan.column_types {
        if !spend(b,1,-1,meter,poll_context,Poll) { break; }
        if !known(descriptor) { fail(b,TYPE,-1,meter,poll_context,Poll); }
    }
    for i in plan.bound.len {
        if !spend(b,1,i,meter,poll_context,Poll) { break; }
        let binding = plan.bound[i];
        if binding.unresolved || (binding.reached && !known(binding.descriptor)) { fail(b,TYPE,i,meter,poll_context,Poll); }
    }
    for parameter in plan.parameters {
        if !spend(b,1,-1,meter,poll_context,Poll) { break; }
        if !known(parameter.descriptor) || parameter.fallback_conflict { fail(b,TYPE,-1,meter,poll_context,Poll); }
        plan.parameter_types.push(parameter.descriptor);
    }
    for request in requests {
        if !spend(b,1,request.node,meter,poll_context,Poll) { break; }
        if request.node < 0 || request.node >= plan.bound.len { fail(b,MISUSE,request.node,meter,poll_context,Poll); break; }
        let binding = plan.bound[request.node];
        if known(request.context) && !gs_cast::identical(binding.descriptor,request.context) &&
           !(request.assignment && binding.descriptor.tag == gs_value::BIGINT && request.context.tag == gs_value::DECIMAL) { fail(b,TYPE,request.node,meter,poll_context,Poll); }
        if options.mode != QUERY && (!binding.effects.schema_safe || binding.effects.volatility != IMMUTABLE ||
           binding.effects.external_effects || binding.effects.parameter_dependent ||
           (options.mode == DEFAULT && binding.effects.row_dependent)) { fail(b,TYPE,request.node,meter,poll_context,Poll); }
    }
    let diagnostic = finished(b,meter,poll_context,Poll);
    if diagnostic.status == 0 { plan.bound_ready = true; }
    return diagnostic;
}
fn bind_metered<C,Poll>(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:], columns: const ColumnBinding[:],
        mappings: const NodeColumn[:], plan: Plan&, options: Options, meter: gs_work::Meter&, poll_context: C&) -> Diagnostic {
    let inferred = constrain_metered(source,ast,requests,columns,mappings,plan,options,meter,poll_context,Poll);
    if inferred.status != 0 { return inferred; }
    var checking = options; checking.work -= inferred.work_used;
    var checked = validate_bound_metered(source,ast,requests,plan,checking,meter,poll_context,Poll);
    checked.work_used += inferred.work_used;
    return checked;
}
fn emit<C,Poll>(b: Binder&, op: gs_expression::Instruction, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    if b.diagnostic.status != 0 { return -1; }
    if b.plan.instructions.len >= b.options.instructions || !spend(b,1,-1,meter,poll_context,Poll) { fail(b,LIMIT,-1,meter,poll_context,Poll); return -1; }
    let position = b.plan.instructions.len;
    b.plan.instructions.push(op);
    return position;
}
fn register<C,Poll>(b: Binder&, descriptor: gs_value::Type, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    if b.plan.register_types.len >= b.options.instructions || !spend(b,1,-1,meter,poll_context,Poll) { fail(b,LIMIT,-1,meter,poll_context,Poll); return -1; }
    let index = b.plan.register_types.len;
    b.plan.register_types.push(descriptor);
    return index;
}
fn patch<C,Poll>(b: Binder&, position: i64, target: i64, meter: gs_work::Meter&, poll_context: C&) {
    if position >= 0 && b.diagnostic.status == 0 { b.plan.instructions[position].target = target - b.base; }
}
fn constant<C,Poll>(b: Binder&, value: gs_value::Value, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    if value.bytes.len > b.options.constant_bytes - b.plan.bytes.len || !spend(b,1,-1,meter,poll_context,Poll) { fail(b,LIMIT,-1,meter,poll_context,Poll); return -1; }
    let start = b.plan.bytes.len;
    for byte in value.bytes {
        if !spend(b,1,-1,meter,poll_context,Poll) { return -1; }
        b.plan.bytes.push(byte);
    }
    return constant_record(b,value,start,meter,poll_context,Poll);
}
fn constant_record<C,Poll>(b: Binder&, value: gs_value::Value, start: i64, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    let index = b.plan.constants.len;
    b.plan.constants.push(Constant { descriptor: value.descriptor, is_null: value.is_null,
        integer: value.integer, real: value.real, start: start, end: b.plan.bytes.len });
    let result = register(b,value.descriptor,meter,poll_context,Poll);
    emit(b,gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: value.descriptor, destination: result, index: index },meter,poll_context,Poll);
    return result;
}
fn operation<C,Poll>(b: Binder&, opcode: u16, descriptor: gs_value::Type, a: i64, c: i64, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    let result = register(b,descriptor,meter,poll_context,Poll);
    emit(b,gs_expression::Instruction { opcode: opcode, descriptor: descriptor, destination: result, a: a, b: c },meter,poll_context,Poll);
    return result;
}
fn copy<C,Poll>(b: Binder&, destination: i64, source: i64, descriptor: gs_value::Type, meter: gs_work::Meter&, poll_context: C&) {
    emit(b,gs_expression::Instruction { opcode: gs_expression::COPY, descriptor: descriptor, destination: destination, a: source },meter,poll_context,Poll);
}
fn binary_opcode<C,Poll>(b: Binder&, id: i64, meter: gs_work::Meter&, poll_context: C&) -> u16 {
    let token = b.ast.tokens[b.ast.nodes[id].token];
    if token.kind == '+' { return gs_expression::ADD; }
    if token.kind == '-' { return gs_expression::SUBTRACT; }
    if token.kind == '*' { return gs_expression::MULTIPLY; }
    if token.kind == '/' { return gs_expression::DIVIDE; }
    if token.kind == '%' { return gs_expression::REMAINDER; }
    if token.kind == '=' { return gs_expression::EQUAL; }
    if token.kind == gs_lexer::NOT_EQUAL { return gs_expression::NOT_EQUAL; }
    if token.kind == '<' { return gs_expression::LESS; }
    if token.kind == '>' { return gs_expression::GREATER; }
    if token.kind == gs_lexer::LESS_EQUAL { return gs_expression::LESS_EQUAL; }
    if token.kind == gs_lexer::GREATER_EQUAL { return gs_expression::GREATER_EQUAL; }
    return if word(b,id,"and",meter,poll_context,Poll) { gs_expression::BOOLEAN_AND } else { gs_expression::BOOLEAN_OR };
}
recursive fn lower<C,Poll>(b: Binder&, id: i64, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    if b.diagnostic.status != 0 { return -1; }
    if !spend(b,1,id,meter,poll_context,Poll) { return -1; }
    if b.depth >= b.options.nesting { fail(b,LIMIT,id,meter,poll_context,Poll); return -1; }
    b.depth += 1;
    let result = lower_inner(b,id,meter,poll_context,Poll);
    b.depth -= 1;
    return result;
}
recursive fn lower_inner<C,Poll>(b: Binder&, id: i64, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    let node = b.ast.nodes[id];
    let binding = b.plan.bound[id];
    let descriptor = binding.descriptor;
    // The schema-tree frontend supplies already-validated literal values.
    // Their bytes belong to its source owner, never this output plan.
    if binding.literal_index >= 0 {
        if binding.literal_index >= b.literal_values.len { fail(b,MISUSE,id,meter,poll_context,Poll); return -1; }
        let value = b.literal_values[binding.literal_index];
        if !gs_cast::identical(descriptor,value.descriptor) { fail(b,MISUSE,id,meter,poll_context,Poll); return -1; }
        return constant(b,value,meter,poll_context,Poll);
    }
    if binding.column >= 0 || binding.parameter >= 0 {
        let result = register(b,descriptor,meter,poll_context,Poll);
        emit(b,gs_expression::Instruction { opcode: if binding.column >= 0 { gs_expression::LOAD_COLUMN } else { gs_expression::LOAD_PARAMETER },
            descriptor: descriptor, destination: result, index: if binding.column >= 0 { binding.column } else { binding.parameter } },meter,poll_context,Poll);
        return result;
    }
    if node.kind == gs_parser::LITERAL || (node.kind == gs_parser::UNARY && binding.immediate == 1) {
        let literal = if node.kind == gs_parser::LITERAL { id } else { child(b,id,0,meter,poll_context,Poll) };
        let needed: i64 = b.ast.tokens[b.ast.nodes[literal].token].decoded_bytes;
        if needed < 0 || needed > b.options.constant_bytes - b.plan.bytes.len { fail(b,LIMIT,id,meter,poll_context,Poll); return -1; }
        let start = b.plan.bytes.len;
        let value = gs_literal::decode_metered(b.source,b.ast,literal,b.plan.bytes,descriptor,node.kind == gs_parser::UNARY,meter,poll_context,Poll);
        if value.status != 0 { fail(b,value.status,id,meter,poll_context,Poll); return -1; }
        return constant_record(b,value.value,start,meter,poll_context,Poll);
    }
    if node.kind == gs_parser::CAST_EXPR { return operation(b,gs_expression::CAST,descriptor,lower(b,child(b,id,0,meter,poll_context,Poll),meter,poll_context,Poll),-1,meter,poll_context,Poll); }
    if node.kind == gs_parser::UNARY {
        let source = lower(b,child(b,id,0,meter,poll_context,Poll),meter,poll_context,Poll);
        let token = b.ast.tokens[node.token];
        if token.kind == '(' || token.kind == '+' { return source; }
        return operation(b,if token.kind == '-' { gs_expression::NEGATE } else { gs_expression::BOOLEAN_NOT },descriptor,source,-1,meter,poll_context,Poll);
    }
    if node.kind == gs_parser::CASE_EXPR { return lower_case(b,id,meter,poll_context,Poll); }
    if node.kind == gs_parser::CALL {
        let name = child(b,id,0,meter,poll_context,Poll);
        if identifier(b,name,"coalesce",meter,poll_context,Poll) { return lower_coalesce(b,id,meter,poll_context,Poll); }
        if identifier(b,name,"nullif",meter,poll_context,Poll) {
            let a = lower(b,child(b,id,1,meter,poll_context,Poll),meter,poll_context,Poll);
            let c = lower(b,child(b,id,2,meter,poll_context,Poll),meter,poll_context,Poll);
            let equal = operation(b,gs_expression::EQUAL,gs_expression::boolean_type(),a,c,meter,poll_context,Poll);
            let destination = register(b,descriptor,meter,poll_context,Poll);
            copy(b,destination,a,descriptor,meter,poll_context,Poll);
            let branch = emit(b,gs_expression::Instruction { opcode: gs_expression::BRANCH_TRUE, a: equal },meter,poll_context,Poll);
            let done = emit(b,gs_expression::Instruction { opcode: gs_expression::JUMP },meter,poll_context,Poll);
            patch(b,branch,b.plan.instructions.len,meter,poll_context,Poll);
            let nil = constant(b,gs_value::Value { descriptor: descriptor },meter,poll_context,Poll);
            copy(b,destination,nil,descriptor,meter,poll_context,Poll);
            patch(b,done,b.plan.instructions.len,meter,poll_context,Poll);
            return destination;
        }
    }
    if node.kind == gs_parser::BINARY {
        let a = lower(b,child(b,id,0,meter,poll_context,Poll),meter,poll_context,Poll);
        let right = child(b,id,1,meter,poll_context,Poll);
        if b.diagnostic.status != 0 { return -1; }
        var result: i64 = -1;
        let boolean = gs_expression::boolean_type();
        if word(b,id,"is",meter,poll_context,Poll) {
            if node.flags < 2 && word(b,right,"null",meter,poll_context,Poll) { result = operation(b,gs_expression::IS_NULL,boolean,a,-1,meter,poll_context,Poll); }
            else {
                let c = lower(b,right,meter,poll_context,Poll);
                result = operation(b,gs_expression::IS_DISTINCT,boolean,a,c,meter,poll_context,Poll);
                if node.flags < 2 { result = operation(b,gs_expression::BOOLEAN_NOT,boolean,result,-1,meter,poll_context,Poll); }
            }
        } else if word(b,id,"between",meter,poll_context,Poll) {
            let c = lower(b,right,meter,poll_context,Poll);
            let d = lower(b,child(b,id,2,meter,poll_context,Poll),meter,poll_context,Poll);
            let low = operation(b,gs_expression::GREATER_EQUAL,boolean,a,c,meter,poll_context,Poll);
            let high = operation(b,gs_expression::LESS_EQUAL,boolean,a,d,meter,poll_context,Poll);
            result = operation(b,gs_expression::BOOLEAN_AND,boolean,low,high,meter,poll_context,Poll);
        } else if word(b,id,"in",meter,poll_context,Poll) {
            result = constant(b,gs_value::Value { descriptor: boolean, is_null: false, integer: 0 },meter,poll_context,Poll);
            var edge = b.ast.nodes[right].first;
            while edge >= 0 && b.diagnostic.status == 0 {
                if !spend(b,1,id,meter,poll_context,Poll) { break; }
                let candidate = lower(b,b.ast.edges[edge].child,meter,poll_context,Poll);
                let equal = operation(b,gs_expression::EQUAL,boolean,a,candidate,meter,poll_context,Poll);
                result = operation(b,gs_expression::BOOLEAN_OR,boolean,result,equal,meter,poll_context,Poll);
                edge = b.ast.edges[edge].next;
            }
        } else if word(b,id,"like",meter,poll_context,Poll) || b.ast.tokens[node.token].kind == gs_lexer::CONCAT {
            let c = lower(b,right,meter,poll_context,Poll);
            let third = child(b,id,2,meter,poll_context,Poll);
            let d = if third >= 0 { lower(b,third,meter,poll_context,Poll) } else { -1 };
            result = register(b,descriptor,meter,poll_context,Poll);
            emit(b,gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: descriptor, destination: result,
                a: a, b: c, c: d, function_id: if word(b,id,"like",meter,poll_context,Poll) { gs_expression::FN_LIKE } else { gs_expression::FN_CONCAT },
                immediate: if third >= 0 { 1 } else { 0 } },meter,poll_context,Poll);
        } else { result = operation(b,binary_opcode(b,id,meter,poll_context,Poll),descriptor,a,lower(b,right,meter,poll_context,Poll),meter,poll_context,Poll); }
        if node.flags & 1 != 0 { result = operation(b,gs_expression::BOOLEAN_NOT,boolean,result,-1,meter,poll_context,Poll); }
        return result;
    }
    let function = binding.function_id;
    var a: i64 = -1;
    var c: i64 = -1;
    var d: i64 = -1;
    if function != gs_expression::FN_CURRENT_TIMESTAMP {
        a = lower(b,child(b,id,if function == gs_expression::FN_EXTRACT { 2 } else { 1 },meter,poll_context,Poll),meter,poll_context,Poll);
        var op = gs_expression::Instruction { opcode: gs_expression::CALL, function_id: function, immediate: binding.immediate };
        if function == gs_expression::FN_REPLACE || ((function == gs_expression::FN_SUBSTRING || function == gs_expression::FN_LIKE) && child(b,id,3,meter,poll_context,Poll) >= 0) { op.c = 0; }
        if gs_expression::arguments(op) >= 2 { c = lower(b,child(b,id,2,meter,poll_context,Poll),meter,poll_context,Poll); }
        if gs_expression::arguments(op) >= 3 { d = lower(b,child(b,id,3,meter,poll_context,Poll),meter,poll_context,Poll); }
    }
    let result = register(b,descriptor,meter,poll_context,Poll);
    emit(b,gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: descriptor, destination: result,
        a: a, b: c, c: d, function_id: function, immediate: binding.immediate },meter,poll_context,Poll);
    return result;
}
recursive fn lower_case<C,Poll>(b: Binder&, id: i64, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    let descriptor = b.plan.bound[id].descriptor;
    let result = register(b,descriptor,meter,poll_context,Poll);
    var edge = b.ast.nodes[id].first;
    var operand: i64 = -1;
    if b.ast.nodes[b.ast.edges[edge].child].kind != gs_parser::WHEN_EXPR {
        operand = lower(b,b.ast.edges[edge].child,meter,poll_context,Poll); edge = b.ast.edges[edge].next;
    }
    // Linked jump patch list uses the otherwise-unused index field during
    // lowering, not an allocation per CASE branch.
    var exits: i64 = -1;
    var otherwise = false;
    while edge >= 0 && b.diagnostic.status == 0 {
        if !spend(b,1,id,meter,poll_context,Poll) { break; }
        let branch = b.ast.edges[edge].child;
        if b.ast.nodes[branch].flags == 1 {
            copy(b,result,lower(b,child(b,branch,0,meter,poll_context,Poll),meter,poll_context,Poll),descriptor,meter,poll_context,Poll); otherwise = true;
        } else {
            var condition = lower(b,child(b,branch,0,meter,poll_context,Poll),meter,poll_context,Poll);
            if operand >= 0 { condition = operation(b,gs_expression::EQUAL,gs_expression::boolean_type(),operand,condition,meter,poll_context,Poll); }
            let selected = emit(b,gs_expression::Instruction { opcode: gs_expression::BRANCH_TRUE, a: condition },meter,poll_context,Poll);
            let next = emit(b,gs_expression::Instruction { opcode: gs_expression::JUMP },meter,poll_context,Poll);
            patch(b,selected,b.plan.instructions.len,meter,poll_context,Poll);
            copy(b,result,lower(b,child(b,branch,1,meter,poll_context,Poll),meter,poll_context,Poll),descriptor,meter,poll_context,Poll);
            exits = emit(b,gs_expression::Instruction { opcode: gs_expression::JUMP, index: exits },meter,poll_context,Poll);
            patch(b,next,b.plan.instructions.len,meter,poll_context,Poll);
        }
        edge = b.ast.edges[edge].next;
    }
    if !otherwise { copy(b,result,constant(b,gs_value::Value { descriptor: descriptor },meter,poll_context,Poll),descriptor,meter,poll_context,Poll); }
    while exits >= 0 && b.diagnostic.status == 0 {
        if !spend(b,1,id,meter,poll_context,Poll) { break; }
        let previous = b.plan.instructions[exits].index;
        b.plan.instructions[exits].index = -1;
        patch(b,exits,b.plan.instructions.len,meter,poll_context,Poll); exits = previous;
    }
    return result;
}
recursive fn lower_coalesce<C,Poll>(b: Binder&, id: i64, meter: gs_work::Meter&, poll_context: C&) -> i64 {
    let descriptor = b.plan.bound[id].descriptor;
    let result = register(b,descriptor,meter,poll_context,Poll);
    var edge = b.ast.edges[b.ast.nodes[id].first].next;
    var exits: i64 = -1;
    while edge >= 0 && b.diagnostic.status == 0 {
        if !spend(b,1,id,meter,poll_context,Poll) { break; }
        copy(b,result,lower(b,b.ast.edges[edge].child,meter,poll_context,Poll),descriptor,meter,poll_context,Poll);
        if b.ast.edges[edge].next >= 0 { exits = emit(b,gs_expression::Instruction { opcode: gs_expression::BRANCH_NOT_NULL, a: result, index: exits },meter,poll_context,Poll); }
        edge = b.ast.edges[edge].next;
    }
    while exits >= 0 && b.diagnostic.status == 0 {
        if !spend(b,1,id,meter,poll_context,Poll) { break; }
        let previous = b.plan.instructions[exits].index;
        b.plan.instructions[exits].index = -1;
        patch(b,exits,b.plan.instructions.len,meter,poll_context,Poll); exits = previous;
    }
    return result;
}
fn compile_metered<C,Poll>(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:], plan: Plan&,
           options: Options, meter: gs_work::Meter&, poll_context: C&) -> Diagnostic {
    let no_literals: gs_value::Value[0] = [];
    return compile_literals_metered(source,ast,requests,no_literals,plan,options,meter,poll_context,Poll);
}
// Both frontends share the same lowering/control-flow implementation. The
// schema frontend validates its typed literals before calling this entry.
fn compile_literals_metered<C,Poll>(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:],
           literal_values: const gs_value::Value[:], plan: Plan&, options: Options, meter: gs_work::Meter&, poll_context: C&) -> Diagnostic {
    plan.instructions.clear(); plan.register_types.clear(); plan.expressions.clear(); plan.constants.clear(); plan.bytes.clear();
    let no_columns: ColumnBinding[0] = [];
    var b = Binder { source: source, ast: ast, plan: plan, columns: no_columns,
        literal_values: literal_values, options: options, initial: 0 };
    if options.work < 0 || options.nesting < 1 || options.nesting > 256 ||
       options.instructions < 1 || options.constant_bytes < 0 || options.constant_bytes > 16777216 ||
       !plan.bound_ready || plan.bound.len != ast.nodes.len { return Diagnostic { status: MISUSE }; }
    allowance(b,meter,poll_context,Poll);
    for request in requests {
        if !spend(b,1,request.node,meter,poll_context,Poll) { break; }
        if request.node < 0 || request.node >= plan.bound.len || !known(plan.bound[request.node].descriptor) { fail(b,MISUSE,request.node,meter,poll_context,Poll); break; }
        b.base = plan.instructions.len;
        var result = lower(b,request.node,meter,poll_context,Poll);
        if b.diagnostic.status != 0 { break; }
        var descriptor = plan.bound[request.node].descriptor;
        if request.assignment && known(request.context) && !gs_cast::identical(descriptor,request.context) {
            if descriptor.tag != gs_value::BIGINT || request.context.tag != gs_value::DECIMAL { fail(b,TYPE,request.node,meter,poll_context,Poll); break; }
            result = operation(b,gs_expression::CAST,request.context,result,-1,meter,poll_context,Poll); descriptor = request.context;
        }
        emit(b,gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: descriptor, a: result },meter,poll_context,Poll);
        if b.diagnostic.status != 0 { break; }
        plan.expressions.push(Expression { node: request.node, start: b.base, end: plan.instructions.len,
            descriptor: descriptor, effects: plan.bound[request.node].effects });
        if b.diagnostic.status != 0 { break; }
    }
    let diagnostic = finished(b,meter,poll_context,Poll);
    // Clear through the owning parameter, not Binder's aggregate of borrowed
    // source/column views: only the output root is allowed to shrink here.
    if diagnostic.status != 0 { plan.expressions.clear(); }
    return diagnostic;
}
fn prepare_metered<C,Poll>(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:], columns: const ColumnBinding[:],
           mappings: const NodeColumn[:], plan: Plan&, options: Options, meter: gs_work::Meter&, poll_context: C&) -> Diagnostic {
    let result = bind_metered(source,ast,requests,columns,mappings,plan,options,meter,poll_context,Poll);
    if result.status != 0 { return result; }
    var lowering = options; lowering.work -= result.work_used;
    var compiled = compile_metered(source,ast,requests,plan,lowering,meter,poll_context,Poll);
    compiled.work_used += result.work_used;
    return compiled;
}
// Materialize ephemeral Value slices in caller-owned storage after plan growth
// has finished. Never store these borrowed values back inside their owning Plan.
fn materialize(plan: Plan&, expression: i64, values: gs_value::Value[:]) -> gs_expression::Program, i32 {
    // Error payload has no borrowed local arrays; return the plan's empty views.
    if expression < 0 || expression >= plan.expressions.len || values.len != plan.constants.len {
        return gs_expression::Program { instructions: plan.instructions[..0], register_types: plan.register_types[..0],
            constants: values[..0], column_types: plan.column_types[..0], parameter_types: plan.parameter_types[..0] }, MISUSE;
    }
    for i in values.len {
        let item = plan.constants[i];
        values[i] = gs_value::Value { descriptor: item.descriptor, is_null: item.is_null, integer: item.integer,
            real: item.real, bytes: plan.bytes[item.start..item.end] };
    }
    let item = plan.expressions[expression];
    return gs_expression::Program { instructions: plan.instructions[item.start..item.end], register_types: plan.register_types,
        constants: values, column_types: plan.column_types, parameter_types: plan.parameter_types }, 0;
}

// Keep the deterministic API as a specialization, not a second implementation.
// Partial constraints are never a prepared/executable plan. Call final bind or
// prepare after replacing every external INPUT_VARIABLE with resolved metadata.
fn constrain(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:], columns: const ColumnBinding[:],
        mappings: const NodeColumn[:], plan: Plan&, options: Options = Options {}) -> Diagnostic {
    var meter = gs_work::unlimited(); var poll_context = gs_work::Pure {};
    return constrain_metered(source,ast,requests,columns,mappings,plan,options,meter,poll_context,gs_work::uninterrupted);
}
fn bind(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:], columns: const ColumnBinding[:],
        mappings: const NodeColumn[:], plan: Plan&, options: Options = Options {}) -> Diagnostic {
    var meter = gs_work::unlimited(); var poll_context = gs_work::Pure {};
    return bind_metered(source,ast,requests,columns,mappings,plan,options,meter,poll_context,gs_work::uninterrupted);
}
fn compile(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:], plan: Plan&,
           options: Options = Options {}) -> Diagnostic {
    var meter = gs_work::unlimited(); var poll_context = gs_work::Pure {};
    return compile_metered(source,ast,requests,plan,options,meter,poll_context,gs_work::uninterrupted);
}
fn prepare(source: const u8[:], ast: gs_parser::Ast&, requests: const Request[:], columns: const ColumnBinding[:],
           mappings: const NodeColumn[:], plan: Plan&, options: Options = Options {}) -> Diagnostic {
    var meter = gs_work::unlimited(); var poll_context = gs_work::Pure {};
    return prepare_metered(source,ast,requests,columns,mappings,plan,options,meter,poll_context,gs_work::uninterrupted);
}
