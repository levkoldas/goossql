import goossql from "../../src";
import goossql.integrity_logical;
namespace gs_integrity_fixture;

const TYPES: gs_value::Type[5] = [gs_value::Type {},gs_value::Type { tag: gs_value::TEXT, collation: 1 },
    gs_value::Type { tag: gs_value::DOUBLE },gs_value::Type { tag: gs_value::BOOLEAN },gs_value::Type { tag: gs_value::BLOB }];
struct Image { db: i64, table: gs_btree::Tree, index: gs_btree::Tree, free: u64 }
fn put(fields: gs_catalog::Field[:], at: i64, pool: u8[:], used: i64&, tag: u16, value: const u8[:]) {
    fields[at] = gs_catalog::Field { tag,used,value.len }; pool[used..used + value.len].move_from(value); used += value.len;
}
fn number(fields: gs_catalog::Field[:], at: i64, pool: u8[:], used: i64&, tag: u16, value: u64, width: i64 = 8) {
    var bytes: u8[8] = [0;8]; assert(gs_page::write_uint_le(bytes,0,width,value) == 0); put(fields,at,pool,used,tag,bytes[..width]);
}
fn expression(output: u8[:], id: u64, negate: bool) -> i64 {
    var atoms: u8[26] = [0;26]; gs_page::write_u64(atoms,0,16); gs_page::write_u64(atoms,8,id);
    gs_page::write_u16(atoms,24,gs_expression::NEGATE);
    let descriptor = TYPES[(id - 1) as i64];
    let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, descriptor: descriptor, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::UNARY, descriptor: descriptor, child_count: 1, atom: 24, atom_length: 2 }];
    let edges = [0 as u32]; let count = if negate { 2 } else { 1 };
    let encoded = gs_schema_expression::encode(gs_schema_expression::Tree { nodes: nodes[..count], edges: edges[..if negate { 1 } else { 0 }],
        atoms: atoms[..if negate { 26 } else { 24 }], root_index: (count - 1) as u32 },output);
    assert(encoded.status == 0); return encoded.bytes;
}
fn table_record(output: u8[:], root: u64, count: u64) -> i64 {
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var pool: u8[4096] = [0;4096]; var used: i64 = 0;
    put(fields,0,pool,used,1,"t"); number(fields,1,pool,used,2,1); number(fields,2,pool,used,3,1,4);
    put(fields,3,pool,used,4,"CREATE TABLE \"t\" (\"a\" BIGINT, \"b\" TEXT, \"c\" DOUBLE, \"d\" BOOLEAN, \"e\" BLOB)");
    let empty: u8[4] = [0;4]; put(fields,4,pool,used,5,empty);
    number(fields,5,pool,used,100,root); number(fields,6,pool,used,101,count + 1); number(fields,7,pool,used,102,1,4);
    var columns: u8[512] = [0;512]; gs_page::write_u32(columns,0,5); var offset: i64 = 4;
    for i in 5 {
        let size: i64 = 37; gs_page::write_u32(columns,offset,size as u32); offset += 4;
        gs_page::write_u64(columns,offset,(i + 1) as u64); assert(gs_value::encode_type(TYPES[i],columns[offset + 12..offset + 20]) == 0);
        gs_page::write_u32(columns,offset + 20,1); columns[offset + 24] = ('a' + i) as u8; offset += size;
    }
    put(fields,8,pool,used,103,columns[..offset]);
    var layouts: u8[56] = [0;56]; gs_page::write_u32(layouts,0,1); gs_page::write_u32(layouts,4,48);
    gs_page::write_u32(layouts,8,1); gs_page::write_u16(layouts,12,5); for i in 5 { gs_page::write_u64(layouts,16 + 8 * i,(i + 1) as u64); }
    put(fields,9,pool,used,104,layouts); put(fields,10,pool,used,105,empty);
    let encoded = gs_catalog::encode(gs_catalog::TABLE,16,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn index_record(output: u8[:], root: u64) -> i64 {
    var fields: gs_catalog::Field[12] = [gs_catalog::Field {};12]; var pool: u8[4096] = [0;4096]; var used: i64 = 0;
    put(fields,0,pool,used,1,"ix"); number(fields,1,pool,used,2,2); number(fields,2,pool,used,3,1,4);
    put(fields,3,pool,used,4,"CREATE UNIQUE INDEX \"ix\" ON \"t\" ((-\"a\") ASC) INCLUDE (\"b\") WHERE \"d\"");
    var deps: u8[116] = [0;116]; gs_page::write_u32(deps,0,4);
    let columns: u64[4] = [gs_page::NULL_PAGE,1,2,4];
    for i in 4 { let at = 4 + 28 * i; gs_page::write_u32(deps,at,24); gs_page::write_u64(deps,at + 4,16);
        gs_page::write_u64(deps,at + 12,columns[i]); gs_page::write_u32(deps,at + 20,if i == 0 { gs_catalog::STRUCTURAL } else { gs_catalog::READ | gs_catalog::STRUCTURAL }); }
    put(fields,4,pool,used,5,deps); number(fields,5,pool,used,110,16); number(fields,6,pool,used,111,root);
    var term: u8[1024] = [0;1024]; term[8] = 1; assert(gs_value::encode_type(TYPES[0],term[12..20]) == 0);
    let length = expression(term[24..],1,true); gs_page::write_u32(term,0,1); gs_page::write_u32(term,4,(16 + length) as u32); gs_page::write_u32(term,20,length as u32);
    put(fields,7,pool,used,112,term[..24 + length]); number(fields,8,pool,used,113,1,4); number(fields,9,pool,used,114,gs_page::NULL_PAGE);
    var predicate: u8[512] = [0;512]; let predicate_length = expression(predicate,4,false); put(fields,10,pool,used,115,predicate[..predicate_length]);
    var include: u8[12] = [0;12]; gs_page::write_u32(include,0,1); gs_page::write_u64(include,4,2); put(fields,11,pool,used,116,include);
    let encoded = gs_catalog::encode(gs_catalog::INDEX,17,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn index_cell(output: u8[:], row: u64, key_value: i64) -> i64 {
    let terms = [gs_key::Term { value: gs_value::Value { is_null: false, integer: key_value } }];
    let size = gs_key::size(terms); assert(size.status == 0); for i in 16 { output[i] = 0; }
    gs_page::write_u16(output,0,size.bytes as u16); gs_page::write_u64(output,4,row);
    assert(gs_key::encode(terms,output[16..16 + size.bytes]) == 0);
    let values = [gs_value::Value { descriptor: TYPES[1], is_null: false, bytes: "typed café" }]; let payload = gs_value::row_size(values);
    assert(payload.status == 0); gs_page::write_u32(output,12,payload.bytes as u32);
    assert(gs_value::encode_row(values,output[16 + size.bytes..16 + size.bytes + payload.bytes]) == 0); return 16 + size.bytes + payload.bytes;
}
fn insert(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree&, bytes: const u8[:]) {
    let status, root = gs_btree::insert(pager,broker,tree,bytes); assert(status == 0); tree.root = root;
}
fn create(pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle, count: i64) -> Image {
    let identity = gs_format::Identity { uuid: [61;16] }; let contract = gs_format::production_contract();
    let made = gs_pager::create(pager,broker,owner,identity,contract,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT);
    assert(made.status == 0); let db = made.index; assert(gs_pager::begin(pager,broker,db) == 0); assert(gs_pager::begin_statement(pager,broker,db) == 0);
    let made_table = gs_btree::create(pager,broker,db,16,gs_page::TREE_TABLE); let made_index = gs_btree::create(pager,broker,db,17,gs_page::TREE_INDEX);
    assert(made_table.status == 0 && made_index.status == 0); var table = made_table.tree; var index = made_index.tree;
    var blob: u8[1100] = [73;1100]; var row: u8[2048] = [0;2048]; var cell: u8[2048] = [0;2048];
    for i in count {
        let id = (i + 1) as u64; let values = [gs_value::Value { is_null: false, integer: id as i64 },
            gs_value::Value { descriptor: TYPES[1], is_null: false, bytes: "typed café" },
            gs_value::Value { descriptor: TYPES[2], is_null: false, real: 1.25 },
            gs_value::Value { descriptor: TYPES[3], is_null: false, integer: if id % 2 == 0 { 1 } else { 0 } },
            gs_value::Value { descriptor: TYPES[4], is_null: false, bytes: blob }];
        let size = gs_value::row_size(values); assert(size.status == 0); assert(gs_value::encode_row(values,row[..size.bytes]) == 0);
        let length, status = gs_btree::row_cell(pager,broker,table,id,1,row[..size.bytes],cell); assert(status == 0); insert(pager,broker,table,cell[..length]);
        if id % 2 == 0 { let length = index_cell(cell,id,-(id as i64)); insert(pager,broker,index,cell[..length]); }
    }
    var catalog = gs_btree::Tree { db: db, root: 2, owner: 1, kind: gs_page::TREE_CATALOG }; var record: u8[4096] = [0;4096];
    let table_length = table_record(record,table.root,count as u64); let length, status = gs_btree::row_cell(pager,broker,catalog,16,1,record[..table_length],cell);
    assert(status == 0); insert(pager,broker,catalog,cell[..length]);
    let index_length = index_record(record,index.root); let index_cell_length, index_status = gs_btree::row_cell(pager,broker,catalog,17,2,record[..index_length],cell);
    assert(index_status == 0); insert(pager,broker,catalog,cell[..index_cell_length]);
    let first_free = gs_btree::create(pager,broker,db,32,gs_page::TREE_TABLE); let second_free = gs_btree::create(pager,broker,db,33,gs_page::TREE_TABLE);
    assert(first_free.status == 0 && second_free.status == 0);
    assert(gs_pager::free_page(pager,broker,db,first_free.tree.root) == 0); assert(gs_pager::free_page(pager,broker,db,second_free.tree.root) == 0);
    var state = gs_pager::state(pager,broker,db).state; state.catalog_root = catalog.root; state.next_object_id = 18;
    assert(gs_pager::put_state(pager,broker,db,state) == 0); assert(gs_pager::commit_statement(pager,broker,db) == 0); assert(gs_pager::commit(pager,broker,db) == 0);
    return Image { db,table,index,first_free.tree.root };
}
fn frame(pager: gs_pager::Store&, db: i64, id: u64) -> i64 {
    pager.databases[db].work = gs_work::unlimited(); let slot = gs_pager::lookup(pager,db,id); assert(slot >= 0); return pager.pages[slot].committed;
}
