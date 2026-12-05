import .engine_statement;
import .engine_observation;
namespace gs_engine_convenience;


const EACH_AUTOCOMMIT: u32 = 1;
const ATOMIC: u32 = 2;
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0,
    failed_index: u64 = 18446744073709551615, completed: u64 = 0, affected_rows: u64 = 0,
    transaction: gs_engine_transaction::Result = gs_engine_transaction::Result {}
}

fn execute(statement: gs_runtime::Handle) -> Result {
    let columns = gs_engine_statement::column_count(statement);
    if columns.status != 0 { return Result { status: columns.status }; }
    if columns.count != 0 { return Result { status: gs_memory::MISUSE }; }
    let status = gs_engine_statement::step(statement);
    if status != 2 { return Result { status: if status == 1 || status == 0 { gs_memory::MISUSE } else { status } }; }
    let affected = gs_engine_statement::affected_rows(statement);
    return Result { status: affected.status, completed: if affected.status == 0 { 1 as u64 } else { 0 as u64 }, affected_rows: affected.count };
}

fn observation_failure(statement: gs_runtime::Handle, value: gs_error::Info) -> i32 {
    var info = value;
    info.effect = gs_runtime::diagnostic(gs_engine_runtime::runtime,statement,gs_runtime::STATEMENT).effect;
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,statement,gs_runtime::STATEMENT,info);
    return if info.status != 0 { info.status } else { remembered };
}

fn reset_input(statement: gs_runtime::Handle) -> i32 {
    let i = gs_engine_statement::context_index(statement); if i < 0 { return gs_memory::MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[i]; let h = gs_engine_statement::pool_handle(i);
    let observed = gs_engine_observation::begin(h,gs_statement_metrics::CLEANUP);
    if observed.info.status != 0 { return observation_failure(statement,observed.info); }
    let ended = gs_engine_execution::close_execution(h);
    var info = gs_engine_execution::query(ended,gs_error::CLEANUP);
    if info.status == 0 { info = gs_engine_execution::abort_pending(h,info); }
    if info.status == 0 {
        let work = s.work; let polling = s.polling; let io = s.io; let metrics = s.metrics; let ready = s.budget_ready;
        info.status = gs_statement_pool::reset(gs_engine_runtime::statements,gs_engine_runtime::broker,h);
        s.work = work; s.polling = polling; s.io = io; s.metrics = metrics; s.budget_ready = ready;
        if info.status == 0 { gs_engine_statement::readiness(i); }
    }
    info = gs_engine_observation::retain(info,gs_engine_observation::finish(h,observed));
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,statement,gs_runtime::STATEMENT,info);
    return if info.status != 0 { info.status } else { remembered };
}

fn execute_many<Inputs,Bind: fn(gs_runtime::Handle,Inputs,u64) -> i32>(
    h: gs_runtime::Handle, input: Inputs, count: u64, mode: u32) -> Result {
    let si = gs_engine_statement::context_index(h); if si < 0 { return Result { status: gs_memory::MISUSE }; }
    var context = gs_engine_execution::context(gs_engine_runtime::statements.contexts[si].connection);
    var result = run_many(h,input,count,if mode == 0 { ATOMIC } else { mode },context,Bind);
    var info = gs_runtime::diagnostic(gs_engine_runtime::runtime,h,gs_runtime::STATEMENT);
    if mode != EACH_AUTOCOMMIT &&
       (result.transaction.status != 0 || result.transaction.effect != gs_recovery::UNCHANGED || result.transaction.cleanup_status != 0) {
        let projected = gs_engine_execution::transaction(result.transaction,context,gs_error::EXECUTE);
        info.effect = projected.effect;
        if info.subcode == 0 { info.subcode = projected.subcode; }
        if info.object == 0 { info.object = projected.object; }
        if info.constraint == 0 { info.constraint = projected.constraint; info.row = projected.row; }
        if info.native_status == 0 { info.native_status = projected.native_status; info.platform_code = projected.platform_code; }
        if info.native_cleanup_code == 0 { info.native_cleanup_code = projected.native_cleanup_code; }
        if info.cleanup_status == 0 { info.cleanup_status = projected.cleanup_status; }
        if info.rollback_status == 0 { info.rollback_status = projected.rollback_status; }
        if info.restore_status == 0 { info.restore_status = projected.restore_status; }
        if info.thaw_status == 0 { info.thaw_status = projected.thaw_status; }
        if info.secondary_native_status == 0 {
            info.secondary_native_status = projected.secondary_native_status;
            info.secondary_platform_code = projected.secondary_platform_code;
        }
    }
    info.status = result.status; info.phase = gs_error::EXECUTE;
    if info.cleanup_status == 0 { info.cleanup_status = result.cleanup_status; }
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,h,gs_runtime::STATEMENT,info);
    if result.cleanup_status == 0 { result.cleanup_status = remembered; }
    if result.status == 0 { result.status = remembered; }
    return result;
}
fn run_many<Inputs,Bind: fn(gs_runtime::Handle,Inputs,u64) -> i32>(
    statement: gs_runtime::Handle, input: Inputs, count: u64, mode: u32, context: gs_engine_execution::Context&) -> Result {

    if mode != EACH_AUTOCOMMIT && mode != ATOMIC { return Result { status: gs_memory::MISUSE }; }
    let columns = gs_engine_statement::column_count(statement);
    if columns.status != 0 { return Result { status: columns.status }; }
    if columns.count != 0 { return Result { status: gs_memory::MISUSE }; }
    let si = gs_engine_statement::context_index(statement); if si < 0 { return Result { status: gs_memory::MISUSE }; }
    let s .= gs_engine_runtime::statements.contexts[si];
    if s.kind == gs_parser::TRANSACTION || !gs_engine_statement::inactive(s) { return Result { status: gs_memory::MISUSE }; }
    let ci = gs_connection_pool::connection_index(gs_engine_runtime::connections,gs_engine_runtime::broker,s.connection);
    if ci < 0 { return Result { status: gs_memory::MISUSE }; }
    let c .= gs_engine_runtime::connections.contexts[ci];
    if count == 0 { return Result {}; }
    if c.transaction.pool == 0 {
        let allocated = gs_transaction_pool::allocate(gs_engine_runtime::transactions,gs_engine_runtime::transaction_accounting,
            gs_engine_runtime::broker,s.connection.owner);
        if allocated.status != 0 { return Result { status: allocated.status }; }
        c.transaction = allocated.handle;
    }
    let ti = gs_transaction_pool::index(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction);
    if ti < 0 { return Result { status: gs_memory::MISUSE }; }
    if mode == EACH_AUTOCOMMIT && gs_engine_runtime::transactions.slots[ti].state.active {
        return Result { status: gs_memory::MISUSE };
    }
    let observed = gs_engine_observation::begin(gs_engine_statement::pool_handle(si),gs_statement_metrics::EXECUTION);
    if observed.info.status != 0 { return Result { status: observation_failure(statement,observed.info) }; }
    var result = Result {};
    result.status = reset_input(statement);
    if result.status == 0 { result.status = gs_engine_statement::begin_budget(si); }
    var scope = gs_engine_transaction::ManyScope {};
    if result.status == 0 && mode == ATOMIC {
        result.transaction = gs_engine_transaction::begin_many(gs_engine_runtime::transactions,gs_engine_runtime::transaction_accounting,
            gs_engine_runtime::broker,c.transaction,c,gs_engine_runtime::pager,s.work,s.polling,s.io,scope);
        result.status = result.transaction.status;
    }
    var row: u64 = 0;
    while row < count && result.status == 0 {
        if row != 0 {
            result.status = reset_input(statement);
            if result.status == 0 { result.status = gs_engine_statement::begin_budget(si); }
        }
        if result.status == 0 { result.status = Bind(statement,input,row); }
        if result.status == 0 {
            let executed = execute(statement); result.status = executed.status;
            if result.status == 0 {
                result.completed += 1;
                if executed.affected_rows > 18446744073709551615 - result.affected_rows { result.status = 1005; }
                else { result.affected_rows += executed.affected_rows; }
            }
        }
        if result.status != 0 { result.failed_index = row; }
        row += 1;
    }
    if result.status == 0 && scope.active {
        result.transaction = gs_engine_transaction::finish_many(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,
            c,gs_engine_runtime::pager,gs_engine_runtime::tracker,s.work,s.polling,s.io,context,scope,gs_engine_execution::deferred,gs_engine_execution::verify);
        result.status = result.transaction.status; result.cleanup_status = result.transaction.cleanup_status;
    }
    if result.status != 0 && scope.active && !result.transaction.retired &&
       result.transaction.effect != gs_recovery::UNKNOWN && result.transaction.effect != gs_recovery::COMMITTED {
        var primary = result.transaction; primary.status = result.status;
        result.transaction = gs_engine_transaction::fail_many(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,
            c,gs_engine_runtime::pager,s.work,s.polling,s.io,context,scope,primary,gs_engine_execution::verify);
        if result.cleanup_status == 0 { result.cleanup_status = result.transaction.cleanup_status; }
    }
    let sampled = gs_engine_observation::finish(gs_engine_statement::pool_handle(si),observed);
    var diagnostic = gs_runtime::diagnostic(gs_engine_runtime::runtime,statement,gs_runtime::STATEMENT);
    diagnostic.status = result.status; diagnostic.phase = gs_error::EXECUTE;
    if mode == ATOMIC { diagnostic.effect = result.transaction.effect; }
    diagnostic.cleanup_status = result.cleanup_status;
    diagnostic = gs_engine_observation::retain(diagnostic,sampled);
    result.status = diagnostic.status; result.cleanup_status = diagnostic.cleanup_status;
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,statement,gs_runtime::STATEMENT,diagnostic);
    if result.status == 0 { result.status = remembered; } else if result.cleanup_status == 0 { result.cleanup_status = remembered; }
    return result;
}

fn query<Inputs,Bind: fn(gs_runtime::Handle,Inputs,u64) -> i32>(connection: gs_runtime::Handle,
    sql: const u8[:], input: Inputs) -> gs_engine_statement::Result {
    var result = gs_engine_statement::prepare(connection,sql);
    if result.status != 0 { return result; }
    let columns = gs_engine_statement::column_count(result.handle);
    var status = if columns.status != 0 { columns.status } else if columns.count == 0 { gs_memory::MISUSE } else { 0 };
    if status == 0 { status = Bind(result.handle,input,0); }
    if status == 0 { status = gs_engine_statement::step(result.handle); }
    if status >= 1001 {
        var info = gs_engine_statement::error_info(result.handle);
        if info.status != status { info = gs_error::Info { status: status, phase: gs_error::BIND }; }
        let ended = gs_engine_statement::finalize(result.handle);
        if info.cleanup_status == 0 { info.cleanup_status = ended.status; }
        result.cleanup_status = info.cleanup_status;
        let remembered = gs_runtime::remember(gs_engine_runtime::runtime,connection,gs_runtime::CONNECTION,info);
        if remembered != 0 { status = remembered; }
        else if result.handle.object_id != 0 {
            let stored = gs_runtime::remember(gs_engine_runtime::runtime,result.handle,gs_runtime::STATEMENT,info);
            if stored != 0 { status = stored; }
        }
    }
    result.status = status;
    return result;
}
