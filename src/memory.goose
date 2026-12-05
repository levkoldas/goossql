import std;
import .error;
namespace gs_memory;

const OK: i32 = 0;
const BUSY: i32 = 1007;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const CLEAN: i32 = 0;
const DIRTY: i32 = 1;
const QUERY: i32 = 2;
const METADATA: i32 = 3;
const PRIVATE_DB: i32 = 4;
const EXPORT: i32 = 5;
const CATEGORY_COUNT: i64 = 6;
const MIB: u64 = 1048576;
// Bounds are engine capacity, not RSS or the language's reserved address space.
// A single allocation is at most 1 GiB; all counters fit signed addressing.
const MAX_LIMIT: u64 = 1073741824;
const MAX_RUNTIME_LIMIT: u64 = 1099511627776;
const MAX_GENERATION: u64 = 18446744073709551615;
// Conservative upper bounds include fixed records, alignment and pool links.
const ROOT_CHARGE: u64 = 1024;
const ACCOUNT_CHARGE: u64 = 512;
const RESERVATION_CHARGE: u64 = 128;
const OPERATOR_CHARGE: u64 = 256;

struct Handle { broker: u64 = 0, index: i64 = -1, generation: u64 = 0, domain: i32 = 0 }
// Physical charges outlive logical leases. Account indices are never removed
// or reassigned, even when a connection generation is retired.
struct RetainedOwner { broker: u64 = 0, index: i64 = -1 }
struct Limits {
    clean: u64 = 33554432, dirty: u64 = 67108864,
    query: u64 = 33554432, metadata: u64 = 33554432,
    private_db: u64 = 268435456, total: u64 = 201326592
}
// grants are unbacked capacity. retained_grants are a reserved subset of
// retained, not additional occupied bytes; unused storage excludes that subset.
struct Counter {
    live: u64 = 0, retained: u64 = 0,
    pending: u64 = 0, pending_live: u64 = 0, grants: u64 = 0,
    retained_grants: u64 = 0
}
struct Account {
    generation: u64 = 1, active: bool = false,
    limits: Limits = Limits {}, counters: Counter[6] = [Counter {};6],
    metadata_floor: u64 = 0, reservations: i64 = -1, operators: i64 = -1,
    pending_count: u64 = 0, operator_count: u64 = 0
}
struct Reservation {
    generation: u64 = 1, active: bool = false, next: i64 = -1,
    owner: Handle = Handle {}, category: i32 = 0,
    capacity: u64 = 0, live: u64 = 0, operator_handle: Handle = Handle {}
}
struct Operator {
    generation: u64 = 1, active: bool = false, next: i64 = -1,
    owner: Handle = Handle {}, minimum: u64 = 0, optional: u64 = 0,
    used: u64 = 0, pending: u64 = 0, pending_count: u64 = 0, retained_credit: u64 = 0,
    revocation_epoch: u64 = 0, revoke_requested: bool = false
}
// Allocation-event delta/high-water tracking, like per-thread allocated and
// deallocated counters: https://jemalloc.net/jemalloc.3.html . O(1) time/space.
// A statement scope excludes allocations made by interleaved statements.
// Values are conservative broker capacity, not RSS. Pending capacity includes
// the admitted old+new overlap; reused capacity is observed through live bytes.
struct Observation {
    owner: Handle = Handle {}, token: u64 = 0, depth: u64 = 0,
    last_live: u64 = 0, last_retained: u64 = 0,
    live: u64 = 0, retained: u64 = 0, peak_live: u64 = 0, peak_retained: u64 = 0
}
struct Observed { status: i32 = 0, value: Observation = Observation {} }
root struct Broker {
    identity: u64 = 0, runtime_limit: u64 = 0,
    retained: u64 = 0, pending: u64 = 0, grants: u64 = 0,
    peak: u64 = 0, export_limit: u64 = 33554432,
    exports: Account = Account {},
    observation: Observation = Observation {},
    accounts: Account[>..] = [], reservations: Reservation[>..] = [],
    operators: Operator[>..] = []
}
struct Result { status: i32 = OK, handle: Handle = Handle {}, required: u64 = 0, available: u64 = 0, subcode: u32 = 0 }

fn same(a: Handle, b: Handle) -> bool {
    return a.broker == b.broker && a.index == b.index && a.generation == b.generation && a.domain == b.domain;
}
fn category_limit(l: Limits, category: i32) -> u64 {
    if category == CLEAN { return l.clean; }
    if category == DIRTY { return l.dirty; }
    if category == QUERY { return l.query; }
    if category == METADATA { return l.metadata; }
    if category == PRIVATE_DB { return l.private_db; }
    return 0;
}
fn valid_limits(l: Limits) -> bool {
    return l.clean <= MAX_LIMIT && l.dirty <= MAX_LIMIT && l.query <= MAX_LIMIT &&
        l.metadata <= MAX_LIMIT && l.private_db <= MAX_LIMIT && l.total <= MAX_LIMIT;
}
fn occupied(c: Counter) -> u64 { return c.retained + c.pending + c.grants; }
fn total(a: const Account&) -> u64 {
    var bytes: u64 = 0;
    for i in CATEGORY_COUNT { bytes += occupied(a.counters[i]); }
    return bytes;
}
fn retained_total(a: const Account&) -> u64 {
    var bytes: u64 = 0;
    for i in CATEGORY_COUNT { bytes += a.counters[i].retained; }
    return bytes;
}
fn live_total(a: const Account&) -> u64 {
    var bytes: u64 = 0;
    for i in CATEGORY_COUNT { bytes += a.counters[i].live; }
    return bytes;
}
fn unused(c: Counter) -> u64 {
    let promised = if c.pending_live > c.pending { c.pending_live - c.pending } else { 0 };
    return c.retained - c.live - promised - c.retained_grants;
}
fn category_matches(category: i32, exported: bool) -> bool {
    return category >= 0 && category < CATEGORY_COUNT && ((category == EXPORT) == exported);
}
fn structural_floor(a: const Account&, category: i32, exported: bool) -> u64 {
    return if category == (if exported { EXPORT } else { METADATA }) { a.metadata_floor } else { 0 };
}
// Bookkeeping and live/promised payload occupy disjoint retained bytes.
// The structural floor is not a second lower bound on the same capacity.
fn unused_payload(a: const Account&, category: i32, exported: bool) -> u64 {
    return unused(a.counters[category]) - structural_floor(a,category,exported);
}
fn runtime_live(b: const Broker&) -> u64 {
    var bytes = live_total(b.exports);
    for i in b.accounts.len { bytes += live_total(b.accounts[i]); }
    return bytes;
}
fn runtime_available(b: const Broker&) -> u64 {
    let used = b.retained + b.pending + b.grants;
    return if b.runtime_limit == 0 { MAX_RUNTIME_LIMIT - used } else { b.runtime_limit - used };
}
fn peak(b: Broker&) {
    let used = b.retained + b.pending + b.grants;
    if used > b.peak { b.peak = used; }
    observe(b);
}
fn init(b: Broker&, identity: u64, runtime_limit: u64) -> i32 {
    if b.identity != 0 || identity == 0 { return MISUSE; }
    if runtime_limit > MAX_RUNTIME_LIMIT || (runtime_limit != 0 && runtime_limit < ROOT_CHARGE) { return LIMIT; }
    b.identity = identity; b.runtime_limit = runtime_limit;
    b.retained = ROOT_CHARGE; b.peak = ROOT_CHARGE;
    b.exports.active = true;
    return OK;
}
fn retained_index(b: const Broker&, owner: RetainedOwner) -> i64 {
    if b.identity == 0 || owner.broker != b.identity || owner.index < 0 || owner.index >= b.accounts.len { return -1; }
    return owner.index;
}
fn same_retained(a: RetainedOwner, b: RetainedOwner) -> bool {
    return a.broker == b.broker && a.index == b.index;
}
fn connection_index(b: const Broker&, h: Handle) -> i64 {
    if h.domain != 1 || h.broker != b.identity || b.identity == 0 || h.index < 0 || h.index >= b.accounts.len { return -1; }
    let a .= b.accounts[h.index];
    return if a.active && a.generation == h.generation { h.index } else { -1 };
}
fn export_handle(b: const Broker&) -> Handle { return Handle { b.identity, -2, 1, 4 }; }
fn is_export(b: const Broker&, h: Handle) -> bool { return b.identity != 0 && same(h,export_handle(b)); }
fn retained_owner(b: const Broker&, h: Handle) -> RetainedOwner {
    if connection_index(b,h) < 0 && !is_export(b,h) { return RetainedOwner {}; }
    return RetainedOwner { b.identity, h.index };
}
fn account(b: Broker&, h: Handle) -> Account& {
    if h.index == -2 { return b.exports; }
    return b.accounts[h.index];
}
fn available(b: Broker&, h: Handle, category: i32) -> u64 {
    if category < 0 || category >= CATEGORY_COUNT { return 0; }
    if connection_index(b,h) < 0 && !is_export(b,h) { return 0; }
    let a .= account(b,h);
    let limit = if is_export(b,h) { b.export_limit } else { category_limit(a.limits,category) };
    let used = occupied(a.counters[category]);
    var result = if used < limit { limit - used } else { 0 };
    let all = total(a);
    let total_limit = if is_export(b,h) { b.export_limit } else { a.limits.total };
    let left = if all < total_limit { total_limit - all } else { 0 };
    if result > left { result = left; }
    let runtime = runtime_available(b);
    if result > runtime { result = runtime; }
    return result;
}
fn open(b: Broker&, limits: Limits) -> Result {
    if b.identity == 0 { return Result { status: MISUSE }; }
    if !valid_limits(limits) { return Result { status: LIMIT }; }
    for i in b.accounts.len {
        let a .= b.accounts[i];
        if !a.active && a.generation < MAX_GENERATION {
            if retained_total(a) > limits.total { continue; }
            var fits = true;
            for category in 5 {
                if a.counters[category].retained > category_limit(limits,category as i32) { fits = false; }
            }
            if !fits { continue; }
            a.generation += 1; a.active = true; a.limits = limits;
            return Result { handle: Handle { b.identity, i, a.generation, 1 } };
        }
    }
    if b.accounts.len as u64 >= (MAX_LIMIT / ACCOUNT_CHARGE) { return Result { status: LIMIT }; }
    if ACCOUNT_CHARGE > limits.metadata || ACCOUNT_CHARGE > limits.total || ACCOUNT_CHARGE > runtime_available(b) {
        return Result { status: LIMIT, required: ACCOUNT_CHARGE, available: runtime_available(b) };
    }
    let i = b.accounts.len;
    var a = Account { active: true, limits: limits, metadata_floor: ACCOUNT_CHARGE };
    a.counters[METADATA].retained = ACCOUNT_CHARGE;
    b.accounts.push(a); b.retained += ACCOUNT_CHARGE; peak(b);
    return Result { handle: Handle { b.identity, i, 1, 1 } };
}
fn close(b: Broker&, h: Handle&) -> i32 {
    let i = connection_index(b,h);
    if i < 0 { return MISUSE; }
    let a .= b.accounts[i];
    if live_total(a) != 0 || a.pending_count != 0 || a.operator_count != 0 { return BUSY; }
    a.active = false; h = Handle {}; return OK;
}
fn set_limits(b: Broker&, h: Handle, limits: Limits) -> i32 {
    let i = connection_index(b,h);
    if i < 0 { return MISUSE; }
    if !valid_limits(limits) { return LIMIT; }
    let a .= b.accounts[i];
    if total(a) > limits.total { return LIMIT; }
    for category in 5 {
        if occupied(a.counters[category]) > category_limit(limits,category as i32) { return LIMIT; }
    }
    a.limits = limits; return OK;
}
fn set_runtime_limit(b: Broker&, limit: u64) -> i32 {
    if b.identity == 0 { return MISUSE; }
    if limit > MAX_RUNTIME_LIMIT || (limit != 0 && limit < (b.retained + b.pending + b.grants)) { return LIMIT; }
    b.runtime_limit = limit; return OK;
}
fn set_export_limit(b: Broker&, limit: u64) -> i32 {
    if b.identity == 0 { return MISUSE; }
    if limit > MAX_LIMIT || limit < total(b.exports) { return LIMIT; }
    b.export_limit = limit; return OK;
}
fn reservation_index(b: const Broker&, h: Handle) -> i64 {
    if h.domain != 2 || h.broker != b.identity || h.index < 0 || h.index >= b.reservations.len { return -1; }
    let r = b.reservations[h.index];
    return if r.active && r.generation == h.generation { h.index } else { -1 };
}
fn operator_index(b: const Broker&, h: Handle) -> i64 {
    if h.domain != 3 || h.broker != b.identity || h.index < 0 || h.index >= b.operators.len { return -1; }
    let op = b.operators[h.index];
    return if op.active && op.generation == h.generation { h.index } else { -1 };
}
fn limit_subcode(category: i32) -> u32 {
    return if category == QUERY { gs_error::QUERY_MEMORY } else if category == DIRTY { gs_error::TRANSACTION_MEMORY }
        else if category == METADATA { gs_error::METADATA } else { 0 };
}
// Checks every boundary before growing even bookkeeping. credit is an existing
// operator grant converted to a reservation, never a new independent allowance.
fn reserve_checked(b: Broker&, owner: Handle, category: i32, capacity: u64, live: u64, op_handle: Handle) -> Result {
    let exported = is_export(b,owner);
    if connection_index(b,owner) < 0 && !exported { return Result { status: MISUSE }; }
    if !category_matches(category,exported) { return Result { status: MISUSE }; }
    let a .= account(b,owner);
    let overhead_category = if exported { EXPORT } else { METADATA };
    if a.reservations < 0 && b.reservations.len as u64 >= (MAX_LIMIT / RESERVATION_CHARGE) {
        return Result { status: LIMIT, subcode: limit_subcode(overhead_category) };
    }
    let op_index = operator_index(b,op_handle);
    if op_handle.broker != 0 && (op_index < 0 || category != QUERY) { return Result { status: MISUSE }; }
    var credit: u64 = 0;
    if op_index >= 0 {
        let op = b.operators[op_index];
        if !same(op.owner,owner) { return Result { status: MISUSE }; }
        let held = op.minimum + op.optional - op.used - op.pending - op.retained_credit;
        if capacity > held { return Result { status: LIMIT, required: capacity, available: held, subcode: gs_error::QUERY_MEMORY }; }
        credit = capacity;
    }
    if capacity > MAX_LIMIT || live > MAX_LIMIT { return Result { status: LIMIT }; }
    let overhead = if a.reservations < 0 { RESERVATION_CHARGE } else { 0 };
    let category_max = if exported { b.export_limit } else { category_limit(a.limits,category) };
    let occupied_category = occupied(a.counters[category]) - credit;
    let category_extra = capacity + (if category == overhead_category { overhead } else { 0 });
    if occupied_category > category_max || category_extra > (category_max - occupied_category) {
        return Result { status: LIMIT, required: category_extra, subcode: limit_subcode(category),
            available: if occupied_category < category_max { category_max - occupied_category } else { 0 } };
    }
    if category != overhead_category && overhead > available(b,owner,overhead_category) {
        return Result { status: LIMIT, required: overhead, available: available(b,owner,overhead_category), subcode: limit_subcode(overhead_category) };
    }
    let total_limit = if exported { b.export_limit } else { a.limits.total };
    let used = total(a) - credit;
    let runtime_left = runtime_available(b) + credit;
    let left = if (total_limit - used) < runtime_left { total_limit - used } else { runtime_left };
    if capacity + overhead > left {
        return Result { status: LIMIT, required: capacity + overhead, available: left, subcode: limit_subcode(category) };
    }
    let c .= a.counters[category];
    let free_live = c.retained + c.pending + capacity - c.live - c.pending_live - c.retained_grants - structural_floor(a,category,exported);
    if live > free_live { return Result { status: LIMIT, required: live, available: free_live, subcode: limit_subcode(category) }; }
    var index = a.reservations;
    var generation: u64 = 1;
    if index < 0 {
        index = b.reservations.len;
        b.reservations.push(Reservation {});
        a.counters[overhead_category].retained += overhead;
        a.metadata_floor += overhead; b.retained += overhead;
    } else {
        a.reservations = b.reservations[index].next;
        generation = b.reservations[index].generation + 1;
    }
    b.reservations[index] = Reservation { generation: generation, active: true, owner: owner,
        category: category, capacity: capacity, live: live, operator_handle: op_handle };
    c.pending += capacity; c.pending_live += live; a.pending_count += 1;
    b.pending += capacity;
    if op_index >= 0 {
        b.operators[op_index].pending += capacity;
        b.operators[op_index].pending_count += 1;
        c.grants -= capacity; b.grants -= capacity;
    }
    peak(b);
    return Result { handle: Handle { b.identity, index, generation, 2 } };
}
fn reserve(b: Broker&, owner: Handle, category: i32, capacity: u64, live: u64) -> Result {
    return reserve_checked(b,owner,category,capacity,live,Handle {});
}
fn reserve_export(b: Broker&, capacity: u64, live: u64) -> Result {
    return reserve(b,export_handle(b),EXPORT,capacity,live);
}
fn reserve_operator(b: Broker&, op_handle: Handle, capacity: u64, live: u64) -> Result {
    let i = operator_index(b,op_handle);
    if i < 0 { return Result { status: MISUSE }; }
    return reserve_checked(b,b.operators[i].owner,QUERY,capacity,live,op_handle);
}
fn finish_reservation(b: Broker&, h: Handle&, committed: bool) -> i32 {
    let i = reservation_index(b,h);
    if i < 0 { return MISUSE; }
    let r = b.reservations[i];
    let a .= account(b,r.owner);
    let c .= a.counters[r.category];
    c.pending -= r.capacity; c.pending_live -= r.live;
    b.pending -= r.capacity; a.pending_count -= 1;
    if committed { c.retained += r.capacity; c.live += r.live; b.retained += r.capacity; }
    let op = operator_index(b,r.operator_handle);
    if op >= 0 {
        b.operators[op].pending -= r.capacity;
        b.operators[op].pending_count -= 1;
        if committed { b.operators[op].used += r.capacity; }
        else { c.grants += r.capacity; b.grants += r.capacity; }
    }
    b.reservations[i].active = false;
    if r.generation < MAX_GENERATION {
        b.reservations[i].next = a.reservations; a.reservations = i;
    }
    h = Handle {}; return OK;
}
fn commit(b: Broker&, reservation: Handle&) -> i32 { return finish_reservation(b,reservation,true); }
fn release_reservation(b: Broker&, reservation: Handle&) -> i32 { return finish_reservation(b,reservation,false); }
fn release_live(b: Broker&, owner: Handle, category: i32, bytes: u64) -> i32 {
    if connection_index(b,owner) < 0 && !is_export(b,owner) { return MISUSE; }
    if !category_matches(category,is_export(b,owner)) { return MISUSE; }
    let c .= account(b,owner).counters[category];
    if bytes > c.live { return MISUSE; }
    c.live -= bytes; observe(b); return OK;
}
fn reuse_live(b: Broker&, owner: Handle, category: i32, bytes: u64) -> i32 {
    if connection_index(b,owner) < 0 && !is_export(b,owner) { return MISUSE; }
    if !category_matches(category,is_export(b,owner)) { return MISUSE; }
    let a .= account(b,owner); let c .= a.counters[category];
    if bytes > unused_payload(a,category,is_export(b,owner)) { return LIMIT; }
    c.live += bytes; observe(b); return OK;
}
fn discard_account_retained(b: Broker&, a: Account&, category: i32, bytes: u64, exported: bool) -> i32 {
    if !category_matches(category,exported) { return MISUSE; }
    let c .= a.counters[category];
    if bytes > unused_payload(a,category,exported) { return MISUSE; }
    c.retained -= bytes; b.retained -= bytes; return OK;
}
// Only call after actually returning backing storage; freeing a slab does not
// call this. It cannot release promised live bytes or bookkeeping records.
fn discard_retained(b: Broker&, owner: Handle, category: i32, bytes: u64) -> i32 {
    if connection_index(b,owner) < 0 && !is_export(b,owner) { return MISUSE; }
    return discard_account_retained(b,account(b,owner),category,bytes,is_export(b,owner));
}
// Physical backing can outlive a connection generation. After actually
// returning that backing, its retained account remains the authority even
// while inactive. The same O(1) unused/floor checks protect all live promises.
fn discard_retained_owner(b: Broker&, owner: RetainedOwner, category: i32, bytes: u64) -> i32 {
    let index = retained_index(b,owner); if index < 0 { return MISUSE; }
    return discard_account_retained(b,b.accounts[index],category,bytes,false);
}
// Move an already retained, entirely unused slab. Runtime charge never drops,
// including while its previous connection is closed. Target checks are atomic.
fn transfer_retained(b: Broker&, from: RetainedOwner, old_category: i32, to: Handle, category: i32, bytes: u64, live: u64 = 0) -> i32 {
    return transfer_retained_checked(b,from,old_category,to,category,bytes,live).status;
}
fn transfer_retained_checked(b: Broker&, from: RetainedOwner, old_category: i32, to: Handle, category: i32,
    bytes: u64, live: u64 = 0) -> Result {
    if retained_index(b,from) < 0 || connection_index(b,to) < 0 || old_category < 0 || old_category >= EXPORT ||
       category < 0 || category >= EXPORT || live > bytes { return Result { status: MISUSE }; }
    let old .= b.accounts[from.index].counters[old_category];
    if bytes > unused_payload(b.accounts[from.index],old_category,false) { return Result { status: MISUSE }; }
    if from.index == to.index && old_category == category { old.live += live; return Result {}; }
    let target .= b.accounts[to.index];
    let category_left = category_limit(target.limits,category) - occupied(target.counters[category]);
    let left = if from.index == to.index { category_left } else { min(category_left,target.limits.total - total(target)) };
    if bytes > left { return Result { status: LIMIT, required: bytes, available: left, subcode: limit_subcode(category) }; }
    old.retained -= bytes; target.counters[category].retained += bytes;
    target.counters[category].live += live; return Result {};
}
// A retained claim replaces an equal grant in one transaction. Checking target
// limits before removing that grant would charge the same allocation twice.
fn claim_retained_for_operator(b: Broker&, h: Handle, from: RetainedOwner, old_category: i32, bytes: u64, live: u64, reserved: bool) -> i32 {
    let i = operator_index(b,h);
    if i < 0 || retained_index(b,from) < 0 || old_category < 0 || old_category >= EXPORT || live > bytes { return MISUSE; }
    let op .= b.operators[i];
    if connection_index(b,op.owner) < 0 { return MISUSE; }
    let own = from.index == op.owner.index && old_category == QUERY;
    let credit = if reserved { bytes } else { 0 };
    if reserved && (!own || bytes > op.retained_credit) { return MISUSE; }
    let held = op.minimum + op.optional - op.used - op.pending - op.retained_credit;
    if !reserved && bytes > held { return LIMIT; }
    let old .= b.accounts[from.index].counters[old_category];
    if bytes > unused_payload(b.accounts[from.index],old_category,false) + credit { return MISUSE; }
    let target .= b.accounts[op.owner.index];
    let unbacked = bytes - credit;
    let category_used = occupied(target.counters[QUERY]) - unbacked;
    let added = if own { 0 } else { bytes };
    if category_used > target.limits.query || added > target.limits.query - category_used { return LIMIT; }
    let total_used = total(target) - unbacked;
    let total_added = if from.index == op.owner.index { 0 } else { bytes };
    if total_used > target.limits.total || total_added > target.limits.total - total_used { return LIMIT; }
    old.retained -= bytes; target.counters[QUERY].retained += bytes;
    target.counters[QUERY].live += live;
    target.counters[QUERY].grants -= unbacked; b.grants -= unbacked;
    target.counters[QUERY].retained_grants -= credit; op.retained_credit -= credit;
    op.used += bytes; return OK;
}
fn open_operator_retained(b: Broker&, owner: Handle, minimum: u64, optional: u64, retained_credit: u64) -> Result {
    let i = connection_index(b,owner);
    if i < 0 { return Result { status: MISUSE }; }
    if minimum > MAX_LIMIT || optional > MAX_LIMIT { return Result { status: LIMIT }; }
    if retained_credit > minimum + optional { return Result { status: MISUSE }; }
    let a .= b.accounts[i];
    if retained_credit > unused(a.counters[QUERY]) { return Result { status: MISUSE }; }
    let operator_overhead = if a.operators < 0 { OPERATOR_CHARGE } else { 0 };
    let reservation_overhead = if a.reservations < 0 { RESERVATION_CHARGE } else { 0 };
    let overhead = operator_overhead + reservation_overhead;
    if operator_overhead != 0 && b.operators.len as u64 >= (MAX_LIMIT / OPERATOR_CHARGE) { return Result { status: LIMIT }; }
    if reservation_overhead != 0 && b.reservations.len as u64 >= (MAX_LIMIT / RESERVATION_CHARGE) { return Result { status: LIMIT }; }
    if overhead > available(b,owner,METADATA) {
        return Result { status: LIMIT, required: overhead, available: available(b,owner,METADATA) };
    }
    var left = available(b,owner,QUERY);
    let all_left = a.limits.total - total(a);
    if overhead > all_left || overhead > runtime_available(b) { return Result { status: LIMIT }; }
    if left > (all_left - overhead) { left = all_left - overhead; }
    if left > (runtime_available(b) - overhead) { left = runtime_available(b) - overhead; }
    left += retained_credit;
    if minimum > left { return Result { status: LIMIT, required: minimum, available: left }; }
    let extra = if optional < (left - minimum) { optional } else { left - minimum };
    var index = a.operators;
    var generation: u64 = 1;
    if index < 0 {
        index = b.operators.len; b.operators.push(Operator {});
    } else {
        a.operators = b.operators[index].next;
        generation = b.operators[index].generation + 1;
    }
    if reservation_overhead != 0 {
        a.reservations = b.reservations.len;
        b.reservations.push(Reservation { generation: 0 });
    }
    a.counters[METADATA].retained += overhead;
    a.metadata_floor += overhead; b.retained += overhead;
    b.operators[index] = Operator { generation: generation, active: true, owner: owner,
        minimum: minimum, optional: extra, retained_credit: retained_credit };
    let unbacked = minimum + extra - retained_credit;
    a.counters[QUERY].grants += unbacked; b.grants += unbacked;
    a.counters[QUERY].retained_grants += retained_credit;
    a.operator_count += 1; peak(b);
    return Result { handle: Handle { b.identity, index, generation, 3 }, required: minimum, available: extra };
}
fn open_operator(b: Broker&, owner: Handle, minimum: u64, optional: u64) -> Result {
    return open_operator_retained(b,owner,minimum,optional,0);
}
fn open_sort_operator(b: Broker&, owner: Handle, buffer_bytes: u64, optional: u64) -> Result {
    if buffer_bytes > (MAX_LIMIT / 3) { return Result { status: LIMIT }; }
    return open_operator(b,owner,buffer_bytes * 3,optional);
}
fn request_revocation(b: Broker&, h: Handle) -> Result {
    let i = operator_index(b,h);
    if i < 0 { return Result { status: MISUSE }; }
    let op .= b.operators[i];
    let held = op.minimum + op.optional - op.used - op.pending;
    op.revoke_requested = true;
    if op.revocation_epoch < MAX_GENERATION { op.revocation_epoch += 1; }
    return Result { available: if held < op.optional { held } else { op.optional } };
}
fn revoke_optional_retained(b: Broker&, h: Handle, bytes: u64, retained_credit: u64) -> i32 {
    let i = operator_index(b,h);
    if i < 0 { return MISUSE; }
    let op .= b.operators[i];
    let held = op.minimum + op.optional - op.used - op.pending;
    if bytes > op.optional || bytes > held { return LIMIT; }
    if retained_credit > bytes || retained_credit > op.retained_credit { return MISUSE; }
    let unbacked = bytes - retained_credit;
    if unbacked > held - op.retained_credit { return LIMIT; }
    op.optional -= bytes; op.retained_credit -= retained_credit;
    b.grants -= unbacked;
    let c .= b.accounts[op.owner.index].counters[QUERY];
    c.grants -= unbacked; c.retained_grants -= retained_credit;
    if op.optional == 0 { op.revoke_requested = false; }
    return OK;
}
fn revoke_optional(b: Broker&, h: Handle, bytes: u64) -> i32 {
    return revoke_optional_retained(b,h,bytes,0);
}
fn close_operator(b: Broker&, h: Handle&) -> i32 {
    let i = operator_index(b,h);
    if i < 0 { return MISUSE; }
    let op = b.operators[i];
    if op.pending_count != 0 { return BUSY; }
    let held = op.minimum + op.optional - op.used;
    let a .= b.accounts[op.owner.index];
    a.counters[QUERY].grants -= held - op.retained_credit;
    b.grants -= held - op.retained_credit;
    a.counters[QUERY].retained_grants -= op.retained_credit; a.operator_count -= 1;
    b.operators[i].active = false;
    if op.generation < MAX_GENERATION { b.operators[i].next = a.operators; a.operators = i; }
    h = Handle {}; return OK;
}
// O(1) category accounting; account open is O(retained accounts), allocation
// metadata reuse is O(1). No release/rollback path grows a pool. Shared grants
// follow the reservation model discussed in DataFusion's MemoryPool interface:
// https://docs.rs/datafusion-execution/latest/datafusion_execution/memory_pool/

fn observed_delta(current: u64, previous: u64, next: u64) -> u64 {
    if next < previous { return current - min(current,previous - next); }
    let delta = next - previous;
    return if delta > 18446744073709551615 - current { 18446744073709551615 } else { current + delta };
}
fn observe(b: Broker&) {
    let o .= b.observation; if o.depth == 0 { return; }
    let index = connection_index(b,o.owner); assert(index >= 0);
    let c = b.accounts[index].counters[QUERY];
    let live = c.live + c.pending_live; let retained = c.retained + c.pending;
    o.live = observed_delta(o.live,o.last_live,live);
    o.retained = max(o.live,observed_delta(o.retained,o.last_retained,retained));
    o.last_live = live; o.last_retained = retained;
    o.peak_live = max(o.peak_live,o.live); o.peak_retained = max(o.peak_retained,o.retained);
}
fn begin_observation(b: Broker&, owner: Handle, token: u64, live: u64, retained: u64) -> i32 {
    let index = connection_index(b,owner); if index < 0 || token == 0 { return MISUSE; }
    let o .= b.observation;
    if o.depth != 0 {
        if o.token != token || !same(o.owner,owner) || o.depth == 18446744073709551615 { return BUSY; }
        o.depth += 1; return 0;
    }
    let c = b.accounts[index].counters[QUERY];
    o = Observation { owner: owner, token: token, depth: 1, last_live: c.live + c.pending_live,
        last_retained: c.retained + c.pending, live: live, retained: retained,
        peak_live: live, peak_retained: retained }; return 0;
}
fn finish_observation(b: Broker&, owner: Handle, token: u64) -> Observed {
    let o .= b.observation;
    if o.depth == 0 || o.token != token || !same(o.owner,owner) { return Observed { status: MISUSE }; }
    observe(b); var result = Observed { value: o }; o.depth -= 1;
    result.value.depth = o.depth; return result;
}
