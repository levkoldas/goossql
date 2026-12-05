import .engine_query;
import .engine_ddl;
namespace gs_engine_schema_prepare;

// Production preparation owns no pager statement and publishes nothing. The
// caller's AST is consumed directly; only ddl_store's detached immutable IR
// survives this scope. Compilation leases belong to their actual root owners.
struct Shape {
    status: i32 = 0, pool: i64 = 0, columns: i64 = 0, constraints: i64 = 0,
    indexes: i64 = 0, dependencies: i64 = 0, nodes: i64 = 0,
    registers: i64 = 0, values: i64 = 0, arena: i64 = 0, charge: u64 = 0
}
fn diagnostic(value: gs_schema_ddl::Result) -> gs_binder::Diagnostic {
    return gs_binder::Diagnostic { status: value.status, node: value.node, start: value.start, end: value.end,
        subcode: value.subcode, object: value.object };
}
recursive fn subtree_nodes<C,Poll>(ast: const gs_parser::Ast&, node: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    if node < 0 || !gs_work::spend(meter,context,1,Poll) { return 0; }
    var count: i64 = 1; var edge = ast.nodes[node].first;
    while edge >= 0 && meter.status == 0 {
        count += subtree_nodes(ast,ast.edges[edge].child,meter,context,Poll); edge = ast.edges[edge].next;
    }
    return count;
}
// A source/target-derived bump-arena bound: imported semantic fields, repeated
// canonical renderings and per-expression lowering all remain independently
// checked by the existing codecs. Sizing scans O(AST + catalog bytes); no
// fixture column count, default parser maximum, or file size becomes capacity.
fn shape<C,Poll>(sql: const u8[:], ast: const gs_parser::Ast&, schema: const gs_catalog::View&,
    options: gs_query_compile::Options, meter: gs_work::Meter&, context: C&) -> Shape {
    var result = Shape { arena: 4096 }; let kind = ast.nodes[ast.statement].kind;
    for at in ast.nodes.len {
        if !gs_work::spend(meter,context,1,Poll) { return Shape { status: meter.status }; }
        let node = ast.nodes[at];
        if node.kind == gs_parser::COLUMN { result.columns += 1; }
        if node.kind != gs_parser::CONSTRAINT { continue; }
        let token = ast.tokens[node.token];
        let backing = gs_literal::word_metered(sql,token,"primary",meter,context,Poll) ||
            gs_literal::word_metered(sql,token,"unique",meter,context,Poll) ||
            gs_literal::word_metered(sql,token,"foreign",meter,context,Poll) ||
            gs_literal::word_metered(sql,token,"references",meter,context,Poll);
        if backing { result.indexes += 1; }
        if backing || gs_literal::word_metered(sql,token,"not",meter,context,Poll) ||
           gs_literal::word_metered(sql,token,"check",meter,context,Poll) { result.constraints += 1; }
        if gs_literal::word_metered(sql,token,"default",meter,context,Poll) {
            let first = gs_schema_ddl::child(ast,at,0);
            let value = if first >= 0 && ast.nodes[first].kind == gs_parser::NAME && ast.nodes[first].end <= token.start { gs_schema_ddl::child(ast,at,1) } else { first };
            if value < 0 { return Shape { status: gs_catalog::CORRUPT }; }
            let count = subtree_nodes(ast,value,meter,context,Poll);
            result.arena = max(result.arena,min(gs_value::MAX_ROW_BYTES,4096 + (ast.nodes[value].end - ast.nodes[value].start) * max(1,count) * 8));
        }
    }
    if meter.status != 0 { return Shape { status: meter.status }; }
    if kind == gs_parser::CREATE_INDEX { result.indexes += 1; }
    var imported: i64 = 0; var target: u64 = 0;
    if kind == gs_parser::ALTER || kind == gs_parser::CREATE_INDEX {
        var name: u8[1024] = [0;1024];
        let node = gs_schema_ddl::child(ast,ast.statement,if kind == gs_parser::ALTER { 0 } else { 1 });
        let length,status = gs_schema_binding::name_metered(sql,ast,node,name,meter,context,Poll);
        if status != 0 { return Shape { status: status }; }
        let resolved = gs_catalog::resolve_name_metered(schema,gs_catalog::Name { bytes: name[..length], quoted: true },gs_catalog::TABLE,0,meter,context,Poll);
        if resolved.status != 0 { return Shape { status: resolved.status }; } target = resolved.id;
        let bytes = gs_catalog::lookup_id(schema,target); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { return Shape { status: record.status }; }
        result.columns += gs_page::read_u32(gs_catalog::data(bytes,record,103),0) as i64;
        imported = bytes.len;
        if kind == gs_parser::ALTER {
            let ids = gs_catalog::data(bytes,record,105); let count = gs_page::read_u32(ids,0) as i64; result.constraints += count;
            for i in count {
                if !gs_work::spend(meter,context,1,Poll) { return Shape { status: meter.status }; }
                imported += gs_catalog::lookup_id(schema,gs_page::read_u64(ids,4 + i * 8)).len;
            }
            for entry in schema.entries {
                if !gs_work::spend(meter,context,1,Poll) { return Shape { status: meter.status }; }
                if entry.kind != gs_catalog::INDEX { continue; }
                let wire = schema.bytes[entry.offset..entry.offset + entry.length]; let r = gs_query_catalog::record_view(wire,meter,context,Poll);
                if r.status != 0 { return Shape { status: r.status }; }
                if gs_page::read_u64(gs_catalog::data(wire,r,110),0) == target { result.indexes += 1; imported += wire.len; }
            }
        }
    }
    let nodes = ast.nodes.len;
    result.pool = 65536 + (sql.len * 16 + imported * 4 + nodes * 512 + result.columns * 128) * (result.indexes + 2);
    result.nodes = min(gs_schema_expression::MAX_NODES,max(32,max(nodes * nodes * 4,imported)));
    result.dependencies = min(4096,max(1,nodes + result.columns * 2 + result.constraints * 4 + result.indexes * 64));
    result.registers = min(options.scalar.instructions,nodes * 32 + 32);
    result.values = min(gs_value::MAX_ROW_BYTES,4096 + sql.len * 4 + imported);
    result.charge = 65536 + nodes as u64 * 8192 + sql.len as u64 * 16 +
        gs_parser::array_storage(result.pool,0 as u8) * 3 +
        gs_parser::array_storage(result.columns,gs_schema_ddl::Column {}) * 2 +
        gs_parser::array_storage(result.constraints,gs_schema_ddl::Constraint {}) * 2 +
        gs_parser::array_storage(result.indexes,gs_schema_ddl::Index {}) * 2 +
        gs_parser::array_storage(result.indexes + 1,gs_schema_ddl::Allocation {}) +
        gs_parser::array_storage(result.dependencies,gs_schema_ddl::Dependency {}) +
        gs_parser::array_storage(result.columns,gs_schema_compile::Binding {}) +
        gs_parser::array_storage_bytes(result.columns,128) + gs_parser::array_storage_bytes(result.registers,256) +
        gs_parser::array_storage(result.registers,false) + gs_parser::array_storage(result.arena,0 as u8) +
        gs_parser::array_storage(result.nodes,gs_schema_expression::Node {}) +
        gs_parser::array_storage(result.nodes,0 as u32) * 2 + gs_parser::array_storage(result.values,0 as u8);
    return result;
}
fn structural(h: gs_statement_pool::Handle, sql: const u8[:], ast: gs_parser::Ast&, options: gs_query_compile::Options) -> gs_binder::Diagnostic {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let schema = gs_catalog::view(c.cache); let need = shape(sql,ast,schema,options,s.work,s.polling,gs_polling::poll);
    if need.status != 0 { return gs_binder::Diagnostic { status: need.status }; }
    var lease = gs_host::Lease {}; var result = gs_binder::Diagnostic {};
    result.status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,need.charge,lease).status;
    if result.status != 0 { return result; }
    {
        var blueprint = gs_schema_ddl::Blueprint {};
        var json = gs_json::Budget { gs_engine_runtime::broker,h.owner };
        var pool = gs_schema_verify::filled_metered(need.pool,0 as u8,s.work,s.polling,gs_polling::poll);
        var columns = gs_schema_verify::filled_metered(need.columns,gs_schema_ddl::Column {},s.work,s.polling,gs_polling::poll);
        var constraints = gs_schema_verify::filled_metered(need.constraints,gs_schema_ddl::Constraint {},s.work,s.polling,gs_polling::poll);
        var indexes = gs_schema_verify::filled_metered(need.indexes,gs_schema_ddl::Index {},s.work,s.polling,gs_polling::poll);
        var dependencies = gs_schema_verify::filled_metered(need.dependencies,gs_schema_ddl::Dependency {},s.work,s.polling,gs_polling::poll);
        var bindings = gs_schema_verify::filled_metered(need.columns,gs_schema_compile::Binding {},s.work,s.polling,gs_polling::poll);
        var names = gs_schema_verify::filled_metered(need.columns,gs_binder::ColumnBinding { name: "" },s.work,s.polling,gs_polling::poll);
        var defined = gs_schema_verify::filled_metered(need.registers,false,s.work,s.polling,gs_polling::poll);
        var arena = gs_schema_verify::filled_metered(need.arena,0 as u8,s.work,s.polling,gs_polling::poll);
        var nodes = gs_schema_verify::filled_metered(need.nodes,gs_schema_expression::Node {},s.work,s.polling,gs_polling::poll);
        var edges = gs_schema_verify::filled_metered(need.nodes,0 as u32,s.work,s.polling,gs_polling::poll);
        var atoms = gs_schema_verify::filled_metered(need.pool,0 as u8,s.work,s.polling,gs_polling::poll);
        var children = gs_schema_verify::filled_metered(need.nodes,0 as u32,s.work,s.polling,gs_polling::poll);
        var literal = gs_schema_verify::filled_metered(need.values,0 as u8,s.work,s.polling,gs_polling::poll);
        var records: u8[0] = []; var offsets: i64[0] = [];
        var compiler = gs_schema_ddl::Compiler { sql: sql, ast: ast, json: json, schema: schema, options: options.scalar,
            next_object: c.session.next_object, scratch: gs_schema_ddl::Scratch { pool: pool, records: records, offsets: offsets,
                columns: columns, constraints: constraints, indexes: indexes, dependencies: dependencies, bindings: bindings,
                names: names, defined: defined, arena: arena,
                lower: gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: literal } } };
        if s.work.status != 0 { result.status = s.work.status; }
        else {
            result = diagnostic(gs_schema_ddl::prepare_metered(compiler,blueprint,c.session,gs_engine_runtime::broker,lease,s.work,s.polling,gs_polling::poll));
            if result.status == 0 {
                let installed = gs_ddl_store::install_metered(gs_engine_runtime::ddl,gs_engine_runtime::ddl_accounting,gs_engine_runtime::broker,h.owner,
                    gs_schema_ddl::view(blueprint),s.work,s.polling,gs_polling::poll);
                s.ddl = installed.handle; result.status = installed.status; s.diagnostic.query.secondary = installed.cleanup_status;
            }
        }
    }
    let released = gs_host::release(gs_engine_runtime::broker,lease);
    if result.status == 0 { result.status = released; } else if s.diagnostic.query.secondary == 0 { s.diagnostic.query.secondary = released; }
    return result;
}
fn metadata(h: gs_statement_pool::Handle, sql: const u8[:], hosts: const gs_query_catalog::Hosts&,
    syntax: gs_parser::Ast&, compilation: gs_host::Lease, options: gs_query_compile::Options) -> gs_binder::Diagnostic {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let schema = gs_catalog::view(c.cache); let kind = syntax.nodes[syntax.statement].kind;
    let need = gs_schema_binding::capacity_metered(sql.len,syntax.nodes.len,schema,options,s.work,s.polling,gs_polling::poll);
    if need.status != 0 { return gs_binder::Diagnostic { status: need.status }; }
    var leases: gs_host::Lease[4] = [gs_host::Lease {};4]; var count: i64 = 0; var result = gs_binder::Diagnostic {};
    let column_bytes = 4 + need.outputs * (40 + min(1024,max(sql.len,schema.bytes.len)));
    let charge = need.metadata_bytes + gs_parser::array_storage(column_bytes,0 as u8) + gs_parser::array_storage(need.pool,0 as u8) * 4;
    let capacities = [need.parser_bytes,need.parser_bytes,need.output_bytes,charge];
    for i in 4 {
        result.status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,capacities[i],leases[i]).status;
        if result.status != 0 { break; } count += 1;
    }
    if result.status == 0 {
        // Canonical rebinding clears the query owners. Keep those roots local
        // so they cannot alias the catalog view or the caller's parser.
        var workspace = gs_query_compile::Workspace {}; var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {};
        var declaration = gs_parser::Ast {}; var paths = gs_parser::Ast {}; var canonical = gs_query_canonical::Canonical {};
        var blueprint = gs_schema_ddl::Blueprint {}; var empty = gs_parser::Ast {};
        var json = gs_json::Budget { gs_engine_runtime::broker,h.owner };
        var buffers = gs_schema_binding::Buffers {
            sql: gs_schema_verify::filled_metered(need.pool,0 as u8,s.work,s.polling,gs_polling::poll),
            columns: gs_schema_verify::filled_metered(column_bytes,0 as u8,s.work,s.polling,gs_polling::poll),
            dependencies: gs_schema_verify::filled_metered(4 + need.references * 28,0 as u8,s.work,s.polling,gs_polling::poll), name: [0;1024] };
        var pool = gs_schema_verify::filled_metered(need.pool,0 as u8,s.work,s.polling,gs_polling::poll);
        var records = gs_schema_verify::filled_metered(need.pool,0 as u8,s.work,s.polling,gs_polling::poll);
        var offsets: i64[2] = [0;2]; var columns: gs_schema_ddl::Column[0] = []; var constraints: gs_schema_ddl::Constraint[0] = [];
        var indexes: gs_schema_ddl::Index[0] = []; var dependencies: gs_schema_ddl::Dependency[0] = []; var bindings: gs_schema_compile::Binding[0] = [];
        var names: gs_binder::ColumnBinding[0] = []; var defined: bool[0] = []; var arena: u8[0] = [];
        var nodes: gs_schema_expression::Node[0] = []; var edges: u32[0] = []; var atoms: u8[0] = []; var children: u32[0] = []; var literal: u8[0] = [];
        if s.work.status != 0 { result.status = s.work.status; }
        else { result = gs_schema_binding::copy_ast_metered(syntax,declaration,gs_engine_runtime::broker,leases[0],s.work,s.polling,gs_polling::poll); }
        if result.status == 0 {
            gs_query_compile::reset(workspace,plan,syntax,scalar);
            var compiler = gs_schema_ddl::Compiler { sql: "", ast: empty, json: json, schema: schema, options: options.scalar,
                next_object: c.session.next_object, scratch: gs_schema_ddl::Scratch { pool: pool, records: records, offsets: offsets,
                    columns: columns, constraints: constraints, indexes: indexes, dependencies: dependencies, bindings: bindings,
                    names: names, defined: defined, arena: arena,
                    lower: gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: literal } } };
            var bound = gs_schema_ddl::Result {};
            if kind == gs_parser::CREATE_VIEW {
                let made = gs_schema_binding::compile_parsed_view_metered(sql,schema,hosts,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,
                    options,gs_engine_runtime::broker,compilation,leases[1],leases[2],s.work,s.polling,gs_polling::poll);
                bound = gs_schema_ddl::encode_view_metered(compiler,made,buffers,canonical,0,s.work,s.polling,gs_polling::poll);
            } else {
                var storage = gs_schema_verify::trigger_storage_metered(need,s.work,s.polling,gs_polling::poll);
                if s.work.status != 0 { bound.status = s.work.status; }
                else {
                    let made = gs_schema_binding::compile_parsed_trigger_metered(sql,schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,
                        options,gs_engine_runtime::broker,leases[0],compilation,leases[2],s.work,s.polling,gs_polling::poll);
                    bound = gs_schema_ddl::encode_trigger_metered(compiler,made,buffers,storage,canonical,0,s.work,s.polling,gs_polling::poll);
                }
            }
            if bound.status == 0 {
                let record = gs_catalog::decode_metered(records[..compiler.written],s.work,s.polling,gs_polling::poll);
                if record.status != 0 { bound.status = record.status; }
                else {
                    let name = gs_catalog::data(records[..compiler.written],record,1);
                    let existing = if kind == gs_parser::CREATE_VIEW {
                        gs_schema_ddl::namespace_name(compiler,name,s.work,s.polling,gs_polling::poll)
                    } else { gs_catalog::resolve_name_metered(schema,gs_catalog::Name { bytes: name, quoted: true },gs_catalog::TRIGGER,0,s.work,s.polling,gs_polling::poll) };
                    if existing.status == 0 { bound.status = gs_catalog::NAME; }
                    else if existing.status != gs_catalog::NOT_FOUND { bound.status = existing.status; }
                }
            }
            if bound.status == 0 { bound = gs_schema_ddl::detach_metadata_metered(compiler,blueprint,c.session,if kind == gs_parser::CREATE_VIEW { gs_catalog::VIEW } else { gs_catalog::TRIGGER },s.work,s.polling,gs_polling::poll); }
            result = diagnostic(bound);
            if result.status == 0 {
                let installed = gs_ddl_store::install_metered(gs_engine_runtime::ddl,gs_engine_runtime::ddl_accounting,gs_engine_runtime::broker,h.owner,
                    gs_schema_ddl::view(blueprint),s.work,s.polling,gs_polling::poll);
                s.ddl = installed.handle; result.status = installed.status; s.diagnostic.query.secondary = installed.cleanup_status;
            }
        }
    }
    for i in count {
        let released = gs_host::release(gs_engine_runtime::broker,leases[count - i - 1]);
        if result.status == 0 { result.status = released; } else if s.diagnostic.query.secondary == 0 { s.diagnostic.query.secondary = released; }
    }
    return result;
}
fn prepare_parsed(h: gs_statement_pool::Handle, sql: const u8[:], hosts: const gs_query_catalog::Hosts&,
    syntax: gs_parser::Ast&, compilation: gs_host::Lease, options: gs_query_compile::Options = gs_query_compile::Options {}) -> gs_binder::Diagnostic {
    let i = gs_engine_query::statement_index(h); if i < 0 { return gs_binder::Diagnostic { status: gs_memory::MISUSE }; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if s.state != gs_statement_pool::PREPARED || gs_statement_pool::children(s) || s.read_counted ||
       !gs_memory::same(compilation.owner,h.owner) || compilation.category != gs_memory::METADATA ||
       !gs_host::lease_valid(gs_engine_runtime::broker,compilation,gs_parser::storage_bytes(syntax)) ||
       syntax.statement < 0 || syntax.statement >= syntax.nodes.len || sql.len < 1 || sql.len > options.parse.sql_bytes {
        return gs_binder::Diagnostic { status: gs_memory::MISUSE };
    }
    var status = gs_engine_query::ensure_hosts(s.connection); if status != 0 { return gs_binder::Diagnostic { status: status }; }
    let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if !c.session.initialized || !c.cache.valid || c.session.visibility_dirty { return gs_binder::Diagnostic { status: gs_memory::MISUSE }; }
    let kind = syntax.nodes[syntax.statement].kind;
    if kind != gs_parser::CREATE_TABLE && kind != gs_parser::CREATE_INDEX && kind != gs_parser::ALTER && kind != gs_parser::DROP &&
       kind != gs_parser::CREATE_VIEW && kind != gs_parser::CREATE_TRIGGER { return gs_binder::Diagnostic { status: gs_memory::MISUSE }; }
    for node in syntax.nodes {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return gs_binder::Diagnostic { status: s.work.status }; }
        if node.kind == gs_parser::PARAMETER { return gs_binder::Diagnostic { status: gs_binder::TYPE, start: node.start, end: node.end }; }
    }
    let result = if kind == gs_parser::CREATE_VIEW || kind == gs_parser::CREATE_TRIGGER {
        metadata(h,sql,hosts,syntax,compilation,options)
    } else { structural(h,sql,syntax,options) };
    s.diagnostic.binder = result;
    if result.status == 0 {
        let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
        if hi < 0 { return gs_binder::Diagnostic { status: gs_memory::MISUSE }; }
        s.schema_epoch = c.session.schema_epoch; s.function_epoch = gs_engine_runtime::hosts.contexts[hi].epoch;
    }
    return result;
}
