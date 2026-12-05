import goossql from "../../src";
import goossql.query_source;
import goossql.query_compile;
import goossql.host_pool;
import goossql.plan_store;
import goossql.bindings;

extern fn definition(provider: u32, out: gs_host_native::Definition&) = "gs_query_source_definition";
extern fn mode(value: u32) = "gs_query_source_mode";
extern fn count(field: u32) -> u64 = "gs_query_source_count";
const TEXT = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
const BLOB = gs_value::Type { tag: gs_value::BLOB };
const OPTIONS = gs_query_source::Options { batch_rows: 3, batch_bytes: 8192, expression_bytes: 1024, error_bytes: 1024 };
// The C embedding owns these until goose_exit, including every borrowed VM
// carrier in recursive evaluation. Registry/catalog owners below remain scoped.
var broker = gs_memory::Broker {};
var executions = gs_query_execute::Pool {};
var execution_accounting = gs_query_execute::Accounting {};
var runs = gs_temporary::RunPool {};
var run_accounting = gs_temporary::RunAccounting {};
var slab = gs_slab::Pool {};
var rows = gs_query_rows::Pool {};
var hashes = gs_query_join::HashIndex {};
var sorts = gs_query_sort::Cursor {};
var stored_plans = gs_plan_store::Store {};
var plan_receipts = gs_plan_store::Receipts {};
var current = gs_plan_store::empty(stored_plans);
var json: gs_json::Budget? = null;
var source_pool = gs_query_source::Pool {};
var source_accounting = gs_query_source::Accounting {};
var programs = gs_schema_program::Pool {};
var program_accounting = gs_schema_program::Accounting {};
var host_pool = gs_host_pool::Pool {};
var host_accounting = gs_host_pool::Accounting {};
var host_handle = gs_host_pool::Handle {};
var parameter_pool = gs_bindings::Pool {};
var parameter_accounting = gs_bindings::Accounting {};
fn make_binding(owner: gs_memory::Handle, descriptor: gs_value::Type, value: gs_value::Value) -> gs_bindings::Handle {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let made = gs_bindings::create_metered(parameter_pool,parameter_accounting,broker,owner,[descriptor],meter,context,gs_work::uninterrupted);
    assert(made.status == 0);
    assert(gs_bindings::bind_metered(parameter_pool,parameter_accounting,broker,made.handle,1,value,meter,context,gs_work::uninterrupted).status == 0);
    return made.handle;
}
fn active_host() -> gs_host::Registry& {
    let index = gs_host_pool::registry_index(host_pool,broker,host_handle); assert(index >= 0);
    return host_pool.contexts[index];
}
fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn text(value: const u8[:]) -> gs_value::Value { return gs_value::Value { descriptor: TEXT, is_null: false, bytes: value }; }
fn blob(value: const u8[:]) -> gs_value::Value { return gs_value::Value { descriptor: BLOB, is_null: false, bytes: value }; }
struct Ports {
    pager: gs_pager::Store&, tracker: gs_native_budget::Tracker&,
    schemas: const gs_table_schema::Descriptor[:],
    plan: gs_relational::View, owner: gs_memory::Handle, epoch: u64,
    clock: gs_builtin::StatementClock&, cancelled: bool = false, no_values: const gs_value::Value[:],
    binding: gs_bindings::Handle = gs_bindings::Handle {}, force_scan: bool = false
}
fn poll(c: Ports&) -> i32 { return if c.cancelled { gs_work::CANCELLED } else { 0 }; }
fn open<F>(c: Ports&, identity: gs_query_execute::Identity, node_id: i64, node: gs_relational::Node,
    source: gs_relational::Source, args: const gs_value::Value[:], meter: gs_work::Meter&) -> gs_query_execute::Opened {
    var selected = source; if c.force_scan { selected.index_id = 0; selected.covering = false; selected.index_reverse = false; }
    return gs_query_source::open(source_pool,source_accounting,broker,c.pager,active_host(),c.tracker,programs,c.schemas,
        c.epoch,current,c.owner,identity,node_id,node,selected,if c.force_scan { c.no_values } else { args },
        OPTIONS,gs_host_native::Policy {},meter,c,F);
}
fn next<F>(c: Ports&, identity: gs_query_execute::Identity, cursor: u64, output: u8[:], meter: gs_work::Meter&,
    demand: gs_query_execute::Demand = gs_query_execute::Demand { rows: gs_query_rows::MAX_ROWS }) -> gs_query_execute::Pulled {
    return gs_query_source::next(source_pool,source_accounting,broker,c.pager,active_host(),c.tracker,programs,c.schemas,
        c.epoch,current,identity,cursor,output,json,c.clock,meter,c,demand,F);
}
fn close(c: Ports&, identity: gs_query_execute::Identity, cursor: u64, primary: gs_query_execute::Diagnostic) -> gs_query_execute::Diagnostic {
    return gs_query_source::close(source_pool,broker,active_host(),c.tracker,identity,cursor,primary);
}
fn call<F>(c: Ports&, identity: gs_query_execute::Identity, registry: u64, function: u64,
    arguments: const gs_value::Value[:], descriptor: gs_value::Type, arena: u8[:], meter: gs_work::Meter&) -> gs_expression::InputResult {
    return gs_query_source::call(source_pool,source_accounting,broker,active_host(),c.owner,identity,current.function_epoch,registry,function,
        arguments,descriptor,arena,OPTIONS,gs_host_native::Policy {},meter,c,F);
}
fn fixture_schema(c: gs_work::Pure&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, bytes: const u8[:]) -> i32 {
    // This read-path fixture supplies encoded layouts, not canonical DDL.
    let record = gs_catalog::decode(bytes); if record.status != 0 { return record.status; }
    if record.kind != gs_catalog::TABLE && record.kind != gs_catalog::INDEX && record.kind != gs_catalog::CONSTRAINT_OBJECT { return gs_catalog::FORMAT_UNSUPPORTED; }
    return record.status;
}
fn put(fields: gs_catalog::Field[:], index: i64, bytes: u8[:], used: i64&, tag: u16, value: const u8[:]) {
    fields[index] = gs_catalog::Field { tag,used,value.len }; bytes[used..used + value.len].move_from(value); used += value.len;
}
fn number(fields: gs_catalog::Field[:], index: i64, bytes: u8[:], used: i64&, tag: u16, value: u64, width: i64 = 8) {
    var encoded: u8[8] = [0;8]; assert(gs_page::write_uint_le(encoded,0,width,value) == 0); put(fields,index,bytes,used,tag,encoded[..width]);
}
fn expression(output: u8[:], column: u64, operator: u16, literal: i64) -> i64 {
    var atoms: u8[128] = [0;128]; gs_page::write_u64(atoms,0,16); gs_page::write_u64(atoms,8,column);
    let value = integer(literal); let size = gs_schema_expression::default_size(value); assert(size.status == 0);
    assert(gs_schema_expression::encode_default(value,atoms[24..24 + size.bytes]) == 0); gs_page::write_u16(atoms,24 + size.bytes,operator);
    let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::LITERAL, atom: 24, atom_length: size.bytes },
        gs_schema_expression::Node { opcode: gs_schema_expression::BINARY,
            descriptor: if operator >= gs_expression::EQUAL && operator <= gs_expression::GREATER_EQUAL { gs_expression::boolean_type() } else { gs_value::Type {} },
            children: 0, child_count: 2, atom: 24 + size.bytes, atom_length: 2 }];
    let edges = [0 as u32,1]; let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..26 + size.bytes], root_index: 2 };
    let result = gs_schema_expression::encode(tree,output); assert(result.status == 0); return result.bytes;
}
fn column(output: u8[:], id: u64, name: const u8[:], descriptor: gs_value::Type, dropped: bool,
    default_value: const u8[:], generated: u8, expression: const u8[:]) -> i64 {
    gs_page::write_u64(output,0,id); gs_page::write_u32(output,8,if dropped { 1 } else { 0 });
    assert(gs_value::encode_type(descriptor,output[12..20]) == 0); gs_page::write_u32(output,20,name.len as u32);
    output[24..24 + name.len].move_from(name); var offset = 24 + name.len;
    gs_page::write_u32(output,offset,default_value.len as u32); offset += 4; output[offset..offset + default_value.len].move_from(default_value); offset += default_value.len;
    output[offset] = generated; output[offset + 1] = 0; output[offset + 2] = 0; output[offset + 3] = 0;
    gs_page::write_u32(output,offset + 4,expression.len as u32); offset += 8;
    output[offset..offset + expression.len].move_from(expression); return offset + expression.len;
}
fn record(output: u8[:], root: u64) -> i64 {
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var payload: u8[8192] = [0;8192]; var used: i64 = 0;
    put(fields,0,payload,used,1,"t"); number(fields,1,payload,used,2,1); number(fields,2,payload,used,3,1,4);
    put(fields,3,payload,used,4,"CREATE TABLE t(a BIGINT,added BIGINT DEFAULT 7,stored_value BIGINT GENERATED ALWAYS AS(a*3) STORED,v BIGINT GENERATED ALWAYS AS(a+added) VIRTUAL,bad BIGINT GENERATED ALWAYS AS(a/0) VIRTUAL,label TEXT DEFAULT 'fallback')");
    var empty: u8[4] = [0;4]; put(fields,4,payload,used,5,empty); number(fields,5,payload,used,100,root);
    number(fields,6,payload,used,101,3); number(fields,7,payload,used,102,2,4);
    var add: u8[512] = [0;512]; var stored: u8[512] = [0;512]; var bad: u8[512] = [0;512];
    var atoms: u8[50] = [0;50]; gs_page::write_u64(atoms,0,16); gs_page::write_u64(atoms,8,10);
    gs_page::write_u64(atoms,24,16); gs_page::write_u64(atoms,32,30); gs_page::write_u16(atoms,48,gs_expression::ADD);
    let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom: 24, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::BINARY, children: 0, child_count: 2, atom: 48, atom_length: 2 }];
    let edges = [0 as u32,1]; let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms, root_index: 2 };
    let virtual = gs_schema_expression::encode(tree,add); assert(virtual.status == 0);
    let stored_length = expression(stored,10,gs_expression::MULTIPLY,3); let bad_length = expression(bad,10,gs_expression::DIVIDE,0);
    var default_number: u8[64] = [0;64]; var default_text: u8[64] = [0;64];
    let default_size = gs_schema_expression::default_size(integer(7)); assert(gs_schema_expression::encode_default(integer(7),default_number[..default_size.bytes]) == 0);
    let label = text("fallback"); let label_size = gs_schema_expression::default_size(label); assert(gs_schema_expression::encode_default(label,default_text[..label_size.bytes]) == 0);
    var columns: u8[4096] = [0;4096]; var position: i64 = 4; gs_page::write_u32(columns,0,7);
    let ids = [10 as u64,2,30,40,50,60,70]; let names: const u8[:][7] = ["a","gone","added","stored_value","v","bad","label"];
    for i in 7 {
        let expression_bytes = if i == 3 { stored[..stored_length] } else if i == 4 { add[..virtual.bytes] } else if i == 5 { bad[..bad_length] } else { add[..0] };
        let default_bytes = if i == 2 { default_number[..default_size.bytes] } else if i == 6 { default_text[..label_size.bytes] } else { default_number[..0] };
        let length = column(columns[position + 4..],ids[i],names[i],if i == 6 { TEXT } else { gs_value::Type {} },i == 1,
            default_bytes,if i == 3 { 1 } else if i == 4 || i == 5 { 2 } else { 0 },expression_bytes);
        gs_page::write_u32(columns,position,length as u32); position += 4 + length;
    }
    put(fields,8,payload,used,103,columns[..position]);
    var layouts: u8[84] = [0;84]; gs_page::write_u32(layouts,0,2); gs_page::write_u32(layouts,4,32);
    gs_page::write_u32(layouts,8,1); gs_page::write_u16(layouts,12,3);
    gs_page::write_u64(layouts,16,10); gs_page::write_u64(layouts,24,2); gs_page::write_u64(layouts,32,40);
    gs_page::write_u32(layouts,40,40); gs_page::write_u32(layouts,44,2); gs_page::write_u16(layouts,48,4);
    gs_page::write_u64(layouts,52,70); gs_page::write_u64(layouts,60,30); gs_page::write_u64(layouts,68,40); gs_page::write_u64(layouts,76,10);
    put(fields,9,payload,used,104,layouts); put(fields,10,payload,used,105,empty);
    let encoded = gs_catalog::encode(gs_catalog::TABLE,16,fields,payload[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn insert(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree&, key: u64, version: u32, row: const u8[:]) {
    var cell: u8[2048] = [0;2048]; let size, status = gs_btree::row_cell(pager,broker,tree,key,version,row,cell); assert(status == 0);
    let changed, root = gs_btree::insert(pager,broker,tree,cell[..size]); assert(changed == 0); tree.root = root;
}
fn nonnull_expression(output: u8[:]) -> i64 {
    var atoms: u8[28] = [0;28]; gs_page::write_u64(atoms,0,16); gs_page::write_u64(atoms,8,30);
    gs_page::write_u16(atoms,24,gs_expression::IS_NULL); gs_page::write_u16(atoms,26,gs_expression::BOOLEAN_NOT);
    let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::UNARY, descriptor: gs_expression::boolean_type(),
            children: 0, child_count: 1, atom: 24, atom_length: 2 },
        gs_schema_expression::Node { opcode: gs_schema_expression::UNARY, descriptor: gs_expression::boolean_type(),
            children: 1, child_count: 1, atom: 26, atom_length: 2 }];
    let edges = [0 as u32,1]; let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms, root_index: 2 };
    let result = gs_schema_expression::encode(tree,output); assert(result.status == 0); return result.bytes;
}
fn difference_expression(output: u8[:]) -> i64 {
    var atoms: u8[50] = [0;50];
    for i in 2 { gs_page::write_u64(atoms,i * 24,16); gs_page::write_u64(atoms,i * 24 + 8,10); }
    gs_page::write_u16(atoms,48,gs_expression::SUBTRACT);
    let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom: 24, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::BINARY, children: 0, child_count: 2, atom: 48, atom_length: 2 }];
    let edges = [0 as u32,1]; let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms, root_index: 2 };
    let result = gs_schema_expression::encode(tree,output); assert(result.status == 0); return result.bytes;
}
fn index_record(output: u8[:], id: u64, root: u64) -> i64 {
    var fields: gs_catalog::Field[12] = [gs_catalog::Field {};12]; var payload: u8[4096] = [0;4096]; var used: i64 = 0;
    let names: const u8[:][8] = ["ia","iexpr","ipart","icomposite","inull","istronger","istrict","idesc"];
    put(fields,0,payload,used,1,names[id - 17]); number(fields,1,payload,used,2,id - 15); number(fields,2,payload,used,3,1,4);
    put(fields,3,payload,used,4,"CREATE INDEX fixture ON t(a)");
    var dependencies: u8[116] = [0;116]; gs_page::write_u32(dependencies,0,4);
    let columns = [gs_catalog::MAX_ID,10 as u64,30,70];
    for i in columns.len {
        gs_page::write_u32(dependencies,4 + i * 28,24); gs_page::write_u64(dependencies,8 + i * 28,16);
        gs_page::write_u64(dependencies,16 + i * 28,columns[i]); gs_page::write_u32(dependencies,24 + i * 28,
            if i == 0 { gs_catalog::STRUCTURAL } else { gs_catalog::READ | gs_catalog::STRUCTURAL });
    }
    put(fields,4,payload,used,5,dependencies); number(fields,5,payload,used,110,16); number(fields,6,payload,used,111,root);
    let composite = id == 20 || id == 24;
    var terms: u8[1024] = [0;1024]; gs_page::write_u32(terms,0,if composite { 2 } else { 1 }); var position: i64 = 4;
    for t in (if composite { 2 } else { 1 }) {
        let base = position + 4; let is_text = id == 20 && t == 0;
        terms[base] = if id == 18 || (id == 24 && t == 0) { 1 } else { 0 };
        terms[base + 1] = if composite && t == 1 { 1 } else { 0 }; terms[base + 2] = terms[base + 1];
        assert(gs_value::encode_type(if is_text { TEXT } else { gs_value::Type {} },terms[base + 4..base + 12]) == 0);
        var length: i64 = 24;
        if id == 18 { length = 16 + expression(terms[base + 16..],10,gs_expression::ADD,1); }
        else if id == 24 && t == 0 { length = 16 + difference_expression(terms[base + 16..]); }
        else { gs_page::write_u64(terms,base + 16,if is_text { 70 } else if id == 19 || id == 21 || id == 22 { 30 } else { 10 }); }
        gs_page::write_u32(terms,base + 12,(length - 16) as u32); gs_page::write_u32(terms,position,length as u32); position += 4 + length;
    }
    put(fields,7,payload,used,112,terms[..position]); number(fields,8,payload,used,113,if id == 19 || id >= 22 { 1 } else { 0 },4);
    number(fields,9,payload,used,114,gs_catalog::MAX_ID); var empty: u8[4] = [0;4];
    var partial: u8[512] = [0;512]; var count: i64 = 11;
    if id == 19 || id == 22 || id == 23 {
        let length = if id == 23 { nonnull_expression(partial) } else {
            expression(partial,10,if id == 19 { gs_expression::EQUAL } else { gs_expression::GREATER },if id == 19 { 5 } else { 4 }) };
        put(fields,10,payload,used,115,partial[..length]); count = 12;
    }
    put(fields,count - 1,payload,used,116,empty);
    let encoded = gs_catalog::encode(gs_catalog::INDEX,id,fields[..count],payload[..used],output);
    assert(encoded.status == 0); return encoded.bytes;
}
fn populate_indexes(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, catalog: gs_btree::Tree&) {
    for id in 17..25 {
        let created = gs_btree::create(pager,broker,db,id as u64,gs_page::TREE_INDEX); assert(created.status == 0); var tree = created.tree;
        for row in 1..3 {
            if (id == 19 || id == 23) && row == 2 { continue; }
            var values = [gs_key::Term { value: integer(row + 4) },gs_key::Term { value: integer(row + 4), descending: true }];
            var count: i64 = 1;
            if id == 18 { values[0].value = integer(row + 5); }
            else if id == 19 || id == 21 || id == 22 { values[0].value = if row == 1 { integer(7) } else { gs_value::Value {} }; }
            else if id == 20 { values[0].value = text(if row == 1 { "fallback" } else { "new" }); count = 2; }
            else if id == 24 { values[0].value = integer(0); count = 2; }
            var key: u8[1024] = [0;1024]; let size = gs_key::size(values[..count]); assert(size.status == 0 && gs_key::encode(values[..count],key[..size.bytes]) == 0);
            var cell: u8[2048] = [0;2048]; let length = gs_query_index::probe(cell,key[..size.bytes],row as u64);
            let status, root = gs_btree::insert(pager,broker,tree,cell[..length]); assert(status == 0); tree.root = root;
        }
        var encoded: u8[8192] = [0;8192]; let length = index_record(encoded,id as u64,tree.root);
        insert(pager,broker,catalog,id as u64,gs_catalog::INDEX as u32,encoded[..length]);
    }
}
fn populate_database(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, cache: gs_catalog::Cache&, session: gs_catalog::Session&) {
    assert(gs_pager::begin(pager,broker,db) == 0);
    assert(gs_pager::begin_statement(pager,broker,db) == 0); let created = gs_btree::create(pager,broker,db,16,gs_page::TREE_TABLE); assert(created.status == 0);
    var table = created.tree; var bytes: u8[2048] = [0;2048];
    let old = [integer(5),integer(999),integer(15)]; let old_size = gs_value::row_size(old); assert(gs_value::encode_row(old,bytes[..old_size.bytes]) == 0);
    insert(pager,broker,table,1,1,bytes[..old_size.bytes]);
    let current = [text("new"),gs_value::Value {},integer(18),integer(6)]; let current_size = gs_value::row_size(current); assert(gs_value::encode_row(current,bytes[..current_size.bytes]) == 0);
    insert(pager,broker,table,2,2,bytes[..current_size.bytes]);
    var encoded: u8[8192] = [0;8192]; let length = record(encoded,table.root);
    let opened = gs_catalog::tree(pager,broker,db); assert(opened.status == 0); var catalog = opened.tree;
    insert(pager,broker,catalog,16,gs_catalog::TABLE as u32,encoded[..length]);
    populate_indexes(pager,broker,db,catalog);
    var state = gs_pager::state(pager,broker,db); assert(state.status == 0); state.state.catalog_root = catalog.root; state.state.next_object_id = 25;
    assert(gs_pager::put_state(pager,broker,db,state.state) == 0); assert(gs_pager::commit_statement(pager,broker,db) == 0);
    assert(gs_pager::commit(pager,broker,db) == 0);
    var pure = gs_work::Pure {}; let loaded = gs_catalog::open(pager,broker,db,session,cache,pure,fixture_schema);
    if loaded != 0 { print("indexed catalog open=",loaded," entries=",cache.count); } assert(loaded == 0);
    assert(cache.valid && cache.count == 9);
}
fn compare(row: const u8[:], expected: const gs_value::Value[:]) {
    let directory = gs_value::validate_directory(row); assert(directory.status == 0 && directory.fields == expected.len);
    for column in expected.len {
        let decoded = gs_value::decode_field(row,directory,column,expected[column].descriptor); assert(decoded.status == 0);
        assert(decoded.value.is_null == expected[column].is_null);
        if !expected[column].is_null { assert(decoded.value.integer == expected[column].integer && decoded.value.real == expected[column].real && decoded.value.bytes == expected[column].bytes); }
    }
}
fn table_row(c: Ports&, node: gs_relational::Node, row: const u8[:], second: bool) {
    let directory = gs_value::validate_directory(row); assert(directory.status == 0 && directory.fields == node.required.count);
    for column in node.required.count {
        let field = c.plan.fields[c.plan.ids[node.required.start + column]];
        let decoded = gs_value::decode_field(row,directory,column,field.descriptor); assert(decoded.status == 0);
        if field.column_id == 10 { assert(!decoded.value.is_null && decoded.value.integer == (if second { 6 } else { 5 })); }
        else if field.column_id == 40 { assert(!decoded.value.is_null && decoded.value.integer == (if second { 18 } else { 15 })); }
        else if field.column_id == 50 { assert(decoded.value.is_null == second); if !second { assert(decoded.value.integer == 12); } }
        else if field.column_id == 70 { assert(!decoded.value.is_null && decoded.value.bytes == (if second { "new" } else { "fallback" })); }
        else { assert(false); }
    }
}
fn direct(c: Ports&, table: bool) {
    var node_id: i64 = -1; for i in c.plan.nodes.len { if c.plan.nodes[i].kind == (if table { gs_relational::SCAN } else { gs_relational::PROVIDER }) { node_id = i; break; } }
    assert(node_id >= 0); let node = c.plan.nodes[node_id]; var source = c.plan.sources[node.spec];
    source.reuse_leaf = table;
    let identity = gs_query_execute::Identity { 9801,1 }; var meter = gs_work::unlimited(); var bytes: u8[4096] = [0;4096];
    let opened = open(c,identity,node_id,node,source,c.no_values,meter,poll); assert(opened.diagnostic.status == 0 && opened.cursor != 0);
    let concurrent = open(c,identity,node_id,node,source,c.no_values,meter,poll); assert(concurrent.diagnostic.status == 0 && concurrent.cursor != opened.cursor);
    let first = next(c,identity,opened.cursor,bytes[..0],meter,poll); assert(first.diagnostic.status == 0 && first.required > 0 && first.bytes == 0 && !first.done);
    let callbacks = count(1); let repeated = next(c,identity,opened.cursor,bytes[..0],meter,poll);
    assert(repeated.required == first.required && repeated.bytes == 0 && count(1) == callbacks);
    let wrong = gs_query_execute::Identity { identity.runtime,identity.invocation + 1 };
    assert(next(c,wrong,opened.cursor,bytes,meter,poll).diagnostic.status == gs_query_source::MISUSE);
    var produced = next(c,identity,opened.cursor,bytes,meter,poll); assert(produced.diagnostic.status == 0 && produced.bytes == first.required);
    if table { table_row(c,node,bytes[..produced.bytes],false); }
    else { let raw: u8[2] = [255,0]; let expected = [text("abc"),blob(raw)]; compare(bytes[..produced.bytes],expected); }
    produced = next(c,identity,opened.cursor,bytes,meter,poll); assert(produced.diagnostic.status == 0 && produced.bytes > 0);
    if table { table_row(c,node,bytes[..produced.bytes],true); }
    else { let expected = [gs_value::Value { descriptor: TEXT },blob("")]; compare(bytes[..produced.bytes],expected);
        produced = next(c,identity,opened.cursor,bytes,meter,poll); let raw: u8[1] = [7]; let last = [text("xyz"),blob(raw)]; compare(bytes[..produced.bytes],last); }
    assert(next(c,identity,opened.cursor,bytes,meter,poll).done); assert(close(c,identity,opened.cursor,gs_query_execute::Diagnostic {}).status == 0);
    assert(next(c,identity,opened.cursor,bytes,meter,poll).diagnostic.status == gs_query_source::MISUSE);
    produced = next(c,identity,concurrent.cursor,bytes,meter,poll); assert(produced.diagnostic.status == 0 && produced.bytes > 0);
    if table {
        table_row(c,node,bytes[..produced.bytes],false);
        let row_count = meter.physical.rows_scanned;
        let short = next(c,identity,concurrent.cursor,bytes[..0],meter,poll);
        assert(short.diagnostic.status == 0 && short.required > 0 && short.bytes == 0);
        let retry = next(c,identity,concurrent.cursor,bytes[..0],meter,poll);
        assert(retry.required == short.required && retry.bytes == 0 && meter.physical.rows_scanned == row_count + 1);
        produced = next(c,identity,concurrent.cursor,bytes,meter,poll);
        assert(produced.diagnostic.status == 0 && produced.bytes > 0);
        table_row(c,node,bytes[..produced.bytes],true);
    }
    c.cancelled = true; var cancelled_meter = gs_work::unlimited(); let cancelled = next(c,identity,concurrent.cursor,bytes,cancelled_meter,poll);
    assert(cancelled.diagnostic.status == gs_work::CANCELLED); assert(close(c,identity,concurrent.cursor,cancelled.diagnostic).status == gs_work::CANCELLED); c.cancelled = false;
    if !table { assert(count(0) == 2 && count(2) == 2 && count(3) == gs_host_native::END_CANCEL as u64); }
    let reopened = open(c,identity,node_id,node,source,c.no_values,meter,poll); assert(reopened.diagnostic.status == 0 && reopened.cursor != opened.cursor && reopened.cursor != concurrent.cursor);
    if table {
        assert(next(c,identity,reopened.cursor,bytes,meter,poll).bytes > 0);
        assert(next(c,identity,reopened.cursor,bytes,meter,poll).bytes > 0);
        let db = c.schemas[0].db;
        let generation = c.pager.databases[db].view_generation;
        gs_pager::invalidate_view(c.pager,db);
        assert(next(c,identity,reopened.cursor,bytes,meter,poll).diagnostic.status == gs_query_source::MISUSE);
        // This test also runs independent indexed cursors on the same fixture.
        c.pager.databases[db].view_generation = generation;
    }
    c.epoch += 1; assert(next(c,identity,reopened.cursor,bytes,meter,poll).diagnostic.status == gs_query_source::MISUSE); c.epoch -= 1;
    assert(close(c,identity,reopened.cursor,gs_query_execute::Diagnostic {}).status == 0);
    if !table {
        // Reusable runtime storage must transfer retained backing even after
        // its previous logical connection owner has been closed.
        let original = c.owner; var other = gs_memory::open(broker,gs_memory::Limits {}).handle; c.owner = other;
        let foreign = open(c,identity,node_id,node,source,c.no_values,meter,poll); assert(foreign.diagnostic.status == 0);
        assert(close(c,identity,foreign.cursor,gs_query_execute::Diagnostic {}).status == 0);
        assert(gs_memory::close(broker,other) == 0); c.owner = original;
        let reused = open(c,identity,node_id,node,source,c.no_values,meter,poll); assert(reused.diagnostic.status == 0 && reused.cursor != foreign.cursor);
        assert(close(c,identity,reused.cursor,gs_query_execute::Diagnostic {}).status == 0);
        assert(next(c,identity,foreign.cursor,bytes,meter,poll).diagnostic.status == gs_query_source::MISUSE);
        let saved = broker.accounts[c.owner.index].limits; var capped = saved;
        capped.metadata = broker.accounts[c.owner.index].counters[gs_memory::METADATA].retained;
        assert(gs_memory::set_limits(broker,c.owner,capped) == 0); let begins = count(0);
        let denied = open(c,identity,node_id,node,source,c.no_values,meter,poll);
        assert(denied.diagnostic.status == gs_query_source::LIMIT && denied.cursor == 0 && count(0) == begins && broker.pending == 0);
        assert(gs_memory::set_limits(broker,c.owner,saved) == 0);
        let epoch_cursor = open(c,identity,node_id,node,source,c.no_values,meter,poll); assert(epoch_cursor.diagnostic.status == 0);
        var extra = gs_host_native::Definition {}; definition(0,extra); extra.metadata.name = gs_ffi::bytes("epoch_probe");
        let registered = gs_host::register(active_host(),broker,c.tracker,extra,gs_host::Activity {}); assert(registered.status == 0);
        assert(next(c,identity,epoch_cursor.cursor,bytes,meter,poll).diagnostic.status == gs_query_source::MISUSE);
        assert(close(c,identity,epoch_cursor.cursor,gs_query_execute::Diagnostic {}).status == 0);
        assert(gs_host::unregister(active_host(),broker,c.tracker,registered.id,gs_host::Activity {}).status == 0);
    }
}
fn indexed_direct(c: Ports&) {
    var node_id: i64 = -1;
    for n in c.plan.nodes.len { if c.plan.nodes[n].kind == gs_relational::SCAN { node_id = n; break; } }
    assert(node_id >= 0); let node = c.plan.nodes[node_id]; let source = c.plan.sources[node.spec]; assert(source.index_id == 17);
    let identity = gs_query_execute::Identity { 9801,8 }; let args = [integer(5),integer(7)];
    var meter = gs_work::Meter { remaining: 10000000 }; var bytes: u8[4096] = [0;4096];
    let opened = open(c,identity,node_id,node,source,args,meter,poll); assert(opened.diagnostic.status == 0);
    let before = meter.remaining;
    let short = next(c,identity,opened.cursor,bytes[..0],meter,poll);
    assert(short.diagnostic.status == 0 && short.required > 0 && short.bytes == 0 && meter.remaining < before);
    assert(meter.physical.index_probes == 1 && meter.physical.rows_scanned == 1);
    let decoded = meter.physical.decoded_bytes; let comparisons = meter.physical.key_comparisons;
    let retry_before = meter.remaining;
    bytes[0] = 0xab;
    let retry = next(c,identity,opened.cursor,bytes[..1],meter,poll);
    assert(retry.diagnostic.status == 0 && retry.required == short.required && retry.bytes == 0);
    assert(bytes[0] == 0xab && meter.remaining == retry_before);
    let first = next(c,identity,opened.cursor,bytes,meter,poll); assert(first.diagnostic.status == 0 && first.bytes == short.required);
    assert(meter.physical.rows_scanned == 1 && meter.physical.decoded_bytes == decoded && meter.physical.key_comparisons == comparisons);
    let five = [integer(5)]; compare(bytes[..first.bytes],five);
    let second = next(c,identity,opened.cursor,bytes,meter,poll); assert(second.diagnostic.status == 0);
    let six = [integer(6)]; compare(bytes[..second.bytes],six); assert(next(c,identity,opened.cursor,bytes,meter,poll).done);
    assert(meter.physical.rows_scanned == 2 && meter.physical.index_probes == 1);
    assert(close(c,identity,opened.cursor,gs_query_execute::Diagnostic {}).status == 0);
    let cancelled = open(c,identity,node_id,node,source,args,meter,poll); assert(cancelled.diagnostic.status == 0);
    c.cancelled = true; var cancellation = gs_work::unlimited();
    let stopped = next(c,identity,cancelled.cursor,bytes,cancellation,poll); assert(stopped.diagnostic.status == gs_work::CANCELLED);
    assert(close(c,identity,cancelled.cursor,stopped.diagnostic).status == gs_work::CANCELLED); c.cancelled = false;
    let limited = open(c,identity,node_id,node,source,args,meter,poll); assert(limited.diagnostic.status == 0);
    var tiny = gs_work::Meter { remaining: 1 };
    let denied = next(c,identity,limited.cursor,bytes,tiny,poll); assert(denied.diagnostic.status == gs_work::LIMIT && tiny.status == gs_work::LIMIT);
    assert(gs_pager::operation(c.pager,c.schemas[0].db).work.status == tiny.status);
    assert(close(c,identity,limited.cursor,denied.diagnostic).status == gs_work::LIMIT);
    let stale = open(c,identity,node_id,node,source,args,meter,poll); assert(stale.diagnostic.status == 0);
    let db = c.schemas[0].db; assert(gs_pager::begin(c.pager,broker,db) == 0 && gs_pager::begin_statement(c.pager,broker,db) == 0);
    assert(gs_pager::rollback_statement(c.pager,broker,db) == 0 && gs_pager::rollback(c.pager,broker,db) == 0);
    assert(next(c,identity,stale.cursor,bytes,meter,poll).diagnostic.status == gs_query_source::MISUSE);
    assert(close(c,identity,stale.cursor,gs_query_execute::Diagnostic {}).status == 0);
    assert(open(c,identity,node_id,node,source,args,meter,poll).diagnostic.status == gs_query_source::MISUSE);
}
fn cleanup_primary(c: Ports&) {
    var node: i64 = -1;
    for i in c.plan.nodes.len { if c.plan.nodes[i].kind == gs_relational::PROVIDER { node = i; break; } }
    assert(node >= 0); let identity = gs_query_execute::Identity { 9801,4 }; var meter = gs_work::unlimited();
    let opened = open(c,identity,node,c.plan.nodes[node],c.plan.sources[c.plan.nodes[node].spec],c.no_values,meter,poll);
    assert(opened.diagnostic.status == 0);
    let ended = close(c,identity,opened.cursor,gs_query_execute::Diagnostic { status: 1012, subcode: 91 });
    assert(ended.status == 1012 && ended.subcode == 91 && ended.secondary == 1012 && ended.secondary_subcode == 92);
    assert(count(0) == 1 && count(2) == 1 && count(3) == gs_host_native::END_ERROR as u64);
}
fn execute(broker: gs_memory::Broker&, c: Ports, plan_view: const gs_relational::View&, expected: const gs_value::Value[:], columns: i64, expected_error: i32 = 0, cancel_after_first: bool = false) {
    var leased = gs_query_execute::allocate_runtime(executions,execution_accounting,broker,c.owner); assert(leased.status == 0);
    var run_lease = gs_temporary::allocate_run(runs,run_accounting,broker,c.owner); assert(run_lease.status == 0);
    let runtime .= executions.contexts[leased.handle.index]; let run .= runs.runs[run_lease.handle.index];
    var quota = gs_temporary::Quota {}; assert(gs_temporary::init_quota(broker,c.owner,quota,9823,0) == 0);
    let identity = gs_query_execute::Identity { 9801,3 }; assert(gs_query_execute::initialize(broker,execution_accounting,runtime,c.owner,identity,gs_query_execute::Options {},plan_view) == 0);
    var meter = gs_work::unlimited(); var io = gs_native::IOBudget {}; var position: i64 = 0;
    var parameters: const gs_value::Value[:] = runtime.values[..0];
    if plan_view.parameters.len != 0 {
        let index = gs_bindings::index(parameter_pool,broker,c.binding); assert(index >= 0);
        assert(gs_bindings::freeze_metered(parameter_pool,broker,c.binding,meter,c,poll) == 0);
        parameters = gs_vector_pool::items(parameter_pool.contexts[index].values);
    }
    loop {
        let row = gs_query_execute::step(broker,execution_accounting,slab,c.tracker,run,quota,rows,hashes,sorts,runtime,plan_view,
            parameters,json,c.clock,meter,c,io,open,next,close,call,poll);
        if row.diagnostic.status != 0 { assert(row.diagnostic.status == expected_error && position == expected.len); break; }
        if row.done { assert(expected_error == 0 && position == expected.len); break; }
        assert(position + columns <= expected.len); compare(row.bytes,expected[position..position + columns]); position += columns;
        if cancel_after_first { c.cancelled = true; }
    }
    c.cancelled = false; assert(!run.active && quota.used == 0);
    if plan_view.parameters.len != 0 { assert(gs_bindings::thaw(parameter_pool,broker,c.binding) == 0); }
    assert(gs_query_execute::release_runtime(executions,broker,leased.handle) == 0);
    assert(gs_temporary::release_run(runs,broker,run_lease.handle) == 0 && gs_temporary::close_quota(broker,c.owner,quota) == 0);
}
fn query(broker: gs_memory::Broker&, c: Ports&, plan_view: gs_relational::View&, schema: const gs_catalog::View&, hosts: gs_query_catalog::Hosts&, sql: const u8[:],
    expected: const gs_value::Value[:], columns: i64, direct_source: i32 = 0, expected_error: i32 = 0, cancel: bool = false,
    expected_index: u64 = 0, rebind_null: bool = false) {
    var lease = gs_host::Lease {}; assert(gs_host::admit(broker,c.owner,gs_memory::METADATA,16777216,lease).status == 0);
    {
        var workspace = gs_query_compile::Workspace {}; var syntax = gs_parser::Ast {}; var scalar = gs_binder::Plan {}; var compiled = gs_relational::Plan {};
        let prepared = gs_query_compile::prepare(sql,schema,hosts,workspace,syntax,scalar,compiled,broker,lease,
            gs_query_compile::Options { schema_epoch: c.epoch, function_epoch: active_host().epoch });
        if prepared.status != 0 { print(sql," compile=",prepared.status); } assert(prepared.status == 0);
        if expected_index != 0 {
            var found = false;
            for source in compiled.sources { if source.index_id == expected_index { found = true; } }
            if !found {
                print("expected index ",expected_index," for ",sql);
                for source in compiled.sources { print("chosen index=",source.index_id," object=",source.object_id); }
            }
            assert(found);
        }
        let candidate = gs_relational::view(compiled); let installed = gs_plan_store::install(stored_plans,broker,c.owner,candidate);
        assert(installed.status == 0); var handle = installed.handle;
        assert(gs_plan_store::view(stored_plans,broker,handle,plan_view) == 0);
        var local = c; local.plan = plan_view;
        if direct_source == 3 { cleanup_primary(local); }
        else if direct_source == 4 { indexed_direct(local); }
        else if direct_source != 0 { direct(local,direct_source == 1); } else { execute(broker,local,plan_view,expected,columns,expected_error,cancel); }
        if expected_index != 0 && direct_source == 0 {
            local.force_scan = true; execute(broker,local,plan_view,expected,columns,expected_error,cancel); local.force_scan = false;
        }
        if rebind_null {
            assert(plan_view.parameters.len == 1); let descriptor = plan_view.parameters[0].descriptor;
            var null_binding = make_binding(c.owner,descriptor,gs_value::Value { descriptor: descriptor });
            local.binding = null_binding; execute(broker,local,plan_view,c.no_values,columns);
            assert(gs_bindings::release(parameter_pool,broker,null_binding) == 0);
        }
        assert(gs_plan_store::release(stored_plans,broker,handle) == 0);
    }
    assert(gs_host::release(broker,lease) == 0);
}
fn run(broker: gs_memory::Broker&, owner: gs_memory::Handle, tracker: gs_native_budget::Tracker&,
    source_accounting: gs_query_source::Accounting&, program_accounting: gs_schema_program::Accounting&, pager_receipts: gs_pager::Receipts&) {
    var metadata = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,1048576,metadata).status == 0);
    {
        assert(gs_slab::init(slab,broker,9820) == 0 && gs_query_execute::init_pool(executions,execution_accounting,broker,owner,9821) == 0);
        assert(gs_temporary::init_pool(runs,run_accounting,broker,owner,9822) == 0);
        assert(gs_plan_store::init(stored_plans,broker,owner,9841).status == 0);
        assert(gs_bindings::init(parameter_pool,parameter_accounting,broker,owner,9842) == 0);
        var pager = gs_pager::Store {};
        assert(gs_query_source::init(source_pool,source_accounting,broker,owner,9802) == 0 && gs_schema_program::init(programs,program_accounting,broker,owner,9803) == 0);
        assert(gs_host_pool::init(host_pool,host_accounting,broker,owner,9840) == 0);
        let registered = gs_host_pool::create_registry(host_pool,host_accounting,broker,owner,9804); assert(registered.status == 0);
        host_handle = registered.handle; let host: gs_host::Registry& = active_host();
        let identity = gs_format::Identity { uuid: [18;16] }; let contract = gs_format::production_contract();
        let created = gs_pager::create(pager,broker,owner,identity,contract,16777216,16777216); assert(created.status == 0);
        var entries: gs_catalog::Entry[16] = [gs_catalog::Entry {};16]; var catalog_bytes: u8[32768] = [0;32768];
        var cache = gs_catalog::Cache { entries: entries, bytes: catalog_bytes }; var session = gs_catalog::Session {};
        populate_database(pager,broker,created.index,cache,session); let schema = gs_catalog::view(cache);
        var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
        let required = gs_table_schema::requirements(schema,16,meter,pure,gs_work::uninterrupted); assert(required.status == 0 && required.columns == 7 && required.layouts == 2 && required.virtuals == 2);
        var bindings: gs_schema_compile::Binding[7] = [gs_schema_compile::Binding {};7]; var defaults: gs_value::Value[7] = [gs_value::Value {};7];
        var columns: gs_table_schema::Column[7] = [gs_table_schema::Column {};7]; var layouts: gs_table_schema::Physical[2] = [gs_table_schema::Physical {};2];
        var ordinals: i64[14] = [-1;14]; var targets: gs_generated_row::Target[2] = [gs_generated_row::Target {};2]; var order: i64[2] = [0;2];
        var descriptors = [gs_table_schema::Descriptor { object: 16, db: created.index, epoch: session.schema_epoch, owner: owner,
            tree: gs_btree::Tree {}, storage: gs_table_schema::Storage { bindings: bindings, defaults: defaults, columns: columns,
                layouts: layouts, ordinals: ordinals, targets: targets, order: order }, catalog: schema }];
        assert(gs_table_schema::populate_metered(schema,descriptors[0],defaults,columns,pager,broker,metadata,programs,program_accounting,meter,pure,gs_work::uninterrupted).status == 0);
        assert(descriptors[0].ready && bindings[0].column_id == 2 && columns[0].dropped);
        var provider_definition = gs_host_native::Definition {}; var scalar_definition = gs_host_native::Definition {}; definition(1,provider_definition); definition(0,scalar_definition);
        let provider = gs_host::register(host,broker,tracker,provider_definition,gs_host::Activity {}); let scalar_id = gs_host::register(host,broker,tracker,scalar_definition,gs_host::Activity {}); assert(provider.status == 0 && scalar_id.status == 0);
        var hosts = gs_query_catalog::Hosts {}; var scratch: u8[8192] = [0;8192];
        assert(gs_query_catalog::append_host(host,broker,provider.id,gs_host::align_buffer(scratch),metadata,metadata,hosts,meter,pure,gs_work::uninterrupted) == 0);
        assert(gs_query_catalog::append_host(host,broker,scalar_id.id,gs_host::align_buffer(scratch),metadata,metadata,hosts,meter,pure,gs_work::uninterrupted) == 0);
        let no_values: gs_value::Value[0] = [];
        let clock = gs_builtin::StatementClock { initialized: true };
        var c = Ports { pager: pager, tracker: tracker, schemas: descriptors, plan: current, owner: owner,
            epoch: session.schema_epoch, clock: clock, no_values: no_values };
        mode(0); query(broker,c,current,schema,hosts,"SELECT v,label,stored_value,a FROM t",no_values,4,1);
        mode(0); query(broker,c,current,schema,hosts,"SELECT s,b FROM p()",no_values,2,2);
        let table_expected = [integer(12),text("fallback"),integer(15),integer(5),gs_value::Value {},text("new"),integer(18),integer(6)];
        mode(0); query(broker,c,current,schema,hosts,"SELECT v,label,stored_value,a FROM t",table_expected,4);
        mode(0); let aggregate = [integer(2)]; query(broker,c,current,schema,hosts,"SELECT COUNT(*) FROM t",aggregate,1);
        let five = [integer(5)]; let six = [integer(6)]; let both = [integer(5),integer(6)];
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a=5",five,1,0,0,false,17);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a>=5 AND a<6",five,1,0,0,false,17);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE 5<a AND a<=6",six,1,0,0,false,17);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a>6",no_values,1,0,0,false,17);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a+1=6",five,1,0,0,false,18);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE added=7 AND a=5",five,1,0,0,false,19);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE added=7 AND a>=5",five,1,0,0,false,22);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a=6 AND added>0",no_values,1,0,0,false,23);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a>=4 AND added=7",five,1,0,0,false,21);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE added=7",five,1,0,0,false,21);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE added IS NULL",six,1,0,0,false,21);
        // IS NULL cannot make a UNIQUE prefix single-row. Compare results
        // across normal and scan-shaped SQL; the non-NULL equality above
        // independently requires the stronger partial index.
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a=6 AND added IS NULL",six,1);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE CASE WHEN a=6 AND added IS NULL THEN TRUE ELSE FALSE END",six,1);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE label='new' AND a>=6 AND a<7",six,1,0,0,false,20);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE label>='fallback' AND label<'new'",five,1,0,0,false,20);
        let descending = [integer(6),integer(5)];
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a-a=0 AND a>=5 AND a<=6 ORDER BY a DESC",descending,1,0,0,false,24);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a-a=0 AND a>5 ORDER BY a DESC",six,1,0,0,false,24);
        var parameter = make_binding(owner,gs_value::Type {},integer(6)); c.binding = parameter;
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a=:bound",six,1,0,0,false,17,true);
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE (a>=:bound) AND added=7",no_values,1,0,0,false,21);
        assert(gs_bindings::release(parameter_pool,broker,parameter) == 0);
        parameter = make_binding(owner,gs_value::Type {},gs_value::Value {}); c.binding = parameter;
        query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a=:bound",no_values,1,0,0,false,17);
        assert(gs_bindings::release(parameter_pool,broker,parameter) == 0); c.binding = gs_bindings::Handle {};
        // At two rows a nested scan is cheaper; exercise the indexed join
        // with a selective unique key on a larger table in engine_query.
        query(broker,c,current,schema,hosts,"SELECT r.a FROM t AS l JOIN t AS r ON r.a=l.a ORDER BY r.a",both,1);
        let left_joined = [integer(5),gs_value::Value {}];
        query(broker,c,current,schema,hosts,"SELECT r.a FROM t AS l LEFT JOIN t AS r ON r.a=l.a AND r.a<6 ORDER BY l.a",left_joined,1);
        mode(0); query(broker,c,current,schema,hosts,"SELECT bad FROM t",no_values,1,0,1005);
        let joined = [integer(5),text("abc"),integer(5),gs_value::Value { descriptor: TEXT },integer(5),text("xyz"),
            integer(6),text("abc"),integer(6),gs_value::Value { descriptor: TEXT },integer(6),text("xyz")];
        mode(0); query(broker,c,current,schema,hosts,"SELECT a,s FROM t CROSS JOIN p()",joined,2); assert(count(0) == 1 && count(2) == 1);
        let correlated = [text("abc"),text("abc")]; mode(0);
        query(broker,c,current,schema,hosts,"SELECT (SELECT s FROM p() WHERE n<t.a LIMIT 1) FROM t",correlated,1);
        assert(count(0) == 1 && count(2) == 1);
        let echoed = [text("echo:abc")]; mode(0); query(broker,c,current,schema,hosts,"SELECT echo(s) FROM p() LIMIT 1",echoed,1);
        assert(count(0) == 1 && count(1) == 1 && count(2) == 1 && count(3) == gs_host_native::END_RESET as u64 && count(4) == 1);
        let cancelled = [text("abc")]; mode(0); query(broker,c,current,schema,hosts,"SELECT s FROM p()",cancelled,1,0,gs_work::CANCELLED,true);
        assert(count(0) == 1 && count(2) == 1 && count(3) == gs_host_native::END_CANCEL as u64);
        mode(2); query(broker,c,current,schema,hosts,"SELECT s FROM p()",no_values,1,0,1012); assert(count(0) == 1 && count(2) == 1);
        let failure = gs_query_source::report(source_pool,broker,gs_query_execute::Identity { 9801,3 },source_pool.last_object);
        assert(failure.primary.code == 1012 && failure.primary.subcode == 91 && failure.primary.object_id == 901 && failure.primary.message == "source callback error");
        assert(failure.secondary.code == 1012 && failure.secondary.subcode == 92 && failure.secondary.object_id == 902 && failure.secondary.message == "source cleanup error");
        mode(1); query(broker,c,current,schema,hosts,"SELECT s FROM p()",no_values,1,0,1012); assert(count(0) == 1 && count(2) == 0);
        mode(3); query(broker,c,current,schema,hosts,"SELECT s FROM p() LIMIT 1",cancelled,1,0,1012); assert(count(0) == 1 && count(2) == 1);
        mode(3); query(broker,c,current,schema,hosts,"SELECT s FROM p()",no_values,1,3);
        mode(5); query(broker,c,current,schema,hosts,"SELECT s FROM p()",no_values,1,0,gs_host::TYPE); assert(count(2) == 1);
        mode(0); let scalar_expected = [text("echo:x")]; query(broker,c,current,schema,hosts,"SELECT echo('x')",scalar_expected,1); assert(count(4) == 1);
        mode(4); query(broker,c,current,schema,hosts,"SELECT echo('x')",no_values,1,0,1012); assert(count(4) == 1);
        mode(0); query(broker,c,current,schema,hosts,"SELECT a FROM t WHERE a>=5 AND a<7",no_values,1,4,0,false,17);
        assert(gs_host::unregister(host,broker,tracker,provider.id,gs_host::Activity {}).status == 0 && gs_host::unregister(host,broker,tracker,scalar_id.id,gs_host::Activity {}).status == 0);
        assert(gs_table_schema::release(descriptors[0],programs,broker) == 0);
        assert(gs_host::close(host,broker,gs_host::Activity {}) == 0);
        assert(gs_host_pool::release_registry(host_pool,broker,host_handle) == 0 && gs_host_pool::retire(host_pool,host_accounting,broker) == 0);
        assert(gs_query_source::retire(source_pool,source_accounting,broker) == 0 && gs_schema_program::retire(programs,program_accounting,broker) == 0);
        assert(gs_pager::close(pager,broker,created.index) == 0 && gs_pager::retire(pager,broker,pager_receipts) == 0);
        assert(gs_query_execute::retire_pool(executions,execution_accounting,broker) == 0 && gs_temporary::retire_pool(runs,run_accounting,broker) == 0);
        assert(gs_plan_store::retire(stored_plans,broker,plan_receipts) == 0);
        assert(gs_bindings::retire(parameter_pool,parameter_accounting,broker) == 0);
    }
    assert(gs_host::release(broker,metadata) == 0);
}
fn main() {
    assert(gs_memory::init(broker,9800,0) == 0);
    var native_owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var tracker = gs_native_budget::Tracker {}; var error = gs_native::Error {}; assert(gs_native::init(error) == 0 && gs_native_budget::attach(broker,tracker,native_owner).status == 0);
    var pager_receipts = gs_pager::Receipts {};
    run(broker,owner,tracker,source_accounting,program_accounting,pager_receipts);
    assert(gs_pager::finish_after_scope(pager_receipts,broker) == 0);
    assert(gs_memory::close(broker,owner) == 0 && gs_native_budget::shutdown(broker,tracker).status == 0 && gs_memory::close(broker,native_owner) == 0);
    print("production catalog/table/provider/scalar source integration passed");
}
