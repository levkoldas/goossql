import .host;
namespace gs_host_pool;

// PDF §§8,20,22: generated fixed slots with a free list, as in
// https://www.gamedeveloper.com/programming/managing-decoupling-part-4-the-id-lookup-table .
// Registry handle lookup/reuse O(1); new slot O(1) amortized. Entry storage uses
// vector_pool's segregated caches (https://gee.cs.oswego.edu/dl/html/malloc.html):
// growth O(entries), amortized append O(1), release O(1), teardown O(chunks).
// Registry namespace IDs are caller-issued, strictly increasing within this
// pool scope. Slot generations and owner generations independently reject reuse.
const SLOT_CHARGE: u64 = 1024;
const ENTRY_BYTES: u64 = 192;
struct Handle {
    pool: u64 = 0, index: i64 = -1, generation: u64 = 0,
    owner: gs_memory::Handle = gs_memory::Handle {}
}
struct Result { status: i32 = 0, handle: Handle = Handle {} }
struct Slot {
    active: bool = false, generation: u64 = 0, next_free: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {},
    physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    entries: gs_vector_pool::Region = gs_vector_pool::Region {}
}
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false,
    free_slot: i64 = -1, next_generation: u64 = 1, last_identity: u64 = 0,
    entry_storage: gs_vector_pool::Storage<gs_host::Entry> = gs_vector_pool::Storage<gs_host::Entry> {},
    entry_index: gs_vector_pool::Index<gs_host::Entry> = gs_vector_pool::Index<gs_host::Entry> {},
    entry_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    slots: Slot[>..] = [], contexts: gs_host::Registry[>..] = []
}
// Numeric receipts must outlive Pool. Retire inside its scope, finish after the
// Pool (including persistent borrowed contexts and their indexes) is destroyed.
root struct Accounting {
    entries: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}
}
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    let guarded = gs_host_native::api_guard(); if guarded != 0 { return guarded; }
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || identity > 9223372036854775807 ||
       gs_memory::connection_index(b,owner) < 0 { return gs_host::MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return committed; }
    p.identity = identity; p.broker = b.identity;
    a.slots.identity = identity * 2; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner);
    let status = gs_vector_pool::init(gs_vector_pool::lane(p.entry_storage,p.entry_index,p.entry_registry),
        a.entries,b,owner,identity * 2 + 1,ENTRY_BYTES,gs_memory::METADATA);
    if status != 0 { return status; }
    p.ready = true; return 0;
}
fn registry_index(p: const Pool&, b: const gs_memory::Broker&, h: Handle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || h.pool != p.identity || h.index < 0 || h.index >= p.slots.len ||
       gs_memory::connection_index(b,h.owner) < 0 { return -1; }
    let slot .= p.slots[h.index];
    return if slot.active && slot.generation == h.generation && gs_memory::same(slot.owner,h.owner) { h.index } else { -1 };
}
fn create_registry(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> Result {
    let guarded = gs_host_native::api_guard(); if guarded != 0 { return Result { status: guarded }; }
    if !p.ready || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 2 ||
       a.slots.retired || a.slots.closed || a.entries.identity != p.entry_registry.identity ||
       a.entries.retired || a.entries.closed || identity == 0 || identity <= p.last_identity ||
       gs_memory::connection_index(b,owner) < 0 { return Result { status: gs_host::MISUSE }; }
    if p.next_generation == 18446744073709551615 { return Result { status: gs_host::LIMIT }; }
    var i = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if i < 0 {
        var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,SLOT_CHARGE,SLOT_CHARGE);
        if admission.status != 0 { return Result { status: admission.status }; }
        let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return Result { status: committed }; }
        i = p.slots.len; p.slots.push(Slot { physical: physical });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: SLOT_CHARGE, category: gs_memory::METADATA });
        let entries = gs_vector_pool::vector(gs_vector_pool::lane(p.entry_storage,p.entry_index,p.entry_registry),owner,p.slots[i].entries);
        p.contexts.push(gs_host::Registry { identity: identity, owner: owner,
            entries: gs_vector_pool::items(entries), entries_vector: entries, entries_receipts: a.entries });
    } else {
        if !gs_memory::same_retained(p.slots[i].physical,physical) {
            let transferred = gs_memory::transfer_retained(b,p.slots[i].physical,gs_memory::METADATA,owner,gs_memory::METADATA,SLOT_CHARGE);
            if transferred != 0 { return Result { status: transferred }; }
            p.slots[i].physical = physical; a.slots.entries[i].owner = physical;
        }
        let reused = gs_memory::reuse_live(b,owner,gs_memory::METADATA,SLOT_CHARGE);
        if reused != 0 { return Result { status: reused }; }
        p.free_slot = p.slots[i].next_free;
        let c .= p.contexts[i]; c.entries_vector.owner = owner;
        c.identity = identity; c.owner = owner; c.next_object = 1; c.epoch = 1; c.closed = false;
        c.entries = gs_vector_pool::items(c.entries_vector);
    }
    let generation = p.next_generation; p.next_generation += 1; p.last_identity = identity;
    p.slots[i].active = true; p.slots[i].owner = owner; p.slots[i].generation = generation; p.slots[i].next_free = -1;
    return Result { handle: Handle { p.identity,i,generation,owner } };
}
fn release_registry(p: Pool&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let guarded = gs_host_native::api_guard(); if guarded != 0 { return guarded; }
    let i = registry_index(p,b,h); if i < 0 { return gs_host::MISUSE; }
    if !p.contexts[i].closed { return gs_host::BUSY; }
    let status = gs_memory::release_live(b,h.owner,gs_memory::METADATA,SLOT_CHARGE);
    if status != 0 { return status; }
    p.slots[i].active = false; p.slots[i].next_free = p.free_slot; p.free_slot = i; h = Handle {}; return 0;
}
fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    let guarded = gs_host_native::api_guard(); if guarded != 0 { return guarded; }
    if p.identity == 0 || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 2 ||
       a.slots.retired || a.slots.closed { return gs_host::MISUSE; }
    for slot in p.slots { if slot.active { return gs_host::BUSY; } }
    if p.entry_registry.identity != 0 && !p.entry_registry.closed {
        let status = gs_vector_pool::retire(p.entry_registry,a.entries,b); if status != 0 { return status; }
    }
    a.slots.retired = true; p.closed = true; return 0;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    let guarded = gs_host_native::api_guard(); if guarded != 0 { return guarded; }
    if a.entries.identity != 0 && !a.entries.closed {
        let status = gs_vector_pool::finish_after_scope(a.entries,b); if status != 0 { return status; }
    }
    return gs_vector_pool::finish_after_scope(a.slots,b);
}
