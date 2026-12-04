import .arrow_native;
import .host;
namespace gs_engine_c_exports;

// The sole native context outlives connections/statements. Foreign release only
// touches platform/arrow.c atomics; owner entry reconciles the broker afterwards.
struct State { context: u64 = 0, charged: u64 = 0, live: u64 = 0 }
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, required: u64 = 0, available: u64 = 0,
    error: gs_native::Error = gs_native::Error {},
    native: gs_native_budget::Result = gs_native_budget::Result {}
}
var state = State {};
fn reconcile_to(b: gs_memory::Broker&, retained: u64) -> i32 {
    if retained > state.charged || retained > state.live { return gs_memory::MISUSE; }
    let owner = gs_memory::export_handle(b);
    var status = gs_memory::release_live(b,owner,gs_memory::EXPORT,state.live - retained);
    if status != 0 { return status; }
    state.live = retained;
    status = gs_memory::discard_retained(b,owner,gs_memory::EXPORT,state.charged - retained);
    if status != 0 { return status; }
    state.charged = retained; return 0;
}
fn reconcile(b: gs_memory::Broker&) -> Result {
    if state.context == 0 {
        return Result { status: if state.charged == 0 { 0 } else { reconcile_to(b,0) } };
    }
    var stats = gs_arrow_native::Stats {}; var error = gs_native::Error {};
    let status = gs_arrow_native::stats(state.context,stats,error);
    if status != 0 { return Result { status: status, error: error }; }
    return Result { status: reconcile_to(b,stats.retained_bytes) };
}
fn admit(b: gs_memory::Broker&, bytes: u64) -> Result {
    var reservation = gs_memory::reserve_export(b,bytes,bytes);
    if reservation.status != 0 { return Result { status: reservation.status, required: reservation.required, available: reservation.available }; }
    let status = gs_memory::commit(b,reservation.handle);
    if status != 0 { return Result { status: status, cleanup_status: gs_memory::release_reservation(b,reservation.handle) }; }
    state.charged += bytes; state.live += bytes; return Result {};
}
fn ceiling(b: const gs_memory::Broker&) -> u64 {
    // Conservative while a release races: no new foreign allocation can occur.
    return state.charged + gs_memory::runtime_available(b);
}
fn native_cap(b: const gs_memory::Broker&) -> u64 {
    return b.export_limit;
}
fn ensure(b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&) -> Result {
    let synced = reconcile(b); if synced.status != 0 { return synced; }
    if state.context != 0 { return Result {}; }
    let admission = gs_native_budget::begin(b,tracker,1,0);
    if admission.status != 0 { return Result { status: gs_host::status_of(admission,0), native: admission }; }
    let required = gs_arrow_native::context_required();
    let reserved = admit(b,required);
    if reserved.status != 0 {
        let finished = gs_native_budget::finish(b,tracker,0,gs_native::Error {});
        var result = reserved; result.native = finished;
        if result.cleanup_status == 0 { result.cleanup_status = gs_host::status_of(finished,0); }
        return result;
    }
    var error = gs_native::Error {};
    let created = gs_arrow_native::create(native_cap(b),required,ceiling(b),state.context,error);
    let finished = gs_native_budget::finish(b,tracker,created,error);
    var result = Result { status: gs_host::status_of(finished,created), error: error, native: finished, required: required };
    if state.context == 0 { result.cleanup_status = reconcile_to(b,0); }
    return result;
}
fn publish(b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&, batch: const gs_arrow_native::Batch&,
    schema: gs_arrow_native::Schema&, array: gs_arrow_native::Array&) -> Result {
    if schema.release != 0 || array.release != 0 { return Result { status: gs_memory::MISUSE }; }
    let ready = ensure(b,tracker); if ready.status != 0 { return ready; }
    var required = gs_arrow_native::Capacity {}; var error = gs_native::Error {};
    var status = gs_arrow_native::required(batch,required,error);
    if status != 0 { return Result { status: status, error: error }; }
    let admitted = admit(b,required.total_bytes); if admitted.status != 0 { return admitted; }
    status = gs_arrow_native::set_cap(state.context,native_cap(b),error);
    if status == 0 {
        status = gs_arrow_native::export_reserved(state.context,batch,required.total_bytes,ceiling(b),schema,array,error);
    }
    let synced = reconcile(b);
    var native = synced.native;
    if status != 0 {
        native = gs_native_budget::Result { status: status, native_status: error.code, error: error,
            secondary_status: synced.status,
            secondary_native_status: if synced.native.native_status != 0 { synced.native.native_status } else { synced.error.code },
            secondary_error: if synced.error.code != 0 || synced.error.platform_code != 0 ||
                synced.error.cleanup_platform_code != 0 { synced.error } else { synced.native.error } };
    } else if synced.status != 0 {
        native.status = synced.status;
        if native.native_status == 0 { native.native_status = synced.error.code; }
        if synced.error.code != 0 || synced.error.platform_code != 0 || synced.error.cleanup_platform_code != 0 {
            native.error = synced.error;
        }
    }
    return Result { status: if status != 0 { status } else { synced.status },
        cleanup_status: if status != 0 { synced.status } else { synced.cleanup_status },
        required: required.total_bytes, error: if status != 0 { error } else { synced.error }, native: native };
}
fn stats(b: gs_memory::Broker&, out: gs_arrow_native::Stats&) -> Result {
    let synced = reconcile(b); if synced.status != 0 { return synced; }
    if state.context == 0 { out = gs_arrow_native::Stats { cap_bytes: b.export_limit }; return Result {}; }
    var error = gs_native::Error {};
    let status = gs_arrow_native::stats(state.context,out,error);
    return Result { status: status, error: error };
}
fn set_limit(b: gs_memory::Broker&, limit: u64) -> Result {
    let synced = reconcile(b); if synced.status != 0 { return synced; }
    if limit > gs_memory::MAX_LIMIT || limit < gs_memory::total(b.exports) { return Result { status: gs_memory::LIMIT, required: gs_memory::total(b.exports) }; }
    if state.context != 0 {
        var error = gs_native::Error {};
        let status = gs_arrow_native::set_cap(state.context,limit,error);
        if status != 0 { return Result { status: status, error: error }; }
    }
    return Result { status: gs_memory::set_export_limit(b,limit) };
}
// Invoke after runtime.count == 0, before the runtime's live-charge preflight.
// Native destroy acquires the final node release, including detached children.
fn shutdown(b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&) -> Result {
    let synced = reconcile(b); if synced.status != 0 { return synced; }
    if state.context == 0 { return Result {}; }
    let admitted = gs_native_budget::begin_cleanup(b,tracker);
    if admitted.status != 0 { return Result { status: gs_host::status_of(admitted,0), native: admitted }; }
    var error = gs_native::Error {};
    let destroyed = gs_arrow_native::destroy(state.context,error);
    let finished = gs_native_budget::finish(b,tracker,destroyed,error);
    var result = Result { status: gs_host::status_of(finished,destroyed), error: error, native: finished };
    if state.context == 0 {
        result.cleanup_status = reconcile_to(b,0);
        if result.status == 0 { result.status = result.cleanup_status; }
    }
    return result;
}
