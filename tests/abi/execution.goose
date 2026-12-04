import goossql from "../../src";
import goossql.expression;
import goossql.polling;

extern fn start(token: u64, generation: u64) -> i32 = "gs_test_cancel_start";
extern fn observe() = "gs_test_cancel_observe";
extern fn join() -> i32 = "gs_test_cancel_join";
fn live_poll(context: gs_polling::Native&) -> i32 {
    observe();
    return gs_polling::poll(context);
}
fn main() {
    var error = gs_native::Error {};
    assert(gs_native::init(error) == 0);
    var token: u64 = 0;
    var generation: u64 = 0;
    assert(gs_native::cancel_create(token,error) == 0);
    assert(gs_native::cancel_generation(token,generation,error) == 0);
    // Both VM input validation and builtin validation finish before the C
    // requester is armed at poll 3000. Then POSITION's real byte comparisons
    // run long enough for an independently scheduled native thread to request.
    var source: u8[1048576] = ['a';1048576];
    var needle: u8[4096] = ['a';4096];
    needle[4095] = 'b';
    let text_type = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let int_type = gs_value::Type {};
    let constants = [
        gs_value::Value { descriptor: text_type, is_null: false, bytes: needle },
        gs_value::Value { descriptor: text_type, is_null: false, bytes: source }
    ];
    let types = [text_type,text_type,int_type];
    let ops = [
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: text_type, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: text_type, destination: 1, index: 1 },
        gs_expression::Instruction { opcode: gs_expression::CALL, destination: 2, a: 0, b: 1, function_id: gs_expression::FN_POSITION },
        gs_expression::Instruction { opcode: gs_expression::RETURN, a: 2 }
    ];
    let empty_types: gs_value::Type[0] = [];
    let empty_values: gs_value::Value[0] = [];
    let program = gs_expression::Program { instructions: ops, register_types: types, constants: constants,
        column_types: empty_types, parameter_types: empty_types };
    var registers: gs_value::Value[3] = [gs_value::Value {};3];
    var defined: bool[3] = [false;3];
    var arena: u8[0] = [];
    var workspace = gs_json::JsonWorkspace {};
    let clock = gs_builtin::StatementClock {};
    var meter = gs_work::Meter { remaining: 100000000000 };
    var context = gs_polling::Native { token: token, generation: generation };
    assert(start(token,generation) == 0);
    let result = gs_expression::execute_metered(program,empty_values,empty_values,registers,defined,arena,meter,context,workspace,clock,live_poll);
    let requested = join();
    assert(requested == 1);
    assert(result.status == 1010 && result.pc == 2 && result.instructions == 3);
    assert(context.native_status == 0 && meter.remaining > 0 && !defined[2]);
    assert(gs_native::cancel_reset(token,generation,error) == 0);
    assert(gs_polling::poll(context) == 1010); // stale execution generation
    context.generation = generation;
    gs_native::cancel_request(token,generation - 1);
    assert(gs_polling::poll(context) == 0); // stale request cannot cancel reuse
    var now: u64 = 0;
    assert(gs_native::monotonic_clock(now,error) == 0);
    context.deadline_ns = now;
    assert(gs_polling::poll(context) == 1010);
    context.deadline_ns = 0;
    assert(gs_native::cancel_destroy(token,error) == 0);
    assert(gs_native::shutdown(error) == 0);
    // Destroyed token pointers are not valid inputs (native.h explicitly says
    // generations cannot make them safe). Exercise a real native failure using
    // the clock after shutdown, without a dangling-pointer read.
    context.token = 0;
    context.deadline_ns = 1;
    assert(gs_polling::poll(context) == 1012 && context.native_status == gs_native::INVALID);
    print("native-thread cancellation interrupts an active VM byte kernel");
}
