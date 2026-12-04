import .binder;
import .schema_expression;
import .host;
namespace gs_schema_compile;

// Schema trees are already postorder (schema_expression's validated tree
// contract). Build a typed AST in O(nodes + edges + literal bytes), with
// O(nodes) metadata, then use the ordinary scalar bytecode compiler unchanged.
// AST/codegen separation: https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/LangImpl03.html
// Sorted stable-ID bindings add O(nodes * log(bindings)) lookup work. No second
// interpreter, SQL re-rendering, or floating/decimal text round trip is used.
struct Binding {
    object_id: u64 = 0, column_id: u64 = 0, scope: u16 = 0,
    descriptor: gs_value::Type = gs_value::Type {}
}
struct Requirements { status: i32 = 0, bytes: u64 = 0, nodes: i64 = 0 }
root struct Workspace {
    nodes: gs_schema_expression::Node[>..] = [], edges: u32[>..] = [],
    source: u8[>..] = [], translated: i64[>..] = [], literal_values: gs_value::Value[>..] = []
}
// Bindings are strictly ordered by (scope, object_id, column_id); their array
// positions are VM column indices. The caller supplies its row in that order.
// Admit this metadata lease BEFORE constructing all three owners. Literal
// views borrow encoded until reset/owner destruction; compiled constants copy
// their own payload and survive the source after materialization/installation.
fn requirements(encoded: const u8[:], bindings: i64) -> Requirements {
    if encoded.len < 8 || encoded.len > gs_value::MAX_ROW_BYTES { return Requirements { status: gs_schema_expression::CORRUPT }; }
    let count: i64 = gs_page::read_u32(encoded,0);
    if count < 1 || count > gs_schema_expression::MAX_NODES || gs_page::read_u32(encoded,4) != (count - 1) as u32 {
        return Requirements { status: gs_schema_expression::CORRUPT };
    }
    if bindings < 0 || bindings > 3072 { return Requirements { status: gs_schema_expression::MISUSE }; }
    // Literal output grows geometrically; include reallocating its old and
    // new payload slabs, not only the final encoded byte count.
    return Requirements { bytes: 65536 + encoded.len as u64 * 2 + count as u64 * 4096 + bindings as u64 * 16, nodes: count };
}
fn compare(binding: const Binding&, scope: u16, object: u64, column: u64) -> i32 {
    if binding.scope != scope { return if binding.scope < scope { -1 } else { 1 }; }
    if binding.object_id != object { return if binding.object_id < object { -1 } else { 1 }; }
    return if binding.column_id < column { -1 } else if binding.column_id > column { 1 } else { 0 };
}
// Lower bound over the same stable-ID ordering used by schema VM inputs.
// O(log(bindings)) metered comparisons, O(1) extra space.
fn find_binding_metered<C,Poll>(bindings: const Binding[:], scope: u16, object: u64, column: u64,
    meter: gs_work::Meter&, context: C&) -> i64 {
    var low: i64 = 0; var high = bindings.len;
    while low < high {
        if !gs_work::spend(meter,context,1,Poll) { return -1; }
        let mid = low + (high - low) / 2;
        if compare(bindings[mid],scope,object,column) < 0 { low = mid + 1; } else { high = mid; }
    }
    return if low < bindings.len && compare(bindings[low],scope,object,column) == 0 { low } else { -1 };
}
fn reset(w: Workspace&, ast: gs_parser::Ast&, plan: gs_binder::Plan&) {
    w.literal_values.clear(); w.nodes.clear(); w.edges.clear(); w.source.clear(); w.translated.clear();
    gs_parser::sync_storage(ast); ast.tokens.clear(); ast.query_heads.clear(); ast.nodes.clear(); ast.edges.clear(); ast.statement = -1;
    plan.bound_ready = false; plan.bound.clear(); plan.parameters.clear(); plan.parameter_types.clear(); plan.column_types.clear();
    plan.constants.clear(); plan.bytes.clear(); plan.names.clear(); plan.parameter_control.clear(); plan.parameter_hashes.clear(); plan.parameter_payloads.clear();
    plan.instructions.clear(); plan.register_types.clear(); plan.expressions.clear();
}
fn prepare(encoded: const u8[:], bindings: const Binding[:], w: Workspace&, ast: gs_parser::Ast&, plan: gs_binder::Plan&,
    broker: gs_memory::Broker&, lease: gs_host::Lease, options: gs_binder::Options = gs_binder::Options { mode: gs_binder::SCHEMA }) -> gs_binder::Diagnostic {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return prepare_metered(encoded,bindings,w,ast,plan,broker,lease,options,meter,context,gs_work::uninterrupted);
}
fn prepare_metered<C,Poll>(encoded: const u8[:], bindings: const Binding[:], w: Workspace&, ast: gs_parser::Ast&, plan: gs_binder::Plan&,
    broker: gs_memory::Broker&, lease: gs_host::Lease, options: gs_binder::Options, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    let need = requirements(encoded,bindings.len);
    if need.status != 0 { return gs_binder::Diagnostic { status: need.status }; }
    if lease.category != gs_memory::METADATA || !gs_host::lease_valid(broker,lease,0) { return gs_binder::Diagnostic { status: gs_binder::MISUSE }; }
    if !gs_host::lease_valid(broker,lease,need.bytes) { return gs_binder::Diagnostic { status: gs_binder::LIMIT }; }
    if w.nodes.len != 0 || w.edges.len != 0 || w.source.len != 0 || w.translated.len != 0 || w.literal_values.len != 0 ||
       ast.nodes.len != 0 || ast.tokens.len != 0 || ast.edges.len != 0 || plan.bound.len != 0 || plan.instructions.len != 0 ||
       plan.column_types.len != 0 || plan.constants.len != 0 || plan.bytes.len != 0 || plan.expressions.len != 0 {
        return gs_binder::Diagnostic { status: gs_binder::MISUSE };
    }
    if options.mode > gs_binder::DEFAULT || options.nodes < 1 || options.nodes > 262144 || options.work < 0 {
        return gs_binder::Diagnostic { status: gs_binder::MISUSE };
    }
    var diagnostic = gs_binder::Diagnostic {}; var coalesce_name: i64 = -1; var nullif_name: i64 = -1;
    fn spend(units: u64 = 1) -> bool {
        if diagnostic.status != 0 { return false; }
        return gs_work::spend(meter,context,units,Poll);
    }
    fn failure(status: i32, node: i64 = -1) {
        if diagnostic.status == 0 { diagnostic = gs_binder::Diagnostic { status: status, node: node }; }
    }
    fn token(text: const u8[:], kind: i32 = gs_lexer::IDENTIFIER) -> i64 {
        if !spend() { return -1; }
        let start = w.source.len;
        for byte in text { if !spend() { return -1; } w.source.push(byte); }
        let index = ast.tokens.len;
        ast.tokens.push(gs_lexer::Token { kind: kind, decoded_bytes: text.len as i32, start: start, end: w.source.len });
        return index;
    }
    fn node(kind: i32, tok: i64, descriptor: gs_value::Type) -> i64 {
        if tok < 0 || !spend() { return -1; }
        if ast.nodes.len >= options.nodes { failure(gs_binder::LIMIT); return -1; }
        let id = ast.nodes.len;
        ast.nodes.push(gs_parser::Node { kind: kind, token: tok, start: ast.tokens[tok].start, end: ast.tokens[tok].end, value: -1 });
        plan.bound.push(gs_binder::Bound { descriptor: descriptor, effects: gs_binder::Effects { may_error: true }, reached: true });
        return id;
    }
    fn attach(parent: i64, child: i64) {
        if parent < 0 || child < 0 || !spend() { return; }
        let edge = ast.edges.len; ast.edges.push(gs_parser::Edge { child: child });
        let last = ast.nodes[parent].last;
        if last < 0 { ast.nodes[parent].first = edge; } else { ast.edges[last].next = edge; }
        ast.nodes[parent].last = edge;
    }
    fn operator_token(operator_id: u16) -> i64 {
        if operator_id == gs_expression::ADD { return token("+",'+'); }
        if operator_id == gs_expression::SUBTRACT || operator_id == gs_expression::NEGATE { return token("-",'-'); }
        if operator_id == gs_expression::MULTIPLY { return token("*",'*'); }
        if operator_id == gs_expression::DIVIDE { return token("/",'/'); }
        if operator_id == gs_expression::REMAINDER { return token("%",'%'); }
        if operator_id == gs_expression::EQUAL { return token("=",'='); }
        if operator_id == gs_expression::NOT_EQUAL { return token("!=",gs_lexer::NOT_EQUAL); }
        if operator_id == gs_expression::LESS { return token("<",'<'); }
        if operator_id == gs_expression::LESS_EQUAL { return token("<=",gs_lexer::LESS_EQUAL); }
        if operator_id == gs_expression::GREATER { return token(">",'>'); }
        if operator_id == gs_expression::GREATER_EQUAL { return token(">=",gs_lexer::GREATER_EQUAL); }
        if operator_id == gs_expression::IS_DISTINCT || operator_id == gs_expression::IS_NULL { return token("is"); }
        if operator_id == gs_expression::BOOLEAN_AND { return token("and"); }
        if operator_id == gs_expression::BOOLEAN_OR { return token("or"); }
        if operator_id == gs_expression::BOOLEAN_NOT { return token("not"); }
        failure(gs_schema_expression::FORMAT_UNSUPPORTED); return -1;
    }
    if !gs_work::poll(meter,context,Poll) { return gs_binder::Diagnostic { status: meter.status }; }
    for i in bindings.len {
        if !spend() { return gs_binder::Diagnostic { status: meter.status }; }
        let item = bindings[i];
        if item.scope > 2 || item.object_id < 16 || item.object_id == gs_page::NULL_PAGE || item.column_id == 0 || item.column_id == gs_page::NULL_PAGE ||
           !gs_value::valid_type(item.descriptor) { return gs_binder::Diagnostic { status: gs_binder::MISUSE }; }
        if i > 0 && compare(bindings[i - 1],item.scope,item.object_id,item.column_id) >= 0 { return gs_binder::Diagnostic { status: gs_binder::MISUSE }; }
        plan.column_types.push(item.descriptor);
    }
    let admitted = gs_parser::admit_storage(ast,need.nodes * 3 + 4,0,need.nodes * 3 + 4,need.nodes * 4 + 4,need.bytes);
    if admitted != 0 { return gs_binder::Diagnostic { status: admitted }; }
    for i in need.nodes {
        if !spend() { return gs_binder::Diagnostic { status: meter.status }; }
        w.nodes.push(gs_schema_expression::Node {}); w.translated.push(-1);
        if i + 1 < need.nodes { w.edges.push(0); }
    }
    let decoded = gs_schema_expression::decode_metered(encoded,w.nodes,w.edges,meter,context,Poll);
    if decoded.status != 0 { return gs_binder::Diagnostic { status: decoded.status }; }
    let dummy_token = token(""); var dummy_name: i64 = -1;
    if meter.status != 0 || diagnostic.status != 0 { return gs_binder::Diagnostic { status: if meter.status != 0 { meter.status } else { diagnostic.status } }; }
    for i in need.nodes {
        if !spend() { return gs_binder::Diagnostic { status: meter.status }; }
        let source = w.nodes[i]; let atom = encoded[source.atom..source.atom + source.atom_length];
        var kind = gs_parser::LITERAL; var tok = dummy_token; var operator_id: u16 = 0;
        if source.opcode == gs_schema_expression::COLUMN { kind = gs_parser::NAME; }
        else if source.opcode == gs_schema_expression::CAST { kind = gs_parser::CAST_EXPR; }
        else if source.opcode == gs_schema_expression::UNARY || source.opcode == gs_schema_expression::BINARY {
            operator_id = gs_page::read_u16(atom,0); tok = operator_token(operator_id);
            kind = if source.opcode == gs_schema_expression::BINARY || operator_id == gs_expression::IS_NULL { gs_parser::BINARY } else { gs_parser::UNARY };
        } else if source.opcode == gs_schema_expression::CASE { kind = gs_parser::CASE_EXPR; }
        else if source.opcode >= gs_schema_expression::COALESCE { kind = gs_parser::CALL; }
        let id = node(kind,tok,source.descriptor);
        if id < 0 { return gs_binder::Diagnostic { status: if meter.status != 0 { meter.status } else { diagnostic.status } }; }
        w.translated[i] = id;
        if operator_id == gs_expression::IS_DISTINCT { ast.nodes[id].flags = 2; }
        var effects = gs_binder::Effects { may_error: source.opcode != gs_schema_expression::LITERAL };
        for j in source.child_count {
            if !spend() { return gs_binder::Diagnostic { status: meter.status }; }
            let child = w.translated[w.edges[source.children + j]];
            effects = gs_binder::combine(effects,plan.bound[child].effects);
        }
        if source.opcode == gs_schema_expression::LITERAL {
            let literal = gs_schema_expression::decode_default_metered(atom,meter,context,Poll);
            if literal.status != 0 { return gs_binder::Diagnostic { status: literal.status }; }
            plan.bound[id].literal_index = w.literal_values.len; w.literal_values.push(literal.value);
        } else if source.opcode == gs_schema_expression::COLUMN {
            let object = gs_page::read_u64(atom,0); let column = gs_page::read_u64(atom,8); let scope = gs_page::read_u16(atom,16);
            let low = find_binding_metered(bindings,scope,object,column,meter,context,Poll);
            if meter.status != 0 { return gs_binder::Diagnostic { status: meter.status }; }
            if low < 0 || !gs_cast::identical(bindings[low].descriptor,source.descriptor) {
                return gs_binder::Diagnostic { status: gs_schema_expression::CORRUPT, node: i };
            }
            plan.bound[id].column = low; effects.row_dependent = true;
        } else if source.opcode == gs_schema_expression::CASE {
            for j in (source.child_count - 1) / 2 {
                let branch = node(gs_parser::WHEN_EXPR,dummy_token,source.descriptor);
                attach(branch,w.translated[w.edges[source.children + j * 2]]);
                attach(branch,w.translated[w.edges[source.children + j * 2 + 1]]); attach(id,branch);
            }
            let otherwise = node(gs_parser::WHEN_EXPR,dummy_token,source.descriptor);
            if otherwise >= 0 { ast.nodes[otherwise].flags = 1; }
            attach(otherwise,w.translated[w.edges[source.children + source.child_count - 1]]); attach(id,otherwise);
        } else {
            if source.opcode == gs_schema_expression::COALESCE || source.opcode == gs_schema_expression::NULLIF {
                if source.opcode == gs_schema_expression::COALESCE {
                    if coalesce_name < 0 { coalesce_name = node(gs_parser::NAME,token("coalesce"),gs_binder::unknown()); }
                    attach(id,coalesce_name);
                } else {
                    if nullif_name < 0 { nullif_name = node(gs_parser::NAME,token("nullif"),gs_binder::unknown()); }
                    attach(id,nullif_name);
                }
            } else if source.opcode == gs_schema_expression::CALL {
                if dummy_name < 0 { dummy_name = node(gs_parser::NAME,dummy_token,gs_binder::unknown()); }
                attach(id,dummy_name); plan.bound[id].function_id = gs_page::read_u16(atom,0);
                plan.bound[id].immediate = gs_page::read_u64(atom,8) as! i64;
                if plan.bound[id].function_id == gs_expression::FN_EXTRACT { attach(id,dummy_name); }
            }
            for j in source.child_count { attach(id,w.translated[w.edges[source.children + j]]); }
            if operator_id == gs_expression::IS_NULL {
                let nil = node(gs_parser::LITERAL,token("null"),source.descriptor);
                if nil >= 0 {
                    plan.bound[nil].literal_index = w.literal_values.len;
                    w.literal_values.push(gs_value::Value { descriptor: source.descriptor });
                }
                attach(id,nil);
            }
        }
        plan.bound[id].effects = effects;
        if meter.status != 0 || diagnostic.status != 0 { return gs_binder::Diagnostic { status: if meter.status != 0 { meter.status } else { diagnostic.status } }; }
    }
    let root = w.translated[need.nodes - 1]; ast.statement = root;
    if options.mode == gs_binder::DEFAULT && plan.bound[root].effects.row_dependent { return gs_binder::Diagnostic { status: gs_binder::TYPE, node: root }; }
    plan.bound_ready = true;
    let requests = [gs_binder::Request { node: root }];
    return gs_binder::compile_literals_metered(w.source,ast,requests,w.literal_values,plan,options,meter,context,Poll);
}
