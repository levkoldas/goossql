import goossql from "../../src";
import goossql.runtime;

fn main() {
    ownership_and_scope();
    admission_rollback();
    population_and_churn();
    issuer_exhaustion();
    print("runtime handles reject stale owners and retain broker-admitted high-water storage");
}

fn ownership_and_scope() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,7001,0) == 0);
    var metadata = gs_memory::open(broker,gs_memory::Limits {}).handle;
    let account = metadata.index;
    var receipts = gs_runtime::Accounting {};
    var stale_connection = gs_runtime::Handle {};
    {
        var runtime = gs_runtime::Runtime {};
        assert(gs_runtime::init(runtime,receipts,broker,metadata,0,11,29) == gs_runtime::MISUSE);
        assert(gs_runtime::init(runtime,receipts,broker,metadata,7,11,29) == 0);
        assert(gs_memory::close(broker,metadata) == gs_memory::BUSY);
        var first = gs_runtime::allocate_connection(runtime,receipts,broker).handle;
        var second = gs_runtime::allocate_connection(runtime,receipts,broker).handle;
        let first_slot = gs_runtime::connection_index(runtime,first);
        var a = gs_runtime::allocate_statement(runtime,receipts,broker,first,17).handle;
        var b = gs_runtime::allocate_statement(runtime,receipts,broker,second,19).handle;
        let a_slot = gs_runtime::statement_index(runtime,a);
        assert(first.object_id < second.object_id && second.object_id < a.object_id && a.object_id < b.object_id);
        assert(runtime.slots[a_slot].schema_epoch == 17 && runtime.slots[a_slot].connection_token == first.object_id);
        assert(runtime.slots[a_slot].connection_slot == first_slot);
        assert(gs_runtime::connection_index(runtime,a) == -1 && gs_runtime::statement_index(runtime,first) == -1);
        assert(gs_runtime::connection_index(runtime,gs_runtime::Handle {}) == -1);
        assert(gs_runtime::connection_index(runtime,gs_runtime::Handle { 8,first.object_id }) == -1);
        assert(gs_runtime::connection_index(runtime,gs_runtime::Handle { 7,runtime.next_token }) == -1);
        var wrong_kind = a;
        assert(gs_runtime::release_connection(runtime,broker,wrong_kind) == gs_runtime::MISUSE);
        wrong_kind = first;
        assert(gs_runtime::release_statement(runtime,broker,wrong_kind) == gs_runtime::MISUSE);
        assert(gs_runtime::release_connection(runtime,broker,first) == gs_runtime::BUSY);
        let blocked = gs_error::Info { status: gs_runtime::BUSY, subcode: gs_error::ACTIVE_STATEMENT, phase: gs_error::CLOSE };
        assert(gs_runtime::remember(runtime,first,gs_runtime::CONNECTION,blocked) == 0);
        assert(gs_runtime::remember(runtime,a,gs_runtime::CONNECTION,blocked) == gs_runtime::MISUSE);
        assert(gs_runtime::diagnostic(runtime,a,gs_runtime::CONNECTION).status == gs_runtime::MISUSE);
        assert(gs_runtime::diagnostic(runtime,first,gs_runtime::CONNECTION).status == gs_runtime::BUSY);
        assert(gs_runtime::retire(runtime,receipts,broker) == gs_runtime::BUSY);
        let stale_statement = a;
        assert(gs_runtime::release_statement(runtime,broker,a) == 0 && a.runtime_id == 0 && a.object_id == 0);
        a = gs_runtime::allocate_statement(runtime,receipts,broker,first,23).handle;
        assert(gs_runtime::statement_index(runtime,a) == a_slot && runtime.slots[a_slot].schema_epoch == 23);
        assert(gs_runtime::statement_index(runtime,stale_statement) == -1);
        assert(gs_runtime::release_statement(runtime,broker,a) == 0);
        assert(gs_runtime::release_statement(runtime,broker,b) == 0);
        stale_connection = first;
        assert(gs_runtime::release_connection(runtime,broker,first) == 0 && first.object_id == 0);
        first = gs_runtime::allocate_connection(runtime,receipts,broker).handle;
        assert(gs_runtime::connection_index(runtime,first) == first_slot);
        assert(gs_runtime::connection_index(runtime,stale_connection) == -1);
        assert(gs_runtime::diagnostic(runtime,stale_connection,gs_runtime::CONNECTION).status == gs_runtime::MISUSE);
        assert(gs_runtime::diagnostic(runtime,first,gs_runtime::CONNECTION).status == 0);
        assert(gs_runtime::allocate_statement(runtime,receipts,broker,stale_connection,1).status == gs_runtime::MISUSE);
        assert(gs_runtime::statement_index(runtime,stale_statement) == -1);
        assert(gs_runtime::release_connection(runtime,broker,first) == 0);
        assert(gs_runtime::release_connection(runtime,broker,second) == 0);
        let retained = broker.retained;
        assert(gs_runtime::retire(runtime,receipts,broker) == 0 && broker.retained == retained);
        assert(gs_runtime::allocate_connection(runtime,receipts,broker).status == gs_runtime::MISUSE);
        assert(gs_runtime::connection_index(runtime,stale_connection) == -1);
        assert(gs_memory::close(broker,metadata) == 0);
        metadata = gs_memory::open(broker,gs_memory::Limits {}).handle;
        assert(metadata.index == account && broker.retained == retained);
        assert(broker.accounts[account].counters[gs_memory::METADATA].live == 0);
    }
    assert(gs_runtime::finish_after_scope(receipts,broker) == 0);
    assert(gs_runtime::finish_after_scope(receipts,broker) == gs_runtime::MISUSE);
    assert(broker.accounts[account].counters[gs_memory::METADATA].retained == broker.accounts[account].metadata_floor);
    var restarted_receipts = gs_runtime::Accounting {};
    {
        var restarted = gs_runtime::Runtime {};
        assert(gs_runtime::init(restarted,restarted_receipts,broker,metadata,8,13,31) == 0);
        var fresh = gs_runtime::allocate_connection(restarted,restarted_receipts,broker).handle;
        assert(fresh.object_id == stale_connection.object_id && gs_runtime::connection_index(restarted,stale_connection) == -1);
        assert(gs_runtime::release_connection(restarted,broker,fresh) == 0);
        assert(gs_runtime::retire(restarted,restarted_receipts,broker) == 0);
    }
    assert(gs_runtime::finish_after_scope(restarted_receipts,broker) == 0);
    assert(gs_memory::close(broker,metadata) == 0);
}

fn admission_rollback() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,7002,0) == 0);
    let initial_limit = gs_memory::ACCOUNT_CHARGE + gs_memory::RESERVATION_CHARGE + gs_runtime::ROOT_CHARGE - 1;
    var metadata = gs_memory::open(broker,gs_memory::Limits { metadata: initial_limit }).handle;
    var receipts = gs_runtime::Accounting {};
    {
        var runtime = gs_runtime::Runtime {};
        let before = broker.retained;
        assert(gs_runtime::init(runtime,receipts,broker,metadata,9,17,37) == gs_runtime::LIMIT);
        assert(runtime.identity == 0 && receipts.identity == 0 && broker.retained == before && broker.pending == 0);
        let limit = gs_memory::ACCOUNT_CHARGE + gs_memory::RESERVATION_CHARGE + gs_runtime::ROOT_CHARGE +
            16 * gs_runtime::BUCKET_CHARGE + 12 * gs_runtime::SLOT_CHARGE;
        assert(gs_memory::set_limits(broker,metadata,gs_memory::Limits { metadata: limit }) == 0);
        assert(gs_runtime::init(runtime,receipts,broker,metadata,9,17,37) == 0);
        var handles: gs_runtime::Handle[12] = [gs_runtime::Handle {};12];
        for i in handles.len {
            let result = gs_runtime::allocate_connection(runtime,receipts,broker);
            assert(result.status == 0); handles[i] = result.handle;
        }
        let retained = broker.retained; let bytes = receipts.bytes; let token = runtime.next_token;
        let live = broker.accounts[metadata.index].counters[gs_memory::METADATA].live;
        for attempt in 4 {
            assert(gs_runtime::allocate_connection(runtime,receipts,broker).status == gs_runtime::LIMIT);
            assert(gs_runtime::allocate_statement(runtime,receipts,broker,handles[0],2).status == gs_runtime::LIMIT);
            assert(runtime.slots.len == 12 && runtime.buckets.len == 16 && runtime.count == 12 && runtime.next_token == token);
            assert(broker.retained == retained && receipts.bytes == bytes && broker.pending == 0);
            assert(broker.accounts[metadata.index].counters[gs_memory::METADATA].live == live);
            for i in handles.len {
                assert(gs_runtime::connection_index(runtime,handles[i]) == i && runtime.slots[i].statements == 0);
            }
        }
        let stale = handles[4];
        assert(gs_runtime::release_connection(runtime,broker,handles[4]) == 0);
        var statement = gs_runtime::allocate_statement(runtime,receipts,broker,handles[0],3).handle;
        assert(gs_runtime::statement_index(runtime,statement) == 4 && gs_runtime::connection_index(runtime,stale) == -1);
        assert(gs_runtime::connection_index(runtime,statement) == -1 && runtime.slots[0].statements == 1);
        assert(gs_runtime::release_statement(runtime,broker,statement) == 0);
        for i in handles.len { if i != 4 { assert(gs_runtime::release_connection(runtime,broker,handles[i]) == 0); } }
        assert(gs_runtime::retire(runtime,receipts,broker) == 0);
    }
    assert(gs_runtime::finish_after_scope(receipts,broker) == 0);
    assert(broker.accounts[metadata.index].counters[gs_memory::METADATA].live == 0);
    assert(broker.accounts[metadata.index].counters[gs_memory::METADATA].retained == broker.accounts[metadata.index].metadata_floor);
    assert(gs_memory::close(broker,metadata) == 0);
}

fn population_and_churn() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,7003,0) == 0);
    var metadata = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var receipts = gs_runtime::Accounting {};
    {
        var runtime = gs_runtime::Runtime {};
        assert(gs_runtime::init(runtime,receipts,broker,metadata,10,19,41) == 0);
        var connections: gs_runtime::Handle[2048] = [gs_runtime::Handle {};2048];
        var statements: gs_runtime::Handle[2048] = [gs_runtime::Handle {};2048];
        for i in connections.len {
            let connection = gs_runtime::allocate_connection(runtime,receipts,broker); assert(connection.status == 0);
            connections[i] = connection.handle;
            let statement = gs_runtime::allocate_statement(runtime,receipts,broker,connections[i],i as u64);
            assert(statement.status == 0); statements[i] = statement.handle;
        }
        let retained = broker.retained; let slots = runtime.slots.len; let buckets = runtime.buckets.len;
        for round in 8 {
            for i in connections.len {
                assert(gs_runtime::connection_index(runtime,connections[i]) == i * 2);
                assert(gs_runtime::statement_index(runtime,statements[i]) == i * 2 + 1);
                assert(runtime.slots[i * 2 + 1].schema_epoch == i as u64);
                let stale = statements[i];
                assert(gs_runtime::release_statement(runtime,broker,statements[i]) == 0);
                let replacement = gs_runtime::allocate_statement(runtime,receipts,broker,connections[i],i as u64);
                assert(replacement.status == 0 && replacement.handle.object_id > stale.object_id);
                statements[i] = replacement.handle;
                assert(gs_runtime::statement_index(runtime,stale) == -1);
            }
            assert(broker.retained == retained && broker.pending == 0 && runtime.slots.len == slots && runtime.buckets.len == buckets);
        }
        for i in connections.len {
            assert(gs_runtime::release_statement(runtime,broker,statements[i]) == 0);
            assert(gs_runtime::release_connection(runtime,broker,connections[i]) == 0);
        }
        for i in 10000 {
            var connection = gs_runtime::allocate_connection(runtime,receipts,broker).handle;
            assert(gs_runtime::release_connection(runtime,broker,connection) == 0);
        }
        assert(broker.retained == retained && runtime.slots.len == slots && runtime.buckets.len == buckets);
        assert(gs_runtime::retire(runtime,receipts,broker) == 0);
    }
    assert(gs_runtime::finish_after_scope(receipts,broker) == 0);
    assert(broker.accounts[metadata.index].counters[gs_memory::METADATA].retained == broker.accounts[metadata.index].metadata_floor);
    assert(gs_memory::close(broker,metadata) == 0);
}

fn issuer_exhaustion() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,7004,0) == 0);
    var metadata = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var receipts = gs_runtime::Accounting {};
    {
        var runtime = gs_runtime::Runtime {};
        assert(gs_runtime::init(runtime,receipts,broker,metadata,11,23,43) == 0);
        var first = gs_runtime::allocate_connection(runtime,receipts,broker).handle;
        runtime.next_token = gs_runtime::U64_MAX - 1;
        var last_connection = gs_runtime::allocate_connection(runtime,receipts,broker).handle;
        var last_statement = gs_runtime::allocate_statement(runtime,receipts,broker,last_connection,31).handle;
        assert(last_connection.object_id == gs_runtime::U64_MAX - 1 && last_statement.object_id == gs_runtime::U64_MAX);
        let retained = broker.retained;
        assert(gs_runtime::allocate_connection(runtime,receipts,broker).status == gs_runtime::LIMIT);
        assert(gs_runtime::allocate_statement(runtime,receipts,broker,first,1).status == gs_runtime::LIMIT);
        assert(gs_runtime::connection_index(runtime,first) >= 0 && gs_runtime::statement_index(runtime,last_statement) >= 0);
        assert(gs_runtime::release_statement(runtime,broker,last_statement) == 0);
        assert(gs_runtime::release_connection(runtime,broker,last_connection) == 0);
        assert(gs_runtime::allocate_connection(runtime,receipts,broker).status == gs_runtime::LIMIT);
        assert(broker.retained == retained && broker.pending == 0);
        assert(gs_runtime::release_connection(runtime,broker,first) == 0);
        assert(gs_runtime::retire(runtime,receipts,broker) == 0);
    }
    assert(gs_runtime::finish_after_scope(receipts,broker) == 0);
    assert(gs_memory::close(broker,metadata) == 0);
}
