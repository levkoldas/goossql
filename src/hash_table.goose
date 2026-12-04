import .work;
namespace gs_hash_table;

const OK: i32 = 0;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const EMPTY: u8 = 128;
const DELETED: u8 = 254;
const GROUP: i64 = 16;
const U64_MAX: u64 = 18446744073709551615;

// Section 22: scalar Swiss-table-style metadata groups, not SQL hash/equality.
// Primary source: https://abseil.io/about/design/swisstables
// Low seven hash bits are fingerprints; the other bits choose the first group.
// Empty ends a group chain; deleted does not. All 16 candidates in a group are
// considered before stopping at an empty. Each bounded probe visits every slot
// at most once. Full hash equality is only a filter before typed caller equality.
//
// The caller supplies keyed gs_siphash output, normalized SQL keys, and a
// metered equality function Equal(keys, key, payload_id, meter, context, Poll).
// Static function values are never stored; legacy wrappers adapt pure equality.
// Equality must admit its own variable work with this same meter and publish
// any comparison error in meter.status; false never hides cancellation/errors.
// Keys/payloads must stay stable during a call; replacement IDs must name an
// equal key. No key, batch reference, callback, or pointer is retained here.
//
// The caller owns all three nonoverlapping arrays and the view's lifetime. Do
// not mutate their contents or counters except through this module. Initialize
// before use. Live entries plus tombstones never exceed 3/4 capacity; reaching
// that occupancy can require a same-size rebuild even below the live limit.
// With well-distributed keyed hashes, find/insert/replace/remove are expected
// O(1), worst O(capacity), plus equality cost. Clear is O(capacity). Resize is
// expected O(old capacity + new capacity), worst O(old capacity + new capacity
// + count * new capacity). All operations use O(1) auxiliary space, no allocation.
//
// Work counts inspected controls, dispatched equalities, and committed entry
// changes. Probes reserve 16 inspections before reading. Except for resize_into,
// LIMIT never changes directory state or backing arrays; work may decrease.
// CANCELLED leaves clear's directory valid (possibly partly cleared). An
// interrupted initialize is unpublished: discard or reinitialize before use.
struct Directory {
    control: u8[:],
    hashes: u64[:],
    payloads: u64[:],
    count: i64 = 0,
    tombstones: i64 = 0
}
struct Result {
    status: i32 = OK,
    found: bool = false,
    inserted: bool = false,
    index: i64 = -1,
    payload: u64 = 0
}
struct Capacity { status: i32 = OK, bytes: u64 = 0 }

fn valid_capacity(capacity: i64) -> bool {
    return capacity >= GROUP && (capacity & (capacity - 1)) == 0;
}
fn capacity_bytes(capacity: i64) -> Capacity {
    if !valid_capacity(capacity) { return Capacity { status: MISUSE }; }
    if capacity as u64 > (U64_MAX / 17) { return Capacity { status: LIMIT }; }
    return Capacity { bytes: capacity as u64 * 17 };
}
fn shape(d: const Directory&) -> bool {
    let capacity = d.control.len;
    return valid_capacity(capacity) && d.hashes.len == capacity && d.payloads.len == capacity;
}
fn valid(d: const Directory&) -> bool {
    if !shape(d) { return false; }
    let maximum = d.control.len - d.control.len / 4;
    return d.count >= 0 && d.count <= maximum && d.tombstones >= 0 && d.tombstones <= maximum - d.count;
}
fn fingerprint(hash: u64) -> u8 { return (hash & 127) as u8; }
fn first(hash: u64, mask: i64) -> i64 { return ((hash >> 7) & (mask as u64)) as i64; }

fn initialize_metered<C,Poll>(d: Directory&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !shape(d) { return MISUSE; }
    if meter.status != 0 { return meter.status; }
    if d.control.len as u64 > meter.remaining { meter.status = LIMIT; return LIMIT; }
    for i in d.control.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        d.control[i] = EMPTY;
    }
    d.count = 0; d.tombstones = 0;
    return OK;
}
fn clear_metered<C,Poll>(d: Directory&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !valid(d) { return MISUSE; }
    if meter.status != 0 { return meter.status; }
    if d.control.len as u64 * 2 > meter.remaining { meter.status = LIMIT; return LIMIT; }
    // Retain probe chains while live entries remain. The second sweep only
    // visits an entry-free directory, so interruption preserves lookup validity.
    // Both sweeps count actual controls; LIMIT admission remains all-or-nothing.
    for i in d.control.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if d.control[i] < EMPTY {
            d.control[i] = DELETED; d.count -= 1; d.tombstones += 1;
        }
    }
    for i in d.control.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if d.control[i] == DELETED { d.tombstones -= 1; }
        d.control[i] = EMPTY;
    }
    return OK;
}

// On a miss index is the first reusable slot, including a tombstone in an
// earlier group. The same traversal is used for lookup and insertion.
fn probe_metered<K,C,Equal,P,Poll>(d: const Directory&, hash: u64, key: K, context: const C&, meter: gs_work::Meter&, poll_context: P&) -> Result {
    if !valid(d) { return Result { status: MISUSE }; }
    let mask = d.control.len - 1;
    let tag = fingerprint(hash);
    var start = first(hash,mask);
    var available: i64 = -1;
    for group in d.control.len / GROUP {
        if !gs_work::spend(meter,poll_context,GROUP as u64,Poll) { return Result { status: meter.status }; }
        var empty = false;
        for offset in GROUP {
            let index = (start + offset) & mask;
            let control = d.control[index];
            if control == EMPTY {
                empty = true;
                if available < 0 { available = index; }
            } else if control == DELETED {
                if available < 0 { available = index; }
            } else if control == tag && d.hashes[index] == hash {
                if !gs_work::spend(meter,poll_context,1,Poll) { return Result { status: meter.status }; }
                let equal = Equal(context,key,d.payloads[index],meter,poll_context,Poll);
                if meter.status != OK { return Result { status: meter.status }; }
                if equal {
                    return Result { found: true, index: index, payload: d.payloads[index] };
                }
            }
        }
        if empty { return Result { index: available }; }
        start = (start + GROUP) & mask;
    }
    return Result { index: available };
}
fn find_metered<K,C,Equal,P,Poll>(d: const Directory&, hash: u64, key: K, context: const C&, meter: gs_work::Meter&, poll_context: P&) -> Result {
    let result = probe_metered(d,hash,key,context,meter,poll_context,Equal,Poll);
    if result.status != OK || result.found { return result; }
    return Result {};
}
fn insert_metered<K,C,Equal,P,Poll>(d: Directory&, hash: u64, key: K, payload: u64, context: const C&, meter: gs_work::Meter&, poll_context: P&) -> Result {
    let result = probe_metered(d,hash,key,context,meter,poll_context,Equal,Poll);
    if result.status != OK || result.found { return result; }
    let maximum = d.control.len - d.control.len / 4;
    if result.index < 0 || d.count == maximum { return Result { status: LIMIT }; }
    let deleted = d.control[result.index] == DELETED;
    if !deleted && d.count + d.tombstones == maximum { return Result { status: LIMIT }; }
    if !gs_work::spend(meter,poll_context,1,Poll) { return Result { status: meter.status }; }
    d.hashes[result.index] = hash;
    d.payloads[result.index] = payload;
    d.control[result.index] = fingerprint(hash);
    d.count += 1;
    if deleted { d.tombstones -= 1; }
    return Result { inserted: true, index: result.index, payload: payload };
}
fn replace_metered<K,C,Equal,P,Poll>(d: Directory&, hash: u64, key: K, payload: u64, context: const C&, meter: gs_work::Meter&, poll_context: P&) -> Result {
    let result = probe_metered(d,hash,key,context,meter,poll_context,Equal,Poll);
    if result.status != OK || !result.found { return result; }
    if !gs_work::spend(meter,poll_context,1,Poll) { return Result { status: meter.status }; }
    d.payloads[result.index] = payload;
    return result;
}
fn remove_metered<K,C,Equal,P,Poll>(d: Directory&, hash: u64, key: K, context: const C&, meter: gs_work::Meter&, poll_context: P&) -> Result {
    let result = probe_metered(d,hash,key,context,meter,poll_context,Equal,Poll);
    if result.status != OK || !result.found { return result; }
    if !gs_work::spend(meter,poll_context,1,Poll) { return Result { status: meter.status }; }
    d.control[result.index] = DELETED;
    d.count -= 1;
    d.tombstones += 1;
    return result;
}

// Before allocating target, reserve capacity_bytes(target capacity) through
// gs_memory::reserve while the entire source reservation is still charged.
// Commit that reservation only after allocation succeeds; keep both charged
// throughout this call. Source/target backing must be disjoint, and target must
// have been initialized and be empty. On success the caller switches views and
// releases old live/capacity charges only when its backing is actually reusable
// or discarded. The source remains unchanged, including on success.
//
// Charge actual controls inspected and entries committed, not a quadratic
// worst-case reservation. On LIMIT/CANCELLED the source is unchanged and the unpublished
// target is a valid partial directory. Discard or clear that target before retry;
// publish it only after OK. Initialization's O(target capacity) work is separate.
// No equality/hashing is needed: source already represents distinct keys.
fn resize_into_metered<C,Poll>(source: const Directory&, target: Directory&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !valid(source) || !valid(target) || target.count != 0 || target.tombstones != 0 { return MISUSE; }
    if source.count > (target.control.len - target.control.len / 4) { return LIMIT; }
    let mask = target.control.len - 1;
    for i in source.control.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if source.control[i] < EMPTY {
            let hash = source.hashes[i];
            var start = first(hash,mask);
            var slot: i64 = -1;
            for group in target.control.len / GROUP {
                for offset in GROUP {
                    let index = (start + offset) & mask;
                    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                    if target.control[index] == EMPTY { slot = index; break; }
                }
                if slot >= 0 { break; }
                start = (start + GROUP) & mask;
            }
            // A valid source has <= target's 3/4 capacity distinct entries, so
            // the bounded walk must find an empty slot.
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            target.hashes[slot] = hash;
            target.payloads[slot] = source.payloads[i];
            target.control[slot] = fingerprint(hash);
            target.count += 1;
        }
    }
    return OK;
}
fn initialize(d: Directory&, remaining: u64&) -> i32 {
    var meter = gs_work::Meter { remaining: remaining }; var context = gs_work::Pure {};
    let result = initialize_metered(d,meter,context,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
fn clear(d: Directory&, remaining: u64&) -> i32 {
    var meter = gs_work::Meter { remaining: remaining }; var context = gs_work::Pure {};
    let result = clear_metered(d,meter,context,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
fn resize_into(source: const Directory&, target: Directory&, remaining: u64&) -> i32 {
    var meter = gs_work::Meter { remaining: remaining }; var context = gs_work::Pure {};
    let result = resize_into_metered(source,target,meter,context,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
fn probe<K,C,Equal: fn(const C&, K, u64) -> bool>(d: const Directory&, hash: u64, key: K, context: const C&, remaining: u64&) -> Result {
    fn equality<P,Poll>(keys: const C&, value: K, payload: u64, meter: gs_work::Meter&, polling: P&) -> bool {
        return Equal(keys,value,payload);
    }
    var meter = gs_work::Meter { remaining: remaining }; var polling = gs_work::Pure {};
    let result = probe_metered(d,hash,key,context,meter,polling,equality,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
fn find<K,C,Equal: fn(const C&, K, u64) -> bool>(d: const Directory&, hash: u64, key: K, context: const C&, remaining: u64&) -> Result {
    fn equality<P,Poll>(keys: const C&, value: K, payload: u64, meter: gs_work::Meter&, polling: P&) -> bool {
        return Equal(keys,value,payload);
    }
    var meter = gs_work::Meter { remaining: remaining }; var polling = gs_work::Pure {};
    let result = find_metered(d,hash,key,context,meter,polling,equality,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
fn insert<K,C,Equal: fn(const C&, K, u64) -> bool>(d: Directory&, hash: u64, key: K, payload: u64, context: const C&, remaining: u64&) -> Result {
    fn equality<P,Poll>(keys: const C&, value: K, id: u64, meter: gs_work::Meter&, polling: P&) -> bool {
        return Equal(keys,value,id);
    }
    var meter = gs_work::Meter { remaining: remaining }; var polling = gs_work::Pure {};
    let result = insert_metered(d,hash,key,payload,context,meter,polling,equality,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
fn replace<K,C,Equal: fn(const C&, K, u64) -> bool>(d: Directory&, hash: u64, key: K, payload: u64, context: const C&, remaining: u64&) -> Result {
    fn equality<P,Poll>(keys: const C&, value: K, id: u64, meter: gs_work::Meter&, polling: P&) -> bool {
        return Equal(keys,value,id);
    }
    var meter = gs_work::Meter { remaining: remaining }; var polling = gs_work::Pure {};
    let result = replace_metered(d,hash,key,payload,context,meter,polling,equality,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
fn remove<K,C,Equal: fn(const C&, K, u64) -> bool>(d: Directory&, hash: u64, key: K, context: const C&, remaining: u64&) -> Result {
    fn equality<P,Poll>(keys: const C&, value: K, payload: u64, meter: gs_work::Meter&, polling: P&) -> bool {
        return Equal(keys,value,payload);
    }
    var meter = gs_work::Meter { remaining: remaining }; var polling = gs_work::Pure {};
    let result = remove_metered(d,hash,key,context,meter,polling,equality,gs_work::uninterrupted);
    remaining = meter.remaining; return result;
}
