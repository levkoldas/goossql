import .error;
import .query_compile;
namespace gs_mutation_compile;

// PDF §§9–10,13,24. This frontend collects every scalar request before ordinary
// query/binder lowering, preserving statement-wide parameter identity/inference.
// Stable target columns are resolved once, never by physical field position.
// https://www.postgresql.org/docs/current/sql-update.html
// Collection O(AST edges + catalog bytes + columns² + assignments*columns),
// O(AST + columns) caller-admitted metadata. No runtime expression interpreter.
const INSERT: u16 = 1;
const UPDATE: u16 = 2;
const DELETE: u16 = 3;
struct Column {
    id: u64 = 0, descriptor: gs_value::Type = gs_value::Type {}, name: gs_relational::Span = gs_relational::Span {},
    dropped: bool = false, generated: u8 = 0, input: i64 = -1
}
struct Assignment { column: i64 = -1, request: i64 = -1, node: i64 = -1, upsert: bool = false }
struct Input { row: i64 = 0, column: i64 = -1, request: i64 = -1, node: i64 = -1 }
struct Output { column: i64 = -1, request: i64 = -1, node: i64 = -1, name: gs_relational::Span = gs_relational::Span {} }
// Bounded persistent metadata owns its payload; borrow a View only within a
// phase which does not reset a parser/compiler owner.
struct Storage {
    columns: Column[..], requests: gs_binder::Request[..], assignments: Assignment[..], values: Input[..], outputs: Output[..],
    insert_columns: i64[..], conflict_columns: i64[..], references: gs_query_catalog::Binding[..], traversal: i64[..]
}
struct View {
    columns: Column[:], requests: gs_binder::Request[:], assignments: Assignment[:], values: Input[:], outputs: Output[:],
    insert_columns: i64[:], conflict_columns: i64[:], references: gs_query_catalog::Binding[:], traversal: i64[:]
}
fn view(storage: Storage&) -> View {
    return View { columns: storage.columns, requests: storage.requests, assignments: storage.assignments,
        values: storage.values, outputs: storage.outputs, insert_columns: storage.insert_columns,
        conflict_columns: storage.conflict_columns, references: storage.references, traversal: storage.traversal };
}
// Execution borrows only live typed lanes; compiler requests and AST traversal
// never enter a persistent statement. Names remain local to the owned plan.
struct ExecutionView {
    columns: const Column[:], assignments: const Assignment[:], values: const Input[:], outputs: const Output[:],
    insert_columns: const i64[:], conflict_columns: const i64[:]
}
fn execution_view(storage: View) -> ExecutionView {
    return ExecutionView { columns: storage.columns, assignments: storage.assignments, values: storage.values,
        outputs: storage.outputs, insert_columns: storage.insert_columns, conflict_columns: storage.conflict_columns };
}
struct Prepared {
    diagnostic: gs_binder::Diagnostic = gs_binder::Diagnostic {}, table: u64 = 0, kind: u16 = 0,
    columns: i64 = 0, requests: i64 = 0, assignments: i64 = 0, values: i64 = 0, outputs: i64 = 0,
    insert_columns: i64 = 0, conflict_columns: i64 = 0, references: i64 = 0, rows: i64 = 0,
    source_query: i64 = -1, predicate: i64 = -1, conflict_predicate: i64 = -1,
    conflict_index: u64 = 0, conflict_constraint: u64 = 0, do_nothing: bool = false,
    inputs: gs_relational::Span = gs_relational::Span {}, expressions: gs_relational::Span = gs_relational::Span {},
    target_fields: gs_relational::Span = gs_relational::Span {}, excluded_fields: gs_relational::Span = gs_relational::Span {},
    source_targets: gs_relational::Span = gs_relational::Span {},
    ready: bool = false
}
fn child(ast: const gs_parser::Ast&, node: i64, ordinal: i64) -> i64 {
    if node < 0 || node >= ast.nodes.len || ordinal < 0 { return -1; }
    var edge = ast.nodes[node].first;
    for i in ordinal { if edge < 0 { return -1; } edge = ast.edges[edge].next; }
    return if edge < 0 { -1 } else { ast.edges[edge].child };
}
fn collect_metered<C,Poll>(source: const u8[:], ast: gs_parser::Ast&, statement: i64, schema: const gs_catalog::View&,
    outer_fields: gs_relational::Span, storage: View, plan: gs_relational::Plan&, broker: gs_memory::Broker&, lease: gs_host::Lease,
    trigger: bool, meter: gs_work::Meter&, context: C&) -> Prepared {
    var result = Prepared {};
    fn fail(status: i32, node: i64) {
        if result.diagnostic.status != 0 { return; }
        result.diagnostic = gs_binder::Diagnostic { status: status, node: node };
        if node >= 0 && node < ast.nodes.len { result.diagnostic.start = ast.nodes[node].start; result.diagnostic.end = ast.nodes[node].end; }
    }
    fn spend(units: u64 = 1) -> bool {
        if result.diagnostic.status != 0 { return false; }
        if !gs_work::spend(meter,context,units,Poll) { fail(meter.status,-1); return false; } return true;
    }
    fn text(span: gs_relational::Span) -> const u8[:] { return plan.bytes[span.start..span.start + span.count]; }
    fn name(node: i64) -> gs_relational::Span {
        if node < 0 || node >= ast.nodes.len || ast.nodes[node].kind != gs_parser::NAME { fail(gs_catalog::NAME,node); return gs_relational::Span {}; }
        let start = plan.bytes.len;
        let status = gs_parser::decode_metered(source,ast.tokens[ast.nodes[node].token],plan.bytes,meter,context,Poll);
        if status != 0 { fail(status,node); }
        return gs_relational::Span { start,plan.bytes.len - start };
    }
    fn reference(node: i64, column: u64, descriptor: gs_value::Type) {
        if result.references >= storage.references.len { fail(gs_catalog::LIMIT,node); return; }
        storage.references[result.references] = gs_query_catalog::Binding { node: node, object_id: result.table, column_id: column, descriptor: descriptor, used: true };
        result.references += 1;
    }
    fn ordinal(node: i64) -> i64 {
        let spelling = name(node); if result.diagnostic.status != 0 { return -1; }
        for i in result.columns {
            if !spend() { return -1; }
            let column = storage.columns[i];
            if !column.dropped && gs_catalog::equal(text(column.name),text(spelling)) {
                reference(node,column.id,column.descriptor); return i;
            }
        }
        fail(gs_catalog::NAME,node); return -1;
    }
    fn request(node: i64, descriptor: gs_value::Type, assignment: bool) -> i64 {
        if result.requests >= storage.requests.len { fail(gs_catalog::LIMIT,node); return -1; }
        let at = result.requests; result.requests += 1; storage.requests[at] = gs_binder::Request { node: node, context: descriptor, assignment: assignment }; return at;
    }
    fn generated_write(node: i64) {
        fail(gs_catalog::CONSTRAINT,node);
        result.diagnostic.subcode = gs_error::GENERATED_COLUMN;
        result.diagnostic.object = result.table;
    }
    fn assigned(node: i64, column: i64) -> i64 {
        if ast.nodes[node].kind == gs_parser::DEFAULT_VALUE { return -1; }
        if storage.columns[column].generated != 0 { generated_write(node); return -1; }
        return request(node,storage.columns[column].descriptor,true);
    }
    fn assignment(node: i64, upsert: bool) {
        let target = ordinal(child(ast,node,0)); if target < 0 { return; }
        for i in result.assignments {
            if !spend() { return; }
            if storage.assignments[i].upsert == upsert && storage.assignments[i].column == target { fail(gs_catalog::NAME,node); return; }
        }
        if result.assignments >= storage.assignments.len { fail(gs_catalog::LIMIT,node); return; }
        let expression_id = assigned(child(ast,node,1),target);
        if result.diagnostic.status != 0 { return; }
        storage.assignments[result.assignments] = Assignment { column: target, request: expression_id, node: node, upsert: upsert }; result.assignments += 1;
    }
    fn input_field(column: i64, qualifier: gs_relational::Span, visible: bool) -> i64 {
        let at = plan.fields.len; let operand = plan.operands.len;
        plan.fields.push(gs_relational::Field { descriptor: storage.columns[column].descriptor, name: storage.columns[column].name,
            qualifier: qualifier, visible: visible, operand: operand, object_id: result.table, column_id: storage.columns[column].id });
        plan.operands.push(gs_relational::Operand { kind: gs_relational::COLUMN_INPUT, descriptor: storage.columns[column].descriptor,
            source: at, effects: gs_binder::Effects { row_dependent: true, schema_safe: true } });
        return at;
    }
    fn output(column: i64, expression: i64, node: i64, spelling: gs_relational::Span) {
        if result.outputs >= storage.outputs.len { fail(gs_catalog::LIMIT,node); return; }
        storage.outputs[result.outputs] = Output { column: column, request: expression, node: node, name: spelling }; result.outputs += 1;
    }
    if statement < 0 || statement >= ast.nodes.len || plan.root >= 0 || plan.expressions.len != 0 ||
       !gs_relational::contains(outer_fields,plan.ids.len) || lease.category != gs_memory::METADATA {
        fail(gs_catalog::MISUSE,statement); return result;
    }
    let kind = ast.nodes[statement].kind;
    if kind != gs_parser::INSERT && kind != gs_parser::UPDATE && kind != gs_parser::DELETE { fail(gs_catalog::MISUSE,statement); return result; }
    result.kind = if kind == gs_parser::INSERT { INSERT } else { if kind == gs_parser::UPDATE { UPDATE } else { DELETE } };
    // Admit decoded target spelling and the supplied storage first. The exact
    // target column count then bounds all field/operand/ID appends; unrelated
    // tables must not force a 2048-field grant for a one-column trigger body.
    let frontend_base = 65536 as u64 + source.len as u64 * 2 + schema.bytes.len as u64 +
        gs_parser::array_storage(plan.bytes.len + source.len * 2 + schema.bytes.len + 64,0 as u8) +
        storage.columns.len as u64 * 96 + storage.requests.len as u64 * 32 + storage.assignments.len as u64 * 32 +
        storage.values.len as u64 * 32 + storage.outputs.len as u64 * 64 + storage.references.len as u64 * 64 +
        (storage.insert_columns.len + storage.conflict_columns.len + storage.traversal.len) as u64 * 8;
    let initial_bytes = frontend_base + gs_parser::array_storage(plan.fields.len,gs_relational::Field {}) +
        gs_parser::array_storage(plan.operands.len,gs_relational::Operand {}) + gs_parser::array_storage(plan.ids.len,0 as i64);
    if !gs_host::lease_valid(broker,lease,initial_bytes) { fail(gs_catalog::LIMIT,statement); return result; }
    let target_node = child(ast,statement,0); let target_name = name(target_node);
    let relation = gs_query_catalog::relation(schema,text(target_name),0,meter,context,Poll);
    if relation.status != 0 || relation.kind != gs_catalog::TABLE { fail(if relation.status != 0 { relation.status } else { gs_catalog::NAME },target_node); return result; }
    result.table = relation.id; reference(target_node,gs_catalog::MAX_ID,gs_value::Type { tag: 0 });
    let bytes = gs_catalog::lookup_id(schema,result.table); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 { fail(record.status,target_node); return result; }
    let columns = gs_catalog::data(bytes,record,103); var cursor = gs_catalog::list(columns,1024);
    if cursor.status != 0 { fail(cursor.status,target_node); return result; }
    let added_fields = cursor.count * (if result.kind == INSERT { 2 } else { 1 });
    let added_ids = added_fields * 2 + outer_fields.count + (if result.kind == INSERT { cursor.count } else { 0 });
    let frontend_bytes = frontend_base + gs_parser::array_storage(plan.fields.len + added_fields,gs_relational::Field {}) +
        gs_parser::array_storage(plan.operands.len + added_fields,gs_relational::Operand {}) +
        gs_parser::array_storage(plan.ids.len + added_ids,0 as i64);
    if !gs_host::lease_valid(broker,lease,frontend_bytes) { fail(gs_catalog::LIMIT,statement); return result; }
    if cursor.count > storage.columns.len { fail(gs_catalog::LIMIT,target_node); return result; }
    for i in cursor.count {
        if !spend() { return result; }
        let span = gs_catalog::next(columns,cursor); if cursor.status != 0 { fail(cursor.status,target_node); return result; }
        let encoded = columns[span.offset..span.offset + span.length]; let column = gs_catalog::decode_column_metered(encoded,meter,context,Poll);
        if column.status != 0 { fail(column.status,target_node); return result; }
        let start = plan.bytes.len;
        for byte in encoded[column.name.offset..column.name.offset + column.name.length] { if !spend() { return result; } plan.bytes.push(byte); }
        storage.columns[i] = Column { id: column.id, descriptor: column.descriptor, dropped: column.dropped, generated: column.generated,
            name: gs_relational::Span { start,column.name.length } }; result.columns += 1;
        var at = i;
        while at > 0 && storage.columns[at - 1].id > storage.columns[at].id {
            if !spend() { return result; } let previous = storage.columns[at - 1]; storage.columns[at - 1] = storage.columns[at]; storage.columns[at] = previous; at -= 1;
        }
    }
    var qualifier = target_name; var edge = ast.nodes[statement].first;
    while edge >= 0 {
        if !spend() { return result; } let node = ast.edges[edge].child;
        if ast.nodes[node].kind == gs_parser::ALIAS { qualifier = name(child(ast,node,0)); } edge = ast.edges[edge].next;
    }
    let target_start = plan.ids.len;
    for i in result.columns { if !storage.columns[i].dropped { if !spend() { return result; } let field = input_field(i,qualifier,true); storage.columns[i].input = field; plan.ids.push(field); } }
    result.target_fields = gs_relational::Span { target_start,plan.ids.len - target_start };
    let excluded_start = plan.ids.len; let excluded_name_start = plan.bytes.len;
    for byte in "excluded" { plan.bytes.push(byte); } let excluded_name = gs_relational::Span { excluded_name_start,8 };
    if result.kind == INSERT {
        for i in result.columns { if !storage.columns[i].dropped { if !spend() { return result; } plan.ids.push(input_field(i,excluded_name,false)); } }
    }
    result.excluded_fields = gs_relational::Span { excluded_start,plan.ids.len - excluded_start };
    let input_start = plan.ids.len;
    for i in result.target_fields.count { plan.ids.push(plan.ids[result.target_fields.start + i]); }
    for i in result.excluded_fields.count { plan.ids.push(plan.ids[result.excluded_fields.start + i]); }
    for i in outer_fields.count { plan.ids.push(plan.ids[outer_fields.start + i]); }
    result.inputs = gs_relational::Span { input_start,plan.ids.len - input_start };
    var source_node: i64 = -1; var insert_names: i64 = -1; var upsert: i64 = -1; var returning: i64 = -1;
    edge = ast.nodes[statement].first;
    while edge >= 0 {
        if !spend() { return result; } let node = ast.edges[edge].child; let tag = ast.nodes[node].kind;
        if tag == gs_parser::ASSIGNMENT { assignment(node,false); }
        else if tag == gs_parser::WHERE { result.predicate = request(child(ast,node,0),gs_value::Type { tag: gs_value::BOOLEAN },false); }
        else if tag == gs_parser::UPSERT { upsert = node; }
        else if tag == gs_parser::RETURNING { returning = node; }
        else if result.kind == INSERT && tag == gs_parser::LIST { insert_names = node; }
        else if result.kind == INSERT && (tag == gs_parser::VALUES || tag == gs_parser::QUERY || tag == gs_parser::DEFAULT_VALUE) { source_node = node; }
        edge = ast.edges[edge].next;
    }
    if result.kind == INSERT {
        if insert_names >= 0 {
            var name_edge = ast.nodes[insert_names].first;
            while name_edge >= 0 {
                if !spend() { return result; } let node = ast.edges[name_edge].child; let target = ordinal(node);
                if target < 0 { return result; }
                if storage.columns[target].generated != 0 && source_node >= 0 && ast.nodes[source_node].kind == gs_parser::QUERY {
                    generated_write(node); return result;
                }
                for i in result.insert_columns { if storage.insert_columns[i] == target { fail(gs_catalog::NAME,node); return result; } }
                if result.insert_columns >= storage.insert_columns.len { fail(gs_catalog::LIMIT,node); return result; }
                storage.insert_columns[result.insert_columns] = target; result.insert_columns += 1; name_edge = ast.edges[name_edge].next;
            }
        } else {
            for i in result.columns {
                if storage.columns[i].dropped || storage.columns[i].generated != 0 { continue; }
                if result.insert_columns >= storage.insert_columns.len { fail(gs_catalog::LIMIT,statement); return result; }
                storage.insert_columns[result.insert_columns] = i; result.insert_columns += 1;
            }
        }
        if source_node < 0 { fail(gs_catalog::CORRUPT,statement); return result; }
        if ast.nodes[source_node].kind == gs_parser::QUERY {
            result.source_query = source_node;
            let targets_start = plan.ids.len;
            for i in result.insert_columns { plan.ids.push(storage.columns[storage.insert_columns[i]].input); }
            result.source_targets = gs_relational::Span { targets_start,plan.ids.len - targets_start };
        }
        else if ast.nodes[source_node].kind == gs_parser::DEFAULT_VALUE { result.rows = 1; }
        else {
            var row_edge = ast.nodes[source_node].first;
            while row_edge >= 0 {
                if !spend() { return result; } let row_node = ast.edges[row_edge].child; var value_edge = ast.nodes[row_node].first; var at: i64 = 0;
                while value_edge >= 0 {
                    if !spend() { return result; } let node = ast.edges[value_edge].child;
                    if at >= result.insert_columns { fail(gs_binder::TYPE,node); return result; }
                    let target = storage.insert_columns[at]; let expression = assigned(node,target);
                    if result.diagnostic.status != 0 { return result; }
                    if result.values >= storage.values.len { fail(gs_catalog::LIMIT,node); return result; }
                    storage.values[result.values] = Input { row: result.rows, column: target, request: expression, node: node }; result.values += 1;
                    at += 1; value_edge = ast.edges[value_edge].next;
                }
                if at != result.insert_columns { fail(gs_binder::TYPE,row_node); return result; }
                result.rows += 1; row_edge = ast.edges[row_edge].next;
            }
        }
    }
    if upsert >= 0 {
        result.do_nothing = ast.nodes[upsert].flags & 1 != 0; let names = child(ast,upsert,0); var name_edge = ast.nodes[names].first;
        while name_edge >= 0 {
            if !spend() { return result; } let node = ast.edges[name_edge].child; let target = ordinal(node); if target < 0 { return result; }
            if result.conflict_columns >= storage.conflict_columns.len { fail(gs_catalog::LIMIT,node); return result; }
            for i in result.conflict_columns { if storage.conflict_columns[i] == target { fail(gs_catalog::NAME,node); return result; } }
            storage.conflict_columns[result.conflict_columns] = target; result.conflict_columns += 1; name_edge = ast.edges[name_edge].next;
        }
        // Only declared full simple-column keys are targets. Constraint records
        // determine applicability; partial/expression independent indexes cannot.
        for entry in schema.entries {
            if !spend() { return result; } if entry.kind != gs_catalog::CONSTRAINT_OBJECT { continue; }
            let metadata = schema.bytes[entry.offset..entry.offset + entry.length]; let constraint = gs_query_catalog::record_view(metadata,meter,context,Poll);
            if constraint.status != 0 { fail(constraint.status,upsert); return result; }
            let tag = gs_page::read_u16(gs_catalog::data(metadata,constraint,120),0);
            if tag != 2 && tag != 3 { continue; }
            if gs_page::read_u64(gs_catalog::data(metadata,constraint,121),0) != result.table { continue; }
            let ids = gs_catalog::data(metadata,constraint,122); let count: i64 = gs_page::read_u32(ids,0); if count != result.conflict_columns { continue; }
            var matches = true;
            for i in count {
                var present = false; for j in count { if !spend() { return result; } if gs_page::read_u64(ids,4 + i * 8) == storage.columns[storage.conflict_columns[j]].id { present = true; } }
                if !present { matches = false; }
            }
            if !matches { continue; }
            let index_id = gs_page::read_u64(gs_catalog::data(metadata,constraint,123),0);
            if result.conflict_index != 0 && result.conflict_index != index_id {
                let prior_bytes = gs_catalog::lookup_id(schema,result.conflict_index); let prior = gs_query_catalog::record_view(prior_bytes,meter,context,Poll);
                let current_bytes = gs_catalog::lookup_id(schema,index_id); let current = gs_query_catalog::record_view(current_bytes,meter,context,Poll);
                if prior.status != 0 || current.status != 0 { fail(gs_catalog::CORRUPT,upsert); return result; }
                if !gs_catalog::equal_metered(gs_catalog::data(prior_bytes,prior,112),gs_catalog::data(current_bytes,current,112),meter,context,Poll) { fail(gs_catalog::NAME,upsert); return result; }
            } else { result.conflict_index = index_id; result.conflict_constraint = entry.id; }
        }
        if result.conflict_index == 0 { fail(gs_catalog::NAME,upsert); return result; }
        var action_edge = ast.nodes[upsert].first;
        while action_edge >= 0 {
            if !spend() { return result; } let node = ast.edges[action_edge].child;
            if ast.nodes[node].kind == gs_parser::ASSIGNMENT { assignment(node,true); }
            else if ast.nodes[node].kind == gs_parser::WHERE { result.conflict_predicate = request(child(ast,node,0),gs_value::Type { tag: gs_value::BOOLEAN },false); }
            action_edge = ast.edges[action_edge].next;
        }
    }
    if returning >= 0 {
        if trigger { fail(gs_parser::UNSUPPORTED,returning); return result; }
        var output_edge = ast.nodes[returning].first;
        while output_edge >= 0 {
            if !spend() { return result; } let item = ast.edges[output_edge].child; let expression = child(ast,item,0); let alias = child(ast,item,1);
            let qualified_star = alias >= 0 && ast.nodes[alias].kind == gs_parser::STAR;
            if ast.nodes[expression].kind == gs_parser::STAR || qualified_star {
                if qualified_star { let spelling = name(expression); if !gs_catalog::equal(text(spelling),text(qualifier)) { fail(gs_catalog::NAME,expression); return result; } }
                for i in result.columns { if !storage.columns[i].dropped { output(i,-1,expression,storage.columns[i].name); } }
            } else {
                // RETURNING forbids subqueries even though ordinary scalar DML
                // assignments/predicates support them through query compilation.
                var pending: i64 = 1; if storage.traversal.len == 0 { fail(gs_catalog::LIMIT,expression); return result; } storage.traversal[0] = expression;
                while pending > 0 {
                    if !spend() { return result; } pending -= 1; let node = storage.traversal[pending];
                    if ast.nodes[node].kind == gs_parser::SUBQUERY || ast.nodes[node].kind == gs_parser::QUERY { fail(gs_parser::UNSUPPORTED,node); return result; }
                    var nested = ast.nodes[node].first;
                    while nested >= 0 { if !spend() { return result; } if pending == storage.traversal.len { fail(gs_catalog::LIMIT,node); return result; } storage.traversal[pending] = ast.edges[nested].child; pending += 1; nested = ast.edges[nested].next; }
                }
                let label = if alias >= 0 { child(ast,alias,0) } else { if ast.nodes[expression].kind == gs_parser::NAME && child(ast,expression,1) >= 0 { child(ast,expression,1) } else { expression } };
                let output_name = if alias >= 0 || ast.nodes[expression].kind == gs_parser::NAME { name(label) } else { gs_relational::Span {} };
                output(-1,request(expression,gs_value::Type { tag: 0 },false),expression,output_name);
            }
            output_edge = ast.edges[output_edge].next;
        }
    }
    if meter.status != 0 { fail(meter.status,statement); } return result;
}
// Lower all requests together. collect's references cover mutated objects and
// assignment/target column names; query workspace.references covers every scalar
// and subquery read. Persisted trigger binders must combine both exact sets.
fn lower_metered<C,Poll>(source: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    inputs: const Input[:], assignments: const Assignment[:], requests: const gs_binder::Request[:],
    prepared: Prepared&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&,
    scalar: gs_binder::Plan&, plan: gs_relational::Plan&, options: gs_query_compile::Options, broker: gs_memory::Broker&, lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    if prepared.diagnostic.status != 0 || prepared.ready { return if prepared.diagnostic.status != 0 { prepared.diagnostic } else { gs_binder::Diagnostic { status: gs_catalog::MISUSE } }; }
    if inputs.len < prepared.values || assignments.len < prepared.assignments || requests.len < prepared.requests {
        return gs_binder::Diagnostic { status: gs_catalog::MISUSE };
    }
    let original_nodes = syntax.nodes.len;
    let diagnostic, expressions = gs_query_compile::prepare_expressions_metered(source,schema,hosts,prepared.inputs,requests[..prepared.requests],0,
        workspace,syntax,scalar,plan,options,broker,lease,meter,context,prepared.source_query,prepared.source_targets,Poll);
    prepared.diagnostic = diagnostic; prepared.expressions = expressions;
    if diagnostic.status != 0 { return diagnostic; }
    // The batch binder shares parameters, not relation visibility. Reject only
    // captures of the synthetic target/excluded fields in VALUES/source; a real
    // FROM scan of the same table has different Field IDs and remains legal.
    for mapped in workspace.mappings {
        if !gs_work::spend(meter,context,1,Poll) { prepared.diagnostic = gs_binder::Diagnostic { status: meter.status }; return prepared.diagnostic; }
        // Appended binder context nodes describe available lexical inputs;
        // they are not user occurrences and cannot constitute a capture.
        if mapped.node < 0 || mapped.node >= original_nodes || mapped.index < 0 || mapped.index >= plan.operands.len { continue; }
        let operand = plan.operands[mapped.index]; if operand.kind != gs_relational::COLUMN_INPUT { continue; }
        let visits = prepared.target_fields.count + prepared.excluded_fields.count + prepared.values + prepared.assignments;
        if !gs_work::spend(meter,context,visits as u64,Poll) { prepared.diagnostic = gs_binder::Diagnostic { status: meter.status }; return prepared.diagnostic; }
        var target = false; var excluded = false;
        for i in prepared.target_fields.count { if plan.ids[prepared.target_fields.start + i] == operand.source { target = true; } }
        for i in prepared.excluded_fields.count { if plan.ids[prepared.excluded_fields.start + i] == operand.source { excluded = true; } }
        if !target && !excluded { continue; }
        let node = syntax.nodes[mapped.node]; var source_capture = false; var upsert_capture = false;
        if prepared.source_query >= 0 {
            let query = syntax.nodes[prepared.source_query]; source_capture = node.start >= query.start && node.end <= query.end;
        }
        for i in prepared.values {
            let input = inputs[i]; let expression = syntax.nodes[input.node];
            if node.start >= expression.start && node.end <= expression.end { source_capture = true; }
        }
        for i in prepared.assignments {
            let assignment = assignments[i]; if !assignment.upsert { continue; }
            let expression = syntax.nodes[assignment.node]; if node.start >= expression.start && node.end <= expression.end { upsert_capture = true; }
        }
        if prepared.conflict_predicate >= 0 {
            let expression = syntax.nodes[requests[prepared.conflict_predicate].node];
            if node.start >= expression.start && node.end <= expression.end { upsert_capture = true; }
        }
        if source_capture || (excluded && !upsert_capture) {
            prepared.diagnostic = gs_binder::Diagnostic { status: gs_catalog::NAME, node: mapped.node, start: node.start, end: node.end };
            return prepared.diagnostic;
        }
    }
    prepared.ready = true; return prepared.diagnostic;
}
// Public SQL frontend keeps storage OWNERS direct through parser reset. An
// opaque multi-array View cannot prove it does not alias syntax (§5.1).
// Trigger binders instead call collect/lower on already parsed nested bodies.
fn prepare_metered<C,Poll>(sql: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    outer_fields: gs_relational::Span, storage: Storage&, prepared: Prepared&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&,
    scalar: gs_binder::Plan&, plan: gs_relational::Plan&, options: gs_query_compile::Options, broker: gs_memory::Broker&, lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    if syntax.nodes.len != 0 || syntax.tokens.len != 0 || syntax.edges.len != 0 || prepared.ready ||
       lease.category != gs_memory::METADATA || !gs_host::lease_valid(broker,lease,gs_parser::storage_bytes(syntax)) {
        return gs_binder::Diagnostic { status: gs_memory::MISUSE };
    }
    var limits = options.parse; if limits.metadata_bytes > lease.capacity { limits.metadata_bytes = lease.capacity; }
    let parsed = gs_parser::parse_metered(sql,syntax,limits,meter,context,Poll);
    if parsed.status != 0 { return gs_binder::Diagnostic { status: parsed.status, start: parsed.start, end: parsed.end, subcode: parsed.subcode }; }
    prepared = collect_metered(sql,syntax,parsed.statement,schema,outer_fields,view(storage),plan,broker,lease,false,meter,context,Poll);
    if prepared.diagnostic.status != 0 { return prepared.diagnostic; }
    return lower_metered(sql,schema,hosts,storage.values,storage.assignments,storage.requests,prepared,workspace,syntax,scalar,plan,options,broker,lease,meter,context,Poll);
}
