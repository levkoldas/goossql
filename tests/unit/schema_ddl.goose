import goossql from "../../src";
import goossql.schema_ddl;
import goossql.schema_migrate;
import goossql.query_sort;

var broker = gs_memory::Broker {};
var accounting = gs_schema_program::Accounting {};
var programs = gs_schema_program::Pool {};
fn parse(sql: const u8[:], ast: gs_parser::Ast&, meter: gs_work::Meter&, context: gs_work::Pure&) {
    let parsed = gs_parser::parse_metered(sql,ast,gs_parser::ParseLimits {},meter,context,gs_work::uninterrupted); assert(parsed.status == 0);
}
fn compile(sql: const u8[:], schema: gs_catalog::View, next: u64, pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    scratch: gs_schema_ddl::Scratch, ast: gs_parser::Ast&, json: gs_json::Budget?, lease: gs_host::Lease, meter: gs_work::Meter&, context: gs_work::Pure&) -> gs_schema_ddl::Result {
    let before = gs_pager::state(pager,broker,db); assert(before.status == 0 && before.state.next_object_id == next);
    let page_count = pager.databases[db].page_count; let free_pages = pager.databases[db].free_pages;
    let session = gs_catalog::Session { db: db, initialized: true, schema_epoch: 1,
        generation: before.state.catalog_generation, next_object: next };
    var blueprint = gs_schema_ddl::Blueprint {};
    {
        var compiler = gs_schema_ddl::Compiler { sql: sql, ast: ast, json: json, schema: schema, scratch: scratch,
            options: gs_binder::Options {}, next_object: next };
        let prepared = gs_schema_ddl::prepare_metered(compiler,blueprint,session,broker,lease,meter,context,gs_work::uninterrupted);
        if prepared.status != 0 { print(sql," prepare=",prepared.status); } assert(prepared.status == 0 && blueprint.ready);
        assert(compiler.written == 0 && compiler.record_count == 0);
    }
    let after = gs_pager::state(pager,broker,db); assert(after.status == 0);
    assert(after.state.page_count == before.state.page_count && after.state.free_head == before.state.free_head &&
        after.state.next_object_id == before.state.next_object_id && after.state.catalog_generation == before.state.catalog_generation &&
        pager.databases[db].page_count == page_count && pager.databases[db].free_pages == free_pages);
    var result = gs_schema_ddl::materialize_metered(gs_schema_ddl::view(blueprint),session,schema,pager,broker,scratch,json,lease,meter,context,gs_work::uninterrupted);
    if result.status == 0 {
        // These tests stage private catalogs rather than publish. Advance the
        // real transactional ID state exactly as the staged batch requires.
        let current = gs_pager::state(pager,broker,db); assert(current.status == 0);
        var state = current.state; state.next_object_id = blueprint.next_object;
        assert(gs_pager::put_state(pager,broker,db,state) == 0);
    }
    if result.status != 0 { print(sql," status=",result.status," at=",result.start); }
    return result;
}
fn stage(old: gs_catalog::View, result: gs_schema_ddl::Result, scratch: gs_schema_ddl::Scratch,
    cache: gs_catalog::Cache&, meter: gs_work::Meter&, context: gs_work::Pure&) {
    assert(result.status == 0 && result.records > 0);
    let staged = gs_schema_ddl::stage_metered(old,scratch.records[..result.bytes],scratch.offsets[..result.records + 1],cache,meter,context,gs_work::uninterrupted);
    if staged.status != 0 { print("stage status=",staged.status); } assert(staged.status == 0);
}
fn interrupted(context: gs_work::Pure&) -> i32 { return gs_work::CANCELLED; }
// Every parser, binder carrier and semantic scratch in this function dies on
// return. The caller receives only the independently owned semantic blueprint.
fn detached(sql: const u8[:], schema: gs_catalog::View, session: const gs_catalog::Session&, blueprint: gs_schema_ddl::Blueprint&,
    broker: gs_memory::Broker&, lease: gs_host::Lease, meter: gs_work::Meter&, context: gs_work::Pure&, cancel: bool = false) -> gs_schema_ddl::Result {
    var ast = gs_parser::Ast {}; let json: gs_json::Budget? = null; parse(sql,ast,meter,context);
    var pool: u8[131072] = [0;131072]; var records: u8[131072] = [0;131072]; var offsets: i64[65] = [0;65];
    var columns: gs_schema_ddl::Column[16] = [gs_schema_ddl::Column {};16]; var constraints: gs_schema_ddl::Constraint[16] = [gs_schema_ddl::Constraint {};16];
    var indexes: gs_schema_ddl::Index[16] = [gs_schema_ddl::Index {};16]; var dependencies: gs_schema_ddl::Dependency[64] = [gs_schema_ddl::Dependency {};64];
    var bindings: gs_schema_compile::Binding[16] = [gs_schema_compile::Binding {};16]; var names: gs_binder::ColumnBinding[16] = [gs_binder::ColumnBinding { name: "" };16];
    var defined: bool[2048] = [false;2048]; var arena: u8[32768] = [0;32768];
    var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4095] = [0;4095];
    var atoms: u8[32768] = [0;32768]; var children: u32[4096] = [0;4096]; var literal: u8[8192] = [0;8192];
    var compiler = gs_schema_ddl::Compiler { sql: sql, ast: ast, json: json, schema: schema, next_object: session.next_object,
        options: gs_binder::Options {}, scratch: gs_schema_ddl::Scratch { pool: pool, records: records, offsets: offsets, columns: columns,
            constraints: constraints, indexes: indexes, dependencies: dependencies, bindings: bindings, names: names, defined: defined, arena: arena,
            lower: gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: literal } } };
    if cancel {
        var cancelled = gs_work::unlimited();
        return gs_schema_ddl::prepare_metered(compiler,blueprint,session,broker,lease,cancelled,context,interrupted);
    }
    return gs_schema_ddl::prepare_metered(compiler,blueprint,session,broker,lease,meter,context,gs_work::uninterrupted);
}
fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
// Schema snapshots and their borrowed metadata die before the next DDL parse.
// Release retires VM handles; it does not erase references in caller arrays.
fn backfill(schema: gs_catalog::View, tree: gs_btree::Tree, index_id: u64, rewrite: bool,
    records: u8[:], offsets: const i64[:], record_count: i64, expected_entries: i64,
    pager: gs_pager::Store&, owner: gs_memory::Handle, migration: gs_schema_migrate::Scratch&, json: gs_json::Budget?,
    descriptor_lease: gs_host::Lease, mutation_lease: gs_host::Lease, migrate_lease: gs_host::Lease,
    meter: gs_work::Meter&, context: gs_work::Pure&) -> gs_btree::Tree, gs_btree::Tree {
    var table_bindings: gs_schema_compile::Binding[5] = [gs_schema_compile::Binding {};5]; var defaults: gs_value::Value[5] = [gs_value::Value {};5];
    var table_columns: gs_table_schema::Column[5] = [gs_table_schema::Column {};5]; var layouts: gs_table_schema::Physical[1] = [gs_table_schema::Physical {};1];
    var ordinals: i64[5] = [0;5]; var virtuals: gs_generated_row::Target[1] = [gs_generated_row::Target {};1]; var virtual_order: i64[1] = [0;1];
    var descriptor = gs_table_schema::Descriptor { object: tree.owner, db: tree.db, epoch: 1, owner: owner, tree: tree,
        storage: gs_table_schema::Storage { bindings: table_bindings, defaults: defaults, columns: table_columns, layouts: layouts,
            ordinals: ordinals, targets: virtuals, order: virtual_order }, catalog: schema };
    assert(gs_table_schema::populate_metered(schema,descriptor,defaults,table_columns,pager,broker,descriptor_lease,programs,accounting,meter,context,gs_work::uninterrupted).status == 0);
    var generated: gs_generated_row::Target[5] = [gs_generated_row::Target {};5]; var generated_order: i64[5] = [0;5];
    var indexes: gs_mutation_schema::Index[16] = [gs_mutation_schema::Index {};16]; var constraints: gs_mutation_schema::Constraint[16] = [gs_mutation_schema::Constraint {};16];
    var triggers: gs_mutation_schema::Trigger[1] = [gs_mutation_schema::Trigger {};1]; var trigger_bindings: gs_schema_compile::Binding[10] = [gs_schema_compile::Binding {};10];
    var prepared = gs_mutation_schema::Prepared { storage: gs_mutation_schema::Storage { generated: generated, order: generated_order,
        indexes: indexes, constraints: constraints, triggers: triggers } };
    assert(gs_mutation_schema::prepare_metered(schema,descriptor,prepared,trigger_bindings,programs,accounting,broker,mutation_lease,meter,context,gs_work::uninterrupted).status == 0);
    let clock = gs_builtin::StatementClock {};
    if rewrite {
        let old_table = descriptor.tree;
        let rewritten = gs_schema_migrate::table_metered(descriptor,prepared,true,pager,broker,programs,migration,json,clock,migrate_lease,meter,context,gs_work::uninterrupted);
        assert(rewritten.status == 0 && rewritten.rows == 4 && rewritten.root != old_table.root);
        assert(gs_schema_migrate::retire_metered(pager,broker,old_table,migration.cell,meter,context,gs_work::uninterrupted) == 0);
        descriptor.tree.root = rewritten.root;
        assert(gs_schema_ddl::set_root_metered(records[..offsets[1]],rewritten.root,meter,context,gs_work::uninterrupted) == 0);
        let validated = gs_schema_migrate::table_metered(descriptor,prepared,false,pager,broker,programs,migration,json,clock,migrate_lease,meter,context,gs_work::uninterrupted);
        assert(validated.status == 0 && validated.rows == 4 && prepared.indexes == 1);
    }
    var position: i64 = -1;
    for i in prepared.indexes { if prepared.storage.indexes[i].object == index_id { position = i; } }
    assert(position >= 0); let index = prepared.storage.indexes[position];
    let bytes = gs_catalog::lookup_id(schema,index_id); let record = gs_catalog::decode(bytes);
    let initial = gs_btree::Tree { db: tree.db, root: gs_page::read_u64(gs_catalog::data(bytes,record,111),0), owner: index_id, kind: gs_page::TREE_INDEX };
    var published = initial; var temporary_accounting = gs_temporary::RunAccounting {};
    {
        var slab = gs_slab::Pool {}; assert(gs_slab::init(slab,broker,9813) == 0);
        var temporary_pool = gs_temporary::RunPool {}; assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,broker,owner,9814) == 0);
        let allocated = gs_temporary::allocate_run(temporary_pool,temporary_accounting,broker,owner); assert(allocated.status == 0);
        var spill = gs_schema_migrate::IndexSpill { run: allocated.handle };
        var tracker = gs_native_budget::Tracker {}; var quota = gs_temporary::Quota {}; assert(gs_temporary::init_quota(broker,owner,quota,9815,0) == 0);
        var rows = gs_query_rows::Pool {}; var sorter = gs_query_sort::Cursor {}; var io = gs_native::IOBudget {};
        let external = gs_query_sort::Workspace { slab: slab, tracker: tracker, run: temporary_pool.runs[spill.run.index],
            quota: quota, rows: rows, sorter: sorter, io: io, owner: owner, runtime: 9816, invocation: 1 };
        let built = gs_schema_migrate::index_metered(descriptor,prepared,index,initial,true,pager,broker,programs,migration,json,clock,migrate_lease,external,spill,meter,context,gs_work::uninterrupted);
        assert(built.status == 0 && built.rows == 4 && built.entries == expected_entries && built.root >= 3);
        assert(spill.input.runtime == 0 && spill.sorted.runtime == 0);
        if built.replaced { assert(gs_schema_migrate::retire_metered(pager,broker,initial,migration.cell,meter,context,gs_work::uninterrupted) == 0); }
        published.root = built.root;
        fn verify() -> i32 {
            let checked = gs_schema_migrate::index_metered(descriptor,prepared,index,published,false,pager,broker,programs,migration,json,clock,migrate_lease,external,spill,meter,context,gs_work::uninterrupted);
            assert(spill.input.runtime == 0 && spill.sorted.runtime == 0);
            return checked.status;
        }
        assert(verify() == 0);
        if index.includes != 0 {
            var saved: u8[2048] = [0;2048];
            let tail = gs_btree::edge(pager,broker,published,true); assert(tail.status == 0);
            let found = gs_btree::current(pager,broker,published,tail.cursor,saved); assert(found.status == 0);
            let complete = saved[..found.length];
            let row_id = gs_page::read_u64(complete,4);
            assert(row_id == gs_catalog::MAX_ROW_ID - 1);
            let removed, after_remove = gs_btree::erase(pager,broker,published,complete);
            assert(removed == 0 && after_remove == published.root);
            assert(verify() == gs_catalog::CORRUPT);
            complete[complete.len - 1] ^= 1;
            let changed, after_change = gs_btree::insert(pager,broker,published,complete);
            assert(changed == 0 && after_change == published.root);
            assert(verify() == gs_catalog::CORRUPT);
            let removed_bad, after_bad = gs_btree::erase(pager,broker,published,complete);
            assert(removed_bad == 0 && after_bad == published.root);
            complete[complete.len - 1] ^= 1;
            let restored, after_restore = gs_btree::insert(pager,broker,published,complete);
            assert(restored == 0 && after_restore == published.root);
            gs_page::write_u64(complete,4,row_id + 1);
            let extra, after_extra = gs_btree::insert(pager,broker,published,complete);
            assert(extra == 0 && after_extra == published.root);
            assert(verify() == gs_catalog::CORRUPT);
            let removed_extra, after_cleanup = gs_btree::erase(pager,broker,published,complete);
            assert(removed_extra == 0 && after_cleanup == published.root);
            assert(verify() == 0);
        }
        assert(gs_temporary::release_run(temporary_pool,broker,spill.run) == 0);
        assert(gs_temporary::close_quota(broker,owner,quota) == 0 && gs_temporary::retire_pool(temporary_pool,temporary_accounting,broker) == 0);
    }
    for i in record_count {
        let wire = records[offsets[i]..offsets[i + 1]];
        if gs_page::read_u64(wire,8) == index.object { assert(gs_schema_ddl::set_root_metered(wire,published.root,meter,context,gs_work::uninterrupted) == 0); }
    }
    let rebuilt_table = descriptor.tree;
    assert(gs_mutation_schema::release(prepared,programs,broker) == 0 && gs_table_schema::release(descriptor,programs,broker) == 0);
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,broker) == 0);
    return rebuilt_table,published;
}
fn main() {
    assert(gs_memory::init(broker,9811,0) == 0);
    let owner = gs_memory::open(broker,gs_memory::Limits { metadata: 67108864 }).handle; assert(owner.broker != 0);
    var compile_lease = gs_host::Lease {}; var descriptor_lease = gs_host::Lease {}; var mutation_lease = gs_host::Lease {}; var migrate_lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,16777216,compile_lease).status == 0);
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,1048576,descriptor_lease).status == 0);
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,1048576,mutation_lease).status == 0);
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,2097152,migrate_lease).status == 0);
    var receipts = gs_pager::Receipts {};
    {
        var pager = gs_pager::Store {}; assert(gs_schema_program::init(programs,accounting,broker,owner,9812) == 0);
        let identity = gs_format::Identity { uuid: [81;16] }; let contract = gs_format::production_contract();
        let made = gs_pager::create(pager,broker,owner,identity,contract,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT);
        assert(made.status == 0); let db = made.index;
        var meter = gs_work::Meter { remaining: 1000000000 }; var context = gs_work::Pure {};
        var pool: u8[131072] = [0;131072]; var records: u8[131072] = [0;131072]; var offsets: i64[65] = [0;65];
        var columns: gs_schema_ddl::Column[16] = [gs_schema_ddl::Column {};16]; var constraints: gs_schema_ddl::Constraint[16] = [gs_schema_ddl::Constraint {};16];
        var indexes: gs_schema_ddl::Index[16] = [gs_schema_ddl::Index {};16]; var dependencies: gs_schema_ddl::Dependency[64] = [gs_schema_ddl::Dependency {};64];
        var bindings: gs_schema_compile::Binding[16] = [gs_schema_compile::Binding {};16];
        var names: gs_binder::ColumnBinding[16] = [gs_binder::ColumnBinding { name: "" };16];
        var defined: bool[2048] = [false;2048]; var arena: u8[32768] = [0;32768];
        var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4095] = [0;4095];
        var atoms: u8[32768] = [0;32768]; var children: u32[4096] = [0;4096]; var literal: u8[8192] = [0;8192];
        let lowering = gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: literal };
        let scratch = gs_schema_ddl::Scratch { pool: pool, records: records, offsets: offsets, columns: columns, constraints: constraints, indexes: indexes,
            dependencies: dependencies, bindings: bindings, names: names, defined: defined, arena: arena, lower: lowering };
        var entries_a: gs_catalog::Entry[64] = [gs_catalog::Entry {};64]; var bytes_a: u8[131072] = [0;131072];
        var entries_b: gs_catalog::Entry[64] = [gs_catalog::Entry {};64]; var bytes_b: u8[131072] = [0;131072];
        var cache_a = gs_catalog::Cache { entries: entries_a, bytes: bytes_a }; var cache_b = gs_catalog::Cache { entries: entries_b, bytes: bytes_b };
        let json_for_blueprint: gs_json::Budget? = null;
        let empty = gs_catalog::View { entries: entries_a[..0], bytes: bytes_a[..0] };
        {
            let initial = gs_pager::state(pager,broker,db); assert(initial.status == 0 && !pager.databases[db].statement);
            let session = gs_catalog::Session { db: db, initialized: true, schema_epoch: 1,
                generation: initial.state.catalog_generation, next_object: initial.state.next_object_id };
            {
                var rejected = gs_schema_ddl::Blueprint {};
                assert(detached("CREATE TABLE rejected(a BIGINT)",empty,session,rejected,broker,gs_host::Lease {},meter,context).status == gs_catalog::LIMIT);
                assert(!rejected.ready && rejected.pool.len == 0);
                var cancelled = gs_schema_ddl::Blueprint {};
                assert(detached("CREATE TABLE cancelled(a BIGINT)",empty,session,cancelled,broker,compile_lease,meter,context,true).status == gs_work::CANCELLED);
                assert(!cancelled.ready && cancelled.pool.len == 0);
            }
            var blueprint = gs_schema_ddl::Blueprint {};
            assert(detached("CREATE TABLE detached(a BIGINT DEFAULT 7, b BIGINT GENERATED ALWAYS AS(a+1) STORED, CHECK(b>0), UNIQUE(a))",
                empty,session,blueprint,broker,compile_lease,meter,context).status == 0);
            assert(blueprint.ready && blueprint.allocations.len == 2 && blueprint.pool.len > 0);
            let after = gs_pager::state(pager,broker,db); assert(after.status == 0);
            assert(!pager.databases[db].statement && after.state.page_count == initial.state.page_count &&
                after.state.free_head == initial.state.free_head && after.state.next_object_id == initial.state.next_object_id &&
                after.state.catalog_generation == initial.state.catalog_generation);
            for col in blueprint.columns { assert(col.ast == -1); }
            for con in blueprint.constraints { assert(con.ast == -1); }
            assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
            var stale = session; stale.schema_epoch += 1;
            assert(gs_schema_ddl::materialize_metered(gs_schema_ddl::view(blueprint),stale,empty,pager,broker,scratch,json_for_blueprint,
                compile_lease,meter,context,gs_work::uninterrupted).status == gs_schema_ddl::SCHEMA_CHANGED);
            let stale_state = gs_pager::state(pager,broker,db); assert(stale_state.status == 0 && stale_state.state.page_count == initial.state.page_count);
            var changed = initial.state; changed.catalog_generation += 1;
            assert(gs_pager::put_state(pager,broker,db,changed) == 0);
            assert(gs_schema_ddl::materialize_metered(gs_schema_ddl::view(blueprint),session,empty,pager,broker,scratch,json_for_blueprint,
                compile_lease,meter,context,gs_work::uninterrupted).status == gs_schema_ddl::SCHEMA_CHANGED);
            changed.catalog_generation = initial.state.catalog_generation; changed.next_object_id += 1;
            assert(gs_pager::put_state(pager,broker,db,changed) == 0);
            assert(gs_schema_ddl::materialize_metered(gs_schema_ddl::view(blueprint),session,empty,pager,broker,scratch,json_for_blueprint,
                compile_lease,meter,context,gs_work::uninterrupted).status == gs_schema_ddl::SCHEMA_CHANGED);
            assert(gs_pager::put_state(pager,broker,db,initial.state) == 0);
            var cancelled_work = gs_work::unlimited();
            assert(gs_schema_ddl::materialize_metered(gs_schema_ddl::view(blueprint),session,empty,pager,broker,scratch,json_for_blueprint,
                compile_lease,cancelled_work,context,interrupted).status == gs_work::CANCELLED);
            assert(gs_schema_ddl::materialize_metered(gs_schema_ddl::view(blueprint),session,empty,pager,broker,scratch,json_for_blueprint,
                gs_host::Lease {},meter,context,gs_work::uninterrupted).status == gs_catalog::LIMIT);
            let unchanged = gs_pager::state(pager,broker,db); assert(unchanged.status == 0);
            assert(unchanged.state.page_count == initial.state.page_count && unchanged.state.free_head == initial.state.free_head &&
                unchanged.state.next_object_id == initial.state.next_object_id && unchanged.state.catalog_generation == initial.state.catalog_generation);
            let materialized = gs_schema_ddl::materialize_metered(gs_schema_ddl::view(blueprint),session,empty,pager,broker,scratch,json_for_blueprint,
                compile_lease,meter,context,gs_work::uninterrupted);
            assert(materialized.status == 0 && materialized.records == 4);
            let wire = records[..offsets[1]]; let record = gs_catalog::decode(wire); assert(record.status == 0);
            assert(gs_catalog::find_column(gs_catalog::data(wire,record,103),2).generated == 1);
            assert(gs_pager::rollback_statement(pager,broker,db) == 0);
            assert(gs_pager::begin_statement(pager,broker,db) == 0);
            let rematerialized = gs_schema_ddl::materialize_metered(gs_schema_ddl::view(blueprint),session,empty,pager,broker,scratch,json_for_blueprint,
                compile_lease,meter,context,gs_work::uninterrupted);
            assert(rematerialized.status == 0 && rematerialized.records == materialized.records);
            assert(gs_pager::rollback_statement(pager,broker,db) == 0 && gs_pager::rollback(pager,broker,db) == 0);
        }
        assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
        let table_sql = "CREATE TABLE t(a BIGINT DEFAULT 2, b BIGINT GENERATED ALWAYS AS(a+1) STORED, c BIGINT GENERATED ALWAYS AS(b*2) VIRTUAL, payload TEXT DEFAULT 'x', spare BIGINT, CONSTRAINT ck CHECK(c>0), CONSTRAINT uq UNIQUE(a))";
        var ast = gs_parser::Ast {}; let json: gs_json::Budget? = null;
        parse(table_sql,ast,meter,context);
        let created = compile(table_sql,empty,16,pager,broker,db,scratch,ast,json,compile_lease,meter,context); stage(empty,created,scratch,cache_b,meter,context);
        assert(created.object == 16 && created.records == 4);
        let catalog_at_63_cache_b = gs_catalog::view(cache_b);
        let table_bytes = gs_catalog::lookup_id(catalog_at_63_cache_b,16); let table_record = gs_catalog::decode(table_bytes); assert(table_record.status == 0);
        let cols = gs_catalog::data(table_bytes,table_record,103);
        assert(gs_catalog::find_column(cols,1).id == 1 && gs_catalog::find_column(cols,2).generated == 1 && gs_catalog::find_column(cols,3).generated == 2);
        let first = gs_catalog::find_column(cols,1); var cursor = gs_catalog::list(cols,1024); let first_span = gs_catalog::next(cols,cursor);
        let first_bytes = cols[first_span.offset..first_span.offset + first_span.length];
        assert(gs_schema_expression::decode_default(first_bytes[first.default_value.offset..first.default_value.offset + first.default_value.length]).value.integer == 2);
        var canonical_ast = gs_parser::Ast {}; assert(gs_parser::parse(gs_catalog::data(table_bytes,table_record,4),canonical_ast).status == 0);
        var table = gs_btree::Tree { db: db, root: gs_page::read_u64(gs_catalog::data(table_bytes,table_record,100),0), owner: 16 };
        var migration = gs_schema_migrate::Scratch {
            cell: [0;2048], row_bytes: [0;8192], encoded: [0;8192], entry: [0;2048], arena: [0;32768], defined: [false;2048] };
        let row_bytes = migration.row_bytes[..]; let cell = migration.cell[..]; let entry = migration.entry[..];
        for i in 4 {
            let values = [integer(i + 1),integer(i + 2),gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: "payload" },gs_value::Value {}];
            let size = gs_value::row_size(values); assert(size.status == 0 && gs_value::encode_row(values,row_bytes[..size.bytes]) == 0);
            let row_id = if i == 3 { gs_catalog::MAX_ROW_ID - 1 } else { (i + 1) as u64 };
            let length, built = gs_btree::row_cell(pager,broker,table,row_id,1,row_bytes[..size.bytes],cell); assert(built == 0);
            let status, root = gs_btree::insert(pager,broker,table,cell[..length]); assert(status == 0); table.root = root;
        }
        assert(table.root == gs_page::read_u64(gs_catalog::data(table_bytes,table_record,100),0));
        let candidate_table = records[..offsets[1]]; let candidate_record = gs_catalog::decode(candidate_table);
        gs_page::write_u64(candidate_table,gs_catalog::field(candidate_record,101).offset,gs_catalog::MAX_ROW_ID);
        let initial_schema = gs_catalog::view(cache_b);
        var unique_index: u64 = 0;
        for candidate in initial_schema.entries { if candidate.kind == gs_catalog::INDEX { unique_index = candidate.id; } }
        let unique_wire = gs_catalog::lookup_id(initial_schema,unique_index); let unique_record = gs_catalog::decode(unique_wire);
        assert(unique_record.status == 0);
        let unique_constraint = gs_page::read_u64(gs_catalog::data(unique_wire,unique_record,114),0);
        let rebuilt_table,built_unique = backfill(initial_schema,table,unique_index,true,records,offsets,created.records,4,pager,owner,migration,json,
            descriptor_lease,mutation_lease,migrate_lease,meter,context);
        table = rebuilt_table;
        stage(empty,created,scratch,cache_a,meter,context);
        var index_ast = gs_parser::Ast {};
        parse("CREATE UNIQUE INDEX ix ON t(-c DESC) INCLUDE(payload) WHERE a>=2",index_ast,meter,context);
        let catalog_at_122_cache_a = gs_catalog::view(cache_a);
        let secondary = compile("CREATE UNIQUE INDEX ix ON t(-c DESC) INCLUDE(payload) WHERE a>=2",catalog_at_122_cache_a,20,pager,broker,db,scratch,index_ast,json,compile_lease,meter,context);
        let catalog_at_123_cache_a = gs_catalog::view(cache_a);
        stage(catalog_at_123_cache_a,secondary,scratch,cache_b,meter,context); assert(secondary.object == 20);
        let indexed_schema = gs_catalog::view(cache_b);
        let indexed_table,secondary_tree = backfill(indexed_schema,table,20,false,records,offsets,secondary.records,3,pager,owner,migration,json,
            descriptor_lease,mutation_lease,migrate_lease,meter,context);
        let first_entry = gs_schema_migrate::edge(pager,broker,secondary_tree,meter); assert(first_entry.status == 0);
        let first_cell = gs_schema_migrate::current(pager,broker,secondary_tree,first_entry.cursor,entry,meter); assert(first_cell.status == 0);
        let cell_header = gs_btree::probe_header(secondary_tree);
        let decoded_cell = gs_tree_page::decode_cell(entry[..first_cell.length],cell_header); assert(decoded_cell.row_id == 2);
        let decoded_key = gs_key::decode_term(entry[decoded_cell.key_offset..decoded_cell.key_offset + decoded_cell.key_length],0,gs_value::Type {},true,literal);
        assert(decoded_key.status == 0 && decoded_key.value.integer == -6);
        let payload = entry[decoded_cell.payload_offset..decoded_cell.payload_offset + decoded_cell.payload_length]; let directory = gs_value::validate_directory(payload);
        assert(directory.status == 0 && gs_value::decode_field(payload,directory,0,gs_value::Type { tag: gs_value::TEXT, collation: 1 }).value.bytes == "payload");
        let catalog_at_146_cache_b = gs_catalog::view(cache_b);
        stage(catalog_at_146_cache_b,secondary,scratch,cache_a,meter,context);
        // Stable IDs survive rename; generated/check/index trees remain bound to
        // IDs, while canonical SQL is regenerated from those identities.
        var rename_ast = gs_parser::Ast {};
        parse("ALTER TABLE t RENAME COLUMN a TO renamed",rename_ast,meter,context);
        let catalog_at_150_cache_a = gs_catalog::view(cache_a);
        let renamed = compile("ALTER TABLE t RENAME COLUMN a TO renamed",catalog_at_150_cache_a,21,pager,broker,db,scratch,rename_ast,json,compile_lease,meter,context);
        let catalog_at_151_cache_a = gs_catalog::view(cache_a);
        stage(catalog_at_151_cache_a,renamed,scratch,cache_b,meter,context); assert(renamed.rename);
        let catalog_at_152_cache_b = gs_catalog::view(cache_b);
        let after = gs_catalog::lookup_id(catalog_at_152_cache_b,16); let after_record = gs_catalog::decode(after);
        let after_columns = gs_catalog::data(after,after_record,103); let stable = gs_catalog::find_column(after_columns,1); assert(stable.id == 1 && !stable.dropped);
        var after_cursor = gs_catalog::list(after_columns,1024); let stable_span = gs_catalog::next(after_columns,after_cursor);
        let stable_bytes = after_columns[stable_span.offset..stable_span.offset + stable_span.length]; assert(stable_bytes[stable.name.offset..stable.name.offset + stable.name.length] == "renamed");
        var drop_ast = gs_parser::Ast {};
        parse("ALTER TABLE t DROP COLUMN spare",drop_ast,meter,context);
        let catalog_at_157_cache_b = gs_catalog::view(cache_b);
        let dropped = compile("ALTER TABLE t DROP COLUMN spare",catalog_at_157_cache_b,21,pager,broker,db,scratch,drop_ast,json,compile_lease,meter,context);
        let catalog_at_158_cache_b = gs_catalog::view(cache_b);
        stage(catalog_at_158_cache_b,dropped,scratch,cache_a,meter,context);
        let catalog_at_159_cache_a = gs_catalog::view(cache_a);
        let tombstone_bytes = gs_catalog::lookup_id(catalog_at_159_cache_a,16); let tombstone_record = gs_catalog::decode(tombstone_bytes);
        assert(gs_catalog::find_column(gs_catalog::data(tombstone_bytes,tombstone_record,103),5).dropped);
        var add_ast = gs_parser::Ast {};
        parse("ALTER TABLE t ADD COLUMN spare BIGINT DEFAULT (2+3)",add_ast,meter,context);
        let catalog_at_162_cache_a = gs_catalog::view(cache_a);
        let added = compile("ALTER TABLE t ADD COLUMN spare BIGINT DEFAULT (2+3)",catalog_at_162_cache_a,21,pager,broker,db,scratch,add_ast,json,compile_lease,meter,context);
        let catalog_at_163_cache_a = gs_catalog::view(cache_a);
        stage(catalog_at_163_cache_a,added,scratch,cache_b,meter,context);
        let catalog_at_164_cache_b = gs_catalog::view(cache_b);
        let evolved = gs_catalog::lookup_id(catalog_at_164_cache_b,16); let evolved_record = gs_catalog::decode(evolved);
        assert(gs_catalog::find_column(gs_catalog::data(evolved,evolved_record,103),5).dropped && gs_catalog::find_column(gs_catalog::data(evolved,evolved_record,103),6).id == 6);
        var child_ast = gs_parser::Ast {};
        parse("CREATE TABLE child(x BIGINT REFERENCES t(renamed) ON DELETE CASCADE ON UPDATE SET NULL DEFERRABLE INITIALLY DEFERRED)",child_ast,meter,context);
        let catalog_at_167_cache_b = gs_catalog::view(cache_b);
        let child = compile("CREATE TABLE child(x BIGINT REFERENCES t(renamed) ON DELETE CASCADE ON UPDATE SET NULL DEFERRABLE INITIALLY DEFERRED)",catalog_at_167_cache_b,21,pager,broker,db,scratch,child_ast,json,compile_lease,meter,context);
        let catalog_at_168_cache_b = gs_catalog::view(cache_b);
        stage(catalog_at_168_cache_b,child,scratch,cache_a,meter,context); assert(child.object == 21 && child.records == 3);
        let catalog_at_169_cache_a = gs_catalog::view(cache_a);
        let fk = gs_catalog::lookup_id(catalog_at_169_cache_a,22); let fk_record = gs_catalog::decode(fk); let fk_definition = gs_catalog::data(fk,fk_record,123);
        assert(gs_page::read_u16(gs_catalog::data(fk,fk_record,120),0) == 5 && gs_page::read_u64(fk_definition,0) == 16 && gs_page::read_u64(fk_definition,8) == unique_constraint);
        assert(fk_definition[fk_definition.len - 4] == 2 && fk_definition[fk_definition.len - 3] == 3 && fk_definition[fk_definition.len - 2] == 1);
        let catalog_at_172_cache_a = gs_catalog::view(cache_a);
        let child_index = gs_catalog::lookup_id(catalog_at_172_cache_a,23); let child_index_record = gs_catalog::decode(child_index);
        assert(gs_page::read_u64(gs_catalog::data(child_index,child_index_record,114),0) == 22);
        assert(gs_pager::rollback_statement(pager,broker,db) == 0 && gs_pager::rollback(pager,broker,db) == 0);
        assert(gs_pager::close(pager,broker,db) == 0 && gs_schema_program::retire(programs,accounting,broker) == 0 && gs_pager::retire(pager,broker,receipts) == 0);
    }
    assert(gs_pager::finish_after_scope(receipts,broker) == 0);
    assert(gs_host::release(broker,compile_lease) == 0 && gs_host::release(broker,descriptor_lease) == 0 && gs_host::release(broker,mutation_lease) == 0 && gs_host::release(broker,migrate_lease) == 0);
    assert(gs_memory::close(broker,owner) == 0);
    print("SQL DDL schema identities, generated semantics and physical backfill scenarios passed");
}
