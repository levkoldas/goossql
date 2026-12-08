import goossql from "../../src";
import goossql.expression;

struct Script { calls: u64 = 0, stop_at: u64 = 2, status: i32 = 1010 }
fn poll(context: Script&) -> i32 {
    context.calls += 1;
    return if context.calls >= context.stop_at { context.status } else { 0 };
}
fn budgets_and_validation() {
    var pure = gs_work::Pure {};
    var meter = gs_work::Meter { remaining: 2, interval: 1 };
    assert(gs_work::spend(meter,pure,2,gs_work::uninterrupted));
    assert(meter.remaining == 0 && meter.until_poll == 0);
    assert(!gs_work::spend(meter,pure,1,gs_work::uninterrupted));
    assert(meter.status == 1011 && meter.remaining == 0);
    let utf8: u8[5] = ['a',0xf0,0x9f,0x98,0x80];
    meter = gs_work::Meter { remaining: 5 };
    assert(goossql::utf8_validate_metered(utf8,meter,pure,gs_work::uninterrupted).count == 2);
    assert(meter.remaining == 0);
    meter = gs_work::Meter { remaining: 4 };
    let truncated = goossql::utf8_validate_metered(utf8,meter,pure,gs_work::uninterrupted);
    assert(truncated.status == 1011 && truncated.offset == 1 && truncated.count == 1 && meter.remaining == 0);
    var bytes: u8[8192] = ['x';8192];
    var context = Script {};
    meter = gs_work::Meter { remaining: 10000 };
    let value = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: bytes };
    assert(gs_value::validate_metered(value,meter,context,poll) == 1010);
    assert(context.calls == 2 && meter.remaining == 8976);
    context = Script { status: 1012 };
    meter = gs_work::Meter { remaining: 10000 };
    assert(goossql::utf8_validate_metered(bytes,meter,context,poll).status == 1012);
    assert(meter.status == 1012);
}
fn vm_kernel() {
    var source: u8[8192] = ['a';8192];
    var needle: u8[32] = ['a';32];
    needle[31] = 'b';
    let blob = gs_value::Type { tag: gs_value::BLOB };
    let types = [blob,blob,gs_value::Type {}];
    let constants = [gs_value::Value { descriptor: blob, is_null: false, bytes: needle },
        gs_value::Value { descriptor: blob, is_null: false, bytes: source }];
    let ops = [
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: blob, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: blob, destination: 1, index: 1 },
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
    let workspace: gs_json::Budget? = null;
    let clock = gs_builtin::StatementClock {};
    let statuses: i32[2] = [1010,1012];
    for status in statuses {
        var meter = gs_work::Meter { remaining: 1000000 };
        var context = Script { status: status };
        let result = gs_expression::execute_metered(program,empty_values,empty_values,registers,defined,arena,meter,context,workspace,clock,poll);
        assert(result.status == status && result.pc == 2 && result.instructions == 3);
        assert(!defined[2] && meter.remaining == 998976);
    }
}
fn vm_json() {
    var document: u8[8192] = ['x';8192];
    document[0] = '"'; document[8191] = '"';
    let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let boolean = gs_value::Type { tag: gs_value::BOOLEAN };
    let types = [text,boolean];
    let constants = [gs_value::Value { descriptor: text, is_null: false, bytes: document }];
    let ops = [
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: text, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: boolean, destination: 1, a: 0, function_id: gs_expression::FN_JSON_VALID },
        gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: boolean, a: 1 }
    ];
    let empty_types: gs_value::Type[0] = [];
    let empty_values: gs_value::Value[0] = [];
    let program = gs_expression::Program { instructions: ops, register_types: types, constants: constants,
        column_types: empty_types, parameter_types: empty_types };
    var registers: gs_value::Value[2] = [gs_value::Value {};2];
    var defined: bool[2] = [false;2];
    var arena: u8[0] = [];
    let workspace: gs_json::Budget? = null;
    let clock = gs_builtin::StatementClock {};
    var meter = gs_work::Meter { remaining: 1000000 };
    var context = Script { stop_at: 12 };
    let result = gs_expression::execute_metered(program,empty_values,empty_values,registers,defined,arena,meter,context,workspace,clock,poll);
    assert(result.status == 1010 && result.pc == 1 && result.instructions == 2);
    assert(context.calls == 12 && meter.remaining < 1000000 && meter.remaining > 980000 && !defined[1]);
    var jw = gs_json::JsonWorkspace {};
    meter = gs_work::Meter { remaining: 1000000 };
    context = Script { stop_at: 3 };
    let parsed = gs_json::parse_metered(document,jw,gs_json::JsonLimits {},meter,context,poll);
    assert(parsed.status == 1010 && jw.text_count > 0 && jw.text_count < 8190);
}
fn vm_backedge() {
    let types = [gs_value::Type {}];
    let empty_types: gs_value::Type[0] = [];
    let empty_values: gs_value::Value[0] = [];
    let ops = [gs_expression::Instruction { opcode: gs_expression::JUMP, target: 0 }];
    let program = gs_expression::Program { instructions: ops, register_types: types, constants: empty_values,
        column_types: empty_types, parameter_types: empty_types };
    var registers: gs_value::Value[1] = [gs_value::Value {}];
    var defined: bool[1] = [false];
    var arena: u8[0] = [];
    let workspace: gs_json::Budget? = null;
    let clock = gs_builtin::StatementClock {};
    var meter = gs_work::Meter { remaining: 10000, interval: 16 };
    var context = Script { stop_at: 3 };
    let result = gs_expression::execute_metered(program,empty_values,empty_values,registers,defined,arena,meter,context,workspace,clock,poll);
    assert(result.status == 1010 && result.pc == 0 && result.instructions == 29 && meter.remaining == 9968);
    meter = gs_work::Meter { remaining: 4 };
    var pure = gs_work::Pure {};
    let limited = gs_expression::execute_metered(program,empty_values,empty_values,registers,defined,arena,meter,pure,workspace,clock,gs_work::uninterrupted);
    assert(limited.status == 1011 && limited.instructions == 1 && meter.remaining == 0);
}
fn main() {
    budgets_and_validation();
    vm_kernel();
    vm_json();
    vm_backedge();
    print("bounded live specialization, exact work and VM cancellation scenarios passed");
}
