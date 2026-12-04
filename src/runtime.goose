import .memory;
import .siphash;
import .error;
namespace gs_runtime;

const OK: i32 = 0;
const BUSY: i32 = 1007;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const U64_MAX: u64 = 18446744073709551615;
const CONNECTION: i32 = 1;
const STATEMENT: i32 = 2;
const BACKUP: i32 = 3;
const FUNCTION: i32 = 4;
const TABLE_FUNCTION: i32 = 5;
// Conservative padded units include resizable-array slack and bookkeeping.
const ROOT_CHARGE: u64 = 1024;
const SLOT_CHARGE: u64 = 512;
const BUCKET_CHARGE: u64 = 32;
const MAX_SLOTS: i64 = 4194304;
const MAX_BUCKETS: i64 = 33554432;

// Reserved implementation fields; applications must not construct nonzero IDs.
// Runtime identities are nonzero, caller-issued and unique across root lifetimes.
struct Handle { runtime_id: u64 = 0, object_id: u64 = 0 }
struct Allocation { status: i32 = OK, handle: Handle = Handle {} }
struct Slot {
    token: u64 = 0, hash: u64 = 0, kind: i32 = 0,
    statements: u64 = 0, children: u64 = 0, connection_token: u64 = 0,
    connection_slot: i64 = -1, schema_epoch: u64 = 0, context: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {}, pool_generation: u64 = 0,
    next_free: i64 = -1, next_hash: i64 = -1, previous_hash: i64 = -1,
    diagnostic: gs_error::Info = gs_error::Info {}
}

// PDF §8: public IDs are monotonically issued values, NOT packed slot IDs.
// Intrusive chaining needs no tombstones or churn-triggered rebuilds:
// https://www.boost.org/doc/libs/latest/doc/html/intrusive/unordered_set_unordered_multiset.html
// SipHash-2-4 uses caller-supplied runtime secrets (see siphash.goose).
// Lookup is expected O(1), worst O(max-live); unlink/reuse are O(1).
// Growth is O(max-live), amortized O(1), with O(max-live) retained storage.
// Rehash only changes links: returned slot indices remain stable until release.
// Both ordinary arrays belong to this one root; no opaque callback borrows it.
root struct Runtime {
    identity: u64 = 0, broker: u64 = 0, closed: bool = false,
    owner: gs_memory::Handle = gs_memory::Handle {},
    key0: u64 = 0, key1: u64 = 0, next_token: u64 = 1,
    count: u64 = 0, free_slot: i64 = -1,
    slots: Slot[>..] = [], buckets: i64[>..] = []
}
// Numeric receipt declared OUTSIDE Runtime's owning scope. Retirement does not
// free either array. Finish only after the entire Runtime root has died.
struct Accounting {
    identity: u64 = 0, broker: u64 = 0,
    owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    bytes: u64 = 0, retired: bool = false, closed: bool = false
}

// The metadata account owns all storage, not the individual public connections.
// Its root live charge prevents that account closing before retirement. key0/1
// are the native boundary's runtime secret, not SQL-controllable hash seeds.
fn init(r: Runtime&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    identity: u64, key0: u64, key1: u64) -> i32 {
    if r.identity != 0 || r.slots.len != 0 || r.buckets.len != 0 ||
       a.identity != 0 || identity == 0 || gs_memory::connection_index(b,owner) < 0 { return MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,ROOT_CHARGE,ROOT_CHARGE);
    if admission.status != OK { return admission.status; }
    let status = gs_memory::commit(b,admission.handle); if status != OK { return status; }
    r.identity = identity; r.broker = b.identity; r.owner = owner; r.key0 = key0; r.key1 = key1;
    a.identity = identity; a.broker = b.identity; a.owner = gs_memory::retained_owner(b,owner); a.bytes = ROOT_CHARGE;
    return OK;
}
fn usable(r: const Runtime&, b: const gs_memory::Broker&) -> bool {
    return r.identity != 0 && !r.closed && r.broker == b.identity && gs_memory::connection_index(b,r.owner) >= 0;
}
fn hash_token(r: const Runtime&, token: u64) -> u64 {
    var state = gs_siphash::create(r.key0,r.key1);
    gs_siphash::compress(state,token); state.length = 8;
    return gs_siphash::finish(state).value;
}
fn object_index(r: const Runtime&, h: Handle) -> i64 {
    if r.identity == 0 || r.closed || h.runtime_id != r.identity || h.object_id == 0 || r.buckets.len == 0 { return -1; }
    let hash = hash_token(r,h.object_id);
    var index = r.buckets[(hash & (r.buckets.len - 1) as u64) as i64];
    while index >= 0 {
        if r.slots[index].token == h.object_id { return index; }
        index = r.slots[index].next_hash;
    }
    return -1;
}
// Both lookups return indices in one token namespace. context maps each live
// token to its kind-specific pool without allocating holes for other kinds.
fn connection_index(r: const Runtime&, h: Handle) -> i64 {
    let index = object_index(r,h);
    return if index >= 0 && r.slots[index].kind == CONNECTION { index } else { -1 };
}
fn statement_index(r: const Runtime&, h: Handle) -> i64 {
    let index = object_index(r,h);
    if index < 0 || r.slots[index].kind != STATEMENT { return -1; }
    let owner = r.slots[index].connection_slot;
    if owner < 0 || owner >= r.slots.len || r.slots[owner].kind != CONNECTION ||
       r.slots[owner].token != r.slots[index].connection_token { return -1; }
    return index;
}
fn child_kind(kind: i32) -> bool { return kind == BACKUP || kind == FUNCTION || kind == TABLE_FUNCTION; }
fn child_index(r: const Runtime&, h: Handle, kind: i32) -> i64 {
    if !child_kind(kind) { return -1; }
    let index = object_index(r,h);
    if index < 0 || r.slots[index].kind != kind { return -1; }
    let owner = r.slots[index].connection_slot;
    if owner < 0 || owner >= r.slots.len || r.slots[owner].kind != CONNECTION ||
       r.slots[owner].token != r.slots[index].connection_token { return -1; }
    return index;
}
fn typed_index(r: const Runtime&, h: Handle, kind: i32) -> i64 {
    return if kind == CONNECTION { connection_index(r,h) } else if kind == STATEMENT { statement_index(r,h) }
        else { child_index(r,h,kind) };
}
// The token retains numeric diagnostics even after its storage Context has been
// released during retryable cleanup. Reuse clears them with the entire Slot.
fn diagnostic(r: const Runtime&, h: Handle, kind: i32) -> gs_error::Info {
    let index = typed_index(r,h,kind);
    return if index < 0 { gs_error::Info { status: MISUSE, subcode: gs_error::INVALID_HANDLE } } else { r.slots[index].diagnostic };
}
fn remember(r: Runtime&, h: Handle, kind: i32, value: gs_error::Info) -> i32 {
    let index = typed_index(r,h,kind);
    if index < 0 { return MISUSE; }
    r.slots[index].diagnostic = value; return OK;
}
fn link(r: Runtime&, index: i64) {
    let bucket = (r.slots[index].hash & (r.buckets.len - 1) as u64) as i64;
    let first = r.buckets[bucket];
    r.slots[index].previous_hash = -1; r.slots[index].next_hash = first;
    if first >= 0 { r.slots[first].previous_hash = index; }
    r.buckets[bucket] = index;
}
// Admit every byte before modifying the directory, slots, free list or issuer.
// A failed growth therefore preserves ALL previous handles and live charges.
fn allocate(r: Runtime&, a: Accounting&, b: gs_memory::Broker&, kind: i32,
    connection_slot: i64, connection_token: u64, schema_epoch: u64) -> Allocation {
    if !usable(r,b) || a.identity != r.identity || a.broker != b.identity || a.retired || a.closed { return Allocation { status: MISUSE }; }
    // Zero is the exhausted sentinel, allowing U64_MAX itself to be issued.
    if r.next_token == 0 { return Allocation { status: LIMIT }; }
    var index = r.free_slot;
    if index < 0 {
        if r.slots.len == MAX_SLOTS { return Allocation { status: LIMIT }; }
        var wanted = if r.buckets.len == 0 { 16 } else { r.buckets.len };
        while r.slots.len + 1 > wanted - wanted / 4 {
            if wanted == MAX_BUCKETS { return Allocation { status: LIMIT }; }
            wanted *= 2;
        }
        let capacity = SLOT_CHARGE + (wanted - r.buckets.len) as u64 * BUCKET_CHARGE;
        var admission = gs_memory::reserve(b,r.owner,gs_memory::METADATA,capacity,SLOT_CHARGE);
        if admission.status != OK { return Allocation { status: admission.status }; }
        let status = gs_memory::commit(b,admission.handle); if status != OK { return Allocation { status: status }; }
        a.bytes += capacity;
        if wanted != r.buckets.len {
            while r.buckets.len < wanted { r.buckets.push(-1); }
            for bucket in r.buckets.len { r.buckets[bucket] = -1; }
            for slot in r.slots.len { if r.slots[slot].token != 0 { link(r,slot); } }
        }
        index = r.slots.len; r.slots.push(Slot {});
    } else {
        let status = gs_memory::reuse_live(b,r.owner,gs_memory::METADATA,SLOT_CHARGE);
        if status != OK { return Allocation { status: status }; }
        r.free_slot = r.slots[index].next_free;
    }
    let token = r.next_token;
    r.next_token = if token == U64_MAX { 0 } else { token + 1 };
    r.slots[index] = Slot { token: token, hash: hash_token(r,token), kind: kind,
        connection_slot: connection_slot, connection_token: connection_token, schema_epoch: schema_epoch };
    link(r,index); r.count += 1;
    return Allocation { handle: Handle { r.identity,token } };
}
fn allocate_connection(r: Runtime&, a: Accounting&, b: gs_memory::Broker&) -> Allocation {
    return allocate(r,a,b,CONNECTION,-1,0,0);
}
fn allocate_statement(r: Runtime&, a: Accounting&, b: gs_memory::Broker&, connection: Handle, schema_epoch: u64) -> Allocation {
    let index = connection_index(r,connection);
    if index < 0 { return Allocation { status: MISUSE }; }
    if r.slots[index].statements == U64_MAX { return Allocation { status: LIMIT }; }
    let result = allocate(r,a,b,STATEMENT,index,connection.object_id,schema_epoch);
    if result.status == OK { r.slots[index].statements += 1; }
    return result;
}
fn allocate_child(r: Runtime&, a: Accounting&, b: gs_memory::Broker&, connection: Handle, kind: i32) -> Allocation {
    let index = connection_index(r,connection);
    if index < 0 || !child_kind(kind) { return Allocation { status: MISUSE }; }
    if r.slots[index].children == U64_MAX { return Allocation { status: LIMIT }; }
    let result = allocate(r,a,b,kind,index,connection.object_id,0);
    if result.status == OK { r.slots[index].children += 1; }
    return result;
}
fn unlink(r: Runtime&, index: i64) {
    let previous = r.slots[index].previous_hash; let next = r.slots[index].next_hash;
    if previous < 0 {
        let bucket = (r.slots[index].hash & (r.buckets.len - 1) as u64) as i64;
        r.buckets[bucket] = next;
    } else { r.slots[previous].next_hash = next; }
    if next >= 0 { r.slots[next].previous_hash = previous; }
    r.slots[index] = Slot { next_free: r.free_slot }; r.free_slot = index; r.count -= 1;
}
fn release_statement(r: Runtime&, b: gs_memory::Broker&, handle: Handle&) -> i32 {
    if !usable(r,b) { return MISUSE; }
    let index = statement_index(r,handle); if index < 0 { return MISUSE; }
    let owner = r.slots[index].connection_slot;
    if r.slots[owner].statements == 0 { return MISUSE; }
    let status = gs_memory::release_live(b,r.owner,gs_memory::METADATA,SLOT_CHARGE);
    if status != OK { return status; }
    r.slots[owner].statements -= 1; unlink(r,index); handle = Handle {}; return OK;
}
fn release_child(r: Runtime&, b: gs_memory::Broker&, handle: Handle&, kind: i32) -> i32 {
    if !usable(r,b) { return MISUSE; }
    let index = child_index(r,handle,kind); if index < 0 { return MISUSE; }
    let owner = r.slots[index].connection_slot;
    if r.slots[owner].children == 0 { return MISUSE; }
    let status = gs_memory::release_live(b,r.owner,gs_memory::METADATA,SLOT_CHARGE);
    if status != OK { return status; }
    r.slots[owner].children -= 1; unlink(r,index); handle = Handle {}; return OK;
}
fn release_connection(r: Runtime&, b: gs_memory::Broker&, handle: Handle&) -> i32 {
    if !usable(r,b) { return MISUSE; }
    let index = connection_index(r,handle); if index < 0 { return MISUSE; }
    if r.slots[index].statements != 0 || r.slots[index].children != 0 { return BUSY; }
    let status = gs_memory::release_live(b,r.owner,gs_memory::METADATA,SLOT_CHARGE);
    if status != OK { return status; }
    unlink(r,index); handle = Handle {}; return OK;
}
fn retire(r: Runtime&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if !usable(r,b) || a.identity != r.identity || a.broker != b.identity || a.retired || a.closed { return MISUSE; }
    if r.count != 0 { return BUSY; }
    let status = gs_memory::release_live(b,r.owner,gs_memory::METADATA,ROOT_CHARGE);
    if status != OK { return status; }
    r.closed = true; a.retired = true; return OK;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if a.identity == 0 || a.broker != b.identity || !a.retired || a.closed { return MISUSE; }
    let status = gs_memory::discard_retained_owner(b,a.owner,gs_memory::METADATA,a.bytes);
    if status != OK { return status; }
    a.bytes = 0; a.closed = true; return OK;
}
