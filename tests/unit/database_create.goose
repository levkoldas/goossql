import testfs from "../../validation/model";
import goossql from "../../src";
import goossql.database_create;
import database_create_fixture from "../fixtures";
import database_create_fixture.database_create_fixture;

fn unchanged(fs: const gs_testfs::VirtualFS&) {
    var old: u8[9] = [0;9]; let read = gs_testfs::durable_read(fs,"dest",old,0);
    assert(read.status == 0 && read.bytes == 9 && old == "unchanged");
}
fn no_handles(fs: const gs_testfs::VirtualFS&) {
    for handle in fs.handles { assert(handle.token == 0); }
    assert(!fs.masked && !fs.trace_overflow);
}
fn image(fs: const gs_testfs::VirtualFS&, emit: bool) {
    let length, status = gs_testfs::durable_length(fs,"dest"); assert(status == 0 && length == 12288);
    var bytes: u8[12288] = [0;12288]; let read = gs_testfs::durable_read(fs,"dest",bytes,0);
    assert(read.status == 0 && read.bytes == 12288);
    let identity = gs_format::decode_current_identity(bytes[..4096]); assert(identity.status == 0 && !gs_format::zero(identity.identity.uuid));
    let decoded = gs_format::decode_state(bytes[4096..8192],12288); let s = decoded.state;
    assert(decoded.status == 0 && s.sequence == 0 && s.page_count == 3 && s.catalog_root == 2 && s.free_head == gs_page::NULL_PAGE);
    assert(s.next_object_id == 16 && s.catalog_generation == 0 && s.statistics_generation == 0 && s.application_version == 0);
    let root = gs_tree_page::validate_page(bytes[8192..],2,0,gs_page::TREE_CATALOG,1);
    assert(root.status == 0 && root.header.type_id == gs_page::LEAF && root.header.item_count == 0 && root.header.lower == 64 && root.header.upper == 4096);
    if emit {
        var hex: u8[24576] = [0;24576]; let digits = "0123456789abcdef";
        for i in bytes.len { hex[2 * i] = digits[(bytes[i] >> 4) as i64]; hex[2 * i + 1] = digits[(bytes[i] & 15) as i64]; }
        print("CREATE_IMAGE ",hex[..]);
    }
}
fn scenario(fs: gs_testfs::VirtualFS&, broker: gs_memory::Broker&, lease: gs_host::Lease, which: i32) {
    gs_create_fixture::reset(fs);
    var adapter = gs_create_fixture::Adapter { base: gs_backup_fixture::Adapter { fs: fs } };
    var c = gs_database_create::Context {}; var page: u8[4096] = [0;4096]; var work = gs_work::unlimited();
    // Preseed only for faults that must specifically target the image barrier.
    if which == 15 || which == 18 { assert(gs_testfs::seed(fs,"dest.gslock","") == 0); }
    if which == 1 { assert(gs_testfs::seed(fs,"dest","unchanged") == 0); }
    if which == 2 { assert(gs_testfs::seed(fs,"dest.gsjournal","pending") == 0); }
    if which == 3 { adapter.supported = false; }
    if which == 4 { adapter.base.cancelled = true; }
    if which == 5 { adapter.base.calls_left = 0; }
    if which == 6 { work.remaining = 100; }
    if which == 7 { adapter.zero_random = true; }
    if which == 8 || which == 9 || which == 10 || which == 11 { adapter.cancel_after_sync = true; }
    if which == 9 || which == 20 { adapter.close_failures = 1; }
    if which == 10 { adapter.unlink_failures = 1; }
    if which == 11 { adapter.cleanup_sync_failures = 1; }
    if which == 12 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_TEMP,gs_testfs::FAIL_AFTER,0) == 0); }
    if which == 13 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_WRITE,gs_testfs::PARTIAL_WRITE,123) == 0); }
    if which == 14 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_READ,gs_testfs::FAIL_BEFORE,0) == 0); }
    if which == 15 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_SYNC_FILE,gs_testfs::FAIL_BEFORE,0) == 0); }
    if which == 16 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_PUBLISH,gs_testfs::FAIL_BEFORE,0) == 0); }
    if which == 17 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_PUBLISH,gs_testfs::PUBLISH_UNCERTAIN,0) == 0); }
    if which == 18 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_SYNC_DIRECTORY,gs_testfs::DIRECTORY_UNCERTAIN,0) == 0); }
    if which == 19 { adapter.race_destination = true; }
    if which == 21 {
        assert(gs_testfs::seed(fs,"dest.gslock","") == 0);
        assert(gs_testfs::arm(fs,1,gs_testfs::OP_TEMP,gs_testfs::FAIL_AFTER,0) == 0);
    }
    var result = gs_database_create::create(adapter,c,broker,lease,1,"dest",page,work);
    if which == 0 || which == 20 {
        assert(result.status == 0 && result.effect == gs_database_create::CREATED);
        image(fs,which == 0);
    } else if which >= 16 && which <= 18 {
        assert(result.status == gs_backup::IO && result.effect == gs_backup::UNKNOWN_EFFECT && result.phase == gs_database_create::CREATION_PUBLICATION);
        assert(result.requires_validation && result.cleanup_pending && c.active && c.file != 0 && c.namespace_file != 0 && c.unknown);
        let operations = fs.operations;
        assert(gs_database_create::cleanup(adapter,c).effect == gs_backup::UNKNOWN_EFFECT && fs.operations == operations);
        assert(gs_database_create::create(adapter,c,broker,lease,1,"dest",page,work).status == gs_backup::MISUSE);
        if which != 16 {
            assert(gs_testfs::arm(fs,0,gs_testfs::OP_READ,gs_testfs::FAIL_BEFORE,0) == 0);
            let failed = gs_database_create::inspect(adapter,c,broker,lease,page,work);
            assert(failed.effect == gs_backup::UNKNOWN_EFFECT && failed.cleanup_status != 0 && c.file != 0 && c.namespace_file != 0);
        }
        result = gs_database_create::inspect(adapter,c,broker,lease,page,work);
        if which == 16 { assert(result.status == gs_backup::IO && result.effect == gs_backup::UNCHANGED && !gs_testfs::exists(fs,"dest",false)); }
        else { assert(result.status == 0 && result.effect == gs_database_create::CREATED); image(fs,false); }
        var publications: i64 = 0;
        for event in fs.trace[..fs.trace_length] { if event.operation == gs_testfs::OP_PUBLISH { publications += 1; } }
        assert(publications == 1);
    } else {
        assert(result.status != 0 && result.effect == gs_backup::UNCHANGED);
        if which == 1 || which == 19 { assert(result.native_status == gs_native::EXISTS); unchanged(fs); }
        else { assert(!gs_testfs::exists(fs,"dest",false)); }
        if which == 2 { assert(result.status == gs_backup::RECOVERY_REQUIRED && gs_testfs::exists(fs,"dest.gsjournal",true)); }
        if which == 3 { assert(result.status == 1002 && fs.trace_length == 1 && fs.trace[0].operation == gs_testfs::OP_QUALIFIED); }
        if which == 4 { assert(result.status == 1010 && fs.trace_length == 1); }
        if which == 6 { assert(result.status == gs_work::LIMIT); }
        if which == 8 || which == 9 || which == 10 || which == 11 { assert(result.status == 1010); }
        for event in fs.trace[..fs.trace_length] { if which != 19 { assert(event.operation != gs_testfs::OP_PUBLISH); } }
    }
    if which == 9 || which == 10 || which == 11 || which == 20 {
        assert(result.cleanup_pending && result.cleanup_status != 0 && c.active && c.namespace_file != 0);
        if which == 9 { assert(c.file != 0 && c.temp_owned); }
        if which == 10 { assert(c.file == 0 && c.temp_owned && !c.removal_pending); }
        if which == 11 {
            assert(c.file == 0 && c.temp_owned && c.removal_pending);
            // A later occupant of a name already unlinked is never ours.
            assert(gs_testfs::seed(fs,c.temporary[..c.temporary_length],"later") == 0);
        }
        let previous = result.status; result = gs_database_create::cleanup(adapter,c);
        assert(result.status == previous && result.cleanup_status == 0 && !result.cleanup_pending);
        if which == 11 { assert(gs_testfs::exists(fs,c.temporary[..c.temporary_length],true)); }
        if which == 20 { image(fs,false); }
    }
    assert(!c.active && !gs_database_create::resources(c) && !result.cleanup_pending);
    no_handles(fs);
    if which == 0 {
        assert(gs_testfs::exists(fs,"dest.gslock",true));
        // Namespace lock acquisition calls INFO before any destination probe;
        // inode lock acquisition does the same before the first image write.
        var namespace_file: u64 = 0; var inode: u64 = 0; var first_write: i64 = -1;
        for i in fs.trace_length {
            let event = fs.trace[i];
            if event.operation == gs_testfs::OP_INFO && namespace_file == 0 { namespace_file = event.file; }
            if event.operation == gs_testfs::OP_INFO && event.file != namespace_file && inode == 0 { inode = event.file; }
            if event.operation == gs_testfs::OP_WRITE && first_write < 0 { first_write = i; assert(namespace_file != 0 && inode == event.file); }
        }
        assert(first_write >= 0 && namespace_file != inode);
        assert(gs_testfs::crash(fs,0,false) == 0); image(fs,false);
    }
}
fn inputs_and_locks(fs: gs_testfs::VirtualFS&, broker: gs_memory::Broker&, lease: gs_host::Lease) {
    gs_create_fixture::reset(fs); var adapter = gs_create_fixture::Adapter { base: gs_backup_fixture::Adapter { fs: fs } };
    var c = gs_database_create::Context {}; var page: u8[4096] = [0;4096]; var work = gs_work::unlimited();
    for name in ["", ".", "..", "a/b", "a\\b", "a\0b"] {
        assert(gs_database_create::create(adapter,c,broker,lease,1,name,page,work).status == gs_backup::MISUSE && fs.operations == 0);
    }
    let absent = gs_host::Lease {};
    assert(gs_database_create::create(adapter,c,broker,absent,1,"dest",page,work).status == gs_backup::MISUSE && fs.operations == 0);
    assert(gs_database_create::create(adapter,c,broker,lease,1,"dest",page[..4095],work).status == gs_backup::MISUSE && fs.operations == 0);
    assert(gs_database_create::create(adapter,c,broker,lease,0,"dest",page,work).status == gs_backup::MISUSE && fs.operations == 0);
    var too_long: u8[246] = [97;246];
    assert(gs_database_create::create(adapter,c,broker,lease,1,too_long,page,work).status == gs_backup::MISUSE && fs.operations == 0);
    assert(gs_testfs::seed(fs,"dest.gslock","") == 0); let held = adapter.open(1,"dest.gslock",true); var error = gs_native::Error {};
    assert(held.status == 0 && adapter.lock(held.handle,error) == 0);
    let blocked = gs_database_create::create(adapter,c,broker,lease,1,"dest",page,work);
    assert(blocked.status == gs_backup::BUSY && !c.active && !gs_testfs::exists(fs,"dest",false));
    var token = held.handle; assert(adapter.close(token,error) == 0); no_handles(fs);
}
fn interference(fs: gs_testfs::VirtualFS&, broker: gs_memory::Broker&, lease: gs_host::Lease) {
    gs_create_fixture::reset(fs); var adapter = gs_create_fixture::Adapter { base: gs_backup_fixture::Adapter { fs: fs } };
    var c = gs_database_create::Context {}; var page: u8[4096] = [0;4096]; var work = gs_work::unlimited();
    assert(gs_testfs::arm(fs,0,gs_testfs::OP_PUBLISH,gs_testfs::FAIL_BEFORE,0) == 0);
    assert(gs_database_create::create(adapter,c,broker,lease,1,"dest",page,work).effect == gs_backup::UNKNOWN_EFFECT);
    let owned_file = c.file; let owned_lock = c.namespace_file;
    assert(gs_testfs::seed(fs,"dest","unchanged") == 0);
    let inspected = gs_database_create::inspect(adapter,c,broker,lease,page,work);
    assert(inspected.effect == gs_backup::UNKNOWN_EFFECT && inspected.cleanup_status == gs_backup::CORRUPT);
    assert(c.file == owned_file && c.namespace_file == owned_lock && c.temp_owned && c.unknown);
    unchanged(fs); let operations = fs.operations;
    assert(gs_database_create::cleanup(adapter,c).effect == gs_backup::UNKNOWN_EFFECT && fs.operations == operations);
    unchanged(fs);
    // Only the fixture removes its external interference. The kernel cannot
    // authorize that deletion and must retain ownership until inspection works.
    var error = gs_native::Error {}; assert(adapter.base.unlink(1,"dest",error) == 0);
    let resolved = gs_database_create::inspect(adapter,c,broker,lease,page,work);
    assert(resolved.effect == gs_backup::UNCHANGED && !resolved.cleanup_pending && !c.active);
    no_handles(fs);
}
// Walk every observable baseline operation with before/after-effect faults.
// Even a definitely-before model rename error is intentionally UNKNOWN at the
// production boundary, whose status carries no namespace-effect proof.
fn fault_edges(fs: gs_testfs::VirtualFS&, broker: gs_memory::Broker&, lease: gs_host::Lease) {
    gs_create_fixture::reset(fs); var baseline = gs_create_fixture::Adapter { base: gs_backup_fixture::Adapter { fs: fs } };
    var initial = gs_database_create::Context {}; var page: u8[4096] = [0;4096]; var work = gs_work::unlimited();
    assert(gs_database_create::create(baseline,initial,broker,lease,1,"dest",page,work).status == 0);
    var events: gs_testfs::Event[64] = [gs_testfs::Event {};64]; let count = fs.trace_length; assert(count <= events.len);
    for i in count { events[i] = fs.trace[i]; }
    for mode in [gs_testfs::FAIL_BEFORE,gs_testfs::FAIL_AFTER] {
        for i in count {
            let target = events[i]; if target.operation > gs_testfs::OP_RANDOM { continue; }
            gs_create_fixture::reset(fs); var adapter = gs_create_fixture::Adapter { base: gs_backup_fixture::Adapter { fs: fs } };
            var c = gs_database_create::Context {}; work = gs_work::unlimited();
            assert(gs_testfs::arm(fs,target.ordinal - 1,target.operation,mode,0) == 0);
            var result = gs_database_create::create(adapter,c,broker,lease,1,"dest",page,work);
            // FAIL_AFTER cannot change an already-unsuccessful baseline open:
            // its NOT_FOUND result still authorizes creation of the absent name.
            if mode == gs_testfs::FAIL_AFTER && target.status != 0 {
                assert(result.status == 0 && result.effect == gs_database_create::CREATED);
            } else { assert(result.status != 0 || result.cleanup_status != 0); }
            if c.unknown { result = gs_database_create::inspect(adapter,c,broker,lease,page,work); }
            if c.active { result = gs_database_create::cleanup(adapter,c); }
            assert(!c.active && !result.cleanup_pending); no_handles(fs);
            if result.effect == gs_database_create::CREATED { image(fs,false); }
            else { assert(!gs_testfs::exists(fs,"dest",false)); }
        }
    }
}
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,8711,0) == 0);
    let owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,65536,lease).status == 0);
    {
        var fs = gs_testfs::VirtualFS {};
        for which in 22 { scenario(fs,broker,lease,which as i32); }
        inputs_and_locks(fs,broker,lease); interference(fs,broker,lease); fault_edges(fs,broker,lease);
    }
    assert(gs_host::release(broker,lease) == 0 && gs_memory::close(broker,owner) == 0);
    print("initial creation model scenarios completed; no native durability qualification claimed");
}
