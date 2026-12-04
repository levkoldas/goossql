import goossql from "../../src";
import goossql.budget_io;

// Pure protocol translation tests; filesystem behavior remains the real native
// backend, covered by tests/abi/native_budget.goose rather than a fake adapter.
fn main() {
    var broker = gs_memory::Broker {};
    var tracker = gs_native_budget::Tracker {};
    var budget = gs_native::IOBudget { calls_left: 17 };
    var adapter = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: budget };
    adapter.mask_cancellation(true);
    assert(budget.mask_cancellation);
    budget.calls_left = 9;
    assert(adapter.budget.calls_left == 9);
    adapter.mask_cancellation(false);
    assert(!budget.mask_cancellation);
    var error = gs_native::Error {};
    let missing_error = gs_native::Error { code: gs_native::NOT_FOUND, platform_code: 2, cleanup_platform_code: 3 };
    let missing = gs_native_budget::Result {
        status: gs_native::NOT_FOUND, native_status: gs_native::NOT_FOUND, error: missing_error
    };
    assert(gs_budget_io::protocol(adapter,missing,error) == gs_native::NOT_FOUND);
    assert(error.code == gs_native::NOT_FOUND && error.platform_code == 2 && error.cleanup_platform_code == 3);
    assert(adapter.accounting_failure.status == 0);
    let failed = gs_native_budget::Result {
        status: gs_native::NOT_FOUND, native_status: gs_native::NOT_FOUND, error: missing_error,
        secondary_status: gs_memory::MISUSE
    };
    assert(gs_budget_io::protocol(adapter,failed,error) == gs_native::IO);
    assert(error.code == gs_native::NOT_FOUND && error.platform_code == 2 && error.cleanup_platform_code == 3);
    assert(adapter.accounting_failure.native_status == gs_native::NOT_FOUND);
    assert(adapter.accounting_failure.secondary_status == gs_memory::MISUSE);
    assert(gs_budget_io::protocol(adapter,gs_native_budget::Result {},error) == 0);
    assert(adapter.accounting_failure.secondary_status == gs_memory::MISUSE);

    var limited = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: budget };
    let admission = gs_native_budget::Result { status: gs_memory::LIMIT, required: 4096, available: 4095 };
    assert(gs_budget_io::protocol(limited,admission,error) == gs_native::EXHAUSTED);
    assert(limited.accounting_failure.status == gs_memory::LIMIT);
    assert(limited.accounting_failure.required == 4096 && limited.accounting_failure.available == 4095);
    let native_error = gs_native::Error { code: gs_native::INVALID, platform_code: 7 };
    var reconciliation = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: budget };
    let finished = gs_native_budget::Result {
        status: gs_native::INVALID, secondary_status: gs_native::INVALID,
        secondary_native_status: gs_native::INVALID, secondary_error: native_error
    };
    assert(gs_budget_io::protocol(reconciliation,finished,error) == gs_native::IO);
    assert(reconciliation.accounting_failure.native_status == 0);
    assert(reconciliation.accounting_failure.secondary_native_status == gs_native::INVALID);
    assert(reconciliation.accounting_failure.secondary_error.platform_code == 7);
    print("budget adapter borrowing and lossless accounting diagnostics passed");
}
