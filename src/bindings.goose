import .cast;
import .vector_pool;
namespace gs_bindings;

// Copy-before-return: https://sqlite.org/c3ref/bind_blob.html . Immutable active
// byte regions use the existing segregated cache (Doug Lea), not a second heap.
// Bind O(value bytes), freeze/clear O(parameters); region lookup/release O(1).
// Each replacement stages a separate region, preserving the previous binding
// on cancellation/admission failure and allowing input to alias an old value.
const SLOT_CHARGE: u64 = 1024;
const MAX_PARAMETERS: i64 = 4096;
struct Handle { pool: u64 = 0, index: i64 = -1, generation: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {} }
struct Result { status: i32 = 0, cleanup_status: i32 = 0, handle: Handle = Handle {}, subcode: u32 = 0 }
struct Parameter {
    descriptor: gs_value::Type = gs_value::Type {}, bound: bool = false, is_null: bool = true,
    integer: i64 = 0, real: f64 = 0.0, bytes: gs_vector_pool::Region = gs_vector_pool::Region {}
}
struct Slot {
    active: bool = false, frozen: bool = false, generation: u64 = 0, next_free: i64 = -1, bound: i64 = 0,
    owner: gs_memory::Handle = gs_memory::Handle {}, physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    parameters: gs_vector_pool::Region = gs_vector_pool::Region {}, values: gs_vector_pool::Region = gs_vector_pool::Region {},
    staged: gs_vector_pool::Region = gs_vector_pool::Region {}
}
struct Context { parameters: gs_vector_pool::Vector<Parameter>, values: gs_vector_pool::Vector<gs_value::Value> }
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false, free_slot: i64 = -1, next_generation: u64 = 1,
    parameter_storage: gs_vector_pool::Storage<Parameter> = gs_vector_pool::Storage<Parameter> {},
    parameter_index: gs_vector_pool::Index<Parameter> = gs_vector_pool::Index<Parameter> {}, parameter_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    value_storage: gs_vector_pool::Storage<gs_value::Value> = gs_vector_pool::Storage<gs_value::Value> {},
    value_index: gs_vector_pool::Index<gs_value::Value> = gs_vector_pool::Index<gs_value::Value> {}, value_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    byte_storage: gs_vector_pool::Storage<u8> = gs_vector_pool::Storage<u8> {},
    byte_index: gs_vector_pool::Index<u8> = gs_vector_pool::Index<u8> {}, byte_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    slots: Slot[>..] = [], contexts: Context[>..] = []
}
root struct Accounting {
    parameters: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}, values: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    bytes: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}, slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}
}
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || identity > 4611686018427387903 || gs_memory::connection_index(b,owner) < 0 { return gs_memory::MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return committed; }
    p.identity = identity; p.broker = b.identity;
    a.slots.identity = identity * 4; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner);
    var status = gs_vector_pool::init(gs_vector_pool::lane(p.parameter_storage,p.parameter_index,p.parameter_registry),a.parameters,b,owner,identity * 4 + 1,128,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.value_storage,p.value_index,p.value_registry),a.values,b,owner,identity * 4 + 2,96,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),a.bytes,b,owner,identity * 4 + 3,1,gs_memory::METADATA);
    if status != 0 { return status; }
    p.ready = true; return 0;
}
fn index(p: const Pool&, b: const gs_memory::Broker&, h: Handle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || h.pool != p.identity || h.index < 0 || h.index >= p.slots.len || gs_memory::connection_index(b,h.owner) < 0 { return -1; }
    let slot .= p.slots[h.index];
    return if slot.active && slot.generation == h.generation && gs_memory::same(slot.owner,h.owner) { h.index } else { -1 };
}
fn clear(p: Pool&, b: gs_memory::Broker&, h: Handle) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; }
    if p.slots[i].frozen { return gs_memory::BUSY; }
    let staged = gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),h.owner,p.slots[i].staged);
    let cleaned = gs_vector_pool::release(staged,b); if cleaned != 0 { return cleaned; }
    let parameters = gs_vector_pool::items(p.contexts[i].parameters);
    for j in parameters.len {
        let bytes = gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),h.owner,parameters[j].bytes);
        let released = gs_vector_pool::release(bytes,b); if released != 0 { return released; }
        parameters[j].bound = false; parameters[j].is_null = true; parameters[j].integer = 0; parameters[j].real = 0.0;
    }
    gs_vector_pool::clear(p.contexts[i].values,b); p.slots[i].bound = 0; return 0;
}
fn release(p: Pool&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; }
    var status = clear(p,b,h); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].parameters,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].values,b); if status != 0 { return status; }
    status = gs_memory::release_live(b,h.owner,gs_memory::METADATA,SLOT_CHARGE); if status != 0 { return status; }
    p.slots[i].active = false; p.slots[i].next_free = p.free_slot; p.free_slot = i; h = Handle {}; return 0;
}
fn allocate(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> Result {
    if !p.ready || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 4 || a.slots.retired || gs_memory::connection_index(b,owner) < 0 { return Result { status: gs_memory::MISUSE }; }
    if p.next_generation == 18446744073709551615 { return Result { status: gs_memory::LIMIT }; }
    var i = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if i < 0 {
        var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,SLOT_CHARGE,SLOT_CHARGE);
        if admission.status != 0 { return Result { status: admission.status }; }
        let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return Result { status: committed }; }
        i = p.slots.len; p.slots.push(Slot { physical: physical });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: SLOT_CHARGE, category: gs_memory::METADATA });
        let parameters = gs_vector_pool::vector(gs_vector_pool::lane(p.parameter_storage,p.parameter_index,p.parameter_registry),owner,p.slots[i].parameters);
        let values = gs_vector_pool::vector(gs_vector_pool::lane(p.value_storage,p.value_index,p.value_registry),owner,p.slots[i].values);
        p.contexts.push(Context { parameters: parameters, values: values });
    } else {
        if !gs_memory::same_retained(p.slots[i].physical,physical) {
            let transferred = gs_memory::transfer_retained(b,p.slots[i].physical,gs_memory::METADATA,owner,gs_memory::METADATA,SLOT_CHARGE);
            if transferred != 0 { return Result { status: transferred }; }
            p.slots[i].physical = physical; a.slots.entries[i].owner = physical;
        }
        let reused = gs_memory::reuse_live(b,owner,gs_memory::METADATA,SLOT_CHARGE); if reused != 0 { return Result { status: reused }; }
        p.free_slot = p.slots[i].next_free; p.contexts[i].parameters.owner = owner; p.contexts[i].values.owner = owner;
    }
    let generation = p.next_generation; p.next_generation += 1;
    p.slots[i].active = true; p.slots[i].frozen = false; p.slots[i].bound = 0;
    p.slots[i].owner = owner; p.slots[i].generation = generation; p.slots[i].next_free = -1;
    return Result { handle: Handle { p.identity,i,generation,owner } };
}
fn create_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    descriptors: const gs_value::Type[:], meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    if descriptors.len > MAX_PARAMETERS { return Result { status: gs_memory::LIMIT }; }
    for descriptor in descriptors {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if !gs_value::valid_type(descriptor) { return Result { status: gs_cast::TYPE }; }
    }
    var result = allocate(p,a,b,owner); if result.status != 0 { return result; }
    let i = result.handle.index;
    var status = gs_vector_pool::reserve_metered(p.contexts[i].parameters,a.parameters,b,descriptors.len,meter,context,Poll);
    if status == 0 { status = gs_vector_pool::reserve_metered(p.contexts[i].values,a.values,b,descriptors.len,meter,context,Poll); }
    for descriptor in descriptors {
        if status != 0 { break; }
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        gs_vector_pool::push_reserved(p.contexts[i].parameters,Parameter { descriptor: descriptor });
    }
    if status != 0 { result.status = status; result.cleanup_status = release(p,b,result.handle); }
    return result;
}
// Public indices are one-based. A typed NULL is bound, not absent. Binding
// applies assignment rules, never implicit TEXT parsing or DOUBLE coercions.
fn bind_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, h: Handle, parameter: i64,
    value: gs_value::Value, meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    let i = index(p,b,h); if i < 0 { return Result { status: gs_memory::MISUSE }; }
    if p.slots[i].frozen { return Result { status: gs_memory::BUSY }; }
    let parameters = gs_vector_pool::items(p.contexts[i].parameters);
    if parameter < 1 || parameter > parameters.len { return Result { status: gs_memory::MISUSE }; }
    let position = parameter - 1; let assigned = gs_cast::assign_metered(value,parameters[position].descriptor,meter,context,Poll);
    if assigned.status != 0 { return Result { status: assigned.status, subcode: assigned.subcode }; }
    let bytes = gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),h.owner,p.slots[i].staged);
    var status = gs_vector_pool::release(bytes,b); if status != 0 { return Result { status: status }; }
    if !assigned.value.is_null && (assigned.value.descriptor.tag == gs_value::TEXT || assigned.value.descriptor.tag == gs_value::BLOB) {
        status = gs_vector_pool::reserve_metered(bytes,a.bytes,b,assigned.value.bytes.len,meter,context,Poll);
        for byte in assigned.value.bytes {
            if status != 0 { break; }
            if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
            gs_vector_pool::push_reserved(bytes,byte);
        }
    }
    if status != 0 { return Result { status: status, cleanup_status: gs_vector_pool::release(bytes,b) }; }
    let previous = gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),h.owner,parameters[position].bytes);
    status = gs_vector_pool::release(previous,b);
    if status != 0 { return Result { status: status, cleanup_status: gs_vector_pool::release(bytes,b) }; }
    let was_bound = parameters[position].bound;
    parameters[position] = Parameter { descriptor: assigned.value.descriptor, bound: true, is_null: assigned.value.is_null,
        integer: assigned.value.integer, real: assigned.value.real, bytes: p.slots[i].staged };
    p.slots[i].staged = gs_vector_pool::Region {};
    if !was_bound { p.slots[i].bound += 1; }
    return Result {};
}
fn ready(p: const Pool&, b: const gs_memory::Broker&, h: Handle) -> bool {
    let i = index(p,b,h); return i >= 0 && p.slots[i].bound == p.slots[i].parameters.length;
}
// Freeze before starting execution, including an initial blocking sort. Borrowed
// values remain stable until thaw, which the caller performs AFTER cursor close.
fn freeze_metered<C,Poll>(p: Pool&, b: gs_memory::Broker&, h: Handle, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::poll(meter,context,Poll) { return meter.status; }
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; }
    if p.slots[i].frozen { return gs_memory::BUSY; }
    if !ready(p,b,h) { return gs_memory::MISUSE; }
    let parameters = gs_vector_pool::items(p.contexts[i].parameters); gs_vector_pool::clear(p.contexts[i].values,b);
    for j in parameters.len {
        if !gs_work::spend(meter,context,1,Poll) { gs_vector_pool::clear(p.contexts[i].values,b); return meter.status; }
        let parameter = parameters[j];
        let bytes = gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),h.owner,parameters[j].bytes);
        gs_vector_pool::push_reserved(p.contexts[i].values,gs_value::Value { descriptor: parameter.descriptor, is_null: parameter.is_null,
            integer: parameter.integer, real: parameter.real, bytes: gs_vector_pool::items(bytes) });
    }
    p.slots[i].frozen = true; return 0;
}
fn thaw(p: Pool&, b: gs_memory::Broker&, h: Handle) -> i32 {
    let i = index(p,b,h); if i < 0 || !p.slots[i].frozen { return gs_memory::MISUSE; }
    gs_vector_pool::clear(p.contexts[i].values,b); p.slots[i].frozen = false; return 0;
}
fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity { return gs_memory::MISUSE; }
    for slot in p.slots { if slot.active { return gs_memory::BUSY; } }
    var status: i32 = 0;
    if p.parameter_registry.identity != 0 && !p.parameter_registry.closed { status = gs_vector_pool::retire(p.parameter_registry,a.parameters,b); if status != 0 { return status; } }
    if p.value_registry.identity != 0 && !p.value_registry.closed { status = gs_vector_pool::retire(p.value_registry,a.values,b); if status != 0 { return status; } }
    if p.byte_registry.identity != 0 && !p.byte_registry.closed { status = gs_vector_pool::retire(p.byte_registry,a.bytes,b); if status != 0 { return status; } }
    a.slots.retired = true; p.closed = true; return 0;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    var status: i32 = 0;
    if a.parameters.identity != 0 && !a.parameters.closed { status = gs_vector_pool::finish_after_scope(a.parameters,b); if status != 0 { return status; } }
    if a.values.identity != 0 && !a.values.closed { status = gs_vector_pool::finish_after_scope(a.values,b); if status != 0 { return status; } }
    if a.bytes.identity != 0 && !a.bytes.closed { status = gs_vector_pool::finish_after_scope(a.bytes,b); if status != 0 { return status; } }
    return gs_vector_pool::finish_after_scope(a.slots,b);
}
