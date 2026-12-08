import goossql.native;
namespace gs_testfs;

// Deterministic bounded model, not a qualification of any host filesystem.
// Successful file sync commits one inode's bytes/length; directory sync commits
// the whole namespace independently. Crash retention admits only a selected
// per-inode unsynced prefix and optionally the complete unsynced namespace.
// All storage is inline: no host IO, allocation, clocks, or runtime randomness.
// Lookup is O(MAX_ENTRIES * MAX_NAME), handle lookup O(MAX_HANDLES), inode
// reuse O(MAX_FILES * (MAX_ENTRIES + MAX_HANDLES)); transfers/sync O(bytes),
// crash O(MAX_FILES * MAX_BYTES + MAX_ENTRIES + MAX_HANDLES). Bounds below
// turn capacity exhaustion into native statuses, not unchecked indexing.
const DIRECTORY: u64 = 1;
const MAX_FILES: i64 = 8;
const MAX_BYTES: i64 = 131072;
const MAX_ENTRIES: i64 = 16;
const MAX_HANDLES: i64 = 32;
const MAX_NAME: i64 = 64;
const MAX_TRACE: i64 = 4096;
const OP_QUALIFIED: i32 = 1;
const OP_READ: i32 = 2;
const OP_WRITE: i32 = 3;
const OP_OPEN: i32 = 4;
const OP_TEMP: i32 = 5;
const OP_CLOSE: i32 = 6;
const OP_INFO: i32 = 7;
const OP_SYNC_FILE: i32 = 8;
const OP_SYNC_DIRECTORY: i32 = 9;
const OP_TRUNCATE: i32 = 10;
const OP_PUBLISH: i32 = 11;
const OP_UNLINK: i32 = 12;
const OP_RANDOM: i32 = 13;
const OP_MASK: i32 = 14;
const OP_CRASH: i32 = 15;
const FAIL_BEFORE: i32 = 1;
const FAIL_AFTER: i32 = 2;
const PARTIAL_WRITE: i32 = 3;
const ZERO_WRITE: i32 = 4;
const SYNC_PARTIAL: i32 = 5;
const PUBLISH_UNCERTAIN: i32 = 6;
const DIRECTORY_UNCERTAIN: i32 = 7;
const CANCEL: i32 = 8;
const CANCEL_AT_SYNC: i32 = 9;
const SHORT_THEN_ENOSPC: i32 = 10;
const LINUX_ENOSPC: u32 = 28;

struct Inode {
    used: bool = false, identity: u64 = 0, owned_temp: bool = false,
    bytes: u8[MAX_BYTES] = [0;MAX_BYTES], durable: u8[MAX_BYTES] = [0;MAX_BYTES],
    length: u64 = 0, durable_length: u64 = 0
}
struct Entry { inode: i64 = -1, length: i64 = 0, name: u8[MAX_NAME] = [0;MAX_NAME] }
struct Handle { token: u64 = 0, inode: i64 = -1, writable: bool = false }
struct Event {
    operation: i32 = 0, file: u64 = 0, offset: u64 = 0, length: u64 = 0,
    actual: u64 = 0, status: i32 = 0, seed: u64 = 0, crash: u64 = 0,
    ordinal: u64 = 0, fault: i32 = 0
}
struct Fault { at: u64 = 0, operation: i32 = 0, mode: i32 = 0, prefix: u64 = 0, file: u64 = 0, remaining: u64 = 0 }
root struct VirtualFS {
    files: Inode[MAX_FILES] = [Inode {};MAX_FILES],
    entries: Entry[MAX_ENTRIES] = [Entry {};MAX_ENTRIES],
    durable_entries: Entry[MAX_ENTRIES] = [Entry {};MAX_ENTRIES],
    handles: Handle[MAX_HANDLES] = [Handle {};MAX_HANDLES],
    trace: Event[MAX_TRACE] = [Event {};MAX_TRACE], trace_length: i64 = 0,
    trace_overflow: bool = false, operations: u64 = 0, crashes: u64 = 0,
    seed: u64 = 1, random_state: u64 = 1, next_handle: u64 = 2,
    next_inode: u64 = 1, next_temp: u64 = 1, masked: bool = false,
    cancel_pending: bool = false,
    fault: Fault = Fault {},
    io: gs_native::IOBudget = gs_native::IOBudget {}
}

fn set_error(error: gs_native::Error&, status: i32) -> i32 {
    error = gs_native::Error { code: status };
    return status;
}
fn valid_name(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > MAX_NAME { return false; }
    if name == "." || name == ".." { return false; }
    for byte in name { if byte == 0 || byte == 47 || byte == 92 { return false; } }
    return true;
}
fn lookup(entries: const Entry[:], name: const u8[:]) -> i64 {
    for i in entries.len {
        if entries[i].inode < 0 || entries[i].length != name.len { continue; }
        var equal = true;
        for j in name.len { if entries[i].name[j] != name[j] { equal = false; } }
        if equal { return i; }
    }
    return -1;
}
fn empty_entry(entries: const Entry[:]) -> i64 {
    for i in entries.len { if entries[i].inode < 0 { return i; } }
    return -1;
}
fn put_entry(entry: Entry&, inode: i64, name: const u8[:]) {
    entry.inode = inode; entry.length = name.len;
    for i in name.len { entry.name[i] = name[i]; }
}
fn handle_index(fs: const VirtualFS&, token: u64) -> i64 {
    if token < 2 { return -1; }
    for i in MAX_HANDLES { if fs.handles[i].token == token { return i; } }
    return -1;
}
fn free_handle(fs: const VirtualFS&) -> i64 {
    for i in MAX_HANDLES { if fs.handles[i].token == 0 { return i; } }
    return -1;
}
fn free_inode(fs: const VirtualFS&) -> i64 {
    for i in MAX_FILES {
        var referenced = false;
        for entry in fs.entries { if entry.inode == i { referenced = true; } }
        for entry in fs.durable_entries { if entry.inode == i { referenced = true; } }
        for h in fs.handles { if h.token != 0 && h.inode == i { referenced = true; } }
        if !referenced { return i; }
    }
    return -1;
}
fn install_handle(fs: VirtualFS&, slot: i64, inode: i64, writable: bool) -> u64 {
    let token = fs.next_handle; fs.next_handle += 1;
    fs.handles[slot] = Handle { token, inode, writable };
    return token;
}
fn initialize_inode(fs: VirtualFS&, index: i64, owned: bool) {
    fs.files[index].used = true; fs.files[index].identity = fs.next_inode;
    fs.next_inode += 1; fs.files[index].owned_temp = owned;
    fs.files[index].length = 0; fs.files[index].durable_length = 0;
}
// after=0 targets the next matching operation; nonmatching operations still
// advance the ordinal. Repeated matching faults survive until consumed/disarmed.
fn arm(fs: VirtualFS&, after: u64, operation: i32, mode: i32, prefix: u64, times: u64 = 1) -> i32 {
    if operation < 0 || operation > OP_RANDOM || mode < FAIL_BEFORE || mode > SHORT_THEN_ENOSPC || times == 0 { return gs_native::INVALID; }
    if after >= 18446744073709551615 - fs.operations { return gs_native::RANGE; }
    if mode == PARTIAL_WRITE || mode == ZERO_WRITE || mode == SHORT_THEN_ENOSPC {
        if operation != OP_WRITE { return gs_native::INVALID; }
    }
    if mode == SYNC_PARTIAL && operation != OP_SYNC_FILE { return gs_native::INVALID; }
    if mode == PUBLISH_UNCERTAIN && operation != OP_PUBLISH { return gs_native::INVALID; }
    if mode == DIRECTORY_UNCERTAIN && operation != OP_SYNC_DIRECTORY { return gs_native::INVALID; }
    if mode == CANCEL && operation != OP_READ && operation != OP_WRITE { return gs_native::INVALID; }
    if mode == CANCEL_AT_SYNC && operation != OP_SYNC_FILE { return gs_native::INVALID; }
    fs.fault = Fault { at: fs.operations + after + 1, operation: operation, mode: mode, prefix: prefix, remaining: times };
    return gs_native::OK;
}
fn arm_file(fs: VirtualFS&, after: u64, operation: i32, file: u64, mode: i32, prefix: u64, times: u64 = 1) -> i32 {
    let status = arm(fs,after,operation,mode,prefix,times);
    if status == gs_native::OK { fs.fault.file = file; }
    return status;
}
fn disarm(fs: VirtualFS&) { fs.fault = Fault {}; }
fn begin(fs: VirtualFS&, operation: i32, file: u64, offset: u64, length: u64) -> i32 {
    if fs.trace_length >= MAX_TRACE || fs.operations == 18446744073709551615 {
        fs.trace_overflow = true; return -1;
    }
    fs.operations += 1;
    var mode: i32 = 0;
    if operation <= OP_RANDOM && fs.fault.at != 0 && fs.operations >= fs.fault.at &&
        (fs.fault.operation == 0 || fs.fault.operation == operation) &&
        (fs.fault.file == 0 || fs.fault.file == file) && !(fs.fault.mode == CANCEL && fs.masked) {
        mode = fs.fault.mode; fs.fault.remaining -= 1;
        if fs.fault.remaining == 0 { fs.fault.at = 0; }
    }
    fs.trace[fs.trace_length] = Event { operation, file, offset, length, 0, 0, fs.seed, fs.crashes, fs.operations, mode };
    fs.trace_length += 1;
    return mode;
}
fn finish(fs: VirtualFS&, status: i32, actual: u64) -> i32 {
    fs.trace[fs.trace_length - 1].status = status;
    fs.trace[fs.trace_length - 1].actual = actual;
    return status;
}
fn qualified(fs: VirtualFS&, error: gs_native::Error&) -> bool, i32 {
    let mode = begin(fs,OP_QUALIFIED,0,0,0);
    var status = gs_native::OK;
    if mode < 0 { status = gs_native::EXHAUSTED; }
    else { status = finish(fs,if mode != 0 { gs_native::IO } else { gs_native::OK },0); }
    set_error(error,status);
    return status == gs_native::OK, status;
}
fn directory_qualified(fs: VirtualFS&, directory: u64, error: gs_native::Error&) -> bool, i32 {
    return qualified(fs,error);
}
fn open(fs: VirtualFS&, directory: u64, name: const u8[:], writable: bool) -> gs_native::OpenResult {
    let mode = begin(fs,OP_OPEN,directory,0,name.len as u64);
    if mode < 0 { return gs_native::OpenResult { status: gs_native::EXHAUSTED, error: gs_native::Error { code: gs_native::EXHAUSTED } }; }
    var result = gs_native::OpenResult {};
    let entry = lookup(fs.entries[..],name); let slot = free_handle(fs);
    if directory != DIRECTORY || !valid_name(name) { result.status = gs_native::INVALID; }
    else if mode == FAIL_BEFORE { result.status = gs_native::IO; }
    else if entry < 0 { result.status = gs_native::NOT_FOUND; }
    else if slot < 0 || fs.next_handle == 18446744073709551615 { result.status = gs_native::EXHAUSTED; }
    else if mode == FAIL_AFTER { result.status = gs_native::IO; }
    else { result.handle = install_handle(fs,slot,fs.entries[entry].inode,writable); }
    result.status = finish(fs,result.status,0); set_error(result.error,result.status); return result;
}
fn temp_create(fs: VirtualFS&, directory: u64, name: u8[:], length: i64&) -> gs_native::OpenResult {
    let mode = begin(fs,OP_TEMP,directory,0,0);
    length = 0;
    if mode < 0 { return gs_native::OpenResult { status: gs_native::EXHAUSTED, error: gs_native::Error { code: gs_native::EXHAUSTED } }; }
    var result = gs_native::OpenResult {};
    let entry = empty_entry(fs.entries[..]); let inode = free_inode(fs); let slot = free_handle(fs);
    if directory != DIRECTORY { result.status = gs_native::INVALID; }
    else if name.len < 41 { result.status = gs_native::RANGE; }
    else if mode == FAIL_BEFORE { result.status = gs_native::IO; }
    else if entry < 0 || inode < 0 || slot < 0 || fs.next_temp == 18446744073709551615 || fs.next_handle == 18446744073709551615 || fs.next_inode == 18446744073709551615 { result.status = gs_native::EXHAUSTED; }
    else {
        var candidate: u8[24] = [0;24]; let prefix = ".gs.tmp."; let digits = "0123456789abcdef";
        var collision = true;
        while collision && fs.next_temp != 18446744073709551615 {
            for i in 8 { candidate[i] = prefix[i]; }
            for i in 16 { candidate[8 + i] = digits[((fs.next_temp >> ((15 - i) * 4)) & 15) as i64]; }
            fs.next_temp += 1; collision = lookup(fs.entries[..],candidate) >= 0;
        }
        if collision { result.status = gs_native::EXHAUSTED; }
        else {
            initialize_inode(fs,inode,true); put_entry(fs.entries[entry],inode,candidate);
            for i in 24 { name[i] = candidate[i]; } length = 24;
            if mode == FAIL_AFTER { result.status = gs_native::IO; }
            else { result.handle = install_handle(fs,slot,inode,true); }
        }
    }
    result.status = finish(fs,result.status,0); set_error(result.error,result.status); return result;
}
fn close(fs: VirtualFS&, token: u64&, error: gs_native::Error&) -> i32 {
    let mode = begin(fs,OP_CLOSE,token,0,0);
    if mode < 0 { return set_error(error,gs_native::EXHAUSTED); }
    let h = handle_index(fs,token); var status = gs_native::OK;
    if h < 0 { status = gs_native::INVALID; }
    else if mode == FAIL_BEFORE { status = gs_native::IO; }
    else { fs.handles[h].token = 0; token = 0; if mode != 0 { status = gs_native::IO; } }
    return set_error(error,finish(fs,status,0));
}
fn read(fs: VirtualFS&, token: u64, output: u8[:], offset: u64) -> gs_native::TransferResult {
    let mode = begin(fs,OP_READ,token,offset,output.len as u64);
    if mode < 0 { return gs_native::TransferResult { status: gs_native::EXHAUSTED, error: gs_native::Error { code: gs_native::EXHAUSTED } }; }
    var result = gs_native::TransferResult {}; let h = handle_index(fs,token);
    if h < 0 { result.status = gs_native::INVALID; }
    else if offset > MAX_BYTES as u64 || output.len as u64 > MAX_BYTES as u64 - offset { result.status = gs_native::RANGE; }
    else if mode == FAIL_BEFORE { result.status = gs_native::IO; }
    else if mode == CANCEL || (fs.cancel_pending && !fs.masked) { result.status = gs_native::INTERRUPTED; result.cancelled = true; }
    else {
        let inode = fs.handles[h].inode;
        if offset < fs.files[inode].length {
            result.bytes = fs.files[inode].length - offset;
            if result.bytes > output.len as u64 { result.bytes = output.len as u64; }
            for i in result.bytes as i64 { output[i] = fs.files[inode].bytes[offset as i64 + i]; }
        }
        if mode != 0 { result.status = gs_native::IO; }
    }
    gs_work::count(fs.io.native_read_bytes,result.bytes);
    result.status = finish(fs,result.status,result.bytes); set_error(result.error,result.status); return result;
}
fn write(fs: VirtualFS&, token: u64, input: const u8[:], offset: u64) -> gs_native::TransferResult {
    let mode = begin(fs,OP_WRITE,token,offset,input.len as u64);
    if mode < 0 { return gs_native::TransferResult { status: gs_native::EXHAUSTED, error: gs_native::Error { code: gs_native::EXHAUSTED } }; }
    var result = gs_native::TransferResult {}; let h = handle_index(fs,token);
    if h < 0 { result.status = gs_native::INVALID; }
    else if !fs.handles[h].writable { result.status = gs_native::INVALID; }
    else if offset > MAX_BYTES as u64 || input.len as u64 > MAX_BYTES as u64 - offset { result.status = gs_native::RANGE; }
    else if mode == FAIL_BEFORE || mode == ZERO_WRITE { result.status = gs_native::IO; }
    else if mode == CANCEL || (fs.cancel_pending && !fs.masked) { result.status = gs_native::INTERRUPTED; result.cancelled = true; }
    else {
        let inode = fs.handles[h].inode; result.bytes = input.len as u64;
        if (mode == PARTIAL_WRITE || mode == SHORT_THEN_ENOSPC) && fs.fault.prefix < result.bytes {
            result.bytes = fs.fault.prefix;
        }
        if result.bytes != 0 {
            var gap = fs.files[inode].length;
            while gap < offset { fs.files[inode].bytes[gap as i64] = 0; gap += 1; }
            for i in result.bytes as i64 { fs.files[inode].bytes[offset as i64 + i] = input[i]; }
            if offset + result.bytes > fs.files[inode].length { fs.files[inode].length = offset + result.bytes; }
        }
        if mode != 0 { result.status = gs_native::IO; }
    }
    gs_work::count(fs.io.native_write_bytes,result.bytes);
    result.status = finish(fs,result.status,result.bytes); set_error(result.error,result.status);
    // The adapter observes the combined result of its positioned loop; the
    // Linux interposer separately checks the two native transfer boundaries.
    if result.status == gs_native::IO && mode == SHORT_THEN_ENOSPC { result.error.platform_code = LINUX_ENOSPC; }
    return result;
}
fn write_journal(fs: VirtualFS&, token: u64, input: const u8[:], offset: u64) -> gs_native::TransferResult {
    let transfer = write(fs,token,input,offset);
    gs_work::count(fs.io.journal_bytes_written,transfer.bytes);
    return transfer;
}
fn file_info(fs: VirtualFS&, token: u64, out: gs_native::FileInfo&, error: gs_native::Error&) -> i32 {
    let mode = begin(fs,OP_INFO,token,0,0);
    if mode < 0 { return set_error(error,gs_native::EXHAUSTED); }
    let h = handle_index(fs,token); var status = gs_native::OK;
    if h < 0 { status = gs_native::INVALID; }
    else if mode != 0 { status = gs_native::IO; }
    else {
        let inode = fs.handles[h].inode; var links: u64 = 0;
        for entry in fs.entries { if entry.inode == inode { links += 1; } }
        out = gs_native::FileInfo { volume: 1, file_low: fs.files[inode].identity, link_count: links, size: fs.files[inode].length };
    }
    return set_error(error,finish(fs,status,0));
}
fn commit_file(fs: VirtualFS&, inode: i64, prefix: u64) {
    var count = fs.files[inode].length; if count > prefix { count = prefix; }
    for i in count as i64 { fs.files[inode].durable[i] = fs.files[inode].bytes[i]; }
    if prefix >= fs.files[inode].length { fs.files[inode].durable_length = fs.files[inode].length; }
    else if count > fs.files[inode].durable_length { fs.files[inode].durable_length = count; }
}
fn sync_file(fs: VirtualFS&, token: u64, error: gs_native::Error&) -> i32 {
    let mode = begin(fs,OP_SYNC_FILE,token,0,0);
    if mode < 0 { return set_error(error,gs_native::EXHAUSTED); }
    gs_work::count(fs.io.sync_operations);
    let h = handle_index(fs,token); var status = gs_native::OK;
    if h < 0 { status = gs_native::INVALID; }
    else if mode == FAIL_BEFORE { status = gs_native::IO; }
    else {
        // The positioned transfer would observe the request when unmasked;
        // file sync itself does not translate it into an I/O failure.
        if mode == CANCEL_AT_SYNC { fs.cancel_pending = true; }
        commit_file(fs,fs.handles[h].inode,if mode == SYNC_PARTIAL { fs.fault.prefix } else { MAX_BYTES as u64 });
        if mode != 0 && mode != CANCEL_AT_SYNC { status = gs_native::IO; }
    }
    return set_error(error,finish(fs,status,0));
}
fn sync_directory(fs: VirtualFS&, directory: u64, error: gs_native::Error&) -> i32 {
    let mode = begin(fs,OP_SYNC_DIRECTORY,directory,0,0);
    if mode < 0 { return set_error(error,gs_native::EXHAUSTED); }
    gs_work::count(fs.io.sync_operations);
    var status = gs_native::OK;
    if directory != DIRECTORY { status = gs_native::INVALID; }
    else if mode == FAIL_BEFORE { status = gs_native::IO; }
    else {
        for i in MAX_ENTRIES { fs.durable_entries[i] = fs.entries[i]; }
        if mode != 0 { status = gs_native::IO; }
    }
    return set_error(error,finish(fs,status,0));
}
fn truncate(fs: VirtualFS&, token: u64, length: u64, error: gs_native::Error&) -> i32 {
    let mode = begin(fs,OP_TRUNCATE,token,0,length);
    if mode < 0 { return set_error(error,gs_native::EXHAUSTED); }
    let h = handle_index(fs,token); var status = gs_native::OK;
    if h < 0 { status = gs_native::INVALID; }
    else if !fs.handles[h].writable { status = gs_native::INVALID; }
    else if length > MAX_BYTES as u64 { status = gs_native::RANGE; }
    else if mode == FAIL_BEFORE { status = gs_native::IO; }
    else {
        let inode = fs.handles[h].inode; var cursor = fs.files[inode].length;
        while cursor < length { fs.files[inode].bytes[cursor as i64] = 0; cursor += 1; }
        fs.files[inode].length = length; if mode != 0 { status = gs_native::IO; }
    }
    return set_error(error,finish(fs,status,0));
}
fn publish(fs: VirtualFS&, directory: u64, source: const u8[:], destination: const u8[:], error: gs_native::Error&) -> i32 {
    let mode = begin(fs,OP_PUBLISH,directory,0,0);
    if mode < 0 { return set_error(error,gs_native::EXHAUSTED); }
    let src = lookup(fs.entries[..],source); let dst = lookup(fs.entries[..],destination); var status = gs_native::OK;
    if directory != DIRECTORY || !valid_name(source) || !valid_name(destination) { status = gs_native::INVALID; }
    else if mode == FAIL_BEFORE { status = gs_native::IO; }
    else if src < 0 { status = gs_native::NOT_FOUND; }
    else if dst >= 0 { status = gs_native::EXISTS; }
    else {
        let inode = fs.entries[src].inode; put_entry(fs.entries[src],inode,destination);
        if mode != 0 { status = gs_native::IO; }
    }
    return set_error(error,finish(fs,status,0));
}
fn unlink(fs: VirtualFS&, directory: u64, name: const u8[:], error: gs_native::Error&) -> i32 {
    let mode = begin(fs,OP_UNLINK,directory,0,name.len as u64);
    if mode < 0 { return set_error(error,gs_native::EXHAUSTED); }
    let entry = lookup(fs.entries[..],name); var status = gs_native::OK;
    if directory != DIRECTORY || !valid_name(name) { status = gs_native::INVALID; }
    else if mode == FAIL_BEFORE { status = gs_native::IO; }
    else if entry < 0 { status = gs_native::NOT_FOUND; }
    else { fs.entries[entry].inode = -1; if mode != 0 { status = gs_native::IO; } }
    return set_error(error,finish(fs,status,0));
}
// Marsaglia, Xorshift RNGs (2003), https://www.jstatsoft.org/v008/i14.
// This reproducible stream is intentionally not cryptographic randomness.
fn random(fs: VirtualFS&, output: u8[:], error: gs_native::Error&) -> i32 {
    let mode = begin(fs,OP_RANDOM,0,0,output.len as u64);
    if mode < 0 { return set_error(error,gs_native::EXHAUSTED); }
    var status = gs_native::OK;
    if mode == FAIL_BEFORE { status = gs_native::IO; }
    else {
        for &byte in output {
            fs.random_state ^= fs.random_state << 13; fs.random_state ^= fs.random_state >> 7; fs.random_state ^= fs.random_state << 17;
            byte = fs.random_state as! u8;
        }
        if mode != 0 { status = gs_native::IO; }
    }
    return set_error(error,finish(fs,status,if mode == FAIL_BEFORE { 0 } else { output.len as u64 }));
}
fn mask_cancellation(fs: VirtualFS&, masked: bool) {
    let mode = begin(fs,OP_MASK,0,0,if masked { 1 } else { 0 });
    fs.masked = masked;
    if mode >= 0 { finish(fs,gs_native::OK,0); }
}
// Fixtures/inspection deliberately bypass fault scheduling and do not hide IO
// failures in the adapter. Configure seed before the first adapter operation.
fn configure_seed(fs: VirtualFS&, seed: u64) -> i32 {
    if fs.operations != 0 { return gs_native::INVALID; }
    fs.seed = seed; fs.random_state = (if seed == 0 { 1 } else { seed }); return gs_native::OK;
}
fn seed(fs: VirtualFS&, name: const u8[:], bytes: const u8[:]) -> i32 {
    if !valid_name(name) { return gs_native::INVALID; }
    if bytes.len > MAX_BYTES { return gs_native::RANGE; }
    if lookup(fs.entries[..],name) >= 0 || lookup(fs.durable_entries[..],name) >= 0 { return gs_native::EXISTS; }
    let entry = empty_entry(fs.entries[..]); let durable_entry = empty_entry(fs.durable_entries[..]); let inode = free_inode(fs);
    if entry < 0 || durable_entry < 0 || inode < 0 || fs.next_inode == 18446744073709551615 { return gs_native::EXHAUSTED; }
    initialize_inode(fs,inode,false);
    for i in bytes.len { fs.files[inode].bytes[i] = bytes[i]; fs.files[inode].durable[i] = bytes[i]; }
    fs.files[inode].length = bytes.len as u64; fs.files[inode].durable_length = bytes.len as u64;
    put_entry(fs.entries[entry],inode,name); put_entry(fs.durable_entries[durable_entry],inode,name); return gs_native::OK;
}
fn fixture(fs: VirtualFS&, main_bytes: const u8[:]) -> i32 {
    if lookup(fs.entries[..],"main") >= 0 || lookup(fs.entries[..],"lock") >= 0 || lookup(fs.durable_entries[..],"main") >= 0 || lookup(fs.durable_entries[..],"lock") >= 0 { return gs_native::EXISTS; }
    var available: i64 = 0;
    for i in MAX_FILES {
        var referenced = false;
        for entry in fs.entries { if entry.inode == i { referenced = true; } }
        for entry in fs.durable_entries { if entry.inode == i { referenced = true; } }
        for h in fs.handles { if h.token != 0 && h.inode == i { referenced = true; } }
        if !referenced { available += 1; }
    }
    var entries: i64 = 0; var durable_entries: i64 = 0;
    for entry in fs.entries { if entry.inode < 0 { entries += 1; } }
    for entry in fs.durable_entries { if entry.inode < 0 { durable_entries += 1; } }
    if main_bytes.len > MAX_BYTES { return gs_native::RANGE; }
    if available < 2 || entries < 2 || durable_entries < 2 || fs.next_inode >= 18446744073709551614 { return gs_native::EXHAUSTED; }
    let status = seed(fs,"main",main_bytes); if status != 0 { return status; }
    return seed(fs,"lock","");
}
fn exists(fs: const VirtualFS&, name: const u8[:], durable: bool) -> bool {
    if durable { return lookup(fs.durable_entries[..],name) >= 0; }
    return lookup(fs.entries[..],name) >= 0;
}
fn durable_read(fs: const VirtualFS&, name: const u8[:], output: u8[:], offset: u64) -> gs_native::TransferResult {
    let entry = lookup(fs.durable_entries[..],name);
    if !valid_name(name) { return gs_native::TransferResult { status: gs_native::INVALID, error: gs_native::Error { code: gs_native::INVALID } }; }
    if entry < 0 { return gs_native::TransferResult { status: gs_native::NOT_FOUND, error: gs_native::Error { code: gs_native::NOT_FOUND } }; }
    if offset > MAX_BYTES as u64 || output.len as u64 > MAX_BYTES as u64 - offset { return gs_native::TransferResult { status: gs_native::RANGE, error: gs_native::Error { code: gs_native::RANGE } }; }
    let inode = fs.durable_entries[entry].inode; var count: u64 = 0;
    if offset < fs.files[inode].durable_length { count = fs.files[inode].durable_length - offset; }
    if count > output.len as u64 { count = output.len as u64; }
    for i in count as i64 { output[i] = fs.files[inode].durable[offset as i64 + i]; }
    return gs_native::TransferResult { bytes: count };
}
fn durable_length(fs: const VirtualFS&, name: const u8[:]) -> u64, i32 {
    let entry = lookup(fs.durable_entries[..],name);
    if !valid_name(name) { return 0, gs_native::INVALID; }
    if entry < 0 { return 0, gs_native::NOT_FOUND; }
    return fs.files[fs.durable_entries[entry].inode].durable_length, gs_native::OK;
}
// Crash invalidates all handles, never resets the fault ordinal/PRNG/trace, and
// can be called repeatedly during recovery. retain_bytes=0 discards all dirty
// file state; >0 retains an allowed prefix independently of directory retention.
fn crash(fs: VirtualFS&, retain_bytes: u64, retain_directory: bool) -> i32 {
    if retain_bytes > MAX_BYTES as u64 || fs.crashes == 18446744073709551615 { return gs_native::RANGE; }
    let mode = begin(fs,OP_CRASH,DIRECTORY,retain_bytes,if retain_directory { 1 } else { 0 });
    fs.crashes += 1;
    for i in MAX_FILES {
        if retain_bytes != 0 { commit_file(fs,i,retain_bytes); }
        fs.files[i].length = fs.files[i].durable_length;
        for j in fs.files[i].durable_length as i64 { fs.files[i].bytes[j] = fs.files[i].durable[j]; }
    }
    for i in MAX_ENTRIES {
        if retain_directory { fs.durable_entries[i] = fs.entries[i]; }
        fs.entries[i] = fs.durable_entries[i];
    }
    for &h in fs.handles { h.token = 0; }
    fs.masked = false; fs.cancel_pending = false;
    if mode < 0 { return gs_native::EXHAUSTED; }
    return finish(fs,gs_native::OK,0);
}
