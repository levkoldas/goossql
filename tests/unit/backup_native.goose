import os;
import goossql from "../../src";
import testfs from "../../validation/model";
import goossql.backup;
import backup_fixture from "../fixtures";
import backup_fixture.backup_fixture;

struct Verification { calls: u64 = 0 }
fn verify(adapter: gs_budget_io::Adapter&, file: u64, manifest: const gs_backup::Manifest&, work: gs_work::Meter&, context: Verification&) -> i32 {
    context.calls += 1; var page: u8[4096] = [0;4096]; var pure = gs_work::Pure {};
    if !gs_work::spend(work,pure,1,gs_work::uninterrupted) { return work.status; }
    let first = gs_backup::exact_read(adapter,file,page,4096,gs_backup::VALIDATION); if first.status != 0 { return first.status; }
    let state = gs_format::decode_state(page,manifest.file_bytes);
    if state.status != 0 || state.state.page_count != 3 || state.state.catalog_root != 2 || state.state.free_head != gs_page::NULL_PAGE { return 1013; }
    let second = gs_backup::exact_read(adapter,file,page,8192,gs_backup::VALIDATION); if second.status != 0 { return second.status; }
    let root = gs_tree_page::validate_page(page,2,manifest.source_sequence,gs_page::TREE_CATALOG,1);
    if root.status != 0 || root.header.type_id != gs_page::LEAF || root.header.item_count != 0 ||
        root.header.auxiliary_zero != gs_page::NULL_PAGE || root.header.auxiliary_one != gs_page::NULL_PAGE { return 1013; }
    return adapter.poll();
}
fn main() {
    let arguments = args(); assert(arguments.len == 2);
    var error = gs_native::Error {}; assert(gs_native::init(error) == 0);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9811,0) == 0);
    var registry_owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var tracker = gs_native_budget::Tracker {}; assert(gs_native_budget::attach(broker,tracker,registry_owner).status == 0);
    var directory: u64 = 0; assert(gs_native_budget::open_directory(broker,tracker,arguments[1],directory).status == 0);
    var io = gs_native::IOBudget {}; var accounting = gs_backup::Accounting {};
    {
        var pool = gs_backup::Pool {}; assert(gs_backup::init(pool,accounting,broker,owner,9812) == 0);
        var adapter = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: io };
        var opened = adapter.create(directory,"source"); assert(opened.status == 0); var source_file = opened.handle;
        var bytes: u8[12288] = [0;12288]; gs_backup_fixture::initial(bytes,33);
        assert(adapter.write(source_file,bytes,0).bytes == 12288 && adapter.sync_file(source_file,error) == 0);
        var lock_file = adapter.create(directory,"source.gslock").handle; assert(lock_file != 0 && adapter.lock(lock_file,error) == 0);
        assert(adapter.lock(source_file,error) == 0);
        var source = gs_backup::Source { connection_id: 1, directory: directory, file: source_file, name: "source",
            uuid: [33;16], sequence: 0, bytes: 12288, contract: gs_format::production_contract(), locks_held: true };
        let destination = gs_backup::Destination { directory: directory, name: "backup" }; var context = Verification {};
        var capabilities = gs_native::Capabilities {}; assert(gs_native::capabilities(capabilities,error) == 0);
        let result = gs_backup::blocking(pool,accounting,broker,owner,adapter,source,destination,context,1,verify);
        if capabilities.qualified_durable == 0 {
            assert(result.status == 1002 && result.native_status == gs_native::UNSUPPORTED && result.effect == gs_backup::UNCHANGED);
            assert(source.active_job == 0 && context.calls == 0 && pool.jobs.len == 0);
            assert(adapter.open(directory,"backup",false).status == gs_native::NOT_FOUND);
        } else {
            assert(result.status == 0 && result.has_manifest && result.state == gs_backup::PUBLISHED && context.calls == 1);
            assert(adapter.unlink(directory,"backup",error) == 0 && adapter.unlink(directory,"backup.gslock",error) == 0);
        }
        // Exercise actual accounted temporary IO and replacement without
        // claiming the unqualified host is a durable backup implementation.
        var name: u8[255] = [0;255]; var length: i64 = 0;
        opened = adapter.temp_create(directory,name,length); assert(opened.status == 0); var temp_file = opened.handle;
        assert(adapter.write(temp_file,"replacement",0).bytes == 11 && adapter.sync_file(temp_file,error) == 0);
        opened = adapter.create(directory,"target"); assert(opened.status == 0); var target_file = opened.handle;
        assert(adapter.write(target_file,"old",0).bytes == 3 && adapter.close(target_file,error) == 0);
        assert(adapter.replace(directory,name[..length],"target",error) == 0 && adapter.sync_directory(directory,error) == 0);
        assert(adapter.close(temp_file,error) == 0); opened = adapter.open(directory,"target",false); assert(opened.status == 0); target_file = opened.handle;
        var after: u8[11] = [0;11]; assert(adapter.read(target_file,after,0).bytes == 11 && after == "replacement");
        assert(adapter.close(target_file,error) == 0 && adapter.unlink(directory,"target",error) == 0);
        assert(adapter.close(source_file,error) == 0 && adapter.close(lock_file,error) == 0);
        assert(adapter.unlink(directory,"source",error) == 0 && adapter.unlink(directory,"source.gslock",error) == 0);
        assert(adapter.sync_directory(directory,error) == 0 && adapter.accounting_failure.status == 0 && adapter.pending_handle == 0);
        assert(gs_backup::retire(pool,accounting,broker) == 0);
    }
    assert(gs_backup::finish_after_scope(accounting,broker) == 0);
    assert(gs_native_budget::close(broker,tracker,directory).status == 0);
    assert(gs_native_budget::shutdown(broker,tracker).status == 0);
    assert(gs_memory::close(broker,owner) == 0 && gs_memory::close(broker,registry_owner) == 0);
    print("native backup qualification refusal and accounted real IO exercised");
}
