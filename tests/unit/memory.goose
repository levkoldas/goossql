import goossql from "../../src";
import goossql.memory;
import goossql.slab;
import goossql.value;

struct Snapshot {
    retained: u64, pending: u64, grants: u64, peak: u64,
    reservations: i64, operators: i64, accounts: i64,
    owner: gs_memory::Account
}
fn snapshot(b: gs_memory::Broker&, h: gs_memory::Handle) -> Snapshot {
    return Snapshot { b.retained, b.pending, b.grants, b.peak,
        b.reservations.len, b.operators.len, b.accounts.len, b.accounts[h.index] };
}
fn unchanged(b: gs_memory::Broker&, h: gs_memory::Handle, before: Snapshot) {
    assert(b.retained == before.retained && b.pending == before.pending && b.grants == before.grants && b.peak == before.peak);
    assert(b.reservations.len == before.reservations && b.operators.len == before.operators && b.accounts.len == before.accounts);
    let a = b.accounts[h.index];
    assert(a.reservations == before.owner.reservations && a.operators == before.owner.operators);
    assert(a.metadata_floor == before.owner.metadata_floor && a.pending_count == before.owner.pending_count && a.operator_count == before.owner.operator_count);
    let x = a.limits; let y = before.owner.limits;
    assert(x.clean == y.clean && x.dirty == y.dirty && x.query == y.query &&
        x.metadata == y.metadata && x.private_db == y.private_db && x.total == y.total);
    for i in gs_memory::CATEGORY_COUNT {
        let x = a.counters[i]; let y = before.owner.counters[i];
        assert(x.live == y.live && x.retained == y.retained && x.pending == y.pending && x.pending_live == y.pending_live &&
            x.grants == y.grants && x.retained_grants == y.retained_grants);
    }
}
fn reservation_protocol() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,11,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits {}).handle;
    let l = b.accounts[h.index].limits;
    assert(l.clean == (32 * gs_memory::MIB) && l.dirty == (64 * gs_memory::MIB));
    assert(l.query == (32 * gs_memory::MIB) && l.metadata == (32 * gs_memory::MIB));
    assert(l.total == (192 * gs_memory::MIB) && l.private_db == (256 * gs_memory::MIB));
    let result = gs_memory::reserve(b,h,gs_memory::QUERY,4096,100);
    assert(result.status == 0);
    var r = result.handle; let stale = r;
    assert(gs_memory::connection_index(b,r) < 0 && gs_memory::reservation_index(b,h) < 0);
    assert(b.accounts[h.index].counters[gs_memory::QUERY].retained == 0);
    assert(b.accounts[h.index].counters[gs_memory::QUERY].pending == 4096);
    assert(b.accounts[h.index].counters[gs_memory::QUERY].live == 0);
    var copy = h;
    assert(gs_memory::close(b,copy) == gs_memory::BUSY);
    assert(gs_memory::commit(b,r) == 0 && gs_memory::commit(b,r) == gs_memory::MISUSE);
    assert(gs_memory::reservation_index(b,stale) < 0);
    assert(b.accounts[h.index].counters[gs_memory::QUERY].live == 100);
    assert(gs_memory::release_live(b,h,gs_memory::QUERY,101) == gs_memory::MISUSE);
    assert(gs_memory::release_live(b,h,gs_memory::QUERY,100) == 0);
    assert(b.accounts[h.index].counters[gs_memory::QUERY].retained == 4096);
    var reuse = gs_memory::reserve(b,h,gs_memory::QUERY,0,4000).handle;
    assert(gs_memory::reuse_live(b,h,gs_memory::QUERY,97) == gs_memory::LIMIT);
    assert(gs_memory::reuse_live(b,h,gs_memory::QUERY,96) == 0);
    assert(gs_memory::release_reservation(b,reuse) == 0);
    assert(gs_memory::release_live(b,h,gs_memory::QUERY,96) == 0);
    let retained = b.retained;
    let count = b.reservations.len;
    for i in 10000 {
        var token = gs_memory::reserve(b,h,gs_memory::QUERY,32,32).handle;
        assert(gs_memory::release_reservation(b,token) == 0);
    }
    assert(b.retained == retained && b.pending == 0 && b.reservations.len == count);
    assert(gs_memory::discard_retained(b,h,gs_memory::QUERY,4096) == 0);
    assert(gs_memory::discard_retained(b,h,gs_memory::METADATA,1) == gs_memory::MISUSE);
}
fn reservation_failures() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,12,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits {}).handle;
    // Every requested size is rejected one byte below its category boundary.
    for category in 5 {
        for requested in 1..129 {
            var limits = gs_memory::Limits {};
            let cap = requested as u64 - 1;
            if category == gs_memory::CLEAN { limits.clean = cap; }
            if category == gs_memory::DIRTY { limits.dirty = cap; }
            if category == gs_memory::QUERY { limits.query = cap; }
            if category == gs_memory::PRIVATE_DB { limits.private_db = cap; }
            if category == gs_memory::METADATA { limits.metadata = gs_memory::ACCOUNT_CHARGE + cap; }
            assert(gs_memory::set_limits(b,h,limits) == 0);
            let before = snapshot(b,h);
            assert(gs_memory::reserve(b,h,category as i32,requested as u64,requested as u64).status == gs_memory::LIMIT);
            unchanged(b,h,before);
        }
    }
    assert(gs_memory::set_limits(b,h,gs_memory::Limits {}) == 0);
    var limits = gs_memory::Limits { total: gs_memory::ACCOUNT_CHARGE + 127 };
    assert(gs_memory::set_limits(b,h,limits) == 0);
    let before = snapshot(b,h);
    assert(gs_memory::reserve(b,h,gs_memory::QUERY,0,0).status == gs_memory::LIMIT);
    unchanged(b,h,before);
    limits = gs_memory::Limits { metadata: gs_memory::ACCOUNT_CHARGE };
    assert(gs_memory::set_limits(b,h,limits) == 0);
    let metadata_before = snapshot(b,h);
    let overhead = gs_memory::reserve(b,h,gs_memory::QUERY,1,1);
    assert(overhead.status == gs_memory::LIMIT && overhead.subcode == gs_error::METADATA &&
        overhead.required == gs_memory::RESERVATION_CHARGE && overhead.available == 0);
    unchanged(b,h,metadata_before);
    assert(gs_memory::set_limits(b,h,gs_memory::Limits {}) == 0);
    assert(gs_memory::set_runtime_limit(b,b.retained) == 0);
    let runtime_before = snapshot(b,h);
    assert(gs_memory::reserve(b,h,gs_memory::QUERY,1,1).status == gs_memory::LIMIT);
    unchanged(b,h,runtime_before);
    assert(gs_memory::set_runtime_limit(b,0) == 0);
    let overflow_before = snapshot(b,h);
    assert(gs_memory::reserve(b,h,gs_memory::QUERY,18446744073709551615,1).status == gs_memory::LIMIT);
    assert(gs_memory::reserve(b,h,gs_memory::QUERY,0,1).status == gs_memory::LIMIT);
    assert(gs_memory::reserve(b,h,-1,1,1).status == gs_memory::MISUSE);
    unchanged(b,h,overflow_before);
    var token = gs_memory::reserve(b,h,gs_memory::DIRTY,1024,0).handle;
    let pending_before = snapshot(b,h);
    assert(gs_memory::set_limits(b,h,gs_memory::Limits { dirty: 1023 }) == gs_memory::LIMIT);
    unchanged(b,h,pending_before);
    assert(gs_memory::commit(b,token) == 0);
    assert(gs_memory::set_limits(b,h,gs_memory::Limits { dirty: 1023 }) == gs_memory::LIMIT);
    assert(gs_memory::set_limits(b,h,gs_memory::Limits { dirty: 1024 }) == 0);
    assert(gs_memory::set_runtime_limit(b,b.retained - 1) == gs_memory::LIMIT);
    // Private committed storage also obeys the shared total, not only its own cap.
    let private_before = snapshot(b,h);
    assert(gs_memory::reserve(b,h,gs_memory::PRIVATE_DB,201326592,0).status == gs_memory::LIMIT);
    unchanged(b,h,private_before);
}
fn operator_grants() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,13,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits { query: 4096 }).handle;
    let result = gs_memory::open_sort_operator(b,h,512,2048);
    assert(result.status == 0 && result.required == 1536 && result.available == 2048);
    var op = result.handle;
    assert(gs_memory::operator_index(b,h) < 0 && gs_memory::connection_index(b,op) < 0);
    let before = snapshot(b,h);
    assert(gs_memory::open_operator(b,h,513,0).status == gs_memory::LIMIT);
    unchanged(b,h,before);
    var minimum = gs_memory::reserve_operator(b,op,1536,100).handle;
    assert(gs_memory::close_operator(b,op) == gs_memory::BUSY);
    assert(gs_memory::request_revocation(b,op).available == 2048);
    assert(b.operators[op.index].revoke_requested && b.operators[op.index].revocation_epoch == 1);
    assert(gs_memory::revoke_optional(b,op,2049) == gs_memory::LIMIT);
    assert(gs_memory::revoke_optional(b,op,2048) == 0);
    assert(gs_memory::release_reservation(b,minimum) == 0);
    assert(b.accounts[h.index].counters[gs_memory::QUERY].grants == 1536);
    var empty = gs_memory::reserve_operator(b,op,0,0).handle;
    assert(gs_memory::close_operator(b,op) == gs_memory::BUSY);
    assert(gs_memory::release_reservation(b,empty) == 0);
    minimum = gs_memory::reserve_operator(b,op,1536,100).handle;
    assert(gs_memory::commit(b,minimum) == 0);
    assert(gs_memory::reserve_operator(b,op,1,1).status == gs_memory::LIMIT);
    assert(gs_memory::release_live(b,h,gs_memory::QUERY,100) == 0);
    let stale = op;
    assert(gs_memory::close_operator(b,op) == 0 && gs_memory::close_operator(b,op) == gs_memory::MISUSE);
    assert(gs_memory::operator_index(b,stale) < 0);
    let retained = b.retained;
    for i in 10000 {
        var next = gs_memory::open_operator(b,h,16,16).handle;
        assert(gs_memory::close_operator(b,next) == 0);
    }
    assert(b.retained == retained && b.operators.len == 1);
    let aggregate_owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var operators: gs_memory::Handle[4] = [gs_memory::Handle {};4];
    for i in 4 {
        let opened = gs_memory::open_operator(b,aggregate_owner,8 * gs_memory::MIB,0);
        assert(opened.status == 0); operators[i] = opened.handle;
    }
    let aggregate_before = snapshot(b,aggregate_owner);
    assert(gs_memory::open_operator(b,aggregate_owner,1,0).status == gs_memory::LIMIT);
    unchanged(b,aggregate_owner,aggregate_before);
    for i in 4 { assert(gs_memory::close_operator(b,operators[i]) == 0); }
}
fn slab_lifetimes() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,14,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits {}).handle;
    let other = gs_memory::open(b,gs_memory::Limits {}).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,71) == 0);
    let result = gs_slab::copy_bytes(p,b,h,gs_memory::QUERY,gs_slab::BYTES,"abc");
    assert(result.status == 0);
    var bytes = result.handle;
    let stale = bytes;
    var forged = bytes; forged.owner = other;
    assert(gs_slab::view(p,b,forged).status == gs_memory::MISUSE);
    forged = bytes; forged.pool += 1;
    assert(gs_slab::release(p,b,forged) == gs_memory::MISUSE);
    var foreign = gs_memory::Broker {};
    assert(gs_memory::init(foreign,15,0) == 0);
    assert(gs_slab::view(p,foreign,bytes).status == gs_memory::MISUSE);
    assert(gs_slab::resize(p,b,bytes,20) == 0);
    assert(gs_slab::view(p,b,bytes).bytes[0] == 97 && gs_slab::view(p,b,bytes).bytes[19] == 0);
    assert(gs_slab::resize(p,b,bytes,2) == 0);
    let retained = b.retained;
    assert(gs_slab::release(p,b,bytes) == 0 && gs_slab::release(p,b,bytes) == gs_memory::MISUSE);
    assert(b.retained == retained && gs_slab::view(p,b,stale).status == gs_memory::MISUSE);
    bytes = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,10).handle;
    assert(bytes.index == stale.index && bytes.generation != stale.generation);
    assert(gs_slab::view(p,b,bytes).bytes[0] == 0);
    let old = bytes;
    let charge = p.slots[bytes.index].capacity as u64 + gs_slab::SLOT_CHARGE;
    let new_charge: u64 = 128 + gs_slab::SLOT_CHARGE;
    assert(gs_memory::set_limits(b,h,gs_memory::Limits { query: charge + new_charge - 1 }) == 0);
    let before = snapshot(b,h); let backing = p.bytes.len; let slots = p.slots.len;
    assert(gs_slab::resize(p,b,bytes,100) == gs_memory::LIMIT);
    unchanged(b,h,before);
    assert(bytes.index == old.index && bytes.generation == old.generation && p.bytes.len == backing && p.slots.len == slots);
    assert(gs_slab::view(p,b,bytes).bytes.len == 10);
    assert(gs_memory::set_limits(b,h,gs_memory::Limits {}) == 0);
    assert(gs_slab::resize(p,b,bytes,100) == 0);
    assert(gs_slab::view(p,b,old).status == gs_memory::MISUSE);
    assert(b.accounts[h.index].counters[gs_memory::QUERY].retained == (charge + new_charge));
    assert(b.peak >= b.retained && gs_slab::release(p,b,bytes) == 0);
    assert(gs_memory::set_limits(b,h,gs_memory::Limits { query: charge + new_charge - 1 }) == gs_memory::LIMIT);
}
fn copies_and_exports() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,16,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits {}).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,72) == 0);
    var source: u8[3] = [97,98,99];
    let value = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: source[..] };
    var binding = gs_slab::copy_binding(p,b,h,value).handle;
    source[0] = 122;
    let borrowed = gs_slab::binding(p,b,binding);
    assert(borrowed.status == 0 && borrowed.value.bytes[0] == 97 && borrowed.value.descriptor.tag == gs_value::TEXT);
    let binding_stale = binding;
    assert(gs_slab::release(p,b,binding) == 0);
    assert(gs_slab::binding(p,b,binding_stale).status == gs_memory::MISUSE);
    binding = gs_slab::copy_binding(p,b,h,gs_value::Value { is_null: false, integer: 42 }).handle;
    assert(gs_slab::binding(p,b,binding).value.integer == 42);
    var sql = gs_slab::copy_sql(p,b,h,"select :x").handle;
    assert(gs_slab::view(p,b,sql).bytes.len == 9);
    var invalid: u8[1] = [255];
    let before = snapshot(b,h);
    assert(gs_slab::copy_sql(p,b,h,invalid[..]).status == gs_value::TYPE);
    unchanged(b,h,before);
    var values: gs_value::Value[2] = [gs_value::Value { is_null: false, integer: 7 }, gs_value::Value {}];
    var row = gs_slab::copy_row(p,b,h,values[..]).handle;
    assert(gs_value::validate_directory(gs_slab::view(p,b,row).bytes).fields == 2);
    assert(gs_slab::release(p,b,binding) == 0 && gs_slab::release(p,b,sql) == 0 && gs_slab::release(p,b,row) == 0);
    assert(gs_memory::set_export_limit(b,1024) == 0);
    let export_result = gs_slab::allocate_export(p,b,512);
    assert(export_result.status == 0);
    var exported = export_result.handle;
    let retained = gs_memory::total(b.exports);
    assert(retained == (512 + gs_slab::SLOT_CHARGE + gs_memory::RESERVATION_CHARGE));
    assert(gs_memory::set_export_limit(b,retained - 1) == gs_memory::LIMIT);
    assert(gs_slab::allocate_export(p,b,1).status == gs_memory::LIMIT);
    assert(gs_slab::release(p,b,exported) == 0);
    assert(gs_memory::total(b.exports) == retained);
    exported = gs_slab::allocate_export(p,b,100).handle;
    assert(gs_memory::total(b.exports) == retained);
    assert(gs_slab::release(p,b,exported) == 0);
    assert(gs_memory::set_runtime_limit(b,b.retained) == 0);
    let runtime_before = snapshot(b,h);
    assert(gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,4096).status == gs_memory::LIMIT);
    unchanged(b,h,runtime_before);
}
fn workload_plateau() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,17,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits {}).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,73) == 0);
    var handles: gs_slab::Handle[8] = [gs_slab::Handle {};8];
    for i in 8 { handles[i] = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,8192).handle; }
    for i in 8 { assert(gs_slab::release(p,b,handles[i]) == 0); }
    let retained = b.retained; let length = p.bytes.len;
    for round in 1000 {
        let count = round % 8 + 1;
        for i in count {
            let size = (round * 7919 + i * 101) % 8192 + 1;
            let result = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,size);
            assert(result.status == 0); handles[i] = result.handle;
        }
        for i in count { assert(gs_slab::release(p,b,handles[i]) == 0); }
    }
    assert(p.slots.len == 8 && p.bytes.len == length && b.retained == retained && b.pending == 0);
    var owner = h;
    let first = gs_memory::open(b,gs_memory::Limits {}).handle;
    var temp = first; assert(gs_memory::close(b,temp) == 0);
    let runtime_retained = b.retained;
    for i in 1000 {
        let stale_owner = owner;
        assert(gs_memory::close(b,owner) == 0);
        owner = gs_memory::open(b,gs_memory::Limits {}).handle;
        for j in 8 {
            let moved = gs_slab::allocate(p,b,owner,gs_memory::QUERY,gs_slab::BYTES,8192);
            assert(moved.status == 0); handles[j] = moved.handle;
        }
        assert(gs_memory::connection_index(b,stale_owner) < 0);
        for j in 8 { assert(gs_slab::release(p,b,handles[j]) == 0); }
    }
    assert(b.accounts.len == 2 && p.slots.len == 8 && b.retained == runtime_retained);
}
fn exhausted_generations() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,18,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits {}).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,74) == 0);
    var bytes = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,1).handle;
    p.slots[bytes.index].generation = gs_memory::MAX_GENERATION - 1;
    bytes.generation = gs_memory::MAX_GENERATION - 1;
    assert(gs_slab::release(p,b,bytes) == 0);
    bytes = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,1).handle;
    assert(bytes.generation == gs_memory::MAX_GENERATION);
    let retired = bytes.index;
    assert(gs_slab::release(p,b,bytes) == 0 && p.slots[retired].retired);
    let next = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,1);
    assert(next.status == 0 && next.handle.index != retired && p.slots.len == 2);
    var token = gs_memory::reserve(b,h,gs_memory::CLEAN,1,0).handle;
    b.reservations[token.index].generation = gs_memory::MAX_GENERATION;
    token.generation = gs_memory::MAX_GENERATION;
    let token_index = token.index;
    assert(gs_memory::release_reservation(b,token) == 0);
    token = gs_memory::reserve(b,h,gs_memory::CLEAN,1,0).handle;
    assert(token.index != token_index && gs_memory::release_reservation(b,token) == 0);
}
fn operator_slabs() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,19,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits { query: 2048 }).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,75) == 0);
    var op = gs_slab::open_operator(p,b,h,512,512).handle;
    let result = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,256);
    assert(result.status == 0);
    var bytes = result.handle;
    assert(b.operators[op.index].used == 512);
    assert(gs_slab::release(p,b,bytes) == 0);
    let before = b.retained;
    for i in 1000 {
        bytes = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,128).handle;
        assert(gs_slab::release(p,b,bytes) == 0);
    }
    assert(b.retained == before && b.operators[op.index].used == 512);
    assert(gs_slab::revoke_optional(p,b,op,512) == 0);
    assert(gs_slab::close_operator(p,b,op) == 0);
    op = gs_slab::open_operator(p,b,h,512,0).handle;
    bytes = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,128).handle;
    assert(b.operators[op.index].used == 512 && b.retained == before);
    assert(gs_slab::release(p,b,bytes) == 0 && gs_slab::close_operator(p,b,op) == 0);
}
fn slab_failure_boundaries() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,20,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits {}).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,76) == 0);
    for c in 9 {
        let bytes = gs_slab::class_capacity(c);
        let retained = b.accounts[h.index].counters[gs_memory::QUERY].retained;
        let charge = bytes as u64 + gs_slab::SLOT_CHARGE;
        assert(gs_memory::set_limits(b,h,gs_memory::Limits { query: retained + charge - 1 }) == 0);
        let before = snapshot(b,h); let length = p.bytes.len; let slots = p.slots.len;
        let result = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,bytes);
        assert(result.status == gs_memory::LIMIT);
        unchanged(b,h,before);
        assert(p.bytes.len == length && p.slots.len == slots);
        assert(gs_memory::set_limits(b,h,gs_memory::Limits { query: retained + charge }) == 0);
        let success = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,bytes);
        assert(success.status == 0);
        var handle = success.handle; assert(gs_slab::release(p,b,handle) == 0);
    }
}
fn cross_connection_capacity() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,21,0) == 0);
    var source = gs_memory::open(b,gs_memory::Limits {}).handle;
    let target = gs_memory::open(b,gs_memory::Limits {}).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,77) == 0);
    var bytes = gs_slab::allocate(p,b,source,gs_memory::QUERY,gs_slab::BYTES,1024).handle;
    let slot = bytes.index;
    let charge = 1024 + gs_slab::SLOT_CHARGE;
    assert(gs_slab::release(p,b,bytes) == 0);
    assert(gs_memory::set_limits(b,target,gs_memory::Limits { total: gs_memory::ACCOUNT_CHARGE + charge - 1 }) == 0);
    let source_before = snapshot(b,source); let target_before = snapshot(b,target);
    assert(gs_slab::allocate(p,b,target,gs_memory::QUERY,gs_slab::BYTES,1024).status == gs_memory::LIMIT);
    unchanged(b,source,source_before); unchanged(b,target,target_before);
    assert(gs_memory::same(p.slots[slot].owner,source));
    let physical_owner = p.slots[slot].charge_owner;
    assert(gs_memory::same_retained(physical_owner,gs_memory::retained_owner(b,source)));
    let storage_owner = source;
    assert(gs_memory::close(b,source) == 0);
    var reopened = gs_memory::open(b,gs_memory::Limits {}).handle;
    assert(reopened.index == storage_owner.index && reopened.generation != storage_owner.generation);
    assert(gs_memory::close(b,reopened) == 0);
    assert(gs_memory::retained_index(b,physical_owner) == storage_owner.index);
    assert(gs_memory::retained_owner(b,storage_owner).broker == 0);
    let retained = b.retained;
    assert(gs_memory::set_limits(b,target,gs_memory::Limits { total: gs_memory::ACCOUNT_CHARGE + charge }) == 0);
    assert(gs_memory::set_runtime_limit(b,retained) == 0);
    let moved = gs_slab::allocate(p,b,target,gs_memory::QUERY,gs_slab::BYTES,1024);
    assert(moved.status == 0 && moved.handle.index == slot && b.retained == retained);
    assert(b.accounts[storage_owner.index].counters[gs_memory::QUERY].retained == 0);
    bytes = moved.handle;
    assert(gs_memory::same_retained(p.slots[slot].charge_owner,gs_memory::retained_owner(b,target)));
    assert(gs_slab::release(p,b,bytes) == 0 && b.retained == retained);
    assert(gs_memory::set_runtime_limit(b,retained - 1) == gs_memory::LIMIT);
}
fn empty_slab_lifetimes() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,22,0) == 0);
    var h = gs_memory::open(b,gs_memory::Limits {}).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,78) == 0);
    var bytes = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,0).handle;
    assert(b.accounts[h.index].counters[gs_memory::QUERY].live == gs_slab::SLOT_CHARGE);
    assert(gs_memory::close(b,h) == gs_memory::BUSY);
    assert(gs_slab::resize(p,b,bytes,12) == 0 && gs_slab::resize(p,b,bytes,0) == 0);
    assert(b.accounts[h.index].counters[gs_memory::QUERY].live == gs_slab::SLOT_CHARGE);
    assert(gs_memory::close(b,h) == gs_memory::BUSY);
    assert(gs_slab::release(p,b,bytes) == 0);
    for i in 2 {
        let value = gs_value::Value { is_null: i == 0, integer: 42 };
        var binding = gs_slab::copy_binding(p,b,h,value).handle;
        assert(gs_slab::binding(p,b,binding).value.is_null == (i == 0));
        assert(b.accounts[h.index].counters[gs_memory::METADATA].live == gs_slab::SLOT_CHARGE);
        assert(gs_memory::close(b,h) == gs_memory::BUSY);
        assert(gs_slab::release(p,b,binding) == 0);
    }
    assert(gs_memory::close(b,h) == 0);
}
fn repeated_pooled_minimum() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,23,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits { query: 8192 }).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,79) == 0);
    let charge = 4096 + gs_slab::SLOT_CHARGE;
    var op = gs_slab::open_operator(p,b,h,charge,0).handle;
    var bytes = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,4096).handle;
    assert(gs_slab::release(p,b,bytes) == 0 && gs_slab::close_operator(p,b,op) == 0);
    let retained = b.retained;
    assert(gs_memory::set_runtime_limit(b,retained) == 0);
    for i in 1000 {
        let opened = gs_slab::open_operator(p,b,h,charge,0);
        assert(opened.status == 0 && opened.required == charge && opened.available == 0);
        op = opened.handle;
        assert(b.operators[op.index].retained_credit == charge && b.grants == 0);
        let before = snapshot(b,h);
        assert(gs_memory::reserve_operator(b,op,1,1).status == gs_memory::LIMIT);
        unchanged(b,h,before);
        bytes = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,4096).handle;
        assert(b.operators[op.index].used == charge && b.operators[op.index].retained_credit == 0);
        assert(b.accounts[h.index].counters[gs_memory::QUERY].retained_grants == 0);
        assert(gs_slab::release(p,b,bytes) == 0);
        bytes = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,4096).handle;
        assert(b.operators[op.index].used == charge);
        assert(gs_slab::release(p,b,bytes) == 0 && gs_slab::close_operator(p,b,op) == 0);
    }
    assert(b.retained == retained && p.slots.len == 1 && b.grants == 0);
}
fn retained_credit_revocation() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,24,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits { query: 1024 }).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,80) == 0);
    var first = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,256).handle;
    var second = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,256).handle;
    assert(gs_slab::release(p,b,first) == 0 && gs_slab::release(p,b,second) == 0);
    var op = gs_slab::open_operator(p,b,h,512,512).handle;
    assert(b.operators[op.index].retained_credit == 1024 && b.grants == 0);
    let before = snapshot(b,h);
    assert(gs_slab::open_operator(p,b,h,1,0).status == gs_memory::LIMIT);
    assert(gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,256).status == gs_memory::LIMIT);
    assert(gs_slab::revoke_optional(p,b,op,1) == gs_memory::LIMIT);
    unchanged(b,h,before);
    assert(gs_memory::request_revocation(b,op).available == 512);
    assert(gs_slab::revoke_optional(p,b,op,512) == 0);
    assert(b.operators[op.index].minimum == 512 && b.operators[op.index].optional == 0);
    assert(b.operators[op.index].retained_credit == 512);
    assert(!p.slots[0].grant_reserved && p.slots[1].grant_reserved);
    first = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,256).handle;
    assert(first.index == 1 && b.operators[op.index].used == 512);
    assert(gs_slab::release(p,b,first) == 0 && gs_slab::close_operator(p,b,op) == 0);
    op = gs_slab::open_operator(p,b,h,0,1024).handle;
    assert(gs_slab::revoke_optional(p,b,op,1024) == 0);
    assert(!p.slots[0].grant_reserved && !p.slots[1].grant_reserved);
    assert(b.accounts[h.index].counters[gs_memory::QUERY].retained_grants == 0);
    assert(gs_slab::close_operator(p,b,op) == 0 && b.grants == 0);
    op = gs_slab::open_operator(p,b,h,1024,0).handle;
    assert(gs_slab::close_operator(p,b,op) == 0);
    assert(!p.slots[0].grant_reserved && !p.slots[1].grant_reserved);
    assert(b.accounts[h.index].counters[gs_memory::QUERY].retained_grants == 0 && b.grants == 0);
}
fn mixed_retained_grants() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,28,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits { query: 4096 }).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,84) == 0);
    var bytes = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,256).handle;
    assert(gs_slab::release(p,b,bytes) == 0);
    let opened = gs_slab::open_operator(p,b,h,1024,4096);
    assert(opened.status == 0 && opened.required == 1024 && opened.available == 3072);
    var op = opened.handle;
    assert(b.operators[op.index].retained_credit == 512 && b.grants == 3584);
    assert(gs_slab::revoke_optional(p,b,op,3072) == 0);
    assert(b.operators[op.index].retained_credit == 512 && b.grants == 512 && p.slots[0].grant_reserved);
    let before = snapshot(b,h);
    assert(gs_memory::reserve_operator(b,op,513,0).status == gs_memory::LIMIT);
    unchanged(b,h,before);
    var token = gs_memory::reserve_operator(b,op,512,0).handle;
    assert(gs_memory::release_reservation(b,token) == 0 && b.grants == 512);
    token = gs_memory::reserve_operator(b,op,512,0).handle;
    assert(gs_memory::commit(b,token) == 0);
    bytes = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,256).handle;
    assert(b.operators[op.index].used == 1024 && b.operators[op.index].retained_credit == 0 && b.grants == 0);
    assert(gs_slab::release(p,b,bytes) == 0 && gs_slab::close_operator(p,b,op) == 0);
}
fn retained_operator_transfers() {
    // Foreign-account QUERY and own-account METADATA both replace an unbacked
    // grant at the exact target query/total/runtime quota.
    for own in 2 {
        var b = gs_memory::Broker {};
        assert(gs_memory::init(b,25 + own as u64,0) == 0);
        var source = gs_memory::open(b,gs_memory::Limits {}).handle;
        let target = if own == 1 { source } else { gs_memory::open(b,gs_memory::Limits {}).handle };
        let category = if own == 1 { gs_memory::METADATA } else { gs_memory::QUERY };
        var p = gs_slab::Pool {};
        assert(gs_slab::init(p,b,81 + own as u64) == 0);
        var bytes = gs_slab::allocate(p,b,source,category,gs_slab::BYTES,4096).handle;
        let slot = bytes.index;
        let charge = 4096 + gs_slab::SLOT_CHARGE;
        assert(gs_slab::release(p,b,bytes) == 0);
        if own == 0 { assert(gs_memory::close(b,source) == 0); }
        var op = gs_memory::open_operator(b,target,charge,0).handle;
        assert(b.operators[op.index].retained_credit == 0);
        let exact_total = gs_memory::total(b.accounts[target.index]);
        assert(gs_memory::set_limits(b,target,gs_memory::Limits { query: charge, total: exact_total }) == 0);
        let retained = b.retained;
        assert(gs_memory::set_runtime_limit(b,retained + b.grants) == 0);
        let claimed = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,4096);
        assert(claimed.status == 0 && claimed.handle.index == slot);
        bytes = claimed.handle;
        assert(b.retained == retained && b.grants == 0 && b.operators[op.index].used == charge);
        assert(b.accounts[target.index].counters[gs_memory::QUERY].live == charge);
        assert(gs_memory::same(p.slots[slot].owner,target));
        assert(gs_slab::release(p,b,bytes) == 0 && gs_memory::close_operator(b,op) == 0);
    }
    // An own QUERY slot not credited during raw broker admission is also reusable.
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,27,0) == 0);
    let h = gs_memory::open(b,gs_memory::Limits { query: 8704 }).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,83) == 0);
    var bytes = gs_slab::allocate(p,b,h,gs_memory::QUERY,gs_slab::BYTES,4096).handle;
    assert(gs_slab::release(p,b,bytes) == 0);
    var op = gs_memory::open_operator(b,h,4352,0).handle;
    bytes = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,4096).handle;
    assert(b.operators[op.index].used == 4352 && b.grants == 0 && p.slots.len == 1);
    assert(gs_slab::release(p,b,bytes) == 0 && gs_memory::close_operator(b,op) == 0);
}
fn reopened_retained_plateau() {
    var b = gs_memory::Broker {};
    let charge = 4096 + gs_slab::SLOT_CHARGE;
    let metadata = gs_memory::ACCOUNT_CHARGE + gs_memory::RESERVATION_CHARGE + gs_memory::OPERATOR_CHARGE;
    let limits = gs_memory::Limits { clean: 0, dirty: 0, query: charge,
        metadata: metadata, private_db: 0, total: metadata + charge };
    let cap = gs_memory::ROOT_CHARGE + metadata + charge;
    assert(gs_memory::init(b,29,cap) == 0);
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,85) == 0);
    var owner = gs_memory::open(b,limits).handle;
    var op = gs_slab::open_operator(p,b,owner,charge,0).handle;
    let first = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,4096);
    assert(first.status == 0);
    var bytes = first.handle; let stale_slab = bytes; let stale_operator = op;
    var token = gs_memory::reserve(b,owner,gs_memory::QUERY,0,0).handle;
    let stale_reservation = token;
    assert(gs_memory::release_reservation(b,token) == 0);
    assert(gs_slab::release(p,b,bytes) == 0 && gs_slab::close_operator(p,b,op) == 0);
    let stale_owner = owner;
    let physical_owner = p.slots[first.handle.index].charge_owner;
    assert(gs_memory::close(b,owner) == 0);
    assert(b.retained == cap && b.peak == cap && b.pending == 0 && b.grants == 0);
    for round in 4000 {
        let opened = gs_memory::open(b,limits);
        assert(opened.status == 0); owner = opened.handle;
        assert(owner.index == stale_owner.index && owner.generation > stale_owner.generation);
        assert(gs_memory::connection_index(b,stale_owner) < 0);
        assert(gs_memory::reserve(b,stale_owner,gs_memory::QUERY,0,0).status == gs_memory::MISUSE);
        assert(gs_memory::reuse_live(b,stale_owner,gs_memory::QUERY,0) == gs_memory::MISUSE);
        assert(gs_memory::release_live(b,stale_owner,gs_memory::QUERY,0) == gs_memory::MISUSE);
        assert(gs_memory::discard_retained(b,stale_owner,gs_memory::QUERY,1) == gs_memory::MISUSE);
        assert(gs_slab::view(p,b,stale_slab).status == gs_memory::MISUSE);
        var old_slab = stale_slab;
        assert(gs_slab::release(p,b,old_slab) == gs_memory::MISUSE);
        assert(gs_slab::resize(p,b,old_slab,1) == gs_memory::MISUSE);
        assert(gs_slab::allocate_operator(p,b,stale_operator,gs_slab::BYTES,1).status == gs_memory::MISUSE);
        var old_operator = stale_operator;
        assert(gs_slab::close_operator(p,b,old_operator) == gs_memory::MISUSE);
        var old_reservation = stale_reservation;
        assert(gs_memory::commit(b,old_reservation) == gs_memory::MISUSE);
        assert(gs_memory::release_reservation(b,old_reservation) == gs_memory::MISUSE);
        let granted = gs_slab::open_operator(p,b,owner,charge,0);
        assert(granted.status == 0); op = granted.handle;
        assert(b.operators[op.index].retained_credit == charge && b.grants == 0);
        let claimed = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,4096);
        assert(claimed.status == 0 && claimed.handle.index == first.handle.index);
        bytes = claimed.handle;
        assert(gs_slab::release(p,b,bytes) == 0 && gs_slab::close_operator(p,b,op) == 0);
        let normal = gs_slab::allocate(p,b,owner,gs_memory::QUERY,gs_slab::BYTES,4096);
        assert(normal.status == 0 && normal.handle.index == first.handle.index);
        bytes = normal.handle;
        assert(gs_slab::release(p,b,bytes) == 0);
        assert(gs_memory::close(b,owner) == 0);
        assert(gs_memory::same_retained(p.slots[first.handle.index].charge_owner,physical_owner));
        assert(b.accounts.len == 1 && b.reservations.len == 1 && b.operators.len == 1);
        assert(p.slots.len == 1 && p.bytes.len == 4096);
        assert(b.retained == cap && b.peak == cap && b.pending == 0 && b.grants == 0);
    }
}
fn reopened_changed_limits() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,30,0) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,86) == 0);
    var bytes = gs_slab::allocate(p,b,owner,gs_memory::QUERY,gs_slab::BYTES,1024).handle;
    let charge = 1024 + gs_slab::SLOT_CHARGE;
    assert(gs_slab::release(p,b,bytes) == 0);
    let stale = owner;
    let metadata = b.accounts[owner.index].metadata_floor;
    let retained = b.retained;
    assert(gs_memory::close(b,owner) == 0 && gs_memory::set_runtime_limit(b,retained) == 0);
    assert(gs_memory::open(b,gs_memory::Limits { query: charge - 1 }).status == gs_memory::LIMIT);
    assert(gs_memory::open(b,gs_memory::Limits { metadata: metadata - 1 }).status == gs_memory::LIMIT);
    assert(gs_memory::open(b,gs_memory::Limits { total: metadata + charge - 1 }).status == gs_memory::LIMIT);
    assert(b.accounts.len == 1 && b.retained == retained && !b.accounts[stale.index].active);
    let changed = gs_memory::Limits { clean: 0, dirty: 0, query: charge,
        metadata: metadata, private_db: 0, total: metadata + charge };
    let opened = gs_memory::open(b,changed);
    assert(opened.status == 0 && opened.handle.index == stale.index && opened.handle.generation != stale.generation);
    owner = opened.handle;
    var stale_copy = stale;
    assert(gs_memory::close(b,stale_copy) == gs_memory::MISUSE);
    assert(gs_memory::set_limits(b,stale,gs_memory::Limits {}) == gs_memory::MISUSE);
    let reused = gs_slab::allocate(p,b,owner,gs_memory::QUERY,gs_slab::BYTES,1024);
    assert(reused.status == 0); bytes = reused.handle;
    assert(gs_slab::release(p,b,bytes) == 0 && gs_memory::close(b,owner) == 0);
    assert(b.retained == retained && b.accounts.len == 1 && p.slots.len == 1);
}

fn retained_generation_retirement() {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,31,0) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var p = gs_slab::Pool {};
    assert(gs_slab::init(p,b,87) == 0);
    var bytes = gs_slab::allocate(p,b,owner,gs_memory::QUERY,gs_slab::BYTES,256).handle;
    let slot = bytes.index;
    let charge = 256 + gs_slab::SLOT_CHARGE;
    let physical = p.slots[slot].charge_owner;
    let original = owner;
    assert(gs_slab::release(p,b,bytes) == 0);
    b.accounts[owner.index].generation = gs_memory::MAX_GENERATION - 1;
    owner.generation = gs_memory::MAX_GENERATION - 1;
    let penultimate = owner;
    assert(gs_memory::close(b,owner) == 0);
    let reopened = gs_memory::open(b,gs_memory::Limits {});
    assert(reopened.status == 0 && reopened.handle.index == original.index);
    owner = reopened.handle;
    assert(owner.generation == gs_memory::MAX_GENERATION);
    assert(gs_memory::connection_index(b,original) < 0 && gs_memory::connection_index(b,penultimate) < 0);
    assert(gs_memory::transfer_retained(b,physical,gs_memory::QUERY,penultimate,gs_memory::QUERY,charge) == gs_memory::MISUSE);
    var op = gs_slab::open_operator(p,b,owner,charge,0).handle;
    assert(b.operators[op.index].retained_credit == charge);
    b.operators[op.index].generation = gs_memory::MAX_GENERATION;
    let old_operator = op;
    // The synthetic exhaustion must also update the free block's reserved lease.
    op.generation = gs_memory::MAX_GENERATION;
    p.slots[slot].operator_handle = op;
    bytes = gs_slab::allocate_operator(p,b,op,gs_slab::BYTES,256).handle;
    assert(bytes.index == slot && gs_slab::release(p,b,bytes) == 0);
    let retired_operator = op;
    assert(gs_slab::close_operator(p,b,op) == 0);
    assert(gs_memory::operator_index(b,old_operator) < 0 && gs_memory::operator_index(b,retired_operator) < 0);
    op = gs_slab::open_operator(p,b,owner,charge,0).handle;
    assert(op.index != retired_operator.index && gs_slab::close_operator(p,b,op) == 0);
    let retired_account = owner;
    assert(gs_memory::close(b,owner) == 0);
    let retained = b.retained;
    assert(gs_memory::set_runtime_limit(b,retained + gs_memory::ACCOUNT_CHARGE) == 0);
    let replacement = gs_memory::open(b,gs_memory::Limits {});
    assert(replacement.status == 0 && replacement.handle.index != retired_account.index);
    owner = replacement.handle;
    assert(gs_memory::retained_index(b,physical) == retired_account.index);
    assert(gs_memory::connection_index(b,retired_account) < 0);
    assert(gs_memory::retained_owner(b,retired_account).broker == 0);
    let target_before = snapshot(b,owner);
    assert(gs_memory::transfer_retained(b,physical,gs_memory::METADATA,owner,gs_memory::METADATA,1) == gs_memory::MISUSE);
    assert(gs_memory::transfer_retained(b,gs_memory::RetainedOwner { b.identity + 1, physical.index },
        gs_memory::QUERY,owner,gs_memory::QUERY,charge) == gs_memory::MISUSE);
    assert(gs_memory::transfer_retained(b,gs_memory::retained_owner(b,gs_memory::export_handle(b)),
        gs_memory::EXPORT,owner,gs_memory::QUERY,charge) == gs_memory::MISUSE);
    unchanged(b,owner,target_before);
    let moved = gs_slab::allocate(p,b,owner,gs_memory::QUERY,gs_slab::BYTES,256);
    assert(moved.status == 0 && moved.handle.index == slot);
    bytes = moved.handle;
    assert(b.accounts[retired_account.index].counters[gs_memory::QUERY].retained == 0);
    assert(gs_slab::release(p,b,bytes) == 0 && gs_memory::close(b,owner) == 0);
    assert(b.retained == retained + gs_memory::ACCOUNT_CHARGE && b.accounts.len == 2 && p.slots.len == 1);
}

fn inactive_retained_cleanup() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,32,0) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    let physical = gs_memory::retained_owner(b,owner);
    let reserved = gs_memory::reserve(b,owner,gs_memory::METADATA,4096,4096);
    assert(reserved.status == 0); var token = reserved.handle; assert(gs_memory::commit(b,token) == 0);
    let live = snapshot(b,owner);
    assert(gs_memory::discard_retained_owner(b,physical,gs_memory::METADATA,1) == gs_memory::MISUSE);
    unchanged(b,owner,live);
    assert(gs_memory::reuse_live(b,owner,gs_memory::METADATA,1) == gs_memory::LIMIT);
    assert(gs_memory::reserve(b,owner,gs_memory::METADATA,0,1).status == gs_memory::LIMIT);
    assert(gs_memory::transfer_retained(b,physical,gs_memory::METADATA,owner,gs_memory::METADATA,1) == gs_memory::MISUSE);
    unchanged(b,owner,live);
    assert(gs_memory::release_live(b,owner,gs_memory::METADATA,4096) == 0);
    let stale = owner; assert(gs_memory::close(b,owner) == 0);
    let closed = snapshot(b,stale); let cap = b.retained;
    assert(gs_memory::set_runtime_limit(b,cap) == 0);
    assert(gs_memory::discard_retained(b,stale,gs_memory::METADATA,4096) == gs_memory::MISUSE);
    assert(gs_memory::discard_retained_owner(b,gs_memory::RetainedOwner { b.identity + 1,physical.index },
        gs_memory::METADATA,4096) == gs_memory::MISUSE);
    assert(gs_memory::discard_retained_owner(b,physical,-1,0) == gs_memory::MISUSE);
    assert(gs_memory::discard_retained_owner(b,physical,gs_memory::METADATA,4097) == gs_memory::MISUSE);
    unchanged(b,stale,closed);
    assert(gs_memory::discard_retained_owner(b,physical,gs_memory::METADATA,4096) == 0);
    assert(b.retained == cap - 4096 && b.accounts[stale.index].counters[gs_memory::METADATA].retained == b.accounts[stale.index].metadata_floor);
    assert(gs_memory::discard_retained_owner(b,physical,gs_memory::METADATA,1) == gs_memory::MISUSE);
    let reopened = gs_memory::open(b,gs_memory::Limits {}); assert(reopened.status == 0); owner = reopened.handle;
    let replacement = gs_memory::reserve(b,owner,gs_memory::METADATA,4096,4096);
    assert(replacement.status == 0); token = replacement.handle; assert(gs_memory::commit(b,token) == 0);
    assert(b.retained == cap && b.pending == 0);
    assert(gs_memory::release_live(b,owner,gs_memory::METADATA,4096) == 0);
    assert(gs_memory::discard_retained(b,owner,gs_memory::METADATA,4096) == 0);
    assert(gs_memory::close(b,owner) == 0);
}

fn main() {
    reservation_protocol(); reservation_failures(); operator_grants(); slab_lifetimes();
    copies_and_exports(); workload_plateau(); exhausted_generations(); operator_slabs();
    slab_failure_boundaries(); cross_connection_capacity();
    empty_slab_lifetimes(); repeated_pooled_minimum(); retained_credit_revocation(); retained_operator_transfers();
    mixed_retained_grants();
    reopened_retained_plateau(); reopened_changed_limits();
    retained_generation_retirement();
    inactive_retained_cleanup();
    print("memory broker and reusable slab checks passed");
}
