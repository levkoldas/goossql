import .schema_ddl;
import .vector_pool;
namespace gs_ddl_store;

// Segregated power-of-two regions use the existing typed allocator:
// https://gee.cs.oswego.edu/dl/html/malloc.html
// Install O(live bytes + columns + constraints + indexes + allocations),
// lookup/release O(1), retire O(slot high water), teardown O(region high water).
// Free slots and size-class regions are selected without an accumulating scan.
// Sequential reuse retains only geometric size-class high water. No compiler,
// AST, Blueprint root or borrowed semantic View is retained in a slot.
// Views are short-lived: do not cache across pool mutation, or install a View
// borrowed from the same pool. Receipts outlive the WHOLE Pool owner scope.
const SLOT_CHARGE: u64 = 2048;
struct Handle { pool: u64 = 0, index: i64 = -1, generation: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {} }
struct Result { status: i32 = 0, cleanup_status: i32 = 0, handle: Handle = Handle {} }
struct Slot {
    active: bool = false, ready: bool = false, generation: u64 = 0, next_free: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {}, physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    regions: gs_vector_pool::Region[5] = [gs_vector_pool::Region {};5],
    session: gs_catalog::Session = gs_catalog::Session {},
    object: u64 = 0, next_object: u64 = 0, first_new: u64 = 0,
    table_name: gs_catalog::Span = gs_catalog::Span {}, definition: gs_catalog::Span = gs_catalog::Span {},
    layouts: gs_catalog::Span = gs_catalog::Span {}, root: u64 = 0, next_row: u64 = 1, version: u32 = 1,
    result: gs_schema_ddl::Result = gs_schema_ddl::Result {}, kind: u16 = 0,
    action: u8 = gs_schema_ddl::REPLACE, metadata: gs_catalog::Span = gs_catalog::Span {}
}
struct Context {
    bytes: gs_vector_pool::Vector<u8>, columns: gs_vector_pool::Vector<gs_schema_ddl::Column>,
    constraints: gs_vector_pool::Vector<gs_schema_ddl::Constraint>, indexes: gs_vector_pool::Vector<gs_schema_ddl::Index>,
    allocations: gs_vector_pool::Vector<gs_schema_ddl::Allocation>
}
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false,
    free_slot: i64 = -1, next_generation: u64 = 1,
    byte_storage: gs_vector_pool::Storage<u8> = gs_vector_pool::Storage<u8> {},
    byte_index: gs_vector_pool::Index<u8> = gs_vector_pool::Index<u8> {},
    byte_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    column_storage: gs_vector_pool::Storage<gs_schema_ddl::Column> = gs_vector_pool::Storage<gs_schema_ddl::Column> {},
    column_index: gs_vector_pool::Index<gs_schema_ddl::Column> = gs_vector_pool::Index<gs_schema_ddl::Column> {},
    column_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    constraint_storage: gs_vector_pool::Storage<gs_schema_ddl::Constraint> = gs_vector_pool::Storage<gs_schema_ddl::Constraint> {},
    constraint_index: gs_vector_pool::Index<gs_schema_ddl::Constraint> = gs_vector_pool::Index<gs_schema_ddl::Constraint> {},
    constraint_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    index_storage: gs_vector_pool::Storage<gs_schema_ddl::Index> = gs_vector_pool::Storage<gs_schema_ddl::Index> {},
    index_index: gs_vector_pool::Index<gs_schema_ddl::Index> = gs_vector_pool::Index<gs_schema_ddl::Index> {},
    index_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    allocation_storage: gs_vector_pool::Storage<gs_schema_ddl::Allocation> = gs_vector_pool::Storage<gs_schema_ddl::Allocation> {},
    allocation_index: gs_vector_pool::Index<gs_schema_ddl::Allocation> = gs_vector_pool::Index<gs_schema_ddl::Allocation> {},
    allocation_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    slots: Slot[>..] = [], contexts: Context[>..] = []
}
root struct Accounting {
    bytes: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}, columns: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    constraints: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}, indexes: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    allocations: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}, slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}
}
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || identity > 2305843009213693951 ||
       gs_memory::connection_index(b,owner) < 0 { return gs_memory::MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return committed; }
    p.identity = identity; p.broker = b.identity;
    a.slots.identity = identity * 8; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner);
    var status = gs_vector_pool::init(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),a.bytes,b,owner,identity * 8 + 1,1,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.column_storage,p.column_index,p.column_registry),a.columns,b,owner,identity * 8 + 2,128,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.constraint_storage,p.constraint_index,p.constraint_registry),a.constraints,b,owner,identity * 8 + 3,128,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.index_storage,p.index_index,p.index_registry),a.indexes,b,owner,identity * 8 + 4,160,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.allocation_storage,p.allocation_index,p.allocation_registry),a.allocations,b,owner,identity * 8 + 5,32,gs_memory::METADATA);
    if status != 0 { return status; }
    p.ready = true; return 0;
}
fn index(p: const Pool&, b: const gs_memory::Broker&, h: Handle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || h.pool != p.identity || h.index < 0 || h.index >= p.slots.len ||
       gs_memory::connection_index(b,h.owner) < 0 { return -1; }
    let slot .= p.slots[h.index];
    return if slot.active && slot.generation == h.generation && gs_memory::same(slot.owner,h.owner) { h.index } else { -1 };
}
fn allocate(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> Result {
    if !p.ready || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 8 || a.slots.retired ||
       gs_memory::connection_index(b,owner) < 0 { return Result { status: gs_memory::MISUSE }; }
    if p.next_generation == gs_memory::MAX_GENERATION { return Result { status: gs_memory::LIMIT }; }
    var i = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if i < 0 {
        var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,SLOT_CHARGE,SLOT_CHARGE);
        if admission.status != 0 { return Result { status: admission.status }; }
        let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return Result { status: committed }; }
        i = p.slots.len; p.slots.push(Slot { physical: physical });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: SLOT_CHARGE, category: gs_memory::METADATA });
        p.contexts.push(Context {
            bytes: gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),owner,p.slots[i].regions[0]),
            columns: gs_vector_pool::vector(gs_vector_pool::lane(p.column_storage,p.column_index,p.column_registry),owner,p.slots[i].regions[1]),
            constraints: gs_vector_pool::vector(gs_vector_pool::lane(p.constraint_storage,p.constraint_index,p.constraint_registry),owner,p.slots[i].regions[2]),
            indexes: gs_vector_pool::vector(gs_vector_pool::lane(p.index_storage,p.index_index,p.index_registry),owner,p.slots[i].regions[3]),
            allocations: gs_vector_pool::vector(gs_vector_pool::lane(p.allocation_storage,p.allocation_index,p.allocation_registry),owner,p.slots[i].regions[4]) });
    } else {
        if !gs_memory::same_retained(p.slots[i].physical,physical) {
            let status = gs_memory::transfer_retained(b,p.slots[i].physical,gs_memory::METADATA,owner,gs_memory::METADATA,SLOT_CHARGE);
            if status != 0 { return Result { status: status }; }
            p.slots[i].physical = physical; a.slots.entries[i].owner = physical;
        }
        let reused = gs_memory::reuse_live(b,owner,gs_memory::METADATA,SLOT_CHARGE); if reused != 0 { return Result { status: reused }; }
        p.free_slot = p.slots[i].next_free;
        p.contexts[i].bytes.owner = owner; p.contexts[i].columns.owner = owner;
        p.contexts[i].constraints.owner = owner; p.contexts[i].indexes.owner = owner; p.contexts[i].allocations.owner = owner;
    }
    let generation = p.next_generation; p.next_generation += 1;
    p.slots[i].active = true; p.slots[i].ready = false; p.slots[i].owner = owner;
    p.slots[i].generation = generation; p.slots[i].next_free = -1;
    return Result { handle: Handle { p.identity,i,generation,owner } };
}
fn release(p: Pool&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; } let c .= p.contexts[i];
    p.slots[i].ready = false;
    var status = gs_vector_pool::release(c.bytes,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.columns,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.constraints,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.indexes,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.allocations,b); if status != 0 { return status; }
    status = gs_memory::release_live(b,h.owner,gs_memory::METADATA,SLOT_CHARGE); if status != 0 { return status; }
    p.slots[i].ready = false; p.slots[i].active = false; p.slots[i].next_free = p.free_slot; p.free_slot = i;
    h = Handle {}; return 0;
}
fn copy_metered<T,C,Poll>(target: gs_vector_pool::Vector<T>, receipts: gs_vector_pool::Receipts&, b: gs_memory::Broker&,
    source: const T[:], meter: gs_work::Meter&, context: C&) -> i32 {
    let status = gs_vector_pool::reserve_metered(target,receipts,b,source.len,meter,context,Poll); if status != 0 { return status; }
    for value in source {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        gs_vector_pool::push_reserved(target,value);
    }
    return 0;
}
fn install_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    source: gs_schema_ddl::View, meter: gs_work::Meter&, context: C&) -> Result {
    if !source.ready { return Result { status: gs_memory::MISUSE }; }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    let work = source.pool.len as u64 + source.columns.len as u64 + source.constraints.len as u64 +
        source.indexes.len as u64 + source.allocations.len as u64;
    if work > meter.remaining { meter.status = gs_memory::LIMIT; return Result { status: meter.status }; }
    var result = allocate(p,a,b,owner); if result.status != 0 { return result; }
    let c .= p.contexts[result.handle.index];
    var status = copy_metered(c.bytes,a.bytes,b,source.pool,meter,context,Poll);
    if status == 0 { status = copy_metered(c.columns,a.columns,b,source.columns,meter,context,Poll); }
    if status == 0 { status = copy_metered(c.constraints,a.constraints,b,source.constraints,meter,context,Poll); }
    if status == 0 { status = copy_metered(c.indexes,a.indexes,b,source.indexes,meter,context,Poll); }
    if status == 0 { status = copy_metered(c.allocations,a.allocations,b,source.allocations,meter,context,Poll); }
    if status != 0 { result.status = status; result.cleanup_status = release(p,b,result.handle); return result; }
    let slot .= p.slots[result.handle.index];
    slot.session = source.session; slot.object = source.object; slot.next_object = source.next_object; slot.first_new = source.first_new;
    slot.table_name = source.table_name; slot.definition = source.definition; slot.layouts = source.layouts;
    slot.root = source.root; slot.next_row = source.next_row; slot.version = source.version;
    slot.result = source.result; slot.kind = source.kind; slot.action = source.action; slot.metadata = source.metadata; slot.ready = true;
    return result;
}
// MISUSE leaves output untouched. No cached View participates in slot reuse.
fn empty(p: Pool&) -> gs_schema_ddl::View {
    assert(p.ready && !p.closed);
    return gs_schema_ddl::View { pool: p.byte_index.entries[0].values[..0],
        columns: p.column_index.entries[0].values[..0], constraints: p.constraint_index.entries[0].values[..0],
        indexes: p.index_index.entries[0].values[..0], allocations: p.allocation_index.entries[0].values[..0] };
}
fn view(p: Pool&, b: const gs_memory::Broker&, h: Handle, output: gs_schema_ddl::View&) -> i32 {
    let i = index(p,b,h); if i < 0 || !p.slots[i].ready { return gs_memory::MISUSE; }
    let slot .= p.slots[i]; let c .= p.contexts[i];
    output = gs_schema_ddl::View { pool: gs_vector_pool::items(c.bytes), columns: gs_vector_pool::items(c.columns),
        constraints: gs_vector_pool::items(c.constraints), indexes: gs_vector_pool::items(c.indexes), allocations: gs_vector_pool::items(c.allocations),
        session: slot.session, object: slot.object, next_object: slot.next_object, first_new: slot.first_new,
        table_name: slot.table_name, definition: slot.definition, layouts: slot.layouts, root: slot.root, next_row: slot.next_row,
        version: slot.version, result: slot.result, kind: slot.kind, ready: slot.ready, action: slot.action, metadata: slot.metadata };
    return 0;
}
fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 8 { return gs_memory::MISUSE; }
    for slot in p.slots { if slot.active { return gs_memory::BUSY; } }
    var status: i32 = 0;
    if p.byte_registry.identity != 0 && !p.byte_registry.closed { status = gs_vector_pool::retire(p.byte_registry,a.bytes,b); if status != 0 { return status; } }
    if p.column_registry.identity != 0 && !p.column_registry.closed { status = gs_vector_pool::retire(p.column_registry,a.columns,b); if status != 0 { return status; } }
    if p.constraint_registry.identity != 0 && !p.constraint_registry.closed { status = gs_vector_pool::retire(p.constraint_registry,a.constraints,b); if status != 0 { return status; } }
    if p.index_registry.identity != 0 && !p.index_registry.closed { status = gs_vector_pool::retire(p.index_registry,a.indexes,b); if status != 0 { return status; } }
    if p.allocation_registry.identity != 0 && !p.allocation_registry.closed { status = gs_vector_pool::retire(p.allocation_registry,a.allocations,b); if status != 0 { return status; } }
    a.slots.retired = true; p.closed = true; return 0;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    var status: i32 = 0;
    if a.bytes.identity != 0 && !a.bytes.closed { status = gs_vector_pool::finish_after_scope(a.bytes,b); if status != 0 { return status; } }
    if a.columns.identity != 0 && !a.columns.closed { status = gs_vector_pool::finish_after_scope(a.columns,b); if status != 0 { return status; } }
    if a.constraints.identity != 0 && !a.constraints.closed { status = gs_vector_pool::finish_after_scope(a.constraints,b); if status != 0 { return status; } }
    if a.indexes.identity != 0 && !a.indexes.closed { status = gs_vector_pool::finish_after_scope(a.indexes,b); if status != 0 { return status; } }
    if a.allocations.identity != 0 && !a.allocations.closed { status = gs_vector_pool::finish_after_scope(a.allocations,b); if status != 0 { return status; } }
    return gs_vector_pool::finish_after_scope(a.slots,b);
}
