import .engine_query;
import .engine_ddl;
import .mutation_actions;
import .mutation_workspace;
namespace gs_engine_mutation;

// Eager spool barriers are Halloween protection, not cursors over mutable trees:
// https://learn.microsoft.com/en-us/archive/blogs/craigfr/halloween-protection
// Selection O(scan bytes + scalar/source work); physical changes delegate to
// mutation_apply's O((indexes+1) log_B N). Cascades reuse the indexed prefix scan
// and external RowId merge sort in mutation_actions: O(log_B N + M log M).
// Version lookup O(log V), ordered insertion O(V), hence O(V²) worst-case
// mutation-version bookkeeping (O(V log V) for ascending direct RowIds).
// All public entry points consume the existing statement handle. Pager statement
// completion, autocommit, rollback and catalog visibility belong to the caller.
struct Options {
    query: gs_query_execute::Options = gs_query_execute::Options {},
    source: gs_query_source::Options = gs_query_source::Options {},
    policy: gs_host_native::Policy = gs_host_native::Policy {},
    action_limit: u64 = 1000000, depth_limit: i64 = 32
}
struct Result { diagnostic: gs_query_execute::Diagnostic = gs_query_execute::Diagnostic {}, done: bool = false }
struct Body {
    trigger: u64 = 0, plan: gs_plan_store::Handle = gs_plan_store::Handle {},
    mutation: gs_mutation_store::Handle = gs_mutation_store::Handle {}, outer: gs_relational::Span = gs_relational::Span {}
}
struct Execution {
    statement: gs_statement_pool::Handle, schema: gs_catalog::View,
    tables: gs_table_schema::Descriptor[:], physical: gs_mutation_schema::Prepared[:], bodies: const Body[:],
    statistics_changes: u64[:],
    versions: gs_mutation_apply::Versions, journal: gs_query_rows::Handle = gs_query_rows::Handle {}, stack: gs_mutation_actions::Stack,
    proposed: gs_query_rows::Handle[:], invocation: u64, options: Options
}
fn error(status: i32) -> gs_binder::Diagnostic { return gs_binder::Diagnostic { status: status }; }
// Wrapper returns propagate an already recorded primary. Only the explicit
// secondary lane is a fresh cleanup result; never retain the primary twice.
fn remember(h: gs_statement_pool::Handle, status: i32, secondary: i32 = 0, subcode: u32 = 0,
    object: u64 = 0, constraint: u64 = 0, row: u64 = 0) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[h.index];
    if s.diagnostic.query.status == 0 && status != 0 {
        s.diagnostic.query = gs_query_execute::Diagnostic { status: status, subcode: subcode };
        s.diagnostic.object = object; s.diagnostic.constraint = constraint; s.diagnostic.row = row;
    }
    cleanup(h,secondary);
    return status;
}
fn cleanup(h: gs_statement_pool::Handle, status: i32) -> i32 {
    if status == 0 { return 0; }
    let s .= gs_engine_runtime::statements.contexts[h.index];
    s.diagnostic.query = gs_query_execute::retain(s.diagnostic.query,gs_query_execute::Diagnostic { status: status });
    return status;
}
fn temporary(h: gs_statement_pool::Handle, value: gs_temporary::Result) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[h.index];
    s.diagnostic.query = gs_query_execute::retain(s.diagnostic.query,gs_query_execute::temporary(value)); return value.status;
}
fn storage_bytes(nodes: i64) -> u64 {
    let charges = [gs_parser::array_storage(1024,gs_mutation_compile::Column {}),
        gs_parser::array_storage(nodes,gs_binder::Request { node: -1 }),
        gs_parser::array_storage(nodes,gs_mutation_compile::Assignment {}),
        gs_parser::array_storage(nodes,gs_mutation_compile::Input {}),
        gs_parser::array_storage(nodes + 1024,gs_mutation_compile::Output {}),
        gs_parser::array_storage(1024,0 as i64),gs_parser::array_storage(1024,0 as i64),
        gs_parser::array_storage(nodes + 2048,gs_query_catalog::Binding {}),gs_parser::array_storage(nodes,0 as i64)];
    var bytes: u64 = 1024;
    for charge in charges {
        if charge > gs_memory::MAX_LIMIT - bytes { return gs_parser::INVALID_STORAGE; }
        bytes += charge;
    }
    return bytes;
}
fn make_storage(nodes: i64, meter: gs_work::Meter&, polling: gs_polling::Native&) -> gs_mutation_compile::Storage {
    return gs_mutation_compile::Storage {
        columns: gs_schema_verify::filled_metered(1024,gs_mutation_compile::Column {},meter,polling,gs_polling::poll),
        requests: gs_schema_verify::filled_metered(nodes,gs_binder::Request { node: -1 },meter,polling,gs_polling::poll),
        assignments: gs_schema_verify::filled_metered(nodes,gs_mutation_compile::Assignment {},meter,polling,gs_polling::poll),
        values: gs_schema_verify::filled_metered(nodes,gs_mutation_compile::Input {},meter,polling,gs_polling::poll),
        outputs: gs_schema_verify::filled_metered(nodes + 1024,gs_mutation_compile::Output {},meter,polling,gs_polling::poll),
        insert_columns: gs_schema_verify::filled_metered(1024,0 as i64,meter,polling,gs_polling::poll),
        conflict_columns: gs_schema_verify::filled_metered(1024,0 as i64,meter,polling,gs_polling::poll),
        references: gs_schema_verify::filled_metered(nodes + 2048,gs_query_catalog::Binding {},meter,polling,gs_polling::poll),
        traversal: gs_schema_verify::filled_metered(nodes,0 as i64,meter,polling,gs_polling::poll) };
}
fn prepare_parsed(h: gs_statement_pool::Handle, sql: const u8[:], hosts: const gs_query_catalog::Hosts&,
    syntax: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, scalar: gs_binder::Plan&,
    plan: gs_relational::Plan&, lease: gs_host::Lease,
    options: gs_query_compile::Options = gs_query_compile::Options {}) -> gs_binder::Diagnostic {
    if gs_engine_query::statement_index(h) < 0 || !gs_memory::same(lease.owner,h.owner) { return error(gs_memory::MISUSE); }
    let s .= gs_engine_runtime::statements.contexts[h.index]; var storage_lease = gs_host::Lease {};
    let admitted = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,storage_bytes(syntax.nodes.len),storage_lease);
    if admitted.status != 0 { return error(admitted.status); }
    var result = gs_binder::Diagnostic {};
    {
        var storage = make_storage(syntax.nodes.len,s.work,s.polling);
        result = if s.work.status != 0 { error(s.work.status) } else {
            prepare_storage(h,sql,hosts,storage,syntax,workspace,scalar,plan,lease,options) };
    }
    let cleaned = gs_host::release(gs_engine_runtime::broker,storage_lease); remember(h,result.status,cleaned);
    return if result.status != 0 { result } else if cleaned != 0 { error(cleaned) } else { result };
}
fn prepare_storage(h: gs_statement_pool::Handle, sql: const u8[:], hosts: const gs_query_catalog::Hosts&,
    storage: gs_mutation_compile::Storage&, syntax: gs_parser::Ast&, workspace: gs_query_compile::Workspace&,
    scalar: gs_binder::Plan&, plan: gs_relational::Plan&, lease: gs_host::Lease,
    options: gs_query_compile::Options = gs_query_compile::Options {}) -> gs_binder::Diagnostic {
    let i = gs_engine_query::statement_index(h); if i < 0 { return error(gs_memory::MISUSE); }
    let s .= gs_engine_runtime::statements.contexts[i];
    if s.state != gs_statement_pool::PREPARED || gs_statement_pool::children(s) || !gs_memory::same(lease.owner,h.owner) ||
       syntax.statement < 0 || syntax.statement >= syntax.nodes.len { return error(gs_memory::MISUSE); }
    var status = gs_engine_query::ensure_hosts(s.connection); if status != 0 { return error(status); }
    let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
    if hi < 0 || !c.session.initialized || !c.cache.valid || c.session.visibility_dirty { return error(gs_memory::MISUSE); }
    var configured = options; configured.schema_epoch = c.session.schema_epoch; configured.function_epoch = gs_engine_runtime::hosts.contexts[hi].epoch;
    if s.work.status != 0 { return error(s.work.status); }
    let schema = gs_catalog::view(c.cache);
    var frontend_lease = lease; let parsed_bytes = gs_parser::storage_bytes(syntax);
    if parsed_bytes > frontend_lease.capacity { return error(gs_memory::LIMIT); }
    frontend_lease.capacity -= parsed_bytes;
    var compiled = gs_mutation_compile::collect_metered(sql,syntax,syntax.statement,schema,gs_relational::Span {},
        gs_mutation_compile::view(storage),plan,gs_engine_runtime::broker,frontend_lease,false,s.work,s.polling,gs_polling::poll);
    if compiled.diagnostic.status != 0 { s.diagnostic.binder = compiled.diagnostic; return compiled.diagnostic; }
    let lowered = gs_mutation_compile::lower_metered(sql,schema,hosts,storage.values,storage.assignments,storage.requests,compiled,
        workspace,syntax,scalar,plan,configured,gs_engine_runtime::broker,lease,s.work,s.polling,gs_polling::poll);
    s.diagnostic.binder = lowered; if lowered.status != 0 { return lowered; }
    let candidate = gs_relational::view(plan);
    let installed = gs_plan_store::install_metered(gs_engine_runtime::plans,gs_engine_runtime::broker,h.owner,
        candidate,s.work,s.polling,gs_polling::poll); s.plan = installed.handle;
    if installed.status != 0 { remember(h,installed.status,installed.cleanup_status); return error(installed.status); }
    let stored = gs_mutation_store::install_metered(gs_engine_runtime::mutations,gs_engine_runtime::mutation_accounting,gs_engine_runtime::broker,
        h.owner,compiled,gs_mutation_compile::execution_view(gs_mutation_compile::view(storage)),s.work,s.polling,gs_polling::poll);
    s.mutation = stored.handle; if stored.status != 0 { remember(h,stored.status,stored.cleanup_status); return error(stored.status); }
    if scalar.parameter_types.len != plan.parameters.len { return error(gs_memory::MISUSE); }
    let bound = gs_bindings::create_metered(gs_engine_runtime::bindings,gs_engine_runtime::binding_accounting,gs_engine_runtime::broker,
        h.owner,scalar.parameter_types,s.work,s.polling,gs_polling::poll); s.bindings = bound.handle;
    if bound.status != 0 { remember(h,bound.status,bound.cleanup_status); return error(bound.status); }
    s.schema_epoch = configured.schema_epoch; s.function_epoch = configured.function_epoch; return lowered;
}
fn validate_deferred(connection: gs_connection_pool::Handle, meter: gs_work::Meter&, polling: gs_polling::Native&,
    io: gs_native::IOBudget&) -> gs_mutation_schema::Result {
    let i = gs_connection_pool::connection_index(gs_engine_runtime::connections,gs_engine_runtime::broker,connection);
    if !gs_engine_runtime::usable() || i < 0 { return gs_mutation_schema::Result { status: gs_memory::MISUSE }; }
    let c .= gs_engine_runtime::connections.contexts[i];
    if !c.cache.valid || c.session.visibility_dirty { return gs_mutation_schema::Result { status: gs_memory::MISUSE }; }
    let entered = gs_pager::set_operation(gs_engine_runtime::pager,c.database,meter,polling,io);
    if entered != 0 { return gs_mutation_schema::Result { status: entered }; }
    var lease = gs_host::Lease {};
    let admitted = gs_host::admit(gs_engine_runtime::broker,connection.owner,gs_memory::QUERY,65536,lease);
    if admitted.status != 0 { return gs_mutation_schema::Result { status: admitted.status }; }
    var result = gs_mutation_schema::Result {};
    {
        var values: gs_value::Value[32] = [gs_value::Value {};32];
        var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32]; var decoded: u8[32768] = [0;32768];
        let schema = gs_catalog::view(c.cache);
        result = gs_mutation_constraints::validate_metered(schema,c.database,gs_mutation_constraints::DEFERRED,gs_engine_runtime::pager,
            gs_engine_runtime::broker,values,terms,decoded,meter,polling,gs_polling::poll);
        io = gs_pager::operation(gs_engine_runtime::pager,c.database).io;
    }
    result.cleanup_status = gs_host::release(gs_engine_runtime::broker,lease);
    if result.status == 0 { result.status = result.cleanup_status; }
    return result;
}
fn table_index(x: const Execution&, object: u64) -> i64 {
    let s .= gs_engine_runtime::statements.contexts[x.statement.index];
    var low: i64 = 0; var high = x.tables.len;
    while low < high {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return -1; }
        let middle = low + (high - low) / 2;
        if x.tables[middle].object < object { low = middle + 1; } else { high = middle; }
    }
    return if low < x.tables.len && x.tables[low].object == object { low } else { -1 };
}
fn refresh(x: Execution&) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[x.statement.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let schema = gs_catalog::view(c.cache);
    for i in x.tables.len {
        let loaded = gs_mutation_constraints::tree(schema,c.database,x.tables[i].object,s.work,s.polling,gs_polling::poll);
        if loaded.status != 0 { return remember(x.statement,loaded.status); }
        x.tables[i].tree = loaded.tree; x.tables[i].catalog = schema;
        x.tables[i].view_generation = gs_engine_runtime::pager.databases[c.database].view_generation;
    }
    return 0;
}
fn scalar(x: Execution&, plan: const gs_relational::View&, compiled: const gs_mutation_compile::Prepared&,
    request: i64, input: const gs_value::Value[:], arena: u8[:]) -> gs_query_execute::ScalarResult {
    if request < 0 || request >= compiled.requests { return gs_query_execute::ScalarResult { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    return gs_engine_query::backend(x.statement,plan,x.tables,gs_query_execute::OperationRequest {
        kind: gs_query_execute::OP_EXPRESSION, expression: compiled.expressions.start + request },
        plan.ids[compiled.inputs.start..compiled.inputs.start + compiled.inputs.count],input,arena,x.options.source,x.options.policy).scalar;
}
// A request is evaluated only in its SQL phase: eagerly evaluating RETURNING or
// the untaken UPSERT arm can invoke volatile callbacks or raise spurious errors.
fn evaluate(x: Execution&, plan: const gs_relational::View&, compiled: const gs_mutation_compile::Prepared&,
    storage: gs_mutation_compile::ExecutionView, input_row: i64, upsert: bool, returning: bool,
    input: const gs_value::Value[:], values: gs_value::Value[:], arena: u8[:]) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[x.statement.index]; var used: i64 = 0;
    fn one(request: i64) -> i32 {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
        if request < 0 { return 0; }
        let evaluated = scalar(x,plan,compiled,request,input,arena[used..]);
        if evaluated.diagnostic.status != 0 { return evaluated.diagnostic.status; }
        values[request] = evaluated.value; used += evaluated.bytes_used; return 0;
    }
    if returning {
        for output in storage.outputs { let status = one(output.request); if status != 0 { return status; } }
    } else if compiled.kind == gs_mutation_compile::INSERT && !upsert {
        let first = gs_mutation_evaluate::input_start_metered(storage.values,compiled.values,input_row,s.work,s.polling,gs_polling::poll);
        if first < 0 { return s.work.status; }
        for i in first..compiled.values {
            let value = storage.values[i]; if value.row != input_row { break; }
            let status = one(value.request); if status != 0 { return status; }
        }
    } else {
        for assignment in storage.assignments {
            if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
            if assignment.upsert != upsert { continue; }
            let status = one(assignment.request); if status != 0 { return status; }
        }
    }
    return 0;
}
fn fill_input(x: Execution&, plan: const gs_relational::View&, compiled: const gs_mutation_compile::Prepared&,
    storage: gs_mutation_compile::ExecutionView, row: const gs_value::Value[:], excluded: const gs_value::Value[:],
    outer: const gs_value::Value[:], input: gs_value::Value[:]) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[x.statement.index];
    if input.len != compiled.inputs.count || compiled.columns != storage.columns.len { return gs_memory::MISUSE; }
    let table_at = table_index(x,compiled.table); if table_at < 0 { return if s.work.status != 0 { s.work.status } else { gs_catalog::CORRUPT }; }
    for i in input.len {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
        let field = plan.ids[compiled.inputs.start + i]; input[i] = gs_value::Value { descriptor: plan.fields[field].descriptor };
        if i < compiled.target_fields.count + compiled.excluded_fields.count {
            let excluded_half = i >= compiled.target_fields.count;
            let source = if excluded_half { excluded } else { row };
            if source.len == 0 { continue; }
            let column = gs_mutation_schema::column(x.tables[table_at],plan.fields[field].column_id,s.work,s.polling,gs_polling::poll);
            if column < 0 || column >= source.len { return if s.work.status != 0 { s.work.status } else { gs_catalog::CORRUPT }; }
            input[i] = source[column];
        } else {
            let at = i - compiled.target_fields.count - compiled.excluded_fields.count;
            if at >= outer.len { return gs_memory::MISUSE; } input[i] = outer[at];
        }
    }
    return 0;
}
fn decode_source_row(x: Execution&, plan: const gs_relational::View&, encoded: const u8[:],
    workspace: gs_mutation_workspace::Workspace&, frame: i64) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[x.statement.index];
    let source = gs_mutation_workspace::values(workspace,frame,6);
    let directory = gs_value::validate_directory_metered(encoded,s.work,s.polling,gs_polling::poll);
    if directory.status != 0 { return directory.status; }
    if directory.fields != source.len { return gs_binder::TYPE; }
    let fields = plan.nodes[plan.root].fields;
    for i in source.len {
        let value = gs_value::decode_field_metered(encoded,directory,i,plan.fields[plan.ids[fields.start + i]].descriptor,
            s.work,s.polling,gs_polling::poll);
        if value.status != 0 { return value.status; } source[i] = value.value;
    }
    return 0;
}
// Cleanup must finish even after cancellation. Reset each value from its type,
// not from another row whose historical byte origins would be copied with it.
fn clear_selection(workspace: gs_mutation_workspace::Workspace&, frame: i64, bindings: const gs_schema_compile::Binding[:]) {
    let old = gs_mutation_workspace::values(workspace,frame,0); let new = gs_mutation_workspace::values(workspace,frame,1);
    for i in old.len {
        let empty = gs_value::Value { descriptor: bindings[i].descriptor };
        old[i] = empty; new[i] = empty;
    }
    let input = gs_mutation_workspace::values(workspace,frame,3);
    let evaluated = gs_mutation_workspace::values(workspace,frame,4);
    let source = gs_mutation_workspace::values(workspace,frame,6);
    for i in input.len { input[i] = gs_value::Value { descriptor: input[i].descriptor }; }
    for i in source.len { source[i] = gs_value::Value { descriptor: source[i].descriptor }; }
    for i in evaluated.len { evaluated[i] = gs_value::Value {}; }
}
fn begin_scalar(x: Execution&, handle: gs_plan_store::Handle) -> i32 {
    var status = refresh(x); if status != 0 { return status; }
    status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,handle,gs_engine_runtime::current_plan);
    if status != 0 { return remember(x.statement,status); }
    status = gs_engine_query::start_expressions(x.statement,gs_engine_runtime::current_plan,x.options.query);
    return if status != 0 { remember(x.statement,status) } else { 0 };
}
// Query close returns the cumulative diagnostic, not a fresh cleanup failure.
fn end_scalar(x: Execution&) -> gs_engine_query::Result { return gs_engine_query::close(x.statement,true); }
fn ensure_versions(x: Execution&, entries: gs_mutation_apply::Version[>..]&, lease: gs_host::Lease&) -> i32 {
    if x.versions.count < entries.len { return 0; }
    let s .= gs_engine_runtime::statements.contexts[x.statement.index]; let next = max(16,entries.len * 2);
    let bytes = gs_parser::array_storage(next,gs_mutation_apply::Version {});
    let grown = grow_lease(lease,bytes); if grown.status != 0 { return remember(x.statement,grown.status,grown.cleanup_status); }
    while entries.len < next {
        let count = min(1024,next - entries.len);
        if !gs_work::spend(s.work,s.polling,count as u64,gs_polling::poll) { return s.work.status; }
        for i in count { entries.push(gs_mutation_apply::Version {}); }
    }
    x.versions.entries = entries; return 0;
}
// Count executable statements, not trigger declarations. The parser root dies
// before its lease is released; the caller admits the complete cleanup directory
// before compiling or installing any body handles.
fn body_count(h: gs_statement_pool::Handle, sql: const u8[:]) -> i64, i32 {
    let s .= gs_engine_runtime::statements.contexts[h.index]; var lease = gs_host::Lease {};
    var status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,8388608 + sql.len as u64 * 64,lease).status;
    if status != 0 { return 0,remember(h,status); }
    var count: i64 = 0;
    {
        var declaration = gs_parser::Ast {}; var limits = gs_parser::ParseLimits {}; limits.metadata_bytes = lease.capacity;
        status = gs_parser::parse_metered(sql,declaration,limits,s.work,s.polling,gs_polling::poll).status;
        if status == 0 {
            let body = gs_schema_binding::clause(declaration,declaration.statement,gs_parser::TRIGGER_BODY);
            if declaration.nodes[declaration.statement].kind != gs_parser::CREATE_TRIGGER || body < 0 { status = gs_catalog::CORRUPT; }
            else {
                var edge = declaration.nodes[body].first;
                while edge >= 0 {
                    if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { status = s.work.status; break; }
                    count += 1; edge = declaration.edges[edge].next;
                }
            }
        }
    }
    let cleaned = gs_host::release(gs_engine_runtime::broker,lease); remember(h,status,cleaned);
    return count,if status != 0 { status } else { cleaned };
}
fn compile_bodies(h: gs_statement_pool::Handle, schema: const gs_catalog::View&, bodies: Body[..]&) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[h.index];
    for entry in schema.entries {
        if entry.kind != gs_catalog::TRIGGER { continue; }
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
        let bytes = schema.bytes[entry.offset..entry.offset + entry.length];
        let record = gs_query_catalog::record_view(bytes,s.work,s.polling,gs_polling::poll);
        if record.status != 0 { return remember(h,record.status); }
        let sql = gs_catalog::data(bytes,record,4);
        var lease = gs_host::Lease {};
        var status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,8388608 + sql.len as u64 * 64,lease).status;
        if status != 0 { return remember(h,status); }
        {
            var declaration = gs_parser::Ast {}; var name: u8[1024] = [0;1024];
            var declaration_limits = gs_parser::ParseLimits {}; declaration_limits.metadata_bytes = lease.capacity - name.len as u64;
            let parsed = gs_parser::parse_metered(sql,declaration,declaration_limits,s.work,s.polling,gs_polling::poll);
            status = parsed.status;
            if status == 0 {
                let target = gs_schema_binding::bind_trigger_target_metered(sql,declaration,schema,name,s.work,s.polling,gs_polling::poll);
                status = target.diagnostic.status; var edge = if status == 0 { declaration.nodes[target.body].first } else { -1 };
                var compilation = lease; compilation.capacity -= gs_parser::storage_bytes(declaration) + name.len as u64;
                var body_limits = gs_parser::ParseLimits {}; body_limits.metadata_bytes = compilation.capacity;
                while edge >= 0 && status == 0 {
                    let statement = declaration.edges[edge].child;
                    var syntax = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {};
                    var scalar_plan = gs_binder::Plan {}; var plan = gs_relational::Plan {};
                    let body_parse = gs_parser::parse_metered(sql,syntax,body_limits,s.work,s.polling,gs_polling::poll);
                    status = body_parse.status;
                    if status == 0 {
                        var storage_lease = gs_host::Lease {};
                        status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,storage_bytes(syntax.nodes.len),storage_lease).status;
                        if status == 0 {
                        {
                        var storage = make_storage(syntax.nodes.len,s.work,s.polling); var hosts = gs_query_catalog::Hosts {};
                        var frontend = compilation; let parsed_bytes = gs_parser::storage_bytes(syntax);
                        if parsed_bytes > frontend.capacity { status = gs_memory::LIMIT; }
                        else { frontend.capacity -= parsed_bytes; }
                        let outer,outer_status = gs_schema_binding::trigger_fields_metered(schema,target,plan,gs_engine_runtime::broker,frontend,s.work,s.polling,gs_polling::poll);
                        if status == 0 { status = if s.work.status != 0 { s.work.status } else { outer_status }; }
                        if status == 0 {
                            var compiled = gs_mutation_compile::collect_metered(sql,syntax,statement,schema,outer,gs_mutation_compile::view(storage),
                                plan,gs_engine_runtime::broker,frontend,true,s.work,s.polling,gs_polling::poll);
                            status = compiled.diagnostic.status;
                            if status == 0 {
                                let lowered = gs_mutation_compile::lower_metered(sql,schema,hosts,storage.values,storage.assignments,storage.requests,
                                    compiled,workspace,syntax,scalar_plan,plan,gs_query_compile::Options {
                                        schema_epoch: s.schema_epoch, function_epoch: s.function_epoch, persisted: true },
                                    gs_engine_runtime::broker,compilation,s.work,s.polling,gs_polling::poll); status = lowered.status;
                            }
                            if status == 0 {
                                var body = Body { trigger: entry.id, outer: outer };
                                let candidate = gs_relational::view(plan);
                                let installed = gs_plan_store::install_metered(gs_engine_runtime::plans,gs_engine_runtime::broker,h.owner,
                                    candidate,s.work,s.polling,gs_polling::poll);
                                body.plan = installed.handle; status = remember(h,installed.status,installed.cleanup_status);
                                if status == 0 {
                                    let stored = gs_mutation_store::install_metered(gs_engine_runtime::mutations,gs_engine_runtime::mutation_accounting,
                                        gs_engine_runtime::broker,h.owner,compiled,gs_mutation_compile::execution_view(gs_mutation_compile::view(storage)),
                                        s.work,s.polling,gs_polling::poll); body.mutation = stored.handle; status = remember(h,stored.status,stored.cleanup_status);
                                }
                                // Publish numeric cleanup handles even on partial installation.
                                bodies.push(body);
                            }
                        }
                        }
                        let storage_cleaned = gs_host::release(gs_engine_runtime::broker,storage_lease);
                        remember(h,status,storage_cleaned); if status == 0 { status = storage_cleaned; }
                        }
                    }
                    edge = declaration.edges[edge].next;
                }
            }
        }
        let cleaned = gs_host::release(gs_engine_runtime::broker,lease); remember(h,status,cleaned);
        if status != 0 || cleaned != 0 { return if status != 0 { status } else { cleaned }; }
    }
    return 0;
}
fn restrict_row(x: Execution&, at: i64, kind: u16, old: const gs_value::Value[:], new: const gs_value::Value[:],
    terms: gs_key::Term[:], prefix: u8[:]) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[x.statement.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    var cursor: i64 = 0;
    loop {
        let action = gs_mutation_actions::next_metered(x.schema,x.tables[at],kind,old,new,cursor,terms,prefix,s.work,s.polling,gs_polling::poll);
        if action.status != 0 { return remember(x.statement,action.status,0,0,x.tables[at].object,action.constraint); }
        if !action.present { return 0; }
        if action.action == gs_mutation_actions::RESTRICT {
            let entered = storage_enter(x); if entered != 0 { return remember(x.statement,entered); }
            let live = gs_catalog::view(c.cache);
            let checked = gs_mutation_actions::restrict_metered(live,c.database,action,prefix[..action.prefix_bytes],
                gs_engine_runtime::pager,gs_engine_runtime::broker,s.work,s.polling,gs_polling::poll);
            storage_leave(x);
            if checked.status != 0 { return remember(x.statement,checked.status,checked.cleanup_status,checked.subcode,checked.object,checked.constraint,checked.row); }
        }
    }
}
// Cycle comparison owns one canonical proposed row per active depth. Numeric
// spool handles survive all stack scopes in the authoritative global row pool.
fn push(x: Execution&, at: i64, kind: u16, row: u64, new: const gs_value::Value[:], direct: bool, encoded: u8[:]) -> i32, bool {
    let h = x.statement; let s .= gs_engine_runtime::statements.contexts[h.index];
    let c .= gs_engine_runtime::connections.contexts[s.connection.index]; let ri = s.spill.index;
    var size = gs_value::SizeResult {};
    if kind == gs_mutation_compile::UPDATE {
        size = gs_value::row_size_metered(new,s.work,s.polling,gs_polling::poll);
        if size.status != 0 || size.bytes > encoded.len { return remember(h,if size.status != 0 { size.status } else { gs_memory::LIMIT }),false; }
        let status = gs_value::encode_row_metered(new,encoded[..size.bytes],s.work,s.polling,gs_polling::poll);
        if status != 0 { return remember(h,status),false; }
    }
    for depth in x.stack.depth {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return remember(h,s.work.status),false; }
        let frame = x.stack.frames[depth];
        if frame.table != x.tables[at].object || frame.row != row || frame.kind != kind { continue; }
        if kind == gs_mutation_compile::DELETE { return 0,true; }
        // INSERT RowIds are allocated monotonically before any generated row;
        // a repeated active INSERT identity is a corrupt allocation sequence.
        if kind == gs_mutation_compile::INSERT { return remember(h,gs_catalog::CORRUPT),false; }
        let previous = gs_query_rows::read(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::runs.runs[ri],
            gs_engine_runtime::rows,x.proposed[depth],0,s.work,s.polling,s.io,gs_polling::poll);
        if previous.status != 0 { return remember(h,previous.status),false; }
        let identical = gs_catalog::equal_metered(previous.bytes,encoded[..size.bytes],s.work,s.polling,gs_polling::poll);
        return if s.work.status != 0 { remember(h,s.work.status) } else if identical { 0 }
            else { remember(h,gs_catalog::CONSTRAINT,0,gs_error::MUTATION_CONFLICT,x.tables[at].object,0,row) },identical;
    }
    let pushed = gs_mutation_actions::push_metered(x.stack,gs_mutation_actions::Frame {
        table: x.tables[at].object, row: row, kind: kind, direct: direct },s.work,s.polling,gs_polling::poll);
    if pushed.status != 0 { return remember(h,pushed.status),false; }
    if kind != gs_mutation_compile::UPDATE { return 0,false; }
    let depth = x.stack.depth - 1;
    let opened = gs_query_rows::open(gs_engine_runtime::broker,gs_engine_runtime::rows,h.owner,gs_engine_runtime::control.identity,
        x.invocation,x.options.query.memory_bytes,x.options.query.hard_row_bytes); x.proposed[depth] = opened.handle;
    if opened.status != 0 { return remember(h,opened.status),false; }
    var result = gs_query_rows::append(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],
        c.quota,gs_engine_runtime::rows,x.proposed[depth],new,x.options.query.temp_parent,s.work,s.polling,s.io,gs_polling::poll);
    if result.status == 0 { result = gs_query_rows::seal(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,
        gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,x.proposed[depth],s.work,s.polling,s.io,gs_polling::poll); }
    return temporary(h,result),false;
}

// Apply at most one fixed-counter replacement per affected analyzed table
// before the caller commits. The already-owned catalog snapshot stays
// immutable for the statement's compiled trigger and constraint metadata.
fn persist_statistics_changes(x: Execution&) -> i32 {
    let h = x.statement; let s .= gs_engine_runtime::statements.contexts[h.index];
    let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    var advance = true;
    for entry in x.schema.entries {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
        if entry.kind != gs_catalog::STATISTICS { continue; }
        let bytes = x.schema.bytes[entry.offset..entry.offset + entry.length];
        let record = gs_query_catalog::record_view(bytes,s.work,s.polling,gs_polling::poll);
        if record.status != 0 { return record.status; }
        let object = gs_page::read_u64(gs_catalog::data(bytes,record,150),0);
        let table = table_index(x,object);
        if table < 0 {
            if s.work.status != 0 { return s.work.status; }
            if x.tables.len == 1 { continue; }
            return gs_catalog::CORRUPT;
        }
        let count = x.statistics_changes[table]; if count == 0 { continue; }
        let slot = gs_catalog::field(record,153); let payload = bytes[slot.offset..slot.offset + slot.length];
        let counter,status = gs_statistics::change_counter_offset(payload,s.work,s.polling,gs_polling::poll);
        if status != 0 { return status; }
        let previous = gs_page::read_u64(payload,counter);
        let value = gs_statistics::saturating_changes(previous,count);
        if value == previous { continue; }
        let entered = storage_enter(x); if entered != 0 { return entered; }
        let written = gs_catalog::patch_storage_u64(gs_engine_runtime::pager,gs_engine_runtime::broker,
            c.session,c.cache,record.id,slot.offset + counter,value,advance);
        s.work = gs_pager::operation(gs_engine_runtime::pager,c.database).work;
        storage_leave(x);
        if written != 0 { return remember(h,written,0,0,object); }
        advance = false;
    }
    return 0;
}
fn needs_candidate_arena(prepared: const gs_mutation_schema::Prepared&) -> bool {
    if prepared.generated > 0 { return true; }
    for i in prepared.constraints {
        if prepared.storage.constraints[i].kind == gs_mutation_schema::CHECK { return true; }
    }
    return false;
}
fn needs_change_arena(prepared: const gs_mutation_schema::Prepared&) -> bool {
    if prepared.triggers > 0 { return true; }
    for i in prepared.indexes {
        let index: const gs_mutation_schema::Index& = prepared.storage.indexes[i];
        if index.predicate.pool != 0 { return true; }
        for j in index.count { if index.terms[j].column < 0 { return true; } }
    }
    return false;
}
fn eval_arena_size(plan: const gs_relational::View&, compiled: const gs_mutation_compile::Prepared&,
    parameters: const gs_value::Value[:], fallback: i64) -> i64 {
    if compiled.source_query >= 0 || compiled.kind != gs_mutation_compile::INSERT ||
       compiled.conflict_index != 0 || compiled.outputs != 0 {
        return fallback;
    }
    var total: i64 = 0;
    for i in compiled.expressions.count {
        let expr = plan.expressions[compiled.expressions.start + i];
        if expr.inputs.count > 0 { return fallback; }
        for j in expr.instructions.count {
            let ins = plan.instructions[expr.instructions.start + j];
            if ins.opcode == gs_expression::LOAD_CONSTANT {
                let c = plan.constants[expr.constants.start + ins.index];
                if !c.is_null && (c.descriptor.tag == gs_value::TEXT || c.descriptor.tag == gs_value::BLOB) {
                    if c.bytes.count > fallback - total { return fallback; }
                    total += c.bytes.count;
                }
            } else if ins.opcode == gs_expression::LOAD_PARAMETER && ins.index >= 0 && ins.index < parameters.len {
                let p = parameters[ins.index];
                if !p.is_null && (p.descriptor.tag == gs_value::TEXT || p.descriptor.tag == gs_value::BLOB) {
                    if p.bytes.len > fallback - total { return fallback; }
                    total += p.bytes.len;
                }
            } else if ins.opcode != gs_expression::RETURN {
                return fallback;
            }
        }
    }
    return total;
}
recursive fn change(x: Execution&, at: i64, kind: u16, row: u64, old_span: gs_relational::Span, new_span: gs_relational::Span,
    expected: u64, check: bool, upsert: bool, direct: bool, returned_span: gs_relational::Span, snapshot: gs_mutation_rows::Snapshot&,
    entries: gs_mutation_apply::Version[>..]&, version_lease: gs_host::Lease&,
    w: gs_mutation_workspace::Workspace&, accounting: gs_mutation_workspace::Accounting&) -> i32 {
    let h = x.statement; let s .= gs_engine_runtime::statements.contexts[h.index];
    let c .= gs_engine_runtime::connections.contexts[s.connection.index]; let ri = s.spill.index;
    let old = gs_mutation_workspace::row_values(w,old_span); let new = gs_mutation_workspace::row_values(w,new_span);
    let returned = gs_mutation_workspace::row_values(w,returned_span);
    let table = x.tables[at]; let prepared = x.physical[at];
    let registers_count = registers(prepared,table);
    var json = gs_json::Budget { gs_engine_runtime::broker,h.owner };
    if registers_count < 0 { return remember(h,gs_memory::MISUSE); }
    let old_size = gs_value::row_size_metered(old,s.work,s.polling,gs_polling::poll);
    let new_size = gs_value::row_size_metered(new,s.work,s.polling,gs_polling::poll);
    if old_size.status != 0 || new_size.status != 0 { return remember(h,if old_size.status != 0 { old_size.status } else { new_size.status }); }
    let row_bytes = max(256,max(old_size.bytes,new_size.bytes));
    let arena_bytes = if needs_change_arena(prepared) { x.options.query.expression_bytes } else { 0 };
    let byte_counts: i64[10] = [row_bytes,arena_bytes,0,0,2048,2048,0,0,0,1024];
    let value_counts: i64[10] = [table.storage.bindings.len,table.storage.bindings.len * 2,registers_count,32,0,0,0,0,0,0];
    let frame,allocated = gs_mutation_workspace::enter(w,accounting,gs_engine_runtime::broker,byte_counts,value_counts,registers_count,s.work,s.polling);
    if allocated != 0 {
        if frame >= 0 { remember(h,allocated,gs_mutation_workspace::leave(w,gs_engine_runtime::broker,frame)); }
        return remember(h,allocated);
    }
    var status: i32 = 0;
    {
        let row_buffer = gs_mutation_workspace::bytes(w,frame,0); let arena = gs_mutation_workspace::bytes(w,frame,1);
        let defined = gs_mutation_workspace::defined(w,frame); let registers = gs_mutation_workspace::values(w,frame,2);
        let physical = gs_mutation_workspace::values(w,frame,0); let transition = gs_mutation_workspace::values(w,frame,1);
        let cell = gs_mutation_workspace::bytes(w,frame,4); let index_cell = gs_mutation_workspace::bytes(w,frame,5);
        let prefix = gs_mutation_workspace::bytes(w,frame,9);
        let included = gs_mutation_workspace::values(w,frame,3); let terms = gs_mutation_workspace::terms(w,frame);
        let scratch = gs_mutation_apply::Scratch { defined: defined, arena: arena, row_bytes: row_buffer,
            cell: cell, index_cell: index_cell };
        var anticipated = row;
        if kind == gs_mutation_compile::INSERT {
            let live = gs_catalog::view(c.cache); let bytes = gs_catalog::lookup_id(live,table.object);
            let record = gs_query_catalog::record_view(bytes,s.work,s.polling,gs_polling::poll);
            status = record.status; if status == 0 { anticipated = gs_page::read_u64(gs_catalog::data(bytes,record,101),0); }
            if status == 0 && anticipated > gs_catalog::MAX_ROW_ID { status = gs_memory::LIMIT; }
        }
        var identical = false; var pushed = false;
        if status == 0 && s.work.status != 0 { status = s.work.status; }
        if status == 0 {
            let pushed_status,pushed_identical = push(x,at,kind,anticipated,new,direct,row_buffer);
            status = pushed_status; identical = pushed_identical; pushed = status == 0 && !identical;
        }
        if status == 0 && !identical { status = restrict_row(x,at,kind,old,new,terms,prefix); }
        if status == 0 && !identical { status = ensure_versions(x,entries,version_lease); }
        if status == 0 && !identical { status = storage_enter(x); }
        if status == 0 && !identical {
            var journal = gs_mutation_constraints::Journal { handle: x.journal, slab: gs_engine_runtime::slab,
                tracker: gs_engine_runtime::tracker, run: gs_engine_runtime::runs.runs[ri], quota: c.quota,
                rows: gs_engine_runtime::rows, parent: x.options.query.temp_parent };
            let applied = gs_mutation_apply::change_metered(table,prepared,kind,row,old,new,expected,check,upsert,x.versions,journal,
                gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,gs_engine_runtime::programs,scratch,
                physical,included,terms,registers,json,s.clock,s.work,s.polling,gs_polling::poll);
            storage_leave(x);
            // Reuse the validated canonical image size, after the authoritative
            // pager meter returns. Applied work remains visible after rollback;
            // coalesced active-row actions never enter this physical branch.
            if applied.status == 0 && applied.affected != 0 {
                gs_work::count(s.work.physical.logical_mutation_bytes,
                    (if kind == gs_mutation_compile::DELETE { old_size.bytes } else { new_size.bytes }) as u64);
                if x.statistics_changes.len != 0 { gs_work::count(x.statistics_changes[at],applied.affected); }
            }
            if applied.temporary.status != 0 { temporary(h,applied.temporary); }
            status = remember(h,applied.status,applied.cleanup_status,applied.subcode,applied.object,applied.constraint,applied.row);
            if status == 0 && applied.row != anticipated { status = remember(h,gs_catalog::CORRUPT); }
            if status == 0 && direct && returned.len != 0 {
                status = temporary(h,gs_mutation_rows::capture_metered(snapshot,returned,gs_engine_runtime::broker,gs_engine_runtime::slab,
                    gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,x.options.query.temp_parent,
                    s.work,s.polling,s.io,gs_polling::poll));
            }
        }
        var cursor: i64 = 0;
        while status == 0 && !identical {
            let action = gs_mutation_actions::next_metered(x.schema,table,kind,old,new,cursor,terms,prefix,s.work,s.polling,gs_polling::poll);
            status = action.status; if status != 0 || !action.present { break; }
            if action.action != gs_mutation_actions::CASCADE && action.action != gs_mutation_actions::SET_NULL { continue; }
            var children = gs_mutation_actions::Children {}; let live = gs_catalog::view(c.cache);
            status = storage_enter(x); if status != 0 { break; }
            status = temporary(h,gs_mutation_actions::children_metered(live,c.database,action,prefix[..action.prefix_bytes],children,x.versions,
                gs_engine_runtime::pager,gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],
                c.quota,gs_engine_runtime::rows,gs_engine_runtime::sorts,h.owner,gs_engine_runtime::control.identity,x.invocation,
                gs_query_sort::Options { memory_bytes: x.options.query.memory_bytes, hard_row_bytes: x.options.query.hard_row_bytes,
                    temp_parent: x.options.query.temp_parent, max_fan_in: x.options.query.merge_fan_in },s.work,s.polling,s.io,gs_polling::poll));
            if status == 0 { status = cascade(x,action,kind,at,new_span,children,snapshot,entries,version_lease,w,accounting); }
            let closed = gs_mutation_actions::close_children_metered(children,gs_engine_runtime::broker,gs_engine_runtime::slab,
                gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,gs_engine_runtime::sorts,
                s.work,s.polling,s.io,gs_polling::poll); remember(h,status); temporary(h,closed); if status == 0 { status = closed.status; }
        }
        var trigger_cursor: i64 = 0;
        while status == 0 && !identical {
            let next = gs_mutation_actions::next_trigger_metered(prepared,table,kind,old,new,transition,trigger_cursor,
                gs_engine_runtime::programs,gs_engine_runtime::broker,registers,defined,arena,json,s.clock,s.work,s.polling,gs_polling::poll);
            status = next.status;
            if status != 0 { remember(h,status,0,next.subcode,table.object,0,row); break; }
            if next.index < 0 { break; }
            let trigger = prepared.storage.triggers[next.index];
            for body in x.bodies {
                if body.trigger != trigger.object { continue; }
                status = trigger_body(x,body,at,kind,old_span,new_span,entries,version_lease,w,accounting); if status != 0 { break; }
            }
        }
        if pushed {
            let depth = x.stack.depth - 1;
            if x.proposed[depth].runtime != 0 {
                let closed = gs_query_rows::close(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,
                    gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,x.proposed[depth],s.work,s.polling,s.io,gs_polling::poll);
                remember(h,status); temporary(h,closed); if status == 0 { status = closed.status; }
            }
            x.stack.frames[depth].stage = gs_mutation_actions::FINISHED;
            let popped = gs_mutation_actions::pop(x.stack); remember(h,status); cleanup(h,popped); if status == 0 { status = popped; }
        }
    }
    let cleaned = gs_mutation_workspace::leave(w,gs_engine_runtime::broker,frame); remember(h,status,cleaned);
    return if status != 0 { status } else { cleaned };
}
fn capacity(x: Execution&, at: i64, row: u64) -> i64, i32 {
    let s .= gs_engine_runtime::statements.contexts[x.statement.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let live = gs_catalog::view(c.cache); let loaded = gs_mutation_constraints::tree(live,c.database,x.tables[at].object,s.work,s.polling,gs_polling::poll);
    if loaded.status != 0 { return 0,loaded.status; }
    var probe: u8[32] = [0;32]; var cell: u8[2048] = [0;2048]; gs_catalog::probe(row,probe);
    let status = storage_enter(x); if status != 0 { return 0,status; }
    let current = gs_btree::lookup(gs_engine_runtime::pager,gs_engine_runtime::broker,loaded.tree,probe,cell);
    gs_query_index::leave(gs_engine_runtime::pager,c.database,s.work); storage_leave(x); if current.status != 0 { return 0,current.status; }
    let header = gs_btree::probe_header(loaded.tree);
    let decoded = gs_tree_page::decode_cell(cell[..current.length],header);
    if decoded.status != 0 { return 0,decoded.status; }
    let defaults = gs_value::row_size_metered(x.tables[at].storage.defaults,s.work,s.polling,gs_polling::poll);
    if defaults.status != 0 { return 0,defaults.status; }
    return min(x.options.query.hard_row_bytes,max(4096,decoded.logical_length as i64 + defaults.bytes + x.options.query.expression_bytes)),0;
}
recursive fn cascade(x: Execution&, action: gs_mutation_actions::Action, parent_kind: u16, parent: i64,
    parent_new_span: gs_relational::Span, children: gs_mutation_actions::Children&, snapshot: gs_mutation_rows::Snapshot&,
    entries: gs_mutation_apply::Version[>..]&, version_lease: gs_host::Lease&,
    w: gs_mutation_workspace::Workspace&, accounting: gs_mutation_workspace::Accounting&) -> i32 {
    let h = x.statement; let s .= gs_engine_runtime::statements.contexts[h.index];
    let c .= gs_engine_runtime::connections.contexts[s.connection.index]; let ri = s.spill.index;
    let parent_new = gs_mutation_workspace::row_values(w,parent_new_span);
    let at = table_index(x,action.child_table); if at < 0 { return remember(h,if s.work.status != 0 { s.work.status } else { gs_catalog::CORRUPT }); }
    let table = x.tables[at]; let prepared = x.physical[at];
    var json = gs_json::Budget { gs_engine_runtime::broker,h.owner };
    let types = [gs_value::Type {},gs_value::Type {}]; let keys = [gs_query_order::Key { column: 0 }];
    loop {
        let selected = gs_query_sort::next(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::runs.runs[ri],
            gs_engine_runtime::rows,gs_engine_runtime::sorts,children.sorted,types,keys,s.work,s.polling,s.io,gs_polling::poll);
        if selected.status != 0 { return remember(h,selected.status); } if selected.end { return 0; }
        let directory = gs_value::validate_directory_metered(selected.bytes,s.work,s.polling,gs_polling::poll);
        if directory.status != 0 || directory.fields != 2 { return remember(h,if directory.status != 0 { directory.status } else { gs_catalog::CORRUPT }); }
        let id = gs_value::decode_field_metered(selected.bytes,directory,0,types[0],s.work,s.polling,gs_polling::poll);
        let version = gs_value::decode_field_metered(selected.bytes,directory,1,types[1],s.work,s.polling,gs_polling::poll);
        if id.status != 0 || version.status != 0 || id.value.is_null || version.value.is_null || id.value.integer <= 0 || version.value.integer < 0 {
            return remember(h,gs_catalog::CORRUPT);
        }
        let row = id.value.integer as u64; let observed = version.value.integer as u64;
        let bytes,measured = capacity(x,at,row); if measured != 0 { return remember(h,measured); }
        let registers_count = registers(prepared,table);
        if registers_count < 0 { return remember(h,gs_memory::MISUSE); }
        let byte_counts: i64[10] = [bytes,x.options.query.expression_bytes,x.options.query.expression_bytes,0,2048,2048,0,0,0,0];
        let value_counts: i64[10] = [table.storage.bindings.len,table.storage.bindings.len,registers_count,0,0,0,0,0,0,0];
        let frame,allocated = gs_mutation_workspace::enter(w,accounting,gs_engine_runtime::broker,byte_counts,value_counts,registers_count,s.work,s.polling);
        if allocated != 0 {
            if frame >= 0 { remember(h,allocated,gs_mutation_workspace::leave(w,gs_engine_runtime::broker,frame)); }
            return remember(h,allocated);
        }
        var status: i32 = 0;
        {
            let old_span = gs_mutation_workspace::value_span(w,frame,0); let old = gs_mutation_workspace::row_values(w,old_span);
            let new_span = gs_mutation_workspace::value_span(w,frame,1); let new = gs_mutation_workspace::row_values(w,new_span);
            let registers = gs_mutation_workspace::values(w,frame,2); let defined = gs_mutation_workspace::defined(w,frame);
            let old_arena = gs_mutation_workspace::bytes(w,frame,1); let arena = gs_mutation_workspace::bytes(w,frame,2);
            let row_buffer = gs_mutation_workspace::bytes(w,frame,0); let cell = gs_mutation_workspace::bytes(w,frame,4);
            let index_cell = gs_mutation_workspace::bytes(w,frame,5);
            let scratch = gs_mutation_apply::Scratch { defined: defined, arena: old_arena, row_bytes: row_buffer, cell: cell, index_cell: index_cell };
            if s.work.status != 0 { status = s.work.status; }
            if status == 0 { status = storage_enter(x); }
            if status == 0 {
                let live = gs_catalog::view(c.cache);
                let read = gs_mutation_apply::read_metered(live,table,row,gs_engine_runtime::pager,gs_engine_runtime::broker,
                    gs_engine_runtime::programs,scratch,old,registers,json,s.clock,s.work,s.polling,gs_polling::poll);
                status = remember(h,read.status,read.cleanup_status,read.subcode,read.object,read.constraint,read.row);
                storage_leave(x);
            }
            let kind = if action.action == gs_mutation_actions::CASCADE && parent_kind == gs_mutation_compile::DELETE {
                gs_mutation_compile::DELETE } else { gs_mutation_compile::UPDATE };
            if status == 0 && kind != gs_mutation_compile::DELETE {
                let constructed = gs_mutation_actions::cascade_metered(action,parent_kind,x.tables[parent],parent_new,table,old,new,s.work,s.polling,gs_polling::poll);
                status = remember(h,constructed.status,constructed.cleanup_status,constructed.subcode,constructed.object,constructed.constraint,constructed.row);
                if status == 0 {
                    let candidate = gs_mutation_schema::candidate_metered(table,prepared,gs_engine_runtime::programs,gs_engine_runtime::broker,new,
                        registers,defined,arena,json,s.clock,s.work,s.polling,gs_polling::poll);
                    status = remember(h,candidate.status,candidate.cleanup_status,candidate.subcode,candidate.object,candidate.constraint,candidate.row);
                }
            }
            if status == 0 {
                status = change(x,at,kind,row,old_span,if kind == gs_mutation_compile::DELETE { gs_relational::Span {} } else { new_span },
                    observed,true,false,false,gs_relational::Span {},snapshot,entries,version_lease,w,accounting);
            }
        }
        let cleaned = gs_mutation_workspace::leave(w,gs_engine_runtime::broker,frame); remember(h,status,cleaned);
        if status != 0 || cleaned != 0 { return if status != 0 { status } else { cleaned }; }
    }
}
recursive fn trigger_body(x: Execution&, body: Body, parent: i64, kind: u16, old_span: gs_relational::Span, new_span: gs_relational::Span,
    entries: gs_mutation_apply::Version[>..]&, version_lease: gs_host::Lease&,
    w: gs_mutation_workspace::Workspace&, accounting: gs_mutation_workspace::Accounting&) -> i32 {
    let h = x.statement; let s .= gs_engine_runtime::statements.contexts[h.index];
    let old = gs_mutation_workspace::row_values(w,old_span); let new = gs_mutation_workspace::row_values(w,new_span);
    var status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,body.plan,gs_engine_runtime::current_plan);
    if status != 0 { return remember(h,status); }
    let plan = gs_engine_runtime::current_plan;
    let byte_counts: i64[10] = [0;10]; let value_counts: i64[10] = [body.outer.count,0,0,0,0,0,0,0,0,0];
    let frame,allocated = gs_mutation_workspace::enter(w,accounting,gs_engine_runtime::broker,byte_counts,value_counts,0,s.work,s.polling);
    if allocated != 0 {
        if frame >= 0 { remember(h,allocated,gs_mutation_workspace::leave(w,gs_engine_runtime::broker,frame)); }
        return remember(h,allocated);
    }
    {
        let outer_span = gs_mutation_workspace::value_span(w,frame,0); let outer = gs_mutation_workspace::row_values(w,outer_span);
        status = fill_trigger_row(x,plan,body,parent,old,new,outer);
        if status == 0 {
            var snapshot = gs_mutation_rows::Snapshot {};
            status = run_plan(x,body.plan,body.mutation,outer_span,snapshot,false,entries,version_lease,w,accounting);
            let c .= gs_engine_runtime::connections.contexts[s.connection.index];
            let closed = gs_mutation_rows::close_metered(snapshot,gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,
                gs_engine_runtime::runs.runs[s.spill.index],c.quota,gs_engine_runtime::rows,s.work,s.polling,s.io,gs_polling::poll);
            remember(h,status); temporary(h,closed); if status == 0 { status = closed.status; }
        }
    }
    let cleaned = gs_mutation_workspace::leave(w,gs_engine_runtime::broker,frame); remember(h,status,cleaned);
    return if status != 0 { status } else { cleaned };
}
recursive fn run_plan(x: Execution&, handle: gs_plan_store::Handle, mutation: gs_mutation_store::Handle,
    outer_span: gs_relational::Span, snapshot: gs_mutation_rows::Snapshot&, direct: bool,
    entries: gs_mutation_apply::Version[>..]&, version_lease: gs_host::Lease&,
    w: gs_mutation_workspace::Workspace&, accounting: gs_mutation_workspace::Accounting&) -> i32 {
    let h = x.statement; let s .= gs_engine_runtime::statements.contexts[h.index];
    let c .= gs_engine_runtime::connections.contexts[s.connection.index]; let ri = s.spill.index;
    let outer = gs_mutation_workspace::row_values(w,outer_span);
    var compiled = gs_mutation_compile::Prepared {}; var storage = gs_mutation_store::empty(gs_engine_runtime::mutations);
    var status = gs_mutation_store::view(gs_engine_runtime::mutations,gs_engine_runtime::broker,mutation,compiled,storage);
    if status != 0 { return remember(h,status); }
    let at = table_index(x,compiled.table); if at < 0 { return remember(h,if s.work.status != 0 { s.work.status } else { gs_catalog::CORRUPT }); }
    let table = x.tables[at]; let physical_schema = x.physical[at]; let columns = table.storage.bindings.len;
    status = begin_scalar(x,handle); if status != 0 { return status; }
    if x.invocation == 0 { x.invocation = s.cursor.generation; }
    let plan = gs_engine_runtime::current_plan;
    let live = gs_catalog::view(c.cache);
    var json = gs_json::Budget { gs_engine_runtime::broker,h.owner };
    let scanning = compiled.kind != gs_mutation_compile::INSERT;
    let probing = compiled.conflict_index != 0;
    var row_bytes: i64 = 0;
    if scanning {
        let defaults = gs_value::row_size_metered(table.storage.defaults,s.work,s.polling,gs_polling::poll);
        if defaults.status != 0 { return remember(h,defaults.status); }
        status = storage_enter(x); if status != 0 { return remember(h,status); }
        let measured = gs_engine_ddl::shape(live,c.database,table.object,gs_engine_runtime::pager,gs_engine_runtime::broker,s.work,s.polling,gs_polling::poll);
        storage_leave(x);
        if measured.status != 0 { return remember(h,measured.status); }
        row_bytes = min(x.options.query.hard_row_bytes,max(4096,measured.bytes + defaults.bytes + x.options.query.expression_bytes));
    }
    let register_count = registers(physical_schema,table);
    if register_count < 0 { return remember(h,gs_memory::MISUSE); }
    // INSERT reads old bytes only for a real DO UPDATE conflict; size that
    // buffer from the conflicting row below, not a pass over the target table.
    let new_arena_bytes = if needs_candidate_arena(physical_schema) { x.options.query.expression_bytes } else { 0 };
    let bi = gs_bindings::index(gs_engine_runtime::bindings,gs_engine_runtime::broker,s.bindings);
    let eval_arena_bytes = if bi >= 0 {
        eval_arena_size(plan,compiled,gs_vector_pool::items(gs_engine_runtime::bindings.contexts[bi].values),x.options.query.expression_bytes)
    } else { x.options.query.expression_bytes };
    let byte_counts: i64[10] = [row_bytes,if scanning || probing { x.options.query.expression_bytes } else { 0 },
        new_arena_bytes,eval_arena_bytes,if scanning || (probing && !compiled.do_nothing) { 2048 } else { 0 },
        if probing { 2048 } else { 0 },0,0,0,0];
    let value_counts: i64[10] = [columns,columns,if probing && !compiled.do_nothing { columns } else { 0 },
        compiled.inputs.count,compiled.requests,compiled.outputs,compiled.insert_columns,register_count,if probing { 32 } else { 0 },0];
    let frame,allocated = gs_mutation_workspace::enter(w,accounting,gs_engine_runtime::broker,byte_counts,value_counts,register_count,s.work,s.polling);
    if allocated != 0 {
        if frame >= 0 { remember(h,allocated,gs_mutation_workspace::leave(w,gs_engine_runtime::broker,frame)); }
        return remember(h,allocated);
    }
    {
        let old_span = gs_mutation_workspace::value_span(w,frame,0); let old = gs_mutation_workspace::row_values(w,old_span);
        let new_span = gs_mutation_workspace::value_span(w,frame,1); let new = gs_mutation_workspace::row_values(w,new_span);
        let candidate = gs_mutation_workspace::values(w,frame,2);
        let input = gs_mutation_workspace::values(w,frame,3);
        let evaluated = gs_mutation_workspace::values(w,frame,4);
        let returned_span = gs_mutation_workspace::value_span(w,frame,5); let returned = gs_mutation_workspace::row_values(w,returned_span);
        let source = gs_mutation_workspace::values(w,frame,6);
        let registers = gs_mutation_workspace::values(w,frame,7);
        let included = gs_mutation_workspace::values(w,frame,8); let defined = gs_mutation_workspace::defined(w,frame);
        var row_buffer = gs_mutation_workspace::bytes(w,frame,0);
        let old_arena = gs_mutation_workspace::bytes(w,frame,1); let new_arena = gs_mutation_workspace::bytes(w,frame,2);
        let eval_arena = gs_mutation_workspace::bytes(w,frame,3); let cell = gs_mutation_workspace::bytes(w,frame,4);
        let index_cell = gs_mutation_workspace::bytes(w,frame,5);
        let terms = gs_mutation_workspace::terms(w,frame);
        var scratch = gs_mutation_apply::Scratch { defined: defined, arena: old_arena, row_bytes: row_buffer,
            cell: cell, index_cell: index_cell };
        if s.work.status != 0 { status = s.work.status; }
        if status == 0 { status = gs_mutation_rows::open(gs_engine_runtime::broker,gs_engine_runtime::rows,h.owner,
            gs_engine_runtime::control.identity,x.invocation,compiled.kind,compiled.table,x.options.query.memory_bytes,
            x.options.query.hard_row_bytes,direct && compiled.outputs != 0,snapshot); }
        if status == 0 && x.journal.runtime == 0 {
            let opened = gs_query_rows::open(gs_engine_runtime::broker,gs_engine_runtime::rows,h.owner,
                gs_engine_runtime::control.identity,x.invocation,x.options.query.memory_bytes,x.options.query.hard_row_bytes);
            x.journal = opened.handle; status = opened.status;
        }
        for i in columns { old[i] = gs_value::Value { descriptor: table.storage.bindings[i].descriptor }; }
        var found = gs_btree::Found {}; var tree = x.tables[at].tree; var input_row: i64 = 0;
        if status == 0 && compiled.kind != gs_mutation_compile::INSERT {
            status = storage_enter(x);
            if status == 0 { found = gs_btree::edge(gs_engine_runtime::pager,gs_engine_runtime::broker,tree,false); gs_query_index::leave(gs_engine_runtime::pager,c.database,s.work); storage_leave(x); }
            if found.status != 0 && found.status != gs_btree::NOT_FOUND { status = found.status; }
        }
        while status == 0 {
            var row: u64 = 0;
            if compiled.kind == gs_mutation_compile::INSERT {
                if compiled.source_query < 0 && input_row == compiled.rows { break; }
                if compiled.source_query >= 0 {
                    status = fill_input(x,plan,compiled,storage,old[..0],new[..0],outer,input);
                    if status != 0 { break; }
                    let selected = gs_engine_query::backend(h,plan,x.tables,gs_query_execute::OperationRequest { kind: gs_query_execute::OP_SOURCE },
                        plan.ids[compiled.inputs.start..compiled.inputs.start + compiled.inputs.count],input,eval_arena,x.options.source,x.options.policy).row;
                    status = selected.diagnostic.status; if status != 0 || selected.done { break; }
                    status = decode_source_row(x,plan,selected.bytes,w,frame); if status != 0 { break; }
                }
            } else {
                if found.status == gs_btree::NOT_FOUND { break; }
                status = storage_enter(x); if status != 0 { break; }
                let current = gs_btree::current(gs_engine_runtime::pager,gs_engine_runtime::broker,tree,found.cursor,cell);
                gs_query_index::leave(gs_engine_runtime::pager,c.database,s.work); storage_leave(x); status = current.status; if status != 0 { break; }
                let header = gs_btree::probe_header(tree);
                let decoded = gs_tree_page::decode_cell(cell[..current.length],header);
                status = decoded.status; if status != 0 { break; } row = decoded.row_id;
                status = storage_enter(x); if status != 0 { break; }
                let read = gs_mutation_apply::read_metered(live,table,row,gs_engine_runtime::pager,gs_engine_runtime::broker,
                    gs_engine_runtime::programs,scratch,old,registers,json,s.clock,s.work,s.polling,gs_polling::poll);
                storage_leave(x);
                status = remember(h,read.status,read.cleanup_status,read.subcode,read.object,read.constraint,read.row); if status != 0 { break; }
            }
            var retained = true;
            if status == 0 { status = fill_input(x,plan,compiled,storage,old,new[..0],outer,input); }
            if status == 0 && compiled.predicate >= 0 {
                let predicate = scalar(x,plan,compiled,compiled.predicate,input,eval_arena);
                status = predicate.diagnostic.status; retained = !predicate.value.is_null && predicate.value.integer != 0;
            }
            if status == 0 && retained && compiled.kind != gs_mutation_compile::DELETE {
                status = evaluate(x,plan,compiled,storage,input_row,false,false,input,evaluated,eval_arena);
                if status == 0 {
                    let constructed = gs_mutation_evaluate::construct_metered(compiled,storage,table,input_row,false,old,source,evaluated,new,s.work,s.polling,gs_polling::poll);
                    status = remember(h,constructed.status,constructed.cleanup_status,constructed.subcode,constructed.object,constructed.constraint,constructed.row);
                }
                if status == 0 {
                    let checked = gs_mutation_schema::candidate_metered(table,physical_schema,gs_engine_runtime::programs,gs_engine_runtime::broker,
                        new,registers,defined,new_arena,json,s.clock,s.work,s.polling,gs_polling::poll);
                    status = remember(h,checked.status,checked.cleanup_status,checked.subcode,checked.object,checked.constraint,checked.row);
                }
            }
            if status == 0 && retained {
                let observed,version_status = gs_mutation_apply::current_version(x.versions,table.object,row,s.work,s.polling,gs_polling::poll);
                status = version_status;
                if status == 0 { status = temporary(h,gs_mutation_rows::append_metered(snapshot,row,observed,
                    if compiled.kind == gs_mutation_compile::INSERT { old[..0] } else { old },
                    if compiled.kind == gs_mutation_compile::DELETE { new[..0] } else { new },
                    gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],
                    c.quota,gs_engine_runtime::rows,x.options.query.temp_parent,s.work,s.polling,s.io,gs_polling::poll)); }
            }
            input_row += 1;
            if compiled.kind != gs_mutation_compile::INSERT && status == 0 {
                status = storage_enter(x); if status != 0 { break; }
                found.status = gs_btree::advance(gs_engine_runtime::pager,gs_engine_runtime::broker,tree,found.cursor,false);
                gs_query_index::leave(gs_engine_runtime::pager,c.database,s.work);
                storage_leave(x);
                if found.status != 0 && found.status != gs_btree::NOT_FOUND { status = found.status; }
            }
        }
        if status == 0 { status = temporary(h,gs_mutation_rows::seal_metered(snapshot,gs_engine_runtime::broker,gs_engine_runtime::slab,
            gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,s.work,s.polling,s.io,gs_polling::poll)); }
        // Drop provider/executor/default byte borrows before retiring their
        // invocation. Only the owned canonical snapshot crosses this barrier.
        clear_selection(w,frame,table.storage.bindings);
        remember(h,status); let ended = end_scalar(x); if status == 0 { status = ended.diagnostic.status; }
        // No source cursor or executor survives the eager barrier.
        if status == 0 && s.cursor.pool != 0 { status = remember(h,gs_memory::BUSY); }
        if status == 0 {
            // Sealed stores already know the largest encoded row in each
            // stream. Absent streams and untaken UPSERT arms need no buffer.
            let old_bytes_count = gs_query_rows::max_row_bytes(gs_engine_runtime::rows,snapshot.old);
            let new_bytes_count = gs_query_rows::max_row_bytes(gs_engine_runtime::rows,snapshot.new);
            status = gs_mutation_workspace::grow_bytes(w,accounting,gs_engine_runtime::broker,frame,6,old_bytes_count,s.work,s.polling);
            if status == 0 { status = gs_mutation_workspace::grow_bytes(w,accounting,gs_engine_runtime::broker,frame,7,new_bytes_count,s.work,s.polling); }
            if status == 0 {
                {
                    let old_bytes = gs_mutation_workspace::bytes(w,frame,6); let new_bytes = gs_mutation_workspace::bytes(w,frame,7);
                    var upsert_bytes = gs_mutation_workspace::bytes(w,frame,8);
                    while status == 0 {
                        let selected = gs_mutation_rows::read_metered(snapshot,table.storage.bindings,old,new,old_bytes,new_bytes,
                            gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::runs.runs[ri],gs_engine_runtime::rows,
                            s.work,s.polling,s.io,gs_polling::poll);
                        status = selected.status; if status != 0 || selected.end { break; }
                        var row = selected.row; var kind = compiled.kind; var affected = true; var conflict_update = false;
                        if compiled.conflict_index != 0 {
                            let current_schema = gs_catalog::view(c.cache);
                            status = storage_enter(x); if status != 0 { break; }
                            let conflict = gs_mutation_apply::conflict_metered(current_schema,table,physical_schema,compiled.conflict_index,new,
                                gs_engine_runtime::pager,gs_engine_runtime::broker,gs_engine_runtime::programs,scratch,terms,included,registers,
                                json,s.clock,s.work,s.polling,gs_polling::poll); status = conflict.status;
                            storage_leave(x);
                            if status != 0 { remember(h,status,0,conflict.subcode,compiled.conflict_index,compiled.conflict_constraint); }
                            if status == 0 && conflict.found {
                                if compiled.do_nothing { affected = false; }
                                else {
                                    row = conflict.row; kind = gs_mutation_compile::UPDATE; conflict_update = true;
                                    let needed,needed_status = capacity(x,at,row); status = needed_status;
                                    if status == 0 && needed > row_buffer.len {
                                        status = gs_mutation_workspace::grow_bytes(w,accounting,gs_engine_runtime::broker,frame,0,needed,s.work,s.polling);
                                        if status == 0 { row_buffer = gs_mutation_workspace::bytes(w,frame,0); scratch.row_bytes = row_buffer; }
                                    }
                                    if status != 0 { break; }
                                    status = storage_enter(x); if status != 0 { break; }
                                    let read = gs_mutation_apply::read_metered(current_schema,table,row,gs_engine_runtime::pager,gs_engine_runtime::broker,
                                        gs_engine_runtime::programs,scratch,old,registers,json,s.clock,s.work,s.polling,gs_polling::poll);
                                    storage_leave(x);
                                    status = remember(h,read.status,read.cleanup_status,read.subcode,read.object,read.constraint,read.row);
                                }
                            }
                        }
                        if status == 0 && affected && (conflict_update || compiled.outputs != 0) { status = begin_scalar(x,handle); }
                        if status == 0 && affected && conflict_update {
                            status = fill_input(x,plan,compiled,storage,old,new,outer,input);
                            if status == 0 && compiled.conflict_predicate >= 0 {
                                let predicate = scalar(x,plan,compiled,compiled.conflict_predicate,input,eval_arena);
                                status = predicate.diagnostic.status; affected = !predicate.value.is_null && predicate.value.integer != 0;
                            }
                            if status == 0 && affected { status = evaluate(x,plan,compiled,storage,0,true,false,input,evaluated,eval_arena); }
                            if status == 0 && affected {
                                let constructed = gs_mutation_evaluate::construct_metered(compiled,storage,table,0,true,old,source,evaluated,candidate,s.work,s.polling,gs_polling::poll);
                                status = remember(h,constructed.status,constructed.cleanup_status,constructed.subcode,constructed.object,constructed.constraint,constructed.row);
                            }
                            if status == 0 && affected {
                                let checked = gs_mutation_schema::candidate_metered(table,physical_schema,gs_engine_runtime::programs,gs_engine_runtime::broker,
                                    candidate,registers,defined,new_arena,json,s.clock,s.work,s.polling,gs_polling::poll);
                                status = remember(h,checked.status,checked.cleanup_status,checked.subcode,checked.object,checked.constraint,checked.row);
                            }
                            if status == 0 && affected {
                                let size = gs_value::row_size_metered(candidate,s.work,s.polling,gs_polling::poll);
                                status = size.status;
                                if status == 0 && size.bytes > upsert_bytes.len {
                                    status = gs_mutation_workspace::grow_bytes(w,accounting,gs_engine_runtime::broker,frame,8,size.bytes,s.work,s.polling);
                                    if status == 0 { upsert_bytes = gs_mutation_workspace::bytes(w,frame,8); }
                                }
                                if status == 0 { status = gs_value::encode_row_metered(candidate,upsert_bytes[..size.bytes],s.work,s.polling,gs_polling::poll); }
                                if status == 0 { status = gs_mutation_rows::decode_metered(upsert_bytes[..size.bytes],table.storage.bindings,new,s.work,s.polling,gs_polling::poll); }
                            }
                        }
                        if status == 0 && affected && compiled.outputs != 0 {
                            let output_row = if kind == gs_mutation_compile::DELETE { old } else { new };
                            status = fill_input(x,plan,compiled,storage,output_row,new[..0],outer,input);
                            if status == 0 { status = evaluate(x,plan,compiled,storage,0,false,true,input,evaluated,eval_arena); }
                            if status == 0 { status = gs_mutation_evaluate::returning_metered(compiled,storage,output_row,evaluated,returned,s.work,s.polling,gs_polling::poll); }
                        }
                        remember(h,status);
                        if s.cursor.pool != 0 { let ended = end_scalar(x); if status == 0 { status = ended.diagnostic.status; } }
                        if status == 0 && affected {
                            status = change(x,at,kind,row,if kind == gs_mutation_compile::INSERT { gs_relational::Span {} } else { old_span },
                                if kind == gs_mutation_compile::DELETE { gs_relational::Span {} } else { new_span },selected.version,
                                compiled.kind != gs_mutation_compile::INSERT,compiled.conflict_index != 0,direct,returned_span,snapshot,entries,version_lease,w,accounting);
                        }
                        if status == 0 { status = gs_mutation_rows::advance(snapshot,affected); }
                    }
                    if status == 0 { status = temporary(h,gs_mutation_rows::finish_metered(snapshot,gs_engine_runtime::broker,gs_engine_runtime::slab,
                        gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,s.work,s.polling,s.io,gs_polling::poll)); }
                }
            }
        }
    }
    let cleaned = gs_mutation_workspace::leave(w,gs_engine_runtime::broker,frame); remember(h,status,cleaned);
    return if status != 0 { status } else { cleaned };
}
fn has_non_column_operand(plan: const gs_relational::View&, compiled: const gs_mutation_compile::Prepared&) -> bool {
    for i in compiled.expressions.count {
        let expr = plan.expressions[compiled.expressions.start + i];
        for j in expr.inputs.count {
            let op_id = plan.ids[expr.inputs.start + j];
            if plan.operands[op_id].kind != gs_relational::COLUMN_INPUT { return true; }
        }
    }
    return false;
}
fn copy_bytes_metered(dst: u8[:], src: const u8[:], meter: gs_work::Meter&, polling: gs_polling::Native&) {
    let step: i64 = if meter.interval > 0 && meter.interval < 256 { meter.interval as i64 } else { 256 };
    var offset: i64 = 0;
    while offset < dst.len {
        let chunk = min(dst.len - offset, step);
        if meter.remaining < chunk as u64 {
            if meter.remaining > 0 {
                let tail = meter.remaining as i64;
                if !gs_work::spend(meter,polling,meter.remaining,gs_polling::poll) { return; }
                dst[offset..offset + tail].move_from(src[offset..offset + tail]);
            }
            gs_work::spend(meter,polling,1,gs_polling::poll);
            return;
        }
        if !gs_work::spend(meter,polling,chunk as u64,gs_polling::poll) { return; }
        dst[offset..offset + chunk].move_from(src[offset..offset + chunk]);
        offset += chunk;
    }
}
fn execute_with_options(h: gs_statement_pool::Handle, options: Options) -> Result {
    let i = gs_engine_query::statement_index(h);
    if i < 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    let s .= gs_engine_runtime::statements.contexts[i]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if (s.state != gs_statement_pool::PREPARED && s.state != gs_statement_pool::READY) || s.cursor.pool != 0 || s.spill.pool != 0 || gs_statement_pool::mutation_children(s) ||
       s.mutation.pool == 0 || c.native.cursors != 0 || !gs_pager::valid(gs_engine_runtime::pager,c.database) ||
       !gs_engine_runtime::pager.databases[c.database].statement || options.depth_limit < 1 || options.depth_limit > 32 {
        return Result { diagnostic: gs_query_execute::Diagnostic { status: if c.native.cursors != 0 { gs_memory::BUSY } else { gs_memory::MISUSE } } };
    }
    var status = gs_engine_query::generations(i);
    if status == 0 { status = gs_bindings::freeze_metered(gs_engine_runtime::bindings,gs_engine_runtime::broker,s.bindings,s.work,s.polling,gs_polling::poll); }
    if status == 0 {
        s.execution_options = options.query; s.source_options = options.source; s.host_policy = options.policy;
        var utc: i64 = 0; var native_error = gs_native::Error {}; let captured = gs_native::utc_clock(utc,native_error);
        if captured != 0 { s.diagnostic.query = gs_query_execute::Diagnostic { status: gs_polling::IO, native_status: captured, error: native_error }; status = s.diagnostic.query.status; }
        else { status = gs_builtin::capture_statement_clock(s.clock,utc); }
    }
    if status == 0 {
        let allocated = gs_temporary::allocate_run(gs_engine_runtime::runs,gs_engine_runtime::run_accounting,gs_engine_runtime::broker,h.owner);
        s.spill = allocated.handle; status = allocated.status;
    }
    if status != 0 { remember(h,status); s.state = gs_statement_pool::ERROR; return close(h); }
    var top_compiled = gs_mutation_compile::Prepared {};
    var top_storage = gs_mutation_store::empty(gs_engine_runtime::mutations);
    status = gs_mutation_store::view(gs_engine_runtime::mutations,gs_engine_runtime::broker,s.mutation,top_compiled,top_storage);
    if status == 0 { status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,gs_engine_runtime::current_plan); }
    if status != 0 { remember(h,status); s.state = gs_statement_pool::ERROR; return close(h); }
    s.state = gs_statement_pool::READY;
    let original = gs_catalog::view(c.cache); var counts: i64[10] = [0;10]; var charge = 262144 as u64 + original.bytes.len as u64 * 130;
    var has_statistics = false;
    var has_triggers = false;
    for entry in original.entries { if entry.kind == gs_catalog::TRIGGER { has_triggers = true; break; } }
    // Plain INSERT VALUES, or single-table UPDATE/DELETE without triggers,
    // subqueries, foreign-key child references, or other scanned tables, never
    // visits another table's TableSchema/Prepared entry; FK checks read final_schema.
    let target_table = top_compiled.table;
    var single_target = !has_triggers && !has_non_column_operand(gs_engine_runtime::current_plan,top_compiled);
    if single_target {
        if top_compiled.kind == gs_mutation_compile::INSERT {
            single_target = top_compiled.source_query < 0;
        } else if top_compiled.kind == gs_mutation_compile::UPDATE || top_compiled.kind == gs_mutation_compile::DELETE {
            for node in gs_engine_runtime::current_plan.nodes {
                if node.kind == gs_relational::PROVIDER { single_target = false; break; }
                if node.kind == gs_relational::SCAN && gs_engine_runtime::current_plan.sources[node.spec].object_id != target_table {
                    single_target = false; break;
                }
            }
            if single_target {
                for entry in original.entries {
                    if entry.kind != gs_catalog::CONSTRAINT_OBJECT { continue; }
                    let bytes = original.bytes[entry.offset..entry.offset + entry.length];
                    let record = gs_query_catalog::record_view(bytes,s.work,s.polling,gs_polling::poll);
                    if record.status != 0 { single_target = false; break; }
                    if gs_page::read_u16(gs_catalog::data(bytes,record,120),0) == gs_mutation_schema::FOREIGN_KEY {
                        let definition = gs_catalog::data(bytes,record,123);
                        if gs_page::read_u64(definition,0) == target_table { single_target = false; break; }
                    }
                }
            }
        } else { single_target = false; }
    }
    for entry in original.entries {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { status = s.work.status; break; }
        if entry.kind == gs_catalog::TABLE {
            if single_target && entry.id != target_table { continue; }
            let need = gs_table_schema::requirements(original,entry.id,s.work,s.polling,gs_polling::poll);
            if need.status != 0 { status = need.status; break; }
            counts[0] += 1; counts[1] += need.columns; counts[2] += need.layouts; counts[3] += need.columns * need.layouts; counts[4] += need.virtuals;
            charge += need.bytes * 2 + 262144 + need.columns as u64 * 768;
            let bytes = gs_catalog::lookup_id(original,entry.id); let record = gs_query_catalog::record_view(bytes,s.work,s.polling,gs_polling::poll);
            if record.status != 0 { status = record.status; break; }
            let encoded = gs_catalog::data(bytes,record,103); var columns = gs_catalog::list(encoded,1024);
            for column in columns.count {
                let span = gs_catalog::next(encoded,columns); if columns.status != 0 { status = columns.status; break; }
                let decoded = gs_catalog::decode_column_metered(encoded[span.offset..span.offset + span.length],s.work,s.polling,gs_polling::poll);
                if decoded.status != 0 { status = decoded.status; break; }
                if !decoded.dropped && decoded.generated != 0 { counts[5] += 1; }
            }
        } else if entry.kind == gs_catalog::STATISTICS { has_statistics = true; }
        else if entry.kind == gs_catalog::INDEX { counts[6] += 1; charge += 8192; }
        else if entry.kind == gs_catalog::CONSTRAINT_OBJECT {
            counts[7] += 1; charge += 512;
            let bytes = original.bytes[entry.offset..entry.offset + entry.length];
            let record = gs_query_catalog::record_view(bytes,s.work,s.polling,gs_polling::poll);
            if record.status != 0 { status = record.status; break; }
            if gs_page::read_u16(gs_catalog::data(bytes,record,120),0) == gs_mutation_schema::FOREIGN_KEY {
                let definition = gs_catalog::data(bytes,record,123);
                if definition[definition.len - 2] == gs_mutation_constraints::IMMEDIATE { counts[7] += 1; charge += 512; }
            }
        }
        else if entry.kind == gs_catalog::TRIGGER {
            counts[8] += 1; charge += 1024;
            let bytes = original.bytes[entry.offset..entry.offset + entry.length];
            let record = gs_query_catalog::record_view(bytes,s.work,s.polling,gs_polling::poll);
            if record.status != 0 { status = record.status; break; }
            let count,counted = body_count(h,gs_catalog::data(bytes,record,4));
            if counted != 0 { status = counted; break; }
            if count > gs_memory::MAX_LIMIT as i64 - counts[9] { status = gs_memory::LIMIT; break; }
            counts[9] += count;
        }
    }
    charge += gs_parser::array_storage(original.entries.len,gs_catalog::Entry {}) +
        (options.depth_limit as u64 * 512) + counts[0] as u64 * 2048;
    let change_count = if has_statistics { counts[0] } else { 0 };
    if change_count > 0 { charge += gs_parser::array_storage(change_count,0 as u64); }
    let body_bytes = gs_parser::array_storage(counts[9],Body {});
    if body_bytes > gs_memory::MAX_LIMIT - charge { status = gs_memory::LIMIT; }
    else { charge += body_bytes; }
    var lease = gs_host::Lease {};
    if status == 0 { status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,charge,lease).status; }
    if status == 0 {
        {
            var entries_copy = gs_schema_verify::filled_metered(original.entries.len,gs_catalog::Entry {},s.work,s.polling,gs_polling::poll);
            var bytes_copy = gs_schema_verify::filled_metered(original.bytes.len,0 as u8,s.work,s.polling,gs_polling::poll);
            for j in entries_copy.len { entries_copy[j] = original.entries[j]; }
            copy_bytes_metered(bytes_copy,original.bytes,s.work,s.polling);
            let schema = gs_catalog::View { entries: entries_copy, bytes: bytes_copy };
            var bindings = gs_schema_verify::filled_metered(counts[1],gs_schema_compile::Binding {},s.work,s.polling,gs_polling::poll);
            var defaults = gs_schema_verify::filled_metered(counts[1],gs_value::Value {},s.work,s.polling,gs_polling::poll);
            var columns = gs_schema_verify::filled_metered(counts[1],gs_table_schema::Column {},s.work,s.polling,gs_polling::poll);
            var layouts = gs_schema_verify::filled_metered(counts[2],gs_table_schema::Physical {},s.work,s.polling,gs_polling::poll);
            var ordinals = gs_schema_verify::filled_metered(counts[3],0 as i64,s.work,s.polling,gs_polling::poll);
            var targets = gs_schema_verify::filled_metered(counts[4],gs_generated_row::Target {},s.work,s.polling,gs_polling::poll);
            var order = gs_schema_verify::filled_metered(counts[4],0 as i64,s.work,s.polling,gs_polling::poll);
            var generated = gs_schema_verify::filled_metered(counts[5],gs_generated_row::Target {},s.work,s.polling,gs_polling::poll);
            var generated_order = gs_schema_verify::filled_metered(counts[5],0 as i64,s.work,s.polling,gs_polling::poll);
            var indexes = gs_schema_verify::filled_metered(counts[6],gs_mutation_schema::Index {},s.work,s.polling,gs_polling::poll);
            var constraints = gs_schema_verify::filled_metered(counts[7],gs_mutation_schema::Constraint {},s.work,s.polling,gs_polling::poll);
            var triggers = gs_schema_verify::filled_metered(counts[8],gs_mutation_schema::Trigger {},s.work,s.polling,gs_polling::poll);
            var transition_bindings = gs_schema_verify::filled_metered(counts[1] * 2,gs_schema_compile::Binding {},s.work,s.polling,gs_polling::poll);
            var frames = gs_schema_verify::filled_metered(options.depth_limit,gs_mutation_actions::Frame {},s.work,s.polling,gs_polling::poll);
            var proposed = gs_schema_verify::filled_metered(options.depth_limit,gs_query_rows::Handle {},s.work,s.polling,gs_polling::poll);
            var statistics_changes = gs_schema_verify::filled_metered(change_count,0 as u64,s.work,s.polling,gs_polling::poll);
            var tables: gs_table_schema::Descriptor[>..] = []; var physical: gs_mutation_schema::Prepared[>..] = [];
            var bodies: Body[..] = [..counts[9]];
            var positions: i64[8] = [0;8];
            if s.work.status != 0 { status = s.work.status; }
            if status == 0 { status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io); }
            for entry in schema.entries {
                if status != 0 { break; } if entry.kind != gs_catalog::TABLE { continue; }
                if single_target && entry.id != target_table { continue; }
                let need = gs_table_schema::requirements(schema,entry.id,s.work,s.polling,gs_polling::poll);
                if need.status != 0 { status = need.status; break; }
                let b = positions[0]; let l = positions[1]; let o = positions[2]; let v = positions[3];
                tables.push(gs_table_schema::Descriptor { object: entry.id, db: c.database, epoch: s.schema_epoch, owner: h.owner,
                    tree: gs_btree::Tree {}, storage: gs_table_schema::Storage {
                        bindings: bindings[b..b + need.columns], defaults: defaults[b..b + need.columns], columns: columns[b..b + need.columns],
                        layouts: layouts[l..l + need.layouts], ordinals: ordinals[o..o + need.columns * need.layouts],
                        targets: targets[v..v + need.virtuals], order: order[v..v + need.virtuals] }, catalog: schema });
                let ti = tables.len - 1;
                let populated = gs_table_schema::populate_metered(schema,tables[ti],defaults[b..b + need.columns],columns[b..b + need.columns],
                    gs_engine_runtime::pager,gs_engine_runtime::broker,lease,gs_engine_runtime::programs,gs_engine_runtime::program_accounting,
                    s.work,s.polling,gs_polling::poll); status = remember(h,populated.status,populated.cleanup_status,populated.subcode,tables[ti].object);
                positions[0] += need.columns; positions[1] += need.layouts; positions[2] += need.columns * need.layouts; positions[3] += need.virtuals;
                if status != 0 { break; }
                let mutation_need = gs_mutation_schema::requirements(schema,tables[ti],s.work,s.polling,gs_polling::poll);
                status = mutation_need.status; if status != 0 { break; }
                let g = positions[4]; let ix = positions[5]; let cn = positions[6]; let tr = positions[7];
                physical.push(gs_mutation_schema::Prepared { storage: gs_mutation_schema::Storage {
                    generated: generated[g..g + mutation_need.generated], order: generated_order[g..g + mutation_need.generated],
                    indexes: indexes[ix..ix + mutation_need.indexes], constraints: constraints[cn..cn + mutation_need.constraints],
                    triggers: triggers[tr..tr + mutation_need.triggers] } });
                let prepared = gs_mutation_schema::prepare_metered(schema,tables[ti],physical[physical.len - 1],transition_bindings[b * 2..(b + need.columns) * 2],
                    gs_engine_runtime::programs,gs_engine_runtime::program_accounting,gs_engine_runtime::broker,lease,s.work,s.polling,gs_polling::poll);
                status = remember(h,prepared.status,prepared.cleanup_status,prepared.subcode,prepared.object,prepared.constraint,prepared.row);
                positions[4] += mutation_need.generated; positions[5] += mutation_need.indexes; positions[6] += mutation_need.constraints; positions[7] += mutation_need.triggers;
            }
            s.io = gs_pager::operation(gs_engine_runtime::pager,c.database).io;
            if status == 0 { status = compile_bodies(h,schema,bodies); }
            var version_lease = gs_host::Lease {};
            if status == 0 { status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::QUERY,
                gs_parser::array_storage(16,gs_mutation_apply::Version {}),version_lease).status; }
            if status == 0 {
                var scratch_accounting = gs_mutation_workspace::Accounting {};
                var version_entries: gs_mutation_apply::Version[>..] = [];
                if !gs_work::spend(s.work,s.polling,16,gs_polling::poll) { status = s.work.status; }
                if status == 0 { for i in 16 { version_entries.push(gs_mutation_apply::Version {}); } }
                // Recursive holder read-back is bounded by Execution itself.
                // Keep that metadata lifetime outside every workspace chunk.
                var x = Execution { statement: h, schema: schema, tables: tables, physical: physical, bodies: bodies,
                    statistics_changes: statistics_changes,
                    versions: gs_mutation_apply::Versions { entries: version_entries },
                    stack: gs_mutation_actions::Stack { frames: frames, action_limit: options.action_limit, depth_limit: options.depth_limit },
                    proposed: proposed, invocation: 0, options: options };
                {
                    var scratch_workspace = gs_mutation_workspace::Workspace {};
                    status = gs_mutation_workspace::init(scratch_workspace,scratch_accounting,gs_engine_runtime::broker,h.owner);
                    if status == 0 {
                        status = run_plan(x,s.plan,s.mutation,gs_relational::Span {},s.mutation_snapshot,true,
                            version_entries,version_lease,scratch_workspace,scratch_accounting);
                    }
                    remember(h,status);
                    if s.cursor.pool != 0 { let ended = end_scalar(x); if status == 0 { status = ended.diagnostic.status; } }
                    if status == 0 {
                        var values: gs_value::Value[32] = [gs_value::Value {};32];
                        var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32]; var decoded: u8[32768] = [0;32768];
                        status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io);
                        if status == 0 {
                            let final_schema = gs_catalog::view(c.cache);
                            let validated = gs_mutation_constraints::validate_journal_metered(final_schema,c.database,x.journal,
                                gs_engine_runtime::pager,gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,
                                gs_engine_runtime::runs.runs[s.spill.index],c.quota,gs_engine_runtime::rows,
                                values,terms,decoded,s.work,s.polling,s.io,gs_polling::poll);
                            if validated.temporary.status != 0 { temporary(h,validated.temporary); }
                            status = remember(h,validated.status,validated.cleanup_status,validated.subcode,validated.object,validated.constraint,validated.row);
                        }
                    }
                    if status == 0 && x.statistics_changes.len != 0 { status = persist_statistics_changes(x); }
                    if x.journal.runtime != 0 {
                        let closed = gs_query_rows::close(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,
                            gs_engine_runtime::runs.runs[s.spill.index],c.quota,gs_engine_runtime::rows,x.journal,
                            s.work,s.polling,s.io,gs_polling::poll);
                        remember(h,status); temporary(h,closed); if status == 0 { status = closed.status; }
                    }
                    let retired = gs_mutation_workspace::retire(scratch_workspace,scratch_accounting,gs_engine_runtime::broker);
                    remember(h,status,retired); if status == 0 { status = retired; }
                }
                let scratch_cleaned = gs_mutation_workspace::finish_after_scope(scratch_accounting,gs_engine_runtime::broker);
                remember(h,status,scratch_cleaned); if status == 0 { status = scratch_cleaned; }
                let cleaned = gs_host::release(gs_engine_runtime::broker,version_lease); remember(h,status,cleaned); if status == 0 { status = cleaned; }
            }
            remember(h,status);
            for j in bodies.len {
                if bodies[j].mutation.pool != 0 { cleanup(h,gs_mutation_store::release(gs_engine_runtime::mutations,gs_engine_runtime::broker,bodies[j].mutation)); }
                if bodies[j].plan.store != 0 { cleanup(h,gs_plan_store::release(gs_engine_runtime::plans,gs_engine_runtime::broker,bodies[j].plan)); }
            }
            for j in physical.len { cleanup(h,gs_mutation_schema::release(physical[j],gs_engine_runtime::programs,gs_engine_runtime::broker)); }
            for j in tables.len { cleanup(h,gs_table_schema::release(tables[j],gs_engine_runtime::programs,gs_engine_runtime::broker)); }
        }
        let cleaned = gs_host::release(gs_engine_runtime::broker,lease); remember(h,status,cleaned); if status == 0 { status = cleaned; }
    }
    remember(h,status);
    gs_statement_metrics::drain_work(s.metrics,s.work);
    if s.diagnostic.query.status != 0 { s.state = gs_statement_pool::ERROR; return close(h); }
    s.affected_rows = s.mutation_snapshot.affected; s.state = gs_statement_pool::READY;
    return Result {};
}
// The caller invokes activation ONLY after its statement/autocommit succeeds.
// RETURNING is never counted as a reader while its own commit is in progress.
fn activate(h: gs_statement_pool::Handle) -> Result {
    let i = gs_engine_query::statement_index(h);
    if i < 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    let s .= gs_engine_runtime::statements.contexts[i]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if s.state != gs_statement_pool::READY || s.returning_active || s.mutation_snapshot.phase != gs_mutation_rows::COMPLETE ||
       gs_engine_runtime::pager.databases[c.database].statement || s.cursor.pool != 0 {
        return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } };
    }
    if s.mutation_snapshot.returning.runtime == 0 { s.state = gs_statement_pool::DONE; return close(h); }
    if c.native.cursors == 18446744073709551615 { remember(h,gs_memory::LIMIT); s.state = gs_statement_pool::ERROR; return close(h); }
    c.native.cursors += 1; s.read_counted = true; s.returning_active = true; s.returning_next = 0; return Result {};
}
fn pull(h: gs_statement_pool::Handle) -> Result {
    let i = gs_engine_query::statement_index(h);
    if i < 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    let s .= gs_engine_runtime::statements.contexts[i]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if !s.returning_active || !s.read_counted || (s.state != gs_statement_pool::READY && s.state != gs_statement_pool::ROW) || s.spill.pool == 0 {
        return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } };
    }
    var status = gs_statement_pool::clear_output(gs_engine_runtime::statements,gs_engine_runtime::broker,h);
    var compiled = gs_mutation_compile::Prepared {}; var storage = gs_mutation_store::empty(gs_engine_runtime::mutations);
    if status == 0 { status = gs_mutation_store::view(gs_engine_runtime::mutations,gs_engine_runtime::broker,s.mutation,compiled,storage); }
    if status == 0 { status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,gs_engine_runtime::current_plan); }
    let plan = gs_engine_runtime::current_plan;
    if status == 0 {
        let row = gs_query_rows::read(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::runs.runs[s.spill.index],
            gs_engine_runtime::rows,s.mutation_snapshot.returning,s.returning_next,s.work,s.polling,s.io,gs_polling::poll);
        status = row.status;
        if status == 0 && row.end { s.state = gs_statement_pool::DONE; return close(h); }
        if status == 0 { status = gs_statement_pool::admit_output_metered(gs_engine_runtime::statements,gs_engine_runtime::statement_accounting,
            gs_engine_runtime::broker,h,compiled.outputs,row.bytes.len,s.work,s.polling,gs_polling::poll); }
        if status == 0 {
            let output = gs_vector_pool::items(s.bytes);
            for j in row.bytes.len { if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { status = s.work.status; break; } output[j] = row.bytes[j]; }
            let directory = gs_value::validate_directory_metered(output,s.work,s.polling,gs_polling::poll);
            if status == 0 { status = directory.status; }
            if status == 0 && directory.fields != compiled.outputs { status = gs_catalog::CORRUPT; }
            for j in compiled.outputs {
                if status != 0 { break; } let field = storage.outputs[j];
                let descriptor = if field.column >= 0 { storage.columns[field.column].descriptor }
                    else { plan.expressions[compiled.expressions.start + field.request].descriptor };
                let value = gs_value::decode_field_metered(output,directory,j,descriptor,s.work,s.polling,gs_polling::poll);
                status = value.status; if status == 0 { gs_vector_pool::push_reserved(s.values,value.value); }
            }
        }
    }
    if status != 0 { gs_statement_pool::output_failure(gs_engine_runtime::statements,gs_engine_runtime::broker,h,status); return close(h); }
    gs_statement_metrics::drain_work(s.metrics,s.work);
    s.returning_next += 1; s.output_admitted = false; s.state = gs_statement_pool::ROW; return Result {};
}
fn close(h: gs_statement_pool::Handle) -> Result {
    let i = gs_engine_query::statement_index(h,true);
    if i < 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    let s .= gs_engine_runtime::statements.contexts[i]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    cleanup(h,gs_statement_pool::clear_output(gs_engine_runtime::statements,gs_engine_runtime::broker,h));
    let internal = gs_engine_query::close(h,true); s.diagnostic.query = internal.diagnostic;
    if s.cursor.pool != 0 { return Result { diagnostic: s.diagnostic.query }; }
    let invocation = s.mutation_snapshot.identity.invocation; var pending = false;
    if invocation != 0 && s.spill.pool != 0 {
        let ri = s.spill.index;
        // Pools, not stack-local copies, are authoritative after failed cleanup.
        for j in gs_engine_runtime::sorts.entries.len {
            let entry = gs_engine_runtime::sorts.entries[j];
            if entry.active && entry.invocation == invocation && gs_memory::same(entry.owner,h.owner) {
                var handle = gs_query_sort::Handle { gs_engine_runtime::sorts.runtime,invocation,j,entry.generation };
                let closed = gs_query_sort::close(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,
                    gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,gs_engine_runtime::sorts,handle,s.work,s.polling,s.io,gs_polling::poll);
                temporary(h,closed); if handle.runtime != 0 { pending = true; }
            }
        }
        if !pending {
            for j in gs_engine_runtime::rows.stores.len {
                let store = gs_engine_runtime::rows.stores[j];
                if store.active && store.invocation == invocation && gs_memory::same(store.owner,h.owner) {
                    var handle = gs_query_rows::Handle { gs_engine_runtime::rows.runtime,invocation,j,store.generation };
                    let closed = gs_query_rows::close(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,
                        gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,handle,s.work,s.polling,s.io,gs_polling::poll);
                    temporary(h,closed); if handle.runtime != 0 { pending = true; }
                }
            }
        }
    }
    gs_statement_metrics::drain_work(s.metrics,s.work);
    if !pending {
        s.mutation_snapshot = gs_mutation_rows::Snapshot {}; s.returning_active = false; s.returning_next = 0;
        let closed = gs_engine_query::close(h); return Result { diagnostic: closed.diagnostic, done: closed.done };
    }
    return Result { diagnostic: s.diagnostic.query };
}
fn release(h: gs_statement_pool::Handle) -> Result {
    var result = close(h); let i = gs_engine_query::statement_index(h,true); if i < 0 { return result; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if gs_statement_pool::mutation_children(s) || s.cursor.pool != 0 || s.spill.pool != 0 { return result; }
    if s.mutation.pool != 0 { cleanup(h,gs_mutation_store::release(gs_engine_runtime::mutations,gs_engine_runtime::broker,s.mutation)); }
    let released = gs_engine_query::release(h); result.diagnostic = released.diagnostic; return result;
}
fn storage_enter(x: Execution&) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[x.statement.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    return gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io);
}
fn storage_leave(x: Execution&) {
    let s .= gs_engine_runtime::statements.contexts[x.statement.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    s.io = gs_pager::operation(gs_engine_runtime::pager,c.database).io;
}
fn registers(prepared: const gs_mutation_schema::Prepared&, table: const gs_table_schema::Descriptor&) -> i64 {
    var count = gs_engine_ddl::registers(prepared,table,gs_engine_runtime::programs,gs_engine_runtime::broker);
    if count < 0 { return count; }
    for i in prepared.triggers {
        let handle = prepared.storage.triggers[i].when; if handle.pool == 0 { continue; }
        let at = gs_schema_program::index(gs_engine_runtime::programs,gs_engine_runtime::broker,handle); if at < 0 { return -1; }
        count = max(count,gs_engine_runtime::programs.contexts[at].program.register_types.len);
    }
    return count;
}
fn execute(h: gs_statement_pool::Handle) -> Result {
    let i = gs_engine_query::statement_index(h);
    if i < 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    let s .= gs_engine_runtime::statements.contexts[i];
    return execute_with_options(h,Options { query: s.execution_options, source: s.source_options, policy: s.host_policy });
}
fn grow_lease(lease: gs_host::Lease&, bytes: u64) -> gs_host::Result {
    if bytes <= lease.capacity { return gs_host::Result {}; }
    var admitted = gs_memory::reserve(gs_engine_runtime::broker,lease.owner,lease.category,bytes - lease.capacity,bytes - lease.capacity);
    if admitted.status != 0 { return gs_host::Result { status: admitted.status }; }
    let status = gs_memory::commit(gs_engine_runtime::broker,admitted.handle);
    if status != 0 { return gs_host::Result { status: status, cleanup_status: gs_memory::release_reservation(gs_engine_runtime::broker,admitted.handle) }; }
    lease.capacity = bytes; return gs_host::Result {};
}

fn fill_trigger_row(x: Execution&, plan: const gs_relational::View&, body: Body, parent: i64,
    old: const gs_value::Value[:], new: const gs_value::Value[:], destination: gs_value::Value[:]) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[x.statement.index];
    for i in destination.len {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
        let field = plan.fields[plan.ids[body.outer.start + i]];
        let qualifier = plan.bytes[field.qualifier.start..field.qualifier.start + field.qualifier.count];
        let source = if gs_catalog::equal(qualifier,"old") { old } else { new };
        let column = gs_mutation_schema::column(x.tables[parent],field.column_id,s.work,s.polling,gs_polling::poll);
        if column < 0 || column >= source.len { return if s.work.status != 0 { s.work.status } else { gs_catalog::CORRUPT }; }
        destination[i] = source[column];
    }
    return 0;
}
