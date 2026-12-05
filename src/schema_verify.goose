import .schema_ddl;
namespace gs_schema_verify;

// Current-contract verification uses two independent frontends: ordinary SQL
// name binding, and the declarative-tree compiler. Rendering is only the exact
// serialization cross-check between them, never an executable attestation.
// All owners are scoped locals/explicit typed arguments, never callback state.
// No pager mutation, tree allocation, VM installation or host invocation occurs.
struct Config {
    options: gs_query_compile::Options = gs_query_compile::Options {},
    query_bytes: u64 = 8388608, output_bytes: u64 = 8388608,
    pool_bytes: i64 = 4194304, value_bytes: i64 = 1048576
}
struct Context { config: Config = Config {} }
struct Requirements {
    status: i32 = 0, parser_bytes: u64 = 0, metadata_bytes: u64 = 0,
    query_bytes: u64 = 0, output_bytes: u64 = 0, expression_bytes: u64 = 0,
    columns: i64 = 0, constraints: i64 = 0, nodes: i64 = 0,
    pool: i64 = 0, values: i64 = 0, table: u64 = 0,
    binding: gs_schema_binding::Capacity = gs_schema_binding::Capacity {}
}
fn error(status: i32) -> gs_binder::Diagnostic { return gs_binder::Diagnostic { status: status }; }
// Limited-array fill literals require constant counts. Grow admitted owners in
// bounded chunks instead; a partial result is usable only if meter.status == 0.
fn filled_metered<T,C,Poll>(count: i64, value: T, meter: gs_work::Meter&, context: C&) -> T[..] {
    var result: T[..] = [..(if meter.status == 0 { count } else { 0 })];
    while result.len < count && meter.status == 0 {
        let next = min(count,result.len + 1024);
        if !gs_work::spend(meter,context,(next - result.len) as u64,Poll) { break; }
        result.resize(next,value);
    }
    return result;
}

fn trigger_storage_metered<C,Poll>(need: gs_schema_binding::Capacity, meter: gs_work::Meter&, context: C&) -> gs_schema_binding::TriggerStorage {
    return gs_schema_binding::TriggerStorage {
        mutation: gs_mutation_compile::Storage {
            columns: filled_metered(need.columns,gs_mutation_compile::Column {},meter,context,Poll),
            requests: filled_metered(need.requests,gs_binder::Request { node: -1 },meter,context,Poll),
            assignments: filled_metered(need.requests,gs_mutation_compile::Assignment {},meter,context,Poll),
            values: filled_metered(need.requests,gs_mutation_compile::Input {},meter,context,Poll),
            outputs: filled_metered(need.outputs,gs_mutation_compile::Output {},meter,context,Poll),
            insert_columns: filled_metered(need.columns,0 as i64,meter,context,Poll),
            conflict_columns: filled_metered(need.columns,0 as i64,meter,context,Poll),
            references: filled_metered(need.references,gs_query_catalog::Binding {},meter,context,Poll),
            traversal: filled_metered(need.nodes,0 as i64,meter,context,Poll) },
        references: filled_metered(need.references,gs_query_catalog::Binding {},meter,context,Poll),
        access: filled_metered(need.references,0 as u32,meter,context,Poll),
        when_bindings: filled_metered(need.columns * 2,gs_schema_compile::Binding {},meter,context,Poll),
        expression: filled_metered(need.pool,0 as u8,meter,context,Poll),
        nodes: filled_metered(gs_schema_expression::MAX_NODES,gs_schema_expression::Node {},meter,context,Poll),
        edges: filled_metered(gs_schema_expression::MAX_NODES - 1,0 as u32,meter,context,Poll),
        atoms: filled_metered(need.pool,0 as u8,meter,context,Poll),
        children: filled_metered(gs_schema_expression::MAX_NODES,0 as u32,meter,context,Poll),
        literal: filled_metered(need.values,0 as u8,meter,context,Poll) };
}
// Extra peak lease for one stored-tree compile. Installation is deliberately
// absent; only this temporary builder capacity overlaps DDL verification.
fn expression_requirement(result: Requirements&, encoded: const u8[:]) {
    if encoded.len == 0 || result.status != 0 { return; }
    let need = gs_schema_compile::requirements(encoded,result.columns);
    if need.status != 0 { result.status = need.status; return; }
    result.expression_bytes = max(result.expression_bytes,need.bytes + gs_parser::array_storage(result.columns,gs_schema_compile::Binding {}));
}
// Scoped bump arenas hold imported wire payloads and their re-lowered/rendered
// copies. Bound that linear storage by actual inputs, not configured maxima.
// https://llvm.org/doxygen/Allocator_8h_source.html (BumpPtrAllocator)
// Saturation occurs before multiplication, so even hostile lengths cannot
// overflow. Config remains the hard ceiling, not an unconditional allocation.
fn input_bound(current: i64, added: i64, ceiling: i64) -> i64 {
    return min(ceiling,current + min(added,ceiling));
}
fn arena_bound(encoded: i64, maximum: i64) -> i64 {
    return min(maximum,65536 + encoded * 4);
}
// DDL admission's second stage, after the separately admitted SQL parser has
// established its actual node count. No uncharged AST construction is needed.
fn ddl_metadata_bytes(need: Requirements, nodes: i64, sql_bytes: i64, options: gs_binder::Options) -> u64 {
    let registers = min(options.instructions,nodes * 32 + 32);
    return need.metadata_bytes + nodes as u64 * 8192 + sql_bytes as u64 * 16 + registers as u64 * 512;
}
// Admission is conservative, explicit and configurable. SQL/parser and scalar
// limits still apply independently; the caller's shared meter bounds all work.
// DDL metadata is O(pool + columns + constraints + expression nodes + AST).
// Query graphs are charged by query_compile's own checked lease ledger.
fn requirements_metered<C,Poll>(bytes: const u8[:], schema: const gs_catalog::View&, config: Config,
    meter: gs_work::Meter&, context: C&) -> Requirements {
    if config.pool_bytes < 1 || config.pool_bytes > 67108864 || config.value_bytes < 1 || config.value_bytes > gs_value::MAX_ROW_BYTES ||
       config.query_bytes == 0 || config.output_bytes == 0 || config.options.parse.nodes < 1 || config.options.parse.nodes > 262144 ||
       config.options.scalar.instructions < 1 { return Requirements { status: gs_catalog::MISUSE }; }
    let record = gs_catalog::decode_metered(bytes,meter,context,Poll);
    if record.status != 0 { return Requirements { status: record.status }; }
    if record.kind == gs_catalog::STATISTICS { return Requirements { status: gs_catalog::MISUSE }; }
    if gs_page::read_u64(gs_catalog::data(bytes,record,2),0) != record.id - 15 { return Requirements { status: gs_catalog::CORRUPT }; }
    let sql = gs_catalog::data(bytes,record,4);
    let ceiling = config.pool_bytes / 4 + 1;
    var encoded = input_bound(0,bytes.len,ceiling);
    var values = min(config.value_bytes,max(4096,bytes.len));
    var result = Requirements { parser_bytes: min(config.options.parse.metadata_bytes,65536 + sql.len as u64 * 512),
        pool: arena_bound(encoded,config.pool_bytes), values: values };
    if result.parser_bytes < gs_parser::storage_total(0,0,0,0) { return Requirements { status: gs_catalog::LIMIT }; }
    if record.kind == gs_catalog::VIEW || record.kind == gs_catalog::TRIGGER {
        var binding = gs_schema_binding::capacity_metered(sql.len,0,schema,config.options,meter,context,Poll);
        if binding.status != 0 { return Requirements { status: binding.status }; }
        binding.pool = min(binding.pool,config.pool_bytes); binding.values = min(binding.values,config.value_bytes);
        result.binding = binding; result.pool = binding.pool; result.values = binding.values;
        result.parser_bytes = binding.parser_bytes;
        result.query_bytes = min(config.query_bytes,binding.query_bytes); result.output_bytes = min(config.output_bytes,binding.output_bytes);
        let column_bytes = if record.kind == gs_catalog::VIEW { gs_catalog::data(bytes,record,130).len } else { 0 };
        result.metadata_bytes = binding.metadata_bytes + gs_parser::array_storage(column_bytes,0 as u8);
        return result;
    }
    result.table = if record.kind == gs_catalog::TABLE { record.id }
        else { gs_page::read_u64(gs_catalog::data(bytes,record,if record.kind == gs_catalog::INDEX { 110 } else { 121 }),0) };
    let table = if record.kind == gs_catalog::TABLE { bytes } else { gs_catalog::lookup_id(schema,result.table) };
    let tr = gs_catalog::decode_metered(table,meter,context,Poll);
    if tr.status != 0 || tr.kind != gs_catalog::TABLE { return Requirements { status: if tr.status != 0 { tr.status } else { gs_catalog::CORRUPT } }; }
    if record.kind != gs_catalog::TABLE { encoded = input_bound(encoded,table.len,ceiling); }
    values = min(config.value_bytes,max(values,table.len));
    let columns = gs_catalog::list(gs_catalog::data(table,tr,103),1024);
    if columns.status != 0 { return Requirements { status: columns.status }; }
    result.columns = columns.count;
    if record.kind != gs_catalog::INDEX { result.constraints = gs_page::read_u32(gs_catalog::data(table,tr,105),0) as i64; }
    result.nodes = gs_schema_expression::MAX_NODES;
    // Fixed bounds include decoder/reference scratch and all padded borrowed
    // carriers. Actual parser-node/scalar-builder admission is added after parse.
    let encoded_columns = gs_catalog::data(table,tr,103); var cc = gs_catalog::list(encoded_columns,1024);
    for i in cc.count {
        if !gs_work::spend(meter,context,1,Poll) { result.status = meter.status; return result; }
        let span = gs_catalog::next(encoded_columns,cc); let item = encoded_columns[span.offset..span.offset + span.length];
        let column = gs_catalog::decode_column_metered(item,meter,context,Poll);
        if column.status != 0 { result.status = column.status; return result; }
        if !column.dropped { expression_requirement(result,item[column.expression.offset..column.expression.offset + column.expression.length]); }
    }
    if record.kind == gs_catalog::INDEX {
        let terms = gs_catalog::data(bytes,record,112); var tc = gs_catalog::list(terms,32);
        for i in tc.count {
            if !gs_work::spend(meter,context,1,Poll) { result.status = meter.status; return result; }
            let span = gs_catalog::next(terms,tc); let term = terms[span.offset..span.offset + span.length];
            if term[0] == 1 { expression_requirement(result,term[16..]); }
        }
        expression_requirement(result,gs_catalog::data(bytes,record,115));
    } else {
        let ids = gs_catalog::data(table,tr,105);
        for i in result.constraints {
            if !gs_work::spend(meter,context,1,Poll) { result.status = meter.status; return result; }
            let id = gs_page::read_u64(ids,4 + i * 8);
            let candidate = if record.kind == gs_catalog::CONSTRAINT_OBJECT && id == record.id { bytes } else { gs_catalog::lookup_id(schema,id) };
            let cr = gs_catalog::decode_metered(candidate,meter,context,Poll);
            if cr.status != 0 { result.status = cr.status; return result; }
            // import_constraints copies these semantic fields, not each
            // constraint's repeated CREATE TABLE SQL.
            encoded = input_bound(encoded,gs_catalog::data(candidate,cr,1).len,ceiling);
            encoded = input_bound(encoded,gs_catalog::data(candidate,cr,122).len,ceiling);
            let definition = gs_catalog::data(candidate,cr,123);
            encoded = input_bound(encoded,definition.len,ceiling);
            values = min(config.value_bytes,max(values,definition.len));
            if gs_page::read_u16(gs_catalog::data(candidate,cr,120),0) == 4 { expression_requirement(result,definition); }
        }
    }
    result.pool = arena_bound(encoded,config.pool_bytes); result.values = values;
    result.metadata_bytes = 2097152 + gs_parser::array_storage(result.pool,0 as u8) * 2 +
        gs_parser::array_storage(result.values,0 as u8) * 2 +
        result.columns as u64 * 1024 + result.constraints as u64 * 256;
    return result;
}

// Compile persisted expressions without installing pool handles. A failed
// compile destroys all partial AST/plan/workspace owners before releasing its
// lease; there are no partially installed handles to leak or retain.
fn tree_metered<C,Poll>(encoded: const u8[:], bindings: const gs_schema_compile::Binding[:], target: gs_value::Type,
    broker: gs_memory::Broker&, owner: gs_memory::Handle, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    let need = gs_schema_compile::requirements(encoded,bindings.len); if need.status != 0 { return error(need.status); }
    var lease = gs_host::Lease {};
    let admitted = gs_host::admit(broker,owner,gs_memory::METADATA,need.bytes + gs_parser::array_storage(bindings.len,gs_schema_compile::Binding {}),lease);
    if admitted.status != 0 { return error(admitted.status); }
    var result = gs_binder::Diagnostic {};
    {
        var sorted: gs_schema_compile::Binding[..] = [..bindings.len];
        for i in bindings.len {
            if !gs_work::spend(meter,context,1,Poll) { result = error(meter.status); break; }
            sorted.push(bindings[i]); var at = i;
            while at > 0 && gs_schema_compile::compare(sorted[at - 1],sorted[at].scope,sorted[at].object_id,sorted[at].column_id) > 0 {
                if !gs_work::spend(meter,context,1,Poll) { result = error(meter.status); break; }
                let old = sorted[at - 1]; sorted[at - 1] = sorted[at]; sorted[at] = old; at -= 1;
            }
            if result.status != 0 { break; }
        }
        if result.status == 0 {
            var workspace = gs_schema_compile::Workspace {}; var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
            result = gs_schema_compile::prepare_metered(encoded,sorted,workspace,ast,plan,broker,lease,
                gs_binder::Options { mode: gs_binder::SCHEMA },meter,context,Poll);
            if result.status == 0 && !gs_cast::identical(plan.expressions[0].descriptor,target) { result = error(gs_binder::TYPE); }
        }
    }
    let released = gs_host::release(broker,lease); if result.status == 0 && released != 0 { result = error(released); }
    return result;
}

// Compare every column occurrence in postorder after real spelling-based SQL
// binding. Renderer-added typed literal CASTs do not add column occurrences.
// O(nodes), bounded decoder storage; no manifest identity override is supplied.
fn references_metered<C,Poll>(c: gs_schema_ddl::Compiler&, actual: gs_catalog::Span, stored: gs_catalog::Span,
    meter: gs_work::Meter&, context: C&) -> i32 {
    var references: gs_schema_compile::Binding[4096] = [gs_schema_compile::Binding {};4096]; var count: i64 = 0;
    let source = gs_schema_ddl::bytes(c.scratch.pool,actual);
    let decoded = gs_schema_expression::decode_metered(source,c.scratch.lower.nodes,c.scratch.lower.edges,meter,context,Poll);
    if decoded.status != 0 { return decoded.status; }
    for i in decoded.nodes {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let n = c.scratch.lower.nodes[i]; if n.opcode != gs_schema_expression::COLUMN { continue; }
        references[count] = gs_schema_compile::Binding { object_id: gs_page::read_u64(source,n.atom), column_id: gs_page::read_u64(source,n.atom + 8),
            scope: gs_page::read_u16(source,n.atom + 16), descriptor: n.descriptor }; count += 1;
    }
    let persisted = gs_schema_ddl::bytes(c.scratch.pool,stored);
    let checked = gs_schema_expression::decode_metered(persisted,c.scratch.lower.nodes,c.scratch.lower.edges,meter,context,Poll);
    if checked.status != 0 { return checked.status; } var at: i64 = 0;
    for i in checked.nodes {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let n = c.scratch.lower.nodes[i]; if n.opcode != gs_schema_expression::COLUMN { continue; }
        if at >= count || references[at].object_id != gs_page::read_u64(persisted,n.atom) || references[at].column_id != gs_page::read_u64(persisted,n.atom + 8) ||
           references[at].scope != gs_page::read_u16(persisted,n.atom + 16) || !gs_cast::identical(references[at].descriptor,n.descriptor) { return gs_catalog::CORRUPT; }
        at += 1;
    }
    return if at == count { 0 } else { gs_catalog::CORRUPT };
}
fn expression_metered<C,Poll>(c: gs_schema_ddl::Compiler&, node: i64, stored: gs_catalog::Span, target: gs_value::Type, defaulted: bool,
    broker: gs_memory::Broker&, owner: gs_memory::Handle, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    let actual = gs_schema_ddl::expression(c,node,target,defaulted,meter,context,Poll);
    if c.diagnostic.status != 0 { return gs_binder::Diagnostic { status: c.diagnostic.status, node: c.diagnostic.node, start: c.diagnostic.start, end: c.diagnostic.end }; }
    if defaulted {
        // expression(DEFAULT) binds with NO column inputs, executes the ordinary
        // VM once, then encodes its exact typed result for comparison.
        let same = gs_catalog::equal_metered(gs_schema_ddl::bytes(c.scratch.pool,actual),gs_schema_ddl::bytes(c.scratch.pool,stored),meter,context,Poll);
        return error(if meter.status != 0 { meter.status } else if same { 0 } else { gs_catalog::CORRUPT });
    }
    if !gs_cast::identical(c.expression_type,target) { return error(gs_binder::TYPE); }
    let references = references_metered(c,actual,stored,meter,context,Poll); if references != 0 { return error(references); }
    return tree_metered(gs_schema_ddl::bytes(c.scratch.pool,stored),c.scratch.bindings[..c.column_count],target,broker,owner,meter,context,Poll);
}
fn compare_metered<C,Poll>(c: gs_schema_ddl::Compiler&, expected: gs_catalog::Span, actual: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if c.diagnostic.status != 0 { return c.diagnostic.status; }
    let same = gs_catalog::equal_metered(gs_schema_ddl::bytes(c.scratch.pool,expected),actual,meter,context,Poll);
    return if meter.status != 0 { meter.status } else if same { 0 } else { gs_catalog::CORRUPT };
}
fn table_expressions_metered<C,Poll>(c: gs_schema_ddl::Compiler&, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    var edge = c.ast.nodes[c.ast.statement].first; var column: i64 = 0;
    while edge >= 0 {
        if !gs_work::spend(meter,context,1,Poll) { return error(meter.status); }
        let node = c.ast.edges[edge].child; edge = c.ast.edges[edge].next;
        if c.ast.nodes[node].kind != gs_parser::COLUMN { continue; }
        while column < c.column_count && c.scratch.columns[column].dropped { column += 1; }
        if column >= c.column_count { return error(gs_catalog::CORRUPT); }
        let col = c.scratch.columns[column]; column += 1; var constraints = c.ast.nodes[node].first;
        while constraints >= 0 {
            if !gs_work::spend(meter,context,1,Poll) { return error(meter.status); }
            let n = c.ast.edges[constraints].child; constraints = c.ast.edges[constraints].next;
            if c.ast.nodes[n].kind != gs_parser::CONSTRAINT { continue; }
            let generated = gs_schema_ddl::word(c,n,"generated",meter,context,Poll); let defaulted = gs_schema_ddl::word(c,n,"default",meter,context,Poll);
            if !generated && !defaulted { continue; }
            let result = expression_metered(c,gs_schema_ddl::constraint_value(c,n),if defaulted { col.default_value } else { col.expression },col.descriptor,defaulted,broker,owner,meter,context,Poll);
            if result.status != 0 { return result; }
        }
    }
    // Canonical constraints are always explicitly named. Resolve each CHECK by
    // spelling, not position/issued IDs (ALTER may have changed creation order).
    let count = c.ast.nodes.len;
    for n in count {
        if !gs_work::spend(meter,context,1,Poll) { return error(meter.status); }
        if c.ast.nodes[n].kind != gs_parser::CONSTRAINT || !gs_schema_ddl::word(c,n,"check",meter,context,Poll) { continue; }
        let name = gs_schema_ddl::identifier(c,gs_schema_ddl::child(c.ast,n,0),meter,context,Poll); var found: i64 = -1;
        for i in c.constraint_count {
            if !gs_work::spend(meter,context,1,Poll) { return error(meter.status); }
            if gs_catalog::equal(gs_schema_ddl::bytes(c.scratch.pool,name),gs_schema_ddl::bytes(c.scratch.pool,c.scratch.constraints[i].name)) { found = i; break; }
        }
        if c.diagnostic.status != 0 { return error(c.diagnostic.status); }
        if found < 0 || c.scratch.constraints[found].kind != 4 { return error(gs_catalog::CORRUPT); }
        let result = expression_metered(c,gs_schema_ddl::constraint_value(c,n),c.scratch.constraints[found].definition,gs_expression::boolean_type(),false,broker,owner,meter,context,Poll);
        if result.status != 0 { return result; }
    }
    return error(meter.status);
}
fn ddl_metered<C,Poll>(c: gs_schema_ddl::Compiler&, bytes: const u8[:], record: gs_catalog::Record,
    broker: gs_memory::Broker&, owner: gs_memory::Handle, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    let table = if record.kind == gs_catalog::TABLE { bytes } else { gs_catalog::lookup_id(c.schema,c.object) };
    let tr = gs_catalog::decode_metered(table,meter,context,Poll); if tr.status != 0 { return error(tr.status); }
    if record.kind == gs_catalog::TABLE {
        let graph = gs_catalog::generated_graph_metered(table,tr,meter,context,Poll);
        if graph.status != 0 { return gs_binder::Diagnostic { status: graph.status, subcode: graph.subcode, object: graph.object }; }
    }
    c.table_name = gs_schema_ddl::append(c,gs_catalog::data(table,tr,1),meter,context,Poll);
    gs_schema_ddl::import_columns(c,table,tr,meter,context,Poll);
    if record.kind == gs_catalog::INDEX {
        c.index_count = 1; c.scratch.indexes[0] = gs_schema_ddl::Index { id: record.id,
            name: gs_schema_ddl::append(c,gs_catalog::data(bytes,record,1),meter,context,Poll),
            terms: gs_schema_ddl::append(c,gs_catalog::data(bytes,record,112),meter,context,Poll),
            includes: gs_schema_ddl::append(c,gs_catalog::data(bytes,record,116),meter,context,Poll),
            predicate: gs_schema_ddl::append(c,gs_catalog::data(bytes,record,115),meter,context,Poll),
            unique: gs_page::read_u32(gs_catalog::data(bytes,record,113),0) == 1 };
        gs_schema_ddl::canonical_index(c,0,meter,context,Poll);
    } else {
        gs_schema_ddl::import_constraints(c,table,tr,meter,context,Poll);
        if record.kind == gs_catalog::CONSTRAINT_OBJECT {
            var found = false;
            for i in c.constraint_count {
                if !gs_work::spend(meter,context,1,Poll) { return error(meter.status); }
                if c.scratch.constraints[i].id != record.id { continue; }
                c.scratch.constraints[i] = gs_schema_ddl::Constraint { id: record.id,
                    kind: gs_page::read_u16(gs_catalog::data(bytes,record,120),0),
                    name: gs_schema_ddl::append(c,gs_catalog::data(bytes,record,1),meter,context,Poll),
                    columns: gs_schema_ddl::append(c,gs_catalog::data(bytes,record,122),meter,context,Poll),
                    definition: gs_schema_ddl::append(c,gs_catalog::data(bytes,record,123),meter,context,Poll) };
                found = true; break;
            }
            if !found { return error(gs_catalog::CORRUPT); }
        }
        gs_schema_ddl::canonical_table(c,meter,context,Poll);
    }
    let canonical = compare_metered(c,c.canonical,gs_catalog::data(bytes,record,4),meter,context,Poll); if canonical != 0 { return error(canonical); }
    var at: i64 = -1;
    if record.kind == gs_catalog::CONSTRAINT_OBJECT {
        for i in c.constraint_count {
            if !gs_work::spend(meter,context,1,Poll) { return error(meter.status); }
            if c.scratch.constraints[i].id == record.id { at = i; break; }
        }
        if at < 0 { return error(gs_catalog::CORRUPT); }
    } else if record.kind == gs_catalog::INDEX { at = 0; }
    let deps = gs_schema_ddl::dependencies(c,record.kind,at,meter,context,Poll);
    let dependencies = compare_metered(c,deps,gs_catalog::data(bytes,record,5),meter,context,Poll); if dependencies != 0 { return error(dependencies); }
    let root = c.ast.statement;
    if record.kind != gs_catalog::INDEX {
        if c.ast.nodes[root].kind != gs_parser::CREATE_TABLE { return error(gs_catalog::CORRUPT); }
        return table_expressions_metered(c,broker,owner,meter,context,Poll);
    }
    if c.ast.nodes[root].kind != gs_parser::CREATE_INDEX { return error(gs_catalog::CORRUPT); }
    let index = c.scratch.indexes[0]; let terms = gs_schema_ddl::bytes(c.scratch.pool,index.terms); var cursor = gs_catalog::list(terms,32);
    let list = gs_schema_ddl::child(c.ast,root,2); var edge = c.ast.nodes[list].first;
    for i in cursor.count {
        if edge < 0 { return error(gs_catalog::CORRUPT); }
        let span = gs_catalog::next(terms,cursor); let term = terms[span.offset..span.offset + span.length];
        let node = gs_schema_ddl::child(c.ast,c.ast.edges[edge].child,0); edge = c.ast.edges[edge].next;
        let target,status = gs_value::decode_type(term[4..12]); if status != 0 { return error(status); }
        if term[0] == 1 {
            let result = expression_metered(c,node,gs_catalog::Span { index.terms.offset + span.offset + 16,span.length - 16 },target,false,broker,owner,meter,context,Poll);
            if result.status != 0 { return result; }
        } else {
            gs_schema_ddl::expression(c,node,target,false,meter,context,Poll);
            if c.diagnostic.status != 0 { return error(c.diagnostic.status); }
            if c.expression_column < 0 || c.scratch.bindings[c.expression_column].column_id != gs_page::read_u64(term,16) || !gs_cast::identical(c.expression_type,target) { return error(gs_catalog::CORRUPT); }
        }
    }
    if edge >= 0 { return error(gs_catalog::CORRUPT); }
    let condition = gs_schema_binding::clause(c.ast,root,gs_parser::WHERE);
    if condition >= 0 { return expression_metered(c,gs_schema_ddl::child(c.ast,condition,0),index.predicate,gs_expression::boolean_type(),false,broker,owner,meter,context,Poll); }
    return error(meter.status);
}

fn verify_ddl_metered<C,Poll>(bytes: const u8[:], schema: const gs_catalog::View&, config: Config, need: Requirements,
    broker: gs_memory::Broker&, owner: gs_memory::Handle, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    var parser_lease = gs_host::Lease {}; var metadata_lease = gs_host::Lease {};
    let admitted = gs_host::admit(broker,owner,gs_memory::METADATA,need.parser_bytes,parser_lease);
    if admitted.status != 0 { return error(admitted.status); } var result = gs_binder::Diagnostic {};
    {
        var ast = gs_parser::Ast {}; let record = gs_catalog::decode_metered(bytes,meter,context,Poll);
        let sql = gs_catalog::data(bytes,record,4);
        result = gs_schema_binding::parse_metered(sql,ast,config.options,broker,parser_lease,meter,context,Poll);
        if result.status == 0 {
            let registers = min(config.options.scalar.instructions,ast.nodes.len * 32 + 32);
            let capacity = ddl_metadata_bytes(need,ast.nodes.len,sql.len,config.options.scalar);
            result.status = gs_host::admit(broker,owner,gs_memory::METADATA,capacity,metadata_lease).status;
            if result.status == 0 {
                var pool = filled_metered(need.pool,0 as u8,meter,context,Poll);
                var columns = filled_metered(need.columns,gs_schema_ddl::Column {},meter,context,Poll);
                var constraints = filled_metered(need.constraints,gs_schema_ddl::Constraint {},meter,context,Poll);
                var indexes: gs_schema_ddl::Index[1] = [gs_schema_ddl::Index {};1]; var dependencies: gs_schema_ddl::Dependency[4096] = [gs_schema_ddl::Dependency {};4096];
                var bindings = filled_metered(need.columns,gs_schema_compile::Binding {},meter,context,Poll);
                var names = filled_metered(need.columns,gs_binder::ColumnBinding { name: "" },meter,context,Poll);
                var defined = filled_metered(registers,false,meter,context,Poll);
                var arena = filled_metered(need.values,0 as u8,meter,context,Poll);
                var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4095] = [0;4095];
                var atoms = filled_metered(need.pool,0 as u8,meter,context,Poll); var children: u32[4096] = [0;4096];
                var literal = filled_metered(need.values,0 as u8,meter,context,Poll);
                var records: u8[0] = []; var offsets: i64[0] = [];
                var json = gs_json::Budget { broker,owner };
                var c = gs_schema_ddl::Compiler { sql: sql, ast: ast, json: json, schema: schema, object: need.table, options: config.options.scalar,
                    scratch: gs_schema_ddl::Scratch { pool: pool, records: records, offsets: offsets, columns: columns, constraints: constraints,
                        indexes: indexes, dependencies: dependencies, bindings: bindings, names: names, defined: defined, arena: arena,
                        lower: gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: literal } } };
                if meter.status != 0 { result = error(meter.status); }
                else if !gs_host::lease_valid(broker,metadata_lease,gs_schema_ddl::requirements(c)) { result = error(gs_catalog::LIMIT); }
                else { result = ddl_metered(c,bytes,record,broker,owner,meter,context,Poll); }
            }
        }
    }
    if metadata_lease.active { let released = gs_host::release(broker,metadata_lease); if result.status == 0 && released != 0 { result = error(released); } }
    let released = gs_host::release(broker,parser_lease); if result.status == 0 && released != 0 { result = error(released); }
    return result;
}

fn verify_binding_metered<C,Poll>(bytes: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&, config: Config, need: Requirements,
    broker: gs_memory::Broker&, owner: gs_memory::Handle, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    let record = gs_catalog::decode_metered(bytes,meter,context,Poll);
    if record.status != 0 { return error(record.status); }
    var leases: gs_host::Lease[5] = [gs_host::Lease {};5]; var count: i64 = 0; var result = gs_binder::Diagnostic {};
    let capacities = [need.parser_bytes,need.query_bytes,need.parser_bytes,need.output_bytes,need.metadata_bytes];
    for i in 5 {
        result.status = gs_host::admit(broker,owner,gs_memory::METADATA,capacities[i],leases[i]).status;
        if result.status != 0 { break; } count += 1;
    }
    if result.status == 0 {
        var declaration = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {}; var syntax = gs_parser::Ast {};
        var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {}; var paths = gs_parser::Ast {}; var canonical = gs_query_canonical::Canonical {};
        let column_bytes = if record.kind == gs_catalog::VIEW { gs_catalog::data(bytes,record,130).len } else { 0 };
        var buffers = gs_schema_binding::Buffers { sql: [], columns: filled_metered(column_bytes,0 as u8,meter,context,Poll),
            dependencies: filled_metered(4 + need.binding.references * 28,0 as u8,meter,context,Poll), name: [0;1024] };
        if meter.status != 0 { result = error(meter.status); }
        else if record.kind == gs_catalog::VIEW {
            result = gs_schema_binding::verify_view_metered(bytes,schema,hosts,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,config.options,
                broker,leases[0],leases[1],leases[2],leases[3],meter,context,Poll);
        } else {
            var storage = trigger_storage_metered(need.binding,meter,context,Poll);
            if meter.status != 0 { result = error(meter.status); }
            else { result = gs_schema_binding::verify_trigger_metered(bytes,schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,config.options,
                broker,leases[0],leases[1],leases[3],meter,context,Poll); }
        }
    }
    for i in count { let released = gs_host::release(broker,leases[count - i - 1]); if result.status == 0 && released != 0 { result = error(released); } }
    return result;
}
fn verify_metered<C,Poll>(bytes: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&, config: Config,
    broker: gs_memory::Broker&, owner: gs_memory::Handle, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    let need = requirements_metered(bytes,schema,config,meter,context,Poll); if need.status != 0 { return error(need.status); }
    let kind = gs_page::read_u16(bytes,2);
    if kind == gs_catalog::VIEW || kind == gs_catalog::TRIGGER { return verify_binding_metered(bytes,schema,hosts,config,need,broker,owner,meter,context,Poll); }
    return verify_ddl_metered(bytes,schema,config,need,broker,owner,meter,context,Poll);
}
// An invalid canonical definition is damaged catalog data, not a user SQL
// error. Preserve operational failures and exact wire-format mismatch codes.
// Persisted code cannot reference hosts; give the binder an empty registry.
fn verify_persisted_metered<C,Poll>(bytes: const u8[:], schema: const gs_catalog::View&, config: Config,
    broker: gs_memory::Broker&, owner: gs_memory::Handle, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    var hosts = gs_query_catalog::Hosts {};
    var checked = verify_metered(bytes,schema,hosts,config,broker,owner,meter,context,Poll);
    if checked.status == gs_lexer::SYNTAX || checked.status == gs_parser::UNSUPPORTED ||
       checked.status == gs_binder::NAME || checked.status == gs_binder::TYPE ||
       checked.status == gs_expression::RANGE || checked.status == gs_catalog::CONSTRAINT {
        checked.status = gs_catalog::CORRUPT; checked.subcode = 0;
    }
    return checked;
}
fn verify(context: Context&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, bytes: const u8[:]) -> i32 {
    if !gs_pager::valid(pager,db) { return gs_catalog::MISUSE; }
    let operation .= pager.databases[db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    return verify_persisted_metered(bytes,schema,context.config,broker,operation.owner,operation.work,poller,gs_pager::poll_loader).status;
}
