import .host;
namespace gs_transaction_pool;

// PDF §§8,17: generation-index slots and intrusive savepoint stacks. Compare
// https://www.sqlite.org/lang_savepoint.html (nearest duplicate-name mark).
// Lookup/reuse O(1), name search O(depth * name bytes), push/pop O(1), full
// cleanup O(depth). Every mark owns its bounded normalized name, never SQL refs.
// Retained slot/mark capacity is reused until this flat root actually dies.
const SLOT_CHARGE: u64 = 1024;
const MARK_CHARGE: u64 = 2304;
struct Handle {
    pool: u64 = 0, index: i64 = -1, generation: u64 = 0,
    owner: gs_memory::Handle = gs_memory::Handle {}
}
struct Result { status: i32 = 0, handle: Handle = Handle {}, index: i64 = -1 }
struct State {
    thread: u64 = 0, active: bool = false, explicit: bool = false,
    statement: bool = false, rollback_only: bool = false, visibility_pending: bool = false,
    retired: bool = false, committing: bool = false,
    head: i64 = -1, free_marks: i64 = -1, next_mark: u64 = 1
}
struct Slot {
    active: bool = false, generation: u64 = 0, next_free: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {},
    physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {}, capacity: u64 = SLOT_CHARGE,
    state: State = State {}
}
struct Mark {
    key: u64 = 0, previous: i64 = -1, length: i64 = 0,
    name: u8[1024] = [0;1024]
}
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false,
    next_generation: u64 = 1, free_slot: i64 = -1,
    slots: Slot[>..] = [], marks: Mark[>..] = []
}
root struct Accounting { slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {} }
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    let guarded = gs_host_native::api_guard(); if guarded != 0 { return guarded; }
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || gs_memory::connection_index(b,owner) < 0 { return gs_memory::MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    let status = gs_memory::commit(b,admission.handle); if status != 0 { return status; }
    p.identity = identity; p.broker = b.identity; p.ready = true;
    a.slots.identity = identity; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner); return 0;
}
fn index(p: const Pool&, b: const gs_memory::Broker&, h: Handle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || h.pool != p.identity || h.index < 0 || h.index >= p.slots.len ||
       gs_memory::connection_index(b,h.owner) < 0 { return -1; }
    let s .= p.slots[h.index];
    return if s.active && s.generation == h.generation && gs_memory::same(s.owner,h.owner) { h.index } else { -1 };
}
fn allocate(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> Result {
    let guarded = gs_host_native::api_guard(); if guarded != 0 { return Result { status: guarded }; }
    if !p.ready || p.closed || p.broker != b.identity || a.slots.identity != p.identity || a.slots.closed || a.slots.retired ||
       gs_memory::connection_index(b,owner) < 0 { return Result { status: gs_memory::MISUSE }; }
    if p.next_generation == 0 { return Result { status: gs_memory::LIMIT }; }
    var i = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if i < 0 {
        var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,SLOT_CHARGE,SLOT_CHARGE);
        if admission.status != 0 { return Result { status: admission.status }; }
        let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return Result { status: committed }; }
        i = p.slots.len; p.slots.push(Slot { physical: physical });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: SLOT_CHARGE, category: gs_memory::METADATA });
    } else {
        let s .= p.slots[i];
        if !gs_memory::same_retained(s.physical,physical) {
            let transferred = gs_memory::transfer_retained(b,s.physical,gs_memory::METADATA,owner,gs_memory::METADATA,s.capacity);
            if transferred != 0 { return Result { status: transferred }; }
            s.physical = physical; a.slots.entries[i].owner = physical;
        }
        let reused = gs_memory::reuse_live(b,owner,gs_memory::METADATA,s.capacity);
        if reused != 0 { return Result { status: reused }; }
        p.free_slot = s.next_free;
        let free = s.state.free_marks; s.state = State { free_marks: free };
    }
    let generation = p.next_generation;
    p.next_generation = if generation == gs_vector_pool::MAX_GENERATION { 0 } else { generation + 1 };
    let s .= p.slots[i]; s.active = true; s.owner = owner; s.generation = generation; s.next_free = -1;
    s.state.thread = gs_native::thread_identity();
    return Result { handle: Handle { p.identity,i,generation,owner } };
}
// Caller meters/copies the complete name before publishing the matching pager
// mark. An unused prepared slot can be returned without allocation or polling.
fn prepare_mark(p: Pool&, a: Accounting&, b: gs_memory::Broker&, h: Handle) -> Result {
    let i = index(p,b,h);
    if i < 0 || a.slots.identity != p.identity || a.slots.closed || a.slots.retired { return Result { status: gs_memory::MISUSE }; }
    let s .= p.slots[i];
    if s.state.next_mark == 0 { return Result { status: gs_memory::LIMIT }; }
    var mark = s.state.free_marks;
    if mark >= 0 { s.state.free_marks = p.marks[mark].previous; }
    else {
        if s.capacity > gs_memory::MAX_LIMIT - MARK_CHARGE { return Result { status: gs_memory::LIMIT }; }
        var admission = gs_memory::reserve(b,h.owner,gs_memory::METADATA,MARK_CHARGE,MARK_CHARGE);
        if admission.status != 0 { return Result { status: admission.status }; }
        let status = gs_memory::commit(b,admission.handle); if status != 0 { return Result { status: status }; }
        mark = p.marks.len; p.marks.push(Mark {}); s.capacity += MARK_CHARGE; a.slots.entries[i].bytes += MARK_CHARGE;
    }
    return Result { index: mark };
}
fn recycle_mark(p: Pool&, i: i64, mark: i64) {
    p.marks[mark].previous = p.slots[i].state.free_marks; p.slots[i].state.free_marks = mark;
}
fn remove_marks(p: Pool&, i: i64, until: i64) {
    while p.slots[i].state.head != until {
        let mark = p.slots[i].state.head; p.slots[i].state.head = p.marks[mark].previous; recycle_mark(p,i,mark);
    }
}
fn release(p: Pool&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let guarded = gs_host_native::api_guard(); if guarded != 0 { return guarded; }
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; }
    let s .= p.slots[i];
    if s.state.thread != gs_native::thread_identity() { return gs_memory::MISUSE; }
    // Retired pager/file resources must be closed by the connection owner first.
    if s.state.active || s.state.statement || s.state.committing || s.state.visibility_pending { return gs_memory::BUSY; }
    remove_marks(p,i,-1);
    let status = gs_memory::release_live(b,h.owner,gs_memory::METADATA,s.capacity); if status != 0 { return status; }
    s.active = false; s.next_free = p.free_slot; p.free_slot = i; h = Handle {}; return 0;
}
// Connection close calls this ONLY after pager close has dropped its overlay.
fn closed(p: Pool&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let i = index(p,b,h); if i < 0 || p.slots[i].state.thread != gs_native::thread_identity() { return gs_memory::MISUSE; }
    remove_marks(p,i,-1); let free = p.slots[i].state.free_marks;
    p.slots[i].state = State { thread: gs_native::thread_identity(), free_marks: free };
    return release(p,b,h);
}
fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity || a.slots.identity != p.identity || a.slots.retired || a.slots.closed { return gs_memory::MISUSE; }
    for s in p.slots { if s.active { return gs_memory::BUSY; } }
    a.slots.retired = true; p.closed = true; return 0;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 { return gs_vector_pool::finish_after_scope(a.slots,b); }
