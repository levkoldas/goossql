import .work;
import .polling;
import .native;
namespace gs_operation;

// One operation owns its deterministic work, native transfer and cancellation
// state. Helpers share these owners; only a new operation/reset gets new limits.
// Initialization is O(1) time/space and allocates no storage.
struct Options {
    work_units: u64 = 100000000, poll_interval: u64 = 1024,
    io_calls: u64 = 100000000, cancel_token: u64 = 0, deadline_ns: u64 = 0
}
fn begin(work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, options: Options) -> i32 {
    if options.poll_interval < 1 || options.poll_interval > 1024 { return gs_work::MISUSE; }
    work = gs_work::Meter { remaining: options.work_units, interval: options.poll_interval };
    polling = gs_polling::Native { token: options.cancel_token, deadline_ns: options.deadline_ns };
    io = gs_native::IOBudget { calls_left: options.io_calls, cancel_token: options.cancel_token };
    if options.cancel_token != 0 {
        let status = gs_native::cancel_generation(options.cancel_token,polling.generation,polling.error);
        if status != 0 { polling.native_status = status; return gs_polling::IO; }
    }
    if !gs_work::poll(work,polling,gs_polling::poll) { return work.status; }
    return 0;
}
