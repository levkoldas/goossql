import os;
import goossql from "../../src";
import goossql.integrity_ownership;

fn pass(broker: gs_memory::Broker&, external: gs_integrity_ownership::External, corrupt: bool) -> i32 {
    var empty: u8[0] = []; var state = gs_integrity_ownership::State { bitmap: empty };
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    assert(gs_integrity_ownership::begin(broker,external,state,10000) == 0 && state.external);
    assert(gs_integrity_ownership::clear(state,meter,context,gs_work::uninterrupted) == 0);
    // A reverse permutation forces actual sorting; duplicate zero simultaneously
    // produces one missing allocation. No input hashes or checksums are oracles.
    for i in 10000 {
        let id: u64 = if corrupt && i == 0 { 0 } else { (9999 - i) as u64 };
        assert(gs_integrity_ownership::visit(broker,external,state,id,meter,context,gs_work::uninterrupted) == 0);
    }
    let status = gs_integrity_ownership::finish(broker,external,state,meter,context,gs_work::uninterrupted);
    assert(external.run.active && external.sorter.entries[state.sorted.index].run_count > 0);
    assert(gs_integrity_ownership::close(broker,external,state) == 0 && state.input.runtime == 0 && state.sorted.runtime == 0);
    return status;
}
fn main() {
    let arguments = args(); assert(arguments.len == 2);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,3701,0) == 0);
    var native_owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var error = gs_native::Error {}; assert(gs_native::init(error) == 0);
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
        var tracker = gs_native_budget::Tracker {};
        assert(gs_native_budget::attach(broker,tracker,native_owner).status == 0);
        var parent: u64 = 0; assert(gs_native_budget::open_directory(broker,tracker,arguments[1],parent).status == 0);
        var slab = gs_slab::Pool {}; assert(gs_slab::init(slab,broker,3702) == 0);
        var rows = gs_query_rows::Pool {}; var sorter = gs_query_sort::Cursor {}; var temporary_pool = gs_temporary::RunPool {};
        assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,broker,owner,3703) == 0);
        var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,broker,owner); assert(temporary_lease.status == 0);
        let run: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index]; var quota = gs_temporary::Quota {};
        assert(gs_temporary::init_quota(broker,owner,quota,3704,33554432) == 0); var io = gs_native::IOBudget {};
        let external = gs_integrity_ownership::External { slab: slab, tracker: tracker, run: run, quota: quota, rows: rows, sorter: sorter,
            io: io, owner: owner, runtime: 3705, invocation: 1, options: gs_query_sort::Options { memory_bytes: 4096, hard_row_bytes: 128, temp_parent: parent } };
        assert(pass(broker,external,false) == 0); assert(pass(broker,external,true) == gs_page::CORRUPT);
        var empty: u8[0] = []; var state = gs_integrity_ownership::State { bitmap: empty };
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        assert(gs_integrity_ownership::begin(broker,external,state,10000) == 0);
        for id in 4000 { assert(gs_integrity_ownership::visit(broker,external,state,id as u64,meter,context,gs_work::uninterrupted) == 0); }
        meter.remaining = 0;
        assert(gs_integrity_ownership::finish(broker,external,state,meter,context,gs_work::uninterrupted) == gs_work::LIMIT);
        assert(gs_integrity_ownership::close(broker,external,state) == 0);
        assert(gs_temporary::cleanup(broker,tracker,run,quota).status == 0 && quota.used == 0);
        assert(gs_temporary::release_run(temporary_pool,broker,temporary_lease.handle) == 0); assert(gs_temporary::close_quota(broker,owner,quota) == 0);
        assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,broker) == 0);
        assert(gs_native_budget::close(broker,tracker,parent).status == 0 && gs_native_budget::shutdown(broker,tracker).status == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,broker) == 0);
    assert(gs_memory::runtime_live(broker) == 0 && broker.pending == 0);
    assert(gs_memory::close(broker,owner) == 0 && gs_memory::close(broker,native_owner) == 0);
    print("integrity disk ownership sort, duplicate/orphan detection and interrupted cleanup scenarios passed");
}
