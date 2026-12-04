import .engine_statement;
import .engine_mutation;
import .engine_c_exports;
import .engine_c_batch_storage;
import .engine_observation;
namespace gs_engine_c_batch;

// PDF §§8,24: the scalar VM remains the only SQL executor. This adapter copies
// bounded rows into admitted global scratch, then uses the shared Arrow kernels.
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, rows: u64 = 0,
    required: u64 = 0, available: u64 = 0,
    export_result: gs_engine_c_exports::Result = gs_engine_c_exports::Result {}
}
fn row_bytes(fields: const gs_arrow::Field[:], row: const gs_value::Value[:], rows: i64,
    previous: u64, s: gs_statement_pool::Context&) -> gs_value::SizeResult {
    if fields.len != row.len { return gs_value::SizeResult { status: gs_value::TYPE }; }
    var total = previous;
    for i in fields.len {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return gs_value::SizeResult { status: s.work.status }; }
        if !gs_cast::identical(fields[i].descriptor,row[i].descriptor) { return gs_value::SizeResult { status: gs_value::TYPE }; }
        let tag = fields[i].descriptor.tag;
        var bytes: u64 = 0;
        if fields[i].nullable && rows % 8 == 0 { bytes += 1; }
        if gs_arrow::variable(tag) {
            bytes += if rows == 0 { 8 } else { 4 };
            if !row[i].is_null { bytes += row[i].bytes.len as u64; }
        } else if tag == gs_value::BOOLEAN { bytes += if rows % 8 == 0 { 1 } else { 0 }; }
        else { bytes += gs_arrow::width(tag) as u64; }
        if bytes > gs_memory::MAX_LIMIT || total > gs_memory::MAX_LIMIT - bytes {
            return gs_value::SizeResult { status: gs_memory::LIMIT };
        }
        total += bytes;
    }
    return gs_value::SizeResult { bytes: total as i64 };
}
fn append_row(row: const gs_value::Value[:], s: gs_statement_pool::Context&) -> i32 {
    let w .= gs_engine_c_batch_storage::state;
    let cells = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::cells,w.owner,w.cells);
    let data = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::data,w.owner,w.data);
    if row.len > 9223372036854775807 - cells.len { return gs_memory::LIMIT; }
    var status = gs_vector_pool::reserve_metered(cells,gs_engine_c_batch_storage::cell_receipts,gs_engine_runtime::broker,
        cells.len + row.len,s.work,s.polling,gs_polling::poll);
    if status != 0 { return status; }
    for value in row {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
        let count = if !value.is_null && gs_arrow::variable(value.descriptor.tag) { value.bytes.len } else { 0 };
        if count > gs_memory::MAX_LIMIT as i64 - data.len { return gs_memory::LIMIT; }
        status = gs_vector_pool::reserve_metered(data,gs_engine_c_batch_storage::data_receipts,gs_engine_runtime::broker,
            data.len + count,s.work,s.polling,gs_polling::poll);
        if status != 0 { return status; }
        let start = data.len;
        for byte in value.bytes[..count] {
            if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
            gs_vector_pool::push_reserved(data,byte);
        }
        gs_vector_pool::push_reserved(cells,gs_engine_c_batch_storage::Cell { descriptor: value.descriptor,
            is_null: value.is_null, integer: value.integer, real: value.real, start: start, count: count });
    }
    return 0;
}
fn convert(index: i64, rows: i64, budget: i64, schema: gs_arrow_native::Schema&, array: gs_arrow_native::Array&) -> Result {
    let s .= gs_engine_runtime::statements.contexts[index];
    let w .= gs_engine_c_batch_storage::state;
    let fields = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::fields,w.owner,w.fields);
    let columns = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::columns,w.owner,w.columns);
    let raw = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::raw,w.owner,w.raw);
    let cells = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::cells,w.owner,w.cells);
    let data = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::data,w.owner,w.data);
    let values = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::values,w.owner,w.values);
    let payload = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::payload,w.owner,w.payload);
    var status = gs_vector_pool::reserve_metered(values,gs_engine_c_batch_storage::value_receipts,
        gs_engine_runtime::broker,cells.len,s.work,s.polling,gs_polling::poll);
    if status != 0 { return Result { status: status }; }
    let bytes = gs_vector_pool::items(data);
    for cell in gs_vector_pool::items(cells) {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return Result { status: s.work.status }; }
        gs_vector_pool::push_reserved(values,gs_value::Value { descriptor: cell.descriptor, is_null: cell.is_null,
            integer: cell.integer, real: cell.real, bytes: bytes[cell.start..cell.start + cell.count] });
    }
    status = gs_query_source::resize_metered(columns,gs_engine_c_batch_storage::column_receipts,gs_engine_runtime::broker,
        fields.len,gs_arrow::Column {},s.work,s.polling,gs_polling::poll);
    if status != 0 { return Result { status: status }; }
    let layout = gs_arrow::measure(gs_vector_pool::items(fields),gs_vector_pool::items(values),rows,
        gs_vector_pool::items(columns),budget,s.work,s.polling,gs_polling::poll);
    if layout.status != 0 { return Result { status: layout.status, required: layout.bytes as u64 }; }
    status = gs_query_source::resize_metered(payload,gs_engine_c_batch_storage::payload_receipts,gs_engine_runtime::broker,
        layout.bytes,0 as u8,s.work,s.polling,gs_polling::poll);
    if status == 0 {
        status = gs_arrow::pack(layout,gs_vector_pool::items(columns),gs_vector_pool::items(values),gs_vector_pool::items(payload),
            gs_ffi::little_endian() != 0,s.work,s.polling,gs_polling::poll);
    }
    if status == 0 {
        status = gs_query_source::resize_metered(raw,gs_engine_c_batch_storage::raw_receipts,gs_engine_runtime::broker,
            fields.len,gs_arrow_native::Column {},s.work,s.polling,gs_polling::poll);
    }
    if status == 0 {
        status = gs_arrow_native::marshal(gs_vector_pool::items(fields),layout,gs_vector_pool::items(columns),
            gs_vector_pool::items(payload),gs_vector_pool::items(raw),s.work,s.polling,gs_polling::poll);
    }
    if status != 0 { return Result { status: status }; }
    let batch = gs_arrow_native::batch(rows,gs_vector_pool::items(raw));
    let published = gs_engine_c_exports::publish(gs_engine_runtime::broker,gs_engine_runtime::tracker,batch,schema,array);
    return Result { status: published.status, cleanup_status: published.cleanup_status,
        rows: if published.status == 0 { rows as u64 } else { 0 as u64 },
        required: published.required, available: published.available, export_result: published };
}
fn export_memory_stats(out: gs_arrow_native::Stats&) -> gs_engine_c_exports::Result {
    let guarded = gs_engine_connection::check_access();
    if guarded != 0 { return gs_engine_c_exports::Result { status: guarded }; }
    return gs_engine_c_exports::stats(gs_engine_runtime::broker,out);
}
fn set_export_limit(limit: u64) -> gs_engine_c_exports::Result {
    let guarded = gs_engine_connection::check_access();
    if guarded != 0 { return gs_engine_c_exports::Result { status: guarded }; }
    return gs_engine_c_exports::set_limit(gs_engine_runtime::broker,limit);
}
fn failure(index: i64, primary: Result) -> Result {
    let s .= gs_engine_runtime::statements.contexts[index];
    var result = primary;
    if s.diagnostic.query.status == 0 { s.diagnostic.query.status = result.status; }
    let native = result.export_result.native;
    let direct = result.export_result.error;
    let native_error = if direct.code != 0 || direct.platform_code != 0 || direct.cleanup_platform_code != 0 {
        direct
    } else { native.error };
    let native_status = if native.native_status != 0 { native.native_status } else { native_error.code };
    if native_status != 0 || native_error.platform_code != 0 || native_error.cleanup_platform_code != 0 {
        s.diagnostic.query.error = native_error;
        s.diagnostic.query.native_status = native_status;
    }
    if result.cleanup_status == 0 { result.cleanup_status = gs_host::sql_native(native.secondary_status); }
    if s.diagnostic.query.secondary == 0 {
        s.diagnostic.query.secondary = result.cleanup_status;
        s.diagnostic.query.secondary_native_status = if native.secondary_native_status != 0 {
            native.secondary_native_status
        } else { native.secondary_error.code };
        s.diagnostic.query.secondary_error = native.secondary_error;
    }
    s.batch_pending = false; s.batch_done = false; s.state = gs_statement_pool::ERROR;
    let closed = if gs_statement_pool::mutation_children(s) {
        gs_engine_mutation::close(gs_engine_statement::pool_handle(index)).diagnostic
    } else { gs_engine_query::close(gs_engine_statement::pool_handle(index)).diagnostic };
    if result.cleanup_status == 0 { result.cleanup_status = closed.secondary; }
    var info = gs_runtime::diagnostic(gs_engine_runtime::runtime,s.public_handle,gs_runtime::STATEMENT);
    info.status = result.status; info.phase = gs_error::EXECUTE;
    info.required = result.required; info.available = result.available;
    if info.cleanup_status == 0 { info.cleanup_status = result.cleanup_status; }
    if native_status != 0 || native_error.platform_code != 0 || native_error.cleanup_platform_code != 0 {
        info.platform_code = native_error.platform_code;
        info.native_status = native_status;
        info.native_cleanup_code = native_error.cleanup_platform_code;
    }
    if info.secondary_native_status == 0 {
        info.secondary_native_status = if closed.secondary_native_status != 0 {
            closed.secondary_native_status
        } else { closed.secondary_error.code };
    }
    if info.secondary_platform_code == 0 { info.secondary_platform_code = closed.secondary_error.platform_code; }
    if info.secondary_subcode == 0 { info.secondary_subcode = closed.secondary_subcode; }
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,s.public_handle,gs_runtime::STATEMENT,info);
    if result.cleanup_status == 0 { result.cleanup_status = remembered; }
    return result;
}
fn describe(handle: gs_runtime::Handle, index: i64) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[index];
    let count = gs_engine_statement::column_count(handle);
    if count.status != 0 { return count.status; }
    if count.count == 0 || count.count > 1024 { return gs_memory::MISUSE; }
    let w .= gs_engine_c_batch_storage::state;
    let fields = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::fields,w.owner,w.fields);
    var status = gs_vector_pool::reserve_metered(fields,gs_engine_c_batch_storage::field_receipts,
        gs_engine_runtime::broker,count.count as i64,s.work,s.polling,gs_polling::poll);
    if status != 0 { return status; }
    for i in count.count as i64 {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return s.work.status; }
        let metadata = gs_engine_statement::column_metadata(handle,i);
        status = metadata.status; if status != 0 { return status; }
        gs_vector_pool::push_reserved(fields,gs_arrow::Field { descriptor: metadata.descriptor,
            name: metadata.name, nullable: metadata.nullable });
    }
    return 0;
}
// Advance is the public statement frontend's batch-mode advance: Handle -> i32
// (ROW/DONE/error). Static specialization keeps this adapter independent of
// frontend dispatch and never creates a second SQL execution implementation.
fn collect_batch<Advance>(handle: gs_runtime::Handle, index: i64, max_rows: u64, byte_budget: u64,
    schema: gs_arrow_native::Schema&, array: gs_arrow_native::Array&) -> Result {
    let s .= gs_engine_runtime::statements.contexts[index];
    let previous_cleanup = gs_engine_c_batch_storage::finish(gs_engine_runtime::broker);
    if previous_cleanup != 0 { return failure(index,Result { status: previous_cleanup }); }
    if !s.batch_pending {
        let first = Advance(handle);
        if first != gs_host::ROW {
            return if first == gs_host::DONE || first >= 1001 { Result { status: first } }
                else { failure(index,Result { status: gs_memory::MISUSE }) };
        }
        s.batch_pending = true;
    }
    var status = gs_engine_c_batch_storage::begin(gs_engine_runtime::broker,gs_engine_runtime::control.metadata,s.connection.owner);
    if status != 0 { return failure(index,Result { status: status }); }
    status = describe(handle,index);
    var result = Result { status: status }; var rows: i64 = 0; var bytes: u64 = 0;
    if status == 0 {
        let w .= gs_engine_c_batch_storage::state;
        let fields = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::fields,w.owner,w.fields);
        while rows < max_rows as i64 {
            if !s.batch_pending {
                let advanced = Advance(handle);
                if advanced == gs_host::DONE { s.batch_done = rows != 0; break; }
                if advanced != gs_host::ROW {
                    result.status = if advanced >= 1001 { advanced } else { gs_memory::MISUSE }; break;
                }
            }
            s.batch_pending = false;
            var row = gs_statement_pool::empty(gs_engine_runtime::statements);
            result.status = gs_statement_pool::row(gs_engine_runtime::statements,gs_engine_runtime::broker,
                gs_engine_statement::pool_handle(index),row);
            if result.status != 0 { break; }
            let measured = row_bytes(gs_vector_pool::items(fields),row.values,rows,bytes,s);
            result.status = measured.status; if result.status != 0 { break; }
            if measured.bytes as u64 > byte_budget {
                s.batch_pending = true;
                if rows == 0 { result.status = gs_memory::LIMIT; result.required = measured.bytes as u64; result.available = byte_budget; }
                break;
            }
            result.status = append_row(row.values,s); if result.status != 0 { break; }
            bytes = measured.bytes as u64; rows += 1;
        }
    }
    if result.status == 0 {
        result = if rows == 0 { Result { status: gs_host::DONE } }
            else { convert(index,rows,byte_budget as i64,schema,array) };
    }
    let cleaned = gs_engine_c_batch_storage::finish(gs_engine_runtime::broker);
    if cleaned != 0 {
        if result.status == 0 || result.status == gs_host::DONE { result.status = cleaned; }
        else if result.cleanup_status == 0 { result.cleanup_status = cleaned; }
    }
    if result.status == 0 { result.status = gs_host::ROW; }
    else if result.status != gs_host::DONE { result.rows = 0; return failure(index,result); }
    return result;
}

fn step_batch<Advance>(handle: gs_runtime::Handle, max_rows: u64, byte_budget: u64,
    schema: gs_arrow_native::Schema&, array: gs_arrow_native::Array&) -> Result {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return Result { status: guarded }; }
    if max_rows == 0 || max_rows > gs_arrow::MAX_ROWS as u64 || byte_budget == 0 ||
       byte_budget > gs_memory::MAX_LIMIT || schema.release != 0 || array.release != 0 {
        return Result { status: gs_memory::MISUSE };
    }
    let index = gs_engine_statement::context_index(handle);
    if index < 0 { return Result { status: gs_memory::MISUSE }; }
    let s .= gs_engine_runtime::statements.contexts[index];
    if s.iteration != 0 && s.iteration != 2 { return Result { status: gs_memory::MISUSE }; }
    if s.batch_done && s.state == gs_statement_pool::DONE {
        s.batch_done = false;
        var info = gs_runtime::diagnostic(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT);
        info.status = 0;
        let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,info);
        return Result { status: if remembered != 0 { remembered } else { gs_host::DONE } };
    }
    if s.state == gs_statement_pool::DONE || s.state == gs_statement_pool::ERROR { return Result { status: gs_memory::MISUSE }; }
    let h = gs_engine_statement::pool_handle(index);
    let observed = gs_engine_observation::begin(h,gs_statement_metrics::EXECUTION);
    if observed.info.status != 0 {
        var info = observed.info;
        info.effect = gs_runtime::diagnostic(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT).effect;
        let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,info);
        return failure(index,Result { status: info.status,
            cleanup_status: if info.cleanup_status != 0 { info.cleanup_status } else { remembered } });
    }
    var result = collect_batch(handle,index,max_rows,byte_budget,schema,array,Advance);
    let ended = gs_engine_observation::finish(h,observed,if result.status == gs_host::ROW { result.rows } else { 0 });
    var info = gs_runtime::diagnostic(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT);
    if result.status >= 1001 { info.status = result.status; }
    info = gs_engine_observation::retain(info,ended);
    if info.status != 0 {
        let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::STATEMENT,info);
        result.status = info.status;
        if result.cleanup_status == 0 { result.cleanup_status = if info.cleanup_status != 0 { info.cleanup_status } else { remembered }; }
        return failure(index,result);
    }
    return result;
}
