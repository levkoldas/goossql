import .mutation_rows;
namespace gs_mutation_evaluate;

// Assignment/RETURNING metadata selects outputs of ordinary compiled scalar
// programs; it never interprets SQL expressions. All assignment values have
// already been evaluated against the same immutable OLD row. PDF §13/§24.
// https://www.postgresql.org/docs/current/sql-update.html
// O(columns + assignments + log(values) + row inputs + conversion work), no
// allocation. Collected VALUES entries are grouped in ascending input-row order.
fn construct_metered<C,Poll>(compiled: const gs_mutation_compile::Prepared&, storage: gs_mutation_compile::ExecutionView,
    table: gs_table_schema::Descriptor, input_row: i64, upsert: bool, old: const gs_value::Value[:],
    source: const gs_value::Value[:], evaluated: const gs_value::Value[:], new: gs_value::Value[:],
    meter: gs_work::Meter&, context: C&) -> gs_mutation_schema::Result {
    if !compiled.ready || !table.ready || compiled.table != table.object || compiled.columns != table.storage.bindings.len ||
       new.len != compiled.columns || evaluated.len != compiled.requests ||
       ((compiled.kind == gs_mutation_compile::UPDATE || upsert) && old.len != new.len) || compiled.kind == gs_mutation_compile::DELETE {
        return gs_mutation_schema::Result { status: gs_memory::MISUSE };
    }
    for i in new.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_schema::Result { status: meter.status }; }
        if storage.columns[i].id != table.storage.bindings[i].column_id { return gs_mutation_schema::Result { status: gs_memory::MISUSE }; }
        new[i] = if compiled.kind == gs_mutation_compile::INSERT && !upsert { table.storage.defaults[i] } else { old[i] };
    }
    if compiled.kind == gs_mutation_compile::INSERT && !upsert {
        if compiled.source_query >= 0 {
            if source.len != compiled.insert_columns { return gs_mutation_schema::Result { status: gs_binder::TYPE }; }
            for i in source.len {
                if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_schema::Result { status: meter.status }; }
                let column = storage.insert_columns[i];
                let assigned = gs_cast::assign_metered(source[i],table.storage.bindings[column].descriptor,meter,context,Poll);
                if assigned.status != 0 { return gs_mutation_schema::Result { status: assigned.status, object: table.object }; } new[column] = assigned.value;
            }
        } else {
            if input_row < 0 || input_row >= compiled.rows { return gs_mutation_schema::Result { status: gs_memory::MISUSE }; }
            let first = input_start_metered(storage.values,compiled.values,input_row,meter,context,Poll);
            if first < 0 { return gs_mutation_schema::Result { status: meter.status }; }
            for i in first..compiled.values {
                if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_schema::Result { status: meter.status }; }
                let input = storage.values[i]; if input.row != input_row { break; } if input.request < 0 { continue; }
                let assigned = gs_cast::assign_metered(evaluated[input.request],table.storage.bindings[input.column].descriptor,meter,context,Poll);
                if assigned.status != 0 { return gs_mutation_schema::Result { status: assigned.status, object: table.object }; } new[input.column] = assigned.value;
            }
        }
    } else {
        for i in compiled.assignments {
            if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_schema::Result { status: meter.status }; }
            let assignment = storage.assignments[i]; if assignment.upsert != upsert { continue; }
            if assignment.request < 0 {
                if storage.columns[assignment.column].generated == 0 { new[assignment.column] = table.storage.defaults[assignment.column]; }
            }
            else {
                let assigned = gs_cast::assign_metered(evaluated[assignment.request],table.storage.bindings[assignment.column].descriptor,meter,context,Poll);
                if assigned.status != 0 { return gs_mutation_schema::Result { status: assigned.status, object: table.object }; } new[assignment.column] = assigned.value;
            }
        }
    }
    return gs_mutation_schema::Result {};
}
fn returning_metered<C,Poll>(compiled: const gs_mutation_compile::Prepared&, storage: gs_mutation_compile::ExecutionView,
    row: const gs_value::Value[:], evaluated: const gs_value::Value[:], output: gs_value::Value[:],
    meter: gs_work::Meter&, context: C&) -> i32 {
    if !compiled.ready || row.len != compiled.columns || evaluated.len != compiled.requests || output.len != compiled.outputs { return gs_memory::MISUSE; }
    for i in output.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let item = storage.outputs[i]; output[i] = if item.column >= 0 { row[item.column] } else { evaluated[item.request] };
    }
    return 0;
}
fn retained(request: i64, evaluated: const gs_value::Value[:]) -> bool {
    return request < 0 || (request < evaluated.len && !evaluated[request].is_null && evaluated[request].integer != 0);
}
// Standard lower-bound search on the frontend's immutable row-major directory.
fn input_start_metered<C,Poll>(inputs: const gs_mutation_compile::Input[:], count: i64, row: i64,
    meter: gs_work::Meter&, context: C&) -> i64 {
    var low: i64 = 0; var high = count;
    while low < high {
        if !gs_work::spend(meter,context,1,Poll) { return -1; }
        let middle = low + (high - low) / 2;
        if inputs[middle].row < row { low = middle + 1; } else { high = middle; }
    }
    return low;
}
