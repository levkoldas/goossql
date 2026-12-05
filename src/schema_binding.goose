import .query_canonical;
import .mutation_compile;
import .schema_lower;
namespace gs_schema_binding;

// Current-only schema binding (§§9–12,24): resolve SQL by spelling, then
// compare every stable identity/type at deterministic child-ordinal paths.
// This deliberately does not use identity overrides for reopen validation.
// AST traversal follows Aho/Sethi/Ullman, Compilers §2.3: O(AST edges +
// references² + encoded bytes), O(256) traversal stack plus caller-owned roots.
// Every dynamic owner is an explicit argument; fixed output slices are already
// admitted by the caller. Leases remain live until their owning roots die.
struct Result {
    diagnostic: gs_binder::Diagnostic = gs_binder::Diagnostic {},
    sql_bytes: i64 = 0, column_bytes: i64 = 0, dependency_bytes: i64 = 0,
    name_bytes: i64 = 0
}
// Own bounded output payloads instead of carrying unrelated borrowed slices
// across parser resets. Construct after admission; pass this owner by reference.
struct Buffers { sql: u8[..], columns: u8[..], dependencies: u8[..], name: u8[..] }

struct Capacity {
    status: i32 = 0, nodes: i64 = 0, columns: i64 = 0, references: i64 = 0,
    requests: i64 = 0, outputs: i64 = 0, pool: i64 = 0, values: i64 = 0,
    parser_bytes: u64 = 0, query_bytes: u64 = 0, output_bytes: u64 = 0, metadata_bytes: u64 = 0
}
// Input-dependent upper bounds retain parser/codec hard limits. Wildcard
// expansion uses actual catalog columns, never a configured maximum allocation.
fn capacity_metered<C,Poll>(sql_bytes: i64, ast_nodes: i64, schema: const gs_catalog::View&,
    options: gs_query_compile::Options, meter: gs_work::Meter&, context: C&) -> Capacity {
    let nodes = if ast_nodes > 0 { ast_nodes * 4 + 32 } else { sql_bytes * 2 + 32 };
    var result = Capacity { nodes: min(options.parse.nodes,nodes) };
    for entry in schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { result.status = meter.status; return result; }
        if entry.kind != gs_catalog::TABLE && entry.kind != gs_catalog::VIEW { continue; }
        let bytes = schema.bytes[entry.offset..entry.offset + entry.length]; let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { result.status = record.status; return result; }
        result.columns = max(result.columns,gs_page::read_u32(gs_catalog::data(bytes,record,if entry.kind == gs_catalog::TABLE { 103 } else { 130 }),0) as i64);
    }
    result.columns = max(1,result.columns);
    result.references = min(4096,max(1,result.nodes * (result.columns + 1)));
    result.requests = min(4096,max(1,result.nodes + result.columns));
    result.outputs = min(1024,max(result.columns,result.nodes));
    result.pool = 65536 + sql_bytes * 16 + schema.bytes.len * 4 + result.nodes * 256;
    result.values = min(gs_value::MAX_ROW_BYTES,4096 + sql_bytes * 4);
    result.parser_bytes = min(options.parse.metadata_bytes,65536 + sql_bytes as u64 * 1024 + ast_nodes as u64 * 256);
    result.query_bytes = 1048576 + result.nodes as u64 * 8192 + schema.bytes.len as u64 * 8 + result.columns as u64 * 4096;
    result.output_bytes = 65536 + result.pool as u64 * 2 + result.references as u64 * 1100;
    result.metadata_bytes = 1048576 + result.pool as u64 * 8 + result.values as u64 * 4 +
        result.columns as u64 * 1024 + (result.nodes + result.requests + result.references + result.outputs) as u64 * 512;
    return result;
}

// Reuse the admitted capacity; leases/high-water ledgers remain live. Cleanup
// does not replace or refresh the caller's operation meter.
fn reset(declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&,
    scalar: gs_binder::Plan&, plan: gs_relational::Plan&, paths: gs_parser::Ast&, canonical: gs_query_canonical::Canonical&) {
    gs_query_compile::reset(workspace,plan,syntax,scalar); gs_query_canonical::clear(canonical);
    gs_parser::sync_storage(declaration); declaration.tokens.clear(); declaration.query_heads.clear();
    declaration.nodes.clear(); declaration.edges.clear(); declaration.statement = -1;
    gs_parser::sync_storage(paths); paths.tokens.clear(); paths.query_heads.clear();
    paths.nodes.clear(); paths.edges.clear(); paths.statement = -1;
}

fn child(ast: const gs_parser::Ast&, node: i64, ordinal: i64) -> i64 {
    if node < 0 || node >= ast.nodes.len { return -1; }
    var edge = ast.nodes[node].first;
    for i in ordinal { if edge < 0 { return -1; } edge = ast.edges[edge].next; }
    return if edge < 0 { -1 } else { ast.edges[edge].child };
}
fn clause(ast: const gs_parser::Ast&, node: i64, kind: i32) -> i64 {
    if node < 0 || node >= ast.nodes.len { return -1; }
    var edge = ast.nodes[node].first;
    while edge >= 0 {
        let candidate = ast.edges[edge].child;
        if ast.nodes[candidate].kind == kind { return candidate; }
        edge = ast.edges[edge].next;
    }
    return -1;
}
fn error(status: i32) -> Result { return Result { diagnostic: gs_binder::Diagnostic { status: status } }; }
fn parse_metered<C,Poll>(sql: const u8[:], ast: gs_parser::Ast&, options: gs_query_compile::Options,
    broker: gs_memory::Broker&, lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    if ast.nodes.len != 0 || ast.tokens.len != 0 || ast.edges.len != 0 || lease.category != gs_memory::METADATA ||
       !gs_host::lease_valid(broker,lease,gs_parser::storage_bytes(ast)) { return gs_binder::Diagnostic { status: gs_binder::MISUSE }; }
    var limits = options.parse;
    if limits.metadata_bytes > lease.capacity { limits.metadata_bytes = lease.capacity; }
    let parsed = gs_parser::parse_metered(sql,ast,limits,meter,context,Poll);
    return gs_binder::Diagnostic { status: parsed.status, start: parsed.start, end: parsed.end, subcode: parsed.subcode };
}

// Copy admitted syntax, not source text: stable node IDs/child paths are kept
// while scalar lowering is free to mutate its private working AST.
fn copy_ast_metered<C,Poll>(source: const gs_parser::Ast&, target: gs_parser::Ast&, broker: gs_memory::Broker&,
    lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    if target.nodes.len != 0 || target.tokens.len != 0 || target.edges.len != 0 ||
       !gs_host::lease_valid(broker,lease,gs_parser::storage_bytes(target)) { return gs_binder::Diagnostic { status: gs_binder::MISUSE }; }
    let admitted = gs_parser::admit_storage(target,source.tokens.len,source.query_heads.len,source.nodes.len,source.edges.len,lease.capacity);
    if admitted != 0 { return gs_binder::Diagnostic { status: admitted }; }
    for value in source.tokens { if !gs_work::spend(meter,context,1,Poll) { return gs_binder::Diagnostic { status: meter.status }; } target.tokens.push(value); }
    for value in source.query_heads { if !gs_work::spend(meter,context,1,Poll) { return gs_binder::Diagnostic { status: meter.status }; } target.query_heads.push(value); }
    for value in source.nodes { if !gs_work::spend(meter,context,1,Poll) { return gs_binder::Diagnostic { status: meter.status }; } target.nodes.push(value); }
    for value in source.edges { if !gs_work::spend(meter,context,1,Poll) { return gs_binder::Diagnostic { status: meter.status }; } target.edges.push(value); }
    target.statement = source.statement; return gs_binder::Diagnostic {};
}
// Decode one lexical identifier, preserving quoted bytes and folding only
// unquoted ASCII. O(identifier bytes), no allocation or catalog borrowing.
fn name_metered<C,Poll>(sql: const u8[:], ast: const gs_parser::Ast&, node: i64,
    output: u8[:], meter: gs_work::Meter&, context: C&) -> i64, i32 {
    if node < 0 || node >= ast.nodes.len { return 0,gs_binder::NAME; }
    let token = ast.tokens[ast.nodes[node].token]; let quoted = token.kind == gs_lexer::QUOTED_IDENTIFIER;
    if !quoted && token.kind != gs_lexer::IDENTIFIER { return 0,gs_binder::NAME; }
    var at = token.start + (if quoted { 1 } else { 0 }); let end = token.end - (if quoted { 1 } else { 0 }); var used: i64 = 0;
    while at < end {
        if !gs_work::spend(meter,context,1,Poll) { return 0,meter.status; }
        if used >= output.len || used >= 1024 { return 0,gs_binder::LIMIT; }
        let byte = sql[at]; output[used] = if quoted { byte } else { gs_parser::lower(byte) }; used += 1; at += 1;
        if quoted && byte == '"' && at < end && sql[at] == '"' { at += 1; }
    }
    return used,if used == 0 { gs_binder::NAME } else { 0 };
}
fn persisted(options: gs_query_compile::Options) -> gs_query_compile::Options { var result = options; result.persisted = true; return result; }

// The fresh path parser must precede AST-rewriting scalar lowering in meaning,
// not ownership: original parsed node IDs are preserved by query_compile.
fn manifest_metered<C,Poll>(sql: const u8[:], schema: const gs_catalog::View&,
    workspace: const gs_query_compile::Workspace&, syntax: const gs_parser::Ast&, scalar: const gs_binder::Plan&, plan: const gs_relational::Plan&,
    paths: gs_parser::Ast&, output: gs_query_canonical::Canonical&, options: gs_query_compile::Options,
    broker: gs_memory::Broker&, path_lease: gs_host::Lease, output_lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    if output.manifest.len != 0 || output.ready || !gs_host::lease_valid(broker,output_lease,output.charged) { return gs_binder::Diagnostic { status: gs_binder::MISUSE }; }
    let parsed = parse_metered(sql,paths,options,broker,path_lease,meter,context,Poll); if parsed.status != 0 { return parsed; }
    var writer = gs_query_canonical::Writer { workspace: workspace, syntax: syntax, scalar_plan: scalar, plan: plan,
        schema: schema, output: output, broker: broker, lease: output_lease, limits: options.parse };
    gs_query_canonical::number(writer,0,4,meter,context,Poll); var path: u32[256] = [0;256]; var count: i64 = 0;
    gs_query_canonical::manifest(writer,paths,workspace.references,scalar.bound,paths.statement,path,0,count,meter,context,Poll);
    if writer.diagnostic.status != 0 { return writer.diagnostic; }
    gs_page::write_u32(output.manifest,0,count as u32); output.ready = true; return gs_binder::Diagnostic {};
}

// Sorted insertion/deduplication over stable identity pairs. O(R²) time,
// O(1) scratch; the 4096-entry bound is the catalog's actual list bound.
fn dependencies_metered<C,Poll>(references: const gs_query_catalog::Binding[:], output: u8[:],
    meter: gs_work::Meter&, context: C&) -> i64, i32 {
    if output.len < 4 { return 0,gs_binder::LIMIT; }
    var count: i64 = 0;
    for reference in references {
        if !gs_work::spend(meter,context,1,Poll) { return 0,meter.status; }
        if reference.object_id == 0 { continue; }
        var position: i64 = 0; var duplicate = false;
        while position < count {
            if !gs_work::spend(meter,context,1,Poll) { return 0,meter.status; }
            let at = 4 + position * 28; let object = gs_page::read_u64(output,at + 4); let column = gs_page::read_u64(output,at + 12);
            if object == reference.object_id && column == reference.column_id { duplicate = true; break; }
            if object > reference.object_id || (object == reference.object_id && column > reference.column_id) { break; }
            position += 1;
        }
        if duplicate { continue; }
        if count >= 4096 || !gs_page::contains(output,4 + count * 28,28) { return 0,gs_binder::LIMIT; }
        var i = count;
        while i > position {
            if !gs_work::spend(meter,context,28,Poll) { return 0,meter.status; }
            let destination = 4 + i * 28; let source = destination - 28;
            for j in 28 { output[destination + j] = output[source + j]; } i -= 1;
        }
        let at = 4 + position * 28; gs_page::write_u32(output,at,24); gs_page::write_u64(output,at + 4,reference.object_id);
        gs_page::write_u64(output,at + 12,reference.column_id); gs_page::write_u32(output,at + 20,gs_catalog::READ | gs_catalog::STRUCTURAL);
        gs_page::write_u32(output,at + 24,0); count += 1;
    }
    gs_page::write_u32(output,0,count as u32); return 4 + count * 28,0;
}

// Encode output columns in projection order. First definition issues IDs 1..N;
// rename supplies the existing list, preserving every output ID/name/type.
// Name uniqueness uses bounded pairwise checks: O(columns² + name bytes).
fn columns_metered<C,Poll>(sql: const u8[:], declaration: const gs_parser::Ast&, names: i64,
    plan: const gs_relational::Plan&, retained: const u8[:], output: u8[:], meter: gs_work::Meter&, context: C&) -> i64, i32 {
    let fields = plan.nodes[plan.root].fields;
    if fields.count < 1 || fields.count > 1024 || output.len < 4 { return 0,gs_binder::LIMIT; }
    var old = gs_catalog::list(retained,1024);
    if retained.len != 0 && (old.status != 0 || old.count != fields.count) { return 0,gs_binder::TYPE; }
    var edge = if names < 0 { -1 } else { declaration.nodes[names].first }; var used: i64 = 4;
    for i in fields.count {
        if !gs_work::spend(meter,context,1,Poll) { return 0,meter.status; }
        let field = plan.fields[plan.ids[fields.start + i]]; var scratch: u8[1024] = [0;1024];
        var id = (i + 1) as u64; var retained_start: i64 = 0; var retained_end: i64 = 0; var explicit_length: i64 = 0;
        if retained.len != 0 {
            let span = gs_catalog::next(retained,old); if old.status != 0 { return 0,old.status; }
            let bytes = retained[span.offset..span.offset + span.length]; let column = gs_catalog::decode_column_metered(bytes,meter,context,Poll);
            if column.status != 0 { return 0,column.status; }
            if column.dropped || column.generated != 0 || column.default_value.length != 0 || !gs_cast::identical(column.descriptor,field.descriptor) { return 0,gs_binder::TYPE; }
            id = column.id; retained_start = span.offset + column.name.offset; retained_end = retained_start + column.name.length;
        } else if names >= 0 {
            if edge < 0 { return 0,gs_binder::TYPE; }
            let length,status = name_metered(sql,declaration,declaration.edges[edge].child,scratch,meter,context,Poll);
            if status != 0 { return 0,status; } explicit_length = length; edge = declaration.edges[edge].next;
        }
        let spelling = if retained.len != 0 { retained[retained_start..retained_end] }
            else if names >= 0 { scratch[..explicit_length] }
            else { plan.bytes[field.name.start..field.name.start + field.name.count] };
        if spelling.len < 1 || spelling.len > 1024 { return 0,gs_binder::NAME; }
        var previous: i64 = 4;
        for j in i {
            let length: i64 = gs_page::read_u32(output,previous); let bytes = output[previous + 4..previous + 4 + length];
            let name_length: i64 = gs_page::read_u32(bytes,20);
            if gs_catalog::equal_metered(spelling,bytes[24..24 + name_length],meter,context,Poll) { return 0,gs_binder::NAME; }
            if meter.status != 0 { return 0,meter.status; } previous += 4 + length;
        }
        let length = 36 + spelling.len; if !gs_page::contains(output,used,length + 4) { return 0,gs_binder::LIMIT; }
        if !gs_work::spend(meter,context,40,Poll) { return 0,meter.status; }
        gs_page::write_u32(output,used,length as u32); let at = used + 4;
        gs_page::write_u64(output,at,id); gs_page::write_u32(output,at + 8,0);
        let status = gs_value::encode_type(field.descriptor,output[at + 12..at + 20]); if status != 0 { return 0,status; }
        gs_page::write_u32(output,at + 20,spelling.len as u32);
        if !gs_work::spend(meter,context,spelling.len as u64,Poll) { return 0,meter.status; }
        output[at + 24..at + 24 + spelling.len].move_from(spelling);
        for j in 12 { output[at + 24 + spelling.len + j] = 0; } used += length + 4;
    }
    if edge >= 0 { return 0,gs_binder::TYPE; }
    if retained.len != 0 && old.offset != retained.len { return 0,gs_catalog::CORRUPT; }
    gs_page::write_u32(output,0,fields.count as u32); return used,0;
}

struct Text { bytes: u8[:], used: i64 = 0, status: i32 = 0 }
fn text_metered<C,Poll>(writer: Text&, bytes: const u8[:], meter: gs_work::Meter&, context: C&) {
    if writer.status != 0 { return; }
    if !gs_page::contains(writer.bytes,writer.used,bytes.len) { writer.status = gs_binder::LIMIT; return; }
    var offset: i64 = 0;
    while offset < bytes.len {
        let count = min(1024 as i64,bytes.len - offset);
        if !gs_work::spend(meter,context,count as u64,Poll) { writer.status = meter.status; return; }
        writer.bytes[writer.used..writer.used + count].move_from(bytes[offset..offset + count]);
        writer.used += count; offset += count;
    }
}
fn quote_metered<C,Poll>(writer: Text&, bytes: const u8[:], meter: gs_work::Meter&, context: C&) {
    text_metered(writer,"\"",meter,context,Poll);
    for byte in bytes { let item = [byte]; text_metered(writer,item,meter,context,Poll); if byte == '"' { text_metered(writer,"\"",meter,context,Poll); } if writer.status != 0 { return; } }
    text_metered(writer,"\"",meter,context,Poll);
}
fn definition_metered<C,Poll>(name: const u8[:], columns: const u8[:], query: const u8[:], output: u8[:], meter: gs_work::Meter&, context: C&) -> i64, i32 {
    var writer = Text { bytes: output }; text_metered(writer,"CREATE VIEW ",meter,context,Poll); quote_metered(writer,name,meter,context,Poll);
    text_metered(writer," (",meter,context,Poll); var cursor = gs_catalog::list(columns,1024); if cursor.status != 0 { return 0,cursor.status; }
    for i in cursor.count {
        if i != 0 { text_metered(writer,", ",meter,context,Poll); }
        let span = gs_catalog::next(columns,cursor); if cursor.status != 0 { return 0,cursor.status; }
        let bytes = columns[span.offset..span.offset + span.length]; let column = gs_query_catalog::column_view(bytes,meter,context,Poll); if column.status != 0 { return 0,column.status; }
        quote_metered(writer,bytes[column.name.offset..column.name.offset + column.name.length],meter,context,Poll);
    }
    text_metered(writer,") AS ",meter,context,Poll); text_metered(writer,query,meter,context,Poll);
    if writer.used > 1048576 { return 0,gs_binder::LIMIT; } return writer.used,writer.status;
}

fn finish_view_metered<C,Poll>(original: const u8[:], declaration: const gs_parser::Ast&, names: i64, name: const u8[:], retained: const u8[:],
    schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&,
    scalar: gs_binder::Plan&, plan: gs_relational::Plan&, paths: gs_parser::Ast&, canonical: gs_query_canonical::Canonical&, buffers: Buffers&,
    options: gs_query_compile::Options, broker: gs_memory::Broker&, query_lease: gs_host::Lease, path_lease: gs_host::Lease,
    output_lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> Result {
    // Render by bound AST identity, then ordinary-rebind generated SQL. No text
    // substitution occurs; aliases/output labels survive relation/column rename.
    if canonical.sql.len != 0 || canonical.manifest.len != 0 || canonical.ready || !gs_host::lease_valid(broker,output_lease,canonical.charged) { return error(gs_binder::MISUSE); }
    var writer = gs_query_canonical::Writer { workspace: workspace, syntax: syntax, scalar_plan: scalar, plan: plan,
        schema: schema, output: canonical, broker: broker, lease: output_lease, limits: options.parse };
    gs_query_canonical::render(writer,syntax.statement,meter,context,Poll); if writer.diagnostic.status != 0 { return Result { diagnostic: writer.diagnostic }; }
    gs_query_compile::reset(workspace,plan,syntax,scalar);
    let rebound = gs_query_compile::prepare_bound_metered(canonical.sql,"",schema,hosts,workspace,syntax,scalar,plan,persisted(options),broker,query_lease,meter,context,Poll);
    if rebound.status != 0 { return Result { diagnostic: rebound }; }
    let manifest = manifest_metered(canonical.sql,schema,workspace,syntax,scalar,plan,paths,canonical,options,broker,path_lease,output_lease,meter,context,Poll);
    if manifest.status != 0 { return Result { diagnostic: manifest }; }
    let columns,column_status = columns_metered(original,declaration,names,plan,retained,buffers.columns,meter,context,Poll); if column_status != 0 { canonical.ready = false; return error(column_status); }
    let dependencies,dependency_status = dependencies_metered(workspace.references,buffers.dependencies,meter,context,Poll); if dependency_status != 0 { canonical.ready = false; return error(dependency_status); }
    let sql,sql_status = definition_metered(name,buffers.columns[..columns],canonical.sql,buffers.sql,meter,context,Poll); if sql_status != 0 { canonical.ready = false; return error(sql_status); }
    return Result { sql_bytes: sql, column_bytes: columns, dependency_bytes: dependencies, name_bytes: name.len };
}

// Compile a complete CREATE VIEW statement. declaration/path parsers have
// independent admitted leases; query_lease covers the four query roots together;
// output_lease covers Canonical. Buffers must not alias those roots or input.
fn compile_view_metered<C,Poll>(sql: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&,
    paths: gs_parser::Ast&, canonical: gs_query_canonical::Canonical&, buffers: Buffers&, options: gs_query_compile::Options,
    broker: gs_memory::Broker&, declaration_lease: gs_host::Lease, query_lease: gs_host::Lease, path_lease: gs_host::Lease,
    output_lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> Result {
    let parsed = parse_metered(sql,declaration,options,broker,declaration_lease,meter,context,Poll); if parsed.status != 0 { return Result { diagnostic: parsed }; }
    return compile_parsed_view_metered(sql,schema,hosts,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,options,
        broker,query_lease,path_lease,output_lease,meter,context,Poll);
}
fn compile_parsed_view_metered<C,Poll>(sql: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    declaration: const gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&,
    paths: gs_parser::Ast&, canonical: gs_query_canonical::Canonical&, buffers: Buffers&, options: gs_query_compile::Options,
    broker: gs_memory::Broker&, query_lease: gs_host::Lease, path_lease: gs_host::Lease,
    output_lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> Result {
    if declaration.statement < 0 || declaration.nodes[declaration.statement].kind != gs_parser::CREATE_VIEW { return error(gs_binder::MISUSE); }
    let root = declaration.statement; let query = clause(declaration,root,gs_parser::QUERY); if query < 0 { return error(gs_catalog::CORRUPT); }
    let name,name_status = name_metered(sql,declaration,child(declaration,root,0),buffers.name,meter,context,Poll); if name_status != 0 { return error(name_status); }
    let copied = copy_ast_metered(declaration,syntax,broker,query_lease,meter,context,Poll); if copied.status != 0 { return Result { diagnostic: copied }; }
    syntax.statement = query;
    let prepared = gs_query_compile::prepare_parsed_metered(sql,schema,hosts,workspace,syntax,scalar,plan,persisted(options),broker,query_lease,meter,context,Poll);
    if prepared.status != 0 { return Result { diagnostic: prepared }; }
    return finish_view_metered(sql,declaration,clause(declaration,root,gs_parser::LIST),buffers.name[..name],"",schema,hosts,workspace,syntax,scalar,plan,paths,canonical,buffers,options,broker,query_lease,path_lease,output_lease,meter,context,Poll);
}

// Verify SQL/manifests, output names/types and exact dependency metadata. This
// is the real binding portion of catalog open/reload/integrity FULL callbacks;
// physical roots/row validation remain the engine callback owner's obligation.
fn verify_view_metered<C,Poll>(bytes: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&,
    paths: gs_parser::Ast&, canonical: gs_query_canonical::Canonical&, buffers: Buffers&, options: gs_query_compile::Options,
    broker: gs_memory::Broker&, declaration_lease: gs_host::Lease, query_lease: gs_host::Lease, path_lease: gs_host::Lease,
    output_lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    let record = gs_catalog::decode_metered(bytes,meter,context,Poll); if record.status != 0 { return gs_binder::Diagnostic { status: record.status }; }
    if record.kind != gs_catalog::VIEW { return gs_binder::Diagnostic { status: gs_binder::MISUSE }; }
    let sql = gs_catalog::data(bytes,record,4); let query = gs_catalog::data(bytes,record,132);
    let parsed = parse_metered(sql,declaration,options,broker,declaration_lease,meter,context,Poll); if parsed.status != 0 { return parsed; }
    let root = declaration.statement;
    if declaration.nodes[root].kind != gs_parser::CREATE_VIEW { return gs_binder::Diagnostic { status: gs_catalog::CORRUPT }; }
    let query_node = clause(declaration,root,gs_parser::QUERY); if query_node < 0 { return gs_binder::Diagnostic { status: gs_catalog::CORRUPT }; }
    let span = declaration.nodes[query_node];
    if !gs_catalog::equal_metered(sql[span.start..span.end],query,meter,context,Poll) { return gs_binder::Diagnostic { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
    let name,name_status = name_metered(sql,declaration,child(declaration,root,0),buffers.name,meter,context,Poll); if name_status != 0 { return gs_binder::Diagnostic { status: name_status }; }
    if !gs_catalog::equal_metered(buffers.name[..name],gs_catalog::data(bytes,record,1),meter,context,Poll) { return gs_binder::Diagnostic { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
    let prepared = gs_query_compile::prepare_bound_metered(query,"",schema,hosts,workspace,syntax,scalar,plan,persisted(options),broker,query_lease,meter,context,Poll); if prepared.status != 0 { return prepared; }
    let manifest = manifest_metered(query,schema,workspace,syntax,scalar,plan,paths,canonical,options,broker,path_lease,output_lease,meter,context,Poll); if manifest.status != 0 { return manifest; }
    if !gs_catalog::equal_metered(canonical.manifest,gs_catalog::data(bytes,record,131),meter,context,Poll) { return gs_binder::Diagnostic { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
    let retained = gs_catalog::data(bytes,record,130);
    let columns,column_status = columns_metered(sql,declaration,-1,plan,retained,buffers.columns,meter,context,Poll); if column_status != 0 { return gs_binder::Diagnostic { status: column_status }; }
    // Declaration labels (when present) must match retained output names, not
    // merely their count; output IDs are independently checked by catalog codec.
    let names = clause(declaration,root,gs_parser::LIST); var edge = if names < 0 { -1 } else { declaration.nodes[names].first };
    let fields = plan.nodes[plan.root].fields; var cursor = gs_catalog::list(retained,1024);
    for i in fields.count {
        let item = gs_catalog::next(retained,cursor); let encoded = retained[item.offset..item.offset + item.length]; let column = gs_query_catalog::column_view(encoded,meter,context,Poll);
        if column.status != 0 { return gs_binder::Diagnostic { status: column.status }; }
        let field = plan.fields[plan.ids[fields.start + i]].name;
        var scratch: u8[1024] = [0;1024]; var explicit_length: i64 = 0;
        if names >= 0 {
            if edge < 0 { return gs_binder::Diagnostic { status: gs_catalog::CORRUPT }; }
            let length,status = name_metered(sql,declaration,declaration.edges[edge].child,scratch,meter,context,Poll); if status != 0 { return gs_binder::Diagnostic { status: status }; }
            explicit_length = length; edge = declaration.edges[edge].next;
        }
        let expected = if names >= 0 { scratch[..explicit_length] } else { plan.bytes[field.start..field.start + field.count] };
        if !gs_catalog::equal_metered(expected,encoded[column.name.offset..column.name.offset + column.name.length],meter,context,Poll) { return gs_binder::Diagnostic { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
    }
    if edge >= 0 || columns != retained.len { return gs_binder::Diagnostic { status: gs_catalog::CORRUPT }; }
    let dependencies,status = dependencies_metered(workspace.references,buffers.dependencies,meter,context,Poll); if status != 0 { return gs_binder::Diagnostic { status: status }; }
    if !gs_catalog::equal_metered(buffers.dependencies[..dependencies],gs_catalog::data(bytes,record,5),meter,context,Poll) { return gs_binder::Diagnostic { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
    return gs_binder::Diagnostic {};
}

// The caller first verifies the old record against old_schema. Bind that same
// SQL under old_schema, then render stable identities under prospective_schema.
// The existing view output IDs/names/types survive unchanged.
fn rename_view_metered<C,Poll>(bytes: const u8[:], old_schema: const gs_catalog::View&, prospective_schema: const gs_catalog::View&,
    hosts: const gs_query_catalog::Hosts&, declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&,
    scalar: gs_binder::Plan&, plan: gs_relational::Plan&, paths: gs_parser::Ast&, canonical: gs_query_canonical::Canonical&, buffers: Buffers&,
    options: gs_query_compile::Options, broker: gs_memory::Broker&, query_lease: gs_host::Lease, path_lease: gs_host::Lease,
    output_lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> Result {
    let record = gs_catalog::decode_metered(bytes,meter,context,Poll); if record.status != 0 { return error(record.status); }
    if record.kind != gs_catalog::VIEW { return error(gs_binder::MISUSE); }
    let prepared = gs_query_compile::prepare_bound_metered(gs_catalog::data(bytes,record,132),gs_catalog::data(bytes,record,131),old_schema,hosts,workspace,syntax,scalar,plan,persisted(options),broker,query_lease,meter,context,Poll);
    if prepared.status != 0 { return Result { diagnostic: prepared }; }
    let current = gs_catalog::lookup_id(prospective_schema,record.id); if current.len == 0 { return error(gs_binder::NAME); }
    let replacement = gs_query_catalog::record_view(current,meter,context,Poll); if replacement.status != 0 { return error(replacement.status); }
    let name = gs_catalog::data(current,replacement,1);
    if name.len > buffers.name.len { return error(gs_binder::LIMIT); }
    if !gs_work::spend(meter,context,name.len as u64,Poll) { return error(meter.status); } buffers.name[..name.len].move_from(name);
    return finish_view_metered("",declaration,-1,buffers.name[..name.len],gs_catalog::data(bytes,record,130),prospective_schema,hosts,workspace,syntax,scalar,plan,paths,canonical,buffers,options,broker,query_lease,path_lease,output_lease,meter,context,Poll);
}

struct TriggerTarget {
    diagnostic: gs_binder::Diagnostic = gs_binder::Diagnostic {},
    object: u64 = 0, event: u16 = 0, when: i64 = -1, body: i64 = -1
}
// Header binding is deliberately separate from complete trigger compilation:
// it resolves the actual table/event and returns AST nodes for the WHEN/body
// binders. It never asserts that any body expression has been validated.
// Linear lexical decoding plus catalog lookup: O(name bytes + catalog entries).
fn bind_trigger_target_metered<C,Poll>(sql: const u8[:], ast: const gs_parser::Ast&, schema: const gs_catalog::View&,
    name: u8[:], meter: gs_work::Meter&, context: C&) -> TriggerTarget {
    let root = ast.statement;
    if root < 0 || root >= ast.nodes.len || ast.nodes[root].kind != gs_parser::CREATE_TRIGGER { return TriggerTarget { diagnostic: gs_binder::Diagnostic { status: gs_binder::MISUSE } }; }
    let target = child(ast,root,2); let length,status = name_metered(sql,ast,target,name,meter,context,Poll);
    if status != 0 { return TriggerTarget { diagnostic: gs_binder::Diagnostic { status: status } }; }
    let resolved = gs_query_catalog::relation(schema,name[..length],0,meter,context,Poll);
    if resolved.status != 0 || resolved.kind != gs_catalog::TABLE { return TriggerTarget { diagnostic: gs_binder::Diagnostic { status: if resolved.status != 0 { resolved.status } else { gs_binder::NAME }, node: target } }; }
    let event_node = child(ast,root,1); if event_node < 0 { return TriggerTarget { diagnostic: gs_binder::Diagnostic { status: gs_catalog::CORRUPT } }; }
    let token = ast.tokens[ast.nodes[event_node].token]; var event: u16 = 0;
    if gs_literal::word_metered(sql,token,"insert",meter,context,Poll) { event = 1; }
    else if gs_literal::word_metered(sql,token,"update",meter,context,Poll) { event = 2; }
    else if gs_literal::word_metered(sql,token,"delete",meter,context,Poll) { event = 3; }
    if meter.status != 0 { return TriggerTarget { diagnostic: gs_binder::Diagnostic { status: meter.status } }; }
    let body = clause(ast,root,gs_parser::TRIGGER_BODY); let condition = clause(ast,root,gs_parser::WHEN_EXPR);
    if event == 0 || body < 0 { return TriggerTarget { diagnostic: gs_binder::Diagnostic { status: gs_catalog::CORRUPT } }; }
    return TriggerTarget { object: resolved.id, event: event, when: if condition < 0 { -1 } else { child(ast,condition,0) }, body: body };
}

struct TriggerStorage {
    mutation: gs_mutation_compile::Storage,
    references: gs_query_catalog::Binding[..], access: u32[..],
    when_bindings: gs_schema_compile::Binding[..], expression: u8[..],
    nodes: gs_schema_expression::Node[..], edges: u32[..], atoms: u8[..], children: u32[..], literal: u8[..]
}
struct TriggerResult {
    diagnostic: gs_binder::Diagnostic = gs_binder::Diagnostic {},
    object: u64 = 0, event: u16 = 0, references: i64 = 0,
    when_bytes: i64 = 0, body_start: i64 = 0, body_bytes: i64 = 0,
    dependency_bytes: i64 = 0, name_bytes: i64 = 0
}
fn trigger_error(diagnostic: gs_binder::Diagnostic) -> TriggerResult { return TriggerResult { diagnostic: diagnostic }; }
// Append occurrence identities, coalescing only the same original AST node.
// Expanded view references have node=-1 and participate only in dependencies.
// O(references²), bounded by 4096 and charged at every comparison.
fn trigger_reference_metered<C,Poll>(storage: TriggerStorage&, result: TriggerResult&, reference: gs_query_catalog::Binding,
    access: u32, meter: gs_work::Meter&, context: C&) {
    if result.diagnostic.status != 0 || reference.object_id == 0 { return; }
    for i in result.references {
        if !gs_work::spend(meter,context,1,Poll) { result.diagnostic.status = meter.status; return; }
        if reference.node < 0 || storage.references[i].node != reference.node { continue; }
        let old = storage.references[i];
        if old.object_id != reference.object_id || old.column_id != reference.column_id || !gs_cast::identical(old.descriptor,reference.descriptor) {
            result.diagnostic = gs_binder::Diagnostic { status: gs_catalog::CORRUPT, node: reference.node }; return;
        }
        storage.access[i] |= access; return;
    }
    if result.references >= storage.references.len || result.references >= storage.access.len || result.references >= 4096 {
        result.diagnostic.status = gs_binder::LIMIT; return;
    }
    storage.references[result.references] = reference; storage.access[result.references] = access; result.references += 1;
}

// Event-valid OLD/NEW rows are hidden from bare-name lookup but available to
// explicitly qualified references. O(columns + names), O(columns) admitted IR.
fn trigger_fields_metered<C,Poll>(schema: const gs_catalog::View&, target: TriggerTarget, plan: gs_relational::Plan&,
    broker: gs_memory::Broker&, lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> gs_relational::Span, i32 {
    let bytes = gs_catalog::lookup_id(schema,target.object); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 { return gs_relational::Span {},record.status; }
    let columns = gs_catalog::data(bytes,record,103); let count = gs_page::read_u32(columns,0) as i64;
    let scopes: i64 = if target.event == 2 { 2 } else { 1 }; let fields = count * scopes;
    let required = 65536 as u64 + columns.len as u64 * scopes as u64 +
        gs_parser::array_storage(fields,gs_relational::Field {}) + gs_parser::array_storage(fields,gs_relational::Operand {}) +
        gs_parser::array_storage(fields,0 as i64) + gs_parser::array_storage(columns.len * scopes + 6,0 as u8);
    if !gs_host::lease_valid(broker,lease,required) { return gs_relational::Span {},gs_binder::LIMIT; }
    for scope in 1..3 {
        if (scope == 1 && target.event == 1) || (scope == 2 && target.event == 3) { continue; }
        let qualifier = gs_relational::Span { plan.bytes.len,3 };
        for byte in (if scope == 1 { "old" } else { "new" }) {
            if !gs_work::spend(meter,context,1,Poll) { return gs_relational::Span {},meter.status; } plan.bytes.push(byte);
        }
        var cursor = gs_catalog::list(columns,1024); if cursor.status != 0 { return gs_relational::Span {},cursor.status; }
        for i in cursor.count {
            let span = gs_catalog::next(columns,cursor); if cursor.status != 0 { return gs_relational::Span {},cursor.status; }
            let encoded = columns[span.offset..span.offset + span.length]; let column = gs_query_catalog::column_view(encoded,meter,context,Poll);
            if column.status != 0 { return gs_relational::Span {},column.status; } if column.dropped { continue; }
            let name = gs_relational::Span { plan.bytes.len,column.name.length };
            for byte in encoded[column.name.offset..column.name.offset + column.name.length] {
                if !gs_work::spend(meter,context,1,Poll) { return gs_relational::Span {},meter.status; } plan.bytes.push(byte);
            }
            let id = plan.fields.len; let operand = plan.operands.len;
            plan.fields.push(gs_relational::Field { descriptor: column.descriptor, name: name, qualifier: qualifier, visible: false,
                operand: operand, object_id: target.object, column_id: column.id });
            plan.operands.push(gs_relational::Operand { kind: gs_relational::COLUMN_INPUT, descriptor: column.descriptor, source: id,
                effects: gs_binder::Effects { row_dependent: true, schema_safe: true } }); plan.ids.push(id);
        }
    }
    return gs_relational::Span { 0,plan.ids.len },0;
}

// Replace complete parsed identifier occurrences, not text matches. The prefix
// of a qualified column is a lexical alias (OLD/NEW included), never renamed.
// Queries/scalar lowered nodes use the existing canonical renderer so stars,
// USING, scalar subqueries and NOT IN retain their actual bound semantics.
// O(AST edges * references + emitted bytes), depth bounded by parser limits.
recursive fn trigger_render_metered<C,Poll>(writer: gs_query_canonical::Writer&, source: const u8[:], node: i64,
    references: const gs_query_catalog::Binding[:], scalar_render: bool, implicit_target: i64, meter: gs_work::Meter&, context: C&) {
    if !gs_query_canonical::tick(writer,meter,context,Poll) { return; }
    if writer.depth >= writer.limits.nesting { gs_query_canonical::fail(writer,gs_binder::LIMIT,node); return; }
    let item = writer.syntax.nodes[node];
    for reference in references {
        if !gs_query_canonical::tick(writer,meter,context,Poll) { return; }
        if reference.node != node { continue; }
        if reference.column_id != gs_catalog::MAX_ID {
            let last = child(writer.syntax,node,1);
            if last >= 0 { gs_query_canonical::text(writer,source[item.start..writer.syntax.nodes[last].start],meter,context,Poll); }
        }
        let name = gs_query_canonical::catalog_name(writer,reference.object_id,reference.column_id,node,meter,context,Poll);
        gs_query_canonical::identifier(writer,name,node,meter,context,Poll);
        if node == implicit_target {
            var alias: u8[1024] = [0;1024]; let length,status = name_metered(source,writer.syntax,node,alias,meter,context,Poll);
            if status != 0 { gs_query_canonical::fail(writer,status,node); return; }
            gs_query_canonical::text(writer," AS ",meter,context,Poll); gs_query_canonical::identifier(writer,alias[..length],node,meter,context,Poll);
        }
        return;
    }
    if scalar_render && (item.kind == gs_parser::QUERY || (node < writer.scalar_plan.bound.len && writer.scalar_plan.bound[node].reached)) {
        gs_query_canonical::render(writer,node,meter,context,Poll); return;
    }
    writer.depth += 1; var position = item.start; var edge = item.first;
    while edge >= 0 {
        let nested = writer.syntax.edges[edge].child; let span = writer.syntax.nodes[nested];
        if span.start < position || span.end > item.end { gs_query_canonical::fail(writer,gs_catalog::CORRUPT,node); break; }
        gs_query_canonical::text(writer,source[position..span.start],meter,context,Poll);
        trigger_render_metered(writer,source,nested,references,scalar_render,implicit_target,meter,context,Poll); position = span.end;
        edge = writer.syntax.edges[edge].next;
    }
    if writer.diagnostic.status == 0 { gs_query_canonical::text(writer,source[position..item.end],meter,context,Poll); }
    writer.depth -= 1;
}

// Bind WHEN through the ordinary scalar binder and lower its exact resolved
// OLD/NEW identities to the declarative codec. No host, query, aggregate,
// parameter or runtime-clock expression has a schema-mode encoding.
fn trigger_when_metered<C,Poll>(source: const u8[:], schema: const gs_catalog::View&, target: TriggerTarget,
    storage: TriggerStorage&, result: TriggerResult&, syntax: gs_parser::Ast&, scalar: gs_binder::Plan&,
    broker: gs_memory::Broker&, lease: gs_host::Lease, options: gs_query_compile::Options,
    meter: gs_work::Meter&, context: C&) {
    if target.when < 0 { return; }
    let bytes = gs_catalog::lookup_id(schema,target.object); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 { result.diagnostic.status = record.status; return; }
    let columns = gs_catalog::data(bytes,record,103); var count: i64 = 0;
    let column_capacity = min(storage.when_bindings.len,2048);
    let required = 65536 as u64 + syntax.nodes.len as u64 * 512 + source.len as u64 * 2 + gs_parser::array_storage_bytes(column_capacity,128);
    if !gs_host::lease_valid(broker,lease,required) { result.diagnostic.status = gs_binder::LIMIT; return; }
    var when_columns: gs_binder::ColumnBinding[..] = [..column_capacity];
    for scope in 1..3 {
        if (scope == 1 && target.event == 1) || (scope == 2 && target.event == 3) { continue; }
        var cursor = gs_catalog::list(columns,1024);
        for i in cursor.count {
            let span = gs_catalog::next(columns,cursor); if cursor.status != 0 { result.diagnostic.status = cursor.status; return; }
            let encoded = columns[span.offset..span.offset + span.length]; let column = gs_query_catalog::column_view(encoded,meter,context,Poll);
            if column.status != 0 { result.diagnostic.status = column.status; return; } if column.dropped { continue; }
            if count >= column_capacity { result.diagnostic.status = gs_binder::LIMIT; return; }
            when_columns.push(gs_binder::ColumnBinding { name: encoded[column.name.offset..column.name.offset + column.name.length],
                qualifier: if scope == 1 { "old" } else { "new" }, index: count, descriptor: column.descriptor });
            storage.when_bindings[count] = gs_schema_compile::Binding { object_id: target.object, column_id: column.id, scope: scope as u16, descriptor: column.descriptor }; count += 1;
        }
    }
    let requests = [gs_binder::Request { node: target.when, context: gs_builtin::descriptor(gs_value::BOOLEAN) }];
    var scalar_options = options.scalar; scalar_options.mode = gs_binder::SCHEMA;
    result.diagnostic = gs_binder::bind_metered(source,syntax,requests,when_columns[..count],gs_binder::EMPTY_MAPPINGS,scalar,scalar_options,meter,context,Poll);
    if result.diagnostic.status != 0 { return; }
    for node in scalar.bound.len {
        let bound = scalar.bound[node]; if bound.column < 0 { continue; }
        if child(syntax,node,1) < 0 { result.diagnostic = gs_binder::Diagnostic { status: gs_binder::NAME, node: node }; return; }
        let binding = storage.when_bindings[bound.column];
        trigger_reference_metered(storage,result,gs_query_catalog::Binding { node: node, object_id: binding.object_id, column_id: binding.column_id, descriptor: binding.descriptor },
            gs_catalog::READ | gs_catalog::STRUCTURAL,meter,context,Poll);
    }
    if result.diagnostic.status != 0 { return; }
    var lowering = gs_schema_lower::Scratch { nodes: storage.nodes, edges: storage.edges, atoms: storage.atoms, children: storage.children, literal: storage.literal };
    let lowered = gs_schema_lower::lower_metered(source,syntax,scalar,target.when,storage.when_bindings[..count],lowering,storage.expression,meter,context,Poll);
    result.diagnostic = gs_binder::Diagnostic { status: lowered.status, node: lowered.node, start: lowered.start, end: lowered.end };
    result.when_bytes = lowered.bytes;
}

// One complete semantic pass over a trigger. Each DML request batch binds in
// the same fresh full-statement AST, preserving original child paths; retained
// identities are copied to caller storage before query roots are reused.
// O(body statements * parse/bind work + references²), no nested root owners.
fn trigger_pass_metered<C,Poll>(source: const u8[:], schema: const gs_catalog::View&, render_schema: const gs_catalog::View&,
    hosts: const gs_query_catalog::Hosts&, declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&,
    scalar: gs_binder::Plan&, plan: gs_relational::Plan&, canonical: gs_query_canonical::Canonical&, storage: TriggerStorage&, buffers: Buffers&,
    options: gs_query_compile::Options, broker: gs_memory::Broker&, declaration_lease: gs_host::Lease, query_lease: gs_host::Lease,
    output_lease: gs_host::Lease, render: bool, meter: gs_work::Meter&, context: C&) -> TriggerResult {
    let parsed = parse_metered(source,declaration,options,broker,declaration_lease,meter,context,Poll); if parsed.status != 0 { return trigger_error(parsed); }
    return trigger_parsed_pass_metered(source,schema,render_schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,
        options,broker,query_lease,output_lease,render,meter,context,Poll);
}
fn trigger_parsed_pass_metered<C,Poll>(source: const u8[:], schema: const gs_catalog::View&, render_schema: const gs_catalog::View&,
    hosts: const gs_query_catalog::Hosts&, declaration: const gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&,
    scalar: gs_binder::Plan&, plan: gs_relational::Plan&, canonical: gs_query_canonical::Canonical&, storage: TriggerStorage&, buffers: Buffers&,
    options: gs_query_compile::Options, broker: gs_memory::Broker&, query_lease: gs_host::Lease, output_lease: gs_host::Lease,
    render: bool, meter: gs_work::Meter&, context: C&) -> TriggerResult {
    let target = bind_trigger_target_metered(source,declaration,schema,buffers.name,meter,context,Poll); if target.diagnostic.status != 0 { return trigger_error(target.diagnostic); }
    var result = TriggerResult { object: target.object, event: target.event };
    let name,name_status = name_metered(source,declaration,child(declaration,declaration.statement,0),buffers.name,meter,context,Poll);
    if name_status != 0 { return trigger_error(gs_binder::Diagnostic { status: name_status }); } result.name_bytes = name;
    // Parameters are forbidden everywhere, including syntactically unreachable
    // body branches that may not contribute a scalar request.
    for node in declaration.nodes {
        if !gs_work::spend(meter,context,1,Poll) { return trigger_error(gs_binder::Diagnostic { status: meter.status }); }
        if node.kind == gs_parser::PARAMETER { return trigger_error(gs_binder::Diagnostic { status: gs_binder::TYPE, start: node.start, end: node.end }); }
    }
    trigger_reference_metered(storage,result,gs_query_catalog::Binding { node: child(declaration,declaration.statement,2), object_id: target.object,
        column_id: gs_catalog::MAX_ID, descriptor: gs_value::Type {} },gs_catalog::STRUCTURAL,meter,context,Poll);
    gs_query_compile::reset(workspace,plan,syntax,scalar);
    let when_parse = copy_ast_metered(declaration,syntax,broker,query_lease,meter,context,Poll); if when_parse.status != 0 { return trigger_error(when_parse); }
    trigger_when_metered(source,schema,target,storage,result,syntax,scalar,broker,query_lease,options,meter,context,Poll);
    if result.diagnostic.status != 0 { return result; }
    if render {
        var writer = gs_query_canonical::Writer { workspace: workspace, syntax: syntax, scalar_plan: scalar, plan: plan, schema: render_schema,
            output: canonical, broker: broker, lease: output_lease, limits: options.parse };
        gs_query_canonical::text(writer,"CREATE TRIGGER ",meter,context,Poll); gs_query_canonical::identifier(writer,buffers.name[..name],-1,meter,context,Poll);
        gs_query_canonical::text(writer,if target.event == 1 { " AFTER INSERT ON " } else { if target.event == 2 { " AFTER UPDATE ON " } else { " AFTER DELETE ON " } },meter,context,Poll);
        gs_query_canonical::identifier(writer,gs_query_canonical::catalog_name(writer,target.object,gs_catalog::MAX_ID,-1,meter,context,Poll),-1,meter,context,Poll);
        gs_query_canonical::text(writer," FOR EACH ROW ",meter,context,Poll);
        if target.when >= 0 {
            gs_query_canonical::text(writer,"WHEN (",meter,context,Poll);
            trigger_render_metered(writer,source,target.when,storage.references[..result.references],false,-1,meter,context,Poll);
            gs_query_canonical::text(writer,") ",meter,context,Poll);
        }
        gs_query_canonical::text(writer,"BEGIN ",meter,context,Poll); if writer.diagnostic.status != 0 { return trigger_error(writer.diagnostic); }
    }
    var edge = declaration.nodes[target.body].first;
    while edge >= 0 {
        if !gs_work::spend(meter,context,1,Poll) { return trigger_error(gs_binder::Diagnostic { status: meter.status }); }
        let statement = declaration.edges[edge].child;
        gs_query_compile::reset(workspace,plan,syntax,scalar);
        let body_parse = copy_ast_metered(declaration,syntax,broker,query_lease,meter,context,Poll); if body_parse.status != 0 { return trigger_error(body_parse); }
        let outer,outer_status = trigger_fields_metered(schema,target,plan,broker,query_lease,meter,context,Poll);
        if outer_status != 0 { return trigger_error(gs_binder::Diagnostic { status: outer_status }); }
        var prepared = gs_mutation_compile::collect_metered(source,syntax,statement,schema,outer,gs_mutation_compile::view(storage.mutation),plan,broker,query_lease,true,meter,context,Poll);
        if prepared.diagnostic.status != 0 { return trigger_error(prepared.diagnostic); }
        let lowered = gs_mutation_compile::lower_metered(source,schema,hosts,storage.mutation.values,storage.mutation.assignments,storage.mutation.requests,prepared,workspace,syntax,scalar,plan,persisted(options),broker,query_lease,meter,context,Poll);
        if lowered.status != 0 { return trigger_error(lowered); }
        for i in prepared.references {
            trigger_reference_metered(storage,result,storage.mutation.references[i],gs_catalog::READ | gs_catalog::WRITE | gs_catalog::STRUCTURAL,meter,context,Poll);
        }
        for i in prepared.insert_columns {
            let column = storage.mutation.columns[storage.mutation.insert_columns[i]];
            trigger_reference_metered(storage,result,gs_query_catalog::Binding { node: -1, object_id: prepared.table, column_id: column.id, descriptor: column.descriptor },
                gs_catalog::WRITE | gs_catalog::STRUCTURAL,meter,context,Poll);
        }
        for reference in workspace.references {
            var occurrence = reference; if occurrence.node >= declaration.nodes.len { occurrence.node = -1; }
            trigger_reference_metered(storage,result,occurrence,gs_catalog::READ | gs_catalog::STRUCTURAL,meter,context,Poll);
        }
        if result.diagnostic.status != 0 { return result; }
        if render {
            var writer = gs_query_canonical::Writer { workspace: workspace, syntax: syntax, scalar_plan: scalar, plan: plan, schema: render_schema,
                output: canonical, broker: broker, lease: output_lease, limits: options.parse };
            let kind = syntax.nodes[statement].kind;
            let implicit = if (kind == gs_parser::UPDATE || kind == gs_parser::DELETE) && clause(syntax,statement,gs_parser::ALIAS) < 0 { child(syntax,statement,0) } else { -1 };
            trigger_render_metered(writer,source,statement,storage.references[..result.references],true,implicit,meter,context,Poll);
            gs_query_canonical::text(writer,"; ",meter,context,Poll); if writer.diagnostic.status != 0 { return trigger_error(writer.diagnostic); }
        }
        edge = declaration.edges[edge].next;
    }
    if render {
        var writer = gs_query_canonical::Writer { workspace: workspace, syntax: syntax, scalar_plan: scalar, plan: plan, schema: render_schema,
            output: canonical, broker: broker, lease: output_lease, limits: options.parse };
        gs_query_canonical::text(writer,"END",meter,context,Poll); if writer.diagnostic.status != 0 { return trigger_error(writer.diagnostic); }
    }
    let body = declaration.nodes[target.body]; result.body_start = body.start; result.body_bytes = body.end - body.start;
    return result;
}

// Typed manifest emission uses occurrence descriptors copied before per-body
// plans reset. DFS pre-order is the canonical list order; O(nodes * references).
recursive fn trigger_manifest_metered<C,Poll>(writer: gs_query_canonical::Writer&, ast: const gs_parser::Ast&,
    references: const gs_query_catalog::Binding[:], node: i64, path: u32[:], depth: i64, count: i64&,
    meter: gs_work::Meter&, context: C&) {
    if !gs_query_canonical::tick(writer,meter,context,Poll) { return; }
    for reference in references {
        if !gs_query_canonical::tick(writer,meter,context,Poll) { return; } if reference.node != node { continue; }
        if depth < 1 || depth > 256 || count >= 4096 { gs_query_canonical::fail(writer,gs_binder::LIMIT,node); return; }
        gs_query_canonical::number(writer,(28 + depth * 4) as u64,4,meter,context,Poll);
        gs_query_canonical::number(writer,depth as u64,2,meter,context,Poll); gs_query_canonical::number(writer,0,2,meter,context,Poll);
        for i in depth { gs_query_canonical::number(writer,path[i] as u64,4,meter,context,Poll); }
        gs_query_canonical::number(writer,reference.object_id,8,meter,context,Poll); gs_query_canonical::number(writer,reference.column_id,8,meter,context,Poll);
        var descriptor: u8[8] = [0;8]; let status = gs_value::encode_type(if reference.column_id == gs_catalog::MAX_ID { gs_value::Type {} } else { reference.descriptor },descriptor);
        if status != 0 { gs_query_canonical::fail(writer,status,node); return; }
        for byte in descriptor { gs_query_canonical::byte(writer,byte,true,meter,context,Poll); } count += 1; break;
    }
    var edge = ast.nodes[node].first; var ordinal: u32 = 0;
    while edge >= 0 {
        if depth >= path.len { gs_query_canonical::fail(writer,gs_binder::LIMIT,node); return; }
        path[depth] = ordinal; trigger_manifest_metered(writer,ast,references,ast.edges[edge].child,path,depth + 1,count,meter,context,Poll);
        ordinal += 1; edge = ast.edges[edge].next;
    }
}

fn finish_trigger_metered<C,Poll>(result: TriggerResult, schema: const gs_catalog::View&, declaration: const gs_parser::Ast&,
    workspace: const gs_query_compile::Workspace&, syntax: const gs_parser::Ast&, scalar: const gs_binder::Plan&, plan: const gs_relational::Plan&,
    canonical: gs_query_canonical::Canonical&, storage: TriggerStorage&, buffers: Buffers&, options: gs_query_compile::Options,
    broker: gs_memory::Broker&, output_lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> TriggerResult {
    var completed = result; if completed.diagnostic.status != 0 { return completed; }
    var writer = gs_query_canonical::Writer { workspace: workspace, syntax: syntax, scalar_plan: scalar, plan: plan, schema: schema,
        output: canonical, broker: broker, lease: output_lease, limits: options.parse };
    gs_query_canonical::number(writer,0,4,meter,context,Poll); var path: u32[256] = [0;256]; var count: i64 = 0;
    trigger_manifest_metered(writer,declaration,storage.references[..completed.references],declaration.statement,path,0,count,meter,context,Poll);
    if writer.diagnostic.status != 0 { return trigger_error(writer.diagnostic); } gs_page::write_u32(canonical.manifest,0,count as u32);
    let length,status = dependencies_metered(storage.references[..completed.references],buffers.dependencies,meter,context,Poll);
    if status != 0 { return trigger_error(gs_binder::Diagnostic { status: status }); }
    // Merge exact per-occurrence access masks into the sorted identity list.
    let dependencies = gs_page::read_u32(buffers.dependencies,0) as i64;
    for i in dependencies {
        let at = 4 + i * 28; let object = gs_page::read_u64(buffers.dependencies,at + 4); let column = gs_page::read_u64(buffers.dependencies,at + 12); var access: u32 = 0;
        for j in completed.references {
            if !gs_work::spend(meter,context,1,Poll) { return trigger_error(gs_binder::Diagnostic { status: meter.status }); }
            let reference = storage.references[j]; if reference.object_id == object && reference.column_id == column { access |= storage.access[j]; }
        }
        gs_page::write_u32(buffers.dependencies,at + 20,access);
    }
    completed.dependency_bytes = length; canonical.ready = true; return completed;
}

// Canonicalize, then rebind the emitted complete CREATE TRIGGER to obtain fresh
// child paths and WHEN bytes. INSERT SELECT support is the real mutation/query
// compiler path; its nonzero diagnostic propagates without successful metadata.
fn compile_trigger_metered<C,Poll>(source: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&,
    canonical: gs_query_canonical::Canonical&, storage: TriggerStorage&, buffers: Buffers&, options: gs_query_compile::Options,
    broker: gs_memory::Broker&, declaration_lease: gs_host::Lease, query_lease: gs_host::Lease, output_lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> TriggerResult {
    let parsed = parse_metered(source,declaration,options,broker,declaration_lease,meter,context,Poll); if parsed.status != 0 { return trigger_error(parsed); }
    return compile_parsed_trigger_metered(source,schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,options,
        broker,declaration_lease,query_lease,output_lease,meter,context,Poll);
}
fn compile_parsed_trigger_metered<C,Poll>(source: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&,
    canonical: gs_query_canonical::Canonical&, storage: TriggerStorage&, buffers: Buffers&, options: gs_query_compile::Options,
    broker: gs_memory::Broker&, declaration_lease: gs_host::Lease, query_lease: gs_host::Lease, output_lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> TriggerResult {
    if canonical.ready || canonical.sql.len != 0 || canonical.manifest.len != 0 || !gs_host::lease_valid(broker,output_lease,canonical.charged) { return trigger_error(gs_binder::Diagnostic { status: gs_binder::MISUSE }); }
    let first = trigger_parsed_pass_metered(source,schema,schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,options,broker,query_lease,output_lease,true,meter,context,Poll);
    if first.diagnostic.status != 0 { return first; }
    gs_parser::sync_storage(declaration); declaration.tokens.clear(); declaration.query_heads.clear(); declaration.nodes.clear(); declaration.edges.clear(); declaration.statement = -1;
    let second = trigger_pass_metered(canonical.sql,schema,schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,options,broker,declaration_lease,query_lease,output_lease,false,meter,context,Poll);
    return finish_trigger_metered(second,schema,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,options,broker,output_lease,meter,context,Poll);
}

fn verify_trigger_metered<C,Poll>(bytes: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&,
    canonical: gs_query_canonical::Canonical&, storage: TriggerStorage&, buffers: Buffers&, options: gs_query_compile::Options,
    broker: gs_memory::Broker&, declaration_lease: gs_host::Lease, query_lease: gs_host::Lease, output_lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    if canonical.ready || canonical.manifest.len != 0 || !gs_host::lease_valid(broker,output_lease,canonical.charged) { return gs_binder::Diagnostic { status: gs_binder::MISUSE }; }
    let record = gs_catalog::decode_metered(bytes,meter,context,Poll); if record.status != 0 { return gs_binder::Diagnostic { status: record.status }; }
    if record.kind != gs_catalog::TRIGGER { return gs_binder::Diagnostic { status: gs_binder::MISUSE }; }
    let source = gs_catalog::data(bytes,record,4);
    let bound = trigger_pass_metered(source,schema,schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,options,broker,declaration_lease,query_lease,output_lease,false,meter,context,Poll);
    let result = finish_trigger_metered(bound,schema,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,options,broker,output_lease,meter,context,Poll);
    if result.diagnostic.status != 0 { return result.diagnostic; }
    if result.object != gs_page::read_u64(gs_catalog::data(bytes,record,140),0) || result.event != gs_page::read_u16(gs_catalog::data(bytes,record,141),0) { return gs_binder::Diagnostic { status: gs_catalog::CORRUPT }; }
    if !gs_catalog::equal_metered(buffers.name[..result.name_bytes],gs_catalog::data(bytes,record,1),meter,context,Poll) ||
       !gs_catalog::equal_metered(source[result.body_start..result.body_start + result.body_bytes],gs_catalog::data(bytes,record,143),meter,context,Poll) ||
       !gs_catalog::equal_metered(storage.expression[..result.when_bytes],gs_catalog::data(bytes,record,142),meter,context,Poll) ||
       !gs_catalog::equal_metered(canonical.manifest,gs_catalog::data(bytes,record,144),meter,context,Poll) ||
       !gs_catalog::equal_metered(buffers.dependencies[..result.dependency_bytes],gs_catalog::data(bytes,record,5),meter,context,Poll) {
        return gs_binder::Diagnostic { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } };
    }
    return gs_binder::Diagnostic {};
}

// Caller verifies old bytes first, then resets the supplied owners. Stable
// references are bound in old_schema and rendered against the prospective view.
fn rename_trigger_metered<C,Poll>(bytes: const u8[:], old_schema: const gs_catalog::View&, prospective_schema: const gs_catalog::View&,
    hosts: const gs_query_catalog::Hosts&, declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&,
    scalar: gs_binder::Plan&, plan: gs_relational::Plan&, canonical: gs_query_canonical::Canonical&, storage: TriggerStorage&, buffers: Buffers&,
    options: gs_query_compile::Options, broker: gs_memory::Broker&, declaration_lease: gs_host::Lease, query_lease: gs_host::Lease,
    output_lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> TriggerResult {
    if canonical.ready || canonical.sql.len != 0 || canonical.manifest.len != 0 || !gs_host::lease_valid(broker,output_lease,canonical.charged) { return trigger_error(gs_binder::Diagnostic { status: gs_binder::MISUSE }); }
    let record = gs_catalog::decode_metered(bytes,meter,context,Poll); if record.status != 0 { return trigger_error(gs_binder::Diagnostic { status: record.status }); }
    if record.kind != gs_catalog::TRIGGER { return trigger_error(gs_binder::Diagnostic { status: gs_binder::MISUSE }); }
    let first = trigger_pass_metered(gs_catalog::data(bytes,record,4),old_schema,prospective_schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,options,broker,declaration_lease,query_lease,output_lease,true,meter,context,Poll);
    if first.diagnostic.status != 0 { return first; }
    gs_parser::sync_storage(declaration); declaration.tokens.clear(); declaration.query_heads.clear(); declaration.nodes.clear(); declaration.edges.clear(); declaration.statement = -1;
    let second = trigger_pass_metered(canonical.sql,prospective_schema,prospective_schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,options,broker,declaration_lease,query_lease,output_lease,false,meter,context,Poll);
    return finish_trigger_metered(second,prospective_schema,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,options,broker,output_lease,meter,context,Poll);
}
