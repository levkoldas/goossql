import goossql from "../../src";
import goossql.analyze;
import .integrity_fixture;
namespace gs_analyze_fixture;

// Ordinary production catalog/row/tree encoders create an old physical layout,
// an added default, a virtual column, a partial expression index and a composite
// Boolean/expression index. No ANALYZE callback supplies invented rows.
fn put(fields: gs_catalog::Field[:], at: i64, pool: u8[:], used: i64&, tag: u16, value: const u8[:]) {
    gs_integrity_fixture::put(fields,at,pool,used,tag,value);
}
fn number(fields: gs_catalog::Field[:], at: i64, pool: u8[:], used: i64&, tag: u16, value: u64, width: i64 = 8) {
    gs_integrity_fixture::number(fields,at,pool,used,tag,value,width);
}
fn column(output: u8[:], id: u64, name: const u8[:], generated: bool) -> i64 {
    gs_page::write_u64(output,0,id); assert(gs_value::encode_type(gs_value::Type {},output[12..20]) == 0);
    gs_page::write_u32(output,20,name.len as u32); output[24..24 + name.len].move_from(name); var at = 24 + name.len;
    if generated { gs_page::write_u32(output,at,0); at += 4; }
    else {
        let value = gs_value::Value { is_null: false, integer: 7 }; let size = gs_schema_expression::default_size(value);
        gs_page::write_u32(output,at,size.bytes as u32); at += 4;
        assert(gs_schema_expression::encode_default(value,output[at..at + size.bytes]) == 0); at += size.bytes;
    }
    output[at] = if generated { 2 } else { 0 }; at += 4;
    let expression_bytes = if generated { gs_integrity_fixture::expression(output[at + 4..],1,true) } else { 0 };
    gs_page::write_u32(output,at,expression_bytes as u32); return at + 4 + expression_bytes;
}
fn table_record(output: u8[:], root: u64, count: u64) -> i64 {
    var original: u8[4096] = [0;4096]; let length = gs_integrity_fixture::table_record(original,root,count);
    let bytes = original[..length]; let old = gs_catalog::decode(bytes); assert(old.status == 0);
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var pool: u8[8192] = [0;8192]; var used: i64 = 0;
    put(fields,0,pool,used,1,"t"); number(fields,1,pool,used,2,1); number(fields,2,pool,used,3,1,4);
    put(fields,3,pool,used,4,"CREATE TABLE t(a BIGINT,b TEXT,c DOUBLE,d BOOLEAN,e BLOB,v BIGINT GENERATED ALWAYS AS(-a) VIRTUAL,added BIGINT DEFAULT 7)");
    var deps: u8[60] = [0;60]; gs_page::write_u32(deps,0,2);
    for i in 2 {
        let at = 4 + i * 28; gs_page::write_u32(deps,at,24); gs_page::write_u64(deps,at + 4,16);
        gs_page::write_u64(deps,at + 12,if i == 0 { gs_catalog::MAX_ID } else { 1 });
        gs_page::write_u32(deps,at + 20,gs_catalog::READ | gs_catalog::STRUCTURAL);
    }
    put(fields,4,pool,used,5,deps); number(fields,5,pool,used,100,root); number(fields,6,pool,used,101,count + 1); number(fields,7,pool,used,102,2,4);
    let old_columns = gs_catalog::data(bytes,old,103); var columns: u8[2048] = [0;2048]; columns[..old_columns.len].move_from(old_columns);
    gs_page::write_u32(columns,0,7); var at = old_columns.len;
    for i in 2 {
        let size = column(columns[at + 4..],(i + 6) as u64,if i == 0 { "v" } else { "added" },i == 0);
        gs_page::write_u32(columns,at,size as u32); at += 4 + size;
    }
    put(fields,8,pool,used,103,columns[..at]); var layouts: u8[116] = [0;116]; let previous = gs_catalog::data(bytes,old,104);
    layouts[..previous.len].move_from(previous); gs_page::write_u32(layouts,0,2); at = previous.len;
    gs_page::write_u32(layouts,at,56); gs_page::write_u32(layouts,at + 4,2); gs_page::write_u16(layouts,at + 8,6);
    for i in 6 { gs_page::write_u64(layouts,at + 12 + i * 8,if i == 5 { 7 } else { (i + 1) as u64 }); }
    put(fields,9,pool,used,104,layouts); let empty: u8[4] = [0;4]; put(fields,10,pool,used,105,empty);
    let encoded = gs_catalog::encode(gs_catalog::TABLE,16,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn composite_record(output: u8[:], root: u64) -> i64 {
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var pool: u8[4096] = [0;4096]; var used: i64 = 0;
    put(fields,0,pool,used,1,"ix_composite"); number(fields,1,pool,used,2,3); number(fields,2,pool,used,3,1,4);
    put(fields,3,pool,used,4,"CREATE INDEX ix_composite ON t(d,-a DESC)");
    var deps: u8[88] = [0;88]; gs_page::write_u32(deps,0,3);
    for i in 3 {
        let at = 4 + 28 * i; gs_page::write_u32(deps,at,24); gs_page::write_u64(deps,at + 4,16);
        gs_page::write_u64(deps,at + 12,if i == 0 { gs_catalog::MAX_ID } else if i == 1 { 4 } else { 1 });
        gs_page::write_u32(deps,at + 20,gs_catalog::READ | gs_catalog::STRUCTURAL);
    }
    put(fields,4,pool,used,5,deps); number(fields,5,pool,used,110,16); number(fields,6,pool,used,111,root);
    var terms: u8[1024] = [0;1024]; gs_page::write_u32(terms,0,2); gs_page::write_u32(terms,4,24);
    assert(gs_value::encode_type(gs_value::Type { tag: gs_value::BOOLEAN },terms[12..20]) == 0);
    gs_page::write_u32(terms,20,8); gs_page::write_u64(terms,24,4); let at: i64 = 32;
    terms[at + 4] = 1; terms[at + 5] = 1; terms[at + 6] = 1;
    assert(gs_value::encode_type(gs_value::Type {},terms[at + 8..at + 16]) == 0);
    let expression_bytes = gs_integrity_fixture::expression(terms[at + 20..],1,true);
    gs_page::write_u32(terms,at,16 + expression_bytes as u32); gs_page::write_u32(terms,at + 16,expression_bytes as u32);
    put(fields,7,pool,used,112,terms[..at + 20 + expression_bytes]); number(fields,8,pool,used,113,0,4);
    number(fields,9,pool,used,114,gs_catalog::MAX_ID); let empty: u8[4] = [0;4]; put(fields,10,pool,used,116,empty);
    let encoded = gs_catalog::encode(gs_catalog::INDEX,18,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn create(pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle, count: i64) -> i64 {
    let image = gs_integrity_fixture::create(pager,broker,owner,count); let db = image.db;
    assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
    let created = gs_btree::create(pager,broker,db,18,gs_page::TREE_INDEX); assert(created.status == 0); var composite = created.tree;
    var cell: u8[2048] = [0;2048];
    for i in count {
        let terms = [gs_key::Term { value: gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, is_null: false, integer: if (i + 1) % 2 == 0 { 1 } else { 0 } } },
            gs_key::Term { value: gs_value::Value { is_null: false, integer: -(i + 1) }, descending: true }];
        let size = gs_key::size(terms); assert(size.status == 0); for j in 16 { cell[j] = 0; }
        gs_page::write_u16(cell,0,size.bytes as u16); gs_page::write_u64(cell,4,(i + 1) as u64);
        assert(gs_key::encode(terms,cell[16..16 + size.bytes]) == 0); gs_integrity_fixture::insert(pager,broker,composite,cell[..16 + size.bytes]);
    }
    var catalog = gs_catalog::tree(pager,broker,db).tree; var record: u8[8192] = [0;8192]; var probe: u8[32] = [0;32];
    gs_catalog::probe(16,probe); let erased, root = gs_btree::erase(pager,broker,catalog,probe); assert(erased == 0); catalog.root = root;
    let table_bytes = table_record(record,image.table.root,count as u64);
    let table_cell, table_status = gs_btree::row_cell(pager,broker,catalog,16,gs_catalog::TABLE as u32,record[..table_bytes],cell);
    assert(table_status == 0); gs_integrity_fixture::insert(pager,broker,catalog,cell[..table_cell]);
    let index_bytes = composite_record(record,composite.root);
    let index_cell, index_status = gs_btree::row_cell(pager,broker,catalog,18,gs_catalog::INDEX as u32,record[..index_bytes],cell);
    assert(index_status == 0); gs_integrity_fixture::insert(pager,broker,catalog,cell[..index_cell]);
    var state = gs_pager::state(pager,broker,db).state; state.catalog_root = catalog.root; state.next_object_id = 19;
    assert(gs_pager::put_state(pager,broker,db,state) == 0 && gs_pager::commit_statement(pager,broker,db) == 0 && gs_pager::commit(pager,broker,db) == 0);
    return db;
}
// Only statistics publication is requested by this fixture. Its real format,
// counts and references are validated by the catalog and statistics decoders;
// any requested semantic/physical phase or other candidate is rejected.
fn verify(context: gs_work::Pure&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, old: const u8[:], bytes: const u8[:], phases: u32) -> i32 {
    if phases != 0 || bytes.len == 0 { return gs_catalog::MISUSE; }
    let record = gs_catalog::decode(bytes);
    if record.status != 0 || record.kind != gs_catalog::STATISTICS { return gs_catalog::MISUSE; }
    var meter = pager.databases[db].work;
    let decoded = gs_statistics::decode(gs_catalog::data(bytes,record,153),gs_page::read_u64(gs_catalog::data(bytes,record,152),0),meter,context,gs_work::uninterrupted);
    pager.databases[db].work = meter; return decoded.status;
}
// ANALYZE's wire/physical fixture intentionally establishes codec validity only.
// It contains no views or triggers and is not a canonical-binding proof.
fn verify_schema(context: gs_work::Pure&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, bytes: const u8[:]) -> i32 {
    let record = gs_catalog::decode(bytes);
    if record.status != 0 { return record.status; }
    if record.kind != gs_catalog::TABLE && record.kind != gs_catalog::INDEX { return gs_catalog::FORMAT_UNSUPPORTED; }
    return record.status;
}
