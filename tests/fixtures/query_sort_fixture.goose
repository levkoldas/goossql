import os;
import goossql from "../../src";
import goossql.query_sort;
namespace gs_query_sort_fixture;

const TYPES: gs_value::Type[4] = [
    gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: 2 },
    gs_value::Type { tag: gs_value::TEXT, collation: 1 },
    gs_value::Type { tag: gs_value::BLOB }, gs_value::Type {}
];
const KEYS: gs_query_order::Key[2] = [gs_query_order::Key { descending: true, nulls_first: true },gs_query_order::Key { column: 1 }];
const NUMBERS: i64[12] = [2,0,-1,2,-1,0,3,2,3,-1,0,2];
const LETTERS: u8[12] = [98,122,97,97,97,97,99,97,97,98,98,97];
const TEXTS: const u8[:][12] = ["b","z","a","a","a","a","c","a","a","b","b","a"];
const PAYLOAD = "actual\0encoded café λ 🙂";
fn nil(sequence: i64) -> bool { let base = sequence % 12; return base == 1 || base == 5 || base == 10; }
fn values(sequence: i64) -> gs_value::Value[4] {
    let base = sequence % 12;
    return [gs_value::Value { descriptor: TYPES[0], is_null: nil(sequence), integer: NUMBERS[base] * 100 },
        gs_value::Value { descriptor: TYPES[1], is_null: false, bytes: TEXTS[base] },
        gs_value::Value { descriptor: TYPES[2], is_null: false, bytes: PAYLOAD },
        gs_value::Value { is_null: false, integer: sequence }];
}
// Independent scalar oracle: no ordering helper or encoded-byte comparison.
fn precedes(a: i64, z: i64) -> bool {
    if nil(a) != nil(z) { return nil(a); }
    if !nil(a) && NUMBERS[a % 12] != NUMBERS[z % 12] { return NUMBERS[a % 12] > NUMBERS[z % 12]; }
    if LETTERS[a % 12] != LETTERS[z % 12] { return LETTERS[a % 12] < LETTERS[z % 12]; }
    return a < z;
}
fn check(row: gs_spool::Row, rank: u64, total: i64, meter: gs_work::Meter&, context: gs_work::Pure&) -> i64 {
    assert(row.status == 0 && !row.end);
    let directory = gs_value::validate_directory_metered(row.bytes,meter,context,gs_work::uninterrupted);
    assert(directory.status == 0 && directory.fields == 4);
    let sequence = gs_value::decode_field_metered(row.bytes,directory,3,TYPES[3],meter,context,gs_work::uninterrupted);
    assert(sequence.status == 0 && !sequence.value.is_null && sequence.value.integer >= 0 && sequence.value.integer < total);
    let number = sequence.value.integer; var position: u64 = 0;
    for candidate in total { if precedes(candidate,number) { position += 1; } }
    assert(position == rank);
    let expected = values(number);
    for field in 4 {
        let decoded = gs_value::decode_field_metered(row.bytes,directory,field,TYPES[field],meter,context,gs_work::uninterrupted);
        assert(decoded.status == 0 && decoded.value.is_null == expected[field].is_null);
        if !decoded.value.is_null {
            if field == 1 || field == 2 { assert(decoded.value.bytes == expected[field].bytes); }
            else { assert(decoded.value.integer == expected[field].integer); }
        }
    }
    return number;
}
fn consume(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&,
           quota: gs_temporary::Quota&, pool: gs_query_rows::Pool&, cursor: gs_query_sort::Cursor&, h: gs_query_sort::Handle&,
           total: i64, offset: u64, limit: u64, meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    var rank = offset; var emitted: u64 = 0;
    while rank < total as u64 && emitted < limit {
        check(gs_query_sort::next(b,slab,run,pool,cursor,h,TYPES,KEYS,meter,context,io,gs_work::uninterrupted),rank,total,meter,context);
        rank += 1; emitted += 1;
    }
    let done = gs_query_sort::next(b,slab,run,pool,cursor,h,TYPES,KEYS,meter,context,io,gs_work::uninterrupted);
    assert(done.status == 0 && done.end);
    let stale = h;
    assert(gs_query_sort::close(b,slab,tracker,run,quota,pool,cursor,h,meter,context,io,gs_work::uninterrupted).status == 0 && h.runtime == 0);
    assert(gs_query_sort::next(b,slab,run,pool,cursor,stale,TYPES,KEYS,meter,context,io,gs_work::uninterrupted).status == gs_temporary::MISUSE);
}
fn wide(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&,
        quota: gs_temporary::Quota&, pool: gs_query_rows::Pool&, cursor: gs_query_sort::Cursor&, owner: gs_memory::Handle,
        runtime: u64, parent: u64, spilling: bool, meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    // 1024 SQL-visible fields plus a private sequence, and 1024 materialized
    // sort terms plus its private tie-breaker: neither is a public-width row.
    var types: gs_value::Type[1025] = [gs_value::Type {};1025];
    var keys: gs_query_order::Key[1025] = [gs_query_order::Key {};1025];
    var row: gs_value::Value[1025] = [gs_value::Value {};1025];
    for column in keys.len { keys[column].column = column; }
    var input = gs_query_rows::open(b,pool,owner,runtime,8,65536,8192).handle;
    for sequence in 8 {
        row[1023] = gs_value::Value { is_null: false, integer: sequence % 3 };
        row[1024] = gs_value::Value { is_null: false, integer: sequence };
        assert(gs_query_rows::append(b,slab,tracker,run,quota,pool,input,row,parent,meter,context,io,gs_work::uninterrupted).status == 0);
    }
    let before = meter.physical.spill_bytes_written; let descriptors = quota.descriptor_used;
    let original_limit = quota.descriptor_limit;
    if spilling { quota.descriptor_limit = descriptors + 2; }
    let sorted = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,input,types,keys,1024,owner,runtime,8,
        gs_query_sort::Options { memory_bytes: if spilling { 32768 } else { 131072 }, hard_row_bytes: 8192, temp_parent: parent },
        meter,context,io,gs_work::uninterrupted);
    assert(sorted.diagnostic.status == 0); var h = sorted.handle;
    assert((meter.physical.spill_bytes_written > before) == spilling);
    let expected: i64[8] = [0,3,6,1,4,7,2,5];
    for sequence in expected {
        let result = gs_query_sort::next(b,slab,run,pool,cursor,h,types,keys,meter,context,io,gs_work::uninterrupted);
        assert(result.status == 0 && !result.end);
        let directory = gs_value::validate_directory_metered(result.bytes,meter,context,gs_work::uninterrupted);
        assert(directory.status == 0 && directory.fields == 1025);
        let decoded = gs_value::decode_field_metered(result.bytes,directory,1024,types[1024],meter,context,gs_work::uninterrupted);
        assert(decoded.status == 0 && !decoded.value.is_null && decoded.value.integer == sequence);
        let key = gs_value::decode_field_metered(result.bytes,directory,1023,types[1023],meter,context,gs_work::uninterrupted);
        assert(key.status == 0 && !key.value.is_null && key.value.integer == sequence % 3);
    }
    assert(gs_query_sort::next(b,slab,run,pool,cursor,h,types,keys,meter,context,io,gs_work::uninterrupted).end);
    assert(gs_query_sort::close(b,slab,tracker,run,quota,pool,cursor,h,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(quota.descriptor_used == descriptors);
    quota.descriptor_limit = original_limit;
    assert(gs_query_rows::close(b,slab,tracker,run,quota,pool,input,meter,context,io,gs_work::uninterrupted).status == 0);
}
fn memory_only() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,2501,0) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var slab = gs_slab::Pool {}; assert(gs_slab::init(slab,b,2502) == 0);
    var pool = gs_query_rows::Pool {}; var cursor = gs_query_sort::Cursor {};
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
    var temporary_pool = gs_temporary::RunPool {};
    assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,b,owner,2505) == 0);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,owner); assert(temporary_lease.status == 0);
    let run: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var tracker = gs_native_budget::Tracker {}; var quota = gs_temporary::Quota {};
    assert(gs_temporary::init_quota(b,owner,quota,2503,0) == 0);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {}; var io = gs_native::IOBudget {};
    let calls = io.calls_left;
    var input = gs_query_rows::open(b,pool,owner,2504,1,65536,256).handle;
    for number in 12 { let row = values(number); assert(gs_query_rows::append(b,slab,tracker,run,quota,pool,input,row,0,meter,context,io,gs_work::uninterrupted).status == 0); }
    let options = gs_query_sort::Options { memory_bytes: 4096, hard_row_bytes: 256 };
    let sorted = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,input,TYPES,KEYS,3,owner,2504,1,options,meter,context,io,gs_work::uninterrupted);
    assert(sorted.diagnostic.status == 0); var first = sorted.handle;
    let top = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,input,TYPES,KEYS,3,owner,2504,2,
        gs_query_sort::Options { memory_bytes: 4096, hard_row_bytes: 256, limit: 5, offset: 3, top_k: true },meter,context,io,gs_work::uninterrupted);
    assert(top.diagnostic.status == 0 && cursor.entries[top.handle.index].top_k && cursor.entries[top.handle.index].count == 8);
    var second = top.handle;
    assert(first.index != second.index);
    // Both persistent sorts borrow the same input but own independent payloads.
    consume(b,slab,tracker,run,quota,pool,cursor,second,12,3,5,meter,context,io);
    consume(b,slab,tracker,run,quota,pool,cursor,first,12,0,12,meter,context,io);
    let fallback = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,input,TYPES,KEYS,3,owner,2504,3,
        gs_query_sort::Options { memory_bytes: 4096, hard_row_bytes: 4096, limit: 5, offset: 3, top_k: true },meter,context,io,gs_work::uninterrupted);
    assert(fallback.diagnostic.status == 0 && !cursor.entries[fallback.handle.index].top_k); first = fallback.handle;
    consume(b,slab,tracker,run,quota,pool,cursor,first,12,3,5,meter,context,io);
    let overflow = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,input,TYPES,KEYS,3,owner,2504,4,
        gs_query_sort::Options { offset: 1, top_k: true },meter,context,io,gs_work::uninterrupted);
    assert(overflow.diagnostic.status == gs_temporary::LIMIT && overflow.handle.runtime == 0);
    let empty_top = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,input,TYPES,KEYS,3,owner,2504,5,
        gs_query_sort::Options { memory_bytes: 4096, hard_row_bytes: 256, limit: 0, top_k: true },meter,context,io,gs_work::uninterrupted);
    assert(empty_top.diagnostic.status == 0); first = empty_top.handle;
    consume(b,slab,tracker,run,quota,pool,cursor,first,12,0,0,meter,context,io);
    // Default-sized row directories exceed one work debit's 1024-item bound.
    // Failure after the first admitted growth chunk must return QUERY live
    // bytes, and a subsequent successful construction must still be usable.
    var large = gs_query_rows::open(b,pool,owner,2504,6,262144,256).handle;
    for number in 1100 {
        let row = values(number);
        assert(gs_query_rows::append(b,slab,tracker,run,quota,pool,large,row,0,meter,context,io,gs_work::uninterrupted).status == 0);
    }
    let query_before = b.accounts[owner.index].counters[gs_memory::QUERY].live;
    var limited = gs_work::Meter { remaining: 1040 };
    let interrupted = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,large,TYPES,KEYS,3,owner,2504,6,
        gs_query_sort::Options { hard_row_bytes: 256 },limited,context,io,gs_work::uninterrupted);
    assert(interrupted.diagnostic.status == gs_work::LIMIT && interrupted.handle.runtime == 0);
    assert(b.accounts[owner.index].counters[gs_memory::QUERY].live == query_before);
    let grown = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,large,TYPES,KEYS,3,owner,2504,7,
        gs_query_sort::Options { hard_row_bytes: 256 },meter,context,io,gs_work::uninterrupted);
    assert(grown.diagnostic.status == 0); first = grown.handle;
    assert(b.accounts[owner.index].counters[gs_memory::QUERY].live > query_before);
    consume(b,slab,tracker,run,quota,pool,cursor,first,1100,0,1100,meter,context,io);
    assert(b.accounts[owner.index].counters[gs_memory::QUERY].live == query_before);
    assert(gs_query_rows::close(b,slab,tracker,run,quota,pool,large,meter,context,io,gs_work::uninterrupted).status == 0);
    wide(b,slab,tracker,run,quota,pool,cursor,owner,2504,0,false,meter,context,io);
    assert(!run.active && run.directory == 0 && quota.used == 0 && pool.spools.len == 0 && io.calls_left == calls);
    assert(gs_query_rows::close(b,slab,tracker,run,quota,pool,input,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,quota) == 0);
    assert(gs_memory::live_total(b.accounts[owner.index]) == 0 && gs_memory::close(b,owner) == 0);
    assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,b) == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,b) == 0);
}
fn filesystem(path: const u8[:]) {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,2511,0) == 0);
    var native_owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var error = gs_native::Error {}; var tracker = gs_native_budget::Tracker {};
    assert(gs_native::init(error) == 0 && gs_native_budget::attach(b,tracker,native_owner).status == 0);
    var parent: u64 = 0; assert(gs_native_budget::open_directory(b,tracker,path,parent).status == 0);
    var slab = gs_slab::Pool {}; assert(gs_slab::init(slab,b,2512) == 0);
    var pool = gs_query_rows::Pool {}; var cursor = gs_query_sort::Cursor {};
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
    var temporary_pool = gs_temporary::RunPool {};
    assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,b,owner,2515) == 0);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,owner); assert(temporary_lease.status == 0);
    let run: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var quota = gs_temporary::Quota {};
    assert(gs_temporary::init_quota(b,owner,quota,2513,33554432) == 0);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {}; var io = gs_native::IOBudget {};
    var input = gs_query_rows::open(b,pool,owner,2514,1,4096,256).handle;
    for number in 1212 { let row = values(number); assert(gs_query_rows::append(b,slab,tracker,run,quota,pool,input,row,parent,meter,context,io,gs_work::uninterrupted).status == 0); }
    assert(gs_query_rows::seal(b,slab,tracker,run,quota,pool,input,meter,context,io,gs_work::uninterrupted).status == 0);
    let sorted = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,input,TYPES,KEYS,3,owner,2514,1,
        gs_query_sort::Options { memory_bytes: 4096, hard_row_bytes: 256, temp_parent: parent },meter,context,io,gs_work::uninterrupted);
    assert(sorted.diagnostic.status == 0); var h = sorted.handle;
    // This grant cannot retain two buffered heads: intermediate passes must
    // reduce to the irreducible single-stream baseline before opening heads.
    assert(cursor.entries[h.index].run_count == 1);
    assert(cursor.entries[h.index].payload.pool == 0 && cursor.entries[h.index].output.runtime == 0 && cursor.entries[h.index].emitted == 0);
    consume(b,slab,tracker,run,quota,pool,cursor,h,1212,0,1212,meter,context,io);
    let fallback = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,input,TYPES,KEYS,3,owner,2514,2,
        gs_query_sort::Options { memory_bytes: 4096, hard_row_bytes: 4096, temp_parent: parent, limit: 9, offset: 7, top_k: true },meter,context,io,gs_work::uninterrupted);
    assert(fallback.diagnostic.status == 0 && !cursor.entries[fallback.handle.index].top_k); h = fallback.handle;
    consume(b,slab,tracker,run,quota,pool,cursor,h,1212,7,9,meter,context,io);
    let top = gs_query_sort::sort(b,slab,tracker,run,quota,pool,cursor,input,TYPES,KEYS,3,owner,2514,3,
        gs_query_sort::Options { memory_bytes: 8192, hard_row_bytes: 256, temp_parent: parent, limit: 9, offset: 7, top_k: true },meter,context,io,gs_work::uninterrupted);
    assert(top.diagnostic.status == 0 && cursor.entries[top.handle.index].top_k && cursor.entries[top.handle.index].run_count == 0); h = top.handle;
    consume(b,slab,tracker,run,quota,pool,cursor,h,1212,7,9,meter,context,io);
    wide(b,slab,tracker,run,quota,pool,cursor,owner,2514,parent,true,meter,context,io);
    assert(gs_query_rows::close(b,slab,tracker,run,quota,pool,input,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(gs_temporary::cleanup(b,tracker,run,quota).status == 0 && quota.used == 0);
    assert(gs_native_budget::close(b,tracker,parent).status == 0 && gs_native_budget::shutdown(b,tracker).status == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,quota) == 0);
    assert(gs_memory::live_total(b.accounts[owner.index]) == 0);
    assert(gs_memory::close(b,owner) == 0 && gs_memory::close(b,native_owner) == 0);
    assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,b) == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,b) == 0);
}
fn run() {
    let arguments = args(); assert(arguments.len == 2);
    memory_only(); filesystem(arguments[1]);
    print("query sort: typed ties/nulls, bounded runs, streaming merge, TopK, fallback and zero-quota memory");
}
