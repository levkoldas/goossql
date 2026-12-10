import .query_execute;
import .table_schema;
import .query_index;
import .query_vector;
namespace gs_query_source;

// Source acquisition, not relational evaluation. B+tree seeks cost O(height),
// scans O(pages + payload bytes); https://doi.org/10.1007/BF00288683. Required
// field mapping costs O(required * source fields) once per open. Host batches
// use host.dense's O(cells + bytes) copied bridge. Pool lookup is O(concurrent
// cursors), with reusable segregated storage (vector_pool); there is no fixed
// cursor ceiling, pointer-shaped native identity, or unaccounted source heap.
const MISUSE: i32 = 1016;
const LIMIT: i32 = 1011;
const SLOT_CHARGE: u64 = 8192;
struct Options {
    row_bytes: i64 = gs_value::MAX_ROW_BYTES, expression_bytes: i64 = 65536,
    batch_rows: i64 = 1024, batch_bytes: i64 = 262144, error_bytes: i64 = 65536,
    scalar_arguments: i64 = 1024
}
struct BatchRow {
    vectors: const gs_batch::Vector[:], mapping: const i64[:], position: i64, projected: bool
}
fn batch_value(row: BatchRow, index: i64) -> gs_value::ValueResult {
    if index < 0 || index >= row.mapping.len { return gs_value::ValueResult { status: MISUSE }; }
    let column = if row.projected { index } else { row.mapping[index] };
    if column < 0 || column >= row.vectors.len { return gs_value::ValueResult { status: MISUSE }; }
    return gs_batch::at(row.vectors[column],row.position);
}
struct Slot {
    object: u64 = 0, active: bool = false, next_free: i64 = -1,
    identity: gs_query_execute::Identity = gs_query_execute::Identity {}, node: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {}, physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    kind: u8 = 0, schema: i64 = -1, epoch: u64 = 0, host_epoch: u64 = 0,
    tree: gs_btree::Tree = gs_btree::Tree {}, position: gs_btree::Cursor = gs_btree::Cursor {},
    index_tree: gs_btree::Tree = gs_btree::Tree {}, interval: gs_query_index::Interval = gs_query_index::Interval {},
    covering: bool = false, index_reverse: bool = false, key_prefix: i64 = 0, index_layout: gs_query_index::Layout = gs_query_index::Layout {},
    row_id_only: bool = false, row_id_probe: bool = false,
    leaf: gs_pager::LeafView = gs_pager::LeafView {},
    table_pos: gs_btree::Cursor = gs_btree::Cursor {}, table_pos_valid: bool = false,
    last_table_row_id: u64 = 0, table_leaf: gs_pager::LeafView = gs_pager::LeafView {},
    snapshot: gs_host::Snapshot = gs_host::Snapshot {},
    done: bool = false, advance: bool = false,
    columns: i64 = 0, required: i64 = 0, registers: i64 = 0,
    real_columns: i64 = 0, byte_columns: i64 = 0, default_bytes: i64 = 0,
    batch_rows: i64 = 0, batch_position: i64 = 0,
    predicate: i64 = -1, mask_inputs: i64 = 0, mask_limit: i64 = 0,
    kept: i64 = 0, keep_at: i64 = 0,
    batch_fault: gs_error::Code = gs_error::Code {},
    projection: i64 = -1, project_fields: gs_relational::Span = gs_relational::Span {},
    project_direct: bool = false,
    batch_output: bool = false,
    selection_base: i64 = 0, vector_width: i64 = 0,
    single_layout: bool = false, all_int: bool = false, has_generated: bool = false,
    single_version: u32 = 0, single_fields: i32 = 0,
    col_ordinals: i32[8] = [0;8], col_tags: u16[8] = [0;8],
    pending_bytes: i64 = 0, transient: gs_host::Lease = gs_host::Lease {},
    options: Options = Options {}, policy: gs_host_native::Policy = gs_host_native::Policy {},
    regions: gs_vector_pool::Region[12] = [gs_vector_pool::Region {};12]
}
struct Scratch {
    defined: gs_vector_pool::Vector<bool>,
    mapping: gs_vector_pool::Vector<i64>,
    integers: gs_vector_pool::Vector<i64>,
    reals: gs_vector_pool::Vector<f64>,
    spans: gs_vector_pool::Vector<gs_batch::Span>,
    raw: gs_vector_pool::Vector<gs_ffi::Value>,
    vectors: gs_vector_pool::Vector<gs_batch::Vector>,
    payload: gs_vector_pool::Vector<u8>,
    arena: gs_vector_pool::Vector<u8>,
    host_bytes: gs_vector_pool::Vector<u8>,
    errors: gs_vector_pool::Vector<u8>,
    cleanup: gs_vector_pool::Vector<u8>,
    report: gs_host::Result = gs_host::Result {}
}
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, next_object: u64 = 1, free_slot: i64 = -1,
    last_object: u64 = 0, ready: bool = false, closed: bool = false,
    slots: Slot[>..] = [], contexts: Scratch[>..] = [],
    defined_storage: gs_vector_pool::Storage<bool> = gs_vector_pool::Storage<bool> {},
    defined_index: gs_vector_pool::Index<bool> = gs_vector_pool::Index<bool> {},
    defined_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    indices_storage: gs_vector_pool::Storage<i64> = gs_vector_pool::Storage<i64> {},
    indices_index: gs_vector_pool::Index<i64> = gs_vector_pool::Index<i64> {},
    indices_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    reals_storage: gs_vector_pool::Storage<f64> = gs_vector_pool::Storage<f64> {},
    reals_index: gs_vector_pool::Index<f64> = gs_vector_pool::Index<f64> {},
    reals_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    spans_storage: gs_vector_pool::Storage<gs_batch::Span> = gs_vector_pool::Storage<gs_batch::Span> {},
    spans_index: gs_vector_pool::Index<gs_batch::Span> = gs_vector_pool::Index<gs_batch::Span> {},
    spans_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    raw_storage: gs_vector_pool::Storage<gs_ffi::Value> = gs_vector_pool::Storage<gs_ffi::Value> {},
    raw_index: gs_vector_pool::Index<gs_ffi::Value> = gs_vector_pool::Index<gs_ffi::Value> {},
    raw_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    vectors_storage: gs_vector_pool::Storage<gs_batch::Vector> = gs_vector_pool::Storage<gs_batch::Vector> {},
    vectors_index: gs_vector_pool::Index<gs_batch::Vector> = gs_vector_pool::Index<gs_batch::Vector> {},
    vectors_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    bytes_storage: gs_vector_pool::Storage<u8> = gs_vector_pool::Storage<u8> {},
    bytes_index: gs_vector_pool::Index<u8> = gs_vector_pool::Index<u8> {},
    bytes_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
}
root struct Accounting {
    defined: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    indices: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    reals: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    spans: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    raw: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    vectors: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    bytes: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}
}
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || identity > 1152921504606846975 ||
       gs_memory::connection_index(b,owner) < 0 { return MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return committed; }
    p.identity = identity; p.broker = b.identity;
    a.slots.identity = identity * 16; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner);
    var status: i32 = 0;
    status = gs_vector_pool::init(gs_vector_pool::lane(p.defined_storage,p.defined_index,p.defined_registry),a.defined,b,owner,identity * 16 + 2,1,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.indices_storage,p.indices_index,p.indices_registry),a.indices,b,owner,identity * 16 + 3,8,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.reals_storage,p.reals_index,p.reals_registry),a.reals,b,owner,identity * 16 + 4,8,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.spans_storage,p.spans_index,p.spans_registry),a.spans,b,owner,identity * 16 + 5,16,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.raw_storage,p.raw_index,p.raw_registry),a.raw,b,owner,identity * 16 + 6,48,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.vectors_storage,p.vectors_index,p.vectors_registry),a.vectors,b,owner,identity * 16 + 7,512,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.bytes_storage,p.bytes_index,p.bytes_registry),a.bytes,b,owner,identity * 16 + 8,1,gs_memory::QUERY);
    if status != 0 { return status; }
    p.ready = true; return 0;
}
fn same(a: gs_query_execute::Identity, b: gs_query_execute::Identity) -> bool {
    return a.runtime != 0 && a.invocation != 0 && a.runtime == b.runtime && a.invocation == b.invocation;
}
fn locate(p: const Pool&, b: const gs_memory::Broker&, identity: gs_query_execute::Identity, object: u64, active: bool = true) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || object == 0 { return -1; }
    for i in p.slots.len {
        let slot .= p.slots[i];
        if slot.object == object && same(slot.identity,identity) && (!active || slot.active) &&
           gs_memory::connection_index(b,slot.owner) >= 0 { return i; }
    }
    return -1;
}
// Full host diagnostics (host_code, object, required bytes, message and native
// reconciliation) remain readable AFTER Close until this slot's next allocation
// or retire. Copy them to statement diagnostics before another Open/Call. The
// execution port carrier intentionally has fewer fields than the host carrier.
fn report(p: const Pool&, b: const gs_memory::Broker&, identity: gs_query_execute::Identity, object: u64) -> gs_host::Result {
    let i = locate(p,b,identity,object,false);
    return if i < 0 { gs_host::Result { status: MISUSE } } else { p.contexts[i].report };
}
fn diagnostic(r: gs_host::Result) -> gs_query_execute::Diagnostic {
    var secondary = r.secondary.code; var subcode = r.primary.subcode; var secondary_subcode = r.secondary.subcode;
    if r.primary.code == 0 && r.status != 0 && secondary == r.status {
        subcode = secondary_subcode; secondary = 0; secondary_subcode = 0;
    }
    if secondary == 0 && r.cleanup_status != r.status { secondary = r.cleanup_status; }
    if secondary == 0 { secondary = r.accounting_status; }
    if secondary == 0 { secondary = gs_host::sql_native(r.cleanup_native.status); }
    return gs_query_execute::Diagnostic { status: r.status, subcode: subcode,
        native_status: r.native.native_status, error: r.native.error,
        secondary: secondary, secondary_subcode: secondary_subcode,
        secondary_native_status: r.cleanup_native.native_status, secondary_error: r.cleanup_native.error };
}
fn pager_diagnostic(pager: gs_pager::Store&, db: i64, status: i32) -> gs_query_execute::Diagnostic {
    if !gs_pager::valid(pager,db) { return gs_query_execute::Diagnostic { status: status }; }
    return gs_query_execute::Diagnostic { status: status, native_status: pager.databases[db].native_status,
        error: pager.databases[db].native_error };
}
// Report regions remain assigned after logical Close, but own no live charge.
// Drop their borrowed views before returning their physical regions to the
// allocator. This also works after the former connection account has closed.
fn discard_report<T>(v: gs_vector_pool::Vector<T>) {
    if v.region.slot >= 0 { gs_vector_pool::free_slot(v.lane,v.region.slot); }
    v.region = gs_vector_pool::Region {};
}
fn allocate(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    identity: gs_query_execute::Identity) -> i64, i32 {
    if !p.ready || p.closed || p.broker != b.identity || a.slots.retired ||
       a.slots.identity != p.identity * 16 || !same(identity,identity) || gs_memory::connection_index(b,owner) < 0 { return -1,MISUSE; }
    if p.next_object == 18446744073709551615 { return -1,LIMIT; }
    var i = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if i < 0 {
        var admission = gs_memory::reserve(b,owner,gs_memory::QUERY,SLOT_CHARGE,SLOT_CHARGE);
        if admission.status != 0 { return -1,admission.status; }
        let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return -1,committed; }
        i = p.slots.len; p.slots.push(Slot { physical: physical });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: SLOT_CHARGE, category: gs_memory::QUERY });
        let defined = gs_vector_pool::vector(gs_vector_pool::lane(p.defined_storage,p.defined_index,p.defined_registry),owner,p.slots[i].regions[0]);
        let mapping = gs_vector_pool::vector(gs_vector_pool::lane(p.indices_storage,p.indices_index,p.indices_registry),owner,p.slots[i].regions[1]);
        let integers = gs_vector_pool::vector(gs_vector_pool::lane(p.indices_storage,p.indices_index,p.indices_registry),owner,p.slots[i].regions[2]);
        let reals = gs_vector_pool::vector(gs_vector_pool::lane(p.reals_storage,p.reals_index,p.reals_registry),owner,p.slots[i].regions[3]);
        let spans = gs_vector_pool::vector(gs_vector_pool::lane(p.spans_storage,p.spans_index,p.spans_registry),owner,p.slots[i].regions[4]);
        let raw = gs_vector_pool::vector(gs_vector_pool::lane(p.raw_storage,p.raw_index,p.raw_registry),owner,p.slots[i].regions[5]);
        let vectors = gs_vector_pool::vector(gs_vector_pool::lane(p.vectors_storage,p.vectors_index,p.vectors_registry),owner,p.slots[i].regions[6]);
        let payload = gs_vector_pool::vector(gs_vector_pool::lane(p.bytes_storage,p.bytes_index,p.bytes_registry),owner,p.slots[i].regions[7]);
        let arena = gs_vector_pool::vector(gs_vector_pool::lane(p.bytes_storage,p.bytes_index,p.bytes_registry),owner,p.slots[i].regions[8]);
        let host_bytes = gs_vector_pool::vector(gs_vector_pool::lane(p.bytes_storage,p.bytes_index,p.bytes_registry),owner,p.slots[i].regions[9]);
        let errors = gs_vector_pool::vector(gs_vector_pool::lane(p.bytes_storage,p.bytes_index,p.bytes_registry),owner,p.slots[i].regions[10]);
        let cleanup = gs_vector_pool::vector(gs_vector_pool::lane(p.bytes_storage,p.bytes_index,p.bytes_registry),owner,p.slots[i].regions[11]);
        p.contexts.push(Scratch { defined: defined, mapping: mapping, integers: integers, reals: reals, spans: spans, raw: raw, vectors: vectors,
            payload: payload, arena: arena, host_bytes: host_bytes, errors: errors, cleanup: cleanup });
    } else {
        if !gs_memory::same_retained(p.slots[i].physical,physical) {
            let status = gs_memory::transfer_retained(b,p.slots[i].physical,gs_memory::QUERY,owner,gs_memory::QUERY,SLOT_CHARGE);
            if status != 0 { return -1,status; }
            p.slots[i].physical = physical; a.slots.entries[i].owner = physical;
        }
        let status = gs_memory::reuse_live(b,owner,gs_memory::QUERY,SLOT_CHARGE); if status != 0 { return -1,status; }
        p.free_slot = p.slots[i].next_free;
        // Drop diagnostic borrows before any scratch lane can relocate.
        p.contexts[i].report = gs_host::Result {};
        discard_report(p.contexts[i].host_bytes);
        discard_report(p.contexts[i].errors);
        discard_report(p.contexts[i].cleanup);
        p.contexts[i].defined.owner = owner;
        p.contexts[i].mapping.owner = owner;
        p.contexts[i].integers.owner = owner;
        p.contexts[i].reals.owner = owner;
        p.contexts[i].spans.owner = owner;
        p.contexts[i].raw.owner = owner;
        p.contexts[i].vectors.owner = owner;
        p.contexts[i].payload.owner = owner;
        p.contexts[i].arena.owner = owner;
        p.contexts[i].host_bytes.owner = owner;
        p.contexts[i].errors.owner = owner;
        p.contexts[i].cleanup.owner = owner;
    }
    // Preserve region references: replacing Slot would reset live vectors.
    let slot .= p.slots[i]; slot.object = p.next_object; p.next_object += 1; p.last_object = slot.object;
    slot.active = true; slot.next_free = -1; slot.owner = owner; slot.identity = identity;
    slot.node = -1; slot.kind = 0; slot.schema = -1; slot.epoch = 0; slot.host_epoch = 0;
    slot.tree = gs_btree::Tree {}; slot.position = gs_btree::Cursor {}; slot.snapshot = gs_host::Snapshot {};
    slot.index_tree = gs_btree::Tree {}; slot.interval = gs_query_index::Interval {};
    slot.covering = false; slot.key_prefix = 0;
    slot.leaf = gs_pager::LeafView {};
    slot.table_pos = gs_btree::Cursor {}; slot.table_pos_valid = false; slot.last_table_row_id = 0;
    slot.table_leaf = gs_pager::LeafView {};
    slot.done = false; slot.advance = false; slot.columns = 0; slot.required = 0;
    slot.registers = 0; slot.batch_rows = 0; slot.batch_position = 0;
    slot.real_columns = 0; slot.byte_columns = 0; slot.default_bytes = 0;
    slot.predicate = -1; slot.mask_inputs = 0; slot.mask_limit = 0; slot.kept = 0; slot.keep_at = 0;
    slot.batch_fault = gs_error::Code {};
    slot.projection = -1; slot.project_fields = gs_relational::Span {}; slot.project_direct = false;
    slot.selection_base = 0; slot.vector_width = 0;
    slot.single_layout = false; slot.all_int = false; slot.has_generated = false;
    slot.single_version = 0; slot.single_fields = 0;
    slot.pending_bytes = 0; slot.transient = gs_host::Lease {};
    return i,0;
}
// Clearing value/vector views precedes all underlying storage reuse. Byte
// regions stay assigned until reuse/retire solely to keep full reports valid.
fn release_slot(p: Pool&, b: gs_memory::Broker&, i: i64) -> i32 {
    if !p.slots[i].active || p.slots[i].snapshot.context.id != 0 || p.slots[i].snapshot.counted { return MISUSE; }
    let c .= p.contexts[i];
    for &vector in gs_vector_pool::items(c.vectors) { vector = gs_batch::Vector {}; }
    var status: i32 = 0;
    status = gs_vector_pool::release(c.defined,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.mapping,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.integers,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.reals,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.spans,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.raw,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.vectors,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.payload,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.arena,b); if status != 0 { return status; }
    if p.slots[i].kind == gs_relational::SCAN {
        status = gs_vector_pool::release(c.host_bytes,b); if status != 0 { return status; }
    }
    if p.slots[i].transient.active {
        status = gs_host::release(b,p.slots[i].transient); if status != 0 { return status; }
    }
    status = gs_memory::release_live(b,p.slots[i].owner,gs_memory::QUERY,SLOT_CHARGE); if status != 0 { return status; }
    p.slots[i].active = false; p.slots[i].next_free = p.free_slot; p.free_slot = i; return 0;
}
fn valid_options(options: Options) -> bool {
    return options.row_bytes >= 1 && options.row_bytes <= gs_value::MAX_ROW_BYTES && options.expression_bytes >= 0 &&
        options.expression_bytes <= gs_value::MAX_ROW_BYTES && options.batch_rows >= 1 && options.batch_rows <= gs_batch::MAX_ROWS &&
        options.batch_bytes >= 1 && options.batch_bytes <= gs_value::MAX_ROW_BYTES && options.error_bytes >= 1 &&
        options.error_bytes <= gs_value::MAX_ROW_BYTES && options.scalar_arguments >= 0 && options.scalar_arguments <= 1024;
}
fn buffers_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, i: i64,
    arguments: i64, meter: gs_work::Meter&, context: C&) -> i32 {
    let c .= p.contexts[i]; let options = p.slots[i].options;
    var status = gs_vector_pool::resize_metered(c.errors,a.bytes,b,options.error_bytes * 2 + 16,0 as u8,meter,context,Poll);
    if status == 0 { status = gs_vector_pool::resize_metered(c.cleanup,a.bytes,b,options.error_bytes + 16,0 as u8,meter,context,Poll); }
    if status == 0 { status = gs_vector_pool::resize_metered(c.host_bytes,a.bytes,b,options.batch_bytes + options.error_bytes + 32,0 as u8,meter,context,Poll); }
    if status == 0 { status = gs_vector_pool::resize_metered(c.raw,a.raw,b,arguments,gs_ffi::Value {},meter,context,Poll); }
    return status;
}
fn lease(p: Pool&, i: i64) -> gs_host::Lease {
    let c .= p.contexts[i];
    // Every byte/typed array is already charged by vector_pool before growth;
    // this proof carrier must not reserve or double-charge the same backing.
    let capacity = gs_vector_pool::items(c.errors).len as u64 + gs_vector_pool::items(c.cleanup).len as u64 +
        gs_vector_pool::items(c.host_bytes).len as u64 + gs_vector_pool::items(c.raw).len as u64 * 48 +
        gs_host::dense_capacity(gs_vector_pool::items(c.vectors),gs_vector_pool::items(c.integers),gs_vector_pool::items(c.reals),gs_vector_pool::items(c.spans));
    return gs_host::Lease { owner: p.slots[i].owner, category: gs_memory::QUERY, capacity: capacity, active: true };
}

fn source_column<C,Poll>(plan: const gs_relational::View&, fields: gs_relational::Span,
    field_id: i64, meter: gs_work::Meter&, context: C&) -> gs_batch::Index {
    if field_id < 0 || field_id >= plan.fields.len { return gs_batch::Index { status: MISUSE }; }
    let field = plan.fields[field_id];
    for column in fields.count {
        if !gs_work::spend(meter,context,1,Poll) { return gs_batch::Index { status: meter.status }; }
        let input_id = plan.ids[fields.start + column];
        if input_id < 0 || input_id >= plan.fields.len { return gs_batch::Index { status: MISUSE }; }
        let input = plan.fields[input_id];
        if (field_id == input_id || (field.operand >= 0 && field.operand == input.operand)) &&
            gs_cast::identical(field.descriptor,input.descriptor) { return gs_batch::Index { row: column }; }
    }
    return gs_batch::Index { status: MISUSE };
}

fn prepare_filter<C,Poll>(plan: const gs_relational::View&, fields: gs_relational::Span, predicate: i64, max_width: i64,
    slot: Slot&, c: Scratch&, a: Accounting&, b: gs_memory::Broker&, meter: gs_work::Meter&, context: C&) -> i32 {
    if predicate < 0 || slot.options.row_bytes < gs_value::MAX_ROW_BYTES { return 0; }
    if predicate >= plan.expressions.len { return MISUSE; }
    let spec = plan.expressions[predicate];
    if spec.descriptor.tag != gs_value::BOOLEAN { return MISUSE; }
    if !gs_query_vector::eligible(plan,spec,fields,meter,context,Poll) { return meter.status; }
    let inputs = spec.inputs.count;
    let admitted = gs_vector_pool::resize_metered(c.mapping,a.indices,b,slot.required + inputs,-1 as i64,meter,context,Poll);
    if admitted != 0 { return admitted; }
    let mapping = gs_vector_pool::items(c.mapping);
    for input in inputs {
        let ordinal = plan.ids[spec.inputs.start + input];
        if ordinal < 0 || ordinal >= plan.operands.len { return MISUSE; }
        let position = source_column(plan,fields,plan.operands[ordinal].source,meter,context,Poll);
        if position.status != 0 { return position.status; }
        mapping[slot.required + input] = position.row;
    }
    var width = min(max_width,gs_query_vector::MAX_LANES);
    while gs_query_vector::layout(spec,width).entries == 0 { width /= 2; }
    slot.predicate = predicate; slot.mask_inputs = inputs; slot.mask_limit = width; slot.selection_base = slot.required + inputs;
    return 0;
}
fn output_expression<C,Poll>(plan: const gs_relational::View&, node: gs_relational::Node, expressions: gs_relational::Span,
    field: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    for i in node.fields.count {
        if !gs_work::spend(meter,context,1,Poll) { return -1; }
        if plan.ids[node.fields.start + i] == field { return plan.ids[expressions.start + i]; }
    }
    return -1;
}
fn prepare_projection<C,Poll>(plan: const gs_relational::View&, fields: gs_relational::Span, source: gs_relational::Source, max_width: i64,
    slot: Slot&, c: Scratch&, a: Accounting&, b: gs_memory::Broker&, meter: gs_work::Meter&, context: C&) -> i32 {
    let node_id = source.batch_projection;
    if node_id < 0 || slot.options.row_bytes < gs_value::MAX_ROW_BYTES { return 0; }
    let node = plan.nodes[node_id]; let projection = plan.projections[node.spec];
    if node.required.count == 0 || projection.index_fields.count != 0 { return 0; }
    let start = slot.required + slot.mask_inputs;
    var arguments: i64 = 0;
    var width = if slot.predicate < 0 { min(max_width,gs_query_vector::MAX_LANES) } else { slot.mask_limit };
    var computed = false;
    for i in node.required.count {
        let field_id = plan.ids[node.required.start + i];
        let expression = output_expression(plan,node,projection.expressions,field_id,meter,context,Poll);
        if expression < 0 { return if meter.status != 0 { meter.status } else { MISUSE }; }
        let spec = plan.expressions[expression];
        if !gs_query_vector::eligible(plan,spec,fields,meter,context,Poll) { return meter.status; }
        let first = plan.instructions[spec.instructions.start];
        if spec.instructions.count != 2 || first.opcode != gs_expression::LOAD_COLUMN {
            computed = true;
        } else {
            let last = plan.instructions[spec.instructions.start + 1];
            if last.opcode != gs_expression::RETURN || last.a != first.destination { computed = true; }
        }
        arguments += spec.inputs.count;
        while gs_query_vector::layout(spec,width).entries == 0 { width /= 2; }
    }
    // Field-only output can borrow the input columns in Arrow mode; it
    // needs column ordinals, not a second set of values/validity bitmaps.
    if !computed && !source.batch_output { return 0; }
    if computed {
        while node.required.count * (width * 8 + (width + 7) / 8) > gs_query_vector::SCRATCH_BYTES { width /= 2; }
    }
    let headers = start + (if computed { 3 } else { 1 }) * node.required.count;
    let end = if computed { headers + arguments } else { headers };
    let admitted = gs_vector_pool::resize_metered(c.mapping,a.indices,b,end,-1 as i64,meter,context,Poll);
    if admitted != 0 { return admitted; }
    let mapping = gs_vector_pool::items(c.mapping);
    var next = headers;
    for i in node.required.count {
        let expression = output_expression(plan,node,projection.expressions,plan.ids[node.required.start + i],meter,context,Poll);
        if expression < 0 { return if meter.status != 0 { meter.status } else { MISUSE }; }
        let spec = plan.expressions[expression];
        if computed {
            let at = start + 3 * i;
            mapping[at] = expression; mapping[at + 1] = next; mapping[at + 2] = spec.inputs.count;
            for j in spec.inputs.count {
                let input = plan.operands[plan.ids[spec.inputs.start + j]].source;
                let position = source_column(plan,fields,input,meter,context,Poll);
                if position.status != 0 { return position.status; }
                mapping[next] = position.row; next += 1;
            }
        } else {
            let load = plan.instructions[spec.instructions.start];
            let input = plan.operands[plan.ids[spec.inputs.start + load.index]].source;
            let position = source_column(plan,fields,input,meter,context,Poll);
            if position.status != 0 { return position.status; }
            mapping[start + i] = position.row;
        }
    }
    slot.projection = node_id; slot.project_fields = node.required; slot.project_direct = !computed;
    slot.mask_limit = width; slot.selection_base = end;
    return 0;
}
fn prepare_lanes<C,Poll>(plan: const gs_relational::View&, fields: gs_relational::Span, source: gs_relational::Source,
    max_width: i64, slot: Slot&, c: Scratch&, a: Accounting&, b: gs_memory::Broker&, meter: gs_work::Meter&, context: C&) -> i32 {
    let status = prepare_filter(plan,fields,source.batch_predicate,max_width,slot,c,a,b,meter,context,Poll);
    if status != 0 || (source.batch_predicate >= 0 && slot.predicate < 0) { return status; }
    return prepare_projection(plan,fields,source,max_width,slot,c,a,b,meter,context,Poll);
}
const TABLE_WINDOW: i64 = 128;
fn prepare_table_window<C,Poll>(plan: const gs_relational::View&, fields: gs_relational::Span, source: gs_relational::Source,
    descriptor: const gs_table_schema::Descriptor&, slot: Slot&, c: Scratch&, a: Accounting&,
    b: gs_memory::Broker&, meter: gs_work::Meter&, context: C&) -> i32 {
    if (source.batch_predicate < 0 && source.batch_projection < 0) || slot.options.row_bytes < gs_value::MAX_ROW_BYTES { return 0; }
    // Bound the flat views and their per-lane metadata independent of table
    // size. Inline payloads occupy at most one page and historical default
    // bytes are copied once per cursor. Larger defaults use row-demand scans.
    for column in gs_vector_pool::items(c.mapping) {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let field_type = descriptor.storage.bindings[column].descriptor;
        if gs_expression::bytes_type(field_type.tag) {
            slot.byte_columns += 1;
            if descriptor.storage.layouts.len > 1 { slot.default_bytes += descriptor.storage.defaults[column].bytes.len; }
            if slot.default_bytes > gs_page::PAGE_BYTES { return 0; }
        } else if field_type.tag == gs_value::DOUBLE { slot.real_columns += 1; }
    }
    var window: i64 = TABLE_WINDOW;
    while window >= 32 {
        let fixed_cost = slot.required * (512 + window * 8 + (window + 7) / 8);
        if fixed_cost + slot.byte_columns * (window * 8 + 16) <= 65536 { break; }
        window /= 2;
    }
    if window < 32 { return 0; }
    return prepare_lanes(plan,fields,source,window,slot,c,a,b,meter,context,Poll);
}
fn close(p: Pool&, b: gs_memory::Broker&, host: gs_host::Registry&, tracker: gs_native_budget::Tracker&,
    identity: gs_query_execute::Identity, object: u64, primary: gs_query_execute::Diagnostic) -> gs_query_execute::Diagnostic {
    let i = locate(p,b,identity,object); if i < 0 { return gs_query_execute::retain(primary,gs_query_execute::Diagnostic { status: MISUSE }); }
    let slot .= p.slots[i]; let c .= p.contexts[i]; var result = primary;
    if primary.status != 0 && (c.report.status == 0 || c.report.status == gs_host::ROW || c.report.status == gs_host::DONE) {
        c.report.status = primary.status;
    }
    if slot.snapshot.context.id != 0 || slot.snapshot.counted {
        let reason = if primary.status == gs_host::CANCELLED { gs_host_native::END_CANCEL } else if primary.status != 0 {
            gs_host_native::END_ERROR } else if slot.done { gs_host_native::END_DONE } else { gs_host_native::END_RESET };
        let errors = gs_host::align_buffer(gs_vector_pool::items(c.cleanup));
        let finished = gs_host::finish_snapshot(host,b,tracker,slot.snapshot,reason,primary.status,slot.policy,errors,lease(p,i));
        c.report = gs_host::with_cleanup(c.report,finished);
        var cleanup_host = finished;
        if primary.status != 0 { cleanup_host.status = 0; }
        result = gs_query_execute::retain(result,diagnostic(cleanup_host));
    }
    // Native zero/nonzero state is authoritative. A failed end/unregister/
    // context destruction must keep this slot and its cleanup buffers live.
    if slot.snapshot.context.id != 0 || slot.snapshot.counted { return result; }
    let released = release_slot(p,b,i);
    if released != 0 { result = gs_query_execute::retain(result,gs_query_execute::Diagnostic { status: released }); }
    return result;
}
// Reverse the descriptor's already validated topological order to mark the
// dependency closure of required virtual columns. O(columns + instructions);
// no VM is run for a pruned target (including targets that would raise errors).
fn generation_metered<C,Poll>(programs: gs_schema_program::Pool&, b: gs_memory::Broker&,
    descriptor: const gs_table_schema::Descriptor&, mapping: const i64[:], needed: bool[:],
    meter: gs_work::Meter&, context: C&) -> i32 {
    for column in mapping { needed[column] = true; }
    let s = descriptor.storage;
    for position in s.order.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let target = s.targets[s.order[s.order.len - position - 1]];
        if !needed[target.column] { continue; }
        let index = gs_schema_program::index(programs,b,target.program);
        if index < 0 { return MISUSE; }
        for instruction in programs.contexts[index].program.instructions {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if instruction.opcode == gs_expression::LOAD_COLUMN {
                if instruction.index < 0 || instruction.index >= needed.len { return MISUSE; }
                needed[instruction.index] = true;
            }
        }
    }
    return 0;
}
const SINGLE_TARGET_ORDER: i64[1] = [0];
fn table_probe(output: u8[:], row_id: u64) {
    gs_page::write_u64(output,0,row_id); gs_page::write_u64(output,16,gs_page::NULL_PAGE);
    gs_page::write_u32(output,24,1);
}

fn open<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, pager: gs_pager::Store&,
    host: gs_host::Registry&, tracker: gs_native_budget::Tracker&, programs: gs_schema_program::Pool&,
    schemas: const gs_table_schema::Descriptor[:],
    schema_epoch: u64, plan: const gs_relational::View&, owner: gs_memory::Handle,
    identity: gs_query_execute::Identity, node_id: i64, node: gs_relational::Node, source: gs_relational::Source,
    arguments: const gs_value::Value[:], options: Options, policy: gs_host_native::Policy,
    meter: gs_work::Meter&, context: C&) -> gs_query_execute::Opened {
    if !valid_options(options) || schema_epoch == 0 || plan.schema_epoch != schema_epoch || plan.function_epoch != host.epoch ||
       node_id < 0 || node_id >= plan.nodes.len ||
       (node.kind != gs_relational::SCAN && node.kind != gs_relational::PROVIDER) ||
       !gs_relational::contains(node.required,plan.ids.len) || !gs_relational::contains(source.fields,plan.ids.len) ||
       arguments.len > options.scalar_arguments || (node.kind == gs_relational::PROVIDER && source.index_id != 0) {
        return gs_query_execute::Opened { diagnostic: gs_query_execute::Diagnostic { status: MISUSE } }; }
    if source.covering && (node.kind != gs_relational::SCAN || source.index_id == 0 ||
        source.index_projection.count != node.required.count || !gs_relational::contains(source.index_projection,plan.ids.len)) {
        return gs_query_execute::Opened { diagnostic: gs_query_execute::Diagnostic { status: MISUSE } };
    }
    if !gs_work::poll(meter,context,Poll) { return gs_query_execute::Opened { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
    let i, allocated = allocate(p,a,b,owner,identity);
    if allocated != 0 { return gs_query_execute::Opened { diagnostic: gs_query_execute::Diagnostic { status: allocated } }; }
    let slot .= p.slots[i]; let c .= p.contexts[i];
    slot.node = node_id; slot.kind = node.kind; slot.epoch = schema_epoch; slot.host_epoch = host.epoch;
    slot.options = options; slot.policy = policy;
    if slot.policy.max_result_bytes > options.batch_bytes as u64 { slot.policy.max_result_bytes = options.batch_bytes as u64; }
    if slot.policy.max_error_bytes > options.error_bytes as u64 { slot.policy.max_error_bytes = options.error_bytes as u64; }
    slot.required = node.required.count;
    slot.covering = source.covering; slot.index_reverse = source.index_reverse;
    slot.row_id_only = source.row_identity >= 0 && source.index_id != 0;
    slot.row_id_probe = source.row_identity >= 0 && source.index_id == 0;
    slot.leaf.enabled = source.reuse_leaf && node.kind == gs_relational::SCAN && !slot.row_id_probe;
    slot.table_leaf = gs_pager::LeafView { enabled: source.reuse_leaf && node.kind == gs_relational::SCAN && !slot.row_id_probe };
    slot.table_pos_valid = false; slot.last_table_row_id = 0;
    var status: i32 = 0; var failure = gs_query_execute::Diagnostic {};
    if node.kind == gs_relational::SCAN {
        for s in schemas.len {
            if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
            if schemas[s].object == source.object_id { slot.schema = s; break; }
        }
        let table_arguments: i64 = if slot.row_id_probe { 1 } else { 0 };
        if status == 0 && (slot.schema < 0 || (source.index_id == 0 && arguments.len != table_arguments)) { status = MISUSE; }
        if status == 0 && slot.row_id_probe && (arguments[0].descriptor.tag != gs_value::BIGINT ||
            arguments[0].is_null || !gs_tree_page::valid_row_id(arguments[0].integer as u64)) { status = MISUSE; }
        if status == 0 {
            let descriptor .= schemas[slot.schema];
            if !descriptor.ready || descriptor.epoch != schema_epoch || !gs_memory::same(descriptor.owner,owner) ||
               !gs_pager::valid(pager,descriptor.db) || !gs_memory::same(pager.databases[descriptor.db].owner,owner) ||
               descriptor.view_generation != pager.databases[descriptor.db].view_generation { status = MISUSE; }
            else { slot.tree = descriptor.tree; slot.columns = descriptor.storage.bindings.len; slot.registers = descriptor.registers; }
            if status == 0 && source.index_id != 0 {
                let bytes = gs_catalog::lookup_id(descriptor.catalog,source.index_id);
                if bytes.len == 0 { status = MISUSE; }
                else {
                    let metadata = gs_query_catalog::record_view(bytes,meter,context,Poll);
                    let table = gs_catalog::data(bytes,metadata,110); let root = gs_catalog::data(bytes,metadata,111);
                    if metadata.status != 0 { status = metadata.status; }
                    else if metadata.kind != gs_catalog::INDEX || table.len != 8 || root.len != 8 ||
                        gs_page::read_u64(table,0) != source.object_id ||
                        (source.bound_count == 0 && gs_catalog::data(bytes,metadata,115).len != 0) { status = MISUSE; }
                    else {
                        slot.index_tree = gs_btree::Tree { db: descriptor.db, root: gs_page::read_u64(root,0),
                            owner: source.index_id, kind: gs_page::TREE_INDEX };
                        let terms = gs_catalog::data(bytes,metadata,112);
                        slot.interval = gs_query_index::interval(terms,source,arguments,meter,context,Poll);
                        status = slot.interval.status; slot.done = slot.interval.empty;
                        if status == 0 && slot.covering {
                            slot.index_layout = gs_query_index::layout(terms,gs_catalog::data(bytes,metadata,116),meter,context,Poll);
                            status = slot.index_layout.status;
                        }
                    }
                }
            }
        }
    } else { slot.columns = source.fields.count; }
    if status == 0 && (slot.columns < 0 || slot.columns > 1024 || slot.required < 0 || slot.required > 1024 ||
        (!slot.covering && slot.required > slot.columns) ||
        (slot.covering && (source.index_projection.count != slot.required ||
             !gs_relational::contains(source.index_projection,plan.ids.len)))) { status = MISUSE; }
    if status == 0 && slot.row_id_only && (node.kind != gs_relational::SCAN || slot.required != 1 ||
        plan.ids[node.required.start] != source.row_identity) { status = MISUSE; }
    if status == 0 && !slot.row_id_only { status = gs_vector_pool::resize_metered(c.mapping,a.indices,b,slot.required,-1 as i64,meter,context,Poll); }
    if status == 0 && node.kind == gs_relational::SCAN && !slot.row_id_only {
        if slot.covering {
            status = gs_vector_pool::resize_metered(c.integers,a.indices,b,slot.required,0 as i64,meter,context,Poll);
        } else {
            status = gs_vector_pool::resize_metered(c.defined,a.defined,b,slot.columns,false,meter,context,Poll);
        }
    }
    if status == 0 && node.kind == gs_relational::PROVIDER { status = buffers_metered(p,a,b,i,arguments.len,meter,context,Poll); }
    if status == 0 && !slot.row_id_only {
        let mapping = gs_vector_pool::items(c.mapping);
        for output in slot.required {
            if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
            let field_id = plan.ids[node.required.start + output];
            if field_id < 0 || field_id >= plan.fields.len { status = MISUSE; break; }
            let field = plan.fields[field_id]; var column: i64 = -1;
            let expression_key = slot.covering && field.column_id == 0;
            if node.kind == gs_relational::SCAN {
                let descriptor .= schemas[slot.schema];
                if field.object_id != source.object_id { status = MISUSE; break; }
                if !expression_key {
                    column = gs_schema_compile::find_binding_metered(descriptor.storage.bindings,0,source.object_id,field.column_id,meter,context,Poll);
                    if column >= 0 && (descriptor.storage.columns[column].dropped ||
                        !gs_cast::identical(field.descriptor,descriptor.storage.bindings[column].descriptor)) { column = -1; }
                }
            } else {
                let mapped = source_column(plan,source.fields,field_id,meter,context,Poll);
                status = mapped.status; column = mapped.row;
            }
            if meter.status != 0 { status = meter.status; }
            if status != 0 { break; } if column < 0 && !expression_key { status = MISUSE; break; } mapping[output] = column;
            if slot.covering {
                let position = plan.ids[source.index_projection.start + output];
                if position < -slot.index_layout.count || position >= slot.index_layout.included ||
                   (position >= 0 && expression_key) ||
                   (position < 0 && (slot.index_layout.keys[-1 - position].column != field.column_id ||
                       !gs_cast::identical(field.descriptor,slot.index_layout.keys[-1 - position].descriptor))) {
                    status = MISUSE; break;
                }
                gs_vector_pool::items(c.integers)[output] = position;
                slot.key_prefix = max(slot.key_prefix,-position);
            }
        }
    }
    if status == 0 && node.kind == gs_relational::SCAN {
        // Borrowed values live only in Next; admit invocation-local scratch.
        var scratch: u64 = 65536;
        if !slot.covering && !slot.row_id_only {
            let needed = gs_vector_pool::items(c.defined);
            status = generation_metered(programs,b,schemas[slot.schema],gs_vector_pool::items(c.mapping),needed,meter,context,Poll);
            var any: bool = false;
            for target in schemas[slot.schema].storage.targets { if needed[target.column] { any = true; break; } }
            slot.has_generated = any;
            if status == 0 && any { status = gs_vector_pool::resize_metered(c.arena,a.bytes,b,options.expression_bytes,0 as u8,meter,context,Poll); }
            scratch = 262144 + slot.registers as u64 * 128;
            if status == 0 && !any {
                let d .= schemas[slot.schema];
                if d.storage.layouts.len == 1 && d.storage.order.len == 0 {
                    let phys = d.storage.layouts[0];
                    slot.single_layout = true;
                    slot.single_version = phys.version;
                    slot.single_fields = phys.fields as i32;
                    if slot.required > 0 && slot.required <= 8 {
                        var all_int = true;
                        let map_items = gs_vector_pool::items(c.mapping);
                        for k in slot.required {
                            let col = map_items[k];
                            let ord = d.storage.ordinals[phys.start + col];
                            let tag = d.storage.bindings[col].descriptor.tag;
                            slot.col_ordinals[k] = if ord >= 0 && ord < phys.fields { ord as i32 } else { -1 };
                            slot.col_tags[k] = tag;
                            if ord < 0 || ord >= phys.fields ||
                               (tag != gs_value::BIGINT && tag != gs_value::DATE && tag != gs_value::TIMESTAMP &&
                                tag != gs_value::BOOLEAN && tag != gs_value::DECIMAL) {
                                all_int = false;
                            }
                        }
                        slot.all_int = all_int;
                    }
                }
                if slot.index_tree.db < 0 && !slot.row_id_probe {
                    status = prepare_table_window(plan,node.required,source,schemas[slot.schema],slot,c,a,b,meter,context,Poll);
                    if slot.mask_limit != 0 { scratch = 65536; }
                }
            }
        } else if slot.covering && slot.required > 0 && slot.required <= 8 && slot.index_layout.included == 0 {
            var cov_int = slot.key_prefix >= 1 && slot.key_prefix <= 8;
            let positions = gs_vector_pool::items(c.integers);
            for k in slot.required {
                if positions[k] >= 0 { cov_int = false; break; }
            }
            for t in slot.key_prefix {
                if slot.index_layout.keys[t].descriptor.tag != gs_value::BIGINT { cov_int = false; break; }
            }
            slot.all_int = cov_int;
        }
        if status == 0 && !slot.done { status = gs_host::admit(b,owner,gs_memory::QUERY,scratch,slot.transient).status; }
    }
    if status == 0 && node.kind == gs_relational::SCAN && !slot.done {
        status = gs_query_index::enter(pager,slot.tree.db,meter);
        if status == 0 {
            let found = if slot.index_tree.db >= 0 {
                let bound = if slot.index_reverse { slot.interval.upper[..slot.interval.upper_bytes] } else { slot.interval.lower[..slot.interval.lower_bytes] };
                gs_query_index::seek(pager,b,slot.index_tree,bound,slot.index_reverse)
            } else if slot.row_id_probe {
                var probe: u8[32] = [0;32]; table_probe(probe,arguments[0].integer as u64);
                gs_btree::seek(pager,b,slot.tree,probe)
            } else { gs_btree::edge(pager,b,slot.tree,false) };
            gs_query_index::leave(pager,slot.tree.db,meter); slot.position = found.cursor;
            if found.status == gs_btree::NOT_FOUND {
                if slot.row_id_probe { status = gs_catalog::CORRUPT; } else { slot.done = true; }
            }
            else if found.status != 0 { status = found.status; failure = pager_diagnostic(pager,slot.tree.db,status); }
        }
    }
    if status == 0 && node.kind == gs_relational::PROVIDER {
        status = prepare_lanes(plan,source.fields,source,options.batch_rows,slot,c,a,b,meter,context,Poll);
    }
    if status == 0 && node.kind == gs_relational::PROVIDER {
        let id = gs_host::Id { source.registry_id,source.function_id };
        let metadata_bytes = gs_host::align_buffer(gs_vector_pool::items(c.host_bytes));
        let described = gs_host::describe(host,b,id,metadata_bytes,lease(p,i)); status = described.status;
        var integers: i64 = 0; var reals: i64 = 0; var spans: i64 = 0;
        if status == 0 && (described.metadata.kind != gs_host_native::PROVIDER || described.metadata.column_count != slot.columns as u64) { status = MISUSE; }
        if status == 0 { for column in slot.columns {
            let field = gs_host::field(described.metadata,metadata_bytes,column);
            let field_id = plan.ids[source.fields.start + column];
            if field.status != 0 || field_id < 0 || field_id >= plan.fields.len { status = MISUSE; break; }
            if !gs_cast::identical(field.descriptor,plan.fields[field_id].descriptor) || field.nullable != plan.fields[field_id].nullable { status = MISUSE; break; }
            if field.descriptor.tag == gs_value::TEXT || field.descriptor.tag == gs_value::BLOB { spans += options.batch_rows; }
            else if field.descriptor.tag == gs_value::DOUBLE { reals += options.batch_rows; } else { integers += options.batch_rows; }
        } }
        if status == 0 { status = gs_vector_pool::resize_metered(c.integers,a.indices,b,integers,0 as i64,meter,context,Poll); }
        if status == 0 { status = gs_vector_pool::resize_metered(c.reals,a.reals,b,reals,0.0 as f64,meter,context,Poll); }
        if status == 0 { status = gs_vector_pool::resize_metered(c.spans,a.spans,b,spans,gs_batch::Span {},meter,context,Poll); }
        if status == 0 { status = gs_vector_pool::resize_metered(c.vectors,a.vectors,b,slot.columns,gs_batch::Vector {},meter,context,Poll); }
        if status == 0 {
            let begun = gs_host::snapshot_begin(host,b,tracker,id,arguments,gs_vector_pool::items(c.raw)[..arguments.len],
                gs_host::align_buffer(gs_vector_pool::items(c.errors)),gs_host::align_buffer(gs_vector_pool::items(c.cleanup)),
                lease(p,i),slot.policy,slot.snapshot,meter,context,Poll);
            c.report = begun; status = begun.status; failure = diagnostic(begun);
        }
    }
    if status != 0 {
        if failure.status == 0 { failure.status = status; }
        return gs_query_execute::Opened { diagnostic: close(p,b,host,tracker,identity,slot.object,failure) };
    }
    slot.batch_output = source.batch_output && slot.projection >= 0;
    return gs_query_execute::Opened { cursor: slot.object, filtered: slot.predicate >= 0,
        projected: slot.projection, batch_output: slot.batch_output };
}
fn scan_error(status: i32, subcode: u32 = 0) -> gs_query_execute::Pulled {
    return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: status, subcode: subcode } };
}
fn row_limit(bytes: i64, cap: i64) -> gs_query_execute::Pulled {
    return gs_query_execute::Pulled { diagnostic: gs_query_execute::row_limit(bytes,cap) };
}
fn scan_delivered(slot: Slot&, bytes: i64) -> gs_query_execute::Pulled {
    slot.advance = true; slot.pending_bytes = 0;
    return gs_query_execute::Pulled { bytes: bytes, required: bytes, validated: true };
}
// The usual caller already has room. Only a size negotiation must own a copy
// beyond this call, since table and generated-expression values borrow scratch.
fn encode_scan<C,Poll>(slot: Slot&, c: Scratch&, a: Accounting&, b: gs_memory::Broker&,
    values: const gs_value::Value[:], output: u8[:], meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    let size = gs_value::row_size_metered(values,meter,context,Poll);
    if size.status != 0 { return scan_error(size.status); }
    if size.bytes > slot.options.row_bytes { return row_limit(size.bytes,slot.options.row_bytes); }
    let pending = size.bytes > output.len;
    if pending {
        let cached = gs_vector_pool::resize_checked_metered(c.host_bytes,a.bytes,b,size.bytes,0 as u8,meter,context,Poll);
        if cached.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::memory_error(cached) }; }
    }
    let destination = if pending { gs_vector_pool::items(c.host_bytes) } else { output };
    let encoded = gs_value::encode_validated_row_metered(values,destination[..size.bytes],meter,context,Poll);
    if encoded != 0 { return scan_error(encoded); }
    if pending {
        slot.pending_bytes = size.bytes;
        return gs_query_execute::Pulled { required: size.bytes };
    }
    return scan_delivered(slot,size.bytes);
}

fn encode_covering_into<C,Poll>(slot: Slot&, c: Scratch&, a: Accounting&, b: gs_memory::Broker&,
    descriptor: const gs_table_schema::Descriptor&, keys: const gs_value::Value[:], payload: const u8[:],
    directory: gs_value::RowDirectory, selected: gs_value::Value[:],
    output: u8[:], meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    let mapping = gs_vector_pool::items(c.mapping); let positions = gs_vector_pool::items(c.integers);
    for i in slot.required {
        if !gs_work::spend(meter,context,1,Poll) { return scan_error(meter.status); }
        let position = positions[i];
        if position < 0 {
            selected[i] = keys[-1 - position];
        } else {
            let value = gs_value::decode_field_metered(payload,directory,position,descriptor.storage.bindings[mapping[i]].descriptor,
                meter,context,Poll);
            if value.status != 0 { return scan_error(value.status,value.subcode); }
            selected[i] = value.value;
        }
    }
    return encode_scan(slot,c,a,b,selected[..slot.required],output,meter,context,Poll);
}
fn encode_covering_wide<C,Poll>(slot: Slot&, c: Scratch&, a: Accounting&, b: gs_memory::Broker&,
    descriptor: const gs_table_schema::Descriptor&, keys: const gs_value::Value[:], payload: const u8[:],
    directory: gs_value::RowDirectory, output: u8[:], meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    var selected: gs_value::Value[1024] = [gs_value::Value {};1024];
    return encode_covering_into(slot,c,a,b,descriptor,keys,payload,directory,selected,output,meter,context,Poll);
}
fn encode_covering_bigint_fast<C,Poll>(slot: Slot&, c: Scratch&,
    cell: const u8[:], entry: gs_tree_page::Cell, output: u8[:],
    meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled, bool {
    let k = slot.required; let nkeys = slot.key_prefix;
    if !slot.all_int || slot.index_layout.included != 0 || entry.payload_length != 0 ||
       k < 1 || k > 8 || nkeys < 1 || nkeys > 8 { return gs_query_execute::Pulled {},false; }
    let positions = gs_vector_pool::items(c.integers);
    for col in k {
        if positions[col] >= 0 { return gs_query_execute::Pulled {},false; }
        let t = -1 - positions[col];
        if t < 0 || t >= nkeys { return gs_query_execute::Pulled {},false; }
    }
    for t in nkeys {
        if slot.index_layout.keys[t].descriptor.tag != gs_value::BIGINT { return gs_query_execute::Pulled {},false; }
    }
    let key = cell[entry.key_offset..entry.key_offset + entry.key_length];
    var kv: i64[8] = [0;8]; var kp: u8[8] = [0;8];
    var at: i64 = 0;
    for t in nkeys {
        if at >= key.len { return gs_query_execute::Pulled {},false; }
        let desc = slot.index_layout.keys[t].descending;
        let b0 = key[at];
        let marker: u8 = if desc { 255 - b0 } else { b0 };
        if marker == 2 { kp[t] = 0; kv[t] = 0; at += 1; }
        else if marker == 1 && at + 9 <= key.len {
            var raw: u64 = 0;
            if desc { for j in 8 { raw = (raw << 8) | (255 - key[at + 1 + j]) as u64; } }
            else { for j in 8 { raw = (raw << 8) | key[at + 1 + j] as u64; } }
            kv[t] = (raw ^ 0x8000000000000000) as! i64; kp[t] = 1; at += 9;
        } else { return gs_query_execute::Pulled {},false; }
    }
    if nkeys == slot.index_layout.count && at != key.len { return gs_query_execute::Pulled {},false; }
    let bitmap_off = 8 + (k + 1) * 4;
    let values_off = bitmap_off + 1;
    var nonnull: i64 = 0;
    for col in k { if kp[-1 - positions[col]] != 0 { nonnull += 1; } }
    let total = values_off + nonnull * 8;
    if total > output.len || total > slot.options.row_bytes { return gs_query_execute::Pulled {},false; }
    if !gs_work::spend(meter,context,k as u64,Poll) { return scan_error(meter.status),true; }
    gs_page::write_u16(output,0,k as u16); gs_page::write_u16(output,2,0);
    gs_page::write_u32(output,4,(nonnull * 8) as u32);
    var bm: u8 = 0; var off: u32 = 0;
    for col in k {
        gs_page::write_u32(output,8 + col * 4,off);
        let t = -1 - positions[col];
        if kp[t] != 0 {
            gs_page::write_u64(output,values_off + off as i64,kv[t] as! u64);
            off += 8;
        } else { bm |= 1 as u8 << col; }
    }
    gs_page::write_u32(output,8 + k * 4,off);
    output[bitmap_off] = bm;
    gs_work::count(meter.physical.decoded_bytes,entry.key_length as u64);
    return scan_delivered(slot,total),true;
}
fn encode_covering<C,Poll>(slot: Slot&, c: Scratch&, a: Accounting&, b: gs_memory::Broker&,
    descriptor: const gs_table_schema::Descriptor&, cell: const u8[:], entry: gs_tree_page::Cell,
    output: u8[:], meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    let key = cell[entry.key_offset..entry.key_offset + entry.key_length];
    let payload = cell[entry.payload_offset..entry.payload_offset + entry.payload_length];
    var key_space: u8[1024] = [0;1024];
    var keys: gs_value::Value[32] = [gs_value::Value {};32];
    var at: i64 = 0; var used: i64 = 0;
    for i in slot.key_prefix {
        let field = slot.index_layout.keys[i];
        let decoded = gs_key::decode_term_metered(key,at,field.descriptor,field.descending,key_space[used..],meter,context,Poll);
        if decoded.status != 0 { return scan_error(decoded.status,decoded.subcode); }
        keys[i] = decoded.value; at = decoded.next;
        used += decoded.value.bytes.len;
    }
    if slot.key_prefix == slot.index_layout.count && at != key.len { return scan_error(gs_catalog::CORRUPT); }
    var directory = gs_value::RowDirectory {};
    if slot.index_layout.included != 0 {
        directory = gs_value::validate_directory_metered(payload,meter,context,Poll);
        if directory.status != 0 { return scan_error(directory.status); }
        if directory.fields != slot.index_layout.included { return scan_error(gs_catalog::CORRUPT); }
    } else if payload.len != 0 { return scan_error(gs_catalog::CORRUPT); }
    if slot.required <= 16 {
        var selected: gs_value::Value[16] = [gs_value::Value {};16];
        return encode_covering_into(slot,c,a,b,descriptor,keys,payload,directory,selected,output,meter,context,Poll);
    }
    return encode_covering_wide(slot,c,a,b,descriptor,keys,payload,directory,output,meter,context,Poll);
}

fn emit_pending_scan<C,Poll>(slot: Slot&, c: Scratch&, output: u8[:], meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    if slot.pending_bytes > output.len { return gs_query_execute::Pulled { required: slot.pending_bytes }; }
    let cached = gs_vector_pool::items(c.host_bytes);
    let copied = gs_page::copy_bytes_metered(output[..slot.pending_bytes],cached[..slot.pending_bytes],meter,context,Poll);
    if copied != 0 { return scan_error(copied); }
    return scan_delivered(slot,slot.pending_bytes);
}
fn apply_lanes<C,Poll>(plan: const gs_relational::View&, slot: Slot&, c: Scratch&, a: Accounting&,
    b: gs_memory::Broker&, first: i64, lanes: i64, meter: gs_work::Meter&, context: C&) -> gs_query_execute::Diagnostic {
    let header = slot.required + slot.mask_inputs; let base = slot.selection_base;
    let columns = if slot.project_direct { 0 } else { slot.project_fields.count };
    let stride = (lanes + 7) / 8;
    let cells = base + lanes; let workspace = cells + columns * lanes;
    let validity_bytes = columns * stride;
    var words: i64 = 0; var bytes: i64 = 0;
    if slot.predicate >= 0 {
        let size = gs_query_vector::layout(plan.expressions[slot.predicate],lanes);
        words = size.entries - lanes; bytes = size.bitmap_bytes * 2;
    }
    for i in columns {
        if !gs_work::spend(meter,context,1,Poll) { return gs_query_execute::Diagnostic { status: meter.status }; }
        let spec = plan.expressions[gs_vector_pool::items(c.mapping)[header + 3 * i]];
        let size = gs_query_vector::layout(spec,lanes);
        words = max(words,size.entries - lanes); bytes = max(bytes,size.bitmap_bytes * 2);
    }
    var admitted = gs_memory::Result {};
    if c.mapping.len < workspace + words {
        admitted = gs_vector_pool::resize_checked_metered(c.mapping,a.indices,b,workspace + words,0 as i64,meter,context,Poll);
    }
    if admitted.status == 0 && c.payload.len < validity_bytes + bytes {
        admitted = gs_vector_pool::resize_checked_metered(c.payload,a.bytes,b,validity_bytes + bytes,0 as u8,meter,context,Poll);
    }
    if admitted.status != 0 { return gs_query_execute::memory_error(admitted); }
    let mapping = gs_vector_pool::items(c.mapping);
    let vectors = gs_vector_pool::items(c.vectors);
    let masks = gs_vector_pool::items(c.payload);
    let selection = mapping[base..cells];
    let scratch = mapping[workspace..workspace + words];
    let vm_bits = masks[validity_bytes..validity_bytes + bytes];
    var kept = lanes; var fault = gs_error::Code {};
    if slot.predicate >= 0 {
        let spec = plan.expressions[slot.predicate];
        let filtered = gs_query_vector::select_metered(plan,spec,vectors,mapping[slot.required..header],first,lanes,
            selection,scratch,vm_bits,meter,context,Poll);
        if filtered.status != 0 { return gs_query_execute::Diagnostic { status: filtered.status }; }
        kept = filtered.rows; fault = filtered.fault;
    } else {
        for i in lanes {
            if !gs_work::spend(meter,context,1,Poll) { return gs_query_execute::Diagnostic { status: meter.status }; }
            selection[i] = first + i;
        }
    }
    if kept != 0 {
        for i in columns {
            if kept == 0 { break; }
            let at = header + 3 * i; let inputs = mapping[at + 1];
            let spec = plan.expressions[mapping[at]];
            let valid = masks[i * stride..(i + 1) * stride];
            let output = mapping[cells + i * lanes..cells + (i + 1) * lanes];
            var earliest = kept; var field_fault = gs_error::Code {};
            fn save(lane: i64, error: gs_error::Code, cell: gs_query_vector::Cell) {
                if error.status != 0 {
                    if lane < earliest { earliest = lane; field_fault = error; }
                } else {
                    output[lane] = cell.bits; gs_query_vector::mark(valid,lane,cell.present);
                }
            }
            // Projection order does not change row-order failure precedence:
            // later fields run only for rows ahead of the earliest error so far.
            let active = gs_query_vector::Lanes { count: kept, selection: gs_batch::Selection { active: true, indices: selection[..kept] } };
            let status = gs_query_vector::execute_metered(plan,spec,vectors,mapping[inputs..inputs + mapping[at + 2]],
                active,scratch,vm_bits,meter,context,save,Poll);
            if status != 0 { return gs_query_execute::Diagnostic { status: status }; }
            if earliest < kept { kept = earliest; fault = field_fault; }
        }
    }
    slot.kept = kept; slot.keep_at = 0; slot.vector_width = lanes; slot.batch_fault = fault;
    return gs_query_execute::Diagnostic {};
}

struct TableWave {
    mapping: const i64[:], integers: i64[:], reals: f64[:], spans: gs_batch::Span[:],
    defaults: const gs_batch::Span[:], bytes: u8[:], valid: u8[:], overflow_cell: u8[:],
    default_bytes: i64, tail: i64, width: i64, bit_stride: i64,
    rows: i64 = 0, overflow: i64 = 0, logical: i64 = 0, version: u32 = 0, subcode: u32 = 0,
    pred_mask: u64 = 0, dec_bytes: u64 = 0, any_null: bool = false
}
fn load_lane<C,Poll>(wave: TableWave&, descriptor: const gs_table_schema::Descriptor&, version: u32,
    bytes: const u8[:], stored_at: i64, meter: gs_work::Meter&, context: C&) -> gs_error::Code {
    if descriptor.storage.layouts.len == 1 && version == descriptor.storage.layouts[0].version &&
       stored_at < 0 && bytes.len <= gs_value::MAX_ROW_BYTES - gs_value::row_prefix_size(wave.mapping.len) - wave.default_bytes - 8 * wave.mapping.len {
        let physical = descriptor.storage.layouts[0];
        let fields = physical.fields;
        let bitmap = 8 + (fields + 1) * 4;
        let values = bitmap + (fields + 7) / 8;
        if bytes.len >= values && gs_page::read_u16(bytes,0) as i64 == fields && gs_page::read_u16(bytes,2) == 0 &&
           gs_page::read_u32(bytes,4) as i64 == bytes.len - values && gs_page::read_u32(bytes,8) == 0 &&
           (fields % 8 == 0 || bytes[values - 1] >> (fields % 8) == 0) {
            let value_bytes = bytes.len - values;
            var real_column: i64 = 0; var byte_column: i64 = 0; var ok = true; var dec_bytes: u64 = 0;
            let saved_tail = wave.tail;
            for i in wave.mapping.len {
                let col = wave.mapping[i];
                let ftype = descriptor.storage.bindings[col].descriptor;
                let tag = ftype.tag;
                if wave.pred_mask != 0 && (wave.pred_mask & (1 as u64 << i)) == 0 {
                    if gs_expression::bytes_type(tag) { byte_column += 1; }
                    else if tag == gs_value::DOUBLE { real_column += 1; }
                    continue;
                }
                let ord = descriptor.storage.ordinals[physical.start + col];
                if ord < 0 || ord >= fields { ok = false; break; }
                let is_null = bytes[bitmap + ord / 8] & (1 as u8 << (ord % 8)) != 0;
                let start: i64 = gs_page::read_u32(bytes,8 + ord * 4);
                let end: i64 = gs_page::read_u32(bytes,12 + ord * 4);
                if start > end || end > value_bytes || (is_null && start != end) { ok = false; break; }
                if !is_null {
                    if tag == gs_value::BIGINT {
                        if end - start != 8 { ok = false; break; }
                        wave.integers[(i - real_column - byte_column) * wave.width + wave.rows] =
                            gs_page::read_u64(bytes,values + start) as! i64;
                        dec_bytes += 8;
                    } else if tag == gs_value::BOOLEAN {
                        if end - start != 1 || bytes[values + start] > 1 { ok = false; break; }
                        wave.integers[(i - real_column - byte_column) * wave.width + wave.rows] = bytes[values + start] as i64;
                        dec_bytes += 1;
                    } else if gs_expression::bytes_type(tag) {
                        let slice = bytes[values + start..values + end];
                        if tag == gs_value::TEXT {
                            let valid_utf8 = goossql::utf8_validate_metered(slice,meter,context,Poll);
                            if valid_utf8.status != 0 { ok = false; break; }
                        }
                        let dst_end = wave.tail + slice.len;
                        if dst_end > wave.bytes.len { ok = false; break; }
                        wave.bytes[wave.tail..dst_end].move_from(slice);
                        wave.spans[byte_column * wave.width + wave.rows] = gs_batch::Span { offset: wave.tail, length: slice.len };
                        wave.tail = dst_end;
                        dec_bytes += slice.len as u64;
                        byte_column += 1;
                    } else {
                        let decoded = gs_value::decode_scalar_metered(ftype,false,bytes[values + start..values + end],meter,context,Poll);
                        if decoded.status != 0 { ok = false; break; }
                        if tag == gs_value::DOUBLE {
                            wave.reals[real_column * wave.width + wave.rows] = decoded.value.real; real_column += 1;
                        } else {
                            wave.integers[(i - real_column - byte_column) * wave.width + wave.rows] = decoded.value.integer;
                        }
                    }
                } else {
                    if gs_expression::bytes_type(tag) { byte_column += 1; }
                    else if tag == gs_value::DOUBLE { real_column += 1; }
                }
                gs_query_vector::mark(wave.valid,i * wave.bit_stride * 8 + wave.rows,!is_null);
            }
            if ok {
                if wave.pred_mask != 0 { wave.dec_bytes += dec_bytes; }
                else { gs_work::count(meter.physical.decoded_bytes,dec_bytes); }
                wave.rows += 1; return gs_error::Code {};
            }
            wave.tail = saved_tail;
            if wave.pred_mask != 0 { return gs_error::Code { status: gs_catalog::CORRUPT }; }
        } else if wave.pred_mask != 0 { return gs_error::Code { status: gs_catalog::CORRUPT }; }
    } else if wave.pred_mask != 0 { return gs_error::Code { status: gs_catalog::CORRUPT }; }
    let layout_index = gs_table_schema::layout(descriptor,version,meter,context,Poll);
    if layout_index < 0 { return gs_error::Code { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
    let physical = descriptor.storage.layouts[layout_index];
    let layout = gs_row_layout::Layout { version: physical.version, stored_fields: physical.fields,
        bindings: descriptor.storage.bindings, defaults: descriptor.storage.defaults,
        ordinals: descriptor.storage.ordinals[physical.start..physical.start + descriptor.storage.bindings.len] };
    let directory = gs_value::validate_directory_metered(bytes,meter,context,Poll);
    if directory.status != 0 { return gs_error::Code { status: directory.status }; }
    if directory.fields != physical.fields { return gs_error::Code { status: gs_catalog::CORRUPT }; }
    var real_column: i64 = 0; var byte_column: i64 = 0;
    // Only a near-maximum overflow row can exceed the canonical row limit
    // after adding synthesized defaults and the projection's directory.
    let prefix = gs_value::row_prefix_size(wave.mapping.len);
    let measure = bytes.len > gs_value::MAX_ROW_BYTES - prefix - wave.default_bytes - 8 * wave.mapping.len;
    var size = prefix;
    for i in wave.mapping.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_error::Code { status: meter.status }; }
        let located = gs_row_layout::field_metered(layout,bytes,directory,wave.mapping[i],meter,context,Poll);
        let decoded = located.result;
        if decoded.status != 0 { return gs_error::Code { status: decoded.status, subcode: decoded.subcode }; }
        let scalar = decoded.value; let tag = scalar.descriptor.tag;
        if measure { size += gs_value::payload_size(scalar); }
        if gs_expression::bytes_type(tag) {
            if !scalar.is_null {
                let at = byte_column * wave.width + wave.rows;
                if located.offset < 0 { wave.spans[at] = wave.defaults[byte_column]; }
                else if stored_at >= 0 {
                    wave.spans[at] = gs_batch::Span { offset: stored_at + located.offset, length: scalar.bytes.len };
                } else {
                    let end = wave.tail + scalar.bytes.len;
                    let copied = gs_catalog::copy_metered(wave.bytes[wave.tail..end],scalar.bytes,meter,context,Poll);
                    if copied != 0 { return gs_error::Code { status: copied }; }
                    wave.spans[at] = gs_batch::Span { offset: wave.tail, length: scalar.bytes.len };
                    wave.tail = end;
                }
            }
            byte_column += 1;
        } else if tag == gs_value::DOUBLE {
            wave.reals[real_column * wave.width + wave.rows] = scalar.real; real_column += 1;
        } else { wave.integers[(i - real_column - byte_column) * wave.width + wave.rows] = scalar.integer; }
        gs_query_vector::mark(wave.valid,i * wave.bit_stride * 8 + wave.rows,!scalar.is_null);
    }
    if size > gs_value::MAX_ROW_BYTES { return gs_error::Code { status: LIMIT }; }
    wave.rows += 1; return gs_error::Code {};
}
// Fill one typed window within a single authenticated table leaf. A bad row
// encountered while filling is not allowed to overtake an already loaded
// prefix. Resume at that row after draining the prefix. Overflow is fetched
// only when its row is at the head of demand, outside the borrowed leaf.
fn table_window<C,Poll>(plan: const gs_relational::View&, descriptor: const gs_table_schema::Descriptor&, slot: Slot&,
    c: Scratch&, a: Accounting&, b: gs_memory::Broker&, pager: gs_pager::Store&,
    width: i64, meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    let bit_stride = (width + 7) / 8;
    for &vector in gs_vector_pool::items(c.vectors) { vector = gs_batch::Vector {}; }
    let need_int = (slot.required - slot.real_columns - slot.byte_columns) * width;
    let need_real = slot.real_columns * width;
    let need_span = slot.byte_columns * (width + 1);
    let need_valid = slot.required * bit_stride;
    var allocation = gs_memory::Result {};
    if c.integers.len < need_int { allocation = gs_vector_pool::resize_checked_metered(c.integers,a.indices,b,need_int,0 as i64,meter,context,Poll); }
    if allocation.status == 0 && c.reals.len < need_real { allocation = gs_vector_pool::resize_checked_metered(c.reals,a.reals,b,need_real,0.0 as f64,meter,context,Poll); }
    if allocation.status == 0 && c.spans.len < need_span { allocation = gs_vector_pool::resize_checked_metered(c.spans,a.spans,b,need_span,gs_batch::Span {},meter,context,Poll); }
    if allocation.status == 0 && c.arena.len < need_valid { allocation = gs_vector_pool::resize_checked_metered(c.arena,a.bytes,b,need_valid,0 as u8,meter,context,Poll); }
    if allocation.status == 0 && c.vectors.len < slot.required { allocation = gs_vector_pool::resize_checked_metered(c.vectors,a.vectors,b,slot.required,gs_batch::Vector {},meter,context,Poll); }
    if allocation.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::memory_error(allocation) }; }
    var status: i32 = 0;
    let mapping = gs_vector_pool::items(c.mapping)[..slot.required];
    let spans = gs_vector_pool::items(c.spans);
    if slot.byte_columns != 0 && c.host_bytes.len == 0 {
        allocation = gs_vector_pool::resize_checked_metered(c.host_bytes,a.bytes,b,slot.default_bytes + gs_page::PAGE_BYTES,0 as u8,meter,context,Poll);
        if allocation.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::memory_error(allocation) }; }
        if slot.default_bytes != 0 {
            let owned = gs_vector_pool::items(c.host_bytes);
            var at: i64 = 0; var ordinal: i64 = 0;
            for column in mapping {
                if !gs_work::spend(meter,context,1,Poll) { return scan_error(meter.status); }
                let fallback = descriptor.storage.defaults[column];
                if !gs_expression::bytes_type(fallback.descriptor.tag) { continue; }
                let end = at + fallback.bytes.len;
                status = gs_catalog::copy_metered(owned[at..end],fallback.bytes,meter,context,Poll);
                if status != 0 { return scan_error(status); }
                spans[ordinal] = gs_batch::Span { offset: at, length: fallback.bytes.len };
                at = end; ordinal += 1;
            }
        }
    }
    let validity = gs_vector_pool::items(c.arena)[..need_valid]; let integers = gs_vector_pool::items(c.integers); let reals = gs_vector_pool::items(c.reals);
    var vrem = need_valid as u64;
    while vrem > 0 {
        let vc = if vrem > 1024 { 1024 as u64 } else { vrem };
        if !gs_work::spend(meter,context,vc,Poll) { return scan_error(meter.status); }
        vrem -= vc;
    }
    for &byte in validity { byte = 0; }
    let db = slot.tree.db; let d .= pager.databases[db];
    var pred_mask: u64 = 0;
    if slot.predicate >= 0 && slot.single_layout && slot.required <= 64 && slot.mask_inputs > 0 && slot.mask_inputs < slot.required {
        let m_all = gs_vector_pool::items(c.mapping);
        for k in slot.mask_inputs {
            let ci = m_all[slot.required + k];
            if ci >= 0 && ci < slot.required { pred_mask |= 1 as u64 << ci; }
        }
        let full_mask = if slot.required == 64 { ~0 as u64 } else { (1 as u64 << slot.required) - 1 };
        if pred_mask == 0 || pred_mask == full_mask { pred_mask = 0; }
    }
    var overflow: u8[32 + gs_tree_page::MAX_INLINE_BYTES] = [0;32 + gs_tree_page::MAX_INLINE_BYTES];
    fn inspect(w: TableWave&, bytes: const u8[:], h: gs_page::Header, start: i64) -> i32 {
        let limit = min(w.width,h.item_count as i64 - start);
        for i in limit {
            let span = gs_tree_page::slot_at(bytes,start + i);
            let cell = bytes[span.offset..span.offset + span.length];
            let entry = gs_tree_page::decode_cell(cell,h);
            if entry.status != 0 { return if w.rows == 0 { entry.status } else { 0 }; }
            if entry.logical_length != entry.payload_length {
                if w.rows == 0 {
                    w.overflow_cell[..cell.len].move_from(cell);
                    w.overflow = cell.len; w.logical = entry.logical_length; w.version = entry.layout_version;
                }
                break;
            }
            let result = load_lane(w,descriptor,entry.layout_version,
                cell[entry.payload_offset..entry.payload_offset + entry.payload_length],-1,d.work,context,Poll);
            if result.status != 0 {
                if d.work.status == 0 && w.rows != 0 { break; }
                w.subcode = result.subcode; return result.status;
            }
        }
        let charged = if w.rows > 0 { w.rows as u64 } else { 1 as u64 };
        if !gs_work::spend(d.work,context,charged,Poll) { return d.work.status; }
        return 0;
    }
    if pred_mask != 0 {
        let pspec = plan.expressions[slot.predicate];
        let psize = gs_query_vector::layout(pspec,width);
        let pwords = psize.entries - width; let pbytes = psize.bitmap_bytes * 2;
        let pheader = slot.required + slot.mask_inputs; let pbase = slot.selection_base;
        let pcells = pbase + width;
        let pcols = if slot.project_direct { 0 } else { slot.project_fields.count };
        let pws = pcells + pcols * width;
        let pvbytes = pcols * bit_stride;
        var padm = gs_memory::Result {};
        if c.mapping.len < pws + pwords {
            padm = gs_vector_pool::resize_checked_metered(c.mapping,a.indices,b,pws + pwords,0 as i64,meter,context,Poll);
        }
        if padm.status == 0 && c.payload.len < pvbytes + pbytes {
            padm = gs_vector_pool::resize_checked_metered(c.payload,a.bytes,b,pvbytes + pbytes,0 as u8,meter,context,Poll);
        }
        if padm.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::memory_error(padm) }; }
        let pm = gs_vector_pool::items(c.mapping);
        let pmasks = gs_vector_pool::items(c.payload);
        let pvecs = gs_vector_pool::items(c.vectors);
        let powned = gs_vector_pool::items(c.host_bytes);
        var single_pred_col: i64 = -1;
        var single_pred_int_base: i64 = 0;
        if slot.required <= 8 && slot.mask_inputs == 1 {
            let ci = pm[slot.required];
            if ci >= 0 && ci < slot.required && pred_mask == (1 as u64 << ci) &&
               slot.col_ordinals[ci] >= 0 && slot.col_tags[ci] == gs_value::BIGINT {
                single_pred_col = ci;
                var non_int: i64 = 0;
                for k in ci {
                    let tg = slot.col_tags[k];
                    if gs_expression::bytes_type(tg) || tg == gs_value::DOUBLE { non_int += 1; }
                }
                single_pred_int_base = (ci - non_int) * width;
            }
        }
        let sp_fields = slot.single_fields as i64;
        let sp_version = slot.single_version;
        let sp_bitmap = 8 + (sp_fields + 1) * 4;
        let sp_values = sp_bitmap + (sp_fields + 7) / 8;
        let sp_ord = if single_pred_col >= 0 { slot.col_ordinals[single_pred_col] as i64 } else { 0 };
        let sp_null_off = sp_bitmap + sp_ord / 8;
        let sp_null_bit = 1 as u8 << (sp_ord % 8);
        let sp_off_at = 8 + sp_ord * 4;
        let sp_vbase = if single_pred_col >= 0 { single_pred_col * bit_stride } else { 0 };
        fn inspect_pred1(w: TableWave&, bytes: const u8[:], h: gs_page::Header, start: i64) -> i32 {
            let limit = min(w.width,h.item_count as i64 - start);
            for i in limit {
                let span = gs_tree_page::slot_at(bytes,start + i);
                let cell = bytes[span.offset..span.offset + span.length];
                let entry = gs_tree_page::decode_cell(cell,h);
                if entry.status != 0 { return if w.rows == 0 { entry.status } else { 0 }; }
                if entry.logical_length != entry.payload_length || entry.layout_version != sp_version {
                    if w.rows == 0 {
                        w.overflow_cell[..cell.len].move_from(cell);
                        w.overflow = cell.len; w.logical = entry.logical_length; w.version = entry.layout_version;
                    }
                    break;
                }
                let base = entry.payload_offset; let plen = entry.payload_length;
                if plen < sp_values || gs_page::read_u16(cell,base) as i64 != sp_fields ||
                   gs_page::read_u16(cell,base + 2) != 0 ||
                   gs_page::read_u32(cell,base + 4) as i64 != plen - sp_values ||
                   gs_page::read_u32(cell,base + 8) != 0 {
                    if w.rows == 0 { return gs_catalog::CORRUPT; }
                    break;
                }
                let is_null = cell[base + sp_null_off] & sp_null_bit != 0;
                let s0: i64 = gs_page::read_u32(cell,base + sp_off_at);
                let e0: i64 = gs_page::read_u32(cell,base + sp_off_at + 4);
                if s0 > e0 || e0 > plen - sp_values || (is_null && s0 != e0) || (!is_null && e0 - s0 != 8) {
                    if w.rows == 0 { return gs_catalog::CORRUPT; }
                    break;
                }
                if !is_null {
                    w.integers[single_pred_int_base + w.rows] = gs_page::read_u64(cell,base + sp_values + s0) as! i64;
                    w.valid[sp_vbase + w.rows / 8] |= 1 as u8 << (w.rows % 8);
                    w.dec_bytes += 8;
                } else {
                    w.any_null = true;
                }
                w.rows += 1;
            }
            let charged = if w.rows > 0 { w.rows as u64 } else { 1 as u64 };
            if !gs_work::spend(d.work,context,charged,Poll) { return d.work.status; }
            return 0;
        }
        var fast_rval: i64[2048] = [0;2048];
        var fast_rpres: u8[2048] = [0;2048];
        var fast_checked = false;
        var fast_ok = false;
        let entered1 = gs_query_index::enter(pager,db,meter);
        if entered1 != 0 { return scan_error(entered1); }
        loop {
            if single_pred_col >= 0 {
                for k in bit_stride { validity[sp_vbase + k] = 0; }
            } else {
                for &byte in validity { byte = 0; }
            }
            var pwave = TableWave { mapping: pm[..slot.required], integers: integers, reals: reals,
                spans: spans[slot.byte_columns..], defaults: spans[..slot.byte_columns], bytes: powned,
                valid: validity, overflow_cell: overflow, width: width, bit_stride: bit_stride,
                default_bytes: slot.default_bytes, tail: slot.default_bytes, pred_mask: pred_mask };
            let pfound = if single_pred_col >= 0 {
                gs_btree::cursor_visit(pager,b,slot.tree,slot.position,if slot.advance { 1 } else { 0 },slot.leaf,pwave,inspect_pred1)
            } else {
                gs_btree::cursor_visit(pager,b,slot.tree,slot.position,if slot.advance { 1 } else { 0 },slot.leaf,pwave,inspect)
            };
            if pfound.status == gs_btree::NOT_FOUND {
                gs_query_index::leave(pager,db,meter);
                slot.done = true; return gs_query_execute::Pulled { done: true };
            }
            if pfound.status != 0 || pwave.overflow != 0 || pwave.rows == 0 { break; }
            let pbm = (pwave.rows + 7) / 8;
            if single_pred_col >= 0 {
                let bits = validity[sp_vbase..sp_vbase + pbm];
                if pwave.rows % 8 != 0 { bits[pbm - 1] &= (1 as u8 << (pwave.rows % 8)) - 1; }
                pvecs[single_pred_col] = gs_batch::Vector { descriptor: gs_value::Type {}, rows: pwave.rows, validity: bits,
                    integers: integers[single_pred_int_base..single_pred_int_base + pwave.rows] };
            } else {
                var rc: i64 = 0; var bc: i64 = 0;
                for i in slot.required {
                    let ft = descriptor.storage.bindings[pwave.mapping[i]].descriptor;
                    let bits = validity[i * bit_stride..i * bit_stride + pbm];
                    if pwave.rows % 8 != 0 { bits[pbm - 1] &= (1 as u8 << (pwave.rows % 8)) - 1; }
                    if gs_expression::bytes_type(ft.tag) {
                        let st = slot.byte_columns + bc * width; bc += 1;
                        pvecs[i] = gs_batch::Vector { descriptor: ft, rows: pwave.rows, validity: bits,
                            spans: spans[st..st + pwave.rows], bytes: powned[..pwave.tail] };
                    } else if ft.tag == gs_value::DOUBLE {
                        let st = rc * width; rc += 1;
                        pvecs[i] = gs_batch::Vector { descriptor: ft, rows: pwave.rows, validity: bits, reals: reals[st..st + pwave.rows] };
                    } else {
                        let st = (i - rc - bc) * width;
                        pvecs[i] = gs_batch::Vector { descriptor: ft, rows: pwave.rows, validity: bits, integers: integers[st..st + pwave.rows] };
                    }
                }
            }
            if !fast_checked {
                fast_checked = true;
                fast_ok = pspec.descriptor.tag == gs_value::BOOLEAN &&
                    gs_query_vector::can_select_fast_int(plan,pspec,pvecs,pm[slot.required..pheader],0,pwave.rows);
            }
            let filtered = if fast_ok && pwave.rows <= 128 {
                gs_query_vector::select_fast_int_buf(plan,pspec,pvecs,pm[slot.required..pheader],0,pwave.rows,
                    pm[pbase..pbase + pwave.rows],fast_rval,fast_rpres,d.work,context,single_pred_col >= 0 && !pwave.any_null,Poll)
            } else {
                gs_query_vector::select_metered(plan,pspec,pvecs,pm[slot.required..pheader],0,pwave.rows,
                    pm[pbase..pbase + pwave.rows],pm[pws..pws + pwords],pmasks[pvbytes..pvbytes + pbytes],d.work,context,Poll)
            };
            if filtered.status != 0 {
                gs_query_index::leave(pager,db,meter);
                return scan_error(filtered.status);
            }
            if filtered.rows == 0 && filtered.fault.status == 0 {
                gs_work::count(d.work.physical.rows_scanned,pwave.rows as u64);
                gs_work::count(d.work.physical.decoded_bytes,pwave.dec_bytes);
                slot.position = pfound.cursor; slot.position.position += pwave.rows - 1; slot.advance = true;
                continue;
            }
            break;
        }
        gs_query_index::leave(pager,db,meter);
        for &byte in validity { byte = 0; }
    }
    let entered = gs_query_index::enter(pager,db,meter);
    if entered != 0 { return scan_error(entered); }
    let mapping2 = gs_vector_pool::items(c.mapping)[..slot.required];
    var wave = TableWave { mapping: mapping2, integers: integers, reals: reals,
        spans: spans[slot.byte_columns..], defaults: spans[..slot.byte_columns], bytes: gs_vector_pool::items(c.host_bytes),
        valid: validity, overflow_cell: overflow, width: width, bit_stride: bit_stride,
        default_bytes: slot.default_bytes, tail: slot.default_bytes };
    let found = gs_btree::cursor_visit(pager,b,slot.tree,slot.position,if slot.advance { 1 } else { 0 },slot.leaf,wave,inspect);
    gs_query_index::leave(pager,db,meter);
    if found.status == gs_btree::NOT_FOUND { slot.done = true; return gs_query_execute::Pulled { done: true }; }
    if found.status != 0 {
        var error = pager_diagnostic(pager,db,found.status); error.subcode = wave.subcode;
        return gs_query_execute::Pulled { diagnostic: error };
    }
    if wave.overflow != 0 {
        gs_work::count(meter.physical.rows_scanned);
        let owned = if slot.byte_columns == 0 { c.payload } else { c.host_bytes };
        let start = slot.default_bytes;
        // Only the historical prefix can survive an overflow resize. The
        // earlier inline bytes are already consumed or were never published.
        wave.bytes = overflow[..0];
        if start + wave.logical > gs_vector_pool::capacity(owned) { gs_vector_pool::truncate(owned,start); }
        allocation = gs_vector_pool::resize_checked_metered(owned,a.bytes,b,start + wave.logical,0 as u8,meter,context,Poll);
        if allocation.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::memory_error(allocation) }; }
        let payload = gs_vector_pool::items(owned)[start..start + wave.logical];
        status = gs_query_index::enter(pager,db,meter);
        if status != 0 { return scan_error(status); }
        let length, read = gs_btree::read_row(pager,b,slot.tree,overflow[..wave.overflow],payload);
        gs_query_index::leave(pager,db,meter);
        if read != 0 { return gs_query_execute::Pulled { diagnostic: pager_diagnostic(pager,db,read) }; }
        let loaded = load_lane(wave,descriptor,wave.version,payload[..length],start,meter,context,Poll);
        if loaded.status != 0 { return scan_error(loaded.status,loaded.subcode); }
    } else { gs_work::count(meter.physical.rows_scanned,wave.rows as u64); }
    let vectors = gs_vector_pool::items(c.vectors);
    let bitmap = (wave.rows + 7) / 8;
    var real_column: i64 = 0; var byte_column: i64 = 0;
    let owned = gs_vector_pool::items(c.host_bytes);
    let bytes_end = if wave.overflow != 0 && slot.byte_columns != 0 { slot.default_bytes + wave.logical } else { wave.tail };
    for i in slot.required {
        if !gs_work::spend(meter,context,1,Poll) { return scan_error(meter.status); }
        let bits = validity[i * bit_stride..i * bit_stride + bitmap];
        if wave.rows % 8 != 0 { bits[bitmap - 1] &= (1 as u8 << (wave.rows % 8)) - 1; }
        let field_type = descriptor.storage.bindings[wave.mapping[i]].descriptor;
        if gs_expression::bytes_type(field_type.tag) {
            let start = slot.byte_columns + byte_column * width; byte_column += 1;
            vectors[i] = gs_batch::Vector { descriptor: field_type, rows: wave.rows, validity: bits,
                spans: spans[start..start + wave.rows], bytes: owned[..bytes_end] };
        } else if field_type.tag == gs_value::DOUBLE {
            let start = real_column * width; real_column += 1;
            vectors[i] = gs_batch::Vector { descriptor: field_type, rows: wave.rows, validity: bits, reals: reals[start..start + wave.rows] };
        } else {
            let start = (i - real_column - byte_column) * width;
            vectors[i] = gs_batch::Vector { descriptor: field_type, rows: wave.rows, validity: bits, integers: integers[start..start + wave.rows] };
        }
    }
    slot.position = found.cursor; slot.position.position += wave.rows - 1; slot.advance = true;
    return gs_query_execute::Pulled { diagnostic: apply_lanes(plan,slot,c,a,b,0,wave.rows,meter,context,Poll) };
}

struct ProjectionView {
    words: const i64[:], valid: const u8[:], fields: const gs_relational::Field[:], ids: const i64[:],
    selection: const i64[:], direct: const i64[:], width: i64, stride: i64, input: gs_query_vector::Inputs
}
struct ProjectedRow { wave: ProjectionView, position: i64 }
fn projection_view(plan: const gs_relational::View&, slot: const Slot&, scratch: Scratch&) -> ProjectionView {
    let mapping = gs_vector_pool::items(scratch.mapping);
    let fields = slot.project_fields; let width = slot.vector_width; let stride = (width + 7) / 8;
    let at = slot.selection_base + width;
    let computed = if slot.project_direct { 0 } else { fields.count };
    let direct = if slot.project_direct { fields.count } else { 0 };
    return ProjectionView { words: mapping[at..at + computed * width], valid: gs_vector_pool::items(scratch.payload)[..computed * stride],
        fields: plan.fields, ids: plan.ids[fields.start..fields.start + fields.count],
        selection: mapping[slot.selection_base..slot.selection_base + slot.kept],
        direct: mapping[slot.selection_base - direct..slot.selection_base], width: width, stride: stride,
        input: gs_query_vector::Inputs { columns: gs_vector_pool::items(scratch.vectors), constants: plan.constants, bytes: plan.bytes } };
}
fn projected_value(row: ProjectedRow, index: i64) -> gs_value::ValueResult {
    let wave = row.wave;
    let lane = wave.selection[row.position];
    if wave.direct.len != 0 { return gs_batch::at(wave.input.columns[wave.direct[index]],lane); }
    let cell = gs_query_vector::Cell { bits: wave.words[index * wave.width + row.position],
        present: gs_batch::present(wave.valid,index * wave.stride * 8 + row.position) };
    return gs_query_vector::value(wave.input,lane,wave.fields[wave.ids[index]].descriptor,cell);
}
fn visit_projection<Take>(p: Pool&, b: gs_memory::Broker&, plan: const gs_relational::View&,
    identity: gs_query_execute::Identity, batch: gs_query_execute::SourceBatch) -> i32 {
    let i = locate(p,b,identity,batch.cursor); if i < 0 { return MISUSE; }
    let slot .= p.slots[i];
    if !slot.batch_output || batch.first < 0 || batch.rows < 1 || batch.first >= slot.keep_at ||
       batch.rows != slot.keep_at - batch.first { return MISUSE; }
    Take(projection_view(plan,slot,p.contexts[i])); return 0;
}
fn pack_batch_row<R,Value,C,Poll>(count: i64, row: R, cap: i64, output: u8[:],
    meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    let size = gs_value::row_size_source_metered(count,row,meter,context,Poll,Value);
    if size.status != 0 { return scan_error(size.status); }
    if size.bytes > cap { return row_limit(size.bytes,cap); }
    if size.bytes > output.len { return gs_query_execute::Pulled { required: size.bytes }; }
    let encoded = gs_value::encode_validated_source_metered(count,row,output[..size.bytes],meter,context,Poll,Value);
    return if encoded != 0 { scan_error(encoded) } else { gs_query_execute::Pulled { bytes: size.bytes, required: size.bytes } };
}
fn emit_batch_row<C,Poll>(plan: const gs_relational::View&, slot: Slot&, c: Scratch&, output: u8[:],
    demand: gs_query_execute::Demand, meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    if slot.keep_at == slot.kept && slot.batch_fault.status != 0 {
        return scan_error(slot.batch_fault.status,slot.batch_fault.subcode);
    }
    if slot.batch_output {
        let count = min((slot.kept - slot.keep_at) as u64,demand.rows) as i64;
        if demand.discard != 0 {
            let wave = projection_view(plan,slot,c);
            // Skipped rows still run their expressions and obey the SQL row
            // limit. They do not need canonical buffers or Arrow conversion.
            for i in min(count as u64,demand.discard) {
                let row = ProjectedRow { wave: wave, position: slot.keep_at + i as i64 };
                let size = gs_value::row_size_source_metered(wave.ids.len,row,meter,context,Poll,projected_value);
                if size.status != 0 { return scan_error(size.status); }
                if size.bytes > slot.options.row_bytes { return row_limit(size.bytes,slot.options.row_bytes); }
            }
        }
        let batch = gs_query_execute::SourceBatch { cursor: slot.object, first: slot.keep_at, rows: count };
        slot.keep_at += count;
        return gs_query_execute::Pulled { batch: batch };
    }
    let mapping = gs_vector_pool::items(c.mapping);
    let position = if slot.mask_limit == 0 { slot.batch_position } else { mapping[slot.selection_base + slot.keep_at] };
    var result = gs_query_execute::Pulled {};
    if slot.projection >= 0 {
        let row = ProjectedRow { wave: projection_view(plan,slot,c), position: slot.keep_at };
        result = pack_batch_row(row.wave.ids.len,row,slot.options.row_bytes,output,meter,context,projected_value,Poll);
    } else {
        let row = BatchRow { vectors: gs_vector_pool::items(c.vectors), mapping: mapping[..slot.required],
            position: position, projected: slot.kind == gs_relational::SCAN };
        result = pack_batch_row(slot.required,row,slot.options.row_bytes,output,meter,context,batch_value,Poll);
    }
    if result.bytes == 0 { return result; }
    if slot.kind == gs_relational::SCAN { result.validated = true; }
    if slot.mask_limit == 0 { slot.batch_position += 1; gs_work::count(meter.physical.rows_scanned); }
    else { slot.keep_at += 1; }
    return result;
}
fn decode_wide_scan<C,Poll>(slot: Slot&, c: Scratch&, a: Accounting&, b: gs_memory::Broker&,
    programs: gs_schema_program::Pool&, descriptor: const gs_table_schema::Descriptor&,
    layout: const gs_row_layout::Layout&, payload: const u8[:], output: u8[:],
    json: gs_json::Budget?, clock: const gs_builtin::StatementClock&,
    meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    var values: gs_value::Value[1024] = [gs_value::Value {};1024];
    var selected: gs_value::Value[1024] = [gs_value::Value {};1024];
    var registers: gs_value::Value[..] = [..slot.registers]; var defined: bool[..] = [..slot.registers];
    for register in slot.registers {
        if !gs_work::spend(meter,context,1,Poll) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
        registers.push(gs_value::Value {}); defined.push(false);
    }
    let needed = gs_vector_pool::items(c.defined);
    let checked = gs_row_layout::decode_metered(layout,payload,values[..slot.columns],meter,context,needed,Poll);
    if checked.status != 0 { return gs_query_execute::Pulled {
        diagnostic: gs_query_execute::Diagnostic { status: checked.status, subcode: checked.subcode } }; }
    let arena = gs_vector_pool::items(c.arena); var used: i64 = 0;
    for ordered in descriptor.storage.order {
        if !gs_work::spend(meter,context,1,Poll) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
        let target = descriptor.storage.targets[ordered];
        if !needed[target.column] { continue; }
        let generated = gs_generated_row::evaluate_metered(programs,b,descriptor.storage.targets[ordered..ordered + 1],SINGLE_TARGET_ORDER,
            values[..slot.columns],registers[..],defined[..],
            arena[used..],json,clock,meter,context,Poll);
        if generated.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: generated.status, subcode: generated.subcode } }; }
        used += generated.bytes_used;
    }
    let mapping = gs_vector_pool::items(c.mapping);
    for column in slot.required {
        if !gs_work::spend(meter,context,1,Poll) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
        selected[column] = values[mapping[column]];
    }
    return encode_scan(slot,c,a,b,selected[..slot.required],output,meter,context,Poll);
}
fn decode_narrow_scan<C,Poll>(slot: Slot&, c: Scratch&, a: Accounting&, b: gs_memory::Broker&,
    layout: const gs_row_layout::Layout&, payload: const u8[:], output: u8[:],
    meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    var values: gs_value::Value[16] = [gs_value::Value {};16];
    var selected: gs_value::Value[16] = [gs_value::Value {};16];
    let needed = gs_vector_pool::items(c.defined);
    let checked = gs_row_layout::decode_metered(layout,payload,values[..slot.columns],meter,context,needed,Poll);
    if checked.status != 0 { return gs_query_execute::Pulled {
        diagnostic: gs_query_execute::Diagnostic { status: checked.status, subcode: checked.subcode } }; }
    let mapping = gs_vector_pool::items(c.mapping);
    for column in slot.required {
        if !gs_work::spend(meter,context,1,Poll) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
        selected[column] = values[mapping[column]];
    }
    return encode_scan(slot,c,a,b,selected[..slot.required],output,meter,context,Poll);
}
fn decode_scan_payload<C,Poll>(slot: Slot&, c: Scratch&, a: Accounting&, b: gs_memory::Broker&,
    programs: gs_schema_program::Pool&, descriptor: const gs_table_schema::Descriptor&,
    layout_version: u32, row_payload: const u8[:], output: u8[:],
    json: gs_json::Budget?, clock: const gs_builtin::StatementClock&,
    meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    let layout_index = gs_table_schema::layout(descriptor,layout_version,meter,context,Poll);
    if layout_index < 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } } }; }
    let physical = descriptor.storage.layouts[layout_index];
    let layout = gs_row_layout::Layout { version: physical.version, stored_fields: physical.fields,
        bindings: descriptor.storage.bindings, defaults: descriptor.storage.defaults,
        ordinals: descriptor.storage.ordinals[physical.start..physical.start + slot.columns] };
    if slot.columns <= 16 && slot.required <= 16 && slot.registers == 0 && descriptor.storage.order.len == 0 {
        return decode_narrow_scan(slot,c,a,b,layout,row_payload,output,meter,context,Poll);
    }
    return decode_wide_scan(slot,c,a,b,programs,descriptor,layout,row_payload,output,json,clock,meter,context,Poll);
}
struct CountWave { limit: i64 = 0, count: i64 = 0 }
fn count_leaf_batch<C,Poll>(slot: Slot&, pager: gs_pager::Store&, b: gs_memory::Broker&,
    limit: i64, meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    let db = slot.tree.db; let d .= pager.databases[db];
    let entered = gs_query_index::enter(pager,db,meter);
    if entered != 0 { return scan_error(entered); }
    let fields = slot.single_fields as i64;
    let bitmap = 8 + (fields + 1) * 4;
    let values = bitmap + (fields + 7) / 8;
    let version = slot.single_version;
    var wave = CountWave { limit: limit };
    fn inspect(w: CountWave&, bytes: const u8[:], h: gs_page::Header, start: i64) -> i32 {
        let avail = min(min(w.limit,1024 as i64),h.item_count as i64 - start);
        for i in avail {
            let span = gs_tree_page::slot_at(bytes,start + i);
            let cell = bytes[span.offset..span.offset + span.length];
            let entry = gs_tree_page::decode_cell(cell,h);
            if entry.status != 0 || entry.logical_length != entry.payload_length ||
               entry.first_overflow != gs_page::NULL_PAGE || entry.layout_version != version ||
               entry.payload_length < values { break; }
            let base = entry.payload_offset;
            if gs_page::read_u16(cell,base) as i64 != fields || gs_page::read_u16(cell,base + 2) != 0 ||
               gs_page::read_u32(cell,base + 4) as i64 != entry.payload_length - values ||
               gs_page::read_u32(cell,base + 8) != 0 { break; }
            w.count += 1;
        }
        if w.count > 0 && !gs_work::spend(d.work,context,w.count as u64,Poll) { return d.work.status; }
        return 0;
    }
    let found = gs_btree::cursor_visit(pager,b,slot.tree,slot.position,if slot.advance { 1 } else { 0 },slot.leaf,wave,inspect);
    gs_query_index::leave(pager,db,meter);
    if found.status == gs_btree::NOT_FOUND { slot.done = true; return gs_query_execute::Pulled { done: true }; }
    if found.status != 0 { return gs_query_execute::Pulled { diagnostic: pager_diagnostic(pager,db,found.status) }; }
    if wave.count > 0 {
        gs_work::count(meter.physical.rows_scanned,wave.count as u64);
        slot.position = found.cursor; slot.position.position += wave.count - 1; slot.advance = true;
        return gs_query_execute::Pulled { validated: true, empty_count: wave.count as u64 };
    }
    return gs_query_execute::Pulled {};
}
struct ColumnarWave { output: u8[:], stride: i64 = 0, rows: i64 = 0, decoded: u64 = 0 }
fn columnar_leaf_batch<C,Poll>(slot: Slot&, c: Scratch&, descriptor: const gs_table_schema::Descriptor&,
    pager: gs_pager::Store&, b: gs_memory::Broker&, output: u8[:], stride: i64,
    meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    let db = slot.tree.db; let d .= pager.databases[db];
    let entered = gs_query_index::enter(pager,db,meter);
    if entered != 0 { return scan_error(entered); }
    let k = slot.required;
    let fields = slot.single_fields as i64;
    let bitmap = 8 + (fields + 1) * 4;
    let values = bitmap + (fields + 7) / 8;
    let version = slot.single_version;
    let null_base = k * stride * 8;
    let mapping = gs_vector_pool::items(c.mapping);
    var wave = ColumnarWave { output: output, stride: stride };
    fn inspect(w: ColumnarWave&, bytes: const u8[:], h: gs_page::Header, start: i64) -> i32 {
        let avail = min(w.stride,h.item_count as i64 - start);
        for i in avail {
            let span = gs_tree_page::slot_at(bytes,start + i);
            let cell = bytes[span.offset..span.offset + span.length];
            let entry = gs_tree_page::decode_cell(cell,h);
            if entry.status != 0 || entry.logical_length != entry.payload_length ||
               entry.first_overflow != gs_page::NULL_PAGE || entry.layout_version != version ||
               entry.payload_length < values { break; }
            let base = entry.payload_offset; let plen = entry.payload_length;
            let value_bytes = plen - values;
            if gs_page::read_u16(cell,base) as i64 != fields || gs_page::read_u16(cell,base + 2) != 0 ||
               gs_page::read_u32(cell,base + 4) as i64 != value_bytes || gs_page::read_u32(cell,base + 8) != 0 ||
               (fields % 8 != 0 && cell[base + values - 1] >> (fields % 8) != 0) { break; }
            var ok = true; var dec: u64 = 0;
            for col in k {
                let ord = slot.col_ordinals[col] as i64;
                let is_null = cell[base + bitmap + ord / 8] & (1 as u8 << (ord % 8)) != 0;
                let off: i64 = gs_page::read_u32(cell,base + 8 + ord * 4);
                let end: i64 = gs_page::read_u32(cell,base + 12 + ord * 4);
                if off > end || end > value_bytes || (is_null && off != end) { ok = false; break; }
                let dst = (col * w.stride + w.rows) * 8;
                if is_null {
                    gs_page::write_u64(w.output,dst,0);
                    w.output[null_base + col * w.stride + w.rows] = 0;
                } else {
                    let tag = slot.col_tags[col];
                    if tag == gs_value::BIGINT {
                        if end - off != 8 { ok = false; break; }
                        gs_page::write_u64(w.output,dst,gs_page::read_u64(cell,base + values + off));
                        w.output[null_base + col * w.stride + w.rows] = 1;
                        dec += 8;
                    } else if tag == gs_value::BOOLEAN {
                        if end - off != 1 || cell[base + values + off] > 1 { ok = false; break; }
                        gs_page::write_u64(w.output,dst,cell[base + values + off] as u64);
                        w.output[null_base + col * w.stride + w.rows] = 1;
                        dec += 1;
                    } else {
                        let ftype = descriptor.storage.bindings[mapping[col]].descriptor;
                        let decoded = gs_value::decode_scalar_metered(ftype,false,
                            cell[base + values + off..base + values + end],d.work,context,Poll);
                        if decoded.status != 0 { ok = false; break; }
                        gs_page::write_u64(w.output,dst,decoded.value.integer as! u64);
                        w.output[null_base + col * w.stride + w.rows] = 1;
                    }
                }
            }
            if !ok { break; }
            w.rows += 1; w.decoded += dec;
        }
        if w.rows > 0 && !gs_work::spend(d.work,context,w.rows as u64,Poll) { return d.work.status; }
        return 0;
    }
    let found = gs_btree::cursor_visit(pager,b,slot.tree,slot.position,if slot.advance { 1 } else { 0 },slot.leaf,wave,inspect);
    gs_query_index::leave(pager,db,meter);
    if found.status == gs_btree::NOT_FOUND { slot.done = true; return gs_query_execute::Pulled { done: true }; }
    if found.status != 0 { return gs_query_execute::Pulled { diagnostic: pager_diagnostic(pager,db,found.status) }; }
    if wave.rows > 0 {
        gs_work::count(meter.physical.rows_scanned,wave.rows as u64);
        gs_work::count(meter.physical.decoded_bytes,wave.decoded);
        slot.position = found.cursor; slot.position.position += wave.rows - 1; slot.advance = true;
        return gs_query_execute::Pulled { validated: true, batch_rows: wave.rows, batch_cols: k, batch_stride: stride };
    }
    return gs_query_execute::Pulled {};
}
struct CoveringWave { output: u8[:], stride: i64 = 0, rows: i64 = 0, decoded: u64 = 0, hit_bound: bool = false }
fn covering_columnar_leaf_batch<C,Poll>(slot: Slot&, c: Scratch&,
    pager: gs_pager::Store&, b: gs_memory::Broker&, output: u8[:], stride: i64,
    meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    let k = slot.required; let nkeys = slot.key_prefix;
    if k < 1 || k > 8 || nkeys < 1 || nkeys > 8 || slot.index_layout.included != 0 {
        return gs_query_execute::Pulled {};
    }
    let positions = gs_vector_pool::items(c.integers);
    var col_term: i64[8] = [0;8];
    for col in k {
        if positions[col] >= 0 { return gs_query_execute::Pulled {}; }
        let t = -1 - positions[col];
        if t < 0 || t >= nkeys { return gs_query_execute::Pulled {}; }
        col_term[col] = t;
    }
    var term_desc: bool[8] = [false;8];
    for t in nkeys {
        if slot.index_layout.keys[t].descriptor.tag != gs_value::BIGINT { return gs_query_execute::Pulled {}; }
        term_desc[t] = slot.index_layout.keys[t].descending;
    }
    let db = slot.index_tree.db; let d .= pager.databases[db];
    let entered = gs_query_index::enter(pager,db,meter);
    if entered != 0 { return scan_error(entered); }
    let null_base = k * stride * 8;
    let upper = slot.interval.upper[..slot.interval.upper_bytes];
    let full_key = nkeys == slot.index_layout.count;
    var wave = CoveringWave { output: output, stride: stride };
    fn inspect_cov(w: CoveringWave&, bytes: const u8[:], h: gs_page::Header, start: i64) -> i32 {
        let avail = min(w.stride,h.item_count as i64 - start);
        var kv: i64[8] = [0;8]; var kp: u8[8] = [0;8];
        for i in avail {
            let span = gs_tree_page::slot_at(bytes,start + i);
            let cell = bytes[span.offset..span.offset + span.length];
            let entry = gs_tree_page::decode_cell(cell,h);
            if entry.status != 0 || entry.payload_length != 0 { break; }
            let key = cell[entry.key_offset..entry.key_offset + entry.key_length];
            if upper.len != 0 {
                let cmp = gs_key::compare_metered(key,upper,d.work);
                if cmp >= 0 { w.hit_bound = true; break; }
            }
            var at: i64 = 0; var ok = true;
            for t in nkeys {
                if at >= key.len { ok = false; break; }
                let desc = term_desc[t];
                let b0 = key[at];
                let marker: u8 = if desc { 255 - b0 } else { b0 };
                if marker == 2 {
                    kp[t] = 0; kv[t] = 0; at += 1;
                } else if marker == 1 && at + 9 <= key.len {
                    var raw: u64 = 0;
                    if desc {
                        for j in 8 { raw = (raw << 8) | (255 - key[at + 1 + j]) as u64; }
                    } else {
                        for j in 8 { raw = (raw << 8) | key[at + 1 + j] as u64; }
                    }
                    kv[t] = (raw ^ 0x8000000000000000) as! i64;
                    kp[t] = 1; at += 9;
                } else { ok = false; break; }
            }
            if !ok || (full_key && at != key.len) { break; }
            for col in k {
                let t = col_term[col];
                gs_page::write_u64(w.output,(col * w.stride + w.rows) * 8,kv[t] as! u64);
                w.output[null_base + col * w.stride + w.rows] = kp[t];
            }
            w.rows += 1; w.decoded += entry.key_length as u64;
        }
        if w.rows > 0 && !gs_work::spend(d.work,context,w.rows as u64,Poll) { return d.work.status; }
        return 0;
    }
    let found = gs_btree::cursor_visit(pager,b,slot.index_tree,slot.position,if slot.advance { 1 } else { 0 },slot.leaf,wave,inspect_cov);
    gs_query_index::leave(pager,db,meter);
    if found.status == gs_btree::NOT_FOUND { slot.done = true; return gs_query_execute::Pulled { done: true }; }
    if found.status != 0 { return gs_query_execute::Pulled { diagnostic: pager_diagnostic(pager,db,found.status) }; }
    if wave.rows > 0 {
        gs_work::count(meter.physical.rows_scanned,wave.rows as u64);
        gs_work::count(meter.physical.decoded_bytes,wave.decoded);
        slot.position = found.cursor; slot.position.position += wave.rows - 1; slot.advance = true;
        if wave.hit_bound { slot.done = true; }
        return gs_query_execute::Pulled { validated: true, batch_rows: wave.rows, batch_cols: k, batch_stride: stride };
    }
    if wave.hit_bound { slot.done = true; return gs_query_execute::Pulled { done: true }; }
    return gs_query_execute::Pulled {};
}
fn next<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, pager: gs_pager::Store&,
    host: gs_host::Registry&, tracker: gs_native_budget::Tracker&, programs: gs_schema_program::Pool&,
    schemas: const gs_table_schema::Descriptor[:], schema_epoch: u64, plan: const gs_relational::View&, identity: gs_query_execute::Identity,
    object: u64, output: u8[:], json: gs_json::Budget?, clock: const gs_builtin::StatementClock&,
    meter: gs_work::Meter&, context: C&, demand: gs_query_execute::Demand) -> gs_query_execute::Pulled {
    let i = locate(p,b,identity,object);
    if i < 0 || demand.rows == 0 || demand.discard > demand.rows { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: MISUSE } }; }
    let slot .= p.slots[i]; let c .= p.contexts[i];
    if slot.epoch != schema_epoch || slot.host_epoch != host.epoch { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: MISUSE } }; }
    if !gs_work::poll(meter,context,Poll) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
    if slot.kind == gs_relational::SCAN {
        if slot.schema < 0 || slot.schema >= schemas.len { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: MISUSE } }; }
        let descriptor .= schemas[slot.schema];
        if !descriptor.ready || descriptor.epoch != schema_epoch || !gs_memory::same(descriptor.owner,slot.owner) ||
           !gs_pager::valid(pager,slot.tree.db) || !gs_memory::same(pager.databases[slot.tree.db].owner,slot.owner) ||
           descriptor.view_generation != pager.databases[slot.tree.db].view_generation ||
           (!slot.done && slot.position.epoch != pager.databases[slot.tree.db].view_generation) {
            return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: MISUSE } }; }
        if slot.advance && slot.row_id_probe { slot.done = true; }
        if slot.done { return gs_query_execute::Pulled { done: true }; }
        if slot.mask_limit != 0 {
            while slot.keep_at == slot.kept && slot.batch_fault.status == 0 {
                let filled = table_window(plan,descriptor,slot,c,a,b,pager,min(slot.mask_limit as u64,demand.rows) as i64,meter,context,Poll);
                if filled.diagnostic.status != 0 || filled.done { return filled; }
            }
            return emit_batch_row(plan,slot,c,output,demand,meter,context,Poll);
        }
        if slot.pending_bytes == 0 {
            if slot.required == 0 && slot.single_layout && !slot.has_generated && slot.index_tree.db < 0 &&
               !slot.row_id_probe && demand.rows > 1 && slot.options.row_bytes == gs_value::MAX_ROW_BYTES {
                let counted = count_leaf_batch(slot,pager,b,min(demand.rows,65536 as u64) as i64,meter,context,Poll);
                if counted.diagnostic.status != 0 || counted.done || counted.empty_count != 0 { return counted; }
            }
            if demand.columnar && slot.all_int && slot.single_layout && !slot.has_generated &&
               slot.index_tree.db < 0 && !slot.row_id_probe && slot.options.row_bytes == gs_value::MAX_ROW_BYTES {
                let max_stride = min(min(128 as i64,demand.rows as i64),output.len / (slot.required * 9));
                if max_stride >= 1 {
                    let batched = columnar_leaf_batch(slot,c,descriptor,pager,b,output,max_stride,meter,context,Poll);
                    if batched.diagnostic.status != 0 || batched.done || batched.batch_rows != 0 { return batched; }
                }
            }
            if demand.columnar && slot.all_int && !slot.has_generated && slot.index_tree.db >= 0 &&
               slot.covering && !slot.row_id_only && !slot.index_reverse && slot.index_layout.included == 0 &&
               slot.options.row_bytes == gs_value::MAX_ROW_BYTES {
                let max_stride = min(min(128 as i64,demand.rows as i64),output.len / (slot.required * 9));
                if max_stride >= 1 {
                    let batched = covering_columnar_leaf_batch(slot,c,pager,b,output,max_stride,meter,context,Poll);
                    if batched.diagnostic.status != 0 || batched.done || batched.batch_rows != 0 { return batched; }
                }
            }
            let entered = gs_query_index::enter(pager,slot.tree.db,meter);
            if entered != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: entered } }; }
            var cell_stack: u8[2048] = [0;2048];
            let cell = if !slot.has_generated && slot.mask_limit == 0 && c.arena.len >= 2048 {
                gs_vector_pool::items(c.arena)[..2048]
            } else { cell_stack[..] };
            let tree = if slot.index_tree.db >= 0 { slot.index_tree } else { slot.tree };
            let delta = if !slot.advance { 0 } else if slot.index_reverse { -1 } else { 1 };
            var current = gs_btree::cursor_read(pager,b,tree,slot.position,cell,delta,true,slot.leaf);
            gs_query_index::leave(pager,slot.tree.db,meter);
            if slot.advance && current.status == gs_btree::NOT_FOUND {
                slot.done = true; return gs_query_execute::Pulled { done: true };
            }
            if current.status == 0 { slot.position = current.cursor; slot.advance = false; }
            if current.status == 0 && slot.index_tree.db >= 0 {
                let entry_header = gs_btree::probe_header(slot.index_tree);
                let entry = gs_tree_page::decode_cell(cell[..current.length],entry_header);
                if entry.status == 0 && !gs_work::spend(meter,context,entry.key_length as u64,Poll) {
                    return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
                if entry.status != 0 { current.status = entry.status; }
                else {
                    let bound = if slot.index_reverse { slot.interval.lower[..slot.interval.lower_bytes] } else { slot.interval.upper[..slot.interval.upper_bytes] };
                    if bound.len != 0 {
                        let comparison = gs_key::compare_metered(cell[entry.key_offset..entry.key_offset + entry.key_length],bound,meter);
                        if meter.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
                        slot.done = if slot.index_reverse { comparison < 0 } else { comparison >= 0 };
                    }
                    if !slot.done {
                        if slot.covering || slot.row_id_only {
                            gs_work::count(meter.physical.rows_scanned);
                            if slot.row_id_only {
                                let id = [gs_value::Value { is_null: false, integer: entry.row_id as i64 }];
                                return encode_scan(slot,c,a,b,id,output,meter,context,Poll);
                            }
                            let fast_cov, fast_ok = encode_covering_bigint_fast(slot,c,cell[..current.length],entry,output,meter,context,Poll);
                            if fast_ok { return fast_cov; }
                            return encode_covering(slot,c,a,b,descriptor,cell[..current.length],entry,output,meter,context,Poll);
                        }
                        let admitted = gs_query_index::enter(pager,slot.tree.db,meter);
                        if admitted != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: admitted } }; }
                        var got_table = false;
                        if slot.table_pos_valid &&
                           ((!slot.index_reverse && entry.row_id == slot.last_table_row_id + 1) ||
                            (slot.index_reverse && entry.row_id + 1 == slot.last_table_row_id)) {
                            let tdelta: i64 = if slot.index_reverse { -1 } else { 1 };
                            let next_t = gs_btree::cursor_read(pager,b,slot.tree,slot.table_pos,cell,tdelta,true,slot.table_leaf);
                            if next_t.status == 0 {
                                let th = gs_btree::probe_header(slot.tree);
                                let tdec = gs_tree_page::decode_cell(cell[..next_t.length],th);
                                if tdec.status == 0 && tdec.row_id == entry.row_id {
                                    current = next_t;
                                    slot.table_pos = next_t.cursor;
                                    slot.last_table_row_id = entry.row_id;
                                    got_table = true;
                                }
                            }
                        }
                        if !got_table {
                            var probe: u8[32] = [0;32]; table_probe(probe,entry.row_id);
                            current = gs_btree::lookup(pager,b,slot.tree,probe,cell);
                            if current.status == 0 {
                                slot.table_pos = current.cursor;
                                slot.table_pos_valid = true;
                                slot.last_table_row_id = entry.row_id;
                            } else { slot.table_pos_valid = false; }
                        }
                        gs_query_index::leave(pager,slot.tree.db,meter);
                        if current.status == gs_btree::NOT_FOUND { current.status = gs_catalog::CORRUPT; }
                    }
                }
            }
            if current.status != 0 { return gs_query_execute::Pulled { diagnostic: pager_diagnostic(pager,slot.tree.db,current.status) }; }
            if slot.done { return gs_query_execute::Pulled { done: true }; }
            let encoded_cell = cell[..current.length];
            let header = gs_btree::probe_header(slot.tree); let decoded = gs_tree_page::decode_cell(encoded_cell,header);
            if decoded.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: decoded.status } }; }
            if decoded.logical_length > slot.options.row_bytes { return row_limit(decoded.logical_length,slot.options.row_bytes); }
            // Inline rows already live in encoded_cell; skip c.payload resize/copy.
            if decoded.logical_length == decoded.payload_length {
                if decoded.first_overflow != gs_page::NULL_PAGE {
                    return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: gs_catalog::CORRUPT } };
                }
                if decoded.payload_length > 0 && !gs_work::spend(meter,context,decoded.payload_length as u64,Poll) {
                    return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } };
                }
                if slot.all_int && slot.single_layout && !slot.has_generated && decoded.layout_version == slot.single_version &&
                   slot.required >= 1 && slot.required <= 8 && slot.options.row_bytes == gs_value::MAX_ROW_BYTES {
                    let k = slot.required; let fields = slot.single_fields as i64;
                    let s_bm = 8 + (fields + 1) * 4; let s_vals = s_bm + (fields + 7) / 8;
                    let pbytes = encoded_cell[decoded.payload_offset..decoded.payload_offset + decoded.payload_length];
                    let plen = pbytes.len;
                    if plen >= s_vals && gs_page::read_u16(pbytes,0) as i64 == fields && gs_page::read_u16(pbytes,2) == 0 &&
                       gs_page::read_u32(pbytes,4) as i64 == plen - s_vals && gs_page::read_u32(pbytes,8) == 0 {
                        var ok = true; var rv: i64[8] = [0;8]; var rp: u8[8] = [0;8]; var nonnull: i64 = 0;
                        let vlen = plen - s_vals;
                        for col in k {
                            let ord = slot.col_ordinals[col] as i64;
                            if ord < 0 || slot.col_tags[col] != gs_value::BIGINT { ok = false; break; }
                            let is_null = pbytes[s_bm + ord / 8] & (1 as u8 << (ord % 8)) != 0;
                            let o0: i64 = gs_page::read_u32(pbytes,8 + ord * 4);
                            let o1: i64 = gs_page::read_u32(pbytes,12 + ord * 4);
                            if o0 > o1 || o1 > vlen || (is_null && o0 != o1) || (!is_null && o1 - o0 != 8) { ok = false; break; }
                            if !is_null { rv[col] = gs_page::read_u64(pbytes,s_vals + o0) as! i64; rp[col] = 1; nonnull += 1; }
                        }
                        let d_bm = 8 + (k + 1) * 4; let d_vals = d_bm + 1; let total = d_vals + nonnull * 8;
                        if ok && total <= output.len {
                            gs_page::write_u16(output,0,k as u16); gs_page::write_u16(output,2,0);
                            gs_page::write_u32(output,4,(nonnull * 8) as u32);
                            var bm: u8 = 0; var off: u32 = 0;
                            for col in k {
                                gs_page::write_u32(output,8 + col * 4,off);
                                if rp[col] != 0 { gs_page::write_u64(output,d_vals + off as i64,rv[col] as! u64); off += 8; }
                                else { bm |= 1 as u8 << col; }
                            }
                            gs_page::write_u32(output,8 + k * 4,off); output[d_bm] = bm;
                            gs_work::count(meter.physical.decoded_bytes,(nonnull * 8) as u64);
                            return scan_delivered(slot,total);
                        }
                    }
                }
                return decode_scan_payload(slot,c,a,b,programs,descriptor,decoded.layout_version,
                    encoded_cell[decoded.payload_offset..decoded.payload_offset + decoded.payload_length],output,json,clock,meter,context,Poll);
            }
            let ready = gs_vector_pool::resize_checked_metered(c.payload,a.bytes,b,decoded.logical_length,0 as u8,meter,context,Poll);
            if ready.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::memory_error(ready) }; }
            let payload = gs_vector_pool::items(c.payload);
            let admitted = gs_query_index::enter(pager,slot.tree.db,meter);
            if admitted != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: admitted } }; }
            let length, read = gs_btree::read_row(pager,b,slot.tree,encoded_cell,payload);
            gs_query_index::leave(pager,slot.tree.db,meter);
            if read != 0 { return gs_query_execute::Pulled { diagnostic: pager_diagnostic(pager,slot.tree.db,read) }; }
            return decode_scan_payload(slot,c,a,b,programs,descriptor,decoded.layout_version,
                payload[..length],output,json,clock,meter,context,Poll);
        }
        return emit_pending_scan(slot,c,output,meter,context,Poll);
    } else if slot.kind == gs_relational::PROVIDER {
        if slot.done { return gs_query_execute::Pulled { done: true }; }
        while slot.keep_at == slot.kept && slot.batch_fault.status == 0 {
            if slot.batch_position == slot.batch_rows {
                // Discard all borrows before snapshot_next overwrites copied bytes.
                for &vector in gs_vector_pool::items(c.vectors) { vector = gs_batch::Vector {}; }
                let pulled = gs_host::snapshot_next(host,b,tracker,slot.snapshot,slot.options.batch_rows as u64,slot.options.batch_bytes as u64,
                    gs_host::align_buffer(gs_vector_pool::items(c.host_bytes)),gs_vector_pool::items(c.vectors),
                    gs_vector_pool::items(c.integers),gs_vector_pool::items(c.reals),gs_vector_pool::items(c.spans),
                    gs_host::align_buffer(gs_vector_pool::items(c.errors)),gs_host::align_buffer(gs_vector_pool::items(c.cleanup)),
                    lease(p,i),slot.policy,meter,context,Poll);
                c.report = pulled.result;
                if pulled.result.status == gs_host::DONE { slot.done = true; return gs_query_execute::Pulled { done: true }; }
                if pulled.result.status != gs_host::ROW { return gs_query_execute::Pulled { diagnostic: diagnostic(pulled.result) }; }
                if pulled.batch.rows < 1 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: MISUSE } }; }
                slot.batch_rows = pulled.batch.rows; slot.batch_position = 0;
            }
            if slot.mask_limit == 0 { break; }
            let lanes = min(min(slot.batch_rows - slot.batch_position,slot.mask_limit) as u64,demand.rows) as i64;
            let filtered = apply_lanes(plan,slot,c,a,b,slot.batch_position,lanes,meter,context,Poll);
            if filtered.status != 0 { return gs_query_execute::Pulled { diagnostic: filtered }; }
            slot.batch_position += lanes;
            gs_work::count(meter.physical.rows_scanned,lanes as u64);
        }
    } else { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: MISUSE } }; }
    return emit_batch_row(plan,slot,c,output,demand,meter,context,Poll);
}
fn call<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, host: gs_host::Registry&,
    owner: gs_memory::Handle, identity: gs_query_execute::Identity, function_epoch: u64, registry_id: u64, function_id: u64,
    arguments: const gs_value::Value[:], descriptor: gs_value::Type, arena: u8[:], options: Options,
    policy: gs_host_native::Policy, meter: gs_work::Meter&, context: C&) -> gs_expression::InputResult {
    if !valid_options(options) || function_epoch != host.epoch || arguments.len > options.scalar_arguments || !gs_value::valid_type(descriptor) {
        return gs_expression::InputResult { status: MISUSE };
    }
    if !gs_work::poll(meter,context,Poll) { return gs_expression::InputResult { status: meter.status }; }
    let i, allocated = allocate(p,a,b,owner,identity); if allocated != 0 { return gs_expression::InputResult { status: allocated }; }
    let c .= p.contexts[i]; p.slots[i].options = options;
    var status = buffers_metered(p,a,b,i,arguments.len,meter,context,Poll); var result = gs_expression::InputResult {};
    if status == 0 {
        var bounded = policy;
        if bounded.max_result_bytes > options.batch_bytes as u64 { bounded.max_result_bytes = options.batch_bytes as u64; }
        if bounded.max_error_bytes > options.error_bytes as u64 { bounded.max_error_bytes = options.error_bytes as u64; }
        let invoked = gs_host::invoke(host,b,gs_host::Id { registry_id,function_id },arguments,gs_vector_pool::items(c.raw)[..arguments.len],
            gs_host::align_buffer(gs_vector_pool::items(c.host_bytes)),lease(p,i),bounded,meter,context,Poll);
        c.report = invoked; status = invoked.status;
        if status == 0 && !gs_cast::identical(invoked.value.descriptor,descriptor) { status = gs_host::TYPE; }
        if status == 0 {
            let variable = !invoked.value.is_null && (descriptor.tag == gs_value::TEXT || descriptor.tag == gs_value::BLOB);
            let bytes = if variable { invoked.value.bytes.len } else { 0 };
            if bytes > arena.len { status = LIMIT; }
            else {
                for byte in bytes {
                    if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
                    arena[byte] = invoked.value.bytes[byte];
                }
                if status == 0 {
                    // Construct the owned carrier directly. Copying the host
                    // Value first would retain its scratch origin even after
                    // replacing bytes, widening the executor's owner root.
                    result.value = gs_value::Value { descriptor: descriptor, is_null: invoked.value.is_null,
                        integer: invoked.value.integer, real: invoked.value.real, bytes: arena[..bytes] };
                    result.bytes_used = bytes;
                }
            }
        }
    }
    let released = release_slot(p,b,i); if status == 0 { status = released; }
    result.status = status; if status != 0 { result.value = gs_value::Value {}; result.bytes_used = 0; }
    return result;
}
fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity { return MISUSE; }
    for slot in p.slots { if slot.active { return gs_memory::BUSY; } }
    for &c in p.contexts {
        c.report = gs_host::Result {};
        discard_report(c.host_bytes); discard_report(c.errors); discard_report(c.cleanup);
    }
    var status: i32 = 0;
    if p.defined_registry.identity != 0 && !p.defined_registry.closed { status = gs_vector_pool::retire(p.defined_registry,a.defined,b); if status != 0 { return status; } }
    if p.indices_registry.identity != 0 && !p.indices_registry.closed { status = gs_vector_pool::retire(p.indices_registry,a.indices,b); if status != 0 { return status; } }
    if p.reals_registry.identity != 0 && !p.reals_registry.closed { status = gs_vector_pool::retire(p.reals_registry,a.reals,b); if status != 0 { return status; } }
    if p.spans_registry.identity != 0 && !p.spans_registry.closed { status = gs_vector_pool::retire(p.spans_registry,a.spans,b); if status != 0 { return status; } }
    if p.raw_registry.identity != 0 && !p.raw_registry.closed { status = gs_vector_pool::retire(p.raw_registry,a.raw,b); if status != 0 { return status; } }
    if p.vectors_registry.identity != 0 && !p.vectors_registry.closed { status = gs_vector_pool::retire(p.vectors_registry,a.vectors,b); if status != 0 { return status; } }
    if p.bytes_registry.identity != 0 && !p.bytes_registry.closed { status = gs_vector_pool::retire(p.bytes_registry,a.bytes,b); if status != 0 { return status; } }
    a.slots.retired = true; p.closed = true; return 0;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    var status: i32 = 0;
    if a.defined.identity != 0 && !a.defined.closed { status = gs_vector_pool::finish_after_scope(a.defined,b); if status != 0 { return status; } }
    if a.indices.identity != 0 && !a.indices.closed { status = gs_vector_pool::finish_after_scope(a.indices,b); if status != 0 { return status; } }
    if a.reals.identity != 0 && !a.reals.closed { status = gs_vector_pool::finish_after_scope(a.reals,b); if status != 0 { return status; } }
    if a.spans.identity != 0 && !a.spans.closed { status = gs_vector_pool::finish_after_scope(a.spans,b); if status != 0 { return status; } }
    if a.raw.identity != 0 && !a.raw.closed { status = gs_vector_pool::finish_after_scope(a.raw,b); if status != 0 { return status; } }
    if a.vectors.identity != 0 && !a.vectors.closed { status = gs_vector_pool::finish_after_scope(a.vectors,b); if status != 0 { return status; } }
    if a.bytes.identity != 0 && !a.bytes.closed { status = gs_vector_pool::finish_after_scope(a.bytes,b); if status != 0 { return status; } }
    return gs_vector_pool::finish_after_scope(a.slots,b);
}
