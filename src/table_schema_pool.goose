import .table_schema;
import .vector_pool;
namespace gs_table_schema_pool;

// Segregated power-of-two typed storage follows vector_pool's allocator:
// https://gee.cs.oswego.edu/dl/html/malloc.html . Batch construction is
// O(sum(C*C + L*C*log(C)) + compiled instructions); view is O(1), release
// O(tables + installed programs), retirement O(chunks + slots). Sequential
// prepare/release retains size-class high water, never one root per prepare.
// Catalog bytes are BORROWED, not copied or owned here. The connection must
// pin the validated snapshot until release, and block DML/DDL while its result
// cursors are active. Close those cursors before releasing this batch. No view
// may survive release or root destruction; generation checks guard new views.
const SLOT_CHARGE: u64 = 4096;
struct Handle { pool: u64 = 0, index: i64 = -1, generation: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {} }
struct Result { status: i32 = 0, cleanup_status: i32 = 0, subcode: u32 = 0, object: u64 = 0, handle: Handle = Handle {} }
struct View { descriptors: const gs_table_schema::Descriptor[:] }
struct Slot {
    active: bool = false, published: bool = false, generation: u64 = 0, next_free: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {}, physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    live_bytes: u64 = 0, workspace: gs_host::Lease = gs_host::Lease {},
    regions: gs_vector_pool::Region[8] = [gs_vector_pool::Region {};8]
}
struct Context {
    descriptors: gs_vector_pool::Vector<gs_table_schema::Descriptor>,
    bindings: gs_vector_pool::Vector<gs_schema_compile::Binding>,
    defaults: gs_vector_pool::Vector<gs_value::Value>,
    columns: gs_vector_pool::Vector<gs_table_schema::Column>,
    layouts: gs_vector_pool::Vector<gs_table_schema::Physical>,
    ordinals: gs_vector_pool::Vector<i64>,
    targets: gs_vector_pool::Vector<gs_generated_row::Target>,
    order: gs_vector_pool::Vector<i64>,
}
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false,
    free_slot: i64 = -1, next_generation: u64 = 1,
    descriptors_storage: gs_vector_pool::Storage<gs_table_schema::Descriptor> = gs_vector_pool::Storage<gs_table_schema::Descriptor> {},
    descriptors_index: gs_vector_pool::Index<gs_table_schema::Descriptor> = gs_vector_pool::Index<gs_table_schema::Descriptor> {}, descriptors_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    bindings_storage: gs_vector_pool::Storage<gs_schema_compile::Binding> = gs_vector_pool::Storage<gs_schema_compile::Binding> {},
    bindings_index: gs_vector_pool::Index<gs_schema_compile::Binding> = gs_vector_pool::Index<gs_schema_compile::Binding> {}, bindings_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    defaults_storage: gs_vector_pool::Storage<gs_value::Value> = gs_vector_pool::Storage<gs_value::Value> {},
    defaults_index: gs_vector_pool::Index<gs_value::Value> = gs_vector_pool::Index<gs_value::Value> {}, defaults_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    columns_storage: gs_vector_pool::Storage<gs_table_schema::Column> = gs_vector_pool::Storage<gs_table_schema::Column> {},
    columns_index: gs_vector_pool::Index<gs_table_schema::Column> = gs_vector_pool::Index<gs_table_schema::Column> {}, columns_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    layouts_storage: gs_vector_pool::Storage<gs_table_schema::Physical> = gs_vector_pool::Storage<gs_table_schema::Physical> {},
    layouts_index: gs_vector_pool::Index<gs_table_schema::Physical> = gs_vector_pool::Index<gs_table_schema::Physical> {}, layouts_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    ordinals_storage: gs_vector_pool::Storage<i64> = gs_vector_pool::Storage<i64> {},
    ordinals_index: gs_vector_pool::Index<i64> = gs_vector_pool::Index<i64> {}, ordinals_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    targets_storage: gs_vector_pool::Storage<gs_generated_row::Target> = gs_vector_pool::Storage<gs_generated_row::Target> {},
    targets_index: gs_vector_pool::Index<gs_generated_row::Target> = gs_vector_pool::Index<gs_generated_row::Target> {}, targets_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    order_storage: gs_vector_pool::Storage<i64> = gs_vector_pool::Storage<i64> {},
    order_index: gs_vector_pool::Index<i64> = gs_vector_pool::Index<i64> {}, order_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    slots: Slot[>..] = [], contexts: Context[>..] = []
}
root struct Accounting {
    slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    descriptors: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    bindings: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    defaults: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    columns: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    layouts: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    ordinals: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    targets: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    order: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
}
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || identity > 1152921504606846975 || gs_memory::connection_index(b,owner) < 0 { return gs_memory::MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return committed; }
    p.identity = identity; p.broker = b.identity;
    a.slots.identity = identity * 16; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner);
    var status: i32 = 0;
    status = gs_vector_pool::init(gs_vector_pool::lane(p.descriptors_storage,p.descriptors_index,p.descriptors_registry),a.descriptors,b,owner,identity * 16 + 1,1024,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.bindings_storage,p.bindings_index,p.bindings_registry),a.bindings,b,owner,identity * 16 + 2,96,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.defaults_storage,p.defaults_index,p.defaults_registry),a.defaults,b,owner,identity * 16 + 3,128,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.columns_storage,p.columns_index,p.columns_registry),a.columns,b,owner,identity * 16 + 4,96,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.layouts_storage,p.layouts_index,p.layouts_registry),a.layouts,b,owner,identity * 16 + 5,32,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.ordinals_storage,p.ordinals_index,p.ordinals_registry),a.ordinals,b,owner,identity * 16 + 6,8,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.targets_storage,p.targets_index,p.targets_registry),a.targets,b,owner,identity * 16 + 7,128,gs_memory::METADATA); if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.order_storage,p.order_index,p.order_registry),a.order,b,owner,identity * 16 + 8,8,gs_memory::METADATA); if status != 0 { return status; }
    p.ready = true; return 0;
}
fn index(p: const Pool&, b: const gs_memory::Broker&, h: Handle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || h.pool != p.identity || h.index < 0 || h.index >= p.slots.len || gs_memory::connection_index(b,h.owner) < 0 { return -1; }
    let slot .= p.slots[h.index];
    return if slot.active && slot.generation == h.generation && gs_memory::same(slot.owner,h.owner) { h.index } else { -1 };
}
fn allocate(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> Result {
    if !p.ready || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 16 || a.slots.retired || gs_memory::connection_index(b,owner) < 0 { return Result { status: gs_memory::MISUSE }; }
    if p.next_generation == gs_vector_pool::MAX_GENERATION { return Result { status: gs_memory::LIMIT }; }
    var i = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if i < 0 {
        var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,SLOT_CHARGE,SLOT_CHARGE);
        if admission.status != 0 { return Result { status: admission.status }; }
        let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return Result { status: committed }; }
        i = p.slots.len; p.slots.push(Slot { physical: physical });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: SLOT_CHARGE });
        let descriptors = gs_vector_pool::vector(gs_vector_pool::lane(p.descriptors_storage,p.descriptors_index,p.descriptors_registry),owner,p.slots[i].regions[0]);
        let bindings = gs_vector_pool::vector(gs_vector_pool::lane(p.bindings_storage,p.bindings_index,p.bindings_registry),owner,p.slots[i].regions[1]);
        let defaults = gs_vector_pool::vector(gs_vector_pool::lane(p.defaults_storage,p.defaults_index,p.defaults_registry),owner,p.slots[i].regions[2]);
        let columns = gs_vector_pool::vector(gs_vector_pool::lane(p.columns_storage,p.columns_index,p.columns_registry),owner,p.slots[i].regions[3]);
        let layouts = gs_vector_pool::vector(gs_vector_pool::lane(p.layouts_storage,p.layouts_index,p.layouts_registry),owner,p.slots[i].regions[4]);
        let ordinals = gs_vector_pool::vector(gs_vector_pool::lane(p.ordinals_storage,p.ordinals_index,p.ordinals_registry),owner,p.slots[i].regions[5]);
        let targets = gs_vector_pool::vector(gs_vector_pool::lane(p.targets_storage,p.targets_index,p.targets_registry),owner,p.slots[i].regions[6]);
        let order = gs_vector_pool::vector(gs_vector_pool::lane(p.order_storage,p.order_index,p.order_registry),owner,p.slots[i].regions[7]);
        p.contexts.push(Context { descriptors: descriptors, bindings: bindings, defaults: defaults, columns: columns, layouts: layouts, ordinals: ordinals, targets: targets, order: order });
    } else {
        if !gs_memory::same_retained(p.slots[i].physical,physical) {
            let transferred = gs_memory::transfer_retained(b,p.slots[i].physical,gs_memory::METADATA,owner,gs_memory::METADATA,SLOT_CHARGE);
            if transferred != 0 { return Result { status: transferred }; }
            p.slots[i].physical = physical; a.slots.entries[i].owner = physical;
        }
        let reused = gs_memory::reuse_live(b,owner,gs_memory::METADATA,SLOT_CHARGE); if reused != 0 { return Result { status: reused }; }
        p.free_slot = p.slots[i].next_free;
        p.contexts[i].descriptors.owner = owner;
        p.contexts[i].bindings.owner = owner;
        p.contexts[i].defaults.owner = owner;
        p.contexts[i].columns.owner = owner;
        p.contexts[i].layouts.owner = owner;
        p.contexts[i].ordinals.owner = owner;
        p.contexts[i].targets.owner = owner;
        p.contexts[i].order.owner = owner;
    }
    p.slots[i].active = true; p.slots[i].published = false; p.slots[i].owner = owner;
    p.slots[i].generation = p.next_generation; p.next_generation += 1; p.slots[i].next_free = -1;
    return Result { handle: Handle { p.identity,i,p.slots[i].generation,owner } };
}
fn storage_bytes(need: gs_table_schema::Requirements) -> u64 {
    // Exactly these live elements, not another table or unused rounded capacity.
    return need.columns as u64 * (96 + 128 + 96) + need.layouts as u64 * 32 +
        (need.columns * need.layouts) as u64 * 8 + need.virtuals as u64 * (128 + 8);
}
fn fill_metered<T,C,Poll>(v: gs_vector_pool::Vector<T>, a: gs_vector_pool::Receipts&, b: gs_memory::Broker&,
    count: i64, value: T, meter: gs_work::Meter&, context: C&) -> i32 {
    let status = gs_vector_pool::reserve_metered(v,a,b,count,meter,context,Poll); if status != 0 { return status; }
    while v.len < count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        gs_vector_pool::push_reserved(v,value);
    }
    return 0;
}
fn release(p: Pool&, programs: gs_schema_program::Pool&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; }
    let descriptors = gs_vector_pool::items(p.contexts[i].descriptors);
    var status: i32 = 0;
    for j in descriptors.len {
        let cleaned = gs_table_schema::release(descriptors[j],programs,b);
        if status == 0 { status = cleaned; }
    }
    if status != 0 { return status; }
    if p.slots[i].workspace.active { status = gs_host::release(b,p.slots[i].workspace); if status != 0 { return status; } }
    // Drop descriptor borrows before returning the typed regions to the caches.
    status = gs_vector_pool::release(p.contexts[i].descriptors,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].bindings,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].defaults,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].columns,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].layouts,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].ordinals,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].targets,b); if status != 0 { return status; }
    status = gs_vector_pool::release(p.contexts[i].order,b); if status != 0 { return status; }
    if p.slots[i].live_bytes != 0 {
        status = gs_memory::release_live(b,h.owner,gs_memory::METADATA,p.slots[i].live_bytes); if status != 0 { return status; }
        p.slots[i].live_bytes = 0;
    }
    status = gs_memory::release_live(b,h.owner,gs_memory::METADATA,SLOT_CHARGE); if status != 0 { return status; }
    p.slots[i].active = false; p.slots[i].published = false; p.slots[i].next_free = p.free_slot; p.free_slot = i; h = Handle {}; return 0;
}
// IDs are consumed during prepare only: neither the parser nor its descriptor
// temporaries are retained. All backing vectors reach final size before any
// descriptor gets a slice, and never grow while a batch is published.
fn grow_workspace(p: Pool&, b: gs_memory::Broker&, h: Handle, bytes: u64) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; }
    let lease .= p.slots[i].workspace;
    if !lease.active { return gs_host::admit(b,h.owner,gs_memory::METADATA,bytes,lease).status; }
    if bytes <= lease.capacity { return 0; }
    let extra = bytes - lease.capacity;
    var admitted = gs_memory::reserve(b,h.owner,gs_memory::METADATA,extra,extra);
    if admitted.status != 0 { return admitted.status; }
    let status = gs_memory::commit(b,admitted.handle);
    if status != 0 { let cleaned = gs_memory::release_reservation(b,admitted.handle); return if cleaned != 0 { cleaned } else { status }; }
    lease.capacity += extra; return 0;
}
fn prepare_plan_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    schema: gs_catalog::View, db: i64, epoch: u64, plan: const gs_relational::View&, pager: gs_pager::Store&,
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, meter: gs_work::Meter&, context: C&) -> Result {
    if plan.schema_epoch != epoch || plan.root < 0 || plan.root >= plan.nodes.len { return Result { status: gs_memory::MISUSE }; }
    var result = allocate(p,a,b,owner); if result.status != 0 { return result; }
    let bytes = gs_parser::array_storage(plan.sources.len,0 as u64);
    result.status = grow_workspace(p,b,result.handle,bytes);
    if result.status == 0 {
        // This transient root is admitted by the slot's real workspace receipt.
        // It dies before that receipt is released, on every exit.
        var objects: u64[>..] = [];
        for node in plan.nodes {
            if node.kind != gs_relational::SCAN { continue; }
            if !gs_work::spend(meter,context,1,Poll) { result.status = meter.status; break; }
            if node.spec < 0 || node.spec >= plan.sources.len { result.status = gs_memory::MISUSE; break; }
            let object = plan.sources[node.spec].object_id; var found = false;
            for previous in objects {
                if !gs_work::spend(meter,context,1,Poll) { result.status = meter.status; break; }
                if previous == object { found = true; break; }
            }
            if result.status != 0 { break; }
            if !found { objects.push(object); }
        }
        if result.status == 0 {
            let prepared = prepare_owned_metered(p,a,b,owner,schema,db,epoch,objects,pager,programs,accounting,meter,context,result.handle,true,Poll);
            result.status = prepared.status; result.cleanup_status = prepared.cleanup_status;
        }
    }
    if p.slots[result.handle.index].workspace.active {
        let cleaned = gs_host::release(b,p.slots[result.handle.index].workspace);
        if result.status == 0 { result.status = cleaned; } else if result.cleanup_status == 0 { result.cleanup_status = cleaned; }
    }
    if result.status != 0 {
        let cleaned = release(p,programs,b,result.handle); if result.cleanup_status == 0 { result.cleanup_status = cleaned; }
    }
    return result;
}
fn prepare_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    schema: gs_catalog::View, db: i64, epoch: u64, objects: const u64[:], pager: gs_pager::Store&,
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, meter: gs_work::Meter&, context: C&) -> Result {
    return prepare_owned_metered(p,a,b,owner,schema,db,epoch,objects,pager,programs,accounting,meter,context,Handle {},false,Poll);
}
fn prepare_owned_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    schema: gs_catalog::View, db: i64, epoch: u64, objects: const u64[:], pager: gs_pager::Store&,
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, meter: gs_work::Meter&, context: C&,
    prepared: Handle, borrowed_workspace: bool) -> Result {
    if epoch == 0 || !gs_pager::valid(pager,db) || !gs_memory::same(owner,pager.databases[db].owner) { return Result { status: gs_memory::MISUSE }; }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    var counts: i64[4] = [0;4]; var live: u64 = 0; var workspace: u64 = 0;
    if objects.len as u64 > gs_memory::MAX_LIMIT / 1024 { return Result { status: gs_memory::LIMIT }; }
    for object in objects {
        let need = gs_table_schema::requirements(schema,object,meter,context,Poll);
        if need.status != 0 { return Result { status: need.status }; }
        let bytes = storage_bytes(need);
        if bytes > gs_memory::MAX_LIMIT - live { return Result { status: gs_memory::LIMIT }; }
        live += bytes;
        counts[0] += need.columns; counts[1] += need.layouts; counts[2] += need.columns * need.layouts; counts[3] += need.virtuals;
        let covered = if bytes < need.bytes { bytes } else { need.bytes };
        let missing = need.bytes - covered;
        let scratch = if missing > 65536 { missing } else { 65536 };
        if scratch > workspace { workspace = scratch; }
    }
    let descriptor_bytes = objects.len as u64 * 1024;
    if descriptor_bytes > gs_memory::MAX_LIMIT - live { return Result { status: gs_memory::LIMIT }; }
    live += descriptor_bytes;
    var result = if prepared.pool == 0 { allocate(p,a,b,owner) } else { Result { handle: prepared } };
    if result.status != 0 { return result; }
    let i = result.handle.index; let c .= p.contexts[i]; var status: i32 = 0;
    status = gs_vector_pool::reserve_metered(c.descriptors,a.descriptors,b,objects.len,meter,context,Poll);
    if status == 0 { status = fill_metered(c.bindings,a.bindings,b,counts[0],gs_schema_compile::Binding {},meter,context,Poll); }
    if status == 0 { status = fill_metered(c.defaults,a.defaults,b,counts[0],gs_value::Value {},meter,context,Poll); }
    if status == 0 { status = fill_metered(c.columns,a.columns,b,counts[0],gs_table_schema::Column {},meter,context,Poll); }
    if status == 0 { status = fill_metered(c.layouts,a.layouts,b,counts[1],gs_table_schema::Physical {},meter,context,Poll); }
    if status == 0 { status = fill_metered(c.ordinals,a.ordinals,b,counts[2],-1 as i64,meter,context,Poll); }
    if status == 0 { status = fill_metered(c.targets,a.targets,b,counts[3],gs_generated_row::Target {},meter,context,Poll); }
    if status == 0 { status = fill_metered(c.order,a.order,b,counts[3],0 as i64,meter,context,Poll); }
    if status == 0 { status = gs_memory::reuse_live(b,owner,gs_memory::METADATA,live); if status == 0 { p.slots[i].live_bytes = live; } }
    if status == 0 && workspace != 0 {
        let retained = if borrowed_workspace { p.slots[i].workspace.capacity } else { 0 as u64 };
        if workspace > gs_memory::MAX_LIMIT - retained { status = gs_memory::LIMIT; }
        else { status = grow_workspace(p,b,result.handle,workspace + retained); }
    }
    if status == 0 {
        let bindings = gs_vector_pool::items(c.bindings); let defaults = gs_vector_pool::items(c.defaults);
        let columns = gs_vector_pool::items(c.columns); let layouts = gs_vector_pool::items(c.layouts);
        let ordinals = gs_vector_pool::items(c.ordinals); let targets = gs_vector_pool::items(c.targets); let order = gs_vector_pool::items(c.order);
        var at: i64[4] = [0;4];
        for object in objects {
            let need = gs_table_schema::requirements(schema,object,meter,context,Poll);
            if need.status != 0 { status = need.status; break; }
            let column_end = at[0] + need.columns; let layout_end = at[1] + need.layouts;
            let ordinal_end = at[2] + need.columns * need.layouts; let virtual_end = at[3] + need.virtuals;
            // Commit through the owning lane, not a generic Vector parameter:
            // these storage slices belong to this same flat Pool root.
            let slot = c.descriptors.region.slot;
            assert(slot >= 0 && c.descriptors.len < gs_vector_pool::capacity(c.descriptors));
            p.descriptors_index.entries[slot].values.push(gs_table_schema::Descriptor { object: object, db: db, epoch: epoch, owner: owner,
                tree: gs_btree::Tree {}, storage: gs_table_schema::Storage {
                    bindings: bindings[at[0]..column_end], defaults: defaults[at[0]..column_end], columns: columns[at[0]..column_end],
                    layouts: layouts[at[1]..layout_end], ordinals: ordinals[at[2]..ordinal_end], targets: targets[at[3]..virtual_end], order: order[at[3]..virtual_end] }, catalog: schema });
            c.descriptors.region.length += 1;
            // This composite lease represents actual same-owner METADATA:
            // this descriptor's live typed elements plus the scoped workspace.
            // It is never released as a lease: its two real receipts are below.
            let admitted = gs_host::Lease { owner: owner, category: gs_memory::METADATA,
                capacity: storage_bytes(need) + p.slots[i].workspace.capacity, active: true };
            let populated = gs_table_schema::populate_metered(schema,gs_vector_pool::items(c.descriptors)[c.descriptors.len - 1],
                defaults[at[0]..column_end],columns[at[0]..column_end],pager,b,admitted,programs,accounting,meter,context,Poll);
            status = populated.status;
            if populated.cleanup_status != 0 { result.cleanup_status = populated.cleanup_status; }
            if status != 0 { result.subcode = populated.subcode; result.object = object; break; }
            at[0] = column_end; at[1] = layout_end; at[2] = ordinal_end; at[3] = virtual_end;
        }
    }
    // populate's transient compilation/DFS frame has exited. Descriptor backing
    // remains charged to the typed lane receipts until the entire Pool dies.
    if !borrowed_workspace && p.slots[i].workspace.active {
        let cleaned = gs_host::release(b,p.slots[i].workspace);
        if status == 0 { status = cleaned; } else if result.cleanup_status == 0 { result.cleanup_status = cleaned; }
    }
    if status != 0 {
        result.status = status; if borrowed_workspace { return result; }
        let cleaned = release(p,programs,b,result.handle);
        if result.cleanup_status == 0 { result.cleanup_status = cleaned; }
        return result;
    }
    p.slots[i].published = true; return result;
}
fn empty(p: const Pool&) -> View {
    assert(p.ready && !p.closed); return View { descriptors: p.descriptors_index.entries[0].values[..] };
}
fn view(p: const Pool&, b: const gs_memory::Broker&, h: Handle, output: View&) -> i32 {
    let i = index(p,b,h); if i < 0 || !p.slots[i].published { return gs_memory::MISUSE; }
    output = View { descriptors: gs_vector_pool::items(p.contexts[i].descriptors) }; return 0;
}
fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity { return gs_memory::MISUSE; }
    for slot in p.slots { if slot.active { return gs_memory::BUSY; } }
    var status: i32 = 0;
    if p.descriptors_registry.identity != 0 && !p.descriptors_registry.closed { status = gs_vector_pool::retire(p.descriptors_registry,a.descriptors,b); if status != 0 { return status; } }
    if p.bindings_registry.identity != 0 && !p.bindings_registry.closed { status = gs_vector_pool::retire(p.bindings_registry,a.bindings,b); if status != 0 { return status; } }
    if p.defaults_registry.identity != 0 && !p.defaults_registry.closed { status = gs_vector_pool::retire(p.defaults_registry,a.defaults,b); if status != 0 { return status; } }
    if p.columns_registry.identity != 0 && !p.columns_registry.closed { status = gs_vector_pool::retire(p.columns_registry,a.columns,b); if status != 0 { return status; } }
    if p.layouts_registry.identity != 0 && !p.layouts_registry.closed { status = gs_vector_pool::retire(p.layouts_registry,a.layouts,b); if status != 0 { return status; } }
    if p.ordinals_registry.identity != 0 && !p.ordinals_registry.closed { status = gs_vector_pool::retire(p.ordinals_registry,a.ordinals,b); if status != 0 { return status; } }
    if p.targets_registry.identity != 0 && !p.targets_registry.closed { status = gs_vector_pool::retire(p.targets_registry,a.targets,b); if status != 0 { return status; } }
    if p.order_registry.identity != 0 && !p.order_registry.closed { status = gs_vector_pool::retire(p.order_registry,a.order,b); if status != 0 { return status; } }
    a.slots.retired = true; p.closed = true; return 0;
}
// Accounting contains numbers only and must outlive the entire flat Pool root,
// including contexts, reference indexes, catalog views and every consumer view.
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    var status: i32 = 0;
    if a.descriptors.identity != 0 && !a.descriptors.closed { status = gs_vector_pool::finish_after_scope(a.descriptors,b); if status != 0 { return status; } }
    if a.bindings.identity != 0 && !a.bindings.closed { status = gs_vector_pool::finish_after_scope(a.bindings,b); if status != 0 { return status; } }
    if a.defaults.identity != 0 && !a.defaults.closed { status = gs_vector_pool::finish_after_scope(a.defaults,b); if status != 0 { return status; } }
    if a.columns.identity != 0 && !a.columns.closed { status = gs_vector_pool::finish_after_scope(a.columns,b); if status != 0 { return status; } }
    if a.layouts.identity != 0 && !a.layouts.closed { status = gs_vector_pool::finish_after_scope(a.layouts,b); if status != 0 { return status; } }
    if a.ordinals.identity != 0 && !a.ordinals.closed { status = gs_vector_pool::finish_after_scope(a.ordinals,b); if status != 0 { return status; } }
    if a.targets.identity != 0 && !a.targets.closed { status = gs_vector_pool::finish_after_scope(a.targets,b); if status != 0 { return status; } }
    if a.order.identity != 0 && !a.order.closed { status = gs_vector_pool::finish_after_scope(a.order,b); if status != 0 { return status; } }
    return gs_vector_pool::finish_after_scope(a.slots,b);
}
