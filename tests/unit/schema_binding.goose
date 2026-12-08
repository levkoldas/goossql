import goossql from "../../src";
import goossql.schema_binding;

fn put(fields: gs_catalog::Field[:], index: i64, pool: u8[:], used: i64&, tag: u16, bytes: const u8[:]) {
    fields[index] = gs_catalog::Field { tag,used,bytes.len }; pool[used..used + bytes.len].move_from(bytes); used += bytes.len;
}
fn number(fields: gs_catalog::Field[:], index: i64, pool: u8[:], used: i64&, tag: u16, value: u64, width: i64 = 8) {
    var bytes: u8[8] = [0;8]; assert(gs_page::write_uint_le(bytes,0,width,value) == 0); put(fields,index,pool,used,tag,bytes[..width]);
}
fn table(output: u8[:], name: const u8[:], column: const u8[:]) -> i64 {
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var pool: u8[4096] = [0;4096]; var used: i64 = 0;
    put(fields,0,pool,used,1,name); number(fields,1,pool,used,2,1); number(fields,2,pool,used,3,1,4);
    put(fields,3,pool,used,4,"CREATE TABLE fixture (a BIGINT)"); let empty: u8[4] = [0;4]; put(fields,4,pool,used,5,empty);
    number(fields,5,pool,used,100,3); number(fields,6,pool,used,101,1); number(fields,7,pool,used,102,1,4);
    var columns: u8[512] = [0;512]; let length = 36 + column.len; gs_page::write_u32(columns,0,1); gs_page::write_u32(columns,4,length as u32);
    gs_page::write_u64(columns,8,7); assert(gs_value::encode_type(gs_value::Type {},columns[20..28]) == 0);
    gs_page::write_u32(columns,28,column.len as u32); columns[32..32 + column.len].move_from(column); put(fields,8,pool,used,103,columns[..8 + length]);
    var layouts: u8[24] = [0;24]; gs_page::write_u32(layouts,0,1); gs_page::write_u32(layouts,4,16);
    gs_page::write_u32(layouts,8,1); gs_page::write_u16(layouts,12,1); gs_page::write_u64(layouts,16,7); put(fields,9,pool,used,104,layouts); put(fields,10,pool,used,105,empty);
    let result = gs_catalog::encode(gs_catalog::TABLE,16,fields,pool[..used],output); assert(result.status == 0); return result.bytes;
}
fn view_record(output: u8[:], buffers: const gs_schema_binding::Buffers&, result: gs_schema_binding::Result,
    canonical: const gs_query_canonical::Canonical&, manifest: const u8[:], name: const u8[:] = "v") -> i64 {
    var fields: gs_catalog::Field[8] = [gs_catalog::Field {};8]; var pool: u8[16384] = [0;16384]; var used: i64 = 0;
    put(fields,0,pool,used,1,name); number(fields,1,pool,used,2,2); number(fields,2,pool,used,3,1,4);
    put(fields,3,pool,used,4,buffers.sql[..result.sql_bytes]); put(fields,4,pool,used,5,buffers.dependencies[..result.dependency_bytes]);
    put(fields,5,pool,used,130,buffers.columns[..result.column_bytes]); put(fields,6,pool,used,131,manifest); put(fields,7,pool,used,132,canonical.sql);
    let encoded = gs_catalog::encode(gs_catalog::VIEW,17,fields,pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn clear(declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&, paths: gs_parser::Ast&, canonical: gs_query_canonical::Canonical&) { gs_schema_binding::reset(declaration,workspace,syntax,scalar,plan,paths,canonical); }
fn compile(broker: gs_memory::Broker&, declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&, paths: gs_parser::Ast&, canonical: gs_query_canonical::Canonical&, buffers: gs_schema_binding::Buffers&, leases: const gs_host::Lease[:], hosts: const gs_query_catalog::Hosts&, schema: const gs_catalog::View&, sql: const u8[:], status: i32 = 0) -> gs_schema_binding::Result {
    clear(declaration,workspace,syntax,scalar,plan,paths,canonical); var meter = gs_work::Meter { remaining: 16777216 }; var context = gs_work::Pure {};
    let result = gs_schema_binding::compile_view_metered(sql,schema,hosts,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,
        gs_query_compile::Options {},broker,leases[0],leases[1],leases[2],leases[3],meter,context,gs_work::uninterrupted);
    assert(result.diagnostic.status == status); return result;
}
fn verify(broker: gs_memory::Broker&, declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&, paths: gs_parser::Ast&, canonical: gs_query_canonical::Canonical&, buffers: gs_schema_binding::Buffers&, leases: const gs_host::Lease[:], hosts: const gs_query_catalog::Hosts&, schema: const gs_catalog::View&, record: const u8[:], status: i32 = 0) {
    clear(declaration,workspace,syntax,scalar,plan,paths,canonical); var meter = gs_work::Meter { remaining: 16777216 }; var context = gs_work::Pure {};
    let result = gs_schema_binding::verify_view_metered(record,schema,hosts,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,
        gs_query_compile::Options {},broker,leases[0],leases[1],leases[2],leases[3],meter,context,gs_work::uninterrupted);
    assert(result.status == status);
}
fn cases(broker: gs_memory::Broker&, declaration: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, syntax: gs_parser::Ast&,
    scalar: gs_binder::Plan&, plan: gs_relational::Plan&, paths: gs_parser::Ast&, canonical: gs_query_canonical::Canonical&,
    buffers: gs_schema_binding::Buffers&, leases: const gs_host::Lease[:], hosts: const gs_query_catalog::Hosts&) {
    var storage: u8[32768] = [0;32768]; let length = table(storage,"t","a"); let entries = [gs_catalog::Entry { id: 16, kind: gs_catalog::TABLE, offset: 0, length: length }];
    let schema = gs_catalog::View { entries: entries, bytes: storage[..length] };
    let result = compile(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,"CREATE VIEW v (\"result\") AS SELECT a + (SELECT MAX(a) FROM t) AS total FROM t WHERE a > 0");
    assert(canonical.ready && gs_page::read_u32(canonical.manifest,0) == 5);
    assert(gs_page::read_u32(buffers.dependencies,0) == 2);
    assert(gs_page::read_u64(buffers.columns,8) == 1);
    assert(buffers.columns[32..38] == "result");
    var record: u8[16384] = [0;16384]; let record_length = view_record(record,buffers,result,canonical,canonical.manifest);
    verify(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,record[..record_length]);
    // Deterministic paths and SQL, independent of retained preparation capacity.
    var repeated: u8[16384] = [0;16384];
    let again = compile(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,"CREATE VIEW v (\"result\") AS SELECT a + (SELECT MAX(a) FROM t) AS total FROM t WHERE a > 0");
    let repeated_length = view_record(repeated,buffers,again,canonical,canonical.manifest);
    assert(record_length == repeated_length && record[..record_length] == repeated[..repeated_length]);
    // A syntactically well-formed empty manifest cannot conceal references.
    let empty: u8[4] = [0;4]; var missing: u8[16384] = [0;16384]; let missing_length = view_record(missing,buffers,again,canonical,empty);
    verify(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,missing[..missing_length],gs_catalog::CORRUPT);
    // A wrong stable identity is rejected even when spelling still resolves.
    let small = compile(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,"CREATE VIEW v AS SELECT a FROM t");
    var wrong_manifest: u8[4096] = [0;4096]; let manifest_length = canonical.manifest.len; wrong_manifest[..manifest_length].move_from(canonical.manifest[..]);
    var cursor = gs_catalog::list(wrong_manifest[..manifest_length],4096); let first = gs_catalog::next(wrong_manifest[..manifest_length],cursor);
    let depth: i64 = gs_page::read_u16(wrong_manifest,first.offset); gs_page::write_u64(wrong_manifest,first.offset + 4 + 4 * depth,18);
    let wrong_length = view_record(missing,buffers,small,canonical,wrong_manifest[..manifest_length]); verify(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,missing[..wrong_length],gs_catalog::CORRUPT);
    // Extra manifest entries are rejected even at a valid, unique AST pat
    let extra_case = compile(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,"CREATE VIEW v AS SELECT a FROM t"); let extra_length = canonical.manifest.len;
    wrong_manifest[..extra_length].move_from(canonical.manifest[..]);
    gs_page::write_u32(wrong_manifest,0,gs_page::read_u32(wrong_manifest,0) + 1);
    gs_page::write_u32(wrong_manifest,extra_length,32); gs_page::write_u16(wrong_manifest,extra_length + 4,1);
    gs_page::write_u16(wrong_manifest,extra_length + 6,0); gs_page::write_u32(wrong_manifest,extra_length + 8,0);
    gs_page::write_u64(wrong_manifest,extra_length + 12,16); gs_page::write_u64(wrong_manifest,extra_length + 20,gs_catalog::MAX_ID);
    assert(gs_value::encode_type(gs_value::Type {},wrong_manifest[extra_length + 28..extra_length + 36]) == 0);
    let extra_record = view_record(missing,buffers,extra_case,canonical,wrong_manifest[..extra_length + 36]); verify(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,missing[..extra_record],gs_catalog::CORRUPT);
    let type_case = compile(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,"CREATE VIEW v AS SELECT a FROM t");
    assert(gs_value::encode_type(gs_builtin::descriptor(gs_value::TEXT),buffers.columns[20..28]) == 0);
    let wrong_type = view_record(missing,buffers,type_case,canonical,canonical.manifest); verify(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,missing[..wrong_type],gs_binder::TYPE);
    // Name resolution is not overridden by manifest IDs on reopen.
    let simple = compile(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,"CREATE VIEW v AS SELECT a FROM t"); let simple_length = view_record(record,buffers,simple,canonical,canonical.manifest);
    var changed: u8[32768] = [0;32768]; let changed_length = table(changed,"renamed","a_new");
    let changed_entries = [gs_catalog::Entry { id: 16, kind: gs_catalog::TABLE, offset: 0, length: changed_length }];
    let changed_schema = gs_catalog::View { entries: changed_entries, bytes: changed[..changed_length] };
    verify(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,changed_schema,record[..simple_length],gs_binder::NAME);
    // Prospective schema includes the view's new name metadata. Render old bound
    // identities against renamed table/column attributes; keep output ID/name.
    changed[changed_length..changed_length + simple_length].move_from(record[..simple_length]);
    let prospective_entries = [gs_catalog::Entry { id: 16, kind: gs_catalog::TABLE, offset: 0, length: changed_length },
        gs_catalog::Entry { id: 17, kind: gs_catalog::VIEW, offset: changed_length, length: simple_length }];
    let prospective = gs_catalog::View { entries: prospective_entries, bytes: changed[..changed_length + simple_length] };
    clear(declaration,workspace,syntax,scalar,plan,paths,canonical); var meter = gs_work::Meter { remaining: 16777216 }; var context = gs_work::Pure {};
    let renamed = gs_schema_binding::rename_view_metered(record[..simple_length],schema,prospective,hosts,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,
        gs_query_compile::Options {},broker,leases[1],leases[2],leases[3],meter,context,gs_work::uninterrupted);
    assert(renamed.diagnostic.status == 0 && gs_page::read_u64(buffers.columns,8) == 1);
    assert(buffers.columns[32..33] == "a");
    let renamed_length = view_record(repeated,buffers,renamed,canonical,canonical.manifest); verify(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,prospective,repeated[..renamed_length]);
    // Dedicated semantic failures: unresolved names, duplicate output labels,
    // output arity mismatch and forbidden persisted parameters.
    compile(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,"CREATE VIEW v AS SELECT missing FROM t",gs_binder::NAME);
    compile(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,"CREATE VIEW v AS SELECT a, a FROM t",gs_binder::NAME);
    compile(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,"CREATE VIEW v (x,y) AS SELECT a FROM t",gs_binder::TYPE);
    compile(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts,schema,"CREATE VIEW v AS SELECT CAST(? AS BIGINT)",gs_binder::TYPE);
    // Shared meter exhaustion is propagated, never refreshed internally.
    clear(declaration,workspace,syntax,scalar,plan,paths,canonical); var exhausted = gs_work::Meter {}; let limited = gs_schema_binding::compile_view_metered("CREATE VIEW v AS SELECT 1",schema,hosts,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,
        gs_query_compile::Options {},broker,leases[0],leases[1],leases[2],leases[3],exhausted,context,gs_work::uninterrupted);
    assert(limited.diagnostic.status == gs_work::LIMIT && exhausted.status == gs_work::LIMIT);
    // Actual trigger target/event metadata, with no body-validation claim.
    clear(declaration,workspace,syntax,scalar,plan,paths,canonical); meter = gs_work::Meter { remaining: 16777216 }; let trigger = "CREATE TRIGGER tr AFTER UPDATE ON t FOR EACH ROW WHEN (OLD.a <> NEW.a) BEGIN DELETE FROM t WHERE a = OLD.a; END";
    assert(gs_schema_binding::parse_metered(trigger,declaration,gs_query_compile::Options {},broker,leases[0],meter,context,gs_work::uninterrupted).status == 0);
    let target = gs_schema_binding::bind_trigger_target_metered(trigger,declaration,schema,buffers.name,meter,context,gs_work::uninterrupted);
    assert(target.diagnostic.status == 0 && target.object == 16 && target.event == 2 && target.when >= 0 && target.body >= 0);
}
fn trigger_compile(broker: gs_memory::Broker&, canonical: gs_query_canonical::Canonical&, buffers: gs_schema_binding::Buffers&, leases: const gs_host::Lease[:], hosts: const gs_query_catalog::Hosts&, storage: gs_schema_binding::TriggerStorage&, schema: const gs_catalog::View&, source: const u8[:], status: i32 = 0) -> gs_schema_binding::TriggerResult {
    var declaration = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {}; var syntax = gs_parser::Ast {};
    var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {}; var paths = gs_parser::Ast {};
    clear(declaration,workspace,syntax,scalar,plan,paths,canonical); var meter = gs_work::Meter { remaining: 16777216 }; var context = gs_work::Pure {};
    let result = gs_schema_binding::compile_trigger_metered(source,schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,
        gs_query_compile::Options {},broker,leases[0],leases[1],leases[3],meter,context,gs_work::uninterrupted);
    if result.diagnostic.status != status { print("trigger compile status=",result.diagnostic.status," expected=",status," node=",result.diagnostic.node," sql=",source," canonical=",canonical.sql," syntax=",syntax.nodes.len," binder_ready=",scalar.bound_ready," expression_count=",plan.expressions.len); }
    assert(result.diagnostic.status == status); return result;
}
fn trigger_record(output: u8[:], buffers: const gs_schema_binding::Buffers&, canonical: const gs_query_canonical::Canonical&, storage: const gs_schema_binding::TriggerStorage&, result: gs_schema_binding::TriggerResult, manifest: const u8[:]) -> i64 {
    var fields: gs_catalog::Field[10] = [gs_catalog::Field {};10]; var pool: u8[16384] = [0;16384]; var used: i64 = 0;
    put(fields,0,pool,used,1,buffers.name[..result.name_bytes]); number(fields,1,pool,used,2,3); number(fields,2,pool,used,3,1,4);
    put(fields,3,pool,used,4,canonical.sql); put(fields,4,pool,used,5,buffers.dependencies[..result.dependency_bytes]);
    number(fields,5,pool,used,140,result.object); number(fields,6,pool,used,141,result.event as u64,2); var count: i64 = 7;
    if result.when_bytes != 0 { put(fields,count,pool,used,142,storage.expression[..result.when_bytes]); count += 1; }
    put(fields,count,pool,used,143,canonical.sql[result.body_start..result.body_start + result.body_bytes]); count += 1;
    put(fields,count,pool,used,144,manifest); count += 1;
    let encoded = gs_catalog::encode(gs_catalog::TRIGGER,18,fields[..count],pool[..used],output); assert(encoded.status == 0); return encoded.bytes;
}
fn trigger_verify(broker: gs_memory::Broker&, canonical: gs_query_canonical::Canonical&, buffers: gs_schema_binding::Buffers&, leases: const gs_host::Lease[:], hosts: const gs_query_catalog::Hosts&, storage: gs_schema_binding::TriggerStorage&, schema: const gs_catalog::View&, record: const u8[:], status: i32 = 0) {
    var declaration = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {}; var syntax = gs_parser::Ast {};
    var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {}; var paths = gs_parser::Ast {};
    clear(declaration,workspace,syntax,scalar,plan,paths,canonical); var meter = gs_work::Meter { remaining: 16777216 }; var context = gs_work::Pure {};
    let diagnostic = gs_schema_binding::verify_trigger_metered(record,schema,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,
        gs_query_compile::Options {},broker,leases[0],leases[1],leases[3],meter,context,gs_work::uninterrupted);
    assert(diagnostic.status == status);
}
fn trigger_rename(broker: gs_memory::Broker&, canonical: gs_query_canonical::Canonical&, buffers: gs_schema_binding::Buffers&, leases: const gs_host::Lease[:], hosts: const gs_query_catalog::Hosts&, storage: gs_schema_binding::TriggerStorage&, schema: const gs_catalog::View&, prospective: const gs_catalog::View&, record: const u8[:]) -> gs_schema_binding::TriggerResult {
    var declaration = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {}; var syntax = gs_parser::Ast {};
    var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {}; var paths = gs_parser::Ast {};
    clear(declaration,workspace,syntax,scalar,plan,paths,canonical); var meter = gs_work::Meter { remaining: 16777216 }; var context = gs_work::Pure {};
    return gs_schema_binding::rename_trigger_metered(record,schema,prospective,hosts,declaration,workspace,syntax,scalar,plan,canonical,storage,buffers,
        gs_query_compile::Options {},broker,leases[0],leases[1],leases[3],meter,context,gs_work::uninterrupted);
}
fn trigger_cases(broker: gs_memory::Broker&, canonical: gs_query_canonical::Canonical&,
    buffers: gs_schema_binding::Buffers&, leases: const gs_host::Lease[:], hosts: const gs_query_catalog::Hosts&, storage: gs_schema_binding::TriggerStorage&) {
    var tables: u8[8192] = [0;8192]; let length = table(tables,"t","a"); let entries = [gs_catalog::Entry { id: 16, kind: gs_catalog::TABLE, offset: 0, length: length }];
    let schema = gs_catalog::View { entries: entries, bytes: tables[..length] };
    let source = "CREATE TRIGGER tr AFTER UPDATE ON t FOR EACH ROW WHEN (OLD.a <> NEW.a) BEGIN INSERT INTO t(a) VALUES(NEW.a); UPDATE t SET a=OLD.a WHERE a=NEW.a; DELETE FROM t WHERE a=OLD.a; END";
    let result = trigger_compile(broker,canonical,buffers,leases,hosts,storage,schema,source); assert(result.when_bytes > 0 && result.object == 16 && result.event == 2);
    assert(gs_page::read_u32(buffers.dependencies,0) == 2 && gs_page::read_u32(canonical.manifest,0) > 8);
    var record: u8[16384] = [0;16384]; let record_length = trigger_record(record,buffers,canonical,storage,result,canonical.manifest);
    trigger_verify(broker,canonical,buffers,leases,hosts,storage,schema,record[..record_length]);
    let repeated = trigger_compile(broker,canonical,buffers,leases,hosts,storage,schema,source); var second: u8[16384] = [0;16384]; let second_length = trigger_record(second,buffers,canonical,storage,repeated,canonical.manifest);
    assert(record_length == second_length && record[..record_length] == second[..second_length]);
    var extra_manifest: u8[4096] = [0;4096]; let manifest_length = canonical.manifest.len; extra_manifest[..manifest_length].move_from(canonical.manifest[..]);
    gs_page::write_u32(extra_manifest,0,gs_page::read_u32(extra_manifest,0) + 1);
    gs_page::write_u32(extra_manifest,manifest_length,32); gs_page::write_u16(extra_manifest,manifest_length + 4,1);
    gs_page::write_u32(extra_manifest,manifest_length + 8,1); gs_page::write_u64(extra_manifest,manifest_length + 12,16);
    gs_page::write_u64(extra_manifest,manifest_length + 20,gs_catalog::MAX_ID);
    assert(gs_value::encode_type(gs_value::Type {},extra_manifest[manifest_length + 28..manifest_length + 36]) == 0);
    var extra: u8[16384] = [0;16384]; let extra_length = trigger_record(extra,buffers,canonical,storage,repeated,extra_manifest[..manifest_length + 36]);
    let empty: u8[4] = [0;4]; let omitted = trigger_record(second,buffers,canonical,storage,repeated,empty); trigger_verify(broker,canonical,buffers,leases,hosts,storage,schema,second[..omitted],gs_catalog::CORRUPT);
    trigger_verify(broker,canonical,buffers,leases,hosts,storage,schema,extra[..extra_length],gs_catalog::CORRUPT);
    // OLD/NEW event rules apply to WHEN and to body expressions.
    trigger_compile(broker,canonical,buffers,leases,hosts,storage,schema,"CREATE TRIGGER tr AFTER INSERT ON t FOR EACH ROW WHEN (OLD.a=1) BEGIN DELETE FROM t; END",gs_binder::NAME);
    trigger_compile(broker,canonical,buffers,leases,hosts,storage,schema,"CREATE TRIGGER tr AFTER DELETE ON t FOR EACH ROW BEGIN INSERT INTO t VALUES(NEW.a); END",gs_binder::NAME);
    trigger_compile(broker,canonical,buffers,leases,hosts,storage,schema,"CREATE TRIGGER tr AFTER UPDATE ON t FOR EACH ROW BEGIN UPDATE t SET a=1 RETURNING a; END",gs_parser::UNSUPPORTED);
    trigger_compile(broker,canonical,buffers,leases,hosts,storage,schema,"CREATE TRIGGER tr AFTER UPDATE ON t FOR EACH ROW BEGIN INSERT INTO t VALUES(?); END",gs_binder::TYPE);
    // A real subquery read and INSERT SELECT share the ordinary body binder.
    let selected = trigger_compile(broker,canonical,buffers,leases,hosts,storage,schema,"CREATE TRIGGER tr AFTER INSERT ON t FOR EACH ROW BEGIN INSERT INTO t(a) SELECT a FROM t WHERE a=NEW.a; DELETE FROM t WHERE a=(SELECT MAX(a) FROM t); END");
    let selected_length = trigger_record(second,buffers,canonical,storage,selected,canonical.manifest); trigger_verify(broker,canonical,buffers,leases,hosts,storage,schema,second[..selected_length]);
    // Stable IDs and WHEN scope bytes survive target/column attribute changes.
    var changed: u8[32768] = [0;32768]; let changed_length = table(changed,"renamed","a_new");
    changed[changed_length..changed_length + record_length].move_from(record[..record_length]);
    let prospective_entries = [gs_catalog::Entry { id: 16, kind: gs_catalog::TABLE, offset: 0, length: changed_length },
        gs_catalog::Entry { id: 18, kind: gs_catalog::TRIGGER, offset: changed_length, length: record_length }];
    let prospective = gs_catalog::View { entries: prospective_entries, bytes: changed[..changed_length + record_length] };
    let renamed = trigger_rename(broker,canonical,buffers,leases,hosts,storage,schema,prospective,record[..record_length]);
    assert(renamed.diagnostic.status == 0 && renamed.when_bytes == result.when_bytes);
    let renamed_length = trigger_record(second,buffers,canonical,storage,renamed,canonical.manifest); trigger_verify(broker,canonical,buffers,leases,hosts,storage,prospective,second[..renamed_length]);
}

fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,8713,0) == 0);
    let owner = gs_memory::open(broker,gs_memory::Limits {}).handle; assert(owner.broker != 0);
    var leases: gs_host::Lease[5] = [gs_host::Lease {};5];
    for i in 5 { assert(gs_host::admit(broker,owner,gs_memory::METADATA,if i == 1 { 16777216 as u64 } else { 1048576 as u64 },leases[i]).status == 0); }
    {
        var declaration = gs_parser::Ast {}; var workspace = gs_query_compile::Workspace {}; var syntax = gs_parser::Ast {};
        var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {}; var paths = gs_parser::Ast {};
        var canonical = gs_query_canonical::Canonical {}; var hosts = gs_query_catalog::Hosts {};
        var buffers = gs_schema_binding::Buffers { sql: [0;8192], columns: [0;4096], dependencies: [0;4096], name: [0;1024] };
        cases(broker,declaration,workspace,syntax,scalar,plan,paths,canonical,buffers,leases,hosts);
        var trigger_storage = gs_schema_binding::TriggerStorage {
            mutation: gs_mutation_compile::Storage { columns: [gs_mutation_compile::Column {};16], requests: [gs_binder::Request { node: -1 };128],
                assignments: [gs_mutation_compile::Assignment {};32], values: [gs_mutation_compile::Input {};128], outputs: [gs_mutation_compile::Output {};16],
                insert_columns: [0;16], conflict_columns: [0;16], references: [gs_query_catalog::Binding {};256], traversal: [0;4096] },
            references: [gs_query_catalog::Binding {};512], access: [0;512], when_bindings: [gs_schema_compile::Binding {};32], expression: [0;16384],
            nodes: [gs_schema_expression::Node {};4096], edges: [0;4095], atoms: [0;16384], children: [0;4096], literal: [0;8192] };
        trigger_cases(broker,canonical,buffers,leases,hosts,trigger_storage);
    }
    for i in 5 { assert(gs_host::release(broker,leases[4 - i]) == 0); }
    assert(gs_memory::close(broker,owner) == 0);
}
