import .pager;
namespace gs_connection_io;

// PDF §§8,19: namespace-before-inode lifetime locks, never lock upgrades.
// Lock state precedent: https://sqlite.org/lockingv3.html . Alias lookup is
// O(active connections); pathname copying is O(name bytes), bounded scratch is
// one page. This is the file boundary; the SQL owner loads its catalog after open.
const CHARGE: u64 = 8192;
const CLOSED: u8 = 0;
const OPENING: u8 = 1;
const OPEN: u8 = 2;
const RETIRED: u8 = 3;
struct Options {
    readonly: bool = false, immutable: bool = false,
    clean_frames: i64 = 4096, pin_capacity: i64 = 64,
    dirty_limit: u64 = 67108864, cache_identity: u64 = 0,
    key0: u64 = 0, key1: u64 = 0
}
struct Context {
    state: u8 = CLOSED, thread: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {},
    directory: u64 = 0, namespace_file: u64 = 0, file: u64 = 0, pending_handle: u64 = 0, database: i64 = -1,
    readonly: bool = false, immutable: bool = false,
    statements: u64 = 0, cursors: u64 = 0, backup: u64 = 0,
    directory_identity: gs_native::FileInfo = gs_native::FileInfo {},
    file_identity: gs_native::FileInfo = gs_native::FileInfo {},
    name_length: i64 = 0,
    name: u8[1024] = [0;1024], namespace_name: u8[1031] = [0;1031], journal_name: u8[1034] = [0;1034],
    recovery: gs_recovery::Context = gs_recovery::Context { directory: 0, file: 0, journal_name: "",
        uuid: [0;16], original_sequence: 0, original_bytes: 0, contract: gs_format::Contract { digest: [0;16] } }
}
// Two 40-byte FileInfo records plus a conservatively padded borrowed-slice
// descriptor. bytes_of deliberately rejects Alias because that slice is an
// address; admission uses the same explicit padded-unit rule as row Values.
const ALIAS_CHARGE: u64 = 144;
struct Alias {
    directory: gs_native::FileInfo = gs_native::FileInfo {}, file: gs_native::FileInfo = gs_native::FileInfo {},
    name: const u8[:] = ""
}
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, cleanup_pending: bool = false,
    native: gs_native_budget::Result = gs_native_budget::Result {},
    cleanup_native: gs_native_budget::Result = gs_native_budget::Result {},
    recovery: gs_recovery::Result = gs_recovery::Result {},
    cleanup_recovery: gs_recovery::Result = gs_recovery::Result {}
}
fn same_file(a: gs_native::FileInfo, b: gs_native::FileInfo) -> bool {
    return a.volume == b.volume && a.file_high == b.file_high && a.file_low == b.file_low;
}
fn guarded(c: const Context&) -> bool { return c.thread != 0 && c.thread == gs_native::thread_identity(); }
fn native_result(value: gs_native_budget::Result) -> Result {
    return Result { status: gs_host::status_of(value,0), native: value };
}
fn primitive(status: i32, error: gs_native::Error) -> Result {
    return native_result(gs_native_budget::Result { status: status, native_status: status, error: error });
}
fn recovery_result(status: i32, recovery: gs_recovery::Result, accounting: gs_native_budget::Result) -> Result {
    var result = Result { status: status, native: accounting, recovery: recovery };
    if accounting.status == 0 && accounting.secondary_status == 0 {
        result.native = gs_native_budget::native_result(recovery.native_status,recovery.error);
    }
    if recovery.secondary_status != 0 {
        result.cleanup_native = gs_native_budget::native_result(recovery.secondary_status,recovery.secondary_error);
        result.cleanup_status = gs_host::status_of(result.cleanup_native,0);
    }
    return result;
}
fn resources(c: const Context&) -> bool {
    return c.directory != 0 || c.namespace_file != 0 || c.file != 0 || c.pending_handle != 0 || c.database >= 0 || c.recovery.pending_handle != 0;
}
// Native close's handle mutation is authoritative, including an accounting
// reconciliation failure. Never discard a nonzero handle or remove .gslock.
fn close(c: Context&, store: gs_pager::Store&, broker: gs_memory::Broker&, tracker: gs_native_budget::Tracker&,
    io: gs_native::IOBudget&) -> Result {
    if !guarded(c) || c.state == CLOSED { return Result { status: gs_memory::MISUSE }; }
    if c.statements != 0 || c.cursors != 0 || c.backup != 0 { return Result { status: gs_memory::BUSY }; }
    var adapter = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: io };
    if c.recovery.cleanup_owned {
        let cleaned = gs_recovery::retry_cleanup(adapter,c.recovery);
        if cleaned.status != 0 {
            var result = recovery_result(cleaned.status,cleaned,adapter.accounting_failure);
            result.cleanup_pending = resources(c); return result;
        }
    }
    if c.pending_handle != 0 {
        var closed = native_result(gs_native_budget::close(broker,tracker,c.pending_handle));
        if closed.status != 0 { closed.cleanup_pending = resources(c); return closed; }
    }
    if c.recovery.pending_handle != 0 {
        var closed = native_result(gs_native_budget::close(broker,tracker,c.recovery.pending_handle));
        if closed.status != 0 { closed.cleanup_pending = resources(c); return closed; }
    }
    if c.database >= 0 {
        let closed = gs_pager::close(store,broker,c.database);
        if closed != 0 { return Result { status: closed, cleanup_pending: true }; }
        c.database = -1;
    }
    if c.file != 0 {
        var closed = native_result(gs_native_budget::close(broker,tracker,c.file));
        c.recovery.file = c.file;
        if closed.status != 0 { closed.cleanup_pending = resources(c); return closed; }
    }
    if c.namespace_file != 0 {
        var closed = native_result(gs_native_budget::close(broker,tracker,c.namespace_file));
        if closed.status != 0 { closed.cleanup_pending = resources(c); return closed; }
    }
    if c.directory != 0 {
        var closed = native_result(gs_native_budget::close(broker,tracker,c.directory));
        c.recovery.directory = c.directory;
        if closed.status != 0 { closed.cleanup_pending = resources(c); return closed; }
    }
    c.state = CLOSED; return Result {};
}
fn failed(c: Context&, store: gs_pager::Store&, broker: gs_memory::Broker&, tracker: gs_native_budget::Tracker&,
    io: gs_native::IOBudget&, primary: Result) -> Result {
    var result = primary; c.state = RETIRED;
    let cleanup = close(c,store,broker,tracker,io);
    if result.cleanup_status == 0 { result.cleanup_status = cleanup.status; }
    result.cleanup_native = cleanup.native; result.cleanup_recovery = cleanup.recovery;
    result.cleanup_pending = resources(c); return result;
}
// The caller must admit CHARGE before constructing Context and retain that
// lease until its physical owner dies. aliases contains every other live native
// connection, including retired connections that still own file handles.
// directory_path/name are host inputs, never SQL. The namespace handle stays
// open across recovery, catalog loading, queries, transactions and publication.
fn open_at(c: Context&, store: gs_pager::Store&, broker: gs_memory::Broker&, tracker: gs_native_budget::Tracker&,
    owner: gs_memory::Handle, lease: gs_host::Lease, directory_path: const u8[:], name: const u8[:], aliases: const Alias[:],
    options: Options, meter: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> Result {
    if c.state != CLOSED || resources(c) || !gs_host::lease_valid(broker,lease,CHARGE) ||
       lease.category != gs_memory::METADATA || !gs_memory::same(lease.owner,owner) || name.len < 1 || name.len > c.name.len ||
       (name.len == 1 && name[0] == '.') || (name.len == 2 && name[0] == '.' && name[1] == '.') ||
       (options.immutable && !options.readonly) || options.cache_identity == 0 { return Result { status: gs_memory::MISUSE }; }
    for byte in name { if byte == 0 || byte == '/' || byte == '\\' { return Result { status: gs_memory::MISUSE }; } }
    c.thread = gs_native::thread_identity(); c.owner = owner; c.state = OPENING;
    if !gs_work::poll(meter,polling,gs_polling::poll) { return failed(c,store,broker,tracker,io,Result { status: meter.status }); }
    if !options.readonly {
        var capability = gs_native::Capabilities {}; var error = gs_native::Error {};
        let status = gs_native::capabilities(capability,error);
        if status != 0 { return failed(c,store,broker,tracker,io,primitive(status,error)); }
        if capability.qualified_durable != 1 { return failed(c,store,broker,tracker,io,Result { status: 1002 }); }
    }
    c.name[..name.len].move_from(name); c.name_length = name.len;
    c.namespace_name[..name.len].move_from(name); c.namespace_name[name.len..name.len + 7].move_from(".gslock");
    c.journal_name[..name.len].move_from(name); c.journal_name[name.len..name.len + 10].move_from(".gsjournal");
    c.readonly = options.readonly; c.immutable = options.immutable;
    let opened_directory = gs_native_budget::open_directory(broker,tracker,directory_path,c.directory);
    if opened_directory.status != 0 { return failed(c,store,broker,tracker,io,native_result(opened_directory)); }
    var error = gs_native::Error {};
    if !options.readonly {
        var dir_qualified: u32 = 0;
        let dir_status = gs_native::directory_durable_qualified(c.directory,dir_qualified,error);
        if dir_status != 0 { return failed(c,store,broker,tracker,io,primitive(dir_status,error)); }
        if dir_qualified != 1 { return failed(c,store,broker,tracker,io,Result { status: 1002 }); }
    }
    var status = gs_native::file_identity(c.directory,c.directory_identity,error);
    if status != 0 { return failed(c,store,broker,tracker,io,primitive(status,error)); }
    for alias in aliases {
        if !gs_work::spend(meter,polling,1,gs_polling::poll) { return failed(c,store,broker,tracker,io,Result { status: meter.status }); }
        if same_file(alias.directory,c.directory_identity) && alias.name.len == name.len && gs_bytes::matches_metered(alias.name,0,name,meter,polling,gs_polling::poll) {
            return failed(c,store,broker,tracker,io,Result { status: gs_memory::BUSY });
        }
        if meter.status != 0 { return failed(c,store,broker,tracker,io,Result { status: meter.status }); }
    }
    if !options.immutable {
        let lock_name = c.namespace_name[..name.len + 7];
        var opened_lock = gs_native_budget::open_existing(broker,tracker,c.directory,lock_name,!options.readonly,c.namespace_file);
        if opened_lock.native_status == gs_native::NOT_FOUND && opened_lock.secondary_status == 0 && c.namespace_file == 0 {
            opened_lock = gs_native_budget::create_exclusive(broker,tracker,c.directory,lock_name,c.namespace_file);
            if opened_lock.native_status == gs_native::EXISTS && opened_lock.secondary_status == 0 && c.namespace_file == 0 {
                opened_lock = gs_native_budget::open_existing(broker,tracker,c.directory,lock_name,!options.readonly,c.namespace_file);
            } else if opened_lock.status == 0 {
                var adapter = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: io };
                status = adapter.sync_file(c.namespace_file,error);
                if status == 0 { status = adapter.sync_directory(c.directory,error); }
                if status != 0 { return failed(c,store,broker,tracker,io,primitive(status,error)); }
            }
        }
        if opened_lock.status != 0 { return failed(c,store,broker,tracker,io,native_result(opened_lock)); }
        status = if options.readonly { gs_native::lock_shared(c.namespace_file,error) } else { gs_native::lock_exclusive(c.namespace_file,error) };
        if status != 0 { return failed(c,store,broker,tracker,io,primitive(status,error)); }
    }
    let opened_file = gs_native_budget::open_existing(broker,tracker,c.directory,name,!options.readonly,c.file);
    if opened_file.status != 0 { return failed(c,store,broker,tracker,io,native_result(opened_file)); }
    status = gs_native::file_identity(c.file,c.file_identity,error);
    if status != 0 { return failed(c,store,broker,tracker,io,primitive(status,error)); }
    if c.file_identity.link_count != 1 { return failed(c,store,broker,tracker,io,Result { status: gs_memory::BUSY }); }
    for alias in aliases {
        if !gs_work::spend(meter,polling,1,gs_polling::poll) { return failed(c,store,broker,tracker,io,Result { status: meter.status }); }
        if same_file(alias.file,c.file_identity) { return failed(c,store,broker,tracker,io,Result { status: gs_memory::BUSY }); }
    }
    status = if options.readonly { gs_native::lock_shared(c.file,error) } else { gs_native::lock_exclusive(c.file,error) };
    if status != 0 { return failed(c,store,broker,tracker,io,primitive(status,error)); }
    var page: u8[4096] = [0;4096]; var adapter = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: io };
    let read = gs_recovery::read_exact(adapter,c.file,page,0,gs_recovery::VALIDATION);
    if read.status != 0 { return failed(c,store,broker,tracker,io,recovery_result(read.status,read,adapter.accounting_failure)); }
    let identity = gs_format::decode_current_identity(page);
    if identity.status != 0 { return failed(c,store,broker,tracker,io,Result { status: identity.status }); }
    c.recovery = gs_recovery::Context { directory: c.directory, file: c.file, journal_name: c.journal_name[..name.len + 10],
        uuid: identity.identity.uuid, original_sequence: 0, original_bytes: c.file_identity.size, contract: gs_format::production_contract(),
        explicit_transaction: false, locks_held: true };
    let attached = gs_pager::attach_native(store,broker,owner,adapter,c.recovery,options.readonly,options.clean_frames,options.pin_capacity,
        options.dirty_limit,options.cache_identity,options.key0,options.key1,meter,polling,io);
    // A constructor can succeed natively and then fail reconciliation before
    // recovery accepts its handle. Move that ownership out of the local adapter.
    if adapter.pending_handle != 0 && adapter.pending_handle != c.recovery.pending_handle { c.pending_handle = adapter.pending_handle; }
    adapter.pending_handle = 0;
    if attached.index >= 0 && !store.databases[attached.index].closed { c.database = attached.index; }
    if attached.status != 0 {
        var result = recovery_result(attached.status,attached.recovery,adapter.accounting_failure);
        if result.cleanup_status == 0 { result.cleanup_status = attached.cleanup_status; }
        return failed(c,store,broker,tracker,io,result);
    }
    c.database = attached.index; c.file_identity.size = c.recovery.original_bytes; c.state = OPEN;
    return recovery_result(0,attached.recovery,adapter.accounting_failure);
}
