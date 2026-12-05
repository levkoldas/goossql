import goossql from "../../src";
import goossql.catalog;
import goossql.parser;

struct Checks { calls: i64 = 0, reject: bool = false, rewrites: i64 = 0, bindings: i64 = 0, renames: i64 = 0, drops: i64 = 0, check_column_rename: bool = false, binding_remaining: u64 = 0 }
fn only_child(ast: gs_parser::Ast&, parent: i64, kind: i32) -> i64 {
    if parent < 0 { return -1; } let edge = ast.nodes[parent].first;
    if edge < 0 || ast.edges[edge].next >= 0 { return -1; }
    let child = ast.edges[edge].child; return if ast.nodes[child].kind == kind { child } else { -1 };
}
// Complete oracle for these fixtures, NOT a general relational SQL binder.
// Accept exactly SELECT literal or SELECT bare_column FROM bare_relation.
// Check every parsed name against the prospective schema and require exactly
// one matching manifest entry per reference, including the relation spelling.
fn fixture_bind(schema: const gs_catalog::View&, query: const u8[:], manifest: const u8[:]) -> i32 {
    var ast = gs_parser::Ast {}; let parsed = gs_parser::parse(query,ast); if parsed.status != 0 { return parsed.status; }
    let select = only_child(ast,ast.statement,gs_parser::SELECT); if select < 0 || ast.nodes[select].flags != 0 { return gs_catalog::CORRUPT; }
    let first = ast.nodes[select].first; if first < 0 { return gs_catalog::CORRUPT; }
    let items = ast.edges[first].child; if ast.nodes[items].kind != gs_parser::LIST { return gs_catalog::CORRUPT; }
    let item = only_child(ast,items,gs_parser::ITEM); if item < 0 { return gs_catalog::CORRUPT; }
    var cursor = gs_catalog::list(manifest,4096); if cursor.status != 0 { return cursor.status; }
    let from_edge = ast.edges[first].next;
    if from_edge < 0 {
        if only_child(ast,item,gs_parser::LITERAL) < 0 || ast.nodes.len != 5 || cursor.count != 0 { return gs_catalog::CORRUPT; }
        return 0;
    }
    if ast.edges[from_edge].next >= 0 || ast.nodes.len != 8 || cursor.count != 2 { return gs_catalog::CORRUPT; }
    let from_clause = ast.edges[from_edge].child; if ast.nodes[from_clause].kind != gs_parser::FROM { return gs_catalog::CORRUPT; }
    let table = only_child(ast,from_clause,gs_parser::TABLE); let relation_node = only_child(ast,table,gs_parser::NAME);
    let column_node = only_child(ast,item,gs_parser::NAME); if relation_node < 0 || column_node < 0 { return gs_catalog::CORRUPT; }
    let relation = ast.nodes[relation_node]; let column = ast.nodes[column_node];
    let resolved = gs_catalog::resolve_name(schema,gs_catalog::Name { bytes: query[relation.start..relation.end] },gs_catalog::TABLE);
    if resolved.status != 0 { return gs_catalog::CORRUPT; }
    let target = gs_catalog::lookup_id(schema,resolved.id); let tr = gs_catalog::decode(target);
    if tr.status != 0 { return tr.status; }
    let cols = gs_catalog::data(target,tr,103); var columns = gs_catalog::list(cols,1024); var bound = gs_catalog::Column { status: gs_catalog::NOT_FOUND };
    for i in columns.count {
        let span = gs_catalog::next(cols,columns); let bytes = cols[span.offset..span.offset + span.length]; let c = gs_catalog::decode_column(bytes);
        if !c.dropped && gs_catalog::equal(query[column.start..column.end],bytes[c.name.offset..c.name.offset + c.name.length]) { bound = c; }
    }
    if bound.status != 0 { return gs_catalog::CORRUPT; }
    var column_seen = false; var relation_seen = false;
    for i in cursor.count {
        let span = gs_catalog::next(manifest,cursor); if cursor.status != 0 { return cursor.status; }
        let bytes = manifest[span.offset..span.offset + span.length]; let depth: i64 = gs_page::read_u16(bytes,0);
        var node = ast.statement;
        for j in depth {
            var edge = ast.nodes[node].first; let ordinal: i64 = gs_page::read_u32(bytes,4 + j * 4);
            for k in ordinal { if edge < 0 { return gs_catalog::CORRUPT; } edge = ast.edges[edge].next; }
            if edge < 0 { return gs_catalog::CORRUPT; } node = ast.edges[edge].child;
        }
        let base = 4 + 4 * depth; let descriptor, status = gs_value::decode_type(bytes[base + 16..]);
        if status != 0 || gs_page::read_u64(bytes,base) != resolved.id { return gs_catalog::CORRUPT; }
        let id = gs_page::read_u64(bytes,base + 8);
        if node == column_node && !column_seen && id == bound.id && gs_schema_expression::same(descriptor,bound.descriptor) { column_seen = true; }
        else if node == relation_node && !relation_seen && id == gs_catalog::MAX_ID && gs_schema_expression::same(descriptor,gs_value::Type {}) { relation_seen = true; }
        else { return gs_catalog::CORRUPT; }
    }
    return if column_seen && relation_seen && cursor.offset == manifest.len { 0 } else { gs_catalog::CORRUPT };
}
fn engine_check(c: Checks&, s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, schema: const gs_catalog::View&, old: const u8[:], bytes: const u8[:], phases: u32) -> i32 {
    c.calls += 1;
    if (phases & gs_catalog::VERIFY_BINDINGS) != 0 { c.binding_remaining = s.databases[db].work.remaining; }
    let source = if bytes.len == 0 { old } else { bytes }; let r = gs_catalog::decode(source); if r.status != 0 { return r.status; }
    let prospective = gs_catalog::lookup_id(schema,r.id);
    if bytes.len == 0 { assert(prospective.len == 0); c.drops += 1; }
    else { assert(gs_catalog::equal(prospective,bytes)); }
    if (phases & gs_catalog::VERIFY_RENAME) != 0 {
        assert(old.len != 0 && !gs_catalog::equal(old,bytes)); c.renames += 1;
        if c.check_column_rename && r.kind == gs_catalog::TABLE {
            let previous = gs_catalog::decode(old); let before = gs_catalog::data(old,previous,103); let after = gs_catalog::data(bytes,r,103);
            var before_cursor = gs_catalog::list(before,1024); var after_cursor = gs_catalog::list(after,1024);
            let bs = gs_catalog::next(before,before_cursor); let ns = gs_catalog::next(after,after_cursor);
            let bc = before[bs.offset..bs.offset + bs.length]; let nc = after[ns.offset..ns.offset + ns.length];
            let a = gs_catalog::decode_column(bc); let after_column = gs_catalog::decode_column(nc);
            assert(a.id == 1 && after_column.id == 1 && gs_catalog::equal(bc[a.name.offset..a.name.offset + a.name.length],"a"));
            assert(gs_catalog::equal(nc[after_column.name.offset..after_column.name.offset + after_column.name.length],"renamed"));
        }
    }
    if c.reject { return gs_catalog::CONSTRAINT; }
    if r.kind == gs_catalog::TABLE || r.kind == gs_catalog::INDEX {
        let root = gs_page::read_u64(gs_catalog::data(source,r,if r.kind == gs_catalog::TABLE { 100 } else { 111 }),0);
        let t = gs_btree::Tree { db: db, root: root, owner: r.id, kind: if r.kind == gs_catalog::TABLE { gs_page::TREE_TABLE } else { gs_page::TREE_INDEX } };
        let node = gs_btree::node(s,b,t,root); if node.status != 0 { return node.status; }
        // Prove the actual scan/build/rewrite is empty; never accept nonempty
        // SQL data as though this fixture oracle had executed its constraints.
        if node.header.type_id != gs_page::LEAF || node.header.item_count != 0 { return gs_catalog::CONSTRAINT; }
        if (phases & gs_catalog::REWRITE_ROWS) != 0 { c.rewrites += 1; }
        if (phases & gs_catalog::RETIRE_STORAGE) != 0 { return gs_pager::free_page(s,b,db,root); }
    }
    if bytes.len != 0 {
        var ast = gs_parser::Ast {}; let sql = gs_catalog::data(bytes,r,4);
        let parsed = gs_parser::parse(sql,ast); if parsed.status != 0 { return parsed.status; }
        if (phases & gs_catalog::VERIFY_BINDINGS) != 0 {
            c.bindings += 1; if r.kind != gs_catalog::VIEW { return gs_catalog::FORMAT_UNSUPPORTED; }
            return fixture_bind(schema,gs_catalog::data(bytes,r,132),gs_catalog::data(bytes,r,131));
        }
    }
    return 0;
}
// This codec/transaction fixture has a deliberately narrow SQL oracle; the
// production canonical verifier is exercised separately in schema_verify.
fn engine_verify(c: Checks&, s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, schema: const gs_catalog::View&, bytes: const u8[:]) -> i32 {
    let r = gs_catalog::decode(bytes); if r.status != 0 { return r.status; }
    if r.kind == gs_catalog::VIEW || r.kind == gs_catalog::TRIGGER {
        c.calls += 1; c.bindings += 1; c.binding_remaining = s.databases[db].work.remaining;
        if c.reject { return gs_catalog::CONSTRAINT; }
        if r.kind != gs_catalog::VIEW { return gs_catalog::FORMAT_UNSUPPORTED; }
        return fixture_bind(schema,gs_catalog::data(bytes,r,132),gs_catalog::data(bytes,r,131));
    }
    var ast = gs_parser::Ast {}; return gs_parser::parse(gs_catalog::data(bytes,r,4),ast).status;
}
fn put(fields: gs_catalog::Field[:], index: i64, pool: u8[:], used: i64&, tag: u16, payload: const u8[:]) {
    fields[index] = gs_catalog::Field { tag,used,payload.len }; pool[used..used + payload.len].move_from(payload); used += payload.len;
}
fn number(fields: gs_catalog::Field[:], index: i64, pool: u8[:], used: i64&, tag: u16, value: u64, width: i64 = 8) {
    var bytes: u8[8] = [0;8]; assert(gs_page::write_uint_le(bytes,0,width,value) == 0); put(fields,index,pool,used,tag,bytes[..width]);
}
fn column(output: u8[:], id: u64, name: const u8[:], dropped: bool = false) -> i64 {
    gs_page::write_u64(output,0,id); gs_page::write_u32(output,8,if dropped { 1 } else { 0 });
    assert(gs_value::encode_type(gs_value::Type {},output[12..20]) == 0); gs_page::write_u32(output,20,name.len as u32);
    output[24..24 + name.len].move_from(name); let offset = 24 + name.len;
    for i in offset..offset + 12 { output[i] = 0; } return offset + 12;
}
fn table_record(output: u8[:], id: u64, root: u64, name: const u8[:], next_row: u64 = 1, evolved: bool = false, column_name: const u8[:] = "a") -> i64 {
    var pool: u8[2048] = [0;2048]; var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var used: i64 = 0;
    put(fields,0,pool,used,1,name); number(fields,1,pool,used,2,id - 15); number(fields,2,pool,used,3,1,4);
    var sql: u8[1200] = [0;1200]; let prefix = "CREATE TABLE \""; let separator = "\" ("; let suffix = " BIGINT)";
    sql[..prefix.len].move_from(prefix); sql[prefix.len..prefix.len + name.len].move_from(name); var sql_used = prefix.len + name.len;
    sql[sql_used..sql_used + separator.len].move_from(separator); sql_used += separator.len;
    sql[sql_used..sql_used + column_name.len].move_from(column_name); sql_used += column_name.len;
    sql[sql_used..sql_used + suffix.len].move_from(suffix); sql_used += suffix.len;
    put(fields,3,pool,used,4,sql[..sql_used]); let empty = [0 as u8,0,0,0]; put(fields,4,pool,used,5,empty);
    number(fields,5,pool,used,100,root); number(fields,6,pool,used,101,next_row); number(fields,7,pool,used,102,if evolved { 2 } else { 1 },4);
    var columns: u8[256] = [0;256]; gs_page::write_u32(columns,0,if evolved { 2 } else { 1 });
    let first = column(columns[8..],1,column_name,evolved); gs_page::write_u32(columns,4,first as u32); var columns_length = 8 + first;
    if evolved { let second = column(columns[columns_length + 4..],2,"b"); gs_page::write_u32(columns,columns_length,second as u32); columns_length += 4 + second; }
    put(fields,8,pool,used,103,columns[..columns_length]);
    var layouts: u8[44] = [0;44]; gs_page::write_u32(layouts,0,if evolved { 2 } else { 1 }); gs_page::write_u32(layouts,4,16);
    gs_page::write_u32(layouts,8,1); gs_page::write_u16(layouts,12,1); gs_page::write_u64(layouts,16,1);
    if evolved { gs_page::write_u32(layouts,24,16); gs_page::write_u32(layouts,28,2); gs_page::write_u16(layouts,32,1); gs_page::write_u64(layouts,36,2); }
    put(fields,9,pool,used,104,layouts[..if evolved { 44 } else { 24 }]); put(fields,10,pool,used,105,empty);
    let encoded = gs_catalog::encode(1,id,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn view_record(output: u8[:], id: u64, name: const u8[:], target: u64, query: const u8[:], column_binding: bool) -> i64 {
    var pool: u8[2048] = [0;2048]; var fields: gs_catalog::Field[8] = [gs_catalog::Field {};8]; var used: i64 = 0;
    put(fields,0,pool,used,1,name); number(fields,1,pool,used,2,id - 15); number(fields,2,pool,used,3,1,4);
    // The display SQL is independently parsed by the required engine callback.
    var sql: u8[2048] = [0;2048]; let prefix = "CREATE VIEW "; let separator = " AS ";
    sql[..prefix.len].move_from(prefix); sql[prefix.len..prefix.len + name.len].move_from(name);
    let query_start = prefix.len + name.len + separator.len;
    sql[prefix.len + name.len..query_start].move_from(separator); sql[query_start..query_start + query.len].move_from(query);
    put(fields,3,pool,used,4,sql[..query_start + query.len]);
    var deps: u8[60] = [0;60]; gs_page::write_u32(deps,0,if column_binding { 2 } else { 1 });
    for i in (if column_binding { 2 } else { 1 }) {
        let at = 4 + i * 28; gs_page::write_u32(deps,at,24); gs_page::write_u64(deps,at + 4,target);
        gs_page::write_u64(deps,at + 12,if i == 0 && column_binding { 1 } else { gs_catalog::MAX_ID }); gs_page::write_u32(deps,at + 20,gs_catalog::READ | gs_catalog::STRUCTURAL);
    }
    put(fields,4,pool,used,5,deps[..if column_binding { 60 } else { 32 }]);
    var cols: u8[64] = [0;64]; gs_page::write_u32(cols,0,1); let cl = column(cols[8..],1,"a"); gs_page::write_u32(cols,4,cl as u32); put(fields,5,pool,used,130,cols[..8 + cl]);
    var manifest: u8[100] = [0;100];
    if column_binding {
        gs_page::write_u32(manifest,0,2);
        for i in 2 {
            let at = 4 + 48 * i; gs_page::write_u32(manifest,at,44); gs_page::write_u16(manifest,at + 4,4);
            if i == 1 { gs_page::write_u32(manifest,at + 12,1); }
            gs_page::write_u64(manifest,at + 24,target); gs_page::write_u64(manifest,at + 32,if i == 0 { 1 } else { gs_catalog::MAX_ID });
            gs_value::encode_type(gs_value::Type {},manifest[at + 40..at + 48]);
        }
    }
    put(fields,6,pool,used,131,manifest[..if column_binding { 100 } else { 4 }]); put(fields,7,pool,used,132,query);
    let encoded = gs_catalog::encode(4,id,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn statistics_record(output: u8[:], id: u64) -> i64 {
    var fields: gs_catalog::Field[9] = [gs_catalog::Field {};9]; var pool: u8[2048] = [0;2048]; var used: i64 = 0;
    put(fields,0,pool,used,1,"t_statistics"); number(fields,1,pool,used,2,id - 15); number(fields,2,pool,used,3,1,4);
    put(fields,3,pool,used,4,"ANALYZE t"); let empty = [0 as u8,0,0,0]; put(fields,4,pool,used,5,empty);
    number(fields,5,pool,used,150,16); number(fields,6,pool,used,151,2,4); number(fields,7,pool,used,152,1);
    var columns: u8[72] = [0;72]; gs_page::write_u32(columns,0,1); gs_page::write_u32(columns,4,64);
    gs_page::write_u64(columns,8,2); gs_value::encode_type(gs_value::Type {},columns[16..24]);
    // No rows sampled: empty min/max, empty MCV list and histogram list.
    gs_page::write_u32(columns,56,4); gs_page::write_u32(columns,64,4);
    var metadata: u8[64] = [0;64]; metadata[..8].move_from("GSSTAT02"); gs_page::write_u32(metadata,8,1);
    gs_page::write_u64(metadata,16,4096); gs_page::write_u64(metadata,40,1);
    let values = [gs_value::Value { is_null: false, integer: 0 },gs_value::Value { is_null: false, integer: 0 },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: columns },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: metadata }];
    var payload: u8[256] = [0;256]; let size = gs_value::row_size(values); assert(size.status == 0);
    assert(gs_value::encode_row(values,payload[..size.bytes]) == 0); put(fields,8,pool,used,153,payload[..size.bytes]);
    let encoded = gs_catalog::encode(6,id,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn make_root(s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, id: u64) -> u64 {
    let created = gs_btree::create(s,b,db,id,gs_page::TREE_TABLE); assert(created.status == 0); return created.tree.root;
}
fn restore(s: gs_pager::Store&, b: gs_memory::Broker&, session: gs_catalog::Session&, cache: gs_catalog::Cache&, checks: Checks&) {
    assert(gs_catalog::restore_visibility(s,b,session,cache,checks,engine_verify) == 0);
}
fn generated_fixture(output: u8[:], cycle: bool) -> i64 {
    var original: u8[4096] = [0;4096]; let original_length = table_record(original,16,3,"g"); let r = gs_catalog::decode(original[..original_length]);
    var columns: u8[512] = [0;512]; gs_page::write_u32(columns,0,3); let ordinary = column(columns[8..],1,"a"); gs_page::write_u32(columns,4,ordinary as u32); var offset = 8 + ordinary;
    for i in 2 {
        let start = offset + 4; let base = column(columns[start..],(i + 2) as u64,if i == 0 { "b" } else { "c" });
        var atom: u8[24] = [0;24]; gs_page::write_u64(atom,0,16); gs_page::write_u64(atom,8,if i == 0 { if cycle { 3 } else { 1 } } else { 2 });
        let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom_length: 24 }]; let edges: u32[0] = [];
        let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atom };
        let encoded = gs_schema_expression::encode(tree,columns[start + base..]); assert(encoded.status == 0);
        columns[start + base - 8] = (i + 1) as u8; gs_page::write_u32(columns,start + base - 4,encoded.bytes as u32);
        gs_page::write_u32(columns,offset,(base + encoded.bytes) as u32); offset = start + base + encoded.bytes;
    }
    var layouts: u8[32] = [0;32]; gs_page::write_u32(layouts,0,1); gs_page::write_u32(layouts,4,24); gs_page::write_u32(layouts,8,1);
    gs_page::write_u16(layouts,12,2); gs_page::write_u64(layouts,16,1); gs_page::write_u64(layouts,24,2);
    var pool: u8[4096] = [0;4096]; var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var used: i64 = 0;
    for i in r.count {
        let tag = r.fields[i].tag;
        if tag == 103 { put(fields,i,pool,used,tag,columns[..offset]); }
        else if tag == 104 { put(fields,i,pool,used,tag,layouts); }
        else { put(fields,i,pool,used,tag,gs_catalog::data(original[..original_length],r,tag)); }
    }
    let encoded = gs_catalog::encode(1,16,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn codec_kinds() {
    var output: u8[4096] = [0;4096]; let generated_length = generated_fixture(output,false); let generated = gs_catalog::decode(output[..generated_length]);
    assert(gs_catalog::generated_graph(output[..generated_length],generated).status == 0);
    let cyclic_length = generated_fixture(output,true); let cyclic = gs_catalog::decode(output[..cyclic_length]);
    let rejected = gs_catalog::generated_graph(output[..cyclic_length],cyclic);
    assert(rejected.status == gs_catalog::CONSTRAINT && rejected.subcode == gs_error::GENERATED_CYCLE && rejected.object == 16);
    var pool: u8[4096] = [0;4096]; var fields: gs_catalog::Field[12] = [gs_catalog::Field {};12]; var used: i64 = 0;
    put(fields,0,pool,used,1,"i"); number(fields,1,pool,used,2,2); number(fields,2,pool,used,3,1,4);
    put(fields,3,pool,used,4,"CREATE INDEX i ON t(a)"); let empty = [0 as u8,0,0,0]; put(fields,4,pool,used,5,empty);
    number(fields,5,pool,used,110,16); number(fields,6,pool,used,111,4);
    var terms: u8[32] = [0;32]; gs_page::write_u32(terms,0,1); gs_page::write_u32(terms,4,24);
    gs_value::encode_type(gs_value::Type {},terms[12..20]); gs_page::write_u32(terms,20,8); gs_page::write_u64(terms,24,1);
    put(fields,7,pool,used,112,terms); number(fields,8,pool,used,113,1,4); number(fields,9,pool,used,114,gs_catalog::MAX_ID);
    var literal: u8[25] = [0;25]; let truth = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, is_null: false, integer: 1 };
    assert(gs_schema_expression::encode_default(truth,literal) == 0); let nodes = [gs_schema_expression::Node { descriptor: truth.descriptor, atom_length: 25 }]; let edges: u32[0] = [];
    let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: literal }; var predicate: u8[64] = [0;64];
    let encoded_predicate = gs_schema_expression::encode(tree,predicate); assert(encoded_predicate.status == 0);
    put(fields,10,pool,used,115,predicate[..encoded_predicate.bytes]); put(fields,11,pool,used,116,empty);
    let index = gs_catalog::encode(2,17,fields,pool[..used],output); assert(index.status == 0);
    let ir = gs_catalog::decode(output[..index.bytes]); assert(ir.kind == 2 && gs_catalog::field(ir,115).length == encoded_predicate.bytes);
    // Constraint CHECK and trigger WHEN use the same typed declarative codec.
    used = fields[5].offset; number(fields,5,pool,used,120,4,2); number(fields,6,pool,used,121,16);
    put(fields,7,pool,used,122,empty); put(fields,8,pool,used,123,predicate[..encoded_predicate.bytes]);
    let check = gs_catalog::encode(3,17,fields[..9],pool[..used],output); assert(check.status == 0 && gs_catalog::decode(output[..check.bytes]).kind == 3);
    used = fields[5].offset; number(fields,5,pool,used,140,16); number(fields,6,pool,used,141,1,2);
    put(fields,7,pool,used,142,predicate[..encoded_predicate.bytes]); put(fields,8,pool,used,143,"INSERT INTO t VALUES (1)"); put(fields,9,pool,used,144,empty);
    let trigger = gs_catalog::encode(5,17,fields[..10],pool[..used],output); assert(trigger.status == 0 && gs_catalog::decode(output[..trigger.bytes]).kind == 5);
}
struct Polling { calls: u64 = 0, stop_at: u64 = 2, status: i32 = 1012 }
fn interrupt(context: Polling&) -> i32 {
    context.calls += 1;
    return if context.calls == context.stop_at { context.status } else { 0 };
}
fn metered_codecs() {
    var record: u8[4096] = [0;4096];
    let length = table_record(record,16,3,"t");
    var pure = gs_work::Pure {};
    var baseline = gs_work::Meter { remaining: 1000000 };
    assert(gs_catalog::decode_metered(record[..length],baseline,pure,gs_work::uninterrupted).status == 0);
    let cost = 1000000 - baseline.remaining;
    for budget in cost {
        var limited = gs_work::Meter { remaining: budget };
        assert(gs_catalog::decode_metered(record[..length],limited,pure,gs_work::uninterrupted).status == gs_work::LIMIT);
    }
    var exact = gs_work::Meter { remaining: cost };
    assert(gs_catalog::decode_metered(record[..length],exact,pure,gs_work::uninterrupted).id == 16 && exact.remaining == 0);
    let source = gs_catalog::decode(record[..length]);
    var encoded: u8[4096] = [0;4096];
    var encoding = gs_work::Meter { remaining: 1000000 };
    let copied = gs_catalog::encode_metered(source.kind,source.id,source.fields[..source.count],record[..length],encoded,encoding,pure,gs_work::uninterrupted);
    assert(copied.status == 0 && copied.bytes == length && gs_catalog::equal(encoded[..length],record[..length]));
    let encoding_cost = 1000000 - encoding.remaining;
    var short = gs_work::Meter { remaining: encoding_cost - 1 };
    assert(gs_catalog::encode_metered(source.kind,source.id,source.fields[..source.count],record[..length],encoded,short,pure,gs_work::uninterrupted).status == gs_work::LIMIT);
    var columns: u8[6000] = [0;6000]; gs_page::write_u32(columns,0,128);
    var used: i64 = 4;
    for i in 128 {
        let name: u8[3] = ['x',('A' as i64 + i / 26) as u8,('A' as i64 + i % 26) as u8];
        let size = column(columns[used + 4..],(i + 1) as u64,name);
        gs_page::write_u32(columns,used,size as u32); used += 4 + size;
    }
    var count = gs_work::Meter { remaining: 1000000 };
    assert(gs_catalog::columns_metered(columns[..used],count,pure,gs_work::uninterrupted) == 0);
    let comparisons = 1000000 - count.remaining;
    var context = Polling { stop_at: comparisons / 2 };
    var work = gs_work::Meter { remaining: 1000000, interval: 1 };
    assert(gs_catalog::columns_metered(columns[..used],work,context,interrupt) == 1012);
    assert(work.status == 1012 && context.calls == context.stop_at);
    let last = used - 39;
    gs_page::write_u64(columns,last,1);
    assert(gs_catalog::columns(columns[..used]) == gs_catalog::CORRUPT);
}

fn metered_reference_cache() {
    var pool: u8[8192] = [0;8192];
    let table_length = table_record(pool,16,3,"t");
    let view_length = view_record(pool[table_length..],17,"v",16,"SELECT a FROM t",true);
    var entries: gs_catalog::Entry[2] = [
        gs_catalog::Entry { 16,gs_catalog::TABLE,0,table_length },
        gs_catalog::Entry { 17,gs_catalog::VIEW,table_length,view_length }
    ];
    let cache = gs_catalog::Cache { entries: entries, bytes: pool, count: 2, used: table_length + view_length };
    var pure = gs_work::Pure {}; let allowance: u64 = 20000000;
    var baseline = gs_work::Meter { remaining: allowance };
    assert(gs_catalog::validate_cache_metered(cache,baseline,pure,gs_work::uninterrupted).status == 0);
    let cost = allowance - baseline.remaining; assert(cost > 4);
    let budgets: u64[5] = [0,1,cost / 4,cost - 1,cost];
    for budget in budgets {
        var work = gs_work::Meter { remaining: budget };
        let status = gs_catalog::validate_cache_metered(cache,work,pure,gs_work::uninterrupted).status;
        assert(status == (if budget == cost { 0 } else { gs_work::LIMIT }));
        assert(work.status == status);
        if budget == cost { assert(work.remaining == 0); }
    }
    var measured = Polling { stop_at: 18446744073709551615 };
    var work = gs_work::Meter { remaining: allowance, interval: 1 };
    assert(gs_catalog::validate_cache_metered(cache,work,measured,interrupt).status == 0 && measured.calls > 4);
    var cancelled = Polling { stop_at: measured.calls / 2, status: gs_work::CANCELLED };
    work = gs_work::Meter { remaining: allowance, interval: 1 };
    assert(gs_catalog::validate_cache_metered(cache,work,cancelled,interrupt).status == gs_work::CANCELLED);
    assert(work.status == gs_work::CANCELLED && cancelled.calls == cancelled.stop_at);
    // Reference and generated-column validation must preserve work failure,
    // rather than translating an interrupted lookup into NAME/CONSTRAINT.
    work = gs_work::Meter { remaining: 0 };
    assert(gs_catalog::validate_references_metered(cache,pool[table_length..table_length + view_length],
        work,pure,gs_work::uninterrupted).status == gs_work::LIMIT);
    var generated: u8[4096] = [0;4096]; let length = generated_fixture(generated,false);
    let record = gs_catalog::decode(generated[..length]);
    baseline = gs_work::Meter { remaining: allowance };
    assert(gs_catalog::generated_graph_metered(generated[..length],record,baseline,pure,gs_work::uninterrupted).status == 0);
    let graph_cost = allowance - baseline.remaining; assert(graph_cost > 1);
    work = gs_work::Meter { remaining: graph_cost - 1 };
    assert(gs_catalog::generated_graph_metered(generated[..length],record,work,pure,gs_work::uninterrupted).status == gs_work::LIMIT);
}
fn metered_reload_fixture(b: gs_memory::Broker&, receipts: gs_pager::Receipts&) {
    let owner = gs_memory::open(b,gs_memory::Limits { total: gs_memory::MAX_LIMIT }); assert(owner.status == 0);
    var store = gs_pager::Store {}; let identity = gs_format::Identity {}; let contract = gs_format::Contract { digest: [19;16] };
    let made = gs_pager::create(store,b,owner.handle,identity,contract,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT);
    assert(made.status == 0); let db = made.index;
    var entries: gs_catalog::Entry[16] = [gs_catalog::Entry {};16]; var pool: u8[32768] = [0;32768];
    var cache = gs_catalog::Cache { entries: entries, bytes: pool }; var session = gs_catalog::Session {}; var checks = Checks {};
    assert(gs_catalog::open(store,b,db,session,cache,checks,engine_verify) == 0);
    assert(gs_pager::begin(store,b,db) == 0 && gs_pager::begin_statement(store,b,db) == 0);
    let root = make_root(store,b,db,16); var bytes: u8[4096] = [0;4096]; let table_length = table_record(bytes,16,root,"t");
    assert(gs_catalog::create(store,b,session,cache,bytes[..table_length],gs_catalog::Name { bytes: "t" },checks,engine_check,engine_verify) == 0);
    assert(gs_pager::commit_statement(store,b,db) == 0 && gs_pager::begin_statement(store,b,db) == 0);
    let view_length = view_record(bytes,17,"v",16,"SELECT 1",false);
    assert(gs_catalog::create(store,b,session,cache,bytes[..view_length],gs_catalog::Name { bytes: "v" },checks,engine_check,engine_verify) == 0);
    assert(gs_pager::commit_statement(store,b,db) == 0 && gs_pager::commit(store,b,db) == 0);
    let allowance: u64 = 20000000;
    var work = gs_work::Meter { remaining: allowance }; let polling = gs_polling::Native {}; let io = gs_native::IOBudget {};
    assert(gs_pager::set_operation(store,db,work,polling,io) == 0);
    assert(gs_catalog::reload(store,b,db,cache,checks,engine_verify) == 0 && cache.valid);
    let first = gs_pager::operation(store,db); let cost = allowance - first.work.remaining;
    assert(cost > 1 && checks.binding_remaining == first.work.remaining);
    assert(gs_catalog::reload(store,b,db,cache,checks,engine_verify) == 0 && cache.valid);
    let second = gs_pager::operation(store,db);
    assert(second.work.remaining == first.work.remaining - cost);
    let calls = checks.calls;
    work = gs_work::Meter { remaining: cost - 1 };
    assert(gs_pager::set_operation(store,db,work,polling,io) == 0);
    assert(gs_catalog::reload(store,b,db,cache,checks,engine_verify) == gs_work::LIMIT);
    assert(!cache.valid && checks.calls == calls && gs_pager::operation(store,db).work.status == gs_work::LIMIT);
    // A sticky cancellation is the same stored operation, not a fresh Pure
    // meter hidden inside reload/reference validation.
    work = gs_work::Meter { remaining: allowance, status: gs_work::CANCELLED };
    assert(gs_pager::set_operation(store,db,work,polling,io) == 0);
    assert(gs_catalog::reload(store,b,db,cache,checks,engine_verify) == gs_work::CANCELLED);
    assert(!cache.valid && checks.calls == calls && gs_pager::operation(store,db).work.remaining == allowance);
    work = gs_work::unlimited(); assert(gs_pager::set_operation(store,db,work,polling,io) == 0);
    assert(gs_catalog::reload(store,b,db,cache,checks,engine_verify) == 0 && cache.valid);
    work = gs_work::Meter { remaining: 0 }; assert(gs_pager::set_operation(store,db,work,polling,io) == 0);
    assert(gs_catalog::validate_roots(store,b,db,cache) == gs_work::LIMIT);
    work = gs_work::unlimited(); assert(gs_pager::set_operation(store,db,work,polling,io) == 0);
    assert(gs_pager::retire(store,b,receipts) == 0);
}
fn fixture(b: gs_memory::Broker&, receipts: gs_pager::Receipts&) {
    let owner = gs_memory::open(b,gs_memory::Limits { total: gs_memory::MAX_LIMIT }); assert(owner.status == 0);
    var store = gs_pager::Store {}; let identity = gs_format::Identity {}; let contract = gs_format::Contract { digest: [19;16] };
    let made = gs_pager::create(store,b,owner.handle,identity,contract,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT); assert(made.status == 0); let db = made.index;
    var entries: gs_catalog::Entry[64] = [gs_catalog::Entry {};64]; var pool: u8[65536] = [0;65536];
    var cache = gs_catalog::Cache { entries: entries, bytes: pool }; var session = gs_catalog::Session {}; var checks = Checks {};
    assert(gs_catalog::open(store,b,db,session,cache,checks,engine_verify) == 0 && session.schema_epoch == 1);
    assert(gs_pager::begin(store,b,db) == 0); assert(gs_pager::begin_statement(store,b,db) == 0);
    let root = make_root(store,b,db,16); var record: u8[4096] = [0;4096]; let length = table_record(record,16,root,"t");
    let name = gs_catalog::Name { bytes: "T" };
    assert(gs_catalog::create(store,b,session,cache,record[..length],name,checks,engine_check,engine_verify) == 0);
    assert(session.schema_epoch == 2 && session.next_object == 17); assert(gs_pager::commit_statement(store,b,db) == 0); assert(gs_pager::commit(store,b,db) == 0);
    var wire: u8[4096] = [0;4096]; let loaded = gs_catalog::read(store,b,db,16,wire); assert(loaded.status == 0 && loaded.bytes == length && gs_catalog::equal(wire[..length],record[..length]));
    for n in length { assert(gs_catalog::decode(record[..n]).status != 0); }
    record[0] = 2; assert(gs_catalog::decode(record[..length]).status == 1014); record[0] = 1;
    gs_page::write_u32(record,20,4294967295); assert(gs_catalog::decode(record[..length]).status == 1013); table_record(record,16,root,"t");
    assert(gs_catalog::lookup_name(cache,name,1).id == 16);
    let quoted_lower = gs_catalog::Name { bytes: "t", quoted: true }; assert(gs_catalog::lookup_name(cache,quoted_lower,1).id == 16);
    let quoted_upper = gs_catalog::Name { bytes: "T", quoted: true }; assert(gs_catalog::lookup_name(cache,quoted_upper,1).status == 1);
    assert(gs_pager::begin(store,b,db) == 0); assert(gs_pager::savepoint(store,b,db,7) == 0);
    assert(gs_pager::begin_statement(store,b,db) == 0); let root17 = make_root(store,b,db,17); let duplicate_length = table_record(record,17,root17,"t");
    assert(gs_catalog::create(store,b,session,cache,record[..duplicate_length],name,checks,engine_check,engine_verify) == 1003);
    assert(gs_pager::rollback_statement(store,b,db) == 0); restore(store,b,session,cache,checks);
    assert(gs_pager::begin_statement(store,b,db) == 0); let distinct_root = make_root(store,b,db,17); let distinct_length = table_record(record,17,distinct_root,"T");
    assert(gs_catalog::create(store,b,session,cache,record[..distinct_length],quoted_upper,checks,engine_check,engine_verify) == 0); assert(gs_pager::commit_statement(store,b,db) == 0);
    let temporary_epoch = session.schema_epoch; assert(gs_pager::rollback_to(store,b,db,7) == 0); restore(store,b,session,cache,checks);
    assert(session.schema_epoch > temporary_epoch && session.next_object == 17 && gs_catalog::lookup_name(cache,quoted_upper,1).status == 1);
    // Stable row IDs roll back without changing semantic epochs.
    assert(gs_pager::begin_statement(store,b,db) == 0); let epoch = session.schema_epoch;
    assert(gs_catalog::allocate_row_id(store,b,session,cache,16).id == 1); assert(gs_catalog::allocate_row_id(store,b,session,cache,16).id == 2);
    assert(session.schema_epoch == epoch); assert(gs_pager::rollback_statement(store,b,db) == 0); restore(store,b,session,cache,checks);
    assert(gs_pager::begin_statement(store,b,db) == 0); assert(gs_catalog::allocate_row_id(store,b,session,cache,16).id == 1); assert(gs_pager::commit_statement(store,b,db) == 0);
    // Bound manifests survive rename rollback and connection-local reopening.
    assert(gs_pager::begin_statement(store,b,db) == 0); let vl = view_record(record,17,"v",16,"SELECT a FROM t",true); let vn = gs_catalog::Name { bytes: "v" };
    assert(gs_catalog::create(store,b,session,cache,record[..vl],vn,checks,engine_check,engine_verify) == 0); assert(gs_pager::commit_statement(store,b,db) == 0);
    assert(gs_pager::begin_statement(store,b,db) == 0); assert(gs_catalog::drop(store,b,session,cache,16,checks,engine_check,engine_verify) == 1003); assert(gs_pager::rollback_statement(store,b,db) == 0);
    assert(gs_pager::savepoint(store,b,db,8) == 0); assert(gs_pager::begin_statement(store,b,db) == 0);
    var batch: u8[8192] = [0;8192]; let tl = table_record(batch,16,root,"z",2); let renamed_view = view_record(batch[tl..],17,"v",16,"SELECT a FROM z",true);
    let offsets = [0 as i64,tl,tl + renamed_view]; let renamed = gs_catalog::Name { bytes: "z" };
    assert(gs_catalog::rename(store,b,session,cache,batch[..tl + renamed_view],offsets,16,renamed,checks,engine_check,engine_verify) == 0);
    assert(gs_pager::commit_statement(store,b,db) == 0); let renamed_epoch = session.schema_epoch;
    assert(gs_pager::rollback_to(store,b,db,8) == 0); restore(store,b,session,cache,checks); assert(session.schema_epoch > renamed_epoch);
    assert(gs_catalog::lookup_name(cache,name,1).id == 16 && checks.bindings > 0);
    // A manifest must cover all parsed references, not merely validate its
    // supplied subset; relation spelling cannot be hidden by a recorded ID.
    let omitted = view_record(record,17,"v",16,"SELECT a FROM t",false);
    assert(gs_pager::begin_statement(store,b,db) == 0);
    assert(gs_catalog::replace(store,b,session,cache,record[..omitted],checks,engine_check,engine_verify) == 1013); assert(!cache.valid);
    assert(gs_catalog::lookup_name(cache,name,1).status == gs_catalog::MISUSE);
    assert(gs_pager::rollback_statement(store,b,db) == 0); restore(store,b,session,cache,checks);
    let wrong_relation = view_record(record,17,"v",16,"SELECT a FROM absent",true);
    assert(gs_pager::begin_statement(store,b,db) == 0);
    assert(gs_catalog::replace(store,b,session,cache,record[..wrong_relation],checks,engine_check,engine_verify) == 1013);
    assert(gs_pager::rollback_statement(store,b,db) == 0); restore(store,b,session,cache,checks);
    // The view is deliberately FIRST: its binding callback must still see the
    // later table candidate and the table callback must retain genuine old bytes.
    assert(gs_pager::savepoint(store,b,db,9) == 0); assert(gs_pager::begin_statement(store,b,db) == 0);
    let column_view = view_record(batch,17,"v",16,"SELECT renamed FROM t",true);
    let column_table = table_record(batch[column_view..],16,root,"t",2,false,"renamed");
    let column_offsets = [0 as i64,column_view,column_view + column_table]; checks.check_column_rename = true;
    assert(gs_catalog::publish(store,b,session,cache,batch[..column_view + column_table],column_offsets,checks,engine_check,engine_verify) == 0);
    checks.check_column_rename = false; assert(checks.renames >= 2); assert(gs_pager::commit_statement(store,b,db) == 0);
    var column_reopened = gs_catalog::Session {};
    assert(gs_catalog::open(store,b,db,column_reopened,cache,checks,engine_verify) == 0);
    let renamed_schema = gs_catalog::view(cache);
    let renamed_bytes = gs_catalog::lookup_id(renamed_schema,17); let renamed_record = gs_catalog::decode(renamed_bytes);
    assert(gs_catalog::equal(gs_catalog::data(renamed_bytes,renamed_record,132),"SELECT renamed FROM t"));
    assert(gs_pager::rollback_to(store,b,db,9) == 0); restore(store,b,session,cache,checks);
    // Engine validation failure never publishes a schema; undo restores caches.
    assert(gs_pager::begin_statement(store,b,db) == 0); checks.reject = true;
    let rejected = table_record(record,16,root,"t",2); assert(gs_catalog::replace(store,b,session,cache,record[..rejected],checks,engine_check,engine_verify) == 1006);
    checks.reject = false; assert(gs_pager::rollback_statement(store,b,db) == 0); restore(store,b,session,cache,checks);
    let changed = table_record(record,16,root,"t",2,true);
    // Removing the dependent permits the retained-layout/tombstone ALTER.
    assert(gs_pager::begin_statement(store,b,db) == 0); assert(gs_catalog::drop(store,b,session,cache,17,checks,engine_check,engine_verify) == 0); assert(gs_pager::commit_statement(store,b,db) == 0); assert(checks.drops > 0);
    assert(gs_pager::begin_statement(store,b,db) == 0); assert(gs_catalog::replace(store,b,session,cache,record[..changed],checks,engine_check,engine_verify) == 0); assert(gs_pager::commit_statement(store,b,db) == 0); assert(checks.rewrites > 0);
    let next_column = gs_catalog::next_column_id(record[..changed]); assert(next_column.status == 0 && next_column.id == 3);
    assert(gs_pager::commit(store,b,db) == 0); var reopened = gs_catalog::Session {};
    assert(gs_catalog::open(store,b,db,reopened,cache,checks,engine_verify) == 0); assert(cache.count == 1);
    let reopened_row = gs_catalog::read(store,b,db,16,wire); let rr = gs_catalog::decode(wire[..reopened_row.bytes]);
    assert(gs_page::read_u32(gs_catalog::data(wire[..reopened_row.bytes],rr,102),0) == 2);
    // Iterative view-cycle validation runs against the whole prospective cache.
    assert(gs_pager::begin(store,b,db) == 0); assert(gs_pager::savepoint(store,b,db,99) == 0);
    assert(gs_pager::begin_statement(store,b,db) == 0);
    let first_view = view_record(record,18,"v1",16,"SELECT 1",false); let v1 = gs_catalog::Name { bytes: "v1" };
    assert(gs_catalog::create(store,b,reopened,cache,record[..first_view],v1,checks,engine_check,engine_verify) == 0); assert(gs_pager::commit_statement(store,b,db) == 0);
    assert(gs_pager::begin_statement(store,b,db) == 0);
    let second_view = view_record(record,19,"v2",18,"SELECT 1",false); let v2 = gs_catalog::Name { bytes: "v2" };
    assert(gs_catalog::create(store,b,reopened,cache,record[..second_view],v2,checks,engine_check,engine_verify) == 0); assert(gs_pager::commit_statement(store,b,db) == 0);
    assert(gs_pager::begin_statement(store,b,db) == 0);
    let cyclic = view_record(record,18,"v1",19,"SELECT 1",false);
    assert(gs_catalog::replace(store,b,reopened,cache,record[..cyclic],checks,engine_check,engine_verify) == 1006);
    assert(gs_pager::rollback_statement(store,b,db) == 0); restore(store,b,reopened,cache,checks);
    assert(gs_pager::rollback_to(store,b,db,99) == 0); restore(store,b,reopened,cache,checks);
    let semantic_epoch = reopened.schema_epoch; let semantic_generation = reopened.generation;
    assert(gs_pager::begin_statement(store,b,db) == 0); let stats_length = statistics_record(record,18); let stats_name = gs_catalog::Name { bytes: "t_statistics" };
    assert(gs_catalog::create(store,b,reopened,cache,record[..stats_length],stats_name,checks,engine_check,engine_verify) == 0);
    assert(reopened.schema_epoch == semantic_epoch && reopened.generation == semantic_generation);
    let stats_state = gs_pager::state(store,b,db); assert(stats_state.state.statistics_generation == 1);
    assert(gs_pager::rollback_statement(store,b,db) == 0); restore(store,b,reopened,cache,checks);
    assert(reopened.schema_epoch == semantic_epoch); assert(gs_pager::rollback(store,b,db) == 0); restore(store,b,reopened,cache,checks);
    // Row-ID exhaustion is an ordinary LIMIT and never wraps.
    assert(gs_pager::begin(store,b,db) == 0); assert(gs_pager::begin_statement(store,b,db) == 0);
    let exhausted = table_record(record,16,root,"t",gs_catalog::MAX_ROW_ID,true);
    assert(gs_catalog::replace(store,b,reopened,cache,record[..exhausted],checks,engine_check,engine_verify) == 0);
    let last_row = gs_catalog::allocate_row_id(store,b,reopened,cache,16); assert(last_row.status == 0 && last_row.id == gs_catalog::MAX_ROW_ID);
    assert(gs_catalog::allocate_row_id(store,b,reopened,cache,16).status == 1011); assert(gs_pager::rollback_statement(store,b,db) == 0); restore(store,b,reopened,cache,checks);
    assert(gs_pager::begin_statement(store,b,db) == 0); let state = gs_pager::state(store,b,db);
    var final_state = state.state; let last_id = gs_page::OBJECT_ID_EXHAUSTED - 1; final_state.next_object_id = last_id;
    assert(gs_pager::put_state(store,b,db,final_state) == 0); assert(gs_pager::commit_statement(store,b,db) == 0); restore(store,b,reopened,cache,checks);
    assert(gs_pager::begin_statement(store,b,db) == 0);
    let high_root = make_root(store,b,db,last_id); let high = table_record(record,last_id,high_root,"last"); let high_name = gs_catalog::Name { bytes: "last" };
    assert(gs_catalog::create(store,b,reopened,cache,record[..high],high_name,checks,engine_check,engine_verify) == 0);
    assert(gs_pager::state(store,b,db).state.next_object_id == gs_page::OBJECT_ID_EXHAUSTED);
    assert(gs_pager::commit_statement(store,b,db) == 0);
    assert(gs_pager::begin_statement(store,b,db) == 0);
    assert(gs_catalog::create(store,b,reopened,cache,record[..high],high_name,checks,engine_check,engine_verify) == 1011);
    assert(gs_pager::rollback_statement(store,b,db) == 0);
    assert(gs_pager::rollback(store,b,db) == 0); restore(store,b,reopened,cache,checks);
    assert(gs_pager::retire(store,b,receipts) == 0);
}
fn main() {
    codec_kinds(); metered_codecs(); metered_reference_cache();
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,9401,0) == 0);
    var receipts = gs_pager::Receipts {};
    fixture(b,receipts);
    assert(gs_pager::finish_after_scope(receipts,b) == 0);
    var metered_receipts = gs_pager::Receipts {};
    metered_reload_fixture(b,metered_receipts);
    assert(gs_pager::finish_after_scope(metered_receipts,b) == 0);
    print("catalog codec and pager transaction tests passed");
}
