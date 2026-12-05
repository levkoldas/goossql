import .engine_convenience;
namespace gs_engine_c_convenience;
// These native functions only inspect/copy the already-validated public input
// records. SQL control flow and every binding/execution remain in this module.
extern fn input_count(pointer: u64, row: u64, out: u64&) -> i32 = "goose_sql_public_many_count";
extern fn input_value(pointer: u64, row: u64, column: u64, out: gs_ffi::Value&) -> i32 = "goose_sql_public_many_value";
extern fn input_copy(pointer: u64, row: u64, column: u64, offset: u64, output: u8[:]) -> i32 = "goose_sql_public_many_copy";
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
