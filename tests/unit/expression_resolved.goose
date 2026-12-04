import goossql from "../../src";
import goossql.expression;

const EMPTY_TYPES: gs_value::Type[0] = [];
const EMPTY_VALUES: gs_value::Value[0] = [];
struct Source { calls: u64[2] = [0;2], mode: u8 = 0 }
fn read<C,Poll>(source: Source&, columns: const gs_value::Value[:], index: i64, arena: u8[:], meter: gs_work::Meter&, context: C&) -> gs_expression::InputResult {
    source.calls[index] += 1;
    if !gs_work::spend(meter,context,1,Poll) { return gs_expression::InputResult { status: meter.status }; }
    if source.mode == 0 {
        return gs_expression::InputResult { value: gs_value::Value { is_null: false, integer: 41 + index } };
    }
    if source.mode == 1 { return gs_expression::InputResult { status: gs_value::RANGE }; }
    if source.mode == 2 { return gs_expression::InputResult { value: gs_value::Value {} }; }
    if source.mode == 3 { return gs_expression::InputResult { bytes_used: arena.len + 1 }; }
    if arena.len == 0 { return gs_expression::InputResult { status: gs_value::LIMIT }; }
    arena[0] = if source.mode == 4 { 0xff } else if index == 0 { 'a' } else { 'b' };
    return gs_expression::InputResult { value: gs_value::Value {
        descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: arena[..1]
    }, bytes_used: 1 };
}
fn lazy_case() {
    let integer = gs_value::Type {};
    let boolean = gs_expression::boolean_type();
    let register_types = [boolean,integer];
    let parameter_types = [boolean];
    let column_types = [integer,integer];
    let instructions = [
        gs_expression::Instruction { opcode: gs_expression::LOAD_PARAMETER, descriptor: boolean, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::BRANCH_TRUE, a: 0, target: 4 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, destination: 1, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::JUMP, target: 5 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, destination: 1, index: 1 },
        gs_expression::Instruction { opcode: gs_expression::RETURN, a: 1 }
    ];
    let program = gs_expression::Program { instructions: instructions, register_types: register_types,
        constants: EMPTY_VALUES, column_types: column_types, parameter_types: parameter_types };
    var parameters = [gs_value::Value { descriptor: boolean }];
    var registers: gs_value::Value[2] = [gs_value::Value {};2];
    var defined: bool[2] = [false;2];
    var arena: u8[0] = [];
    var workspace = gs_json::JsonWorkspace {};
    let clock = gs_builtin::StatementClock {};
    var context = gs_work::Pure {};
    for state in 3 {
        parameters[0] = gs_value::Value { descriptor: boolean, is_null: state == 2, integer: if state == 1 { 1 } else { 0 } };
        var meter = gs_work::Meter { remaining: 10000 };
        var source = Source {};
        let result = gs_expression::execute_resolved_metered(program,parameters,registers,defined,arena,meter,context,
            source,workspace,clock,gs_work::uninterrupted,read);
        let chosen = if state == 1 { 1 } else { 0 };
        assert(result.status == 0 && !result.value.is_null && result.value.integer == 41 + chosen);
        assert(source.calls[chosen] == 1 && source.calls[1 - chosen] == 0);
    }
    // A reached operand propagates its actual failure instead of becoming NULL.
    parameters[0] = gs_value::Value { descriptor: boolean, is_null: false, integer: 1 };
    var source = Source { mode: 1 };
    var meter = gs_work::Meter { remaining: 10000 };
    let failed = gs_expression::execute_resolved_metered(program,parameters,registers,defined,arena,meter,context,
        source,workspace,clock,gs_work::uninterrupted,read);
    assert(failed.status == gs_value::RANGE && failed.pc == 4 && source.calls[1] == 1 && source.calls[0] == 0);
}
fn text_lifetimes_and_validation() {
    let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let types = [text,text,text];
    let columns = [text,text];
    let instructions = [
        gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, descriptor: text, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, descriptor: text, destination: 1, index: 1 },
        gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text, destination: 2, a: 0, b: 1, function_id: gs_expression::FN_CONCAT },
        gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: text, a: 2 }
    ];
    let program = gs_expression::Program { instructions: instructions, register_types: types,
        constants: EMPTY_VALUES, column_types: columns, parameter_types: EMPTY_TYPES };
    var registers: gs_value::Value[3] = [gs_value::Value {};3];
    var defined: bool[3] = [false;3];
    var arena: u8[4] = [0;4];
    var workspace = gs_json::JsonWorkspace {};
    let clock = gs_builtin::StatementClock {};
    var context = gs_work::Pure {};
    var source = Source { mode: 5 };
    var meter = gs_work::Meter { remaining: 10000 };
    let joined = gs_expression::execute_resolved_metered(program,EMPTY_VALUES,registers,defined,arena,meter,context,
        source,workspace,clock,gs_work::uninterrupted,read);
    assert(joined.status == 0 && joined.value.bytes == "ab" && joined.bytes_used == 4);
    assert(registers[0].bytes == "a" && registers[1].bytes == "b");
    assert(source.calls[0] == 1 && source.calls[1] == 1);
    for mode in 4 {
        source = Source { mode: mode as u8 };
        meter = gs_work::Meter { remaining: 10000 };
        let failed = gs_expression::execute_resolved_metered(program,EMPTY_VALUES,registers,defined,arena,meter,context,
            source,workspace,clock,gs_work::uninterrupted,read);
        let expected = if mode == 1 { gs_value::RANGE } else if mode == 3 { gs_expression::MISUSE } else { gs_value::TYPE };
        assert(failed.status == expected && failed.pc == 0 && source.calls[0] == 1 && source.calls[1] == 0);
    }
    source = Source { mode: 4 };
    meter = gs_work::Meter { remaining: 10000 };
    let malformed = gs_expression::execute_resolved_metered(program,EMPTY_VALUES,registers,defined,arena,meter,context,
        source,workspace,clock,gs_work::uninterrupted,read);
    assert(malformed.status != 0 && malformed.pc == 0 && source.calls[1] == 0);
    source = Source { mode: 5 };
    meter = gs_work::Meter { remaining: 10000 };
    let limited = gs_expression::execute_resolved_metered(program,EMPTY_VALUES,registers,defined,arena[..3],meter,context,
        source,workspace,clock,gs_work::uninterrupted,read);
    assert(limited.status == gs_value::LIMIT && limited.pc == 2);
}
fn recursive_borrowed_origins_and_refresh() {
    let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    var literal_bytes: u8[3] = [' ','c',' '];
    var parameter_bytes: u8[1] = ['P'];
    var input_bytes: u8[3] = [' ','b',' '];
    let constants = [gs_value::Value { descriptor: text, is_null: false, bytes: literal_bytes }];
    let parameters = [gs_value::Value { descriptor: text, is_null: false, bytes: parameter_bytes }];
    let inputs = [gs_value::Value { descriptor: text, is_null: false, bytes: input_bytes }];
    var previous_registers: gs_value::Value[18] = [gs_value::Value {};18];
    var current_registers: gs_value::Value[18] = [gs_value::Value {};18];
    var previous_defined: bool[18] = [false;18];
    var current_defined: bool[18] = [false;18];
    var arenas: u8[48] = [0;48];
    {
        // Metadata is deliberately younger than the register destination.
        // Borrowed literal values must retain their independent outer origin.
        let types: gs_value::Type[6] = [text;6];
        let input_types = [text];
        let instructions = [
            gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: text, destination: 0, index: 0 },
            gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text, destination: 0, a: 0, function_id: gs_expression::FN_TRIM },
            gs_expression::Instruction { opcode: gs_expression::LOAD_PARAMETER, descriptor: text, destination: 1, index: 0 },
            gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text, destination: 2, a: 1, function_id: gs_expression::FN_LOWER },
            gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, descriptor: text, destination: 3, index: 0 },
            gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text, destination: 4, a: 3, function_id: gs_expression::FN_TRIM },
            gs_expression::Instruction { opcode: gs_expression::COPY, descriptor: text, destination: 4, a: 4 },
            gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text, destination: 5, a: 0, b: 4, function_id: gs_expression::FN_CONCAT },
            gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: text, a: 5 }
        ];
        var moved = false;
        var calls: i64 = 0;
        var refreshes: i64 = 0;
        var workspace = gs_json::JsonWorkspace {};
        let clock = gs_builtin::StatementClock {};
        var context = gs_work::Pure {};
        var meter = gs_work::Meter { remaining: 100000 };
        recursive fn nested(level: i64) -> gs_expression::Completion {
            let start = level * 6;
            var source = gs_work::Pure {};
            fn resolve<C,Poll>(source: gs_work::Pure&, columns: const gs_value::Value[:], index: i64,
                    arena: u8[:], inner_meter: gs_work::Meter&, inner_context: C&) -> gs_expression::InputResult {
                calls += 1;
                if !moved {
                    // Model a flat workspace relocation, then invalidate every
                    // old slot so a missed refresh cannot accidentally pass.
                    for i in previous_registers.len {
                        current_registers[i] = previous_registers[i];
                        current_defined[i] = previous_defined[i];
                        previous_registers[i] = gs_value::Value {};
                        previous_defined[i] = false;
                    }
                    moved = true;
                }
                if level < 2 {
                    let completed = nested(level + 1);
                    if completed.status != 0 { return gs_expression::InputResult { status: completed.status }; }
                }
                return gs_expression::InputResult { value: inputs[index] };
            }
            fn refresh(source: gs_work::Pure&, previous: gs_value::Value[:], defined: bool[:]) -> gs_value::Value[:], bool[:] {
                refreshes += 1;
                return current_registers[start..start + 6],current_defined[start..start + 6];
            }
            return gs_expression::execute_resolved_into_metered(
                instructions,types,constants,input_types,input_types,parameters,
                if moved { current_registers[start..start + 6] } else { previous_registers[start..start + 6] },
                if moved { current_defined[start..start + 6] } else { previous_defined[start..start + 6] },
                arenas[level * 16..(level + 1) * 16],meter,context,source,workspace,clock,
                gs_work::uninterrupted,resolve,refresh);
        }
        let completed = nested(0);
        assert(completed.status == 0 && completed.value_register == 5 && completed.bytes_used == 3);
        assert(calls == 3 && refreshes == 3 && moved);
        for level in 3 {
            let start = level * 6;
            assert(current_registers[start].bytes == "c" && current_registers[start].bytes[0] .== literal_bytes[1]);
            assert(current_registers[start + 1].bytes[0] .== parameter_bytes[0]);
            assert(current_registers[start + 2].bytes == "p" && current_registers[start + 2].bytes[0] .== arenas[level * 16]);
            assert(current_registers[start + 3].bytes[0] .== input_bytes[0]);
            assert(current_registers[start + 4].bytes == "b" && current_registers[start + 4].bytes[0] .== input_bytes[1]);
            assert(current_registers[start + 5].bytes == "cb" && current_registers[start + 5].bytes[0] .== arenas[level * 16 + 1]);
            for i in 6 { assert(current_defined[start + i] && !previous_defined[start + i] && previous_registers[start + i].is_null); }
        }
    }
}
fn main() {
    lazy_case();
    text_lifetimes_and_validation();
    recursive_borrowed_origins_and_refresh();
    print("deferred expression operands: lazy effects, owned lifetimes and reached failures passed");
}
