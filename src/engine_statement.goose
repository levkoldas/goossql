import .engine_connection;
import .engine_query;
import .engine_prepare;
import .engine_execution;
import .engine_observation;
namespace gs_engine_statement;

// Public tokens and private generations are independent. A token with context
// -1 owns only its final directory cleanup; it never denotes a usable statement.
// Lookup/release reuse Runtime's expected O(1) directory and typed pool caches.
struct Result { status: i32 = 0, cleanup_status: i32 = 0, handle: gs_runtime::Handle = gs_runtime::Handle {} }
struct Count { status: i32 = 0, count: u64 = 0 }
struct Metadata { status: i32 = 0, descriptor: gs_value::Type = gs_value::Type {}, name: const u8[:] = "", nullable: bool = true }
fn pool_handle(index: i64) -> gs_statement_pool::Handle {
    let slot .= gs_engine_runtime::statements.slots[index];
    return gs_statement_pool::Handle { gs_engine_runtime::statements.identity,index,slot.generation,slot.owner };
}
var cached_stmt_token: i64 = -1;
var cached_stmt_index: i64 = -1;
fn context_index_checked(handle: gs_runtime::Handle, cleanup: bool = false) -> i64 {
    let ct = cached_stmt_token; let ci0 = cached_stmt_index;
    if handle.runtime_id != 0 && handle.object_id != 0 &&
       gs_engine_runtime::runtime.identity == handle.runtime_id && !gs_engine_runtime::runtime.closed &&
       gs_engine_runtime::statements.ready && !gs_engine_runtime::statements.closed &&
       gs_engine_runtime::connections.ready && !gs_engine_runtime::connections.closed &&
       ct >= 0 && ct < gs_engine_runtime::runtime.slots.len &&
       ci0 >= 0 && ci0 < gs_engine_runtime::statements.slots.len {
        let rslot .= gs_engine_runtime::runtime.slots[ct];
        if rslot.token == handle.object_id && rslot.kind == gs_runtime::STATEMENT && rslot.context == ci0 {
            let pslot .= gs_engine_runtime::statements.slots[ci0];
            if pslot.active && pslot.generation == rslot.pool_generation &&
               gs_memory::same(pslot.owner,rslot.owner) {
                let s .= gs_engine_runtime::statements.contexts[ci0];
                if gs_engine_connection::same_public(s.public_handle,handle) &&
                   (cleanup || !s.retiring) && s.connection.index >= 0 &&
                   s.connection.index < gs_engine_runtime::connections.slots.len {
                    let cslot .= gs_engine_runtime::connections.slots[s.connection.index];
                    if cslot.active && cslot.generation == s.connection.generation &&
                       gs_memory::same(cslot.owner,s.connection.owner) {
                        let cc .= gs_engine_runtime::connections.contexts[s.connection.index];
                        if (cleanup || !cc.retiring) && rslot.connection_token == cc.public_handle.object_id &&
                           cc.public_handle.runtime_id == handle.runtime_id {
                            return ci0;
                        }
                    }
                }
            }
        }
    }
    let token = gs_runtime::statement_index(gs_engine_runtime::runtime,handle); if token < 0 { return -1; }
    let slot .= gs_engine_runtime::runtime.slots[token]; let index = slot.context;
    if index < 0 || index >= gs_engine_runtime::statements.contexts.len { return -1; }
    let pooled = pool_handle(index);
    if pooled.generation != slot.pool_generation || !gs_memory::same(pooled.owner,slot.owner) ||
       gs_statement_pool::index(gs_engine_runtime::statements,gs_engine_runtime::broker,pooled) != index { return -1; }
    let s .= gs_engine_runtime::statements.contexts[index];
    if !gs_engine_connection::same_public(s.public_handle,handle) || (!cleanup && s.retiring) { return -1; }
    let ci = gs_connection_pool::connection_index(gs_engine_runtime::connections,gs_engine_runtime::broker,s.connection);
    if ci < 0 || (!cleanup && gs_engine_runtime::connections.contexts[ci].retiring) { return -1; }
    let parent = gs_engine_runtime::connections.contexts[ci].public_handle;
    if slot.connection_token != parent.object_id || parent.runtime_id != handle.runtime_id { return -1; }
    cached_stmt_token = token; cached_stmt_index = index;
    return index;
}
fn context_index(handle: gs_runtime::Handle, cleanup: bool = false) -> i64 {
    if gs_engine_connection::check_access() != 0 { return -1; }
    return context_index_checked(handle,cleanup);
}
fn begin_budget(index: i64) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[index];
    if s.budget_ready { return 0; }
    let status = gs_operation::begin(s.work,s.polling,s.io,s.operation);
    if status == 0 { s.budget_ready = true; }
    return status;
}
// The compiler dispatcher calls this before constructing any admitted owners.
fn allocate(connection: gs_runtime::Handle, operation: gs_operation::Options = gs_operation::Options {}) -> Result {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return Result { status: guarded }; }
    if operation.poll_interval < 1 || operation.poll_interval > 1024 { return Result { status: gs_memory::MISUSE }; }
    let ci = gs_engine_connection::context_index(connection); if ci < 0 { return Result { status: gs_memory::MISUSE }; }
    let c .= gs_engine_runtime::connections.contexts[ci];
    if c.retiring || !c.session.initialized || !gs_pager::valid(gs_engine_runtime::pager,c.database) {
        return Result { status: gs_memory::MISUSE };
    }
    let token = gs_runtime::allocate_statement(gs_engine_runtime::runtime,gs_engine_runtime::runtime_accounting,
        gs_engine_runtime::broker,connection,c.session.schema_epoch);
    if token.status != 0 { return Result { status: token.status }; }
    var handle = token.handle;
    let ti = gs_runtime::statement_index(gs_engine_runtime::runtime,handle);
    let owner = gs_engine_connection::pool_handle(ci).owner;
    gs_engine_runtime::runtime.slots[ti].owner = owner;
    let made = gs_statement_pool::allocate(gs_engine_runtime::statements,gs_engine_runtime::statement_accounting,gs_engine_runtime::broker,owner);
    if made.status != 0 {
        let released = gs_runtime::release_statement(gs_engine_runtime::runtime,gs_engine_runtime::broker,handle);
        return Result { status: made.status, cleanup_status: released, handle: handle };
    }
    gs_engine_runtime::runtime.slots[ti].context = made.handle.index;
    gs_engine_runtime::runtime.slots[ti].pool_generation = made.handle.generation;
    let s .= gs_engine_runtime::statements.contexts[made.handle.index];
    s.public_handle = handle; s.connection = gs_engine_connection::pool_handle(ci); s.operation = operation; s.schema_epoch = c.session.schema_epoch;
    let status = begin_budget(made.handle.index);
    if status != 0 {
        let cleaned = finalize(handle);
        return Result { status: status, cleanup_status: cleaned.status, handle: handle };
    }
    return Result { handle: handle };
}
fn inactive(s: const gs_statement_pool::Context&) -> bool {
    return s.state != gs_statement_pool::ROW && !s.write_pending && !gs_statement_pool::mutation_children(s) &&
        !s.read_counted && s.cursor.pool == 0 && s.spill.pool == 0 && s.ddl_spill.run.pool == 0 && s.schemas.pool == 0;
}
fn readiness(index: i64) {
    let s .= gs_engine_runtime::statements.contexts[index];
    if s.state == gs_statement_pool::PREPARED || s.state == gs_statement_pool::READY {
        s.state = if s.bindings.pool == 0 || gs_bindings::ready(gs_engine_runtime::bindings,gs_engine_runtime::broker,s.bindings) {
            gs_statement_pool::READY
        } else { gs_statement_pool::PREPARED };
    }
}
struct BindingTarget { index: i64 = 0, named: bool = false, name: const u8[:] = "" }
fn bind(handle: gs_runtime::Handle, parameter: i64, value: gs_value::Value) -> i32 {
    return bind_target(handle,BindingTarget { index: parameter },value);
}
fn bind_name(handle: gs_runtime::Handle, name: const u8[:], value: gs_value::Value) -> i32 {
    return bind_target(handle,BindingTarget { named: true, name: name },value);
}
fn named_parameter(s: gs_statement_pool::Context&, name: const u8[:]) -> i64, i32 {
    if name.len == 0 { return 0,gs_catalog::NAME; }
    var plan = gs_plan_store::empty(gs_engine_runtime::plans);
    let status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,plan);
    if status != 0 { return 0,status; }
    for i in plan.parameters.len {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return 0,s.work.status; }
        let span = plan.parameters[i].name;
        if gs_catalog::equal_metered(plan.bytes[span.start..span.start + span.count],name,s.work,s.polling,gs_polling::poll) {
            return i + 1,0;
        }
        if s.work.status != 0 { return 0,s.work.status; }
    }
    return 0,gs_catalog::NAME;
}
fn bind_target(handle: gs_runtime::Handle, target: BindingTarget, value: gs_value::Value) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    let i = context_index_checked(handle); if i < 0 { return gs_memory::MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if !inactive(s) { return diagnostic_status(handle,gs_memory::BUSY,gs_error::BIND); }
    if s.bindings.pool == 0 {
        return diagnostic_status(handle,if target.named { gs_catalog::NAME } else { gs_memory::MISUSE },gs_error::BIND);
    }
    let started = begin_budget(i); if started != 0 { return diagnostic_status(handle,started,gs_error::BIND); }
    let observed = gs_engine_observation::begin(pool_handle(i),gs_statement_metrics::EXECUTION);
    if observed.info.status != 0 { return diagnostic_status(handle,observed.info.status,gs_error::BIND,observed.info.cleanup_status); }
    // A reset clears the execution meter. Named lookup must start after
    // admission just like positional binding and report errors in BIND.
    var parameter = target.index; var result = gs_bindings::Result {};
    if target.named { parameter,result.status = named_parameter(s,target.name); }
    if result.status == 0 {
        result = gs_bindings::bind_metered(gs_engine_runtime::bindings,gs_engine_runtime::binding_accounting,
            gs_engine_runtime::broker,s.bindings,parameter,value,s.work,s.polling,gs_polling::poll);
    }
    if result.status == gs_work::LIMIT && s.work.status == gs_work::LIMIT { result.subcode = gs_error::WORK; }
    var info = gs_engine_observation::retain(gs_error::Info { status: result.status, subcode: result.subcode,
        phase: gs_error::BIND, cleanup_status: result.cleanup_status },gs_engine_observation::finish(pool_handle(i),observed));
    info.phase = gs_error::BIND;
    if info.status == 0 { s.diagnostic = gs_statement_pool::Diagnostic {}; readiness(i); }
    else { s.diagnostic.query = gs_query_execute::Diagnostic { status: info.status, subcode: info.subcode, secondary: info.cleanup_status }; }
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,info);
    return if remembered != 0 { remembered } else { info.status };
}
fn clear_bindings(handle: gs_runtime::Handle) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    let i = context_index_checked(handle); if i < 0 { return gs_memory::MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[i]; if !inactive(s) { return diagnostic_status(handle,gs_memory::BUSY,gs_error::BIND); }
    let observed = gs_engine_observation::begin(pool_handle(i),gs_statement_metrics::CLEANUP);
    let status = if s.bindings.pool == 0 { 0 } else { gs_bindings::clear(gs_engine_runtime::bindings,gs_engine_runtime::broker,s.bindings) };
    var info = gs_engine_observation::retain(gs_error::Info { status: status, phase: gs_error::BIND },
        gs_engine_observation::finish(pool_handle(i),observed)); info.phase = gs_error::BIND;
    if info.status == 0 { s.diagnostic = gs_statement_pool::Diagnostic {}; readiness(i); }
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,info);
    return if remembered != 0 { remembered } else { info.status };
}
fn cleanup_status(value: gs_query_execute::Diagnostic) -> i32 { return if value.status != 0 { value.status } else { value.secondary }; }
fn reset_resources(handle: gs_runtime::Handle, snapshot: CleanupSnapshot&) -> gs_error::Info {
    let i = context_index(handle,true); if i < 0 { return gs_error::Info { status: gs_memory::MISUSE, phase: gs_error::CLEANUP }; }
    let s .= gs_engine_runtime::statements.contexts[i];
    s.diagnostic.query = gs_query_execute::Diagnostic {};
    let ended = gs_engine_execution::close_execution(pool_handle(i));
    var info = gs_engine_execution::query(ended,gs_error::CLEANUP);
    if info.status != 0 { info.effect = s.write_effect; return info; }
    let aborted = gs_engine_execution::abort_pending(pool_handle(i),gs_error::Info {});
    if aborted.status != 0 || aborted.cleanup_status != 0 { return aborted; }
    capture_cleanup(i,snapshot);
    let effect = if aborted.effect != gs_recovery::UNCHANGED { aborted.effect } else { s.write_effect };
    let cleared = gs_statement_pool::reset(gs_engine_runtime::statements,gs_engine_runtime::broker,pool_handle(i));
    if cleared == 0 { readiness(i); }
    return gs_error::Info { status: cleared, phase: gs_error::CLEANUP, effect: effect };
}
fn finalize_resources(handle: gs_runtime::Handle&, snapshot: CleanupSnapshot&) -> Result {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return Result { status: guarded }; }
    let ti = gs_runtime::statement_index(gs_engine_runtime::runtime,handle); if ti < 0 { return Result { status: gs_memory::MISUSE }; }
    let slot .= gs_engine_runtime::runtime.slots[ti];
    if slot.context >= 0 {
        let i = context_index_checked(handle,true); if i < 0 { return Result { status: gs_memory::MISUSE }; }
        let s .= gs_engine_runtime::statements.contexts[i];
        if !s.retiring {
            s.diagnostic.query = gs_query_execute::Diagnostic {};
            let ended = gs_engine_execution::close_execution(pool_handle(i)); let status = cleanup_status(ended);
            if status != 0 { return Result { status: status }; }
            let aborted = gs_engine_execution::abort_pending(pool_handle(i),gs_error::Info {});
            if aborted.status != 0 || aborted.cleanup_status != 0 { return Result {
                status: if aborted.status != 0 { aborted.status } else { aborted.cleanup_status } }; }
            let released = if s.mutation.pool != 0 { gs_engine_mutation::release(pool_handle(i)).diagnostic } else { gs_engine_query::release(pool_handle(i)).diagnostic };
            let release_status = cleanup_status(released);
            if release_status != 0 { return Result { status: release_status }; }
            if s.ddl.pool != 0 {
                let released = gs_ddl_store::release(gs_engine_runtime::ddl,gs_engine_runtime::broker,s.ddl);
                if released != 0 { return Result { status: released }; }
            }
        }
        var pooled = pool_handle(i);
        capture_cleanup(i,snapshot);
        let released = gs_statement_pool::release(gs_engine_runtime::statements,gs_engine_runtime::broker,pooled);
        if released != 0 { return Result { status: released }; }
        slot.context = -1; slot.pool_generation = 0;
    }
    let released = gs_runtime::release_statement(gs_engine_runtime::runtime,gs_engine_runtime::broker,handle);
    return Result { status: released, handle: handle };
}
fn parameter_count(handle: gs_runtime::Handle) -> Count {
    let i = context_index(handle); if i < 0 { return Count { status: gs_memory::MISUSE }; }
    let s .= gs_engine_runtime::statements.contexts[i]; if s.plan.store == 0 { return Count {}; }
    var plan = gs_plan_store::empty(gs_engine_runtime::plans);
    let status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,plan);
    return Count { status: status, count: if status == 0 { plan.parameters.len as u64 } else { 0 as u64 } };
}
fn parameter(handle: gs_runtime::Handle, index: i64) -> Metadata {
    let i = context_index(handle); if i < 0 { return Metadata { status: gs_memory::MISUSE }; }
    let s .= gs_engine_runtime::statements.contexts[i]; if s.plan.store == 0 { return Metadata { status: gs_memory::MISUSE }; }
    var plan = gs_plan_store::empty(gs_engine_runtime::plans);
    let status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,plan);
    if status != 0 { return Metadata { status: status }; }
    if index < 1 || index > plan.parameters.len { return Metadata { status: gs_memory::MISUSE }; }
    let item = plan.parameters[index - 1];
    return Metadata { descriptor: item.descriptor, name: plan.bytes[item.name.start..item.name.start + item.name.count], nullable: true };
}
fn column_count(handle: gs_runtime::Handle) -> Count {
    let i = context_index(handle); if i < 0 { return Count { status: gs_memory::MISUSE }; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if s.kind == gs_parser::EXPLAIN { return Count { count: gs_engine_administration::column_count(pool_handle(i)) as u64 }; }
    if s.mutation.pool != 0 {
        var prepared = gs_mutation_compile::Prepared {}; var view = gs_mutation_store::empty(gs_engine_runtime::mutations);
        let status = gs_mutation_store::view(gs_engine_runtime::mutations,gs_engine_runtime::broker,s.mutation,prepared,view);
        return Count { status: status, count: if status == 0 { prepared.outputs as u64 } else { 0 as u64 } };
    }
    if s.plan.store == 0 { return Count {}; }
    var plan = gs_plan_store::empty(gs_engine_runtime::plans);
    let status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,plan);
    return Count { status: status, count: if status == 0 && plan.root >= 0 { plan.nodes[plan.root].fields.count as u64 } else { 0 as u64 } };
}
fn column_metadata(handle: gs_runtime::Handle, index: i64) -> Metadata {
    let i = context_index(handle); if i < 0 || index < 0 { return Metadata { status: gs_memory::MISUSE }; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if s.kind == gs_parser::EXPLAIN {
        if index >= gs_engine_administration::column_count(pool_handle(i)) { return Metadata { status: gs_memory::MISUSE }; }
        return Metadata { descriptor: gs_engine_administration::column_type(pool_handle(i),index),
            name: gs_engine_administration::column_name(pool_handle(i),index), nullable: false };
    }
    if s.plan.store == 0 { return Metadata { status: gs_memory::MISUSE }; }
    var plan = gs_plan_store::empty(gs_engine_runtime::plans);
    let status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,plan);
    if status != 0 { return Metadata { status: status }; }
    if s.mutation.pool != 0 {
        var prepared = gs_mutation_compile::Prepared {}; var view = gs_mutation_store::empty(gs_engine_runtime::mutations);
        let loaded = gs_mutation_store::view(gs_engine_runtime::mutations,gs_engine_runtime::broker,s.mutation,prepared,view);
        if loaded != 0 { return Metadata { status: loaded }; }
        if index >= view.outputs.len { return Metadata { status: gs_memory::MISUSE }; }
        let output = view.outputs[index];
        let descriptor = if output.column >= 0 { view.columns[output.column].descriptor }
            else { plan.expressions[prepared.expressions.start + output.request].descriptor };
        return Metadata { descriptor: descriptor, name: plan.bytes[output.name.start..output.name.start + output.name.count], nullable: true };
    }
    if plan.root < 0 || index >= plan.nodes[plan.root].fields.count { return Metadata { status: gs_memory::MISUSE }; }
    let fields = plan.nodes[plan.root].fields; let field = plan.fields[plan.ids[fields.start + index]];
    return Metadata { descriptor: field.descriptor, name: plan.bytes[field.name.start..field.name.start + field.name.count], nullable: field.nullable };
}
fn column_at(i: i64, index: i64) -> gs_value::ValueResult {
    let s .= gs_engine_runtime::statements.contexts[i];
    if s.iteration == 2 || s.state != gs_statement_pool::ROW { return gs_value::ValueResult { status: gs_memory::MISUSE }; }
    if s.buffered_flat && s.buffered_row > s.buffered_flat_skip {
        if index >= s.buffered_cols { return gs_value::ValueResult { status: gs_memory::MISUSE }; }
        let r = s.buffered_row - 1 - s.buffered_flat_skip;
        let seq = gs_engine_runtime::sorts.rows[s.buffered_sort_start + r].sequence as i64;
        let base = s.buffered_flat_offset + seq * s.buffered_flat_stride;
        let fbuf = gs_engine_runtime::slab.bytes[..];
        let c = if s.buffered_use_proj { s.buffered_proj_cols[index] as i64 } else { index };
        let pmask = gs_page::read_u64(fbuf,base + s.buffered_flat_fields * 8);
        let is_null = (pmask & (1 as u64 << c)) == 0;
        let integer = if is_null { 0 } else { gs_page::read_u64(fbuf,base + c * 8) as! i64 };
        return gs_value::ValueResult { value: gs_value::Value { descriptor: gs_value::Type {}, is_null: is_null, integer: integer } };
    }
    let slot = gs_engine_runtime::statements.slots[i].values.slot;
    if slot < 0 { return gs_value::ValueResult { status: gs_memory::MISUSE }; }
    let values = gs_engine_runtime::statements.value_index.entries[slot].values[..];
    if s.buffered_row > 0 {
        if index >= s.buffered_cols { return gs_value::ValueResult { status: gs_memory::MISUSE }; }
        return gs_value::ValueResult { value: values[(s.buffered_row - 1) * s.buffered_cols + index] };
    }
    if index >= values.len { return gs_value::ValueResult { status: gs_memory::MISUSE }; }
    return gs_value::ValueResult { value: values[index] };
}
fn column(handle: gs_runtime::Handle, index: i64) -> gs_value::ValueResult {
    let i = context_index(handle); if i < 0 || index < 0 { return gs_value::ValueResult { status: gs_memory::MISUSE }; }
    return column_at(i,index);
}
fn column_guarded(handle: gs_runtime::Handle, index: i64) -> gs_value::ValueResult {
    if gs_engine_connection::check_access_guarded() != 0 { return gs_value::ValueResult { status: gs_memory::MISUSE }; }
    let i = context_index_checked(handle); if i < 0 || index < 0 { return gs_value::ValueResult { status: gs_memory::MISUSE }; }
    return column_at(i,index);
}
fn affected_rows(handle: gs_runtime::Handle) -> Count {
    let i = context_index(handle); if i < 0 { return Count { status: gs_memory::MISUSE }; }
    return Count { count: gs_engine_runtime::statements.contexts[i].affected_rows };
}

// The slot diagnostic survives private-context teardown and is never a global
// last-error buffer. It remains readable with an exhausted statement budget.
fn error_info(handle: gs_runtime::Handle) -> gs_error::Info {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return gs_error::Info { status: guarded }; }
    return gs_runtime::diagnostic(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT);
}
fn error_message_copy(handle: gs_runtime::Handle, output: u8[:]) -> gs_error::CopyResult {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return gs_error::CopyResult { status: guarded }; }
    let ti = gs_runtime::statement_index(gs_engine_runtime::runtime,handle); if ti < 0 { return gs_error::CopyResult { status: gs_memory::MISUSE }; }
    let i = context_index_checked(handle,true);
    if i >= 0 && gs_engine_runtime::statements.contexts[i].message.len != 0 {
        return gs_error::copy(gs_vector_pool::items(gs_engine_runtime::statements.contexts[i].message),output);
    }
    let info = gs_engine_runtime::runtime.slots[ti].diagnostic;
    return gs_error::copy(gs_error::message(info.status,info.subcode),output);
}
fn packet(i: i64, value: gs_error::Info) -> gs_error::Info {
    let s .= gs_engine_runtime::statements.contexts[i]; var info = value;
    if info.object == 0 { info.object = s.diagnostic.object; }
    if info.constraint == 0 { info.constraint = s.diagnostic.constraint; }
    if info.row == 0 { info.row = s.diagnostic.row; }
    if info.required == 0 { info.required = s.diagnostic.required; }
    if info.host_code == 0 { info.host_code = s.diagnostic.host_code; }
    return info;
}
fn prepare_with_options(connection: gs_runtime::Handle, sql: const u8[:], options: gs_statement_options::Options) -> Result {
    let accessed = gs_engine_connection::check_access(); if accessed != 0 { return Result { status: accessed }; }
    if gs_engine_connection::context_index(connection) < 0 { return Result { status: gs_memory::MISUSE }; }
    let empty = gs_statement_metrics::Carrier {};
    let before = gs_c_trace::emit(connection,gs_runtime::CONNECTION,gs_c_trace::BEFORE_PREPARE,0,empty);
    if before != 0 { return Result { status: before }; }
    let allocated = allocate(connection,options.operation);
    if allocated.status != 0 {
        let traced = gs_c_trace::emit(connection,gs_runtime::CONNECTION,gs_c_trace::AFTER_PREPARE,allocated.status,empty);
        let remembered = gs_runtime::remember(gs_engine_runtime::runtime,connection,gs_runtime::CONNECTION,
            gs_error::Info { status: allocated.status, phase: gs_error::PREPARE, cleanup_status: allocated.cleanup_status });
        return if remembered != 0 { Result { status: remembered, handle: allocated.handle } }
            else if traced != 0 { Result { status: traced, cleanup_status: allocated.cleanup_status, handle: allocated.handle } } else { allocated };
    }
    var handle = allocated.handle; let i = context_index(handle); assert(i >= 0);
    let s .= gs_engine_runtime::statements.contexts[i]; s.execution_options = options.execution;
    s.source_options = options.source; s.host_policy = options.policy;
    let started = gs_engine_observation::begin(pool_handle(i),gs_statement_metrics::PREPARE);
    var diagnostic = gs_binder::Diagnostic { status: started.info.status };
    if diagnostic.status == 0 { diagnostic = gs_engine_prepare::compile(pool_handle(i),sql,options); }
    var info = if started.info.status != 0 { started.info } else { packet(i,gs_engine_execution::query(s.diagnostic.query,gs_error::PREPARE)) };
    if diagnostic.status != 0 && started.info.status == 0 {
        info.status = diagnostic.status; info.subcode = diagnostic.subcode; info.start = diagnostic.start; info.end = diagnostic.end;
        if diagnostic.object != 0 { info.object = diagnostic.object; }
    }
    info = gs_engine_observation::retain(info,gs_engine_observation::finish(pool_handle(i),started));
    let traced = gs_engine_observation::trace(pool_handle(i),gs_c_trace::AFTER_PREPARE,info.status);
    if info.status == 0 { info.status = traced; } else if info.cleanup_status == 0 { info.cleanup_status = traced; }
    if info.status == 0 { readiness(i); return allocated; }
    let ended = finalize(handle);
    if info.cleanup_status == 0 { info.cleanup_status = ended.status; }
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,connection,gs_runtime::CONNECTION,info);
    if remembered != 0 { return Result { status: remembered, cleanup_status: ended.status, handle: handle }; }
    if handle.object_id != 0 {
        let stored = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,info);
        if stored != 0 { return Result { status: stored, cleanup_status: ended.status, handle: handle }; }
    }
    return Result { status: info.status, cleanup_status: ended.status, handle: handle };
}
fn prepare(connection: gs_runtime::Handle, sql: const u8[:]) -> Result {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return Result { status: guarded }; }
    let i = gs_engine_connection::context_index(connection); if i < 0 { return Result { status: gs_memory::MISUSE }; }
    return prepare_with_options(connection,sql,gs_engine_runtime::connections.contexts[i].statement_options);
}
fn advance_checked(handle: gs_runtime::Handle, mode: u8, batch_rows: u64 = 0) -> i32 {
    let i = context_index_checked(handle,true); if i < 0 { return gs_memory::MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[i]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if mode == 1 && s.iteration == 1 && s.state == gs_statement_pool::ROW &&
       s.buffered_row > 0 && s.buffered_row < s.buffered_count &&
       !gs_c_trace::registered() && s.polling.token == 0 && s.polling.deadline_ns == 0 &&
       !s.retiring && !c.retiring && !gs_engine_runtime::pager.databases[c.database].retired && !c.native.recovery.retired {
        s.buffered_row += 1;
        gs_statement_metrics::record(s.metrics,gs_statement_metrics::Counters { rows_emitted: 1 });
        return 1;
    }
    let before = gs_engine_observation::trace(pool_handle(i),gs_c_trace::BEFORE_STEP,0);
    if before != 0 { return diagnostic_status(handle,before,gs_error::EXECUTE); }
    var info = gs_error::Info { phase: gs_error::EXECUTE, effect: s.write_effect };
    if s.retiring || c.retiring || gs_engine_runtime::pager.databases[c.database].retired || c.native.recovery.retired {
        info.status = gs_recovery::RECOVERY_REQUIRED;
    } else if s.iteration != 0 && s.iteration != mode { info.status = gs_memory::MISUSE; }
    else if s.state != gs_statement_pool::READY && s.state != gs_statement_pool::ROW { info.status = gs_memory::MISUSE; }
    else {
        s.iteration = mode;
        let budget = begin_budget(i);
        if budget != 0 { info.status = budget; }
        else {
            let observed = gs_engine_observation::begin(pool_handle(i),gs_statement_metrics::EXECUTION);
            if observed.info.status != 0 { info = gs_engine_execution::failed(pool_handle(i),observed.info).info; }
            else {
                let output = gs_engine_execution::run(pool_handle(i),batch_rows); info = packet(i,output.info);
                let sampled = gs_engine_observation::finish(pool_handle(i),observed,if mode == 1 && info.status == 0 && !output.done { 1 } else { 0 });
                let successful = info.status == 0; info = gs_engine_observation::retain(info,sampled);
                if successful && info.status != 0 { info = gs_engine_execution::failed(pool_handle(i),info).info; }
                let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,info);
                if remembered != 0 { return remembered; }
                if info.status == 0 { return traced_step(i,if output.done { 2 } else { 1 }); }
            }
        }
    }
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,info);
    return if remembered != 0 { remembered } else { traced_step(i,info.status) };
}
fn advance(handle: gs_runtime::Handle, mode: u8, batch_rows: u64 = 0) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    return advance_checked(handle,mode,batch_rows);
}
fn step(handle: gs_runtime::Handle) -> i32 { return advance(handle,1); }
fn step_guarded(handle: gs_runtime::Handle) -> i32 {
    let guarded = gs_engine_connection::check_access_guarded(); if guarded != 0 { return guarded; }
    return advance_checked(handle,1);
}
fn step_for_batch(handle: gs_runtime::Handle, demand: u64) -> i32 { return advance(handle,2,demand); }

fn diagnostic_status(handle: gs_runtime::Handle, status: i32, phase: u32, cleanup: i32 = 0) -> i32 {
    let i = context_index(handle,true);
    let effect = if i < 0 { gs_recovery::UNCHANGED } else { gs_engine_runtime::statements.contexts[i].write_effect };
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,
        gs_error::Info { status: status, phase: phase, effect: effect, cleanup_status: cleanup });
    return if remembered != 0 { remembered } else { status };
}

fn traced_step(index: i64, status: i32) -> i32 {
    let traced = gs_engine_observation::trace(pool_handle(index),gs_c_trace::AFTER_STEP,status);
    return if traced != 0 { diagnostic_status(gs_engine_runtime::statements.contexts[index].public_handle,traced,gs_error::EXECUTE) } else { status };
}

// Only opt-in tracing copies the fixed numeric carrier before private context
// destruction. No SQL, value buffer or callback reference survives teardown.
struct CleanupSnapshot { metrics: gs_statement_metrics::Carrier = gs_statement_metrics::Carrier {}, captured: bool = false }
fn capture_cleanup(index: i64, snapshot: CleanupSnapshot&) {
    if !gs_c_trace::registered() { return; }
    snapshot.metrics = gs_engine_runtime::statements.contexts[index].metrics; snapshot.captured = true;
}
fn reset(handle: gs_runtime::Handle) -> i32 {
    let accessed = gs_engine_connection::check_access(); if accessed != 0 { return accessed; }
    let i = context_index_checked(handle,true); if i < 0 { return gs_memory::MISUSE; }
    let before = gs_engine_observation::trace(pool_handle(i),gs_c_trace::BEFORE_RESET,0);
    if before != 0 { return diagnostic_status(handle,before,gs_error::CLEANUP); }
    var snapshot = CleanupSnapshot {}; var info = reset_resources(handle,snapshot);
    if !snapshot.captured { capture_cleanup(i,snapshot); }
    let after = gs_c_trace::emit(handle,gs_runtime::STATEMENT,gs_c_trace::AFTER_RESET,info.status,snapshot.metrics);
    if info.status == 0 { info.status = after; } else if info.cleanup_status == 0 { info.cleanup_status = after; }
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,info);
    return if remembered != 0 { remembered } else { info.status };
}
fn finalize(handle: gs_runtime::Handle&) -> Result {
    let accessed = gs_engine_connection::check_access(); if accessed != 0 { return Result { status: accessed, handle: handle }; }
    let ti = gs_runtime::statement_index(gs_engine_runtime::runtime,handle); if ti < 0 { return Result { status: gs_memory::MISUSE, handle: handle }; }
    let original = handle; let i = context_index_checked(handle,true); var snapshot = CleanupSnapshot {};
    let before = if i >= 0 { gs_engine_observation::trace(pool_handle(i),gs_c_trace::BEFORE_FINALIZE,0) }
        else { gs_c_trace::emit(handle,gs_runtime::STATEMENT,gs_c_trace::BEFORE_FINALIZE,0,snapshot.metrics) };
    if before != 0 { return Result { status: diagnostic_status(handle,before,gs_error::CLEANUP), handle: handle }; }
    var result = finalize_resources(handle,snapshot);
    let pending = context_index(original,true);
    if pending >= 0 && !snapshot.captured { capture_cleanup(pending,snapshot); }
    let after = gs_c_trace::emit(original,gs_runtime::STATEMENT,gs_c_trace::AFTER_FINALIZE,result.status,snapshot.metrics);
    if result.status == 0 { result.status = after; } else if result.cleanup_status == 0 { result.cleanup_status = after; }
    if handle.object_id != 0 && result.status != 0 {
        var info = if pending >= 0 { gs_engine_execution::query(gs_engine_runtime::statements.contexts[pending].diagnostic.query,gs_error::CLEANUP) }
            else { gs_error::Info { phase: gs_error::CLEANUP } };
        let prior = gs_runtime::diagnostic(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT);
        info.status = result.status; info.effect = prior.effect;
        if info.effect == gs_recovery::UNCHANGED && pending >= 0 {
            info.effect = gs_engine_runtime::statements.contexts[pending].write_effect;
        }
        if info.cleanup_status == 0 { info.cleanup_status = result.cleanup_status; }
        let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,info);
        if remembered != 0 { result.status = remembered; }
    }
    result.handle = handle; return result;
}

fn counters(handle: gs_runtime::Handle) -> gs_statement_metrics::SnapshotResult {
    let i = context_index(handle);
    if i < 0 { return gs_statement_metrics::SnapshotResult { status: gs_memory::MISUSE }; }
    // An immutable, fixed-size observation must remain readable after the
    // execution meter has failed and cannot debit an active statement.
    return gs_statement_metrics::SnapshotResult { value: gs_engine_runtime::statements.contexts[i].metrics.value };
}
