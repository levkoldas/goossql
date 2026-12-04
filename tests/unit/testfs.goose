import goossql from "../../src";
import goossql.native;
import testfs from "../../validation/model";

fn expect_durable(fs: const gs_testfs::VirtualFS&, name: const u8[:], expected: const u8[:]) {
    var bytes: u8[128] = [0;128];
    let result = gs_testfs::durable_read(fs,name,bytes,0);
    assert(result.status == gs_native::OK && result.bytes == expected.len as u64);
    assert(bytes[..expected.len] == expected);
    let length, status = gs_testfs::durable_length(fs,name);
    assert(status == gs_native::OK && length == expected.len as u64);
}
fn expect_live(fs: gs_testfs::VirtualFS&, file: u64, expected: const u8[:]) {
    var bytes: u8[128] = [0;128];
    let result = gs_testfs::read(fs,file,bytes,0);
    assert(result.status == gs_native::OK && result.bytes == expected.len as u64);
    assert(bytes[..expected.len] == expected);
}
fn file_durability() {
    var fs = gs_testfs::VirtualFS {};
    var error = gs_native::Error {};
    assert(gs_testfs::fixture(fs,"old-data") == 0);
    let qualified, status = gs_testfs::qualified(fs,error);
    assert(qualified && status == 0);
    let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(opened.status == 0);
    let file = opened.handle;
    assert(gs_testfs::write(fs,file,"new",0).bytes == 3);
    expect_live(fs,file,"new-data");
    expect_durable(fs,"main","old-data");
    // Namespace sync cannot make dirty file data durable.
    assert(gs_testfs::sync_directory(fs,gs_testfs::DIRECTORY,error) == 0);
    assert(gs_testfs::crash(fs,0,false) == 0);
    expect_durable(fs,"main","old-data");
    var stale: u8[8] = [0;8];
    assert(gs_testfs::read(fs,file,stale,0).status == gs_native::INVALID);
    let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(reopened.status == 0 && reopened.handle != file);
    assert(gs_testfs::truncate(fs,reopened.handle,3,error) == 0);
    assert(gs_testfs::write(fs,reopened.handle,"NEW",0).status == 0);
    assert(gs_testfs::sync_file(fs,reopened.handle,error) == 0);
    assert(gs_testfs::crash(fs,0,false) == 0);
    expect_durable(fs,"main","NEW");
    let again = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(again.status == 0);
    // Truncation and sparse extension must not expose discarded old bytes.
    assert(gs_testfs::truncate(fs,again.handle,1,error) == 0);
    assert(gs_testfs::truncate(fs,again.handle,5,error) == 0);
    let extended: u8[5] = [78,0,0,0,0];
    expect_live(fs,again.handle,extended);
    assert(gs_testfs::write(fs,again.handle,"X",7).status == 0);
    let sparse: u8[8] = [78,0,0,0,0,0,0,88];
    expect_live(fs,again.handle,sparse);
    assert(gs_testfs::sync_file(fs,again.handle,error) == 0);
    assert(gs_testfs::crash(fs,0,false) == 0);
    expect_durable(fs,"main",sparse);
    assert(fs.crashes == 3);
}
fn namespace_durability() {
    var fs = gs_testfs::VirtualFS {};
    var error = gs_native::Error {};
    assert(gs_testfs::fixture(fs,"original") == 0);
    var name: u8[64] = [0;64]; var length: i64 = 0;
    let temp = gs_testfs::temp_create(fs,gs_testfs::DIRECTORY,name,length);
    assert(temp.status == 0 && length > 0);
    assert(gs_testfs::write(fs,temp.handle,"journal",0).status == 0);
    assert(gs_testfs::sync_file(fs,temp.handle,error) == 0);
    assert(gs_testfs::publish(fs,gs_testfs::DIRECTORY,name[..length],"main",error) == gs_native::EXISTS);
    expect_durable(fs,"main","original");
    assert(gs_testfs::exists(fs,name[..length],false));
    assert(gs_testfs::publish(fs,gs_testfs::DIRECTORY,name[..length],"journal",error) == 0);
    assert(!gs_testfs::exists(fs,name[..length],false));
    assert(gs_testfs::exists(fs,"journal",false) && !gs_testfs::exists(fs,"journal",true));
    assert(gs_testfs::crash(fs,0,false) == 0);
    assert(!gs_testfs::exists(fs,"journal",false));
    // Directory sync without file sync persists the name, not its contents.
    let empty = gs_testfs::temp_create(fs,gs_testfs::DIRECTORY,name,length);
    assert(empty.status == 0);
    assert(gs_testfs::write(fs,empty.handle,"not durable",0).status == 0);
    assert(gs_testfs::publish(fs,gs_testfs::DIRECTORY,name[..length],"journal",error) == 0);
    assert(gs_testfs::sync_directory(fs,gs_testfs::DIRECTORY,error) == 0);
    assert(gs_testfs::crash(fs,0,false) == 0);
    expect_durable(fs,"journal","");
    let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"journal",true);
    assert(reopened.status == 0);
    assert(gs_testfs::write(fs,reopened.handle,"sealed",0).status == 0);
    assert(gs_testfs::sync_file(fs,reopened.handle,error) == 0);
    assert(gs_testfs::unlink(fs,gs_testfs::DIRECTORY,"journal",error) == 0);
    // An unlinked inode remains usable through an owned open handle.
    expect_live(fs,reopened.handle,"sealed");
    assert(gs_testfs::crash(fs,0,false) == 0);
    expect_durable(fs,"journal","sealed");
    assert(gs_testfs::unlink(fs,gs_testfs::DIRECTORY,"journal",error) == 0);
    assert(gs_testfs::sync_directory(fs,gs_testfs::DIRECTORY,error) == 0);
    assert(gs_testfs::crash(fs,0,false) == 0);
    assert(!gs_testfs::exists(fs,"journal",true));
}
fn partial_and_torn_writes() {
    var fs = gs_testfs::VirtualFS {};
    var error = gs_native::Error {};
    assert(gs_testfs::fixture(fs,"abcdefgh") == 0);
    let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(opened.status == 0);
    assert(gs_testfs::arm(fs,0,gs_testfs::OP_WRITE,gs_testfs::PARTIAL_WRITE,3) == 0);
    let partial = gs_testfs::write(fs,opened.handle,"12345678",0);
    assert(partial.status == gs_native::IO && partial.error.code == gs_native::IO && partial.bytes == 3);
    expect_live(fs,opened.handle,"123defgh");
    expect_durable(fs,"main","abcdefgh");
    assert(gs_testfs::crash(fs,2,false) == 0);
    expect_durable(fs,"main","12cdefgh");
    let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(reopened.status == 0);
    assert(gs_testfs::arm(fs,0,gs_testfs::OP_WRITE,gs_testfs::ZERO_WRITE,0) == 0);
    let zero = gs_testfs::write(fs,reopened.handle,"ZZZ",0);
    assert(zero.status == gs_native::IO && zero.bytes == 0);
    expect_live(fs,reopened.handle,"12cdefgh");
    assert(gs_testfs::write(fs,reopened.handle,"ABCDEFGH",0).status == 0);
    assert(gs_testfs::arm(fs,0,gs_testfs::OP_SYNC_FILE,gs_testfs::SYNC_PARTIAL,4) == 0);
    assert(gs_testfs::sync_file(fs,reopened.handle,error) == gs_native::IO);
    assert(gs_testfs::crash(fs,0,false) == 0);
    expect_durable(fs,"main","ABCDefgh");
    // Recovery itself may fail and crash again, preserving only completed syncs.
    let recovery = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(recovery.status == 0);
    assert(gs_testfs::write(fs,recovery.handle,"abcdefgh",0).status == 0);
    assert(gs_testfs::arm(fs,0,gs_testfs::OP_SYNC_FILE,gs_testfs::FAIL_BEFORE,0) == 0);
    assert(gs_testfs::sync_file(fs,recovery.handle,error) == gs_native::IO);
    assert(gs_testfs::crash(fs,0,false) == 0);
    expect_durable(fs,"main","ABCDefgh");
    let recovery_again = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(recovery_again.status == 0);
    assert(gs_testfs::write(fs,recovery_again.handle,"abcdefgh",0).status == 0);
    assert(gs_testfs::sync_file(fs,recovery_again.handle,error) == 0);
    assert(gs_testfs::crash(fs,0,false) == 0);
    expect_durable(fs,"main","abcdefgh");
}
fn uncertain_namespace() {
    var fs = gs_testfs::VirtualFS {};
    var error = gs_native::Error {};
    assert(gs_testfs::fixture(fs,"old") == 0);
    var name: u8[64] = [0;64]; var length: i64 = 0;
    let temp = gs_testfs::temp_create(fs,gs_testfs::DIRECTORY,name,length);
    assert(temp.status == 0);
    assert(gs_testfs::write(fs,temp.handle,"prepared",0).status == 0);
    assert(gs_testfs::sync_file(fs,temp.handle,error) == 0);
    assert(gs_testfs::arm(fs,0,gs_testfs::OP_PUBLISH,gs_testfs::PUBLISH_UNCERTAIN,0) == 0);
    assert(gs_testfs::publish(fs,gs_testfs::DIRECTORY,name[..length],"journal",error) == gs_native::IO);
    assert(gs_testfs::exists(fs,"journal",false));
    assert(gs_testfs::crash(fs,0,true) == 0);
    expect_durable(fs,"journal","prepared");
    assert(gs_testfs::unlink(fs,gs_testfs::DIRECTORY,"journal",error) == 0);
    assert(gs_testfs::arm(fs,0,gs_testfs::OP_SYNC_DIRECTORY,gs_testfs::DIRECTORY_UNCERTAIN,0) == 0);
    assert(gs_testfs::sync_directory(fs,gs_testfs::DIRECTORY,error) == gs_native::IO);
    assert(gs_testfs::crash(fs,0,false) == 0);
    assert(!gs_testfs::exists(fs,"journal",true));
    let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(reopened.status == 0);
    assert(gs_testfs::arm(fs,1,0,gs_testfs::FAIL_AFTER,0) == 0);
    assert(gs_testfs::write(fs,reopened.handle,"new",0).status == 0);
    assert(gs_testfs::sync_file(fs,reopened.handle,error) == gs_native::IO);
    assert(gs_testfs::crash(fs,0,false) == 0);
    expect_durable(fs,"main","new");
}
fn handles_and_limits() {
    var fs = gs_testfs::VirtualFS {};
    var error = gs_native::Error {};
    assert(gs_testfs::fixture(fs,"old") == 0);
    var handles: u64[gs_testfs::MAX_HANDLES] = [0;gs_testfs::MAX_HANDLES];
    for i in gs_testfs::MAX_HANDLES {
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",false);
        assert(opened.status == 0); handles[i] = opened.handle;
    }
    assert(gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true).status == gs_native::EXHAUSTED);
    assert(gs_testfs::write(fs,handles[0],"X",0).status == gs_native::INVALID);
    assert(gs_testfs::truncate(fs,handles[0],1,error) == gs_native::INVALID);
    assert(gs_testfs::close(fs,handles[0],error) == 0 && handles[0] == 0);
    let writable = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(writable.status == 0);
    assert(gs_testfs::write(fs,writable.handle,"X",gs_testfs::MAX_BYTES as u64).status == gs_native::RANGE);
    assert(gs_testfs::truncate(fs,writable.handle,gs_testfs::MAX_BYTES as u64 + 1,error) == gs_native::RANGE);
    assert(gs_testfs::open(fs,2,"main",true).status == gs_native::INVALID);
    assert(gs_testfs::open(fs,gs_testfs::DIRECTORY,"../main",true).status == gs_native::INVALID);
    assert(gs_testfs::crash(fs,0,false) == 0);
    // Fill inode storage with independently named, exclusive owned temporaries.
    var names: u8[gs_testfs::MAX_FILES * 64] = [0;gs_testfs::MAX_FILES * 64];
    var lengths: i64[gs_testfs::MAX_FILES] = [0;gs_testfs::MAX_FILES];
    for i in gs_testfs::MAX_FILES - 2 {
        let temp = gs_testfs::temp_create(fs,gs_testfs::DIRECTORY,names[i * 64..(i + 1) * 64],lengths[i]);
        assert(temp.status == 0);
        for j in i { assert(names[i * 64..i * 64 + lengths[i]] != names[j * 64..j * 64 + lengths[j]]); }
    }
    var name: u8[64] = [0;64]; var length: i64 = 0;
    assert(gs_testfs::temp_create(fs,gs_testfs::DIRECTORY,name,length).status == gs_native::EXHAUSTED);
    assert(gs_testfs::crash(fs,0,false) == 0);
    // Unreachable inode slots are reusable without reviving discarded data.
    let reused = gs_testfs::temp_create(fs,gs_testfs::DIRECTORY,name,length);
    assert(reused.status == 0);
    expect_live(fs,reused.handle,"");
    assert(gs_testfs::write(fs,reused.handle,"X",3).status == 0);
    let zeros: u8[4] = [0,0,0,88];
    expect_live(fs,reused.handle,zeros);
    var info = gs_native::FileInfo {};
    assert(gs_testfs::file_info(fs,reused.handle,info,error) == 0 && info.size == 4 && info.link_count == 1);
}
fn cancellation_and_disarming() {
    var fs = gs_testfs::VirtualFS {};
    var error = gs_native::Error {};
    assert(gs_testfs::fixture(fs,"old") == 0);
    let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    let other = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(opened.status == 0 && other.status == 0);
    assert(gs_testfs::arm_file(fs,0,gs_testfs::OP_WRITE,opened.handle,gs_testfs::CANCEL,0) == 0);
    assert(gs_testfs::write(fs,other.handle,"new",0).status == 0);
    gs_testfs::mask_cancellation(fs,true);
    assert(gs_testfs::write(fs,opened.handle,"NEW",0).status == 0);
    gs_testfs::mask_cancellation(fs,false);
    let cancelled = gs_testfs::write(fs,opened.handle,"bad",0);
    assert(cancelled.status == gs_native::INTERRUPTED && cancelled.cancelled && cancelled.bytes == 0);
    expect_live(fs,opened.handle,"NEW");
    assert(gs_testfs::arm(fs,0,gs_testfs::OP_WRITE,gs_testfs::FAIL_BEFORE,0) == 0);
    gs_testfs::disarm(fs);
    assert(gs_testfs::write(fs,opened.handle,"yes",0).status == 0);
    assert(gs_testfs::sync_file(fs,opened.handle,error) == 0);
    assert(gs_testfs::crash(fs,0,false) == 0);
    expect_durable(fs,"main","yes");
}
fn deterministic_trace() {
    var fs = gs_testfs::VirtualFS {};
    var error = gs_native::Error {};
    assert(gs_testfs::configure_seed(fs,77) == 0);
    assert(gs_testfs::fixture(fs,"old") == 0);
    var bytes: u8[8] = [0;8];
    assert(gs_testfs::random(fs,bytes,error) == 0);
    // Pinned xorshift64 stream, independently calculated from seed 77.
    let expected: u8[8] = [13,43,5,237,254,151,76,182];
    assert(bytes[..] == expected[..]);
    gs_testfs::mask_cancellation(fs,true);
    assert(fs.masked);
    assert(gs_testfs::crash(fs,0,false) == 0 && !fs.masked);
    let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(reopened.status == 0);
    assert(gs_testfs::arm(fs,0,gs_testfs::OP_WRITE,gs_testfs::FAIL_BEFORE,0) == 0);
    assert(gs_testfs::write(fs,reopened.handle,"new",0).status == gs_native::IO);
    let event = fs.trace[fs.trace_length - 1];
    assert(event.operation == gs_testfs::OP_WRITE && event.file == reopened.handle);
    assert(event.offset == 0 && event.length == 3 && event.actual == 0);
    assert(event.status == gs_native::IO && event.seed == 77 && event.crash == 1);
    assert(event.ordinal == fs.operations && event.fault == gs_testfs::FAIL_BEFORE);
    assert(gs_testfs::configure_seed(fs,4) == gs_native::INVALID);
    // Trace capacity is a checked resource, never an out-of-bounds abort.
    var info = gs_native::FileInfo {};
    while fs.trace_length < gs_testfs::MAX_TRACE {
        assert(gs_testfs::file_info(fs,reopened.handle,info,error) == 0);
    }
    assert(gs_testfs::write(fs,reopened.handle,"bad",0).status == gs_native::EXHAUSTED);
    assert(fs.trace_overflow);
    assert(gs_testfs::crash(fs,0,false) == gs_native::EXHAUSTED);
    expect_durable(fs,"main","old");
    assert(fs.crashes == 2);
}
fn main() {
    file_durability();
    namespace_durability();
    partial_and_torn_writes();
    uncertain_namespace();
    handles_and_limits();
    cancellation_and_disarming();
    deterministic_trace();
    print("deterministic virtual filesystem semantics scenarios passed");
}
