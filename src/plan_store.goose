import .relational;
import .memory;
import .work;
namespace gs_plan_store;

// Typed power-of-two caches follow Bonwick's slab/cache separation:
// https://www.usenix.org/legacy/publications/library/proceedings/bos94/full_papers/bonwick.a
// https://www.kernel.org/doc/gorman/html/understand/understand011.html
// Each lane has independent reusable contiguous regions; no native layouts,
// payload rebasing, owning roots in slots, or compiler-owner references.
// Install O(regions + slots + copied elements + fresh capacity), lookup O(26),
// release O(26), close O(regions + slots); auxiliary space is O(26).
// Larger unused regions serve smaller requests. Repeated sequential churn is
// bounded by geometric lane high-water capacities, not number of prepares.
// All byte charges conservatively include flat-record padding. Engine capacity
// is charged, not the language runtime's reserved virtual address space.
// Identities must be unique while handles can coexist. A closed store cannot
// be reinitialized. Views must not outlive release/close; callers serialize
// mutation and must not install from a View borrowed from this same Store.
const COUNT: i64 = 26;
const ROOT_CHARGE: u64 = 2048;
const SLOT_CHARGE: u64 = 640;
const REGION_CHARGE: u64 = 128;
const UNITS: u64[26] = [128,96,32,112,96,8,48,32,1024,32,32,112,48,48,16,24,16,8,48,128,96,24,32,64,8,1];
struct Handle {
    store: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {},
    index: i64 = -1, generation: u64 = 0
}
struct Region {
    lane: i64 = 0, offset: i64 = 0, capacity: i64 = 0,
    charge: u64 = 0, charge_owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    active: bool = false
}
struct Slot {
    generation: u64 = 0, active: bool = false,
    owner: gs_memory::Handle = gs_memory::Handle {},
    charge_owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    root: i64 = -1, schema_epoch: u64 = 0, function_epoch: u64 = 0,
    regions: i64[26] = [-1;26], lengths: i64[26] = [0;26]
}
root struct Store {
    identity: u64 = 0, broker: u64 = 0, closed: bool = false,
    charge_owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    slots: Slot[>..] = [], regions: Region[>..] = [],
    nodes: gs_relational::Node[>..] = [],
    fields: gs_relational::Field[>..] = [],
    operands: gs_relational::Operand[>..] = [],
    expressions: gs_relational::Expression[>..] = [],
    instructions: gs_expression::Instruction[>..] = [],
    register_types: gs_value::Type[>..] = [],
    constants: gs_relational::Constant[>..] = [],
    parameters: gs_relational::Parameter[>..] = [],
    sources: gs_relational::Source[>..] = [],
    values: gs_relational::Values[>..] = [],
    projections: gs_relational::Projection[>..] = [],
    joins: gs_relational::Join[>..] = [],
    groups: gs_relational::Group[>..] = [],
    aggregates: gs_relational::Aggregate[>..] = [],
    order_terms: gs_relational::OrderTerm[>..] = [],
    sorts: gs_relational::Sort[>..] = [],
    limits: gs_relational::Limit[>..] = [],
    sets: gs_relational::SetOperation[>..] = [],
    windows: gs_relational::Window[>..] = [],
    window_calls: gs_relational::WindowCall[>..] = [],
    ctes: gs_relational::Cte[>..] = [],
    cte_reads: gs_relational::CteRead[>..] = [],
    subqueries: gs_relational::Subquery[>..] = [],
    host_calls: gs_relational::HostCall[>..] = [],
    ids: i64[>..] = [],
    bytes: u8[>..] = []
}
struct Result {
    status: i32 = 0, handle: Handle = Handle {}, required: u64 = 0,
    available: u64 = 0, cleanup_status: i32 = 0
}
fn valid(s: const Store&, b: const gs_memory::Broker&) -> bool {
    return s.identity != 0 && !s.closed && s.broker == b.identity && b.identity != 0;
}
fn init(s: Store&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> Result {
    if s.identity != 0 || identity == 0 || gs_memory::connection_index(b,owner) < 0 {
        return Result { status: gs_memory::MISUSE };
    }
    var reservation = gs_memory::reserve(b,owner,gs_memory::METADATA,ROOT_CHARGE,0);
    if reservation.status != 0 {
        return Result { status: reservation.status, required: reservation.required, available: reservation.available };
    }
    let status = gs_memory::commit(b,reservation.handle);
    if status != 0 {
        return Result { status: status, cleanup_status: gs_memory::release_reservation(b,reservation.handle) };
    }
    s.identity = identity; s.broker = b.identity; s.charge_owner = gs_memory::retained_owner(b,owner);
    return Result {};
}
fn index(s: const Store&, b: const gs_memory::Broker&, h: Handle) -> i64 {
    if !valid(s,b) || h.store != s.identity || gs_memory::connection_index(b,h.owner) < 0 ||
        h.index < 0 || h.index >= s.slots.len { return -1; }
    let slot = s.slots[h.index];
    return if slot.active && slot.generation == h.generation && gs_memory::same(slot.owner,h.owner) { h.index } else { -1 };
}
// Seed an output view from this owner's empty slices, never static literals.
fn empty(s: const Store&) -> gs_relational::View {
    return gs_relational::View {
        nodes: s.nodes[..0], fields: s.fields[..0], operands: s.operands[..0],
        expressions: s.expressions[..0], instructions: s.instructions[..0],
        register_types: s.register_types[..0], constants: s.constants[..0], parameters: s.parameters[..0],
        sources: s.sources[..0], values: s.values[..0], projections: s.projections[..0],
        joins: s.joins[..0], groups: s.groups[..0], aggregates: s.aggregates[..0],
        order_terms: s.order_terms[..0], sorts: s.sorts[..0], limits: s.limits[..0], sets: s.sets[..0],
        windows: s.windows[..0], window_calls: s.window_calls[..0], ctes: s.ctes[..0], cte_reads: s.cte_reads[..0],
        subqueries: s.subqueries[..0], host_calls: s.host_calls[..0], ids: s.ids[..0], bytes: s.bytes[..0]
    };
}
// On MISUSE, output is left untouched. All returned indices remain plan-local.
fn view(s: const Store&, b: const gs_memory::Broker&, h: Handle, output: gs_relational::View&) -> i32 {
    let i = index(s,b,h);
    if i < 0 { return gs_memory::MISUSE; }
    let slot = s.slots[i];
    var starts: i64[26] = [0;26];
    for lane in COUNT {
        if slot.regions[lane] >= 0 { starts[lane] = s.regions[slot.regions[lane]].offset; }
    }
    output = gs_relational::View { root: slot.root, schema_epoch: slot.schema_epoch, function_epoch: slot.function_epoch,
        nodes: s.nodes[starts[0]..starts[0] + slot.lengths[0]],
        fields: s.fields[starts[1]..starts[1] + slot.lengths[1]],
        operands: s.operands[starts[2]..starts[2] + slot.lengths[2]],
        expressions: s.expressions[starts[3]..starts[3] + slot.lengths[3]],
        instructions: s.instructions[starts[4]..starts[4] + slot.lengths[4]],
        register_types: s.register_types[starts[5]..starts[5] + slot.lengths[5]],
        constants: s.constants[starts[6]..starts[6] + slot.lengths[6]],
        parameters: s.parameters[starts[7]..starts[7] + slot.lengths[7]],
        sources: s.sources[starts[8]..starts[8] + slot.lengths[8]],
        values: s.values[starts[9]..starts[9] + slot.lengths[9]],
        projections: s.projections[starts[10]..starts[10] + slot.lengths[10]],
        joins: s.joins[starts[11]..starts[11] + slot.lengths[11]],
        groups: s.groups[starts[12]..starts[12] + slot.lengths[12]],
        aggregates: s.aggregates[starts[13]..starts[13] + slot.lengths[13]],
        order_terms: s.order_terms[starts[14]..starts[14] + slot.lengths[14]],
        sorts: s.sorts[starts[15]..starts[15] + slot.lengths[15]],
        limits: s.limits[starts[16]..starts[16] + slot.lengths[16]],
        sets: s.sets[starts[17]..starts[17] + slot.lengths[17]],
        windows: s.windows[starts[18]..starts[18] + slot.lengths[18]],
        window_calls: s.window_calls[starts[19]..starts[19] + slot.lengths[19]],
        ctes: s.ctes[starts[20]..starts[20] + slot.lengths[20]],
        cte_reads: s.cte_reads[starts[21]..starts[21] + slot.lengths[21]],
        subqueries: s.subqueries[starts[22]..starts[22] + slot.lengths[22]],
        host_calls: s.host_calls[starts[23]..starts[23] + slot.lengths[23]],
        ids: s.ids[starts[24]..starts[24] + slot.lengths[24]],
        bytes: s.bytes[starts[25]..starts[25] + slot.lengths[25]]
    };
    return 0;
}
fn release(s: Store&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let i = index(s,b,h);
    if i < 0 { return gs_memory::MISUSE; }
    let slot = s.slots[i];
    var live = SLOT_CHARGE;
    for lane in COUNT {
        if slot.regions[lane] >= 0 { live += slot.lengths[lane] as u64 * UNITS[lane] + REGION_CHARGE; }
    }
    let status = gs_memory::release_live(b,slot.owner,gs_memory::METADATA,live);
    if status != 0 { return status; }
    for lane in COUNT {
        if slot.regions[lane] >= 0 { s.regions[slot.regions[lane]].active = false; }
    }
    s.slots[i].active = false; h = Handle {}; return 0;
}
// Installation is append-only: live views in other statements never observe a
// shrinking backing root. Cancellation keeps actual partial tail capacity as
// an inactive cache entry; the next install can extend that same tail.
fn lane_lengths<T>(source: const T&) -> i64[26] {
    return [source.nodes.len,source.fields.len,source.operands.len,source.expressions.len,source.instructions.len,source.register_types.len,source.constants.len,source.parameters.len,source.sources.len,source.values.len,source.projections.len,source.joins.len,source.groups.len,source.aggregates.len,source.order_terms.len,source.sorts.len,source.limits.len,source.sets.len,source.windows.len,source.window_calls.len,source.ctes.len,source.cte_reads.len,source.subqueries.len,source.host_calls.len,source.ids.len,source.bytes.len];
}
fn discard_unbuilt(s: Store&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    old_lengths: const i64[:], old_regions: i64, old_slots: i64, fresh: u64) -> i32 {
    let current = lane_lengths(s);
    var built = (s.regions.len - old_regions) as u64 * REGION_CHARGE + (s.slots.len - old_slots) as u64 * SLOT_CHARGE;
    for lane in COUNT { built += (current[lane] - old_lengths[lane]) as u64 * UNITS[lane]; }
    assert(built <= fresh);
    return if built == fresh { 0 } else { gs_memory::discard_retained(b,owner,gs_memory::METADATA,fresh - built) };
}
fn copy_region<T,C,Poll>(arena: T[>..]&, source: const T[:], region: Region&, target_capacity: i64, unit: u64,
    zero: T, meter: gs_work::Meter&, context: C&) {
    if meter.status != 0 { return; }
    let existing = region.capacity;
    for j in min(existing,source.len) {
        if !gs_work::spend(meter,context,1,Poll) { return; }
        arena[region.offset + j] = source[j];
    }
    for j in existing..target_capacity {
        if !gs_work::spend(meter,context,1,Poll) { return; }
        arena.push(if j < source.len { source[j] } else { zero });
        region.capacity += 1; region.charge += unit;
    }
}
fn install_metered<C,Poll>(s: Store&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    plan: const gs_relational::View&, meter: gs_work::Meter&, context: C&) -> Result {
    if !valid(s,b) || gs_memory::connection_index(b,owner) < 0 { return Result { status: gs_memory::MISUSE }; }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    let lengths = lane_lengths(plan); let old_lengths = lane_lengths(s);
    let old_slots = s.slots.len; let old_regions = s.regions.len;
    let physical = gs_memory::retained_owner(b,owner);
    var chosen: i64[26] = [-1;26]; var capacities: i64[26] = [0;26]; var slot: i64 = -1;
    for i in s.slots.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if !s.slots[i].active && s.slots[i].generation < gs_memory::MAX_GENERATION { slot = i; break; }
    }
    var fresh: u64 = if slot < 0 { SLOT_CHARGE } else { 0 };
    var transfer: u64 = if slot >= 0 && !gs_memory::same_retained(s.slots[slot].charge_owner,physical) { SLOT_CHARGE } else { 0 };
    var work: u64 = 0;
    for lane in COUNT {
        let length = lengths[lane]; if length == 0 { continue; }
        if length < 0 || length as u64 > (gs_memory::MAX_LIMIT - REGION_CHARGE) / UNITS[lane] { return Result { status: gs_memory::LIMIT }; }
        var capacity: i64 = 1; while capacity < length { capacity *= 2; }
        var tail: i64 = -1;
        for i in s.regions.len {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            let r = s.regions[i]; if r.active || r.lane != lane { continue; }
            if r.offset + r.capacity == old_lengths[lane] { tail = i; }
            if r.capacity < length { continue; }
            let own = gs_memory::same_retained(r.charge_owner,physical); let previous = chosen[lane];
            if previous < 0 || (own && !gs_memory::same_retained(s.regions[previous].charge_owner,physical)) ||
               (own == gs_memory::same_retained(s.regions[previous].charge_owner,physical) && r.capacity < s.regions[previous].capacity) { chosen[lane] = i; }
        }
        if chosen[lane] < 0 { chosen[lane] = tail; }
        var existing: i64 = 0;
        if chosen[lane] >= 0 {
            let r = s.regions[chosen[lane]]; existing = r.capacity;
            if existing >= length { capacity = existing; }
            if !gs_memory::same_retained(r.charge_owner,physical) { transfer += r.charge; }
        } else { fresh += REGION_CHARGE; }
        let extra = capacity - existing;
        if capacity as u64 > (gs_memory::MAX_LIMIT - REGION_CHARGE) / UNITS[lane] ||
           old_lengths[lane] as u64 > gs_memory::MAX_LIMIT / UNITS[lane] - extra as u64 { return Result { status: gs_memory::LIMIT }; }
        capacities[lane] = capacity; fresh += extra as u64 * UNITS[lane];
        work += min(existing,length) as u64 + extra as u64;
    }
    let overhead = if b.accounts[owner.index].reservations < 0 && fresh != 0 { gs_memory::RESERVATION_CHARGE } else { 0 };
    let account .= b.accounts[owner.index];
    let category_left = account.limits.metadata - gs_memory::occupied(account.counters[gs_memory::METADATA]);
    let total_left = account.limits.total - gs_memory::total(account); let available = min(category_left,total_left);
    if fresh + transfer + overhead > available || fresh > gs_memory::MAX_LIMIT {
        return Result { status: gs_memory::LIMIT, required: fresh + transfer + overhead, available: available };
    }
    let runtime_left = gs_memory::runtime_available(b);
    if fresh + overhead > runtime_left { return Result { status: gs_memory::LIMIT, required: fresh + overhead, available: runtime_left }; }
    if work > meter.remaining { meter.status = gs_memory::LIMIT; return Result { status: meter.status, required: work, available: meter.remaining }; }
    if fresh != 0 {
        var reservation = gs_memory::reserve(b,owner,gs_memory::METADATA,fresh,0);
        if reservation.status != 0 { return Result { status: reservation.status, required: reservation.required, available: reservation.available }; }
        let status = gs_memory::commit(b,reservation.handle);
        if status != 0 { return Result { status: status, cleanup_status: gs_memory::release_reservation(b,reservation.handle) }; }
    }
    if slot < 0 { slot = s.slots.len; s.slots.push(Slot { charge_owner: physical }); }
    else if !gs_memory::same_retained(s.slots[slot].charge_owner,physical) {
        let status = gs_memory::transfer_retained(b,s.slots[slot].charge_owner,gs_memory::METADATA,owner,gs_memory::METADATA,SLOT_CHARGE);
        if status != 0 { return Result { status: status, cleanup_status: discard_unbuilt(s,b,owner,old_lengths,old_regions,old_slots,fresh) }; }
        s.slots[slot].charge_owner = physical;
    }
    for lane in COUNT {
        if lengths[lane] == 0 { continue; }
        if chosen[lane] < 0 {
            chosen[lane] = s.regions.len;
            s.regions.push(Region { lane: lane, offset: old_lengths[lane], charge: REGION_CHARGE, charge_owner: physical });
        } else if !gs_memory::same_retained(s.regions[chosen[lane]].charge_owner,physical) {
            let r = s.regions[chosen[lane]];
            let status = gs_memory::transfer_retained(b,r.charge_owner,gs_memory::METADATA,owner,gs_memory::METADATA,r.charge);
            if status != 0 { return Result { status: status, cleanup_status: discard_unbuilt(s,b,owner,old_lengths,old_regions,old_slots,fresh) }; }
            s.regions[chosen[lane]].charge_owner = physical;
        }
    }
    if lengths[0] != 0 { copy_region(s.nodes,plan.nodes,s.regions[chosen[0]],capacities[0],UNITS[0],gs_relational::Node {},meter,context,Poll); }
    if lengths[1] != 0 { copy_region(s.fields,plan.fields,s.regions[chosen[1]],capacities[1],UNITS[1],gs_relational::Field {},meter,context,Poll); }
    if lengths[2] != 0 { copy_region(s.operands,plan.operands,s.regions[chosen[2]],capacities[2],UNITS[2],gs_relational::Operand {},meter,context,Poll); }
    if lengths[3] != 0 { copy_region(s.expressions,plan.expressions,s.regions[chosen[3]],capacities[3],UNITS[3],gs_relational::Expression {},meter,context,Poll); }
    if lengths[4] != 0 { copy_region(s.instructions,plan.instructions,s.regions[chosen[4]],capacities[4],UNITS[4],gs_expression::Instruction {},meter,context,Poll); }
    if lengths[5] != 0 { copy_region(s.register_types,plan.register_types,s.regions[chosen[5]],capacities[5],UNITS[5],gs_value::Type {},meter,context,Poll); }
    if lengths[6] != 0 { copy_region(s.constants,plan.constants,s.regions[chosen[6]],capacities[6],UNITS[6],gs_relational::Constant {},meter,context,Poll); }
    if lengths[7] != 0 { copy_region(s.parameters,plan.parameters,s.regions[chosen[7]],capacities[7],UNITS[7],gs_relational::Parameter {},meter,context,Poll); }
    if lengths[8] != 0 { copy_region(s.sources,plan.sources,s.regions[chosen[8]],capacities[8],UNITS[8],gs_relational::Source {},meter,context,Poll); }
    if lengths[9] != 0 { copy_region(s.values,plan.values,s.regions[chosen[9]],capacities[9],UNITS[9],gs_relational::Values {},meter,context,Poll); }
    if lengths[10] != 0 { copy_region(s.projections,plan.projections,s.regions[chosen[10]],capacities[10],UNITS[10],gs_relational::Projection {},meter,context,Poll); }
    if lengths[11] != 0 { copy_region(s.joins,plan.joins,s.regions[chosen[11]],capacities[11],UNITS[11],gs_relational::Join {},meter,context,Poll); }
    if lengths[12] != 0 { copy_region(s.groups,plan.groups,s.regions[chosen[12]],capacities[12],UNITS[12],gs_relational::Group {},meter,context,Poll); }
    if lengths[13] != 0 { copy_region(s.aggregates,plan.aggregates,s.regions[chosen[13]],capacities[13],UNITS[13],gs_relational::Aggregate {},meter,context,Poll); }
    if lengths[14] != 0 { copy_region(s.order_terms,plan.order_terms,s.regions[chosen[14]],capacities[14],UNITS[14],gs_relational::OrderTerm {},meter,context,Poll); }
    if lengths[15] != 0 { copy_region(s.sorts,plan.sorts,s.regions[chosen[15]],capacities[15],UNITS[15],gs_relational::Sort {},meter,context,Poll); }
    if lengths[16] != 0 { copy_region(s.limits,plan.limits,s.regions[chosen[16]],capacities[16],UNITS[16],gs_relational::Limit {},meter,context,Poll); }
    if lengths[17] != 0 { copy_region(s.sets,plan.sets,s.regions[chosen[17]],capacities[17],UNITS[17],gs_relational::SetOperation {},meter,context,Poll); }
    if lengths[18] != 0 { copy_region(s.windows,plan.windows,s.regions[chosen[18]],capacities[18],UNITS[18],gs_relational::Window {},meter,context,Poll); }
    if lengths[19] != 0 { copy_region(s.window_calls,plan.window_calls,s.regions[chosen[19]],capacities[19],UNITS[19],gs_relational::WindowCall {},meter,context,Poll); }
    if lengths[20] != 0 { copy_region(s.ctes,plan.ctes,s.regions[chosen[20]],capacities[20],UNITS[20],gs_relational::Cte {},meter,context,Poll); }
    if lengths[21] != 0 { copy_region(s.cte_reads,plan.cte_reads,s.regions[chosen[21]],capacities[21],UNITS[21],gs_relational::CteRead {},meter,context,Poll); }
    if lengths[22] != 0 { copy_region(s.subqueries,plan.subqueries,s.regions[chosen[22]],capacities[22],UNITS[22],gs_relational::Subquery {},meter,context,Poll); }
    if lengths[23] != 0 { copy_region(s.host_calls,plan.host_calls,s.regions[chosen[23]],capacities[23],UNITS[23],gs_relational::HostCall {},meter,context,Poll); }
    if lengths[24] != 0 { copy_region(s.ids,plan.ids,s.regions[chosen[24]],capacities[24],UNITS[24],0 as i64,meter,context,Poll); }
    if lengths[25] != 0 { copy_region(s.bytes,plan.bytes,s.regions[chosen[25]],capacities[25],UNITS[25],0 as u8,meter,context,Poll); }
    if meter.status != 0 { return Result { status: meter.status, cleanup_status: discard_unbuilt(s,b,owner,old_lengths,old_regions,old_slots,fresh) }; }
    var live = SLOT_CHARGE;
    for lane in COUNT { if chosen[lane] >= 0 { live += lengths[lane] as u64 * UNITS[lane] + REGION_CHARGE; } }
    let status = gs_memory::reuse_live(b,owner,gs_memory::METADATA,live);
    if status != 0 { return Result { status: status, cleanup_status: discard_unbuilt(s,b,owner,old_lengths,old_regions,old_slots,fresh) }; }
    for lane in COUNT { if chosen[lane] >= 0 { s.regions[chosen[lane]].active = true; } }
    let generation = s.slots[slot].generation + 1;
    s.slots[slot] = Slot { generation: generation, active: true, owner: owner, charge_owner: physical,
        root: plan.root, schema_epoch: plan.schema_epoch, function_epoch: plan.function_epoch, regions: chosen, lengths: lengths };
    return Result { handle: Handle { s.identity, owner, slot, generation } };
}
fn install(s: Store&, b: gs_memory::Broker&, owner: gs_memory::Handle, plan: const gs_relational::View&) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return install_metered(s,b,owner,plan,meter,context,gs_work::uninterrupted);
}
// Scope order follows https://doc.rust-lang.org/reference/destructors.html :
// logical retirement cannot reclaim a still-live owning array's capacity.
// Declare receipts outside Store's scope, retire inside, then finish afterward.
// Only numeric charges cross that boundary; O(regions + slots) work/storage.
struct Receipt { owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {}, bytes: u64 = 0 }
struct Receipts {
    identity: u64 = 0, broker: u64 = 0, retired: bool = false, closed: bool = false,
    entries: Receipt[>..] = []
}
fn retire(s: Store&, b: gs_memory::Broker&, receipts: Receipts&) -> i32 {
    if s.closed {
        return if receipts.identity == s.identity && receipts.broker == b.identity && receipts.retired { 0 } else { gs_memory::MISUSE };
    }
    if !valid(s,b) || receipts.identity != 0 || receipts.entries.len != 0 { return gs_memory::MISUSE; }
    for slot in s.slots { if slot.active { return gs_memory::BUSY; } }
    receipts.identity = s.identity; receipts.broker = b.identity;
    // Region/slot padded charges include their external numeric receipt. There
    // is no new broker admission, payload copy, truncation or early discard.
    for region in s.regions { receipts.entries.push(Receipt { region.charge_owner,region.charge }); }
    for slot in s.slots { receipts.entries.push(Receipt { slot.charge_owner,SLOT_CHARGE }); }
    receipts.entries.push(Receipt { s.charge_owner,ROOT_CHARGE });
    receipts.retired = true; s.closed = true; return 0;
}
fn finish_after_scope(receipts: Receipts&, b: gs_memory::Broker&) -> i32 {
    if receipts.identity == 0 || receipts.broker != b.identity || !receipts.retired { return gs_memory::MISUSE; }
    if receipts.closed { return 0; }
    while receipts.entries.len != 0 {
        let receipt = receipts.entries[receipts.entries.len - 1];
        let status = gs_memory::discard_retained_owner(b,receipt.owner,gs_memory::METADATA,receipt.bytes);
        if status != 0 { return status; }
        receipts.entries.pop();
    }
    receipts.closed = true; return 0;
}
