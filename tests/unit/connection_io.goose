import os;
import goossql from "../../src";
import goossql.connection_io;

fn exercise(store: gs_pager::Store&, broker: gs_memory::Broker&, tracker: gs_native_budget::Tracker&,
    owner: gs_memory::Handle, lease: gs_host::Lease, path: const u8[:], name: const u8[:]) {
    var connection = gs_connection_io::Context {}; var meter = gs_work::unlimited();
    var polling = gs_polling::Native {}; var io = gs_native::IOBudget {};
    let none: gs_connection_io::Alias[0] = [];
    let options = gs_connection_io::Options { readonly: true, clean_frames: 2, pin_capacity: 2, cache_identity: 9803 };
    let opened = gs_connection_io::open_at(connection,store,broker,tracker,owner,lease,path,name,none,options,meter,polling,io);
    assert(opened.status == 0 && connection.state == gs_connection_io::OPEN && connection.database >= 0);
    assert(connection.recovery.locks_held && connection.namespace_file != 0 && connection.file_identity.link_count == 1);
    let original = connection.file_identity;
    var page: u8[4096] = [0;4096];
    assert(gs_pager::read(store,broker,connection.database,2,page) == 0 && gs_page::read_u64(page,8) == 2);
    connection.statements = 1; assert(gs_connection_io::close(connection,store,broker,tracker,io).status == gs_memory::BUSY);
    connection.statements = 0; connection.backup = 1;
    assert(gs_connection_io::close(connection,store,broker,tracker,io).status == gs_memory::BUSY); connection.backup = 0;
    let aliases = [gs_connection_io::Alias { directory: connection.directory_identity, file: original, name: connection.name[..connection.name_length] }];
    {
        var second = gs_connection_io::Context {}; var other_meter = gs_work::unlimited();
        let rejected = gs_connection_io::open_at(second,store,broker,tracker,owner,lease,path,name,aliases,options,other_meter,polling,io);
        assert(rejected.status == gs_memory::BUSY && rejected.cleanup_status == 0 && !gs_connection_io::resources(second));
    }
    assert(gs_pager::read(store,broker,connection.database,2,page) == 0);
    assert(gs_connection_io::close(connection,store,broker,tracker,io).status == 0 && !gs_connection_io::resources(connection));
    assert(gs_connection_io::close(connection,store,broker,tracker,io).status == gs_memory::MISUSE);
    meter = gs_work::unlimited(); let reopened_options = gs_connection_io::Options { readonly: true, clean_frames: 2, pin_capacity: 2, cache_identity: 9804 };
    assert(gs_connection_io::open_at(connection,store,broker,tracker,owner,lease,path,name,none,reopened_options,meter,polling,io).status == 0);
    assert(gs_connection_io::same_file(connection.file_identity,original));
    assert(gs_connection_io::close(connection,store,broker,tracker,io).status == 0);
    meter = gs_work::Meter { remaining: 0 };
    assert(gs_connection_io::open_at(connection,store,broker,tracker,owner,lease,path,name,none,reopened_options,meter,polling,io).status == gs_work::LIMIT);
    assert(!gs_connection_io::resources(connection));
    var capability = gs_native::Capabilities {}; var error = gs_native::Error {};
    assert(gs_native::capabilities(capability,error) == 0);
    if capability.qualified_durable == 0 {
        meter = gs_work::unlimited(); let writable = gs_connection_io::Options { cache_identity: 9805 };
        assert(gs_connection_io::open_at(connection,store,broker,tracker,owner,lease,path,name,none,writable,meter,polling,io).status == 1002);
        assert(!gs_connection_io::resources(connection));
    }
}
fn main() {
    let arguments = args(); assert(arguments.len == 2);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9801,0) == 0);
    let native_owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    let owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var error = gs_native::Error {}; assert(gs_native::init(error) == 0);
    var tracker = gs_native_budget::Tracker {}; assert(gs_native_budget::attach(broker,tracker,native_owner).status == 0);
    var directory: u64 = 0; assert(gs_native_budget::open_directory(broker,tracker,arguments[1],directory).status == 0);
    var name: u8[41] = [0;41]; var length: i64 = 0; var file: u64 = 0;
    assert(gs_native_budget::create_temp(broker,tracker,directory,name,length,file).status == 0 && length == name.len);
    var page: u8[4096] = [0;4096];
    let identity = gs_format::Identity { uuid: [97;16] }; assert(gs_format::encode_current_identity(page,identity) == 0);
    assert(gs_native::write_all(file,page,0).status == 0);
    let state = gs_format::State {}; assert(gs_format::encode_state(page,state) == 0);
    assert(gs_native::write_all(file,page,4096).status == 0);
    for &byte in page { byte = 0; }
    let header = gs_page::Header { type_id: gs_page::LEAF, page_id: 2, owner_id: 1, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 };
    assert(gs_page::encode_common_header(page,header) == 0); assert(gs_native::write_all(file,page,8192).status == 0);
    assert(gs_native::file_sync(file,error) == 0 && gs_native_budget::close(broker,tracker,file).status == 0);
    var lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,2 * gs_connection_io::CHARGE,lease).status == 0);
    var receipts = gs_pager::Receipts {};
    {
        var store = gs_pager::Store {};
        exercise(store,broker,tracker,owner,lease,arguments[1],name);
        assert(gs_pager::retire(store,broker,receipts) == 0);
    }
    assert(gs_pager::finish_after_scope(receipts,broker) == 0 && gs_host::release(broker,lease) == 0);
    // Explicit fixture teardown, not normal connection close: production lock
    // inodes persist. The test owns its random database and namespace artifacts.
    var lock_name: u8[48] = [0;48]; lock_name[..41].move_from(name[..]); lock_name[41..].move_from(".gslock");
    assert(gs_native::unlink(directory,name,error) == 0 && gs_native::unlink(directory,lock_name,error) == 0);
    assert(gs_native::directory_sync(directory,error) == 0 && gs_native_budget::close(broker,tracker,directory).status == 0);
    assert(gs_native_budget::shutdown(broker,tracker).status == 0);
    assert(gs_memory::close(broker,owner) == 0 && gs_memory::close(broker,native_owner) == 0);
    print("native connection namespace/inode locks, aliases, close guards, reopen and bounded cleanup passed");
}
