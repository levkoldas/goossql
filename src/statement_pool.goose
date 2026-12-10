import .connection_pool;
import .plan_store;
import .bindings;
import .ddl_store;
import .mutation_store;
import .statement_metrics;
import .table_schema_pool;
import .operation;
import .mutation_rows;
import .explain;
import .error;
import .query_execute;
import .schema_migrate;
namespace gs_statement_pool;

// Same flat-owner/segregated-region model as vector_pool, bindings and
// query_source: https://gee.cs.oswego.edu/dl/html/malloc.html . Goose limited
// arrays own chunks; reference indexes and Contexts borrow only that SAME root
// (language specification §§3.3–3.4). No parser/compiler/source View is stored.
// Lookup/release O(1); output O(fields + bytes); retained storage is geometric
// concurrent high water, not statement count. Receipts finish only AFTER the
// entire Pool (including its borrowed Contexts and returned rows) has died.
const SLOT_CHARGE: u64 = 4096;
const PREPARED: u8 = 1;
const READY: u8 = 2;
const ROW: u8 = 3;
const DONE: u8 = 4;
const ERROR: u8 = 5;
struct Handle { pool: u64 = 0, index: i64 = -1, generation: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {} }
struct View { values: const gs_value::Value[:] }
struct Result { status: i32 = 0, cleanup_status: i32 = 0, handle: Handle = Handle {} }
struct Diagnostic {
    query: gs_query_execute::Diagnostic = gs_query_execute::Diagnostic {},
    binder: gs_binder::Diagnostic = gs_binder::Diagnostic {},
    host_code: i32 = 0, object: u64 = 0, constraint: u64 = 0, row: u64 = 0, required: u64 = 0
}
struct Slot {
    active: bool = false, generation: u64 = 0, next_free: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {}, physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    values: gs_vector_pool::Region = gs_vector_pool::Region {}, bytes: gs_vector_pool::Region = gs_vector_pool::Region {},
    message: gs_vector_pool::Region = gs_vector_pool::Region {}, staged: gs_vector_pool::Region = gs_vector_pool::Region {}
}
struct Context {
    public_handle: gs_runtime::Handle = gs_runtime::Handle {}, connection: gs_connection_pool::Handle = gs_connection_pool::Handle {},
    kind: i32 = 0, state: u8 = PREPARED, retiring: bool = false,
    iteration: u8 = 0, control_kind: u8 = 0, control_name: gs_relational::Span = gs_relational::Span {},
    batch_pending: bool = false, batch_done: bool = false,
    source_batch: gs_query_execute::SourceBatch = gs_query_execute::SourceBatch {},
    write_pending: bool = false, write_effect: i32 = 0,
    read_counted: bool = false,
    operation: gs_operation::Options = gs_operation::Options {}, budget_ready: bool = false,
    plan: gs_plan_store::Handle = gs_plan_store::Handle {}, bindings: gs_bindings::Handle = gs_bindings::Handle {},
    cursor: gs_query_execute::CursorHandle = gs_query_execute::CursorHandle {}, spill: gs_temporary::RunHandle = gs_temporary::RunHandle {},
    ddl: gs_ddl_store::Handle = gs_ddl_store::Handle {}, mutation: gs_mutation_store::Handle = gs_mutation_store::Handle {},
    ddl_spill: gs_schema_migrate::IndexSpill = gs_schema_migrate::IndexSpill {},
    schemas: gs_table_schema_pool::Handle = gs_table_schema_pool::Handle {},
    mutation_snapshot: gs_mutation_rows::Snapshot = gs_mutation_rows::Snapshot {},
    returning_active: bool = false, returning_next: u64 = 0,
    administration_target: u64 = 0, explain_format: u8 = gs_explain::TEXT,
    explain_metadata: gs_explain::ExplainMetadata = gs_explain::ExplainMetadata {},
    execution_options: gs_query_execute::Options = gs_query_execute::Options {},
    source_options: gs_query_source::Options = gs_query_source::Options {},
    host_policy: gs_host_native::Policy = gs_host_native::Policy {},
    work: gs_work::Meter = gs_work::Meter {}, polling: gs_polling::Native = gs_polling::Native {},
    io: gs_native::IOBudget = gs_native::IOBudget {}, clock: gs_builtin::StatementClock = gs_builtin::StatementClock {},
    metrics: gs_statement_metrics::Carrier = gs_statement_metrics::Carrier {}, affected_rows: u64 = 0,
    schema_epoch: u64 = 0, function_epoch: u64 = 0, diagnostic: Diagnostic = Diagnostic {},
    output_fields: i64 = 0, output_admitted: bool = false,
    buffered_row: i64 = 0, buffered_count: i64 = 0, buffered_cols: i64 = 0, buffered_done: bool = false,
    buffered_sort_node: i64 = -1, buffered_use_proj: bool = false, buffered_proj_cols: i8[8] = [0;8],
    buffered_flat: bool = false, buffered_flat_skip: i64 = 0,
    buffered_sort_start: i64 = 0, buffered_flat_offset: i64 = 0,
    buffered_flat_stride: i64 = 0, buffered_flat_fields: i64 = 0,
    values: gs_vector_pool::Vector<gs_value::Value>, bytes: gs_vector_pool::Vector<u8>,
    message: gs_vector_pool::Vector<u8>, staged: gs_vector_pool::Vector<u8>
}
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false, free_slot: i64 = -1, next_generation: u64 = 1,
    value_storage: gs_vector_pool::Storage<gs_value::Value> = gs_vector_pool::Storage<gs_value::Value> {},
    value_index: gs_vector_pool::Index<gs_value::Value> = gs_vector_pool::Index<gs_value::Value> {}, value_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    byte_storage: gs_vector_pool::Storage<u8> = gs_vector_pool::Storage<u8> {},
    byte_index: gs_vector_pool::Index<u8> = gs_vector_pool::Index<u8> {}, byte_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    message_storage: gs_vector_pool::Storage<u8> = gs_vector_pool::Storage<u8> {},
    message_index: gs_vector_pool::Index<u8> = gs_vector_pool::Index<u8> {}, message_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    slots: Slot[>..] = [], contexts: Context[>..] = []
}
root struct Accounting {
    values: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}, bytes: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    messages: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}, slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}
}
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || identity > 4611686018427387903 || gs_memory::connection_index(b,owner) < 0 { return gs_memory::MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return committed; }
    p.identity = identity; p.broker = b.identity;
    a.slots.identity = identity * 4; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner);
    var status = gs_vector_pool::init(gs_vector_pool::lane(p.value_storage,p.value_index,p.value_registry),a.values,b,owner,identity * 4 + 1,96,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),a.bytes,b,owner,identity * 4 + 2,1,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.message_storage,p.message_index,p.message_registry),a.messages,b,owner,identity * 4 + 3,1,gs_memory::METADATA);
    if status != 0 { return status; }
    p.ready = true; return 0;
}
fn index(p: const Pool&, b: const gs_memory::Broker&, h: Handle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || h.pool != p.identity || h.index < 0 || h.index >= p.slots.len || gs_memory::connection_index(b,h.owner) < 0 { return -1; }
    let slot .= p.slots[h.index];
    return if slot.active && slot.generation == h.generation && gs_memory::same(slot.owner,h.owner) { h.index } else { -1 };
}
fn context(p: Pool&, i: i64, owner: gs_memory::Handle) -> Context {
    return Context {
        values: gs_vector_pool::vector(gs_vector_pool::lane(p.value_storage,p.value_index,p.value_registry),owner,p.slots[i].values),
        bytes: gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),owner,p.slots[i].bytes),
        message: gs_vector_pool::vector(gs_vector_pool::lane(p.message_storage,p.message_index,p.message_registry),owner,p.slots[i].message),
        staged: gs_vector_pool::vector(gs_vector_pool::lane(p.message_storage,p.message_index,p.message_registry),owner,p.slots[i].staged) };
}
fn allocate(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> Result {
    if !p.ready || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 4 || a.slots.retired || a.slots.closed ||
       a.values.identity != p.value_registry.identity || a.bytes.identity != p.byte_registry.identity || a.messages.identity != p.message_registry.identity ||
       a.values.retired || a.bytes.retired || a.messages.retired || a.values.closed || a.bytes.closed || a.messages.closed || gs_memory::connection_index(b,owner) < 0 { return Result { status: gs_memory::MISUSE }; }
    if p.next_generation == 0 { return Result { status: gs_memory::LIMIT }; }
    var i = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if i < 0 {
        if p.slots.len as u64 >= gs_memory::MAX_LIMIT / SLOT_CHARGE { return Result { status: gs_memory::LIMIT }; }
        var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,SLOT_CHARGE,SLOT_CHARGE);
        if admission.status != 0 { return Result { status: admission.status }; }
        let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return Result { status: committed }; }
        i = p.slots.len; p.slots.push(Slot { physical: physical });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: SLOT_CHARGE, category: gs_memory::METADATA });
        p.contexts.push(context(p,i,owner));
    } else {
        if !gs_memory::same_retained(p.slots[i].physical,physical) {
            let status = gs_memory::transfer_retained(b,p.slots[i].physical,gs_memory::METADATA,owner,gs_memory::METADATA,SLOT_CHARGE);
            if status != 0 { return Result { status: status }; }
            p.slots[i].physical = physical; a.slots.entries[i].owner = physical;
        }
        let status = gs_memory::reuse_live(b,owner,gs_memory::METADATA,SLOT_CHARGE); if status != 0 { return Result { status: status }; }
        p.free_slot = p.slots[i].next_free; p.contexts[i] = context(p,i,owner);
    }
    let generation = p.next_generation; p.next_generation = if generation == gs_vector_pool::MAX_GENERATION { 0 } else { generation + 1 };
    p.slots[i].active = true; p.slots[i].generation = generation; p.slots[i].owner = owner; p.slots[i].next_free = -1;
    return Result { handle: Handle { p.identity,i,generation,owner } };
}
// Clear typed references BEFORE the bytes they borrow. Clear retains admitted
// capacity for the next step; release returns it to the segregated free lists.
fn clear_output(p: Pool&, b: gs_memory::Broker&, h: Handle) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; } let c .= p.contexts[i];
    gs_vector_pool::clear(c.values,b); gs_vector_pool::clear(c.bytes,b);
    c.source_batch = gs_query_execute::SourceBatch {};
    c.output_admitted = false; c.output_fields = 0;
    c.buffered_row = 0; c.buffered_count = 0; c.buffered_cols = 0; c.buffered_done = false;
    c.buffered_sort_node = -1; c.buffered_use_proj = false;
    c.buffered_flat = false; c.buffered_flat_skip = 0;
    if c.state == ROW { c.state = READY; } return 0;
}
fn output_failure(p: Pool&, b: gs_memory::Broker&, h: Handle, status: i32) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; }
    let cleanup = clear_output(p,b,h); let c .= p.contexts[i];
    if c.diagnostic.query.status == 0 { c.diagnostic.query.status = status; }
    if c.diagnostic.query.secondary == 0 { c.diagnostic.query.secondary = cleanup; }
    c.state = ERROR; return status;
}
// Begin an advance: the preceding row is no longer borrowed. On failure no
// partial row is visible, but every capacity remains owned/releasable. A cursor
// may write directly into bytes after success, then call decode_output_metered.
fn admit_output_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, h: Handle, fields: i64, bytes: i64,
    meter: gs_work::Meter&, caller: C&) -> i32 {
    let i = index(p,b,h); if i < 0 || p.contexts[i].retiring { return gs_memory::MISUSE; }
    let cleared = clear_output(p,b,h); if cleared != 0 { return cleared; }
    if fields < 0 || fields > gs_value::MAX_ROW_FIELDS || bytes < gs_value::row_prefix_size(fields) || bytes > gs_value::MAX_ROW_BYTES { return output_failure(p,b,h,gs_memory::LIMIT); }
    if !gs_work::poll(meter,caller,Poll) { return output_failure(p,b,h,meter.status); }
    let c .= p.contexts[i];
    var admission = gs_vector_pool::reserve_checked_metered(c.values,a.values,b,fields,meter,caller,Poll);
    if admission.status == 0 { admission = gs_vector_pool::resize_checked_metered(c.bytes,a.bytes,b,bytes,0 as u8,meter,caller,Poll); }
    if admission.status != 0 {
        if c.diagnostic.query.status == 0 { c.diagnostic.query = gs_query_execute::memory_error(admission); }
        return output_failure(p,b,h,admission.status);
    }
    c.output_fields = fields; c.output_admitted = true; c.state = READY; return 0;
}
fn decode_output_metered<C,Poll>(p: Pool&, b: gs_memory::Broker&, h: Handle, descriptors: const gs_value::Type[:],
    meter: gs_work::Meter&, caller: C&) -> i32 {
    let i = index(p,b,h); if i < 0 || p.contexts[i].retiring || !p.contexts[i].output_admitted { return gs_memory::MISUSE; }
    let c .= p.contexts[i]; gs_vector_pool::clear(c.values,b);
    if descriptors.len != c.output_fields { return output_failure(p,b,h,gs_value::TYPE); }
    let bytes = gs_vector_pool::items(c.bytes);
    let directory = gs_value::validate_directory_metered(bytes,meter,caller,Poll);
    if directory.status != 0 { return output_failure(p,b,h,directory.status); }
    if directory.fields != descriptors.len { return output_failure(p,b,h,gs_value::TYPE); }
    for j in descriptors.len {
        if !gs_value::valid_type(descriptors[j]) { return output_failure(p,b,h,gs_value::TYPE); }
        let decoded = gs_value::decode_field_metered(bytes,directory,j,descriptors[j],meter,caller,Poll);
        if decoded.status != 0 { return output_failure(p,b,h,decoded.status); }
        gs_vector_pool::push_reserved(c.values,decoded.value);
    }
    c.output_admitted = false; c.state = ROW; return 0;
}
// Sources must be external to this statement's current output: beginning this
// advance invalidates that output. No input slice is retained on any exit.
fn output_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, h: Handle,
    descriptors: const gs_value::Type[:], source: const gs_value::Value[:], meter: gs_work::Meter&, caller: C&) -> i32 {
    let i = index(p,b,h); if i < 0 || p.contexts[i].retiring { return gs_memory::MISUSE; }
    if descriptors.len != source.len { return output_failure(p,b,h,gs_value::TYPE); }
    for j in source.len {
        if !gs_work::spend(meter,caller,1,Poll) { return output_failure(p,b,h,meter.status); }
        if !gs_cast::identical(descriptors[j],source[j].descriptor) { return output_failure(p,b,h,gs_value::TYPE); }
    }
    let size = gs_value::row_size_metered(source,meter,caller,Poll);
    if size.status != 0 { return output_failure(p,b,h,size.status); }
    var status = admit_output_metered(p,a,b,h,source.len,size.bytes,meter,caller,Poll); if status != 0 { return status; }
    status = gs_value::encode_validated_row_metered(source,gs_vector_pool::items(p.contexts[i].bytes),meter,caller,Poll);
    if status != 0 { return output_failure(p,b,h,status); }
    return decode_output_metered(p,b,h,descriptors,meter,caller,Poll);
}
fn encoded_output_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, h: Handle,
    descriptors: const gs_value::Type[:], source: const u8[:], meter: gs_work::Meter&, caller: C&) -> i32 {
    let i = index(p,b,h); if i < 0 || p.contexts[i].retiring { return gs_memory::MISUSE; }
    var status = admit_output_metered(p,a,b,h,descriptors.len,source.len,meter,caller,Poll); if status != 0 { return status; }
    let target = gs_vector_pool::items(p.contexts[i].bytes);
    for j in source.len {
        if !gs_work::spend(meter,caller,1,Poll) { return output_failure(p,b,h,meter.status); }
        target[j] = source[j];
    }
    return decode_output_metered(p,b,h,descriptors,meter,caller,Poll);
}
fn empty(p: const Pool&) -> View { assert(p.ready && !p.closed); return View { values: p.value_index.entries[0].values[..] }; }
// Borrow until THIS statement advances/resets/releases. Other statements may
// allocate, grow, or release freely: chunk payloads never relocate each other.
fn row(p: Pool&, b: const gs_memory::Broker&, h: Handle, output: View&) -> i32 {
    let i = index(p,b,h); if i < 0 || p.contexts[i].retiring || p.contexts[i].state != ROW { return gs_memory::MISUSE; }
    let c .= p.contexts[i];
    let all = gs_vector_pool::items(c.values);
    if c.buffered_row > 0 {
        let base = (c.buffered_row - 1) * c.buffered_cols;
        output = View { values: all[base..base + c.buffered_cols] };
    } else { output = View { values: all }; }
    return 0;
}
// Zero capacity queries exact size. Any nonzero wrong size is rejected BEFORE
// writing; no terminator is included and neither row nor message is truncated.
fn copy_metered<C,Poll>(source: const u8[:], output: u8[:], meter: gs_work::Meter&, caller: C&) -> gs_value::SizeResult {
    if output.len == 0 { return gs_value::SizeResult { bytes: source.len }; }
    if output.len != source.len { return gs_value::SizeResult { status: gs_memory::MISUSE, bytes: source.len }; }
    for j in source.len {
        if !gs_work::spend(meter,caller,1,Poll) { return gs_value::SizeResult { status: meter.status, bytes: source.len }; }
        output[j] = source[j];
    }
    return gs_value::SizeResult { bytes: source.len };
}
fn copy_row_metered<C,Poll>(p: Pool&, b: const gs_memory::Broker&, h: Handle, output: u8[:], meter: gs_work::Meter&, caller: C&) -> gs_value::SizeResult {
    let i = index(p,b,h); if i < 0 || p.contexts[i].retiring || p.contexts[i].state != ROW { return gs_value::SizeResult { status: gs_memory::MISUSE }; }
    return copy_metered(gs_vector_pool::items(p.contexts[i].bytes),output,meter,caller,Poll);
}
fn clear_message(p: Pool&, b: gs_memory::Broker&, h: Handle) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; }
    var status = gs_vector_pool::release(p.contexts[i].staged,b); if status != 0 { return status; }
    return gs_vector_pool::release(p.contexts[i].message,b);
}
// Stage independently so allocation/cancellation preserves the previous text,
// even if source aliases it. Diagnostics are numeric and never overwritten by
// an optional message-copy failure. A failed cleanup keeps its region in Slot.
fn message_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, h: Handle,
    source: const u8[:], meter: gs_work::Meter&, caller: C&) -> Result {
    let i = index(p,b,h); if i < 0 || p.contexts[i].retiring { return Result { status: gs_memory::MISUSE }; }
    if source.len > gs_error::MAX_MESSAGE_BYTES { return Result { status: gs_memory::LIMIT }; }
    let c .= p.contexts[i]; var status = gs_vector_pool::release(c.staged,b); if status != 0 { return Result { status: status }; }
    status = gs_vector_pool::reserve_metered(c.staged,a.messages,b,source.len,meter,caller,Poll);
    for byte in source {
        if status != 0 { break; }
        if !gs_work::spend(meter,caller,1,Poll) { status = meter.status; break; }
        gs_vector_pool::push_reserved(c.staged,byte);
    }
    if status != 0 { return Result { status: status, cleanup_status: gs_vector_pool::release(c.staged,b) }; }
    status = gs_vector_pool::release(c.message,b);
    if status != 0 { return Result { status: status, cleanup_status: gs_vector_pool::release(c.staged,b) }; }
    p.slots[i].message = p.slots[i].staged; p.slots[i].staged = gs_vector_pool::Region {}; return Result {};
}
fn copy_message_metered<C,Poll>(p: Pool&, b: const gs_memory::Broker&, h: Handle, output: u8[:], meter: gs_work::Meter&, caller: C&) -> gs_value::SizeResult {
    let i = index(p,b,h); if i < 0 || p.contexts[i].retiring { return gs_value::SizeResult { status: gs_memory::MISUSE }; }
    return copy_metered(gs_vector_pool::items(p.contexts[i].message),output,meter,caller,Poll);
}
fn mutation_children(c: const Context&) -> bool {
    return c.returning_active || c.mutation_snapshot.identity.runtime != 0 || c.mutation_snapshot.old.runtime != 0 ||
        c.mutation_snapshot.new.runtime != 0 || c.mutation_snapshot.returning.runtime != 0;
}
fn children(c: const Context&) -> bool {
    return c.write_pending || mutation_children(c) || c.read_counted || c.plan.store != 0 ||
        c.bindings.pool != 0 || c.cursor.pool != 0 || c.spill.pool != 0 || c.ddl_spill.run.pool != 0 ||
        c.ddl.pool != 0 || c.mutation.pool != 0 || c.schemas.pool != 0;
}
// Caller closes execution resources before reset, and all children before
// release. Pool cleanup never impersonates another owner's close operation.
fn reset(p: Pool&, b: gs_memory::Broker&, h: Handle) -> i32 {
    let i = index(p,b,h); if i < 0 || p.contexts[i].retiring { return gs_memory::MISUSE; } let c .= p.contexts[i];
    if c.write_pending || mutation_children(c) || c.read_counted || c.cursor.pool != 0 || c.spill.pool != 0 ||
       c.ddl_spill.run.pool != 0 || c.schemas.pool != 0 { return gs_memory::BUSY; }
    c.budget_ready = false;
    var status = clear_output(p,b,h); if status != 0 { return status; }
    status = clear_message(p,b,h); if status != 0 { return status; }
    c.state = PREPARED; c.clock = gs_builtin::StatementClock {}; c.affected_rows = 0; c.diagnostic = Diagnostic {};
    c.write_effect = 0;
    c.iteration = 0; c.batch_pending = false; c.batch_done = false;
    c.work = gs_work::Meter {}; c.polling = gs_polling::Native {}; c.io = gs_native::IOBudget {};
    c.mutation_snapshot = gs_mutation_rows::Snapshot {}; c.returning_active = false; c.returning_next = 0;
    gs_statement_metrics::reset(c.metrics); return 0;
}
fn release(p: Pool&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; } let c .= p.contexts[i];
    if children(c) { return gs_memory::BUSY; }
    c.retiring = true;
    var status = gs_vector_pool::release(c.values,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.bytes,b); if status != 0 { return status; }
    status = clear_message(p,b,h); if status != 0 { return status; }
    status = gs_memory::release_live(b,h.owner,gs_memory::METADATA,SLOT_CHARGE); if status != 0 { return status; }
    p.contexts[i] = context(p,i,h.owner); p.slots[i].active = false; p.slots[i].next_free = p.free_slot; p.free_slot = i;
    h = Handle {}; return 0;
}
fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 4 || a.slots.retired || a.slots.closed { return gs_memory::MISUSE; }
    for slot in p.slots { if slot.active { return gs_memory::BUSY; } }
    var status: i32 = 0;
    if p.value_registry.identity != 0 && !p.value_registry.closed { status = gs_vector_pool::retire(p.value_registry,a.values,b); if status != 0 { return status; } }
    if p.byte_registry.identity != 0 && !p.byte_registry.closed { status = gs_vector_pool::retire(p.byte_registry,a.bytes,b); if status != 0 { return status; } }
    if p.message_registry.identity != 0 && !p.message_registry.closed { status = gs_vector_pool::retire(p.message_registry,a.messages,b); if status != 0 { return status; } }
    a.slots.retired = true; p.closed = true; return 0;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    var status: i32 = 0;
    if a.values.identity != 0 && !a.values.closed { status = gs_vector_pool::finish_after_scope(a.values,b); if status != 0 { return status; } }
    if a.bytes.identity != 0 && !a.bytes.closed { status = gs_vector_pool::finish_after_scope(a.bytes,b); if status != 0 { return status; } }
    if a.messages.identity != 0 && !a.messages.closed { status = gs_vector_pool::finish_after_scope(a.messages,b); if status != 0 { return status; } }
    return gs_vector_pool::finish_after_scope(a.slots,b);
}
