import .engine_statement;
import .engine_mutation;
import .engine_c_exports;
import .engine_c_batch_storage;
import .engine_observation;
namespace gs_engine_c_batch;

// PDF §§8,24: the adapter copies bounded rows from the statement iterator
// into admitted global scratch, then uses the shared Arrow kernels.
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, rows: u64 = 0,
    subcode: u32 = 0,
    required: u64 = 0, available: u64 = 0,
    export_result: gs_engine_c_exports::Result = gs_engine_c_exports::Result {}
}
fn admission_result(admitted: gs_memory::Result) -> Result {
    return Result { status: admitted.status, subcode: admitted.subcode, required: admitted.required, available: admitted.available };
}
fn row_bytes<R,Read>(fields: const gs_arrow::Field[:], row: R, rows: i64,
    previous: u64, validate_sql: bool, s: gs_statement_pool::Context&) -> gs_value::SizeResult {
    var total = previous;
    var canonical = if validate_sql { gs_value::row_prefix_size(fields.len) } else { 0 };
    for i in fields.len {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return gs_value::SizeResult { status: s.work.status }; }
        let fetched = Read(row,i); if fetched.status != 0 { return gs_value::SizeResult { status: fetched.status }; }
        let value = fetched.value;
        if !gs_cast::identical(fields[i].descriptor,value.descriptor) { return gs_value::SizeResult { status: gs_value::TYPE }; }
        if validate_sql {
            let status = gs_value::validate_metered(value,s.work,s.polling,gs_polling::poll);
            if status != 0 { return gs_value::SizeResult { status: status }; }
            canonical += gs_value::payload_size(value);
            if canonical > gs_value::MAX_ROW_BYTES { return gs_value::SizeResult { status: gs_memory::LIMIT }; }
        }
        let tag = fields[i].descriptor.tag;
        var bytes: u64 = 0;
        if fields[i].nullable && rows % 8 == 0 { bytes += 1; }
        if gs_arrow::variable(tag) {
            bytes += if rows == 0 { 8 } else { 4 };
            if !value.is_null { bytes += value.bytes.len as u64; }
        } else if tag == gs_value::BOOLEAN { bytes += if rows % 8 == 0 { 1 } else { 0 }; }
        else { bytes += gs_arrow::width(tag) as u64; }
        total += bytes;
    }
    // Previous already fit the Arrow budget; adding one SQL row and its
    // offsets fits i64 even when the resulting batch exceeds that budget.
    return gs_value::SizeResult { bytes: total as i64 };
}
fn append_row<R,Read>(count: i64, row: R, s: gs_statement_pool::Context&) -> gs_memory::Result {
    let w .= gs_engine_c_batch_storage::state;
    let cells = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::cells,w.owner,w.cells);
    let data = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::data,w.owner,w.data);
    if count > 9223372036854775807 - cells.len { return gs_memory::Result { status: gs_memory::LIMIT }; }
    let admitted = gs_vector_pool::reserve_checked_metered(cells,gs_engine_c_batch_storage::cell_receipts,gs_engine_runtime::broker,
        cells.len + count,s.work,s.polling,gs_polling::poll);
    if admitted.status != 0 { return admitted; }
    for i in count {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return gs_memory::Result { status: s.work.status }; }
        let fetched = Read(row,i); if fetched.status != 0 { return gs_memory::Result { status: fetched.status }; }
        let value = fetched.value;
        let count = if !value.is_null && gs_arrow::variable(value.descriptor.tag) { value.bytes.len } else { 0 };
        if count > gs_memory::MAX_LIMIT as i64 - data.len { return gs_memory::Result { status: gs_memory::LIMIT }; }
        let owned = gs_vector_pool::reserve_checked_metered(data,gs_engine_c_batch_storage::data_receipts,gs_engine_runtime::broker,
            data.len + count,s.work,s.polling,gs_polling::poll);
        if owned.status != 0 { return owned; }
        let start = data.len;
        for byte in value.bytes[..count] {
            if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return gs_memory::Result { status: s.work.status }; }
            gs_vector_pool::push_reserved(data,byte);
        }
        gs_vector_pool::push_reserved(cells,gs_arrow::Cell { descriptor: value.descriptor,
            is_null: value.is_null, integer: value.integer,
            real: if value.real == 0.0 { 0.0 } else { value.real }, start: start, count: count });
    }
    return gs_memory::Result {};
}
fn convert(index: i64, rows: i64, budget: i64, schema: gs_arrow_native::Schema&, array: gs_arrow_native::Array&) -> Result {
    let s .= gs_engine_runtime::statements.contexts[index];
    let w .= gs_engine_c_batch_storage::state;
    let fields = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::fields,w.owner,w.fields);
    let columns = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::columns,w.owner,w.columns);
    let raw = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::raw,w.owner,w.raw);
    let cells = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::cells,w.owner,w.cells);
    let data = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::data,w.owner,w.data);
    let payload = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::payload,w.owner,w.payload);
    let input = gs_arrow::Input { cells: gs_vector_pool::items(cells), data: gs_vector_pool::items(data) };
    var admitted = gs_vector_pool::resize_checked_metered(columns,gs_engine_c_batch_storage::column_receipts,gs_engine_runtime::broker,
        fields.len,gs_arrow::Column {},s.work,s.polling,gs_polling::poll);
    if admitted.status != 0 { return admission_result(admitted); }
    let layout = gs_arrow::measure(gs_vector_pool::items(fields),input,rows,
        gs_vector_pool::items(columns),budget,s.work,s.polling,gs_polling::poll);
    if layout.status != 0 {
        return Result { status: layout.status, required: layout.bytes as u64, available: if layout.bytes != 0 { budget as u64 } else { 0 } };
    }
    admitted = gs_vector_pool::resize_checked_metered(payload,gs_engine_c_batch_storage::payload_receipts,gs_engine_runtime::broker,
        layout.bytes,0 as u8,s.work,s.polling,gs_polling::poll);
    if admitted.status != 0 { return admission_result(admitted); }
    let packed = gs_arrow::pack(layout,gs_vector_pool::items(columns),input,gs_vector_pool::items(payload),
        gs_ffi::little_endian() != 0,s.work,s.polling,gs_polling::poll);
    if packed != 0 { return Result { status: packed }; }
    admitted = gs_vector_pool::resize_checked_metered(raw,gs_engine_c_batch_storage::raw_receipts,gs_engine_runtime::broker,
        fields.len,gs_arrow_native::Column {},s.work,s.polling,gs_polling::poll);
    if admitted.status != 0 { return admission_result(admitted); }
    let marshalled = gs_arrow_native::marshal(gs_vector_pool::items(fields),layout,gs_vector_pool::items(columns),
        gs_vector_pool::items(payload),gs_vector_pool::items(raw),s.work,s.polling,gs_polling::poll);
    if marshalled != 0 { return Result { status: marshalled }; }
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
    let work_limit = result.status == gs_work::LIMIT && s.work.status == gs_work::LIMIT;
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
    s.source_batch = gs_query_execute::SourceBatch {};
    let closed = if gs_statement_pool::mutation_children(s) {
        gs_engine_mutation::close(gs_engine_statement::pool_handle(index)).diagnostic
    } else { gs_engine_query::close(gs_engine_statement::pool_handle(index)).diagnostic };
    if result.cleanup_status == 0 { result.cleanup_status = closed.secondary; }
    var info = gs_runtime::diagnostic(gs_engine_runtime::runtime,s.public_handle,gs_runtime::STATEMENT);
    info.status = result.status; info.phase = gs_error::EXECUTE;
    if info.effect == gs_recovery::UNCHANGED { info.effect = s.write_effect; }
    // Preserve a SQL diagnostic produced by Advance unless the Arrow
    // adapter itself refused an independently measured resource.
    if result.subcode != 0 { info.subcode = result.subcode; }
    else if info.subcode == 0 && work_limit { info.subcode = gs_error::WORK; }
    if result.required != 0 { info.required = result.required; info.available = result.available; }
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
fn describe(handle: gs_runtime::Handle, index: i64) -> gs_memory::Result {
    let s .= gs_engine_runtime::statements.contexts[index];
    let count = gs_engine_statement::column_count(handle);
    if count.status != 0 { return gs_memory::Result { status: count.status }; }
    if count.count == 0 || count.count > 1024 { return gs_memory::Result { status: gs_memory::MISUSE }; }
    let w .= gs_engine_c_batch_storage::state;
    let fields = gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::fields,w.owner,w.fields);
    let admitted = gs_vector_pool::reserve_checked_metered(fields,gs_engine_c_batch_storage::field_receipts,
        gs_engine_runtime::broker,count.count as i64,s.work,s.polling,gs_polling::poll);
    if admitted.status != 0 { return admitted; }
    for i in count.count as i64 {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return gs_memory::Result { status: s.work.status }; }
        let metadata = gs_engine_statement::column_metadata(handle,i);
        if metadata.status != 0 { return gs_memory::Result { status: metadata.status }; }
        gs_vector_pool::push_reserved(fields,gs_arrow::Field { descriptor: metadata.descriptor,
            name: metadata.name, nullable: metadata.nullable });
    }
    return gs_memory::Result {};
}
// Advance is shared with the row frontend. An eligible source lends a typed
// wave; other operators, including RETURNING, still yield one owned row.
fn collect_batch<Advance>(handle: gs_runtime::Handle, index: i64, max_rows: u64, byte_budget: u64,
    schema: gs_arrow_native::Schema&, array: gs_arrow_native::Array&) -> Result {
    let s .= gs_engine_runtime::statements.contexts[index];
    let previous_cleanup = gs_engine_c_batch_storage::finish(gs_engine_runtime::broker);
    if previous_cleanup != 0 { return Result { status: previous_cleanup }; }
    if !s.batch_pending && s.source_batch.rows == 0 {
        let first = Advance(handle,max_rows);
        if first != gs_host::ROW {
            return Result { status: if first == gs_host::DONE || first >= 1001 { first } else { gs_memory::MISUSE } };
        }
        s.batch_pending = s.source_batch.rows == 0;
    }
    let started = gs_engine_c_batch_storage::begin(gs_engine_runtime::broker,gs_engine_runtime::control.metadata,s.connection.owner);
    if started.status != 0 { return admission_result(started); }
    var result = admission_result(describe(handle,index)); var rows: i64 = 0; var bytes: u64 = 0;
    if result.status == 0 {
        let w .= gs_engine_c_batch_storage::state;
        let fields = gs_vector_pool::items(gs_engine_c_batch_storage::vector(gs_engine_c_batch_storage::fields,w.owner,w.fields));
        fn retain_row<R,Read>(row: R, validate_sql: bool) -> bool {
            let measured = row_bytes(fields,row,rows,bytes,validate_sql,s,Read);
            if measured.status != 0 { result.status = measured.status; return false; }
            if measured.bytes as u64 > byte_budget {
                if rows == 0 { result = Result { status: gs_memory::LIMIT, required: measured.bytes as u64, available: byte_budget }; }
                return false;
            }
            let appended = append_row(fields.len,row,s,Read);
            if appended.status != 0 { result = admission_result(appended); return false; }
            bytes = measured.bytes as u64; rows += 1; return true;
        }
        while rows < max_rows as i64 {
            if !s.batch_pending && s.source_batch.rows == 0 {
                let advanced = Advance(handle,max_rows - rows as u64);
                if advanced == gs_host::DONE { s.batch_done = rows != 0; break; }
                if advanced != gs_host::ROW {
                    result.status = if advanced >= 1001 { advanced } else { gs_memory::MISUSE }; break;
                }
                s.batch_pending = s.source_batch.rows == 0;
            }
            if s.source_batch.rows != 0 {
                var complete = true;
                fn collect_wave(wave: gs_query_source::ProjectionView) {
                    if wave.ids.len != fields.len { result.status = gs_value::TYPE; complete = false; return; }
                    while s.source_batch.rows != 0 && rows < max_rows as i64 {
                        let row = gs_query_source::ProjectedRow { wave: wave, position: s.source_batch.first };
                        if !retain_row(row,true,gs_query_source::projected_value) { complete = false; return; }
                        s.source_batch.first += 1; s.source_batch.rows -= 1;
                    }
                }
                let visited = gs_engine_query::visit_projection(gs_engine_statement::pool_handle(index),collect_wave);
                if visited != 0 { result.status = visited; break; }
                if !complete { break; }
            } else {
                var row = gs_statement_pool::empty(gs_engine_runtime::statements);
                result.status = gs_statement_pool::row(gs_engine_runtime::statements,gs_engine_runtime::broker,
                    gs_engine_statement::pool_handle(index),row);
                if result.status != 0 { break; }
                if row.values.len != fields.len { result.status = gs_value::TYPE; break; }
                if !retain_row(row.values,false,gs_value::direct_row_value) { break; }
                s.batch_pending = false;
            }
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
    else if result.status != gs_host::DONE { result.rows = 0; }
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
