import .memory;
import .native;
namespace gs_native_budget;

// One tracker owns the entire native registry and all native cancellation
// tokens. Its active broker account is dedicated to this purpose: no other
// categories, operators, reservations or metadata allocations may share it.
// Host/Arrow context allocations are NOT registry bytes and need their own
// admissions. Native init is allocation-free; attach immediately afterwards,
// before any native constructor, and keep this account active through shutdown.
struct Tracker {
    owner: gs_memory::Handle = gs_memory::Handle {},
    active: bool = false, in_flight: bool = false,
    retained: u64 = 0, live: u64 = 0, admitted_peak: u64 = 0
}
struct Result {
    status: i32 = 0, native_status: i32 = 0,
    error: gs_native::Error = gs_native::Error {},
    secondary_status: i32 = 0, secondary_native_status: i32 = 0,
    secondary_error: gs_native::Error = gs_native::Error {},
    required: u64 = 0, available: u64 = 0
}
fn native_result(status: i32, error: gs_native::Error) -> Result {
    return Result { status: status, native_status: status, error: error };
}
fn primary(operation_status: i32, error: gs_native::Error, reconciliation: Result) -> Result {
    var result = native_result(operation_status,error);
    result.secondary_status = reconciliation.status;
    result.secondary_native_status = reconciliation.native_status;
    result.secondary_error = reconciliation.error;
    if operation_status == gs_native::OK { result.status = reconciliation.status; }
    return result;
}
fn valid_owner(b: const gs_memory::Broker&, t: const Tracker&) -> bool {
    let i = gs_memory::connection_index(b,t.owner);
    if !t.active || i < 0 { return false; }
    if t.retained > gs_memory::MAX_LIMIT || t.admitted_peak > gs_memory::MAX_LIMIT - t.retained { return false; }
    let charged = t.retained + t.admitted_peak;
    if t.live > charged || (!t.in_flight && t.admitted_peak != 0) { return false; }
    let a .= b.accounts[i];
    if a.pending_count != 0 || a.operator_count != 0 { return false; }
    if a.metadata_floor > gs_memory::MAX_LIMIT - charged { return false; }
    for category in gs_memory::CATEGORY_COUNT {
        let c .= a.counters[category];
        if c.pending != 0 || c.pending_live != 0 || c.grants != 0 || c.retained_grants != 0 { return false; }
        if category == gs_memory::METADATA {
            if c.retained != a.metadata_floor + t.retained + t.admitted_peak || c.live != t.live { return false; }
        } else if c.retained != 0 || c.live != 0 { return false; }
    }
    return true;
}
fn attach(b: gs_memory::Broker&, t: Tracker&, owner: gs_memory::Handle) -> Result {
    if t.active || t.in_flight || t.retained != 0 || t.live != 0 || t.admitted_peak != 0 {
        return Result { status: gs_memory::MISUSE };
    }
    let candidate = Tracker { owner: owner, active: true };
    if !valid_owner(b,candidate) { return Result { status: gs_memory::MISUSE }; }
    var stats = gs_native::MemoryStats {};
    var error = gs_native::Error {};
    var status = gs_native::memory_stats(stats,error);
    if status != gs_native::OK { return native_result(status,error); }
    if stats.retained_bytes != 0 || stats.live_bytes != 0 { return Result { status: gs_memory::MISUSE }; }
    status = gs_native::set_metadata_ceiling(0,error);
    if status != gs_native::OK { return native_result(status,error); }
    t = candidate;
    return Result {};
}

// Contract: after begin succeeds, invoke exactly the planned native operation
// ONCE, then call finish even on native failure. Never retry an open/create:
// failed OS opens may already have grown and retained the native registry.
// Admit the incremental physical peak while old storage remains charged, with
// live=0 because only post-operation stats can determine actual live bytes.
// Commit BEFORE entering native code; reconciliation needs no new reservation.
fn begin(b: gs_memory::Broker&, t: Tracker&, resources: u64, tokens: u64) -> Result {
    if t.in_flight || !valid_owner(b,t) { return Result { status: gs_memory::MISUSE }; }
    var stats = gs_native::MemoryStats {};
    var error = gs_native::Error {};
    var status = gs_native::memory_stats(stats,error);
    if status != gs_native::OK { return native_result(status,error); }
    if stats.retained_bytes != t.retained || stats.live_bytes != t.live {
        return Result { status: gs_memory::MISUSE };
    }
    var plan = gs_native::MemoryPlan {};
    status = gs_native::memory_plan(resources,tokens,plan,error);
    if status != gs_native::OK { return native_result(status,error); }
    if plan.retained_bytes != t.retained { return Result { status: gs_memory::MISUSE }; }
    if plan.incremental_peak_bytes > gs_memory::MAX_LIMIT ||
        t.retained > gs_memory::MAX_LIMIT - plan.incremental_peak_bytes {
        return Result { status: gs_memory::LIMIT, required: plan.incremental_peak_bytes };
    }
    var reservation = gs_memory::Handle {};
    if plan.incremental_peak_bytes != 0 {
        let admitted = gs_memory::reserve(b,t.owner,gs_memory::METADATA,plan.incremental_peak_bytes,0);
        if admitted.status != gs_memory::OK {
            return Result { status: admitted.status, required: admitted.required, available: admitted.available };
        }
        reservation = admitted.handle;
    }
    if reservation.broker != 0 {
        let committed = gs_memory::commit(b,reservation);
        if committed != gs_memory::OK {
            return Result { status: committed, secondary_status: gs_memory::release_reservation(b,reservation) };
        }
    }
    t.admitted_peak = plan.incremental_peak_bytes;
    t.in_flight = true;
    status = gs_native::set_metadata_ceiling(t.retained + t.admitted_peak,error);
    if status != gs_native::OK {
        let adjusted = reconcile_to(b,t,t.retained,t.live);
        if adjusted.status == 0 { t.in_flight = false; }
        return primary(status,error,adjusted);
    }
    return Result {};
}

// Cleanup admits nothing, including no zero-byte bookkeeping reservation.
// The caller must invoke a nonallocating resource close/token destroy/shutdown
// exactly once, then finish (or finish_shutdown for native shutdown).
fn begin_cleanup(b: gs_memory::Broker&, t: Tracker&) -> Result {
    if t.in_flight || !valid_owner(b,t) { return Result { status: gs_memory::MISUSE }; }
    t.in_flight = true;
    return Result {};
}
fn reconcile_to(b: gs_memory::Broker&, t: Tracker&, retained: u64, live: u64) -> Result {
    if !t.in_flight || !valid_owner(b,t) { return Result { status: gs_memory::MISUSE }; }
    let charged = t.retained + t.admitted_peak;
    if retained > charged || live > retained { return Result { status: gs_memory::MISUSE }; }
    var status: i32 = 0;
    if live < t.live { status = gs_memory::release_live(b,t.owner,gs_memory::METADATA,t.live - live); }
    else if live > t.live { status = gs_memory::reuse_live(b,t.owner,gs_memory::METADATA,live - t.live); }
    if status != gs_memory::OK { return Result { status: status }; }
    t.live = live;
    status = gs_memory::discard_retained(b,t.owner,gs_memory::METADATA,charged - retained);
    if status != gs_memory::OK { return Result { status: status }; }
    t.retained = retained; t.admitted_peak = 0;
    return Result {};
}
fn reconcile(b: gs_memory::Broker&, t: Tracker&) -> Result {
    if !t.in_flight || !valid_owner(b,t) { return Result { status: gs_memory::MISUSE }; }
    var stats = gs_native::MemoryStats {};
    var error = gs_native::Error {};
    var status = gs_native::memory_stats(stats,error);
    if status != gs_native::OK { return native_result(status,error); }
    let adjusted = reconcile_to(b,t,stats.retained_bytes,stats.live_bytes);
    if adjusted.status != 0 { return adjusted; }
    status = gs_native::set_metadata_ceiling(t.retained,error);
    if status != gs_native::OK { return native_result(status,error); }
    t.in_flight = false;
    return Result {};
}
// A secondary failure leaves the tracker in flight and conservatively charged.
// Once its cause is resolved, retry reconcile, NEVER the native operation.
// Only a recorded successful native shutdown permits finish_shutdown's zero.
fn finish(b: gs_memory::Broker&, t: Tracker&, operation_status: i32, error: gs_native::Error) -> Result {
    return primary(operation_status,error,reconcile(b,t));
}
// Successful shutdown invalidates native stats by clearing the native owner.
// Its documented postcondition is zero registry/token storage. Failed shutdown
// leaves the native owner initialized and must use authoritative stats instead.
fn finish_shutdown(b: gs_memory::Broker&, t: Tracker&, operation_status: i32, error: gs_native::Error) -> Result {
    if operation_status != gs_native::OK { return finish(b,t,operation_status,error); }
    let adjusted = reconcile_to(b,t,0,0);
    if adjusted.status != 0 { return primary(operation_status,error,adjusted); }
    t.in_flight = false; t.active = false;
    return primary(operation_status,error,Result {});
}

// Convenience wrappers enforce the single-invocation contract for every native
// allocating constructor. A nonzero returned handle remains caller-owned even
// when a secondary reconciliation error makes the overall result unsuccessful.
fn open_directory(b: gs_memory::Broker&, t: Tracker&, path: const u8[:], out: u64&) -> Result {
    out = 0;
    let admission = begin(b,t,1,0);
    if admission.status != 0 { return admission; }
    let opened = gs_native::open_directory(path);
    out = opened.handle;
    return finish(b,t,opened.status,opened.error);
}
fn open_existing(b: gs_memory::Broker&, t: Tracker&, directory: u64, name: const u8[:], writable: bool, out: u64&) -> Result {
    out = 0;
    let admission = begin(b,t,1,0);
    if admission.status != 0 { return admission; }
    let opened = gs_native::open_existing(directory,name,writable);
    out = opened.handle;
    return finish(b,t,opened.status,opened.error);
}
fn create_exclusive(b: gs_memory::Broker&, t: Tracker&, directory: u64, name: const u8[:], out: u64&) -> Result {
    out = 0;
    let admission = begin(b,t,1,0);
    if admission.status != 0 { return admission; }
    let opened = gs_native::create_exclusive(directory,name);
    out = opened.handle;
    return finish(b,t,opened.status,opened.error);
}
fn create_temp(b: gs_memory::Broker&, t: Tracker&, directory: u64, name: u8[:], length: i64&, out: u64&) -> Result {
    out = 0;
    let admission = begin(b,t,1,0);
    if admission.status != 0 { return admission; }
    let opened = gs_native::create_temp(directory,name,length);
    out = opened.handle;
    return finish(b,t,opened.status,opened.error);
}
fn cancel_create(b: gs_memory::Broker&, t: Tracker&, out: u64&) -> Result {
    out = 0;
    let admission = begin(b,t,0,1);
    if admission.status != 0 { return admission; }
    var error = gs_native::Error {};
    let status = gs_native::cancel_create(out,error);
    return finish(b,t,status,error);
}
fn close(b: gs_memory::Broker&, t: Tracker&, handle: u64&) -> Result {
    let admission = begin_cleanup(b,t);
    if admission.status != 0 { return admission; }
    var error = gs_native::Error {};
    let status = gs_native::close(handle,error);
    return finish(b,t,status,error);
}
fn cancel_destroy(b: gs_memory::Broker&, t: Tracker&, token: u64&) -> Result {
    let admission = begin_cleanup(b,t);
    if admission.status != 0 { return admission; }
    var error = gs_native::Error {};
    let status = gs_native::cancel_destroy(token,error);
    return finish(b,t,status,error);
}
fn shutdown(b: gs_memory::Broker&, t: Tracker&) -> Result {
    let admission = begin_cleanup(b,t);
    if admission.status != 0 { return admission; }
    var error = gs_native::Error {};
    let status = gs_native::shutdown(error);
    return finish_shutdown(b,t,status,error);
}
