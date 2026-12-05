import .value;
import .integer;
import .decimal;
import .cast;
import .builtins;
import .bytes;
import .json_value;
import .equivalence;
import .work;
import .error;
namespace gs_expression;

// Typed register interpreter: PDF §§10,11,20. SQL truth tables:
// https://www.postgresql.org/docs/current/functions-logical.html
// Control flow, rather than eager function calls, implements CASE/COALESCE.
// Validation O(instructions + registers + input bytes + inputs).
// Execution O(admitted work),
// O(registers + caller arena) space. Every variable traversal shares one meter.
const TYPE: i32 = 1004;
const RANGE: i32 = 1005;
const CANCELLED: i32 = 1010;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const UNSUPPORTED: i32 = 1002;
const LOAD_CONSTANT: u16 = 1;
const LOAD_COLUMN: u16 = 2;
const LOAD_PARAMETER: u16 = 3;
const COPY: u16 = 4;
const ADD: u16 = 5;
const SUBTRACT: u16 = 6;
const MULTIPLY: u16 = 7;
const DIVIDE: u16 = 8;
const REMAINDER: u16 = 9;
const NEGATE: u16 = 10;
const EQUAL: u16 = 11;
const NOT_EQUAL: u16 = 12;
const LESS: u16 = 13;
const LESS_EQUAL: u16 = 14;
const GREATER: u16 = 15;
const GREATER_EQUAL: u16 = 16;
const IS_NULL: u16 = 17;
const IS_DISTINCT: u16 = 18;
const BOOLEAN_NOT: u16 = 19;
const BOOLEAN_AND: u16 = 20;
const BOOLEAN_OR: u16 = 21;
const CAST: u16 = 22;
const CALL: u16 = 23;
const JUMP: u16 = 24;
const BRANCH_TRUE: u16 = 25;
const BRANCH_FALSE: u16 = 26;
const BRANCH_NULL: u16 = 27;
const BRANCH_NOT_NULL: u16 = 28;
const RETURN: u16 = 29;

// Fixed core registry IDs. Literal scales/EXTRACT fields are immediate, not
// evaluated register arguments. LIKE immediate=0 omits ESCAPE, =1 uses c.
const FN_ABS: u16 = 1;
const FN_SIGN: u16 = 2;
const FN_ROUND: u16 = 3;
const FN_DECIMAL_DIV: u16 = 4;
const FN_LENGTH: u16 = 5;
const FN_OCTET_LENGTH: u16 = 6;
const FN_SUBSTRING: u16 = 7;
const FN_POSITION: u16 = 8;
const FN_LOWER: u16 = 9;
const FN_UPPER: u16 = 10;
const FN_TRIM: u16 = 11;
const FN_REPLACE: u16 = 12;
const FN_CONCAT: u16 = 13;
const FN_HEX: u16 = 14;
const FN_UNHEX: u16 = 15;
const FN_DATE_ADD_DAYS: u16 = 16;
const FN_DATE_DIFF_DAYS: u16 = 17;
const FN_TIMESTAMP_ADD_MICROS: u16 = 18;
const FN_TIMESTAMP_DIFF_MICROS: u16 = 19;
const FN_EXTRACT: u16 = 20;
const FN_CURRENT_TIMESTAMP: u16 = 21;
const FN_LIKE: u16 = 22;
const FN_JSON_VALID: u16 = 24;
const FN_JSON_EXISTS: u16 = 25;
const FN_JSON_TYPE: u16 = 26;
const FN_JSON_QUERY: u16 = 27;
const FN_JSON_VALUE_TEXT: u16 = 28;
const FN_JSON_VALUE_BIGINT: u16 = 29;
const FN_JSON_VALUE_DECIMAL: u16 = 30;
const FN_JSON_VALUE_DOUBLE: u16 = 31;
const FN_JSON_VALUE_BOOLEAN: u16 = 32;

struct Instruction {
    opcode: u16 = RETURN,
    descriptor: gs_value::Type = gs_value::Type {},
    destination: i64 = -1,
    a: i64 = -1,
    b: i64 = -1,
    c: i64 = -1,
    index: i64 = -1,
    target: i64 = -1,
    function_id: u16 = 0,
    immediate: i64 = 0
}
struct Program {
    instructions: const Instruction[:],
    register_types: const gs_value::Type[:],
    constants: const gs_value::Value[:],
    column_types: const gs_value::Type[:],
    parameter_types: const gs_value::Type[:]
}
// Deterministic utility input only. Live executions use execute_metered with a
// native polling context; this record is never advertised as an atomic bridge.
struct Cancellation { generation: u64 = 0, requested: bool = false }
struct Execution {
    remaining: u64 = 0,
    generation: u64 = 0,
    poll_interval: u64 = 1024
}
struct Result {
    status: i32 = 0,
    value: gs_value::Value = gs_value::Value {},
    pc: i64 = -1,
    instructions: u64 = 0,
    bytes_used: i64 = 0,
    subcode: u32 = 0
}
// Recursive callers keep values in their outer register pool and receive only
// completion metadata. Ordinary scalar callers materialize the borrowed result.
struct Completion {
    status: i32 = 0, value_register: i64 = -1, pc: i64 = -1,
    instructions: u64 = 0, bytes_used: i64 = 0, subcode: u32 = 0
}
fn materialize(completed: Completion, registers: const gs_value::Value[:]) -> Result {
    return Result { status: completed.status,
        value: if completed.status == 0 { registers[completed.value_register] } else { gs_value::Value {} },
        pc: completed.pc, instructions: completed.instructions, bytes_used: completed.bytes_used, subcode: completed.subcode };
}
// A deferred input is resolved only when control flow reaches LOAD_COLUMN.
// The resolver may borrow immutable storage valid for the entire invocation,
// or append to the supplied arena tail and report the occupied byte count.
// It must not retain that tail, overwrite earlier results, or return views into
// reusable callback/provider scratch. Native results must be copied first.
struct InputResult {
    status: i32 = 0,
    value: gs_value::Value = gs_value::Value {},
    bytes_used: i64 = 0
}
// A resolver may grow its caller's flat workspace while running a nested query.
// Separate return values preserve each backing origin; a record containing both
// spans would conservatively merge unrelated register/defined owners.
fn stable_registers<S>(source: S&, registers: gs_value::Value[:], defined: bool[:]) -> gs_value::Value[:], bool[:] {
    return registers,defined;
}
fn direct_input<C,F>(source: gs_work::Pure&, columns: const gs_value::Value[:], index: i64, arena: u8[:],
                     meter: gs_work::Meter&, context: C&) -> InputResult {
    return InputResult { value: columns[index] };
}
fn same(a: gs_value::Type, b: gs_value::Type) -> bool { return gs_cast::identical(a,b); }
fn boolean_type() -> gs_value::Type { return gs_value::Type { tag: gs_value::BOOLEAN }; }
fn numeric(tag: u16) -> bool { return tag == gs_value::BIGINT || tag == gs_value::DOUBLE || tag == gs_value::DECIMAL; }
fn bytes_type(tag: u16) -> bool { return tag == gs_value::TEXT || tag == gs_value::BLOB; }
fn register_id(program: Program, id: i64) -> bool { return id >= 0 && id < program.register_types.len; }
fn arguments(op: Instruction) -> i64 {
    if op.opcode == JUMP || op.opcode <= LOAD_PARAMETER { return 0; }
    if op.opcode == CALL {
        if op.function_id == FN_CURRENT_TIMESTAMP { return 0; }
        if op.function_id == FN_REPLACE || (op.function_id == FN_SUBSTRING && op.c != -1) ||
           (op.function_id == FN_LIKE && op.immediate == 1) { return 3; }
        if op.function_id == FN_DECIMAL_DIV || op.function_id == FN_SUBSTRING || op.function_id == FN_POSITION ||
           op.function_id == FN_CONCAT || (op.function_id >= FN_DATE_ADD_DAYS && op.function_id <= FN_TIMESTAMP_DIFF_MICROS) ||
           op.function_id == FN_LIKE || (op.function_id >= FN_JSON_EXISTS && op.function_id <= FN_JSON_VALUE_BOOLEAN) { return 2; }
        return 1;
    }
    if (op.opcode >= ADD && op.opcode <= REMAINDER) || (op.opcode >= EQUAL && op.opcode <= GREATER_EQUAL) ||
       op.opcode == IS_DISTINCT || op.opcode == BOOLEAN_AND || op.opcode == BOOLEAN_OR { return 2; }
    return 1;
}
fn call_type(op: Instruction, a: gs_value::Type, b: gs_value::Type, c: gs_value::Type) -> i32 {
    let id = op.function_id;
    let out = op.descriptor;
    var expected = gs_value::Type {};
    if id == FN_ABS || id == FN_SIGN {
        if !numeric(a.tag) { return TYPE; }
        expected = if id == FN_ABS { a } else { gs_value::Type {} };
    } else if id == FN_ROUND || id == FN_DECIMAL_DIV {
        if a.tag != gs_value::DECIMAL || (id == FN_DECIMAL_DIV && b.tag != gs_value::DECIMAL) ||
           op.immediate < 0 || op.immediate > 18 { return TYPE; }
        expected = gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: op.immediate as u8 };
    } else if id == FN_LENGTH || id == FN_OCTET_LENGTH || id == FN_SUBSTRING || id == FN_POSITION {
        if !bytes_type(a.tag) { return TYPE; }
        if id == FN_SUBSTRING && (b.tag != gs_value::BIGINT || (op.c != -1 && c.tag != gs_value::BIGINT)) { return TYPE; }
        if id == FN_POSITION && !same(a,b) { return TYPE; }
        expected = if id == FN_SUBSTRING { a } else { gs_value::Type {} };
    } else if id >= FN_LOWER && id <= FN_CONCAT {
        if a.tag != gs_value::TEXT || ((id == FN_REPLACE || id == FN_CONCAT) && !same(a,b)) ||
           (id == FN_REPLACE && !same(a,c)) { return TYPE; }
        expected = a;
    } else if id == FN_HEX || id == FN_UNHEX {
        if a.tag != (if id == FN_HEX { gs_value::BLOB } else { gs_value::TEXT }) { return TYPE; }
        expected = gs_builtin::descriptor(if id == FN_HEX { gs_value::TEXT } else { gs_value::BLOB });
    } else if id >= FN_DATE_ADD_DAYS && id <= FN_TIMESTAMP_DIFF_MICROS {
        let temporal = if id <= FN_DATE_DIFF_DAYS { gs_value::DATE } else { gs_value::TIMESTAMP };
        let difference = id == FN_DATE_DIFF_DAYS || id == FN_TIMESTAMP_DIFF_MICROS;
        if a.tag != temporal || b.tag != (if difference { temporal } else { gs_value::BIGINT }) { return TYPE; }
        expected = gs_builtin::descriptor(if difference { gs_value::BIGINT } else { temporal });
    } else if id == FN_EXTRACT {
        if (a.tag != gs_value::DATE && a.tag != gs_value::TIMESTAMP) || op.immediate < 1 || op.immediate > 7 ||
           (a.tag == gs_value::DATE && op.immediate > 3) { return TYPE; }
    } else if id == FN_CURRENT_TIMESTAMP { expected = gs_builtin::descriptor(gs_value::TIMESTAMP); }
    else if id == FN_LIKE {
        if a.tag != gs_value::TEXT || !same(a,b) || (op.immediate != 0 && op.immediate != 1) ||
           (op.immediate == 1 && !same(a,c)) { return TYPE; }
        expected = boolean_type();
    } else if id >= FN_JSON_VALID && id <= FN_JSON_VALUE_BOOLEAN {
        if a.tag != gs_value::TEXT || (id != FN_JSON_VALID && b.tag != gs_value::TEXT) || op.immediate != 0 { return TYPE; }
        if id == FN_JSON_VALUE_DECIMAL { return if out.tag == gs_value::DECIMAL && gs_value::valid_type(out) { 0 } else { TYPE }; }
        expected = gs_builtin::descriptor(if id == FN_JSON_VALID || id == FN_JSON_EXISTS || id == FN_JSON_VALUE_BOOLEAN {
            gs_value::BOOLEAN
        } else if id == FN_JSON_VALUE_BIGINT { gs_value::BIGINT }
        else if id == FN_JSON_VALUE_DOUBLE { gs_value::DOUBLE } else { gs_value::TEXT });
    } else { return MISUSE; }
    return if same(expected,out) { 0 } else { TYPE };
}
// Structural checks include unreachable instructions; scalar errors (such as
// zero division and bad casts) occur only when the instruction is executed.
fn validate_program(program: Program, execution: Execution&) -> i32 {
    var meter = gs_work::Meter { remaining: execution.remaining, interval: execution.poll_interval };
    var context = gs_work::Pure {};
    let status = validate_program(program,meter,context,gs_work::uninterrupted);
    execution.remaining = meter.remaining;
    return status;
}
fn validate_program<C,F>(program: Program, meter: gs_work::Meter&, context: C&) -> i32 {
    let count = program.instructions.len;
    if count == 0 { return MISUSE; }
    for descriptor in program.register_types {
        if !gs_work::spend(meter,context,1,F) { return meter.status; }
        if !gs_value::valid_type(descriptor) { return TYPE; }
    }
    for descriptor in program.column_types {
        if !gs_work::spend(meter,context,1,F) { return meter.status; }
        if !gs_value::valid_type(descriptor) { return TYPE; }
    }
    for descriptor in program.parameter_types {
        if !gs_work::spend(meter,context,1,F) { return meter.status; }
        if !gs_value::valid_type(descriptor) { return TYPE; }
    }
    for op in program.instructions {
        if !gs_work::spend(meter,context,1,F) { return meter.status; }
        if op.opcode < LOAD_CONSTANT || op.opcode > RETURN || !gs_value::valid_type(op.descriptor) { return MISUSE; }
        let argc = arguments(op);
        if (argc >= 1 && !register_id(program,op.a)) || (argc >= 2 && !register_id(program,op.b)) ||
           (argc >= 3 && !register_id(program,op.c)) { return MISUSE; }
        let control = op.opcode >= JUMP;
        if !control && (!register_id(program,op.destination) || !same(op.descriptor,program.register_types[op.destination])) { return MISUSE; }
        if op.opcode >= JUMP && op.opcode <= BRANCH_NOT_NULL && (op.target < 0 || op.target >= count) { return MISUSE; }
        var a = gs_value::Type {};
        var b = gs_value::Type {};
        var c = gs_value::Type {};
        if argc >= 1 { a = program.register_types[op.a]; }
        if argc >= 2 { b = program.register_types[op.b]; }
        if argc >= 3 { c = program.register_types[op.c]; }
        if op.opcode <= LOAD_PARAMETER {
            if op.index < 0 { return MISUSE; }
            var source = gs_value::Type {};
            if op.opcode == LOAD_CONSTANT {
                if op.index >= program.constants.len { return MISUSE; }
                source = program.constants[op.index].descriptor;
            } else if op.opcode == LOAD_COLUMN {
                if op.index >= program.column_types.len { return MISUSE; }
                source = program.column_types[op.index];
            } else {
                if op.index >= program.parameter_types.len { return MISUSE; }
                source = program.parameter_types[op.index];
            }
            if !same(source,op.descriptor) { return TYPE; }
        } else if op.opcode == COPY || op.opcode == RETURN {
            if !same(a,op.descriptor) { return TYPE; }
        } else if op.opcode >= ADD && op.opcode <= NEGATE {
            if !numeric(a.tag) || (op.opcode != NEGATE && a.tag != b.tag) { return TYPE; }
            var expected = a;
            if a.tag == gs_value::DECIMAL && op.opcode != NEGATE {
                if op.opcode == DIVIDE || op.opcode == REMAINDER { return UNSUPPORTED; }
                let scale: i64 = if op.opcode == MULTIPLY { a.scale + b.scale } else { if a.scale > b.scale { a.scale } else { b.scale } };
                if scale > 18 { return TYPE; }
                let ai: i64 = a.precision - a.scale;
                let bi: i64 = b.precision - b.scale;
                let precision = if op.opcode == MULTIPLY { a.precision as i64 + b.precision as i64 }
                    else { (if ai > bi { ai } else { bi }) + scale + 1 };
                expected = gs_value::Type { tag: gs_value::DECIMAL, precision: (if precision > 18 { 18 } else { precision }) as u8, scale: scale as u8 };
            }
            if !same(expected,op.descriptor) { return TYPE; }
        } else if (op.opcode >= EQUAL && op.opcode <= GREATER_EQUAL) || op.opcode == IS_DISTINCT {
            if a.tag != b.tag || (a.tag != gs_value::DECIMAL && !same(a,b)) || !same(op.descriptor,boolean_type()) { return TYPE; }
        } else if op.opcode == IS_NULL {
            if !same(op.descriptor,boolean_type()) { return TYPE; }
        } else if op.opcode >= BOOLEAN_NOT && op.opcode <= BOOLEAN_OR {
            if a.tag != gs_value::BOOLEAN || (argc == 2 && b.tag != gs_value::BOOLEAN) || !same(op.descriptor,boolean_type()) { return TYPE; }
        } else if op.opcode == CALL {
            let status = call_type(op,a,b,c);
            if status != 0 { return status; }
        } else if op.opcode == BRANCH_TRUE || op.opcode == BRANCH_FALSE {
            if a.tag != gs_value::BOOLEAN { return TYPE; }
        }
    }
    return 0;
}
fn arithmetic(op: Instruction, a: gs_value::Value, b: gs_value::Value) -> gs_value::ValueResult {
    var result = gs_value::Value { descriptor: op.descriptor };
    if a.is_null || (op.opcode != NEGATE && b.is_null) { return gs_value::ValueResult { value: result }; }
    if op.opcode == DIVIDE || op.opcode == REMAINDER {
        let zero = if b.descriptor.tag == gs_value::DOUBLE { b.real == 0.0 } else { b.integer == 0 };
        if zero { return gs_value::ValueResult { status: RANGE, subcode: gs_error::DIVIDE_BY_ZERO }; }
    }
    result.is_null = false;
    if a.descriptor.tag == gs_value::DOUBLE {
        result.real = if op.opcode == ADD { a.real + b.real } else if op.opcode == SUBTRACT { a.real - b.real }
            else if op.opcode == MULTIPLY { a.real * b.real } else if op.opcode == DIVIDE { a.real / b.real }
            else if op.opcode == REMAINDER { a.real % b.real } else { -a.real };
        if result.real == 0.0 { result.real = 0.0; }
    } else if a.descriptor.tag == gs_value::DECIMAL && op.opcode != NEGATE {
        let decimal = if op.opcode == ADD { goossql::decimal_add(gs_cast::decimal(a),gs_cast::decimal(b)) }
            else if op.opcode == SUBTRACT { goossql::decimal_sub(gs_cast::decimal(a),gs_cast::decimal(b)) }
            else { goossql::decimal_mul(gs_cast::decimal(a),gs_cast::decimal(b)) };
        if decimal.status != 0 { return gs_value::ValueResult { status: decimal.status }; }
        result.integer = decimal.value.coefficient;
    } else {
        let integer = if op.opcode == ADD { goossql::bigint_add(a.integer,b.integer) }
            else if op.opcode == SUBTRACT { goossql::bigint_sub(a.integer,b.integer) }
            else if op.opcode == MULTIPLY { goossql::bigint_mul(a.integer,b.integer) }
            else if op.opcode == DIVIDE { goossql::bigint_div(a.integer,b.integer) }
            else if op.opcode == REMAINDER { goossql::bigint_rem(a.integer,b.integer) } else { goossql::bigint_neg(a.integer) };
        if integer.status != 0 { return gs_value::ValueResult { status: integer.status }; }
        result.integer = integer.value;
    }
    return gs_value::ValueResult { status: gs_value::validate(result), value: result };
}
fn predicate<C,F>(opcode: u16, a: gs_value::Value, b: gs_value::Value,
                  meter: gs_work::Meter&, context: C&) -> gs_value::ValueResult {
    var result = gs_value::Value { descriptor: boolean_type() };
    if opcode == IS_NULL { result.is_null = false; result.integer = if a.is_null { 1 } else { 0 }; }
    else if opcode == BOOLEAN_NOT { result.is_null = a.is_null; result.integer = if a.integer == 0 { 1 } else { 0 }; }
    else if opcode == BOOLEAN_AND || opcode == BOOLEAN_OR {
        let decisive = if opcode == BOOLEAN_AND { 0 } else { 1 };
        if (!a.is_null && a.integer == decisive) || (!b.is_null && b.integer == decisive) {
            result.is_null = false; result.integer = decisive;
        } else if !a.is_null && !b.is_null { result.is_null = false; result.integer = 1 - decisive; }
    } else if opcode == IS_DISTINCT && (a.is_null || b.is_null) {
        result.is_null = false; result.integer = if a.is_null != b.is_null { 1 } else { 0 };
    } else if !a.is_null && !b.is_null {
        let order = gs_equivalence::compare_metered(a,b,meter,context,F);
        if order.status != 0 { return gs_value::ValueResult { status: order.status }; }
        let truth = if opcode == EQUAL { order.order == 0 } else if opcode == NOT_EQUAL || opcode == IS_DISTINCT { order.order != 0 }
            else if opcode == LESS { order.order < 0 } else if opcode == LESS_EQUAL { order.order <= 0 }
            else if opcode == GREATER { order.order > 0 } else { order.order >= 0 };
        result.is_null = false; result.integer = if truth { 1 } else { 0 };
    }
    return gs_value::ValueResult { value: result };
}
fn call<C,F>(op: Instruction, a: gs_value::Value, b: gs_value::Value, c: gs_value::Value,
        output: u8[:], meter: gs_work::Meter&, context: C&, json_workspace: gs_json::Budget?,
        clock: const gs_builtin::StatementClock&) -> gs_value::ValueResult {
    let id = op.function_id;
    if id >= FN_JSON_VALID && id <= FN_JSON_VALUE_BOOLEAN {
        return json_call(op,a,b,output,meter,context,json_workspace,F);
    }
    if id == FN_ABS { return gs_builtin::abs_metered(a,meter,context,F); }
    if id == FN_SIGN { return gs_builtin::sign_metered(a,meter,context,F); }
    if id == FN_ROUND { return gs_builtin::round_metered(a,op.immediate,meter,context,F); }
    if id == FN_DECIMAL_DIV { return gs_builtin::decimal_div_metered(a,b,op.immediate,meter,context,F); }
    if id == FN_LENGTH { return gs_builtin::length_metered(a,meter,context,F); }
    if id == FN_OCTET_LENGTH { return gs_builtin::octet_length_metered(a,meter,context,F); }
    if id == FN_SUBSTRING {
        let count = if op.c == -1 { gs_value::Value { is_null: false, integer: 9223372036854775807 } } else { c };
        return gs_builtin::substring_metered(a,b,count,meter,context,F);
    }
    if id == FN_POSITION { return gs_builtin::position_metered(a,b,meter,context,F); }
    if id == FN_LOWER { return gs_builtin::lower_metered(a,output,meter,context,F); }
    if id == FN_UPPER { return gs_builtin::upper_metered(a,output,meter,context,F); }
    if id == FN_TRIM { return gs_builtin::trim_metered(a,meter,context,F); }
    if id == FN_REPLACE { return gs_builtin::replace_metered(a,b,c,output,meter,context,F); }
    if id == FN_CONCAT { return gs_builtin::concat_metered(a,b,output,meter,context,F); }
    if id == FN_HEX { return gs_builtin::hex_metered(a,output,meter,context,F); }
    if id == FN_UNHEX { return gs_builtin::unhex_metered(a,output,meter,context,F); }
    if id == FN_DATE_ADD_DAYS { return gs_builtin::date_add_days_metered(a,b,meter,context,F); }
    if id == FN_DATE_DIFF_DAYS { return gs_builtin::date_diff_days_metered(a,b,meter,context,F); }
    if id == FN_TIMESTAMP_ADD_MICROS { return gs_builtin::timestamp_add_micros_metered(a,b,meter,context,F); }
    if id == FN_TIMESTAMP_DIFF_MICROS { return gs_builtin::timestamp_diff_micros_metered(a,b,meter,context,F); }
    if id == FN_EXTRACT { return gs_builtin::extract_metered(op.immediate as u8,a,meter,context,F); }
    if id == FN_CURRENT_TIMESTAMP { return gs_builtin::current_timestamp_metered(clock,meter,context,F); }
    if id == FN_LIKE {
        var work = gs_builtin::Work { remaining: 18446744073709551615 };
        return gs_builtin::like_metered(a,b,c,op.immediate == 1,output,work,meter,context,F);
    }
    return gs_value::ValueResult { status: MISUSE };
}
// A decoded JSON string is copied once into the VM arena. Other text either
// borrows the original document or is static, so no result owns scratch bytes.
fn json_call<C,F>(op: Instruction, a: gs_value::Value, b: gs_value::Value, output: u8[:],
             meter: gs_work::Meter&, context: C&, budget: gs_json::Budget?) -> gs_value::ValueResult {
    defer gs_json::release(budget);
    return evaluate_json(op,a,b,output,meter,context,budget,F);
}
fn evaluate_json<C,F>(op: Instruction, a: gs_value::Value, b: gs_value::Value, output: u8[:],
             meter: gs_work::Meter&, context: C&, budget: gs_json::Budget?) -> gs_value::ValueResult {
    var workspace = gs_json::JsonWorkspace { budget: budget };
    let limits = gs_json::JsonLimits {};
    let id = op.function_id;
    let document = a.bytes;
    let pointer = b.bytes;
    let document_is_null = a.is_null;
    let pointer_is_null = b.is_null;
    var selected = gs_json::JsonResult {};
    var converted = gs_value::ValueResult {};
    if id == FN_JSON_VALUE_DECIMAL {
        converted = gs_json_value::json_value_decimal_metered(document,pointer,workspace,op.descriptor.precision,
            op.descriptor.scale,limits,document_is_null,pointer_is_null,meter,context,F);
    } else if id == FN_JSON_VALUE_DOUBLE {
        converted = gs_json_value::json_value_double_metered(document,pointer,workspace,limits,document_is_null,pointer_is_null,meter,context,F);
    } else {
        selected = if id == FN_JSON_VALID { gs_json::json_valid_metered(document,workspace,limits,document_is_null,meter,context,F) }
            else if id == FN_JSON_EXISTS { gs_json::json_exists_metered(document,pointer,workspace,limits,document_is_null,pointer_is_null,meter,context,F) }
            else if id == FN_JSON_VALUE_TEXT { gs_json::json_value_text_metered(document,pointer,workspace,limits,document_is_null,pointer_is_null,meter,context,F) }
            else if id == FN_JSON_VALUE_BIGINT { gs_json::json_value_bigint_metered(document,pointer,workspace,limits,document_is_null,pointer_is_null,meter,context,F) }
            else if id == FN_JSON_VALUE_BOOLEAN { gs_json::json_value_boolean_metered(document,pointer,workspace,limits,document_is_null,pointer_is_null,meter,context,F) }
            else { gs_json::json_query_metered(document,pointer,workspace,limits,document_is_null,pointer_is_null,meter,context,F) };
        converted.status = selected.status;
        converted.subcode = selected.subcode as u32;
        converted.value = gs_value::Value { descriptor: op.descriptor, is_null: selected.is_null };
        if selected.status == 0 && !selected.is_null {
            if id == FN_JSON_VALID || id == FN_JSON_EXISTS || id == FN_JSON_VALUE_BOOLEAN {
                converted.value.integer = if selected.boolean { 1 } else { 0 };
            } else if id == FN_JSON_VALUE_BIGINT { converted.value.integer = selected.integer; }
            else if id == FN_JSON_TYPE { converted.value.bytes = gs_json::type_name(selected.kind); }
            else if id == FN_JSON_QUERY { converted.value.bytes = document[selected.start..selected.end]; }
            else {
                let size = selected.end - selected.start;
                if size > output.len { converted.status = LIMIT; }
                else {
                    for i in size {
                        if !gs_work::spend(meter,context,1,F) { return gs_value::ValueResult { status: meter.status }; }
                        output[i] = workspace.text[selected.start + i];
                    }
                    converted.value.bytes = output[..size];
                }
            }
        }
    }
    return converted;
}
fn byte_length(value: gs_value::Value) -> i64 { return if !value.is_null && bytes_type(value.descriptor.tag) { value.bytes.len } else { 0 }; }
fn validate_inputs<C,F>(values: const gs_value::Value[:], arena: u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    for value in values {
        let length = byte_length(value);
        if length > gs_value::MAX_VALUE_BYTES { return LIMIT; }
        let status = gs_value::validate_metered(value,meter,context,F);
        if status != 0 { return status; }
        if length > 0 {
            let aliased = gs_bytes::overlaps_metered(arena,value.bytes,meter,context,F);
            if meter.status != 0 { return meter.status; }
            if aliased { return MISUSE; }
        }
    }
    return 0;
}
// Registers/defined are scratch and must be distinct from immutable input
// arrays. Arena is an append-only value lifetime region; no live result is
// overwritten, including across jumps. Reset the entire workspace per call.
// One shared meter admits actual validation, byte traversal, and VM backedges;
// cancellation never relies on sampled token fields or payload precharging.
fn execute(program: Program, columns: const gs_value::Value[:], parameters: const gs_value::Value[:],
           registers: gs_value::Value[:], defined: bool[:], arena: u8[:], execution: Execution&,
           cancellation: const Cancellation&, json_workspace: gs_json::Budget?,
           clock: const gs_builtin::StatementClock&) -> Result {
    if cancellation.requested || cancellation.generation != execution.generation { return Result { status: CANCELLED }; }
    var meter = gs_work::Meter { remaining: execution.remaining, interval: execution.poll_interval };
    var context = gs_work::Pure {};
    let result = execute_metered(program,columns,parameters,registers,defined,arena,meter,context,json_workspace,clock,gs_work::uninterrupted);
    execution.remaining = meter.remaining;
    return result;
}
fn execute_metered<C,F>(program: Program, columns: const gs_value::Value[:], parameters: const gs_value::Value[:],
           registers: gs_value::Value[:], defined: bool[:], arena: u8[:], meter: gs_work::Meter&,
           context: C&, json_workspace: gs_json::Budget?,
           clock: const gs_builtin::StatementClock&) -> Result {
    var source = gs_work::Pure {};
    let completed = execute_inputs_metered(program.instructions,program.register_types,program.constants,
        program.column_types,program.parameter_types,columns,parameters,registers,defined,arena,meter,context,
        source,false,true,json_workspace,clock,F,direct_input,stable_registers);
    return materialize(completed,registers);
}
// Relational operands (including correlated scalar subqueries and host calls)
// remain behind the VM's branch instructions. Source rows must already satisfy
// their producer's batch/storage contract; each reached deferred result is
// independently domain-checked here. Resolver work uses this same meter/poller.
// Read(source,columns,index,arena_tail,meter,context,Poll) -> InputResult.
fn execute_resolved_metered<C,F,S,Read>(program: Program, parameters: const gs_value::Value[:],
           registers: gs_value::Value[:], defined: bool[:], arena: u8[:], meter: gs_work::Meter&,
           context: C&, source: S&, json_workspace: gs_json::Budget?,
           clock: const gs_builtin::StatementClock&) -> Result {
    let completed = execute_resolved_into_metered(program.instructions,program.register_types,program.constants,
        program.column_types,program.parameter_types,parameters,registers,defined,arena,meter,context,
        source,json_workspace,clock,F,Read,stable_registers);
    return materialize(completed,registers);
}
// Metadata and borrowed literal values have independent owners. Keep their
// spans separate through the recursive driver instead of merging their roots
// in a Program holder; only validation needs the combined read-only record.
fn execute_resolved_into_metered<C,F,S,Read,Refresh>(instructions: const Instruction[:],
           register_types: const gs_value::Type[:], constants: const gs_value::Value[:],
           column_types: const gs_value::Type[:], parameter_types: const gs_value::Type[:],
           parameters: const gs_value::Value[:],
           registers: gs_value::Value[:], defined: bool[:], arena: u8[:], meter: gs_work::Meter&,
           context: C&, source: S&, json_workspace: gs_json::Budget?,
           clock: const gs_builtin::StatementClock&, validate_static: bool = true) -> Completion {
    // Empty columns borrow the caller's register owner, not a younger local
    // zero-array. Both resolver branches therefore preserve valid VM origins.
    return execute_inputs_metered(instructions,register_types,constants,column_types,parameter_types,
        registers[..0],parameters,registers,defined,arena,meter,context,
        source,true,validate_static,json_workspace,clock,F,Read,Refresh);
}
// Keep register writes outside the input resolver's recursive call cycle.
// Resolvers may run nested queries; borrowed operands are passed down here,
// never retained in the resolver's cycle-local temporaries.
fn store_instruction(op: Instruction, value: gs_value::ValueResult,
        registers: gs_value::Value[:], defined: bool[:]) -> i32 {
    if value.status != 0 { return value.status; }
    if !same(value.value.descriptor,op.descriptor) { return TYPE; }
    registers[op.destination] = gs_value::Value { descriptor: value.value.descriptor, is_null: value.value.is_null,
        integer: value.value.integer, real: value.value.real, bytes: value.value.bytes };
    defined[op.destination] = true;
    return 0;
}
fn accept_input<C,F>(op: Instruction, input: InputResult, available: i64, deferred: bool,
        registers: gs_value::Value[:], defined: bool[:], meter: gs_work::Meter&, context: C&) -> Result {
    if input.status != 0 { return Result { status: input.status }; }
    if input.bytes_used < 0 || input.bytes_used > available { return Result { status: MISUSE }; }
    if deferred {
        let checked = gs_value::validate_metered(input.value,meter,context,F);
        if checked != 0 { return Result { status: checked }; }
    }
    let status = store_instruction(op,gs_value::ValueResult { value: input.value },registers,defined);
    return Result { status: status, bytes_used: input.bytes_used };
}
fn execute_instruction<C,F>(op: Instruction, constants: const gs_value::Value[:], parameters: const gs_value::Value[:],
        registers: gs_value::Value[:], defined: bool[:], arena: u8[:],
        meter: gs_work::Meter&, context: C&, json_workspace: gs_json::Budget?,
        clock: const gs_builtin::StatementClock&) -> Result {
    // Store each typed result at its producing boundary. Accumulating all
    // opcode results in one mutable holder needlessly merges borrowed origins.
    if op.opcode == LOAD_CONSTANT {
        return Result { status: store_instruction(op,gs_value::ValueResult { value: constants[op.index] },registers,defined) };
    }
    if op.opcode == LOAD_PARAMETER {
        return Result { status: store_instruction(op,gs_value::ValueResult { value: parameters[op.index] },registers,defined) };
    }
    let argc = arguments(op);
    let a .= registers[if argc >= 1 { op.a } else { 0 }];
    if op.opcode == COPY {
        return Result { status: store_instruction(op,gs_value::ValueResult { value: a },registers,defined) };
    }
    if op.opcode >= ADD && op.opcode <= NEGATE {
        let b .= registers[if op.opcode == NEGATE { 0 } else { op.b }];
        let value = arithmetic(op,a,b);
        return Result { status: store_instruction(op,value,registers,defined), subcode: value.subcode };
    }
    if op.opcode >= EQUAL && op.opcode <= BOOLEAN_OR {
        let b .= registers[if argc >= 2 { op.b } else { 0 }];
        return Result { status: store_instruction(op,predicate(op.opcode,a,b,meter,context,F),registers,defined) };
    }
    if op.opcode == CAST {
        let converted = gs_cast::cast_metered(a,op.descriptor,arena,meter,context,F);
        let used = if converted.status == 0 && !a.is_null && op.descriptor.tag == gs_value::TEXT && !bytes_type(a.descriptor.tag) {
            converted.required
        } else { 0 };
        return Result { status: store_instruction(op,gs_value::ValueResult { converted.status,converted.value },registers,defined),
            bytes_used: used, subcode: converted.subcode };
    }
    if op.opcode == CALL {
        let b .= registers[if argc >= 2 { op.b } else { 0 }];
        let c .= registers[if argc >= 3 { op.c } else { 0 }];
        let value = call(op,a,b,c,arena,meter,context,json_workspace,clock,F);
        let id = op.function_id;
        let used = if value.status == 0 && !value.value.is_null && (id == FN_LOWER || id == FN_UPPER || id == FN_REPLACE ||
            id == FN_CONCAT || id == FN_HEX || id == FN_UNHEX || id == FN_JSON_VALUE_TEXT) { value.value.bytes.len } else { 0 };
        return Result { status: store_instruction(op,value,registers,defined), bytes_used: used, subcode: value.subcode };
    }
    return Result { status: MISUSE };
}
fn execute_inputs_metered<C,F,S,Read,Refresh>(instructions: const Instruction[:],
           register_types: const gs_value::Type[:], constants: const gs_value::Value[:],
           column_types: const gs_value::Type[:], parameter_types: const gs_value::Type[:],
           columns: const gs_value::Value[:], parameters: const gs_value::Value[:],
           initial_registers: gs_value::Value[:], initial_defined: bool[:],
           arena: u8[:], meter: gs_work::Meter&, context: C&, source: S&, deferred: bool, validate_static: bool,
           json_workspace: gs_json::Budget?, clock: const gs_builtin::StatementClock&) -> Completion {
    var registers = initial_registers; var defined = initial_defined;
    if !gs_work::poll(meter,context,F) { return Completion { status: meter.status }; }
    if registers.len != register_types.len ||
       defined.len != registers.len || (!deferred && columns.len != column_types.len) || parameters.len != parameter_types.len ||
       arena.len > gs_value::MAX_ROW_BYTES { return Completion { status: MISUSE }; }
    // The relational cursor may have checked its pinned, immutable program and
    // literals already. Parameters, scratch shape and reached results are still
    // checked across every call, including on nested evaluation.
    if validate_static {
        var status = validate_program(Program { instructions: instructions, register_types: register_types,
            constants: constants, column_types: column_types, parameter_types: parameter_types },meter,context,F);
        if status != 0 { return Completion { status: status }; }
        status = validate_inputs(constants,arena,meter,context,F);
        if status != 0 { return Completion { status: status }; }
    }
    if !deferred {
        let status = validate_inputs(columns,arena,meter,context,F);
        if status != 0 { return Completion { status: status }; }
        for i in columns.len {
            if !gs_work::spend(meter,context,1,F) { return Completion { status: meter.status }; }
            if !same(columns[i].descriptor,column_types[i]) { return Completion { status: TYPE }; }
        }
    }
    let status = validate_inputs(parameters,arena,meter,context,F);
    if status != 0 { return Completion { status: status }; }
    for i in parameters.len {
        if !gs_work::spend(meter,context,1,F) { return Completion { status: meter.status }; }
        if !same(parameters[i].descriptor,parameter_types[i]) { return Completion { status: TYPE }; }
    }
    for i in defined.len {
        if !gs_work::spend(meter,context,1,F) { return Completion { status: meter.status }; }
        defined[i] = false;
    }
    var result = Completion { pc: 0 };
    loop {
        if result.pc < 0 || result.pc >= instructions.len { result.status = MISUSE; return result; }
        if !gs_work::spend(meter,context,1,F) { result.status = meter.status; return result; }
        let op = instructions[result.pc];
        let argc = arguments(op);
        if (argc >= 1 && !defined[op.a]) || (argc >= 2 && !defined[op.b]) || (argc >= 3 && !defined[op.c]) {
            result.status = MISUSE; return result;
        }
        result.instructions += 1;
        if op.opcode == JUMP { result.pc = op.target; continue; }
        let a .= registers[if argc >= 1 { op.a } else { 0 }];
        if op.opcode == RETURN { result.value_register = op.a; return result; }
        if op.opcode >= BRANCH_TRUE && op.opcode <= BRANCH_NOT_NULL {
            let take = (op.opcode == BRANCH_TRUE && !a.is_null && a.integer == 1) ||
                (op.opcode == BRANCH_FALSE && !a.is_null && a.integer == 0) ||
                (op.opcode == BRANCH_NULL && a.is_null) || (op.opcode == BRANCH_NOT_NULL && !a.is_null);
            result.pc = if take { op.target } else { result.pc + 1 };
            continue;
        }
        let executed = if op.opcode == LOAD_COLUMN {
            let input = Read(source,columns,op.index,arena[result.bytes_used..],meter,context,F);
            let register_count = registers.len; let defined_count = defined.len;
            let refreshed_registers, refreshed_defined = Refresh(source,registers,defined);
            registers = refreshed_registers; defined = refreshed_defined;
            if registers.len != register_count || defined.len != defined_count { result.status = MISUSE; return result; }
            accept_input(op,input,arena.len - result.bytes_used,deferred,registers,defined,meter,context,F)
        } else {
            execute_instruction(op,constants,parameters,registers,defined,arena[result.bytes_used..],
                meter,context,json_workspace,clock,F)
        };
        result.bytes_used += executed.bytes_used;
        if executed.status != 0 { result.status = executed.status; result.subcode = executed.subcode; return result; }
        result.pc += 1;
    }
}
