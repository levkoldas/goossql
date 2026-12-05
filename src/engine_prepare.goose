import .engine_query;
import .engine_mutation;
import .engine_schema_prepare;
import .engine_administration;
import .statement_options;
namespace gs_engine_prepare;

// AST -> owned immutable IR uses the existing frontends, not an execution-time
// parser. https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/LangImpl03.html
// Dispatch is O(1); snapshot/parse/copy work is linear in actual metadata/SQL,
// plus the individual binders' documented name/dependency matching complexity.
const BEGIN: u8 = 1;
const COMMIT: u8 = 2;
const ROLLBACK: u8 = 3;
const SAVEPOINT: u8 = 4;
const ROLLBACK_TO: u8 = 5;
const RELEASE: u8 = 6;
fn error(status: i32) -> gs_binder::Diagnostic { return gs_binder::Diagnostic { status: status }; }
fn control(h: gs_statement_pool::Handle, sql: const u8[:], syntax: gs_parser::Ast&,
    plan: gs_relational::Plan&, lease: gs_host::Lease) -> gs_binder::Diagnostic {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let root = syntax.nodes[syntax.statement];
    let token = syntax.tokens[root.token];
    s.control_kind = if gs_literal::word_metered(sql,token,"begin",s.work,s.polling,gs_polling::poll) { BEGIN }
        else if gs_literal::word_metered(sql,token,"commit",s.work,s.polling,gs_polling::poll) { COMMIT }
        else if gs_literal::word_metered(sql,token,"rollback",s.work,s.polling,gs_polling::poll) {
            if (root.flags & 1) != 0 { ROLLBACK_TO } else { ROLLBACK }
        } else if gs_literal::word_metered(sql,token,"savepoint",s.work,s.polling,gs_polling::poll) { SAVEPOINT }
        else if gs_literal::word_metered(sql,token,"release",s.work,s.polling,gs_polling::poll) { RELEASE } else { 0 };
    if s.work.status != 0 { return error(s.work.status); }
    if s.control_kind == 0 { return error(gs_parser::MISUSE); }
    var name: u8[1024] = [0;1024]; var length: i64 = 0;
    let named = gs_schema_binding::child(syntax,syntax.statement,0);
    if named >= 0 {
        let count,status = gs_schema_binding::name_metered(sql,syntax,named,name,s.work,s.polling,gs_polling::poll);
        if status != 0 { return error(status); } length = count;
    }
    if !gs_host::lease_valid(gs_engine_runtime::broker,lease,gs_parser::storage_bytes(syntax) + gs_parser::array_storage(length,0 as u8) + 4096) {
        return error(gs_memory::LIMIT);
    }
    for i in length {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return error(s.work.status); }
        plan.bytes.push(name[i]);
    }
    plan.schema_epoch = s.schema_epoch; plan.function_epoch = s.function_epoch;
    let candidate = gs_relational::view(plan);
    let installed = gs_plan_store::install_metered(gs_engine_runtime::plans,gs_engine_runtime::broker,h.owner,
        candidate,s.work,s.polling,gs_polling::poll);
    s.plan = installed.handle; s.control_name = gs_relational::Span { start: 0, count: length };
    s.diagnostic.query.secondary = installed.cleanup_status; return error(installed.status);
}
fn owned(h: gs_statement_pool::Handle, sql: const u8[:], options: gs_statement_options::Options,
    lease: gs_host::Lease) -> gs_binder::Diagnostic {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    var configured = options.query;
    configured.join_search.memory_bytes = options.execution.memory_bytes as u64;
    configured.scalar.hash_key0 = gs_engine_runtime::runtime.key0; configured.scalar.hash_key1 = gs_engine_runtime::runtime.key1;
    configured.schema_epoch = c.session.schema_epoch;
    var syntax = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {}; var scalar = gs_binder::Plan {};
    var plan = gs_relational::Plan {}; var hosts = gs_query_catalog::Hosts {};
    let parsed = gs_schema_binding::parse_metered(sql,syntax,configured,gs_engine_runtime::broker,lease,s.work,s.polling,gs_polling::poll);
    if parsed.status != 0 { return parsed; }
    s.kind = syntax.nodes[syntax.statement].kind;
    let ready = gs_engine_query::ensure_hosts(s.connection); if ready != 0 { return error(ready); }
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
    if hi < 0 { return error(gs_memory::MISUSE); }
    configured.function_epoch = gs_engine_runtime::hosts.contexts[hi].epoch;
    s.schema_epoch = configured.schema_epoch; s.function_epoch = configured.function_epoch;
    if s.kind == gs_parser::TRANSACTION { return control(h,sql,syntax,plan,lease); }
    if !c.cache.valid || c.session.visibility_dirty { return error(gs_memory::BUSY); }
    let needs_hosts = s.kind == gs_parser::QUERY || s.kind == gs_parser::INSERT || s.kind == gs_parser::UPDATE ||
        s.kind == gs_parser::DELETE || s.kind == gs_parser::EXPLAIN || s.kind == gs_parser::CREATE_VIEW || s.kind == gs_parser::CREATE_TRIGGER;
    var maximum: u64 = 0; var empty: u8[0] = [];
    if needs_hosts {
        for entry in gs_engine_runtime::hosts.contexts[hi].entries {
            if !entry.active { continue; }
            if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return error(s.work.status); }
            let described = gs_host::describe(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,
                gs_host::Id { gs_engine_runtime::hosts.contexts[hi].identity,entry.object },empty,lease);
            if described.status != 0 && described.status != gs_memory::LIMIT { return error(described.status); }
            if described.status != 0 && described.required_bytes == 0 { return error(described.status); }
            maximum = max(maximum,described.required_bytes);
        }
    }
    let alignment = gs_ffi::native_alignment() as u64;
    if maximum > gs_memory::MAX_LIMIT - alignment { return error(gs_memory::LIMIT); }
    let scratch_bytes = if maximum == 0 { 0 as u64 } else { maximum + alignment - 1 };
    let scratch_charge = gs_parser::array_storage(scratch_bytes as i64,0 as u8);
    let parser_charge = gs_parser::storage_bytes(syntax);
    if scratch_charge > lease.capacity || parser_charge > lease.capacity - scratch_charge { return error(gs_memory::LIMIT); }
    var scratch = gs_schema_verify::filled_metered(scratch_bytes as i64,0 as u8,s.work,s.polling,gs_polling::poll);
    if s.work.status != 0 { return error(s.work.status); }
    var destination = lease; destination.capacity -= scratch_charge + parser_charge;
    if needs_hosts {
        for entry in gs_engine_runtime::hosts.contexts[hi].entries {
            if !entry.active { continue; }
            let appended = gs_query_catalog::append_host(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,
                gs_host::Id { gs_engine_runtime::hosts.contexts[hi].identity,entry.object },gs_host::align_buffer(scratch),lease,
                destination,hosts,s.work,s.polling,gs_polling::poll);
            if appended != 0 { return error(appended); }
        }
    }
    if hosts.charged > lease.capacity - scratch_charge { return error(gs_memory::LIMIT); }
    var compilation = lease; compilation.capacity -= scratch_charge + hosts.charged;
    if s.kind == gs_parser::QUERY {
        return gs_engine_query::prepare_parsed(h,sql,hosts,syntax,workspace,scalar,plan,compilation,configured);
    }
    if s.kind == gs_parser::INSERT || s.kind == gs_parser::UPDATE || s.kind == gs_parser::DELETE {
        return gs_engine_mutation::prepare_parsed(h,sql,hosts,syntax,workspace,scalar,plan,compilation,configured);
    }
    if s.kind == gs_parser::ANALYZE || s.kind == gs_parser::EXPLAIN {
        return gs_engine_administration::prepare_parsed(h,sql,hosts,syntax,workspace,scalar,plan,compilation,configured);
    }
    if s.kind == gs_parser::CREATE_TABLE || s.kind == gs_parser::CREATE_INDEX || s.kind == gs_parser::CREATE_VIEW ||
       s.kind == gs_parser::CREATE_TRIGGER || s.kind == gs_parser::ALTER || s.kind == gs_parser::DROP {
        return gs_engine_schema_prepare::prepare_parsed(h,sql,hosts,syntax,compilation,configured);
    }
    return error(gs_parser::MISUSE);
}
fn compile(h: gs_statement_pool::Handle, sql: const u8[:], options: gs_statement_options::Options) -> gs_binder::Diagnostic {
    let i = gs_engine_query::statement_index(h); if i < 0 { return error(gs_memory::MISUSE); }
    let s .= gs_engine_runtime::statements.contexts[i];
    if options.compilation_bytes > gs_memory::MAX_LIMIT { return error(gs_memory::MISUSE); }
    var lease = gs_host::Lease {};
    let admitted = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,options.compilation_bytes,lease);
    if admitted.status != 0 { s.diagnostic.required = admitted.required_bytes; return error(admitted.status); }
    var result = owned(h,sql,options,lease);
    let released = gs_host::release(gs_engine_runtime::broker,lease);
    if result.status == 0 { result.status = released; } else if s.diagnostic.query.secondary == 0 { s.diagnostic.query.secondary = released; }
    s.diagnostic.binder = result; return result;
}
