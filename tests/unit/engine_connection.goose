import os;
import goossql from "../../src";
import goossql.engine_connection;

fn no_handle(result: gs_engine_connection::Result, status: i32) {
    assert(result.status == status && result.cleanup_status == 0 && result.handle.object_id == 0);
}
fn memory() {
    var first = gs_engine_connection::open_memory().handle;
    let index = gs_engine_connection::context_index(first); assert(index >= 0);
    let pooled = gs_engine_connection::pool_handle(index); let owner = pooled.owner;
    let db = gs_engine_runtime::connections.contexts[index].database;
    assert(gs_engine_runtime::connections.contexts[index].session.initialized && gs_engine_runtime::connections.contexts[index].cache.valid);
    assert(gs_engine_runtime::connections.contexts[index].cache.count == 0 && gs_engine_runtime::connections.contexts[index].cache.used == 0);
    assert(gs_engine_runtime::pager.databases[db].committed_count == 3 && !gs_engine_runtime::pager.databases[db].native);
    var page: u8[4096] = [0;4096];
    assert(gs_pager::read(gs_engine_runtime::pager,gs_engine_runtime::broker,db,0,page) == 0);
    let identity = gs_format::decode_current_identity(page); assert(identity.status == 0 && !gs_format::zero(identity.identity.uuid));
    assert(gs_pager::read(gs_engine_runtime::pager,gs_engine_runtime::broker,db,1,page) == 0);
    let state = gs_format::decode_state(page,12288); assert(state.status == 0 && state.state.page_count == 3 && state.state.catalog_root == 2);
    assert(gs_pager::read(gs_engine_runtime::pager,gs_engine_runtime::broker,db,2,page) == 0);
    let catalog = gs_tree_page::validate_page(page,2,0,gs_page::TREE_CATALOG,1);
    assert(catalog.status == 0 && catalog.header.item_count == 0);
    gs_engine_connection::copy_operation(gs_engine_runtime::connections.contexts[index]);
    var second = gs_engine_connection::open_memory().handle; let second_index = gs_engine_connection::context_index(second); assert(second_index >= 0);
    let second_db = gs_engine_runtime::connections.contexts[second_index].database;
    assert(gs_pager::read(gs_engine_runtime::pager,gs_engine_runtime::broker,second_db,0,page) == 0);
    let other = gs_format::decode_current_identity(page); assert(other.status == 0);
    assert(!gs_catalog::equal(identity.identity.uuid,other.identity.uuid));
    var statement = gs_runtime::allocate_statement(gs_engine_runtime::runtime,gs_engine_runtime::runtime_accounting,gs_engine_runtime::broker,first,1).handle;
    assert(statement.object_id != 0);
    assert(gs_engine_connection::close(first).status == gs_memory::BUSY && first.object_id != 0);
    assert(!gs_engine_runtime::connections.contexts[index].retiring && gs_pager::valid(gs_engine_runtime::pager,db));
    assert(gs_runtime::release_statement(gs_engine_runtime::runtime,gs_engine_runtime::broker,statement) == 0);
    let registered = gs_host_pool::create_registry(gs_engine_runtime::hosts,gs_engine_runtime::host_accounting,gs_engine_runtime::broker,owner,first.object_id);
    assert(registered.status == 0); gs_engine_runtime::connections.contexts[index].hosts = registered.handle;
    assert(gs_pager::begin(gs_engine_runtime::pager,gs_engine_runtime::broker,db) == 0);
    assert(gs_pager::begin_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,db) == 0);
    assert(gs_pager::read(gs_engine_runtime::pager,gs_engine_runtime::broker,db,2,page) == 0);
    assert(gs_pager::write(gs_engine_runtime::pager,gs_engine_runtime::broker,db,2,page) == 0);
    var stale = first;
    assert(gs_engine_connection::close(first).status == 0 && first.object_id == 0);
    assert(gs_engine_runtime::pager.databases[db].closed && !gs_engine_runtime::pager.databases[db].active);
    assert(gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,registered.handle) < 0);
    assert(gs_connection_pool::connection_index(gs_engine_runtime::connections,gs_engine_runtime::broker,pooled) < 0);
    assert(gs_memory::connection_index(gs_engine_runtime::broker,owner) < 0);
    assert(gs_engine_connection::close(stale).status == gs_memory::MISUSE && stale.object_id != 0);
    assert(gs_engine_connection::close(second).status == 0 && second.object_id == 0);
    no_handle(gs_engine_connection::open_memory(gs_engine_connection::Options { operation: gs_operation::Options { work_units: 0 } }),gs_work::LIMIT);
    no_handle(gs_engine_connection::open_memory(gs_engine_connection::Options { limits: gs_memory::Limits { metadata: 512, total: 512 } }),gs_memory::LIMIT);
    for units in 1..64 {
        let interrupted = gs_engine_connection::open_memory(gs_engine_connection::Options { operation: gs_operation::Options { work_units: units as u64 } });
        if interrupted.status == 0 { var handle = interrupted.handle; assert(gs_engine_connection::close(handle).status == 0); }
        else { no_handle(interrupted,gs_work::LIMIT); }
        assert(gs_engine_runtime::runtime.count == 0 && gs_engine_runtime::broker.pending == 0);
    }
    var token: u64 = 0; var error = gs_native::Error {}; var generation: u64 = 0;
    assert(gs_native_budget::cancel_create(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    assert(gs_native::cancel_generation(token,generation,error) == 0); gs_native::cancel_request(token,generation);
    no_handle(gs_engine_connection::open_memory(gs_engine_connection::Options { operation: gs_operation::Options { cancel_token: token } }),gs_work::CANCELLED);
    assert(gs_native::cancel_reset(token,generation,error) == 0);
    var captured = gs_engine_connection::open_memory(gs_engine_connection::Options { operation: gs_operation::Options { cancel_token: token } }).handle;
    let captured_index = gs_engine_connection::context_index(captured); assert(captured_index >= 0);
    assert(gs_engine_runtime::connections.contexts[captured_index].polling.generation == generation);
    assert(gs_engine_runtime::connections.contexts[captured_index].io.cancel_token == token);
    assert(gs_native::cancel_reset(token,generation,error) == 0);
    assert(gs_polling::poll(gs_engine_runtime::connections.contexts[captured_index].polling) == gs_work::CANCELLED);
    assert(gs_engine_connection::close(captured).status == 0);
    assert(gs_native_budget::cancel_destroy(gs_engine_runtime::broker,gs_engine_runtime::tracker,token).status == 0);
    no_handle(gs_engine_connection::open_memory(gs_engine_connection::Options { operation: gs_operation::Options { deadline_ns: 1 } }),gs_work::CANCELLED);
    // Real account-owned operator admission forces a retry after pool release.
    // The public token must retain its account even with no Context remaining.
    var retry = gs_engine_connection::open_memory().handle;
    let retry_index = gs_engine_connection::context_index(retry); assert(retry_index >= 0);
    let retry_owner = gs_engine_connection::pool_handle(retry_index).owner;
    var operator = gs_memory::open_operator(gs_engine_runtime::broker,retry_owner,1024,0).handle; assert(operator.broker != 0);
    assert(gs_engine_connection::close(retry).status == gs_memory::BUSY && retry.object_id != 0);
    let retry_slot = gs_runtime::connection_index(gs_engine_runtime::runtime,retry); assert(retry_slot >= 0);
    assert(gs_engine_runtime::runtime.slots[retry_slot].context == -1 && gs_memory::same(gs_engine_runtime::runtime.slots[retry_slot].owner,retry_owner));
    assert(gs_memory::close_operator(gs_engine_runtime::broker,operator) == 0);
    assert(gs_engine_connection::close(retry).status == 0 && retry.object_id == 0);
    // Spill allowance is connection-wide, enforced before close effects, and
    // its retained receipt must survive logical slot reuse without growth.
    var limited = gs_engine_connection::open_memory(gs_engine_connection::Options { temp_bytes: 32 }).handle;
    let limited_index = gs_engine_connection::context_index(limited); assert(limited_index >= 0);
    let limited_db = gs_engine_runtime::connections.contexts[limited_index].database;
    assert(gs_temporary::reserve(gs_engine_runtime::connections.contexts[limited_index].quota,33) == gs_temporary::LIMIT);
    assert(gs_temporary::reserve(gs_engine_runtime::connections.contexts[limited_index].quota,32) == 0);
    assert(gs_engine_connection::close(limited).status == gs_memory::BUSY && gs_pager::valid(gs_engine_runtime::pager,limited_db));
    assert(gs_temporary::uncharge(gs_engine_runtime::connections.contexts[limited_index].quota,32) == 0);
    assert(gs_engine_connection::close(limited).status == 0 && limited.object_id == 0);
    // Retired storage is cleanup-only: ordinary rollback is deliberately
    // forbidden, but close must still dispose the real active overlay and its
    // transaction ledger. This does not attest native COMMIT_UNKNOWN durability.
    var retired = gs_engine_connection::open_memory().handle;
    let retired_index = gs_engine_connection::context_index(retired); assert(retired_index >= 0);
    let retired_owner = gs_engine_connection::pool_handle(retired_index).owner;
    let retired_db = gs_engine_runtime::connections.contexts[retired_index].database;
    let transaction = gs_transaction_pool::allocate(gs_engine_runtime::transactions,gs_engine_runtime::transaction_accounting,gs_engine_runtime::broker,retired_owner);
    assert(transaction.status == 0);
    gs_engine_runtime::connections.contexts[retired_index].transaction = transaction.handle;
    gs_engine_runtime::transactions.slots[transaction.handle.index].state.active = true;
    gs_engine_runtime::transactions.slots[transaction.handle.index].state.retired = true;
    assert(gs_pager::begin(gs_engine_runtime::pager,gs_engine_runtime::broker,retired_db) == 0);
    assert(gs_pager::begin_statement(gs_engine_runtime::pager,gs_engine_runtime::broker,retired_db) == 0);
    assert(gs_pager::read(gs_engine_runtime::pager,gs_engine_runtime::broker,retired_db,2,page) == 0);
    assert(gs_pager::write(gs_engine_runtime::pager,gs_engine_runtime::broker,retired_db,2,page) == 0);
    gs_engine_runtime::pager.databases[retired_db].retired = true;
    let state = gs_engine_connection::transaction_state(retired);
    assert(state.status == 0 && state.state == gs_engine_connection::STATE_RETIRED);
    gs_engine_runtime::connections.contexts[retired_index].retiring = true;
    assert(gs_engine_connection::close(retired).status == 0 && retired.object_id == 0);
    assert(gs_engine_runtime::pager.databases[retired_db].closed && !gs_engine_runtime::pager.databases[retired_db].active);
    assert(gs_transaction_pool::index(gs_engine_runtime::transactions,gs_engine_runtime::broker,transaction.handle) < 0);
    assert(gs_memory::connection_index(gs_engine_runtime::broker,retired_owner) < 0);
    var warm = gs_engine_connection::open_memory().handle; assert(gs_engine_connection::close(warm).status == 0);
    let retained = gs_engine_runtime::broker.retained;
    for cycle in 1000 {
        var opened = gs_engine_connection::open_memory().handle; assert(opened.object_id != 0);
        assert(gs_engine_connection::close(opened).status == 0 && opened.object_id == 0);
        assert(gs_engine_runtime::broker.retained == retained && gs_engine_runtime::broker.pending == 0);
    }
}
fn native_readonly(path: const u8[:]) {
    var error = gs_native::Error {}; var directory: u64 = 0;
    assert(gs_native_budget::open_directory(gs_engine_runtime::broker,gs_engine_runtime::tracker,path,directory).status == 0);
    var name: u8[41] = [0;41]; var length: i64 = 0; var file: u64 = 0;
    assert(gs_native_budget::create_temp(gs_engine_runtime::broker,gs_engine_runtime::tracker,directory,name,length,file).status == 0 && length == name.len);
    var identity = gs_format::Identity {}; assert(gs_native::random_bytes(identity.uuid,error) == 0);
    var page: u8[4096] = [0;4096]; assert(gs_format::encode_current_identity(page,identity) == 0);
    assert(gs_native::write_all(file,page,0).status == 0);
    let state = gs_format::State {}; assert(gs_format::encode_state(page,state) == 0);
    assert(gs_native::write_all(file,page,4096).status == 0);
    for &byte in page { byte = 0; }
    let header = gs_page::Header { type_id: gs_page::LEAF, page_id: 2, owner_id: 1, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 };
    assert(gs_page::encode_common_header(page,header) == 0 && gs_native::write_all(file,page,8192).status == 0);
    assert(gs_native::file_sync(file,error) == 0 && gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,file).status == 0);
    let options = gs_engine_connection::Options { readonly: true };
    let result = gs_engine_connection::open_at(path,name,options); assert(result.status == 0);
    var connection = result.handle; let index = gs_engine_connection::context_index(connection); assert(index >= 0);
    let db = gs_engine_runtime::connections.contexts[index].database;
    assert(gs_engine_runtime::connections.contexts[index].native.namespace_file != 0 && gs_engine_runtime::connections.contexts[index].session.initialized);
    assert(gs_engine_runtime::connections.contexts[index].cache.valid && gs_engine_runtime::connections.contexts[index].cache.count == 0);
    assert(gs_engine_runtime::connections.contexts[index].work.remaining < options.operation.work_units);
    assert(gs_engine_runtime::connections.contexts[index].io.calls_left < options.operation.io_calls);
    assert(gs_pager::read(gs_engine_runtime::pager,gs_engine_runtime::broker,db,0,page) == 0);
    let decoded = gs_format::decode_current_identity(page); assert(decoded.status == 0 && gs_catalog::equal(decoded.identity.uuid,identity.uuid));
    no_handle(gs_engine_connection::open_at(path,name,options),gs_memory::BUSY);
    var statement = gs_runtime::allocate_statement(gs_engine_runtime::runtime,gs_engine_runtime::runtime_accounting,gs_engine_runtime::broker,connection,1).handle;
    let inode = gs_engine_runtime::connections.contexts[index].native.file;
    assert(gs_engine_connection::close(connection).status == gs_memory::BUSY && gs_engine_runtime::connections.contexts[index].native.file == inode);
    assert(gs_runtime::release_statement(gs_engine_runtime::runtime,gs_engine_runtime::broker,statement) == 0);
    assert(gs_engine_connection::close(connection).status == 0 && connection.object_id == 0);
    let exhausted = gs_engine_connection::open_at(path,name,gs_engine_connection::Options { readonly: true, operation: gs_operation::Options { io_calls: 0 } });
    no_handle(exhausted,gs_memory::LIMIT);
    assert(exhausted.file.native.native_status == gs_native::EXHAUSTED && exhausted.file.recovery.native_status == gs_native::EXHAUSTED);
    var immutable = gs_engine_connection::open_at(path,name,gs_engine_connection::Options { readonly: true, immutable: true }).handle;
    let immutable_index = gs_engine_connection::context_index(immutable); assert(immutable_index >= 0);
    assert(gs_engine_runtime::connections.contexts[immutable_index].native.namespace_file == 0);
    assert(gs_engine_connection::close(immutable).status == 0);
    var capability = gs_native::Capabilities {}; assert(gs_native::capabilities(capability,error) == 0);
    if capability.qualified_durable == 0 { no_handle(gs_engine_connection::open_at(path,name),1002); }
    no_handle(gs_engine_connection::open_at(path,"../escape",options),gs_memory::MISUSE);
    var lock_name: u8[48] = [0;48]; lock_name[..41].move_from(name[..]); lock_name[41..].move_from(".gslock");
    assert(gs_native::unlink(directory,name,error) == 0 && gs_native::unlink(directory,lock_name,error) == 0);
    assert(gs_native::directory_sync(directory,error) == 0 && gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,directory).status == 0);
}
fn main() {
    assert(gs_engine_connection::open_memory().status == gs_memory::MISUSE);
    assert(gs_engine_runtime::initialize().status == 0);
    let arguments = args();
    if arguments.len == 1 { memory(); } else { assert(arguments.len == 2); native_readonly(arguments[1]); }
    assert(gs_engine_runtime::runtime.count == 0 && gs_engine_runtime::broker.pending == 0);
    assert(gs_engine_runtime::shutdown().status == 0 && gs_memory::runtime_live(gs_engine_runtime::broker) == 0);
    assert(gs_engine_connection::open_memory().status == gs_memory::MISUSE);
    print("guarded engine connection lifecycle, actual storage, budgets and cleanup passed");
}
