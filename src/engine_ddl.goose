import .engine_runtime;
import .schema_migrate;
namespace gs_engine_ddl;

// The pager statement is owned by the dispatcher. Every failure after entry
// requires its rollback and catalog.restore_visibility; this leaf never commits.
// Catalog callbacks carry only numbers/configuration, never aliases to roots.
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, subcode: u32 = 0, object: u64 = 0, constraint: u64 = 0, row: u64 = 0,
    rows: i64 = 0, entries: i64 = 0, effects: u64 = 0,
    node: i64 = -1, start: i64 = 0, end: i64 = 0,
    spill: gs_temporary::Result = gs_temporary::Result {}
}
struct Context {
    connection: gs_connection_pool::Handle = gs_connection_pool::Handle {},
    sort_options: gs_query_sort::Options = gs_query_sort::Options {},
    spill: gs_schema_migrate::IndexSpill = gs_schema_migrate::IndexSpill {},
    epoch: u64 = 1, clock: gs_builtin::StatementClock = gs_builtin::StatementClock {},
    verify: gs_schema_verify::Context = gs_schema_verify::Context {}, diagnostic: Result = Result {}
}
struct Shape { status: i32 = 0, populated: bool = false, bytes: i64 = 12 }
fn cleanup(result: Result&, status: i32) {
    if status == 0 { return; }
    if result.status == 0 { result.status = status; } else if result.cleanup_status == 0 { result.cleanup_status = status; }
}
fn migrated(value: gs_schema_migrate::Result) -> Result {
    return Result { status: value.status, subcode: value.subcode, object: value.object, constraint: value.constraint,
        row: value.row, rows: value.rows, entries: value.entries, cleanup_status: value.cleanup_status, spill: value.spill };
}
fn workspace(handle: gs_connection_pool::Handle, run: gs_temporary::RunHandle, io: gs_native::IOBudget&,
    options: gs_query_sort::Options) -> gs_query_sort::Workspace {
    let c .= gs_engine_runtime::connections.contexts[handle.index]; var configured = options;
    configured.temp_parent = c.temporary_directory;
    return gs_query_sort::Workspace { slab: gs_engine_runtime::slab, tracker: gs_engine_runtime::tracker,
        run: gs_engine_runtime::runs.runs[run.index], rows: gs_engine_runtime::rows, sorter: gs_engine_runtime::sorts,
        quota: c.quota, io: io, owner: handle.owner, runtime: gs_engine_runtime::runtime.identity,
        invocation: gs_temporary::external_invocation(run), options: configured };
}
fn close_spill(handle: gs_connection_pool::Handle, spill: gs_schema_migrate::IndexSpill&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if spill.run.pool == 0 { return gs_temporary::Result {}; }
    if gs_temporary::run_index(gs_engine_runtime::runs,gs_engine_runtime::broker,spill.run) < 0 ||
       gs_connection_pool::connection_index(gs_engine_runtime::connections,gs_engine_runtime::broker,handle) < 0 {
        return gs_temporary::Result { status: gs_memory::MISUSE };
    }
    let e = workspace(handle,spill.run,io,gs_query_sort::Options {});
    let closed = gs_query_sort::close_pair(gs_engine_runtime::broker,e,spill.input,spill.sorted);
    if closed.status != 0 || closed.secondary != 0 { return closed; }
    let cleaned = gs_temporary::cleanup(gs_engine_runtime::broker,e.tracker,e.run,e.quota);
    if cleaned.status != 0 || cleaned.secondary != 0 { return cleaned; }
    return gs_temporary::Result { status: gs_temporary::release_run(gs_engine_runtime::runs,gs_engine_runtime::broker,spill.run) };
}
fn close_result(result: Result&, closed: gs_temporary::Result) {
    let status = if closed.status != 0 { closed.status } else { closed.secondary };
    if status == 0 { return; }
    if result.status == 0 { result.status = status; result.spill = closed; }
    else if result.cleanup_status == 0 && result.spill.secondary == 0 {
        result.cleanup_status = status; result.spill.secondary = status;
        result.spill.secondary_native_status = if closed.status != 0 { closed.native_status } else { closed.secondary_native_status };
        result.spill.secondary_error = if closed.status != 0 { closed.error } else { closed.secondary_error };
    }
}
fn shape<C,Poll>(schema: const gs_catalog::View&, db: i64, object: u64, pager: gs_pager::Store&, broker: gs_memory::Broker&,
    meter: gs_work::Meter&, context: C&) -> Shape {
    let loaded = gs_mutation_constraints::tree(schema,db,object,meter,context,Poll);
    if loaded.status != 0 { return Shape { status: loaded.status }; }
    let bytes = gs_catalog::lookup_id(schema,object); let record = gs_catalog::decode_metered(bytes,meter,context,Poll);
    if record.status != 0 { return Shape { status: record.status }; }
    let next = gs_page::read_u64(gs_catalog::data(bytes,record,101),0);
    var cell: u8[2048] = [0;2048]; var result = Shape {}; var previous: u64 = 0;
    let first = gs_schema_migrate::edge(pager,broker,loaded.tree,meter); var cursor = first.cursor; var status = first.status;
    while status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return Shape { status: meter.status }; }
        let current = gs_schema_migrate::current(pager,broker,loaded.tree,cursor,cell,meter);
        if current.status != 0 { return Shape { status: current.status }; }
        let header = gs_btree::probe_header(loaded.tree);
        let decoded = gs_tree_page::decode_cell(cell[..current.length],header);
        if decoded.status != 0 { return Shape { status: decoded.status }; }
        if decoded.row_id <= previous || decoded.row_id >= next || decoded.logical_length > gs_value::MAX_ROW_BYTES {
            return Shape { status: gs_catalog::CORRUPT };
        }
        previous = decoded.row_id; result.bytes = max(result.bytes,decoded.logical_length as i64);
        status = gs_schema_migrate::advance(pager,broker,loaded.tree,cursor,meter);
    }
    result.populated = previous != 0;
    result.status = if status == gs_btree::NOT_FOUND { 0 } else { status }; return result;
}
fn patch<C,Poll>(records: u8[:], offsets: const i64[:], object: u64, root: u64, meter: gs_work::Meter&, context: C&) -> i32 {
    for i in offsets.len - 1 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let wire = records[offsets[i]..offsets[i + 1]];
        if gs_page::read_u64(wire,8) == object { return gs_schema_ddl::set_root_metered(wire,root,meter,context,Poll); }
    }
    return gs_catalog::MISUSE;
}
fn registers(prepared: const gs_mutation_schema::Prepared&, table: const gs_table_schema::Descriptor&,
    programs: const gs_schema_program::Pool&, broker: const gs_memory::Broker&) -> i64 {
    var count = table.registers;
    for i in prepared.generated {
        let at = gs_schema_program::index(programs,broker,prepared.storage.generated[i].program); if at < 0 { return -1; }
        count = max(count,programs.contexts[at].program.register_types.len);
    }
    for i in prepared.indexes {
        let index = prepared.storage.indexes[i];
        if index.predicate.pool != 0 {
            let at = gs_schema_program::index(programs,broker,index.predicate); if at < 0 { return -1; }
            count = max(count,programs.contexts[at].program.register_types.len);
        }
        for j in index.count {
            if index.terms[j].program.pool == 0 { continue; }
            let at = gs_schema_program::index(programs,broker,index.terms[j].program); if at < 0 { return -1; }
            count = max(count,programs.contexts[at].program.register_types.len);
        }
    }
    for i in prepared.constraints {
        if prepared.storage.constraints[i].program.pool == 0 { continue; }
        let at = gs_schema_program::index(programs,broker,prepared.storage.constraints[i].program); if at < 0 { return -1; }
        count = max(count,programs.contexts[at].program.register_types.len);
    }
    return count;
}
// Scratch is sized from the real scan, not file size or guessed row counts.
// Sorting/encoding/backfill remain schema_migrate/key/row_layout-owned.
fn scan<C,Poll>(schema: const gs_catalog::View&, table: gs_table_schema::Descriptor&, prepared: const gs_mutation_schema::Prepared&,
    build: bool, rewrite: bool, selected: u64, first_new: u64, records: u8[:], offsets: const i64[:],
    pager: gs_pager::Store&, broker: gs_memory::Broker&, programs: gs_schema_program::Pool&, json: gs_json::Budget?,
    clock: const gs_builtin::StatementClock&, arena_bytes: i64, ddl: Context&, meter: gs_work::Meter&, context: C&) -> Result {
    let measured = shape(schema,table.db,table.object,pager,broker,meter,context,Poll);
    if measured.status != 0 { return Result { status: measured.status, object: table.object }; }
    if !measured.populated {
        for i in prepared.indexes {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            let index = prepared.storage.indexes[i]; if selected != 0 && selected != index.object { continue; }
            let loaded = gs_mutation_constraints::tree(schema,table.db,index.object,meter,context,Poll);
            if loaded.status != 0 { return Result { status: loaded.status, object: index.object }; }
            let first = gs_schema_migrate::edge(pager,broker,loaded.tree,meter);
            if first.status != gs_btree::NOT_FOUND { return Result { status: if first.status == 0 { gs_catalog::CORRUPT } else { first.status }, object: index.object }; }
        }
        return Result { object: table.object };
    }
    let register_count = registers(prepared,table,programs,broker);
    if register_count < 0 { return Result { status: gs_catalog::MISUSE }; }
    if arena_bytes < 0 || arena_bytes > gs_value::MAX_ROW_BYTES { return Result { status: gs_catalog::LIMIT }; }
    let row_bytes = min(gs_value::MAX_ROW_BYTES,measured.bytes + arena_bytes + table.storage.bindings.len * 32);
    let columns = table.storage.bindings.len;
    // Includes every scratch plane, VM carrier and allocator growth slack.
    let charge = 65536 as u64 + row_bytes as u64 * (if build && rewrite { 4 } else { 2 }) +
        arena_bytes as u64 * 2 + register_count as u64 * 320 + columns as u64 * 512;
    var lease = gs_host::Lease {}; var result = Result {};
    result.status = gs_host::admit(broker,table.owner,gs_memory::METADATA,charge,lease).status;
    if result.status != 0 { return result; }
    {
        var scratch = gs_schema_migrate::Scratch {
            cell: gs_schema_verify::filled_metered(2048,0 as u8,meter,context,Poll),
            row_bytes: gs_schema_verify::filled_metered(row_bytes,0 as u8,meter,context,Poll),
            encoded: gs_schema_verify::filled_metered(if build && rewrite { row_bytes } else { 0 },0 as u8,meter,context,Poll),
            entry: gs_schema_verify::filled_metered(2048,0 as u8,meter,context,Poll),
            arena: gs_schema_verify::filled_metered(arena_bytes,0 as u8,meter,context,Poll),
            defined: gs_schema_verify::filled_metered(register_count,false,meter,context,Poll) };
        if meter.status != 0 { result.status = meter.status; }
        else {
            let old_tree = table.tree;
            let rows = gs_schema_migrate::table_metered(table,prepared,build && rewrite,pager,broker,programs,scratch,json,clock,lease,meter,context,Poll);
            result = migrated(rows);
            if result.status == 0 && build && rewrite {
                table.tree.root = rows.root;
                result.status = patch(records,offsets,table.object,rows.root,meter,context,Poll);
            }
            if result.status == 0 {
                for i in prepared.indexes {
                    let index = prepared.storage.indexes[i];
                    if selected != 0 && selected != index.object { continue; }
                    if build && !rewrite && index.object < first_new { continue; }
                    let loaded = gs_mutation_constraints::tree(schema,table.db,index.object,meter,context,Poll);
                    if loaded.status != 0 { result.status = loaded.status; break; }
                    if ddl.spill.run.pool == 0 {
                        let allocated = gs_temporary::allocate_run(gs_engine_runtime::runs,gs_engine_runtime::run_accounting,broker,table.owner);
                        if allocated.status != 0 { result.status = allocated.status; break; }
                        ddl.spill.run = allocated.handle;
                    }
                    let e = workspace(ddl.connection,ddl.spill.run,pager.databases[table.db].budget,ddl.sort_options);
                    let migrated_index = gs_schema_migrate::index_metered(table,prepared,index,loaded.tree,build,pager,broker,
                        programs,scratch,json,clock,lease,e,ddl.spill,meter,context,Poll);
                    if migrated_index.status != 0 { result = migrated(migrated_index); break; }
                    result.entries += migrated_index.entries;
                    if build {
                        result.status = patch(records,offsets,index.object,migrated_index.root,meter,context,Poll);
                        if result.status == 0 && migrated_index.replaced { result.status = gs_schema_migrate::retire_metered(pager,broker,loaded.tree,scratch.cell,meter,context,Poll); }
                        if result.status != 0 { break; }
                    }
                }
            }
            if result.status == 0 && rows.replaced { result.status = gs_schema_migrate::retire_metered(pager,broker,old_tree,scratch.cell,meter,context,Poll); }
        }
    }
    cleanup(result,gs_host::release(broker,lease)); return result;
}
fn prepared_scan<C,Poll>(schema: const gs_catalog::View&, table: gs_table_schema::Descriptor&, build: bool, rewrite: bool,
    selected: u64, first_new: u64, records: u8[:], offsets: const i64[:], pager: gs_pager::Store&, broker: gs_memory::Broker&,
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, json: gs_json::Budget?,
    clock: const gs_builtin::StatementClock&, arena_bytes: i64, ddl: Context&, meter: gs_work::Meter&, context: C&) -> Result {
    let need = gs_mutation_schema::requirements(schema,table,meter,context,Poll);
    if need.status != 0 { return Result { status: need.status }; }
    var lease = gs_host::Lease {}; var result = Result {};
    result.status = gs_host::admit(broker,table.owner,gs_memory::METADATA,need.bytes * 2,lease).status;
    if result.status != 0 { return result; }
    {
        var generated = gs_schema_verify::filled_metered(need.generated,gs_generated_row::Target {},meter,context,Poll);
        var order = gs_schema_verify::filled_metered(need.generated,0 as i64,meter,context,Poll);
        var indexes = gs_schema_verify::filled_metered(need.indexes,gs_mutation_schema::Index {},meter,context,Poll);
        var constraints = gs_schema_verify::filled_metered(need.constraints,gs_mutation_schema::Constraint {},meter,context,Poll);
        var triggers = gs_schema_verify::filled_metered(need.triggers,gs_mutation_schema::Trigger {},meter,context,Poll);
        var bindings = gs_schema_verify::filled_metered(table.storage.bindings.len * 2,gs_schema_compile::Binding {},meter,context,Poll);
        var prepared = gs_mutation_schema::Prepared { storage: gs_mutation_schema::Storage { generated: generated, order: order, indexes: indexes, constraints: constraints, triggers: triggers } };
        if meter.status != 0 { result.status = meter.status; }
        else {
            let made = gs_mutation_schema::prepare_metered(schema,table,prepared,bindings,programs,accounting,broker,lease,meter,context,Poll);
            result.status = made.status; result.cleanup_status = made.cleanup_status; result.subcode = made.subcode; result.object = made.object; result.constraint = made.constraint;
            if result.status == 0 { result = scan(schema,table,prepared,build,rewrite,selected,first_new,records,offsets,pager,broker,programs,json,clock,arena_bytes,ddl,meter,context,Poll); }
        }
        cleanup(result,gs_mutation_schema::release(prepared,programs,broker));
    }
    cleanup(result,gs_host::release(broker,lease)); return result;
}
fn table_scan<C,Poll>(schema: const gs_catalog::View&, db: i64, epoch: u64, object: u64, build: bool, rewrite: bool,
    selected: u64, first_new: u64, records: u8[:], offsets: const i64[:], pager: gs_pager::Store&, broker: gs_memory::Broker&,
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, json: gs_json::Budget?,
    clock: const gs_builtin::StatementClock&, arena_bytes: i64, ddl: Context&, meter: gs_work::Meter&, context: C&) -> Result {
    let need = gs_table_schema::requirements(schema,object,meter,context,Poll); if need.status != 0 { return Result { status: need.status }; }
    var lease = gs_host::Lease {}; var result = Result {}; let owner = pager.databases[db].owner;
    result.status = gs_host::admit(broker,owner,gs_memory::METADATA,need.bytes * 2,lease).status;
    if result.status != 0 { return result; }
    {
        var bindings = gs_schema_verify::filled_metered(need.columns,gs_schema_compile::Binding {},meter,context,Poll);
        var defaults = gs_schema_verify::filled_metered(need.columns,gs_value::Value {},meter,context,Poll);
        var columns = gs_schema_verify::filled_metered(need.columns,gs_table_schema::Column {},meter,context,Poll);
        var layouts = gs_schema_verify::filled_metered(need.layouts,gs_table_schema::Physical {},meter,context,Poll);
        var ordinals = gs_schema_verify::filled_metered(need.columns * need.layouts,0 as i64,meter,context,Poll);
        var targets = gs_schema_verify::filled_metered(need.virtuals,gs_generated_row::Target {},meter,context,Poll);
        var order = gs_schema_verify::filled_metered(need.virtuals,0 as i64,meter,context,Poll);
        var table = gs_table_schema::Descriptor { object: object, db: db, epoch: epoch, owner: owner, tree: gs_btree::Tree {},
            storage: gs_table_schema::Storage { bindings: bindings, defaults: defaults, columns: columns, layouts: layouts, ordinals: ordinals, targets: targets, order: order }, catalog: schema };
        if meter.status != 0 { result.status = meter.status; }
        else {
            let made = gs_table_schema::populate_metered(schema,table,defaults,columns,pager,broker,lease,programs,accounting,meter,context,Poll);
            result.status = made.status; result.cleanup_status = made.cleanup_status; result.subcode = made.subcode;
            if made.status != 0 { result.object = table.object; }
            if result.status == 0 { result = prepared_scan(schema,table,build,rewrite,selected,first_new,records,offsets,pager,broker,programs,accounting,json,clock,arena_bytes,ddl,meter,context,Poll); }
        }
        cleanup(result,gs_table_schema::release(table,programs,broker));
    }
    cleanup(result,gs_host::release(broker,lease)); return result;
}
fn verify(context: Context&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, bytes: const u8[:]) -> i32 {
    return gs_schema_verify::verify(context.verify,pager,broker,db,schema,bytes);
}
// This is a real publication validator: index contents are independently
// recomputed from stored rows, and row/UNIQUE/FK checks inspect actual trees.
fn validate(context: Context&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, old: const u8[:], bytes: const u8[:], flags: u32) -> i32 {
    if !gs_pager::valid(pager,db) || !pager.databases[db].statement || pager.databases[db].frozen { return gs_catalog::MISUSE; }
    let operation .= pager.databases[db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling, native_status: operation.native_status, native_error: operation.native_error };
    if !gs_work::spend(operation.work,poller,1,gs_pager::poll_loader) { return operation.work.status; }
    if bytes.len == 0 {
        let previous = gs_catalog::decode_metered(old,operation.work,poller,gs_pager::poll_loader);
        if previous.status != 0 { return previous.status; }
        if (flags & gs_catalog::RETIRE_STORAGE) == 0 {
            return if previous.kind != gs_catalog::TABLE && previous.kind != gs_catalog::INDEX { 0 } else { gs_catalog::MISUSE };
        }
        if previous.kind != gs_catalog::TABLE && previous.kind != gs_catalog::INDEX { return gs_catalog::MISUSE; }
        let tree = gs_btree::Tree { db: db, root: gs_page::read_u64(gs_catalog::data(old,previous,if previous.kind == gs_catalog::TABLE { 100 } else { 111 }),0),
            owner: previous.id, kind: if previous.kind == gs_catalog::TABLE { gs_page::TREE_TABLE } else { gs_page::TREE_INDEX } };
        var cell: u8[2048] = [0;2048];
        let status = gs_schema_migrate::retire_metered(pager,broker,tree,cell,operation.work,poller,gs_pager::poll_loader);
        if status != 0 { context.diagnostic = Result { status: status, object: previous.id }; } return status;
    }
    let record = gs_catalog::decode_metered(bytes,operation.work,poller,gs_pager::poll_loader); if record.status != 0 { return record.status; }
    // VIEW/TRIGGER/STATISTICS have no physical root. Structural and canonical
    // binding validation remains mandatory; no storage phase is invented.
    if record.kind == gs_catalog::VIEW || record.kind == gs_catalog::TRIGGER { return verify(context,pager,broker,db,schema,bytes); }
    if record.kind == gs_catalog::STATISTICS { return 0; }
    let object = if record.kind == gs_catalog::TABLE { record.id } else {
        gs_page::read_u64(gs_catalog::data(bytes,record,if record.kind == gs_catalog::INDEX { 110 } else { 121 }),0) };
    var empty: u8[0] = []; var offsets: i64[1] = [0];
    var json = gs_json::Budget { broker,operation.owner };
    var result = table_scan(schema,db,context.epoch,object,false,false,if record.kind == gs_catalog::INDEX { record.id } else { 0 },0,empty,offsets,
        pager,broker,gs_engine_runtime::programs,gs_engine_runtime::program_accounting,json,context.clock,
        context.verify.config.value_bytes,context,operation.work,poller,gs_pager::poll_loader);
    if result.status == 0 {
        var values: gs_value::Value[32] = [gs_value::Value {};32]; var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32]; var decoded: u8[32768] = [0;32768];
        let target_id: u64 = if record.kind == gs_catalog::TABLE { 0 } else { record.id };
        let constraints = gs_mutation_constraints::validate_object_metered(schema,db,gs_mutation_constraints::ALL,object,target_id,pager,broker,values,terms,decoded,operation.work,poller,gs_pager::poll_loader);
        result.status = constraints.status; result.subcode = constraints.subcode; result.object = constraints.object; result.constraint = constraints.constraint; result.row = constraints.row;
    }
    if result.status != 0 { context.diagnostic = result; } return result.status;
}
fn preflight(handle: gs_connection_pool::Handle) -> i32 {
    let index = gs_connection_pool::connection_index(gs_engine_runtime::connections,gs_engine_runtime::broker,handle);
    if index < 0 { return gs_catalog::MISUSE; }
    let c .= gs_engine_runtime::connections.contexts[index];
    if c.retiring || !gs_pager::valid(gs_engine_runtime::pager,c.database) || !c.session.initialized || !c.cache.valid || c.session.visibility_dirty { return gs_catalog::MISUSE; }
    if c.native.cursors != 0 { return gs_memory::BUSY; }
    if c.native.readonly || c.native.immutable || gs_engine_runtime::pager.databases[c.database].readonly { return 1008; }
    if !gs_engine_runtime::pager.databases[c.database].statement || gs_engine_runtime::pager.databases[c.database].frozen { return gs_catalog::MISUSE; }
    return 0;
}
fn publish(handle: gs_connection_pool::Handle, records: const u8[:], offsets: const i64[:],
    meter: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, context: Context&, retire: u64 = 0) -> Result {
    let checked = preflight(handle); if checked != 0 { return Result { status: checked }; }
    let c .= gs_engine_runtime::connections.contexts[handle.index];
    if offsets.len < 2 || offsets.len > gs_catalog::MAX_OBJECTS + 1 || offsets[0] != 0 || offsets[offsets.len - 1] != records.len {
        return Result { status: gs_catalog::MISUSE };
    }
    var additions: i64 = 0;
    for i in offsets.len - 1 {
        if !gs_work::spend(meter,polling,1,gs_polling::poll) { return Result { status: meter.status }; }
        if offsets[i] < 0 || offsets[i + 1] - offsets[i] < 16 || offsets[i + 1] > records.len { return Result { status: gs_catalog::MISUSE }; }
        if gs_catalog::cache_index(c.cache,gs_page::read_u64(records,offsets[i] + 8)) < 0 { additions += 1; }
    }
    var status = gs_connection_pool::capacity_metered(gs_engine_runtime::connections,gs_engine_runtime::connection_accounting,
        gs_engine_runtime::broker,handle,max(c.cache.entries.len,c.cache.count + additions),max(c.cache.bytes.len,c.cache.used + records.len),meter,polling,gs_polling::poll);
    if status != 0 { return Result { status: status }; }
    status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,meter,polling,io); if status != 0 { return Result { status: status }; }
    context.diagnostic = Result {};
    status = gs_catalog::publish(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,records,offsets,context,retire,validate,verify);
    let operation = gs_pager::operation(gs_engine_runtime::pager,c.database); meter = operation.work; polling = operation.polling; io = operation.io;
    var result = context.diagnostic; result.status = status; if status == 0 { result.effects = 1; } return result;
}
fn drop(handle: gs_connection_pool::Handle, object: u64,
    meter: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, clock: const gs_builtin::StatementClock&) -> Result {
    let checked = preflight(handle); if checked != 0 { return Result { status: checked }; }
    let c .= gs_engine_runtime::connections.contexts[handle.index];
    var status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,meter,polling,io); if status != 0 { return Result { status: status }; }
    var context = Context { epoch: c.session.schema_epoch, clock: clock, verify: c.verify };
    status = gs_catalog::drop(gs_engine_runtime::pager,gs_engine_runtime::broker,c.session,c.cache,object,context,validate,verify);
    let operation = gs_pager::operation(gs_engine_runtime::pager,c.database); meter = operation.work; polling = operation.polling; io = operation.io;
    var result = context.diagnostic; result.status = status; result.object = object; if status == 0 { result.effects = 1; } return result;
}
fn depends<C,Poll>(bytes: const u8[:], target: u64, meter: gs_work::Meter&, context: C&) -> bool {
    let record = gs_catalog::decode_metered(bytes,meter,context,Poll); if record.status != 0 { meter.status = record.status; return false; }
    let encoded = gs_catalog::data(bytes,record,5); var cursor = gs_catalog::list(encoded,gs_catalog::MAX_OBJECTS);
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return false; }
        let span = gs_catalog::next(encoded,cursor);
        if gs_page::read_u64(encoded,span.offset) == target { return true; }
    }
    return false;
}
fn rename_binding<C,Poll>(bytes: const u8[:], old: const gs_catalog::View&, prospective: const gs_catalog::View&,
    scratch: gs_schema_ddl::Scratch, config: gs_schema_verify::Config, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    meter: gs_work::Meter&, context: C&, cleanup_status: i32&) -> gs_schema_ddl::Result {
    let need = gs_schema_verify::requirements_metered(bytes,old,config,meter,context,Poll);
    if need.status != 0 { return gs_schema_ddl::Result { status: need.status }; }
    let record = gs_catalog::decode_metered(bytes,meter,context,Poll);
    var leases: gs_host::Lease[5] = [gs_host::Lease {};5]; var count: i64 = 0; var result = gs_schema_ddl::Result {};
    let capacities = [need.parser_bytes,need.query_bytes,need.parser_bytes,need.output_bytes,need.metadata_bytes + gs_parser::array_storage(need.pool,0 as u8)];
    for i in 5 {
        result.status = gs_host::admit(broker,owner,gs_memory::METADATA,capacities[i],leases[i]).status;
        if result.status != 0 { break; } count += 1;
    }
    if result.status == 0 {
        var hosts = gs_query_catalog::Hosts {}; var declaration = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {};
        var syntax = gs_parser::Ast {}; var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {};
        var paths = gs_parser::Ast {}; var canonical = gs_query_canonical::Canonical {};
        var json = gs_json::Budget { broker,owner };
        let column_bytes = if record.kind == gs_catalog::VIEW { gs_catalog::data(bytes,record,130).len } else { 0 };
        var buffers = gs_schema_binding::Buffers { sql: gs_schema_verify::filled_metered(need.pool,0 as u8,meter,context,Poll),
            columns: gs_schema_verify::filled_metered(column_bytes,0 as u8,meter,context,Poll),
            dependencies: gs_schema_verify::filled_metered(4 + need.binding.references * 28,0 as u8,meter,context,Poll), name: [0;1024] };
        if meter.status != 0 { result.status = meter.status; }
        else if record.kind == gs_catalog::VIEW {
            let renamed = gs_schema_binding::rename_view_metered(bytes,old,prospective,hosts,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,
                config.options,broker,leases[1],leases[2],leases[3],meter,context,Poll);
            var compiler = gs_schema_ddl::Compiler { sql: "", ast: declaration, json: json, schema: prospective, scratch: scratch, options: config.options.scalar };
            result = gs_schema_ddl::encode_view_metered(compiler,renamed,buffers,canonical,record.id,meter,context,Poll);
        } else {
            var storage = gs_schema_verify::trigger_storage_metered(need.binding,meter,context,Poll);
            if meter.status != 0 { result.status = meter.status; }
            else {
                let renamed = gs_schema_binding::rename_trigger_metered(bytes,old,prospective,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,
                    config.options,broker,leases[0],leases[1],leases[3],meter,context,Poll);
                var compiler = gs_schema_ddl::Compiler { sql: "", ast: declaration, json: json, schema: prospective, scratch: scratch, options: config.options.scalar };
                result = gs_schema_ddl::encode_trigger_metered(compiler,renamed,buffers,storage,canonical,record.id,meter,context,Poll);
            }
        }
    }
    for i in count {
        let released = gs_host::release(broker,leases[count - i - 1]);
        if released != 0 {
            if result.status == 0 { result.status = released; } else if cleanup_status == 0 { cleanup_status = released; }
        }
    }
    return result;
}
// Regenerate only identity-bound dependents. Every encoder's parser/program
// carriers die before the caller destructively reloads its canonical cache.
fn rename_batch<C,Poll>(old: gs_catalog::View, prospective: gs_catalog::View, target: u64,
    scratch: gs_schema_ddl::Scratch, config: gs_schema_verify::Config, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    lease: gs_host::Lease, meter: gs_work::Meter&, context: C&, cleanup_status: i32&) -> gs_schema_ddl::Result {
    var tables: u64[4096] = [0;4096]; var table_count: i64 = 1; tables[0] = target;
    for entry in old.entries {
        if !gs_work::spend(meter,context,1,Poll) { return gs_schema_ddl::Result { status: meter.status }; }
        if entry.kind != gs_catalog::CONSTRAINT_OBJECT { continue; }
        let bytes = old.bytes[entry.offset..entry.offset + entry.length];
        if !depends(bytes,target,meter,context,Poll) { continue; }
        let record = gs_catalog::decode_metered(bytes,meter,context,Poll); let table = gs_page::read_u64(gs_catalog::data(bytes,record,121),0);
        var present = false;
        for i in table_count { if !gs_work::spend(meter,context,1,Poll) { return gs_schema_ddl::Result { status: meter.status }; } if tables[i] == table { present = true; } }
        if !present { if table_count == tables.len { return gs_schema_ddl::Result { status: gs_catalog::LIMIT }; } tables[table_count] = table; table_count += 1; }
    }
    var result = gs_schema_ddl::Result {};
    for table_index in table_count {
        var part = scratch; part.records = scratch.records[result.bytes..]; part.offsets = scratch.offsets[result.records..];
        var added = gs_schema_ddl::Result {};
        {
            var ast = gs_parser::Ast {};
            var json = gs_json::Budget { broker,owner };
            var compiler = gs_schema_ddl::Compiler { sql: "", ast: ast, json: json, schema: prospective, scratch: part, options: config.options.scalar };
            added = gs_schema_ddl::regenerate_table_metered(compiler,tables[table_index],broker,lease,meter,context,Poll);
        }
        if added.status != 0 { return added; }
        for i in added.records + 1 { part.offsets[i] += result.bytes; }
        result.bytes += added.bytes; result.records += added.records;
    }
    for entry in old.entries {
        if !gs_work::spend(meter,context,1,Poll) { return gs_schema_ddl::Result { status: meter.status }; }
        if entry.kind != gs_catalog::VIEW && entry.kind != gs_catalog::TRIGGER { continue; }
        let bytes = old.bytes[entry.offset..entry.offset + entry.length];
        if !depends(bytes,target,meter,context,Poll) { continue; }
        var part = scratch; part.records = scratch.records[result.bytes..]; part.offsets = scratch.offsets[result.records..];
        let added = rename_binding(bytes,old,prospective,part,config,broker,owner,meter,context,cleanup_status,Poll);
        if added.status != 0 { return added; }
        for i in added.records + 1 { part.offsets[i] += result.bytes; }
        result.bytes += added.bytes; result.records += added.records;
    }
    if meter.status != 0 { result.status = meter.status; } return result;
}
fn stage_metered<C,Poll>(old: const gs_catalog::View&, records: const u8[:], offsets: const i64[:], output: gs_catalog::Cache&,
    retire: u64, meter: gs_work::Meter&, context: C&) -> Result {
    let staged = gs_schema_ddl::stage_metered(old,records,offsets,output,meter,context,Poll);
    if staged.status != 0 { return Result { status: staged.status, subcode: staged.subcode, object: staged.object, constraint: staged.constraint }; }
    if retire == 0 { return Result {}; }
    var entries: gs_catalog::Entry[4096] = [gs_catalog::Entry {};4096];
    let selected = gs_catalog::retirement_metered(output,retire,entries,meter,context,Poll); if selected.status != 0 { return Result { status: selected.status }; }
    output.valid = false;
    let removed = gs_catalog::remove_retiring_metered(output,entries[..selected.bytes],meter,context,Poll); if removed != 0 { return Result { status: removed }; }
    let dependencies = gs_catalog::retirement_dependencies_metered(output,entries[..selected.bytes],meter,context,Poll);
    if dependencies != 0 { return Result { status: dependencies }; }
    let checked = gs_catalog::validate_cache_metered(output,meter,context,Poll);
    if checked.status == 0 { output.valid = true; }
    return Result { status: checked.status, subcode: checked.subcode, object: checked.object };
}
fn metadata(handle: gs_connection_pool::Handle, input: gs_schema_ddl::View,
    meter: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, context: Context&) -> Result {
    let c .= gs_engine_runtime::connections.contexts[handle.index]; var lease = gs_host::Lease {}; var result = Result {};
    result.status = gs_host::admit(gs_engine_runtime::broker,handle.owner,gs_memory::METADATA,
        16384 + gs_parser::array_storage(input.metadata.length,0 as u8),lease).status;
    if result.status != 0 { return result; }
    {
        var records = gs_schema_verify::filled_metered(input.metadata.length,0 as u8,meter,polling,gs_polling::poll);
        var offsets: i64[2] = [0;2];
        if meter.status != 0 { result.status = meter.status; }
        else {
            let materialized = gs_schema_ddl::materialize_metadata_metered(input,c.session,records,offsets,meter,polling,gs_polling::poll);
            result.status = materialized.status; result.subcode = materialized.subcode; result.object = materialized.object; result.constraint = materialized.constraint;
            if result.status == 0 {
                let published = publish(handle,records,offsets,meter,polling,io,context);
                result.status = published.status; result.cleanup_status = published.cleanup_status; result.subcode = published.subcode; result.constraint = published.constraint; result.row = published.row; result.effects = published.effects;
                result.spill = published.spill;
                if published.status != 0 && published.object != 0 { result.object = published.object; }
            }
        }
    }
    cleanup(result,gs_host::release(gs_engine_runtime::broker,lease)); return result;
}
// Access checks precede reads, admissions, allocations or publication.
fn execute(handle: gs_connection_pool::Handle, blueprint: gs_ddl_store::Handle, meter: gs_work::Meter&,
    polling: gs_polling::Native&, io: gs_native::IOBudget&, clock: const gs_builtin::StatementClock&,
    spill: gs_schema_migrate::IndexSpill&, options: gs_query_execute::Options = gs_query_execute::Options {}) -> Result {
    let checked = preflight(handle); if checked != 0 { return Result { status: checked }; }
    if !gs_memory::same(handle.owner,blueprint.owner) { return Result { status: gs_catalog::MISUSE }; }
    if spill.run.pool != 0 { return Result { status: gs_memory::BUSY }; }
    let c .= gs_engine_runtime::connections.contexts[handle.index];
    var context = Context { connection: handle,
        sort_options: gs_query_sort::Options { memory_bytes: options.memory_bytes, max_fan_in: options.merge_fan_in },
        epoch: c.session.schema_epoch, clock: clock, verify: c.verify };
    var result = execute_blueprint(handle,blueprint,meter,polling,io,context);
    spill = context.spill;
    close_result(result,close_spill(handle,spill,io)); return result;
}
fn execute_blueprint(handle: gs_connection_pool::Handle, blueprint: gs_ddl_store::Handle, meter: gs_work::Meter&,
    polling: gs_polling::Native&, io: gs_native::IOBudget&, context: Context&) -> Result {
    let c .= gs_engine_runtime::connections.contexts[handle.index];
    var input = gs_ddl_store::empty(gs_engine_runtime::ddl);
    let viewed = gs_ddl_store::view(gs_engine_runtime::ddl,gs_engine_runtime::broker,blueprint,input);
    if viewed != 0 { return Result { status: viewed }; }
    if input.session.db != c.database || input.session.schema_epoch != c.session.schema_epoch || input.session.generation != c.session.generation {
        return Result { status: gs_schema_ddl::SCHEMA_CHANGED };
    }
    var status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,meter,polling,io); if status != 0 { return Result { status: status }; }
    let state = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database);
    let initial_operation = gs_pager::operation(gs_engine_runtime::pager,c.database); meter = initial_operation.work; polling = initial_operation.polling; io = initial_operation.io;
    if state.status != 0 { return Result { status: state.status }; }
    if state.state.catalog_generation != c.session.generation || state.state.next_object_id != c.session.next_object { return Result { status: gs_schema_ddl::SCHEMA_CHANGED }; }
    if input.kind == 0 { return Result {}; }
    if input.action == gs_schema_ddl::DROP { return drop(handle,input.result.drop,meter,polling,io,context.clock); }
    if input.action == gs_schema_ddl::METADATA { return metadata(handle,input,meter,polling,io,context); }
    let record_count = if input.result.rename { c.cache.count } else { 1 + input.constraints.len + input.indexes.len };
    var column_count = input.columns.len; var constraint_count = input.constraints.len; var index_count = input.indexes.len;
    if input.result.rename {
        var total_indexes: i64 = 0;
        for entry in c.cache.entries[..c.cache.count] {
            if !gs_work::spend(meter,polling,1,gs_polling::poll) { return Result { status: meter.status }; }
            if entry.kind == gs_catalog::INDEX { total_indexes += 1; }
            if entry.kind != gs_catalog::TABLE { continue; }
            let encoded = c.cache.bytes[entry.offset..entry.offset + entry.length];
            let record = gs_catalog::decode_metered(encoded,meter,polling,gs_polling::poll);
            if record.status != 0 { return Result { status: record.status }; }
            column_count = max(column_count,gs_page::read_u32(gs_catalog::data(encoded,record,103),0) as i64);
            constraint_count = max(constraint_count,gs_page::read_u32(gs_catalog::data(encoded,record,105),0) as i64);
        }
        index_count = max(index_count,total_indexes);
    }
    let bytes = input.pool.len * 8 + input.constraints.len * input.definition.length + input.columns.len * 128 +
        record_count * 512 + 131072 + (if input.result.rename { c.cache.used * 4 } else { 0 });
    if bytes > (gs_memory::MAX_LIMIT / 8) as i64 { return Result { status: gs_catalog::LIMIT }; }
    let literal_bytes = if input.result.rename { min(c.verify.config.value_bytes,4096 + input.pool.len + c.cache.used) } else { 0 };
    var lease = gs_host::Lease {}; var result = Result {};
    let charge = bytes as u64 * 6 + c.cache.used as u64 * 2 + (c.cache.count + record_count) as u64 * 128 +
        column_count as u64 * 1024 + (constraint_count + index_count) as u64 * 512 + record_count as u64 * 2048 +
        2097152 + literal_bytes as u64 * 2;
    result.status = gs_host::admit(gs_engine_runtime::broker,handle.owner,gs_memory::METADATA,charge,lease).status;
    if result.status != 0 { return result; }
    {
        var pool = gs_schema_verify::filled_metered(bytes,0 as u8,meter,polling,gs_polling::poll);
        var records = gs_schema_verify::filled_metered(bytes,0 as u8,meter,polling,gs_polling::poll);
        var offsets = gs_schema_verify::filled_metered(record_count + 1,0 as i64,meter,polling,gs_polling::poll);
        var columns = gs_schema_verify::filled_metered(column_count,gs_schema_ddl::Column {},meter,polling,gs_polling::poll);
        var constraints = gs_schema_verify::filled_metered(constraint_count,gs_schema_ddl::Constraint {},meter,polling,gs_polling::poll);
        var indexes = gs_schema_verify::filled_metered(index_count,gs_schema_ddl::Index {},meter,polling,gs_polling::poll);
        var dependencies: gs_schema_ddl::Dependency[4096] = [gs_schema_ddl::Dependency {};4096];
        var bindings = gs_schema_verify::filled_metered(column_count,gs_schema_compile::Binding {},meter,polling,gs_polling::poll);
        var names = gs_schema_verify::filled_metered(column_count,gs_binder::ColumnBinding { name: "" },meter,polling,gs_polling::poll);
        var defined: bool[0] = []; var arena: u8[0] = [];
        var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4095] = [0;4095];
        var atoms: u8[0] = []; var children: u32[0] = [];
        var literal = gs_schema_verify::filled_metered(literal_bytes,0 as u8,meter,polling,gs_polling::poll);
        let scratch = gs_schema_ddl::Scratch { pool: pool, records: records, offsets: offsets, columns: columns, constraints: constraints, indexes: indexes,
            dependencies: dependencies, bindings: bindings, names: names, defined: defined, arena: arena,
            lower: gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: literal } };
        var staged_entries = gs_schema_verify::filled_metered(c.cache.count + record_count,gs_catalog::Entry {},meter,polling,gs_polling::poll);
        var staged_bytes = gs_schema_verify::filled_metered(c.cache.used + bytes,0 as u8,meter,polling,gs_polling::poll);
        var staged = gs_catalog::Cache { entries: staged_entries, bytes: staged_bytes };
        if meter.status != 0 { result.status = meter.status; }
        else {
            status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,meter,polling,io);
            let operation .= gs_engine_runtime::pager.databases[c.database];
            var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling, native_status: operation.native_status, native_error: operation.native_error };
            var materialized = gs_schema_ddl::Result { status: status };
            var json = gs_json::Budget { gs_engine_runtime::broker,handle.owner };
            if status == 0 {
                let old_schema = gs_catalog::view(c.cache);
                materialized = gs_schema_ddl::materialize_metered(input,c.session,old_schema,gs_engine_runtime::pager,gs_engine_runtime::broker,
                    scratch,json,lease,operation.work,poller,gs_pager::poll_loader);
            }
            meter = operation.work; polling = operation.polling; io = operation.budget;
            result = Result { status: materialized.status, subcode: materialized.subcode, object: materialized.object, constraint: materialized.constraint, node: materialized.node, start: materialized.start, end: materialized.end };
            if result.status == 0 {
                let old_schema = gs_catalog::view(c.cache);
                let checked_stage = stage_metered(old_schema,records[..materialized.bytes],offsets[..materialized.records + 1],staged,materialized.drop,meter,polling,gs_polling::poll);
                if checked_stage.status != 0 { result = checked_stage; }
            }
            if result.status == 0 && input.action == gs_schema_ddl::REPLACE {
                operation.work = meter; operation.polling = polling; operation.budget = io;
                let prospective = gs_catalog::view(staged);
                let owner = if input.kind == gs_catalog::INDEX { input.object } else { materialized.object };
                let scanned = table_scan(prospective,c.database,c.session.schema_epoch,owner,true,materialized.rewrite,
                    if input.kind == gs_catalog::INDEX { materialized.object } else { 0 },c.session.next_object + (input.first_new - input.session.next_object),records[..materialized.bytes],offsets[..materialized.records + 1],
                    gs_engine_runtime::pager,gs_engine_runtime::broker,gs_engine_runtime::programs,gs_engine_runtime::program_accounting,json,
                    context.clock,c.verify.config.value_bytes,context,operation.work,poller,gs_pager::poll_loader);
                result.status = scanned.status; result.cleanup_status = scanned.cleanup_status; result.subcode = scanned.subcode; result.constraint = scanned.constraint; result.row = scanned.row;
                result.spill = scanned.spill;
                if scanned.status != 0 && scanned.object != 0 { result.object = scanned.object; }
                result.rows = scanned.rows; result.entries = scanned.entries;
                meter = operation.work; io = operation.budget; polling = operation.polling;
            }
            if result.status == 0 && input.action == gs_schema_ddl::REPLACE {
                let old_schema = gs_catalog::view(c.cache);
                let checked_stage = stage_metered(old_schema,records[..materialized.bytes],offsets[..materialized.records + 1],staged,materialized.drop,meter,polling,gs_polling::poll);
                if checked_stage.status != 0 { result = checked_stage; }
            }
            if result.status == 0 && materialized.rename {
                let old_schema = gs_catalog::view(c.cache); let prospective = gs_catalog::view(staged);
                let renamed = rename_batch(old_schema,prospective,input.object,scratch,c.verify.config,gs_engine_runtime::broker,handle.owner,lease,meter,polling,result.cleanup_status,gs_polling::poll);
                result.status = renamed.status; materialized.bytes = renamed.bytes; materialized.records = renamed.records;
                if renamed.status != 0 { result.subcode = renamed.subcode; result.object = renamed.object; result.constraint = renamed.constraint; result.node = renamed.node; result.start = renamed.start; result.end = renamed.end; }
            }
            if result.status == 0 {
                let published = publish(handle,records[..materialized.bytes],offsets[..materialized.records + 1],meter,polling,io,context,materialized.drop);
                result.status = published.status; cleanup(result,published.cleanup_status);
                result.spill = published.spill;
                if published.status != 0 { if published.object != 0 { result.object = published.object; } result.subcode = published.subcode; result.constraint = published.constraint; result.row = published.row; }
                result.effects = published.effects;
            }
        }
    }
    cleanup(result,gs_host::release(gs_engine_runtime::broker,lease)); return result;
}
