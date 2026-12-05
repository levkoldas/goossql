import .engine_connection;
import .engine_transaction;
import .engine_ddl;
import .c_administration_state;
import .c_administration_io;
import .compaction;
namespace gs_engine_c_administration;

// PDF §§8,23,24,32. One runtime child token owns each native administration
// attempt, including failed begin/create and indeterminate publication cleanup.
// The connection's existing backup pin blocks writes and close; SQL read work
// uses independent operation meters and cannot reset a paused backup's budget.
struct Verification { index: i64 = -1 }
struct Size { status: i32 = 0, columns: i64 = 0, row: i64 = 1, record: i64 = 1, roots: i64 = 0 }
fn invalid() -> gs_c_administration_state::Result { return gs_c_administration_state::Result { status: gs_memory::MISUSE }; }
fn job_index(job: gs_runtime::Handle) -> i64 {
    if gs_engine_connection::check_access() != 0 { return -1; }
    let token = gs_runtime::child_index(gs_engine_runtime::runtime,job,gs_runtime::BACKUP);
    if token < 0 { return -1; }
    let slot .= gs_engine_runtime::runtime.slots[token]; let index = slot.context;
    if index < 0 || index >= gs_c_administration_state::directory.records.len { return -1; }
    let r .= gs_c_administration_state::directory.records[index];
    if !r.active || !gs_engine_connection::same_public(r.job,job) || slot.pool_generation != job.object_id ||
       !gs_memory::same(slot.owner,r.owner) || gs_engine_connection::context_index(r.connection) < 0 { return -1; }
    return index;
}
fn retain(result: gs_c_administration_state::Result&, status: i32) {
    if status == 0 { return; }
    if result.status == 0 { result.status = status; }
    else if result.cleanup_status == 0 { result.cleanup_status = status; }
}
fn snapshot(index: i64) -> gs_c_administration_state::Result {
    let r .= gs_c_administration_state::directory.records[index]; var result = r.result;
    result.job = r.job; result.polling = r.polling;
    if r.handle.pool == 0 || r.creation.active { result.backup.cleanup_pending = true; }
    return result;
}
fn capture(index: i64, result: gs_backup::Result) -> gs_c_administration_state::Result {
    let r .= gs_c_administration_state::directory.records[index];
    r.result.backup = result; r.result.status = result.status;
    r.result.cleanup_status = gs_host::sql_native(result.cleanup_status);
    if r.result.status == 0 { r.result.status = r.result.cleanup_status; }
    return snapshot(index);
}
fn accounting(index: i64, adapter: gs_c_administration_io::Adapter&) {
    let r .= gs_c_administration_state::directory.records[index];
    if adapter.native.accounting_failure.status != 0 || adapter.native.accounting_failure.secondary_status != 0 {
        r.result.accounting = adapter.native.accounting_failure;
        retain(r.result,gs_host::status_of(adapter.native.accounting_failure,0));
    }
}
fn admitted(connection: gs_runtime::Handle, kind: u8, options: gs_c_administration_state::Options) -> gs_c_administration_state::Result {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return gs_c_administration_state::Result { status: guarded }; }
    let ci = gs_engine_connection::context_index(connection); if ci < 0 { return invalid(); }
    let c .= gs_engine_runtime::connections.contexts[ci];
    if options.pages_per_step == 0 || (options.integrity != gs_integrity::QUICK && options.integrity != gs_integrity::FULL) ||
       options.sort_bytes < 4096 || options.bitmap_bytes < 0 ||
       options.byte_limit < 12288 || options.byte_limit > 9223372036854775807 { return invalid(); }
    if c.retiring || c.native.backup != 0 || c.native.cursors != 0 { return gs_c_administration_state::Result { status: gs_memory::BUSY }; }
    if kind != gs_c_administration_state::CREATE {
        if !gs_pager::valid(gs_engine_runtime::pager,c.database) || !c.cache.valid || c.session.visibility_dirty { return invalid(); }
        let d .= gs_engine_runtime::pager.databases[c.database];
        if d.active || d.statement || d.frozen { return gs_c_administration_state::Result { status: gs_memory::BUSY }; }
        if kind != gs_c_administration_state::INTEGRITY && c.memory { return invalid(); }
        if !c.memory && (c.native.state == gs_connection_io::RETIRED || !c.native.recovery.locks_held) { return invalid(); }
    } else if c.database >= 0 || gs_connection_io::resources(c.native) { return invalid(); }
    let index, status = gs_c_administration_state::allocate(gs_engine_runtime::broker);
    if status != 0 { return gs_c_administration_state::Result { status: status }; }
    let allocated = gs_runtime::allocate_child(gs_engine_runtime::runtime,gs_engine_runtime::runtime_accounting,
        gs_engine_runtime::broker,connection,gs_runtime::BACKUP);
    if allocated.status != 0 {
        let closed = gs_c_administration_state::release(gs_engine_runtime::broker,index);
        return gs_c_administration_state::Result { status: allocated.status, cleanup_status: closed };
    }
    let r .= gs_c_administration_state::directory.records[index];
    r.connection = connection; r.job = allocated.handle; r.kind = kind; r.options = options;
    r.owner = gs_engine_connection::pool_handle(ci).owner;
    let token = gs_runtime::child_index(gs_engine_runtime::runtime,r.job,gs_runtime::BACKUP);
    gs_engine_runtime::runtime.slots[token].context = index; gs_engine_runtime::runtime.slots[token].pool_generation = r.job.object_id;
    gs_engine_runtime::runtime.slots[token].owner = r.owner; c.native.backup = r.job.object_id;
    r.result.status = gs_operation::begin(r.source.work,r.polling,r.io,options.operation);
    return snapshot(index);
}
fn external(index: i64) -> gs_query_sort::Workspace {
    let r .= gs_c_administration_state::directory.records[index];
    let ci = gs_engine_connection::context_index(r.connection); let c .= gs_engine_runtime::connections.contexts[ci];
    return gs_query_sort::Workspace { slab: gs_engine_runtime::slab, tracker: gs_engine_runtime::tracker,
        run: gs_engine_runtime::runs.runs[r.run.index], quota: c.quota, rows: gs_engine_runtime::rows,
        sorter: gs_engine_runtime::sorts, io: r.io, owner: r.owner,
        runtime: gs_engine_runtime::runtime.identity, invocation: gs_temporary::external_invocation(r.run),
        options: gs_query_sort::Options { memory_bytes: r.options.sort_bytes, hard_row_bytes: 4096, temp_parent: c.temporary_directory } };
}
// Only numeric handles outlive verification's admitted local backing. Cleanup
// reconstructs the ownership carrier with an empty bitmap; close never reads it.
fn close_verification(index: i64) -> i32 {
    let r .= gs_c_administration_state::directory.records[index];
    let detached = gs_integrity_backup::close(gs_engine_runtime::pager,gs_engine_runtime::broker,r.attachment);
    if detached != 0 { return detached; }
    if r.run.pool != 0 {
        let e = external(index);
        let compared = gs_integrity_logical::close_comparison(gs_engine_runtime::broker,e,r.comparison); if compared != 0 { return compared; }
        var empty: u8[0] = []; var ownership = gs_integrity_ownership::State { bitmap: empty, input: r.ownership_input, sorted: r.ownership_sorted };
        let owned = gs_integrity_ownership::close(gs_engine_runtime::broker,e,ownership);
        r.ownership_input = ownership.input; r.ownership_sorted = ownership.sorted; if owned != 0 { return owned; }
        if e.run.active {
            let cleaned = gs_temporary::cleanup(gs_engine_runtime::broker,gs_engine_runtime::tracker,e.run,e.quota);
            if cleaned.status != 0 { return cleaned.status; }
        }
        let released = gs_temporary::release_run(gs_engine_runtime::runs,gs_engine_runtime::broker,r.run); if released != 0 { return released; }
    }
    if r.logical_lease.active { let released = gs_host::release(gs_engine_runtime::broker,r.logical_lease); if released != 0 { return released; } }
    if r.physical_lease.active { let released = gs_host::release(gs_engine_runtime::broker,r.physical_lease); if released != 0 { return released; } }
    return 0;
}
fn release(index: i64) -> gs_c_administration_state::Result {
    let r .= gs_c_administration_state::directory.records[index];
    if gs_engine_runtime::tracker.in_flight {
        let fixed = gs_native_budget::reconcile(gs_engine_runtime::broker,gs_engine_runtime::tracker);
        if fixed.status != 0 || fixed.secondary_status != 0 { r.result.accounting = fixed; retain(r.result,gs_host::status_of(fixed,0)); return snapshot(index); }
    }
    let closed = close_verification(index); if closed != 0 { retain(r.result,closed); return snapshot(index); }
    if r.handle.pool != 0 || r.creation.active { return snapshot(index); }
    if r.build_lease.active {
        let ended = gs_host::release(gs_engine_runtime::broker,r.build_lease); if ended != 0 { retain(r.result,ended); return snapshot(index); }
    }
    if r.creation_lease.active {
        let ended = gs_host::release(gs_engine_runtime::broker,r.creation_lease); if ended != 0 { retain(r.result,ended); return snapshot(index); }
    }
    if r.directory != 0 {
        let ended = gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,r.directory);
        if ended.status != 0 || ended.secondary_status != 0 { r.result.accounting = ended; retain(r.result,gs_host::status_of(ended,0)); return snapshot(index); }
    }
    let uncharged = gs_c_administration_state::uncharge(gs_engine_runtime::broker,index);
    if uncharged != 0 { retain(r.result,uncharged); return snapshot(index); }
    var result = r.result; result.polling = r.polling; var job = r.job; let connection = r.connection;
    let ended = gs_runtime::release_child(gs_engine_runtime::runtime,gs_engine_runtime::broker,job,gs_runtime::BACKUP);
    if ended != 0 { retain(r.result,ended); return snapshot(index); }
    let ci = gs_engine_connection::context_index(connection); gs_engine_runtime::connections.contexts[ci].native.backup = 0;
    result.job = job; retain(result,gs_c_administration_state::release(gs_engine_runtime::broker,index)); return result;
}
fn recovery(index: i64) -> i32 {
    let r .= gs_c_administration_state::directory.records[index];
    let ci = gs_engine_connection::context_index(r.connection); let c .= gs_engine_runtime::connections.contexts[ci];
    if c.memory || (!c.native.recovery.cleanup_owned && c.native.recovery.pending_handle == 0 && c.native.pending_handle == 0) { return 0; }
    let committed = c.native.recovery.cleanup_pending && !c.native.recovery.retired &&
        gs_engine_runtime::pager.databases[c.database].committed_sequence > c.native.recovery.original_sequence;
    if committed { r.result.recovery.effect = gs_recovery::COMMITTED; }
    if c.native.pending_handle != 0 {
        let ended = gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,c.native.pending_handle);
        if ended.status != 0 || ended.secondary_status != 0 { r.result.accounting = ended; return gs_host::status_of(ended,0); }
    }
    if !c.native.recovery.cleanup_owned && c.native.recovery.pending_handle == 0 { return 0; }
    var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
        tracker: gs_engine_runtime::tracker, budget: r.io }, polling: r.polling };
    r.result.recovery = gs_pager::retry_cleanup(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,adapter,
        c.native.recovery,r.source.work,r.polling,r.io);
    if committed { r.result.recovery.effect = gs_recovery::COMMITTED; }
    accounting(index,adapter);
    if !c.native.recovery.cleanup_pending && !c.native.recovery.cleanup_owned && !c.native.recovery.retired {
        c.native.state = gs_connection_io::OPEN;
    }
    return if r.result.recovery.status != 0 { r.result.recovery.status } else { r.result.status };
}
fn source(index: i64) -> i32 {
    let r .= gs_c_administration_state::directory.records[index];
    let ci = gs_engine_connection::context_index(r.connection); let c .= gs_engine_runtime::connections.contexts[ci];
    let cleaned = recovery(index); if cleaned != 0 { return cleaned; }
    let d .= gs_engine_runtime::pager.databases[c.database];
    if d.cleanup_pending { return gs_memory::BUSY; }
    r.source.connection_id = r.connection.object_id; r.source.directory = c.native.directory; r.source.file = c.native.file;
    r.source.name = c.native.name[..c.native.name_length]; r.source.uuid = c.native.recovery.uuid;
    r.source.sequence = d.committed_sequence; r.source.bytes = d.committed_state.page_count * 4096;
    r.source.contract = gs_format::production_contract(); r.source.locks_held = c.native.recovery.locks_held;
    return 0;
}
fn destination(index: i64, path: const u8[:]) -> i32 {
    let r .= gs_c_administration_state::directory.records[index];
    let polled = gs_polling::poll(r.polling); if polled != 0 { return polled; }
    let opened = gs_native_budget::open_directory(gs_engine_runtime::broker,gs_engine_runtime::tracker,path,r.directory);
    r.result.accounting = opened; return gs_host::status_of(opened,0);
}
fn backup_begin(connection: gs_runtime::Handle, directory: const u8[:], name: const u8[:],
    options: gs_c_administration_state::Options = gs_c_administration_state::Options {}) -> gs_c_administration_state::Result {
    let manifest = gs_backup::Manifest {};
    return begin(connection,directory,name,options,gs_c_administration_state::BACKUP,false,manifest);
}
fn restore_begin(connection: gs_runtime::Handle, directory: const u8[:], name: const u8[:], supplied: bool,
    manifest: const gs_backup::Manifest&, options: gs_c_administration_state::Options = gs_c_administration_state::Options {}) -> gs_c_administration_state::Result {
    return begin(connection,directory,name,options,gs_c_administration_state::RESTORE,supplied,manifest);
}
fn begin(connection: gs_runtime::Handle, directory: const u8[:], name: const u8[:], options: gs_c_administration_state::Options,
    kind: u8, supplied: bool, manifest: const gs_backup::Manifest&) -> gs_c_administration_state::Result {
    if !gs_backup::valid_name(name) { return invalid(); }
    let allocated = admitted(connection,kind,options); if allocated.job.object_id == 0 { return allocated; }
    let index = job_index(allocated.job); let r .= gs_c_administration_state::directory.records[index];
    var status = allocated.status;
    if status == 0 { status = source(index); }
    if status == 0 { status = destination(index,directory); }
    if status != 0 { r.result.status = status; return release(index); }
    var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
        tracker: gs_engine_runtime::tracker, budget: r.io }, polling: r.polling };
    let target = gs_backup::Destination { directory: r.directory, name: name };
    var result = gs_backup::Result {};
    if kind == gs_c_administration_state::RESTORE {
        result = gs_backup::restore_begin(gs_c_administration_state::backups,gs_c_administration_state::backup_accounting,
            gs_engine_runtime::broker,r.owner,adapter,r.source,target,supplied,manifest);
    } else if kind == gs_c_administration_state::COMPACT {
        result = gs_compaction::begin(gs_c_administration_state::backups,gs_c_administration_state::backup_accounting,
            gs_engine_runtime::broker,r.owner,adapter,r.source,target);
    } else {
        result = gs_backup::begin(gs_c_administration_state::backups,gs_c_administration_state::backup_accounting,
            gs_engine_runtime::broker,r.owner,adapter,r.source,target);
    }
    r.handle = result.handle; capture(index,result); accounting(index,adapter);
    return if r.handle.pool == 0 { release(index) } else { snapshot(index) };
}
fn backup_progress(job: gs_runtime::Handle) -> gs_c_administration_state::Result {
    let index = job_index(job); if index < 0 { return invalid(); }
    let r .= gs_c_administration_state::directory.records[index];
    if r.handle.pool == 0 { return snapshot(index); }
    let checked = gs_backup::index(gs_c_administration_state::backups,gs_engine_runtime::broker,r.source,r.handle);
    if checked < 0 { return invalid(); }
    var result = r.result; result.job = r.job;
    result.backup = gs_backup::snapshot(gs_c_administration_state::backups.jobs[checked],r.handle); return result;
}
fn backup_step(job: gs_runtime::Handle, pages: u64) -> gs_c_administration_state::Result {
    let index = job_index(job); if index < 0 || pages == 0 { return invalid(); }
    let r .= gs_c_administration_state::directory.records[index];
    if r.kind != gs_c_administration_state::BACKUP && r.kind != gs_c_administration_state::RESTORE { return invalid(); }
    var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
        tracker: gs_engine_runtime::tracker, budget: r.io }, polling: r.polling };
    let result = gs_backup::step(gs_c_administration_state::backups,gs_engine_runtime::broker,adapter,r.source,r.handle,pages);
    capture(index,result); accounting(index,adapter); return snapshot(index);
}

fn expression_registers(bytes: const u8[:]) -> i64 {
    if bytes.len < 8 { return 0; }
    // The schema tree bounds each ordinary AST node's lowering (including
    // short-circuit branch destinations); no configured million-register bank.
    return min(gs_schema_expression::MAX_NODES,gs_page::read_u32(bytes,0) as i64) * 4;
}
fn sizes(index: i64, full: bool) -> Size, i64 {
    let r .= gs_c_administration_state::directory.records[index];
    let ci = gs_engine_connection::context_index(r.connection); let c .= gs_engine_runtime::connections.contexts[ci];
    let schema = gs_catalog::view(c.cache); var result = Size {}; var registers: i64 = 0;
    let installed = gs_pager::set_operation(gs_engine_runtime::pager,c.database,r.source.work,r.polling,r.io);
    if installed != 0 { return Size { status: installed },0; }
    for entry in schema.entries {
        if !gs_work::spend(r.source.work,r.polling,1,gs_polling::poll) { result.status = r.source.work.status; break; }
        result.record = max(result.record,entry.length);
        if entry.kind == gs_catalog::TABLE || entry.kind == gs_catalog::INDEX { result.roots += 1; }
        if !full { continue; }
        let bytes = schema.bytes[entry.offset..entry.offset + entry.length];
        let record = gs_catalog::decode_metered(bytes,r.source.work,r.polling,gs_polling::poll);
        if record.status != 0 { result.status = record.status; break; }
        if entry.kind == gs_catalog::TABLE {
            let columns = gs_catalog::data(bytes,record,103); var cursor = gs_catalog::list(columns,1024);
            if cursor.status != 0 { result.status = cursor.status; break; }
            result.columns = max(result.columns,cursor.count);
            for column in cursor.count {
                let span = gs_catalog::next(columns,cursor);
                if cursor.status != 0 { result.status = cursor.status; break; }
                let encoded = columns[span.offset..span.offset + span.length];
                let decoded = gs_catalog::decode_column_metered(encoded,r.source.work,r.polling,gs_polling::poll);
                if decoded.status != 0 { result.status = decoded.status; break; }
                registers = max(registers,expression_registers(encoded[decoded.expression.offset..decoded.expression.offset + decoded.expression.length]));
            }
            if result.status != 0 { break; }
            let shape = gs_engine_ddl::shape(schema,c.database,entry.id,gs_engine_runtime::pager,gs_engine_runtime::broker,
                r.source.work,r.polling,gs_polling::poll);
            if shape.status != 0 { result.status = shape.status; break; } result.row = max(result.row,shape.bytes);
        } else if entry.kind == gs_catalog::INDEX {
            let terms = gs_catalog::data(bytes,record,112); var cursor = gs_catalog::list(terms,32);
            for term in cursor.count {
                let span = gs_catalog::next(terms,cursor); if cursor.status != 0 { result.status = cursor.status; break; }
                let encoded = terms[span.offset..span.offset + span.length];
                if encoded[0] == 1 { registers = max(registers,expression_registers(encoded[16..])); }
            }
            registers = max(registers,expression_registers(gs_catalog::data(bytes,record,115)));
        } else if entry.kind == gs_catalog::CONSTRAINT_OBJECT && gs_page::read_u16(gs_catalog::data(bytes,record,120),0) == 4 {
            registers = max(registers,expression_registers(gs_catalog::data(bytes,record,123)));
        }
        if result.status != 0 { break; }
    }
    let operation = gs_pager::operation(gs_engine_runtime::pager,c.database);
    r.io = operation.io;
    return result,registers;
}
fn check_image(index: i64, file: u64, manifest: const gs_backup::Manifest&, attach: bool,
    meter: gs_work::Meter&) -> gs_integrity::Result {
    let r .= gs_c_administration_state::directory.records[index];
    let ci = gs_engine_connection::context_index(r.connection); let c .= gs_engine_runtime::connections.contexts[ci];
    let full = r.options.integrity == gs_integrity::FULL || r.kind == gs_c_administration_state::COMPACT;
    // Source and destination have identical logical rows; compaction can only
    // reduce catalog storage by discarding advisory statistics.
    r.source.work = meter; let size, registers_count = sizes(index,full); meter = r.source.work;
    if size.status != 0 { return gs_integrity::Result { status: size.status }; }
    let entries_count = c.cache.count; let catalog_count = c.cache.used;
    let pages = if attach { manifest.file_bytes / 4096 } else {
        gs_engine_runtime::pager.databases[c.database].committed_state.page_count };
    let bitmap_count = min(r.options.bitmap_bytes,((pages + 7) / 8) as i64);
    let physical_bytes = gs_integrity::SCRATCH_BASE + 65536 +
        gs_parser::array_storage(entries_count,gs_catalog::Entry {}) + gs_parser::array_storage(catalog_count,0 as u8) +
        gs_parser::array_storage(bitmap_count,0 as u8);
    let arena_count = if full && registers_count != 0 { c.verify.config.value_bytes } else { 0 };
    let logical_bytes = gs_integrity::SCRATCH_BASE + 65536 + size.columns as u64 * 512 +
        registers_count as u64 * 97 + size.row as u64 + arena_count as u64;
    var result = gs_integrity::Result {};
    result.status = gs_host::admit(gs_engine_runtime::broker,r.owner,gs_memory::METADATA,physical_bytes,r.physical_lease).status;
    if result.status == 0 && full {
        result.status = gs_host::admit(gs_engine_runtime::broker,r.owner,gs_memory::METADATA,logical_bytes,r.logical_lease).status;
    }
    if result.status != 0 { return result; }
    let allocated = gs_temporary::allocate_run(gs_engine_runtime::runs,gs_engine_runtime::run_accounting,gs_engine_runtime::broker,r.owner);
    r.run = allocated.handle; if allocated.status != 0 { return gs_integrity::Result { status: allocated.status }; }
    {
        var page: u8[4096] = [0;4096]; var other: u8[4096] = [0;4096]; var previous: u8[2048] = [0;2048];
        var stack: gs_integrity::Frame[64] = [gs_integrity::Frame {};64];
        var marks = gs_schema_verify::filled_metered(bitmap_count,0 as u8,meter,r.polling,gs_polling::poll);
        var entries = gs_schema_verify::filled_metered(entries_count,gs_catalog::Entry {},meter,r.polling,gs_polling::poll);
        var bytes = gs_schema_verify::filled_metered(catalog_count,0 as u8,meter,r.polling,gs_polling::poll);
        var cache = gs_catalog::Cache { entries: entries, bytes: bytes };
        var physical = gs_integrity::Scratch { page: page, other: other, previous: previous, stack: stack,
            ownership: gs_integrity_ownership::State { bitmap: marks } };
        var db = c.database;
        if attach && meter.status == 0 {
            var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
                tracker: gs_engine_runtime::tracker, budget: r.io }, polling: r.polling };
            result = gs_integrity_backup::attach(gs_engine_runtime::pager,gs_engine_runtime::broker,r.owner,adapter,file,manifest,
                gs_integrity_backup::Options { r.job.object_id,gs_engine_runtime::runtime.key0,gs_engine_runtime::runtime.key1 },
                r.attachment,meter,r.polling,r.io);
            db = r.attachment.db; accounting(index,adapter);
        }
        if result.status == 0 { result.status = meter.status; }
        if result.status == 0 {
            let e = external(index);
            result = gs_integrity::physical(gs_engine_runtime::pager,gs_engine_runtime::broker,db,
                if full { gs_integrity::FULL } else { gs_integrity::QUICK },gs_format::production_contract(),
                r.physical_lease,cache,physical,e,meter,r.polling,gs_polling::poll);
            r.ownership_input = physical.ownership.input; r.ownership_sorted = physical.ownership.sorted;
            if result.status == 0 && full {
                let schema = gs_catalog::view(cache);
                gs_integrity_logical::verify_catalog(gs_engine_runtime::broker,r.owner,schema,
                    c.verify.config,result,meter,r.polling,gs_polling::poll);
                if result.status == 0 {
                    var bindings = gs_schema_verify::filled_metered(size.columns,gs_schema_compile::Binding {},meter,r.polling,gs_polling::poll);
                    var columns = gs_schema_verify::filled_metered(size.columns,gs_integrity_logical::Column {},meter,r.polling,gs_polling::poll);
                    var ordinals = gs_schema_verify::filled_metered(size.columns,0 as i64,meter,r.polling,gs_polling::poll);
                    var targets = gs_schema_verify::filled_metered(size.columns,gs_generated_row::Target {},meter,r.polling,gs_polling::poll);
                    var mapping = gs_schema_verify::filled_metered(size.columns,0 as i64,meter,r.polling,gs_polling::poll);
                    var nodes = gs_schema_verify::filled_metered(size.columns,gs_generated_row::Node {},meter,r.polling,gs_polling::poll);
                    var order = gs_schema_verify::filled_metered(size.columns,0 as i64,meter,r.polling,gs_polling::poll);
                    var defined = gs_schema_verify::filled_metered(registers_count,false,meter,r.polling,gs_polling::poll);
                    var row_bytes = gs_schema_verify::filled_metered(size.row,0 as u8,meter,r.polling,gs_polling::poll);
                    var arena = gs_schema_verify::filled_metered(arena_count,0 as u8,meter,r.polling,gs_polling::poll);
                    var cell: u8[2048] = [0;2048]; var found: u8[2048] = [0;2048];
                    var key: u8[1024] = [0;1024]; var previous_key: u8[1024] = [0;1024]; var decode_key: u8[1024] = [0;1024];
                    var include: u8[2000] = [0;2000];
                    var scratch = gs_integrity_logical::Scratch { bindings: bindings, columns: columns, ordinals: ordinals,
                        targets: targets, mapping: mapping, nodes: nodes, order: order, defined: defined,
                        cell: cell, found: found, row_bytes: row_bytes, arena: arena, key: key, previous_key: previous_key,
                        key_decode: decode_key, include_bytes: include };
                    var defaults = gs_schema_verify::filled_metered(size.columns,gs_value::Value {},meter,r.polling,gs_polling::poll);
                    var row = gs_schema_verify::filled_metered(size.columns,gs_value::Value {},meter,r.polling,gs_polling::poll);
                    var registers = gs_schema_verify::filled_metered(registers_count,gs_value::Value {},meter,r.polling,gs_polling::poll);
                    var included = gs_schema_verify::filled_metered(size.columns,gs_value::Value {},meter,r.polling,gs_polling::poll);
                    var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32];
                    if meter.status == 0 {
                        var json = gs_json::Budget { gs_engine_runtime::broker,r.owner };
                        let checked = gs_integrity_logical::check(gs_engine_runtime::pager,gs_engine_runtime::broker,db,cache,
                            r.logical_lease,scratch,defaults,row,registers,terms,included,gs_engine_runtime::programs,
                            gs_engine_runtime::program_accounting,json,e,r.comparison,meter,r.polling,gs_polling::poll);
                        let pages = result.pages_read; result = checked; result.pages_read += pages;
                    } else { result.status = meter.status; }
                }
            }
        }
    }
    // Local backing has ended. Failed detach/temporary cleanup retains both
    // leases and all numeric cleanup handles in the live job ledger.
    let cleaned = close_verification(index);
    if cleaned != 0 { if result.cleanup_status == 0 { result.cleanup_status = cleaned; } if result.status == 0 { result.status = cleaned; } }
    return result;
}
fn verify(adapter: gs_c_administration_io::Adapter&, file: u64, manifest: const gs_backup::Manifest&,
    meter: gs_work::Meter&, context: Verification&) -> i32 {
    let result = check_image(context.index,file,manifest,true,meter);
    gs_c_administration_state::directory.records[context.index].result.integrity = result;
    if gs_c_administration_state::directory.records[context.index].attachment.db >= 0 { adapter.protected_file = file; }
    return result.status;
}
fn backup_finish(job: gs_runtime::Handle&) -> gs_c_administration_state::Result {
    let index = job_index(job); if index < 0 { return invalid(); }
    let r .= gs_c_administration_state::directory.records[index];
    if r.kind == gs_c_administration_state::CREATE || r.kind == gs_c_administration_state::INTEGRITY { return invalid(); }
    if r.handle.pool == 0 { let result = release(index); job = result.job; return result; }
    let closed = close_verification(index);
    if closed != 0 { retain(r.result,closed); return snapshot(index); }
    var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
        tracker: gs_engine_runtime::tracker, budget: r.io }, polling: r.polling };
    var context = Verification { index: index };
    let result = gs_backup::finish(gs_c_administration_state::backups,gs_engine_runtime::broker,adapter,r.source,r.handle,context,verify);
    capture(index,result); accounting(index,adapter);
    let returned = release(index); job = returned.job; return returned;
}
fn backup_cancel(job: gs_runtime::Handle&) -> gs_c_administration_state::Result {
    let index = job_index(job); if index < 0 { return invalid(); }
    let r .= gs_c_administration_state::directory.records[index];
    let closed = close_verification(index);
    if closed != 0 { retain(r.result,closed); return snapshot(index); }
    if r.kind == gs_c_administration_state::CREATE || r.kind == gs_c_administration_state::INTEGRITY { return invalid(); }
    if r.handle.pool != 0 {
        var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
            tracker: gs_engine_runtime::tracker, budget: r.io }, polling: r.polling };
        let result = gs_backup::cancel(gs_c_administration_state::backups,gs_engine_runtime::broker,adapter,r.source,r.handle);
        capture(index,result); accounting(index,adapter);
    }
    let result = release(index); job = result.job; return result;
}
fn drive(result: gs_c_administration_state::Result, pages: u64) -> gs_c_administration_state::Result {
    var current = result; var job = current.job;
    if current.status != 0 || job.object_id == 0 { return current; }
    while current.backup.state == gs_backup::COPYING {
        current = backup_step(job,pages);
        if current.status != 0 { return backup_cancel(job); }
    }
    return backup_finish(job);
}
fn backup(connection: gs_runtime::Handle, directory: const u8[:], name: const u8[:],
    options: gs_c_administration_state::Options = gs_c_administration_state::Options {}) -> gs_c_administration_state::Result {
    return drive(backup_begin(connection,directory,name,options),options.pages_per_step);
}
fn restore(connection: gs_runtime::Handle, directory: const u8[:], name: const u8[:], supplied: bool,
    manifest: const gs_backup::Manifest&, options: gs_c_administration_state::Options = gs_c_administration_state::Options {}) -> gs_c_administration_state::Result {
    return drive(restore_begin(connection,directory,name,supplied,manifest,options),options.pages_per_step);
}

fn compact_to(connection: gs_runtime::Handle, directory: const u8[:], name: const u8[:],
    options: gs_c_administration_state::Options = gs_c_administration_state::Options {}) -> gs_c_administration_state::Result {
    let manifest = gs_backup::Manifest {};
    let started = begin(connection,directory,name,options,gs_c_administration_state::COMPACT,false,manifest);
    if started.status != 0 || started.job.object_id == 0 { return started; }
    let index = job_index(started.job); let r .= gs_c_administration_state::directory.records[index];
    let size, registers = sizes(index,false);
    var built = gs_compaction::Built {};
    var status = size.status;
    if status == 0 {
        let charge = 2097152 + 65536 + gs_parser::array_storage(size.record,0 as u8) +
            gs_parser::array_storage(size.roots,gs_compaction::Root {});
        status = gs_host::admit(gs_engine_runtime::broker,r.owner,gs_memory::METADATA,charge,r.build_lease).status;
    }
    if status == 0 {
        {
            var catalog_page: u8[4096] = [0;4096]; var tree_page: u8[4096] = [0;4096];
            var cell: u8[2048] = [0;2048];
            var record = gs_schema_verify::filled_metered(size.record,0 as u8,r.source.work,r.polling,gs_polling::poll);
            var roots = gs_schema_verify::filled_metered(size.roots,gs_compaction::Root {},r.source.work,r.polling,gs_polling::poll);
            var page: u8[4096] = [0;4096]; var io: u8[4096] = [0;4096]; var previous: u8[2048] = [0;2048];
            var separator: u8[1032] = [0;1032]; var entry: u8[1044] = [0;1044];
            let scratch = gs_compaction::Scratch { catalog_page: catalog_page, tree_page: tree_page, cell: cell,
                record: record, roots: roots, writer: gs_private_image::Scratch { page: page, io: io,
                    previous: previous, separator: separator, entry: entry } };
            status = r.source.work.status;
            if status == 0 {
                var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
                    tracker: gs_engine_runtime::tracker, budget: r.io }, polling: r.polling };
                let result = gs_compaction::build(gs_c_administration_state::backups,gs_engine_runtime::broker,adapter,
                    r.source,r.handle,scratch,r.build_lease,options.byte_limit,built);
                capture(index,result); accounting(index,adapter); status = r.result.status;
            }
        }
    }
    if r.build_lease.active {
        let released = gs_host::release(gs_engine_runtime::broker,r.build_lease);
        if status == 0 { status = released; } else if r.result.cleanup_status == 0 { r.result.cleanup_status = released; }
    }
    if status != 0 {
        retain(r.result,status);
        if r.handle.pool != 0 && r.result.backup.status == 0 {
            var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
                tracker: gs_engine_runtime::tracker, budget: r.io }, polling: r.polling };
            let failed = gs_backup::failed(gs_c_administration_state::backups,gs_engine_runtime::broker,adapter,
                r.source,r.handle,gs_backup::Result { status: status, phase: gs_backup::COPY });
            capture(index,failed); accounting(index,adapter);
        }
        return release(index);
    }
    var job = r.job; return backup_finish(job);
}
fn integrity_check(connection: gs_runtime::Handle,
    options: gs_c_administration_state::Options = gs_c_administration_state::Options {}) -> gs_c_administration_state::Result {
    let started = admitted(connection,gs_c_administration_state::INTEGRITY,options);
    if started.job.object_id == 0 { return started; }
    let index = job_index(started.job); let r .= gs_c_administration_state::directory.records[index];
    if r.result.status == 0 { r.result.status = recovery(index); }
    if r.result.status == 0 {
        var manifest = gs_backup::Manifest {};
        r.result.integrity = check_image(index,0,manifest,false,r.source.work);
        r.result.status = r.result.integrity.status; r.result.cleanup_status = r.result.integrity.cleanup_status;
    }
    return release(index);
}
// The owner is an allocated, not-yet-open connection token. Creation itself is
// never repeated by cleanup. The caller opens the published path only after the
// child has been released; failed publication retains that allocated owner.
fn create_at(connection: gs_runtime::Handle, directory: const u8[:], name: const u8[:],
    options: gs_c_administration_state::Options = gs_c_administration_state::Options {}) -> gs_c_administration_state::Result {
    if !gs_backup::valid_name(name) { return invalid(); }
    let started = admitted(connection,gs_c_administration_state::CREATE,options);
    if started.job.object_id == 0 { return started; }
    let index = job_index(started.job); let r .= gs_c_administration_state::directory.records[index];
    var status = r.result.status;
    if status == 0 { status = destination(index,directory); }
    if status == 0 {
        status = gs_host::admit(gs_engine_runtime::broker,r.owner,gs_memory::METADATA,gs_database_create::CHARGE,r.creation_lease).status;
    }
    if status != 0 { r.result.status = status; return release(index); }
    {
        var page: u8[4096] = [0;4096];
        var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
            tracker: gs_engine_runtime::tracker, budget: r.io }, polling: r.polling };
        let result = gs_database_create::create(adapter,r.creation,gs_engine_runtime::broker,r.creation_lease,
            r.directory,name,page,r.source.work);
        capture(index,result); accounting(index,adapter);
    }
    return release(index);
}
fn retry_job(job: gs_runtime::Handle&) -> gs_c_administration_state::Result {
    let index = job_index(job); if index < 0 { return invalid(); }
    let r .= gs_c_administration_state::directory.records[index];
    if gs_engine_runtime::tracker.in_flight {
        let reconciled = gs_native_budget::reconcile(gs_engine_runtime::broker,gs_engine_runtime::tracker);
        if reconciled.status != 0 || reconciled.secondary_status != 0 {
            r.result.accounting = reconciled; retain(r.result,gs_host::status_of(reconciled,0)); return snapshot(index);
        }
    }
    let closed = close_verification(index);
    if closed != 0 { retain(r.result,closed); return snapshot(index); }
    var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
        tracker: gs_engine_runtime::tracker, budget: r.io }, polling: r.polling };
    if r.creation.active {
        var result = gs_backup::Result {};
        if r.creation.unknown {
            var page: u8[4096] = [0;4096];
            result = gs_database_create::inspect(adapter,r.creation,gs_engine_runtime::broker,r.creation_lease,page,r.source.work);
        } else { result = gs_database_create::cleanup(adapter,r.creation); }
        capture(index,result);
    } else if r.handle.pool != 0 {
        let checked = gs_backup::index(gs_c_administration_state::backups,gs_engine_runtime::broker,r.source,r.handle);
        if checked < 0 { return invalid(); }
        let state = gs_c_administration_state::backups.jobs[checked].state;
        if state == gs_backup::COPYING || state == gs_backup::READY_TO_PUBLISH {
            return gs_c_administration_state::Result { status: gs_memory::BUSY, job: job };
        }
        var result = gs_backup::Result {};
        if state == gs_backup::UNKNOWN {
            var context = Verification { index: index };
            result = gs_backup::resolve_unknown(gs_c_administration_state::backups,gs_engine_runtime::broker,adapter,
                r.source,r.handle,context,verify);
        } else {
            result = gs_backup::cancel(gs_c_administration_state::backups,gs_engine_runtime::broker,adapter,r.source,r.handle);
        }
        capture(index,result);
    }
    accounting(index,adapter);
    let result = release(index); job = result.job; return result;
}
fn retry_cleanup(connection: gs_runtime::Handle,
    operation: gs_operation::Options = gs_operation::Options {}) -> gs_c_administration_state::Result {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return gs_c_administration_state::Result { status: guarded }; }
    let ci = gs_engine_connection::context_index(connection); if ci < 0 { return invalid(); }
    let c .= gs_engine_runtime::connections.contexts[ci];
    if c.native.backup != 0 {
        var job = gs_runtime::Handle { gs_engine_runtime::runtime.identity,c.native.backup };
        let index = job_index(job); if index < 0 { return invalid(); }
        let r .= gs_c_administration_state::directory.records[index];
        var inspect = r.creation.unknown;
        if r.handle.pool != 0 {
            let checked = gs_backup::index(gs_c_administration_state::backups,gs_engine_runtime::broker,r.source,r.handle);
            if checked < 0 { return invalid(); }
            inspect = inspect || gs_c_administration_state::backups.jobs[checked].state == gs_backup::UNKNOWN;
        }
        if inspect {
            let started = gs_operation::begin(r.source.work,r.polling,r.io,operation);
            if started != 0 { retain(r.result,started); return snapshot(index); }
        }
        return retry_job(job);
    }
    let transaction = gs_transaction_pool::index(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction);
    let visibility = !c.retiring && transaction >= 0 && gs_engine_runtime::transactions.slots[transaction].state.visibility_pending;
    if c.memory && !visibility { return invalid(); }
    var result = gs_c_administration_state::Result {};
    let committed = c.database >= 0 && c.native.recovery.cleanup_pending && !c.native.recovery.retired &&
        gs_engine_runtime::pager.databases[c.database].committed_sequence > c.native.recovery.original_sequence;
    if committed { result.recovery.effect = gs_recovery::COMMITTED; }
    result.status = gs_engine_connection::begin(c,operation);
    if result.status != 0 {
        if visibility { result.recovery.status = result.status; result.polling = c.polling; }
        return result;
    }
    if !c.memory && gs_engine_runtime::tracker.in_flight {
        result.accounting = gs_native_budget::reconcile(gs_engine_runtime::broker,gs_engine_runtime::tracker);
        result.status = gs_host::status_of(result.accounting,0); if result.status != 0 { return result; }
    }
    if visibility {
        // Physical undo already completed. Restore only the catalog view
        // under this maintenance call's budget; do not roll back older writes.
        var verify_context = c.verify;
        let restored = gs_engine_transaction::retry_visibility(gs_engine_runtime::transactions,gs_engine_runtime::broker,
            c.transaction,c,gs_engine_runtime::pager,c.work,c.polling,c.io,verify_context,gs_schema_verify::verify);
        result.status = restored.status; result.restore_status = restored.restore_status; result.polling = c.polling;
        if restored.status == gs_work::LIMIT && restored.native_status == 0 && c.work.status == gs_work::LIMIT {
            result.subcode = gs_error::WORK;
        }
        result.recovery = gs_recovery::Result { status: restored.status, effect: restored.effect, native_status: restored.native_status,
            error: restored.error, cleanup_pending: restored.cleanup_pending };
        return result;
    }
    if c.transaction.pool != 0 {
        let cleaned = gs_engine_transaction::retry_cleanup(gs_engine_runtime::transactions,gs_engine_runtime::broker,
            c.transaction,c,gs_engine_runtime::pager,gs_engine_runtime::tracker,c.work,c.polling,c.io);
        result.status = cleaned.status; result.cleanup_status = cleaned.cleanup_status;
        result.recovery = cleaned.recovery; result.accounting = cleaned.accounting;
        if cleaned.handle_cleanup.status != 0 || cleaned.handle_cleanup.secondary_status != 0 { result.accounting = cleaned.handle_cleanup; }
        if committed { result.recovery.effect = gs_recovery::COMMITTED; } result.polling = c.polling; return result;
    }
    if c.native.pending_handle != 0 {
        result.accounting = gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,c.native.pending_handle);
        result.status = gs_host::status_of(result.accounting,0); if result.status != 0 { return result; }
    }
    if !c.native.recovery.cleanup_owned && c.native.recovery.pending_handle == 0 { return result; }
    var adapter = gs_c_administration_io::Adapter { native: gs_budget_io::Adapter { broker: gs_engine_runtime::broker,
        tracker: gs_engine_runtime::tracker, budget: c.io }, polling: c.polling };
    result.recovery = gs_pager::retry_cleanup(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,adapter,
        c.native.recovery,c.work,c.polling,c.io);
    if committed { result.recovery.effect = gs_recovery::COMMITTED; }
    result.status = result.recovery.status; result.accounting = adapter.native.accounting_failure;
    retain(result,gs_host::status_of(result.accounting,0)); return result;
}

fn remember(connection: gs_runtime::Handle, result: gs_c_administration_state::Result) -> gs_c_administration_state::Result {
    if !gs_engine_runtime::usable() { return result; }
    let backup = result.backup;
    var info = gs_error::Info { status: result.status, subcode: if result.subcode == 0 { backup.subcode as u32 } else { result.subcode },
        phase: gs_error::COPY, effect: backup.effect, cleanup_status: result.cleanup_status, restore_status: result.restore_status,
        native_status: backup.native_status, platform_code: backup.error.platform_code,
        native_cleanup_code: backup.cleanup_error.platform_code };
    if result.status == gs_memory::BUSY {
        if backup.subcode == gs_backup::BUSY_BACKUP_ACTIVE { info.subcode = gs_error::BACKUP; }
        else if backup.subcode == gs_backup::ALIAS { info.subcode = gs_error::LOCK; }
    }
    if result.recovery.status != 0 || result.recovery.effect != gs_recovery::UNCHANGED {
        info.effect = result.recovery.effect; info.phase = gs_error::CLEANUP;
        info.secondary_platform_code = result.recovery.secondary_error.platform_code;
        if info.cleanup_status == 0 { info.cleanup_status = result.recovery.secondary_status; }
        if info.native_status == 0 {
            info.native_status = result.recovery.native_status; info.platform_code = result.recovery.error.platform_code;
            info.native_cleanup_code = result.recovery.error.cleanup_platform_code;
        }
    }
    if result.integrity.status != 0 && result.integrity.status == info.status {
        if info.subcode == 0 { info.subcode = result.integrity.subcode; }
        info.object = result.integrity.finding.object_id; info.row = result.integrity.finding.row_id;
    }
    if info.native_status == 0 && result.integrity.native_status != 0 {
        info.native_status = result.integrity.native_status; info.platform_code = result.integrity.native_error.platform_code;
    }
    if info.native_status == 0 && result.accounting.native_status != 0 {
        info.native_status = result.accounting.native_status; info.platform_code = result.accounting.error.platform_code;
    }
    if info.native_status == 0 && result.polling.native_status != 0 {
        info.native_status = result.polling.native_status; info.platform_code = result.polling.error.platform_code;
    }
    var retained = result;
    if gs_runtime::connection_index(gs_engine_runtime::runtime,connection) >= 0 {
        let status = gs_runtime::remember(gs_engine_runtime::runtime,connection,gs_runtime::CONNECTION,info);
        if status != 0 { if retained.status == 0 { retained.status = status; } else if retained.cleanup_status == 0 { retained.cleanup_status = status; } }
    }
    if result.job.object_id != 0 && gs_runtime::child_index(gs_engine_runtime::runtime,result.job,gs_runtime::BACKUP) >= 0 {
        let status = gs_runtime::remember(gs_engine_runtime::runtime,result.job,gs_runtime::BACKUP,info);
        if status != 0 { if retained.status == 0 { retained.status = status; } else if retained.cleanup_status == 0 { retained.cleanup_status = status; } }
    }
    return retained;
}

struct Opened { handle: gs_runtime::Handle = gs_runtime::Handle {}, info: gs_error::Info = gs_error::Info {} }
fn open_created(directory: const u8[:], name: const u8[:], opts: gs_engine_connection::Options) -> Opened {
    if opts.readonly || opts.immutable { return Opened { info: gs_error::Info { status: gs_memory::MISUSE, phase: gs_error::OPEN } }; }
    let allocated = gs_engine_connection::allocate(opts);
    if allocated.status != 0 { return Opened { handle: allocated.handle, info: gs_engine_connection::operation_info(allocated,gs_error::OPEN) }; }
    let created = remember(allocated.handle,create_at(allocated.handle,directory,name,
        gs_c_administration_state::Options { operation: opts.operation }));
    var info = gs_runtime::diagnostic(gs_engine_runtime::runtime,allocated.handle,gs_runtime::CONNECTION); info.phase = gs_error::OPEN;
    if info.status == 0 { info.status = created.status; }
    if info.cleanup_status == 0 { info.cleanup_status = created.cleanup_status; }
    if created.status != 0 || created.job.object_id != 0 {
        if created.job.object_id != 0 {
            if info.status == 0 { info.status = gs_memory::BUSY; }
            return Opened { handle: allocated.handle, info: info };
        }
        let failed = gs_engine_connection::failed(allocated.handle,gs_engine_connection::Result {
            status: created.status, cleanup_status: info.cleanup_status, native_status: info.native_status,
            error: gs_native::Error { code: info.native_status, platform_code: info.platform_code } });
        if info.cleanup_status == 0 { info.cleanup_status = failed.cleanup_status; }
        return Opened { handle: failed.handle, info: info };
    }
    let opened = gs_engine_connection::open_admitted(allocated.handle,directory,name,opts);
    return Opened { handle: opened.handle, info: gs_engine_connection::operation_info(opened,gs_error::OPEN) };
}
