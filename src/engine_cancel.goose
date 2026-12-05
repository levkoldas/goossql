import .engine_connection;
namespace gs_engine_cancel;

fn create(out: u64&) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    let result = gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,out);
    return gs_host::status_of(result,0);
}
fn token_busy(token: u64, inactive: bool) -> bool {
    for i in gs_engine_runtime::statements.slots.len {
        if !gs_engine_runtime::statements.slots[i].active { continue; }
        let s .= gs_engine_runtime::statements.contexts[i];
        if s.operation.cancel_token == token && (inactive || s.state == gs_statement_pool::ROW ||
            s.read_counted || s.write_pending || s.returning_active || s.cursor.pool != 0 || s.spill.pool != 0) { return true; }
    }
    if inactive {
        for i in gs_engine_runtime::connections.slots.len {
            if gs_engine_runtime::connections.slots[i].active &&
               gs_engine_runtime::connections.contexts[i].statement_options.operation.cancel_token == token { return true; }
        }
    }
    for record in gs_c_administration_state::directory.records {
        if record.active && record.polling.token == token { return true; }
    }
    return false;
}
fn reset(token: u64, generation: u64&) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    if token == 0 { return gs_memory::MISUSE; }
    if token_busy(token,false) { return gs_memory::BUSY; }
    var error = gs_native::Error {};
    return gs_host::sql_native(gs_native::cancel_reset(token,generation,error));
}
fn destroy(token: u64&) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    if token == 0 { return gs_memory::MISUSE; }
    if token_busy(token,true) { return gs_memory::BUSY; }
    let result = gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token);
    return gs_host::status_of(result,0);
}
fn generation(token: u64, output: u64&) -> i32 {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return guarded; }
    var error = gs_native::Error {};
    return gs_host::sql_native(gs_native::cancel_generation(token,output,error));
}
