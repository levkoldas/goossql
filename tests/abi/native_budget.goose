import os;
import goossql from "../../src";
import goossql.native_budget;

fn check(b: gs_memory::Broker&, t: gs_native_budget::Tracker&) -> gs_native::MemoryStats {
    assert(t.active && !t.in_flight && t.admitted_peak == 0);
    assert(gs_native_budget::valid_owner(b,t));
    var stats = gs_native::MemoryStats {};
    var error = gs_native::Error {};
    assert(gs_native::memory_stats(stats,error) == gs_native::OK);
    assert(stats.retained_bytes == t.retained && stats.live_bytes == t.live);
    assert(stats.ceiling_bytes == t.retained);
    assert(b.pending == 0 && b.grants == 0);
    assert(b.retained == gs_memory::ROOT_CHARGE + b.accounts[t.owner.index].metadata_floor + t.retained);
    return stats;
}
fn limits(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, metadata: u64, total: u64) {
    assert(gs_memory::set_limits(b,t.owner,gs_memory::Limits { metadata: metadata, total: total }) == gs_memory::OK);
}
fn caps(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, additional: u64) {
    let owner_bytes = b.accounts[t.owner.index].metadata_floor + t.retained + additional;
    limits(b,t,owner_bytes,owner_bytes);
    assert(gs_memory::set_runtime_limit(b,gs_memory::ROOT_CHARGE + owner_bytes) == gs_memory::OK);
}
fn plan(resources: u64, tokens: u64) -> gs_native::MemoryPlan {
    var planned = gs_native::MemoryPlan {};
    var error = gs_native::Error {};
    assert(gs_native::memory_plan(resources,tokens,planned,error) == gs_native::OK);
    return planned;
}
fn reconciliation_diagnostics(missing_path: const u8[:]) {
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,7002,0) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var t = gs_native_budget::Tracker {};
    var error = gs_native::Error {};
    assert(gs_native::init(error) == 0);
    assert(gs_native_budget::attach(b,t,owner).status == 0);
    assert(gs_native_budget::begin(b,t,1,0).status == 0);
    let opened = gs_native::open_directory(missing_path);
    assert(opened.status == gs_native::NOT_FOUND && opened.handle == 0);
    // Deliberately invalidate the native owner between operation and finish.
    // This is a real secondary stats failure, not substituted/fabricated stats.
    var shutdown_error = gs_native::Error {};
    let shutdown_status = gs_native::shutdown(shutdown_error);
    assert(shutdown_status == 0);
    let failed = gs_native_budget::finish(b,t,opened.status,opened.error);
    assert(failed.status == gs_native::NOT_FOUND && failed.native_status == gs_native::NOT_FOUND);
    assert(failed.error.code == opened.error.code && failed.error.platform_code == opened.error.platform_code);
    assert(failed.error.cleanup_platform_code == opened.error.cleanup_platform_code);
    assert(failed.secondary_status == gs_native::INVALID && failed.secondary_native_status == gs_native::INVALID);
    assert(failed.secondary_error.code == gs_native::INVALID);
    assert(t.in_flight && t.admitted_peak != 0);
    assert(gs_native_budget::valid_owner(b,t));
    assert(b.retained == gs_memory::ROOT_CHARGE + b.accounts[owner.index].metadata_floor + t.admitted_peak);
    // Account the recorded successful shutdown through its explicit zero path;
    // neither the failed open nor shutdown is invoked a second time.
    assert(gs_native_budget::finish_shutdown(b,t,shutdown_status,shutdown_error).status == 0);
    assert(!t.active && !t.in_flight && t.retained == 0 && t.admitted_peak == 0);
    assert(b.accounts[owner.index].counters[gs_memory::METADATA].retained == b.accounts[owner.index].metadata_floor);
    assert(gs_memory::close(b,owner) == 0);
}

fn main() {
    // Parent supplies a fresh real directory and a nonexistent path below it.
    let arguments = args();
    assert(arguments.len == 3);
    var b = gs_memory::Broker {};
    assert(gs_memory::init(b,7001,0) == gs_memory::OK);
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var t = gs_native_budget::Tracker {};
    let uninitialized = gs_native_budget::attach(b,t,owner);
    assert(uninitialized.status == gs_native::INVALID && uninitialized.error.code == gs_native::INVALID);
    assert(!t.active);
    var error = gs_native::Error {};
    assert(gs_native::init(error) == gs_native::OK);
    assert(gs_native::init(error) == gs_native::BUSY);
    assert(gs_native_budget::attach(b,t,owner).status == 0);
    assert(gs_native_budget::attach(b,t,owner).status == gs_memory::MISUSE);
    assert(check(b,t).retained_bytes == 0);

    // The first reservation must budget BOTH its broker bookkeeping and the
    // actual native registry. One byte below cannot even grow bookkeeping.
    let first = plan(1,0);
    assert(first.retained_bytes == 0 && first.incremental_peak_bytes > 0);
    let initial_floor = b.accounts[owner.index].metadata_floor;
    let first_cap = initial_floor + gs_memory::RESERVATION_CHARGE + first.incremental_peak_bytes;
    limits(b,t,first_cap - 1,first_cap - 1);
    assert(gs_memory::set_runtime_limit(b,gs_memory::ROOT_CHARGE + first_cap - 1) == 0);
    var handle: u64 = 0;
    let denied = gs_native_budget::open_directory(b,t,arguments[1],handle);
    assert(denied.status == gs_memory::LIMIT && denied.required > denied.available && handle == 0);
    assert(b.reservations.len == 0 && b.accounts[owner.index].metadata_floor == initial_floor);
    assert(check(b,t).resource_capacity == 0);
    limits(b,t,first_cap,first_cap);
    assert(gs_memory::set_runtime_limit(b,gs_memory::ROOT_CHARGE + first_cap) == 0);

    // An OS failure AFTER successful registry growth returns no handle, yet
    // retained registry bytes remain owned and the original diagnostic wins.
    let missing = gs_native_budget::open_directory(b,t,arguments[2],handle);
    assert(missing.status == gs_native::NOT_FOUND && missing.native_status == gs_native::NOT_FOUND);
    assert(missing.error.code == gs_native::NOT_FOUND && missing.error.platform_code != 0);
    assert(missing.secondary_status == 0 && handle == 0);
    let grown = check(b,t);
    assert(grown.retained_bytes == first.retained_after_bytes && grown.live_bytes == 0);
    assert(grown.resource_capacity == first.resource_capacity_after);
    assert(grown.peak_bytes == first.incremental_peak_bytes);
    assert(b.accounts[owner.index].metadata_floor == initial_floor + gs_memory::RESERVATION_CHARGE);
    assert(b.reservations.len == 1);
    let floor = b.accounts[owner.index].metadata_floor;

    // All initial slots reuse already charged capacity, without even a
    // zero-byte broker reservation. Exact occupied caps permit those opens.
    caps(b,t,0);
    var directories: u64[64] = [0;64];
    assert(grown.resource_capacity < directories.len as u64);
    for i in grown.resource_capacity as i64 {
        assert(gs_native_budget::open_directory(b,t,arguments[1],directories[i]).status == 0);
        assert(check(b,t).live_resources == i as u64 + 1);
    }
    assert(b.reservations.len == 1 && b.accounts[owner.index].metadata_floor == floor);
    let before_growth = check(b,t);
    let growth = plan(1,0);
    assert(growth.incremental_peak_bytes > growth.retained_after_bytes - growth.retained_bytes);
    assert(growth.resource_capacity_after > before_growth.resource_capacity);
    let full_owner_peak = floor + t.retained + growth.incremental_peak_bytes;

    // Independently exercise metadata, per-owner total and runtime peak caps.
    assert(gs_memory::set_runtime_limit(b,0) == 0);
    limits(b,t,full_owner_peak - 1,full_owner_peak);
    assert(gs_native_budget::open_directory(b,t,arguments[1],handle).status == gs_memory::LIMIT && handle == 0);
    assert(check(b,t).resource_capacity == before_growth.resource_capacity);
    limits(b,t,full_owner_peak,full_owner_peak - 1);
    assert(gs_native_budget::open_directory(b,t,arguments[1],handle).status == gs_memory::LIMIT && handle == 0);
    assert(check(b,t).resource_capacity == before_growth.resource_capacity);
    limits(b,t,full_owner_peak,full_owner_peak);
    assert(gs_memory::set_runtime_limit(b,gs_memory::ROOT_CHARGE + full_owner_peak - 1) == 0);
    assert(gs_native_budget::open_directory(b,t,arguments[1],handle).status == gs_memory::LIMIT && handle == 0);
    assert(check(b,t).resource_capacity == before_growth.resource_capacity);
    assert(gs_memory::set_runtime_limit(b,gs_memory::ROOT_CHARGE + full_owner_peak) == 0);

    // Explicit begin/finish is the parent API's extension contract. Inspect the
    // old+new physical peak BEFORE the one real native invocation.
    assert(gs_native_budget::begin(b,t,1,0).status == 0);
    assert(t.in_flight && t.admitted_peak == growth.incremental_peak_bytes);
    assert(b.retained == gs_memory::ROOT_CHARGE + full_owner_peak && b.pending == 0);
    var admitted_stats = gs_native::MemoryStats {};
    assert(gs_native::memory_stats(admitted_stats,error) == 0);
    assert(admitted_stats.retained_bytes == before_growth.retained_bytes);
    assert(admitted_stats.ceiling_bytes == before_growth.retained_bytes + growth.incremental_peak_bytes);
    assert(gs_native_budget::begin(b,t,1,0).status == gs_memory::MISUSE);
    let opened = gs_native::open_directory(arguments[1]);
    directories[before_growth.resource_capacity as i64] = opened.handle;
    assert(gs_native_budget::finish(b,t,opened.status,opened.error).status == 0);
    let after_growth = check(b,t);
    assert(after_growth.retained_bytes == growth.retained_after_bytes);
    assert(after_growth.live_resources == before_growth.live_resources + 1);
    assert(after_growth.peak_bytes == before_growth.retained_bytes + growth.incremental_peak_bytes);
    assert(b.peak == gs_memory::ROOT_CHARGE + full_owner_peak);

    // Native BUSY shutdown keeps all charges and leaves the tracker usable.
    let busy = gs_native_budget::shutdown(b,t);
    assert(busy.status == gs_native::BUSY && busy.error.code == gs_native::BUSY && busy.secondary_status == 0);
    assert(check(b,t).retained_bytes == after_growth.retained_bytes);
    var owner_copy = owner;
    assert(gs_memory::close(b,owner_copy) == gs_memory::BUSY);

    // Real token malloc has an independent exact incremental native admission.
    let token_plan = plan(0,1);
    assert(token_plan.incremental_peak_bytes == gs_native::cancel_token_required());
    caps(b,t,token_plan.incremental_peak_bytes - 1);
    var token: u64 = 0;
    assert(gs_native_budget::cancel_create(b,t,token).status == gs_memory::LIMIT && token == 0);
    assert(check(b,t).live_tokens == 0);
    caps(b,t,token_plan.incremental_peak_bytes);
    assert(gs_native_budget::cancel_create(b,t,token).status == 0 && token != 0);
    let with_token = check(b,t);
    assert(with_token.retained_bytes == after_growth.retained_bytes + token_plan.incremental_peak_bytes);
    assert(with_token.live_bytes == after_growth.live_bytes + token_plan.incremental_peak_bytes);
    var generation: u64 = 0;
    var requested: u32 = 0;
    assert(gs_native::cancel_generation(token,generation,error) == 0 && generation == 1);
    assert(gs_native::cancel_poll(token,requested,error) == 0 && requested == 0);
    gs_native::cancel_request(token,generation);
    assert(gs_native::cancel_poll(token,requested,error) == 0 && requested == 1);
    assert(gs_native::cancel_reset(token,generation,error) == 0 && generation == 2);
    gs_native::cancel_request(token,1);
    assert(gs_native::cancel_poll(token,requested,error) == 0 && requested == 0);
    caps(b,t,0);
    let cleanup_peak = b.peak;
    let cleanup_records = b.reservations.len;
    assert(gs_native_budget::cancel_destroy(b,t,token).status == 0 && token == 0);
    assert(check(b,t).live_tokens == 0 && t.retained == after_growth.retained_bytes);
    assert(b.peak == cleanup_peak && b.reservations.len == cleanup_records);

    // Exercise every remaining real constructor through the bridge.
    caps(b,t,0);
    var name: u8[41] = [0;41];
    var length: i64 = 0;
    var temporary: u64 = 0;
    assert(gs_native_budget::create_temp(b,t,directories[0],name,length,temporary).status == 0 && length == 41);
    var reopened: u64 = 0;
    assert(gs_native_budget::open_existing(b,t,directories[0],name,false,reopened).status == 0);
    var duplicate: u64 = 0;
    let exists = gs_native_budget::create_exclusive(b,t,directories[0],name,duplicate);
    assert(exists.status == gs_native::EXISTS && exists.error.code == gs_native::EXISTS && duplicate == 0);
    assert(exists.secondary_status == 0);
    assert(gs_native_budget::close(b,t,reopened).status == 0 && reopened == 0);
    assert(gs_native_budget::close(b,t,temporary).status == 0 && temporary == 0);
    assert(gs_native::unlink(directories[0],name,error) == 0);
    assert(gs_native_budget::create_exclusive(b,t,directories[0],name,temporary).status == 0);
    assert(gs_native_budget::close(b,t,temporary).status == 0);
    assert(gs_native::unlink(directories[0],name,error) == 0);
    assert(check(b,t).live_resources == after_growth.live_resources);

    // Failure diagnostics are never overwritten by a successful reconciliation.
    var invalid_handle: u64 = 0;
    let bad_close = gs_native_budget::close(b,t,invalid_handle);
    assert(bad_close.status == gs_native::INVALID && bad_close.error.code == gs_native::INVALID);
    assert(bad_close.secondary_status == 0);
    assert(check(b,t).live_bytes == after_growth.live_bytes);

    // Warm registry/token/bookkeeping storage reaches a plateau under actual
    // repeated native allocations. Cleanup runs at a completely full cap.
    caps(b,t,token_plan.incremental_peak_bytes);
    let plateau_retained = b.retained;
    let plateau_peak = b.peak;
    let native_plateau_peak = check(b,t).peak_bytes;
    for i in 1000 {
        assert(gs_native_budget::cancel_create(b,t,token).status == 0);
        assert(gs_native_budget::cancel_destroy(b,t,token).status == 0);
        assert(gs_native_budget::open_directory(b,t,arguments[1],handle).status == 0);
        assert(gs_native_budget::close(b,t,handle).status == 0);
    }
    assert(b.retained == plateau_retained && b.peak == plateau_peak && b.reservations.len == cleanup_records);
    assert(b.accounts[owner.index].metadata_floor == floor);
    assert(check(b,t).peak_bytes == native_plateau_peak);
    caps(b,t,0);
    for i in after_growth.live_resources as i64 {
        assert(gs_native_budget::close(b,t,directories[i]).status == 0 && directories[i] == 0);
    }
    let empty = check(b,t);
    assert(empty.live_resources == 0 && empty.live_bytes == 0 && empty.retained_bytes != 0);
    assert(b.peak == plateau_peak && b.reservations.len == cleanup_records);

    // Dedicated owner violations are rejected before native allocation.
    var other = gs_memory::open(b,gs_memory::Limits {}).handle;
    assert(other.broker == 0); // exact runtime cap cannot admit another account
    assert(gs_memory::set_runtime_limit(b,0) == 0);
    other = gs_memory::open(b,gs_memory::Limits {}).handle;
    assert(other.broker != 0);
    var closed = other;
    assert(gs_memory::close(b,other) == 0);
    var unattached = gs_native_budget::Tracker {};
    assert(gs_native_budget::attach(b,unattached,closed).status == gs_memory::MISUSE);
    var wrong = t;
    wrong.owner = closed;
    assert(gs_native_budget::begin(b,wrong,1,0).status == gs_memory::MISUSE);

    // Shutdown success uses its explicit zero postcondition, not invalid stats.
    let before_shutdown_records = b.reservations.len;
    let finished = gs_native_budget::shutdown(b,t);
    assert(finished.status == 0 && finished.secondary_status == 0);
    assert(!t.active && !t.in_flight && t.retained == 0 && t.live == 0 && t.admitted_peak == 0);
    assert(b.accounts[owner.index].counters[gs_memory::METADATA].retained == floor);
    assert(b.accounts[owner.index].metadata_floor == floor && b.reservations.len == before_shutdown_records);
    var after_shutdown = gs_native::MemoryStats {};
    assert(gs_native::memory_stats(after_shutdown,error) == gs_native::INVALID);
    assert(gs_native_budget::begin(b,t,1,0).status == gs_memory::MISUSE);
    assert(gs_memory::close(b,owner) == 0);
    assert(gs_native_budget::attach(b,unattached,closed).status == gs_memory::MISUSE);
    reconciliation_diagnostics(arguments[2]);
    print("real native registry/token bridge: exact peaks, failures, cleanup and plateau passed");
}
