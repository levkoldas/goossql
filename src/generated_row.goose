import .schema_program;
import .error;
namespace gs_generated_row;

// Iterative three-colour DFS, no recursive native stack or allocated edge list.
// https://www.boost.org/doc/libs/latest/libs/graph/doc/topological_sort.html
// Code scans provide dependency edges from LOAD_COLUMN; order preparation is
// O(columns + targets + instructions), O(columns + targets) caller scratch.
// Each target program is immutable and prepared through schema_compile.
const CONSTRAINT: i32 = 1006;
struct Target { column: i64 = -1, program: gs_schema_program::Handle = gs_schema_program::Handle {} }
struct Node { program: i64 = -1, parent: i64 = -1, instruction: i64 = 0, colour: u8 = 0 }
struct Prepared { status: i32 = 0, subcode: u32 = 0, target: i64 = -1, registers: i64 = 0 }
struct Evaluation { status: i32 = 0, target: i64 = -1, bytes_used: i64 = 0, subcode: u32 = 0 }
fn order_metered<C,Poll>(pool: gs_schema_program::Pool&, broker: gs_memory::Broker&, targets: const Target[:], columns: i64,
    mapping: i64[:], nodes: Node[:], order: i64[:], meter: gs_work::Meter&, context: C&) -> Prepared {
    if !gs_work::poll(meter,context,Poll) { return Prepared { status: meter.status }; }
    if columns < 0 || columns > 1024 || targets.len > columns || mapping.len != columns ||
       nodes.len != targets.len || order.len != targets.len { return Prepared { status: gs_memory::MISUSE }; }
    var result = Prepared {};
    for i in mapping.len {
        if !gs_work::spend(meter,context,1,Poll) { return Prepared { status: meter.status }; }
        mapping[i] = -1;
    }
    for i in targets.len {
        if !gs_work::spend(meter,context,1,Poll) { return Prepared { status: meter.status }; }
        let target = targets[i]; let program = gs_schema_program::index(pool,broker,target.program);
        if target.column < 0 || target.column >= columns || mapping[target.column] >= 0 || program < 0 {
            return Prepared { status: gs_memory::MISUSE, target: i };
        }
        let code: const gs_expression::Program& = pool.contexts[program].program;
        if code.column_types.len != columns || code.parameter_types.len != 0 { return Prepared { status: gs_memory::MISUSE, target: i }; }
        mapping[target.column] = i; nodes[i] = Node { program: program };
        if code.register_types.len > result.registers { result.registers = code.register_types.len; }
    }
    var emitted: i64 = 0;
    for root in targets.len {
        if nodes[root].colour != 0 { continue; }
        nodes[root].colour = 1; var current = root;
        while current >= 0 {
            if !gs_work::spend(meter,context,1,Poll) { return Prepared { status: meter.status, target: current }; }
            let node .= nodes[current]; let code = pool.contexts[node.program].program.instructions;
            if node.instruction == code.len {
                node.colour = 2; order[emitted] = current; emitted += 1; current = node.parent; continue;
            }
            let instruction = code[node.instruction]; node.instruction += 1;
            if instruction.opcode != gs_expression::LOAD_COLUMN { continue; }
            if instruction.index < 0 || instruction.index >= columns { return Prepared { status: gs_memory::MISUSE, target: current }; }
            let dependency = mapping[instruction.index]; if dependency < 0 { continue; }
            if nodes[dependency].colour == 1 { return Prepared { status: CONSTRAINT, subcode: gs_error::GENERATED_CYCLE, target: current }; }
            if nodes[dependency].colour == 0 {
                nodes[dependency].parent = current; nodes[dependency].colour = 1; current = dependency;
            }
        }
    }
    assert(emitted == targets.len); return result;
}
// order must be the immutable successful output of order_metered. Row inputs
// already contain decoded physical fields/defaults. Call this with virtual-only
// targets for reads, or all generated targets for insert/update/rewrite.
// Earlier expression bytes occupy arena prefixes; later VMs receive only the
// remaining tail, so dependencies never overwrite a prior generated value.
fn evaluate_metered<C,Poll>(pool: gs_schema_program::Pool&, broker: gs_memory::Broker&, targets: const Target[:], order: const i64[:],
    row: gs_value::Value[:], registers: gs_value::Value[:], defined: bool[:], arena: u8[:], json: gs_json::Budget?,
    clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&) -> Evaluation {
    if !gs_work::poll(meter,context,Poll) { return Evaluation { status: meter.status }; }
    if order.len != targets.len { return Evaluation { status: gs_memory::MISUSE }; }
    let parameters: const gs_value::Value[:] = row[..0]; var used: i64 = 0;
    for index in order {
        if !gs_work::spend(meter,context,1,Poll) { return Evaluation { status: meter.status }; }
        if index < 0 || index >= targets.len { return Evaluation { status: gs_memory::MISUSE }; }
        let target = targets[index]; let program = gs_schema_program::index(pool,broker,target.program);
        if program < 0 || target.column < 0 || target.column >= row.len { return Evaluation { status: gs_memory::MISUSE, target: index }; }
        let code: const gs_expression::Program& = pool.contexts[program].program;
        if code.column_types.len != row.len || code.parameter_types.len != 0 { return Evaluation { status: gs_memory::MISUSE, target: index }; }
        if code.register_types.len > registers.len || code.register_types.len > defined.len {
            return Evaluation { status: gs_memory::LIMIT, target: index };
        }
        let result = gs_expression::execute_metered(code,row,parameters,registers[..code.register_types.len],defined[..code.register_types.len],
            arena[used..],meter,context,json,clock,Poll);
        if result.status != 0 { return Evaluation { status: result.status, target: index, subcode: result.subcode }; }
        if !gs_cast::identical(result.value.descriptor,code.column_types[target.column]) { return Evaluation { status: gs_memory::MISUSE, target: index }; }
        used += result.bytes_used; row[target.column] = result.value;
    }
    return Evaluation { bytes_used: used };
}
