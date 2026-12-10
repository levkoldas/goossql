import .engine_runtime;
import .operation;
namespace gs_engine_connection;

// Public identity belongs to Runtime, storage identity to the generated pool.
// All mutable operation owners below live in the runtime's flat global pools.
struct Options {
    limits: gs_memory::Limits = gs_memory::Limits {},
    memory_bytes: u64 = gs_pager::MEMORY_DEFAULT, dirty_bytes: u64 = gs_pager::DIRTY_DEFAULT,
    clean_frames: i64 = 256, pin_capacity: i64 = 64,
    readonly: bool = false, immutable: bool = false,
    catalog_bytes: u64 = 33554432,
    temp_bytes: u64 = 1073741824, temp_descriptors: u64 = gs_temporary::DEFAULT_DESCRIPTORS,
    verify: gs_schema_verify::Config = gs_schema_verify::Config {},
    operation: gs_operation::Options = gs_operation::Options {},
    statement: gs_statement_options::Options = gs_statement_options::Options {}
}
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0,
    handle: gs_runtime::Handle = gs_runtime::Handle {},
    native_status: i32 = 0, error: gs_native::Error = gs_native::Error {},
    polling: gs_polling::Native = gs_polling::Native {},
    file: gs_connection_io::Result = gs_connection_io::Result {},
    cleanup_file: gs_connection_io::Result = gs_connection_io::Result {}
}
struct CatalogSize { status: i32 = 0, entries: i64 = 0, bytes: i64 = 0 }

const STATE_AUTOCOMMIT: u32 = 0;
const STATE_TRANSACTION: u32 = 1;
const STATE_COMMITTING: u32 = 2;
const STATE_CLEANUP_PENDING: u32 = 3;
const STATE_RETIRED: u32 = 4;
const STATE_ROLLBACK_ONLY: u32 = 5;
struct TransactionState { status: i32 = 0, state: u32 = STATE_AUTOCOMMIT }
fn check_access() -> i32 {
    if gs_engine_runtime::control.phase != gs_engine_runtime::READY || !gs_engine_runtime::guarded() { return gs_memory::MISUSE; }
    let guarded = gs_host_native::api_guard(); if guarded != 0 { return guarded; }
    let traced = gs_c_trace::guarded_status(); if traced != 0 { return traced; }
    if gs_engine_c_exports::state.context == 0 && gs_engine_c_exports::state.charged == 0 { return 0; }
    let reconciled = gs_engine_c_exports::reconcile(gs_engine_runtime::broker);
    return gs_host::sql_native(reconciled.status);
}
// Called from private C-ABI exports right after platform/public.c enter()
// already verified gs_host_api_guard().
fn check_access_guarded() -> i32 {
    if gs_engine_runtime::control.phase != gs_engine_runtime::READY || !gs_engine_runtime::guarded() { return gs_memory::MISUSE; }
    let traced = gs_c_trace::guarded_status(); if traced != 0 { return traced; }
    if gs_engine_c_exports::state.context == 0 && gs_engine_c_exports::state.charged == 0 { return 0; }
    let reconciled = gs_engine_c_exports::reconcile(gs_engine_runtime::broker);
    return gs_host::sql_native(reconciled.status);
}
fn same_public(a: gs_runtime::Handle, b: gs_runtime::Handle) -> bool {
    return a.runtime_id == b.runtime_id && a.object_id == b.object_id;
}
fn pool_handle(index: i64) -> gs_connection_pool::Handle {
    let slot .= gs_engine_runtime::connections.slots[index];
    return gs_connection_pool::Handle { gs_engine_runtime::connections.identity,index,slot.generation,slot.owner };
}
// A token may deliberately have no pool context while its account/token cleanup
// is pending. Ordinary usable connections require both independent generations.
fn context_index(handle: gs_runtime::Handle) -> i64 {
    if check_access() != 0 { return -1; }
    let token = gs_runtime::connection_index(gs_engine_runtime::runtime,handle); if token < 0 { return -1; }
    let slot .= gs_engine_runtime::runtime.slots[token]; let index = slot.context;
    if index < 0 || index >= gs_engine_runtime::connections.contexts.len { return -1; }
    let pooled = pool_handle(index);
    if pooled.generation != slot.pool_generation || !gs_memory::same(pooled.owner,slot.owner) ||
       gs_connection_pool::connection_index(gs_engine_runtime::connections,gs_engine_runtime::broker,pooled) != index ||
       !same_public(gs_engine_runtime::connections.contexts[index].public_handle,handle) { return -1; }
    return index;
}

fn transaction_state(handle: gs_runtime::Handle) -> TransactionState {
    let i = context_index(handle); if i < 0 { return TransactionState { status: gs_memory::MISUSE }; }
    let c .= gs_engine_runtime::connections.contexts[i];
    if c.retiring || c.native.recovery.retired {
        return TransactionState { state: STATE_RETIRED };
    }
    if c.database < 0 { return TransactionState { state: STATE_CLEANUP_PENDING }; }
    let database .= gs_engine_runtime::pager.databases[c.database];
    if database.retired { return TransactionState { state: STATE_RETIRED }; }
    if database.closed || database.cleanup_pending || c.native.recovery.cleanup_pending {
        return TransactionState { state: STATE_CLEANUP_PENDING };
    }
    if c.transaction.pool == 0 { return TransactionState {}; }
    let ti = gs_transaction_pool::index(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction);
    if ti < 0 { return TransactionState { status: gs_memory::MISUSE }; }
    let tx .= gs_engine_runtime::transactions.slots[ti].state;
    return TransactionState { state: if tx.retired { STATE_RETIRED } else if tx.committing { STATE_COMMITTING }
        else if tx.visibility_pending { STATE_CLEANUP_PENDING } else if tx.rollback_only { STATE_ROLLBACK_ONLY }
        else if tx.active { STATE_TRANSACTION } else { STATE_AUTOCOMMIT } };
}
fn get_limits(handle: gs_runtime::Handle, output: gs_memory::Limits&) -> i32 {
    let i = context_index(handle); if i < 0 { return gs_memory::MISUSE; }
    output = gs_engine_runtime::broker.accounts[pool_handle(i).owner.index].limits;
    return 0;
}
fn set_limits(handle: gs_runtime::Handle, limits: gs_memory::Limits) -> i32 {
    let i = context_index(handle); if i < 0 { return gs_memory::MISUSE; }
    return gs_memory::set_limits(gs_engine_runtime::broker,pool_handle(i).owner,limits);
}
fn begin(c: gs_connection_pool::Context&, operation: gs_operation::Options) -> i32 {
    return gs_operation::begin(c.work,c.polling,c.io,operation);
}
fn set_operation(c: gs_connection_pool::Context&) -> i32 {
    return gs_pager::set_operation(gs_engine_runtime::pager,c.database,c.work,c.polling,c.io);
}
fn copy_operation(c: gs_connection_pool::Context&) {
    if c.database < 0 { return; }
    let operation = gs_pager::operation(gs_engine_runtime::pager,c.database);
    c.work = operation.work; c.polling = operation.polling; c.io = operation.io;
}
fn diagnostics(c: const gs_connection_pool::Context&, status: i32) -> Result {
    var result = Result { status: status, polling: c.polling };
    if c.polling.native_status != 0 { result.native_status = c.polling.native_status; result.error = c.polling.error; }
    else if c.database >= 0 {
        result.native_status = gs_engine_runtime::pager.databases[c.database].native_status;
        result.error = gs_engine_runtime::pager.databases[c.database].native_error;
    }
    return result;
}
// Scan only the real catalog cells before admitting either cache plane. The
// object bound also terminates corrupt sibling cycles; no file-sized allocation.
fn catalog_size(db: i64, maximum: u64) -> CatalogSize {
    let opened = gs_catalog::tree(gs_engine_runtime::pager,gs_engine_runtime::broker,db);
    if opened.status != 0 { return CatalogSize { status: opened.status }; }
    let first = gs_btree::edge(gs_engine_runtime::pager,gs_engine_runtime::broker,opened.tree,false);
    var cursor = first.cursor; var status = first.status; var result = CatalogSize {};
    var cell: u8[1056] = [0;1056]; let header = gs_btree::probe_header(opened.tree);
    while status == 0 {
        if !gs_pager::spend(gs_engine_runtime::pager,db,1) { return CatalogSize { status: gs_engine_runtime::pager.databases[db].work.status }; }
        if result.entries == gs_catalog::MAX_OBJECTS { return CatalogSize { status: gs_catalog::LIMIT }; }
        let found = gs_btree::current(gs_engine_runtime::pager,gs_engine_runtime::broker,opened.tree,cursor,cell);
        if found.status != 0 { return CatalogSize { status: found.status }; }
        let decoded = gs_tree_page::decode_cell(cell[..found.length],header);
        if decoded.status != 0 { return CatalogSize { status: decoded.status }; }
        let bytes = decoded.logical_length as u64;
        if bytes > gs_catalog::MAX_RECORD_BYTES as u64 || result.bytes as u64 > maximum || bytes > maximum - result.bytes as u64 {
            return CatalogSize { status: gs_catalog::LIMIT };
        }
        result.entries += 1; result.bytes += bytes as i64;
        status = gs_btree::advance(gs_engine_runtime::pager,gs_engine_runtime::broker,opened.tree,cursor,false);
    }
    if status != gs_btree::NOT_FOUND { result.status = status; }
    return result;
}
fn open_catalog(index: i64, maximum: u64) -> i32 {
    let c .= gs_engine_runtime::connections.contexts[index];
    var status = set_operation(c); if status != 0 { return status; }
    let size = catalog_size(c.database,maximum); copy_operation(c);
    if size.status != 0 { return size.status; }
    status = gs_connection_pool::capacity_metered(gs_engine_runtime::connections,gs_engine_runtime::connection_accounting,
        gs_engine_runtime::broker,pool_handle(index),size.entries,size.bytes,c.work,c.polling,gs_polling::poll);
    if status != 0 { return status; }
    status = set_operation(c); if status != 0 { return status; }
    status = gs_catalog::open(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,c.session,c.cache,c.verify,gs_schema_verify::verify);
    copy_operation(c); return status;
}
fn busy(token: i64, index: i64) -> i32 {
    if gs_engine_runtime::runtime.slots[token].statements != 0 || gs_engine_runtime::runtime.slots[token].children != 0 { return gs_memory::BUSY; }
    if index < 0 { return 0; }
    let c .= gs_engine_runtime::connections.contexts[index];
    if c.native.statements != 0 || c.native.cursors != 0 || c.native.backup != 0 { return gs_memory::BUSY; }
    if c.quota.used != 0 || c.quota.descriptor_used != 0 { return gs_memory::BUSY; }
    if c.database >= 0 && gs_engine_runtime::pager.databases[c.database].native {
        let cache = gs_engine_runtime::pager.databases[c.database].cache;
        if gs_engine_runtime::pager.cache_index[cache].control.pin_count != 0 { return gs_memory::BUSY; }
    }
    if c.hosts.pool != 0 {
        let hosts = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
        if hosts < 0 { return gs_memory::MISUSE; }
        for entry in gs_engine_runtime::hosts.contexts[hosts].entries { if entry.object != 0 { return gs_memory::BUSY; } }
    }
    return 0;
}
// Destructive steps retain their authoritative handles until each succeeds.
// The runtime slot keeps account ownership after the pool slot is released.
fn finish(handle: gs_runtime::Handle&) -> Result {
    let token = gs_runtime::connection_index(gs_engine_runtime::runtime,handle);
    if token < 0 { return Result { status: gs_memory::MISUSE }; }
    let slot .= gs_engine_runtime::runtime.slots[token]; var result = Result {};
    if slot.context >= 0 {
        let index = context_index(handle); if index < 0 { return Result { status: gs_memory::MISUSE }; }
        let preflight = busy(token,index); if preflight != 0 { return Result { status: preflight }; }
        let c .= gs_engine_runtime::connections.contexts[index]; c.retiring = true;
        if c.alias_lease.active {
            let released = gs_host::release(gs_engine_runtime::broker,c.alias_lease);
            if released != 0 { return diagnostics(c,released); }
        }
        if c.database >= 0 && gs_pager::valid(gs_engine_runtime::pager,c.database) {
            let installed = set_operation(c); if installed != 0 { return diagnostics(c,installed); }
        }
        if c.database >= 0 && gs_pager::valid(gs_engine_runtime::pager,c.database) && gs_engine_runtime::pager.databases[c.database].active {
            let rollback = gs_pager::rollback(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database);
            copy_operation(c); if rollback != 0 { return diagnostics(c,rollback); }
        }
        if !c.memory && c.native.state != gs_connection_io::CLOSED {
            result.file = gs_connection_io::close(c.native,gs_engine_runtime::pager,gs_engine_runtime::broker,gs_engine_runtime::tracker,c.io);
            if c.native.database < 0 { c.database = -1; }
            if result.file.status != 0 { result.status = result.file.status; result.polling = c.polling; return result; }
        } else if c.database >= 0 {
            let closed = gs_pager::close(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database);
            copy_operation(c); if closed != 0 { return diagnostics(c,closed); } c.database = -1;
        }
        if c.transaction.pool != 0 {
            let closed = gs_transaction_pool::closed(gs_engine_runtime::transactions,gs_engine_runtime::broker,c.transaction);
            if closed != 0 { return diagnostics(c,closed); }
        }
        if c.hosts.pool != 0 {
            let hosts = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
            if hosts < 0 { return Result { status: gs_memory::MISUSE }; }
            if !gs_engine_runtime::hosts.contexts[hosts].closed {
                let closed = gs_host::close(gs_engine_runtime::hosts.contexts[hosts],gs_engine_runtime::broker,gs_host::Activity {});
                if closed != 0 { return diagnostics(c,closed); }
            }
            let released = gs_host_pool::release_registry(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
            if released != 0 { return diagnostics(c,released); }
        }
        if c.quota.identity != 0 || c.quota.metadata_live {
            let closed = gs_temporary::close_quota(gs_engine_runtime::broker,pool_handle(index).owner,c.quota);
            if closed != 0 { return diagnostics(c,closed); }
        }
        if c.temporary_pending != 0 {
            let closed = gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,c.temporary_pending);
            if closed.status != 0 { return Result { status: gs_host::status_of(closed,0), native_status: closed.native_status, error: closed.error }; }
        }
        if c.temporary_directory != 0 {
            let closed = gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,c.temporary_directory);
            if closed.status != 0 { return Result { status: gs_host::status_of(closed,0), native_status: closed.native_status, error: closed.error }; }
            c.statement_options.execution.temp_parent = 0;
        }
        result.polling = c.polling;
        var pooled = pool_handle(index);
        let released = gs_connection_pool::release(gs_engine_runtime::connections,gs_engine_runtime::broker,pooled);
        if released != 0 { result.status = released; return result; }
        slot.context = -1; slot.pool_generation = 0;
    } else {
        let preflight = busy(token,-1); if preflight != 0 { return Result { status: preflight }; }
    }
    if slot.owner.broker != 0 {
        let closed = gs_memory::close(gs_engine_runtime::broker,slot.owner);
        if closed != 0 { result.status = closed; return result; }
    }
    result.status = gs_runtime::release_connection(gs_engine_runtime::runtime,gs_engine_runtime::broker,handle);
    return result;
}
fn failed(handle: gs_runtime::Handle, primary: Result) -> Result {
    var remaining = handle; var result = primary;
    let cleaned = finish(remaining);
    if result.cleanup_status == 0 { result.cleanup_status = cleaned.status; }
    result.cleanup_file = cleaned.file;
    result.handle = remaining; return result;
}
// Allocate a token before acquiring any owner. Its slot is the cleanup ledger
// even if account admission or pool admission fails before Context exists.
fn allocate(options: Options) -> Result {
    let guarded = check_access(); if guarded != 0 { return Result { status: guarded }; }
    if options.catalog_bytes > gs_memory::MAX_LIMIT || options.operation.poll_interval < 1 || options.operation.poll_interval > 1024 ||
       options.temp_bytes > 9223372036854775807 || (options.immutable && !options.readonly) { return Result { status: gs_memory::MISUSE }; }
    let token = gs_runtime::allocate_connection(gs_engine_runtime::runtime,gs_engine_runtime::runtime_accounting,gs_engine_runtime::broker);
    if token.status != 0 { return Result { status: token.status }; }
    let slot = gs_runtime::connection_index(gs_engine_runtime::runtime,token.handle);
    let account = gs_memory::open(gs_engine_runtime::broker,options.limits);
    if account.status != 0 { return failed(token.handle,Result { status: account.status }); }
    gs_engine_runtime::runtime.slots[slot].owner = account.handle;
    let pooled = gs_connection_pool::allocate(gs_engine_runtime::connections,gs_engine_runtime::connection_accounting,gs_engine_runtime::broker,account.handle);
    if pooled.status != 0 { return failed(token.handle,Result { status: pooled.status }); }
    gs_engine_runtime::runtime.slots[slot].context = pooled.handle.index;
    gs_engine_runtime::runtime.slots[slot].pool_generation = pooled.handle.generation;
    let c .= gs_engine_runtime::connections.contexts[pooled.handle.index]; c.public_handle = token.handle; c.verify.config = options.verify;
    c.statement_options = options.statement;
    let status = begin(c,options.operation);
    if status != 0 { return failed(token.handle,diagnostics(c,status)); }
    let quota = gs_connection_pool::init_quota(gs_engine_runtime::connections,gs_engine_runtime::connection_accounting,
        gs_engine_runtime::broker,pooled.handle,token.handle.object_id,options.temp_bytes,options.temp_descriptors);
    if quota != 0 { return failed(token.handle,diagnostics(c,quota)); }
    return Result { handle: token.handle };
}
fn open_memory(options: Options = Options {}) -> Result {
    if options.readonly || options.immutable { return Result { status: gs_memory::MISUSE }; }
    let admitted = allocate(options); if admitted.status != 0 { return admitted; }
    let index = context_index(admitted.handle); let c .= gs_engine_runtime::connections.contexts[index];
    var identity = gs_format::Identity {}; var error = gs_native::Error {};
    let random = gs_native::random_bytes(identity.uuid,error);
    if random != 0 { return failed(admitted.handle,Result { status: gs_polling::IO, native_status: random, error: error }); }
    let contract = gs_format::production_contract();
    let opened = gs_pager::create_metered(gs_engine_runtime::pager,gs_engine_runtime::broker,pool_handle(index).owner,identity,contract,
        options.memory_bytes,options.dirty_bytes,c.work,c.polling,c.io);
    if opened.index >= 0 && opened.index < gs_engine_runtime::pager.databases.len && !gs_engine_runtime::pager.databases[opened.index].closed {
        c.database = opened.index;
    }
    if opened.status != 0 {
        var result = diagnostics(c,opened.status); result.cleanup_status = opened.cleanup_status;
        return failed(admitted.handle,result);
    }
    c.database = opened.index;
    let status = open_catalog(index,options.catalog_bytes);
    if status != 0 { return failed(admitted.handle,diagnostics(c,status)); }
    return Result { handle: admitted.handle, polling: c.polling };
}
fn native_open(index: i64, directory: const u8[:], name: const u8[:], options: Options) -> Result {
    let c .= gs_engine_runtime::connections.contexts[index]; c.memory = false;
    var count: i64 = 0;
    for other_index in gs_engine_runtime::connections.contexts.len {
        if !gs_work::spend(c.work,c.polling,1,gs_polling::poll) { return diagnostics(c,c.work.status); }
        if gs_connection_io::resources(gs_engine_runtime::connections.contexts[other_index].native) { count += 1; }
    }
    let bytes = gs_parser::array_storage_bytes(count,gs_connection_io::ALIAS_CHARGE);
    if bytes > gs_memory::MAX_LIMIT - 4096 { return diagnostics(c,gs_memory::LIMIT); }
    let admitted = gs_host::admit(gs_engine_runtime::broker,pool_handle(index).owner,gs_memory::METADATA,bytes + 4096,c.alias_lease);
    if admitted.status != 0 { return diagnostics(c,admitted.status); }
    var result = Result {};
    {
        var aliases: gs_connection_io::Alias[..] = [..count];
        for other_index in gs_engine_runtime::connections.contexts.len {
            if !gs_work::spend(c.work,c.polling,1,gs_polling::poll) { break; }
            let other .= gs_engine_runtime::connections.contexts[other_index];
            if gs_connection_io::resources(other.native) {
                aliases.push(gs_connection_io::Alias { directory: other.native.directory_identity, file: other.native.file_identity,
                    name: other.native.name[..other.native.name_length] });
            }
        }
        if c.work.status != 0 { result = diagnostics(c,c.work.status); }
        else {
            let settings = gs_connection_io::Options { readonly: options.readonly, immutable: options.immutable,
                clean_frames: options.clean_frames, pin_capacity: options.pin_capacity, dirty_limit: options.dirty_bytes,
                cache_identity: c.public_handle.object_id, key0: gs_engine_runtime::runtime.key0, key1: gs_engine_runtime::runtime.key1 };
            let opened = gs_connection_io::open_at(c.native,gs_engine_runtime::pager,gs_engine_runtime::broker,gs_engine_runtime::tracker,
                pool_handle(index).owner,gs_connection_pool::lease(gs_engine_runtime::connections,gs_engine_runtime::broker,pool_handle(index)),
                directory,name,aliases,settings,c.work,c.polling,c.io);
            c.database = c.native.database; result = Result { status: opened.status, file: opened, polling: c.polling };
        }
    }
    let released = gs_host::release(gs_engine_runtime::broker,c.alias_lease);
    if result.status == 0 { result.status = released; } else { result.cleanup_status = released; }
    return result;
}
fn open_admitted(handle: gs_runtime::Handle, directory: const u8[:], name: const u8[:], options: Options) -> Result {
    let index = context_index(handle); let c .= gs_engine_runtime::connections.contexts[index];
    let opened = native_open(index,directory,name,options);
    if opened.status != 0 { return failed(handle,opened); }
    // attach_native copied the already-consumed state into its persistent pager.
    // Do not install the public operation again before catalog preflight.
    copy_operation(c);
    let status = open_catalog(index,options.catalog_bytes);
    if status != 0 { return failed(handle,diagnostics(c,status)); }
    return Result { handle: handle, polling: c.polling, file: opened.file };
}
fn open_at(directory: const u8[:], name: const u8[:], options: Options = Options {}) -> Result {
    let admitted = allocate(options); if admitted.status != 0 { return admitted; }
    return open_admitted(admitted.handle,directory,name,options);
}
fn close(handle: gs_runtime::Handle&, operation: gs_operation::Options = gs_operation::Options {}) -> Result {
    let guarded = check_access(); if guarded != 0 { return Result { status: guarded }; }
    let token = gs_runtime::connection_index(gs_engine_runtime::runtime,handle);
    if token < 0 { return Result { status: gs_memory::MISUSE }; }
    let context = gs_engine_runtime::runtime.slots[token].context;
    let index = if context < 0 { -1 } else { context_index(handle) };
    if context >= 0 && index < 0 { return Result { status: gs_memory::MISUSE }; }
    let preflight = busy(token,index); if preflight != 0 { return Result { status: preflight }; }
    if index >= 0 {
        let c .= gs_engine_runtime::connections.contexts[index];
        let status = begin(c,operation); if status != 0 { return diagnostics(c,status); }
        if c.database >= 0 && gs_pager::valid(gs_engine_runtime::pager,c.database) {
            let installed = set_operation(c); if installed != 0 { return diagnostics(c,installed); }
        }
    }
    return finish(handle);
}

// Host authorization is explicit. No ambient directory, SQL filename or
// fallback is consulted. Prepared statements cannot borrow a replaced handle.
fn set_temporary_directory(handle: gs_runtime::Handle, path: const u8[:]) -> Result {
    let accessed = check_access(); if accessed != 0 { return Result { status: accessed }; }
    let token = gs_runtime::connection_index(gs_engine_runtime::runtime,handle);
    let index = context_index(handle); if token < 0 || index < 0 { return Result { status: gs_memory::MISUSE }; }
    let c .= gs_engine_runtime::connections.contexts[index];
    if c.retiring || !c.cache.valid || !gs_pager::valid(gs_engine_runtime::pager,c.database) { return Result { status: gs_memory::MISUSE }; }
    if gs_engine_runtime::runtime.slots[token].statements != 0 || c.native.cursors != 0 || c.native.backup != 0 ||
       c.quota.used != 0 || c.quota.descriptor_used != 0 { return Result { status: gs_memory::BUSY }; }
    let begun = begin(c,c.statement_options.operation); if begun != 0 { return diagnostics(c,begun); }
    if c.temporary_pending != 0 {
        let closed = gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,c.temporary_pending);
        if closed.status != 0 { return Result { status: gs_host::status_of(closed,0), native_status: closed.native_status, error: closed.error }; }
    }
    if path.len != 0 {
        if !gs_work::spend(c.work,c.polling,1,gs_polling::poll) { return diagnostics(c,c.work.status); }
        var error = gs_native::Error {}; let transferred, cancelled = gs_native::before_transfer(c.io,error);
        if transferred != 0 {
            return Result { status: if cancelled { gs_work::CANCELLED } else { gs_host::sql_native(transferred) },
                native_status: transferred, error: error, polling: c.polling };
        }
        let opened = gs_native_budget::open_directory(gs_engine_runtime::broker,gs_engine_runtime::tracker,path,c.temporary_pending);
        if opened.status != 0 { return Result { status: gs_host::status_of(opened,0), native_status: opened.native_status, error: opened.error }; }
    }
    if c.temporary_directory != 0 {
        let closed = gs_native_budget::close(gs_engine_runtime::broker,gs_engine_runtime::tracker,c.temporary_directory);
        if closed.status != 0 { return Result { status: gs_host::status_of(closed,0), native_status: closed.native_status, error: closed.error }; }
    }
    c.temporary_directory = c.temporary_pending; c.temporary_pending = 0;
    c.statement_options.execution.temp_parent = c.temporary_directory; return Result {};
}

fn operation_info(result: Result, phase: u32) -> gs_error::Info {
    var out = gs_error::Info { status: result.status, phase: phase, cleanup_status: result.cleanup_status,
        native_status: result.native_status, platform_code: result.error.platform_code, native_cleanup_code: result.error.cleanup_platform_code };
    if out.native_status == 0 && result.polling.native_status != 0 {
        out.native_status = result.polling.native_status; out.platform_code = result.polling.error.platform_code;
    }
    if out.native_status == 0 {
        out.native_status = result.file.native.native_status; out.platform_code = result.file.native.error.platform_code;
        out.native_cleanup_code = result.file.native.error.cleanup_platform_code;
    }
    if result.file.recovery.status != 0 || result.file.recovery.effect != gs_recovery::UNCHANGED {
        out.effect = result.file.recovery.effect;
        if out.native_status == 0 { out.native_status = result.file.recovery.native_status; out.platform_code = result.file.recovery.error.platform_code; }
    }
    if out.cleanup_status == 0 { out.cleanup_status = result.file.cleanup_status; }
    out.secondary_native_status = result.cleanup_file.native.native_status;
    out.secondary_platform_code = result.cleanup_file.native.error.platform_code;
    return out;
}

fn authorize_temporary_directory(handle: gs_runtime::Handle, path: const u8[:]) -> i32 {
    let result = set_temporary_directory(handle,path);
    if !gs_engine_runtime::usable() { return result.status; }
    let remembered = gs_runtime::remember(gs_engine_runtime::runtime,handle,gs_runtime::CONNECTION,
        operation_info(result,gs_error::OPEN));
    return if result.status != 0 { result.status } else { remembered };
}

fn memory_stats(handle: gs_runtime::Handle, live: u64[:], retained: u64[:], pending: u64[:], grants: u64[:],
    runtime_retained: u64&, runtime_peak: u64&, runtime_limit: u64&) -> i32 {
    if live.len != gs_memory::CATEGORY_COUNT || retained.len != gs_memory::CATEGORY_COUNT || pending.len != gs_memory::CATEGORY_COUNT || grants.len != gs_memory::CATEGORY_COUNT { return gs_memory::MISUSE; }
    let i = context_index(handle); if i < 0 { return gs_memory::MISUSE; }
    let owner = pool_handle(i).owner;
    let a .= gs_engine_runtime::broker.accounts[owner.index];
    for category in gs_memory::CATEGORY_COUNT {
        live[category] = a.counters[category].live;
        retained[category] = a.counters[category].retained;
        pending[category] = a.counters[category].pending;
        grants[category] = a.counters[category].grants;
    }
    runtime_retained = gs_engine_runtime::broker.retained;
    runtime_peak = gs_engine_runtime::broker.peak;
    runtime_limit = gs_engine_runtime::broker.runtime_limit; return 0;
}
