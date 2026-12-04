import .engine_statement;
import .engine_transaction;
import .engine_mutation;
import .engine_observation;
namespace gs_engine_c_convenience;

const EACH_AUTOCOMMIT: u32 = 1;
const ATOMIC: u32 = 2;
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0,
    failed_index: u64 = 18446744073709551615, completed: u64 = 0, affected_rows: u64 = 0,
    transaction: gs_engine_transaction::Result = gs_engine_transaction::Result {}
}
// These native functions only inspect/copy the already-validated public input
// records. SQL control flow and every binding/execution remain in this module.
extern fn input_count(pointer: u64, row: u64, out: u64&) -> i32 = "goose_sql_public_many_count";
extern fn input_value(pointer: u64, row: u64, column: u64, out: gs_ffi::Value&) -> i32 = "goose_sql_public_many_value";
extern fn input_copy(pointer: u64, row: u64, column: u64, offset: u64, output: u8[:]) -> i32 = "goose_sql_public_many_copy";
fn bind_name(statement: gs_runtime::Handle, name: const u8[:], value: gs_value::Value) -> i32 {
    let counted = gs_engine_statement::parameter_count(statement); if counted.status != 0 { return counted.status; }
    let si = gs_engine_statement::context_index(statement); if si < 0 { return gs_memory::MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[si];
    for parameter in counted.count {
        let metadata = gs_engine_statement::parameter(statement,parameter as i64 + 1);
        if metadata.status != 0 { return metadata.status; }
        if gs_catalog::equal_metered(metadata.name,name,s.work,s.polling,gs_polling::poll) {
            return gs_engine_statement::bind(statement,parameter as i64 + 1,value);
        }
        if s.work.status != 0 { return s.work.status; }
    }
    return 1003;
}
fn bind_input(statement: gs_runtime::Handle, pointer: u64, row: u64) -> i32 {
    let si = gs_engine_statement::context_index(statement); if si < 0 { return gs_memory::MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[si];
    let expected = gs_engine_statement::parameter_count(statement); if expected.status != 0 { return expected.status; }
    var count: u64 = 0; let described = input_count(pointer,row,count); if described != 0 { return described; }
    if count != expected.count { return gs_memory::MISUSE; }
    for column in count {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
        var raw = gs_ffi::Value {}; let checked = input_value(pointer,row,column,raw); if checked != 0 { return checked; }
        if raw.bytes.size > gs_value::MAX_VALUE_BYTES as u64 { return gs_memory::LIMIT; }
        if raw.bytes.size == 0 {
            let status = gs_engine_statement::bind(statement,column as i64 + 1,gs_value::Value {
                descriptor: raw.descriptor, is_null: raw.is_null != 0, integer: raw.integer, real: raw.real });
            if status != 0 { return status; } continue;
        }
        var lease = gs_host::Lease {};
        let charge = gs_parser::array_storage(raw.bytes.size as i64,0 as u8);
        let admitted = gs_host::admit(gs_engine_runtime::broker,gs_engine_statement::pool_handle(si).owner,gs_memory::QUERY,charge,lease);
        if admitted.status != 0 { return admitted.status; }
        var status: i32 = 0;
        {
            var payload = gs_schema_verify::filled_metered(raw.bytes.size as i64,0 as u8,s.work,s.polling,gs_polling::poll);
            var offset: i64 = 0;
            while offset < payload.len && status == 0 {
                let end = min(payload.len,offset + 1024);
                if !gs_work::spend(s.work,s.polling,(end - offset) as u64,gs_polling::poll) { status = s.work.status; break; }
                status = input_copy(pointer,row,column,offset as u64,payload[offset..end]); offset = end;
            }
            if status == 0 && s.work.status != 0 { status = s.work.status; }
            if status == 0 {
                status = gs_engine_statement::bind(statement,column as i64 + 1,gs_value::Value {
                    descriptor: raw.descriptor, is_null: raw.is_null != 0, integer: raw.integer, real: raw.real, bytes: payload });
            }
        }
        let cleaned = gs_host::release(gs_engine_runtime::broker,lease);
        if cleaned != 0 { s.diagnostic.query = gs_query_execute::retain(s.diagnostic.query,gs_query_execute::Diagnostic { status: status, secondary: cleaned }); }
        if status != 0 { return status; } if cleaned != 0 { return cleaned; }
    }
    return 0;
}
fn execute<Advance: fn(gs_runtime::Handle) -> i32>(statement: gs_runtime::Handle) -> Result {
    let columns = gs_engine_statement::column_count(statement);
    if columns.status != 0 { return Result { status: columns.status }; }
    if columns.count != 0 { return Result { status: gs_memory::MISUSE }; }
    let status = Advance(statement);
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

fn execute_many<Advance: fn(gs_runtime::Handle) -> i32,C,
    Deferred: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&) -> i32,
    Verify: fn(C&,gs_pager::Store&,gs_memory::Broker&,i64,const gs_catalog::View&,const u8[:]) -> i32>(
    statement: gs_runtime::Handle, pointer: u64, count: u64, mode: u32, context: C&) -> Result {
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
        if result.status == 0 { result.status = bind_input(statement,pointer,row); }
        if result.status == 0 {
            let executed = execute(statement,Advance); result.status = executed.status;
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
            c,gs_engine_runtime::pager,gs_engine_runtime::tracker,s.work,s.polling,s.io,context,scope,Deferred,Verify);
        result.status = result.transaction.status; result.cleanup_status = result.transaction.cleanup_status;
    }
    if result.status != 0 && scope.active && !result.transaction.retired &&
       result.transaction.effect != gs_recovery::UNKNOWN && result.transaction.effect != gs_recovery::COMMITTED {
        var primary = result.transaction; primary.status = result.status;
        result.transaction = gs_engine_transaction::fail_many(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction,
            c,gs_engine_runtime::pager,s.work,s.polling,s.io,context,scope,primary,Verify);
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
