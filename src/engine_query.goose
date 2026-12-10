import .engine_runtime;
import .engine_observation;
namespace gs_engine_query;

// Prepared AST -> immutable stored IR -> pooled execution. No parser/compiler
// owner crosses preparation, and every call borrows fresh plan/table views.
struct Result { diagnostic: gs_query_execute::Diagnostic = gs_query_execute::Diagnostic {}, done: bool = false }
struct BackendResult { row: gs_query_execute::Row = gs_query_execute::Row {}, scalar: gs_query_execute::ScalarResult = gs_query_execute::ScalarResult {} }
fn statement_index(h: gs_statement_pool::Handle, cleanup: bool = false) -> i64 {
    if !gs_engine_runtime::usable() { return -1; }
    let i = gs_statement_pool::index(gs_engine_runtime::statements,gs_engine_runtime::broker,h);
    if i < 0 || (!cleanup && gs_engine_runtime::statements.contexts[i].retiring) { return -1; }
    let c .= gs_engine_runtime::statements.contexts[i];
    let connection = gs_connection_pool::connection_index(gs_engine_runtime::connections,gs_engine_runtime::broker,c.connection);
    if connection < 0 || (!cleanup && gs_engine_runtime::connections.contexts[connection].retiring) || !gs_memory::same(h.owner,c.connection.owner) { return -1; }
    return i;
}
fn ensure_hosts(h: gs_connection_pool::Handle) -> i32 {
    if !gs_engine_runtime::usable() { return gs_memory::MISUSE; }
    let i = gs_connection_pool::connection_index(gs_engine_runtime::connections,gs_engine_runtime::broker,h);
    if i < 0 || gs_engine_runtime::connections.contexts[i].retiring { return gs_memory::MISUSE; }
    let c .= gs_engine_runtime::connections.contexts[i];
    if c.hosts.pool == 0 {
        if gs_engine_runtime::hosts.last_identity == 18446744073709551615 { return gs_memory::LIMIT; }
        let made = gs_host_pool::create_registry(gs_engine_runtime::hosts,gs_engine_runtime::host_accounting,
            gs_engine_runtime::broker,h.owner,gs_engine_runtime::hosts.last_identity + 1);
        if made.status != 0 { return made.status; } c.hosts = made.handle;
    }
    return if gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts) >= 0 { 0 } else { gs_memory::MISUSE };
}
fn generations(i: i64) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[i];
    let ci = gs_connection_pool::connection_index(gs_engine_runtime::connections,gs_engine_runtime::broker,s.connection);
    if ci < 0 { return gs_memory::MISUSE; }
    let c .= gs_engine_runtime::connections.contexts[ci];
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
    if hi < 0 || !c.session.initialized || !c.cache.valid || c.session.visibility_dirty || !gs_pager::valid(gs_engine_runtime::pager,c.database) { return gs_memory::MISUSE; }
    if s.schema_epoch != c.session.schema_epoch || s.function_epoch != gs_engine_runtime::hosts.contexts[hi].epoch { return gs_schema_ddl::SCHEMA_CHANGED; }
    return 0;
}
// Copy callback-owned text before another source allocation can reuse its slot.
// Numeric diagnostics survive an optional message admission/copy failure.
fn capture_report(h: gs_statement_pool::Handle, identity: gs_query_execute::Identity, object: u64,
    meter: gs_work::Meter&, polling: gs_polling::Native&) -> gs_query_execute::Diagnostic {
    let report = gs_query_source::report(gs_engine_runtime::sources,gs_engine_runtime::broker,identity,object);
    if report.primary.code == 0 && report.secondary.code == 0 { return gs_query_execute::Diagnostic {}; }
    let s .= gs_engine_runtime::statements.contexts[h.index];
    let diagnostic = if report.primary.code != 0 { report.primary } else { report.secondary };
    s.diagnostic.host_code = diagnostic.host_code; s.diagnostic.object = diagnostic.object_id; s.diagnostic.required = diagnostic.required_bytes;
    if s.message.len != 0 || diagnostic.message.len == 0 { return gs_query_execute::Diagnostic {}; }
    let copied = gs_statement_pool::message_metered(gs_engine_runtime::statements,gs_engine_runtime::statement_accounting,
        gs_engine_runtime::broker,h,diagnostic.message,meter,polling,gs_polling::poll);
    if copied.status != 0 && s.diagnostic.required < diagnostic.message.len as u64 { s.diagnostic.required = diagnostic.message.len as u64; }
    return gs_query_execute::Diagnostic { status: copied.status, secondary: copied.cleanup_status };
}
fn prepare_parsed(h: gs_statement_pool::Handle, sql: const u8[:], hosts: const gs_query_catalog::Hosts&,
    syntax: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&,
    lease: gs_host::Lease, options: gs_query_compile::Options = gs_query_compile::Options {}) -> gs_binder::Diagnostic {
    let i = statement_index(h); if i < 0 { return gs_binder::Diagnostic { status: gs_memory::MISUSE }; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if s.state != gs_statement_pool::PREPARED || gs_statement_pool::children(s) || s.read_counted ||
        !gs_memory::same(lease.owner,h.owner) { return gs_binder::Diagnostic { status: gs_memory::MISUSE }; }
    var status = ensure_hosts(s.connection); if status != 0 { return gs_binder::Diagnostic { status: status }; }
    let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if !c.session.initialized || !c.cache.valid || c.session.visibility_dirty { return gs_binder::Diagnostic { status: gs_memory::MISUSE }; }
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
    var configured = options; configured.schema_epoch = c.session.schema_epoch; configured.function_epoch = gs_engine_runtime::hosts.contexts[hi].epoch;
    let schema = gs_catalog::view(c.cache);
    let compiled = gs_query_compile::prepare_parsed_metered(sql,schema,hosts,workspace,syntax,scalar,plan,configured,
        gs_engine_runtime::broker,lease,s.work,s.polling,gs_polling::poll);
    s.diagnostic.binder = compiled; if compiled.status != 0 { return compiled; }
    let candidate = gs_relational::view(plan);
    let installed = gs_plan_store::install_metered(gs_engine_runtime::plans,gs_engine_runtime::broker,h.owner,candidate,s.work,s.polling,gs_polling::poll);
    s.plan = installed.handle;
    if installed.status != 0 { return gs_binder::Diagnostic { status: installed.status }; }
    s.schema_epoch = configured.schema_epoch; s.function_epoch = configured.function_epoch;
    // Reuse the binder's admitted contiguous parameter type directory.
    if scalar.parameter_types.len != plan.parameters.len { return gs_binder::Diagnostic { status: gs_memory::MISUSE }; }
    let bound = gs_bindings::create_metered(gs_engine_runtime::bindings,gs_engine_runtime::binding_accounting,
        gs_engine_runtime::broker,h.owner,scalar.parameter_types,s.work,s.polling,gs_polling::poll);
    s.bindings = bound.handle;
    if bound.status != 0 { return gs_binder::Diagnostic { status: bound.status }; }
    return compiled;
}
fn pure_streaming_plan(plan: const gs_relational::View&) -> bool {
    for node in plan.nodes {
        if node.kind == gs_relational::PROVIDER { return false; }
    }
    for expr in plan.expressions {
        if expr.effects.may_error || expr.effects.external_effects || expr.effects.volatility == gs_binder::VOLATILE {
            return false;
        }
    }
    return true;
}
fn open(h: gs_statement_pool::Handle, options: gs_query_execute::Options = gs_query_execute::Options {}) -> Result {
    let i = statement_index(h); if i < 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if (s.state != gs_statement_pool::PREPARED && s.state != gs_statement_pool::READY) || s.read_counted || s.cursor.pool != 0 || s.spill.pool != 0 || s.schemas.pool != 0 {
        return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    var status = generations(i); if status != 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: status } }; }
    status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,gs_engine_runtime::current_plan);
    let plan .= gs_engine_runtime::current_plan;
    if status != 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: status } }; }
    if plan.schema_epoch != s.schema_epoch || plan.function_epoch != s.function_epoch { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_schema_ddl::SCHEMA_CHANGED } }; }
    let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if c.native.cursors == 18446744073709551615 { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::LIMIT } }; }
    if !gs_work::poll(s.work,s.polling,gs_polling::poll) { return Result { diagnostic: gs_query_execute::Diagnostic { status: s.work.status } }; }
    status = gs_bindings::freeze_metered(gs_engine_runtime::bindings,gs_engine_runtime::broker,s.bindings,s.work,s.polling,gs_polling::poll);
    if status != 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: status } }; }
    s.execution_options = options;
    c.native.cursors += 1; s.read_counted = true; s.state = gs_statement_pool::READY;
    var utc: i64 = 0; var error = gs_native::Error {};
    let captured = gs_native::utc_clock(utc,error);
    if captured != 0 { s.diagnostic.query = gs_query_execute::Diagnostic { status: gs_polling::IO, native_status: captured, error: error }; }
    else { status = gs_builtin::capture_statement_clock(s.clock,utc); s.diagnostic.query.status = status; }
    if s.diagnostic.query.status == 0 {
        let schema = gs_catalog::view(c.cache);
        status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io);
        if status == 0 {
            let prepared = gs_table_schema_pool::prepare_plan_metered(gs_engine_runtime::table_schemas,gs_engine_runtime::table_schema_accounting,
                gs_engine_runtime::broker,h.owner,schema,c.database,s.schema_epoch,plan,gs_engine_runtime::pager,
                gs_engine_runtime::programs,gs_engine_runtime::program_accounting,s.work,s.polling,gs_polling::poll);
            s.schemas = prepared.handle; status = prepared.status;
            s.diagnostic.query.secondary = prepared.cleanup_status;
            s.diagnostic.query.subcode = prepared.subcode; s.diagnostic.object = prepared.object;
            s.io = gs_pager::operation(gs_engine_runtime::pager,c.database).io;
        }
        s.diagnostic.query.status = status;
    }
    if s.diagnostic.query.status == 0 {
        let allocated = gs_temporary::allocate_run(gs_engine_runtime::runs,gs_engine_runtime::run_accounting,gs_engine_runtime::broker,h.owner);
        s.spill = allocated.handle; s.diagnostic.query.status = allocated.status;
    }
    if s.diagnostic.query.status == 0 {
        let allocated = gs_query_execute::allocate_runtime(gs_engine_runtime::executions,gs_engine_runtime::execution_accounting,gs_engine_runtime::broker,h.owner);
        s.cursor = allocated.handle; s.diagnostic.query.status = allocated.status;
    }
    if s.diagnostic.query.status == 0 {
        let x .= gs_engine_runtime::executions.contexts[s.cursor.index];
        s.diagnostic.query.status = gs_query_execute::initialize_metered(gs_engine_runtime::broker,gs_engine_runtime::execution_accounting,x,h.owner,
            gs_query_execute::Identity { gs_engine_runtime::control.identity,s.cursor.generation },options,plan,s.work,s.polling,gs_polling::poll);
    }
    if s.diagnostic.query.status != 0 { s.state = gs_statement_pool::ERROR; return close(h); }
    gs_statement_metrics::drain_work(s.metrics,s.work);
    return Result {};
}
// Source budgets and spill budgets are serialized through the SAME statement.
// Source enter/leave transfers work; these explicit handoffs transfer native IO.
fn pull(h: gs_statement_pool::Handle, options: gs_query_source::Options = gs_query_source::Options {},
    policy: gs_host_native::Policy = gs_host_native::Policy {}, batch_rows: u64 = 0) -> Result {
    let i = statement_index(h); if i < 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if (s.state != gs_statement_pool::READY && s.state != gs_statement_pool::ROW) || !s.read_counted || s.cursor.pool == 0 || s.spill.pool == 0 {
        return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    if batch_rows == 0 && s.state == gs_statement_pool::ROW && s.buffered_row > 0 && s.buffered_row < s.buffered_count {
        s.buffered_row += 1;
        return Result {};
    }
    if s.buffered_done {
        gs_vector_pool::clear(s.values,gs_engine_runtime::broker);
        if s.bytes.len != 0 { gs_vector_pool::clear(s.bytes,gs_engine_runtime::broker); }
        s.buffered_row = 0; s.buffered_count = 0; s.buffered_cols = 0; s.buffered_done = false;
        s.buffered_sort_node = -1; s.buffered_use_proj = false;
        s.buffered_flat = false; s.buffered_flat_skip = 0;
        s.state = gs_statement_pool::DONE;
        return close(h);
    }
    s.source_options = options; s.host_policy = policy;
    if batch_rows == 0 && s.buffered_sort_node >= 0 && s.iteration == 1 && !gs_c_trace::registered() &&
       s.polling.token == 0 && s.polling.deadline_ns == 0 && s.work.remaining > 131072 {
        let gstatus = generations(i);
        let xi_refill = gs_query_execute::runtime_index(gs_engine_runtime::executions,gs_engine_runtime::broker,s.cursor);
        if gstatus == 0 && xi_refill >= 0 {
            let x .= gs_engine_runtime::executions.contexts[xi_refill];
            let r_id = s.buffered_sort_node;
            let cols = s.buffered_cols;
            if cols > 0 && gs_query_sort::is_in_memory(gs_engine_runtime::broker,gs_engine_runtime::sorts,x.states[r_id].sort) {
                let is_flat_sort = gs_query_sort::is_flat(gs_engine_runtime::broker,gs_engine_runtime::sorts,x.states[r_id].sort);
                let max_take = if is_flat_sort { 16384 } else { gs_vector_pool::capacity(s.values) / cols };
                if max_take > 0 {
                    if s.values.len != 0 { gs_vector_pool::clear(s.values,gs_engine_runtime::broker); }
                    let span = gs_query_sort::pop_in_memory(gs_engine_runtime::broker,gs_engine_runtime::sorts,
                        x.states[r_id].sort,max_take,s.work,s.polling,gs_polling::poll);
                    if span.status != 0 {
                        gs_statement_pool::output_failure(gs_engine_runtime::statements,gs_engine_runtime::broker,h,span.status);
                        return close(h);
                    }
                    if span.count == 0 {
                        x.states[r_id].done = true;
                        s.buffered_row = 0; s.buffered_count = 0; s.buffered_cols = 0; s.buffered_done = false;
                        s.buffered_sort_node = -1; s.buffered_use_proj = false;
                        s.buffered_flat = false; s.buffered_flat_skip = 0;
                        s.state = gs_statement_pool::DONE;
                        return close(h);
                    }
                    if span.flat {
                        let fh = gs_query_sort::flat_payload(gs_engine_runtime::broker,gs_engine_runtime::sorts,x.states[r_id].sort);
                        let fi = gs_slab::index(gs_engine_runtime::slab,gs_engine_runtime::broker,fh);
                        if fi < 0 {
                            gs_statement_pool::output_failure(gs_engine_runtime::statements,gs_engine_runtime::broker,h,gs_memory::MISUSE);
                            return close(h);
                        }
                        s.buffered_flat = true; s.buffered_flat_skip = 0;
                        s.buffered_sort_start = span.start;
                        s.buffered_flat_offset = gs_engine_runtime::slab.slots[fi].offset;
                        s.buffered_flat_stride = (span.fields + 1) * 8;
                        s.buffered_flat_fields = span.fields;
                    } else {
                        s.buffered_flat = false; s.buffered_flat_skip = 0;
                        let bigint_desc = gs_value::Type {};
                        let srows = gs_engine_runtime::sorts.rows[span.start..span.start + span.count];
                        let out_vals = gs_vector_pool::resize_reserved(s.values,span.count * cols,gs_value::Value { descriptor: bigint_desc });
                        let fdir = gs_query_order::fast_directory(span.fields);
                        if s.buffered_use_proj {
                            let fmap = s.buffered_proj_cols;
                            for r in span.count {
                                let nb = srows[r].bytes;
                                let obase = r * cols;
                                for j in cols {
                                    let c = fmap[j] as i64;
                                    let is_null = nb[fdir.bitmap + c / 8] & (1 as u8 << (c % 8)) != 0;
                                    let integer = if is_null { 0 } else {
                                        gs_page::read_u64(nb,fdir.values + gs_page::read_u32(nb,8 + c * 4)) as! i64
                                    };
                                    out_vals[obase + j] = gs_value::Value { descriptor: bigint_desc, is_null: is_null, integer: integer };
                                }
                            }
                        } else {
                            for r in span.count {
                                let nb = srows[r].bytes;
                                let obase = r * cols;
                                for j in cols {
                                    let is_null = nb[fdir.bitmap + j / 8] & (1 as u8 << (j % 8)) != 0;
                                    let integer = if is_null { 0 } else {
                                        gs_page::read_u64(nb,fdir.values + gs_page::read_u32(nb,8 + j * 4)) as! i64
                                    };
                                    out_vals[obase + j] = gs_value::Value { descriptor: bigint_desc, is_null: is_null, integer: integer };
                                }
                            }
                        }
                    }
                    x.states[r_id].row += span.count as u64;
                    if span.done { x.states[r_id].done = true; s.buffered_done = true; }
                    s.buffered_row = 1; s.buffered_count = span.count;
                    gs_statement_metrics::drain_work(s.metrics,s.work);
                    s.state = gs_statement_pool::ROW;
                    return Result {};
                }
            }
        }
    }
    gs_vector_pool::clear(s.values,gs_engine_runtime::broker);
    if s.bytes.len != 0 { gs_vector_pool::clear(s.bytes,gs_engine_runtime::broker); }
    s.source_batch = gs_query_execute::SourceBatch {};
    s.output_admitted = false; s.output_fields = 0;
    s.buffered_row = 0; s.buffered_count = 0; s.buffered_cols = 0; s.buffered_done = false;
    s.buffered_sort_node = -1; s.buffered_use_proj = false;
    s.buffered_flat = false; s.buffered_flat_skip = 0;
    if s.state == gs_statement_pool::ROW { s.state = gs_statement_pool::READY; }
    var status = generations(i);
    if status == 0 { status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,gs_engine_runtime::current_plan); }
    let plan .= gs_engine_runtime::current_plan;
    var tables = gs_table_schema_pool::empty(gs_engine_runtime::table_schemas);
    if status == 0 { status = gs_table_schema_pool::view(gs_engine_runtime::table_schemas,gs_engine_runtime::broker,s.schemas,tables); }
    let ci = s.connection.index; let c .= gs_engine_runtime::connections.contexts[ci];
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
    let xi = gs_query_execute::runtime_index(gs_engine_runtime::executions,gs_engine_runtime::broker,s.cursor);
    let ri = gs_temporary::run_index(gs_engine_runtime::runs,gs_engine_runtime::broker,s.spill);
    let bi = gs_bindings::index(gs_engine_runtime::bindings,gs_engine_runtime::broker,s.bindings);
    if status == 0 && (hi < 0 || xi < 0 || ri < 0 || bi < 0) { status = gs_memory::MISUSE; }
    if status != 0 { s.diagnostic.query.status = status; s.state = gs_statement_pool::ERROR; return close(h); }
    let operation = backend(h,plan,tables.descriptors,gs_query_execute::OperationRequest { kind: gs_query_execute::OP_ROW, batch_rows: batch_rows },
        plan.ids[..0],gs_vector_pool::items(gs_engine_runtime::bindings.contexts[bi].values)[..0],
        gs_vector_pool::items(s.bytes)[..0],options,policy);
    let row = operation.row;
    if s.diagnostic.query.status != 0 || row.done {
        s.state = if s.diagnostic.query.status != 0 { gs_statement_pool::ERROR } else { gs_statement_pool::DONE };
        return close(h);
    }
    if row.batch.rows != 0 {
        s.source_batch = row.batch; s.state = gs_statement_pool::ROW; return Result {};
    }
    let fields = plan.nodes[plan.root].fields;
    // The executor's root owns these bytes until this statement advances or
    // closes. Slab growth by another statement does not move an active block.
    // Retain only the decoded value directory; Arrow still owns exported data.
    if !gs_work::poll(s.work,s.polling,gs_polling::poll) { status = s.work.status; }
    if status == 0 && gs_vector_pool::capacity(s.values) < fields.count {
        let admitted = gs_vector_pool::reserve_checked_metered(s.values,gs_engine_runtime::statement_accounting.values,
            gs_engine_runtime::broker,fields.count,s.work,s.polling,gs_polling::poll);
        status = admitted.status;
        if status != 0 { s.diagnostic.query = gs_query_execute::memory_error(admitted); }
    }
    // Reborrow by handle so Goose can prove the data originates in the
    // runtime slab, not in one of backend's invocation-local input slices.
    let root = gs_engine_runtime::executions.contexts[xi].states[plan.root].output;
    let borrowed = gs_slab::view(gs_engine_runtime::slab,gs_engine_runtime::broker,root);
    if status == 0 { status = borrowed.status; }
    if status == 0 {
        let bytes = borrowed.bytes[..row.bytes.len];
        let directory = if !s.execution_options.reference {
            gs_query_order::fast_directory(fields.count)
        } else { gs_value::validate_directory_metered(bytes,s.work,s.polling,gs_polling::poll) };
        status = directory.status;
        if status == 0 && directory.fields != fields.count { status = gs_value::TYPE; }
        var all_bigint = !s.execution_options.reference && fields.count >= 1 && fields.count <= 8;
        for j in fields.count {
            if status != 0 { break; }
            let descriptor = plan.fields[plan.ids[fields.start + j]].descriptor;
            if !s.execution_options.reference && descriptor.tag == gs_value::BIGINT &&
               descriptor.precision == 0 && descriptor.scale == 0 && descriptor.collation == 0 {
                let is_null = bytes[directory.bitmap + j / 8] & (1 as u8 << (j % 8)) != 0;
                let integer = if is_null { 0 } else {
                    gs_page::read_u64(bytes,directory.values + gs_page::read_u32(bytes,8 + j * 4)) as! i64
                };
                gs_vector_pool::push_reserved(s.values,gs_value::Value { descriptor: descriptor, is_null: is_null, integer: integer });
            } else {
                all_bigint = false;
                let decoded = gs_value::decode_field_metered(bytes,directory,j,descriptor,s.work,s.polling,gs_polling::poll);
                status = decoded.status; if status == 0 { gs_vector_pool::push_reserved(s.values,decoded.value); }
            }
        }
        if status == 0 && all_bigint && batch_rows == 0 && s.iteration == 1 && !gs_c_trace::registered() &&
           s.polling.token == 0 && s.polling.deadline_ns == 0 && s.work.remaining > 131072 {
            let x .= gs_engine_runtime::executions.contexts[xi];
            var r_id = plan.root;
            var use_proj_map = false;
            if plan.nodes[r_id].kind == gs_relational::PROJECT &&
               (x.states[r_id].forward_row || x.states[r_id].fast_proj) {
                use_proj_map = x.states[r_id].fast_proj;
                r_id = plan.nodes[r_id].left;
            }
            if r_id >= 0 && plan.nodes[r_id].kind == gs_relational::SORT && x.states[r_id].phase == 1 &&
               x.states[r_id].sort_direct &&
               gs_query_sort::is_in_memory(gs_engine_runtime::broker,gs_engine_runtime::sorts,x.states[r_id].sort) {
                var composed_proj = use_proj_map || !x.states[r_id].sort_identity;
                var fmap: i8[8] = [0;8];
                if composed_proj {
                    let r_is = x.states[r_id].indices.start;
                    for j in fields.count {
                        let mid = if use_proj_map { x.states[plan.root].fast_cols[j] as i64 } else { j };
                        let src_col = if x.states[r_id].sort_identity { mid } else { x.indices[r_is + mid] };
                        if src_col < 0 || src_col > 127 { composed_proj = false; break; }
                        fmap[j] = src_col as i8;
                    }
                }
                let map_valid = composed_proj || (!use_proj_map && x.states[r_id].sort_identity);
                let is_flat_sort = gs_query_sort::is_flat(gs_engine_runtime::broker,gs_engine_runtime::sorts,x.states[r_id].sort);
                if map_valid && is_flat_sort {
                    let span = gs_query_sort::pop_in_memory(gs_engine_runtime::broker,gs_engine_runtime::sorts,
                        x.states[r_id].sort,16384,s.work,s.polling,gs_polling::poll);
                    if span.status != 0 { status = span.status; }
                    else if span.count > 0 {
                        let fh = gs_query_sort::flat_payload(gs_engine_runtime::broker,gs_engine_runtime::sorts,x.states[r_id].sort);
                        let fi = gs_slab::index(gs_engine_runtime::slab,gs_engine_runtime::broker,fh);
                        if fi < 0 { status = gs_memory::MISUSE; }
                        else {
                            x.states[r_id].row += span.count as u64;
                            s.buffered_flat = true; s.buffered_flat_skip = 1;
                            s.buffered_sort_start = span.start;
                            s.buffered_flat_offset = gs_engine_runtime::slab.slots[fi].offset;
                            s.buffered_flat_stride = (span.fields + 1) * 8;
                            s.buffered_flat_fields = span.fields;
                            s.buffered_use_proj = composed_proj;
                            if composed_proj { s.buffered_proj_cols = fmap; }
                            if span.done {
                                x.states[r_id].done = true;
                                s.buffered_done = true;
                            } else {
                                s.buffered_sort_node = r_id;
                            }
                            s.buffered_row = 1; s.buffered_count = 1 + span.count; s.buffered_cols = fields.count;
                        }
                    } else if span.done {
                        x.states[r_id].done = true;
                        s.buffered_done = true;
                        s.buffered_row = 1; s.buffered_count = 1; s.buffered_cols = fields.count;
                    }
                } else if map_valid {
                    let avail_q = gs_memory::available(gs_engine_runtime::broker,h.owner,gs_memory::QUERY);
                    let batch_cap = if avail_q >= (1024 * fields.count) as u64 * 96 + 8192 { 1024 } else { 256 };
                    let target_vals = batch_cap * fields.count;
                    var can_buf = gs_vector_pool::capacity(s.values) >= target_vals;
                    if !can_buf && avail_q >= target_vals as u64 * 96 + 8192 {
                        let grew = gs_vector_pool::reserve_checked_metered(s.values,gs_engine_runtime::statement_accounting.values,
                            gs_engine_runtime::broker,target_vals,s.work,s.polling,gs_polling::poll);
                        can_buf = grew.status == 0;
                    }
                    if can_buf {
                        let pop_max = gs_vector_pool::capacity(s.values) / fields.count - 1;
                        let span = gs_query_sort::pop_in_memory(gs_engine_runtime::broker,gs_engine_runtime::sorts,
                            x.states[r_id].sort,if pop_max > 1023 { 1023 } else { pop_max },s.work,s.polling,gs_polling::poll);
                        if span.status != 0 { status = span.status; }
                        else {
                            let bigint_desc = gs_value::Type {};
                            let srows = gs_engine_runtime::sorts.rows[span.start..span.start + span.count];
                            let out_vals = gs_vector_pool::resize_reserved(s.values,(1 + span.count) * fields.count,gs_value::Value { descriptor: bigint_desc });
                            let fdir = gs_query_order::fast_directory(span.fields);
                            if composed_proj {
                                for r in span.count {
                                    let nb = srows[r].bytes;
                                    let obase = (1 + r) * fields.count;
                                    for j in fields.count {
                                        let c = fmap[j] as i64;
                                        let is_null = nb[fdir.bitmap + c / 8] & (1 as u8 << (c % 8)) != 0;
                                        let integer = if is_null { 0 } else {
                                            gs_page::read_u64(nb,fdir.values + gs_page::read_u32(nb,8 + c * 4)) as! i64
                                        };
                                        out_vals[obase + j] = gs_value::Value { descriptor: bigint_desc, is_null: is_null, integer: integer };
                                    }
                                }
                            } else {
                                for r in span.count {
                                    let nb = srows[r].bytes;
                                    let obase = (1 + r) * fields.count;
                                    for j in fields.count {
                                        let is_null = nb[fdir.bitmap + j / 8] & (1 as u8 << (j % 8)) != 0;
                                        let integer = if is_null { 0 } else {
                                            gs_page::read_u64(nb,fdir.values + gs_page::read_u32(nb,8 + j * 4)) as! i64
                                        };
                                        out_vals[obase + j] = gs_value::Value { descriptor: bigint_desc, is_null: is_null, integer: integer };
                                    }
                                }
                            }
                            if status == 0 {
                                x.states[r_id].row += span.count as u64;
                                if span.done {
                                    x.states[r_id].done = true;
                                    s.buffered_done = true;
                                } else {
                                    s.buffered_sort_node = r_id;
                                    s.buffered_use_proj = composed_proj;
                                    if composed_proj { s.buffered_proj_cols = fmap; }
                                }
                                s.buffered_row = 1; s.buffered_count = 1 + span.count; s.buffered_cols = fields.count;
                            }
                        }
                    }
                }
            }
            if status == 0 && s.buffered_row == 0 && s.metrics.value.counters.rows_emitted >= 1 && pure_streaming_plan(plan) {
                let avail_q = gs_memory::available(gs_engine_runtime::broker,h.owner,gs_memory::QUERY);
                let want_rows: i64 = if avail_q >= (256 * fields.count) as u64 * 96 + 8192 { 256 } else { 64 };
                let target_vals = want_rows * fields.count;
                var can_stream = gs_vector_pool::capacity(s.values) >= target_vals;
                if !can_stream && avail_q >= target_vals as u64 * 96 + 8192 {
                    let grew = gs_vector_pool::reserve_checked_metered(s.values,gs_engine_runtime::statement_accounting.values,
                        gs_engine_runtime::broker,target_vals,s.work,s.polling,gs_polling::poll);
                    can_stream = grew.status == 0;
                }
                if can_stream {
                    let max_rows = min(256 as i64,gs_vector_pool::capacity(s.values) / fields.count);
                    var fetched: i64 = 1;
                    let fdir = gs_query_order::fast_directory(fields.count);
                    let bigint_desc = gs_value::Type {};
                    while fetched < max_rows && s.work.remaining > 131072 {
                        let next_op = backend(h,plan,tables.descriptors,gs_query_execute::OperationRequest { kind: gs_query_execute::OP_ROW, batch_rows: 0 },
                            plan.ids[..0],gs_vector_pool::items(gs_engine_runtime::bindings.contexts[bi].values)[..0],
                            gs_vector_pool::items(s.bytes)[..0],options,policy);
                        let nrow = next_op.row;
                        if s.diagnostic.query.status != 0 { status = s.diagnostic.query.status; break; }
                        if nrow.done { s.buffered_done = true; break; }
                        if nrow.batch.rows != 0 { break; }
                        let nroot = gs_engine_runtime::executions.contexts[xi].states[plan.root].output;
                        let nb = gs_slab::view(gs_engine_runtime::slab,gs_engine_runtime::broker,nroot);
                        if nb.status != 0 { status = nb.status; break; }
                        let rb = nb.bytes[..nrow.bytes.len];
                        for j in fields.count {
                            let is_null = rb[fdir.bitmap + j / 8] & (1 as u8 << (j % 8)) != 0;
                            let integer = if is_null { 0 } else {
                                gs_page::read_u64(rb,fdir.values + gs_page::read_u32(rb,8 + j * 4)) as! i64
                            };
                            gs_vector_pool::push_reserved(s.values,gs_value::Value { descriptor: bigint_desc, is_null: is_null, integer: integer });
                        }
                        fetched += 1;
                    }
                    if status == 0 && (fetched > 1 || s.buffered_done) {
                        s.buffered_row = 1; s.buffered_count = fetched; s.buffered_cols = fields.count;
                    }
                }
            }
        }
    }
    if status != 0 {
        gs_statement_pool::output_failure(gs_engine_runtime::statements,gs_engine_runtime::broker,h,status);
        return close(h);
    }
    gs_statement_metrics::drain_work(s.metrics,s.work);
    s.state = gs_statement_pool::ROW; return Result {};
}
// Resolve a retained projection against this statement's pinned plan; another
// statement may have replaced the shared plan view between Arrow calls.
fn visit_projection<Take>(h: gs_statement_pool::Handle) -> i32 {
    let i = statement_index(h); if i < 0 { return gs_memory::MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[i];
    let xi = gs_query_execute::runtime_index(gs_engine_runtime::executions,gs_engine_runtime::broker,s.cursor);
    if xi < 0 || s.state != gs_statement_pool::ROW { return gs_memory::MISUSE; }
    var plan = gs_plan_store::empty(gs_engine_runtime::plans);
    let status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,plan);
    if status != 0 { return status; }
    return gs_query_source::visit_projection(gs_engine_runtime::sources,gs_engine_runtime::broker,plan,
        gs_engine_runtime::executions.contexts[xi].identity,s.source_batch,Take);
}
fn close_resources(h: gs_statement_pool::Handle, keep_spill: bool) -> Result {
    let i = statement_index(h,true); if i < 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    let s .= gs_engine_runtime::statements.contexts[i]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    var result = s.diagnostic.query;
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
    if s.cursor.pool != 0 {
        let xi = gs_query_execute::runtime_index(gs_engine_runtime::executions,gs_engine_runtime::broker,s.cursor);
        let ri = gs_temporary::run_index(gs_engine_runtime::runs,gs_engine_runtime::broker,s.spill);
        if xi < 0 || ri < 0 || hi < 0 { return Result { diagnostic: gs_query_execute::retain(result,gs_query_execute::Diagnostic { status: gs_memory::MISUSE }) }; }
        // Invalidate statement views before releasing the root slab, including
        // when reset/finalize interrupts a row or a retained source wave.
        if s.values.len != 0 || s.source_batch.rows != 0 || s.buffered_flat {
            let cleared = gs_statement_pool::clear_output(gs_engine_runtime::statements,gs_engine_runtime::broker,h);
            result = gs_query_execute::retain(result,gs_query_execute::Diagnostic { status: cleared });
        }
        let x .= gs_engine_runtime::executions.contexts[xi];
        fn source_close(polling: gs_polling::Native&, identity: gs_query_execute::Identity, cursor: u64,
            primary: gs_query_execute::Diagnostic) -> gs_query_execute::Diagnostic {
            let result = gs_query_source::close(gs_engine_runtime::sources,gs_engine_runtime::broker,gs_engine_runtime::hosts.contexts[hi],
                gs_engine_runtime::tracker,identity,cursor,primary);
            return gs_query_execute::retain(result,capture_report(h,identity,cursor,s.work,polling));
        }
        // close returns the primary already carried by the executor; it is not
        // a second cleanup error merely because that primary is nonzero.
        x.diagnostic = result;
        result = gs_query_execute::close(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::tracker,
            gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,gs_engine_runtime::hashes,gs_engine_runtime::sorts,
            x,s.polling,s.work,s.io,source_close,gs_polling::poll);
        // Source cleanup can fail after the executor cleared its source token.
        // The source pool remains authoritative; drain by exact invocation ID.
        for j in gs_engine_runtime::sources.slots.len {
            let slot .= gs_engine_runtime::sources.slots[j];
            if slot.active && slot.identity.runtime == x.identity.runtime && slot.identity.invocation == x.identity.invocation && gs_memory::same(slot.owner,h.owner) {
                result = gs_query_source::close(gs_engine_runtime::sources,gs_engine_runtime::broker,
                    gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::tracker,x.identity,slot.object,result);
                result = gs_query_execute::retain(result,capture_report(h,x.identity,slot.object,s.work,s.polling));
            }
        }
        var pending = false;
        for slot in gs_engine_runtime::sources.slots {
            if slot.active && slot.identity.runtime == x.identity.runtime && slot.identity.invocation == x.identity.invocation && gs_memory::same(slot.owner,h.owner) { pending = true; }
        }
        if !pending && gs_query_execute::released(x) {
            result = gs_query_execute::retain(result,gs_query_execute::Diagnostic {
                status: gs_query_execute::release_runtime(gs_engine_runtime::executions,gs_engine_runtime::broker,s.cursor) });
        }
    }
    if keep_spill && s.cursor.pool == 0 && s.read_counted { assert(c.native.cursors != 0); c.native.cursors -= 1; s.read_counted = false; }
    if !keep_spill && s.cursor.pool == 0 && s.spill.pool != 0 {
        let ri = gs_temporary::run_index(gs_engine_runtime::runs,gs_engine_runtime::broker,s.spill);
        if ri < 0 { result = gs_query_execute::retain(result,gs_query_execute::Diagnostic { status: gs_memory::MISUSE }); }
        else {
            let cleaned = gs_temporary::cleanup(gs_engine_runtime::broker,gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],c.quota);
            result = gs_query_execute::retain(result,gs_query_execute::temporary(cleaned));
            if cleaned.status == 0 { result = gs_query_execute::retain(result,gs_query_execute::Diagnostic {
                status: gs_temporary::release_run(gs_engine_runtime::runs,gs_engine_runtime::broker,s.spill) }); }
        }
    }
    if s.cursor.pool == 0 && s.spill.pool == 0 && s.schemas.pool != 0 {
        result = gs_query_execute::retain(result,gs_query_execute::Diagnostic {
            status: gs_table_schema_pool::release(gs_engine_runtime::table_schemas,gs_engine_runtime::programs,gs_engine_runtime::broker,s.schemas) });
    }
    if s.cursor.pool == 0 && s.spill.pool == 0 && s.schemas.pool == 0 {
        if s.bindings.pool != 0 {
            let bi = gs_bindings::index(gs_engine_runtime::bindings,gs_engine_runtime::broker,s.bindings);
            if bi >= 0 && gs_engine_runtime::bindings.slots[bi].frozen {
                result = gs_query_execute::retain(result,gs_query_execute::Diagnostic { status: gs_bindings::thaw(gs_engine_runtime::bindings,gs_engine_runtime::broker,s.bindings) });
            }
        }
        if s.read_counted { assert(c.native.cursors != 0); c.native.cursors -= 1; s.read_counted = false; }
    }
    s.diagnostic.query = result;
    gs_statement_metrics::drain_work(s.metrics,s.work);
    if result.status != 0 { s.state = gs_statement_pool::ERROR; }
    return Result { diagnostic: result, done: s.state == gs_statement_pool::DONE && result.status == 0 };
}
fn release(h: gs_statement_pool::Handle) -> Result {
    var result = close(h); let i = statement_index(h,true); if i < 0 { return result; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if s.cursor.pool != 0 || s.spill.pool != 0 || s.schemas.pool != 0 || s.read_counted { return result; }
    if s.bindings.pool != 0 { result.diagnostic = gs_query_execute::retain(result.diagnostic,gs_query_execute::Diagnostic {
        status: gs_bindings::release(gs_engine_runtime::bindings,gs_engine_runtime::broker,s.bindings) }); }
    if s.bindings.pool == 0 && s.plan.store != 0 { result.diagnostic = gs_query_execute::retain(result.diagnostic,gs_query_execute::Diagnostic {
        status: gs_plan_store::release(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan) }); }
    s.diagnostic.query = result.diagnostic; return result;
}
// Shared production scalar/source/row port; no mutation-specific interpreter.
fn backend(h: gs_statement_pool::Handle, plan: const gs_relational::View&, tables: const gs_table_schema::Descriptor[:],
    request: gs_query_execute::OperationRequest,
    fields: const i64[:], values: const gs_value::Value[:], output: u8[:],
    options: gs_query_source::Options = gs_query_source::Options {}, policy: gs_host_native::Policy = gs_host_native::Policy {}) -> BackendResult {
    let i = statement_index(h);
    if i < 0 { return backend_error(gs_memory::MISUSE); }
    let s .= gs_engine_runtime::statements.contexts[i]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
    let xi = gs_query_execute::runtime_index(gs_engine_runtime::executions,gs_engine_runtime::broker,s.cursor);
    let ri = gs_temporary::run_index(gs_engine_runtime::runs,gs_engine_runtime::broker,s.spill);
    let bi = gs_bindings::index(gs_engine_runtime::bindings,gs_engine_runtime::broker,s.bindings);
    if hi < 0 || xi < 0 || ri < 0 || bi < 0 { return backend_error(gs_memory::MISUSE); }
    // Resolve frozen parameter ownership only at this nonrecursive boundary.
    // Trigger plans consume an empty prefix; ordinary plans consume all values.
    let bound = gs_vector_pool::items(gs_engine_runtime::bindings.contexts[bi].values);
    if plan.parameters.len > bound.len { return backend_error(gs_memory::MISUSE); }
    let parameters = bound[..plan.parameters.len];
    var json = gs_json::Budget { gs_engine_runtime::broker,h.owner };
    fn source_open<F>(polling: gs_polling::Native&, identity: gs_query_execute::Identity, node_id: i64, node: gs_relational::Node,
        source: gs_relational::Source, args: const gs_value::Value[:], meter: gs_work::Meter&) -> gs_query_execute::Opened {
        let entered = gs_pager::set_operation(gs_engine_runtime::pager,c.database,meter,polling,s.io);
        if entered != 0 { return gs_query_execute::Opened { diagnostic: gs_query_execute::Diagnostic { status: entered } }; }
        let previous = gs_engine_runtime::sources.last_object;
        var result = gs_query_source::open(gs_engine_runtime::sources,gs_engine_runtime::source_accounting,gs_engine_runtime::broker,
            gs_engine_runtime::pager,gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::tracker,gs_engine_runtime::programs,
            tables,s.schema_epoch,plan,h.owner,identity,node_id,node,source,args,options,policy,meter,polling,F);
        s.io = gs_pager::operation(gs_engine_runtime::pager,c.database).io;
        if result.diagnostic.status != 0 && gs_engine_runtime::sources.last_object != previous {
            result.diagnostic = gs_query_execute::retain(result.diagnostic,capture_report(h,identity,gs_engine_runtime::sources.last_object,meter,polling));
        }
        return result;
    }
    fn source_next<F>(polling: gs_polling::Native&, identity: gs_query_execute::Identity, cursor: u64,
        output: u8[:], meter: gs_work::Meter&, demand: gs_query_execute::Demand) -> gs_query_execute::Pulled {
        let entered = gs_pager::set_operation(gs_engine_runtime::pager,c.database,meter,polling,s.io);
        if entered != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: entered } }; }
        var result = gs_query_source::next(gs_engine_runtime::sources,gs_engine_runtime::source_accounting,gs_engine_runtime::broker,
            gs_engine_runtime::pager,gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::tracker,gs_engine_runtime::programs,
            tables,s.schema_epoch,plan,identity,cursor,output,json,s.clock,meter,polling,demand,F);
        s.io = gs_pager::operation(gs_engine_runtime::pager,c.database).io;
        if result.diagnostic.status != 0 { result.diagnostic = gs_query_execute::retain(result.diagnostic,capture_report(h,identity,cursor,meter,polling)); }
        return result;
    }
    fn source_close(polling: gs_polling::Native&, identity: gs_query_execute::Identity, cursor: u64,
        primary: gs_query_execute::Diagnostic) -> gs_query_execute::Diagnostic {
        let result = gs_query_source::close(gs_engine_runtime::sources,gs_engine_runtime::broker,gs_engine_runtime::hosts.contexts[hi],
            gs_engine_runtime::tracker,identity,cursor,primary);
        return gs_query_execute::retain(result,capture_report(h,identity,cursor,s.work,polling));
    }
    fn source_call<F>(polling: gs_polling::Native&, identity: gs_query_execute::Identity, registry: u64, function: u64,
        arguments: const gs_value::Value[:], descriptor: gs_value::Type, arena: u8[:], meter: gs_work::Meter&) -> gs_expression::InputResult {
        let previous = gs_engine_runtime::sources.last_object;
        let result = gs_query_source::call(gs_engine_runtime::sources,gs_engine_runtime::source_accounting,gs_engine_runtime::broker,
            gs_engine_runtime::hosts.contexts[hi],h.owner,identity,s.function_epoch,registry,function,arguments,descriptor,arena,options,policy,meter,polling,F);
        if result.status != 0 && gs_engine_runtime::sources.last_object != previous {
            let object = gs_engine_runtime::sources.last_object;
            s.diagnostic.query = gs_query_execute::retain(gs_query_source::diagnostic(gs_query_source::report(gs_engine_runtime::sources,gs_engine_runtime::broker,identity,object)),
                capture_report(h,identity,object,meter,polling));
        }
        return result;
    }
    var row = gs_query_execute::Row {}; var evaluated = gs_query_execute::ScalarResult {};
    if request.kind == gs_query_execute::OP_EXPRESSION {
        evaluated = gs_query_execute::expression(gs_engine_runtime::broker,gs_engine_runtime::execution_accounting,gs_engine_runtime::slab,
            gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,gs_engine_runtime::hashes,
            gs_engine_runtime::sorts,gs_engine_runtime::executions.contexts[xi],plan,request.expression,fields,values,parameters,output,
            json,s.clock,s.work,s.polling,s.io,source_open,source_next,source_close,source_call,gs_polling::poll);
        row.diagnostic = evaluated.diagnostic;
    } else if request.kind == gs_query_execute::OP_SOURCE {
        row = gs_query_execute::step_source_bound(gs_engine_runtime::broker,gs_engine_runtime::execution_accounting,gs_engine_runtime::slab,
            gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,gs_engine_runtime::hashes,
            gs_engine_runtime::sorts,gs_engine_runtime::executions.contexts[xi],plan,fields,values,parameters,json,s.clock,s.work,s.polling,s.io,
            source_open,source_next,source_close,source_call,gs_polling::poll);
    } else {
        row = gs_query_execute::step(gs_engine_runtime::broker,gs_engine_runtime::execution_accounting,gs_engine_runtime::slab,
            gs_engine_runtime::tracker,gs_engine_runtime::runs.runs[ri],c.quota,gs_engine_runtime::rows,gs_engine_runtime::hashes,
            gs_engine_runtime::sorts,gs_engine_runtime::executions.contexts[xi],plan,parameters,json,s.clock,s.work,s.polling,s.io,request.batch_rows,
            source_open,source_next,source_close,source_call,gs_polling::poll);
    }
    let captured = s.diagnostic.query; s.diagnostic.query = row.diagnostic;
    if s.diagnostic.query.status == captured.status {
        if s.diagnostic.query.subcode == 0 { s.diagnostic.query.subcode = captured.subcode; }
        if s.diagnostic.query.native_status == 0 { s.diagnostic.query.native_status = captured.native_status; s.diagnostic.query.error = captured.error; }
    }
    if s.diagnostic.query.secondary == 0 && captured.secondary != 0 {
        s.diagnostic.query.secondary = captured.secondary; s.diagnostic.query.secondary_subcode = captured.secondary_subcode;
        s.diagnostic.query.secondary_native_status = captured.secondary_native_status; s.diagnostic.query.secondary_error = captured.secondary_error;
    }
    row.diagnostic = s.diagnostic.query; evaluated.diagnostic = s.diagnostic.query;
    gs_statement_metrics::drain_work(s.metrics,s.work);
    return BackendResult { row: row, scalar: evaluated };
}
// The caller already owns the spill run and prepared binding directory. This
// entry is also used after an eager mutation barrier, never reparsing SQL.
fn start_expressions(h: gs_statement_pool::Handle, plan: const gs_relational::View&,
    options: gs_query_execute::Options = gs_query_execute::Options {}) -> i32 {
    let i = statement_index(h); if i < 0 { return gs_memory::MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if s.cursor.pool != 0 || s.spill.pool == 0 { return gs_memory::MISUSE; }
    let allocated = gs_query_execute::allocate_runtime(gs_engine_runtime::executions,gs_engine_runtime::execution_accounting,gs_engine_runtime::broker,h.owner);
    s.cursor = allocated.handle; if allocated.status != 0 { return allocated.status; }
    return gs_query_execute::initialize_expressions_metered(gs_engine_runtime::broker,gs_engine_runtime::execution_accounting,
        gs_engine_runtime::executions.contexts[s.cursor.index],h.owner,gs_query_execute::Identity {
            gs_engine_runtime::control.identity,s.cursor.generation },options,plan,s.work,s.polling,gs_polling::poll);
}

// The returned diagnostic includes the statement's existing primary and every
// retained cleanup outcome. It is not a fresh error to pass to retain().
fn close(h: gs_statement_pool::Handle, keep_spill: bool = false) -> Result {
    let i = statement_index(h,true); if i < 0 { return Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    let observed = gs_engine_observation::begin(h,gs_statement_metrics::CLEANUP);
    var result = close_resources(h,keep_spill);
    let sampled = gs_engine_observation::finish(h,observed);
    result.diagnostic = gs_query_execute::retain(result.diagnostic,gs_engine_observation::diagnostic(sampled));
    let s .= gs_engine_runtime::statements.contexts[i]; s.diagnostic.query = result.diagnostic;
    if result.diagnostic.status != 0 { s.state = gs_statement_pool::ERROR; result.done = false; }
    return result;
}

fn backend_error(status: i32) -> BackendResult {
    return BackendResult { row: gs_query_execute::Row { diagnostic: gs_query_execute::Diagnostic { status: status } },
        scalar: gs_query_execute::ScalarResult { diagnostic: gs_query_execute::Diagnostic { status: status } } };
}
