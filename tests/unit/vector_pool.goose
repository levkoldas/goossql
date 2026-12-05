import goossql from "../../src";
import goossql.vector_pool;
import goossql.value;

fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9701,0) == 0);
    var metadata = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var first = gs_memory::open(broker,gs_memory::Limits { metadata: 4096 }).handle;
    var second = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var receipts = gs_vector_pool::Receipts {};
    {
        var pool = gs_vector_pool::Pool<i64> {};
        var a = gs_vector_pool::Region {}; var b = gs_vector_pool::Region {};
        {
            let lane = gs_vector_pool::lane(pool.storage,pool.index,pool.registry);
            assert(gs_vector_pool::init(lane,receipts,broker,metadata,9711,8,gs_memory::METADATA) == 0);
            for i in 20 {
                let left = gs_vector_pool::vector(lane,first,a);
                let right = gs_vector_pool::vector(lane,second,b);
                assert(left.push(receipts,broker,i) == 0 && right.push(receipts,broker,100 + i) == 0);
            }
        }
        assert(gs_vector_pool::retire(pool.registry,receipts,broker) == gs_memory::BUSY);
        {
            let lane = gs_vector_pool::lane(pool.storage,pool.index,pool.registry);
            let left = gs_vector_pool::vector(lane,first,a);
            let right = gs_vector_pool::vector(lane,second,b);
            for i in 20 { assert(gs_vector_pool::items(left)[i] == i && gs_vector_pool::items(right)[i] == 100 + i); }
            var warmed: i64 = 0;
            for attempt in 4 {
                var meter = gs_work::Meter { remaining: 1000000, interval: 1 }; var interruption = GrowthInterrupt {};
                let result = gs_vector_pool::reserve_metered(left,receipts,broker,64,meter,interruption,cancel_growth);
                assert(result == 1010 && meter.status == 1010 && interruption.calls == 3);
                assert(left.len == 20 && gs_vector_pool::capacity(left) == 32 && gs_vector_pool::items(left)[19] == 19);
                if attempt == 0 { warmed = pool.index.entries.len; } else { assert(pool.index.entries.len == warmed); }
            }
            let chunks = pool.index.entries.len;
            assert(gs_vector_pool::reserve(left,receipts,broker,1024) == gs_memory::LIMIT);
            assert(left.len == 20 && gs_vector_pool::items(left)[19] == 19 && pool.index.entries.len == chunks);
            let stale = a; assert(gs_vector_pool::release(left,broker) == 0);
            assert(!gs_vector_pool::valid(lane,stale));
        }
        assert(gs_memory::close(broker,first) == 0);
        let retained = pool.index.entries.len;
        {
            let lane = gs_vector_pool::lane(pool.storage,pool.index,pool.registry);
            let reused = gs_vector_pool::vector(lane,second,a);
            for i in 20 { assert(reused.push(receipts,broker,200 + i) == 0); }
            assert(pool.index.entries.len == retained && reused.len == 20);
            let right = gs_vector_pool::vector(lane,second,b);
            for i in 20 { assert(gs_vector_pool::items(reused)[i] == 200 + i && gs_vector_pool::items(right)[i] == 100 + i); }
            assert(gs_vector_pool::release(reused,broker) == 0 && gs_vector_pool::release(right,broker) == 0);
        }
        assert(gs_vector_pool::retire(pool.registry,receipts,broker) == 0);
    }
    assert(gs_vector_pool::finish_after_scope(receipts,broker) == 0);
    borrowed_values(broker,second);
    query_capacity(broker,second);
    owned_before_transfer(broker,second);
    for account in broker.accounts {
        assert(account.counters[gs_memory::METADATA].retained == account.metadata_floor && account.counters[gs_memory::METADATA].live == 0);
        assert(account.counters[gs_memory::QUERY].retained == 0 && account.counters[gs_memory::QUERY].live == 0);
    }
    assert(gs_memory::close(broker,second) == 0 && gs_memory::close(broker,metadata) == 0);
    print("typed execution regions interleave, deny atomically, and reuse closed-owner capacity");
}

struct ValueContext { vector: gs_vector_pool::Vector<gs_value::Value>, written: i64& }
root struct ValuePool {
    storage: gs_vector_pool::Storage<gs_value::Value> = gs_vector_pool::Storage<gs_value::Value> {},
    index: gs_vector_pool::Index<gs_value::Value> = gs_vector_pool::Index<gs_value::Value> {},
    registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    regions: gs_vector_pool::Region[>..] = [], contexts: ValueContext[>..] = [], written: i64 = 0
}
fn append_value(context: ValueContext&, receipts: gs_vector_pool::Receipts&, broker: gs_memory::Broker&, value: gs_value::Value) {
    assert(context.vector.push(receipts,broker,value) == 0); context.written += 1;
}
fn borrowed_values(broker: gs_memory::Broker&, owner: gs_memory::Handle) {
    var payload: u8[3] = ['a','b','c'];
    var receipts = gs_vector_pool::Receipts {};
    {
        var pool = ValuePool {};
        {
            let lane = gs_vector_pool::lane(pool.storage,pool.index,pool.registry);
            assert(gs_vector_pool::init(lane,receipts,broker,owner,9712,64,gs_memory::METADATA) == 0);
            pool.regions.push(gs_vector_pool::Region {});
            pool.contexts.push(ValueContext { vector: gs_vector_pool::vector(lane,owner,pool.regions[0]), written: pool.written });
            assert(gs_vector_pool::items(pool.contexts[0].vector).len == 0);
            for i in 20 {
                append_value(pool.contexts[0],receipts,broker,gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT }, is_null: false, bytes: payload });
            }
            payload[1] = 'z'; assert(pool.written == 20);
            for value in gs_vector_pool::items(pool.contexts[0].vector) {
                assert(!value.is_null && value.bytes.len == 3 && value.bytes[0] == 'a' && value.bytes[1] == 'z' && value.bytes[2] == 'c');
            }
            assert(gs_vector_pool::release(pool.contexts[0].vector,broker) == 0);
        }
        assert(gs_vector_pool::retire(pool.registry,receipts,broker) == 0);
    }
    assert(gs_vector_pool::finish_after_scope(receipts,broker) == 0);
}

struct GrowthInterrupt { calls: i64 = 0 }
fn cancel_growth(context: GrowthInterrupt&) -> i32 {
    context.calls += 1; return if context.calls == 3 { 1010 } else { 0 };
}

fn query_capacity(broker: gs_memory::Broker&, metadata: gs_memory::Handle) {
    var owner = gs_memory::open(broker,gs_memory::Limits { query: 2048 }).handle;
    var receipts = gs_vector_pool::Receipts {};
    {
        var pool = gs_vector_pool::Pool<i64> {}; var region = gs_vector_pool::Region {};
        {
            let lane = gs_vector_pool::lane(pool.storage,pool.index,pool.registry);
            assert(gs_vector_pool::init(lane,receipts,broker,metadata,9713,8,gs_memory::QUERY) == 0);
            let vector = gs_vector_pool::vector(lane,owner,region);
            for i in 20 { assert(vector.push(receipts,broker,i) == 0); }
            assert(broker.accounts[owner.index].counters[gs_memory::QUERY].retained > 0);
            assert(broker.accounts[owner.index].counters[gs_memory::METADATA].retained == broker.accounts[owner.index].metadata_floor);
            assert(gs_vector_pool::reserve(vector,receipts,broker,128) == gs_memory::LIMIT);
            assert(vector.len == 20 && gs_vector_pool::items(vector)[19] == 19);
            assert(gs_vector_pool::release(vector,broker) == 0);
        }
        assert(gs_memory::close(broker,owner) == 0); let count = pool.index.entries.len;
        {
            let lane = gs_vector_pool::lane(pool.storage,pool.index,pool.registry);
            let vector = gs_vector_pool::vector(lane,metadata,region);
            for i in 20 { assert(vector.push(receipts,broker,100 + i) == 0); }
            assert(pool.index.entries.len == count && gs_vector_pool::items(vector)[19] == 119);
            assert(gs_vector_pool::release(vector,broker) == 0);
        }
        assert(gs_vector_pool::retire(pool.registry,receipts,broker) == 0);
    }
    assert(gs_vector_pool::finish_after_scope(receipts,broker) == 0);
}

fn owned_before_transfer(broker: gs_memory::Broker&, other: gs_memory::Handle) {
    let charge = gs_vector_pool::REGION_CHARGE + 32 * 8;
    var owner = gs_memory::open(broker,gs_memory::Limits { query: charge }).handle;
    var starved = gs_memory::open(broker,gs_memory::Limits { query: 128 }).handle;
    var receipts = gs_vector_pool::Receipts {};
    {
        var pool = gs_vector_pool::Pool<i64> {};
        var local = gs_vector_pool::Region {}; var remote = gs_vector_pool::Region {}; var empty = gs_vector_pool::Region {};
        {
            let lane = gs_vector_pool::lane(pool.storage,pool.index,pool.registry);
            assert(gs_vector_pool::init(lane,receipts,broker,other,9714,8,gs_memory::QUERY) == 0);
            let first = gs_vector_pool::vector(lane,owner,local);
            let second = gs_vector_pool::vector(lane,other,remote);
            assert(gs_vector_pool::reserve(first,receipts,broker,32) == 0 && gs_vector_pool::reserve(second,receipts,broker,32) == 0);
            let original = local.slot;
            assert(gs_vector_pool::release(first,broker) == 0 && gs_vector_pool::release(second,broker) == 0);
            assert(gs_memory::available(broker,owner,gs_memory::QUERY) == 0);
            assert(gs_vector_pool::reserve(first,receipts,broker,32) == 0 && local.slot == original);
            let refused = gs_vector_pool::vector(lane,starved,empty);
            var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
            let result = gs_vector_pool::reserve_checked_metered(refused,receipts,broker,32,meter,pure,gs_work::uninterrupted);
            assert(result.status == gs_memory::LIMIT && result.subcode == gs_error::QUERY_MEMORY &&
                result.required == charge && result.available == 128 && empty.slot < 0);
            assert(gs_vector_pool::release(first,broker) == 0);
        }
        assert(gs_vector_pool::retire(pool.registry,receipts,broker) == 0);
    }
    assert(gs_vector_pool::finish_after_scope(receipts,broker) == 0);
    assert(gs_memory::close(broker,owner) == 0 && gs_memory::close(broker,starved) == 0);
}
