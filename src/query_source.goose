import .query_execute;
import .table_schema;
import .query_index;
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
struct ProviderRow { vectors: const gs_batch::Vector[:], mapping: const i64[:], position: i64 }
fn provider_value(row: ProviderRow, index: i64) -> gs_value::ValueResult {
    if index < 0 || index >= row.mapping.len { return gs_value::ValueResult { status: MISUSE }; }
    let column = row.mapping[index];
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
    snapshot: gs_host::Snapshot = gs_host::Snapshot {},
    done: bool = false, advance: bool = false, pending: bool = false,
    columns: i64 = 0, required: i64 = 0, registers: i64 = 0,
    batch_rows: i64 = 0, batch_position: i64 = 0,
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
fn resize_metered<T,C,Poll>(v: gs_vector_pool::Vector<T>, a: gs_vector_pool::Receipts&, b: gs_memory::Broker&,
    count: i64, value: T, meter: gs_work::Meter&, context: C&) -> i32 {
    let status = gs_vector_pool::reserve_metered(v,a,b,count,meter,context,Poll); if status != 0 { return status; }
    while v.len < count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        gs_vector_pool::push_reserved(v,value);
    }
    return 0;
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
        p.contexts.push(Scratch { defined: defined, mapping: mapping, integers: integers, reals: reals, spans: spans, raw: raw, vectors: vectors, payload: payload, arena: arena, host_bytes: host_bytes, errors: errors, cleanup: cleanup });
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
    slot.done = false; slot.advance = false; slot.pending = false; slot.columns = 0; slot.required = 0;
    slot.registers = 0; slot.batch_rows = 0; slot.batch_position = 0;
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
    var status = resize_metered(c.errors,a.bytes,b,options.error_bytes * 2 + 16,0 as u8,meter,context,Poll);
    if status == 0 { status = resize_metered(c.cleanup,a.bytes,b,options.error_bytes + 16,0 as u8,meter,context,Poll); }
    if status == 0 { status = resize_metered(c.host_bytes,a.bytes,b,options.batch_bytes + options.error_bytes + 32,0 as u8,meter,context,Poll); }
    if status == 0 { status = resize_metered(c.raw,a.raw,b,arguments,gs_ffi::Value {},meter,context,Poll); }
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
    if !gs_work::poll(meter,context,Poll) { return gs_query_execute::Opened { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
    let i, allocated = allocate(p,a,b,owner,identity);
    if allocated != 0 { return gs_query_execute::Opened { diagnostic: gs_query_execute::Diagnostic { status: allocated } }; }
    let slot .= p.slots[i]; let c .= p.contexts[i];
    slot.node = node_id; slot.kind = node.kind; slot.epoch = schema_epoch; slot.host_epoch = host.epoch;
    slot.options = options; slot.policy = policy;
    if slot.policy.max_result_bytes > options.batch_bytes as u64 { slot.policy.max_result_bytes = options.batch_bytes as u64; }
    if slot.policy.max_error_bytes > options.error_bytes as u64 { slot.policy.max_error_bytes = options.error_bytes as u64; }
    slot.required = node.required.count;
    var status: i32 = 0; var failure = gs_query_execute::Diagnostic {};
    if node.kind == gs_relational::SCAN {
        for s in schemas.len {
            if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
            if schemas[s].object == source.object_id { slot.schema = s; break; }
        }
        if status == 0 && (slot.schema < 0 || (source.index_id == 0 && arguments.len != 0)) { status = MISUSE; }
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
                        gs_page::read_u64(table,0) != source.object_id { status = MISUSE; }
                    else {
                        slot.index_tree = gs_btree::Tree { db: descriptor.db, root: gs_page::read_u64(root,0),
                            owner: source.index_id, kind: gs_page::TREE_INDEX };
                        slot.interval = gs_query_index::interval(gs_catalog::data(bytes,metadata,112),source,arguments,meter,context,Poll);
                        status = slot.interval.status; slot.done = slot.interval.empty;
                    }
                }
            }
        }
    } else { slot.columns = source.fields.count; }
    if status == 0 && (slot.columns < 0 || slot.columns > 1024 || slot.required < 0 || slot.required > slot.columns) { status = MISUSE; }
    if status == 0 { status = resize_metered(c.mapping,a.indices,b,slot.required,-1 as i64,meter,context,Poll); }
    if status == 0 && node.kind == gs_relational::SCAN {
        status = resize_metered(c.defined,a.defined,b,slot.columns,false,meter,context,Poll);
    }
    if status == 0 && node.kind == gs_relational::PROVIDER { status = buffers_metered(p,a,b,i,arguments.len,meter,context,Poll); }
    if status == 0 {
        let mapping = gs_vector_pool::items(c.mapping);
        for output in slot.required {
            if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
            let field_id = plan.ids[node.required.start + output];
            if field_id < 0 || field_id >= plan.fields.len { status = MISUSE; break; }
            let field = plan.fields[field_id]; var column: i64 = -1;
            if node.kind == gs_relational::SCAN {
                let descriptor .= schemas[slot.schema];
                if field.object_id != source.object_id { status = MISUSE; break; }
                column = gs_schema_compile::find_binding_metered(descriptor.storage.bindings,0,source.object_id,field.column_id,meter,context,Poll);
                if column >= 0 && (descriptor.storage.columns[column].dropped ||
                    !gs_cast::identical(field.descriptor,descriptor.storage.bindings[column].descriptor)) { column = -1; }
            } else {
                for source_column in source.fields.count {
                    if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
                    let source_id = plan.ids[source.fields.start + source_column];
                    if source_id < 0 || source_id >= plan.fields.len { status = MISUSE; break; }
                    if field_id == source_id || (field.operand >= 0 && field.operand == plan.fields[source_id].operand) {
                        if gs_cast::identical(field.descriptor,plan.fields[source_id].descriptor) { column = source_column; } break;
                    }
                }
            }
            if meter.status != 0 { status = meter.status; }
            if status != 0 { break; } if column < 0 { status = MISUSE; break; } mapping[output] = column;
        }
    }
    if status == 0 && node.kind == gs_relational::SCAN {
        let needed = gs_vector_pool::items(c.defined);
        status = generation_metered(programs,b,schemas[slot.schema],gs_vector_pool::items(c.mapping),needed,meter,context,Poll);
        var any: bool = false;
        for target in schemas[slot.schema].storage.targets { if needed[target.column] { any = true; break; } }
        if status == 0 && any { status = resize_metered(c.arena,a.bytes,b,options.expression_bytes,0 as u8,meter,context,Poll); }
        // VM Value arrays cannot persist references into a distinct immutable
        // schema-program/catalog root. Admit exact invocation-local typed
        // scratch before construction; only canonical owned bytes escape Next.
        if status == 0 {
            let admitted = gs_host::admit(b,owner,gs_memory::QUERY,262144 + slot.registers as u64 * 128,slot.transient);
            status = admitted.status;
        }
    }
    if status == 0 && node.kind == gs_relational::SCAN && !slot.done {
        status = gs_query_index::enter(pager,slot.tree.db,meter);
        if status == 0 {
            let found = if slot.index_tree.db >= 0 {
                gs_query_index::seek(pager,b,slot.index_tree,slot.interval.lower[..slot.interval.lower_bytes])
            } else { gs_btree::edge(pager,b,slot.tree,false) };
            gs_query_index::leave(pager,slot.tree.db,meter); slot.position = found.cursor;
            if found.status == gs_btree::NOT_FOUND { slot.done = true; }
            else if found.status != 0 { status = found.status; failure = pager_diagnostic(pager,slot.tree.db,status); }
        }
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
        if status == 0 { status = resize_metered(c.integers,a.indices,b,integers,0 as i64,meter,context,Poll); }
        if status == 0 { status = resize_metered(c.reals,a.reals,b,reals,0.0 as f64,meter,context,Poll); }
        if status == 0 { status = resize_metered(c.spans,a.spans,b,spans,gs_batch::Span {},meter,context,Poll); }
        if status == 0 { status = resize_metered(c.vectors,a.vectors,b,slot.columns,gs_batch::Vector {},meter,context,Poll); }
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
    return gs_query_execute::Opened { cursor: slot.object };
}
fn next<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, pager: gs_pager::Store&,
    host: gs_host::Registry&, tracker: gs_native_budget::Tracker&, programs: gs_schema_program::Pool&,
    schemas: const gs_table_schema::Descriptor[:], schema_epoch: u64, identity: gs_query_execute::Identity,
    object: u64, output: u8[:], json: gs_json::JsonWorkspace&, clock: const gs_builtin::StatementClock&,
    meter: gs_work::Meter&, context: C&) -> gs_query_execute::Pulled {
    let i = locate(p,b,identity,object); if i < 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: MISUSE } }; }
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
        if slot.advance && !slot.done {
            let entered = gs_query_index::enter(pager,slot.tree.db,meter);
            if entered != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: entered } }; }
            let status = gs_btree::advance(pager,b,if slot.index_tree.db >= 0 { slot.index_tree } else { slot.tree },slot.position,false);
            gs_query_index::leave(pager,slot.tree.db,meter); slot.advance = false;
            if status == gs_btree::NOT_FOUND { slot.done = true; }
            else if status != 0 { return gs_query_execute::Pulled { diagnostic: pager_diagnostic(pager,slot.tree.db,status) }; }
        }
        if slot.done { return gs_query_execute::Pulled { done: true }; }
        if !slot.pending {
            let entered = gs_query_index::enter(pager,slot.tree.db,meter);
            if entered != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: entered } }; }
            var cell: u8[2048] = [0;2048];
            var current = gs_btree::current(pager,b,if slot.index_tree.db >= 0 { slot.index_tree } else { slot.tree },slot.position,cell);
            gs_query_index::leave(pager,slot.tree.db,meter);
            if current.status == 0 && slot.index_tree.db >= 0 {
                let entry_header = gs_btree::probe_header(slot.index_tree);
                let entry = gs_tree_page::decode_cell(cell[..current.length],entry_header);
                if entry.status == 0 && !gs_work::spend(meter,context,entry.key_length as u64,Poll) {
                    return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
                if entry.status != 0 { current.status = entry.status; }
                else if slot.interval.upper_bytes != 0 && gs_key::compare_metered(cell[entry.key_offset..entry.key_offset + entry.key_length],
                    slot.interval.upper[..slot.interval.upper_bytes],meter) >= 0 { slot.done = true; }
                else {
                    var probe: u8[32] = [0;32]; gs_page::write_u64(probe,0,entry.row_id);
                    gs_page::write_u64(probe,16,gs_page::NULL_PAGE); gs_page::write_u32(probe,24,1);
                    let admitted = gs_query_index::enter(pager,slot.tree.db,meter);
                    if admitted != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: admitted } }; }
                    current = gs_btree::lookup(pager,b,slot.tree,probe,cell);
                    gs_query_index::leave(pager,slot.tree.db,meter);
                    if current.status == gs_btree::NOT_FOUND { current.status = gs_catalog::CORRUPT; }
                }
            }
            if current.status != 0 { return gs_query_execute::Pulled { diagnostic: pager_diagnostic(pager,slot.tree.db,current.status) }; }
            if slot.done { return gs_query_execute::Pulled { done: true }; }
            let header = gs_btree::probe_header(slot.tree); let decoded = gs_tree_page::decode_cell(cell[..current.length],header);
            if decoded.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: decoded.status } }; }
            if decoded.logical_length > slot.options.row_bytes { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: LIMIT } }; }
            // Physical payload and pending canonical bytes are runtime-owned.
            // Borrowed defaults/VM constants exist only in the local row bank.
            let ready = resize_metered(c.payload,a.bytes,b,decoded.logical_length,0 as u8,meter,context,Poll);
            if ready != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: ready } }; }
            let payload = gs_vector_pool::items(c.payload);
            let admitted = gs_query_index::enter(pager,slot.tree.db,meter);
            if admitted != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: admitted } }; }
            let length, read = gs_btree::read_row(pager,b,slot.tree,cell[..current.length],payload);
            gs_query_index::leave(pager,slot.tree.db,meter);
            if read != 0 { return gs_query_execute::Pulled { diagnostic: pager_diagnostic(pager,slot.tree.db,read) }; }
            let layout_index = gs_table_schema::layout(descriptor,decoded.layout_version,meter,context,Poll);
            if layout_index < 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } } }; }
            let physical = descriptor.storage.layouts[layout_index];
            let layout = gs_row_layout::Layout { version: physical.version, stored_fields: physical.fields,
                bindings: descriptor.storage.bindings, defaults: descriptor.storage.defaults,
                ordinals: descriptor.storage.ordinals[physical.start..physical.start + slot.columns] };
            var values: gs_value::Value[1024] = [gs_value::Value {};1024];
            var selected: gs_value::Value[1024] = [gs_value::Value {};1024];
            var registers: gs_value::Value[..] = [..slot.registers]; var defined: bool[..] = [..slot.registers];
            for register in slot.registers {
                if !gs_work::spend(meter,context,1,Poll) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
                registers.push(gs_value::Value {}); defined.push(false);
            }
            let status = gs_row_layout::decode_metered(layout,payload[..length],values[..slot.columns],meter,context,Poll);
            if status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: status } }; }
            let needed = gs_vector_pool::items(c.defined); let arena = gs_vector_pool::items(c.arena); var used: i64 = 0;
            for ordered in descriptor.storage.order {
                if !gs_work::spend(meter,context,1,Poll) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
                let target = descriptor.storage.targets[ordered];
                if !needed[target.column] { continue; }
                let generated = gs_generated_row::evaluate_metered(programs,b,descriptor.storage.targets[ordered..ordered + 1],SINGLE_TARGET_ORDER,
                    values[..slot.columns],registers[..],defined[..],
                    arena[used..],json,clock,meter,context,Poll);
                if generated.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: generated.status } }; }
                used += generated.bytes_used;
            }
            let mapping = gs_vector_pool::items(c.mapping);
            for column in slot.required {
                if !gs_work::spend(meter,context,1,Poll) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
                selected[column] = values[mapping[column]];
            }
            let size = gs_value::row_size_metered(selected[..slot.required],meter,context,Poll);
            if size.status != 0 || size.bytes > slot.options.row_bytes {
                return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: if size.status != 0 { size.status } else { LIMIT } } };
            }
            let cached = resize_metered(c.host_bytes,a.bytes,b,size.bytes,0 as u8,meter,context,Poll);
            if cached != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: cached } }; }
            let encoded = gs_value::encode_validated_row_metered(selected[..slot.required],gs_vector_pool::items(c.host_bytes)[..size.bytes],meter,context,Poll);
            if encoded != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: encoded } }; }
            slot.pending_bytes = size.bytes;
            slot.pending = true;
        }
        if slot.pending_bytes > output.len { return gs_query_execute::Pulled { required: slot.pending_bytes }; }
        let cached = gs_vector_pool::items(c.host_bytes);
        for byte in slot.pending_bytes {
            if !gs_work::spend(meter,context,1,Poll) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
            output[byte] = cached[byte];
        }
        slot.pending = false; slot.advance = true;
        return gs_query_execute::Pulled { bytes: slot.pending_bytes, required: slot.pending_bytes };
    } else if slot.kind == gs_relational::PROVIDER {
        if slot.done { return gs_query_execute::Pulled { done: true }; }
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
    } else { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: MISUSE } }; }
    let projected = ProviderRow { vectors: gs_vector_pool::items(c.vectors), mapping: gs_vector_pool::items(c.mapping), position: slot.batch_position };
    let size = gs_value::row_size_source_metered(slot.required,projected,meter,context,Poll,provider_value);
    if size.status != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: size.status } }; }
    if size.bytes > slot.options.row_bytes { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: LIMIT } }; }
    if size.bytes > output.len { return gs_query_execute::Pulled { required: size.bytes }; }
    let encoded = gs_value::encode_validated_source_metered(slot.required,projected,output[..size.bytes],meter,context,Poll,provider_value);
    if encoded != 0 { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: encoded } }; }
    slot.batch_position += 1;
    gs_work::count(meter.physical.rows_scanned);
    return gs_query_execute::Pulled { bytes: size.bytes, required: size.bytes };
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
