import goossql from "../../src";
import goossql.schema_expression;

struct Polling { calls: u64 = 0, stop_at: u64 = 2 }
fn stop(context: Polling&) -> i32 {
    context.calls += 1;
    return if context.calls == context.stop_at { 1012 } else { 0 };
}
fn metered_validation() {
    var text: u8[8192] = ['a';8192];
    let descriptor = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let value = gs_value::Value { descriptor: descriptor, is_null: false, bytes: text };
    var atom: u8[8216] = [0;8216];
    assert(gs_schema_expression::encode_default(value,atom) == 0);
    let nodes = [gs_schema_expression::Node { descriptor: descriptor, atom_length: atom.len }];
    let edges: u32[0] = [];
    let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atom };
    var wire: u8[8248] = [0;8248];
    assert(gs_schema_expression::encode(tree,wire).status == 0);
    var decoded: gs_schema_expression::Node[1] = [gs_schema_expression::Node {};1];
    var decoded_edges: u32[0] = [];
    for mode in 3 {
        var meter = gs_work::Meter { remaining: 1000000 };
        var context = Polling {};
        let status = if mode == 0 { gs_schema_expression::decode_default_metered(atom,meter,context,stop).status }
            else if mode == 1 { gs_schema_expression::validate_metered(tree,meter,context,stop) }
            else { gs_schema_expression::decode_metered(wire,decoded,decoded_edges,meter,context,stop).status };
        assert(status == 1012 && meter.status == 1012 && context.calls == 2);
    }
    var pure = gs_work::Pure {};
    var baseline = gs_work::Meter { remaining: 1000000 };
    assert(gs_schema_expression::decode_metered(wire,decoded,decoded_edges,baseline,pure,gs_work::uninterrupted).status == 0);
    let cost = 1000000 - baseline.remaining;
    let budgets = [0 as u64,1 as u64,256 as u64,cost - 1];
    for budget in budgets {
        var limited = gs_work::Meter { remaining: budget };
        assert(gs_schema_expression::decode_metered(wire,decoded,decoded_edges,limited,pure,gs_work::uninterrupted).status == gs_work::LIMIT);
    }
    var exact = gs_work::Meter { remaining: cost };
    assert(gs_schema_expression::decode_metered(wire,decoded,decoded_edges,exact,pure,gs_work::uninterrupted).status == 0);
    assert(exact.remaining == 0 && decoded[0].descriptor.tag == gs_value::TEXT);
}

fn main() {
    metered_validation();
    let descriptor = gs_value::Type {};
    let value = gs_value::Value { is_null: false, integer: 7 };
    var atoms: u8[64] = [0;64]; assert(gs_schema_expression::encode_default(value,atoms[..32]) == 0);
    gs_page::write_u16(atoms,32,gs_expression::NEGATE);
    var nodes = [gs_schema_expression::Node { atom_length: 32 },
        gs_schema_expression::Node { opcode: gs_schema_expression::UNARY, children: 0, child_count: 1, atom: 32, atom_length: 2 }];
    let edges = [0 as u32];
    let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..34], root_index: 1 };
    var wire: u8[256] = [0;256]; var second: u8[256] = [0;256];
    let encoded = gs_schema_expression::encode(tree,wire); assert(encoded.status == 0 && encoded.bytes == 94);
    assert(gs_page::read_u32(wire,0) == 2 && gs_page::read_u32(wire,4) == 1);
    assert(gs_page::read_u32(wire,8) == 52 && gs_page::read_u16(wire,12) == 1);
    assert(gs_page::read_u16(wire,16) == gs_value::BIGINT && gs_page::read_u64(wire,56) == 7);
    assert(gs_page::read_u32(wire,64) == 26 && gs_page::read_u16(wire,68) == 4);
    var decoded_nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var decoded_edges: u32[4096] = [0;4096];
    let decoded = gs_schema_expression::decode(wire[..encoded.bytes],decoded_nodes,decoded_edges);
    assert(decoded.status == 0 && decoded.nodes == 2 && decoded.edges == 1);
    let reopened = gs_schema_expression::Tree { nodes: decoded_nodes[..2], edges: decoded_edges[..1], atoms: wire[..encoded.bytes], root_index: 1 };
    let reencoded = gs_schema_expression::encode(reopened,second);
    assert(reencoded.status == 0 && reencoded.bytes == encoded.bytes && gs_bytes::matches(wire[..encoded.bytes],0,second[..encoded.bytes]));
    for length in encoded.bytes { assert(gs_schema_expression::decode(wire[..length],decoded_nodes,decoded_edges).status != 0); }
    wire[70] = 1; assert(gs_schema_expression::decode(wire[..encoded.bytes],decoded_nodes,decoded_edges).status == 1014); wire[70] = 0;
    gs_page::write_u32(wire,88,1); assert(gs_schema_expression::decode(wire[..encoded.bytes],decoded_nodes,decoded_edges).status == 1013); gs_page::write_u32(wire,88,0);
    nodes[1].descriptor = gs_value::Type { tag: gs_value::BOOLEAN };
    let invalid = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..34], root_index: 1 };
    assert(gs_schema_expression::validate(invalid) == 1013); nodes[1].descriptor = descriptor;
    // Orphan nodes and repeated children are not legal declarative trees.
    let orphan_nodes = [nodes[0],nodes[0]]; let empty_edges: u32[0] = [];
    let orphan = gs_schema_expression::Tree { nodes: orphan_nodes, edges: empty_edges, atoms: atoms[..32], root_index: 1 };
    assert(gs_schema_expression::validate(orphan) == 1013);
    var chain: gs_schema_expression::Node[257] = [gs_schema_expression::Node {};257]; var chain_edges: u32[256] = [0;256];
    chain[0] = nodes[0];
    for i in 1..257 { chain[i] = nodes[1]; chain[i].children = i - 1; chain_edges[i - 1] = (i - 1) as u32; }
    let deep = gs_schema_expression::Tree { nodes: chain, edges: chain_edges, atoms: atoms[..34], root_index: 256 };
    assert(gs_schema_expression::validate(deep) == 1011);
    // Persisted defaults are typed scalars, not unevaluated clock/parameter code.
    let null_value = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 } };
    assert(gs_schema_expression::encode_default(null_value,atoms[..24]) == 0);
    let null_decoded = gs_schema_expression::decode_default(atoms[..24]); assert(null_decoded.status == 0 && null_decoded.value.is_null);
    atoms[9] = 1; assert(gs_schema_expression::decode_default(atoms[..24]).status == 1013); atoms[9] = 0;
    gs_page::write_u64(atoms,16,18446744073709551615); assert(gs_schema_expression::decode_default(atoms[..24]).status == 1013);
    // The runtime clock and unknown function IDs are never schema-safe.
    gs_page::write_u16(atoms,0,gs_expression::FN_CURRENT_TIMESTAMP); gs_page::write_u16(atoms,2,0); gs_page::write_u32(atoms,4,1); gs_page::write_u64(atoms,8,0);
    let call_nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::CALL, atom_length: 16 }];
    let clock = gs_schema_expression::Tree { nodes: call_nodes, edges: empty_edges, atoms: atoms[..16] };
    assert(gs_schema_expression::validate(clock) == 1014);
    gs_page::write_u16(atoms,0,65535); assert(gs_schema_expression::validate(clock) == 1014);
    var binding: u8[24] = [0;24]; gs_page::write_u64(binding,0,16); gs_page::write_u64(binding,8,1);
    let column_nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom_length: 24 }];
    let column_tree = gs_schema_expression::Tree { nodes: column_nodes, edges: empty_edges, atoms: binding };
    assert(gs_schema_expression::validate(column_tree) == 0);
    gs_page::write_u16(binding,16,1); assert(gs_schema_expression::validate(column_tree) == 0);
    gs_page::write_u16(binding,16,2); assert(gs_schema_expression::validate(column_tree) == 0);
    gs_page::write_u16(binding,16,3); assert(gs_schema_expression::validate(column_tree) == 1014);
    gs_page::write_u16(binding,16,0); binding[18] = 1; assert(gs_schema_expression::validate(column_tree) == 1014);
    print("schema expression codec tests passed");
}
