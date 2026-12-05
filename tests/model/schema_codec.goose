import goossql from "../../src";
import goossql.catalog;
import goossql.schema_expression;

// Test exports use byte buffers, never the Goose-native structures.
export fn goose_sql_model_catalog(bytes: const u8[:], kind: u16&, object_id: u64&, spans: u8[:]) -> i32 {
    let record = gs_catalog::decode(bytes);
    if record.status != 0 { return record.status; }
    if spans.len != 16 * 10 { return gs_catalog::MISUSE; }
    kind = record.kind;
    object_id = record.id;
    for i in record.count {
        let offset = i * 10;
        let field = record.fields[i];
        gs_page::write_u16(spans,offset,field.tag);
        gs_page::write_u32(spans,offset + 2,field.offset as u32);
        gs_page::write_u32(spans,offset + 6,field.length as u32);
    }
    return 0;
}

export fn goose_sql_model_expression(bytes: const u8[:], descriptor: u8[:], count: i64&) -> i32 {
    if descriptor.len != 8 { return gs_schema_expression::MISUSE; }
    var nodes: gs_schema_expression::Node[gs_schema_expression::MAX_NODES] = [gs_schema_expression::Node {};gs_schema_expression::MAX_NODES];
    var edges: u32[gs_schema_expression::MAX_NODES - 1] = [0;gs_schema_expression::MAX_NODES - 1];
    let result = gs_schema_expression::decode(bytes,nodes,edges);
    if result.status != 0 { return result.status; }
    count = result.nodes;
    gs_value::encode_type(nodes[count - 1].descriptor,descriptor);
    return 0;
}

fn main() {}
