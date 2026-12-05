import .catalog;
import .schema_lower;
import .query_catalog;
import .query_index;
import .schema_sql;
import .schema_binding;
namespace gs_schema_ddl;

// SQL DDL is compiled into the existing catalog TLVs, never a parallel schema.
// Two-pass symbol collection permits forward generated references and self FKs.
// Kahn's DAG validation remains catalog-owned: https://doi.org/10.1145/368996.369025
// Binding is O(expressions * scalar binding work + columns² + constraints²).
// All variable storage is caller-admitted, flat and bounded. Expression binders
// and VM carriers are scoped owners; only encoded bytes survive each binding.
// Physical changes stay in the caller's pager statement. ANY failure requires
// statement rollback and catalog.restore_visibility before further metadata use.
struct Result {
    status: i32 = 0, subcode: u32 = 0, node: i64 = -1, start: i64 = 0, end: i64 = 0,
    object: u64 = 0, constraint: u64 = 0, bytes: i64 = 0, records: i64 = 0,
    drop: u64 = 0, rewrite: bool = false, rename: bool = false
}
struct Column {
    id: u64 = 0, ast: i64 = -1, name: gs_catalog::Span = gs_catalog::Span {},
    descriptor: gs_value::Type = gs_value::Type {}, dropped: bool = false,
    generated: u8 = 0, expression: gs_catalog::Span = gs_catalog::Span {},
    default_value: gs_catalog::Span = gs_catalog::Span {}
}
struct Constraint {
    id: u64 = 0, ast: i64 = -1, kind: u16 = 0, name: gs_catalog::Span = gs_catalog::Span {},
    columns: gs_catalog::Span = gs_catalog::Span {}, definition: gs_catalog::Span = gs_catalog::Span {},
    backing: i64 = -1, column: i64 = -1
}
struct Index {
    id: u64 = 0, root: u64 = 0, name: gs_catalog::Span = gs_catalog::Span {},
    terms: gs_catalog::Span = gs_catalog::Span {}, includes: gs_catalog::Span = gs_catalog::Span {},
    predicate: gs_catalog::Span = gs_catalog::Span {}, definition: gs_catalog::Span = gs_catalog::Span {}, unique: bool = false,
    owning: u64 = gs_catalog::MAX_ID
}
struct Dependency { object: u64 = 0, column: u64 = gs_catalog::MAX_ID, access: u32 = 0 }
struct Scratch {
    pool: u8[:], records: u8[:], offsets: i64[:], columns: Column[:],
    constraints: Constraint[:], indexes: Index[:], dependencies: Dependency[:], bindings: gs_schema_compile::Binding[:],
    names: gs_binder::ColumnBinding[:],
    defined: bool[:], arena: u8[:], lower: gs_schema_lower::Scratch
}
struct Compiler {
    sql: const u8[:], ast: gs_parser::Ast&, json: gs_json::Budget?,
    schema: gs_catalog::View, scratch: Scratch, options: gs_binder::Options,
    used: i64 = 0, written: i64 = 0, record_count: i64 = 0,
    column_count: i64 = 0, constraint_count: i64 = 0, index_count: i64 = 0,
    object: u64 = 0, next_object: u64 = 0, table_name: gs_catalog::Span = gs_catalog::Span {},
    canonical: gs_catalog::Span = gs_catalog::Span {}, table_definition: gs_catalog::Span = gs_catalog::Span {},
    expression_column: i64 = -1, expression_type: gs_value::Type = gs_value::Type {},
    diagnostic: Result = Result {},
    layouts: gs_catalog::Span = gs_catalog::Span {}, physical_root: u64 = 0, next_row: u64 = 1,
    version: u32 = 1, first_new: u64 = 0
}

// A staged, relocatable semantic IR, analogous to assembler symbol fixups:
// https://llvm.org/doxygen/classllvm_1_1MCFixup.html
// No AST, binder, Value, schema View or borrowed scratch survives preparation.
// Roots are unresolved typed allocation instructions, NOT catalog records.
const SCHEMA_CHANGED: i32 = 1009;
struct Allocation { object: u64 = 0, index: i64 = -1, kind: u32 = 0 }
const REPLACE: u8 = 0;
const METADATA: u8 = 1;
const DROP: u8 = 2;
root struct Blueprint {
    pool: u8[>..] = [], columns: Column[>..] = [], constraints: Constraint[>..] = [],
    indexes: Index[>..] = [], allocations: Allocation[>..] = [],
    session: gs_catalog::Session = gs_catalog::Session {},
    object: u64 = 0, next_object: u64 = 0, first_new: u64 = 0,
    table_name: gs_catalog::Span = gs_catalog::Span {}, definition: gs_catalog::Span = gs_catalog::Span {},
    layouts: gs_catalog::Span = gs_catalog::Span {}, root: u64 = 0, next_row: u64 = 1, version: u32 = 1,
    result: Result = Result {}, kind: u16 = 0, ready: bool = false,
    action: u8 = REPLACE, metadata: gs_catalog::Span = gs_catalog::Span {}
}
// Ordinary semantic borrow: pass by value and never retain it across mutation
// of its owning blueprint/store. Numeric spans remain local to pool.
struct View {
    pool: const u8[:], columns: const Column[:], constraints: const Constraint[:],
    indexes: const Index[:], allocations: const Allocation[:],
    session: gs_catalog::Session = gs_catalog::Session {},
    object: u64 = 0, next_object: u64 = 0, first_new: u64 = 0,
    table_name: gs_catalog::Span = gs_catalog::Span {}, definition: gs_catalog::Span = gs_catalog::Span {},
    layouts: gs_catalog::Span = gs_catalog::Span {}, root: u64 = 0, next_row: u64 = 1, version: u32 = 1,
    result: Result = Result {}, kind: u16 = 0, ready: bool = false,
    action: u8 = REPLACE, metadata: gs_catalog::Span = gs_catalog::Span {}
}
fn view(input: const Blueprint&) -> View {
    return View { pool: input.pool, columns: input.columns, constraints: input.constraints,
        indexes: input.indexes, allocations: input.allocations, session: input.session,
        object: input.object, next_object: input.next_object, first_new: input.first_new,
        table_name: input.table_name, definition: input.definition, layouts: input.layouts,
        root: input.root, next_row: input.next_row, version: input.version,
        result: input.result, kind: input.kind, ready: input.ready, action: input.action, metadata: input.metadata };
}
fn child(ast: const gs_parser::Ast&, parent: i64, ordinal: i64) -> i64 {
    if parent < 0 || parent >= ast.nodes.len || ordinal < 0 { return -1; }
    var edge = ast.nodes[parent].first;
    for i in ordinal { if edge < 0 { return -1; } edge = ast.edges[edge].next; }
    return if edge < 0 { -1 } else { ast.edges[edge].child };
}
fn fail(c: Compiler&, status: i32, node: i64 = -1, constraint: u64 = 0, subcode: u32 = 0) {
    if c.diagnostic.status != 0 { return; }
    c.diagnostic = Result { status: status, node: node, object: c.object, constraint: constraint, subcode: subcode };
    if node >= 0 && node < c.ast.nodes.len { c.diagnostic.start = c.ast.nodes[node].start; c.diagnostic.end = c.ast.nodes[node].end; }
}
fn bytes(pool: const u8[:], span: gs_catalog::Span) -> const u8[:] { return pool[span.offset..span.offset + span.length]; }
fn reserve<C,Poll>(c: Compiler&, count: i64, meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    if c.diagnostic.status != 0 { return gs_catalog::Span {}; }
    if count < 0 || count > c.scratch.pool.len - c.used { fail(c,gs_catalog::LIMIT); return gs_catalog::Span {}; }
    if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status); return gs_catalog::Span {}; }
    let span = gs_catalog::Span { c.used,count }; c.used += count;
    for i in span.offset..c.used {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status); return gs_catalog::Span {}; }
        c.scratch.pool[i] = 0;
    }
    return span;
}
fn append<C,Poll>(c: Compiler&, input: const u8[:], meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    let span = reserve(c,input.len,meter,context,Poll);
    if c.diagnostic.status == 0 { c.scratch.pool[span.offset..span.offset + span.length].move_from(input); } return span;
}
fn number<C,Poll>(c: Compiler&, value: u64, width: i64, meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    let span = reserve(c,width,meter,context,Poll);
    if c.diagnostic.status == 0 { let status = gs_page::write_uint_le(c.scratch.pool,span.offset,width,value); if status != 0 { fail(c,status); } }
    return span;
}
fn identifier<C,Poll>(c: Compiler&, node: i64, meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    if node < 0 || node >= c.ast.nodes.len { fail(c,gs_catalog::MISUSE,node); return gs_catalog::Span {}; }
    let token = c.ast.tokens[c.ast.nodes[node].token]; let quoted = token.kind == gs_lexer::QUOTED_IDENTIFIER;
    if !quoted && token.kind != gs_lexer::IDENTIFIER { fail(c,gs_catalog::NAME,node); return gs_catalog::Span {}; }
    let length = if quoted { token.decoded_bytes as i64 } else { token.end - token.start };
    if length < 1 || length > 1024 { fail(c,gs_catalog::NAME,node); return gs_catalog::Span {}; }
    let span = reserve(c,length,meter,context,Poll); if c.diagnostic.status != 0 { return span; }
    var at = token.start + (if quoted { 1 } else { 0 }); let end = token.end - (if quoted { 1 } else { 0 }); var written: i64 = 0;
    while at < end {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,node); return span; }
        let value = c.sql[at]; c.scratch.pool[span.offset + written] = if quoted { value } else { gs_parser::lower(value) };
        written += 1; at += 1;
        if quoted && value == '"' && at < end && c.sql[at] == '"' { at += 1; }
    }
    if written != length { fail(c,gs_catalog::CORRUPT,node); } return span;
}
fn word<C,Poll>(c: Compiler&, node: i64, spelling: const u8[:], meter: gs_work::Meter&, context: C&) -> bool {
    return node >= 0 && gs_literal::word_metered(c.sql,c.ast.tokens[c.ast.nodes[node].token],spelling,meter,context,Poll);
}
fn implicit_name<C,Poll>(c: Compiler&, prefix: const u8[:], id: u64, meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    var digits: u8[20] = [0;20]; var count: i64 = 0; var value = id;
    loop { digits[count] = '0' + (value % 10) as u8; count += 1; value /= 10; if value == 0 { break; } }
    let span = reserve(c,prefix.len + count,meter,context,Poll); if c.diagnostic.status != 0 { return span; }
    c.scratch.pool[span.offset..span.offset + prefix.len].move_from(prefix);
    for i in count { c.scratch.pool[span.offset + prefix.len + i] = digits[count - i - 1]; } return span;
}
fn issue(c: Compiler&) -> u64 {
    if c.next_object == gs_page::OBJECT_ID_EXHAUSTED { fail(c,gs_catalog::LIMIT); return 0; }
    let id = c.next_object; c.next_object += 1; return id;
}
fn descriptor<C,Poll>(c: Compiler&, node: i64, meter: gs_work::Meter&, context: C&) -> gs_value::Type {
    let spellings = ["boolean","bigint","double","decimal","text","blob","date","timestamp"];
    for i in spellings.len {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,node); return gs_value::Type {}; }
        if !word(c,node,spellings[i],meter,context,Poll) { continue; }
        if i != 3 { return gs_value::Type { tag: (i + 1) as u16, collation: if i == 4 { 1 } else { 0 } }; }
        let p = child(c.ast,node,0); let s = child(c.ast,node,1);
        if p < 0 || s < 0 { fail(c,gs_binder::TYPE,node); return gs_value::Type {}; }
        let pt = c.ast.tokens[c.ast.nodes[p].token]; let st = c.ast.tokens[c.ast.nodes[s].token];
        let precision = gs_literal::integer_metered(c.sql[pt.start..pt.end],false,meter,context,Poll);
        let scale = gs_literal::integer_metered(c.sql[st.start..st.end],false,meter,context,Poll);
        if precision.status != 0 || scale.status != 0 || precision.value.integer < 1 || precision.value.integer > 18 || scale.value.integer < 0 || scale.value.integer > precision.value.integer {
            fail(c,if meter.status != 0 { meter.status } else { gs_binder::TYPE },node); return gs_value::Type {};
        }
        return gs_value::Type { tag: gs_value::DECIMAL, precision: precision.value.integer as u8, scale: scale.value.integer as u8 };
    }
    fail(c,gs_binder::TYPE,node); return gs_value::Type {};
}
fn find_column<C,Poll>(c: Compiler&, name: const u8[:], node: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    for i in c.column_count {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,node); return -1; }
        if !c.scratch.columns[i].dropped && gs_catalog::equal(bytes(c.scratch.pool,c.scratch.columns[i].name),name) { return i; }
    }
    fail(c,gs_catalog::NAME,node); return -1;
}
fn collect_columns<C,Poll>(c: Compiler&, root: i64, meter: gs_work::Meter&, context: C&) {
    var edge = c.ast.nodes[root].first;
    while edge >= 0 && c.diagnostic.status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,root); return; }
        let node = c.ast.edges[edge].child; edge = c.ast.edges[edge].next;
        if c.ast.nodes[node].kind != gs_parser::COLUMN { continue; }
        if c.column_count >= min(1024,c.scratch.columns.len) || c.column_count >= c.scratch.names.len || c.column_count >= c.scratch.bindings.len { fail(c,gs_catalog::LIMIT,node); return; }
        let name = identifier(c,child(c.ast,node,0),meter,context,Poll); let t = descriptor(c,child(c.ast,node,1),meter,context,Poll);
        var maximum: u64 = 0;
        for i in c.column_count {
            if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,node); return; }
            maximum = max(maximum,c.scratch.columns[i].id);
            if !c.scratch.columns[i].dropped && gs_catalog::equal(bytes(c.scratch.pool,c.scratch.columns[i].name),bytes(c.scratch.pool,name)) { fail(c,gs_catalog::NAME,node); return; }
        }
        if maximum >= gs_catalog::MAX_ID - 1 { fail(c,gs_catalog::LIMIT,node); return; }
        let id = maximum + 1;
        c.scratch.columns[c.column_count] = Column { id: id, ast: node, name: name, descriptor: t };
        c.scratch.bindings[c.column_count] = gs_schema_compile::Binding { object_id: c.object, column_id: id, descriptor: t };
        c.scratch.names[c.column_count] = gs_binder::ColumnBinding { name: bytes(c.scratch.pool,name), qualifier: bytes(c.scratch.pool,c.table_name), index: c.column_count, descriptor: t };
        c.column_count += 1;
    }
    if c.column_count == 0 { fail(c,gs_catalog::CONSTRAINT,root); }
}
fn expression<C,Poll>(c: Compiler&, node: i64, target: gs_value::Type, is_default: bool, meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    // The binder and borrowed VM carriers share an admitted expression scope.
    // Only encoded declarative/default bytes escape into caller scratch.
    var plan = gs_binder::Plan {};
    let request = [gs_binder::Request { node: node, context: target, assignment: target.tag != 0 }];
    var options = c.options; options.mode = if is_default { gs_binder::DEFAULT } else { gs_binder::SCHEMA };
    let columns = if is_default { 0 } else { c.column_count };
    let prepared = gs_binder::prepare_metered(c.sql,c.ast,request,c.scratch.names[..columns],gs_binder::EMPTY_MAPPINGS,plan,options,meter,context,Poll);
    if prepared.status != 0 { fail(c,prepared.status,prepared.node); return gs_catalog::Span {}; }
    c.expression_column = plan.bound[node].column; c.expression_type = plan.bound[node].descriptor;
    if is_default {
        if plan.register_types.len > c.scratch.defined.len { fail(c,gs_catalog::LIMIT,node); return gs_catalog::Span {}; }
        var constants: gs_value::Value[..] = [..plan.constants.len]; var registers: gs_value::Value[..] = [..plan.register_types.len];
        for i in plan.constants.len { constants.push(gs_value::Value {}); }
        for i in plan.register_types.len { registers.push(gs_value::Value {}); }
        let program, materialized = gs_binder::materialize(plan,0,constants);
        if materialized != 0 { fail(c,materialized,node); return gs_catalog::Span {}; }
        let clock = gs_builtin::StatementClock {};
        let value = gs_expression::execute_metered(program,constants[..0],constants[..0],registers,c.scratch.defined[..plan.register_types.len],c.scratch.arena,meter,context,c.json,clock,Poll);
        if value.status != 0 { fail(c,value.status,node,0,value.subcode); return gs_catalog::Span {}; }
        let size = gs_schema_expression::default_size_metered(value.value,meter,context,Poll);
        if size.status != 0 { fail(c,size.status,node); return gs_catalog::Span {}; }
        let span = reserve(c,size.bytes,meter,context,Poll);
        if c.diagnostic.status == 0 { let status = gs_schema_expression::encode_default_metered(value.value,c.scratch.pool[span.offset..span.offset + span.length],meter,context,Poll); if status != 0 { fail(c,status,node); } }
        return span;
    }
    let lowered = gs_schema_lower::lower_assignment_metered(c.sql,c.ast,plan,node,c.scratch.bindings[..c.column_count],target,c.scratch.lower,c.scratch.pool[c.used..],meter,context,Poll);
    if lowered.status != 0 { fail(c,lowered.status,lowered.node); return gs_catalog::Span {}; }
    let span = gs_catalog::Span { c.used,lowered.bytes }; c.used += lowered.bytes; return span;
}
fn column_expressions<C,Poll>(c: Compiler&, meter: gs_work::Meter&, context: C&) {
    for i in c.column_count {
        let node = c.scratch.columns[i].ast; if node < 0 { continue; } var edge = c.ast.nodes[node].first;
        while edge >= 0 && c.diagnostic.status == 0 {
            if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,node); return; }
            let n = c.ast.edges[edge].child; edge = c.ast.edges[edge].next;
            if c.ast.nodes[n].kind != gs_parser::CONSTRAINT { continue; }
            let generated = word(c,n,"generated",meter,context,Poll); let defaulted = word(c,n,"default",meter,context,Poll);
            if !generated && !defaulted { continue; }
            if c.scratch.columns[i].generated != 0 || c.scratch.columns[i].default_value.length != 0 { fail(c,gs_catalog::CONSTRAINT,n); return; }
            let first = child(c.ast,n,0); let value = if first >= 0 && c.ast.nodes[first].kind == gs_parser::NAME && c.ast.nodes[first].end <= c.ast.tokens[c.ast.nodes[n].token].start { child(c.ast,n,1) } else { first };
            let encoded = expression(c,value,c.scratch.columns[i].descriptor,defaulted,meter,context,Poll);
            if defaulted { c.scratch.columns[i].default_value = encoded; }
            else { c.scratch.columns[i].generated = c.ast.nodes[n].flags as u8; c.scratch.columns[i].expression = encoded; }
        }
    }
}

fn constraint_value(c: const Compiler&, node: i64) -> i64 {
    let first = child(c.ast,node,0);
    return if first >= 0 && c.ast.nodes[first].kind == gs_parser::NAME &&
        c.ast.nodes[first].end <= c.ast.tokens[c.ast.nodes[node].token].start { child(c.ast,node,1) } else { first };
}
fn column_ids<C,Poll>(c: Compiler&, list: i64, single: i64, meter: gs_work::Meter&, context: C&, maximum: i64 = 32) -> gs_catalog::Span {
    var count: i64 = 0;
    if single >= 0 { count = 1; }
    else {
        if list < 0 || c.ast.nodes[list].kind != gs_parser::LIST { fail(c,gs_catalog::CONSTRAINT,list); return gs_catalog::Span {}; }
        var edge = c.ast.nodes[list].first;
        while edge >= 0 { if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,list); return gs_catalog::Span {}; } count += 1; edge = c.ast.edges[edge].next; }
    }
    if count < 1 || count > maximum { fail(c,gs_catalog::LIMIT,list); return gs_catalog::Span {}; }
    let span = reserve(c,4 + 8 * count,meter,context,Poll); if c.diagnostic.status != 0 { return span; }
    gs_page::write_u32(c.scratch.pool,span.offset,count as u32); var edge = if list < 0 { -1 } else { c.ast.nodes[list].first };
    for i in count {
        var column = single;
        if column < 0 {
            let node = c.ast.edges[edge].child; edge = c.ast.edges[edge].next;
            let name = identifier(c,node,meter,context,Poll); column = find_column(c,bytes(c.scratch.pool,name),node,meter,context,Poll);
        }
        if c.diagnostic.status != 0 { return span; }
        let id = c.scratch.columns[column].id;
        for j in i { if gs_page::read_u64(c.scratch.pool,span.offset + 4 + 8 * j) == id { fail(c,gs_catalog::CONSTRAINT,list); return span; } }
        gs_page::write_u64(c.scratch.pool,span.offset + 4 + 8 * i,id);
    }
    return span;
}
fn simple_terms<C,Poll>(c: Compiler&, ids: gs_catalog::Span, meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    let count: i64 = gs_page::read_u32(bytes(c.scratch.pool,ids),0);
    let span = reserve(c,4 + 28 * count,meter,context,Poll); if c.diagnostic.status != 0 { return span; }
    gs_page::write_u32(c.scratch.pool,span.offset,count as u32);
    for i in count {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status); return span; }
        let id = gs_page::read_u64(bytes(c.scratch.pool,ids),4 + 8 * i); var found: i64 = -1;
        for j in c.column_count { if c.scratch.columns[j].id == id { found = j; break; } }
        if found < 0 { fail(c,gs_catalog::CORRUPT); return span; }
        let at = span.offset + 4 + 28 * i; gs_page::write_u32(c.scratch.pool,at,24);
        gs_value::encode_type(c.scratch.columns[found].descriptor,c.scratch.pool[at + 8..at + 16]);
        gs_page::write_u32(c.scratch.pool,at + 16,8); gs_page::write_u64(c.scratch.pool,at + 20,id);
    }
    return span;
}
fn backing_index<C,Poll>(c: Compiler&, ids: gs_catalog::Span, unique: bool, owner: u64, meter: gs_work::Meter&, context: C&) -> i64 {
    if c.index_count >= c.scratch.indexes.len { fail(c,gs_catalog::LIMIT); return -1; }
    let id = issue(c); let at = c.index_count; c.index_count += 1;
    let name = implicit_name(c,"__index_",id,meter,context,Poll);
    let terms = simple_terms(c,ids,meter,context,Poll); let includes = number(c,0,4,meter,context,Poll);
    c.scratch.indexes[at] = Index { id: id, name: name, terms: terms, includes: includes, unique: unique, owning: owner };
    return at;
}
fn collect_constraint<C,Poll>(c: Compiler&, node: i64, single: i64, foreign: bool, meter: gs_work::Meter&, context: C&) {
    if c.diagnostic.status != 0 { return; }
    var kind: u16 = 0;
    if word(c,node,"not",meter,context,Poll) { kind = 1; }
    else if word(c,node,"primary",meter,context,Poll) { kind = 2; }
    else if word(c,node,"unique",meter,context,Poll) { kind = 3; }
    else if word(c,node,"check",meter,context,Poll) { kind = 4; }
    else if word(c,node,"foreign",meter,context,Poll) || word(c,node,"references",meter,context,Poll) { kind = 5; }
    if kind == 0 || (kind == 5) != foreign { return; }
    if c.constraint_count >= c.scratch.constraints.len { fail(c,gs_catalog::LIMIT,node); return; }
    if kind == 2 {
        for i in c.constraint_count { if c.scratch.constraints[i].kind == 2 { fail(c,gs_catalog::CONSTRAINT,node); return; } }
    }
    let id = issue(c); let value = constraint_value(c,node); let first = child(c.ast,node,0);
    let name = if value != first { identifier(c,first,meter,context,Poll) } else { implicit_name(c,"__constraint_",id,meter,context,Poll) };
    for i in c.constraint_count { if gs_catalog::equal(bytes(c.scratch.pool,c.scratch.constraints[i].name),bytes(c.scratch.pool,name)) { fail(c,gs_catalog::NAME,node,id); return; } }
    var columns = gs_catalog::Span {}; var definition = gs_catalog::Span {}; var backing: i64 = -1;
    if kind == 4 {
        columns = number(c,0,4,meter,context,Poll); definition = expression(c,value,gs_expression::boolean_type(),false,meter,context,Poll);
    } else {
        columns = column_ids(c,if single < 0 { value } else { -1 },single,meter,context,Poll);
        if c.diagnostic.status != 0 { return; }
        if kind == 2 || kind == 5 {
            let ids = bytes(c.scratch.pool,columns); let count: i64 = gs_page::read_u32(ids,0);
            for i in count { for j in c.column_count {
                if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,node,id); return; }
                if c.scratch.columns[j].id == gs_page::read_u64(ids,4 + 8 * i) && c.scratch.columns[j].generated != 0 { fail(c,gs_catalog::CONSTRAINT,node,id); return; }
            } }
        }
        if kind == 2 || kind == 3 {
            backing = backing_index(c,columns,true,id,meter,context,Poll);
            if backing >= 0 { definition = number(c,c.scratch.indexes[backing].id,8,meter,context,Poll); }
        }
    }
    if c.diagnostic.status != 0 && c.diagnostic.constraint == 0 { c.diagnostic.constraint = id; }
    c.scratch.constraints[c.constraint_count] = Constraint { id: id, ast: node, kind: kind, name: name, columns: columns, definition: definition, backing: backing, column: single };
    c.constraint_count += 1;
}
fn collect_constraints<C,Poll>(c: Compiler&, root: i64, foreign: bool, meter: gs_work::Meter&, context: C&) {
    var edge = c.ast.nodes[root].first;
    while edge >= 0 && c.diagnostic.status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,root); return; }
        let node = c.ast.edges[edge].child; edge = c.ast.edges[edge].next;
        if c.ast.nodes[node].kind == gs_parser::CONSTRAINT { collect_constraint(c,node,-1,foreign,meter,context,Poll); }
        if c.ast.nodes[node].kind != gs_parser::COLUMN { continue; }
        var column: i64 = -1;
        for i in c.column_count { if c.scratch.columns[i].ast == node { column = i; break; } }
        var constraints = c.ast.nodes[node].first;
        while constraints >= 0 && c.diagnostic.status == 0 {
            let n = c.ast.edges[constraints].child; constraints = c.ast.edges[constraints].next;
            if c.ast.nodes[n].kind == gs_parser::CONSTRAINT { collect_constraint(c,n,column,foreign,meter,context,Poll); }
        }
    }
}
fn action<C,Poll>(c: Compiler&, node: i64, meter: gs_work::Meter&, context: C&) -> u8 {
    let token = c.ast.nodes[node].token + 2;
    if token >= c.ast.tokens.len { fail(c,gs_catalog::CORRUPT,node); return 0; }
    if gs_literal::word_metered(c.sql,c.ast.tokens[token],"restrict",meter,context,Poll) { return 1; }
    if gs_literal::word_metered(c.sql,c.ast.tokens[token],"cascade",meter,context,Poll) { return 2; }
    if gs_literal::word_metered(c.sql,c.ast.tokens[token],"set",meter,context,Poll) { return 3; }
    return 0;
}
fn bind_foreign<C,Poll>(c: Compiler&, at: i64, meter: gs_work::Meter&, context: C&) {
    let con = c.scratch.constraints[at]; if con.kind != 5 { return; }
    let value = constraint_value(c,con.ast);
    let reference = if c.ast.nodes[value].kind == gs_parser::REFERENCES { value } else { child(c.ast,con.ast,if child(c.ast,con.ast,0) == value { 1 } else { 2 }) };
    if reference < 0 || c.ast.nodes[reference].kind != gs_parser::REFERENCES { fail(c,gs_catalog::CORRUPT,con.ast,con.id); return; }
    let parent_name = identifier(c,child(c.ast,reference,0),meter,context,Poll);
    var parent = c.object; var parent_constraint: u64 = 0; var parent_ids = gs_catalog::Span {};
    let names = child(c.ast,reference,1); let child_ids = bytes(c.scratch.pool,con.columns); let count: i64 = gs_page::read_u32(child_ids,0);
    if gs_catalog::equal(bytes(c.scratch.pool,parent_name),bytes(c.scratch.pool,c.table_name)) {
        parent_ids = column_ids(c,names,-1,meter,context,Poll);
        for i in c.constraint_count {
            let candidate = c.scratch.constraints[i];
            if (candidate.kind == 2 || candidate.kind == 3) && gs_catalog::equal(bytes(c.scratch.pool,candidate.columns),bytes(c.scratch.pool,parent_ids)) { parent_constraint = candidate.id; break; }
        }
        if c.diagnostic.status != 0 { return; }
        let ids = bytes(c.scratch.pool,parent_ids);
        for i in count {
            let child_id = gs_page::read_u64(child_ids,4 + 8 * i); let parent_id = if ids.len == child_ids.len { gs_page::read_u64(ids,4 + 8 * i) } else { 0 };
            var a: i64 = -1; var b: i64 = -1;
            for j in c.column_count { if c.scratch.columns[j].id == child_id { a = j; } if c.scratch.columns[j].id == parent_id { b = j; } }
            if a < 0 || b < 0 || c.scratch.columns[b].generated != 0 || !gs_cast::identical(c.scratch.columns[a].descriptor,c.scratch.columns[b].descriptor) { fail(c,gs_catalog::CONSTRAINT,con.ast,con.id); return; }
        }
    } else {
        let resolved = gs_catalog::resolve_name_metered(c.schema,gs_catalog::Name { bytes: bytes(c.scratch.pool,parent_name), quoted: true },gs_catalog::TABLE,0,meter,context,Poll);
        if resolved.status != 0 { fail(c,resolved.status,con.ast,con.id); return; } parent = resolved.id;
        let encoded = gs_catalog::lookup_id(c.schema,parent); let record = gs_query_catalog::record_view(encoded,meter,context,Poll);
        if record.status != 0 { fail(c,record.status,con.ast,con.id); return; }
        let columns = gs_catalog::data(encoded,record,103);
        parent_ids = reserve(c,4 + 8 * count,meter,context,Poll); if c.diagnostic.status != 0 { return; }
        gs_page::write_u32(c.scratch.pool,parent_ids.offset,count as u32); var edge = c.ast.nodes[names].first;
        for i in count {
            if edge < 0 { fail(c,gs_catalog::CONSTRAINT,con.ast,con.id); return; }
            let n = c.ast.edges[edge].child; edge = c.ast.edges[edge].next; let name = identifier(c,n,meter,context,Poll);
            var cursor = gs_catalog::list(columns,1024); var found = gs_catalog::Column { status: gs_catalog::NOT_FOUND };
            for j in cursor.count {
                let span = gs_catalog::next(columns,cursor); let item = columns[span.offset..span.offset + span.length];
                let column = gs_catalog::decode_column_metered(item,meter,context,Poll);
                if column.status != 0 { fail(c,column.status,n,con.id); return; }
                if !column.dropped && gs_catalog::equal(item[column.name.offset..column.name.offset + column.name.length],bytes(c.scratch.pool,name)) { found = column; break; }
            }
            var child: i64 = -1; for j in c.column_count { if c.scratch.columns[j].id == gs_page::read_u64(child_ids,4 + 8 * i) { child = j; break; } }
            if found.status != 0 || child < 0 || found.generated != 0 || !gs_cast::identical(c.scratch.columns[child].descriptor,found.descriptor) { fail(c,gs_catalog::CONSTRAINT,n,con.id); return; }
            gs_page::write_u64(c.scratch.pool,parent_ids.offset + 4 + 8 * i,found.id);
        }
        if edge >= 0 { fail(c,gs_catalog::CONSTRAINT,con.ast,con.id); return; }
        for entry in c.schema.entries {
            if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,con.ast,con.id); return; }
            if entry.kind != gs_catalog::CONSTRAINT_OBJECT { continue; }
            let item = c.schema.bytes[entry.offset..entry.offset + entry.length]; let r = gs_query_catalog::record_view(item,meter,context,Poll);
            if r.status != 0 { fail(c,r.status,con.ast,con.id); return; }
            let kind = gs_page::read_u16(gs_catalog::data(item,r,120),0);
            if (kind == 2 || kind == 3) && gs_page::read_u64(gs_catalog::data(item,r,121),0) == parent && gs_catalog::equal(gs_catalog::data(item,r,122),bytes(c.scratch.pool,parent_ids)) { parent_constraint = r.id; break; }
        }
    }
    if parent_constraint == 0 { fail(c,gs_catalog::CONSTRAINT,con.ast,con.id); return; }
    var delete: u8 = 0; var update: u8 = 0; var deferral: u8 = 0; var edge = c.ast.nodes[reference].first;
    while edge >= 0 {
        let n = c.ast.edges[edge].child; edge = c.ast.edges[edge].next;
        if c.ast.nodes[n].kind != gs_parser::FK_OPTION { continue; }
        if c.ast.nodes[n].flags == 1 { delete = action(c,n,meter,context,Poll); }
        if c.ast.nodes[n].flags == 2 { update = action(c,n,meter,context,Poll); }
        if c.ast.nodes[n].flags == 4 { deferral = 1; }
    }
    var backing: i64 = -1;
    // Equality probes admit a full simple-column prefix regardless of suffix.
    // Reuse its real tree rather than allocating a redundant hidden index.
    for i in c.index_count {
        let index = c.scratch.indexes[i]; if index.predicate.length != 0 { continue; }
        let terms = bytes(c.scratch.pool,index.terms); var cursor = gs_catalog::list(terms,32); if cursor.count < count { continue; }
        var matches = true;
        for j in count {
            if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,con.ast,con.id); return; }
            let span = gs_catalog::next(terms,cursor); let term = terms[span.offset..span.offset + span.length];
            if term[0] != 0 || gs_page::read_u64(term,16) != gs_page::read_u64(child_ids,4 + 8 * j) { matches = false; break; }
        }
        if matches { backing = i; break; }
    }
    if backing < 0 { backing = backing_index(c,con.columns,false,con.id,meter,context,Poll); }
    if backing < 0 { return; }
    let payload = reserve(c,28 + parent_ids.length,meter,context,Poll); if c.diagnostic.status != 0 { return; }
    gs_page::write_u64(c.scratch.pool,payload.offset,parent); gs_page::write_u64(c.scratch.pool,payload.offset + 8,parent_constraint);
    gs_page::write_u64(c.scratch.pool,payload.offset + 16,c.scratch.indexes[backing].id);
    c.scratch.pool[payload.offset + 24..payload.offset + 24 + parent_ids.length].move_from(bytes(c.scratch.pool,parent_ids));
    let end = payload.offset + 24 + parent_ids.length;
    c.scratch.pool[end] = delete; c.scratch.pool[end + 1] = update; c.scratch.pool[end + 2] = deferral;
    c.scratch.constraints[at].definition = payload; c.scratch.constraints[at].backing = backing;
}

fn dependency<C,Poll>(c: Compiler&, count: i64&, object: u64, column: u64, access: u32, meter: gs_work::Meter&, context: C&) {
    for i in count {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status); return; }
        if c.scratch.dependencies[i].object == object && c.scratch.dependencies[i].column == column { c.scratch.dependencies[i].access |= access; return; }
    }
    if count >= c.scratch.dependencies.len { fail(c,gs_catalog::LIMIT); return; }
    c.scratch.dependencies[count] = Dependency { object,column,access }; count += 1;
}
fn expression_dependencies<C,Poll>(c: Compiler&, count: i64&, encoded: gs_catalog::Span, meter: gs_work::Meter&, context: C&) {
    if encoded.length == 0 || c.diagnostic.status != 0 { return; }
    let source = bytes(c.scratch.pool,encoded);
    let decoded = gs_schema_expression::decode_metered(source,c.scratch.lower.nodes,c.scratch.lower.edges,meter,context,Poll);
    if decoded.status != 0 { fail(c,decoded.status); return; }
    for i in decoded.nodes {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status); return; }
        let node = c.scratch.lower.nodes[i]; if node.opcode != gs_schema_expression::COLUMN { continue; }
        dependency(c,count,gs_page::read_u64(source,node.atom),gs_page::read_u64(source,node.atom + 8),gs_catalog::READ | gs_catalog::STRUCTURAL,meter,context,Poll);
    }
}
fn dependencies<C,Poll>(c: Compiler&, kind: u16, at: i64, meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    var count: i64 = 0;
    if kind != gs_catalog::TABLE { dependency(c,count,c.object,gs_catalog::MAX_ID,gs_catalog::STRUCTURAL,meter,context,Poll); }
    if kind == gs_catalog::INDEX {
        let index = c.scratch.indexes[at]; let terms = bytes(c.scratch.pool,index.terms); var cursor = gs_catalog::list(terms,32);
        for i in cursor.count {
            let span = gs_catalog::next(terms,cursor); let item = terms[span.offset..span.offset + span.length];
            if item[0] == 0 { dependency(c,count,c.object,gs_page::read_u64(item,16),gs_catalog::READ | gs_catalog::STRUCTURAL,meter,context,Poll); }
            else { expression_dependencies(c,count,gs_catalog::Span { index.terms.offset + span.offset + 16,span.length - 16 },meter,context,Poll); }
        }
        let includes = bytes(c.scratch.pool,index.includes); let included: i64 = gs_page::read_u32(includes,0);
        for i in included { dependency(c,count,c.object,gs_page::read_u64(includes,4 + 8 * i),gs_catalog::READ | gs_catalog::STRUCTURAL,meter,context,Poll); }
        expression_dependencies(c,count,index.predicate,meter,context,Poll);
    }
    if kind == gs_catalog::CONSTRAINT_OBJECT {
        let con = c.scratch.constraints[at]; let ids = bytes(c.scratch.pool,con.columns); let n: i64 = gs_page::read_u32(ids,0);
        for i in n { dependency(c,count,c.object,gs_page::read_u64(ids,4 + 8 * i),gs_catalog::READ | gs_catalog::STRUCTURAL,meter,context,Poll); }
        if con.kind == 4 { expression_dependencies(c,count,con.definition,meter,context,Poll); }
        if con.kind == 2 || con.kind == 3 { dependency(c,count,gs_page::read_u64(bytes(c.scratch.pool,con.definition),0),gs_catalog::MAX_ID,gs_catalog::STRUCTURAL,meter,context,Poll); }
        if con.kind == 5 {
            let def = bytes(c.scratch.pool,con.definition);
            dependency(c,count,gs_page::read_u64(def,0),gs_catalog::MAX_ID,gs_catalog::STRUCTURAL,meter,context,Poll);
            dependency(c,count,gs_page::read_u64(def,8),gs_catalog::MAX_ID,gs_catalog::STRUCTURAL,meter,context,Poll);
            dependency(c,count,gs_page::read_u64(def,16),gs_catalog::MAX_ID,gs_catalog::STRUCTURAL,meter,context,Poll);
            for i in n { dependency(c,count,gs_page::read_u64(def,0),gs_page::read_u64(def,28 + 8 * i),gs_catalog::READ | gs_catalog::STRUCTURAL,meter,context,Poll); }
        }
    }
    let span = reserve(c,4 + 28 * count,meter,context,Poll); if c.diagnostic.status != 0 { return span; }
    gs_page::write_u32(c.scratch.pool,span.offset,count as u32);
    for i in count {
        let dep = c.scratch.dependencies[i]; let at = span.offset + 4 + 28 * i;
        gs_page::write_u32(c.scratch.pool,at,24); gs_page::write_u64(c.scratch.pool,at + 4,dep.object);
        gs_page::write_u64(c.scratch.pool,at + 12,dep.column); gs_page::write_u32(c.scratch.pool,at + 20,dep.access);
    }
    return span;
}
fn field(fields: gs_catalog::Field[:], at: i64, tag: u16, span: gs_catalog::Span) {
    fields[at] = gs_catalog::Field { tag,span.offset,span.length };
}
fn common<C,Poll>(c: Compiler&, fields: gs_catalog::Field[:], id: u64, kind: u16, at: i64, name: gs_catalog::Span, meter: gs_work::Meter&, context: C&) {
    field(fields,0,1,name); field(fields,1,2,number(c,id - 15,8,meter,context,Poll));
    field(fields,2,3,number(c,1,4,meter,context,Poll)); field(fields,3,4,if c.canonical.length != 0 { c.canonical } else { append(c,c.sql,meter,context,Poll) });
    field(fields,4,5,dependencies(c,kind,at,meter,context,Poll));
}
fn emit<C,Poll>(c: Compiler&, kind: u16, id: u64, fields: const gs_catalog::Field[:], meter: gs_work::Meter&, context: C&) {
    if c.diagnostic.status != 0 { return; }
    if c.record_count + 1 >= c.scratch.offsets.len { fail(c,gs_catalog::LIMIT); return; }
    let result = gs_catalog::encode_metered(kind,id,fields,c.scratch.pool[..c.used],c.scratch.records[c.written..],meter,context,Poll);
    if result.status != 0 { fail(c,result.status); return; }
    c.scratch.offsets[c.record_count] = c.written; c.written += result.bytes; c.record_count += 1;
    c.scratch.offsets[c.record_count] = c.written;
}
fn encoded_columns<C,Poll>(c: Compiler&, meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    var total: i64 = 4;
    for i in c.column_count { let col = c.scratch.columns[i]; total += 40 + col.name.length + col.default_value.length + col.expression.length; }
    let span = reserve(c,total,meter,context,Poll); if c.diagnostic.status != 0 { return span; }
    gs_page::write_u32(c.scratch.pool,span.offset,c.column_count as u32); var at = span.offset + 4;
    for i in c.column_count {
        let col = c.scratch.columns[i]; let length = 36 + col.name.length + col.default_value.length + col.expression.length;
        gs_page::write_u32(c.scratch.pool,at,length as u32); at += 4;
        gs_page::write_u64(c.scratch.pool,at,col.id); gs_page::write_u32(c.scratch.pool,at + 8,if col.dropped { 1 } else { 0 });
        gs_value::encode_type(col.descriptor,c.scratch.pool[at + 12..at + 20]); gs_page::write_u32(c.scratch.pool,at + 20,col.name.length as u32);
        c.scratch.pool[at + 24..at + 24 + col.name.length].move_from(bytes(c.scratch.pool,col.name)); at += 24 + col.name.length;
        gs_page::write_u32(c.scratch.pool,at,col.default_value.length as u32); at += 4;
        c.scratch.pool[at..at + col.default_value.length].move_from(bytes(c.scratch.pool,col.default_value)); at += col.default_value.length;
        c.scratch.pool[at] = col.generated; gs_page::write_u32(c.scratch.pool,at + 4,col.expression.length as u32); at += 8;
        c.scratch.pool[at..at + col.expression.length].move_from(bytes(c.scratch.pool,col.expression)); at += col.expression.length;
    }
    return span;
}
fn current_layout<C,Poll>(c: Compiler&, version: u32, meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    var count: i64 = 0; for i in c.column_count { if !c.scratch.columns[i].dropped && c.scratch.columns[i].generated != 2 { count += 1; } }
    let span = reserve(c,8 + 8 * count,meter,context,Poll); if c.diagnostic.status != 0 { return span; }
    gs_page::write_u32(c.scratch.pool,span.offset,version); gs_page::write_u16(c.scratch.pool,span.offset + 4,count as u16);
    var at = span.offset + 8; for i in c.column_count {
        let col = c.scratch.columns[i]; if col.dropped || col.generated == 2 { continue; }
        gs_page::write_u64(c.scratch.pool,at,col.id); at += 8;
    } return span;
}
fn table_record<C,Poll>(c: Compiler&, root: u64, next_row: u64, version: u32, layouts: gs_catalog::Span, meter: gs_work::Meter&, context: C&) {
    if c.table_definition.length == 0 { canonical_table(c,meter,context,Poll); } else { c.canonical = c.table_definition; }
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; common(c,fields,c.object,gs_catalog::TABLE,-1,c.table_name,meter,context,Poll);
    field(fields,5,100,number(c,root,8,meter,context,Poll)); field(fields,6,101,number(c,next_row,8,meter,context,Poll));
    field(fields,7,102,number(c,version,4,meter,context,Poll)); field(fields,8,103,encoded_columns(c,meter,context,Poll)); field(fields,9,104,layouts);
    let ids = reserve(c,4 + c.constraint_count * 8,meter,context,Poll); if c.diagnostic.status != 0 { return; }
    gs_page::write_u32(c.scratch.pool,ids.offset,c.constraint_count as u32);
    for i in c.constraint_count { gs_page::write_u64(c.scratch.pool,ids.offset + 4 + i * 8,c.scratch.constraints[i].id); }
    field(fields,10,105,ids); emit(c,gs_catalog::TABLE,c.object,fields,meter,context,Poll);
}
fn index_record<C,Poll>(c: Compiler&, at: i64, meter: gs_work::Meter&, context: C&) {
    if c.scratch.indexes[at].definition.length == 0 { canonical_index(c,at,meter,context,Poll); }
    else { c.canonical = c.scratch.indexes[at].definition; }
    let index = c.scratch.indexes[at]; var fields: gs_catalog::Field[12] = [gs_catalog::Field {};12];
    common(c,fields,index.id,gs_catalog::INDEX,at,index.name,meter,context,Poll);
    field(fields,5,110,number(c,c.object,8,meter,context,Poll)); field(fields,6,111,number(c,index.root,8,meter,context,Poll));
    field(fields,7,112,index.terms); field(fields,8,113,number(c,if index.unique { 1 } else { 0 },4,meter,context,Poll));
    field(fields,9,114,number(c,index.owning,8,meter,context,Poll)); var count: i64 = 11;
    if index.predicate.length != 0 { field(fields,10,115,index.predicate); field(fields,11,116,index.includes); count = 12; }
    else { field(fields,10,116,index.includes); }
    emit(c,gs_catalog::INDEX,index.id,fields[..count],meter,context,Poll);
}
fn constraint_record<C,Poll>(c: Compiler&, at: i64, meter: gs_work::Meter&, context: C&) {
    if c.table_definition.length == 0 { canonical_table(c,meter,context,Poll); } else { c.canonical = c.table_definition; }
    let con = c.scratch.constraints[at]; var fields: gs_catalog::Field[9] = [gs_catalog::Field {};9];
    common(c,fields,con.id,gs_catalog::CONSTRAINT_OBJECT,at,con.name,meter,context,Poll);
    field(fields,5,120,number(c,con.kind as u64,2,meter,context,Poll)); field(fields,6,121,number(c,c.object,8,meter,context,Poll));
    field(fields,7,122,con.columns); field(fields,8,123,con.definition); emit(c,gs_catalog::CONSTRAINT_OBJECT,con.id,fields,meter,context,Poll);
}

// Admission covers retained scalar builder backing (including geometric growth)
// and the complete caller scratch. The parser owner has its independent lease.
// This conservative bound is O(AST nodes + SQL bytes + supplied scratch).
fn requirements(c: const Compiler&) -> u64 {
    let s = c.scratch;
    return 65536 + c.ast.nodes.len as u64 * 8192 + c.sql.len as u64 * 16 +
        gs_parser::array_storage(s.pool.len,0 as u8) + gs_parser::array_storage(s.records.len,0 as u8) +
        gs_parser::array_storage(s.offsets.len,0 as i64) + gs_parser::array_storage(s.columns.len,Column {}) +
        gs_parser::array_storage(s.constraints.len,Constraint {}) + gs_parser::array_storage(s.indexes.len,Index {}) +
        gs_parser::array_storage(s.dependencies.len,Dependency {}) +
        gs_parser::array_storage(s.bindings.len,gs_schema_compile::Binding {}) +
        // Borrow-bearing carriers have no wire image. Padded capacity units
        // account their descriptors and slice headers, not referenced payload.
        gs_parser::array_storage_bytes(s.names.len,128) +
        gs_parser::array_storage_bytes(s.defined.len,256) +
        gs_parser::array_storage(s.defined.len,false) + gs_parser::array_storage(s.arena.len,0 as u8) +
        gs_parser::array_storage(s.lower.nodes.len,gs_schema_expression::Node {}) + gs_parser::array_storage(s.lower.edges.len,0 as u32) +
        gs_parser::array_storage(s.lower.atoms.len,0 as u8) + gs_parser::array_storage(s.lower.children.len,0 as u32) +
        gs_parser::array_storage(s.lower.literal.len,0 as u8);
}
fn prepare_requirements(c: const Compiler&) -> u64 {
    let s = c.scratch;
    return requirements(c) + gs_parser::array_storage(s.pool.len,0 as u8) +
        gs_parser::array_storage(s.columns.len,Column {}) + gs_parser::array_storage(s.constraints.len,Constraint {}) +
        gs_parser::array_storage(s.indexes.len,Index {}) + gs_parser::array_storage(s.indexes.len + 1,Allocation {});
}
fn admitted(c: Compiler&, broker: gs_memory::Broker&, lease: gs_host::Lease) -> bool {
    if c.ast.statement < 0 || c.ast.statement >= c.ast.nodes.len || c.sql.len < 1 || c.sql.len > 1048576 ||
       c.ast.nodes.len > 262144 || c.used != 0 || c.written != 0 || c.column_count != 0 || c.constraint_count != 0 ||
       c.index_count != 0 || c.record_count != 0 || c.diagnostic.status != 0 || !gs_page::valid_next_object_id(c.next_object) {
        fail(c,gs_catalog::MISUSE); return false;
    }
    if lease.category != gs_memory::METADATA || !gs_host::lease_valid(broker,lease,requirements(c)) { fail(c,gs_catalog::LIMIT); return false; }
    return true;
}
fn allocate_tree<C,Poll>(c: Compiler&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, object: u64, kind: u32,
    meter: gs_work::Meter&, context: C&) -> u64 {
    if c.diagnostic.status != 0 { return 0; }
    let entered = gs_query_index::enter(pager,db,meter); if entered != 0 { fail(c,entered); return 0; }
    let tree = gs_btree::create(pager,broker,db,object,kind); gs_query_index::leave(pager,db,meter);
    if tree.status != 0 { fail(c,tree.status); return 0; } return tree.tree.root;
}
fn complete(c: const Compiler&) -> Result {
    if c.diagnostic.status != 0 { return c.diagnostic; }
    return Result { object: c.object, bytes: c.written, records: c.record_count };
}
// Pure binding leaves; the public preparation admission/ownership boundary is
// below. The verifier continues using the same scalar/collection leaf APIs.
fn bind_table_metered<C,Poll>(c: Compiler&, meter: gs_work::Meter&, context: C&) -> Result {
    let root = c.ast.statement;
    c.object = issue(c); c.table_name = identifier(c,child(c.ast,root,0),meter,context,Poll);
    if c.diagnostic.status != 0 { return c.diagnostic; }
    let existing = namespace_name(c,bytes(c.scratch.pool,c.table_name),meter,context,Poll);
    if existing.status == 0 {
        if c.ast.nodes[root].flags == 1 { return Result { object: existing.id }; }
        fail(c,gs_catalog::NAME,root); return c.diagnostic;
    }
    if existing.status != gs_catalog::NOT_FOUND { fail(c,existing.status,root); return c.diagnostic; }
    collect_columns(c,root,meter,context,Poll); if c.diagnostic.status != 0 { return c.diagnostic; }
    column_expressions(c,meter,context,Poll); if c.diagnostic.status != 0 { return c.diagnostic; }
    collect_constraints(c,root,false,meter,context,Poll); collect_constraints(c,root,true,meter,context,Poll);
    for i in c.constraint_count { bind_foreign(c,i,meter,context,Poll); if c.diagnostic.status != 0 { return c.diagnostic; } }
    c.first_new = c.object + 1;
    let layout = current_layout(c,1,meter,context,Poll); let layouts = reserve(c,8 + layout.length,meter,context,Poll);
    if c.diagnostic.status != 0 { return c.diagnostic; }
    gs_page::write_u32(c.scratch.pool,layouts.offset,1); gs_page::write_u32(c.scratch.pool,layouts.offset + 4,layout.length as u32);
    c.scratch.pool[layouts.offset + 8..layouts.offset + layouts.length].move_from(bytes(c.scratch.pool,layout));
    c.layouts = layouts;
    canonical_table(c,meter,context,Poll);
    return complete(c);
}
fn import_columns<C,Poll>(c: Compiler&, table: const u8[:], record: gs_catalog::Record, meter: gs_work::Meter&, context: C&) {
    let encoded = gs_catalog::data(table,record,103); var cursor = gs_catalog::list(encoded,1024);
    if cursor.status != 0 { fail(c,cursor.status); return; }
    if cursor.count > c.scratch.columns.len || cursor.count > c.scratch.names.len || cursor.count > c.scratch.bindings.len { fail(c,gs_catalog::LIMIT); return; }
    for i in cursor.count {
        let span = gs_catalog::next(encoded,cursor); let item = encoded[span.offset..span.offset + span.length];
        let col = gs_catalog::decode_column_metered(item,meter,context,Poll); if col.status != 0 { fail(c,col.status); return; }
        let name = append(c,item[col.name.offset..col.name.offset + col.name.length],meter,context,Poll);
        let defaulted = append(c,item[col.default_value.offset..col.default_value.offset + col.default_value.length],meter,context,Poll);
        let generated = append(c,item[col.expression.offset..col.expression.offset + col.expression.length],meter,context,Poll);
        c.scratch.columns[i] = Column { id: col.id, name: name, descriptor: col.descriptor, dropped: col.dropped, generated: col.generated, expression: generated, default_value: defaulted };
        c.scratch.bindings[i] = gs_schema_compile::Binding { object_id: c.object, column_id: col.id, descriptor: col.descriptor };
        c.scratch.names[i] = gs_binder::ColumnBinding { name: if col.dropped { "" } else { bytes(c.scratch.pool,name) }, qualifier: bytes(c.scratch.pool,c.table_name), index: i, descriptor: col.descriptor };
        c.column_count += 1;
    }
}
struct Term { column: i64 = -1, descriptor: gs_value::Type = gs_value::Type {}, descending: bool = false, expression: gs_catalog::Span = gs_catalog::Span {} }
fn compile_index_terms<C,Poll>(c: Compiler&, node: i64, meter: gs_work::Meter&, context: C&) -> gs_catalog::Span {
    var terms: Term[32] = [Term {};32]; var count: i64 = 0; var size: i64 = 4;
    var edge = c.ast.nodes[node].first;
    while edge >= 0 && c.diagnostic.status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,node); return gs_catalog::Span {}; }
        let term = c.ast.edges[edge].child; edge = c.ast.edges[edge].next;
        if count == 32 { fail(c,gs_catalog::LIMIT,term); return gs_catalog::Span {}; }
        let value = child(c.ast,term,0); let encoded = expression(c,value,gs_binder::unknown(),false,meter,context,Poll);
        if c.diagnostic.status != 0 { return gs_catalog::Span {}; }
        let column = c.expression_column;
        terms[count] = Term { column: column, descriptor: c.expression_type, descending: (c.ast.nodes[term].flags & 2) != 0, expression: encoded };
        size += 20 + (if column >= 0 { 8 } else { encoded.length }); count += 1;
    }
    let span = reserve(c,size,meter,context,Poll); if c.diagnostic.status != 0 { return span; }
    gs_page::write_u32(c.scratch.pool,span.offset,count as u32); var at = span.offset + 4;
    for i in count {
        let term = terms[i]; let length = 16 + (if term.column >= 0 { 8 } else { term.expression.length });
        gs_page::write_u32(c.scratch.pool,at,length as u32); at += 4;
        c.scratch.pool[at] = if term.column >= 0 { 0 } else { 1 }; c.scratch.pool[at + 1] = if term.descending { 1 } else { 0 }; c.scratch.pool[at + 2] = c.scratch.pool[at + 1];
        gs_value::encode_type(term.descriptor,c.scratch.pool[at + 4..at + 12]); gs_page::write_u32(c.scratch.pool,at + 12,(length - 16) as u32);
        if term.column >= 0 { gs_page::write_u64(c.scratch.pool,at + 16,c.scratch.columns[term.column].id); }
        else { c.scratch.pool[at + 16..at + length].move_from(bytes(c.scratch.pool,term.expression)); } at += length;
    }
    return span;
}
fn bind_index_metered<C,Poll>(c: Compiler&, meter: gs_work::Meter&, context: C&) -> Result {
    let root = c.ast.statement;
    if c.scratch.indexes.len == 0 { fail(c,gs_catalog::LIMIT,root); return c.diagnostic; }
    let index_name = identifier(c,child(c.ast,root,0),meter,context,Poll);
    let existing = namespace_name(c,bytes(c.scratch.pool,index_name),meter,context,Poll);
    if existing.status == 0 { fail(c,gs_catalog::NAME,root); return c.diagnostic; }
    if existing.status != gs_catalog::NOT_FOUND { fail(c,existing.status,root); return c.diagnostic; }
    c.table_name = identifier(c,child(c.ast,root,1),meter,context,Poll);
    let resolved = gs_catalog::resolve_name_metered(c.schema,gs_catalog::Name { bytes: bytes(c.scratch.pool,c.table_name), quoted: true },gs_catalog::TABLE,0,meter,context,Poll);
    if resolved.status != 0 { fail(c,resolved.status,root); return c.diagnostic; } c.object = resolved.id;
    let table = gs_catalog::lookup_id(c.schema,c.object); let record = gs_query_catalog::record_view(table,meter,context,Poll);
    if record.status != 0 { fail(c,record.status,root); return c.diagnostic; }
    import_columns(c,table,record,meter,context,Poll); if c.diagnostic.status != 0 { return c.diagnostic; }
    let id = issue(c); let terms = compile_index_terms(c,child(c.ast,root,2),meter,context,Poll);
    var includes = gs_catalog::Span {}; var predicate = gs_catalog::Span {}; var edge = c.ast.nodes[root].first;
    while edge >= 0 && c.diagnostic.status == 0 {
        let node = c.ast.edges[edge].child; edge = c.ast.edges[edge].next;
        if c.ast.nodes[node].kind == gs_parser::INCLUDE { includes = column_ids(c,child(c.ast,node,0),-1,meter,context,1024,Poll); }
        if c.ast.nodes[node].kind == gs_parser::WHERE { predicate = expression(c,child(c.ast,node,0),gs_expression::boolean_type(),false,meter,context,Poll); }
    }
    if includes.length == 0 { includes = number(c,0,4,meter,context,Poll); }
    if c.diagnostic.status != 0 { return c.diagnostic; }
    c.index_count = 1; c.scratch.indexes[0] = Index { id: id, name: index_name, terms: terms, includes: includes, predicate: predicate, unique: c.ast.nodes[root].flags == 1 };
    c.first_new = id;
    var result = complete(c); result.object = id; return result;
}

fn sql_writer<C,Poll>(c: Compiler&, meter: gs_work::Meter&, context: C&) -> gs_schema_sql::Writer {
    let columns = encoded_columns(c,meter,context,Poll);
    return gs_schema_sql::Writer { schema: c.schema, table: c.object, columns: bytes(c.scratch.pool,columns), output: c.scratch.pool[c.used..],
        nodes: c.scratch.lower.nodes, edges: c.scratch.lower.edges, scalar: c.scratch.lower.literal };
}
fn sql_columns<C,Poll>(w: gs_schema_sql::Writer&, object: u64, encoded: const u8[:], meter: gs_work::Meter&, context: C&) {
    let count: i64 = gs_page::read_u32(encoded,0); gs_schema_sql::text(w,"(",meter,context,Poll);
    for i in count {
        if i > 0 { gs_schema_sql::text(w,", ",meter,context,Poll); }
        gs_schema_sql::name(w,object,gs_page::read_u64(encoded,4 + 8 * i),meter,context,Poll);
    } gs_schema_sql::text(w,")",meter,context,Poll);
}
fn sql_constraint<C,Poll>(c: Compiler&, w: gs_schema_sql::Writer&, con: Constraint, meter: gs_work::Meter&, context: C&) {
    gs_schema_sql::text(w,"CONSTRAINT ",meter,context,Poll); gs_schema_sql::quoted(w,bytes(c.scratch.pool,con.name),'"',meter,context,Poll);
    if con.kind == 1 {
        // NOT NULL has column syntax only; this branch is called by the column
        // renderer, never emitted as a table-level non-grammar constraint.
        gs_schema_sql::text(w," NOT NULL",meter,context,Poll); return;
    }
    if con.kind == 2 || con.kind == 3 {
        gs_schema_sql::text(w,if con.kind == 2 { " PRIMARY KEY " } else { " UNIQUE " },meter,context,Poll);
        sql_columns(w,c.object,bytes(c.scratch.pool,con.columns),meter,context,Poll); return;
    }
    if con.kind == 4 {
        gs_schema_sql::text(w," CHECK (",meter,context,Poll); gs_schema_sql::expression(w,bytes(c.scratch.pool,con.definition),meter,context,Poll); gs_schema_sql::text(w,")",meter,context,Poll); return;
    }
    gs_schema_sql::text(w," FOREIGN KEY ",meter,context,Poll); sql_columns(w,c.object,bytes(c.scratch.pool,con.columns),meter,context,Poll);
    gs_schema_sql::text(w," REFERENCES ",meter,context,Poll); let def = bytes(c.scratch.pool,con.definition); let parent = gs_page::read_u64(def,0);
    if parent == c.object { gs_schema_sql::quoted(w,bytes(c.scratch.pool,c.table_name),'"',meter,context,Poll); }
    else { gs_schema_sql::name(w,parent,gs_catalog::MAX_ID,meter,context,Poll); }
    sql_columns(w,parent,def[24..def.len - 4],meter,context,Poll);
    let actions: const u8[:][4] = ["NO ACTION","RESTRICT","CASCADE","SET NULL"];
    gs_schema_sql::text(w," ON DELETE ",meter,context,Poll); gs_schema_sql::text(w,actions[def[def.len - 4]],meter,context,Poll);
    gs_schema_sql::text(w," ON UPDATE ",meter,context,Poll); gs_schema_sql::text(w,actions[def[def.len - 3]],meter,context,Poll);
    gs_schema_sql::text(w,if def[def.len - 2] == 1 { " DEFERRABLE INITIALLY DEFERRED" } else { " NOT DEFERRABLE" },meter,context,Poll);
}
fn canonical_table<C,Poll>(c: Compiler&, meter: gs_work::Meter&, context: C&) {
    var w = sql_writer(c,meter,context,Poll); let start = c.used;
    if c.diagnostic.status != 0 { return; }
    gs_schema_sql::text(w,"CREATE TABLE ",meter,context,Poll); gs_schema_sql::quoted(w,bytes(c.scratch.pool,c.table_name),'"',meter,context,Poll); gs_schema_sql::text(w," (",meter,context,Poll);
    var first = true;
    for i in c.column_count {
        let col = c.scratch.columns[i]; if col.dropped { continue; }
        if !first { gs_schema_sql::text(w,", ",meter,context,Poll); } first = false;
        gs_schema_sql::quoted(w,bytes(c.scratch.pool,col.name),'"',meter,context,Poll); gs_schema_sql::text(w," ",meter,context,Poll); gs_schema_sql::descriptor(w,col.descriptor,meter,context,Poll);
        if col.default_value.length != 0 {
            let value = gs_schema_expression::decode_default_metered(bytes(c.scratch.pool,col.default_value),meter,context,Poll);
            if value.status != 0 { fail(c,value.status); return; }
            gs_schema_sql::text(w," DEFAULT ",meter,context,Poll); gs_schema_sql::literal(w,value.value,meter,context,Poll);
        }
        if col.generated != 0 {
            gs_schema_sql::text(w," GENERATED ALWAYS AS (",meter,context,Poll); gs_schema_sql::expression(w,bytes(c.scratch.pool,col.expression),meter,context,Poll);
            gs_schema_sql::text(w,if col.generated == 1 { ") STORED" } else { ") VIRTUAL" },meter,context,Poll);
        }
        for j in c.constraint_count {
            let con = c.scratch.constraints[j];
            if con.kind == 1 && gs_page::read_u64(bytes(c.scratch.pool,con.columns),4) == col.id { gs_schema_sql::text(w," ",meter,context,Poll); sql_constraint(c,w,con,meter,context,Poll); }
        }
    }
    for i in c.constraint_count {
        let con = c.scratch.constraints[i]; if con.kind == 1 { continue; }
        gs_schema_sql::text(w,", ",meter,context,Poll); sql_constraint(c,w,con,meter,context,Poll);
    }
    gs_schema_sql::text(w,")",meter,context,Poll);
    if w.status != 0 { fail(c,w.status); return; }
    c.canonical = gs_catalog::Span { start,w.used }; c.table_definition = c.canonical; c.used += w.used;
}
fn canonical_index<C,Poll>(c: Compiler&, at: i64, meter: gs_work::Meter&, context: C&) {
    var w = sql_writer(c,meter,context,Poll); let start = c.used; let index = c.scratch.indexes[at];
    if c.diagnostic.status != 0 { return; }
    gs_schema_sql::text(w,if index.unique { "CREATE UNIQUE INDEX " } else { "CREATE INDEX " },meter,context,Poll);
    gs_schema_sql::quoted(w,bytes(c.scratch.pool,index.name),'"',meter,context,Poll); gs_schema_sql::text(w," ON ",meter,context,Poll); gs_schema_sql::quoted(w,bytes(c.scratch.pool,c.table_name),'"',meter,context,Poll);
    gs_schema_sql::text(w," (",meter,context,Poll); let terms = bytes(c.scratch.pool,index.terms); var cursor = gs_catalog::list(terms,32);
    for i in cursor.count {
        if i > 0 { gs_schema_sql::text(w,", ",meter,context,Poll); }
        let span = gs_catalog::next(terms,cursor); let term = terms[span.offset..span.offset + span.length];
        if term[0] == 0 { gs_schema_sql::name(w,c.object,gs_page::read_u64(term,16),meter,context,Poll); }
        else { gs_schema_sql::expression(w,term[16..],meter,context,Poll); }
        gs_schema_sql::text(w,if term[1] == 1 { " DESC" } else { " ASC" },meter,context,Poll);
    }
    gs_schema_sql::text(w,")",meter,context,Poll);
    if gs_page::read_u32(bytes(c.scratch.pool,index.includes),0) != 0 { gs_schema_sql::text(w," INCLUDE ",meter,context,Poll); sql_columns(w,c.object,bytes(c.scratch.pool,index.includes),meter,context,Poll); }
    if index.predicate.length != 0 { gs_schema_sql::text(w," WHERE ",meter,context,Poll); gs_schema_sql::expression(w,bytes(c.scratch.pool,index.predicate),meter,context,Poll); }
    if w.status != 0 { fail(c,w.status); return; }
    c.canonical = gs_catalog::Span { start,w.used }; c.used += w.used;
}
fn import_constraints<C,Poll>(c: Compiler&, table: const u8[:], record: gs_catalog::Record, meter: gs_work::Meter&, context: C&) {
    let ids = gs_catalog::data(table,record,105); let count: i64 = gs_page::read_u32(ids,0);
    if count > c.scratch.constraints.len { fail(c,gs_catalog::LIMIT); return; }
    for i in count {
        let encoded = gs_catalog::lookup_id(c.schema,gs_page::read_u64(ids,4 + 8 * i)); let r = gs_query_catalog::record_view(encoded,meter,context,Poll);
        if r.status != 0 { fail(c,r.status); return; }
        let name = append(c,gs_catalog::data(encoded,r,1),meter,context,Poll);
        let columns = append(c,gs_catalog::data(encoded,r,122),meter,context,Poll); let definition = append(c,gs_catalog::data(encoded,r,123),meter,context,Poll);
        c.scratch.constraints[c.constraint_count] = Constraint { id: r.id, kind: gs_page::read_u16(gs_catalog::data(encoded,r,120),0), name: name, columns: columns, definition: definition };
        c.constraint_count += 1;
    }
}
fn import_indexes<C,Poll>(c: Compiler&, meter: gs_work::Meter&, context: C&) {
    for entry in c.schema.entries {
        if entry.kind != gs_catalog::INDEX { continue; }
        let encoded = c.schema.bytes[entry.offset..entry.offset + entry.length]; let r = gs_query_catalog::record_view(encoded,meter,context,Poll);
        if r.status != 0 { fail(c,r.status); return; }
        if gs_page::read_u64(gs_catalog::data(encoded,r,110),0) != c.object { continue; }
        if c.index_count >= c.scratch.indexes.len { fail(c,gs_catalog::LIMIT); return; }
        let name = append(c,gs_catalog::data(encoded,r,1),meter,context,Poll); let terms = append(c,gs_catalog::data(encoded,r,112),meter,context,Poll);
        let includes = append(c,gs_catalog::data(encoded,r,116),meter,context,Poll); let predicate = append(c,gs_catalog::data(encoded,r,115),meter,context,Poll);
        c.scratch.indexes[c.index_count] = Index { id: r.id, root: gs_page::read_u64(gs_catalog::data(encoded,r,111),0),
            name: name, terms: terms, includes: includes, predicate: predicate,
            unique: gs_page::read_u32(gs_catalog::data(encoded,r,113),0) == 1, owning: gs_page::read_u64(gs_catalog::data(encoded,r,114),0) };
        c.index_count += 1;
    }
}

fn check_column_dependencies<C,Poll>(c: Compiler&, column: u64, node: i64, meter: gs_work::Meter&, context: C&) {
    for entry in c.schema.entries {
        let encoded = c.schema.bytes[entry.offset..entry.offset + entry.length]; let r = gs_query_catalog::record_view(encoded,meter,context,Poll);
        if r.status != 0 { fail(c,r.status,node); return; }
        let deps = gs_catalog::data(encoded,r,5); var cursor = gs_catalog::list(deps,4096);
        for i in cursor.count {
            let span = gs_catalog::next(deps,cursor);
            if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status,node); return; }
            if gs_page::read_u64(deps,span.offset) == c.object && gs_page::read_u64(deps,span.offset + 8) == column { fail(c,gs_catalog::NAME,node); return; }
        }
    }
    for i in c.column_count {
        let col = c.scratch.columns[i]; if col.dropped || col.id == column || col.generated == 0 { continue; }
        let encoded = bytes(c.scratch.pool,col.expression);
        let decoded = gs_schema_expression::decode_metered(encoded,c.scratch.lower.nodes,c.scratch.lower.edges,meter,context,Poll);
        if decoded.status != 0 { fail(c,decoded.status,node); return; }
        for j in decoded.nodes {
            let n = c.scratch.lower.nodes[j];
            if n.opcode == gs_schema_expression::COLUMN && gs_page::read_u64(encoded,n.atom + 8) == column { fail(c,gs_catalog::NAME,node); return; }
        }
    }
}
// Produces the table and owned metadata replacements. For rename, caller must
// additionally regenerate external dependent tables/views/triggers using the
// prospective View (schema_binding handles views/triggers), and publish the
// complete batch together. Catalog publication enforces this obligation.
// DROP CONSTRAINT returns drop=id: pass it as catalog.publish's retirement
// argument with the tag105 replacement, atomically in the SAME statement.
// Publication never commits; failures require rollback and visibility restore.
fn bind_alter_metered<C,Poll>(c: Compiler&, meter: gs_work::Meter&, context: C&) -> Result {
    let root = c.ast.statement; let action = child(c.ast,root,1);
    if action < 0 { fail(c,gs_catalog::MISUSE,root); return c.diagnostic; }
    c.table_name = identifier(c,child(c.ast,root,0),meter,context,Poll);
    let found = gs_catalog::resolve_name_metered(c.schema,gs_catalog::Name { bytes: bytes(c.scratch.pool,c.table_name), quoted: true },gs_catalog::TABLE,0,meter,context,Poll);
    if found.status != 0 { fail(c,found.status,root); return c.diagnostic; } c.object = found.id;
    let table = gs_catalog::lookup_id(c.schema,c.object); let record = gs_query_catalog::record_view(table,meter,context,Poll);
    if record.status != 0 { fail(c,record.status,root); return c.diagnostic; }
    import_columns(c,table,record,meter,context,Poll); import_constraints(c,table,record,meter,context,Poll); import_indexes(c,meter,context,Poll);
    if c.diagnostic.status != 0 { return c.diagnostic; }
    let first_new = c.next_object; let old_columns = c.column_count; var new_layout = false; var rewrite = false; var rename = false; var drop: u64 = 0;
    if word(c,action,"add",meter,context,Poll) {
        collect_columns(c,action,meter,context,Poll); column_expressions(c,meter,context,Poll);
        collect_constraints(c,action,false,meter,context,Poll); collect_constraints(c,action,true,meter,context,Poll);
        for i in c.constraint_count { if c.scratch.constraints[i].ast >= 0 { bind_foreign(c,i,meter,context,Poll); } }
        if c.column_count > old_columns { let col = c.scratch.columns[c.column_count - 1]; new_layout = col.generated != 2; rewrite = col.generated == 1; }
    } else if word(c,action,"drop",meter,context,Poll) {
        let target = identifier(c,child(c.ast,action,0),meter,context,Poll);
        if c.ast.nodes[action].flags == 1 {
            var selected: i64 = -1;
            for i in c.constraint_count { if gs_catalog::equal(bytes(c.scratch.pool,c.scratch.constraints[i].name),bytes(c.scratch.pool,target)) { selected = i; break; } }
            if selected < 0 { fail(c,gs_catalog::NAME,action); return c.diagnostic; }
            drop = c.scratch.constraints[selected].id;
            for i in selected..c.constraint_count - 1 { c.scratch.constraints[i] = c.scratch.constraints[i + 1]; } c.constraint_count -= 1;
            var index: i64 = 0;
            while index < c.index_count {
                if c.scratch.indexes[index].owning != drop { index += 1; continue; }
                for i in index..c.index_count - 1 { c.scratch.indexes[i] = c.scratch.indexes[i + 1]; } c.index_count -= 1;
            }
        } else {
            let selected = find_column(c,bytes(c.scratch.pool,target),action,meter,context,Poll); if selected < 0 { return c.diagnostic; }
            var live: i64 = 0; for i in c.column_count { if !c.scratch.columns[i].dropped { live += 1; } }
            if live <= 1 { fail(c,gs_catalog::CONSTRAINT,action); return c.diagnostic; }
            check_column_dependencies(c,c.scratch.columns[selected].id,action,meter,context,Poll);
            new_layout = c.scratch.columns[selected].generated != 2; c.scratch.columns[selected].dropped = true;
        }
    } else if word(c,action,"rename",meter,context,Poll) {
        rename = true;
        if c.ast.nodes[action].flags == 1 { c.table_name = identifier(c,child(c.ast,action,0),meter,context,Poll); }
        else {
            let old_name = identifier(c,child(c.ast,action,0),meter,context,Poll); let selected = find_column(c,bytes(c.scratch.pool,old_name),action,meter,context,Poll);
            let replacement = identifier(c,child(c.ast,action,1),meter,context,Poll); if selected < 0 { return c.diagnostic; }
            for i in c.column_count { if i != selected && !c.scratch.columns[i].dropped && gs_catalog::equal(bytes(c.scratch.pool,c.scratch.columns[i].name),bytes(c.scratch.pool,replacement)) { fail(c,gs_catalog::NAME,action); return c.diagnostic; } }
            c.scratch.columns[selected].name = replacement;
        }
    } else { fail(c,gs_catalog::MISUSE,action); return c.diagnostic; }
    if c.diagnostic.status != 0 { return c.diagnostic; }
    var version = gs_page::read_u32(gs_catalog::data(table,record,102),0);
    let old_layouts = gs_catalog::data(table,record,104); var layouts = append(c,old_layouts,meter,context,Poll);
    if new_layout {
        if version == 4294967295 || gs_page::read_u32(old_layouts,0) >= 4096 { fail(c,gs_catalog::LIMIT,action); return c.diagnostic; } version += 1;
        let layout = current_layout(c,version,meter,context,Poll); layouts = reserve(c,old_layouts.len + 4 + layout.length,meter,context,Poll);
        if c.diagnostic.status != 0 { return c.diagnostic; }
        c.scratch.pool[layouts.offset..layouts.offset + old_layouts.len].move_from(old_layouts);
        gs_page::write_u32(c.scratch.pool,layouts.offset,gs_page::read_u32(old_layouts,0) + 1);
        gs_page::write_u32(c.scratch.pool,layouts.offset + old_layouts.len,layout.length as u32);
        c.scratch.pool[layouts.offset + old_layouts.len + 4..layouts.offset + layouts.length].move_from(bytes(c.scratch.pool,layout));
    }
    c.first_new = first_new; c.layouts = layouts; c.version = version;
    c.physical_root = gs_page::read_u64(gs_catalog::data(table,record,100),0);
    c.next_row = gs_page::read_u64(gs_catalog::data(table,record,101),0);
    canonical_table(c,meter,context,Poll);
    var result = complete(c); result.drop = drop; result.rewrite = rewrite; result.rename = rename; return result;
}

// One-shot preparation into a fresh owner. The lease must outlive the blueprint
// (including failed preparation's retained capacity), as well as caller scratch.
// Admission precedes binding/copying. Cancellation leaves ready=false; discard
// that owner before releasing its lease. No pager or write statement is needed.
fn prepare_metered<C,Poll>(c: Compiler&, output: Blueprint&, session: const gs_catalog::Session&,
    broker: gs_memory::Broker&, lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> Result {
    if output.ready || output.pool.len != 0 || output.columns.len != 0 || output.constraints.len != 0 ||
       output.indexes.len != 0 || output.allocations.len != 0 || !session.initialized || session.visibility_dirty ||
       session.db < 0 || session.next_object != c.next_object { return Result { status: gs_catalog::MISUSE }; }
    if !admitted(c,broker,lease) { return c.diagnostic; }
    if !gs_host::lease_valid(broker,lease,prepare_requirements(c)) { return Result { status: gs_catalog::LIMIT }; }
    if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
    let kind = c.ast.nodes[c.ast.statement].kind;
    var result = Result {};
    if kind == gs_parser::CREATE_TABLE { result = bind_table_metered(c,meter,context,Poll); }
    else if kind == gs_parser::CREATE_INDEX { result = bind_index_metered(c,meter,context,Poll); }
    else if kind == gs_parser::ALTER { result = bind_alter_metered(c,meter,context,Poll); }
    else if kind == gs_parser::DROP { result = resolve_drop_metered(c,meter,context,Poll); }
    else { return Result { status: gs_catalog::MISUSE }; }
    if result.status != 0 { return result; }
    if kind == gs_parser::DROP {
        output.session = session; output.object = result.object; output.next_object = session.next_object;
        output.first_new = session.next_object; output.result = result; output.action = DROP;
        if result.drop != 0 {
            let encoded = gs_catalog::lookup_id(c.schema,result.drop);
            let record = gs_catalog::decode_metered(encoded,meter,context,Poll); if record.status != 0 { return Result { status: record.status }; }
            output.kind = record.kind;
        }
        output.ready = true; return result;
    }
    let noop = kind == gs_parser::CREATE_TABLE && c.column_count == 0;
    for i in c.index_count {
        canonical_index(c,i,meter,context,Poll);
        if c.diagnostic.status != 0 { return c.diagnostic; }
        c.scratch.indexes[i].definition = c.canonical;
    }
    output.session = session; output.object = c.object;
    output.next_object = if noop { session.next_object } else { c.next_object };
    output.first_new = c.first_new; output.table_name = c.table_name; output.definition = c.table_definition;
    output.layouts = c.layouts; output.root = c.physical_root; output.next_row = c.next_row; output.version = c.version;
    output.kind = if noop { 0 } else if kind == gs_parser::CREATE_INDEX { gs_catalog::INDEX } else { gs_catalog::TABLE };
    output.result = result;
    for i in c.used {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        output.pool.push(c.scratch.pool[i]);
    }
    for i in c.column_count {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        var column = c.scratch.columns[i]; column.ast = -1; output.columns.push(column);
    }
    for i in c.constraint_count {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        var constraint = c.scratch.constraints[i]; constraint.ast = -1; output.constraints.push(constraint);
    }
    if !noop && kind == gs_parser::CREATE_TABLE {
        output.allocations.push(Allocation { object: c.object, kind: gs_page::TREE_TABLE });
    }
    for i in c.index_count {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let index = c.scratch.indexes[i]; output.indexes.push(index);
        if index.root == 0 { output.allocations.push(Allocation { object: index.id, index: i, kind: gs_page::TREE_INDEX }); }
    }
    output.ready = true; return result;
}

// Retained space is O(payload bytes + columns + constraints + indexes), with
// geometric growth included by prepare_requirements(). Preparation runs the
// existing binding/FK/catalog/canonical algorithms once, then adds a linear
// ownership copy; their name scans and dependency matching are not linear.
// Materialization never parses or binds. With Q dependency references and D
// distinct dependencies per record, it costs O(sum(Q*D) + decoded expression
// nodes + emitted bytes + new IDs*(constraints+indexes) + (indexes+1)*log S),
// where S is current schema objects, plus the real B-tree allocation cost.
// The blueprint is immutable/reusable across rollback/reset. A caller MUST
// rollback its statement on ANY error after allocation; publication and real
// row/backfill Validate remain separate, under that same statement.
fn materialize_metered<C,Poll>(input: View, session: const gs_catalog::Session&, schema: const gs_catalog::View&,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, scratch: Scratch, json: gs_json::Budget?,
    lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> Result {
    if !input.ready { return Result { status: gs_catalog::MISUSE }; }
    if !session.initialized || session.visibility_dirty || session.db != input.session.db ||
       session.schema_epoch != input.session.schema_epoch || session.generation != input.session.generation {
        return Result { status: SCHEMA_CHANGED };
    }
    let db = session.db;
    if !gs_pager::valid(pager,db) || !pager.databases[db].statement || pager.databases[db].frozen {
        return Result { status: gs_catalog::MISUSE };
    }
    if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
    let before = gs_pager::state(pager,broker,db); if before.status != 0 { return Result { status: before.status }; }
    if before.state.catalog_generation != session.generation || before.state.next_object_id != session.next_object {
        return Result { status: SCHEMA_CHANGED };
    }
    if input.action == DROP { return input.result; }
    if input.action == METADATA {
        return materialize_metadata_metered(input,session,scratch.records,scratch.offsets,meter,context,Poll);
    }
    if input.next_object < input.session.next_object ||
       input.next_object - input.session.next_object >= gs_catalog::MAX_ID - session.next_object { return Result { status: gs_catalog::LIMIT }; }
    var ast = gs_parser::Ast {};
    var c = Compiler { sql: "", ast: ast, json: json, schema: schema, scratch: scratch, options: gs_binder::Options {},
        object: relocated(input.object,input,session.next_object), next_object: session.next_object + (input.next_object - input.session.next_object),
        table_name: input.table_name, table_definition: input.definition };
    if lease.category != gs_memory::METADATA || !gs_host::lease_valid(broker,lease,requirements(c)) {
        return Result { status: gs_catalog::LIMIT };
    }
    if input.pool.len > scratch.pool.len || input.columns.len > scratch.columns.len ||
       input.constraints.len > scratch.constraints.len || input.indexes.len > scratch.indexes.len {
        return Result { status: gs_catalog::LIMIT };
    }
    for i in input.pool.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        scratch.pool[i] = input.pool[i];
    }
    for i in input.columns.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        scratch.columns[i] = input.columns[i];
    }
    for i in input.constraints.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        scratch.constraints[i] = input.constraints[i];
    }
    for i in input.indexes.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        scratch.indexes[i] = input.indexes[i];
    }
    c.used = input.pool.len; c.column_count = input.columns.len; c.constraint_count = input.constraints.len; c.index_count = input.indexes.len;
    relocate_metered(c,input,session.next_object,meter,context,Poll);
    if c.diagnostic.status != 0 { return c.diagnostic; }
    var root = input.root;
    var next_row = input.next_row;
    // Physical identities can change through DML without a schema epoch
    // change. Resolve preservation fixups from the caller's current View.
    if input.kind == gs_catalog::TABLE && input.root != 0 {
        let table = gs_catalog::lookup_id(schema,input.object);
        let record = gs_query_catalog::record_view(table,meter,context,Poll);
        if record.status != 0 { return Result { status: record.status }; }
        if record.kind != gs_catalog::TABLE { return Result { status: SCHEMA_CHANGED }; }
        root = gs_page::read_u64(gs_catalog::data(table,record,100),0);
        next_row = gs_page::read_u64(gs_catalog::data(table,record,101),0);
    }
    for i in c.index_count {
        if input.indexes[i].id >= input.first_new { continue; }
        let encoded = gs_catalog::lookup_id(schema,scratch.indexes[i].id);
        let record = gs_query_catalog::record_view(encoded,meter,context,Poll);
        if record.status != 0 { return Result { status: record.status }; }
        if record.kind != gs_catalog::INDEX { return Result { status: SCHEMA_CHANGED }; }
        scratch.indexes[i].root = gs_page::read_u64(gs_catalog::data(encoded,record,111),0);
    }
    for allocation in input.allocations {
        let physical = allocate_tree(c,pager,broker,db,relocated(allocation.object,input,session.next_object),allocation.kind,meter,context,Poll);
        if c.diagnostic.status != 0 { return c.diagnostic; }
        if allocation.index < 0 { root = physical; } else { scratch.indexes[allocation.index].root = physical; }
    }
    if input.kind == 0 { return input.result; }
    if input.kind == gs_catalog::INDEX { index_record(c,0,meter,context,Poll); }
    else {
        table_record(c,root,next_row,input.version,input.layouts,meter,context,Poll);
        let first_new = session.next_object + (input.first_new - input.session.next_object);
        for i in c.constraint_count { if scratch.constraints[i].id < first_new { constraint_record(c,i,meter,context,Poll); } }
        for i in c.index_count { if scratch.indexes[i].id < first_new { index_record(c,i,meter,context,Poll); } }
        var id = first_new;
        while id < c.next_object && c.diagnostic.status == 0 {
            if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status); break; }
            for i in c.constraint_count { if scratch.constraints[i].id == id { constraint_record(c,i,meter,context,Poll); break; } }
            for i in c.index_count { if scratch.indexes[i].id == id { index_record(c,i,meter,context,Poll); break; } }
            id += 1;
        }
    }
    var result = complete(c);
    result.object = relocated(input.result.object,input,session.next_object); result.drop = input.result.drop; result.rename = input.result.rename; result.rewrite = input.result.rewrite;
    return result;
}
fn materialize_metadata_metered<C,Poll>(input: View, session: const gs_catalog::Session&, records: u8[:], offsets: i64[:],
    meter: gs_work::Meter&, context: C&) -> Result {
    if !input.ready || input.action != METADATA || !gs_page::contains(input.pool,input.metadata.offset,input.metadata.length) ||
       !session.initialized || session.visibility_dirty || session.db != input.session.db ||
       session.schema_epoch != input.session.schema_epoch || session.generation != input.session.generation { return Result { status: SCHEMA_CHANGED }; }
    let source = bytes(input.pool,input.metadata);
    if source.len > records.len || offsets.len < 2 || session.next_object == gs_page::OBJECT_ID_EXHAUSTED { return Result { status: gs_catalog::LIMIT }; }
    let copied = gs_catalog::copy_metered(records[..source.len],source,meter,context,Poll); if copied != 0 { return Result { status: copied }; }
    let encoded = records[..source.len];
    let record = gs_catalog::decode_metered(encoded,meter,context,Poll); if record.status != 0 { return Result { status: record.status }; }
    let ordinal = gs_catalog::field(record,2);
    if !gs_work::spend(meter,context,16,Poll) { return Result { status: meter.status }; }
    gs_page::write_u64(encoded,8,session.next_object); gs_page::write_u64(encoded,ordinal.offset,session.next_object - 15);
    offsets[0] = 0; offsets[1] = source.len; return Result { object: session.next_object, bytes: source.len, records: 1 };
}

fn relocated(id: u64, input: View, base: u64) -> u64 {
    return if id >= input.session.next_object && id < input.next_object { base + (id - input.session.next_object) } else { id };
}
fn relocate_expression_metered<C,Poll>(c: Compiler&, span: gs_catalog::Span, input: View, base: u64,
    meter: gs_work::Meter&, context: C&) {
    if span.length == 0 || c.diagnostic.status != 0 { return; }
    let decoded = gs_schema_expression::decode_metered(bytes(c.scratch.pool,span),c.scratch.lower.nodes,c.scratch.lower.edges,meter,context,Poll);
    if decoded.status != 0 { fail(c,decoded.status); return; }
    for i in decoded.nodes {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status); return; }
        let node = c.scratch.lower.nodes[i]; if node.opcode != gs_schema_expression::COLUMN { continue; }
        let at = span.offset + node.atom; gs_page::write_u64(c.scratch.pool,at,relocated(gs_page::read_u64(c.scratch.pool,at),input,base));
    }
}
// ANALYZE can consume ObjectIds without changing the schema epoch. These are
// assembler-style fixups on private semantic scratch, never reservations or a
// mutation of the immutable blueprint. O(payload expression nodes + objects).
fn relocate_metered<C,Poll>(c: Compiler&, input: View, base: u64, meter: gs_work::Meter&, context: C&) {
    if base == input.session.next_object { return; }
    if input.next_object < input.session.next_object || input.next_object - input.session.next_object >= gs_catalog::MAX_ID - base {
        fail(c,gs_catalog::LIMIT); return;
    }
    for i in c.column_count { relocate_expression_metered(c,c.scratch.columns[i].expression,input,base,meter,context,Poll); }
    for i in c.constraint_count {
        let con = c.scratch.constraints[i]; c.scratch.constraints[i].id = relocated(con.id,input,base);
        if con.kind == 4 { relocate_expression_metered(c,con.definition,input,base,meter,context,Poll); }
        if con.kind == 2 || con.kind == 3 || con.kind == 5 {
            let count = if con.kind == 5 { 3 } else { 1 };
            for j in count {
                if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status); return; }
                let at = con.definition.offset + j * 8; gs_page::write_u64(c.scratch.pool,at,relocated(gs_page::read_u64(c.scratch.pool,at),input,base));
            }
        }
    }
    for i in c.index_count {
        let item = c.scratch.indexes[i]; c.scratch.indexes[i].id = relocated(item.id,input,base); c.scratch.indexes[i].owning = relocated(item.owning,input,base);
        relocate_expression_metered(c,item.predicate,input,base,meter,context,Poll);
        let terms = bytes(c.scratch.pool,item.terms); var cursor = gs_catalog::list(terms,32);
        for j in cursor.count {
            let span = gs_catalog::next(terms,cursor);
            if terms[span.offset] == 1 { relocate_expression_metered(c,gs_catalog::Span { item.terms.offset + span.offset + 16,span.length - 16 },input,base,meter,context,Poll); }
        }
    }
}

// Preserve the actual catalog codec product, not a callback, AST or shadow
// artifact. Only its outer identity/ordinal need step-time ObjectId fixups.
fn detach_metadata_metered<C,Poll>(c: Compiler&, output: Blueprint&, session: const gs_catalog::Session&, kind: u16,
    meter: gs_work::Meter&, context: C&) -> Result {
    if c.diagnostic.status != 0 { return c.diagnostic; }
    if output.ready || output.pool.len != 0 || c.record_count != 1 || (kind != gs_catalog::VIEW && kind != gs_catalog::TRIGGER) {
        return Result { status: gs_catalog::MISUSE };
    }
    for byte in c.scratch.records[..c.written] {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; } output.pool.push(byte);
    }
    output.session = session; output.object = c.object; output.next_object = c.next_object;
    output.first_new = session.next_object; output.kind = kind; output.action = METADATA;
    output.metadata = gs_catalog::Span { 0,c.written }; output.result = complete(c); output.ready = true; return output.result;
}
fn resolve_drop_metered<C,Poll>(c: Compiler&, meter: gs_work::Meter&, context: C&) -> Result {
    let root = c.ast.statement;
    if root < 0 || c.ast.nodes[root].kind != gs_parser::DROP { return Result { status: gs_catalog::MISUSE }; }
    let kind_node = child(c.ast,root,0); var kind: u16 = gs_catalog::TABLE;
    if word(c,kind_node,"index",meter,context,Poll) { kind = gs_catalog::INDEX; }
    else if word(c,kind_node,"view",meter,context,Poll) { kind = gs_catalog::VIEW; }
    else if word(c,kind_node,"trigger",meter,context,Poll) { kind = gs_catalog::TRIGGER; }
    let name = identifier(c,child(c.ast,root,1),meter,context,Poll); if c.diagnostic.status != 0 { return c.diagnostic; }
    let result = gs_catalog::resolve_name_metered(c.schema,gs_catalog::Name { bytes: bytes(c.scratch.pool,name), quoted: true },kind,0,meter,context,Poll);
    if result.status == gs_catalog::NOT_FOUND && c.ast.nodes[root].flags == 1 { return Result {}; }
    return Result { status: result.status, object: result.id, drop: result.id };
}

// Encode real compiler outputs into the one catalog wire contract. Existing
// objects pass their stable ID; zero issues the next transactional ObjectId.
fn encode_view_metered<C,Poll>(c: Compiler&, definition: gs_schema_binding::Result, buffers: const gs_schema_binding::Buffers&,
    canonical: const gs_query_canonical::Canonical&, existing: u64, meter: gs_work::Meter&, context: C&) -> Result {
    if definition.diagnostic.status != 0 { return Result { status: definition.diagnostic.status, subcode: definition.diagnostic.subcode, object: definition.diagnostic.object, start: definition.diagnostic.start, end: definition.diagnostic.end }; }
    if !canonical.ready || definition.name_bytes < 1 || definition.name_bytes > buffers.name.len ||
       definition.sql_bytes < 1 || definition.sql_bytes > buffers.sql.len || definition.column_bytes < 4 || definition.column_bytes > buffers.columns.len ||
       definition.dependency_bytes < 4 || definition.dependency_bytes > buffers.dependencies.len { return Result { status: gs_catalog::MISUSE }; }
    let id = if existing == 0 { issue(c) } else { existing }; c.object = id; var fields: gs_catalog::Field[8] = [gs_catalog::Field {};8];
    if c.diagnostic.status != 0 { return c.diagnostic; }
    if !gs_page::valid_object_id(id) { return Result { status: gs_catalog::MISUSE }; }
    field(fields,0,1,append(c,buffers.name[..definition.name_bytes],meter,context,Poll)); field(fields,1,2,number(c,id - 15,8,meter,context,Poll));
    field(fields,2,3,number(c,1,4,meter,context,Poll)); field(fields,3,4,append(c,buffers.sql[..definition.sql_bytes],meter,context,Poll));
    field(fields,4,5,append(c,buffers.dependencies[..definition.dependency_bytes],meter,context,Poll));
    field(fields,5,130,append(c,buffers.columns[..definition.column_bytes],meter,context,Poll));
    field(fields,6,131,append(c,canonical.manifest,meter,context,Poll)); field(fields,7,132,append(c,canonical.sql,meter,context,Poll));
    emit(c,gs_catalog::VIEW,id,fields,meter,context,Poll); return complete(c);
}
fn encode_trigger_metered<C,Poll>(c: Compiler&, definition: gs_schema_binding::TriggerResult, buffers: const gs_schema_binding::Buffers&,
    storage: const gs_schema_binding::TriggerStorage&, canonical: const gs_query_canonical::Canonical&, existing: u64,
    meter: gs_work::Meter&, context: C&) -> Result {
    if definition.diagnostic.status != 0 { return Result { status: definition.diagnostic.status, subcode: definition.diagnostic.subcode, object: definition.diagnostic.object, start: definition.diagnostic.start, end: definition.diagnostic.end }; }
    if !canonical.ready || definition.name_bytes < 1 || definition.name_bytes > buffers.name.len || definition.dependency_bytes < 4 ||
       definition.dependency_bytes > buffers.dependencies.len || definition.when_bytes < 0 || definition.when_bytes > storage.expression.len ||
       !gs_page::contains(canonical.sql,definition.body_start,definition.body_bytes) || definition.body_bytes == 0 { return Result { status: gs_catalog::MISUSE }; }
    let id = if existing == 0 { issue(c) } else { existing }; c.object = id; var fields: gs_catalog::Field[10] = [gs_catalog::Field {};10];
    if c.diagnostic.status != 0 { return c.diagnostic; }
    if !gs_page::valid_object_id(id) { return Result { status: gs_catalog::MISUSE }; }
    field(fields,0,1,append(c,buffers.name[..definition.name_bytes],meter,context,Poll)); field(fields,1,2,number(c,id - 15,8,meter,context,Poll));
    field(fields,2,3,number(c,1,4,meter,context,Poll)); field(fields,3,4,append(c,canonical.sql,meter,context,Poll));
    field(fields,4,5,append(c,buffers.dependencies[..definition.dependency_bytes],meter,context,Poll));
    field(fields,5,140,number(c,definition.object,8,meter,context,Poll)); field(fields,6,141,number(c,definition.event as u64,2,meter,context,Poll));
    var at: i64 = 7;
    if definition.when_bytes > 0 { field(fields,at,142,append(c,storage.expression[..definition.when_bytes],meter,context,Poll)); at += 1; }
    field(fields,at,143,append(c,canonical.sql[definition.body_start..definition.body_start + definition.body_bytes],meter,context,Poll)); at += 1;
    field(fields,at,144,append(c,canonical.manifest,meter,context,Poll)); at += 1;
    emit(c,gs_catalog::TRIGGER,id,fields[..at],meter,context,Poll); return complete(c);
}
// Merge an unpublished batch into independently admitted caller storage. This
// is NOT SQL visibility or a replacement for catalog.publish; it is the actual
// structurally validated prospective View used to prepare migration programs.
// Sorted insertion is O(batch * objects + copied bytes), O(caller cache) space.
fn stage_metered<C,Poll>(schema: const gs_catalog::View&, records: const u8[:], offsets: const i64[:],
    output: gs_catalog::Cache&, meter: gs_work::Meter&, context: C&) -> Result {
    output.valid = false; output.count = 0; output.used = 0;
    if offsets.len < 2 || offsets[0] != 0 || offsets[offsets.len - 1] != records.len ||
       gs_bytes::overlaps_metered(output.bytes,records,meter,context,Poll) || gs_bytes::overlaps_metered(output.bytes,schema.bytes,meter,context,Poll) {
        return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::MISUSE } };
    }
    for entry in schema.entries {
        if entry.length > output.bytes.len - output.used || output.count >= output.entries.len { return Result { status: gs_catalog::LIMIT }; }
        let encoded = schema.bytes[entry.offset..entry.offset + entry.length];
        let copied = gs_catalog::copy_metered(output.bytes[output.used..output.used + entry.length],encoded,meter,context,Poll); if copied != 0 { return Result { status: copied }; }
        output.entries[output.count] = gs_catalog::Entry { entry.id,entry.kind,output.used,entry.length }; output.count += 1; output.used += entry.length;
    }
    for i in offsets.len - 1 {
        if offsets[i] < 0 || offsets[i + 1] <= offsets[i] || offsets[i + 1] > records.len { return Result { status: gs_catalog::MISUSE }; }
        let encoded = records[offsets[i]..offsets[i + 1]]; let record = gs_catalog::decode_metered(encoded,meter,context,Poll); if record.status != 0 { return Result { status: record.status }; }
        for j in i { if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; } if gs_page::read_u64(records,offsets[j] + 8) == record.id { return Result { status: gs_catalog::CONSTRAINT }; } }
        var at = gs_catalog::cache_index(output,record.id);
        if at < 0 {
            if output.count >= min(gs_catalog::MAX_OBJECTS,output.entries.len) { return Result { status: gs_catalog::LIMIT }; }
            at = output.count;
            while at > 0 && output.entries[at - 1].id > record.id { if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; } output.entries[at] = output.entries[at - 1]; at -= 1; }
            output.count += 1;
        }
        if encoded.len > output.bytes.len - output.used { return Result { status: gs_catalog::LIMIT }; }
        let copied = gs_catalog::copy_metered(output.bytes[output.used..output.used + encoded.len],encoded,meter,context,Poll); if copied != 0 { return Result { status: copied }; }
        output.entries[at] = gs_catalog::Entry { record.id,record.kind,output.used,encoded.len }; output.used += encoded.len;
    }
    let checked = gs_catalog::validate_cache_metered(output,meter,context,Poll);
    if checked.status != 0 { return Result { status: checked.status, subcode: checked.subcode, object: checked.object }; }
    output.valid = true; return Result { status: 0 };
}
// Root changes are patched only in the caller's private candidate bytes, never
// through a borrowed catalog View. Re-stage after patching and before publish.
fn set_root_metered<C,Poll>(encoded: u8[:], root: u64, meter: gs_work::Meter&, context: C&) -> i32 {
    let record = gs_catalog::decode_metered(encoded,meter,context,Poll); if record.status != 0 { return record.status; }
    if root == gs_page::NULL_PAGE || root < 3 || (record.kind != gs_catalog::TABLE && record.kind != gs_catalog::INDEX) { return gs_catalog::MISUSE; }
    let target = gs_catalog::field(record,if record.kind == gs_catalog::TABLE { 100 } else { 111 });
    if !gs_work::spend(meter,context,8,Poll) { return meter.status; }
    gs_page::write_u64(encoded,target.offset,root); return 0;
}

fn namespace_name<C,Poll>(c: Compiler&, name: const u8[:], meter: gs_work::Meter&, context: C&) -> gs_catalog::Result {
    for entry in c.schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { return gs_catalog::Result { status: meter.status }; }
        if entry.kind != gs_catalog::TABLE && entry.kind != gs_catalog::INDEX && entry.kind != gs_catalog::VIEW { continue; }
        let encoded = c.schema.bytes[entry.offset..entry.offset + entry.length]; let r = gs_query_catalog::record_view(encoded,meter,context,Poll);
        if r.status != 0 { return gs_catalog::Result { status: r.status }; }
        if gs_catalog::equal(gs_catalog::data(encoded,r,1),name) { return gs_catalog::Result { id: entry.id }; }
    }
    return gs_catalog::Result { status: gs_catalog::NOT_FOUND };
}

// Regenerate an external FK-dependent table's displayed definition from the
// prospective identity-bound records, not from textual replacement. This also
// refreshes all its owned constraint/index/statistics display SQL, preserving
// object/column IDs, roots, layouts and expression bytes. Caller combines this
// batch with the renamed table and schema_binding's view/trigger replacements.
fn regenerate_table_metered<C,Poll>(c: Compiler&, table_id: u64, broker: gs_memory::Broker&, lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> Result {
    if c.used != 0 || c.written != 0 || c.record_count != 0 || c.column_count != 0 || c.constraint_count != 0 || c.index_count != 0 ||
       lease.category != gs_memory::METADATA || !gs_host::lease_valid(broker,lease,requirements(c)) { return Result { status: gs_catalog::MISUSE }; }
    let encoded = gs_catalog::lookup_id(c.schema,table_id); let record = gs_query_catalog::record_view(encoded,meter,context,Poll);
    if record.status != 0 || record.kind != gs_catalog::TABLE { return Result { status: if record.status != 0 { record.status } else { gs_catalog::NAME } }; }
    c.object = table_id; c.table_name = append(c,gs_catalog::data(encoded,record,1),meter,context,Poll);
    import_columns(c,encoded,record,meter,context,Poll); import_constraints(c,encoded,record,meter,context,Poll); import_indexes(c,meter,context,Poll);
    let layouts = append(c,gs_catalog::data(encoded,record,104),meter,context,Poll);
    table_record(c,gs_page::read_u64(gs_catalog::data(encoded,record,100),0),gs_page::read_u64(gs_catalog::data(encoded,record,101),0),
        gs_page::read_u32(gs_catalog::data(encoded,record,102),0),layouts,meter,context,Poll);
    for i in c.constraint_count { constraint_record(c,i,meter,context,Poll); }
    for i in c.index_count { index_record(c,i,meter,context,Poll); }
    for entry in c.schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { fail(c,meter.status); break; }
        if entry.kind != gs_catalog::STATISTICS { continue; }
        let bytes = c.schema.bytes[entry.offset..entry.offset + entry.length]; let r = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if r.status != 0 { fail(c,r.status); break; }
        if gs_page::read_u64(gs_catalog::data(bytes,r,150),0) != table_id { continue; }
        var w = sql_writer(c,meter,context,Poll); let start = c.used;
        gs_schema_sql::text(w,"ANALYZE ",meter,context,Poll); gs_schema_sql::quoted(w,gs_catalog::data(encoded,record,1),'"',meter,context,Poll);
        if w.status != 0 { fail(c,w.status); break; } let sql = gs_catalog::Span { start,w.used }; c.used += w.used;
        var fields: gs_catalog::Field[16] = [gs_catalog::Field {};16];
        for i in r.count { field(fields,i,r.fields[i].tag,if r.fields[i].tag == 4 { sql } else { append(c,gs_catalog::data(bytes,r,r.fields[i].tag),meter,context,Poll) }); }
        emit(c,gs_catalog::STATISTICS,r.id,fields[..r.count],meter,context,Poll);
    }
    return complete(c);
}
