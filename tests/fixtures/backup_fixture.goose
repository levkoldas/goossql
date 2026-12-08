import goossql from "../../src";
import goossql.backup;
import testfs from "../../validation/model";
import testfs.testfs;
namespace gs_backup_fixture;

// Qualified deterministic model only, never a host-filesystem qualification.
// Lock lookup is bounded O(MAX_HANDLES²); all lock identities use monotonic
// inode/handle IDs. Closing a handle releases only that handle's lock.
struct Lock { handle: u64 = 0, inode: u64 = 0 }
struct Adapter {
    fs: gs_testfs::VirtualFS&, locks: Lock[32] = [Lock {};32],
    calls_left: u64 = 1000000, cancelled: bool = false,
    polls: u64 = 0, cancel_at: u64 = 0
}
struct PollState { polls: u64&, cancel_at: u64&, cancelled: bool&, masked: bool& }
fn poll_state(a: Adapter&) -> PollState {
    return PollState { polls: a.polls, cancel_at: a.cancel_at, cancelled: a.cancelled, masked: a.fs.masked };
}
fn advance_poll(state: PollState&) -> i32 {
    state.polls += 1;
    return if !state.masked && (state.cancelled || (state.cancel_at != 0 && state.polls >= state.cancel_at)) { 1010 } else { 0 };
}
fn poll(a: Adapter&) -> i32 { var state = poll_state(a); return advance_poll(state); }
fn qualified(a: Adapter&, error: gs_native::Error&) -> bool, i32 { return gs_testfs::qualified(a.fs,error); }
fn directory_qualified(a: Adapter&, directory: u64, error: gs_native::Error&) -> bool, i32 {
    return gs_testfs::directory_qualified(a.fs,directory,error);
}
fn transfer(a: Adapter&) -> i32 {
    if a.calls_left == 0 { return gs_native::EXHAUSTED; }
    a.calls_left -= 1;
    return if poll(a) != 0 { gs_native::INTERRUPTED } else { 0 };
}
fn read(a: Adapter&, file: u64, output: u8[:], offset: u64) -> gs_native::TransferResult {
    let status = transfer(a);
    if status != 0 { return gs_native::TransferResult { status: status, cancelled: status == gs_native::INTERRUPTED }; }
    return gs_testfs::read(a.fs,file,output,offset);
}
fn write(a: Adapter&, file: u64, input: const u8[:], offset: u64) -> gs_native::TransferResult {
    let status = transfer(a);
    if status != 0 { return gs_native::TransferResult { status: status, cancelled: status == gs_native::INTERRUPTED }; }
    return gs_testfs::write(a.fs,file,input,offset);
}
fn open(a: Adapter&, directory: u64, name: const u8[:], writable: bool) -> gs_native::OpenResult {
    return gs_testfs::open(a.fs,directory,name,writable);
}
fn create(a: Adapter&, directory: u64, name: const u8[:]) -> gs_native::OpenResult {
    if directory != gs_testfs::DIRECTORY { return gs_native::OpenResult { status: gs_native::INVALID }; }
    let seeded = gs_testfs::seed(a.fs,name,"");
    if seeded != 0 { return gs_native::OpenResult { status: seeded }; }
    return gs_testfs::open(a.fs,directory,name,true);
}
fn temp_create(a: Adapter&, directory: u64, name: u8[:], length: i64&) -> gs_native::OpenResult {
    return gs_testfs::temp_create(a.fs,directory,name,length);
}
fn file_info(a: Adapter&, file: u64, info: gs_native::FileInfo&, error: gs_native::Error&) -> i32 {
    if file == gs_testfs::DIRECTORY { info = gs_native::FileInfo { volume: 1, file_low: 18446744073709551615, link_count: 1 }; return 0; }
    return gs_testfs::file_info(a.fs,file,info,error);
}
fn lock(a: Adapter&, file: u64, error: gs_native::Error&) -> i32 {
    var info = gs_native::FileInfo {}; let status = file_info(a,file,info,error); if status != 0 { return status; }
    for held in a.locks { if held.handle != 0 && held.handle != file && held.inode == info.file_low { return gs_testfs::set_error(error,gs_native::BUSY); } }
    for i in a.locks.len {
        if a.locks[i].handle == file { return 0; }
        if a.locks[i].handle == 0 { a.locks[i] = Lock { file,info.file_low }; return 0; }
    }
    return gs_testfs::set_error(error,gs_native::EXHAUSTED);
}
fn close(a: Adapter&, file: u64&, error: gs_native::Error&) -> i32 {
    let old = file; let status = gs_testfs::close(a.fs,file,error);
    if file == 0 { for i in a.locks.len { if a.locks[i].handle == old { a.locks[i] = Lock {}; } } }
    return status;
}
fn sync_file(a: Adapter&, file: u64, error: gs_native::Error&) -> i32 { return gs_testfs::sync_file(a.fs,file,error); }
fn sync_directory(a: Adapter&, directory: u64, error: gs_native::Error&) -> i32 { return gs_testfs::sync_directory(a.fs,directory,error); }
fn unlink(a: Adapter&, directory: u64, name: const u8[:], error: gs_native::Error&) -> i32 { return gs_testfs::unlink(a.fs,directory,name,error); }
fn random(a: Adapter&, output: u8[:], error: gs_native::Error&) -> i32 { return gs_testfs::random(a.fs,output,error); }
fn mask_cancellation(a: Adapter&, masked: bool) { gs_testfs::mask_cancellation(a.fs,masked); }
fn publish(a: Adapter&, directory: u64, source: const u8[:], destination: const u8[:], error: gs_native::Error&) -> i32 {
    return gs_testfs::publish(a.fs,directory,source,destination,error);
}
fn replace(a: Adapter&, directory: u64, source: const u8[:], destination: const u8[:], error: gs_native::Error&) -> i32 {
    let mode = gs_testfs::begin(a.fs,gs_testfs::OP_PUBLISH,directory,0,0);
    if mode < 0 { return gs_testfs::set_error(error,gs_native::EXHAUSTED); }
    let src = gs_testfs::lookup(a.fs.entries[..],source); let dst = gs_testfs::lookup(a.fs.entries[..],destination);
    var status: i32 = 0;
    if directory != gs_testfs::DIRECTORY || !gs_testfs::valid_name(source) || !gs_testfs::valid_name(destination) { status = gs_native::INVALID; }
    else if mode == gs_testfs::FAIL_BEFORE { status = gs_native::IO; }
    else if src < 0 { status = gs_native::NOT_FOUND; }
    else {
        if dst >= 0 { a.fs.entries[dst].inode = -1; }
        let inode = a.fs.entries[src].inode; gs_testfs::put_entry(a.fs.entries[src],inode,destination);
        if mode != 0 { status = gs_native::IO; }
    }
    return gs_testfs::set_error(error,gs_testfs::finish(a.fs,status,0));
}
fn initial(bytes: u8[:], uuid: u8) {
    let identity = gs_format::Identity { uuid: [uuid;16] }; let contract = gs_format::production_contract();
    assert(gs_format::encode_identity(bytes[..4096],identity,contract) == 0);
    let state = gs_format::State {}; assert(gs_format::encode_state(bytes[4096..8192],state) == 0);
    let header = gs_page::Header { type_id: gs_page::LEAF, page_id: 2, owner_id: 1, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 };
    assert(gs_page::encode_common_header(bytes[8192..],header) == 0);
}
fn source(file: u64, name: const u8[:], uuid: u8, connection_id: u64) -> gs_backup::Source {
    return gs_backup::Source { connection_id: connection_id, directory: gs_testfs::DIRECTORY, file: file, name: name,
        uuid: [uuid;16], sequence: 0, bytes: 12288, contract: gs_format::production_contract(), locks_held: true };
}
struct Verify { calls: u64 = 0, reject: bool = false }
// Real complete verifier for this fixture's empty-catalog database: the state
// names the sole live page, no free pages exist, and the catalog root is empty.
fn verify(adapter: Adapter&, file: u64, manifest: const gs_backup::Manifest&, work: gs_work::Meter&, context: Verify&) -> i32 {
    context.calls += 1; var page: u8[4096] = [0;4096];
    let cancelled = adapter.poll(); if cancelled != 0 { return cancelled; }
    var pure = gs_work::Pure {};
    if !gs_work::spend(work,pure,1,gs_work::uninterrupted) { return work.status; }
    let state_read = gs_backup::exact_read(adapter,file,page,4096,gs_backup::VALIDATION); if state_read.status != 0 { return state_read.status; }
    let state = gs_format::decode_state(page,manifest.file_bytes);
    if state.status != 0 || state.state.page_count != 3 || state.state.catalog_root != 2 || state.state.free_head != gs_page::NULL_PAGE { return 1013; }
    let root_read = gs_backup::exact_read(adapter,file,page,8192,gs_backup::VALIDATION); if root_read.status != 0 { return root_read.status; }
    let checked = gs_tree_page::validate_page(page,2,manifest.source_sequence,gs_page::TREE_CATALOG,1);
    if checked.status != 0 || checked.header.type_id != gs_page::LEAF || checked.header.item_count != 0 ||
        checked.header.auxiliary_zero != gs_page::NULL_PAGE || checked.header.auxiliary_one != gs_page::NULL_PAGE || context.reject { return 1013; }
    return 0;
}
