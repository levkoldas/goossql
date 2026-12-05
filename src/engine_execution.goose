import .engine_prepare;
import .engine_transaction;
namespace gs_engine_execution;

// Transaction state-machine/undo is engine_transaction-owned; this dispatcher
// composes each physical leaf with exactly one caller-owned statement boundary.
// https://www.sqlite.org/atomiccommit.html . Dispatch O(1), cleanup proportional
// to actually owned execution resources; no helper restarts an execution budget.
struct Context {
    connection: gs_connection_pool::Handle,
    verify: gs_schema_verify::Context = gs_schema_verify::Context {},
    deferred_result: gs_mutation_schema::Result = gs_mutation_schema::Result {}, object: u64 = 0
}
struct Result { info: gs_error::Info = gs_error::Info {}, done: bool = false }
fn context(connection: gs_connection_pool::Handle) -> Context {
    return Context { connection: connection, verify: gs_engine_runtime::connections.contexts[connection.index].verify };
}
fn verify(c: Context&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, bytes: const u8[:]) -> i32 {
    let status = gs_schema_verify::verify(c.verify,pager,broker,db,schema,bytes);
    if status != 0 && bytes.len >= 16 { c.object = gs_page::read_u64(bytes,8); } return status;
}
fn deferred(c: Context&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&) -> i32 {
    let index = gs_connection_pool::connection_index(gs_engine_runtime::connections,broker,c.connection);
    if index < 0 || db != gs_engine_runtime::connections.contexts[index].database { return gs_memory::MISUSE; }
    let operation .= pager.databases[db];
    c.deferred_result = gs_engine_mutation::validate_deferred(c.connection,operation.work,operation.polling,operation.budget);
    return c.deferred_result.status;
}
fn query(value: gs_query_execute::Diagnostic, phase: u32 = gs_error::EXECUTE) -> gs_error::Info {
    let primary = value.status != 0; let error = if primary { value.error } else { value.secondary_error };
    return gs_error::Info { status: if primary { value.status } else { value.secondary },
        subcode: if primary { value.subcode } else { value.secondary_subcode }, phase: phase,
        required: value.required, available: value.available,
        native_status: if primary { value.native_status } else { value.secondary_native_status },
        platform_code: error.platform_code, native_cleanup_code: error.cleanup_platform_code,
        cleanup_status: if primary { value.secondary } else { 0 },
        secondary_native_status: value.secondary_native_status, secondary_platform_code: value.secondary_error.platform_code,
        secondary_subcode: value.secondary_subcode };
}
fn transaction(value: gs_engine_transaction::Result, c: Context&, phase: u32) -> gs_error::Info {
    var info = gs_error::Info { status: if value.status != 0 { value.status } else { value.cleanup_status },
        subcode: c.deferred_result.subcode, phase: phase, effect: value.effect,
        object: c.object, constraint: c.deferred_result.constraint, row: c.deferred_result.row,
        native_status: value.native_status, platform_code: value.error.platform_code, native_cleanup_code: value.error.cleanup_platform_code,
        cleanup_status: value.cleanup_status, rollback_status: value.rollback_status, restore_status: value.restore_status, thaw_status: value.thaw_status,
        secondary_native_status: value.recovery.secondary_status, secondary_platform_code: value.recovery.secondary_error.platform_code };
    if c.deferred_result.object != 0 { info.object = c.deferred_result.object; }
    return info;
}
fn ensure_transaction(connection: gs_connection_pool::Handle) -> i32 {
    let c .= gs_engine_runtime::connections.contexts[connection.index];
    if c.transaction.pool != 0 {
        return if gs_transaction_pool::index(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction) >= 0 { 0 } else { gs_memory::MISUSE };
    }
    let allocated = gs_transaction_pool::allocate(gs_engine_runtime::transactions,gs_engine_runtime::transaction_accounting,gs_engine_runtime::broker,connection.owner);
    c.transaction = allocated.handle; return allocated.status;
}
fn update_pending(h: gs_statement_pool::Handle) {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let at = gs_transaction_pool::index(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction);
    if at >= 0 { s.write_pending = gs_engine_runtime::transactions.slots[at].state.statement; }
}
fn abort_pending(h: gs_statement_pool::Handle, primary: gs_error::Info) -> gs_error::Info {
    let s .= gs_engine_runtime::statements.contexts[h.index]; if !s.write_pending { return primary; }
    let c .= gs_engine_runtime::connections.contexts[s.connection.index]; var callbacks = context(s.connection);
    if c.retiring || gs_engine_runtime::pager.databases[c.database].retired || c.native.recovery.retired {
        // The retired connection retains its private overlay until close. Never
        // attempt an ordinary rollback after an unknown durable outcome.
        s.write_pending = false; var retired = primary;
        if retired.effect == gs_recovery::UNCHANGED { retired.effect = gs_recovery::RETIRED; }
        return retired;
    }
    let value = gs_engine_transaction::fail_write(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,
        gs_engine_runtime::pager,s.work,s.polling,s.io,callbacks,
        gs_engine_transaction::Result { status: primary.status, cleanup_status: primary.cleanup_status,
            native_status: primary.native_status, error: gs_native::Error { code: primary.native_status,
                platform_code: primary.platform_code, cleanup_platform_code: primary.native_cleanup_code } },verify);
    update_pending(h); var info = transaction(value,callbacks,gs_error::ROLLBACK);
    info.subcode = primary.subcode; info.start = primary.start; info.end = primary.end;
    if primary.object != 0 { info.object = primary.object; } if primary.constraint != 0 { info.constraint = primary.constraint; }
    if primary.row != 0 { info.row = primary.row; } info.phase = primary.phase;
    // Undo adds its own outcomes; it must not replace the execution packet's
    // native details or the first independent cleanup failure.
    if primary.status != 0 {
        info.native_status = primary.native_status; info.platform_code = primary.platform_code;
        info.native_cleanup_code = primary.native_cleanup_code;
    }
    if primary.cleanup_status != 0 {
        info.cleanup_status = primary.cleanup_status; info.secondary_subcode = primary.secondary_subcode;
        info.secondary_native_status = primary.secondary_native_status; info.secondary_platform_code = primary.secondary_platform_code;
    }
    info.host_code = primary.host_code; info.required = primary.required; info.available = primary.available;
    if !s.write_pending && info.effect != gs_recovery::COMMITTED && info.effect != gs_recovery::UNKNOWN { s.affected_rows = 0; }
    return info;
}
fn close_execution(h: gs_statement_pool::Handle) -> gs_query_execute::Diagnostic {
    let s .= gs_engine_runtime::statements.contexts[h.index];
    if s.ddl_spill.run.pool != 0 {
        let ended = gs_engine_ddl::close_spill(s.connection,s.ddl_spill,s.io);
        s.diagnostic.query = gs_query_execute::retain(s.diagnostic.query,gs_query_execute::temporary(ended));
    }
    return if s.mutation.pool != 0 || gs_statement_pool::mutation_children(s) {
        gs_engine_mutation::close(h).diagnostic
    } else { gs_engine_query::close(h).diagnostic };
}
fn failed(h: gs_statement_pool::Handle, value: gs_error::Info) -> Result {
    let s .= gs_engine_runtime::statements.contexts[h.index]; var info = value;
    if info.effect == gs_recovery::UNCHANGED { info.effect = s.write_effect; }
    if info.status == gs_work::LIMIT && info.subcode == 0 && info.native_status == 0 {
        if s.work.status == gs_work::LIMIT { info.subcode = gs_error::WORK; }
        else {
            let db = gs_engine_runtime::connections.contexts[s.connection.index].database;
            if gs_pager::valid(gs_engine_runtime::pager,db) {
                let refused = gs_engine_runtime::pager.databases[db].admission;
                info.subcode = refused.subcode;
                if info.required == 0 { info.required = refused.required; info.available = refused.available; }
            }
        }
    }
    if s.diagnostic.query.status == 0 {
        s.diagnostic.query = gs_query_execute::Diagnostic { status: info.status, subcode: info.subcode,
            required: info.required, available: info.available,
            native_status: info.native_status, error: gs_native::Error { code: info.native_status,
                platform_code: info.platform_code, cleanup_platform_code: info.native_cleanup_code },
            secondary: info.cleanup_status, secondary_subcode: info.secondary_subcode,
            secondary_native_status: info.secondary_native_status,
            secondary_error: gs_native::Error { code: info.secondary_native_status, platform_code: info.secondary_platform_code } };
    }
    // close_execution returns the cumulative packet already in the statement.
    // Copy its secondary lane, never retain its propagated primary as cleanup.
    let closed = close_execution(h);
    if info.cleanup_status == 0 {
        info.cleanup_status = closed.secondary; info.secondary_subcode = closed.secondary_subcode;
        info.secondary_native_status = closed.secondary_native_status; info.secondary_platform_code = closed.secondary_error.platform_code;
    }
    info = abort_pending(h,info);
    let cleared = gs_statement_pool::clear_output(gs_engine_runtime::statements,gs_engine_runtime::broker,h);
    if info.cleanup_status == 0 { info.cleanup_status = cleared; }
    s.state = gs_statement_pool::ERROR; return Result { info: info };
}
fn control(h: gs_statement_pool::Handle) -> Result {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    var callbacks = context(s.connection); var value = gs_engine_transaction::Result {};
    if s.control_kind == gs_engine_prepare::BEGIN {
        value = gs_engine_transaction::begin(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,s.work,s.polling,s.io);
    } else if s.control_kind == gs_engine_prepare::COMMIT {
        value = gs_engine_transaction::commit(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,
            gs_engine_runtime::tracker,s.work,s.polling,s.io,callbacks,deferred,verify);
    } else if s.control_kind == gs_engine_prepare::ROLLBACK {
        value = gs_engine_transaction::rollback(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,
            s.work,s.polling,s.io,callbacks,verify);
    } else {
        let viewed = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,gs_engine_runtime::current_plan);
        if viewed != 0 { return failed(h,gs_error::Info { status: viewed, phase: gs_error::EXECUTE }); }
        let name = gs_catalog::Name { bytes: gs_engine_runtime::current_plan.bytes[s.control_name.start..s.control_name.start + s.control_name.count], quoted: true };
        if s.control_kind == gs_engine_prepare::SAVEPOINT {
            value = gs_engine_transaction::savepoint(gs_engine_runtime::transactions,gs_engine_runtime::transaction_accounting,gs_engine_runtime::broker,
                c.transaction,c,gs_engine_runtime::pager,name,s.work,s.polling,s.io);
        } else if s.control_kind == gs_engine_prepare::ROLLBACK_TO {
            value = gs_engine_transaction::rollback_to(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,
                name,s.work,s.polling,s.io,callbacks,verify);
        } else if s.control_kind == gs_engine_prepare::RELEASE {
            value = gs_engine_transaction::release(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,name,s.work,s.polling,s.io);
        } else { return failed(h,gs_error::Info { status: gs_memory::MISUSE, phase: gs_error::EXECUTE }); }
    }
    let phase = if s.control_kind == gs_engine_prepare::COMMIT { gs_error::COMMIT } else if s.control_kind == gs_engine_prepare::ROLLBACK ||
        s.control_kind == gs_engine_prepare::ROLLBACK_TO { gs_error::ROLLBACK } else { gs_error::EXECUTE };
    let info = transaction(value,callbacks,phase);
    if info.status != 0 { return failed(h,info); } s.state = gs_statement_pool::DONE; return Result { info: info, done: true };
}
fn next_returning(h: gs_statement_pool::Handle) -> Result {
    let effect = gs_engine_runtime::statements.contexts[h.index].write_effect;
    let output = gs_engine_mutation::pull(h); var info = query(output.diagnostic); info.effect = effect;
    if info.status != 0 { return failed(h,info); }
    return Result { info: info, done: output.done };
}
fn run(h: gs_statement_pool::Handle, batch_rows: u64 = 0) -> Result {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    // A page-capacity refusal belongs to this execution only. Meter and I/O
    // handoffs within it (including undo) must not discard the primary packet.
    if gs_pager::valid(gs_engine_runtime::pager,c.database) {
        gs_engine_runtime::pager.databases[c.database].admission = gs_pager::AdmissionFailure {};
    }
    if s.control_kind != gs_engine_prepare::ROLLBACK {
        let generation = gs_engine_query::generations(h.index);
        if generation != 0 { return failed(h,gs_error::Info { status: generation, phase: gs_error::EXECUTE }); }
        let ti = gs_transaction_pool::index(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction);
        if ti >= 0 && (gs_engine_runtime::transactions.slots[ti].state.rollback_only || gs_engine_runtime::transactions.slots[ti].state.visibility_pending) {
            return failed(h,gs_error::Info { status: gs_memory::BUSY, phase: gs_error::EXECUTE });
        }
    }
    if s.kind == gs_parser::QUERY {
        if s.cursor.pool == 0 {
            let opened = gs_engine_query::open(h,s.execution_options); let info = query(opened.diagnostic);
            if info.status != 0 { return failed(h,info); }
        }
        let pulled = gs_engine_query::pull(h,s.source_options,s.host_policy,batch_rows); let info = query(pulled.diagnostic);
        if info.status != 0 { return failed(h,info); } return Result { info: info, done: pulled.done };
    }
    if s.kind == gs_parser::EXPLAIN {
        let output = gs_engine_administration::step_explain(h); let info = query(output.diagnostic);
        if info.status != 0 { return failed(h,info); } return Result { info: info, done: output.done };
    }
    if s.returning_active { return next_returning(h); }
    if c.native.cursors != 0 { return failed(h,gs_error::Info { status: gs_memory::BUSY, subcode: gs_error::ACTIVE_CURSOR, phase: gs_error::EXECUTE }); }
    if c.native.backup != 0 { return failed(h,gs_error::Info { status: gs_memory::BUSY, subcode: gs_error::BACKUP, phase: gs_error::EXECUTE }); }
    if s.kind != gs_parser::TRANSACTION && (c.native.readonly || c.native.immutable || gs_engine_runtime::pager.databases[c.database].readonly) {
        return failed(h,gs_error::Info { status: 1008, phase: gs_error::EXECUTE });
    }
    let ensured = ensure_transaction(s.connection);
    if ensured != 0 { return failed(h,gs_error::Info { status: ensured, phase: gs_error::EXECUTE }); }
    if s.kind == gs_parser::TRANSACTION { return control(h); }
    var callbacks = context(s.connection);
    let begun = gs_engine_transaction::begin_write(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,
        gs_engine_runtime::pager,s.work,s.polling,s.io); update_pending(h);
    if begun.status != 0 { return failed(h,transaction(begun,callbacks,gs_error::EXECUTE)); }
    if s.mutation.pool == 0 {
        var utc: i64 = 0; var native_error = gs_native::Error {};
        let captured = gs_native::utc_clock(utc,native_error);
        if captured != 0 { return failed(h,gs_error::Info { status: gs_polling::IO, phase: gs_error::EXECUTE,
            native_status: captured, platform_code: native_error.platform_code }); }
        let clocked = gs_builtin::capture_statement_clock(s.clock,utc);
        if clocked != 0 { return failed(h,gs_error::Info { status: clocked, phase: gs_error::EXECUTE }); }
    }
    var info = gs_error::Info { phase: gs_error::EXECUTE };
    if s.mutation.pool != 0 {
        let changed = gs_engine_mutation::execute(h); info = query(changed.diagnostic);
    } else if s.ddl.pool != 0 {
        let changed = gs_engine_ddl::execute(s.connection,s.ddl,s.work,s.polling,s.io,s.clock,s.ddl_spill,s.execution_options);
        info = query(gs_query_execute::temporary(changed.spill));
        info.status = changed.status; if changed.subcode != 0 { info.subcode = changed.subcode; }
        if changed.cleanup_status != 0 { info.cleanup_status = changed.cleanup_status; }
        info.object = changed.object;
        info.constraint = changed.constraint; info.row = changed.row;
        if changed.node >= 0 || changed.end > changed.start { info.start = changed.start; info.end = changed.end; }
    } else if s.kind == gs_parser::ANALYZE {
        let analyzed = gs_engine_administration::analyze(h); info.status = analyzed.status; info.subcode = analyzed.subcode;
        info.cleanup_status = analyzed.cleanup_status; info.object = analyzed.object; info.constraint = analyzed.constraint; info.row = analyzed.row;
    } else { info.status = gs_memory::MISUSE; }
    if info.status != 0 { return failed(h,info); }
    let committed = gs_engine_transaction::finish_write(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,c,
        gs_engine_runtime::pager,gs_engine_runtime::tracker,s.work,s.polling,s.io,callbacks,deferred,verify); update_pending(h);
    let outcome = transaction(committed,callbacks,gs_error::COMMIT);
    // Output reads and Arrow export can fail independently of a completed
    // write. Keep the outcome apart from the mutable last diagnostic.
    if outcome.status == 0 || outcome.effect == gs_recovery::COMMITTED { s.write_effect = outcome.effect; }
    if outcome.status != 0 { return failed(h,outcome); }
    if s.mutation.pool != 0 {
        let activated = gs_engine_mutation::activate(h); info = query(activated.diagnostic);
        if info.status != 0 { return failed(h,info); }
        if !activated.done { return next_returning(h); }
    }
    s.state = gs_statement_pool::DONE; return Result { info: outcome, done: true };
}
