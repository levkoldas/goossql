import .expression;
import .database_format;
namespace gs_schema_expression;

const CORRUPT: i32 = 1013;
const FORMAT_UNSUPPORTED: i32 = 1014;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const REVISION: u32 = 1;
const MAX_NODES = 4096;
const MAX_DEPTH = 256;
const LITERAL: u16 = 1;
const COLUMN: u16 = 2;
const CAST: u16 = 3;
const UNARY: u16 = 4;
const BINARY: u16 = 5;
const CASE: u16 = 6;
const COALESCE: u16 = 7;
const NULLIF: u16 = 8;
const CALL: u16 = 9;
struct Node {
    opcode: u16 = LITERAL, descriptor: gs_value::Type = gs_value::Type {},
    children: i64 = 0, child_count: i64 = 0, atom: i64 = 0, atom_length: i64 = 0
}
struct Tree { nodes: const Node[:], edges: const u32[:], atoms: const u8[:], root_index: u32 = 0 }
struct Result { status: i32 = 0, nodes: i64 = 0, edges: i64 = 0, atoms: i64 = 0, bytes: i64 = 0 }
// Explicit declarative trees, never parser structs or VM instructions. Children
// precede parents. One incoming edge per nonroot node proves reachability and
// rejects hidden nodes/DAG aliases in O(N+E+bytes), O(MAX_NODES) bounded scratch.
// Topological validation: https://doi.org/10.1145/368996.369025 (Kahn, 1962).
fn same(a: gs_value::Type, b: gs_value::Type) -> bool { return gs_cast::identical(a,b); }
fn default_size(value: gs_value::Value) -> gs_value::SizeResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return default_size_metered(value,meter,context,gs_work::uninterrupted);
}
fn default_size_metered<C,Poll>(value: gs_value::Value, meter: gs_work::Meter&, context: C&) -> gs_value::SizeResult {
    let status = gs_value::validate_metered(value,meter,context,Poll);
    return gs_value::SizeResult { status: status, bytes: if status == 0 { 24 + gs_value::payload_size(value) } else { 0 } };
}
fn encode_default(value: gs_value::Value, output: u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return encode_default_metered(value,output,meter,context,gs_work::uninterrupted);
}
fn encode_default_metered<C,Poll>(value: gs_value::Value, output: u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    let size = default_size_metered(value,meter,context,Poll); if size.status != 0 { return size.status; }
    if output.len != size.bytes { return MISUSE; }
    if !gs_work::spend(meter,context,24,Poll) { return meter.status; }
    gs_value::encode_type(value.descriptor,output[..8]);
    output[8] = if value.is_null { 1 } else { 0 };
    for i in 9..16 { output[i] = 0; }
    gs_page::write_u64(output,16,(size.bytes - 24) as u64);
    return gs_value::encode_validated_scalar_metered(value,output[24..],meter,context,Poll);
}
fn decode_default(bytes: const u8[:]) -> gs_value::ValueResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return decode_default_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn decode_default_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> gs_value::ValueResult {
    if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
    if bytes.len < 24 || bytes[8] > 1 || !gs_format::zero(bytes[9..16]) || gs_page::read_u64(bytes,16) != (bytes.len - 24) as u64 {
        return gs_value::ValueResult { status: CORRUPT };
    }
    let descriptor, status = gs_value::decode_type(bytes[..8]);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    return gs_value::decode_scalar_metered(descriptor,bytes[8] == 1,bytes[24..],meter,context,Poll);
}
fn operation_type_metered<C,Poll>(opcode: u16, descriptor: gs_value::Type, child_types: const gs_value::Type[:],
        function_id: u16, immediate: i64, meter: gs_work::Meter&, context: C&) -> i32 {
    var registers: gs_value::Type[4] = [gs_value::Type {};4];
    registers[0] = descriptor;
    for i in child_types.len { registers[i + 1] = child_types[i]; }
    let instruction = gs_expression::Instruction { opcode: opcode, descriptor: descriptor, destination: 0,
        a: 1, b: 2, c: if child_types.len == 3 { 3 } else { -1 }, function_id: function_id, immediate: immediate };
    let instructions = [instruction];
    let empty: gs_value::Type[0] = [];
    let constants: gs_value::Value[0] = [];
    let program = gs_expression::Program { instructions: instructions, register_types: registers[..child_types.len + 1],
        constants: constants, column_types: empty, parameter_types: empty };
    return gs_expression::validate_program(program,meter,context,Poll);
}
fn validate_node_metered<C,Poll>(tree: Tree, index: i64, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let n = tree.nodes[index]; let atom = tree.atoms[n.atom..n.atom + n.atom_length];
    if n.opcode < LITERAL || n.opcode > CALL { return FORMAT_UNSUPPORTED; }
    if !gs_value::valid_type(n.descriptor) { return FORMAT_UNSUPPORTED; }
    var types: gs_value::Type[3] = [gs_value::Type {};3];
    for j in min(n.child_count,3) { types[j] = tree.nodes[tree.edges[n.children + j]].descriptor; }
    if n.opcode == LITERAL {
        if n.child_count != 0 { return CORRUPT; }
        let value = decode_default_metered(atom,meter,context,Poll); if value.status != 0 { return value.status; }
        return if same(value.value.descriptor,n.descriptor) { 0 } else { CORRUPT };
    }
    if n.opcode == COLUMN {
        if n.child_count != 0 || atom.len != 24 || gs_page::read_u64(atom,0) < 16 ||
            gs_page::read_u64(atom,0) == gs_page::NULL_PAGE || gs_page::read_u64(atom,8) == gs_page::NULL_PAGE || gs_page::read_u64(atom,8) == 0 { return CORRUPT; }
        if gs_page::read_u16(atom,16) > 2 || !gs_format::zero(atom[18..24]) { return FORMAT_UNSUPPORTED; }
        return 0;
    }
    if n.opcode == CAST {
        if n.child_count != 1 || atom.len != 8 { return CORRUPT; }
        let target, status = gs_value::decode_type(atom);
        if status != 0 { return status; }
        // Value-level CAST permits typed NULL for every supported target.
        // Unsupported non-NULL conversions remain runtime TYPE errors.
        return if same(target,n.descriptor) { 0 } else { CORRUPT };
    }
    if n.opcode == CASE || n.opcode == COALESCE || n.opcode == NULLIF {
        if atom.len != 0 || n.child_count < 2 || (n.opcode == CASE && (n.child_count < 3 || n.child_count % 2 != 1)) ||
            (n.opcode == NULLIF && n.child_count != 2) { return CORRUPT; }
        for j in n.child_count {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let descriptor = tree.nodes[tree.edges[n.children + j]].descriptor;
            if n.opcode == CASE && j < n.child_count - 1 && j % 2 == 0 {
                if descriptor.tag != gs_value::BOOLEAN { return CORRUPT; }
            } else if !same(descriptor,n.descriptor) { return CORRUPT; }
        }
        return 0;
    }
    if n.opcode == UNARY || n.opcode == BINARY {
        if atom.len != 2 || n.child_count != (if n.opcode == UNARY { 1 } else { 2 }) { return CORRUPT; }
        let operator_id = gs_page::read_u16(atom,0);
        let allowed = if n.opcode == UNARY { operator_id == gs_expression::NEGATE || operator_id == gs_expression::IS_NULL || operator_id == gs_expression::BOOLEAN_NOT }
            else { (operator_id >= gs_expression::ADD && operator_id <= gs_expression::REMAINDER) ||
                (operator_id >= gs_expression::EQUAL && operator_id <= gs_expression::GREATER_EQUAL) ||
                operator_id == gs_expression::IS_DISTINCT || operator_id == gs_expression::BOOLEAN_AND || operator_id == gs_expression::BOOLEAN_OR };
        if !allowed { return FORMAT_UNSUPPORTED; }
        let checked = operation_type_metered(operator_id,n.descriptor,types[..n.child_count],0,0,meter,context,Poll);
        return if meter.status != 0 { meter.status } else if checked == 0 { 0 } else { CORRUPT };
    }
    if atom.len != 16 || n.child_count > 3 { return CORRUPT; }
    let id = gs_page::read_u16(atom,0);
    if gs_page::read_u16(atom,2) != 0 || gs_page::read_u32(atom,4) != REVISION ||
        id == gs_expression::FN_CURRENT_TIMESTAMP || id == 23 || id < 1 || id > 32 { return FORMAT_UNSUPPORTED; }
    let immediate = gs_page::read_u64(atom,8) as! i64;
    if id != gs_expression::FN_ROUND && id != gs_expression::FN_DECIMAL_DIV && id != gs_expression::FN_EXTRACT &&
        id != gs_expression::FN_LIKE && immediate != 0 { return CORRUPT; }
    let instruction = gs_expression::Instruction { opcode: gs_expression::CALL,
        c: if n.child_count == 3 { 3 } else { -1 }, function_id: id, immediate: immediate };
    if n.child_count != gs_expression::arguments(instruction) { return CORRUPT; }
    let checked = operation_type_metered(gs_expression::CALL,n.descriptor,types[..n.child_count],id,immediate,meter,context,Poll);
    return if meter.status != 0 { meter.status } else if checked == 0 { 0 } else { CORRUPT };
}
fn validate(tree: Tree) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return validate_metered(tree,meter,context,gs_work::uninterrupted);
}
fn validate_metered<C,Poll>(tree: Tree, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    if tree.nodes.len == 0 || tree.nodes.len > MAX_NODES || tree.root_index != (tree.nodes.len - 1) as u32 { return CORRUPT; }
    var depths: u16[MAX_NODES] = [0;MAX_NODES]; var references: u8[MAX_NODES] = [0;MAX_NODES];
    var edges: i64 = 0;
    for i in tree.nodes.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let n = tree.nodes[i];
        if n.children != edges || n.child_count < 0 || n.child_count > tree.edges.len - edges ||
            !gs_page::contains(tree.atoms,n.atom,n.atom_length) { return CORRUPT; }
        var depth: u16 = 1;
        for j in n.child_count {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let child = tree.edges[edges + j];
            if child >= i as u32 || references[child] != 0 { return CORRUPT; }
            references[child] = 1;
            if depths[child] + 1 > depth { depth = depths[child] + 1; }
        }
        if depth > MAX_DEPTH { return LIMIT; }
        depths[i] = depth; edges += n.child_count;
        let status = validate_node_metered(tree,i,meter,context,Poll); if status != 0 { return status; }
    }
    if edges != tree.edges.len { return CORRUPT; }
    for i in tree.nodes.len - 1 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if references[i] != 1 { return CORRUPT; }
    }
    return 0;
}
fn encoded_size(tree: Tree) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return encoded_size_metered(tree,meter,context,gs_work::uninterrupted);
}
fn encoded_size_metered<C,Poll>(tree: Tree, meter: gs_work::Meter&, context: C&) -> Result {
    let status = validate_metered(tree,meter,context,Poll); if status != 0 { return Result { status: status }; }
    var atoms: i64 = 0;
    let envelope = 8 + 24 * tree.nodes.len + 4 * tree.edges.len;
    for n in tree.nodes {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if n.atom_length > gs_value::MAX_ROW_BYTES - envelope - atoms { return Result { status: LIMIT }; } atoms += n.atom_length;
    }
    return Result { bytes: envelope + atoms };
}
fn encode(tree: Tree, output: u8[:]) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return encode_metered(tree,output,meter,context,gs_work::uninterrupted);
}
fn encode_metered<C,Poll>(tree: Tree, output: u8[:], meter: gs_work::Meter&, context: C&) -> Result {
    let size = encoded_size_metered(tree,meter,context,Poll); if size.status != 0 { return size; }
    if output.len < size.bytes { return Result { status: LIMIT, bytes: size.bytes }; }
    let overlap = gs_bytes::overlaps_metered(output[..size.bytes],tree.atoms,meter,context,Poll);
    if meter.status != 0 { return Result { status: meter.status }; }
    if overlap { return Result { status: MISUSE }; }
    if !gs_work::spend(meter,context,8,Poll) { return Result { status: meter.status }; }
    gs_page::write_u32(output,0,tree.nodes.len as u32); gs_page::write_u32(output,4,tree.root_index);
    var offset: i64 = 8;
    for n in tree.nodes {
        if !gs_work::spend(meter,context,24,Poll) { return Result { status: meter.status }; }
        let length = 20 + 4 * n.child_count + n.atom_length;
        gs_page::write_u32(output,offset,length as u32); offset += 4;
        gs_page::write_u16(output,offset,n.opcode); gs_page::write_u16(output,offset + 2,0);
        gs_value::encode_type(n.descriptor,output[offset + 4..offset + 12]);
        gs_page::write_u16(output,offset + 12,n.child_count as u16); gs_page::write_u16(output,offset + 14,0);
        gs_page::write_u32(output,offset + 16,n.atom_length as u32); offset += 20;
        for j in n.child_count {
            if !gs_work::spend(meter,context,4,Poll) { return Result { status: meter.status }; }
            gs_page::write_u32(output,offset,tree.edges[n.children + j]); offset += 4;
        }
        for i in n.atom_length {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            output[offset + i] = tree.atoms[n.atom + i];
        }
        offset += n.atom_length;
    }
    return size;
}
// Decoded nodes reference the immutable wire buffer by offsets; edges use a
// caller-provided flat array. No owning root contains borrowed self references.
fn decode(bytes: const u8[:], nodes: Node[:], edges: u32[:]) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return decode_metered(bytes,nodes,edges,meter,context,gs_work::uninterrupted);
}
fn decode_metered<C,Poll>(bytes: const u8[:], nodes: Node[:], edges: u32[:], meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
    if bytes.len < 8 || bytes.len > gs_value::MAX_ROW_BYTES { return Result { status: CORRUPT }; }
    let count: i64 = gs_page::read_u32(bytes,0); let root_index = gs_page::read_u32(bytes,4);
    if count < 1 || count > MAX_NODES || root_index != (count - 1) as u32 { return Result { status: CORRUPT }; }
    if nodes.len < count { return Result { status: LIMIT, nodes: count }; }
    var offset: i64 = 8; var edge_count: i64 = 0;
    var depths: u16[MAX_NODES] = [0;MAX_NODES]; var references: u8[MAX_NODES] = [0;MAX_NODES];
    for i in count {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if !gs_page::contains(bytes,offset,4) { return Result { status: CORRUPT }; }
        let length: i64 = gs_page::read_u32(bytes,offset); offset += 4;
        if length < 20 || !gs_page::contains(bytes,offset,length) { return Result { status: CORRUPT }; }
        let item = bytes[offset..offset + length];
        if gs_page::read_u16(item,2) != 0 || gs_page::read_u16(item,14) != 0 { return Result { status: FORMAT_UNSUPPORTED }; }
        let descriptor, status = gs_value::decode_type(item[4..12]); if status != 0 { return Result { status: status }; }
        let child_count: i64 = gs_page::read_u16(item,12); let atom_length: i64 = gs_page::read_u32(item,16);
        if child_count > MAX_NODES || length != 20 + 4 * child_count + atom_length { return Result { status: CORRUPT }; }
        if child_count > edges.len - edge_count { return Result { status: LIMIT }; }
        var depth: u16 = 1;
        for j in child_count {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            let child = gs_page::read_u32(item,20 + 4 * j);
            if child >= i as u32 || references[child] != 0 { return Result { status: CORRUPT }; }
            references[child] = 1; edges[edge_count + j] = child;
            if depths[child] + 1 > depth { depth = depths[child] + 1; }
        }
        if depth > MAX_DEPTH { return Result { status: LIMIT }; } depths[i] = depth;
        nodes[i] = Node { opcode: gs_page::read_u16(item,0), descriptor: descriptor, children: edge_count,
            child_count: child_count, atom: offset + 20 + 4 * child_count, atom_length: atom_length };
        edge_count += child_count; offset += length;
        let tree = Tree { nodes: nodes[..count], edges: edges[..edge_count], atoms: bytes, root_index: root_index };
        let checked = validate_node_metered(tree,i,meter,context,Poll); if checked != 0 { return Result { status: checked }; }
    }
    if offset != bytes.len { return Result { status: CORRUPT }; }
    for i in count - 1 {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if references[i] != 1 { return Result { status: CORRUPT }; }
    }
    return Result { nodes: count, edges: edge_count, atoms: bytes.len, bytes: bytes.len };
}
