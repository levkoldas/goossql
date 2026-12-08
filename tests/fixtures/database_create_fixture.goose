import goossql from "../../src";
import goossql.database_create;
import .backup_fixture;
namespace gs_create_fixture;

// Extends the existing lock-aware bounded model, never native qualification.
// Fault hooks arm the real one-shot model operations, not successful substitutes.
struct Adapter {
    base: gs_backup_fixture::Adapter,
    supported: bool = true, zero_random: bool = false, race_destination: bool = false,
    cancel_after_sync: bool = false, close_failures: u64 = 0, unlink_failures: u64 = 0,
    cleanup_sync_failures: u64 = 0, removed: bool = false
}
fn qualified(a: Adapter&, error: gs_native::Error&) -> bool, i32 {
    let supported, status = a.base.qualified(error); return supported && a.supported, status;
}
fn directory_qualified(a: Adapter&, directory: u64, error: gs_native::Error&) -> bool, i32 {
    let supported, status = a.base.directory_qualified(directory,error); return supported && a.supported, status;
}
fn poll(a: Adapter&) -> i32 { return a.base.poll(); }
fn read(a: Adapter&, file: u64, output: u8[:], offset: u64) -> gs_native::TransferResult { return a.base.read(file,output,offset); }
fn write(a: Adapter&, file: u64, input: const u8[:], offset: u64) -> gs_native::TransferResult { return a.base.write(file,input,offset); }
fn open(a: Adapter&, directory: u64, name: const u8[:], writable: bool) -> gs_native::OpenResult { return a.base.open(directory,name,writable); }
// Exclusive namespace creation must NOT use seed(): unlike fixture insertion,
// this changes only the unsynced namespace and exposes constructor faults.
fn create(a: Adapter&, directory: u64, name: const u8[:]) -> gs_native::OpenResult {
    let fs .= a.base.fs; let mode = gs_testfs::begin(fs,gs_testfs::OP_TEMP,directory,0,name.len as u64);
    if mode < 0 { return gs_native::OpenResult { status: gs_native::EXHAUSTED }; }
    var result = gs_native::OpenResult {};
    let entry = gs_testfs::empty_entry(fs.entries[..]); let inode = gs_testfs::free_inode(fs); let slot = gs_testfs::free_handle(fs);
    if directory != gs_testfs::DIRECTORY || !gs_testfs::valid_name(name) { result.status = gs_native::INVALID; }
    else if mode == gs_testfs::FAIL_BEFORE { result.status = gs_native::IO; }
    else if gs_testfs::lookup(fs.entries[..],name) >= 0 { result.status = gs_native::EXISTS; }
    else if entry < 0 || inode < 0 || slot < 0 || fs.next_handle == 18446744073709551615 || fs.next_inode == 18446744073709551615 {
        result.status = gs_native::EXHAUSTED;
    } else {
        gs_testfs::initialize_inode(fs,inode,false); gs_testfs::put_entry(fs.entries[entry],inode,name);
        if mode != 0 { result.status = gs_native::IO; }
        else { result.handle = gs_testfs::install_handle(fs,slot,inode,true); }
    }
    result.status = gs_testfs::finish(fs,result.status,0); gs_testfs::set_error(result.error,result.status); return result;
}
fn temp_create(a: Adapter&, directory: u64, name: u8[:], length: i64&) -> gs_native::OpenResult { return a.base.temp_create(directory,name,length); }
fn file_info(a: Adapter&, file: u64, info: gs_native::FileInfo&, error: gs_native::Error&) -> i32 { return a.base.file_info(file,info,error); }
fn lock(a: Adapter&, file: u64, error: gs_native::Error&) -> i32 { return a.base.lock(file,error); }
fn close(a: Adapter&, file: u64&, error: gs_native::Error&) -> i32 {
    if a.close_failures != 0 {
        a.close_failures -= 1; assert(gs_testfs::arm(a.base.fs,0,gs_testfs::OP_CLOSE,gs_testfs::FAIL_BEFORE,0) == 0);
    }
    return a.base.close(file,error);
}
fn sync_file(a: Adapter&, file: u64, error: gs_native::Error&) -> i32 {
    let status = a.base.sync_file(file,error);
    let h = gs_testfs::handle_index(a.base.fs,file);
    if status == 0 && a.cancel_after_sync && h >= 0 && a.base.fs.files[a.base.fs.handles[h].inode].owned_temp { a.base.cancelled = true; }
    return status;
}
fn sync_directory(a: Adapter&, directory: u64, error: gs_native::Error&) -> i32 {
    if a.removed && a.cleanup_sync_failures != 0 {
        a.cleanup_sync_failures -= 1; assert(gs_testfs::arm(a.base.fs,0,gs_testfs::OP_SYNC_DIRECTORY,gs_testfs::FAIL_BEFORE,0) == 0);
    }
    return a.base.sync_directory(directory,error);
}
fn unlink(a: Adapter&, directory: u64, name: const u8[:], error: gs_native::Error&) -> i32 {
    if a.unlink_failures != 0 {
        a.unlink_failures -= 1; assert(gs_testfs::arm(a.base.fs,0,gs_testfs::OP_UNLINK,gs_testfs::FAIL_BEFORE,0) == 0);
    }
    let status = a.base.unlink(directory,name,error); if status == 0 { a.removed = true; } return status;
}
fn random(a: Adapter&, output: u8[:], error: gs_native::Error&) -> i32 {
    let status = a.base.random(output,error);
    if status == 0 && a.zero_random { for &byte in output { byte = 0; } }
    return status;
}
fn mask_cancellation(a: Adapter&, masked: bool) { a.base.mask_cancellation(masked); }
fn publish(a: Adapter&, directory: u64, source: const u8[:], destination: const u8[:], error: gs_native::Error&) -> i32 {
    if a.race_destination { a.race_destination = false; assert(gs_testfs::seed(a.base.fs,destination,"unchanged") == 0); }
    return a.base.publish(directory,source,destination,error);
}
fn reset(fs: gs_testfs::VirtualFS&) {
    for &entry in fs.entries { entry = gs_testfs::Entry {}; }
    for &entry in fs.durable_entries { entry = gs_testfs::Entry {}; }
    for &handle in fs.handles { handle = gs_testfs::Handle {}; }
    fs.operations = 0; fs.trace_length = 0; fs.trace_overflow = false; fs.crashes = 0;
    fs.seed = 1; fs.random_state = 1; fs.next_handle = 2; fs.next_inode = 1; fs.next_temp = 1;
    fs.masked = false; fs.fault = gs_testfs::Fault {};
    fs.io = gs_native::IOBudget {};
}
