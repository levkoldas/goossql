import goossql from "../../src";
import goossql.schema_verify;

fn put(fields: gs_catalog::Field[:], at: i64, pool: u8[:], used: i64&, tag: u16, value: const u8[:]) {
    fields[at] = gs_catalog::Field { tag,used,value.len }; pool[used..used + value.len].move_from(value); used += value.len;
}
fn number(fields: gs_catalog::Field[:], at: i64, pool: u8[:], used: i64&, tag: u16, value: u64, width: i64 = 8) {
    var bytes: u8[8] = [0;8]; assert(gs_page::write_uint_le(bytes,0,width,value) == 0); put(fields,at,pool,used,tag,bytes[..width]);
}
fn replace_field(bytes: const u8[:], tag: u16, value: const u8[:], output: u8[:]) -> i64 {
    let record = gs_catalog::decode(bytes); assert(record.status == 0);
    var pool: u8[65536] = [0;65536]; var fields: gs_catalog::Field[16] = [gs_catalog::Field {};16]; var used: i64 = 0;
    for i in record.count { let field = record.fields[i]; put(fields,i,pool,used,field.tag,if field.tag == tag { value } else { gs_catalog::data(bytes,record,field.tag) }); }
    let encoded = gs_catalog::encode(record.kind,record.id,fields[..record.count],pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
// All data trees in this scenario are genuinely empty. This is a physical
// publication validator only; canonical verification is the production hook.
fn empty_physical(context: gs_schema_verify::Context&, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, old: const u8[:], bytes: const u8[:], phases: u32) -> i32 {
    if bytes.len == 0 || (phases & gs_catalog::RETIRE_STORAGE) != 0 { return gs_catalog::MISUSE; }
    let record = gs_catalog::decode(bytes); if record.status != 0 { return record.status; }
    if record.kind == gs_catalog::VIEW || record.kind == gs_catalog::TRIGGER { return record.status; }
    let target = if record.kind == gs_catalog::CONSTRAINT_OBJECT {
        gs_catalog::lookup_id(schema,gs_page::read_u64(gs_catalog::data(bytes,record,121),0))
    } else { bytes };
    let tr = gs_catalog::decode(target); if tr.status != 0 { return tr.status; }
    if tr.kind != gs_catalog::TABLE && tr.kind != gs_catalog::INDEX { return gs_catalog::FORMAT_UNSUPPORTED; }
    let root = gs_page::read_u64(gs_catalog::data(target,tr,if tr.kind == gs_catalog::TABLE { 100 } else { 111 }),0);
    let tree = gs_btree::Tree { db: db, root: root, owner: tr.id, kind: if tr.kind == gs_catalog::TABLE { gs_page::TREE_TABLE } else { gs_page::TREE_INDEX } };
    let node = gs_btree::node(pager,broker,tree,root); if node.status != 0 { return node.status; }
    return if node.header.type_id == gs_page::LEAF && node.header.item_count == 0 { 0 } else { gs_catalog::CONSTRAINT };
}
fn ddl(sql: const u8[:], pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle, db: i64,
    session: gs_catalog::Session&, cache: gs_catalog::Cache&, context: gs_schema_verify::Context&) {
    var lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,16777216,lease).status == 0);
    {
        var records: u8[131072] = [0;131072]; var offsets: i64[65] = [0;65]; var result = gs_schema_ddl::Result {};
        {
            var ast = gs_parser::Ast {}; var json = gs_json::JsonWorkspace {}; var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
            assert(gs_parser::parse_metered(sql,ast,gs_parser::ParseLimits {},meter,pure,gs_work::uninterrupted).status == 0);
            var pool: u8[131072] = [0;131072]; var columns: gs_schema_ddl::Column[16] = [gs_schema_ddl::Column {};16];
            var constraints: gs_schema_ddl::Constraint[16] = [gs_schema_ddl::Constraint {};16]; var indexes: gs_schema_ddl::Index[16] = [gs_schema_ddl::Index {};16];
            var dependencies: gs_schema_ddl::Dependency[64] = [gs_schema_ddl::Dependency {};64]; var bindings: gs_schema_compile::Binding[16] = [gs_schema_compile::Binding {};16];
            var names: gs_binder::ColumnBinding[16] = [gs_binder::ColumnBinding { name: "" };16]; var defined: bool[2048] = [false;2048]; var arena: u8[32768] = [0;32768];
            var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4095] = [0;4095];
            var atoms: u8[32768] = [0;32768]; var children: u32[4096] = [0;4096]; var literal: u8[8192] = [0;8192];
            var compiler = gs_schema_ddl::Compiler { sql: sql, ast: ast, json: json, schema: gs_catalog::view(cache), next_object: session.next_object,
                options: gs_binder::Options {}, scratch: gs_schema_ddl::Scratch { pool: pool, records: records, offsets: offsets, columns: columns,
                    constraints: constraints, indexes: indexes, dependencies: dependencies, bindings: bindings, names: names, defined: defined, arena: arena,
                    lower: gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: literal } } };
            var blueprint = gs_schema_ddl::Blueprint {};
            result = gs_schema_ddl::prepare_metered(compiler,blueprint,session,broker,lease,meter,pure,gs_work::uninterrupted);
            if result.status != 0 { print("DDL prepare=",result.status," SQL=",sql); } assert(result.status == 0);
            let current = gs_catalog::view(cache);
            result = gs_schema_ddl::materialize_metered(gs_schema_ddl::view(blueprint),session,current,pager,broker,compiler.scratch,json,lease,meter,pure,gs_work::uninterrupted);
            if result.status != 0 { print("DDL=",result.status," SQL=",sql); } assert(result.status == 0);
        }
        let published = gs_catalog::publish(pager,broker,session,cache,records[..result.bytes],offsets[..result.records + 1],context,empty_physical,gs_schema_verify::verify);
        if published != 0 { print("publication=",published," SQL=",sql); } assert(published == 0);
    }
    assert(gs_host::release(broker,lease) == 0);
}
fn bound_record(sql: const u8[:], id: u64, trigger: bool, schema: const gs_catalog::View&, broker: gs_memory::Broker&, owner: gs_memory::Handle, output: u8[:]) -> i64 {
    var leases: gs_host::Lease[4] = [gs_host::Lease {};4];
    for i in 4 { assert(gs_host::admit(broker,owner,gs_memory::METADATA,if i == 1 { 16777216 as u64 } else { 1048576 as u64 },leases[i]).status == 0); }
    var length: i64 = 0;
    {
        var declaration = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {}; var syntax = gs_parser::Ast {};
        var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {}; var paths = gs_parser::Ast {}; var canonical = gs_query_canonical::Canonical {}; var hosts = gs_query_catalog::Hosts {};
        var buffers = gs_schema_binding::Buffers { sql: [0;8192], columns: [0;4096], dependencies: [0;4096], name: [0;1024] };
        var storage = gs_schema_binding::TriggerStorage {
            mutation: gs_mutation_compile::Storage { columns: [gs_mutation_compile::Column {};16], requests: [gs_binder::Request { node: -1 };128],
                assignments: [gs_mutation_compile::Assignment {};32], values: [gs_mutation_compile::Input {};128], outputs: [gs_mutation_compile::Output {};16],
                insert_columns: [0;16], conflict_columns: [0;16], references: [gs_query_catalog::Binding {};256], traversal: [0;4096] },
            references: [gs_query_catalog::Binding {};512], access: [0;512], when_bindings: [gs_schema_compile::Binding {};32], expression: [0;16384],
            nodes: [gs_schema_expression::Node {};4096], edges: [0;4095], atoms: [0;16384], children: [0;4096], literal: [0;8192] };
        var meter = gs_work::unlimited(); var pure = gs_work::Pure {}; var fields: gs_catalog::Field[10] = [gs_catalog::Field {};10]; var pool: u8[32768] = [0;32768]; var used: i64 = 0;
        number(fields,1,pool,used,2,id - 15); number(fields,2,pool,used,3,1,4); var count: i64 = 0;
        if trigger {
            let result = gs_schema_binding::compile_trigger_metered(sql,schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,gs_query_compile::Options {},broker,leases[0],leases[1],leases[3],meter,pure,gs_work::uninterrupted);
            assert(result.diagnostic.status == 0);
            put(fields,0,pool,used,1,buffers.name[..result.name_bytes]); put(fields,3,pool,used,4,canonical.sql); put(fields,4,pool,used,5,buffers.dependencies[..result.dependency_bytes]);
            number(fields,5,pool,used,140,result.object); number(fields,6,pool,used,141,result.event as u64,2); count = 7;
            if result.when_bytes != 0 { put(fields,count,pool,used,142,storage.expression[..result.when_bytes]); count += 1; }
            put(fields,count,pool,used,143,canonical.sql[result.body_start..result.body_start + result.body_bytes]); count += 1; put(fields,count,pool,used,144,canonical.manifest); count += 1;
        } else {
            let result = gs_schema_binding::compile_view_metered(sql,schema,hosts,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,gs_query_compile::Options {},broker,leases[0],leases[1],leases[2],leases[3],meter,pure,gs_work::uninterrupted);
            assert(result.diagnostic.status == 0);
            put(fields,0,pool,used,1,buffers.name[..result.name_bytes]); put(fields,3,pool,used,4,buffers.sql[..result.sql_bytes]); put(fields,4,pool,used,5,buffers.dependencies[..result.dependency_bytes]);
            put(fields,5,pool,used,130,buffers.columns[..result.column_bytes]); put(fields,6,pool,used,131,canonical.manifest); put(fields,7,pool,used,132,canonical.sql); count = 8;
        }
        let encoded = gs_catalog::encode(if trigger { gs_catalog::TRIGGER } else { gs_catalog::VIEW },id,fields[..count],pool[..used],output); assert(encoded.status == 0); length = encoded.bytes;
    }
    for i in 4 { assert(gs_host::release(broker,leases[3 - i]) == 0); } return length;
}
fn check(bytes: const u8[:], schema: const gs_catalog::View&, broker: gs_memory::Broker&, owner: gs_memory::Handle, config: gs_schema_verify::Config,
    expected: i32, subcode: u32 = 0, object: u64 = 0) {
    let before = broker.grants; var meter = gs_work::unlimited(); var pure = gs_work::Pure {}; var hosts = gs_query_catalog::Hosts {};
    let result = gs_schema_verify::verify_metered(bytes,schema,hosts,config,broker,owner,meter,pure,gs_work::uninterrupted);
    if result.status != expected { print("verify status=",result.status," expected=",expected," node=",result.node); } assert(result.status == expected && broker.grants == before);
    assert(result.subcode == subcode && result.object == object);
}
fn adversarial(schema: const gs_catalog::View&, broker: gs_memory::Broker&, owner: gs_memory::Handle, config: gs_schema_verify::Config, view: u64, trigger: u64, index: u64) {
    var changed: u8[65536] = [0;65536]; let table = gs_catalog::lookup_id(schema,16);
    let bad_sql = replace_field(table,4,"CREATE TABLE \"wrong_name\" (\"a\" BIGINT)",changed); check(changed[..bad_sql],schema,broker,owner,config,gs_catalog::CORRUPT);
    let tr = gs_catalog::decode(table); let cols = gs_catalog::data(table,tr,103); var copied: u8[16384] = [0;16384]; copied[..cols.len].move_from(cols);
    var cursor = gs_catalog::list(cols,1024); var expression_start: i64 = -1; var expression_length: i64 = 0;
    for i in cursor.count {
        let span = gs_catalog::next(cols,cursor); let item = cols[span.offset..span.offset + span.length]; let column = gs_catalog::decode_column(item);
        if column.id == 2 { expression_start = span.offset + column.expression.offset; expression_length = column.expression.length; }
    }
    assert(expression_start >= 0); var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4095] = [0;4095];
    let decoded = gs_schema_expression::decode(copied[expression_start..expression_start + expression_length],nodes,edges); assert(decoded.status == 0); var atom: i64 = -1;
    for i in decoded.nodes { if nodes[i].opcode == gs_schema_expression::COLUMN { atom = expression_start + nodes[i].atom; break; } } assert(atom >= 0);
    gs_page::write_u64(copied,atom + 8,2); let cycle = replace_field(table,103,copied[..cols.len],changed);
    check(changed[..cycle],schema,broker,owner,config,gs_catalog::CONSTRAINT,gs_error::GENERATED_CYCLE,16);
    gs_page::write_u64(copied,atom + 8,999); let missing = replace_field(table,103,copied[..cols.len],changed); check(changed[..missing],schema,broker,owner,config,gs_catalog::NAME);
    let empty: u8[4] = [0;4]; let ix = gs_catalog::lookup_id(schema,index); let omitted = replace_field(ix,5,empty,changed); check(changed[..omitted],schema,broker,owner,config,gs_catalog::CORRUPT);
    let vr = gs_catalog::lookup_id(schema,view); let no_manifest = replace_field(vr,131,empty,changed); check(changed[..no_manifest],schema,broker,owner,config,gs_catalog::CORRUPT);
    let view_record = gs_catalog::decode(vr); let manifest = gs_catalog::data(vr,view_record,131); var altered: u8[16384] = [0;16384]; altered[..manifest.len].move_from(manifest);
    var entries = gs_catalog::list(manifest,4096); let first = gs_catalog::next(manifest,entries); let depth: i64 = gs_page::read_u16(manifest,first.offset);
    gs_page::write_u64(altered,first.offset + 4 + depth * 4,index); let wrong_id = replace_field(vr,131,altered[..manifest.len],changed); check(changed[..wrong_id],schema,broker,owner,config,gs_catalog::CORRUPT);
    let trigger_bytes = gs_catalog::lookup_id(schema,trigger); let trigger_record = gs_catalog::decode(trigger_bytes); let when = gs_catalog::data(trigger_bytes,trigger_record,142);
    altered[..when.len].move_from(when); let when_tree = gs_schema_expression::decode(altered[..when.len],nodes,edges); assert(when_tree.status == 0);
    gs_page::write_u16(altered,nodes[when_tree.nodes - 1].atom,gs_expression::LESS); let different_when = replace_field(trigger_bytes,142,altered[..when.len],changed);
    check(changed[..different_when],schema,broker,owner,config,gs_catalog::CORRUPT);
    var meter = gs_work::Meter {}; var pure = gs_work::Pure {}; var hosts = gs_query_catalog::Hosts {};
    assert(gs_schema_verify::verify_metered(table,schema,hosts,config,broker,owner,meter,pure,gs_work::uninterrupted).status == gs_work::LIMIT);
    meter = gs_work::Meter { remaining: 1000000, status: gs_work::CANCELLED };
    assert(gs_schema_verify::verify_metered(table,schema,hosts,config,broker,owner,meter,pure,gs_work::uninterrupted).status == gs_work::CANCELLED);
    var small = config; small.options.parse.metadata_bytes = 1; check(table,schema,broker,owner,small,gs_catalog::LIMIT);
}
fn stable_binding_order(broker: gs_memory::Broker&, owner: gs_memory::Handle) {
    var atoms: u8[24] = [0;24]; gs_page::write_u64(atoms,0,16); gs_page::write_u64(atoms,8,9);
    let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, atom_length: 24 }];
    let edges: u32[0] = []; var wire: u8[256] = [0;256];
    let encoded = gs_schema_expression::encode(gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms, root_index: 0 },wire); assert(encoded.status == 0);
    var bindings = [gs_schema_compile::Binding { object_id: 16, column_id: 9 }, gs_schema_compile::Binding { object_id: 16, column_id: 2, descriptor: gs_builtin::descriptor(gs_value::TEXT) }];
    var meter = gs_work::unlimited(); var pure = gs_work::Pure {}; let grants = broker.grants;
    assert(gs_schema_verify::tree_metered(wire[..encoded.bytes],bindings,gs_value::Type {},broker,owner,meter,pure,gs_work::uninterrupted).status == 0);
    assert(bindings[0].column_id == 9 && bindings[1].column_id == 2 && broker.grants == grants);
    bindings[0].descriptor = gs_builtin::descriptor(gs_value::TEXT);
    assert(gs_schema_verify::tree_metered(wire[..encoded.bytes],bindings,gs_value::Type {},broker,owner,meter,pure,gs_work::uninterrupted).status == gs_catalog::CORRUPT && broker.grants == grants);
}
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,8723,0) == 0);
    let opened = gs_memory::open(broker,gs_memory::Limits { metadata: 134217728 }); assert(opened.status == 0); let owner = opened.handle;
    stable_binding_order(broker,owner);
    var receipts = gs_pager::Receipts {};
    {
        var pager = gs_pager::Store {}; let identity = gs_format::Identity { uuid: [83;16] }; let contract = gs_format::production_contract();
        let made = gs_pager::create(pager,broker,owner,identity,contract,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT);
        assert(made.status == 0); let db = made.index;
        var entries: gs_catalog::Entry[64] = [gs_catalog::Entry {};64]; var pool: u8[262144] = [0;262144]; var cache = gs_catalog::Cache { entries: entries, bytes: pool };
        var session = gs_catalog::Session {}; var context = gs_schema_verify::Context { config: gs_schema_verify::Config { pool_bytes: 131072, value_bytes: 32768 } };
        assert(gs_catalog::open(pager,broker,db,session,cache,context,gs_schema_verify::verify) == 0);
        assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
        // Decimal literals cannot be implicitly assigned to DOUBLE (§10).
        ddl("CREATE TABLE t(a BIGINT DEFAULT 7,b BIGINT GENERATED ALWAYS AS(a+1) STORED,c BIGINT GENERATED ALWAYS AS(b*2) VIRTUAL,label TEXT DEFAULT 'a''b',d DOUBLE DEFAULT -0e0,CONSTRAINT ck CHECK(c>0),CONSTRAINT uq UNIQUE(a))",pager,broker,owner,db,session,cache,context);
        assert(gs_pager::commit_statement(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
        let index = session.next_object; ddl("CREATE INDEX ix ON t((a+2) DESC,label) INCLUDE(b) WHERE a>0",pager,broker,owner,db,session,cache,context);
        assert(gs_pager::commit_statement(pager,broker,db) == 0);
        var bytes: u8[65536] = [0;65536]; let view = session.next_object; var length: i64 = 0;
        { let schema = gs_catalog::view(cache); length = bound_record("CREATE VIEW v (answer) AS SELECT a+(SELECT MAX(a) FROM t) FROM t WHERE a>0",view,false,schema,broker,owner,bytes); }
        assert(gs_pager::begin_statement(pager,broker,db) == 0);
        assert(gs_catalog::create(pager,broker,session,cache,bytes[..length],gs_catalog::Name { bytes: "v" },context,empty_physical,gs_schema_verify::verify) == 0);
        assert(gs_pager::commit_statement(pager,broker,db) == 0); let trigger = session.next_object;
        { let schema = gs_catalog::view(cache); length = bound_record("CREATE TRIGGER tr AFTER UPDATE ON t FOR EACH ROW WHEN (OLD.a>NEW.a) BEGIN DELETE FROM t WHERE a=OLD.a; END",trigger,true,schema,broker,owner,bytes); }
        assert(gs_pager::begin_statement(pager,broker,db) == 0);
        assert(gs_catalog::create(pager,broker,session,cache,bytes[..length],gs_catalog::Name { bytes: "tr" },context,empty_physical,gs_schema_verify::verify) == 0);
        assert(gs_pager::commit_statement(pager,broker,db) == 0 && gs_pager::commit(pager,broker,db) == 0);
        let before = gs_pager::state(pager,broker,db).state; let grants = broker.grants;
        assert(gs_catalog::reload(pager,broker,db,cache,context,gs_schema_verify::verify) == 0 && broker.grants == grants);
        let after = gs_pager::state(pager,broker,db).state;
        assert(before.page_count == after.page_count && before.free_head == after.free_head && before.next_object_id == after.next_object_id && before.catalog_generation == after.catalog_generation);
        var reopened = gs_catalog::Session {}; assert(gs_catalog::open(pager,broker,db,reopened,cache,context,gs_schema_verify::verify) == 0);
        // Ordinary persisted objects must reopen under the documented defaults,
        // not only this fixture's enlarged metadata quota and tiny scratch caps.
        {
            let limited = gs_memory::open(broker,gs_memory::Limits {}); assert(limited.status == 0);
            let schema = gs_catalog::view(cache);
            check(gs_catalog::lookup_id(schema,view),schema,broker,limited.handle,gs_schema_verify::Config {},0);
            check(gs_catalog::lookup_id(schema,trigger),schema,broker,limited.handle,gs_schema_verify::Config {},0);
            var handle = limited.handle; assert(gs_memory::close(broker,handle) == 0);
        }
        { let schema = gs_catalog::view(cache); adversarial(schema,broker,owner,context.config,view,trigger,index); }
        // Actual catalog replacement writes are rolled back when canonical
        // verification rejects the candidate. Visibility remains invalid until
        // the restored pages pass the SAME production hook under fresh work.
        { let schema = gs_catalog::view(cache); length = replace_field(gs_catalog::lookup_id(schema,16),4,"CREATE TABLE wrong(a BIGINT)",bytes); }
        assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
        assert(gs_catalog::replace(pager,broker,reopened,cache,bytes[..length],context,empty_physical,gs_schema_verify::verify) == gs_catalog::CORRUPT && !cache.valid);
        assert(gs_pager::rollback_statement(pager,broker,db) == 0);
        assert(gs_catalog::restore_visibility(pager,broker,reopened,cache,context,gs_schema_verify::verify) == 0 && cache.valid);
        assert(gs_pager::rollback(pager,broker,db) == 0);
        assert(gs_pager::retire(pager,broker,receipts) == 0);
    }
    assert(gs_pager::finish_after_scope(receipts,broker) == 0 && gs_memory::close(broker,owner) == 0);
}
