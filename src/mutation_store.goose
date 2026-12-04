import .mutation_compile;
import .vector_pool;
namespace gs_mutation_store;

// Typed segregated power-of-two caches reuse vector_pool's Doug Lea algorithm.
// Install O(live elements), lookup/release O(6), retire O(slots + chunks).
// Sequential churn retains geometric size-class high water, not prepare count.
// Names/spans stay plan-local; the relational plan has a separate owner.
const SLOT_CHARGE: u64 = 2048;
struct Handle { pool: u64 = 0, index: i64 = -1, generation: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {} }
struct Result { status: i32 = 0, cleanup_status: i32 = 0, handle: Handle = Handle {} }
struct Slot {
    active: bool = false, generation: u64 = 0, next_free: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {}, physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    prepared: gs_mutation_compile::Prepared = gs_mutation_compile::Prepared {},
    columns: gs_vector_pool::Region = gs_vector_pool::Region {},
    assignments: gs_vector_pool::Region = gs_vector_pool::Region {},
    values: gs_vector_pool::Region = gs_vector_pool::Region {},
    outputs: gs_vector_pool::Region = gs_vector_pool::Region {},
    insert_columns: gs_vector_pool::Region = gs_vector_pool::Region {},
    conflict_columns: gs_vector_pool::Region = gs_vector_pool::Region {}
}
struct Context {
    columns: gs_vector_pool::Vector<gs_mutation_compile::Column>,
    assignments: gs_vector_pool::Vector<gs_mutation_compile::Assignment>,
    values: gs_vector_pool::Vector<gs_mutation_compile::Input>,
    outputs: gs_vector_pool::Vector<gs_mutation_compile::Output>,
    insert_columns: gs_vector_pool::Vector<i64>,
    conflict_columns: gs_vector_pool::Vector<i64>
}
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false, free_slot: i64 = -1, next_generation: u64 = 1,
    columns_storage: gs_vector_pool::Storage<gs_mutation_compile::Column> = gs_vector_pool::Storage<gs_mutation_compile::Column> {},
    columns_index: gs_vector_pool::Index<gs_mutation_compile::Column> = gs_vector_pool::Index<gs_mutation_compile::Column> {}, columns_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    assignments_storage: gs_vector_pool::Storage<gs_mutation_compile::Assignment> = gs_vector_pool::Storage<gs_mutation_compile::Assignment> {},
    assignments_index: gs_vector_pool::Index<gs_mutation_compile::Assignment> = gs_vector_pool::Index<gs_mutation_compile::Assignment> {}, assignments_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    values_storage: gs_vector_pool::Storage<gs_mutation_compile::Input> = gs_vector_pool::Storage<gs_mutation_compile::Input> {},
    values_index: gs_vector_pool::Index<gs_mutation_compile::Input> = gs_vector_pool::Index<gs_mutation_compile::Input> {}, values_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    outputs_storage: gs_vector_pool::Storage<gs_mutation_compile::Output> = gs_vector_pool::Storage<gs_mutation_compile::Output> {},
    outputs_index: gs_vector_pool::Index<gs_mutation_compile::Output> = gs_vector_pool::Index<gs_mutation_compile::Output> {}, outputs_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    insert_columns_storage: gs_vector_pool::Storage<i64> = gs_vector_pool::Storage<i64> {},
    insert_columns_index: gs_vector_pool::Index<i64> = gs_vector_pool::Index<i64> {}, insert_columns_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    conflict_columns_storage: gs_vector_pool::Storage<i64> = gs_vector_pool::Storage<i64> {},
    conflict_columns_index: gs_vector_pool::Index<i64> = gs_vector_pool::Index<i64> {}, conflict_columns_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    slots: Slot[>..] = [], contexts: Context[>..] = []
}
root struct Accounting {
    slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    columns: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    assignments: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    values: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    outputs: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    insert_columns: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    conflict_columns: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}
}
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || identity > 2305843009213693951 || gs_memory::connection_index(b,owner) < 0 { return gs_memory::MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return committed; }
    p.identity = identity; p.broker = b.identity;
    a.slots.identity = identity * 8; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner);
    var status: i32 = 0;
    status = gs_vector_pool::init(gs_vector_pool::lane(p.columns_storage,p.columns_index,p.columns_registry),a.columns,b,owner,identity * 8 + 1,96,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.assignments_storage,p.assignments_index,p.assignments_registry),a.assignments,b,owner,identity * 8 + 2,32,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.values_storage,p.values_index,p.values_registry),a.values,b,owner,identity * 8 + 3,32,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.outputs_storage,p.outputs_index,p.outputs_registry),a.outputs,b,owner,identity * 8 + 4,64,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.insert_columns_storage,p.insert_columns_index,p.insert_columns_registry),a.insert_columns,b,owner,identity * 8 + 5,8,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.conflict_columns_storage,p.conflict_columns_index,p.conflict_columns_registry),a.conflict_columns,b,owner,identity * 8 + 6,8,gs_memory::METADATA); if status != 0 { return status; }
    p.ready = true; return 0;
}
fn index(p: const Pool&, b: const gs_memory::Broker&, h: Handle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || h.pool != p.identity || h.index < 0 || h.index >= p.slots.len || gs_memory::connection_index(b,h.owner) < 0 { return -1; }
    let slot .= p.slots[h.index];
    return if slot.active && slot.generation == h.generation && gs_memory::same(slot.owner,h.owner) { h.index } else { -1 };
}
fn allocate(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> Result {
    if !p.ready || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 8 || a.slots.retired || gs_memory::connection_index(b,owner) < 0 { return Result { status: gs_memory::MISUSE }; }
    if p.next_generation == gs_vector_pool::MAX_GENERATION { return Result { status: gs_memory::LIMIT }; }
    var i = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if i < 0 {
        var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,SLOT_CHARGE,SLOT_CHARGE);
        if admission.status != 0 { return Result { status: admission.status }; }
        let status = gs_memory::commit(b,admission.handle); if status != 0 { return Result { status: status }; }
        i = p.slots.len; p.slots.push(Slot { physical: physical });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: SLOT_CHARGE });
        let columns = gs_vector_pool::vector(gs_vector_pool::lane(p.columns_storage,p.columns_index,p.columns_registry),owner,p.slots[i].columns);
        let assignments = gs_vector_pool::vector(gs_vector_pool::lane(p.assignments_storage,p.assignments_index,p.assignments_registry),owner,p.slots[i].assignments);
        let values = gs_vector_pool::vector(gs_vector_pool::lane(p.values_storage,p.values_index,p.values_registry),owner,p.slots[i].values);
        let outputs = gs_vector_pool::vector(gs_vector_pool::lane(p.outputs_storage,p.outputs_index,p.outputs_registry),owner,p.slots[i].outputs);
        let insert_columns = gs_vector_pool::vector(gs_vector_pool::lane(p.insert_columns_storage,p.insert_columns_index,p.insert_columns_registry),owner,p.slots[i].insert_columns);
        let conflict_columns = gs_vector_pool::vector(gs_vector_pool::lane(p.conflict_columns_storage,p.conflict_columns_index,p.conflict_columns_registry),owner,p.slots[i].conflict_columns);
        p.contexts.push(Context { columns: columns, assignments: assignments, values: values, outputs: outputs, insert_columns: insert_columns, conflict_columns: conflict_columns });
    } else {
        if !gs_memory::same_retained(p.slots[i].physical,physical) {
            let status = gs_memory::transfer_retained(b,p.slots[i].physical,gs_memory::METADATA,owner,gs_memory::METADATA,SLOT_CHARGE);
            if status != 0 { return Result { status: status }; }
            p.slots[i].physical = physical; a.slots.entries[i].owner = physical;
        }
        let status = gs_memory::reuse_live(b,owner,gs_memory::METADATA,SLOT_CHARGE); if status != 0 { return Result { status: status }; }
        p.free_slot = p.slots[i].next_free;
        p.contexts[i].columns.owner = owner;
        p.contexts[i].assignments.owner = owner;
        p.contexts[i].values.owner = owner;
        p.contexts[i].outputs.owner = owner;
        p.contexts[i].insert_columns.owner = owner;
        p.contexts[i].conflict_columns.owner = owner;
    }
    p.slots[i].active = true; p.slots[i].owner = owner; p.slots[i].generation = p.next_generation; p.next_generation += 1;
    p.slots[i].next_free = -1;
    return Result { handle: Handle { p.identity,i,p.slots[i].generation,owner } };
}
fn release(p: Pool&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; }
    var status: i32 = 0;
    status = gs_vector_pool::release(p.contexts[i].columns,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].assignments,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].values,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].outputs,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].insert_columns,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].conflict_columns,b); if status != 0 { return status; }
    status = gs_memory::release_live(b,h.owner,gs_memory::METADATA,SLOT_CHARGE); if status != 0 { return status; }
    p.slots[i].active = false; p.slots[i].next_free = p.free_slot; p.free_slot = i; h = Handle {}; return 0;
}
fn install_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    prepared: const gs_mutation_compile::Prepared&, source: gs_mutation_compile::ExecutionView, meter: gs_work::Meter&, context: C&) -> Result {
    if !prepared.ready || prepared.diagnostic.status != 0 { return Result { status: gs_memory::MISUSE }; }
    if prepared.columns < 0 || prepared.columns > source.columns.len { return Result { status: gs_memory::MISUSE }; }
    if prepared.assignments < 0 || prepared.assignments > source.assignments.len { return Result { status: gs_memory::MISUSE }; }
    if prepared.values < 0 || prepared.values > source.values.len { return Result { status: gs_memory::MISUSE }; }
    if prepared.outputs < 0 || prepared.outputs > source.outputs.len { return Result { status: gs_memory::MISUSE }; }
    if prepared.insert_columns < 0 || prepared.insert_columns > source.insert_columns.len { return Result { status: gs_memory::MISUSE }; }
    if prepared.conflict_columns < 0 || prepared.conflict_columns > source.conflict_columns.len { return Result { status: gs_memory::MISUSE }; }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    var result = allocate(p,a,b,owner); if result.status != 0 { return result; }
    let i = result.handle.index; var status: i32 = 0;
    if status == 0 { status = gs_vector_pool::reserve_metered(p.contexts[i].columns,a.columns,b,prepared.columns,meter,context,Poll); }
    for j in prepared.columns {
        if status != 0 { break; }
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        var item = source.columns[j];
        gs_vector_pool::push_reserved(p.contexts[i].columns,item);
    }
    if status == 0 { status = gs_vector_pool::reserve_metered(p.contexts[i].assignments,a.assignments,b,prepared.assignments,meter,context,Poll); }
    for j in prepared.assignments {
        if status != 0 { break; }
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        var item = source.assignments[j]; item.node = -1;
        gs_vector_pool::push_reserved(p.contexts[i].assignments,item);
    }
    if status == 0 { status = gs_vector_pool::reserve_metered(p.contexts[i].values,a.values,b,prepared.values,meter,context,Poll); }
    for j in prepared.values {
        if status != 0 { break; }
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        var item = source.values[j]; item.node = -1;
        gs_vector_pool::push_reserved(p.contexts[i].values,item);
    }
    if status == 0 { status = gs_vector_pool::reserve_metered(p.contexts[i].outputs,a.outputs,b,prepared.outputs,meter,context,Poll); }
    for j in prepared.outputs {
        if status != 0 { break; }
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        var item = source.outputs[j]; item.node = -1;
        gs_vector_pool::push_reserved(p.contexts[i].outputs,item);
    }
    if status == 0 { status = gs_vector_pool::reserve_metered(p.contexts[i].insert_columns,a.insert_columns,b,prepared.insert_columns,meter,context,Poll); }
    for j in prepared.insert_columns {
        if status != 0 { break; }
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        var item = source.insert_columns[j];
        gs_vector_pool::push_reserved(p.contexts[i].insert_columns,item);
    }
    if status == 0 { status = gs_vector_pool::reserve_metered(p.contexts[i].conflict_columns,a.conflict_columns,b,prepared.conflict_columns,meter,context,Poll); }
    for j in prepared.conflict_columns {
        if status != 0 { break; }
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        var item = source.conflict_columns[j];
        gs_vector_pool::push_reserved(p.contexts[i].conflict_columns,item);
    }
    if status != 0 { result.status = status; result.cleanup_status = release(p,b,result.handle); return result; }
    p.slots[i].prepared = prepared;
    // source_query is only a source-present marker at execution, not an AST ID.
    p.slots[i].prepared.source_query = if prepared.source_query >= 0 { 0 } else { -1 };
    p.slots[i].prepared.references = 0;
    p.slots[i].prepared.diagnostic = gs_binder::Diagnostic {};
    return result;
}
fn view(p: const Pool&, b: const gs_memory::Broker&, h: Handle, prepared: gs_mutation_compile::Prepared&, output: gs_mutation_compile::ExecutionView&) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; }
    prepared = p.slots[i].prepared;
    output = gs_mutation_compile::ExecutionView {
        columns: gs_vector_pool::items(p.contexts[i].columns),
        assignments: gs_vector_pool::items(p.contexts[i].assignments),
        values: gs_vector_pool::items(p.contexts[i].values),
        outputs: gs_vector_pool::items(p.contexts[i].outputs),
        insert_columns: gs_vector_pool::items(p.contexts[i].insert_columns),
        conflict_columns: gs_vector_pool::items(p.contexts[i].conflict_columns)
    }; return 0;
}
fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity { return gs_memory::MISUSE; }
    for slot in p.slots { if slot.active { return gs_memory::BUSY; } }
    var status: i32 = 0;
    if p.columns_registry.identity != 0 && !p.columns_registry.closed { status = gs_vector_pool::retire(p.columns_registry,a.columns,b); if status != 0 { return status; } }
    if p.assignments_registry.identity != 0 && !p.assignments_registry.closed { status = gs_vector_pool::retire(p.assignments_registry,a.assignments,b); if status != 0 { return status; } }
    if p.values_registry.identity != 0 && !p.values_registry.closed { status = gs_vector_pool::retire(p.values_registry,a.values,b); if status != 0 { return status; } }
    if p.outputs_registry.identity != 0 && !p.outputs_registry.closed { status = gs_vector_pool::retire(p.outputs_registry,a.outputs,b); if status != 0 { return status; } }
    if p.insert_columns_registry.identity != 0 && !p.insert_columns_registry.closed { status = gs_vector_pool::retire(p.insert_columns_registry,a.insert_columns,b); if status != 0 { return status; } }
    if p.conflict_columns_registry.identity != 0 && !p.conflict_columns_registry.closed { status = gs_vector_pool::retire(p.conflict_columns_registry,a.conflict_columns,b); if status != 0 { return status; } }
    a.slots.retired = true; p.closed = true; return 0;
}
// Only call after the entire Pool owner (including Context references) dies.
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    var status: i32 = 0;
    if a.columns.identity != 0 && !a.columns.closed { status = gs_vector_pool::finish_after_scope(a.columns,b); if status != 0 { return status; } }
    if a.assignments.identity != 0 && !a.assignments.closed { status = gs_vector_pool::finish_after_scope(a.assignments,b); if status != 0 { return status; } }
    if a.values.identity != 0 && !a.values.closed { status = gs_vector_pool::finish_after_scope(a.values,b); if status != 0 { return status; } }
    if a.outputs.identity != 0 && !a.outputs.closed { status = gs_vector_pool::finish_after_scope(a.outputs,b); if status != 0 { return status; } }
    if a.insert_columns.identity != 0 && !a.insert_columns.closed { status = gs_vector_pool::finish_after_scope(a.insert_columns,b); if status != 0 { return status; } }
    if a.conflict_columns.identity != 0 && !a.conflict_columns.closed { status = gs_vector_pool::finish_after_scope(a.conflict_columns,b); if status != 0 { return status; } }
    return gs_vector_pool::finish_after_scope(a.slots,b);
}
fn empty(p: const Pool&) -> gs_mutation_compile::ExecutionView {
    assert(p.ready && !p.closed);
    return gs_mutation_compile::ExecutionView {
        columns: p.columns_index.entries[0].values[..],
        assignments: p.assignments_index.entries[0].values[..],
        values: p.values_index.entries[0].values[..],
        outputs: p.outputs_index.entries[0].values[..],
        insert_columns: p.insert_columns_index.entries[0].values[..],
        conflict_columns: p.conflict_columns_index.entries[0].values[..]
    };
}
