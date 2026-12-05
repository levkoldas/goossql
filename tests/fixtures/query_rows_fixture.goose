import os;
import goossql from "../../src";
import goossql.query_rows;
namespace gs_query_rows_fixture;

// Run with an existing private parent directory. The memory-only half neither
// initializes native IO nor opens a directory; the spill half uses real files.
const TEXT = "materialized\0café λ 🙂";
const EMPTY_VALUES: gs_value::Value[0] = [];
fn values(number: i64, blob: const u8[:]) -> gs_value::Value[8] {
    return [
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, is_null: false, integer: number % 2 },
        gs_value::Value { is_null: false, integer: number },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DOUBLE }, is_null: false, real: number as f64 + 0.25 },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: 3 }, is_null: number % 3 == 0, integer: number - 123456 },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: TEXT },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: blob },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DATE }, is_null: number % 5 == 0, integer: 719162 + number },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TIMESTAMP }, is_null: false, integer: 1000000 + number }
    ];
}
fn check(row: gs_spool::Row, number: i64, meter: gs_work::Meter&, context: gs_work::Pure&) {
    assert(row.status == 0 && !row.end);
    let directory = gs_value::validate_directory_metered(row.bytes,meter,context,gs_work::uninterrupted);
    assert(directory.status == 0 && directory.fields == 8);
    let blob: u8[3] = [0,(number % 256) as u8,255];
    let expected = values(number,blob);
    for field in expected.len {
        let decoded = gs_value::decode_field_metered(row.bytes,directory,field,expected[field].descriptor,meter,context,gs_work::uninterrupted);
        assert(decoded.status == 0 && decoded.value.is_null == expected[field].is_null);
        if !decoded.value.is_null {
            if field == 2 { assert(decoded.value.real == expected[field].real); }
            else if field == 4 || field == 5 { assert(decoded.value.bytes == expected[field].bytes); }
            else { assert(decoded.value.integer == expected[field].integer); }
        }
    }
}
fn decode(row: gs_spool::Row, output: gs_value::Value[:], meter: gs_work::Meter&, context: gs_work::Pure&) {
    assert(row.status == 0 && !row.end && output.len == 8);
    let directory = gs_value::validate_directory_metered(row.bytes,meter,context,gs_work::uninterrupted);
    assert(directory.status == 0 && directory.fields == output.len);
    let descriptors = values(0,"");
    for field in output.len {
        let decoded = gs_value::decode_field_metered(row.bytes,directory,field,descriptors[field].descriptor,meter,context,gs_work::uninterrupted);
        assert(decoded.status == 0); output[field] = decoded.value;
    }
}
fn memory_only() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,2401,0) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle; assert(owner.broker != 0);
    assert(gs_temporary::admit(b,owner,4096) == 0);
    var slab = gs_slab::Pool {}; assert(gs_slab::init(slab,b,2402) == 0);
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
    var temporary_pool = gs_temporary::RunPool {};
    assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,b,owner,2405) == 0);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,owner); assert(temporary_lease.status == 0);
    let r: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var p = gs_query_rows::Pool {}; var t = gs_native_budget::Tracker {};
    var q = gs_temporary::Quota {}; assert(gs_temporary::init_quota(b,owner,q,2403,0) == 0);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {}; var io = gs_native::IOBudget {};
    let calls = io.calls_left;
    var h = gs_query_rows::open(b,p,owner,2404,1,65536,4096).handle; assert(h.runtime != 0);
    assert(p.stores[h.index].workspace.retained == 0 && b.accounts[owner.index].counters[gs_memory::QUERY].live == 0);
    assert(gs_query_rows::max_row_bytes(p,h) == 0);
    var blob: u8[3] = [0,0,255];
    for number in 128 {
        blob[1] = (number % 256) as u8; let row = values(number,blob);
        assert(gs_query_rows::append(b,slab,t,r,q,p,h,row,0,meter,context,io,gs_work::uninterrupted).status == 0);
        blob[1] = 99;
    }
    assert(gs_query_rows::count(p,h) == 128 && p.blocks.len == 1 && slab.slots.len == 1);
    let first_width = gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted).bytes.len;
    let full_width = gs_query_rows::read(b,slab,r,p,h,1,meter,context,io,gs_work::uninterrupted).bytes.len;
    assert(full_width > first_width && gs_query_rows::max_row_bytes(p,h) == full_width);
    assert(p.stores[h.index].workspace.retained == 0);
    assert(!r.active && r.directory == 0 && q.used == 0 && io.calls_left == calls && p.spools.len == 0);
    let positions: u64[5] = [0,127,31,64,1];
    for number in positions { check(gs_query_rows::read(b,slab,r,p,h,number,meter,context,io,gs_work::uninterrupted),number as i64,meter,context); }
    let borrowed = gs_query_rows::read(b,slab,r,p,h,10,meter,context,io,gs_work::uninterrupted);
    var other = gs_query_rows::open(b,p,owner,2404,1,4096,4096).handle;
    blob[1] = 17; let other_values = values(17,blob);
    assert(gs_query_rows::append(b,slab,t,r,q,p,other,other_values,0,meter,context,io,gs_work::uninterrupted).status == 0);
    check(gs_query_rows::read(b,slab,r,p,other,0,meter,context,io,gs_work::uninterrupted),17,meter,context);
    assert(gs_query_rows::close(b,slab,t,r,q,p,other,meter,context,io,gs_work::uninterrupted).status == 0);
    check(borrowed,10,meter,context);
    assert(gs_query_rows::read(b,slab,r,p,h,128,meter,context,io,gs_work::uninterrupted).end);
    assert(gs_query_rows::read(b,slab,r,p,h,129,meter,context,io,gs_work::uninterrupted).status == gs_temporary::MISUSE);
    var wrong = h; wrong.invocation += 1;
    assert(gs_query_rows::read(b,slab,r,p,wrong,0,meter,context,io,gs_work::uninterrupted).status == gs_temporary::MISUSE);
    wrong = h; wrong.runtime += 1; assert(gs_query_rows::count(p,wrong) == 0);
    wrong = h; wrong.generation += 1;
    assert(gs_query_rows::close(b,slab,t,r,q,p,wrong,meter,context,io,gs_work::uninterrupted).status == gs_temporary::MISUSE);
    assert(gs_query_rows::seal(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(!r.active && io.calls_left == calls && p.spools.len == 0);
    assert(gs_query_rows::append(b,slab,t,r,q,p,h,other_values,0,meter,context,io,gs_work::uninterrupted).status == gs_temporary::MISUSE);
    let stale = h; meter.status = gs_work::CANCELLED;
    let retained = b.retained;
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0 && h.runtime == 0 && b.retained == retained);
    meter = gs_work::unlimited();
    assert(gs_query_rows::read(b,slab,r,p,stale,0,meter,context,io,gs_work::uninterrupted).status == gs_temporary::MISUSE);
    assert(gs_query_rows::max_row_bytes(p,stale) == 0);
    h = gs_query_rows::open(b,p,owner,2404,2,65536,4096).handle;
    assert(h.index == stale.index && h.generation != stale.generation && b.retained == retained);
    assert(gs_query_rows::max_row_bytes(p,h) == 0);
    assert(gs_query_rows::append(b,slab,t,r,q,p,h,other_values,0,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(b.retained == retained);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    // Zero fields use a permanent zero-length owner and still encode a real row.
    h = gs_query_rows::open(b,p,owner,2404,3,4096,4096).handle;
    assert(gs_query_rows::append(b,slab,t,r,q,p,h,EMPTY_VALUES,0,meter,context,io,gs_work::uninterrupted).status == 0);
    let empty = gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted);
    assert(empty.status == 0 && empty.bytes.len == 12 && gs_value::validate_directory(empty.bytes).fields == 0);
    assert(gs_query_rows::max_row_bytes(p,h) == 12);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    // A required spill with quota zero fails without a directory or native IO.
    h = gs_query_rows::open(b,p,owner,2404,4,1,4096).handle;
    let needs_spill = gs_query_rows::append(b,slab,t,r,q,p,h,other_values,0,meter,context,io,gs_work::uninterrupted);
    assert(needs_spill.status == gs_temporary::LIMIT && needs_spill.subcode == gs_error::QUERY_MEMORY);
    assert(!r.active && r.directory == 0 && q.used == 0 && io.calls_left == calls);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    h = gs_query_rows::open(b,p,owner,2404,5,4096,12).handle;
    let too_wide = gs_query_rows::append(b,slab,t,r,q,p,h,other_values,0,meter,context,io,gs_work::uninterrupted);
    assert(too_wide.status == gs_temporary::LIMIT && too_wide.subcode == gs_error::ROW_BYTES);
    assert(too_wide.required == gs_value::row_size(other_values).bytes as u64 && too_wide.available == 12);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    h = gs_query_rows::open(b,p,owner,2404,6,4096,4096).handle;
    var limited = gs_work::Meter { remaining: 1 };
    let work_limit = gs_query_rows::append(b,slab,t,r,q,p,h,other_values,0,limited,context,io,gs_work::uninterrupted);
    assert(work_limit.status == gs_work::LIMIT && work_limit.subcode == 0);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,limited,context,io,gs_work::uninterrupted).status == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,q) == 0);
    assert(gs_memory::release_live(b,owner,gs_memory::METADATA,4096) == 0);
    assert(gs_memory::live_total(b.accounts[owner.index]) == 0 && gs_memory::close(b,owner) == 0);
    assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,b) == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,b) == 0);
}
fn workspace_limit(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&, parent: u64,
                   meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    var limits = gs_memory::Limits {}; limits.query = 8 * gs_query_rows::VALUE_CHARGE - 1;
    var owner = gs_memory::open(b,limits).handle; assert(owner.broker != 0);
    assert(gs_temporary::admit(b,owner,4096) == 0);
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
    var temporary_pool = gs_temporary::RunPool {};
    assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,b,owner,2425) == 0);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,owner); assert(temporary_lease.status == 0);
    let r: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var p = gs_query_rows::Pool {}; var q = gs_temporary::Quota {};
    assert(gs_temporary::init_quota(b,owner,q,2423,1048576) == 0);
    var h = gs_query_rows::open(b,p,owner,2424,1,1,4096).handle; assert(h.runtime != 0);
    let blob: u8[3] = [0,1,255]; let row = values(1,blob);
    let result = gs_query_rows::append(b,slab,t,r,q,p,h,row,parent,meter,context,io,gs_work::uninterrupted);
    assert(result.status == gs_temporary::LIMIT && result.native_status == 0);
    assert(p.stores[h.index].workspace.retained == 0);
    assert(b.accounts[owner.index].counters[gs_memory::QUERY].retained < 8 * gs_query_rows::VALUE_CHARGE);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(b.accounts[owner.index].counters[gs_memory::QUERY].live == 0);
    assert(gs_temporary::cleanup(b,t,r,q).status == 0 && q.used == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,q) == 0);
    assert(gs_memory::release_live(b,owner,gs_memory::METADATA,4096) == 0);
    assert(gs_memory::close(b,owner) == 0);
    assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,b) == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,b) == 0);
}
fn admission_pressure(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&, parent: u64,
                      meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    var limits = gs_memory::Limits {}; limits.query = 131328;
    var owner = gs_memory::open(b,limits).handle; assert(owner.broker != 0);
    assert(gs_temporary::admit(b,owner,4096) == 0);
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
    var temporary_pool = gs_temporary::RunPool {};
    assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,b,owner,2435) == 0);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,owner); assert(temporary_lease.status == 0);
    let r: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var p = gs_query_rows::Pool {}; var q = gs_temporary::Quota {};
    assert(gs_temporary::init_quota(b,owner,q,2433,4194304) == 0);
    var h = gs_query_rows::open(b,p,owner,2434,1,1048576,4096).handle; assert(h.runtime != 0);
    // Hold the admitted decoder minimum after learning the first row's width.
    // Two 64KiB groups plus that minimum cannot fit; spool groups still can.
    var blob: u8[3] = [0,0,255];
    for number in 1025 {
        blob[1] = (number % 256) as u8; let row = values(number,blob);
        assert(gs_query_rows::append(b,slab,t,r,q,p,h,row,parent,meter,context,io,gs_work::uninterrupted).status == 0);
        if number == 0 { assert(gs_query_rows::ensure_workspace(b,p,h.index,meter,context,gs_work::uninterrupted) == 0); }
    }
    assert(gs_query_rows::count(p,h) == 1025 && r.active && p.stores[h.index].first_spool >= 0);
    assert(p.stores[h.index].memory_used < p.stores[h.index].memory_bytes &&
        p.stores[h.index].spill_buffer_bytes == gs_spool::MIN_BUFFER);
    let positions: u64[3] = [0,512,1024];
    for position in positions { check(gs_query_rows::read(b,slab,r,p,h,position,meter,context,io,gs_work::uninterrupted),position as i64,meter,context); }
    // Drive another refused group using values borrowed from this same store's
    // disk prefix. The pressure path must not invalidate them before encoding.
    var duplicated: gs_value::Value[8] = [gs_value::Value {};8]; var spilled = false;
    for attempt in 1025 {
        decode(gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted),duplicated,meter,context);
        let previous = gs_query_rows::count(p,h);
        assert(gs_query_rows::append(b,slab,t,r,q,p,h,duplicated,parent,meter,context,io,gs_work::uninterrupted).status == 0);
        assert(gs_query_rows::count(p,h) == previous + 1);
        if p.stores[h.index].memory_used == 0 {
            check(gs_query_rows::read(b,slab,r,p,h,previous,meter,context,io,gs_work::uninterrupted),0,meter,context);
            spilled = true; break;
        }
    }
    assert(spilled && b.accounts[owner.index].counters[gs_memory::QUERY].retained <= limits.query);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(b.accounts[owner.index].counters[gs_memory::QUERY].live == 0);
    assert(gs_temporary::cleanup(b,t,r,q).status == 0 && q.used == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,q) == 0);
    assert(gs_memory::release_live(b,owner,gs_memory::METADATA,4096) == 0);
    assert(gs_memory::close(b,owner) == 0);
    assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,b) == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,b) == 0);
}
fn descriptor_pressure(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&, parent: u64,
                       meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle; assert(owner.broker != 0);
    assert(gs_temporary::admit(b,owner,4096) == 0);
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
    var temporary_pool = gs_temporary::RunPool {};
    assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,b,owner,2445) == 0);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,owner); assert(temporary_lease.status == 0);
    let r: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var p = gs_query_rows::Pool {}; var q = gs_temporary::Quota {};
    assert(gs_temporary::init_quota(b,owner,q,2443,4194304,11) == 0);
    // Another operator holds two shared credits throughout the compactions.
    var held = gs_query_rows::open(b,p,owner,2444,1,0,8192).handle;
    let held_blob: u8[3] = [0,99,255]; let held_values = values(99,held_blob);
    assert(gs_query_rows::append(b,slab,t,r,q,p,held,held_values,parent,meter,context,io,gs_work::uninterrupted).status == 0);
    let held_borrow = gs_query_rows::read(b,slab,r,p,held,0,meter,context,io,gs_work::uninterrupted);
    var h = gs_query_rows::open(b,p,owner,2444,1,0,8192).handle;
    var blob: u8[3] = [0,0,255]; var duplicated: gs_value::Value[8] = [gs_value::Value {};8];
    for number in 64 {
        if number < 3 {
            blob[1] = number as u8; let row = values(number,blob);
            assert(gs_query_rows::append(b,slab,t,r,q,p,h,row,parent,meter,context,io,gs_work::uninterrupted).status == 0);
        } else {
            // The borrowed input's old segment is consumed by pre-compaction.
            decode(gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted),duplicated,meter,context);
            assert(gs_query_rows::append(b,slab,t,r,q,p,h,duplicated,parent,meter,context,io,gs_work::uninterrupted).status == 0);
        }
        assert(q.descriptor_used <= q.descriptor_limit && gs_temporary::descriptors_available(q) >= 2);
        assert(p.stores[h.index].borrow_buffer.pool == 0 && gs_query_rows::count(p,h) == (number + 1) as u64);
        check(gs_query_rows::read(b,slab,r,p,h,number as u64,meter,context,io,gs_work::uninterrupted),if number < 3 { number } else { 0 },meter,context);
        check(held_borrow,99,meter,context);
    }
    assert(gs_query_rows::seal(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(p.stores[h.index].first_spool == p.stores[h.index].last_spool);
    check(gs_query_rows::read(b,slab,r,p,h,1,meter,context,io,gs_work::uninterrupted),1,meter,context);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    check(held_borrow,99,meter,context);
    assert(gs_query_rows::close(b,slab,t,r,q,p,held,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(q.descriptor_used == gs_temporary::RUN_DESCRIPTORS);
    // Insufficient inevitable output workspace fails before any file creation.
    q.descriptor_limit = q.descriptor_used + 2;
    h = gs_query_rows::open(b,p,owner,2444,2,0,8192).handle;
    let next_id = r.next_id; let calls = io.calls_left; let native_live = t.live;
    let failed = gs_query_rows::append(b,slab,t,r,q,p,h,held_values,parent,meter,context,io,gs_work::uninterrupted);
    assert(failed.status == gs_temporary::LIMIT && failed.subcode == gs_error::TEMP_DESCRIPTORS && failed.native_status == 0);
    assert(r.next_id == next_id && io.calls_left == calls && t.live == native_live);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    q.descriptor_limit = gs_temporary::DEFAULT_DESCRIPTORS;
    q.limit = q.used + 1;
    h = gs_query_rows::open(b,p,owner,2444,3,0,8192).handle;
    let out_of_bytes = gs_query_rows::append(b,slab,t,r,q,p,h,held_values,parent,meter,context,io,gs_work::uninterrupted);
    assert(out_of_bytes.status == gs_temporary::LIMIT && out_of_bytes.subcode == gs_error::TEMP_BYTES && out_of_bytes.native_status == 0);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(gs_temporary::cleanup(b,t,r,q).status == 0 && q.descriptor_used == 0 && q.used == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,q) == 0);
    assert(gs_memory::release_live(b,owner,gs_memory::METADATA,4096) == 0);
    assert(gs_memory::close(b,owner) == 0);
    assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,b) == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,b) == 0);
}
root struct WideInput { values: gs_value::Value[>..] = [] }
fn wide_value(number: i64, field: i64, fields: i64) -> gs_value::Value {
    if field == fields - 1 {
        return gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: TEXT };
    }
    if field == 1024 {
        return gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: "\0wide\0payload" };
    }
    return gs_value::Value { is_null: field % 11 == 0, integer: number * 100000 + field };
}
fn fill_wide(input: WideInput&, number: i64, fields: i64, meter: gs_work::Meter&, context: gs_work::Pure&) {
    for field in fields {
        assert(gs_work::spend(meter,context,1,gs_work::uninterrupted));
        input.values[field] = wide_value(number,field,fields);
    }
}
fn check_wide(row: gs_spool::Row, number: i64, fields: i64, meter: gs_work::Meter&, context: gs_work::Pure&) {
    assert(row.status == 0 && !row.end);
    let directory = gs_value::validate_directory_metered(row.bytes,meter,context,gs_work::uninterrupted);
    assert(directory.status == 0 && directory.fields == fields);
    for field in fields {
        let expected = wide_value(number,field,fields);
        let decoded = gs_value::decode_field_metered(row.bytes,directory,field,expected.descriptor,meter,context,gs_work::uninterrupted);
        assert(decoded.status == 0 && decoded.value.is_null == expected.is_null);
        if !expected.is_null {
            if expected.descriptor.tag == gs_value::TEXT || expected.descriptor.tag == gs_value::BLOB { assert(decoded.value.bytes == expected.bytes); }
            else { assert(decoded.value.integer == expected.integer); }
        }
    }
}
fn wide_fields(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&, parent: u64,
               meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle; assert(owner.broker != 0);
    assert(gs_temporary::admit(b,owner,4096) == 0);
    var input = WideInput {}; var input_cells = gs_query_rows::Cells {};
    assert(gs_query_rows::ensure_cells(b,owner,input_cells,input.values,2049,gs_memory::QUERY,
        gs_query_rows::VALUE_CHARGE,gs_value::Value {},meter,context,gs_work::uninterrupted) == 0);
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
    var temporary_pool = gs_temporary::RunPool {};
    assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,b,owner,2455) == 0);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,owner); assert(temporary_lease.status == 0);
    let r: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var p = gs_query_rows::Pool {}; var q = gs_temporary::Quota {};
    assert(gs_temporary::init_quota(b,owner,q,2453,16777216,9) == 0);
    var h = gs_query_rows::open(b,p,owner,2454,1,32768,gs_value::MAX_ROW_BYTES).handle; assert(h.runtime != 0);
    for number in 6 {
        fill_wide(input,number,2049,meter,context);
        assert(gs_query_rows::append(b,slab,t,r,q,p,h,input.values[..2049],parent,meter,context,io,gs_work::uninterrupted).status == 0);
        if number == 0 {
            assert(!r.active);
            check_wide(gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted),0,2049,meter,context);
        }
    }
    assert(r.active && p.stores[h.index].workspace.capacity >= 2049 && p.types.len < gs_value::MAX_ROW_FIELDS);
    assert(gs_query_rows::seal(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    for number in 6 { check_wide(gs_query_rows::read(b,slab,r,p,h,number as u64,meter,context,io,gs_work::uninterrupted),number,2049,meter,context); }
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    h = gs_query_rows::open(b,p,owner,2454,2,0,gs_value::MAX_ROW_BYTES).handle;
    for number in 3 {
        fill_wide(input,number,2049,meter,context);
        assert(gs_query_rows::append(b,slab,t,r,q,p,h,input.values[..2049],parent,meter,context,io,gs_work::uninterrupted).status == 0);
    }
    // Pass this store's own decoder cells back as input. Pre-compaction must
    // preserve both those cells and the disk bytes they borrow until encoded.
    let borrowed = gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted);
    let directory = gs_value::validate_directory_metered(borrowed.bytes,meter,context,gs_work::uninterrupted);
    assert(directory.status == 0 && directory.fields == 2049);
    assert(gs_query_rows::ensure_workspace(b,p,h.index,meter,context,gs_work::uninterrupted) == 0);
    let start = p.stores[h.index].workspace.start;
    for field in 2049 {
        let decoded = gs_value::decode_field_metered(borrowed.bytes,directory,field,wide_value(0,field,2049).descriptor,meter,context,gs_work::uninterrupted);
        assert(decoded.status == 0); p.values[start + field] = decoded.value;
    }
    assert(gs_query_rows::append(b,slab,t,r,q,p,h,p.values[start..start + 2049],parent,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(p.stores[h.index].borrow_buffer.pool == 0 && gs_query_rows::count(p,h) == 4);
    check_wide(gs_query_rows::read(b,slab,r,p,h,3,meter,context,io,gs_work::uninterrupted),0,2049,meter,context);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(b.accounts[owner.index].counters[gs_memory::QUERY].live == input_cells.capacity as u64 * gs_query_rows::VALUE_CHARGE);
    // Exercise the complete u16 field-count boundary without a giant fixed
    // record or stack frame. Growth and initialization use the shared meter.
    assert(gs_query_rows::ensure_cells(b,owner,input_cells,input.values,gs_value::MAX_ROW_FIELDS,gs_memory::QUERY,
        gs_query_rows::VALUE_CHARGE,gs_value::Value {},meter,context,gs_work::uninterrupted) == 0);
    fill_wide(input,7,gs_value::MAX_ROW_FIELDS,meter,context);
    h = gs_query_rows::open(b,p,owner,2454,3,1048576,gs_value::MAX_ROW_BYTES).handle;
    assert(gs_query_rows::append(b,slab,t,r,q,p,h,input.values[..gs_value::MAX_ROW_FIELDS],parent,meter,context,io,gs_work::uninterrupted).status == 0);
    check_wide(gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted),7,gs_value::MAX_ROW_FIELDS,meter,context);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(gs_query_rows::clear_values(input.values[..input_cells.capacity],meter,context,gs_work::uninterrupted) == 0);
    assert(gs_query_rows::release_cells(b,owner,input_cells,gs_memory::QUERY,gs_query_rows::VALUE_CHARGE) == 0);
    assert(b.accounts[owner.index].counters[gs_memory::QUERY].live == 0);
    assert(gs_temporary::cleanup(b,t,r,q).status == 0 && q.used == 0 && q.descriptor_used == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,q) == 0);
    assert(gs_memory::release_live(b,owner,gs_memory::METADATA,4096) == 0);
    assert(gs_memory::close(b,owner) == 0);
    assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,b) == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,b) == 0);
}
fn filesystem(parent_path: const u8[:]) {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,2411,0) == 0);
    var native_owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    assert(native_owner.broker != 0 && owner.broker != 0);
    assert(gs_temporary::admit(b,owner,4096) == 0);
    var error = gs_native::Error {}; var t = gs_native_budget::Tracker {};
    assert(gs_native::init(error) == 0 && gs_native_budget::attach(b,t,native_owner).status == 0);
    var parent: u64 = 0; assert(gs_native_budget::open_directory(b,t,parent_path,parent).status == 0);
    var slab = gs_slab::Pool {}; assert(gs_slab::init(slab,b,2412) == 0);
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
    var temporary_pool = gs_temporary::RunPool {};
    assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,b,owner,2415) == 0);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,owner); assert(temporary_lease.status == 0);
    let r: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var p = gs_query_rows::Pool {};
    var q = gs_temporary::Quota {}; assert(gs_temporary::init_quota(b,owner,q,2413,16777216) == 0);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {}; var io = gs_native::IOBudget {};
    workspace_limit(b,slab,t,parent,meter,context,io);
    admission_pressure(b,slab,t,parent,meter,context,io);
    descriptor_pressure(b,slab,t,parent,meter,context,io);
    wide_fields(b,slab,t,parent,meter,context,io);
    var h = gs_query_rows::open(b,p,owner,2414,1,4096,8192).handle; assert(h.runtime != 0);
    var blob: u8[3] = [0,0,255];
    let calls = io.calls_left;
    for number in 600 {
        blob[1] = (number % 256) as u8; let row = values(number,blob);
        assert(gs_query_rows::append(b,slab,t,r,q,p,h,row,parent,meter,context,io,gs_work::uninterrupted).status == 0);
        blob[1] = 99;
        if number == 0 { assert(!r.active && q.used == 0 && io.calls_left == calls); }
        if number % 17 == 0 {
            check(gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted),0,meter,context);
            check(gs_query_rows::read(b,slab,r,p,h,number as u64,meter,context,io,gs_work::uninterrupted),number,meter,context);
        }
    }
    assert(r.active && r.directory != 0 && q.used > 0 && gs_query_rows::count(p,h) == 600);
    let widest = gs_query_rows::max_row_bytes(p,h);
    assert(widest == gs_query_rows::read(b,slab,r,p,h,1,meter,context,io,gs_work::uninterrupted).bytes.len);
    // Copy a borrowed disk row back to the same store before its next mutation.
    var duplicated: gs_value::Value[8] = [gs_value::Value {};8];
    decode(gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted),duplicated,meter,context);
    assert(gs_query_rows::append(b,slab,t,r,q,p,h,duplicated,parent,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(gs_query_rows::max_row_bytes(p,h) == widest);
    check(gs_query_rows::read(b,slab,r,p,h,600,meter,context,io,gs_work::uninterrupted),0,meter,context);
    let positions: u64[12] = [599,0,256,255,257,511,512,513,31,32,300,1];
    for position in positions { check(gs_query_rows::read(b,slab,r,p,h,position,meter,context,io,gs_work::uninterrupted),position as i64,meter,context); }
    assert(gs_query_rows::seal(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(p.stores[h.index].first_spool == p.stores[h.index].last_spool && p.stores[h.index].first_block < 0);
    assert(p.stores[h.index].workspace.live && b.accounts[owner.index].counters[gs_memory::QUERY].live >=
        p.stores[h.index].workspace.capacity as u64 * gs_query_rows::VALUE_CHARGE);
    for number in 600 { check(gs_query_rows::read(b,slab,r,p,h,number as u64,meter,context,io,gs_work::uninterrupted),number,meter,context); }
    check(gs_query_rows::read(b,slab,r,p,h,600,meter,context,io,gs_work::uninterrupted),0,meter,context);
    let budget = io.calls_left; io.calls_left = 0;
    let exhausted = gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted);
    assert(exhausted.status == gs_temporary::LIMIT && exhausted.native_status == gs_native::EXHAUSTED);
    io.calls_left = budget;
    let retained = b.retained; meter.status = gs_work::CANCELLED;
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0 && b.retained == retained);
    assert(b.accounts[owner.index].counters[gs_memory::QUERY].live == 0);
    meter = gs_work::unlimited();
    // Disk-only rows exercise eager merges and the bounded live-file chain.
    h = gs_query_rows::open(b,p,owner,2414,2,0,8192).handle;
    assert(p.stores[h.index].workspace.retained != 0 && !p.stores[h.index].workspace.live);
    for number in 32 {
        blob[1] = number as u8; let row = values(number,blob);
        assert(gs_query_rows::append(b,slab,t,r,q,p,h,row,parent,meter,context,io,gs_work::uninterrupted).status == 0);
        if number == 0 {
            let query_retained = b.accounts[owner.index].counters[gs_memory::QUERY].retained;
            assert(gs_query_rows::ensure_workspace(b,p,h.index,meter,context,gs_work::uninterrupted) == 0);
            assert(b.accounts[owner.index].counters[gs_memory::QUERY].retained == query_retained &&
                b.accounts[owner.index].counters[gs_memory::QUERY].live == p.stores[h.index].workspace.capacity as u64 * gs_query_rows::VALUE_CHARGE);
        }
        check(gs_query_rows::read(b,slab,r,p,h,0,meter,context,io,gs_work::uninterrupted),0,meter,context);
        check(gs_query_rows::read(b,slab,r,p,h,number as u64,meter,context,io,gs_work::uninterrupted),number,meter,context);
    }
    assert(p.stores[h.index].first_spool == p.stores[h.index].last_spool && p.stores[h.index].first_block < 0);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    // Failed native construction remains owned by Run, with its exact native
    // diagnostic returned through append and cleanup requiring no allocation.
    h = gs_query_rows::open(b,p,owner,2414,3,0,8192).handle;
    io.calls_left = 0; blob[1] = 1; let final_values = values(1,blob);
    let failed = gs_query_rows::append(b,slab,t,r,q,p,h,final_values,parent,meter,context,io,gs_work::uninterrupted);
    assert(failed.status == gs_temporary::LIMIT && failed.native_status == gs_native::EXHAUSTED);
    assert(gs_query_rows::close(b,slab,t,r,q,p,h,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(gs_temporary::cleanup(b,t,r,q).status == 0 && !r.active && q.used == 0);
    assert(gs_native_budget::close(b,t,parent).status == 0);
    assert(gs_native_budget::shutdown(b,t).status == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,q) == 0);
    assert(gs_memory::release_live(b,owner,gs_memory::METADATA,4096) == 0);
    assert(gs_memory::live_total(b.accounts[owner.index]) == 0);
    assert(gs_memory::close(b,owner) == 0 && gs_memory::close(b,native_owner) == 0);
    assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,b) == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,b) == 0);
}
fn run() {
    let arguments = args(); assert(arguments.len == 2);
    memory_only(); filesystem(arguments[1]);
    print("query rows: encoded memory/spill rows, interleaved seek, lifetime, quota, diagnostics and cleanup");
}
