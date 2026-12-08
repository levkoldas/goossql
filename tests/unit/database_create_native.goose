import os;
import goossql from "../../src";
import goossql.database_create;

fn main() {
    let arguments = args(); assert(arguments.len == 2);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,8721,0) == 0);
    let native_owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    let owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var error = gs_native::Error {}; assert(gs_native::init(error) == 0);
    var tracker = gs_native_budget::Tracker {}; assert(gs_native_budget::attach(broker,tracker,native_owner).status == 0);
    var directory: u64 = 0;
    assert(gs_native_budget::open_directory(broker,tracker,arguments[1],directory).status == 0);
    var capabilities = gs_native::Capabilities {}; assert(gs_native::capabilities(capabilities,error) == 0);
    var lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,gs_database_create::CHARGE,lease).status == 0);
    {
        var c = gs_database_create::Context {}; var page: u8[4096] = [91;4096];
        var work = gs_work::Meter { remaining: 1000000 }; var io = gs_native::IOBudget { calls_left: 1000 };
        var adapter = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: io };
        var before = gs_native::MemoryStats {}; assert(gs_native::memory_stats(before,error) == 0);
        let result = gs_database_create::create(adapter,c,broker,lease,directory,"dest",page,work);
        if capabilities.qualified_durable == 0 {
            assert(result.status == 1002 && result.native_status == gs_native::UNSUPPORTED && result.effect == gs_backup::UNCHANGED);
            assert(!c.active && !gs_database_create::resources(c) && !result.cleanup_pending && adapter.pending_handle == 0);
            assert(work.remaining == 1000000 && io.calls_left == 1000 && page[0] == 91 && page[4095] == 91);
            var after = gs_native::MemoryStats {}; assert(gs_native::memory_stats(after,error) == 0);
            assert(after.live_resources == before.live_resources && after.retained_bytes == before.retained_bytes);
            let absent = gs_native_budget::open_existing(broker,tracker,directory,"dest",false,c.probe);
            assert(absent.native_status == gs_native::NOT_FOUND && c.probe == 0);
            let lock_absent = gs_native_budget::open_existing(broker,tracker,directory,"dest.gslock",false,c.probe);
            assert(lock_absent.native_status == gs_native::NOT_FOUND && c.probe == 0);
        } else {
            assert(result.status == 0 && !c.active && !gs_database_create::resources(c) && !result.cleanup_pending && adapter.pending_handle == 0);
            let duplicate = gs_database_create::create(adapter,c,broker,lease,directory,"dest",page,work);
            assert(duplicate.status == 1012 && duplicate.native_status == gs_native::EXISTS && !c.active && !gs_database_create::resources(c));
            assert(adapter.unlink(directory,"dest",error) == 0 && adapter.unlink(directory,"dest.gslock",error) == 0);
            assert(adapter.sync_directory(directory,error) == 0);
            var after = gs_native::MemoryStats {}; assert(gs_native::memory_stats(after,error) == 0);
            assert(after.live_resources == before.live_resources);
        }
    }
    assert(gs_host::release(broker,lease) == 0);
    assert(gs_native_budget::close(broker,tracker,directory).status == 0);
    assert(gs_native_budget::shutdown(broker,tracker).status == 0);
    assert(gs_memory::close(broker,owner) == 0 && gs_memory::close(broker,native_owner) == 0);
    print("native durable creation verified against adapter qualification");
}
