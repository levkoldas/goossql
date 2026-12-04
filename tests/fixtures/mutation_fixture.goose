import goossql from "../../src";
import goossql.mutation_actions;
import .integrity_fixture;
namespace gs_mutation_fixture;

fn put(fields: gs_catalog::Field[:], at: i64, pool: u8[:], used: i64&, tag: u16, value: const u8[:]) {
    gs_integrity_fixture::put(fields,at,pool,used,tag,value);
}
fn number(fields: gs_catalog::Field[:], at: i64, pool: u8[:], used: i64&, tag: u16, value: u64, width: i64 = 8) {
    gs_integrity_fixture::number(fields,at,pool,used,tag,value,width);
}
fn dependencies(output: u8[:], objects: const u64[:], columns: const u64[:]) -> i64 {
    assert(objects.len == columns.len); gs_page::write_u32(output,0,objects.len as u32);
    for i in objects.len {
        let at = 4 + i * 28; gs_page::write_u32(output,at,24); gs_page::write_u64(output,at + 4,objects[i]);
        gs_page::write_u64(output,at + 12,columns[i]); gs_page::write_u32(output,at + 20,
            if columns[i] == gs_catalog::MAX_ID { gs_catalog::STRUCTURAL } else { gs_catalog::READ | gs_catalog::STRUCTURAL });
    } return 4 + objects.len * 28;
}
fn prefix(fields: gs_catalog::Field[:], pool: u8[:], used: i64&, name: const u8[:], sql: const u8[:], id: u64, deps: const u8[:]) {
    put(fields,0,pool,used,1,name); number(fields,1,pool,used,2,id - 15); number(fields,2,pool,used,3,1,4);
    put(fields,3,pool,used,4,sql); put(fields,4,pool,used,5,deps);
}
fn expression(output: u8[:], operation: u16) -> i64 {
    var atoms: u8[128] = [0;128]; gs_page::write_u64(atoms,0,16); gs_page::write_u64(atoms,8,1);
    let value = gs_value::Value { is_null: false, integer: 0 }; let size = gs_schema_expression::default_size(value);
    assert(size.status == 0 && gs_schema_expression::encode_default(value,atoms[24..24 + size.bytes]) == 0);
    gs_page::write_u16(atoms,24 + size.bytes,operation);
    let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::LITERAL, atom: 24, atom_length: size.bytes },
        gs_schema_expression::Node { opcode: gs_schema_expression::BINARY, descriptor: gs_expression::boolean_type(),
            children: 0, child_count: 2, atom: 24 + size.bytes, atom_length: 2 }];
    let edges = [0 as u32,1]; let encoded = gs_schema_expression::encode(gs_schema_expression::Tree { nodes: nodes, edges: edges,
        atoms: atoms[..26 + size.bytes], root_index: 2 },output); assert(encoded.status == 0); return encoded.bytes;
}
fn when_expression(output: u8[:]) -> i64 {
    var atoms: u8[50] = [0;50];
    gs_page::write_u64(atoms,0,16); gs_page::write_u64(atoms,8,1); gs_page::write_u16(atoms,16,2);
    gs_page::write_u64(atoms,24,16); gs_page::write_u64(atoms,32,1); gs_page::write_u16(atoms,40,1);
    gs_page::write_u16(atoms,48,gs_expression::GREATER);
    let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom: 24, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::BINARY, children: 0, child_count: 2, atom: 48, atom_length: 2,
            descriptor: gs_expression::boolean_type() }];
    let edges = [0 as u32,1]; let result = gs_schema_expression::encode(gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms, root_index: 2 },output);
    assert(result.status == 0); return result.bytes;
}
fn column(output: u8[:], id: u64, descriptor: gs_value::Type, name: const u8[:], default_value: const u8[:], generated: const u8[:]) -> i64 {
    gs_page::write_u64(output,0,id); assert(gs_value::encode_type(descriptor,output[12..20]) == 0);
    gs_page::write_u32(output,20,name.len as u32); output[24..24 + name.len].move_from(name); var at = 24 + name.len;
    gs_page::write_u32(output,at,default_value.len as u32); at += 4; output[at..at + default_value.len].move_from(default_value); at += default_value.len;
    output[at] = if generated.len == 0 { 0 } else { 1 }; at += 4; gs_page::write_u32(output,at,generated.len as u32); at += 4;
    output[at..at + generated.len].move_from(generated); return at + generated.len;
}
fn table_record(output: u8[:], root: u64) -> i64 {
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var pool: u8[8192] = [0;8192]; var used: i64 = 0;
    var deps: u8[32] = [0;32]; let objects = [16 as u64]; let ids = [1 as u64]; let deps_length = dependencies(deps,objects,ids);
    prefix(fields,pool,used,"t","CREATE TABLE t(a BIGINT DEFAULT 7,b TEXT,c DOUBLE,d BOOLEAN DEFAULT TRUE,e BLOB,g BIGINT GENERATED ALWAYS AS(-a) STORED,p BIGINT)",16,deps[..deps_length]);
    number(fields,5,pool,used,100,root); number(fields,6,pool,used,101,1); number(fields,7,pool,used,102,1,4);
    var columns: u8[4096] = [0;4096]; var at: i64 = 4; gs_page::write_u32(columns,0,7);
    var number_default: u8[64] = [0;64]; var bool_default: u8[64] = [0;64]; var generated: u8[512] = [0;512];
    let seven = gs_value::Value { is_null: false, integer: 7 }; let yes = gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false, integer: 1 };
    let seven_size = gs_schema_expression::default_size(seven); let yes_size = gs_schema_expression::default_size(yes);
    assert(gs_schema_expression::encode_default(seven,number_default[..seven_size.bytes]) == 0);
    assert(gs_schema_expression::encode_default(yes,bool_default[..yes_size.bytes]) == 0);
    let generated_length = gs_integrity_fixture::expression(generated,1,true);
    let names: const u8[:][7] = ["a","b","c","d","e","g","p"];
    for i in 7 {
        let descriptor = if i < 5 { gs_integrity_fixture::TYPES[i] } else { gs_value::Type {} };
        let default_value = if i == 0 { number_default[..seven_size.bytes] } else if i == 3 { bool_default[..yes_size.bytes] } else { number_default[..0] };
        let definition = if i == 5 { generated[..generated_length] } else { generated[..0] };
        let size = column(columns[at + 4..],(i + 1) as u64,descriptor,names[i],default_value,definition); gs_page::write_u32(columns,at,size as u32); at += 4 + size;
    }
    put(fields,8,pool,used,103,columns[..at]); var layouts: u8[72] = [0;72]; gs_page::write_u32(layouts,0,1); gs_page::write_u32(layouts,4,64);
    gs_page::write_u32(layouts,8,1); gs_page::write_u16(layouts,12,7); for i in 7 { gs_page::write_u64(layouts,16 + i * 8,(i + 1) as u64); }
    put(fields,9,pool,used,104,layouts); var constraints: u8[36] = [0;36]; gs_page::write_u32(constraints,0,4);
    let constraints_ids = [18 as u64,19,20,22]; for i in 4 { gs_page::write_u64(constraints,4 + i * 8,constraints_ids[i]); }
    put(fields,10,pool,used,105,constraints); let result = gs_catalog::encode(gs_catalog::TABLE,16,fields,pool[..used],output); assert(result.status == 0); return result.bytes;
}
fn constraint_record(output: u8[:], id: u64) -> i64 {
    var fields: gs_catalog::Field[9] = [gs_catalog::Field {};9]; var pool: u8[4096] = [0;4096]; var used: i64 = 0;
    var deps: u8[256] = [0;256]; let objects = [16 as u64,16,if id == 22 { 20 as u64 } else { 21 as u64 },23];
    let ids = [gs_catalog::MAX_ID,if id == 22 { 7 as u64 } else { 1 as u64 },gs_catalog::MAX_ID,gs_catalog::MAX_ID];
    let count = if id == 20 { 3 } else if id == 22 { 4 } else { 2 }; let length = dependencies(deps,objects[..count],ids[..count]);
    prefix(fields,pool,used,if id == 18 { "nn" } else if id == 19 { "positive" } else if id == 20 { "uq" } else { "parent_fk" },
        if id == 18 { "NOT NULL(a)" } else if id == 19 { "CHECK(a>0)" } else if id == 20 { "UNIQUE(a)" } else { "FOREIGN KEY(p) REFERENCES t(a) DEFERRABLE INITIALLY DEFERRED" },id,deps[..length]);
    number(fields,5,pool,used,120,if id == 18 { 1 } else if id == 19 { 4 } else if id == 20 { 3 } else { 5 },2);
    number(fields,6,pool,used,121,16); var columns: u8[12] = [0;12]; gs_page::write_u32(columns,0,1); gs_page::write_u64(columns,4,if id == 22 { 7 } else { 1 });
    put(fields,7,pool,used,122,columns); var definition: u8[1024] = [0;1024]; var size: i64 = 0;
    if id == 19 { size = expression(definition,gs_expression::GREATER); }
    else if id == 20 { gs_page::write_u64(definition,0,21); size = 8; }
    else if id == 22 {
        gs_page::write_u64(definition,0,16); gs_page::write_u64(definition,8,20); gs_page::write_u64(definition,16,23);
        gs_page::write_u32(definition,24,1); gs_page::write_u64(definition,28,1); definition[38] = 1; size = 40;
    }
    put(fields,8,pool,used,123,definition[..size]); let result = gs_catalog::encode(gs_catalog::CONSTRAINT_OBJECT,id,fields,pool[..used],output); assert(result.status == 0); return result.bytes;
}
fn index_record(output: u8[:], id: u64, root: u64) -> i64 {
    if id == 17 { return gs_integrity_fixture::index_record(output,root); }
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var pool: u8[4096] = [0;4096]; var used: i64 = 0;
    var deps: u8[60] = [0;60]; let objects = [16 as u64,16]; let columns = [gs_catalog::MAX_ID,if id == 21 { 1 as u64 } else { 7 as u64 }];
    let deps_length = dependencies(deps,objects,columns); prefix(fields,pool,used,if id == 21 { "uq_a" } else { "fk_p" },
        if id == 21 { "CREATE UNIQUE INDEX uq_a ON t(a)" } else { "CREATE INDEX fk_p ON t(p DESC)" },id,deps[..deps_length]);
    number(fields,5,pool,used,110,16); number(fields,6,pool,used,111,root); var terms: u8[32] = [0;32];
    gs_page::write_u32(terms,0,1); gs_page::write_u32(terms,4,24); assert(gs_value::encode_type(gs_value::Type {},terms[12..20]) == 0);
    // Child and declared parent directions differ; FK probes must re-encode.
    if id == 23 { terms[9] = 1; terms[10] = 1; }
    gs_page::write_u32(terms,20,8); gs_page::write_u64(terms,24,if id == 21 { 1 } else { 7 }); put(fields,7,pool,used,112,terms);
    number(fields,8,pool,used,113,if id == 21 { 1 } else { 0 },4); number(fields,9,pool,used,114,if id == 21 { 20 } else { gs_catalog::MAX_ID });
    let empty: u8[4] = [0;4]; put(fields,10,pool,used,116,empty); let result = gs_catalog::encode(gs_catalog::INDEX,id,fields,pool[..used],output);
    assert(result.status == 0); return result.bytes;
}
fn verify(context: gs_work::Pure&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    view: const gs_catalog::View&, bytes: const u8[:]) -> i32 {
    // This manually encoded mutation fixture checks codecs, not canonical SQL.
    let record = gs_catalog::decode(bytes);
    if record.status != 0 { return record.status; }
    if record.kind != gs_catalog::TABLE && record.kind != gs_catalog::INDEX && record.kind != gs_catalog::CONSTRAINT_OBJECT { return gs_catalog::FORMAT_UNSUPPORTED; }
    return record.status;
}
fn create(pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle) -> i64 {
    let identity = gs_format::Identity { uuid: [71;16] }; let contract = gs_format::production_contract();
    let made = gs_pager::create(pager,broker,owner,identity,contract,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT);
    assert(made.status == 0); let db = made.index; assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
    let table = gs_btree::create(pager,broker,db,16,gs_page::TREE_TABLE); assert(table.status == 0);
    let ix = gs_btree::create(pager,broker,db,17,gs_page::TREE_INDEX); let uq = gs_btree::create(pager,broker,db,21,gs_page::TREE_INDEX); let fk = gs_btree::create(pager,broker,db,23,gs_page::TREE_INDEX);
    assert(ix.status == 0 && uq.status == 0 && fk.status == 0); var catalog = gs_btree::Tree { db: db, root: 2, owner: 1, kind: gs_page::TREE_CATALOG };
    var bytes: u8[8192] = [0;8192]; var cell: u8[1056] = [0;1056];
    for id in 16..24 {
        let length = if id == 16 { table_record(bytes,table.tree.root) } else if id == 17 || id == 21 || id == 23 {
            index_record(bytes,id as u64,if id == 17 { ix.tree.root } else if id == 21 { uq.tree.root } else { fk.tree.root })
        } else { constraint_record(bytes,id as u64) };
        let kind: u32 = if id == 16 { 1 } else if id == 17 || id == 21 || id == 23 { 2 } else { 3 };
        let size, built = gs_btree::row_cell(pager,broker,catalog,id as u64,kind,bytes[..length],cell); assert(built == 0);
        let status, root = gs_btree::insert(pager,broker,catalog,cell[..size]); assert(status == 0); catalog.root = root;
    }
    var state = gs_pager::state(pager,broker,db); assert(state.status == 0); state.state.catalog_root = catalog.root; state.state.next_object_id = 24;
    assert(gs_pager::put_state(pager,broker,db,state.state) == 0 && gs_pager::commit_statement(pager,broker,db) == 0 && gs_pager::commit(pager,broker,db) == 0); return db;
}
