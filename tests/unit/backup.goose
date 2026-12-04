import goossql from "../../src";
import testfs from "../../validation/model";
import goossql.backup;
import backup_fixture from "../fixtures";
import backup_fixture.backup_fixture;

fn hex(bytes: const u8[:], output: u8[:]) {
    let digits = "0123456789abcdef"; assert(output.len == 2 * bytes.len);
    for i in bytes.len { output[2 * i] = digits[(bytes[i] >> 4) as i64]; output[2 * i + 1] = digits[(bytes[i] & 15) as i64]; }
}
fn success(p: gs_backup::Pool&, a: gs_backup::Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) {
    var fs = gs_testfs::VirtualFS {}; var adapter = gs_backup_fixture::Adapter { fs: fs };
    var bytes: u8[12288] = [0;12288]; gs_backup_fixture::initial(bytes,33);
    assert(gs_testfs::seed(fs,"main",bytes) == 0); assert(gs_testfs::seed(fs,"dest","old destination") == 0);
    let opened = adapter.open(1,"main",false); assert(opened.status == 0);
    var source = gs_backup_fixture::source(opened.handle,"main",33,1);
    let destination = gs_backup::Destination { directory: 1, name: "dest" };
    var context = gs_backup_fixture::Verify {};
    var r = gs_backup::begin(p,a,b,owner,adapter,source,destination); assert(r.status == 0 && r.state == gs_backup::COPYING);
    var handle = r.handle; let stale = handle; let slots = p.jobs.len;
    assert(source.active_job == handle.id && gs_backup::retire(p,a,b) == gs_backup::BUSY);
    assert(gs_backup::begin(p,a,b,owner,adapter,source,destination).subcode == gs_backup::BUSY_BACKUP_ACTIVE);
    assert(gs_backup::step(p,b,adapter,source,handle,0).status == gs_backup::MISUSE);
    assert(gs_backup::finish(p,b,adapter,source,handle,context,gs_backup_fixture::verify).status == gs_backup::MISUSE);
    r = gs_backup::step(p,b,adapter,source,handle,1); assert(r.status == 0 && r.copied == 1 && r.total == 3);
    var old: u8[15] = [0;15]; let old_file = adapter.open(1,"dest",false); assert(old_file.status == 0);
    assert(adapter.read(old_file.handle,old,0).bytes == 15 && old == "old destination");
    var old_handle = old_file.handle; var error = gs_native::Error {}; assert(adapter.close(old_handle,error) == 0);
    r = gs_backup::step(p,b,adapter,source,handle,100); assert(r.status == 0 && r.copied == 3 && r.state == gs_backup::READY_TO_PUBLISH);
    assert(context.calls == 0);
    r = gs_backup::finish(p,b,adapter,source,handle,context,gs_backup_fixture::verify);
    assert(r.status == 0 && r.state == gs_backup::PUBLISHED && r.effect == gs_backup::REPLACED && r.has_manifest && context.calls == 1);
    assert(!r.cleanup_pending && handle.id == 0 && source.active_job == 0 && !fs.masked);
    assert(!gs_bytes::matches(r.manifest.source_uuid,0,r.manifest.backup_uuid));
    assert(gs_backup::step(p,b,adapter,source,stale,1).status == gs_backup::MISUSE);
    var image: u8[12288] = [0;12288]; assert(gs_testfs::durable_read(fs,"dest",image,0).bytes == 12288);
    let image_identity = gs_format::decode_current_identity(image[..4096]);
    assert(gs_bytes::matches(image_identity.identity.uuid,0,r.manifest.backup_uuid));
    var encoded: u8[160] = [0;160]; assert(gs_backup::encode_manifest(encoded,r.manifest) == 0);
    let decoded = gs_backup::decode_manifest(encoded); assert(decoded.status == 0 && decoded.manifest.sha256 == r.manifest.sha256);
    encoded[159] = 1; assert(gs_backup::decode_manifest(encoded).status == 1013); encoded[159] = 0;
    // Python independently checks these exact published bytes with hashlib.
    var image_hex: u8[24576] = [0;24576]; var manifest_hex: u8[320] = [0;320];
    hex(image,image_hex); hex(encoded,manifest_hex); print("BACKUP_IMAGE ",image_hex[..]); print("BACKUP_MANIFEST ",manifest_hex[..]);
    let backup = adapter.open(1,"dest",false); assert(backup.status == 0);
    var input = gs_backup_fixture::source(backup.handle,"dest",0,2); input.uuid = r.manifest.backup_uuid;
    let restore_destination = gs_backup::Destination { directory: 1, name: "restored" };
    let restored = gs_backup::restore(p,a,b,owner,adapter,input,restore_destination,true,r.manifest,context,1,gs_backup_fixture::verify);
    assert(restored.status == 0 && restored.has_manifest && restored.manifest.restored && restored.manifest.source_uuid == r.manifest.backup_uuid);
    assert(restored.manifest.backup_uuid != r.manifest.backup_uuid && input.active_job == 0 && p.jobs.len == slots);
    var bad = r.manifest; bad.sha256[0] ^= 1;
    let invalid = gs_backup::restore(p,a,b,owner,adapter,input,restore_destination,true,bad,context,2,gs_backup_fixture::verify);
    assert(invalid.status == 1013 && invalid.effect == gs_backup::UNCHANGED && !invalid.has_manifest && input.active_job == 0);
    var restored_bytes: u8[12288] = [0;12288]; assert(gs_testfs::durable_read(fs,"restored",restored_bytes,0).bytes == 12288);
    let restored_identity = gs_format::decode_current_identity(restored_bytes[..4096]);
    assert(gs_bytes::matches(restored_identity.identity.uuid,0,restored.manifest.backup_uuid));
    let without_manifest = gs_backup::restore(p,a,b,owner,adapter,input,restore_destination,false,bad,context,1,gs_backup_fixture::verify);
    assert(without_manifest.status == 0 && without_manifest.has_manifest && without_manifest.manifest.restored);
    var token = opened.handle; assert(adapter.close(token,error) == 0); token = backup.handle; assert(adapter.close(token,error) == 0);
}
fn contention(p: gs_backup::Pool&, a: gs_backup::Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) {
    var fs = gs_testfs::VirtualFS {}; var adapter = gs_backup_fixture::Adapter { fs: fs }; var error = gs_native::Error {};
    var bytes: u8[12288] = [0;12288]; gs_backup_fixture::initial(bytes,33); assert(gs_testfs::seed(fs,"left",bytes) == 0);
    gs_backup_fixture::initial(bytes,44); assert(gs_testfs::seed(fs,"right",bytes) == 0);
    let left = adapter.open(1,"left",true); let right = adapter.open(1,"right",true);
    let left_lock = adapter.create(1,"left.gslock"); let right_lock = adapter.create(1,"right.gslock");
    assert(left.status == 0 && right.status == 0 && left_lock.status == 0 && right_lock.status == 0);
    assert(adapter.lock(left.handle,error) == 0 && adapter.lock(right.handle,error) == 0);
    assert(adapter.lock(left_lock.handle,error) == 0 && adapter.lock(right_lock.handle,error) == 0);
    var ls = gs_backup_fixture::source(left.handle,"left",33,10); var rs = gs_backup_fixture::source(right.handle,"right",44,11);
    let ld = gs_backup::Destination { directory: 1, name: "left" }; let rd = gs_backup::Destination { directory: 1, name: "right" };
    assert(gs_backup::begin(p,a,b,owner,adapter,ls,rd).status == gs_backup::BUSY);
    assert(gs_backup::begin(p,a,b,owner,adapter,rs,ld).status == gs_backup::BUSY);
    assert(ls.active_job == 0 && rs.active_job == 0);
    let alias = gs_backup::begin(p,a,b,owner,adapter,ls,ld); assert(alias.status == gs_backup::MISUSE && alias.subcode == gs_backup::ALIAS);
    // Different basename, same inode (hardlink alias) is rejected by identity.
    let entry = gs_testfs::empty_entry(fs.entries[..]); let original = gs_testfs::lookup(fs.entries[..],"left");
    gs_testfs::put_entry(fs.entries[entry],fs.entries[original].inode,"alias");
    let ad = gs_backup::Destination { directory: 1, name: "alias" };
    assert(gs_backup::begin(p,a,b,owner,adapter,ls,ad).status == gs_backup::CORRUPT);
    fs.entries[entry].inode = -1;
    var token = left.handle; assert(adapter.close(token,error) == 0); token = right.handle; assert(adapter.close(token,error) == 0);
    token = left_lock.handle; assert(adapter.close(token,error) == 0); token = right_lock.handle; assert(adapter.close(token,error) == 0);
}
fn faults(p: gs_backup::Pool&, a: gs_backup::Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) {
    for scenario in 14 {
        var fs = gs_testfs::VirtualFS {}; var adapter = gs_backup_fixture::Adapter { fs: fs };
        var bytes: u8[12288] = [0;12288]; gs_backup_fixture::initial(bytes,33);
        assert(gs_testfs::seed(fs,"main",bytes) == 0 && gs_testfs::seed(fs,"dest","unchanged") == 0);
        let opened = adapter.open(1,"main",true); var source = gs_backup_fixture::source(opened.handle,"main",33,30);
        let destination = gs_backup::Destination { directory: 1, name: "dest" }; var context = gs_backup_fixture::Verify {};
        var r = gs_backup::begin(p,a,b,owner,adapter,source,destination); assert(r.status == 0); var h = r.handle;
        if scenario == 0 { adapter.cancelled = true; }
        if scenario == 1 { adapter.calls_left = 0; }
        if scenario == 2 { source.work.remaining = 10; }
        if scenario == 3 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_READ,gs_testfs::CANCEL,0) == 0); }
        if scenario == 4 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_WRITE,gs_testfs::PARTIAL_WRITE,100) == 0); }
        if scenario < 5 {
            r = gs_backup::step(p,b,adapter,source,h,3); assert(r.status != 0 && r.effect == gs_backup::UNCHANGED);
            r = gs_backup::cancel(p,b,adapter,source,h); assert(r.status != 0 && h.id == 0 && source.active_job == 0);
        } else {
            r = gs_backup::step(p,b,adapter,source,h,3); assert(r.status == 0 && r.state == gs_backup::READY_TO_PUBLISH);
            if scenario == 5 { context.reject = true; }
            if scenario == 6 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_SYNC_FILE,gs_testfs::FAIL_BEFORE,0) == 0); }
            if scenario == 7 { adapter.cancelled = true; }
            if scenario == 8 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_CLOSE,gs_testfs::FAIL_BEFORE,0) == 0); context.reject = true; }
            if scenario == 9 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_UNLINK,gs_testfs::FAIL_BEFORE,0) == 0); context.reject = true; }
            if scenario == 10 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_PUBLISH,gs_testfs::PUBLISH_UNCERTAIN,0) == 0); }
            if scenario == 11 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_SYNC_DIRECTORY,gs_testfs::DIRECTORY_UNCERTAIN,0) == 0); }
            if scenario == 12 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_PUBLISH,gs_testfs::FAIL_BEFORE,0) == 0); }
            if scenario == 13 {
                let inode = gs_testfs::handle_index(fs,p.jobs[h.index].temp_file);
                fs.files[fs.handles[inode].inode].bytes[8192 + 100] ^= 1;
            }
            r = gs_backup::finish(p,b,adapter,source,h,context,gs_backup_fixture::verify);
            assert(r.status != 0 && !r.has_manifest && !fs.masked);
            if scenario == 8 || scenario == 9 {
                assert(r.cleanup_pending && h.id != 0 && source.active_job != 0);
                let repeated = gs_backup::begin(p,a,b,owner,adapter,source,destination); assert(repeated.subcode == gs_backup::BUSY_BACKUP_ACTIVE);
                r = gs_backup::cancel(p,b,adapter,source,h); assert(!r.cleanup_pending && h.id == 0);
            }
            if scenario >= 10 && scenario <= 12 {
                assert(r.effect == gs_backup::UNKNOWN_EFFECT && r.state == gs_backup::UNKNOWN && r.requires_validation && r.phase == gs_backup::BACKUP_PUBLICATION);
                assert(h.id != 0 && source.active_job != 0 && gs_backup::cancel(p,b,adapter,source,h).state == gs_backup::UNKNOWN);
                if scenario == 10 {
                    assert(gs_testfs::arm(fs,0,gs_testfs::OP_READ,gs_testfs::FAIL_BEFORE,0) == 0);
                    let inspection = gs_backup::resolve_unknown(p,b,adapter,source,h,context,gs_backup_fixture::verify);
                    assert(inspection.state == gs_backup::UNKNOWN && inspection.cleanup_pending && h.id != 0);
                }
                r = gs_backup::resolve_unknown(p,b,adapter,source,h,context,gs_backup_fixture::verify);
                if scenario == 12 { assert(r.status == gs_backup::IO && r.effect == gs_backup::UNCHANGED && !r.has_manifest); }
                else { assert(r.status == 0 && r.state == gs_backup::PUBLISHED && r.has_manifest); }
                assert(h.id == 0);
            }
        }
        assert(source.active_job == 0);
        if scenario < 10 || scenario == 12 || scenario == 13 {
            var after: u8[9] = [0;9]; assert(gs_testfs::durable_read(fs,"dest",after,0).bytes == 9 && after == "unchanged");
            let entry = gs_testfs::lookup(fs.entries[..],"dest"); assert(fs.files[fs.entries[entry].inode].length == 9);
        }
        var token = opened.handle; var error = gs_native::Error {}; assert(adapter.close(token,error) == 0);
    }
}
fn preflight(p: gs_backup::Pool&, a: gs_backup::Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) {
    var fs = gs_testfs::VirtualFS {}; var adapter = gs_backup_fixture::Adapter { fs: fs };
    var bytes: u8[12288] = [0;12288]; gs_backup_fixture::initial(bytes,33); assert(gs_testfs::seed(fs,"main",bytes) == 0);
    let opened = adapter.open(1,"main",false); var source = gs_backup_fixture::source(opened.handle,"main",33,40);
    let destination = gs_backup::Destination { directory: 1, name: "dest" };
    source.write_active = true; assert(gs_backup::begin(p,a,b,owner,adapter,source,destination).status == gs_backup::MISUSE); source.write_active = false;
    source.cursor_active = true; assert(gs_backup::begin(p,a,b,owner,adapter,source,destination).status == gs_backup::MISUSE); source.cursor_active = false;
    source.cleanup_pending = true; assert(gs_backup::begin(p,a,b,owner,adapter,source,destination).status == gs_backup::RECOVERY_REQUIRED); source.cleanup_pending = false;
    assert(gs_testfs::seed(fs,"dest.gsjournal","unresolved") == 0);
    let r = gs_backup::begin(p,a,b,owner,adapter,source,destination); assert(r.status == gs_backup::RECOVERY_REQUIRED && source.active_job == 0);
    var error = gs_native::Error {}; assert(adapter.unlink(1,"dest.gsjournal",error) == 0);
    let slots = p.jobs.len;
    for attempt in 5 {
        let started = gs_backup::begin(p,a,b,owner,adapter,source,destination); assert(started.status == 0); var h = started.handle;
        assert(gs_backup::step(p,b,adapter,source,h,1).copied == 1);
        let cancelled = gs_backup::cancel(p,b,adapter,source,h);
        assert(cancelled.status == 0 && cancelled.state == gs_backup::CANCELLED && h.id == 0 && source.active_job == 0 && p.jobs.len == slots);
    }
    var context = gs_backup_fixture::Verify {};
    let completed = gs_backup::blocking(p,a,b,owner,adapter,source,destination,context,1,gs_backup_fixture::verify);
    assert(completed.status == 0 && completed.has_manifest && context.calls == 1);
    var token = opened.handle; assert(adapter.close(token,error) == 0);
}
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9801,0) == 0);
    var owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var accounting = gs_backup::Accounting {};
    {
        var pool = gs_backup::Pool {}; assert(gs_backup::init(pool,accounting,broker,owner,9802) == 0);
        success(pool,accounting,broker,owner); contention(pool,accounting,broker,owner);
        faults(pool,accounting,broker,owner); preflight(pool,accounting,broker,owner);
        assert(gs_backup::retire(pool,accounting,broker) == 0);
    }
    assert(gs_backup::finish_after_scope(accounting,broker) == 0);
    assert(gs_memory::close(broker,owner) == 0);
    print("incremental backup and restore protocol scenarios completed");
}
