import os;
import goossql from "../../src";
import goossql.pager;
import goossql.budget_io;

fn store_page(file: u64, page: const u8[:], id: u64) {
    let written = gs_native::write_all(file,page,id * 4096);
    assert(written.status == 0 && written.bytes == 4096);
}
fn cpu_polling(store: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, id: u64, adapter: gs_budget_io::Adapter&) {
    let saved = gs_pager::operation(store,db); assert(saved.status == 0);
    var bytes: u8[4096] = [0;4096];
    let work = gs_work::Meter { remaining: 1000, interval: 1 };
    let deadline = gs_polling::Native { deadline_ns: 1 };
    assert(gs_pager::set_operation(store,db,work,deadline,saved.io) == 0);
    assert(gs_pager::read(store,broker,db,id,bytes) == gs_work::CANCELLED);
    let expired = gs_pager::operation(store,db);
    assert(expired.work.status == gs_work::CANCELLED && expired.io.calls_left == saved.io.calls_left);
    var token: u64 = 0; var error = gs_native::Error {}; var generation: u64 = 0;
    assert(gs_native_budget::cancel_create(broker,adapter.tracker,token).status == 0);
    assert(gs_native::cancel_generation(token,generation,error) == 0);
    var io = saved.io; io.cancel_token = token;
    let stale_polling = gs_polling::Native { token: token, generation: generation };
    assert(gs_pager::set_operation(store,db,work,stale_polling,io) == 0);
    var reset_generation: u64 = 0;
    assert(gs_native::cancel_reset(token,reset_generation,error) == 0 && reset_generation > generation);
    assert(gs_pager::read(store,broker,db,id,bytes) == gs_work::CANCELLED);
    let stale = gs_pager::operation(store,db);
    assert(stale.work.status == gs_work::CANCELLED && stale.io.calls_left == saved.io.calls_left);
    assert(gs_pager::set_operation(store,db,saved.work,saved.polling,saved.io) == 0);
    assert(gs_native_budget::cancel_destroy(broker,adapter.tracker,token).status == 0);
}
fn fixture(broker: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: gs_budget_io::Adapter&, context: gs_recovery::Context&, last: u64, receipts: gs_pager::Receipts&) {
    var store = gs_pager::Store {};
    var work = gs_work::unlimited(); var polling = gs_polling::Native {};
    let attached = gs_pager::attach_native(store,broker,owner,adapter,context,true,2,2,1048576,1,17,29,work,polling,adapter.budget);
    assert(attached.status == 0); let db = attached.index;
    assert(store.databases[db].page_count == 0 && store.databases[db].page_slots == 0);
    assert(store.pages.len == 0 && store.frames.len == 0);
    let cache_bytes = gs_page_cache::capacity(2,2).bytes;
    assert(store.cache_index[store.databases[db].cache].control.lease.capacity == cache_bytes);
    var page: u8[4096] = [0;4096];
    assert(gs_pager::read(store,broker,db,last,page) == 0);
    assert(gs_page::read_u64(page,8) == last);
    cpu_polling(store,broker,db,last,adapter);
    let retained = broker.retained;
    // Repeated hits and distant scans never allocate directory slots or frames.
    // CLOCK replacement is O(cache frames), independent of the sparse file size.
    for i in 64 {
        assert(gs_pager::read(store,broker,db,if i % 2 == 0 { 2 } else { last },page,true) == 0);
    }
    assert(broker.retained == retained && store.pages.len == 0 && store.frames.len == 0);
    assert(gs_pager::begin(store,broker,db) == 1008);
    // Evict the distant page with three other residents, then damage the file.
    assert(gs_pager::read(store,broker,db,last,page) == 0);
    let original = page;
    assert(gs_pager::read(store,broker,db,2,page) == 0);
    assert(gs_pager::read(store,broker,db,0,page) == 0);
    assert(gs_pager::read(store,broker,db,1,page) == 0);
    page = original; page[200] = 1;
    store_page(context.file,page,last);
    assert(gs_pager::read(store,broker,db,last,page) == gs_pager::CORRUPT);
    store_page(context.file,original,last);
    assert(gs_pager::read(store,broker,db,last,page) == 0 && page == original);
    assert(broker.retained == retained && store.pages.len == 0 && store.frames.len == 0);
    let remaining = gs_pager::operation(store,db); work = remaining.work; polling = remaining.polling; adapter.budget = remaining.io;
    assert(gs_pager::close(store,broker,db) == 0);
    assert(!gs_pager::valid(store,db));
    let again = gs_pager::attach_native(store,broker,owner,adapter,context,true,2,2,1048576,2,31,47,work,polling,adapter.budget);
    assert(again.status == 0);
    assert(broker.retained == retained);
    let decoded = gs_pager::state(store,broker,again.index);
    assert(decoded.status == 0 && decoded.state.page_count == last + 1);
    assert(decoded.state.application_version == 0 && decoded.state.sequence == 0);
    assert(store.pages.len == 0 && store.frames.len == 0);
    let reopened_work = gs_pager::operation(store,again.index); work = reopened_work.work; polling = reopened_work.polling; adapter.budget = reopened_work.io;
    assert(gs_pager::close(store,broker,again.index) == 0);
    for i in 16 {
        let reused = gs_pager::attach_native(store,broker,owner,adapter,context,true,2,2,1048576,3 + i as u64,31,47,work,polling,adapter.budget);
        assert(reused.status == 0 && broker.retained == retained);
        assert(gs_pager::read(store,broker,reused.index,last,page) == 0);
        let consumed = gs_pager::operation(store,reused.index); work = consumed.work; polling = consumed.polling; adapter.budget = consumed.io;
        assert(gs_pager::close(store,broker,reused.index) == 0);
    }
    var error = gs_native::Error {};
    let qualified, qualification = adapter.qualified(error);
    assert(qualification == 0);
    if !qualified {
        let denied = gs_pager::attach_native(store,broker,owner,adapter,context,false,2,2,1048576,19,53,71,work,polling,adapter.budget);
        assert(denied.status == 1002);
    } else {
        let writable = gs_pager::attach_native(store,broker,owner,adapter,context,false,2,2,1048576,19,53,71,work,polling,adapter.budget);
        assert(writable.status == 0 && broker.retained == retained);
        assert(gs_pager::read(store,broker,writable.index,last,page) == 0 && page == original);
        let consumed = gs_pager::operation(store,writable.index); work = consumed.work; polling = consumed.polling; adapter.budget = consumed.io;
        assert(gs_pager::close(store,broker,writable.index) == 0);
    }
    assert(adapter.pending_handle == 0 && !adapter.tracker.in_flight);
    // A checker owns an unpublished fd, not a database journal namespace. A
    // sibling journal must neither block the private image nor be touched.
    var sibling = adapter.create(context.directory,context.journal_name);
    assert(sibling.status == 0 && adapter.close(sibling.handle,error) == 0);
    let image = gs_pager::UnpublishedImage { file: context.file, uuid: context.uuid,
        sequence: context.original_sequence, bytes: context.original_bytes, contract: context.contract };
    for mismatch in 4 {
        var wrong = image;
        if mismatch == 0 { wrong.uuid[0] = if image.uuid[0] == 0 { 1 } else { 0 }; }
        else if mismatch == 1 { wrong.sequence += 1; }
        else if mismatch == 2 { wrong.bytes -= 4096; }
        else { wrong.contract.digest[0] = if image.contract.digest[0] == 0 { 1 } else { 0 }; }
        let rejected = gs_pager::attach_unpublished_native(store,broker,owner,adapter,wrong,2,2,1048576,20,53,71,work,polling,adapter.budget);
        assert(rejected.status != 0 && rejected.index < 0 && broker.retained == retained);
    }
    let private_image = gs_pager::attach_unpublished_native(store,broker,owner,adapter,image,2,2,1048576,20,53,71,work,polling,adapter.budget);
    assert(private_image.status == 0 && broker.retained == retained);
    assert(gs_pager::read(store,broker,private_image.index,last,page) == 0 && page == original);
    assert(gs_pager::begin(store,broker,private_image.index) == 1008);
    let private_work = gs_pager::operation(store,private_image.index);
    work = private_work.work; polling = private_work.polling; adapter.budget = private_work.io;
    assert(gs_pager::close(store,broker,private_image.index) == 0);
    var info = gs_native::FileInfo {};
    assert(adapter.file_info(context.file,info,error) == 0 && info.size == image.bytes);
    let preserved = adapter.open(context.directory,context.journal_name,false);
    assert(preserved.status == 0);
    var sibling_handle = preserved.handle; assert(adapter.close(sibling_handle,error) == 0);
    assert(adapter.unlink(context.directory,context.journal_name,error) == 0);
    assert(gs_pager::retire(store,broker,receipts) == 0);
}
fn main() {
    let arguments = args(); assert(arguments.len == 2);
    var broker = gs_memory::Broker {};
    assert(gs_memory::init(broker,8102,0) == 0);
    let native_owner = gs_memory::open(broker,gs_memory::Limits {});
    let pager_owner = gs_memory::open(broker,gs_memory::Limits {});
    assert(native_owner.status == 0 && pager_owner.status == 0);
    var error = gs_native::Error {};
    assert(gs_native::init(error) == 0);
    var tracker = gs_native_budget::Tracker {};
    assert(gs_native_budget::attach(broker,tracker,native_owner.handle).status == 0);
    var directory: u64 = 0;
    assert(gs_native_budget::open_directory(broker,tracker,arguments[1],directory).status == 0);
    var budget = gs_native::IOBudget {};
    var adapter = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: budget };
    var name: u8[41] = [0;41]; var length: i64 = 0;
    var opened = adapter.temp_create(directory,name,length);
    assert(opened.status == 0 && length == 41);
    assert(gs_native::lock_exclusive(opened.handle,error) == 0);
    var journal: u8[51] = [0;51];
    journal[..41].move_from(name[..]); journal[41..].move_from(".gsjournal");
    let contract = gs_format::production_contract();
    let identity = gs_format::Identity { uuid: [93;16] };
    let last: u64 = 1048575;
    assert(adapter.truncate(opened.handle,(last + 1) * 4096,error) == 0);
    var page: u8[4096] = [0;4096];
    assert(gs_format::encode_identity(page,identity,contract) == 0); store_page(opened.handle,page,0);
    let initial_state = gs_format::State { page_count: last + 1 };
    assert(gs_format::encode_state(page,initial_state) == 0); store_page(opened.handle,page,1);
    for &byte in page { byte = 0; }
    let catalog_header = gs_page::Header {
        type_id: gs_page::LEAF, page_id: 2, owner_id: 1, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 };
    assert(gs_page::encode_common_header(page,catalog_header) == 0); store_page(opened.handle,page,2);
    for &byte in page { byte = 0; }
    let distant_header = gs_page::Header {
        type_id: gs_page::LEAF, page_id: last, owner_id: 16, flags: gs_page::TREE_TABLE, lower: 64, upper: 4096 };
    assert(gs_page::encode_common_header(page,distant_header) == 0); store_page(opened.handle,page,last);
    assert(adapter.sync_file(opened.handle,error) == 0);
    var context = gs_recovery::Context {
        directory: directory, file: opened.handle, journal_name: journal, uuid: identity.uuid,
        original_sequence: 0, original_bytes: (last + 1) * 4096, contract: contract, locks_held: true
    };
    var receipts = gs_pager::Receipts {};
    fixture(broker,pager_owner.handle,adapter,context,last,receipts);
    assert(gs_pager::finish_after_scope(receipts,broker) == 0);
    assert(gs_native::unlock(opened.handle,error) == 0);
    assert(adapter.close(opened.handle,error) == 0);
    assert(adapter.unlink(directory,name,error) == 0);
    assert(adapter.sync_directory(directory,error) == 0);
    assert(adapter.close(directory,error) == 0);
    assert(gs_native_budget::shutdown(broker,tracker).status == 0);
    print("real native sparse readonly pager, bounded cache, validation and writable qualification rejection passed");
}
