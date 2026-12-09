import .memory;
import .work;
namespace gs_vector_pool;

// Segregated power-of-two caches: https://gee.cs.oswego.edu/dl/html/malloc.html
// A limited-array chunk owns its capacity; an independently stored reference
// index makes variable-sized chunks O(1) to address (Goose spec §§3.3–3.4).
// Without cross-owner contention push is amortized O(1); growth copies
// O(length), release is O(1), and teardown is O(chunks). A refused transfer
// may scan its size class for an already charged entry.
// Regions retain no owner references. Borrowed lane/vector views are passed by
// VALUE: borrowing the wrapper itself would incorrectly shorten stored refs.
// Capacity and conservative padded metadata are charged before construction.
const ROOT_CHARGE: u64 = 1024;
const REGION_CHARGE: u64 = 128;
const MAX_GENERATION: u64 = 18446744073709551615;
struct Chunk<T> { values: T[..] }
struct Storage<T> { chunks: Chunk<T>[>..] = [] }
struct Index<T> { entries: Chunk<T>&[>..] = [] }
struct Allocation {
    owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    bytes: u64 = 0, capacity: i64 = 0, generation: u64 = 0,
    next_free: i64 = -1, active: bool = false
}
struct Registry {
    identity: u64 = 0, broker: u64 = 0, closed: bool = false,
    owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    next_generation: u64 = 1, active: u64 = 0, element_bytes: u64 = 0,
    category: i32 = gs_memory::METADATA,
    free_heads: i64[63] = [-1;63], allocations: Allocation[>..] = []
}
struct Receipt { owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {}, bytes: u64 = 0, category: i32 = gs_memory::METADATA }
// Declare outside the storage owner's scope. Only numeric accounting survives
// that scope, never a chunk reference. Retire first; finish AFTER owner death.
struct Receipts {
    identity: u64 = 0, broker: u64 = 0, owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    retired: bool = false, closed: bool = false, entries: Receipt[>..] = []
}
// These three ordinary tail-resizable components may also be independent
// fields of the engine's ONE flat root, without nesting an owning root.
root struct Pool<T> {
    storage: Storage<T> = Storage<T> {}, index: Index<T> = Index<T> {}, registry: Registry = Registry {}
}
struct Lane<T> { storage: Storage<T>&, index: Index<T>&, registry: Registry& }
struct Region { lane: u64 = 0, slot: i64 = -1, generation: u64 = 0, length: i64 = 0 }
struct Vector<T> {
    lane: Lane<T>, owner: gs_memory::Handle,
    region: Region&, len: i64&
}
fn lane<T>(storage: Storage<T>&, index: Index<T>&, registry: Registry&) -> Lane<T> {
    return Lane<T> { storage: storage, index: index, registry: registry };
}
fn vector<T>(lane: Lane<T>, owner: gs_memory::Handle, region: Region&) -> Vector<T> {
    return Vector<T> { lane: lane, owner: owner, region: region, len: region.length };
}
// element_bytes is the engine's conservative padded capacity unit, as in
// plan_store.UNITS; plain references/slices deliberately have no wire image.
fn init<T>(lane: Lane<T>, receipts: Receipts&, broker: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64, element_bytes: u64, category: i32) -> i32 {
    return init_checked(lane,receipts,broker,owner,identity,element_bytes,category).status;
}
fn init_checked<T>(lane: Lane<T>, receipts: Receipts&, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    identity: u64, element_bytes: u64, category: i32) -> gs_memory::Result {
    if identity == 0 || element_bytes == 0 || element_bytes > gs_memory::MAX_LIMIT - REGION_CHARGE ||
       (category != gs_memory::METADATA && category != gs_memory::QUERY) || receipts.identity != 0 || receipts.entries.len != 0 ||
       lane.registry.identity != 0 || lane.storage.chunks.len != 0 || lane.index.entries.len != 0 || lane.registry.allocations.len != 0 {
        return gs_memory::Result { status: gs_memory::MISUSE };
    }
    var admission = gs_memory::reserve(broker,owner,gs_memory::METADATA,ROOT_CHARGE,0);
    if admission.status != 0 { return admission; }
    let status = gs_memory::commit(broker,admission.handle); if status != 0 { return gs_memory::Result { status: status }; }
    lane.registry.identity = identity; lane.registry.broker = broker.identity; lane.registry.element_bytes = element_bytes;
    lane.registry.category = category;
    lane.registry.owner = gs_memory::retained_owner(broker,owner);
    receipts.identity = identity; receipts.broker = broker.identity; receipts.owner = lane.registry.owner;
    // One zero-capacity sentinel supplies owner-backed empty views. Its header
    // and index/receipt are included in ROOT_CHARGE, not a per-vector grant.
    let empty: Chunk<T>& = lane.storage.chunks.push(Chunk<T> { values: [..0] });
    lane.index.entries.push(empty); lane.registry.allocations.push(Allocation { owner: lane.registry.owner });
    receipts.entries.push(Receipt { owner: lane.registry.owner });
    return gs_memory::Result {};
}
fn valid<T>(lane: Lane<T>, region: const Region&) -> bool {
    if lane.registry.identity == 0 || lane.registry.closed { return false; }
    if region.slot < 0 { return region.slot == -1 && region.lane == 0 && region.generation == 0 && region.length == 0; }
    if region.lane != lane.registry.identity || region.slot >= lane.registry.allocations.len || region.slot >= lane.index.entries.len { return false; }
    let allocation = lane.registry.allocations[region.slot];
    return allocation.active && allocation.generation == region.generation &&
        region.length == lane.index.entries[region.slot].values.len;
}
fn usable<T>(v: Vector<T>, broker: gs_memory::Broker&) -> bool {
    return v.lane.registry.broker == broker.identity && gs_memory::connection_index(broker,v.owner) >= 0 && valid(v.lane,v.region) &&
        (v.region.slot < 0 || v.lane.registry.allocations[v.region.slot].owner.index == v.owner.index);
}
// Internal execution callers validate statement generations before obtaining a
// vector. These short-lived views must not survive growth/release of the vector.
fn items<T>(v: Vector<T>) -> T[:] {
    assert(valid(v.lane,v.region));
    if v.region.slot < 0 { return v.lane.index.entries[0].values[..]; }
    return v.lane.index.entries[v.region.slot].values[..];
}
fn capacity<T>(v: Vector<T>) -> i64 {
    assert(valid(v.lane,v.region));
    return if v.region.slot < 0 { 0 } else { v.lane.registry.allocations[v.region.slot].capacity };
}
fn size_class(capacity: i64) -> i64 {
    var size: i64 = 1; var result: i64 = 0;
    while size < capacity { size *= 2; result += 1; } return result;
}
fn free_slot<T>(lane: Lane<T>, slot: i64) {
    let class = size_class(lane.registry.allocations[slot].capacity);
    if lane.registry.allocations[slot].active { lane.registry.active -= 1; }
    lane.index.entries[slot].values.clear(); lane.registry.allocations[slot].active = false;
    lane.registry.allocations[slot].next_free = lane.registry.free_heads[class]; lane.registry.free_heads[class] = slot;
}
fn reserve<T>(v: Vector<T>, receipts: Receipts&, broker: gs_memory::Broker&, requested: i64) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return reserve_metered(v,receipts,broker,requested,meter,context,gs_work::uninterrupted);
}
fn reserve_metered<T,C,Poll>(v: Vector<T>, receipts: Receipts&, broker: gs_memory::Broker&, requested: i64,
    meter: gs_work::Meter&, context: C&) -> i32 {
    return reserve_checked_metered(v,receipts,broker,requested,meter,context,Poll).status;
}
fn reserve_checked_metered<T,C,Poll>(v: Vector<T>, receipts: Receipts&, broker: gs_memory::Broker&, requested: i64,
    meter: gs_work::Meter&, context: C&) -> gs_memory::Result {
    if requested < 0 || !usable(v,broker) || receipts.identity != v.lane.registry.identity || receipts.retired || receipts.closed ||
       receipts.entries.len != v.lane.registry.allocations.len { return gs_memory::Result { status: gs_memory::MISUSE }; }
    if meter.status != 0 { return gs_memory::Result { status: meter.status }; }
    if requested <= capacity(v) { return gs_memory::Result {}; }
    if !gs_work::poll(meter,context,Poll) { return gs_memory::Result { status: meter.status }; }
    let width = v.lane.registry.element_bytes;
    var wanted: i64 = 4;
    let maximum = (gs_memory::MAX_LIMIT - REGION_CHARGE) / width;
    while wanted < requested {
        if wanted as u64 > maximum / 2 { return gs_memory::Result { status: gs_memory::LIMIT }; }
        wanted *= 2;
    }
    if wanted as u64 > maximum || v.lane.registry.next_generation == MAX_GENERATION {
        return gs_memory::Result { status: gs_memory::LIMIT };
    }
    let class = size_class(wanted); var selected = v.lane.registry.free_heads[class];
    if selected >= 0 {
        let category = v.lane.registry.category;
        let head = v.lane.registry.allocations[selected];
        let borrowed = gs_memory::transfer_retained_checked(broker,head.owner,category,v.owner,category,head.bytes);
        if borrowed.status == 0 { v.lane.registry.free_heads[class] = head.next_free; }
        else {
            if borrowed.status != gs_memory::LIMIT { return borrowed; }
            // All foreign entries in this size class would incur the same
            // charge, but an already owned entry requires no transfer.
            let owner = gs_memory::retained_owner(broker,v.owner);
            var prior = selected;
            selected = head.next_free;
            while selected >= 0 {
                if !gs_work::spend(meter,context,1,Poll) { return gs_memory::Result { status: meter.status }; }
                let item = v.lane.registry.allocations[selected];
                if gs_memory::same_retained(item.owner,owner) {
                    v.lane.registry.allocations[prior].next_free = item.next_free; break;
                }
                prior = selected; selected = item.next_free;
            }
            if selected < 0 { return borrowed; }
        }
    } else {
        let charge = REGION_CHARGE + wanted as u64 * width;
        var admission = gs_memory::reserve(broker,v.owner,v.lane.registry.category,charge,0);
        if admission.status != 0 { return admission; }
        let status = gs_memory::commit(broker,admission.handle); if status != 0 { return gs_memory::Result { status: status }; }
        selected = v.lane.index.entries.len;
        let chunk: Chunk<T>& = v.lane.storage.chunks.push(Chunk<T> { values: [..wanted] });
        v.lane.index.entries.push(chunk);
        v.lane.registry.allocations.push(Allocation { bytes: charge, capacity: wanted });
        receipts.entries.push(Receipt { bytes: charge, category: v.lane.registry.category });
    }
    v.lane.registry.allocations[selected].owner = gs_memory::retained_owner(broker,v.owner);
    receipts.entries[selected].owner = v.lane.registry.allocations[selected].owner;
    let previous = v.region.slot;
    if previous >= 0 {
        for value in v.lane.index.entries[previous].values {
            if !gs_work::spend(meter,context,1,Poll) { free_slot(v.lane,selected); return gs_memory::Result { status: meter.status }; }
            v.lane.index.entries[selected].values.push(value);
        }
    }
    let generation = v.lane.registry.next_generation; v.lane.registry.next_generation += 1;
    v.lane.registry.allocations[selected].generation = generation; v.lane.registry.allocations[selected].active = true;
    v.lane.registry.allocations[selected].next_free = -1; v.lane.registry.active += 1;
    v.region.lane = v.lane.registry.identity; v.region.slot = selected; v.region.generation = generation;
    if previous >= 0 { free_slot(v.lane,previous); }
    return gs_memory::Result {};
}
fn resize_checked_metered<T,C,Poll>(v: Vector<T>, receipts: Receipts&, broker: gs_memory::Broker&,
    count: i64, fill: T, meter: gs_work::Meter&, context: C&) -> gs_memory::Result {
    let admission = reserve_checked_metered(v,receipts,broker,count,meter,context,Poll);
    if admission.status != 0 { return admission; }
    while v.len < count {
        if !gs_work::spend(meter,context,1,Poll) { return gs_memory::Result { status: meter.status }; }
        push_reserved(v,fill);
    }
    return gs_memory::Result {};
}
fn resize_metered<T,C,Poll>(v: Vector<T>, receipts: Receipts&, broker: gs_memory::Broker&,
    count: i64, fill: T, meter: gs_work::Meter&, context: C&) -> i32 {
    return resize_checked_metered(v,receipts,broker,count,fill,meter,context,Poll).status;
}
fn push<T>(v: Vector<T>, receipts: Receipts&, broker: gs_memory::Broker&, element: T) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return push_metered(v,receipts,broker,element,meter,context,gs_work::uninterrupted);
}
fn push_metered<T,C,Poll>(v: Vector<T>, receipts: Receipts&, broker: gs_memory::Broker&, element: T,
    meter: gs_work::Meter&, context: C&) -> i32 {
    if v.region.length == 9223372036854775807 { return gs_memory::LIMIT; }
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let status = reserve_metered(v,receipts,broker,v.region.length + 1,meter,context,Poll); if status != 0 { return status; }
    push_reserved(v,element); return 0;
}
// A caller may commit a bounded metadata group without another cancellation
// point AFTER reserving every member and charging the complete group.
fn push_reserved<T>(v: Vector<T>, element: T) {
    assert(valid(v.lane,v.region) && v.region.length < capacity(v));
    v.lane.index.entries[v.region.slot].values.push(element); v.region.length += 1;
}
fn resize_reserved<T>(v: Vector<T>, length: i64, fill: T) -> T[:] {
    assert(valid(v.lane,v.region) && length >= 0 && length <= capacity(v));
    if v.region.slot < 0 { return v.lane.index.entries[0].values[..0]; }
    v.lane.index.entries[v.region.slot].values.resize(length,fill);
    v.region.length = length;
    return v.lane.index.entries[v.region.slot].values[..length];
}
// Only drop unpublished/non-owning metadata; this does not release backing.
fn truncate<T>(v: Vector<T>, length: i64) {
    assert(valid(v.lane,v.region) && length >= 0 && length <= v.region.length);
    if v.region.slot >= 0 { v.lane.index.entries[v.region.slot].values.resize(length); }
    v.region.length = length;
}
fn clear<T>(v: Vector<T>, broker: gs_memory::Broker&) {
    assert(usable(v,broker));
    truncate(v,0);
}
fn release<T>(v: Vector<T>, broker: gs_memory::Broker&) -> i32 {
    if !usable(v,broker) { return gs_memory::MISUSE; }
    if v.region.slot >= 0 { free_slot(v.lane,v.region.slot); }
    v.region = Region {}; return 0;
}
// Ordinary reference indexes keep their backing borrowed until OWNER SCOPE
// EXIT, even after clear(). Retire is allocation-free and does not pretend to
// return that capacity early. Numeric receipts outlive the whole data owner.
fn retire(registry: Registry&, receipts: Receipts&, broker: gs_memory::Broker&) -> i32 {
    if registry.identity == 0 || registry.closed || registry.broker != broker.identity ||
       receipts.identity != registry.identity || receipts.retired || receipts.closed { return gs_memory::MISUSE; }
    if registry.active != 0 { return gs_memory::BUSY; }
    registry.closed = true; receipts.retired = true; return 0;
}
// Caller MUST destroy Storage, Index and Registry (and all borrowed views)
// before this call, like releasing a metadata lease after its owning scope.
fn finish_after_scope(receipts: Receipts&, broker: gs_memory::Broker&) -> i32 {
    if receipts.identity == 0 || receipts.broker != broker.identity || !receipts.retired || receipts.closed { return gs_memory::MISUSE; }
    while receipts.entries.len != 0 {
        let receipt = receipts.entries[receipts.entries.len - 1]; receipts.entries.pop();
        let status = gs_memory::discard_retained_owner(broker,receipt.owner,receipt.category,receipt.bytes);
        if status != 0 { return status; }
    }
    let status = gs_memory::discard_retained_owner(broker,receipts.owner,gs_memory::METADATA,ROOT_CHARGE);
    if status != 0 { return status; }
    receipts.closed = true; return 0;
}
