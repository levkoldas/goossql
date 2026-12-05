import .query_compile;
namespace gs_query_canonical;

// Persist SQL, not bytecode. Expand stars and USING using the bound schemas,
// retain explicit output labels, and give every named relation a stable alias.
// Rebinding the generated SQL produces fresh child-ordinal manifest paths, so
// renames change attributes without rebinding stable object/column identities.
// Traversal is O(AST edges + emitted bytes + references * manifest bindings).
root struct Canonical {
    sql: u8[>..] = [], manifest: u8[>..] = [], ready: bool = false,
    sql_high: i64 = 0, manifest_high: i64 = 0, charged: u64 = 0
}
struct Writer {
    workspace: const gs_query_compile::Workspace&, syntax: const gs_parser::Ast&, scalar_plan: const gs_binder::Plan&, plan: const gs_relational::Plan&,
    schema: const gs_catalog::View&, output: Canonical&, broker: gs_memory::Broker&,
    lease: gs_host::Lease, limits: gs_parser::ParseLimits,
    diagnostic: gs_binder::Diagnostic = gs_binder::Diagnostic {}, depth: i64 = 0
}
fn fail(w: Writer&, status: i32, ast: i64) {
    if w.diagnostic.status != 0 { return; }
    w.diagnostic = gs_binder::Diagnostic { status: status, node: ast };
    if ast >= 0 && ast < w.syntax.nodes.len {
        w.diagnostic.start = w.syntax.nodes[ast].start; w.diagnostic.end = w.syntax.nodes[ast].end;
    }
}
fn tick<C,Poll>(w: Writer&, meter: gs_work::Meter&, context: C&) -> bool {
    if w.diagnostic.status != 0 { return false; }
    if !gs_work::spend(meter,context,1,Poll) { fail(w,meter.status,-1); return false; } return true;
}
fn byte<C,Poll>(w: Writer&, value: u8, manifest: bool, meter: gs_work::Meter&, context: C&) {
    if !tick(w,meter,context,Poll) { return; }
    let length = if manifest { w.output.manifest.len } else { w.output.sql.len };
    let high = if manifest { w.output.manifest_high } else { w.output.sql_high };
    if !manifest && length >= w.limits.sql_bytes { fail(w,gs_binder::LIMIT,-1); return; }
    if length >= high {
        let charge = gs_parser::array_storage(length + 1,0 as u8) - gs_parser::array_storage(high,0 as u8);
        if charge > gs_memory::MAX_LIMIT - w.output.charged || (charge != 0 && !gs_host::lease_valid(w.broker,w.lease,w.output.charged + charge)) { fail(w,gs_binder::LIMIT,-1); return; }
        w.output.charged += charge;
        if manifest { w.output.manifest_high = length + 1; } else { w.output.sql_high = length + 1; }
    }
    if manifest { w.output.manifest.push(value); } else { w.output.sql.push(value); }
}
fn text<C,Poll>(w: Writer&, bytes: const u8[:], meter: gs_work::Meter&, context: C&) {
    for value in bytes { byte(w,value,false,meter,context,Poll); if w.diagnostic.status != 0 { return; } }
}
fn identifier<C,Poll>(w: Writer&, bytes: const u8[:], ast: i64, meter: gs_work::Meter&, context: C&) {
    if bytes.len < 1 || bytes.len > w.limits.identifier_bytes { fail(w,gs_binder::NAME,ast); return; }
    byte(w,'"',false,meter,context,Poll);
    for value in bytes {
        byte(w,value,false,meter,context,Poll); if value == '"' { byte(w,value,false,meter,context,Poll); }
        if w.diagnostic.status != 0 { return; }
    }
    byte(w,'"',false,meter,context,Poll);
}
fn pool(w: Writer&, span: gs_relational::Span) -> const u8[:] { return w.plan.bytes[span.start..span.start + span.count]; }
fn child(w: Writer&, ast: i64, ordinal: i64) -> i64 {
    var edge = w.syntax.nodes[ast].first;
    for i in ordinal { if edge < 0 { return -1; } edge = w.syntax.edges[edge].next; }
    return if edge < 0 { -1 } else { w.syntax.edges[edge].child };
}
fn clause(w: Writer&, ast: i64, kind: i32) -> i64 {
    var edge = w.syntax.nodes[ast].first;
    while edge >= 0 {
        let candidate = w.syntax.edges[edge].child; if w.syntax.nodes[candidate].kind == kind { return candidate; }
        edge = w.syntax.edges[edge].next;
    }
    return -1;
}
fn reference<C,Poll>(w: Writer&, ast: i64, meter: gs_work::Meter&, context: C&) -> gs_query_catalog::Binding {
    for item in w.workspace.references { if !tick(w,meter,context,Poll) { return gs_query_catalog::Binding { status: w.diagnostic.status }; } if item.node == ast { return item; } }
    return gs_query_catalog::Binding {};
}
fn catalog_name<C,Poll>(w: Writer&, object: u64, column: u64, ast: i64, meter: gs_work::Meter&, context: C&) -> const u8[:] {
    let bytes = gs_catalog::lookup_id(w.schema,object);
    if bytes.len == 0 { fail(w,gs_binder::NAME,ast); return w.workspace.source[..0]; }
    let record = gs_query_catalog::record_view(bytes,meter,context,Poll); if record.status != 0 { fail(w,record.status,ast); return bytes[..0]; }
    if column == gs_catalog::MAX_ID { return gs_catalog::data(bytes,record,1); }
    if record.kind != gs_catalog::TABLE && record.kind != gs_catalog::VIEW { fail(w,gs_binder::NAME,ast); return bytes[..0]; }
    let columns = gs_catalog::data(bytes,record,if record.kind == gs_catalog::TABLE { 103 } else { 130 }); var cursor = gs_catalog::list(columns,1024);
    if cursor.status != 0 { fail(w,cursor.status,ast); return bytes[..0]; }
    for i in cursor.count {
        if !tick(w,meter,context,Poll) { return bytes[..0]; }
        let span = gs_catalog::next(columns,cursor); if cursor.status != 0 { fail(w,cursor.status,ast); return bytes[..0]; }
        let encoded = columns[span.offset..span.offset + span.length]; let item = gs_query_catalog::column_view(encoded,meter,context,Poll);
        if item.status != 0 { fail(w,item.status,ast); return bytes[..0]; }
        if item.id == column && !item.dropped { return encoded[item.name.offset..item.name.offset + item.name.length]; }
    }
    fail(w,gs_binder::NAME,ast); return bytes[..0];
}
recursive fn field<C,Poll>(w: Writer&, id: i64, meter: gs_work::Meter&, context: C&) {
    if id < 0 || !tick(w,meter,context,Poll) { return; }
    let item = w.plan.fields[id];
    if item.qualifier.count != 0 {
        identifier(w,pool(w,item.qualifier),-1,meter,context,Poll); byte(w,'.',false,meter,context,Poll);
        if item.object_id != 0 { identifier(w,catalog_name(w,item.object_id,item.column_id,-1,meter,context,Poll),-1,meter,context,Poll); }
        else { identifier(w,pool(w,item.name),-1,meter,context,Poll); }
        return;
    }
    let origin = w.workspace.origins[id].node;
    if origin < 0 { fail(w,gs_binder::MISUSE,-1); return; }
    render(w,origin,meter,context,Poll);
}
recursive fn item<C,Poll>(w: Writer&, ast: i64, meter: gs_work::Meter&, context: C&) {
    for expansion in w.workspace.items {
        if !tick(w,meter,context,Poll) { return; } if expansion.ast != ast { continue; }
        for i in expansion.fields.count {
            if i != 0 { text(w,", ",meter,context,Poll); }
            let output = w.workspace.item_fields[expansion.fields.start + i];
            render(w,w.workspace.origins[output].node,meter,context,Poll);
            text(w," AS ",meter,context,Poll); identifier(w,pool(w,w.plan.fields[output].name),ast,meter,context,Poll);
        }
        return;
    }
    fail(w,gs_binder::MISUSE,ast);
}
recursive fn using_clause<C,Poll>(w: Writer&, ast: i64, meter: gs_work::Meter&, context: C&) {
    for origin in w.workspace.join_origins {
        if !tick(w,meter,context,Poll) { return; }
        if clause(w,origin.ast,gs_parser::USING) != ast { continue; }
        let join = w.plan.joins[origin.join]; text(w,"ON (",meter,context,Poll);
        for i in join.left_keys.count {
            if i != 0 { text(w," AND ",meter,context,Poll); }
            byte(w,'(',false,meter,context,Poll); field(w,w.plan.ids[join.left_keys.start + i],meter,context,Poll);
            text(w," = ",meter,context,Poll); field(w,w.plan.ids[join.right_keys.start + i],meter,context,Poll); byte(w,')',false,meter,context,Poll);
        }
        byte(w,')',false,meter,context,Poll); return;
    }
    fail(w,gs_binder::MISUSE,ast);
}
recursive fn table<C,Poll>(w: Writer&, ast: i64, meter: gs_work::Meter&, context: C&) {
    let target = child(w,ast,0); let item = w.syntax.nodes[ast];
    if target < 0 || w.syntax.nodes[target].kind != gs_parser::NAME { fragments(w,ast,meter,context,Poll); return; }
    if clause(w,ast,gs_parser::LIST) >= 0 { fail(w,gs_binder::TYPE,ast); return; }
    let bound = reference(w,target,meter,context,Poll); let name = w.workspace.node_cache[target];
    if !name.ready { fail(w,gs_binder::MISUSE,target); return; }
    if bound.object_id != 0 { identifier(w,catalog_name(w,bound.object_id,gs_catalog::MAX_ID,target,meter,context,Poll),target,meter,context,Poll); }
    else { identifier(w,pool(w,name.spelling),target,meter,context,Poll); }
    if clause(w,ast,gs_parser::ALIAS) < 0 { text(w," AS ",meter,context,Poll); identifier(w,pool(w,name.spelling),target,meter,context,Poll); }
    else { text(w,w.workspace.source[w.syntax.nodes[target].end..item.end],meter,context,Poll); }
}
recursive fn fragments<C,Poll>(w: Writer&, ast: i64, meter: gs_work::Meter&, context: C&) {
    let item = w.syntax.nodes[ast]; var position = item.start; var edge = item.first;
    while edge >= 0 {
        if !tick(w,meter,context,Poll) { return; }
        let nested = w.syntax.edges[edge].child; let span = w.syntax.nodes[nested];
        if span.start < position || span.end > item.end { fail(w,gs_binder::MISUSE,ast); return; }
        text(w,w.workspace.source[position..span.start],meter,context,Poll); render(w,nested,meter,context,Poll); position = span.end;
        edge = w.syntax.edges[edge].next;
    }
    text(w,w.workspace.source[position..item.end],meter,context,Poll);
}
recursive fn generated<C,Poll>(w: Writer&, ast: i64, meter: gs_work::Meter&, context: C&) {
    let item = w.syntax.nodes[ast]; let token = w.syntax.tokens[item.token];
    if item.kind == gs_parser::CALL {
        text(w,w.workspace.source[token.start..token.end],meter,context,Poll); byte(w,'(',false,meter,context,Poll);
        var edge = w.syntax.edges[item.first].next; var first = true;
        while edge >= 0 {
            if !first { text(w,", ",meter,context,Poll); } render(w,w.syntax.edges[edge].child,meter,context,Poll); first = false; edge = w.syntax.edges[edge].next;
        }
        byte(w,')',false,meter,context,Poll);
    } else if item.kind == gs_parser::CAST_EXPR {
        text(w,"CAST(",meter,context,Poll); render(w,child(w,ast,0),meter,context,Poll); text(w," AS ",meter,context,Poll);
        render(w,child(w,ast,1),meter,context,Poll); byte(w,')',false,meter,context,Poll);
    } else if item.kind == gs_parser::TYPE_NAME {
        text(w,w.workspace.source[token.start..token.end],meter,context,Poll);
        if item.first >= 0 { byte(w,'(',false,meter,context,Poll); render(w,child(w,ast,0),meter,context,Poll); byte(w,',',false,meter,context,Poll); render(w,child(w,ast,1),meter,context,Poll); byte(w,')',false,meter,context,Poll); }
    } else if item.kind == gs_parser::BINARY {
        byte(w,'(',false,meter,context,Poll); render(w,child(w,ast,0),meter,context,Poll); byte(w,' ',false,meter,context,Poll);
        text(w,w.workspace.source[token.start..token.end],meter,context,Poll); byte(w,' ',false,meter,context,Poll); render(w,child(w,ast,1),meter,context,Poll); byte(w,')',false,meter,context,Poll);
    } else if item.kind == gs_parser::LITERAL { text(w,w.workspace.source[token.start..token.end],meter,context,Poll); }
    else { fail(w,gs_binder::MISUSE,ast); }
}
recursive fn render<C,Poll>(w: Writer&, ast: i64, meter: gs_work::Meter&, context: C&) {
    if ast < 0 || !tick(w,meter,context,Poll) { return; }
    if w.depth >= w.limits.nesting { fail(w,gs_binder::LIMIT,ast); return; }
    w.depth += 1; render_inner(w,ast,meter,context,Poll); w.depth -= 1;
}
recursive fn render_inner<C,Poll>(w: Writer&, ast: i64, meter: gs_work::Meter&, context: C&) {
    let node = w.syntax.nodes[ast];
    if node.kind == gs_parser::ITEM { item(w,ast,meter,context,Poll); return; }
    if node.kind == gs_parser::TABLE { table(w,ast,meter,context,Poll); return; }
    if node.kind == gs_parser::USING { using_clause(w,ast,meter,context,Poll); return; }
    let binding = w.scalar_plan.bound[ast];
    if node.kind == gs_parser::NAME && binding.column >= 0 {
        let operand = w.plan.operands[binding.column];
        if operand.kind == gs_relational::COLUMN_INPUT { field(w,operand.source,meter,context,Poll); return; }
    }
    // NOT IN is lowered to NOT over a deferred IN input. Reconstruct syntax
    // explicitly rather than following its deliberately replaced scalar edge.
    if node.kind == gs_parser::UNARY && node.first >= 0 && w.syntax.tokens[node.token].start >= node.end {
        let loaded = child(w,ast,0); let column = w.scalar_plan.bound[loaded].column;
        if column >= 0 && w.plan.operands[column].kind == gs_relational::SUBQUERY_INPUT {
            let index = w.plan.operands[column].source; let query = w.plan.subqueries[index];
            byte(w,'(',false,meter,context,Poll); render(w,gs_query_compile::requested_ast(w.workspace,query.argument),meter,context,Poll); text(w," NOT IN (",meter,context,Poll);
            render(w,w.workspace.subquery_asts[index],meter,context,Poll); text(w,"))",meter,context,Poll); return;
        }
    }
    if node.value < 0 { generated(w,ast,meter,context,Poll); return; }
    fragments(w,ast,meter,context,Poll);
}
fn number<C,Poll>(w: Writer&, value: u64, width: i64, meter: gs_work::Meter&, context: C&) {
    for i in width { byte(w,((value >> (8 * i)) & 255) as u8,true,meter,context,Poll); }
}
recursive fn manifest<C,Poll>(w: Writer&, ast: gs_parser::Ast&, bindings: const gs_query_catalog::Binding[:],
    bound: const gs_binder::Bound[:], node: i64, path: u32[:], depth: i64, count: i64&, meter: gs_work::Meter&, context: C&) {
    if !tick(w,meter,context,Poll) { return; }
    var selected = gs_query_catalog::Binding {};
    for reference in bindings {
        if !tick(w,meter,context,Poll) { return; }
        if reference.node == node { selected = reference; break; }
    }
    if selected.object_id != 0 {
        if depth < 1 || depth > 256 || count >= 4096 { fail(w,gs_binder::LIMIT,-1); return; }
        number(w,(28 + 4 * depth) as u64,4,meter,context,Poll); number(w,depth as u64,2,meter,context,Poll); number(w,0,2,meter,context,Poll);
        for i in depth { number(w,path[i] as u64,4,meter,context,Poll); }
        number(w,selected.object_id,8,meter,context,Poll); number(w,selected.column_id,8,meter,context,Poll);
        var descriptor: u8[8] = [0;8]; let status = gs_value::encode_type(if selected.column_id == gs_catalog::MAX_ID { gs_value::Type {} } else { bound[node].descriptor },descriptor);
        if status != 0 { fail(w,status,-1); return; }
        for value in descriptor { byte(w,value,true,meter,context,Poll); } count += 1;
    }
    var edge = ast.nodes[node].first; var ordinal: u32 = 0;
    while edge >= 0 {
        if depth >= path.len { fail(w,gs_binder::LIMIT,-1); return; }
        path[depth] = ordinal; manifest(w,ast,bindings,bound,ast.edges[edge].child,path,depth + 1,count,meter,context,Poll);
        edge = ast.edges[edge].next; ordinal += 1;
    }
}
fn clear(output: Canonical&) { output.sql.clear(); output.manifest.clear(); output.ready = false; }
// scratch_lease covers the temporary rebind and fresh path-parser roots;
// destination_lease covers retained output (including failed-attempt capacity).
// Neither lease may be released until its corresponding owning roots are gone.
fn regenerate_metered<C,Poll>(schema: const gs_catalog::View&, hosts: gs_query_catalog::Hosts&,
    workspace: const gs_query_compile::Workspace&, syntax: const gs_parser::Ast&, scalar_plan: const gs_binder::Plan&, plan: const gs_relational::Plan&, output: Canonical&,
    options: gs_query_compile::Options, broker: gs_memory::Broker&, destination_lease: gs_host::Lease,
    scratch_lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    if plan.root < 0 || !scalar_plan.bound_ready || output.ready || output.sql.len != 0 || output.manifest.len != 0 ||
       !gs_host::lease_valid(broker,destination_lease,output.charged) || !gs_host::lease_valid(broker,scratch_lease,0) { return gs_binder::Diagnostic { status: gs_binder::MISUSE }; }
    var writer = Writer { workspace: workspace, syntax: syntax, scalar_plan: scalar_plan, plan: plan, schema: schema, output: output, broker: broker, lease: destination_lease, limits: options.parse };
    render(writer,syntax.statement,meter,context,Poll);
    if writer.diagnostic.status != 0 { clear(output); return writer.diagnostic; }
    var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {}; var rebound = gs_query_compile::Workspace {}; var prepared = gs_relational::Plan {};
    var binding_options = options; binding_options.persisted = true;
    let result = gs_query_compile::prepare_metered(output.sql,schema,hosts,rebound,ast,scalar,prepared,binding_options,broker,scratch_lease,meter,context,Poll);
    if result.status != 0 { clear(output); return result; }
    var paths_ast = gs_parser::Ast {}; var path_limits = options.parse;
    let available = if rebound.charged <= scratch_lease.capacity { scratch_lease.capacity - rebound.charged } else { 0 };
    if path_limits.metadata_bytes > available { path_limits.metadata_bytes = available; }
    let parsed = gs_parser::parse_metered(output.sql,paths_ast,path_limits,meter,context,Poll);
    if parsed.status != 0 { clear(output); return gs_binder::Diagnostic { status: parsed.status, start: parsed.start, end: parsed.end, subcode: parsed.subcode }; }
    number(writer,0,4,meter,context,Poll); var path: u32[256] = [0;256]; var count: i64 = 0;
    manifest(writer,paths_ast,rebound.references,scalar.bound,paths_ast.statement,path,0,count,meter,context,Poll);
    if writer.diagnostic.status != 0 { clear(output); return writer.diagnostic; }
    gs_page::write_u32(output.manifest,0,count as u32); output.ready = true; return gs_binder::Diagnostic {};
}
