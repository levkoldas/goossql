import .native;
import .work;
namespace gs_polling;

const IO: i32 = 1012;
// Owner-thread polling only. Foreign threads call the native atomic request
// function; they never enter Goose. Caller keeps token alive until requesters
// are joined. A reset invalidates every older execution generation.
struct Native {
    token: u64 = 0,
    generation: u64 = 0,
    deadline_ns: u64 = 0,
    native_status: i32 = 0,
    error: gs_native::Error = gs_native::Error {}
}
fn failure(context: Native&, status: i32) -> i32 {
    context.native_status = status;
    return IO;
}
fn poll(context: Native&) -> i32 {
    if context.token != 0 {
        var generation: u64 = 0;
        var requested: u32 = 0;
        var status = gs_native::cancel_generation(context.token,generation,context.error);
        if status != gs_native::OK { return failure(context,status); }
        if generation != context.generation { return gs_work::CANCELLED; }
        status = gs_native::cancel_poll(context.token,requested,context.error);
        if status != gs_native::OK { return failure(context,status); }
        if requested != 0 { return gs_work::CANCELLED; }
    }
    if context.deadline_ns != 0 {
        var now: u64 = 0;
        let status = gs_native::monotonic_clock(now,context.error);
        if status != gs_native::OK { return failure(context,status); }
        if now >= context.deadline_ns { return gs_work::CANCELLED; }
    }
    return 0;
}
