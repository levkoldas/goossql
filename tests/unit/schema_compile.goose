import goossql from "../../src";
import goossql.schema_compile;

const NO_BINDINGS: gs_schema_compile::Binding[0] = [];
const NO_VALUES: gs_value::Value[0] = [];
fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn truth(value: bool) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false, integer: if value { 1 } else { 0 } };
}
fn literal(value: gs_value::Value, atoms: u8[:], used: i64&) -> gs_schema_expression::Node {
    let size = gs_schema_expression::default_size(value); assert(size.status == 0 && size.bytes <= atoms.len - used);
    let start = used; assert(gs_schema_expression::encode_default(value,atoms[start..start + size.bytes]) == 0); used += size.bytes;
    return gs_schema_expression::Node { descriptor: value.descriptor, atom: start, atom_length: size.bytes };
}
fn column(atoms: u8[:], used: i64&, descriptor: gs_value::Type, scope: u16 = 0) -> gs_schema_expression::Node {
    let start = used; used += 24; assert(used <= atoms.len);
    gs_page::write_u64(atoms,start,16); gs_page::write_u64(atoms,start + 8,7); gs_page::write_u16(atoms,start + 16,scope);
    return gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, descriptor: descriptor, atom: start, atom_length: 24 };
}
fn operation(atoms: u8[:], used: i64&, opcode: u16, operator_id: u16, descriptor: gs_value::Type, children: i64, count: i64) -> gs_schema_expression::Node {
    let start = used; used += 2; assert(used <= atoms.len); gs_page::write_u16(atoms,start,operator_id);
    return gs_schema_expression::Node { opcode: opcode, descriptor: descriptor, children: children, child_count: count, atom: start, atom_length: 2 };
}
fn run(tree: gs_schema_expression::Tree, bindings: const gs_schema_compile::Binding[:], inputs: const gs_value::Value[:], expected: gs_value::Value,
    runtime_status: i32 = 0, prepare_status: i32 = 0) {
    var wire: u8[4096] = [0;4096]; let encoded = gs_schema_expression::encode(tree,wire); assert(encoded.status == 0);
    let need = gs_schema_compile::requirements(wire[..encoded.bytes],bindings.len); assert(need.status == 0);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9501,0) == 0);
    var owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,need.bytes,lease).status == 0);
    {
        var workspace = gs_schema_compile::Workspace {}; var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
        let prepared = gs_schema_compile::prepare(wire[..encoded.bytes],bindings,workspace,ast,plan,broker,lease);
        if prepared.status != prepare_status { print("schema preparation status=",prepared.status," expected=",prepare_status," node=",prepared.node); }
        assert(prepared.status == prepare_status);
        if prepared.status == 0 {
            // Execution must not borrow encoded schema constants after lowering.
            for &byte in wire[..encoded.bytes] { byte = 0; }
            var constants: gs_value::Value[64] = [gs_value::Value {};64]; assert(plan.constants.len <= constants.len);
            let program, materialized = gs_binder::materialize(plan,0,constants[..plan.constants.len]); assert(materialized == 0);
            var registers: gs_value::Value[128] = [gs_value::Value {};128]; var defined: bool[128] = [false;128];
            var arena: u8[8192] = [0;8192]; var execution = gs_expression::Execution { remaining: 1000000, generation: 1 };
            let cancellation = gs_expression::Cancellation { generation: 1 }; var json = gs_json::JsonWorkspace {};
            let clock = gs_builtin::StatementClock { initialized: true };
            assert(program.register_types.len <= registers.len);
            let result = gs_expression::execute(program,inputs,NO_VALUES,registers[..program.register_types.len],defined[..program.register_types.len],arena,execution,cancellation,json,clock);
            if result.status != runtime_status { print("schema execution status=",result.status," expected=",runtime_status); }
            assert(result.status == runtime_status);
            if result.status == 0 {
                assert(gs_cast::identical(result.value.descriptor,expected.descriptor) && result.value.is_null == expected.is_null);
                if !expected.is_null {
                    let compared = gs_equivalence::compare(result.value,expected); assert(compared.status == 0 && compared.order == 0);
                }
            }
        } else { assert(plan.expressions.len == 0); }
    }
    assert(gs_host::release(broker,lease) == 0 && gs_memory::close(broker,owner) == 0);
}
fn stable_columns() {
    var atoms: u8[256] = [0;256]; var used: i64 = 0;
    let a = literal(integer(7),atoms,used); let b = column(atoms,used,gs_value::Type {});
    let add = operation(atoms,used,gs_schema_expression::BINARY,gs_expression::ADD,gs_value::Type {},0,2);
    let nodes = [a,b,add]; let edges = [0 as u32,1];
    let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..used], root_index: 2 };
    let bindings = [gs_schema_compile::Binding { object_id: 16, column_id: 7 }];
    run(tree,bindings,[integer(5)],integer(12));
    let wrong_scope = [gs_schema_compile::Binding { object_id: 16, column_id: 7, scope: 1 }];
    run(tree,wrong_scope,[integer(5)],integer(0),0,gs_schema_expression::CORRUPT);
    let wrong_type = [gs_schema_compile::Binding { object_id: 16, column_id: 7, descriptor: gs_builtin::descriptor(gs_value::TEXT) }];
    run(tree,wrong_type,NO_VALUES,integer(0),0,gs_schema_expression::CORRUPT);
}
fn lazy_case() {
    for chosen in 2 {
        var atoms: u8[256] = [0;256]; var used: i64 = 0;
        let condition = literal(truth(chosen == 0),atoms,used);
        let one = literal(integer(1),atoms,used); let zero = literal(integer(0),atoms,used);
        let divide = operation(atoms,used,gs_schema_expression::BINARY,gs_expression::DIVIDE,gs_value::Type {},0,2);
        var seven = literal(integer(7),atoms,used); seven.children = 2;
        let nodes = [condition,one,zero,divide,seven,gs_schema_expression::Node { opcode: gs_schema_expression::CASE, children: 2, child_count: 3 }];
        let edges = [1 as u32,2,0,4,3];
        let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..used], root_index: 5 };
        run(tree,NO_BINDINGS,NO_VALUES,integer(7),if chosen == 0 { 0 } else { gs_value::RANGE });
    }
}
fn lazy_coalesce() {
    for missing in 2 {
        var atoms: u8[256] = [0;256]; var used: i64 = 0;
        let first = literal(if missing == 0 { integer(7) } else { gs_value::Value {} },atoms,used);
        let bad = literal(gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::TEXT), is_null: false, bytes: "bad" },atoms,used);
        let cast_atom = used; gs_value::encode_type(gs_value::Type {},atoms[used..used + 8]); used += 8;
        let nodes = [first,bad,gs_schema_expression::Node { opcode: gs_schema_expression::CAST, children: 0, child_count: 1, atom: cast_atom, atom_length: 8 },
            gs_schema_expression::Node { opcode: gs_schema_expression::COALESCE, children: 1, child_count: 2 }];
        let edges = [1 as u32,0,2];
        let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..used], root_index: 3 };
        run(tree,NO_BINDINGS,NO_VALUES,integer(7),if missing == 0 { 0 } else { gs_value::RANGE });
    }
}
fn null_operations() {
    var atoms: u8[256] = [0;256]; var used: i64 = 0;
    let input = column(atoms,used,gs_value::Type {},1); let one = literal(integer(1),atoms,used);
    let nodes = [input,one,gs_schema_expression::Node { opcode: gs_schema_expression::NULLIF, child_count: 2 }]; let edges = [0 as u32,1];
    let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..used], root_index: 2 };
    let bindings = [gs_schema_compile::Binding { object_id: 16, column_id: 7, scope: 1 }];
    run(tree,bindings,[integer(1)],gs_value::Value {}); run(tree,bindings,[integer(2)],integer(2));
    used = 0; let row = column(atoms,used,gs_value::Type {});
    let is_null = operation(atoms,used,gs_schema_expression::UNARY,gs_expression::IS_NULL,gs_expression::boolean_type(),0,1);
    let null_nodes = [row,is_null]; let unary_edges = [0 as u32];
    let null_tree = gs_schema_expression::Tree { nodes: null_nodes, edges: unary_edges, atoms: atoms[..used], root_index: 1 };
    let row_bindings = [gs_schema_compile::Binding { object_id: 16, column_id: 7 }];
    run(null_tree,row_bindings,[gs_value::Value {}],truth(true)); run(null_tree,row_bindings,[integer(2)],truth(false));
}
fn builtin_calls() {
    for mode in 2 {
        var atoms: u8[256] = [0;256]; var used: i64 = 0;
        let descriptor = gs_builtin::descriptor(if mode == 0 { gs_value::TEXT } else { gs_value::DATE });
        let input = column(atoms,used,descriptor,2); let start = used; used += 16;
        gs_page::write_u16(atoms,start,if mode == 0 { gs_expression::FN_LENGTH } else { gs_expression::FN_EXTRACT });
        gs_page::write_u32(atoms,start + 4,1); if mode == 1 { gs_page::write_u64(atoms,start + 8,1); }
        let nodes = [input,gs_schema_expression::Node { opcode: gs_schema_expression::CALL, child_count: 1, atom: start, atom_length: 16 }];
        let edges = [0 as u32]; let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..used], root_index: 1 };
        let bindings = [gs_schema_compile::Binding { object_id: 16, column_id: 7, scope: 2, descriptor: descriptor }];
        let value = gs_value::Value { descriptor: descriptor, is_null: false, integer: if mode == 0 { 0 } else { gs_calendar::UNIX_DAY }, bytes: if mode == 0 { "éx" } else { "" } };
        run(tree,bindings,[value],integer(if mode == 0 { 2 } else { 1970 }));
    }
}
fn exact_literals() {
    let values = [
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: 6 }, is_null: false, integer: 123456789012345678 },
        gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::DOUBLE), is_null: false, real: 0.1 },
        gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::TEXT), is_null: false, bytes: "exact é\0payload" }
    ];
    for value in values {
        var atoms: u8[256] = [0;256]; var used: i64 = 0;
        let nodes = [literal(value,atoms,used)]; let edges: u32[0] = [];
        run(gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..used], root_index: 0 },NO_BINDINGS,NO_VALUES,value);
    }
}
struct Interrupt { calls: i64 = 0 }
fn interrupt(context: Interrupt&) -> i32 {
    context.calls += 1; return if context.calls >= 1000 { 1010 } else { 0 };
}
fn admission_and_cancellation() {
    var text: u8[2048] = ['a';2048]; var atoms: u8[4096] = [0;4096]; var used: i64 = 0;
    let nodes = [literal(gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::TEXT), is_null: false, bytes: text },atoms,used)];
    let edges: u32[0] = []; var wire: u8[4096] = [0;4096];
    let encoded = gs_schema_expression::encode(gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..used], root_index: 0 },wire);
    assert(encoded.status == 0); let source = wire[..encoded.bytes]; let need = gs_schema_compile::requirements(source,0);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9502,0) == 0);
    var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    for mode in 3 {
        var lease = gs_host::Lease {};
        assert(gs_host::admit(broker,owner,gs_memory::METADATA,need.bytes - (if mode == 0 { 1 } else { 0 }),lease).status == 0);
        {
            var workspace = gs_schema_compile::Workspace {}; var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
            assert(gs_schema_compile::prepare(source,NO_BINDINGS,workspace,ast,plan,broker,gs_host::Lease {}).status == gs_binder::MISUSE);
            if mode == 0 {
                assert(gs_schema_compile::prepare(source,NO_BINDINGS,workspace,ast,plan,broker,lease).status == gs_binder::LIMIT);
                assert(workspace.nodes.len == 0 && ast.nodes.len == 0 && plan.constants.len == 0);
            } else if mode == 1 {
                var meter = gs_work::Meter { remaining: 1000000, interval: 1 }; var context = Interrupt {};
                let result = gs_schema_compile::prepare_metered(source,NO_BINDINGS,workspace,ast,plan,broker,lease,gs_binder::Options { mode: gs_binder::SCHEMA },meter,context,interrupt);
                assert(result.status == 1010 && meter.status == 1010 && context.calls == 1000 && plan.expressions.len == 0);
            } else {
                assert(gs_schema_compile::prepare(source,NO_BINDINGS,workspace,ast,plan,broker,lease).status == 0);
            }
            gs_schema_compile::reset(workspace,ast,plan);
            if mode != 0 { assert(gs_schema_compile::prepare(source,NO_BINDINGS,workspace,ast,plan,broker,lease).status == 0); }
        }
        assert(gs_host::release(broker,lease) == 0);
    }
    assert(gs_memory::close(broker,owner) == 0);
}
fn main() {
    stable_columns(); lazy_case(); lazy_coalesce(); null_operations(); builtin_calls(); exact_literals(); admission_and_cancellation();
    print("persisted schema expressions share typed scalar lowering and lazy control flow");
}
