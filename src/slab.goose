import .memory;
import .value;
import .unicode;
namespace gs_slab;

const BYTES: i32 = 0;
const SQL: i32 = 1;
const BINDING: i32 = 2;
const ROW: i32 = 3;
const CLASS_COUNT: i64 = 26;
// With 8-byte alignment Slot is at most 208 bytes: two 32-byte logical
// handles, one 16-byte retained owner, scalar fields and the 8-byte Type.
// 256 bytes conservatively includes padding and pool bookkeeping.
const SLOT_CHARGE: u64 = 256;
const MAX_SQL: i64 = 1048576;
struct Handle {
    pool: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {},
    index: i64 = -1, generation: u64 = 0
}
struct Slot {
    generation: u64 = 1, active: bool = false, retired: bool = false,
    owner: gs_memory::Handle = gs_memory::Handle {}, category: i32 = 0,
    charge_owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    operator_handle: gs_memory::Handle = gs_memory::Handle {}, grant_reserved: bool = false,
    kind: i32 = BYTES, size_class: i64 = 0, offset: i64 = 0,
    capacity: i64 = 0, length: i64 = 0, next: i64 = -1,
    descriptor: gs_value::Type = gs_value::Type {}, is_null: bool = true,
    integer: i64 = 0, real: f64 = 0.0
}
// Unlike stdlib slice_pool, this pool never allocates span-tree nodes on free.
// Stable, grow-only backing uses the same data-stack storage model; specialized
// size classes replace its unbounded first-fit bookkeeping and unsafe raw frees.
root struct Pool {
    identity: u64 = 0, broker: u64 = 0,
    free_heads: i64[26] = [-1;26],
    bytes: u8[>..] = [], slots: Slot[>..] = []
}
struct Result { status: i32 = 0, handle: Handle = Handle {}, required: u64 = 0, available: u64 = 0, subcode: u32 = 0 }
struct View { status: i32, bytes: u8[:] }
fn init(p: Pool&, b: gs_memory::Broker&, identity: u64) -> i32 {
    if p.identity != 0 || identity == 0 || b.identity == 0 { return gs_memory::MISUSE; }
    p.identity = identity; p.broker = b.identity; return 0;
}
fn size_class(length: i64) -> i64 {
    if length < 0 || length > gs_memory::MAX_LIMIT as i64 { return -1; }
    var index: i64 = 0;
    var capacity: i64 = 32;
    while capacity < length { capacity *= 2; index += 1; }
    return index;
}
fn class_capacity(index: i64) -> i64 { return 32 as i64 << index; }
fn valid_length(kind: i32, length: i64) -> bool {
    if kind < BYTES || kind > ROW || length < 0 { return false; }
    if kind == SQL { return length <= MAX_SQL; }
    if kind == BINDING { return length <= gs_value::MAX_VALUE_BYTES; }
    if kind == ROW { return length <= gs_value::MAX_ROW_BYTES; }
    return length <= gs_memory::MAX_LIMIT as i64;
}
fn index(p: const Pool&, b: const gs_memory::Broker&, h: Handle) -> i64 {
    if p.identity == 0 || p.broker != b.identity || h.pool != p.identity || h.index < 0 || h.index >= p.slots.len { return -1; }
    let s .= p.slots[h.index];
    let owner_valid = gs_memory::connection_index(b,h.owner) >= 0 || gs_memory::is_export(b,h.owner);
    if !owner_valid || !s.active || h.generation != s.generation || !gs_memory::same(h.owner,s.owner) { return -1; }
    return h.index;
}
fn view(p: Pool&, b: gs_memory::Broker&, h: Handle) -> View {
    let i = index(p,b,h);
    if i < 0 { return View { gs_memory::MISUSE, p.bytes[0..0] }; }
    let s .= p.slots[i];
    return View { 0, p.bytes[s.offset..s.offset + s.length] };
}
fn credit_eligible(b: const gs_memory::Broker&, s: const Slot&, owner: gs_memory::Handle) -> bool {
    return !s.active && !s.retired && s.category == gs_memory::QUERY &&
        gs_memory::same_retained(s.charge_owner,gs_memory::RetainedOwner { owner.broker, owner.index }) &&
        gs_memory::operator_index(b,s.operator_handle) < 0;
}
// Whole cached blocks back grants without charging their capacity twice.
// Admission/close/revocation scan O(slots), use O(1) auxiliary space, and never
// allocate on close or revocation. Fragmentation may leave a grant unfillable.
// Bonwick's cache/broker separation motivates keeping physical block selection
// here and all quota/credit mutations in gs_memory (source linked below).
fn open_operator(p: Pool&, b: gs_memory::Broker&, owner: gs_memory::Handle, minimum: u64, optional: u64) -> gs_memory::Result {
    if p.identity == 0 || p.broker != b.identity || gs_memory::connection_index(b,owner) < 0 {
        return gs_memory::Result { status: gs_memory::MISUSE };
    }
    if minimum > gs_memory::MAX_LIMIT || optional > gs_memory::MAX_LIMIT { return gs_memory::Result { status: gs_memory::LIMIT }; }
    var credit: u64 = 0;
    for i in p.slots.len {
        let s .= p.slots[i];
        let charge = s.capacity as u64 + SLOT_CHARGE;
        if credit_eligible(b,s,owner) && charge <= minimum + optional - credit { credit += charge; }
    }
    let result = gs_memory::open_operator_retained(b,owner,minimum,optional,credit);
    if result.status != 0 { return result; }
    var remaining = credit;
    for i in p.slots.len {
        let s .= p.slots[i];
        let charge = s.capacity as u64 + SLOT_CHARGE;
        if credit_eligible(b,s,owner) && charge <= remaining {
            p.slots[i].operator_handle = result.handle; p.slots[i].grant_reserved = true;
            remaining -= charge;
        }
    }
    return result;
}
fn close_operator(p: Pool&, b: gs_memory::Broker&, h: gs_memory::Handle&) -> i32 {
    if p.identity == 0 || p.broker != b.identity { return gs_memory::MISUSE; }
    let old = h;
    let status = gs_memory::close_operator(b,h);
    if status != 0 { return status; }
    for i in p.slots.len {
        if p.slots[i].grant_reserved && gs_memory::same(p.slots[i].operator_handle,old) {
            p.slots[i].grant_reserved = false; p.slots[i].operator_handle = gs_memory::Handle {};
        }
    }
    return 0;
}
fn revoke_optional(p: Pool&, b: gs_memory::Broker&, h: gs_memory::Handle, bytes: u64) -> i32 {
    let index = gs_memory::operator_index(b,h);
    if p.identity == 0 || p.broker != b.identity || index < 0 { return gs_memory::MISUSE; }
    let op .= b.operators[index];
    let held = op.minimum + op.optional - op.used - op.pending;
    if bytes > op.optional || bytes > held { return gs_memory::LIMIT; }
    let unbacked = held - op.retained_credit;
    let needed = if bytes > unbacked { bytes - unbacked } else { 0 };
    var credit: u64 = 0;
    for i in p.slots.len {
        let s .= p.slots[i];
        let charge = s.capacity as u64 + SLOT_CHARGE;
        if credit < needed && s.grant_reserved && gs_memory::same(s.operator_handle,h) && charge <= bytes - credit { credit += charge; }
    }
    if credit < needed { return gs_memory::LIMIT; }
    let status = gs_memory::revoke_optional_retained(b,h,bytes,credit);
    if status != 0 { return status; }
    var remaining = credit;
    for i in p.slots.len {
        let s .= p.slots[i];
        let charge = s.capacity as u64 + SLOT_CHARGE;
        if s.grant_reserved && gs_memory::same(s.operator_handle,h) && charge <= remaining {
            p.slots[i].grant_reserved = false; p.slots[i].operator_handle = gs_memory::Handle {};
            remaining -= charge;
        }
    }
    return 0;
}
fn allocate_checked(p: Pool&, b: gs_memory::Broker&, owner: gs_memory::Handle, category: i32, kind: i32, length: i64, op: gs_memory::Handle, clear: bool) -> Result {
    let exported = gs_memory::is_export(b,owner);
    if p.identity == 0 || p.broker != b.identity || (gs_memory::connection_index(b,owner) < 0 && !exported) ||
        category < 0 || category >= gs_memory::CATEGORY_COUNT || (exported && category != gs_memory::EXPORT) || (!exported && category == gs_memory::EXPORT) {
        return Result { status: gs_memory::MISUSE };
    }
    if !valid_length(kind,length) { return Result { status: gs_memory::LIMIT }; }
    let first = size_class(length);
    let op_index = gs_memory::operator_index(b,op);
    if op.broker != 0 && (op_index < 0 || category != gs_memory::QUERY) { return Result { status: gs_memory::MISUSE }; }
    if op_index >= 0 && !gs_memory::same(b.operators[op_index].owner,owner) { return Result { status: gs_memory::MISUSE }; }
    let charge_owner = gs_memory::retained_owner(b,owner);
    // Prefer already charged storage, then permit an atomic ownership transfer.
    // Larger free classes serve smaller workloads, bounding churn by high water.
    for pass in 2 {
        for c in first..CLASS_COUNT {
            var previous: i64 = -1;
            var i = p.free_heads[c];
            while i >= 0 {
                let s = p.slots[i];
                let old_operator = gs_memory::operator_index(b,s.operator_handle);
                let same_operator = op_index >= 0 && gs_memory::same(s.operator_handle,op);
                if old_operator >= 0 && !same_operator {
                    previous = i; i = s.next; continue;
                }
                if op_index >= 0 && !same_operator {
                    let grant = b.operators[op_index];
                    if s.capacity as u64 + SLOT_CHARGE > (grant.minimum + grant.optional - grant.used - grant.pending - grant.retained_credit) {
                        previous = i; i = s.next; continue;
                    }
                }
                let own = gs_memory::same_retained(s.charge_owner,charge_owner) && s.category == category;
                let transferable = !exported && s.charge_owner.index != -2;
                if (pass == 0 && own) || (pass == 1 && !own && transferable) {
                    let charge = s.capacity as u64 + SLOT_CHARGE;
                    var status: i32 = 0;
                    let live = length as u64 + SLOT_CHARGE;
                    if op_index >= 0 && (!same_operator || s.grant_reserved) {
                        status = gs_memory::claim_retained_for_operator(b,op,s.charge_owner,s.category,charge,live,same_operator && s.grant_reserved);
                    } else if own {
                        status = gs_memory::reuse_live(b,owner,category,live);
                    } else {
                        status = gs_memory::transfer_retained(b,s.charge_owner,s.category,owner,category,charge,live);
                    }
                    if status == 0 {
                        if previous < 0 { p.free_heads[c] = s.next; } else { p.slots[previous].next = s.next; }
                        let slot .= p.slots[i];
                        slot.generation += 1; slot.active = true; slot.owner = owner;
                        slot.charge_owner = charge_owner;
                        slot.category = category; slot.kind = kind; slot.length = length; slot.next = -1;
                        slot.operator_handle = op; slot.grant_reserved = false;
                        slot.descriptor = gs_value::Type {}; slot.is_null = true; slot.integer = 0; slot.real = 0.0;
                        if clear { for j in length { p.bytes[s.offset + j] = 0; } }
                        return Result { handle: Handle { p.identity, owner, i, slot.generation } };
                    }
                    if status != gs_memory::LIMIT { return Result { status: status }; }
                }
                previous = i; i = s.next;
            }
        }
    }
    let capacity = class_capacity(first);
    let charge = capacity as u64 + SLOT_CHARGE;
    if capacity > (gs_memory::MAX_LIMIT as i64 - p.bytes.len) ||
        p.slots.len as u64 >= (gs_memory::MAX_LIMIT / SLOT_CHARGE) {
        return Result { status: gs_memory::LIMIT, required: charge };
    }
    let reservation = if op_index >= 0 { gs_memory::reserve_operator(b,op,charge,length as u64 + SLOT_CHARGE) }
        else { gs_memory::reserve(b,owner,category,charge,length as u64 + SLOT_CHARGE) };
    if reservation.status != 0 {
        return Result { status: reservation.status, required: reservation.required, available: reservation.available, subcode: reservation.subcode };
    }
    var token = reservation.handle;
    let status = gs_memory::commit(b,token);
    if status != 0 { return Result { status: status }; }
    let offset = p.bytes.len;
    for j in capacity { p.bytes.push(0); }
    let i = p.slots.len;
    p.slots.push(Slot { active: true, owner: owner, charge_owner: charge_owner, category: category, kind: kind,
        operator_handle: op, size_class: first, offset: offset, capacity: capacity, length: length });
    return Result { handle: Handle { p.identity, owner, i, 1 } };
}
fn allocate(p: Pool&, b: gs_memory::Broker&, owner: gs_memory::Handle, category: i32, kind: i32, length: i64) -> Result {
    return allocate_checked(p,b,owner,category,kind,length,gs_memory::Handle {},true);
}
fn allocate_operator(p: Pool&, b: gs_memory::Broker&, op: gs_memory::Handle, kind: i32, length: i64) -> Result {
    let i = gs_memory::operator_index(b,op);
    if i < 0 { return Result { status: gs_memory::MISUSE }; }
    return allocate_checked(p,b,b.operators[i].owner,gs_memory::QUERY,kind,length,op,true);
}
fn allocate_export(p: Pool&, b: gs_memory::Broker&, length: i64) -> Result {
    return allocate(p,b,gs_memory::export_handle(b),gs_memory::EXPORT,BYTES,length);
}
fn release(p: Pool&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let i = index(p,b,h);
    if i < 0 { return gs_memory::MISUSE; }
    let s .= p.slots[i];
    let status = gs_memory::release_live(b,s.owner,s.category,s.length as u64 + SLOT_CHARGE);
    if status != 0 { return status; }
    s.active = false; s.length = 0;
    if s.generation == gs_memory::MAX_GENERATION { s.retired = true; }
    else { s.next = p.free_heads[s.size_class]; p.free_heads[s.size_class] = i; }
    h = Handle {}; return 0;
}
fn copy_bytes(p: Pool&, b: gs_memory::Broker&, owner: gs_memory::Handle, category: i32, kind: i32, bytes: const u8[:]) -> Result {
    let r = allocate_checked(p,b,owner,category,kind,bytes.len,gs_memory::Handle {},false);
    if r.status != 0 { return r; }
    let s = p.slots[r.handle.index];
    p.bytes[s.offset..s.offset + s.length].move_from(bytes);
    return r;
}
fn copy_sql(p: Pool&, b: gs_memory::Broker&, owner: gs_memory::Handle, sql: const u8[:]) -> Result {
    if sql.len > MAX_SQL { return Result { status: gs_memory::LIMIT }; }
    let valid = goossql::utf8_validate(sql);
    if valid.status != 0 { return Result { status: gs_value::TYPE }; }
    return copy_bytes(p,b,owner,gs_memory::METADATA,SQL,sql);
}
fn copy_binding(p: Pool&, b: gs_memory::Broker&, owner: gs_memory::Handle, value: gs_value::Value) -> Result {
    let status = gs_value::validate(value);
    if status != 0 { return Result { status: status }; }
    let variable = !value.is_null && (value.descriptor.tag == gs_value::TEXT || value.descriptor.tag == gs_value::BLOB);
    let length = if variable { value.bytes.len } else { 0 };
    let r = allocate_checked(p,b,owner,gs_memory::METADATA,BINDING,length,gs_memory::Handle {},false);
    if r.status != 0 { return r; }
    let s .= p.slots[r.handle.index];
    s.descriptor = value.descriptor; s.is_null = value.is_null;
    s.integer = value.integer; s.real = value.real;
    if variable { p.bytes[s.offset..s.offset + length].move_from(value.bytes); }
    return r;
}
fn binding(p: Pool&, b: gs_memory::Broker&, h: Handle) -> gs_value::ValueResult {
    let i = index(p,b,h);
    if i < 0 || p.slots[i].kind != BINDING { return gs_value::ValueResult { status: gs_memory::MISUSE }; }
    let s = p.slots[i];
    return gs_value::ValueResult { value: gs_value::Value { descriptor: s.descriptor,
        is_null: s.is_null, integer: s.integer, real: s.real, bytes: p.bytes[s.offset..s.offset + s.length] } };
}
fn copy_row(p: Pool&, b: gs_memory::Broker&, owner: gs_memory::Handle, values: const gs_value::Value[:]) -> Result {
    let size = gs_value::row_size(values);
    if size.status != 0 { return Result { status: size.status }; }
    let r = allocate_checked(p,b,owner,gs_memory::QUERY,ROW,size.bytes,gs_memory::Handle {},false);
    if r.status != 0 { return r; }
    let s = p.slots[r.handle.index];
    let status = gs_value::encode_row(values,p.bytes[s.offset..s.offset + s.length]);
    if status != 0 {
        var h = r.handle;
        let released = release(p,b,h);
        return Result { status: if released != 0 { released } else { status } };
    }
    return r;
}
fn resize(p: Pool&, b: gs_memory::Broker&, h: Handle&, length: i64) -> i32 {
    let i = index(p,b,h);
    if i < 0 { return gs_memory::MISUSE; }
    let s = p.slots[i];
    if !valid_length(s.kind,length) { return gs_memory::LIMIT; }
    if length <= s.capacity {
        if length > s.length {
            let status = gs_memory::reuse_live(b,s.owner,s.category,(length - s.length) as u64);
            if status != 0 { return status; }
            for j in s.length..length { p.bytes[s.offset + j] = 0; }
        } else {
            let status = gs_memory::release_live(b,s.owner,s.category,(s.length - length) as u64);
            if status != 0 { return status; }
        }
        p.slots[i].length = length; return 0;
    }
    // Allocate the full destination before releasing source: peak is charged.
    let active_operator = gs_memory::operator_index(b,s.operator_handle);
    let backing = p.bytes.len;
    let next = allocate_checked(p,b,s.owner,s.category,s.kind,length,
        if active_operator >= 0 { s.operator_handle } else { gs_memory::Handle {} },false);
    if next.status != 0 { return next.status; }
    let to = p.slots[next.handle.index];
    p.bytes[to.offset..to.offset + s.length].move_from(p.bytes[s.offset..s.offset + s.length]);
    if to.offset < backing {
        for j in s.length..length { p.bytes[to.offset + j] = 0; }
    }
    let destination .= p.slots[next.handle.index];
    destination.descriptor = s.descriptor; destination.is_null = s.is_null;
    destination.integer = s.integer; destination.real = s.real;
    let status = release(p,b,h);
    if status != 0 { return status; }
    h = next.handle; return 0;
}
// Best-fit class search is O(classes + examined free slots); free is O(1),
// growth/zeroing O(class bytes), access O(1). There are 26 classes (32 B..1 GiB).
// Retained payload and every slot are charged forever, including retired slots.
// Size-class reuse is motivated by slab allocation's bounded reusable caches:
// Bonwick, The Slab Allocator (1994), https://www.usenix.org/legacy/publications/library/proceedings/bos94/full_papers/bonwick.a
