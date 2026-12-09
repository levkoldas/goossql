import os;
import goossql from "../../src";
import goossql.query_join;
namespace gs_query_join_fixture;

const TYPES: gs_value::Type[2] = [gs_value::Type {},gs_value::Type {}];
const COLUMN: i64[1] = [0];
struct Context { emitted: u64 = 0, residual: u64 = 0, reject: bool = false, fail: i32 = 0, cancelled: bool = false }
fn poll(context: Context&) -> i32 { return if context.cancelled { gs_work::CANCELLED } else { 0 }; }
fn pair(key: i64, identity: i64, nil: bool) -> gs_value::Value[2] {
    return [gs_value::Value { integer: key, is_null: nil },gs_value::Value { integer: identity, is_null: false }];
}
fn encode(key: i64, nil: bool, bytes: u8[:]) -> const u8[:] {
    let values = pair(key,99,nil); let size = gs_value::row_size(values);
    assert(size.status == 0 && size.bytes <= bytes.len);
    assert(gs_value::encode_row(values,bytes[..size.bytes]) == 0); return bytes[..size.bytes];
}
fn residual<Poll>(context: Context&, left: const u8[:], right: const u8[:], meter: gs_work::Meter&) -> gs_equivalence::Equality {
    if !gs_work::spend(meter,context,1,Poll) { return gs_equivalence::Equality { status: meter.status }; }
    assert(gs_value::validate_directory(left).fields == 2 && gs_value::validate_directory(right).fields == 2);
    context.residual += 1;
    return gs_equivalence::Equality { truth: if context.reject { gs_equivalence::FALSE } else { gs_equivalence::TRUE } };
}
fn emit<Poll>(context: Context&, left: const u8[:], right: const u8[:], meter: gs_work::Meter&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    if context.fail != 0 { return context.fail; }
    let equal = gs_query_order::match_keys(left,right,TYPES,TYPES,COLUMN,COLUMN,gs_equivalence::GROUPING,meter,context,Poll);
    assert(equal.status == 0 && equal.truth == gs_equivalence::TRUE);
    context.emitted += 1; return 0;
}
fn exercise(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
            run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&, options: gs_query_join::Options) {
    var meter = gs_work::unlimited(); var context = Context {}; var io = gs_native::IOBudget {};
    let initial_calls = io.calls_left;
    var left = gs_query_rows::open(b,rows,options.owner,options.runtime,options.invocation,options.memory_bytes,4096).handle;
    var right = gs_query_rows::open(b,rows,options.owner,options.runtime,options.invocation,options.memory_bytes,4096).handle;
    assert(left.runtime != 0 && right.runtime != 0);
    let keys: i64[6] = [7,2,7,0,-4,2];
    for i in keys.len {
        let values = pair(keys[i],i,i == 3);
        assert(gs_query_rows::append(b,slab,tracker,run,quota,rows,left,values,options.parent,meter,context,io,poll).status == 0);
    }
    let right_keys: i64[5] = [2,7,7,0,8];
    for i in right_keys.len {
        let values = pair(right_keys[i],i,i == 3);
        assert(gs_query_rows::append(b,slab,tracker,run,quota,rows,right,values,options.parent,meter,context,io,poll).status == 0);
    }
    assert(gs_query_rows::seal(b,slab,tracker,run,quota,rows,left,meter,context,io,poll).status == 0);
    assert(gs_query_rows::seal(b,slab,tracker,run,quota,rows,right,meter,context,io,poll).status == 0);
    var pool = gs_query_join::HashIndex {};
    let opened = gs_query_join::open(b,pool,options.owner,options.runtime,options.invocation,6,1,options.key0,options.key1,
        gs_equivalence::PREDICATE,meter,context,poll);
    assert(opened.status == 0); var h = opened.handle;
    // Simultaneous active handles must have disjoint directories and chains.
    var other = gs_query_join::open(b,pool,options.owner,options.runtime,options.invocation,6,1,options.key0,options.key1,
        gs_equivalence::GROUPING,meter,context,poll).handle;
    assert(other.index != h.index && other.runtime != 0);
    var values: gs_value::Value[2] = [gs_value::Value {};2]; var scratch: gs_value::Value[1] = [gs_value::Value {}];
    for i in 6 {
        let row = gs_query_rows::read(b,slab,run,rows,left,i as u64,meter,context,io,poll);
        assert(row.status == 0 && !row.end);
        assert(gs_query_join::insert(pool,h,row.bytes,i as u64,TYPES,COLUMN,scratch,meter,context,poll) == 0);
        assert(gs_query_join::insert(pool,other,row.bytes,i as u64,TYPES,COLUMN,scratch,meter,context,poll) == 0);
    }
    assert(pool.indexes[h.index].used == 5 && pool.indexes[other.index].used == 6);
    var bytes: u8[64] = [0;64]; let probe = encode(7,false,bytes);
    var cursor = gs_query_join::begin(pool,h,probe,TYPES,COLUMN,scratch,meter,context,poll);
    var seen: bool[6] = [false;6]; var count: i64 = 0;
    while true {
        let candidate = gs_query_join::next(b,slab,run,rows,pool,h,left,cursor,probe,TYPES,TYPES,COLUMN,COLUMN,meter,context,io,poll);
        assert(candidate.status == 0); if candidate.end { break; }
        assert(candidate.ordinal == 0 || candidate.ordinal == 2);
        assert(!seen[candidate.ordinal as i64]); seen[candidate.ordinal as i64] = true; count += 1;
    }
    assert(count == 2);
    // Deliberately induce a FULL-hash collision, not just a shared bucket.
    // Actual row bytes remain unchanged; typed comparison must reject key=2.
    let collision = pool.indexes[h.index].entries + 1;
    let saved_hash = pool.entries[collision].hash;
    cursor = gs_query_join::begin(pool,h,probe,TYPES,COLUMN,scratch,meter,context,poll);
    pool.entries[collision].hash = cursor.hash; count = 0;
    while true {
        let candidate = gs_query_join::next(b,slab,run,rows,pool,h,left,cursor,probe,TYPES,TYPES,COLUMN,COLUMN,meter,context,io,poll);
        assert(candidate.status == 0); if candidate.end { break; }
        assert(candidate.ordinal == 0 || candidate.ordinal == 2); count += 1;
    }
    assert(count == 2); pool.entries[collision].hash = saved_hash;
    let nil = encode(0,true,bytes);
    cursor = gs_query_join::begin(pool,h,nil,TYPES,COLUMN,scratch,meter,context,poll);
    assert(gs_query_join::next(b,slab,run,rows,pool,h,left,cursor,nil,TYPES,TYPES,COLUMN,COLUMN,meter,context,io,poll).end);
    cursor = gs_query_join::begin(pool,other,nil,TYPES,COLUMN,scratch,meter,context,poll);
    let null_match = gs_query_join::next(b,slab,run,rows,pool,other,left,cursor,nil,TYPES,TYPES,COLUMN,COLUMN,meter,context,io,poll);
    assert(null_match.status == 0 && !null_match.end && null_match.ordinal == 3);
    assert(gs_query_join::next(b,slab,run,rows,pool,other,left,cursor,nil,TYPES,TYPES,COLUMN,COLUMN,meter,context,io,poll).end);
    // An interrupted move into a new directory cannot hide any rows in
    // the still-active original. The fresh generation can then be reused.
    let fresh = gs_query_join::open(b,pool,options.owner,options.runtime,options.invocation,12,32,
        options.key0,options.key1,gs_equivalence::GROUPING,meter,context,poll);
    assert(fresh.status == 0); var resized = fresh.handle;
    var capped = gs_work::Meter { remaining: 1 };
    assert(gs_query_join::rehash(pool,other,resized,capped,context,poll) == gs_query_join::LIMIT);
    cursor = gs_query_join::begin(pool,other,nil,TYPES,COLUMN,scratch,meter,context,poll);
    let after_limit = gs_query_join::next(b,slab,run,rows,pool,other,left,cursor,nil,TYPES,TYPES,COLUMN,COLUMN,meter,context,io,poll);
    assert(after_limit.status == 0 && !after_limit.end && after_limit.ordinal == 3);
    assert(gs_query_join::close(b,pool,resized) == 0);
    resized = gs_query_join::open(b,pool,options.owner,options.runtime,options.invocation,12,32,
        options.key0,options.key1,gs_equivalence::GROUPING,meter,context,poll).handle;
    assert(gs_query_join::rehash(pool,other,resized,meter,context,poll) == 0);
    cursor = gs_query_join::begin(pool,resized,nil,TYPES,COLUMN,scratch,meter,context,poll);
    let after_grow = gs_query_join::next(b,slab,run,rows,pool,resized,left,cursor,nil,TYPES,TYPES,COLUMN,COLUMN,meter,context,io,poll);
    assert(after_grow.status == 0 && !after_grow.end && after_grow.ordinal == 3);
    assert(gs_query_join::next(b,slab,run,rows,pool,resized,left,cursor,nil,TYPES,TYPES,COLUMN,COLUMN,meter,context,io,poll).end);
    let duplicate_probe = encode(7,false,bytes);
    cursor = gs_query_join::begin(pool,resized,duplicate_probe,TYPES,COLUMN,scratch,meter,context,poll);
    seen = [false;6]; count = 0;
    while true {
        let found = gs_query_join::next(b,slab,run,rows,pool,resized,left,cursor,duplicate_probe,TYPES,TYPES,COLUMN,COLUMN,meter,context,io,poll);
        assert(found.status == 0); if found.end { break; }
        assert(found.ordinal == 0 || found.ordinal == 2);
        assert(!seen[found.ordinal as i64]); seen[found.ordinal as i64] = true; count += 1;
    }
    assert(count == 2 && gs_query_join::close(b,pool,resized) == 0);
    // LIMIT leaves an existing index usable. Cancellation never blocks close.
    let extra = encode(11,false,bytes);
    assert(gs_query_join::insert(pool,other,extra,8,TYPES,COLUMN,scratch,meter,context,poll) == gs_query_join::LIMIT);
    let stale = h; meter.status = gs_work::CANCELLED;
    assert(gs_query_join::close(b,pool,h) == 0 && gs_query_join::close(b,pool,other) == 0);
    let retained = b.retained; meter = gs_work::unlimited();
    h = gs_query_join::open(b,pool,options.owner,options.runtime,options.invocation + 1,6,1,options.key0,options.key1,
        gs_equivalence::PREDICATE,meter,context,poll).handle;
    assert(h.runtime != 0 && h.index == stale.index && h.generation != stale.generation && b.retained == retained);
    assert(gs_query_join::begin(pool,stale,extra,TYPES,COLUMN,scratch,meter,context,poll).status == gs_query_join::MISUSE);
    assert(gs_query_join::close(b,pool,h) == 0);

    // Partition actual rows by HIGH bits, preserve row counts and payload IDs.
    for depth in 1..5 {
        var partition = gs_query_join::partition(b,slab,tracker,run,quota,rows,left,options,depth,TYPES,COLUMN,values,scratch,meter,context,io,poll);
        assert(partition.diagnostic.status == 0 && partition.counts[0] + partition.counts[1] == 6);
        var identities: bool[6] = [false;6];
        for side in 2 {
            for ordinal in partition.counts[side] {
                let row = gs_query_rows::read(b,slab,run,rows,partition.children[side],ordinal,meter,context,io,poll);
                assert(row.status == 0 && !row.end);
                let hash = gs_query_order::hash(row.bytes,TYPES,COLUMN,scratch,options.key0,options.key1,meter,context,poll);
                assert(hash.status == 0 && ((hash.value >> (64 - depth)) & 1) as i64 == side);
                let directory = gs_value::validate_directory(row.bytes);
                let id = gs_value::decode_field_metered(row.bytes,directory,1,TYPES[1],meter,context,poll);
                assert(id.status == 0 && !identities[id.value.integer]); identities[id.value.integer] = true;
            }
            assert(gs_query_rows::close(b,slab,tracker,run,quota,rows,partition.children[side],meter,context,io,poll).status == 0);
        }
        for found in identities { assert(found); }
    }
    assert(gs_query_join::plan(0,0,0,4) == gs_query_join::HASH);
    assert(gs_query_join::plan(10,20,4,1) == gs_query_join::SPLIT);
    assert(gs_query_join::plan(10,10,4,1) == gs_query_join::SORT);
    assert(gs_query_join::plan(10,20,4,4) == gs_query_join::SORT);

    var buffer = gs_slab::Handle {};
    var sorted_left = gs_query_join::external_sort(b,slab,tracker,run,quota,rows,left,options,TYPES,COLUMN,values,buffer,meter,context,io,poll);
    var sorted_right = gs_query_join::external_sort(b,slab,tracker,run,quota,rows,right,options,TYPES,COLUMN,values,buffer,meter,context,io,poll);
    assert(sorted_left.diagnostic.status == 0 && sorted_right.diagnostic.status == 0);
    assert(sorted_left.owned && sorted_right.owned && sorted_left.pending.runtime == 0 && sorted_right.pending.runtime == 0);
    assert(gs_query_join::merge_candidates(b,slab,run,rows,sorted_left.store,sorted_right.store,options,TYPES,TYPES,COLUMN,COLUMN,
        gs_equivalence::PREDICATE,buffer,meter,context,io,residual,emit,poll) == 0);
    assert(context.emitted == 6 && context.residual == 6);
    context = Context {};
    assert(gs_query_join::merge_candidates(b,slab,run,rows,sorted_left.store,sorted_right.store,options,TYPES,TYPES,COLUMN,COLUMN,
        gs_equivalence::GROUPING,buffer,meter,context,io,residual,emit,poll) == 0);
    assert(context.emitted == 7 && context.residual == 7);
    context = Context { reject: true };
    assert(gs_query_join::merge_candidates(b,slab,run,rows,sorted_left.store,sorted_right.store,options,TYPES,TYPES,COLUMN,COLUMN,
        gs_equivalence::GROUPING,buffer,meter,context,io,residual,emit,poll) == 0);
    assert(context.emitted == 0 && context.residual == 7);
    context = Context { fail: 1009 };
    assert(gs_query_join::merge_candidates(b,slab,run,rows,sorted_left.store,sorted_right.store,options,TYPES,TYPES,COLUMN,COLUMN,
        gs_equivalence::GROUPING,buffer,meter,context,io,residual,emit,poll) == 1009);
    context = Context { cancelled: true }; meter = gs_work::unlimited();
    assert(gs_query_join::merge_candidates(b,slab,run,rows,sorted_left.store,sorted_right.store,options,TYPES,TYPES,COLUMN,COLUMN,
        gs_equivalence::GROUPING,buffer,meter,context,io,residual,emit,poll) == gs_work::CANCELLED);
    context = Context {}; meter = gs_work::unlimited();
    assert(gs_query_rows::close(b,slab,tracker,run,quota,rows,sorted_left.store,meter,context,io,poll).status == 0);
    assert(gs_query_rows::close(b,slab,tracker,run,quota,rows,sorted_right.store,meter,context,io,poll).status == 0);

    // A group larger than the configured in-memory index capacity: partition
    // cannot shrink it, and external-sort/group Cartesian produces EVERY pair.
    var skew_left = gs_query_rows::open(b,rows,options.owner,options.runtime,options.invocation,options.memory_bytes,4096).handle;
    var skew_right = gs_query_rows::open(b,rows,options.owner,options.runtime,options.invocation,options.memory_bytes,4096).handle;
    for i in 17 { let row = pair(3,i,false); assert(gs_query_rows::append(b,slab,tracker,run,quota,rows,skew_left,row,options.parent,meter,context,io,poll).status == 0); }
    for i in 19 { let row = pair(3,i,false); assert(gs_query_rows::append(b,slab,tracker,run,quota,rows,skew_right,row,options.parent,meter,context,io,poll).status == 0); }
    var skew = gs_query_join::partition(b,slab,tracker,run,quota,rows,skew_left,options,1,TYPES,COLUMN,values,scratch,meter,context,io,poll);
    assert(skew.diagnostic.status == 0 && skew.nonshrinking && gs_query_join::plan(17,17,2,1) == gs_query_join::SORT);
    for side in 2 { assert(gs_query_rows::close(b,slab,tracker,run,quota,rows,skew.children[side],meter,context,io,poll).status == 0); }
    sorted_left = gs_query_join::external_sort(b,slab,tracker,run,quota,rows,skew_left,options,TYPES,COLUMN,values,buffer,meter,context,io,poll);
    sorted_right = gs_query_join::external_sort(b,slab,tracker,run,quota,rows,skew_right,options,TYPES,COLUMN,values,buffer,meter,context,io,poll);
    assert(sorted_left.diagnostic.status == 0 && sorted_right.diagnostic.status == 0);
    context = Context {};
    assert(gs_query_join::merge_candidates(b,slab,run,rows,sorted_left.store,sorted_right.store,options,TYPES,TYPES,COLUMN,COLUMN,
        gs_equivalence::PREDICATE,buffer,meter,context,io,residual,emit,poll) == 0);
    assert(context.emitted == 323 && context.residual == 323);
    assert(gs_query_rows::close(b,slab,tracker,run,quota,rows,sorted_left.store,meter,context,io,poll).status == 0);
    assert(gs_query_rows::close(b,slab,tracker,run,quota,rows,sorted_right.store,meter,context,io,poll).status == 0);
    assert(gs_query_rows::close(b,slab,tracker,run,quota,rows,skew_left,meter,context,io,poll).status == 0);
    assert(gs_query_rows::close(b,slab,tracker,run,quota,rows,skew_right,meter,context,io,poll).status == 0);
    assert(gs_slab::release(slab,b,buffer) == 0);
    assert(gs_query_rows::close(b,slab,tracker,run,quota,rows,left,meter,context,io,poll).status == 0);
    assert(gs_query_rows::close(b,slab,tracker,run,quota,rows,right,meter,context,io,poll).status == 0);
    if options.parent == 0 { assert(!run.active && quota.used == 0 && io.calls_left == initial_calls); }
    else { assert(run.active && quota.used > 0 && io.calls_left < initial_calls); }
}

struct Construction { polls: i64 = 0 }
fn stop_growth(c: Construction&) -> i32 {
    c.polls += 1; return if c.polls == 3 { gs_work::CANCELLED } else { 0 };
}
fn interrupted_directory() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,2491,0) == 0);
    let owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var pool = gs_query_join::HashIndex {};
    var signal = Construction {};
    var meter = gs_work::Meter { remaining: 65536, interval: 1 };
    let stopped = gs_query_join::open(b,pool,owner,2492,1,2048,4096,19,23,
        gs_equivalence::GROUPING,meter,signal,stop_growth);
    let counters .= gs_memory::account(b,owner).counters[gs_memory::QUERY];
    let retained = counters.retained;
    assert(stopped.status == gs_work::CANCELLED && stopped.handle.runtime == 0 && stopped.cleanup_status == 0 &&
        signal.polls == 3 && counters.live == 0 && retained == 256 + 1024 * 8);

    // Retry with a different layout; the existing partial extent stays
    // accounted for and is reusable without reaching the refused capacity.
    var context = Context {};
    meter = gs_work::Meter { remaining: 64 };
    let limited = gs_query_join::open(b,pool,owner,2492,2,2,512,19,23,gs_equivalence::GROUPING,meter,context,poll);
    assert(limited.status == gs_work::LIMIT && meter.status == gs_work::LIMIT && limited.handle.runtime == 0 && counters.live == 0);
    meter = gs_work::unlimited();
    var h = gs_query_join::open(b,pool,owner,2492,3,2,512,19,23,gs_equivalence::GROUPING,meter,context,poll).handle;
    assert(h.runtime != 0 && counters.retained == retained + 2 * gs_query_join::JOIN_ENTRY_CHARGE);
    var bytes: u8[64] = [0;64]; var scratch: gs_value::Value[1] = [gs_value::Value {}];
    let key = encode(13,false,bytes);
    let empty = gs_query_join::begin(pool,h,key,TYPES,COLUMN,scratch,meter,context,poll);
    assert(empty.status == 0 && empty.next == -1);
    assert(gs_query_join::insert(pool,h,key,7,TYPES,COLUMN,scratch,meter,context,poll) == 0);
    let hit = gs_query_join::begin(pool,h,key,TYPES,COLUMN,scratch,meter,context,poll);
    assert(hit.status == 0 && hit.next >= 0);
    assert(gs_query_join::close(b,pool,h) == 0 && counters.live == 0 && gs_memory::close(b,owner) == 0);
}

fn normalized() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,2471,0) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var pool = gs_query_join::HashIndex {};
    var meter = gs_work::unlimited(); var context = Context {};
    var h = gs_query_join::open(b,pool,owner,2472,1,2,1,19,23,gs_equivalence::PREDICATE,meter,context,poll).handle;
    let lt: gs_value::Type[1] = [gs_value::Type { tag: gs_value::DECIMAL, precision: 3, scale: 1 }];
    let rt: gs_value::Type[1] = [gs_value::Type { tag: gs_value::DECIMAL, precision: 4, scale: 2 }];
    let lv: gs_value::Value[1] = [gs_value::Value { descriptor: lt[0], integer: 12, is_null: false }];
    let rv: gs_value::Value[1] = [gs_value::Value { descriptor: rt[0], integer: 120, is_null: false }];
    var left: u8[25] = [0;25]; var right: u8[25] = [0;25];
    assert(gs_value::encode_row(lv,left) == 0 && gs_value::encode_row(rv,right) == 0);
    var scratch: gs_value::Value[1] = [gs_value::Value {}];
    assert(gs_query_join::insert(pool,h,left,0,lt,COLUMN,scratch,meter,context,poll) == 0);
    let cursor = gs_query_join::begin(pool,h,right,rt,COLUMN,scratch,meter,context,poll);
    assert(cursor.status == 0 && cursor.next == 0 && cursor.hash == pool.entries[0].hash);
    let ordered = gs_query_join::compare(left,right,lt,rt,COLUMN,COLUMN,meter,context,poll);
    assert(ordered.status == 0 && ordered.order == 0);
    assert(gs_query_join::close(b,pool,h) == 0 && gs_memory::close(b,owner) == 0);
}
// Internal materialized schemas/keys can exceed the public SQL schema limit.
fn wide_keys() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,2481,0) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    assert(gs_temporary::admit(b,owner,262144) == 0);
    var types: gs_value::Type[1025] = [gs_value::Type {};1025];
    var columns: i64[1025] = [0;1025];
    var values: gs_value::Value[1025] = [gs_value::Value { is_null: false };1025];
    var scratch: gs_value::Value[1025] = [gs_value::Value {};1025];
    for i in columns.len { columns[i] = i; }
    var left: u8[32768] = [0;32768]; var right: u8[32768] = [0;32768];
    let size = gs_value::row_size(values); assert(size.status == 0 && size.bytes <= left.len);
    assert(gs_value::encode_row(values,left[..size.bytes]) == 0);
    assert(gs_value::encode_row(values,right[..size.bytes]) == 0);
    var meter = gs_work::unlimited(); var context = Context {};
    let equal = gs_query_join::compare(left[..size.bytes],right[..size.bytes],types,types,columns,columns,meter,context,poll);
    assert(equal.status == 0 && equal.order == 0);
    var pool = gs_query_join::HashIndex {};
    var h = gs_query_join::open(b,pool,owner,2482,1,1,1,19,23,gs_equivalence::PREDICATE,meter,context,poll).handle;
    assert(h.runtime != 0);
    assert(gs_query_join::insert(pool,h,left[..size.bytes],0,types,columns,scratch,meter,context,poll) == 0);
    let cursor = gs_query_join::begin(pool,h,right[..size.bytes],types,columns,scratch,meter,context,poll);
    assert(cursor.status == 0 && cursor.next == 0 && cursor.hash == pool.entries[0].hash);
    values[1024].integer = 1;
    assert(gs_value::encode_row(values,right[..size.bytes]) == 0);
    let ordered = gs_query_join::compare(left[..size.bytes],right[..size.bytes],types,types,columns,columns,meter,context,poll);
    assert(ordered.status == 0 && ordered.order == -1);
    assert(gs_query_join::close(b,pool,h) == 0);
    assert(gs_memory::release_live(b,owner,gs_memory::METADATA,262144) == 0);
    assert(gs_memory::close(b,owner) == 0);
}

fn run() {
    let arguments = args(); assert(arguments.len == 2);
    normalized(); wide_keys(); interrupted_directory();
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,2461,0) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var native_owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var slab = gs_slab::Pool {}; assert(gs_slab::init(slab,b,2462) == 0);
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
    var temporary_pool = gs_temporary::RunPool {};
    assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,b,owner,2466) == 0);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,owner); assert(temporary_lease.status == 0);
    let run: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var tracker = gs_native_budget::Tracker {}; var rows = gs_query_rows::Pool {};
    var quota = gs_temporary::Quota {}; assert(gs_temporary::init_quota(b,owner,quota,2463,0) == 0);
    var options = gs_query_join::Options { owner: owner, runtime: 2464, invocation: 1, memory_bytes: 65536, hard_row_bytes: 4096, key0: 31, key1: 47 };
    exercise(b,slab,tracker,run,quota,rows,options);
    assert(gs_temporary::close_quota(b,owner,quota) == 0);
    var error = gs_native::Error {};
    assert(gs_native::init(error) == 0 && gs_native_budget::attach(b,tracker,native_owner).status == 0);
    var parent: u64 = 0; assert(gs_native_budget::open_directory(b,tracker,arguments[1],parent).status == 0);
    assert(gs_temporary::init_quota(b,owner,quota,2465,16777216) == 0);
    options.parent = parent; options.memory_bytes = 64; options.invocation = 2;
    exercise(b,slab,tracker,run,quota,rows,options);
    assert(gs_temporary::cleanup(b,tracker,run,quota).status == 0);
    assert(gs_native_budget::close(b,tracker,parent).status == 0 && gs_native_budget::shutdown(b,tracker).status == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,quota) == 0);
    assert(gs_memory::live_total(b.accounts[owner.index]) == 0);
    assert(gs_memory::close(b,owner) == 0 && gs_memory::close(b,native_owner) == 0);
    assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,b) == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,b) == 0);
}
