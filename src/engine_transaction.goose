import .transaction_pool;
import .connection_pool;
import .operation;
namespace gs_engine_transaction;

// PDF §§8,12,13,17,18: page-image undo stays entirely in gs_pager; this
// coordinator owns only SQL state/names. Deferred checks MUST inspect the final
// visible transaction through the required typed engine callback, not host SQL.
// State-machine precedent: https://www.sqlite.org/lang_transaction.html and
// https://www.sqlite.org/lang_savepoint.html . Undo cost is O(discarded versions
// + restored catalog); savepoint lookup O(depth * name bytes), O(1) scratch.
// No helper begins an operation or refreshes work, polling, or native-I/O limits.
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, rollback_status: i32 = 0,
    restore_status: i32 = 0, thaw_status: i32 = 0,
    effect: i32 = gs_recovery::UNCHANGED,
    native_status: i32 = 0, error: gs_native::Error = gs_native::Error {},
    polling: gs_polling::Native = gs_polling::Native {},
    recovery: gs_recovery::Result = gs_recovery::Result {},
    accounting: gs_native_budget::Result = gs_native_budget::Result {},
    handle_cleanup: gs_native_budget::Result = gs_native_budget::Result {},
    cleanup_pending: bool = false, rollback_only: bool = false, retired: bool = false
}
fn preflight(p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: const gs_connection_pool::Context&, s: gs_pager::Store&, cleanup: bool = false, rollback: bool = false, write: bool = false) -> i32 {
    let guarded = gs_host_native::api_guard(); if guarded != 0 { return guarded; }
    let i = gs_transaction_pool::index(p,b,h);
    if i < 0 || p.slots[i].state.thread != gs_native::thread_identity() || c.database < 0 || c.database >= s.databases.len ||
       !c.session.initialized || c.session.db != c.database || !gs_memory::same(s.databases[c.database].owner,h.owner) || s.retired ||
       s.databases[c.database].closed { return gs_memory::MISUSE; }
    if !c.memory && !gs_connection_io::guarded(c.native) { return gs_memory::MISUSE; }
    let state .= p.slots[i].state; let d .= s.databases[c.database];
    if !cleanup && (state.retired || c.retiring || d.retired || c.native.recovery.retired) { return gs_recovery::RECOVERY_REQUIRED; }
    if state.committing { return gs_memory::BUSY; }
    if c.native.cursors != 0 || c.native.backup != 0 { return gs_memory::BUSY; }
    if !cleanup && state.rollback_only && !rollback { return gs_memory::MISUSE; }
    if !cleanup && state.visibility_pending && !rollback { return gs_memory::BUSY; }
    if !cleanup && c.native.pending_handle != 0 { return gs_memory::BUSY; }
    if write && (d.readonly || c.native.readonly) { return 1008; }
    if write && (d.cleanup_pending || c.native.recovery.cleanup_pending || c.native.recovery.cleanup_owned || c.native.recovery.pending_handle != 0) { return gs_memory::BUSY; }
    return 0;
}
fn install(s: gs_pager::Store&, db: i64, work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, poll: bool = true) -> i32 {
    let status = gs_pager::set_operation(s,db,work,polling,io); if status != 0 { return status; }
    if poll && !gs_pager::poll_operation(s,db) { return s.databases[db].work.status; }
    if poll && !gs_pager::spend(s,db,1) { return s.databases[db].work.status; }
    return 0;
}
fn copy_operation(s: gs_pager::Store&, db: i64, work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) {
    let operation = gs_pager::operation(s,db); work = operation.work; polling = operation.polling; io = operation.io;
}
fn observed(p: gs_transaction_pool::Pool&, h: gs_transaction_pool::Handle, c: const gs_connection_pool::Context&,
    s: gs_pager::Store&, work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, value: Result) -> Result {
    copy_operation(s,c.database,work,polling,io);
    var result = value; result.polling = polling;
    if result.native_status == 0 { result.native_status = s.databases[c.database].native_status; result.error = s.databases[c.database].native_error; }
    if result.native_status == 0 && polling.native_status != 0 { result.native_status = polling.native_status; result.error = polling.error; }
    let state .= p.slots[h.index].state;
    result.rollback_only = state.rollback_only; result.retired = state.retired || s.databases[c.database].retired || c.native.recovery.retired;
    result.cleanup_pending = state.visibility_pending || s.databases[c.database].cleanup_pending ||
        c.native.recovery.cleanup_pending || c.native.recovery.cleanup_owned || c.native.recovery.pending_handle != 0 || c.native.pending_handle != 0;
    return result;
}
fn retire(p: gs_transaction_pool::Pool&, h: gs_transaction_pool::Handle, c: gs_connection_pool::Context&, s: gs_pager::Store&) {
    p.slots[h.index].state.retired = true; c.retiring = true; s.databases[c.database].retired = true;
    if !c.memory { c.native.state = gs_connection_io::RETIRED; c.native.recovery.retired = true; }
}
fn restore<C,Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, context: C&, result: Result&) {
    let status = gs_catalog::restore_visibility(s,b,c.session,c.cache,context,Verify);
    result.restore_status = status;
    if status != 0 {
        c.cache.valid = false; p.slots[h.index].state.visibility_pending = true; p.slots[h.index].state.rollback_only = true;
        if result.cleanup_status == 0 { result.cleanup_status = status; }
        if status == gs_memory::MISUSE || status == gs_pager::CORRUPT { retire(p,h,c,s); }
    } else { p.slots[h.index].state.visibility_pending = false; }
}
fn end_transaction(p: gs_transaction_pool::Pool&, h: gs_transaction_pool::Handle) {
    gs_transaction_pool::remove_marks(p,h.index,-1);
    let state .= p.slots[h.index].state; state.active = false; state.explicit = false; state.statement = false;
    if !state.visibility_pending { state.rollback_only = false; }
}
fn begin(p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> Result {
    let checked = preflight(p,b,h,c,s); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if state.active || state.statement || s.databases[c.database].active { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 { return observed(p,h,c,s,work,polling,io,Result { status: ready }); }
    // Native readonly controls have a real logical transaction but never set
    // pager.active: writable()/begin() retain their physical readonly guards.
    let status = if s.databases[c.database].readonly { 0 } else { gs_pager::begin(s,b,c.database) };
    if status == 0 { state.active = true; state.explicit = true; }
    return observed(p,h,c,s,work,polling,io,Result { status: status,
        effect: if status == 0 { gs_recovery::TRANSACTION_OPEN } else { gs_recovery::UNCHANGED } });
}
fn begin_write(p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> Result {
    let checked = preflight(p,b,h,c,s,false,false,true); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if state.statement || (state.active != s.databases[c.database].active) { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 { return observed(p,h,c,s,work,polling,io,Result { status: ready }); }
    let implicit = !state.active;
    if implicit {
        let status = gs_pager::begin(s,b,c.database);
        if status != 0 { return observed(p,h,c,s,work,polling,io,Result { status: status }); }
        state.active = true; state.explicit = false;
    }
    let status = gs_pager::begin_statement(s,b,c.database);
    var result = Result { status: status, effect: gs_recovery::TRANSACTION_OPEN };
    if status == 0 { state.statement = true; }
    else if implicit {
        result.rollback_status = gs_pager::rollback(s,b,c.database); result.cleanup_status = result.rollback_status;
        if result.rollback_status != 0 { retire(p,h,c,s); } else { end_transaction(p,h); result.effect = gs_recovery::TRANSACTION_ROLLED_BACK; }
    }
    return observed(p,h,c,s,work,polling,io,result);
}
// Preserve the execution error and all cleanup outcomes separately. Undo is
// ownership-only bounded cleanup, even if the statement exhausted its meter.
fn fail_write<C,Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&,
    context: C&, primary: Result) -> Result {
    let checked = preflight(p,b,h,c,s,true);
    if checked != 0 { var failure = primary; failure.cleanup_status = checked; return failure; }
    let state .= p.slots[h.index].state;
    if state.retired || s.databases[c.database].retired || !state.statement { var failure = primary; failure.cleanup_status = gs_memory::MISUSE; return failure; }
    let configured = install(s,c.database,work,polling,io,false);
    if configured != 0 { var failure = primary; failure.cleanup_status = configured; return failure; }
    var result = primary;
    result.rollback_status = gs_pager::rollback_statement(s,b,c.database);
    if result.rollback_status != 0 { result.cleanup_status = result.rollback_status; retire(p,h,c,s); return observed(p,h,c,s,work,polling,io,result); }
    state.statement = false;
    if state.explicit { result.effect = gs_recovery::STATEMENT_ROLLED_BACK; }
    else {
        result.rollback_status = gs_pager::rollback(s,b,c.database);
        if result.rollback_status != 0 { result.cleanup_status = result.rollback_status; retire(p,h,c,s); return observed(p,h,c,s,work,polling,io,result); }
        end_transaction(p,h); result.effect = gs_recovery::TRANSACTION_ROLLED_BACK;
    }
    restore(p,b,h,c,s,context,result,Verify);
    return observed(p,h,c,s,work,polling,io,result);
}
fn rollback<C,Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, context: C&) -> Result {
    let checked = preflight(p,b,h,c,s,false,true); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if (!state.active && !state.visibility_pending) || state.statement { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 { return observed(p,h,c,s,work,polling,io,Result { status: ready }); }
    var result = Result {};
    if s.databases[c.database].active { result.rollback_status = gs_pager::rollback(s,b,c.database); }
    if result.rollback_status != 0 { result.status = result.rollback_status; retire(p,h,c,s); }
    else {
        end_transaction(p,h); result.effect = gs_recovery::TRANSACTION_ROLLED_BACK;
        restore(p,b,h,c,s,context,result,Verify); result.status = result.restore_status;
        if result.restore_status == 0 { state.rollback_only = false; }
    }
    return observed(p,h,c,s,work,polling,io,result);
}
// A recoverable transaction-wide owner failure must explicitly request this
// state. Ordinary SQL/constraint failures never poison a restored transaction.
fn mark_rollback_only(p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle) -> i32 {
    let i = gs_transaction_pool::index(p,b,h);
    if i < 0 || p.slots[i].state.thread != gs_native::thread_identity() || !p.slots[i].state.active ||
       p.slots[i].state.retired || p.slots[i].state.committing { return gs_memory::MISUSE; }
    p.slots[i].state.rollback_only = true; return 0;
}
fn savepoint(p: gs_transaction_pool::Pool&, a: gs_transaction_pool::Accounting&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, name: gs_catalog::Name,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> Result {
    let checked = preflight(p,b,h,c,s); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if !state.active || !state.explicit || state.statement { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 { return observed(p,h,c,s,work,polling,io,Result { status: ready }); }
    let d .= s.databases[c.database]; var loader = gs_pager::Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    var normalized: u8[1024] = [0;1024];
    let parsed = gs_catalog::normalize_name_metered(name,normalized,d.work,loader,gs_pager::poll_loader);
    if parsed.status != 0 { return observed(p,h,c,s,work,polling,io,Result { status: parsed.status }); }
    if !gs_pager::spend(s,c.database,parsed.bytes as u64) { return observed(p,h,c,s,work,polling,io,Result { status: d.work.status }); }
    let prepared = gs_transaction_pool::prepare_mark(p,a,b,h);
    if prepared.status != 0 { return observed(p,h,c,s,work,polling,io,Result { status: prepared.status }); }
    let key = state.next_mark;
    let status = if d.readonly { 0 } else { gs_pager::savepoint(s,b,c.database,key) };
    if status == 0 {
        let mark .= p.marks[prepared.index]; mark.key = key; mark.length = parsed.bytes;
        mark.name[..parsed.bytes].move_from(normalized[..parsed.bytes]); mark.previous = state.head; state.head = prepared.index;
        state.next_mark = if key == gs_vector_pool::MAX_GENERATION { 0 } else { key + 1 };
    } else { gs_transaction_pool::recycle_mark(p,h.index,prepared.index); }
    return observed(p,h,c,s,work,polling,io,Result { status: status, effect: gs_recovery::TRANSACTION_OPEN });
}
struct Found { status: i32 = 0, index: i64 = -1 }
fn find(p: gs_transaction_pool::Pool&, h: gs_transaction_pool::Handle, s: gs_pager::Store&, db: i64, name: gs_catalog::Name) -> Found {
    let d .= s.databases[db]; var loader = gs_pager::Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    var normalized: u8[1024] = [0;1024]; let parsed = gs_catalog::normalize_name_metered(name,normalized,d.work,loader,gs_pager::poll_loader);
    if parsed.status != 0 { return Found { status: parsed.status }; }
    var mark = p.slots[h.index].state.head;
    while mark >= 0 {
        if !gs_pager::spend(s,db,1) { return Found { status: d.work.status }; }
        let entry .= p.marks[mark];
        if gs_catalog::equal_metered(entry.name[..entry.length],normalized[..parsed.bytes],d.work,loader,gs_pager::poll_loader) { return Found { index: mark }; }
        if d.work.status != 0 { return Found { status: d.work.status }; }
        mark = entry.previous;
    }
    return Found { status: gs_memory::MISUSE };
}
fn rollback_to<C,Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, name: gs_catalog::Name,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, context: C&) -> Result {
    let checked = preflight(p,b,h,c,s); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if !state.active || !state.explicit || state.statement { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 { return observed(p,h,c,s,work,polling,io,Result { status: ready }); }
    let found = find(p,h,s,c.database,name);
    if found.status != 0 { return observed(p,h,c,s,work,polling,io,Result { status: found.status }); }
    let status = if s.databases[c.database].readonly { 0 } else { gs_pager::rollback_to(s,b,c.database,p.marks[found.index].key) };
    var result = Result { status: status, rollback_status: status, effect: gs_recovery::TRANSACTION_OPEN };
    if status == 0 {
        gs_transaction_pool::remove_marks(p,h.index,found.index);
        restore(p,b,h,c,s,context,result,Verify); result.status = result.restore_status;
    } else { retire(p,h,c,s); }
    return observed(p,h,c,s,work,polling,io,result);
}
fn release(p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, name: gs_catalog::Name,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> Result {
    let checked = preflight(p,b,h,c,s); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if !state.active || !state.explicit || state.statement { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 { return observed(p,h,c,s,work,polling,io,Result { status: ready }); }
    let found = find(p,h,s,c.database,name);
    if found.status != 0 { return observed(p,h,c,s,work,polling,io,Result { status: found.status }); }
    let status = if s.databases[c.database].readonly { 0 } else { gs_pager::release(s,b,c.database,p.marks[found.index].key) };
    if status == 0 { gs_transaction_pool::remove_marks(p,h.index,p.marks[found.index].previous); } else { retire(p,h,c,s); }
    return observed(p,h,c,s,work,polling,io,Result { status: status, effect: gs_recovery::TRANSACTION_OPEN });
}
fn commit_transaction<C,Deferred: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&) -> i32,
    Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, tracker: gs_native_budget::Tracker&,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, context: C&) -> Result {
    let state .= p.slots[h.index].state;
    let visible = gs_catalog::view(c.cache);
    let checked = Deferred(context,s,b,c.database,visible);
    var result = Result { status: checked, effect: gs_recovery::TRANSACTION_OPEN };
    if checked != 0 {
        if !state.explicit {
            result.rollback_status = gs_pager::rollback(s,b,c.database); result.cleanup_status = result.rollback_status;
            if result.rollback_status != 0 { retire(p,h,c,s); }
            else { end_transaction(p,h); result.effect = gs_recovery::TRANSACTION_ROLLED_BACK; restore(p,b,h,c,s,context,result,Verify); }
        }
        return observed(p,h,c,s,work,polling,io,result);
    }
    // Empty and logical readonly transactions never manufacture state-page
    // writes, bump commit sequence, or demand a durable-adapter qualification.
    if s.databases[c.database].dirty_head < 0 {
        if s.databases[c.database].active { result.status = gs_pager::rollback(s,b,c.database); }
        if result.status == 0 { end_transaction(p,h); result.effect = gs_recovery::COMMITTED; }
        else { retire(p,h,c,s); }
        return observed(p,h,c,s,work,polling,io,result);
    }
    state.committing = true;
    if c.memory {
        result.status = gs_pager::commit(s,b,c.database);
        if result.status == 0 { end_transaction(p,h); result.effect = gs_recovery::COMMITTED; }
        else if state.explicit {
            if s.databases[c.database].frozen { result.thaw_status = gs_pager::thaw(s,b,c.database); result.cleanup_status = result.thaw_status; }
            if result.thaw_status != 0 { retire(p,h,c,s); }
        } else {
            result.rollback_status = gs_pager::rollback(s,b,c.database); result.cleanup_status = result.rollback_status;
            if result.rollback_status != 0 { retire(p,h,c,s); }
            else { end_transaction(p,h); result.effect = gs_recovery::TRANSACTION_ROLLED_BACK; restore(p,b,h,c,s,context,result,Verify); }
        }
    } else {
        copy_operation(s,c.database,work,polling,io);
        var adapter = gs_budget_io::Adapter { broker: b, tracker: tracker, budget: io };
        c.native.recovery.explicit_transaction = state.explicit;
        result.recovery = gs_pager::commit_native(s,b,c.database,adapter,c.native.recovery,work,polling,io);
        result.accounting = adapter.accounting_failure; result.status = result.recovery.status; result.effect = result.recovery.effect;
        result.native_status = result.recovery.native_status; result.error = result.recovery.error;
        if adapter.pending_handle != 0 && adapter.pending_handle != c.native.recovery.pending_handle {
            c.native.pending_handle = adapter.pending_handle;
        }
        if result.status == gs_recovery::COMMIT_UNKNOWN || result.effect == gs_recovery::UNKNOWN ||
           result.effect == gs_recovery::RETIRED || c.native.recovery.retired || s.databases[c.database].retired { retire(p,h,c,s); }
        else if result.effect == gs_recovery::COMMITTED { end_transaction(p,h); }
        else if result.effect == gs_recovery::TRANSACTION_ROLLED_BACK {
            end_transaction(p,h); restore(p,b,h,c,s,context,result,Verify);
        }
    }
    state.committing = false;
    return observed(p,h,c,s,work,polling,io,result);
}
fn commit<C,Deferred: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&) -> i32,
    Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, tracker: gs_native_budget::Tracker&,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, context: C&) -> Result {
    let checked = preflight(p,b,h,c,s); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if !state.active || !state.explicit || state.statement { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 { return observed(p,h,c,s,work,polling,io,Result { status: ready }); }
    return commit_transaction(p,b,h,c,s,tracker,work,polling,io,context,Deferred,Verify);
}
fn finish_write<C,Deferred: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&) -> i32,
    Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, tracker: gs_native_budget::Tracker&,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, context: C&) -> Result {
    let checked = preflight(p,b,h,c,s); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if !state.active || !state.statement { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 {
        copy_operation(s,c.database,work,polling,io);
        return fail_write(p,b,h,c,s,work,polling,io,context,Result { status: ready },Verify);
    }
    let status = gs_pager::commit_statement(s,b,c.database);
    if status != 0 { var result = Result { status: status }; retire(p,h,c,s); return observed(p,h,c,s,work,polling,io,result); }
    state.statement = false;
    if state.explicit { return observed(p,h,c,s,work,polling,io,Result { effect: gs_recovery::TRANSACTION_OPEN }); }
    return commit_transaction(p,b,h,c,s,tracker,work,polling,io,context,Deferred,Verify);
}
fn retry_cleanup(p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, tracker: gs_native_budget::Tracker&,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> Result {
    let checked = preflight(p,b,h,c,s,true); if checked != 0 { return Result { status: checked }; }
    if c.memory { return Result { status: gs_memory::MISUSE }; }
    // Only recovery owns journal removal. In RETIRED it closes owned handles
    // but preserves the authoritative artifact for a subsequent reopen.
    var result = Result {};
    let had_handle = c.native.pending_handle != 0;
    if c.native.pending_handle != 0 {
        result.handle_cleanup = gs_native_budget::close(b,tracker,c.native.pending_handle);
        result.status = gs_host::status_of(result.handle_cleanup,0);
        if result.status != 0 {
            // Handle cleanup is ownership-only; copy the SAME operation state.
            s.databases[c.database].work = work; s.databases[c.database].polling = polling; s.databases[c.database].budget = io;
            return observed(p,h,c,s,work,polling,io,result);
        }
    }
    if !c.native.recovery.cleanup_owned && c.native.recovery.pending_handle == 0 {
        if !had_handle { result.status = gs_memory::MISUSE; }
        s.databases[c.database].work = work; s.databases[c.database].polling = polling; s.databases[c.database].budget = io;
        return observed(p,h,c,s,work,polling,io,result);
    }
    var adapter = gs_budget_io::Adapter { broker: b, tracker: tracker, budget: io };
    result.recovery = gs_pager::retry_cleanup(s,b,c.database,adapter,c.native.recovery,work,polling,io);
    result.status = result.recovery.status; result.effect = result.recovery.effect; result.accounting = adapter.accounting_failure;
    result.native_status = result.recovery.native_status; result.error = result.recovery.error;
    if c.native.recovery.retired { retire(p,h,c,s); }
    return observed(p,h,c,s,work,polling,io,result);
}
// Retry only metadata validation after successful physical undo; never rerun
// SQL or reinitialize the statement's consumed execution budget.
fn retry_visibility<C,Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, context: C&) -> Result {
    let checked = preflight(p,b,h,c,s,false,true); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if !state.visibility_pending || state.statement { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 { return observed(p,h,c,s,work,polling,io,Result { status: ready }); }
    var result = Result { effect: if state.active { gs_recovery::TRANSACTION_OPEN } else { gs_recovery::TRANSACTION_ROLLED_BACK } };
    restore(p,b,h,c,s,context,result,Verify); result.status = result.restore_status;
    if result.status == 0 { state.rollback_only = false; }
    return observed(p,h,c,s,work,polling,io,result);
}

// An API-owned unnamed savepoint cannot collide with SQL savepoint spellings.
// Each input still owns its ordinary statement undo scope. This outer scope
// remains until every input succeeds; no transaction chunking is permitted.
struct ManyScope {
    active: bool = false, started: bool = false,
    mark: i64 = -1, key: u64 = 0, generation: u64 = 0
}
fn begin_many(p: gs_transaction_pool::Pool&, a: gs_transaction_pool::Accounting&, b: gs_memory::Broker&,
    h: gs_transaction_pool::Handle, c: gs_connection_pool::Context&, s: gs_pager::Store&,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, scope: ManyScope&) -> Result {
    if scope.active { return Result { status: gs_memory::MISUSE }; }
    let checked = preflight(p,b,h,c,s); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if state.statement { return Result { status: gs_memory::BUSY }; }
    if !state.active {
        let begun = begin(p,b,h,c,s,work,polling,io);
        if begun.status == 0 { scope = ManyScope { active: true, started: true, generation: h.generation }; }
        return begun;
    }
    if !state.explicit { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 { return observed(p,h,c,s,work,polling,io,Result { status: ready }); }
    let prepared = gs_transaction_pool::prepare_mark(p,a,b,h);
    if prepared.status != 0 { return observed(p,h,c,s,work,polling,io,Result { status: prepared.status }); }
    let key = state.next_mark;
    let status = if s.databases[c.database].readonly { 0 } else { gs_pager::savepoint(s,b,c.database,key) };
    if status == 0 {
        let mark .= p.marks[prepared.index]; mark.key = key; mark.length = 0; mark.previous = state.head;
        state.head = prepared.index; state.next_mark = if key == gs_vector_pool::MAX_GENERATION { 0 } else { key + 1 };
        scope = ManyScope { active: true, mark: prepared.index, key: key, generation: h.generation };
    } else { gs_transaction_pool::recycle_mark(p,h.index,prepared.index); }
    return observed(p,h,c,s,work,polling,io,Result { status: status, effect: gs_recovery::TRANSACTION_OPEN });
}
fn finish_many<C,Deferred: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&) -> i32,
    Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, tracker: gs_native_budget::Tracker&,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, context: C&, scope: ManyScope&) -> Result {
    let checked = preflight(p,b,h,c,s); if checked != 0 { return Result { status: checked }; }
    let state .= p.slots[h.index].state;
    if !scope.active || scope.generation != h.generation || !state.active || state.statement {
        return Result { status: gs_memory::MISUSE };
    }
    if scope.started {
        let result = commit(p,b,h,c,s,tracker,work,polling,io,context,Deferred,Verify);
        if !state.active { scope = ManyScope {}; }
        return result;
    }
    if state.head != scope.mark || p.marks[scope.mark].key != scope.key { return Result { status: gs_memory::MISUSE }; }
    let ready = install(s,c.database,work,polling,io);
    if ready != 0 { return observed(p,h,c,s,work,polling,io,Result { status: ready }); }
    let status = if s.databases[c.database].readonly { 0 } else { gs_pager::release(s,b,c.database,scope.key) };
    if status == 0 {
        gs_transaction_pool::remove_marks(p,h.index,p.marks[scope.mark].previous); scope = ManyScope {};
    } else { retire(p,h,c,s); }
    return observed(p,h,c,s,work,polling,io,Result { status: status, effect: gs_recovery::TRANSACTION_OPEN });
}
fn fail_many<C,Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    p: gs_transaction_pool::Pool&, b: gs_memory::Broker&, h: gs_transaction_pool::Handle,
    c: gs_connection_pool::Context&, s: gs_pager::Store&, work: gs_work::Meter&, polling: gs_polling::Native&,
    io: gs_native::IOBudget&, context: C&, scope: ManyScope&, primary: Result) -> Result {
    let checked = preflight(p,b,h,c,s,true,true);
    if checked != 0 { var result = primary; result.cleanup_status = checked; return result; }
    let state .= p.slots[h.index].state;
    if !scope.active || scope.generation != h.generation || !state.active || state.statement {
        var result = primary; result.cleanup_status = gs_memory::MISUSE; return result;
    }
    var result = primary;
    let configured = install(s,c.database,work,polling,io,false);
    if configured != 0 { result.cleanup_status = configured; return result; }
    if scope.started {
        result.rollback_status = if s.databases[c.database].active { gs_pager::rollback(s,b,c.database) } else { 0 };
        if result.rollback_status == 0 { end_transaction(p,h); scope = ManyScope {}; result.effect = gs_recovery::TRANSACTION_ROLLED_BACK; }
    } else {
        if state.head != scope.mark || p.marks[scope.mark].key != scope.key { result.cleanup_status = gs_memory::MISUSE; return result; }
        if !s.databases[c.database].readonly {
            result.rollback_status = gs_pager::rollback_to(s,b,c.database,scope.key);
            if result.rollback_status == 0 { result.rollback_status = gs_pager::release(s,b,c.database,scope.key); }
        }
        if result.rollback_status == 0 {
            gs_transaction_pool::remove_marks(p,h.index,p.marks[scope.mark].previous); scope = ManyScope {};
            result.effect = gs_recovery::TRANSACTION_OPEN;
        }
    }
    if result.rollback_status != 0 { result.cleanup_status = result.rollback_status; retire(p,h,c,s); }
    else { restore(p,b,h,c,s,context,result,Verify); }
    return observed(p,h,c,s,work,polling,io,result);
}
