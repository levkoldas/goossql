import goossql from "../../src";
import goossql.host;
import goossql.host_pool;

extern fn definition(which: u32, null_policy: u32, out: gs_host_native::Definition&) = "gs_host_fixture_definition";
extern fn overwrite_metadata() = "gs_host_fixture_overwrite_metadata";
extern fn mode(provider: u32, value: u32, rows: u64) = "gs_host_fixture_mode";
extern fn raw_counts(provider: u32, calls: u64&, begins: u64&, nexts: u64&, ends: u64&, reason: u64&) = "gs_host_fixture_counts";
extern fn guarded_export() -> i32 = "gs_host_fixture_guarded_export";
extern fn cancel_after_publish(token: u64, generation: u64) = "gs_host_fixture_cancel_after_publish";
var ordinary_entries: u64 = 0;
export fn goose_sql_host_fixture_ordinary() -> i32 { ordinary_entries += 1; return 0; }
struct Counts { calls: u64 = 0, begins: u64 = 0, nexts: u64 = 0, ends: u64 = 0, reason: u64 = 0 }
fn counts(provider: u32) -> Counts {
    var result = Counts {};
    raw_counts(provider,result.calls,result.begins,result.nexts,result.ends,result.reason);
    return result;
}
struct Poll { token: u64 = 0 }
fn poll(context: Poll&) -> i32 {
    if context.token == 0 { return 0; }
    var requested: u32 = 0; var error = gs_native::Error {};
    let status = gs_native::cancel_poll(context.token,requested,error);
    if status != 0 { return gs_host::MISUSE; }
    return if requested != 0 { gs_host::CANCELLED } else { 0 };
}
fn scalar_cases(r: gs_host::Registry&, b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&, lease: gs_host::Lease) {
    var output_backing: u8[512] = [0;512];
    let output = gs_host::align_buffer(output_backing);
    var metadata_backing: u8[4096] = [0;4096];
    let metadata = gs_host::align_buffer(metadata_backing);
    var arguments: gs_value::Value[1] = [gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 } };1];
    var raw: gs_ffi::Value[1] = [gs_ffi::Value {};1];
    var signature: gs_value::Type[1] = [arguments[0].descriptor];
    var policy = gs_host_native::Policy {};
    var meter = gs_work::unlimited(); var context = Poll {};
    var d = gs_host_native::Definition {};
    definition(0,gs_host_native::STRICT,d);
    let before = counts(0);
    assert(gs_host::register(r,b,tracker,d,gs_host::Activity { executions: 1 }).status == gs_host::BUSY);
    assert(gs_host::register(r,b,tracker,d,gs_host::Activity { cursors: 1 }).status == gs_host::BUSY);
    d.metadata.null_policy = 2;
    assert(gs_host::register(r,b,tracker,d,gs_host::Activity {}).status == gs_host::MISUSE);
    d.metadata.null_policy = gs_host_native::STRICT;
    d.metadata.required_capabilities = 1;
    let registered = gs_host::register(r,b,tracker,d,gs_host::Activity {});
    assert(registered.status == 0 && registered.id.object != 0);
    let strict = registered.id;
    overwrite_metadata();
    let described = gs_host::describe(r,b,strict,metadata,lease);
    assert(described.status == 0 && described.metadata.null_policy == gs_host_native::STRICT);
    assert(gs_ffi::recover(described.metadata.name,metadata).bytes == "echo");
    assert(gs_host::argument(described.metadata,metadata,0).descriptor.tag == gs_value::TEXT);
    assert(gs_host::lookup(r,b,gs_host_native::SCALAR,"echo",signature).id.object == strict.object);
    assert(counts(0).calls == before.calls);
    assert(gs_host::invoke(r,b,strict,arguments,raw,output,lease,policy,meter,context,poll).status == 1008);
    policy.allowed_capabilities = 1;
    let skipped = gs_host::invoke(r,b,strict,arguments,raw,output,lease,policy,meter,context,poll);
    assert(skipped.status == 0 && skipped.value.is_null && skipped.value.descriptor.tag == gs_value::TEXT);
    assert(counts(0).calls == before.calls);
    arguments[0].descriptor = gs_value::Type {};
    assert(gs_host::invoke(r,b,strict,arguments,raw,output,lease,policy,meter,context,poll).status == gs_host::TYPE);
    arguments[0].descriptor = signature[0];
    assert(gs_host::invoke(r,b,strict,arguments,raw[..0],output,lease,policy,meter,context,poll).status == gs_host::MISUSE);
    var extra_arguments: gs_value::Value[2] = [arguments[0];2];
    var extra_raw: gs_ffi::Value[2] = [gs_ffi::Value {};2];
    assert(gs_host::invoke(r,b,strict,extra_arguments,extra_raw,output,lease,policy,meter,context,poll).status == gs_host::TYPE);
    assert(counts(0).calls == before.calls);
    assert(gs_host::unregister(r,b,tracker,strict,gs_host::Activity { executions: 1 }).status == gs_host::BUSY);
    assert(gs_host::unregister(r,b,tracker,strict,gs_host::Activity {}).status == 0);
    assert(gs_host::invoke(r,b,strict,arguments,raw,output,lease,policy,meter,context,poll).status == gs_host::MISUSE);

    definition(0,gs_host_native::CALL_ON_NULL,d);
    // Real metadata admission denial, not an injected malloc failure. Native
    // allocation-fault cleanup is separately covered by tests/abi/host.c.
    let limits = b.accounts[r.owner.index].limits;
    var capped = limits;
    capped.metadata = b.accounts[r.owner.index].counters[gs_memory::METADATA].retained;
    var native_before = gs_native::MemoryStats {}; var native_error = gs_native::Error {};
    assert(gs_native::memory_stats(native_before,native_error) == 0);
    let retained_before = b.retained; let calls_before = counts(0).calls;
    assert(gs_memory::set_limits(b,r.owner,capped) == 0);
    let failed = gs_host::register(r,b,tracker,d,gs_host::Activity {});
    assert(failed.status == gs_host::LIMIT && failed.id.object == 0 && !tracker.in_flight && b.pending == 0);
    assert(b.retained == retained_before && counts(0).calls == calls_before);
    var native_after = gs_native::MemoryStats {};
    assert(gs_native::memory_stats(native_after,native_error) == 0);
    assert(native_after.retained_bytes == native_before.retained_bytes && native_after.live_resources == native_before.live_resources);
    assert(gs_memory::set_limits(b,r.owner,limits) == 0);
    let registered_call = gs_host::register(r,b,tracker,d,gs_host::Activity {});
    assert(registered_call.status == 0 && registered_call.id.object != strict.object);
    let call = registered_call.id;
    assert(gs_host::register(r,b,tracker,d,gs_host::Activity {}).status == gs_host::NAME);
    mode(0,0,0);
    let called = gs_host::invoke(r,b,call,arguments,raw,output,lease,policy,meter,context,poll);
    assert(called.status == 0 && !called.value.is_null && called.value.bytes == "temporary");
    assert(counts(0).calls == before.calls + 1);
    let short = gs_host::invoke(r,b,call,arguments,raw,output[..3],lease,policy,meter,context,poll);
    assert(short.status == gs_host::LIMIT && short.primary.required_bytes == 9 && counts(0).calls == before.calls + 2);
    mode(0,1,0);
    assert(gs_host::invoke(r,b,call,arguments,raw,output,lease,policy,meter,context,poll).value.is_null);
    mode(0,2,0);
    let errored = gs_host::invoke(r,b,call,arguments,raw,output,lease,policy,meter,context,poll);
    assert(errored.status == 1012 && errored.primary.code == 1012 && errored.primary.host_code == 1012);
    assert(errored.primary.subcode == 42 && errored.primary.object_id == 99 && errored.primary.message == "callback error");
    let tiny_error = gs_host::invoke(r,b,call,arguments,raw,output[..3],lease,policy,meter,context,poll);
    assert(tiny_error.status == gs_host::LIMIT && tiny_error.primary.host_code == 1012 && tiny_error.primary.required_bytes == 14);
    assert(tiny_error.primary.subcode == 42 && tiny_error.primary.object_id == 99 && tiny_error.primary.message.len == 0);
    mode(0,3,0);
    assert(gs_host::invoke(r,b,call,arguments,raw,output,lease,policy,meter,context,poll).status == gs_host::MISUSE);
    mode(0,4,0);
    assert(gs_host::invoke(r,b,call,arguments,raw,output,lease,policy,meter,context,poll).status == gs_host::MISUSE);
    mode(0,5,0);
    assert(gs_host::invoke(r,b,call,arguments,raw,output,lease,policy,meter,context,poll).status == gs_host::TYPE);
    mode(0,8,0);
    let empty = gs_host::invoke(r,b,call,arguments,raw,output,lease,policy,meter,context,poll);
    assert(empty.status == 0 && !empty.value.is_null && empty.value.bytes.len == 0);
    var no_lease = gs_host::Lease {};
    let no_admission_calls = counts(0).calls;
    assert(gs_host::invoke(r,b,call,arguments,raw,output,no_lease,policy,meter,context,poll).status == gs_host::MISUSE);
    assert(counts(0).calls == no_admission_calls);
    assert(gs_host::unregister(r,b,tracker,call,gs_host::Activity {}).status == 0);
    definition(2,0,d);
    let real = gs_host::register(r,b,tracker,d,gs_host::Activity {});
    assert(real.status == 0); mode(0,6,0);
    assert(gs_host::invoke(r,b,real.id,arguments,raw,output,lease,policy,meter,context,poll).status == 1005);
    assert(gs_host::unregister(r,b,tracker,real.id,gs_host::Activity {}).status == 0);
    definition(3,0,d);
    let blob = gs_host::register(r,b,tracker,d,gs_host::Activity {});
    assert(blob.status == 0); mode(0,9,0);
    let blob_value = gs_host::invoke(r,b,blob.id,arguments,raw,output,lease,policy,meter,context,poll);
    assert(blob_value.status == 0 && blob_value.value.descriptor.tag == gs_value::BLOB && blob_value.value.bytes == "temporary");
    assert(gs_host::unregister(r,b,tracker,blob.id,gs_host::Activity {}).status == 0);
}
fn provider_cases(r: gs_host::Registry&, b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&, lease: gs_host::Lease) {
    var backing: u8[262160] = [0;262160]; let buffer = gs_host::align_buffer(backing);
    var error_backing: u8[256] = [0;256]; let errors = gs_host::align_buffer(error_backing);
    var cleanup_backing: u8[256] = [0;256]; let cleanup = gs_host::align_buffer(cleanup_backing);
    var metadata_backing: u8[4096] = [0;4096]; let metadata = gs_host::align_buffer(metadata_backing);
    var raw: gs_ffi::Value[0] = []; var arguments: gs_value::Value[0] = [];
    var integers: i64[10240] = [0;10240]; var reals: f64[2048] = [0.0;2048];
    var spans: gs_batch::Span[4096] = [gs_batch::Span {};4096];
    var vectors: gs_batch::Vector[8] = [gs_batch::Vector {};8];
    var policy = gs_host_native::Policy { max_result_bytes: 262144 };
    var meter = gs_work::unlimited(); var context = Poll {};
    var d = gs_host_native::Definition {}; definition(1,gs_host_native::STRICT,d);
    assert(gs_host::register(r,b,tracker,d,gs_host::Activity {}).status == gs_host::MISUSE);
    d.metadata.null_policy = gs_host_native::CALL_ON_NULL;
    let registration = gs_host::register(r,b,tracker,d,gs_host::Activity {});
    assert(registration.status == 0); let provider = registration.id;
    overwrite_metadata();
    let described = gs_host::describe(r,b,provider,metadata,lease);
    assert(described.status == 0 && described.metadata.column_count == 8 && described.metadata.estimated_rows == 2048);
    let f = gs_host::field(described.metadata,metadata,4);
    assert(f.status == 0 && f.name == "e" && f.descriptor.tag == gs_value::TEXT && f.nullable);
    let original_epoch = r.epoch;
    var snapshot = gs_host::Snapshot {};
    mode(1,0,3);
    let before = counts(1);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    assert(gs_host::unregister(r,b,tracker,provider,gs_host::Activity {}).status == gs_host::BUSY);
    assert(gs_host::close(r,b,gs_host::Activity {}) == gs_host::BUSY);
    assert(r.epoch == original_epoch && snapshot.context.id != 0 && snapshot.active);
    var stale = snapshot;
    let batch = gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll);
    assert(batch.result.status == gs_host::ROW && batch.batch.rows == 3 && batch.batch.columns.len == 8);
    assert(gs_batch::value_at(batch.batch,0,1).value.integer == 1);
    assert(gs_batch::value_at(batch.batch,1,0).value.integer == -9223372036854775808);
    assert(gs_batch::value_at(batch.batch,2,0).value.real == 1.5);
    assert(gs_batch::value_at(batch.batch,3,0).value.integer == -12345);
    assert(gs_batch::value_at(batch.batch,4,0).value.bytes == "abc");
    assert(gs_batch::value_at(batch.batch,4,1).value.bytes.len == 0 && !gs_batch::value_at(batch.batch,4,1).value.is_null);
    assert(gs_batch::value_at(batch.batch,5,0).value.bytes[0] == 255);
    assert(gs_batch::value_at(batch.batch,6,0).value.integer == 719162);
    assert(gs_batch::value_at(batch.batch,7,0).value.integer == -1);
    for c in 8 { assert(gs_batch::value_at(batch.batch,c,2).value.is_null); }
    let done = gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll);
    assert(done.result.status == gs_host::DONE && snapshot.context.id == 0 && !snapshot.active);
    let stale_before = counts(1);
    assert(gs_host::snapshot_next(r,b,tracker,stale,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll).result.status == gs_host::MISUSE);
    assert(counts(1).nexts == stale_before.nexts && counts(1).ends == stale_before.ends);
    assert(counts(1).begins == before.begins + 1 && counts(1).ends == before.ends + 1 && counts(1).reason == gs_host_native::END_DONE);
    assert(gs_host::finish_snapshot(r,b,tracker,snapshot,gs_host_native::END_DONE,0,policy,cleanup,lease).status == 0);
    assert(counts(1).ends == before.ends + 1 && r.epoch == original_epoch);
    assert(gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll).result.status == gs_host::MISUSE);

    // 2048 is an actual accepted batch, not merely a target configuration.
    mode(1,0,2048);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    let large = gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll);
    assert(large.result.status == gs_host::ROW && large.batch.rows == 2048 && gs_batch::value_at(large.batch,4,2047).value.bytes == "abc");
    assert(gs_host::finish_snapshot(r,b,tracker,snapshot,gs_host_native::END_RESET,0,policy,cleanup,lease).status == 0);
    assert(counts(1).reason == gs_host_native::END_RESET);
    // Simultaneous private clones do not consume an arbitrary snapshot pool or
    // mutate the user registry epoch, and each retains its original owner.
    var second = gs_host::Snapshot {};
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,second,meter,context,poll).status == 0);
    assert(snapshot.context.id != second.context.id && r.epoch == original_epoch);
    assert(gs_host::finish_snapshot(r,b,tracker,snapshot,gs_host_native::END_RESET,0,policy,cleanup,lease).status == 0);
    assert(gs_host::finish_snapshot(r,b,tracker,second,gs_host_native::END_RESET,0,policy,cleanup,lease).status == 0);

    mode(1,1,3); let failed_begin_before = counts(1);
    let begin_error = gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll);
    assert(begin_error.status == 1012 && begin_error.primary.message == "callback error" && snapshot.context.id == 0);
    assert(counts(1).ends == failed_begin_before.ends);
    mode(1,7,3); let protocol_before = counts(1);
    let protocol = gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll);
    assert(protocol.status == gs_host::MISUSE && protocol.primary.host_code == 1012 && protocol.primary.message == "callback error");
    assert(protocol.secondary.code == 1012 && protocol.secondary.host_code == 1012 && protocol.secondary.subcode == 43 && protocol.secondary.object_id == 100 && protocol.secondary.message == "end error");
    assert(snapshot.context.id == 0 && counts(1).ends == protocol_before.ends + 1);
    let protocol_tiny = gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors[..14],cleanup,lease,policy,snapshot,meter,context,poll);
    assert(protocol_tiny.status == gs_host::MISUSE && protocol_tiny.primary.message == "callback error");
    assert(protocol_tiny.secondary.code == gs_host::LIMIT && protocol_tiny.secondary.host_code == 1012 &&
        protocol_tiny.secondary.required_bytes == 9 && protocol_tiny.secondary.message.len == 0 && snapshot.context.id == 0);
    mode(1,2,3);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    let both = gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll);
    assert(both.result.status == 1012 && both.result.primary.host_code == 1012 && both.result.primary.message == "callback error");
    assert(both.result.secondary.code == 1012 && both.result.secondary.host_code == 1012 && both.result.secondary.message == "end error" && snapshot.context.id == 0);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    let tiny_end = gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup[..1],lease,policy,meter,context,poll);
    assert(tiny_end.result.status == 1012 && tiny_end.result.primary.message == "callback error" &&
        tiny_end.result.secondary.code == gs_host::LIMIT && tiny_end.result.secondary.host_code == 1012 &&
        tiny_end.result.secondary.required_bytes == 9 && snapshot.context.id == 0);
    var malformed_modes: u32[4] = [4,5,6,8];
    for malformed in malformed_modes {
        mode(1,malformed,3);
        assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
        let malformed_before = counts(1);
        let failed = gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll);
        assert(failed.result.status != gs_host::ROW && failed.result.status != gs_host::DONE && snapshot.context.id == 0);
        assert(counts(1).ends == malformed_before.ends + 1 && counts(1).reason == gs_host_native::END_ERROR);
    }
    mode(1,9,3);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    assert(gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll).result.status == gs_host::DONE);
    mode(1,3,3);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    let end_error = gs_host::finish_snapshot(r,b,tracker,snapshot,gs_host_native::END_RESET,0,policy,cleanup,lease);
    assert(end_error.status == 1012 && end_error.secondary.message == "end error" && snapshot.context.id == 0);
    assert(gs_host::finish_snapshot(r,b,tracker,snapshot,gs_host_native::END_RESET,0,policy,cleanup,lease).status == 0);
    mode(1,0,3);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    let too_small_before = counts(1);
    let small = gs_host::snapshot_next(r,b,tracker,snapshot,2048,1,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll);
    assert(small.result.status == gs_host::LIMIT && small.result.required_bytes > 1 && snapshot.context.id == 0);
    assert(counts(1).nexts == too_small_before.nexts + 1 && counts(1).ends == too_small_before.ends + 1);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    meter = gs_work::Meter { remaining: 1 };
    let metered_before = counts(1);
    let metered = gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll);
    assert(metered.result.status == gs_host::LIMIT && snapshot.context.id == 0 &&
        counts(1).nexts == metered_before.nexts + 1 && counts(1).ends == metered_before.ends + 1);
    meter = gs_work::unlimited();

    // Actual native cancellation token, budgeted separately from host malloc.
    var token: u64 = 0; var error = gs_native::Error {}; var generation: u64 = 0;
    assert(gs_native_budget::cancel_create(b,tracker,token).status == 0);
    assert(gs_native::cancel_generation(token,generation,error) == 0);
    context.token = token;
    mode(1,3,3);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    let cancel_before = counts(1);
    gs_native::cancel_request(token,generation);
    let cancelled = gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll);
    assert(cancelled.result.status == gs_host::CANCELLED && cancelled.result.secondary.host_code == 1012 &&
        cancelled.result.secondary.message == "end error" && snapshot.context.id == 0);
    assert(counts(1).nexts == cancel_before.nexts && counts(1).ends == cancel_before.ends + 1 && counts(1).reason == gs_host_native::END_CANCEL);
    assert(gs_native::cancel_reset(token,generation,error) == 0); meter = gs_work::unlimited();
    mode(1,10,2048); cancel_after_publish(token,generation);
    assert(gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll).status == 0);
    let in_callback_before = counts(1);
    let in_callback = gs_host::snapshot_next(r,b,tracker,snapshot,2048,262144,buffer,vectors,integers,reals,spans,errors,cleanup,lease,policy,meter,context,poll);
    assert(in_callback.result.status == gs_host::CANCELLED && snapshot.context.id == 0 &&
        counts(1).nexts == in_callback_before.nexts + 1 && counts(1).ends == in_callback_before.ends + 1 &&
        counts(1).reason == gs_host_native::END_CANCEL);
    cancel_after_publish(0,0);
    assert(gs_native_budget::cancel_destroy(b,tracker,token).status == 0);
    context.token = 0; meter = gs_work::unlimited();

    // Runtime admission failure happens before allocation or host begin.
    let live_before = counts(1); let retained_before = b.retained;
    assert(gs_memory::set_runtime_limit(b,retained_before) == 0);
    let exhausted = gs_host::snapshot_begin(r,b,tracker,provider,arguments,raw,errors,cleanup,lease,policy,snapshot,meter,context,poll);
    assert(exhausted.status == gs_host::LIMIT && snapshot.context.id == 0 && counts(1).begins == live_before.begins);
    assert(b.retained == retained_before && b.pending == 0 && !tracker.in_flight);
    assert(gs_memory::set_runtime_limit(b,0) == 0);
    assert(gs_host::unregister(r,b,tracker,provider,gs_host::Activity {}).status == 0);
    assert(gs_host::describe(r,b,provider,metadata,lease).status == gs_host::MISUSE);
}
fn registry_cases(p: gs_host_pool::Pool&, a: gs_host_pool::Accounting&, b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&) {
    var left_owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var right_owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    let left_created = gs_host_pool::create_registry(p,a,b,left_owner,8201);
    let right_created = gs_host_pool::create_registry(p,a,b,right_owner,8202);
    assert(left_created.status == 0 && right_created.status == 0);
    var left_handle = left_created.handle; var right_handle = right_created.handle;
    let left_index = gs_host_pool::registry_index(p,b,left_handle);
    let right_index = gs_host_pool::registry_index(p,b,right_handle);
    assert(left_index >= 0 && right_index >= 0 && left_index != right_index);
    let left .= p.contexts[left_index]; let right .= p.contexts[right_index];
    var d = gs_host_native::Definition {}; definition(0,gs_host_native::CALL_ON_NULL,d);
    let first = gs_host::register(left,b,tracker,d,gs_host::Activity {});
    let second = gs_host::register(right,b,tracker,d,gs_host::Activity {});
    assert(first.status == 0 && second.status == 0 && first.id.object == second.id.object);
    assert(first.id.registry != second.id.registry && left.entries[0].context.id != right.entries[0].context.id);
    var signature: gs_value::Type[1] = [gs_value::Type { tag: gs_value::TEXT, collation: 1 }];
    assert(gs_host::lookup(left,b,gs_host_native::SCALAR,"echo",signature).id.registry == first.id.registry);
    assert(gs_host::lookup(right,b,gs_host_native::SCALAR,"echo",signature).id.registry == second.id.registry);
    assert(gs_host::unregister(right,b,tracker,first.id,gs_host::Activity {}).status == gs_host::MISUSE);
    var left_lease = gs_host::Lease {}; var right_lease = gs_host::Lease {};
    assert(gs_host::admit(b,left_owner,gs_memory::QUERY,4096,left_lease).status == 0);
    assert(gs_host::admit(b,right_owner,gs_memory::QUERY,4096,right_lease).status == 0);
    {
        var output_backing: u8[512] = [0;512]; let output = gs_host::align_buffer(output_backing);
        var arguments: gs_value::Value[1] = [gs_value::Value { descriptor: signature[0], is_null: false, bytes: "argument" }];
        var raw: gs_ffi::Value[1] = [gs_ffi::Value {};1];
        var policy = gs_host_native::Policy {}; var meter = gs_work::unlimited(); var context = Poll {};
        mode(0,0,0); let before = counts(0).calls;
        assert(gs_host::invoke(left,b,first.id,arguments,raw,output,left_lease,policy,meter,context,poll).value.bytes == "temporary");
        assert(gs_host::invoke(right,b,second.id,arguments,raw,output,right_lease,policy,meter,context,poll).value.bytes == "temporary");
        assert(counts(0).calls == before + 2);
        assert(gs_host::invoke(right,b,first.id,arguments,raw,output,right_lease,policy,meter,context,poll).status == gs_host::MISUSE);
        assert(counts(0).calls == before + 2);
    }
    assert(gs_host::release(b,left_lease) == 0 && gs_host::release(b,right_lease) == 0);
    assert(gs_host::close(left,b,gs_host::Activity {}) == gs_host::BUSY);
    assert(gs_host_pool::release_registry(p,b,left_handle) == gs_host::BUSY);
    assert(gs_host_pool::retire(p,a,b) == gs_host::BUSY);
    assert(gs_memory::close(b,left_owner) == gs_memory::BUSY);
    // Force two Entry relocations; cached headers must continue to address all
    // immutable native metadata, not the released capacity-four/eight regions.
    var ids: gs_host::Id[9] = [gs_host::Id {};9];
    for i in ids.len {
        var name: u8[1] = [('a' as i64 + i) as u8]; d.metadata.name = gs_ffi::bytes(name);
        let added = gs_host::register(left,b,tracker,d,gs_host::Activity {});
        assert(added.status == 0); ids[i] = added.id;
    }
    assert(left.entries.len == 10 && gs_vector_pool::capacity(left.entries_vector) == 16);
    for i in ids.len {
        var name: u8[1] = [('a' as i64 + i) as u8];
        assert(gs_host::lookup(left,b,gs_host_native::SCALAR,name,signature).id.object == ids[i].object);
        assert(gs_host::unregister(left,b,tracker,ids[i],gs_host::Activity {}).status == 0);
    }
    assert(gs_host::unregister(left,b,tracker,first.id,gs_host::Activity {}).status == 0);
    assert(gs_host::lookup(left,b,gs_host_native::SCALAR,"echo",signature).status == gs_host::NAME);
    assert(gs_host::lookup(right,b,gs_host_native::SCALAR,"echo",signature).id.object == second.id.object);
    let retained = b.retained;
    assert(gs_host::close(left,b,gs_host::Activity {}) == 0 && b.retained == retained);
    assert(gs_memory::close(b,left_owner) == gs_memory::BUSY);
    let stale_handle = left_handle; let stale_owner = left_owner;
    assert(gs_host_pool::release_registry(p,b,left_handle) == 0 && left_handle.index == -1 && b.retained == retained);
    assert(gs_host_pool::registry_index(p,b,stale_handle) < 0);
    assert(gs_memory::close(b,left_owner) == 0 && b.retained == retained);
    let slots = p.slots.len; let chunks = p.entry_storage.chunks.len;
    let entry_receipts = a.entries.entries.len; let slot_receipts = a.slots.entries.len;
    // Reopening the same broker account and fixed context does not resurrect
    // old owner, registry, registration or pool handles, or grow physical pools.
    for i in 64 {
        var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
        assert(owner.index == stale_owner.index && owner.generation > stale_owner.generation);
        let created = gs_host_pool::create_registry(p,a,b,owner,(8300 + i) as u64);
        assert(created.status == 0); var handle = created.handle;
        assert(handle.index == stale_handle.index && handle.generation > stale_handle.generation);
        assert(gs_host_pool::registry_index(p,b,stale_handle) < 0);
        let c .= p.contexts[gs_host_pool::registry_index(p,b,handle)];
        definition(0,gs_host_native::CALL_ON_NULL,d);
        let registered = gs_host::register(c,b,tracker,d,gs_host::Activity {});
        assert(registered.status == 0 && registered.id.object == first.id.object && registered.id.registry != first.id.registry);
        assert(gs_host::index(c,b,first.id) < 0);
        assert(gs_host_pool::create_registry(p,a,b,owner,c.identity).status == gs_host::MISUSE);
        assert(gs_host::unregister(c,b,tracker,registered.id,gs_host::Activity {}).status == 0);
        assert(gs_host::close(c,b,gs_host::Activity {}) == 0);
        assert(gs_host_pool::release_registry(p,b,handle) == 0 && gs_memory::close(b,owner) == 0);
        assert(b.retained == retained && p.slots.len == slots && p.entry_storage.chunks.len == chunks);
        assert(a.entries.entries.len == entry_receipts && a.slots.entries.len == slot_receipts);
        assert(gs_host::lookup(right,b,gs_host_native::SCALAR,"echo",signature).id.registry == second.id.registry);
    }
    assert(gs_host::unregister(right,b,tracker,second.id,gs_host::Activity {}).status == 0);
    assert(gs_host::close(right,b,gs_host::Activity {}) == 0);
    assert(gs_host_pool::release_registry(p,b,right_handle) == 0 && gs_memory::close(b,right_owner) == 0);
}
fn main() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,8101,0) == 0);
    var native_owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var tracker = gs_native_budget::Tracker {}; var error = gs_native::Error {};
    assert(gs_native::init(error) == 0);
    assert(gs_native_budget::attach(b,tracker,native_owner).status == 0);
    var runtime_owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var accounting = gs_host_pool::Accounting {};
    var physical: u64 = 0; var before_finish: u64 = 0;
    {
        var pool = gs_host_pool::Pool {}; assert(gs_host_pool::init(pool,accounting,b,runtime_owner,8102) == 0);
        var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
        let created = gs_host_pool::create_registry(pool,accounting,b,owner,8103);
        assert(created.status == 0); var handle = created.handle;
        let r .= pool.contexts[gs_host_pool::registry_index(pool,b,handle)];
        var lease = gs_host::Lease {};
        assert(gs_host::admit(b,owner,gs_memory::QUERY,1048576,lease).status == 0);
        scalar_cases(r,b,tracker,lease);
        provider_cases(r,b,tracker,lease);
        assert(ordinary_entries == 0 && guarded_export() == 0 && ordinary_entries == 1);
        assert(gs_host::close(r,b,gs_host::Activity {}) == 0);
        assert(gs_host_pool::release_registry(pool,b,handle) == 0);
        assert(gs_host::release(b,lease) == 0 && gs_memory::close(b,owner) == 0);
        registry_cases(pool,accounting,b,tracker);
        before_finish = b.retained;
        physical = 2 * gs_vector_pool::ROOT_CHARGE;
        for receipt in accounting.entries.entries { physical += receipt.bytes; }
        for receipt in accounting.slots.entries { physical += receipt.bytes; }
        assert(gs_host_pool::retire(pool,accounting,b) == 0 && b.retained == before_finish);
    }
    assert(gs_host_pool::finish_after_scope(accounting,b) == 0 && b.retained == before_finish - physical);
    assert(accounting.entries.closed && accounting.slots.closed && accounting.entries.entries.len == 0 && accounting.slots.entries.len == 0);
    assert(gs_memory::close(b,runtime_owner) == 0);
    assert(gs_native_budget::shutdown(b,tracker).status == 0);
    assert(gs_memory::close(b,native_owner) == 0);
    assert(b.pending == 0 && b.grants == 0);
    print("compiled Goose host gateway: IDs, strict NULLs, copies, dense batches, cleanup, cancellation and admission passed");
}
