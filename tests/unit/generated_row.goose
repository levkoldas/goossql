import goossql from "../../src";
import goossql.generated_row;
import goossql.row_layout;

const BINDINGS = [gs_schema_compile::Binding { object_id: 16, column_id: 1 },
    gs_schema_compile::Binding { object_id: 16, column_id: 2 },gs_schema_compile::Binding { object_id: 16, column_id: 3 }];
fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn install(pool: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, broker: gs_memory::Broker&,
    owner: gs_memory::Handle, column: u64, operator: u16, literal: i64) -> gs_schema_program::Handle {
    var atoms: u8[128] = [0;128]; gs_page::write_u64(atoms,0,16); gs_page::write_u64(atoms,8,column);
    let value = integer(literal); let size = gs_schema_expression::default_size(value); assert(size.status == 0);
    assert(gs_schema_expression::encode_default(value,atoms[24..24 + size.bytes]) == 0);
    gs_page::write_u16(atoms,24 + size.bytes,operator);
    let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom: 0, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::LITERAL, atom: 24, atom_length: size.bytes },
        gs_schema_expression::Node { opcode: gs_schema_expression::BINARY, children: 0, child_count: 2, atom: 24 + size.bytes, atom_length: 2 }];
    let edges = [0 as u32,1]; let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..26 + size.bytes], root_index: 2 };
    var wire: u8[1024] = [0;1024]; let encoded = gs_schema_expression::encode(tree,wire); assert(encoded.status == 0);
    let need = gs_schema_compile::requirements(wire[..encoded.bytes],BINDINGS.len); assert(need.status == 0);
    var lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,need.bytes,lease).status == 0);
    var handle = gs_schema_program::Handle {};
    {
        var workspace = gs_schema_compile::Workspace {}; var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
        assert(gs_schema_compile::prepare(wire[..encoded.bytes],BINDINGS,workspace,ast,plan,broker,lease).status == 0);
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        let stored = gs_schema_program::install_metered(pool,accounting,broker,owner,plan,meter,context,gs_work::uninterrupted);
        assert(stored.status == 0 && stored.cleanup_status == 0); handle = stored.handle;
    }
    assert(gs_host::release(broker,lease) == 0); return handle;
}
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9701,0) == 0);
    let owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var accounting = gs_schema_program::Accounting {};
    {
        var pool = gs_schema_program::Pool {}; assert(gs_schema_program::init(pool,accounting,broker,owner,9702) == 0);
        var b = install(pool,accounting,broker,owner,1,gs_expression::ADD,1);
        var c = install(pool,accounting,broker,owner,2,gs_expression::MULTIPLY,2);
        let targets = [gs_generated_row::Target { column: 2, program: c },gs_generated_row::Target { column: 1, program: b }];
        var mapping: i64[3] = [0;3]; var nodes: gs_generated_row::Node[2] = [gs_generated_row::Node {};2]; var order: i64[2] = [0;2];
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        let prepared = gs_generated_row::order_metered(pool,broker,targets,3,mapping,nodes,order,meter,context,gs_work::uninterrupted);
        assert(prepared.status == 0 && prepared.registers <= 16);
        var layout_bytes: u8[16] = [0;16]; gs_page::write_u32(layout_bytes,0,1); gs_page::write_u16(layout_bytes,4,1); gs_page::write_u64(layout_bytes,8,1);
        let defaults: gs_value::Value[3] = [gs_value::Value {};3]; var ordinals: i64[3] = [0;3];
        let layout = gs_row_layout::prepare_metered(layout_bytes,1,0,16,BINDINGS,defaults,ordinals,meter,context,gs_work::uninterrupted);
        assert(layout.status == 0); let view = gs_row_layout::Layout { version: layout.version, stored_fields: layout.stored_fields,
            bindings: BINDINGS, defaults: defaults, ordinals: ordinals };
        let raw = [integer(5)]; var encoded: u8[64] = [0;64]; let size = gs_value::row_size(raw);
        assert(size.status == 0 && gs_value::encode_row(raw,encoded[..size.bytes]) == 0);
        var row: gs_value::Value[3] = [gs_value::Value {};3];
        assert(gs_row_layout::decode_metered(view,encoded[..size.bytes],row,meter,context,gs_work::uninterrupted).status == 0);
        var registers: gs_value::Value[16] = [gs_value::Value {};16]; var defined: bool[16] = [false;16]; var arena: u8[64] = [0;64];
        let json: gs_json::Budget? = null; let clock = gs_builtin::StatementClock { initialized: true };
        let result = gs_generated_row::evaluate_metered(pool,broker,targets,order,row,registers,defined,arena,json,clock,meter,context,gs_work::uninterrupted);
        assert(result.status == 0 && row[0].integer == 5 && !row[1].is_null && row[1].integer == 6 && !row[2].is_null && row[2].integer == 12);
        var a = install(pool,accounting,broker,owner,3,gs_expression::ADD,1);
        let cycle = [targets[0],targets[1],gs_generated_row::Target { column: 0, program: a }];
        var cycle_nodes: gs_generated_row::Node[3] = [gs_generated_row::Node {};3]; var cycle_order: i64[3] = [0;3];
        let rejected = gs_generated_row::order_metered(pool,broker,cycle,3,mapping,cycle_nodes,cycle_order,meter,context,gs_work::uninterrupted);
        assert(rejected.status == gs_generated_row::CONSTRAINT && rejected.subcode == gs_error::GENERATED_CYCLE);
        let duplicates = [targets[0],targets[0]];
        assert(gs_generated_row::order_metered(pool,broker,duplicates,3,mapping,nodes,order,meter,context,gs_work::uninterrupted).status == gs_memory::MISUSE);
        var limited = gs_work::Meter { remaining: 0 };
        assert(gs_generated_row::order_metered(pool,broker,targets,3,mapping,nodes,order,limited,context,gs_work::uninterrupted).status == gs_work::LIMIT);
        assert(gs_schema_program::release(pool,broker,a) == 0 && gs_schema_program::release(pool,broker,b) == 0 && gs_schema_program::release(pool,broker,c) == 0);
        assert(gs_schema_program::retire(pool,accounting,broker) == 0);
    }
    assert(gs_schema_program::finish_after_scope(accounting,broker) == 0 && gs_memory::close(broker,owner) == 0);
    print("generated row programs: physical row projection, dependency ordering, chained values and cycle rejection passed");
}
