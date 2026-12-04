import os;
import goossql from "../../src";
import goossql.connection_io;
import goossql.schema_verify;
import goossql.ddl_store;

fn prepare(schema: gs_catalog::View, session: const gs_catalog::Session&, output: gs_schema_ddl::Blueprint&,
    broker: gs_memory::Broker&, lease: gs_host::Lease) {
    let sql = "CREATE TABLE readonly_prepared(a BIGINT DEFAULT 3, b BIGINT GENERATED ALWAYS AS(a+1) STORED, CHECK(b>0), UNIQUE(a))";
    var ast = gs_parser::Ast {}; var json = gs_json::JsonWorkspace {};
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    assert(gs_parser::parse_metered(sql,ast,gs_parser::ParseLimits {},meter,context,gs_work::uninterrupted).status == 0);
    var pool: u8[32768] = [0;32768]; var records: u8[32768] = [0;32768]; var offsets: i64[17] = [0;17];
    var columns: gs_schema_ddl::Column[8] = [gs_schema_ddl::Column {};8]; var constraints: gs_schema_ddl::Constraint[8] = [gs_schema_ddl::Constraint {};8];
    var indexes: gs_schema_ddl::Index[8] = [gs_schema_ddl::Index {};8]; var dependencies: gs_schema_ddl::Dependency[32] = [gs_schema_ddl::Dependency {};32];
    var bindings: gs_schema_compile::Binding[8] = [gs_schema_compile::Binding {};8]; var names: gs_binder::ColumnBinding[8] = [gs_binder::ColumnBinding { name: "" };8];
    var defined: bool[256] = [false;256]; var arena: u8[8192] = [0;8192];
    var nodes: gs_schema_expression::Node[256] = [gs_schema_expression::Node {};256]; var edges: u32[255] = [0;255];
    var atoms: u8[8192] = [0;8192]; var children: u32[256] = [0;256]; var literal: u8[8192] = [0;8192];
    var compiler = gs_schema_ddl::Compiler { sql: sql, ast: ast, json: json, schema: schema, next_object: session.next_object,
        options: gs_binder::Options {}, scratch: gs_schema_ddl::Scratch { pool: pool, records: records, offsets: offsets, columns: columns,
            constraints: constraints, indexes: indexes, dependencies: dependencies, bindings: bindings, names: names, defined: defined, arena: arena,
            lower: gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: literal } } };
    let result = gs_schema_ddl::prepare_metered(compiler,output,session,broker,lease,meter,context,gs_work::uninterrupted);
    assert(result.status == 0 && output.ready && result.records == 0 && compiler.written == 0);
}
fn main() {
    let arguments = args(); assert(arguments.len == 2);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9821,0) == 0);
    let native_owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    let owner = gs_memory::open(broker,gs_memory::Limits { metadata: 33554432 }).handle;
    var error = gs_native::Error {}; assert(gs_native::init(error) == 0);
    var tracker = gs_native_budget::Tracker {}; assert(gs_native_budget::attach(broker,tracker,native_owner).status == 0);
    var directory: u64 = 0; assert(gs_native_budget::open_directory(broker,tracker,arguments[1],directory).status == 0);
    var name: u8[41] = [0;41]; var length: i64 = 0; var file: u64 = 0;
    assert(gs_native_budget::create_temp(broker,tracker,directory,name,length,file).status == 0 && length == name.len);
    var page: u8[4096] = [0;4096]; let identity = gs_format::Identity { uuid: [98;16] };
    assert(gs_format::encode_current_identity(page,identity) == 0 && gs_native::write_all(file,page,0).status == 0);
    let initial = gs_format::State {};
    assert(gs_format::encode_state(page,initial) == 0 && gs_native::write_all(file,page,4096).status == 0);
    for &byte in page { byte = 0; }
    let header = gs_page::Header { type_id: gs_page::LEAF, page_id: 2, owner_id: 1, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 };
    assert(gs_page::encode_common_header(page,header) == 0 && gs_native::write_all(file,page,8192).status == 0);
    assert(gs_native::file_sync(file,error) == 0 && gs_native_budget::close(broker,tracker,file).status == 0);
    var connection_lease = gs_host::Lease {}; var prepare_lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,gs_connection_io::CHARGE,connection_lease).status == 0);
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,16777216,prepare_lease).status == 0);
    var receipts = gs_pager::Receipts {}; var ddl_accounting = gs_ddl_store::Accounting {};
    {
        var store = gs_pager::Store {}; var connection = gs_connection_io::Context {};
        var ddl = gs_ddl_store::Pool {}; assert(gs_ddl_store::init(ddl,ddl_accounting,broker,owner,9823) == 0);
        var meter = gs_work::unlimited(); var polling = gs_polling::Native {}; var io = gs_native::IOBudget {};
        let aliases: gs_connection_io::Alias[0] = [];
        let options = gs_connection_io::Options { readonly: true, clean_frames: 2, pin_capacity: 2, cache_identity: 9822 };
        assert(gs_connection_io::open_at(connection,store,broker,tracker,owner,connection_lease,arguments[1],name,aliases,options,meter,polling,io).status == 0);
        let db = connection.database; assert(store.databases[db].readonly && !store.databases[db].statement);
        var entries: gs_catalog::Entry[16] = [gs_catalog::Entry {};16]; var bytes: u8[32768] = [0;32768];
        var cache = gs_catalog::Cache { entries: entries, bytes: bytes }; var session = gs_catalog::Session {};
        var verification = gs_schema_verify::Context {};
        assert(gs_catalog::open(store,broker,db,session,cache,verification,gs_schema_verify::verify) == 0);
        let schema = gs_catalog::view(cache); let before = gs_pager::state(store,broker,db); assert(before.status == 0);
        let resident = store.databases[db].page_count; let free_pages = store.databases[db].free_pages;
        var prepared = gs_ddl_store::Handle {};
        {
            var blueprint = gs_schema_ddl::Blueprint {}; prepare(schema,session,blueprint,broker,prepare_lease);
            assert(blueprint.allocations.len == 2 && blueprint.columns.len == 2 && blueprint.constraints.len == 2);
            assert(blueprint.next_object == session.next_object + 4);
            for column in blueprint.columns { assert(column.ast == -1); }
            for constraint in blueprint.constraints { assert(constraint.ast == -1); }
            var work = gs_work::unlimited(); var pure = gs_work::Pure {};
            let installed = gs_ddl_store::install_metered(ddl,ddl_accounting,broker,owner,gs_schema_ddl::view(blueprint),work,pure,gs_work::uninterrupted);
            assert(installed.status == 0); prepared = installed.handle;
        }
        {
            var semantic = gs_ddl_store::empty(ddl); assert(gs_ddl_store::view(ddl,broker,prepared,semantic) == 0);
            assert(semantic.ready && semantic.allocations.len == 2 && semantic.columns.len == 2 && semantic.constraints.len == 2);
            assert(semantic.next_object == session.next_object + 4);
        }
        assert(gs_ddl_store::release(ddl,broker,prepared) == 0);
        let after = gs_pager::state(store,broker,db); assert(after.status == 0);
        assert(!store.databases[db].statement && store.databases[db].page_count == resident && store.databases[db].free_pages == free_pages);
        assert(after.state.page_count == before.state.page_count && after.state.free_head == before.state.free_head &&
            after.state.next_object_id == before.state.next_object_id && after.state.catalog_generation == before.state.catalog_generation);
        assert(gs_connection_io::close(connection,store,broker,tracker,io).status == 0);
        assert(gs_pager::retire(store,broker,receipts) == 0);
        assert(gs_ddl_store::retire(ddl,ddl_accounting,broker) == 0);
    }
    assert(gs_pager::finish_after_scope(receipts,broker) == 0);
    assert(gs_ddl_store::finish_after_scope(ddl_accounting,broker) == 0);
    assert(gs_host::release(broker,prepare_lease) == 0 && gs_host::release(broker,connection_lease) == 0);
    var lock_name: u8[48] = [0;48]; lock_name[..41].move_from(name[..]); lock_name[41..].move_from(".gslock");
    assert(gs_native::unlink(directory,name,error) == 0 && gs_native::unlink(directory,lock_name,error) == 0);
    assert(gs_native::directory_sync(directory,error) == 0 && gs_native_budget::close(broker,tracker,directory).status == 0);
    assert(gs_native_budget::shutdown(broker,tracker).status == 0);
    assert(gs_memory::close(broker,owner) == 0 && gs_memory::close(broker,native_owner) == 0);
    print("native readonly DDL preparation preserves pages, free list, object state and schema generation");
}
