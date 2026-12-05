import binary;
import goossql from "../../src";
import goossql.expression;

const EMPTY_TYPES: gs_value::Type[0] = [];
const EMPTY_VALUES: gs_value::Value[0] = [];

fn integer(number: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: number }; }
fn truth(number: i64) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: number < 0, integer: if number < 0 { 0 } else { number } };
}
fn text(bytes: const u8[:]) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::TEXT), is_null: false, bytes: bytes };
}
fn fixed(number: i64, precision: u8, scale: u8) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DECIMAL, precision: precision, scale: scale }, is_null: false, integer: number };
}
fn real(number: f64) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::DOUBLE), is_null: false, real: number };
}
fn scalar_copy(result: gs_expression::Result) -> gs_expression::Result {
    return gs_expression::Result { status: result.status, pc: result.pc, instructions: result.instructions,
        bytes_used: result.bytes_used, value: gs_value::Value {
            descriptor: result.value.descriptor, is_null: result.value.is_null,
            integer: result.value.integer, real: result.value.real
        }, subcode: result.subcode };
}
fn evaluate(instruction: gs_expression::Instruction, a: gs_value::Value, b: gs_value::Value, c: gs_value::Value,
            arena: u8[:]) -> gs_expression::Result {
    var op = instruction;
    op.destination = 3;
    op.a = 0;
    op.b = 1;
    if op.c != -1 { op.c = 2; }
    let types = [a.descriptor,b.descriptor,c.descriptor,op.descriptor];
    let constants = [a,b,c];
    let ops = [
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: a.descriptor, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: b.descriptor, destination: 1, index: 1 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: c.descriptor, destination: 2, index: 2 },
        op,
        gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: op.descriptor, a: 3 }
    ];
    let program = gs_expression::Program { instructions: ops, register_types: types, constants: constants,
        column_types: EMPTY_TYPES, parameter_types: EMPTY_TYPES };
    var registers: gs_value::Value[4] = [gs_value::Value {};4];
    var defined: bool[4] = [false;4];
    var execution = gs_expression::Execution { remaining: 10000000, generation: 7, poll_interval: 1 };
    let cancellation = gs_expression::Cancellation { generation: 7 };
    let clock = gs_builtin::StatementClock { initialized: true, utc_micros: 1234567 };
    let json_workspace: gs_json::Budget? = null;
    let borrowed = gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancellation,json_workspace,clock);
    var copied = scalar_copy(borrowed);
    if borrowed.status == 0 && !borrowed.value.is_null &&
       (borrowed.value.descriptor.tag == gs_value::TEXT || borrowed.value.descriptor.tag == gs_value::BLOB) {
        assert(borrowed.value.bytes.len <= arena.len);
        arena[..borrowed.value.bytes.len].move_from(borrowed.value.bytes);
        copied.value.bytes = arena[..borrowed.value.bytes.len];
    }
    return copied;
}
fn binary(opcode: u16, a: gs_value::Value, b: gs_value::Value, target: gs_value::Type) -> gs_expression::Result {
    // Scalar-only helper: no returned value borrows this zero-sized arena.
    var arena: u8[0] = [];
    return scalar_copy(evaluate(gs_expression::Instruction { opcode: opcode, descriptor: target },a,b,integer(0),arena));
}
fn expect_integer(result: gs_expression::Result, number: i64) {
    assert(result.status == 0 && !result.value.is_null && result.value.integer == number);
}
fn expect_truth(result: gs_expression::Result, number: i64) {
    assert(result.status == 0 && result.value.descriptor.tag == gs_value::BOOLEAN);
    assert(result.value.is_null == (number < 0));
    if number >= 0 { assert(result.value.integer == number); }
}
fn truth_tables() {
    // Independent table oracle, order FALSE,TRUE,UNKNOWN in both dimensions.
    let states: i64[3] = [0,1,-1];
    let conjunction: i64[9] = [0,0,0,0,1,-1,0,-1,-1];
    let disjunction: i64[9] = [0,1,-1,1,1,1,-1,1,-1];
    let inversion: i64[3] = [1,0,-1];
    let boolean = gs_expression::boolean_type();
    for i in 3 {
        expect_truth(binary(gs_expression::BOOLEAN_NOT,truth(states[i]),integer(0),boolean),inversion[i]);
        expect_truth(binary(gs_expression::IS_NULL,truth(states[i]),integer(0),boolean),if i == 2 { 1 } else { 0 });
        for j in 3 {
            let a = truth(states[i]);
            let b = truth(states[j]);
            expect_truth(binary(gs_expression::BOOLEAN_AND,a,b,boolean),conjunction[i * 3 + j]);
            expect_truth(binary(gs_expression::BOOLEAN_OR,a,b,boolean),disjunction[i * 3 + j]);
            expect_truth(binary(gs_expression::IS_DISTINCT,a,b,boolean),if i != j { 1 } else { 0 });
            expect_truth(binary(gs_expression::EQUAL,a,b,boolean),if i == 2 || j == 2 { -1 } else if i == j { 1 } else { 0 });
        }
    }
}
fn integer_oracle() {
    let target = gs_value::Type {};
    for ai in 21 {
        let a = ai - 10;
        for bi in 21 {
            let b = bi - 10;
            expect_integer(binary(gs_expression::ADD,integer(a),integer(b),target),a + b);
            expect_integer(binary(gs_expression::SUBTRACT,integer(a),integer(b),target),a - b);
            expect_integer(binary(gs_expression::MULTIPLY,integer(a),integer(b),target),a * b);
            if b != 0 {
                let quotient = a / b;
                expect_integer(binary(gs_expression::DIVIDE,integer(a),integer(b),target),quotient);
                expect_integer(binary(gs_expression::REMAINDER,integer(a),integer(b),target),a - quotient * b);
            } else {
                for op in [gs_expression::DIVIDE,gs_expression::REMAINDER] {
                    let failure = binary(op,integer(a),integer(b),target);
                    assert(failure.status == 1005 && failure.subcode == gs_error::DIVIDE_BY_ZERO);
                }
            }
        }
        expect_integer(binary(gs_expression::NEGATE,integer(a),integer(0),target),-a);
    }
    let lo = -9223372036854775808;
    let hi = 9223372036854775807;
    assert(binary(gs_expression::ADD,integer(hi),integer(1),target).status == 1005);
    assert(binary(gs_expression::SUBTRACT,integer(lo),integer(1),target).status == 1005);
    assert(binary(gs_expression::MULTIPLY,integer(hi),integer(2),target).status == 1005);
    assert(binary(gs_expression::NEGATE,integer(lo),integer(0),target).status == 1005);
    let overflow = binary(gs_expression::DIVIDE,integer(lo),integer(-1),target);
    assert(overflow.status == 1005 && overflow.subcode == 0);
    expect_integer(binary(gs_expression::REMAINDER,integer(lo),integer(-1),target),0);
    let null_result = binary(gs_expression::DIVIDE,gs_value::Value {},integer(0),target);
    assert(null_result.status == 0 && null_result.value.is_null);
    assert(binary(gs_expression::ADD,integer(1),real(1.0),target).status == 1004);
}
fn decimal_oracle() {
    let sum_type = fixed(0,5,2).descriptor;
    let product_type = fixed(0,7,3).descriptor;
    for ai in 21 {
        let a = ai - 10;
        for bi in 21 {
            let b = bi - 10;
            expect_integer(binary(gs_expression::ADD,fixed(a,3,1),fixed(b,4,2),sum_type),a * 10 + b);
            expect_integer(binary(gs_expression::SUBTRACT,fixed(a,3,1),fixed(b,4,2),sum_type),a * 10 - b);
            expect_integer(binary(gs_expression::MULTIPLY,fixed(a,3,1),fixed(b,4,2),product_type),a * b);
            expect_truth(binary(gs_expression::LESS,fixed(a,3,1),fixed(b,4,2),gs_expression::boolean_type()),if a * 10 < b { 1 } else { 0 });
        }
    }
    expect_truth(binary(gs_expression::EQUAL,fixed(10,2,1),fixed(100,3,2),gs_expression::boolean_type()),1);
    expect_truth(binary(gs_expression::GREATER,fixed(999999999999999999,18,0),fixed(999999999999999999,18,18),gs_expression::boolean_type()),1);
    assert(binary(gs_expression::DIVIDE,fixed(1,1,0),fixed(1,1,0),fixed(0,1,0).descriptor).status == 1002);
    assert(binary(gs_expression::MULTIPLY,fixed(1,18,18),fixed(1,1,1),fixed(0,18,18).descriptor).status == 1004);
    assert(binary(gs_expression::ADD,fixed(999999999999999999,18,0),fixed(1,1,0),fixed(0,18,0).descriptor).status == 1005);
}
fn comparison_oracle() {
    let boolean = gs_expression::boolean_type();
    let operations: u16[6] = [gs_expression::EQUAL,gs_expression::NOT_EQUAL,gs_expression::LESS,
        gs_expression::LESS_EQUAL,gs_expression::GREATER,gs_expression::GREATER_EQUAL];
    for ai in 3 {
        for bi in 3 {
            let expected: i64[6] = [if ai == bi { 1 } else { 0 },if ai != bi { 1 } else { 0 },
                if ai < bi { 1 } else { 0 },if ai <= bi { 1 } else { 0 },if ai > bi { 1 } else { 0 },if ai >= bi { 1 } else { 0 }];
            for i in operations.len { expect_truth(binary(operations[i],integer(ai),integer(bi),boolean),expected[i]); }
        }
    }
    expect_truth(binary(gs_expression::EQUAL,real(-0.0),real(0.0),boolean),1);
    expect_truth(binary(gs_expression::LESS,text("a\0b"),text("a\0c"),boolean),1);
    expect_truth(binary(gs_expression::LESS,text("a"),text("aa"),boolean),1);
    let low: u8[1] = [0x7f];
    let high: u8[1] = [0xff];
    let blob_type = gs_builtin::descriptor(gs_value::BLOB);
    expect_truth(binary(gs_expression::LESS,gs_value::Value { descriptor: blob_type, is_null: false, bytes: low },
        gs_value::Value { descriptor: blob_type, is_null: false, bytes: high },boolean),1);
    let date_type = gs_builtin::descriptor(gs_value::DATE);
    expect_truth(binary(gs_expression::LESS,gs_value::Value { descriptor: date_type, is_null: false, integer: 0 },
        gs_value::Value { descriptor: date_type, is_null: false, integer: 3652058 },boolean),1);
    let float_type = real(0.0).descriptor;
    assert(binary(gs_expression::MULTIPLY,real(1.0e308),real(2.0),float_type).status == 1005);
    assert(binary(gs_expression::DIVIDE,real(1.0),real(-0.0),float_type).status == 1005);
    let remainder = binary(gs_expression::REMAINDER,real(-7.5),real(2.0),float_type);
    assert(remainder.status == 0 && remainder.value.real == -1.5);
    assert(binary(gs_expression::EQUAL,real(binary::f64_of_bits(0x7ff0000000000000)),real(1.0),boolean).status == 1005);
}
fn casts_and_builtins() {
    var arena: u8[128] = [0;128];
    let int_type = gs_value::Type {};
    let text_type = text("").descriptor;
    let zero = integer(0);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CAST },text("-27"),zero,zero,arena),-27);
    let rendered = evaluate(gs_expression::Instruction { opcode: gs_expression::CAST, descriptor: text_type },integer(-27),zero,zero,arena);
    assert(rendered.status == 0 && rendered.value.bytes == "-27" && rendered.bytes_used == 3);
    let rounded_type = fixed(0,18,2).descriptor;
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CAST, descriptor: rounded_type },text("1.245"),zero,zero,arena),124);
    assert(evaluate(gs_expression::Instruction { opcode: gs_expression::CAST },text("1x"),zero,zero,arena).status == 1005);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, function_id: gs_expression::FN_ABS },integer(-9),zero,zero,arena),9);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, function_id: gs_expression::FN_SIGN },integer(-9),zero,zero,arena),-1);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: rounded_type, function_id: gs_expression::FN_ROUND, immediate: 2 },fixed(1355,4,3),zero,zero,arena),136);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: rounded_type, function_id: gs_expression::FN_DECIMAL_DIV, immediate: 2 },fixed(1,1,0),fixed(8,1,0),zero,arena),12);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, function_id: gs_expression::FN_LENGTH },text("\xc3\xa9"),zero,zero,arena),1);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, function_id: gs_expression::FN_OCTET_LENGTH },text("\xc3\xa9"),zero,zero,arena),2);
    let slice = evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, c: 2, function_id: gs_expression::FN_SUBSTRING },text("abcd"),integer(2),integer(2),arena);
    assert(slice.status == 0 && slice.value.bytes == "bc");
    let suffix = evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, function_id: gs_expression::FN_SUBSTRING },text("abcd"),integer(3),zero,arena);
    assert(suffix.status == 0 && suffix.value.bytes == "cd");
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, function_id: gs_expression::FN_POSITION },text("bc"),text("abcd"),zero,arena),2);
    let lower = evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, function_id: gs_expression::FN_LOWER },text("AbC"),zero,zero,arena);
    assert(lower.status == 0 && lower.value.bytes == "abc");
    let upper = evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, function_id: gs_expression::FN_UPPER },text("AbC"),zero,zero,arena);
    assert(upper.status == 0 && upper.value.bytes == "ABC");
    let trimmed = evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, function_id: gs_expression::FN_TRIM },text(" a "),zero,zero,arena);
    assert(trimmed.status == 0 && trimmed.value.bytes == "a");
    let replaced = evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, c: 2, function_id: gs_expression::FN_REPLACE },text("abab"),text("ab"),text("x"),arena);
    assert(replaced.status == 0 && replaced.value.bytes == "xx");
    let concatenated = evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, function_id: gs_expression::FN_CONCAT },text("ab"),text("cd"),zero,arena);
    assert(concatenated.status == 0 && concatenated.value.bytes == "abcd");
    let blob_type = gs_builtin::descriptor(gs_value::BLOB);
    let decoded = evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: blob_type, function_id: gs_expression::FN_UNHEX },text("6162"),zero,zero,arena);
    assert(decoded.status == 0 && decoded.value.bytes == "ab");
    let encoded = evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, function_id: gs_expression::FN_HEX },gs_value::Value { descriptor: blob_type, is_null: false, bytes: "ab" },zero,zero,arena);
    assert(encoded.status == 0 && encoded.value.bytes == "6162");
    let date_type = gs_builtin::descriptor(gs_value::DATE);
    let date = gs_value::Value { descriptor: date_type, is_null: false, integer: 719162 };
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: date_type, function_id: gs_expression::FN_DATE_ADD_DAYS },date,integer(2),zero,arena),719164);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, function_id: gs_expression::FN_DATE_DIFF_DAYS },date,date,zero,arena),0);
    let timestamp_type = gs_builtin::descriptor(gs_value::TIMESTAMP);
    let timestamp = gs_value::Value { descriptor: timestamp_type, is_null: false, integer: 100 };
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: timestamp_type, function_id: gs_expression::FN_TIMESTAMP_ADD_MICROS },timestamp,integer(2),zero,arena),102);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, function_id: gs_expression::FN_TIMESTAMP_DIFF_MICROS },timestamp,timestamp,zero,arena),0);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, function_id: gs_expression::FN_EXTRACT, immediate: 1 },date,zero,zero,arena),1970);
    expect_integer(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: timestamp_type, function_id: gs_expression::FN_CURRENT_TIMESTAMP },zero,zero,zero,arena),1234567);
    expect_truth(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: gs_expression::boolean_type(), function_id: gs_expression::FN_LIKE },text("abc"),text("a%"),zero,arena),1);
    expect_truth(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: gs_expression::boolean_type(), c: 2, function_id: gs_expression::FN_LIKE, immediate: 1 },text("a%"),text("a!%"),text("!"),arena),1);
    assert(evaluate(gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: int_type, function_id: 23 },zero,zero,zero,arena).status == 1016);
}
fn lazy_case_and_coalesce() {
    let int_type = gs_value::Type {};
    let boolean = gs_expression::boolean_type();
    let types = [boolean,int_type,int_type,int_type];
    let parameter_types = [boolean];
    let constants = [integer(1),integer(0),integer(42)];
    // CASE WHEN $1 THEN 42 ELSE 1/0 END. NULL follows ELSE, not THEN.
    let ops = [
        gs_expression::Instruction { opcode: gs_expression::LOAD_PARAMETER, descriptor: boolean, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::BRANCH_TRUE, a: 0, target: 6 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 1, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 2, index: 1 },
        gs_expression::Instruction { opcode: gs_expression::DIVIDE, destination: 3, a: 1, b: 2 },
        gs_expression::Instruction { opcode: gs_expression::JUMP, target: 7 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 3, index: 2 },
        gs_expression::Instruction { opcode: gs_expression::RETURN, a: 3 }
    ];
    let program = gs_expression::Program { instructions: ops, register_types: types, constants: constants, column_types: EMPTY_TYPES, parameter_types: parameter_types };
    let cancel = gs_expression::Cancellation {};
    let clock = gs_builtin::StatementClock {};
    let json_workspace: gs_json::Budget? = null;
    for state in 3 {
        let parameters = [truth(if state == 0 { 1 } else if state == 1 { 0 } else { -1 })];
        var registers: gs_value::Value[4] = [gs_value::Value {};4];
        var defined: bool[4] = [false;4];
        var arena: u8[0] = [];
        var execution = gs_expression::Execution { remaining: 10000 };
        let result = gs_expression::execute(program,EMPTY_VALUES,parameters,registers,defined,arena,execution,cancel,json_workspace,clock);
        if state == 0 { expect_integer(result,42); assert(result.instructions == 4); }
        else { assert(result.status == 1005 && result.pc == 4); }
    }
    let coalesce_types = [int_type,int_type,int_type];
    let columns_types = [int_type];
    let coalesce_ops = [
        gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::BRANCH_NOT_NULL, a: 0, target: 6 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 1, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 2, index: 1 },
        gs_expression::Instruction { opcode: gs_expression::DIVIDE, destination: 0, a: 1, b: 2 },
        gs_expression::Instruction { opcode: gs_expression::JUMP, target: 7 },
        gs_expression::Instruction { opcode: gs_expression::COPY, destination: 0, a: 0 },
        gs_expression::Instruction { opcode: gs_expression::RETURN, a: 0 }
    ];
    let coalesce = gs_expression::Program { instructions: coalesce_ops, register_types: coalesce_types, constants: constants, column_types: columns_types, parameter_types: EMPTY_TYPES };
    let columns = [integer(9)];
    let null_column = [gs_value::Value {}];
    var registers: gs_value::Value[3] = [gs_value::Value {};3];
    var defined: bool[3] = [false;3];
    var arena: u8[0] = [];
    var execution = gs_expression::Execution { remaining: 10000 };
    expect_integer(gs_expression::execute(coalesce,columns,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock),9);
    execution.remaining = 10000;
    assert(gs_expression::execute(coalesce,null_column,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock).status == 1005);
}
fn validation_and_limits() {
    let target = gs_value::Type {};
    let types = [target];
    let constants = [integer(7)];
    var ops = [gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::RETURN, a: 0 }];
    var registers: gs_value::Value[1] = [gs_value::Value {}];
    var defined: bool[1] = [true];
    var arena: u8[16] = [0xa5;16];
    let clock = gs_builtin::StatementClock {};
    let json_workspace: gs_json::Budget? = null;
    var cancel = gs_expression::Cancellation { generation: 3 };
    var execution = gs_expression::Execution { remaining: 1000, generation: 3 };
    let program = gs_expression::Program { instructions: ops, register_types: types, constants: constants, column_types: EMPTY_TYPES, parameter_types: EMPTY_TYPES };
    expect_integer(gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock),7);
    cancel.requested = true;
    execution.remaining = 1000;
    assert(gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock).status == 1010);
    assert(execution.remaining == 1000);
    cancel.requested = false;
    cancel.generation = 4;
    assert(gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock).status == 1010);
    cancel.generation = 3;
    execution.remaining = 0;
    assert(gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock).status == 1011);
    execution.remaining = 1000;
    ops[0].index = 1;
    assert(gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock).status == 1016);
    ops[0].index = 0;
    ops[0].destination = -1;
    execution.remaining = 1000;
    assert(gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock).status == 1016);
    ops[0].destination = 0;
    ops[0].opcode = gs_expression::COPY;
    ops[0].a = 0;
    execution.remaining = 1000;
    assert(gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock).status == 1016);
    // A backwards jump cannot escape the work bound, and a target is validated
    // even when its branch is not reached.
    ops[0] = gs_expression::Instruction { opcode: gs_expression::JUMP, target: 0 };
    execution.remaining = 100;
    let limited = gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock);
    assert(limited.status == 1011 && limited.instructions > 0 && execution.remaining == 0);
    ops[0].target = 2;
    execution.remaining = 1000;
    assert(gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancel,json_workspace,clock).status == 1016);
    var cast_arena: u8[1] = [0xa5];
    assert(evaluate(gs_expression::Instruction { opcode: gs_expression::CAST, descriptor: text("").descriptor },integer(123),integer(0),integer(0),cast_arena).status == 1011);
    assert(cast_arena[0] == 0xa5);
    arena[0] = 'a';
    let aliased = text(arena[..1]);
    assert(evaluate(gs_expression::Instruction { opcode: gs_expression::CAST, descriptor: text("").descriptor },aliased,integer(0),integer(0),arena).status == 1016);
    assert(gs_bytes::overlaps(arena[2..7],arena[4..9]));
    assert(gs_bytes::overlaps(arena[4..9],arena[2..7]));
    assert(gs_bytes::overlaps(arena[1..12],arena[4..7]));
    assert(gs_bytes::overlaps(arena[4..7],arena[1..12]));
    assert(!gs_bytes::overlaps(arena[1..4],arena[4..8]));
    assert(!gs_bytes::overlaps(arena[4..8],arena[1..4]));
    assert(!gs_bytes::overlaps(arena[..0],arena));
}
fn arena_lifetimes() {
    let integer_type = gs_value::Type {};
    let text_type = text("").descriptor;
    let types = [integer_type,text_type,integer_type,text_type,text_type];
    let constants = [integer(12),integer(34)];
    let ops = [
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::CAST, descriptor: text_type, destination: 1, a: 0 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 2, index: 1 },
        gs_expression::Instruction { opcode: gs_expression::CAST, descriptor: text_type, destination: 3, a: 2 },
        gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, destination: 4,
            a: 1, b: 3, function_id: gs_expression::FN_CONCAT },
        gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: text_type, a: 4 }
    ];
    let program = gs_expression::Program { instructions: ops, register_types: types, constants: constants,
        column_types: EMPTY_TYPES, parameter_types: EMPTY_TYPES };
    var registers: gs_value::Value[5] = [gs_value::Value {};5];
    var defined: bool[5] = [false;5];
    var arena: u8[8] = [0;8];
    var execution = gs_expression::Execution { remaining: 100000 };
    let cancellation = gs_expression::Cancellation {};
    let clock = gs_builtin::StatementClock {};
    let json_workspace: gs_json::Budget? = null;
    let result = gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancellation,json_workspace,clock);
    assert(result.status == 0 && result.value.bytes == "1234" && result.bytes_used == 8);
    assert(registers[1].bytes == "12" && registers[3].bytes == "34");
}
fn json_workspace_lifetimes() {
    let text_type = text("").descriptor;
    let types = [text_type,text_type,text_type,text_type,text_type,text_type,text_type];
    let constants = [text("\"first\""),text(""),text("\"second\"")];
    let ops = [
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: text_type, destination: 0, index: 0 },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: text_type, destination: 1, index: 1 },
        gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, destination: 2, a: 0, b: 1, function_id: gs_expression::FN_JSON_VALUE_TEXT },
        gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: text_type, destination: 3, index: 2 },
        gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, destination: 4, a: 3, b: 1, function_id: gs_expression::FN_JSON_VALUE_TEXT },
        gs_expression::Instruction { opcode: gs_expression::CALL, descriptor: text_type, destination: 5, a: 2, b: 4, function_id: gs_expression::FN_CONCAT },
        gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: text_type, a: 5 }
    ];
    let program = gs_expression::Program { instructions: ops, register_types: types, constants: constants,
        column_types: EMPTY_TYPES, parameter_types: EMPTY_TYPES };
    var registers: gs_value::Value[7] = [gs_value::Value {};7];
    var defined: bool[7] = [false;7];
    var arena: u8[22] = [0;22];
    let workspace: gs_json::Budget? = null;
    let cancellation = gs_expression::Cancellation {};
    let clock = gs_builtin::StatementClock {};
    for invocation in 2 {
        var execution = gs_expression::Execution { remaining: 1000000 };
        let result = gs_expression::execute(program,EMPTY_VALUES,EMPTY_VALUES,registers,defined,arena,execution,cancellation,workspace,clock);
        assert(result.status == 0 && result.value.bytes == "firstsecond");
        assert(registers[2].bytes == "first" && registers[4].bytes == "second");
        assert(result.bytes_used == 22);
    }
}
fn main() {
    truth_tables();
    integer_oracle();
    decimal_oracle();
    comparison_oracle();
    casts_and_builtins();
    lazy_case_and_coalesce();
    validation_and_limits();
    arena_lifetimes();
    json_workspace_lifetimes();
    print("typed scalar register VM oracle scenarios passed");
}
