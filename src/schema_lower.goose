import std;
import .schema_compile;
namespace gs_schema_lower;

// Reverse typed-AST lowering, using the scalar binder's resolved descriptors,
// identities and builtin immediates, not SQL rendering or VM serialization.
// Postorder tree construction follows https://en.wikipedia.org/wiki/Tree_traversal#Post-order
// O(expanded nodes + edges + literal bytes) work and caller storage. Immutable
// operands of simple CASE/BETWEEN/IN are copied as trees (never DAG aliases).
// Their expansion, including depth, is bounded by the declarative codec limits.
struct Scratch {
    nodes: gs_schema_expression::Node[:], edges: u32[:], atoms: u8[:],
    children: u32[:], literal: u8[:]
}
struct Result {
    status: i32 = 0, node: i64 = -1, start: i64 = 0, end: i64 = 0,
    bytes: i64 = 0, nodes: i64 = 0, edges: i64 = 0, atoms: i64 = 0
}
struct State {
    source: const u8[:], ast: const gs_parser::Ast&, plan: const gs_binder::Plan&,
    bindings: const gs_schema_compile::Binding[:], scratch: Scratch&,
    result: Result = Result {}, pending: i64 = 0, depth: i64 = 0
}
fn fail(s: State&, status: i32, id: i64) {
    if s.result.status != 0 { return; }
    s.result.status = status; s.result.node = id;
    if id >= 0 && id < s.ast.nodes.len { s.result.start = s.ast.nodes[id].start; s.result.end = s.ast.nodes[id].end; }
}
fn spend<C,Poll>(s: State&, id: i64, meter: gs_work::Meter&, context: C&, units: u64 = 1) -> bool {
    if s.result.status != 0 { return false; }
    if !gs_work::spend(meter,context,units,Poll) { fail(s,meter.status,id); return false; }
    return true;
}
fn child<C,Poll>(s: State&, id: i64, ordinal: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    if id < 0 || id >= s.ast.nodes.len { fail(s,gs_binder::MISUSE,id); return -1; }
    var edge = s.ast.nodes[id].first;
    for i in ordinal + 1 {
        if edge < 0 { return -1; }
        if edge >= s.ast.edges.len || !spend(s,id,meter,context,Poll) { fail(s,gs_binder::MISUSE,id); return -1; }
        let item = s.ast.edges[edge];
        if i == ordinal {
            if item.child < 0 || item.child >= s.ast.nodes.len { fail(s,gs_binder::MISUSE,id); return -1; }
            return item.child;
        }
        edge = item.next;
    }
    return -1;
}
fn word<C,Poll>(s: State&, id: i64, text: const u8[:], meter: gs_work::Meter&, context: C&) -> bool {
    if id < 0 || id >= s.ast.nodes.len { return false; }
    let index = s.ast.nodes[id].token;
    if index < 0 || index >= s.ast.tokens.len { fail(s,gs_binder::MISUSE,id); return false; }
    let token = s.ast.tokens[index];
    if token.kind != gs_lexer::IDENTIFIER { return false; }
    return gs_literal::word_metered(s.source,token,text,meter,context,Poll);
}
fn named<C,Poll>(s: State&, id: i64, text: const u8[:], meter: gs_work::Meter&, context: C&) -> bool {
    if id < 0 { return false; }
    let index = s.ast.nodes[id].token;
    if index < 0 || index >= s.ast.tokens.len { fail(s,gs_binder::MISUSE,id); return false; }
    let token = s.ast.tokens[index];
    if token.kind == gs_lexer::IDENTIFIER { return word(s,id,text,meter,context,Poll); }
    if token.kind != gs_lexer::QUOTED_IDENTIFIER || token.start < 0 || token.end > s.source.len { return false; }
    var at = token.start + 1; var out: i64 = 0;
    while at < token.end - 1 {
        if !spend(s,id,meter,context,Poll) { return false; }
        let byte = s.source[at]; at += 1;
        if byte == '"' { at += 1; }
        if out >= text.len || text[out] != byte { return false; }
        out += 1;
    }
    return out == text.len;
}
fn atom<C,Poll>(s: State&, id: i64, length: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    if length < 0 || length > s.scratch.atoms.len - s.result.atoms ||
       length > gs_value::MAX_ROW_BYTES - s.result.atoms { fail(s,gs_binder::LIMIT,id); return -1; }
    let start = s.result.atoms; s.result.atoms += length;
    if !spend(s,id,meter,context,Poll) { return -1; }
    return start;
}
fn push<C,Poll>(s: State&, id: i64, root: i64, meter: gs_work::Meter&, context: C&) {
    if root < 0 || !spend(s,id,meter,context,Poll) { return; }
    if s.pending >= s.scratch.children.len { fail(s,gs_binder::LIMIT,id); return; }
    s.scratch.children[s.pending] = root as u32; s.pending += 1;
}
fn finish<C,Poll>(s: State&, id: i64, opcode: u16, descriptor: gs_value::Type, base: i64,
        start: i64, length: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    if s.result.status != 0 || !spend(s,id,meter,context,Poll) { return -1; }
    let count = s.pending - base;
    if s.result.nodes >= min(s.scratch.nodes.len,gs_schema_expression::MAX_NODES) ||
       count > s.scratch.edges.len - s.result.edges { fail(s,gs_binder::LIMIT,id); return -1; }
    let root = s.result.nodes;
    s.scratch.nodes[root] = gs_schema_expression::Node { opcode: opcode, descriptor: descriptor,
        children: s.result.edges, child_count: count, atom: start, atom_length: length };
    for i in count {
        if !spend(s,id,meter,context,Poll) { return -1; }
        s.scratch.edges[s.result.edges + i] = s.scratch.children[base + i];
    }
    s.result.edges += count; s.result.nodes += 1; s.pending = base;
    return root;
}
fn operation<C,Poll>(s: State&, id: i64, operator_id: u16, descriptor: gs_value::Type,
        a: i64, b: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    let base = s.pending; push(s,id,a,meter,context,Poll);
    if b >= 0 { push(s,id,b,meter,context,Poll); }
    let start = atom(s,id,2,meter,context,Poll); if start < 0 { return -1; }
    gs_page::write_u16(s.scratch.atoms,start,operator_id);
    return finish(s,id,if b < 0 { gs_schema_expression::UNARY } else { gs_schema_expression::BINARY },descriptor,base,start,2,meter,context,Poll);
}
fn literal<C,Poll>(s: State&, id: i64, value: gs_value::Value, meter: gs_work::Meter&, context: C&) -> i64 {
    let size = gs_schema_expression::default_size_metered(value,meter,context,Poll);
    if size.status != 0 { fail(s,size.status,id); return -1; }
    let start = atom(s,id,size.bytes,meter,context,Poll); if start < 0 { return -1; }
    let status = gs_schema_expression::encode_default_metered(value,s.scratch.atoms[start..start + size.bytes],meter,context,Poll);
    if status != 0 { fail(s,status,id); return -1; }
    return finish(s,id,gs_schema_expression::LITERAL,value.descriptor,s.pending,start,size.bytes,meter,context,Poll);
}
// Bounded lexical decoding shares the ordinary integer/decimal/double/calendar
// kernels; quoted payloads are copied once into caller scratch, O(token bytes).
fn lexical<C,Poll>(s: State&, id: i64, token_node: i64, negative: bool, meter: gs_work::Meter&, context: C&) -> i64 {
    let index = s.ast.nodes[token_node].token;
    if index < 0 || index >= s.ast.tokens.len { fail(s,gs_binder::MISUSE,id); return -1; }
    let token = s.ast.tokens[index];
    if token.start < 0 || token.end > s.source.len || token.end <= token.start { fail(s,gs_binder::MISUSE,id); return -1; }
    let text = s.source[token.start..token.end];
    var value = gs_value::Value { descriptor: s.plan.bound[id].descriptor, is_null: false };
    if token.kind == gs_lexer::INTEGER {
        let parsed = gs_literal::integer_metered(text,negative,meter,context,Poll);
        if parsed.status != 0 { fail(s,parsed.status,id); return -1; }
        value.integer = parsed.value.integer;
    } else if token.kind == gs_lexer::DECIMAL {
        let parsed = goossql::decimal_parse_metered(text,value.descriptor.precision,value.descriptor.scale,meter,context,Poll);
        if parsed.status != 0 { fail(s,parsed.status,id); return -1; }
        value.integer = if negative { -parsed.value.coefficient } else { parsed.value.coefficient };
    } else if token.kind == gs_lexer::DOUBLE {
        let real, valid = gs_cast::parse_double_metered(text,meter,context,Poll);
        if !valid { fail(s,if meter.status != 0 { meter.status } else { gs_expression::RANGE },id); return -1; }
        value.real = if real == 0.0 { 0.0 } else if negative { -real } else { real };
    } else if token.kind == gs_lexer::STRING || token.kind == gs_lexer::BLOB {
        if negative { fail(s,gs_binder::TYPE,id); return -1; }
        var used: i64 = 0; var at: i64 = if token.kind == gs_lexer::STRING { 1 } else { 2 };
        while at < text.len - 1 {
            if !spend(s,id,meter,context,Poll) { return -1; }
            if used >= s.scratch.literal.len { fail(s,gs_binder::LIMIT,id); return -1; }
            if token.kind == gs_lexer::BLOB {
                if at + 1 >= text.len - 1 { fail(s,gs_parser::SYNTAX,id); return -1; }
                let high = ascii::hex_value(text[at]); let low = ascii::hex_value(text[at + 1]);
                if high < 0 || low < 0 { fail(s,gs_parser::SYNTAX,id); return -1; }
                s.scratch.literal[used] = (high * 16 + low) as u8; at += 2;
            } else {
                s.scratch.literal[used] = text[at];
                if text[at] == '\'' { at += 1; }
                at += 1;
            }
            used += 1;
        }
        value.bytes = s.scratch.literal[..used];
    } else if word(s,token_node,"null",meter,context,Poll) { value.is_null = true; }
    else if word(s,token_node,"true",meter,context,Poll) { value.integer = 1; }
    else if word(s,token_node,"false",meter,context,Poll) { value.integer = 0; }
    else if word(s,token_node,"date",meter,context,Poll) || word(s,token_node,"timestamp",meter,context,Poll) {
        if index + 1 >= s.ast.tokens.len { fail(s,gs_binder::MISUSE,id); return -1; }
        let quoted = s.ast.tokens[index + 1];
        if quoted.kind != gs_lexer::STRING || quoted.start < 0 || quoted.end > s.source.len || quoted.end - quoted.start < 2 || quoted.end - quoted.start > 34 {
            fail(s,gs_binder::MISUSE,id); return -1;
        }
        if !spend(s,id,meter,context,(quoted.end - quoted.start) as u64,Poll) { return -1; }
        let payload = s.source[quoted.start + 1..quoted.end - 1];
        let parsed = if value.descriptor.tag == gs_value::DATE { gs_calendar::parse_date(payload) } else { gs_calendar::parse_timestamp(payload) };
        if parsed.status != 0 { fail(s,parsed.status,id); return -1; }
        value.integer = parsed.value;
    } else { fail(s,gs_binder::TYPE,id); return -1; }
    return literal(s,id,value,meter,context,Poll);
}
fn cast<C,Poll>(s: State&, id: i64, root: i64, target: gs_value::Type, meter: gs_work::Meter&, context: C&) -> i64 {
    let base = s.pending; push(s,id,root,meter,context,Poll);
    let start = atom(s,id,8,meter,context,Poll); if start < 0 { return -1; }
    gs_value::encode_type(target,s.scratch.atoms[start..start + 8]);
    return finish(s,id,gs_schema_expression::CAST,target,base,start,8,meter,context,Poll);
}
fn call<C,Poll>(s: State&, id: i64, function: u16, immediate: i64, descriptor: gs_value::Type,
        base: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    let start = atom(s,id,16,meter,context,Poll); if start < 0 { return -1; }
    gs_page::write_u16(s.scratch.atoms,start,function); gs_page::write_u32(s.scratch.atoms,start + 4,gs_schema_expression::REVISION);
    gs_page::write_u16(s.scratch.atoms,start + 2,0);
    gs_page::write_u64(s.scratch.atoms,start + 8,immediate as! u64);
    return finish(s,id,gs_schema_expression::CALL,descriptor,base,start,16,meter,context,Poll);
}
recursive fn expression<C,Poll>(s: State&, id: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    if !spend(s,id,meter,context,Poll) { return -1; }
    if id < 0 || id >= s.ast.nodes.len { fail(s,gs_binder::MISUSE,id); return -1; }
    if s.depth >= gs_schema_expression::MAX_DEPTH { fail(s,gs_binder::LIMIT,id); return -1; }
    s.depth += 1; let result = inner(s,id,meter,context,Poll); s.depth -= 1;
    return result;
}
recursive fn inner<C,Poll>(s: State&, id: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    let node = s.ast.nodes[id]; let bound = s.plan.bound[id]; let descriptor = bound.descriptor;
    if !gs_value::valid_type(descriptor) || bound.unresolved { fail(s,gs_binder::MISUSE,id); return -1; }
    if !bound.effects.schema_safe || bound.effects.volatility != gs_binder::IMMUTABLE || bound.effects.external_effects ||
       bound.effects.parameter_dependent || bound.parameter >= 0 || bound.mapping >= 0 {
        fail(s,gs_binder::TYPE,id); return -1;
    }
    if bound.literal_index >= 0 { fail(s,gs_binder::MISUSE,id); return -1; }
    if node.kind == gs_parser::NAME && bound.column >= 0 {
        if bound.column >= s.bindings.len { fail(s,gs_binder::MISUSE,id); return -1; }
        let binding = s.bindings[bound.column];
        if !gs_cast::identical(descriptor,binding.descriptor) || binding.object_id < 16 || binding.object_id == gs_page::NULL_PAGE ||
           binding.column_id == 0 || binding.column_id == gs_page::NULL_PAGE || binding.scope > 2 { fail(s,gs_binder::MISUSE,id); return -1; }
        let start = atom(s,id,24,meter,context,Poll); if start < 0 { return -1; }
        gs_page::write_u64(s.scratch.atoms,start,binding.object_id); gs_page::write_u64(s.scratch.atoms,start + 8,binding.column_id);
        gs_page::write_u16(s.scratch.atoms,start + 16,binding.scope);
        for i in 18..24 { s.scratch.atoms[start + i] = 0; }
        return finish(s,id,gs_schema_expression::COLUMN,descriptor,s.pending,start,24,meter,context,Poll);
    }
    if bound.column >= 0 { fail(s,gs_binder::TYPE,id); return -1; }
    if node.kind == gs_parser::LITERAL { return lexical(s,id,id,false,meter,context,Poll); }
    let a = child(s,id,0,meter,context,Poll);
    if node.kind == gs_parser::UNARY && bound.immediate == 1 { return lexical(s,id,a,true,meter,context,Poll); }
    if node.kind == gs_parser::CAST_EXPR { return cast(s,id,expression(s,a,meter,context,Poll),descriptor,meter,context,Poll); }
    if node.token < 0 || node.token >= s.ast.tokens.len { fail(s,gs_binder::MISUSE,id); return -1; }
    let token = s.ast.tokens[node.token]; let boolean = gs_expression::boolean_type();
    if node.kind == gs_parser::UNARY {
        let value = expression(s,a,meter,context,Poll);
        if token.kind == '(' || token.kind == '+' { return value; }
        return operation(s,id,if token.kind == '-' { gs_expression::NEGATE } else { gs_expression::BOOLEAN_NOT },descriptor,value,-1,meter,context,Poll);
    }
    if node.kind == gs_parser::CASE_EXPR { return case_expression(s,id,meter,context,Poll); }
    if node.kind == gs_parser::CALL {
        if node.flags != 0 { fail(s,gs_binder::TYPE,id); return -1; }
        let base = s.pending;
        if named(s,a,"coalesce",meter,context,Poll) || named(s,a,"nullif",meter,context,Poll) {
            let nullif = named(s,a,"nullif",meter,context,Poll);
            let left = child(s,id,1,meter,context,Poll); let right = child(s,id,2,meter,context,Poll);
            if nullif && left >= 0 && right >= 0 && !gs_cast::identical(s.plan.bound[left].descriptor,s.plan.bound[right].descriptor) {
                // Different DECIMAL scales compare exactly, but canonical NULLIF
                // requires identical children. CASE preserves the left type.
                let equal = operation(s,id,gs_expression::EQUAL,boolean,expression(s,left,meter,context,Poll),expression(s,right,meter,context,Poll),meter,context,Poll);
                push(s,id,equal,meter,context,Poll); push(s,id,literal(s,id,gs_value::Value { descriptor: descriptor },meter,context,Poll),meter,context,Poll);
                push(s,id,expression(s,left,meter,context,Poll),meter,context,Poll);
                return finish(s,id,gs_schema_expression::CASE,descriptor,base,0,0,meter,context,Poll);
            }
            var edge = if node.first >= 0 { s.ast.edges[node.first].next } else { -1 };
            while edge >= 0 && s.result.status == 0 {
                if edge >= s.ast.edges.len || !spend(s,id,meter,context,Poll) { fail(s,gs_binder::MISUSE,id); break; }
                push(s,id,expression(s,s.ast.edges[edge].child,meter,context,Poll),meter,context,Poll); edge = s.ast.edges[edge].next;
            }
            return finish(s,id,if nullif { gs_schema_expression::NULLIF } else { gs_schema_expression::COALESCE },descriptor,base,0,0,meter,context,Poll);
        }
        let function = bound.function_id;
        if function < 1 || function > 32 || function == 23 || function == gs_expression::FN_CURRENT_TIMESTAMP { fail(s,gs_binder::TYPE,id); return -1; }
        let third = child(s,id,3,meter,context,Poll);
        let op = gs_expression::Instruction { opcode: gs_expression::CALL, c: if third >= 0 { 0 } else { -1 }, function_id: function, immediate: bound.immediate };
        let count = gs_expression::arguments(op);
        for i in count {
            let argument = child(s,id,if function == gs_expression::FN_EXTRACT { 2 } else { i + 1 },meter,context,Poll);
            push(s,id,expression(s,argument,meter,context,Poll),meter,context,Poll);
        }
        return call(s,id,function,bound.immediate,descriptor,base,meter,context,Poll);
    }
    if node.kind != gs_parser::BINARY { fail(s,gs_binder::TYPE,id); return -1; }
    let b = child(s,id,1,meter,context,Poll); let c = child(s,id,2,meter,context,Poll);
    var result: i64 = -1;
    if word(s,id,"between",meter,context,Poll) {
        let low = operation(s,id,gs_expression::GREATER_EQUAL,boolean,expression(s,a,meter,context,Poll),expression(s,b,meter,context,Poll),meter,context,Poll);
        let high = operation(s,id,gs_expression::LESS_EQUAL,boolean,expression(s,a,meter,context,Poll),expression(s,c,meter,context,Poll),meter,context,Poll);
        result = operation(s,id,gs_expression::BOOLEAN_AND,boolean,low,high,meter,context,Poll);
    } else if word(s,id,"in",meter,context,Poll) {
        if b < 0 || s.ast.nodes[b].kind != gs_parser::LIST { fail(s,gs_binder::TYPE,id); return -1; }
        result = literal(s,id,gs_value::Value { descriptor: boolean, is_null: false, integer: 0 },meter,context,Poll);
        var edge = s.ast.nodes[b].first;
        while edge >= 0 && s.result.status == 0 {
            if edge >= s.ast.edges.len || !spend(s,id,meter,context,Poll) { fail(s,gs_binder::MISUSE,id); break; }
            let equal = operation(s,id,gs_expression::EQUAL,boolean,expression(s,a,meter,context,Poll),expression(s,s.ast.edges[edge].child,meter,context,Poll),meter,context,Poll);
            result = operation(s,id,gs_expression::BOOLEAN_OR,boolean,result,equal,meter,context,Poll); edge = s.ast.edges[edge].next;
        }
    } else if word(s,id,"is",meter,context,Poll) {
        let left = expression(s,a,meter,context,Poll);
        if node.flags < 2 && word(s,b,"null",meter,context,Poll) { result = operation(s,id,gs_expression::IS_NULL,boolean,left,-1,meter,context,Poll); }
        else {
            result = operation(s,id,gs_expression::IS_DISTINCT,boolean,left,expression(s,b,meter,context,Poll),meter,context,Poll);
            if node.flags < 2 { result = operation(s,id,gs_expression::BOOLEAN_NOT,boolean,result,-1,meter,context,Poll); }
        }
    } else if word(s,id,"like",meter,context,Poll) || token.kind == gs_lexer::CONCAT {
        let base = s.pending;
        push(s,id,expression(s,a,meter,context,Poll),meter,context,Poll); push(s,id,expression(s,b,meter,context,Poll),meter,context,Poll);
        if c >= 0 { push(s,id,expression(s,c,meter,context,Poll),meter,context,Poll); }
        result = call(s,id,if token.kind == gs_lexer::CONCAT { gs_expression::FN_CONCAT } else { gs_expression::FN_LIKE },if c >= 0 { 1 } else { 0 },descriptor,base,meter,context,Poll);
    } else {
        var operator_id: u16 = 0;
        if token.kind == '+' { operator_id = gs_expression::ADD; } else if token.kind == '-' { operator_id = gs_expression::SUBTRACT; }
        else if token.kind == '*' { operator_id = gs_expression::MULTIPLY; } else if token.kind == '/' { operator_id = gs_expression::DIVIDE; }
        else if token.kind == '%' { operator_id = gs_expression::REMAINDER; } else if token.kind == '=' { operator_id = gs_expression::EQUAL; }
        else if token.kind == gs_lexer::NOT_EQUAL { operator_id = gs_expression::NOT_EQUAL; } else if token.kind == '<' { operator_id = gs_expression::LESS; }
        else if token.kind == '>' { operator_id = gs_expression::GREATER; } else if token.kind == gs_lexer::LESS_EQUAL { operator_id = gs_expression::LESS_EQUAL; }
        else if token.kind == gs_lexer::GREATER_EQUAL { operator_id = gs_expression::GREATER_EQUAL; }
        else if word(s,id,"and",meter,context,Poll) { operator_id = gs_expression::BOOLEAN_AND; }
        else if word(s,id,"or",meter,context,Poll) { operator_id = gs_expression::BOOLEAN_OR; }
        else { fail(s,gs_binder::TYPE,id); return -1; }
        result = operation(s,id,operator_id,descriptor,expression(s,a,meter,context,Poll),expression(s,b,meter,context,Poll),meter,context,Poll);
    }
    if node.flags & 1 != 0 { result = operation(s,id,gs_expression::BOOLEAN_NOT,boolean,result,-1,meter,context,Poll); }
    return result;
}
recursive fn case_expression<C,Poll>(s: State&, id: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    let base = s.pending; let descriptor = s.plan.bound[id].descriptor;
    var edge = s.ast.nodes[id].first; var operand: i64 = -1; var otherwise = false;
    let first = child(s,id,0,meter,context,Poll);
    if first < 0 { fail(s,gs_binder::MISUSE,id); return -1; }
    if s.ast.nodes[first].kind != gs_parser::WHEN_EXPR { operand = first; edge = s.ast.edges[edge].next; }
    while edge >= 0 && s.result.status == 0 {
        if edge >= s.ast.edges.len || !spend(s,id,meter,context,Poll) { fail(s,gs_binder::MISUSE,id); break; }
        let branch = s.ast.edges[edge].child;
        if branch < 0 || branch >= s.ast.nodes.len || s.ast.nodes[branch].kind != gs_parser::WHEN_EXPR || otherwise { fail(s,gs_binder::MISUSE,id); return -1; }
        let condition = child(s,branch,0,meter,context,Poll);
        if s.ast.nodes[branch].flags == 1 { push(s,id,expression(s,condition,meter,context,Poll),meter,context,Poll); otherwise = true; }
        else {
            let value = if operand >= 0 { operation(s,id,gs_expression::EQUAL,gs_expression::boolean_type(),expression(s,operand,meter,context,Poll),expression(s,condition,meter,context,Poll),meter,context,Poll) }
                else { expression(s,condition,meter,context,Poll) };
            push(s,id,value,meter,context,Poll);
            push(s,id,expression(s,child(s,branch,1,meter,context,Poll),meter,context,Poll),meter,context,Poll);
        }
        edge = s.ast.edges[edge].next;
    }
    if !otherwise { push(s,id,literal(s,id,gs_value::Value { descriptor: descriptor },meter,context,Poll),meter,context,Poll); }
    return finish(s,id,gs_schema_expression::CASE,descriptor,base,0,0,meter,context,Poll);
}
// Scratch never grows and retains no references. Full codec capacity is 4096
// nodes, 4095 edges, 4096 pending children, atom bytes bounded by output size,
// and the largest decoded STRING/BLOB for literal scratch (source.len suffices).
// All buffers are caller-admitted and disjoint from the immutable SQL; atom and
// literal scratch must be disjoint. Binding positions are Bound.column indices,
// not necessarily stable-ID sorted. Recompilation uses sorted binding positions.
// Only SQL-parser ASTs and a successful ordinary scalar bind are accepted;
// schema_compile's synthesized AST/literal_index frontend is not a SQL AST.
// Failure leaves scratch/output unspecified; bytes is nonzero on success or
// output-capacity LIMIT (the exact required encoded prefix size).
fn lower_metered<C,Poll>(source: const u8[:], ast: const gs_parser::Ast&, plan: const gs_binder::Plan&, root: i64,
        bindings: const gs_schema_compile::Binding[:], scratch: Scratch&, output: u8[:], meter: gs_work::Meter&, context: C&) -> Result {
    return lower_assignment_metered(source,ast,plan,root,bindings,gs_binder::unknown(),scratch,output,meter,context,Poll);
}
fn lower_assignment_metered<C,Poll>(source: const u8[:], ast: const gs_parser::Ast&, plan: const gs_binder::Plan&, root: i64,
        bindings: const gs_schema_compile::Binding[:], target: gs_value::Type, scratch: Scratch&, output: u8[:], meter: gs_work::Meter&, context: C&) -> Result {
    var s = State { source: source, ast: ast, plan: plan, bindings: bindings, scratch: scratch };
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    if !plan.bound_ready || plan.bound.len != ast.nodes.len || root < 0 || root >= ast.nodes.len ||
       (target.tag != 0 && !gs_value::valid_type(target)) { fail(s,gs_binder::MISUSE,root); return s.result; }
    let alias = gs_bytes::overlaps_metered(scratch.atoms,source,meter,context,Poll) ||
        gs_bytes::overlaps_metered(scratch.literal,source,meter,context,Poll) ||
        gs_bytes::overlaps_metered(scratch.atoms,scratch.literal,meter,context,Poll);
    if meter.status != 0 { return Result { status: meter.status }; }
    if alias { fail(s,gs_binder::MISUSE,root); return s.result; }
    var lowered = expression(s,root,meter,context,Poll);
    if s.result.status == 0 && target.tag != 0 && !gs_cast::identical(target,plan.bound[root].descriptor) {
        if plan.bound[root].descriptor.tag != gs_value::BIGINT || target.tag != gs_value::DECIMAL { fail(s,gs_binder::TYPE,root); }
        else { lowered = cast(s,root,lowered,target,meter,context,Poll); }
    }
    if meter.status != 0 { fail(s,meter.status,root); }
    if s.result.status != 0 { return s.result; }
    let tree = gs_schema_expression::Tree { nodes: scratch.nodes[..s.result.nodes], edges: scratch.edges[..s.result.edges],
        atoms: scratch.atoms[..s.result.atoms], root_index: lowered as u32 };
    let encoded = gs_schema_expression::encode_metered(tree,output,meter,context,Poll);
    s.result.bytes = encoded.bytes;
    if encoded.status != 0 { fail(s,encoded.status,root); }
    return s.result;
}
