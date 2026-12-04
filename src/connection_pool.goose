import .runtime;
import .connection_io;
import .query_source;
import .host_pool;
import .schema_verify;
import .temporary;
import .transaction_pool;
import .statement_options;
namespace gs_connection_pool;

// Reuse the runtime's token directory and vector_pool's segregated typed
// capacity, rather than allocating connection-sized holes for statement slots.
// https://gee.cs.oswego.edu/dl/html/malloc.html
// Handle lookup/release O(1); capacity growth O(added elements), amortized O(1)
// append. Retained charges survive logical close until the flat owner dies.
const SLOT_CHARGE: u64 = 8192;
const ENTRY_BYTES: u64 = 64;
struct Handle {
    pool: u64 = 0, index: i64 = -1, generation: u64 = 0,
    owner: gs_memory::Handle = gs_memory::Handle {}
}
struct Result { status: i32 = 0, handle: Handle = Handle {} }
struct Slot {
    active: bool = false, generation: u64 = 0, next_free: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {}, physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    entries: gs_vector_pool::Region = gs_vector_pool::Region {}, bytes: gs_vector_pool::Region = gs_vector_pool::Region {}
}
struct Context {
    public_handle: gs_runtime::Handle = gs_runtime::Handle {},
    database: i64 = -1, memory: bool = true, retiring: bool = false,
    native: gs_connection_io::Context = gs_connection_io::Context {},
    session: gs_catalog::Session = gs_catalog::Session {},
    work: gs_work::Meter = gs_work::Meter {}, polling: gs_polling::Native = gs_polling::Native {},
    io: gs_native::IOBudget = gs_native::IOBudget {}, verify: gs_schema_verify::Context = gs_schema_verify::Context {},
    quota: gs_temporary::Quota = gs_temporary::Quota {},
    temporary_directory: u64 = 0, temporary_pending: u64 = 0,
    alias_lease: gs_host::Lease = gs_host::Lease {},
    transaction: gs_transaction_pool::Handle = gs_transaction_pool::Handle {},
    statement_options: gs_statement_options::Options = gs_statement_options::Options {},
    cache: gs_catalog::Cache,
    hosts: gs_host_pool::Handle = gs_host_pool::Handle {}
}
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false,
    free_slot: i64 = -1, next_generation: u64 = 1,
    entry_storage: gs_vector_pool::Storage<gs_catalog::Entry> = gs_vector_pool::Storage<gs_catalog::Entry> {},
    entry_index: gs_vector_pool::Index<gs_catalog::Entry> = gs_vector_pool::Index<gs_catalog::Entry> {},
    entry_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    byte_storage: gs_vector_pool::Storage<u8> = gs_vector_pool::Storage<u8> {},
    byte_index: gs_vector_pool::Index<u8> = gs_vector_pool::Index<u8> {},
    byte_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    slots: Slot[>..] = [], contexts: Context[>..] = []
}
root struct Accounting {
    entries: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    bytes: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}
}
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || identity > 4611686018427387903 ||
       gs_memory::connection_index(b,owner) < 0 { return gs_memory::MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return committed; }
    p.identity = identity; p.broker = b.identity;
    a.slots.identity = identity * 4; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner);
    var status = gs_vector_pool::init(gs_vector_pool::lane(p.entry_storage,p.entry_index,p.entry_registry),
        a.entries,b,owner,identity * 4 + 1,ENTRY_BYTES,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),
        a.bytes,b,owner,identity * 4 + 2,1,gs_memory::METADATA);
    if status != 0 { return status; }
    p.ready = true; return 0;
}
fn connection_index(p: const Pool&, b: const gs_memory::Broker&, handle: Handle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || handle.pool != p.identity || handle.index < 0 ||
       handle.index >= p.slots.len || gs_memory::connection_index(b,handle.owner) < 0 { return -1; }
    let slot .= p.slots[handle.index];
    return if slot.active && slot.generation == handle.generation && gs_memory::same(slot.owner,handle.owner) { handle.index } else { -1 };
}
fn cache_view(p: Pool&, index: i64) -> gs_catalog::Cache {
    let owner = p.slots[index].owner;
    let entries = gs_vector_pool::vector(gs_vector_pool::lane(p.entry_storage,p.entry_index,p.entry_registry),owner,p.slots[index].entries);
    let bytes = gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),owner,p.slots[index].bytes);
    return gs_catalog::Cache { entries: gs_vector_pool::items(entries), bytes: gs_vector_pool::items(bytes) };
}
fn refresh_cache(p: Pool&, index: i64) {
    let fresh = cache_view(p,index);
    p.contexts[index].cache.entries = fresh.entries;
    p.contexts[index].cache.bytes = fresh.bytes;
}
fn allocate(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> Result {
    if !p.ready || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 4 || a.slots.retired || a.slots.closed ||
       a.entries.identity != p.entry_registry.identity || a.bytes.identity != p.byte_registry.identity ||
       a.entries.retired || a.bytes.retired || a.entries.closed || a.bytes.closed || gs_memory::connection_index(b,owner) < 0 {
        return Result { status: gs_memory::MISUSE };
    }
    if p.next_generation == 0 { return Result { status: gs_memory::LIMIT }; }
    var index = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if index < 0 {
        if p.slots.len as u64 >= gs_memory::MAX_LIMIT / SLOT_CHARGE { return Result { status: gs_memory::LIMIT }; }
        var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,SLOT_CHARGE,SLOT_CHARGE);
        if admission.status != 0 { return Result { status: admission.status }; }
        let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return Result { status: committed }; }
        index = p.slots.len; p.slots.push(Slot { physical: physical }); p.contexts.push(Context { cache: cache_view(p,index) });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: SLOT_CHARGE, category: gs_memory::METADATA });
    } else {
        if !gs_memory::same_retained(p.slots[index].physical,physical) {
            let capacity = SLOT_CHARGE + (if p.contexts[index].quota.charged { gs_temporary::QUOTA_CHARGE } else { 0 as u64 });
            let transferred = gs_memory::transfer_retained(b,p.slots[index].physical,gs_memory::METADATA,owner,gs_memory::METADATA,capacity);
            if transferred != 0 { return Result { status: transferred }; }
            p.slots[index].physical = physical; a.slots.entries[index].owner = physical;
        }
        let reused = gs_memory::reuse_live(b,owner,gs_memory::METADATA,SLOT_CHARGE);
        if reused != 0 { return Result { status: reused }; }
        let quota = p.contexts[index].quota;
        p.free_slot = p.slots[index].next_free; p.contexts[index] = Context { cache: cache_view(p,index) };
        p.contexts[index].quota = quota; p.contexts[index].quota.owner = owner;
    }
    let generation = p.next_generation;
    p.next_generation = if generation == gs_vector_pool::MAX_GENERATION { 0 } else { generation + 1 };
    p.slots[index].active = true; p.slots[index].generation = generation; p.slots[index].owner = owner; p.slots[index].next_free = -1;
    refresh_cache(p,index);
    return Result { handle: Handle { p.identity,index,generation,owner } };
}
// Quota is part of this physical slot's lifetime, not each logical connection.
// Its retained receipt follows slot transfers and is reused after close.
fn init_quota(p: Pool&, a: Accounting&, b: gs_memory::Broker&, handle: Handle, identity: u64,
    limit: u64, descriptors: u64) -> i32 {
    let index = connection_index(p,b,handle);
    if index < 0 || a.slots.identity != p.identity * 4 || a.slots.retired || a.slots.closed { return gs_memory::MISUSE; }
    let charged = p.contexts[index].quota.charged;
    let status = gs_temporary::init_quota(b,handle.owner,p.contexts[index].quota,identity,limit,descriptors);
    if status == 0 && !charged { a.slots.entries[index].bytes += gs_temporary::QUOTA_CHARGE; }
    return status;
}
// Growth can be interrupted after reserving/filling either plane. Refresh both
// borrowed headers on every exit; old logical cache counts still describe the
// preserved prefix and no stale relocated pointer becomes SQL-visible.
fn capacity_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, handle: Handle, entries: i64, bytes: i64,
    meter: gs_work::Meter&, context: C&) -> i32 {
    let index = connection_index(p,b,handle);
    if index < 0 || entries < 0 || bytes < 0 || p.contexts[index].retiring || a.slots.retired || a.slots.closed { return gs_memory::MISUSE; }
    let entry_vector = gs_vector_pool::vector(gs_vector_pool::lane(p.entry_storage,p.entry_index,p.entry_registry),handle.owner,p.slots[index].entries);
    var status = gs_query_source::resize_metered(entry_vector,a.entries,b,entries,gs_catalog::Entry {},meter,context,Poll);
    refresh_cache(p,index); if status != 0 { return status; }
    let byte_vector = gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),handle.owner,p.slots[index].bytes);
    status = gs_query_source::resize_metered(byte_vector,a.bytes,b,bytes,0 as u8,meter,context,Poll);
    refresh_cache(p,index); return status;
}
fn lease(p: const Pool&, b: const gs_memory::Broker&, handle: Handle) -> gs_host::Lease {
    if connection_index(p,b,handle) < 0 { return gs_host::Lease {}; }
    return gs_host::Lease { owner: handle.owner, category: gs_memory::METADATA, capacity: SLOT_CHARGE, active: true };
}
fn release(p: Pool&, b: gs_memory::Broker&, handle: Handle&) -> i32 {
    let index = connection_index(p,b,handle); if index < 0 { return gs_memory::MISUSE; }
    let c .= p.contexts[index];
    if c.database >= 0 || gs_connection_io::resources(c.native) || c.hosts.pool != 0 || c.alias_lease.active || c.transaction.pool != 0 ||
       c.temporary_directory != 0 || c.temporary_pending != 0 || c.quota.identity != 0 || c.quota.metadata_live || c.quota.used != 0 || c.quota.descriptor_used != 0 { return gs_memory::BUSY; }
    c.retiring = true; c.cache.valid = false;
    let entries = gs_vector_pool::vector(gs_vector_pool::lane(p.entry_storage,p.entry_index,p.entry_registry),handle.owner,p.slots[index].entries);
    var status = gs_vector_pool::release(entries,b); refresh_cache(p,index); if status != 0 { return status; }
    let bytes = gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),handle.owner,p.slots[index].bytes);
    status = gs_vector_pool::release(bytes,b); refresh_cache(p,index); if status != 0 { return status; }
    status = gs_memory::release_live(b,handle.owner,gs_memory::METADATA,SLOT_CHARGE); if status != 0 { return status; }
    let quota = c.quota;
    p.contexts[index] = Context { cache: cache_view(p,index) }; p.contexts[index].quota = quota; p.slots[index].active = false;
    p.slots[index].next_free = p.free_slot; p.free_slot = index; handle = Handle {}; return 0;
}
fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 4 || a.slots.retired || a.slots.closed {
        return gs_memory::MISUSE;
    }
    for slot in p.slots { if slot.active { return gs_memory::BUSY; } }
    if p.entry_registry.identity != 0 && !p.entry_registry.closed {
        let status = gs_vector_pool::retire(p.entry_registry,a.entries,b); if status != 0 { return status; }
    }
    if p.byte_registry.identity != 0 && !p.byte_registry.closed {
        let status = gs_vector_pool::retire(p.byte_registry,a.bytes,b); if status != 0 { return status; }
    }
    a.slots.retired = true; p.closed = true; return 0;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if a.entries.identity != 0 && !a.entries.closed {
        let status = gs_vector_pool::finish_after_scope(a.entries,b); if status != 0 { return status; }
    }
    if a.bytes.identity != 0 && !a.bytes.closed {
        let status = gs_vector_pool::finish_after_scope(a.bytes,b); if status != 0 { return status; }
    }
    return gs_vector_pool::finish_after_scope(a.slots,b);
}
