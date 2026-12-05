import .temporary_native;
import .spill_format;
import .vector_pool;
namespace gs_temporary;

// PDF §22: host selects an already opened parent; SQL never supplies paths.
// Manifest and data use one checked envelope. The manifest itself is the live
// exclusive lock, held through removal. A crash between exclusive create and
// manifest append intentionally leaks an unprovable file, never prefix-deletes.
// Ordinary cleanup uses its exact in-memory ownership list; crash cleanup uses
// checked identity records, an inactive lock and a complete namespace preflight.
// Metadata backing stays retained/charged for the owning RunPool's lifetime.
// Native cleanup ends file ownership; the fixed Run lease remains live until
// release_run. Scope-ordered retirement returns backing and accounting together.
const ROOT_CHARGE: u64 = 4096;
const FILE_CHARGE: u64 = 512;
const QUOTA_CHARGE: u64 = 128;
// Reserve directory + manifest + one transient probe/enumerator per run.
// Keeping cleanup credit separate from data files prevents quota deadlocks.
const RUN_DESCRIPTORS: u64 = 3;
const DEFAULT_DESCRIPTORS: u64 = 128;
const MANIFEST_BYTES: i64 = 224;
const ENTRY_BYTES: i64 = 160;
const BUSY: i32 = 1007;
const IO: i32 = 1012;
const LIMIT: i32 = 1011;
const CORRUPT: i32 = 1013;
const MISUSE: i32 = 1016;
struct Quota {
    identity: u64 = 0, limit: u64 = 0, used: u64 = 0,
    descriptor_limit: u64 = 0, descriptor_used: u64 = 0,
    owner: gs_memory::Handle = gs_memory::Handle {}, charged: bool = false, metadata_live: bool = false
}
struct File {
    active: bool = false, generation: u64 = 1, id: u64 = 0,
    handle: u64 = 0, bytes: u64 = 0, sealed: bool = false, poisoned: bool = false, identified: bool = false,
    descriptor_credit: bool = false,
    identity: gs_native::FileInfo = gs_native::FileInfo {}
}
struct Handle { index: i64 = -1, generation: u64 = 0 }
struct Result {
    status: i32 = 0, native_status: i32 = 0, error: gs_native::Error = gs_native::Error {},
    secondary: i32 = 0, secondary_native_status: i32 = 0,
    secondary_error: gs_native::Error = gs_native::Error {}, file: Handle = Handle {},
    subcode: u32 = 0, required: u64 = 0, available: u64 = 0,
    // Preserve the entire secondary close, including its own reconciliation
    // error, when a preceding identity/validation error is already primary.
    cleanup: gs_native_budget::Result = gs_native_budget::Result {}
}
struct Run {
    charged: bool = false, metadata_live: bool = false, active: bool = false, owns_directory: bool = false,
    recovering: bool = false, trusted: bool = false, recovery_accounted: bool = false,
    recovery_locked: bool = false, header_checked: bool = false,
    directory_identified: bool = false, manifest_identified: bool = false,
    manifest_removed: bool = false, directory_removed: bool = false,
    writable: bool = false, owner: gs_memory::Handle = gs_memory::Handle {},
    quota: u64 = 0, parent: u64 = 0, directory: u64 = 0, manifest: u64 = 0, probe: u64 = 0,
    nonce: u8[16] = [0;16], name: u8[36] = [0;36],
    identity: gs_native::FileInfo = gs_native::FileInfo {},
    manifest_identity: gs_native::FileInfo = gs_native::FileInfo {},
    next_id: u64 = 0, manifest_bytes: u64 = 0, metadata_bytes: u64 = 0,
    descriptor_credits: u64 = 0,
    recovery_scan: u64 = 0, recovery_delete: u64 = 0, recovery_bytes: u64 = 0,
    scratch: u8[224] = [0;224], entry_name: u8[1024] = [0;1024],
    files: File[:], files_vector: gs_vector_pool::Vector<File>,
    files_receipts: gs_vector_pool::Receipts&, file_generation: u64&
}
// Persistent runs share typed file capacity, not native handles or quotas.
// Power-of-two regions give amortized O(1) file append, O(length) relocation,
// allocation-free finalization, and O(retained chunks) physical teardown.
const POOL_CHARGE: u64 = gs_vector_pool::ROOT_CHARGE;
struct RunSlot {
    generation: u64 = 0, active: bool = false, next_free: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {}, charge_owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    files: gs_vector_pool::Region = gs_vector_pool::Region {}
}
root struct RunPool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false,
    free_slot: i64 = -1, next_generation: u64 = 1, next_file_generation: u64 = 2,
    storage: gs_vector_pool::Storage<File> = gs_vector_pool::Storage<File> {},
    index: gs_vector_pool::Index<File> = gs_vector_pool::Index<File> {}, registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    slots: RunSlot[>..] = [], runs: Run[>..] = []
}
root struct RunAccounting {
    files: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}, slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}
}
struct RunHandle { pool: u64 = 0, index: i64 = -1, generation: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {} }
struct RunAllocation { status: i32 = 0, handle: RunHandle = RunHandle {} }
// The upper half of invocation IDs belongs to standalone temporary owners.
// SQL execution cursors use the lower half, including successive cursors of one mutation.
const EXTERNAL_INVOCATION_BASE: u64 = 9223372036854775808;
fn external_invocation(h: RunHandle) -> u64 { return EXTERNAL_INVOCATION_BASE + h.generation; }
fn init_pool(p: RunPool&, a: RunAccounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || identity > 9223372036854775807 ||
       gs_memory::connection_index(b,owner) < 0 { return MISUSE; }
    var admitted = gs_memory::reserve(b,owner,gs_memory::METADATA,POOL_CHARGE,0);
    if admitted.status != 0 { return admitted.status; }
    let status = gs_memory::commit(b,admitted.handle);
    if status != 0 { return status; }
    p.identity = identity; p.broker = b.identity;
    a.slots.identity = identity * 2 + 1; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner);
    let lane = gs_vector_pool::lane(p.storage,p.index,p.registry);
    let initialized = gs_vector_pool::init(lane,a.files,b,owner,identity * 2,FILE_CHARGE,gs_memory::METADATA);
    if initialized != 0 { return initialized; }
    p.ready = true; return 0;
}
fn run_index(p: const RunPool&, b: const gs_memory::Broker&, h: RunHandle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || h.pool != p.identity || h.index < 0 || h.index >= p.slots.len ||
       gs_memory::connection_index(b,h.owner) < 0 { return -1; }
    let slot .= p.slots[h.index];
    return if slot.active && slot.generation == h.generation && gs_memory::same(slot.owner,h.owner) { h.index } else { -1 };
}
fn allocate_run(p: RunPool&, a: RunAccounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> RunAllocation {
    if !p.ready || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 2 + 1 || a.slots.retired ||
       gs_memory::connection_index(b,owner) < 0 { return RunAllocation { status: MISUSE }; }
    if p.next_generation == EXTERNAL_INVOCATION_BASE { return RunAllocation { status: LIMIT }; }
    var slot = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if slot < 0 {
        var admitted = gs_memory::reserve(b,owner,gs_memory::METADATA,ROOT_CHARGE,ROOT_CHARGE);
        if admitted.status != 0 { return RunAllocation { status: admitted.status }; }
        let status = gs_memory::commit(b,admitted.handle); if status != 0 { return RunAllocation { status: status }; }
        slot = p.slots.len; p.slots.push(RunSlot { charge_owner: physical });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: ROOT_CHARGE, category: gs_memory::METADATA });
        let lane = gs_vector_pool::lane(p.storage,p.index,p.registry);
        let vector = gs_vector_pool::vector(lane,owner,p.slots[slot].files);
        p.runs.push(Run { files: gs_vector_pool::items(vector), files_vector: vector, files_receipts: a.files,
            file_generation: p.next_file_generation });
    } else {
        if !gs_memory::same_retained(p.slots[slot].charge_owner,physical) {
            let status = gs_memory::transfer_retained(b,p.slots[slot].charge_owner,gs_memory::METADATA,owner,gs_memory::METADATA,ROOT_CHARGE);
            if status != 0 { return RunAllocation { status: status }; }
            p.slots[slot].charge_owner = physical; a.slots.entries[slot].owner = physical;
        }
        let status = gs_memory::reuse_live(b,owner,gs_memory::METADATA,ROOT_CHARGE);
        if status != 0 { return RunAllocation { status: status }; }
        p.free_slot = p.slots[slot].next_free;
        p.runs[slot].files_vector.owner = owner;
    }
    let generation = p.next_generation; p.next_generation += 1;
    p.slots[slot].generation = generation; p.slots[slot].active = true; p.slots[slot].owner = owner; p.slots[slot].next_free = -1;
    p.runs[slot].charged = true; p.runs[slot].metadata_live = true; p.runs[slot].metadata_bytes = ROOT_CHARGE; p.runs[slot].owner = owner;
    return RunAllocation { handle: RunHandle { p.identity,slot,generation,owner } };
}
fn release_run(p: RunPool&, b: gs_memory::Broker&, h: RunHandle&) -> i32 {
    let slot = run_index(p,b,h); if slot < 0 { return MISUSE; } let r .= p.runs[slot];
    if r.active || r.parent != 0 || r.directory != 0 || r.manifest != 0 || r.probe != 0 || r.descriptor_credits != 0 ||
       r.manifest_bytes != 0 || r.recovery_bytes != 0 { return BUSY; }
    for file in r.files { if file.active || file.handle != 0 || file.descriptor_credit { return BUSY; } }
    let released = gs_vector_pool::release(r.files_vector,b); if released != 0 { return released; }
    r.files = gs_vector_pool::items(r.files_vector);
    let status = gs_memory::release_live(b,r.owner,gs_memory::METADATA,ROOT_CHARGE); if status != 0 { return status; }
    r.metadata_live = false; r.charged = false;
    p.slots[slot].active = false; p.slots[slot].next_free = p.free_slot; p.free_slot = slot; h = RunHandle {}; return 0;
}
fn retire_pool(p: RunPool&, a: RunAccounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity || a.slots.broker != b.identity { return MISUSE; }
    for slot in p.slots { if slot.active { return BUSY; } }
    if p.registry.identity != 0 && !p.registry.closed {
        let status = gs_vector_pool::retire(p.registry,a.files,b); if status != 0 { return status; }
    }
    a.slots.retired = true; p.closed = true; return 0;
}
fn finish_pool_after_scope(a: RunAccounting&, b: gs_memory::Broker&) -> i32 {
    if a.files.identity != 0 && !a.files.closed {
        let status = gs_vector_pool::finish_after_scope(a.files,b); if status != 0 { return status; }
    }
    return gs_vector_pool::finish_after_scope(a.slots,b);
}
fn native(status: i32, error: gs_native::Error) -> Result {
    return Result { status: if status == 0 { 0 } else if status == gs_native::BUSY { BUSY }
        else if status == gs_native::INTERRUPTED { gs_work::CANCELLED }
        else if status == gs_native::EXHAUSTED { LIMIT } else { IO }, native_status: status, error: error };
}
fn tracked(result: gs_native_budget::Result) -> Result {
    var out = native(result.native_status,result.error);
    if result.native_status == 0 { out.status = result.status; }
    out.secondary = result.secondary_status;
    out.secondary_native_status = result.secondary_native_status; out.secondary_error = result.secondary_error;
    return out;
}
fn admit(b: gs_memory::Broker&, owner: gs_memory::Handle, bytes: u64) -> i32 {
    let admitted = gs_memory::reserve(b,owner,gs_memory::METADATA,bytes,bytes);
    if admitted.status != 0 { return admitted.status; }
    var reservation = admitted.handle;
    return gs_memory::commit(b,reservation);
}
fn init_quota(b: gs_memory::Broker&, owner: gs_memory::Handle, q: Quota&, identity: u64, limit: u64,
              descriptor_limit: u64 = DEFAULT_DESCRIPTORS) -> i32 {
    if q.identity != 0 || q.used != 0 || q.descriptor_used != 0 || identity == 0 || limit > 9223372036854775807 { return MISUSE; }
    if q.charged && !gs_memory::same(q.owner,owner) { return MISUSE; }
    let status = if q.charged { gs_memory::reuse_live(b,owner,gs_memory::METADATA,QUOTA_CHARGE) } else { admit(b,owner,QUOTA_CHARGE) };
    if status != 0 { return status; }
    q.identity = identity; q.limit = limit; q.owner = owner; q.charged = true; q.metadata_live = true;
    q.descriptor_limit = descriptor_limit;
    return 0;
}
fn close_quota(b: gs_memory::Broker&, owner: gs_memory::Handle, q: Quota&) -> i32 {
    if q.used != 0 || q.descriptor_used != 0 || !q.charged || !gs_memory::same(q.owner,owner) { return MISUSE; }
    if q.metadata_live {
        let status = gs_memory::release_live(b,owner,gs_memory::METADATA,QUOTA_CHARGE);
        if status != 0 { return status; }
        q.metadata_live = false;
    }
    q.identity = 0; q.limit = 0; q.descriptor_limit = 0;
    return 0;
}
fn reserve(q: Quota&, bytes: u64) -> i32 {
    if q.identity == 0 { return MISUSE; }
    if q.used > q.limit || bytes > q.limit - q.used { return LIMIT; }
    q.used += bytes; return 0;
}
fn uncharge(q: Quota&, bytes: u64) -> i32 {
    if bytes > q.used { return MISUSE; }
    q.used -= bytes; return 0;
}
// The same Quota is shared by all operators. O(1), allocation-free admission.
fn descriptors_available(q: const Quota&) -> u64 {
    return if q.descriptor_used <= q.descriptor_limit { q.descriptor_limit - q.descriptor_used } else { 0 };
}
fn same_file(a: gs_native::FileInfo, b: gs_native::FileInfo) -> bool {
    return a.volume == b.volume && a.file_high == b.file_high && a.file_low == b.file_low;
}
fn identity(r: const Run&) -> gs_spill_format::Identity { return gs_spill_format::Identity { nonce: r.nonce, schema: 1 }; }
fn hex(value: u8) -> u8 { return "0123456789abcdef"[value as i64]; }
fn directory_name(r: Run&) {
    for i in 4 { r.name[i] = "run-"[i]; }
    for i in 16 { r.name[4 + i * 2] = hex(r.nonce[i] >> 4); r.name[5 + i * 2] = hex(r.nonce[i] & 15); }
}
fn file_name(output: u8[:], id: u64) {
    output[0] = 'f';
    for i in 16 { output[1 + i] = hex(((id >> (4 * (15 - i))) & 15) as u8); }
}
fn file_id(name: const u8[:]) -> u64, i32 {
    if name.len != 17 || name[0] != 'f' { return 0,CORRUPT; }
    var id: u64 = 0;
    for i in 1..17 {
        let c = name[i];
        if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') { return 0,CORRUPT; }
        id = (id << 4) | (if c <= '9' { c - '0' } else { c - 'a' + 10 }) as u64;
    }
    return id,0;
}
fn prepare(b: gs_memory::Broker&, r: Run&, owner: gs_memory::Handle, q: Quota&) -> i32 {
    if r.active || r.parent != 0 || r.directory != 0 || r.manifest != 0 || r.probe != 0 || r.descriptor_credits != 0 || q.identity == 0 || gs_memory::connection_index(b,owner) < 0 { return MISUSE; }
    if !r.charged || !r.metadata_live || !gs_memory::same(r.owner,owner) { return MISUSE; }
    if descriptors_available(q) < RUN_DESCRIPTORS { return LIMIT; }
    q.descriptor_used += RUN_DESCRIPTORS; r.descriptor_credits = RUN_DESCRIPTORS;
    r.quota = q.identity; r.next_id = 0; r.manifest_bytes = 0; r.active = true; r.writable = false;
    r.recovering = false; r.trusted = false; r.recovery_accounted = false; r.recovery_locked = false;
    r.header_checked = false; r.directory_identified = false; r.manifest_identified = false;
    r.manifest_removed = false; r.directory_removed = false; r.owns_directory = false;
    r.recovery_scan = 0; r.recovery_delete = 0; r.recovery_bytes = 0;
    r.identity = gs_native::FileInfo {}; r.manifest_identity = gs_native::FileInfo {};
    return 0;
}
fn check(r: const Run&, q: const Quota&) -> bool { return r.active && r.quota == q.identity && q.identity != 0; }
fn lookup(r: const Run&, h: Handle) -> i64 {
    if !r.active || h.index < 0 || h.index >= r.files.len { return -1; }
    let f = r.files[h.index];
    return if f.active && f.generation == h.generation { h.index } else { -1 };
}
fn envelope<C,Poll>(r: Run&, kind: u16, ordinal: u64, payload: i64, meter: gs_work::Meter&, context: C&) -> i32 {
    let header = gs_spill_format::Header { identity: identity(r), kind: kind, ordinal: ordinal, payload: payload as u64 };
    let status = gs_spill_format::encode_header(r.scratch[..96],header);
    if status != 0 { return status; }
    return gs_spill_format::seal_metered(r.scratch[..96],r.scratch[96..96 + payload],meter,context,Poll);
}
fn create<C,Poll>(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, owner: gs_memory::Handle,
                  q: Quota&, parent: u64, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Result {
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    let prepared = prepare(b,r,owner,q);
    if prepared != 0 { return Result { status: prepared, subcode: if prepared == LIMIT { gs_error::TEMP_DESCRIPTORS } else { 0 } }; }
    // parent is borrowed and must outlive Run, including failed cleanup.
    r.parent = parent;
    var error = gs_native::Error {};
    var status = gs_native::random_bytes(r.nonce,error);
    if status != 0 { return native(status,error); }
    directory_name(r);
    let opened = gs_temporary_native::open(b,t,parent,r.name,true,r.directory);
    r.owns_directory = r.directory != 0;
    if opened.status != 0 { return tracked(opened); }
    status = gs_native::file_identity(r.directory,r.identity,error);
    if status != 0 { return native(status,error); }
    r.directory_identified = true;
    let admitted = reserve(q,MANIFEST_BYTES as u64);
    if admitted != 0 { return Result { status: admitted, subcode: if admitted == LIMIT { gs_error::TEMP_BYTES } else { 0 } }; }
    r.manifest_bytes = MANIFEST_BYTES as u64;
    let made = gs_native_budget::create_exclusive(b,t,r.directory,"manifest",r.manifest);
    if made.status != 0 { return tracked(made); }
    status = gs_native::lock_exclusive(r.manifest,error);
    if status != 0 { return native(status,error); }
    status = gs_native::file_identity(r.manifest,r.manifest_identity,error);
    if status != 0 { return native(status,error); }
    r.manifest_identified = true;
    var pid: u64 = 0; var high: u64 = 0; var low: u64 = 0;
    status = gs_temporary_native::process_identity(pid,high,low,error);
    if status != 0 { return native(status,error); }
    var parent_info = gs_native::FileInfo {};
    status = gs_native::file_identity(parent,parent_info,error);
    if status != 0 { return native(status,error); }
    for &byte in r.scratch { byte = 0; }
    gs_page::write_u64(r.scratch,96,pid); gs_page::write_u64(r.scratch,104,high); gs_page::write_u64(r.scratch,112,low);
    put_identity(r.scratch,120,r.identity); put_identity(r.scratch,144,parent_info); put_identity(r.scratch,168,r.manifest_identity);
    status = envelope(r,gs_spill_format::MANIFEST,0,128,meter,context,Poll);
    if status != 0 { return Result { status: status }; }
    let written = gs_native::write_all(r.manifest,r.scratch,0,io);
    gs_work::count(meter.physical.spill_bytes_written,written.bytes);
    r.writable = written.status == 0;
    return native(written.status,written.error);
}
fn put_identity(output: u8[:], offset: i64, info: gs_native::FileInfo) {
    gs_page::write_u64(output,offset,info.volume); gs_page::write_u64(output,offset + 8,info.file_high); gs_page::write_u64(output,offset + 16,info.file_low);
}
fn get_identity(bytes: const u8[:], offset: i64) -> gs_native::FileInfo {
    return gs_native::FileInfo { volume: gs_page::read_u64(bytes,offset), file_high: gs_page::read_u64(bytes,offset + 8), file_low: gs_page::read_u64(bytes,offset + 16) };
}
fn create_file<C,Poll>(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, q: Quota&,
                       meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Result {
    if !check(r,q) || !r.writable || r.directory == 0 || r.manifest == 0 || r.next_id >= (9223372036854775807 - MANIFEST_BYTES as u64) / ENTRY_BYTES as u64 { return Result { status: MISUSE }; }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    if descriptors_available(q) == 0 { return Result { status: LIMIT, subcode: gs_error::TEMP_DESCRIPTORS }; }
    if r.file_generation == 18446744073709551615 { return Result { status: LIMIT }; }
    var slot: i64 = -1;
    for i in r.files.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if !r.files[i].active { slot = i; break; }
    }
    if slot < 0 {
        slot = r.files.len;
        let status = gs_vector_pool::push_metered(r.files_vector,r.files_receipts,b,File {},meter,context,Poll);
        if status != 0 { return Result { status: status }; }
        r.files = gs_vector_pool::items(r.files_vector);
    }
    let generation = r.file_generation; r.file_generation += 1;
    let id = r.next_id; r.next_id += 1;
    file_name(r.entry_name[..17],id);
    r.files[slot] = File { active: true, generation: generation, id: id, descriptor_credit: true };
    q.descriptor_used += 1;
    r.writable = false;
    let made = gs_native_budget::create_exclusive(b,t,r.directory,r.entry_name[..17],r.files[slot].handle);
    if made.status != 0 {
        if r.files[slot].handle == 0 {
            r.files[slot].active = false; r.files[slot].descriptor_credit = false; q.descriptor_used -= 1;
        }
        return tracked(made);
    }
    var error = gs_native::Error {};
    let identified = gs_native::file_identity(r.files[slot].handle,r.files[slot].identity,error);
    if identified != 0 { return native(identified,error); }
    r.files[slot].identified = true;
    let admitted = reserve(q,ENTRY_BYTES as u64);
    if admitted != 0 { return Result { status: admitted, subcode: if admitted == LIMIT { gs_error::TEMP_BYTES } else { 0 } }; }
    r.manifest_bytes += ENTRY_BYTES as u64;
    for &byte in r.scratch { byte = 0; }
    gs_page::write_u64(r.scratch,96,id); put_identity(r.scratch,104,r.files[slot].identity);
    let encoded = envelope(r,gs_spill_format::OWNED_FILE,id,64,meter,context,Poll);
    if encoded != 0 { return Result { status: encoded }; }
    let written = gs_native::write_all(r.manifest,r.scratch[..ENTRY_BYTES],MANIFEST_BYTES as u64 + id * ENTRY_BYTES as u64,io);
    gs_work::count(meter.physical.spill_bytes_written,written.bytes);
    if written.status != 0 { return native(written.status,written.error); }
    r.writable = true;
    return Result { file: Handle { slot,generation } };
}
// Reserve BEFORE every write. Any short/failed write leaves the full reservation
// charged and the file poisoned; only proved unlink releases it. Thus old runs
// and merge output coexist in the SAME shared Quota until removal succeeds.
fn charge_file(r: Run&, q: Quota&, h: Handle, bytes: u64) -> gs_error::Code {
    let i = lookup(r,h);
    if !check(r,q) || i < 0 || r.files[i].poisoned || r.files[i].sealed { return gs_error::Code { status: MISUSE }; }
    if bytes > 9223372036854775807 - r.files[i].bytes { return gs_error::Code { status: LIMIT }; }
    let status = reserve(q,bytes);
    if status != 0 { return gs_error::Code { status: status, subcode: if status == LIMIT { gs_error::TEMP_BYTES } else { 0 } }; }
    r.files[i].bytes += bytes; return gs_error::Code {};
}
// Probe handles belong to Run even when an open's secondary reconciliation or a
// Windows close fails. Reconcile an in-flight Tracker before retrying any API.
fn close_probe(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&) -> Result {
    if r.probe == 0 { return Result {}; }
    return tracked(gs_native_budget::close(b,t,r.probe));
}
fn close_after(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, result: Result) -> Result {
    if r.probe == 0 { return result; }
    let cleanup = gs_native_budget::close(b,t,r.probe);
    let closed = tracked(cleanup);
    if closed.status == 0 { return result; }
    if result.status == 0 { return closed; }
    var out = result;
    out.secondary = closed.status; out.secondary_native_status = closed.native_status; out.secondary_error = closed.error;
    out.cleanup = cleanup;
    return out;
}
// Missing names are harmless after earlier removal. No caller-local native
// handle can be lost on a failed close, including an unsuccessful constructor.
fn verify_name(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, name: const u8[:],
               expected: gs_native::FileInfo, observed: gs_native::FileInfo&) -> Result {
    observed = gs_native::FileInfo {};
    let drained = close_probe(b,t,r);
    if drained.status != 0 { return drained; }
    let opened = gs_native_budget::open_existing(b,t,r.directory,name,false,r.probe);
    if opened.native_status == gs_native::NOT_FOUND && opened.secondary_status == 0 && r.probe == 0 { return Result {}; }
    if opened.status != 0 { return tracked(opened); }
    var error = gs_native::Error {};
    let status = gs_native::file_identity(r.probe,observed,error);
    var result = native(status,error);
    if status == 0 && (!same_file(observed,expected) || observed.link_count != 1) { result.status = BUSY; }
    return close_after(b,t,r,result);
}
fn identify_owned<C,Poll>(r: Run&, meter: gs_work::Meter&, context: C&) -> Result {
    var error = gs_native::Error {};
    if r.directory != 0 && !r.directory_identified {
        let status = gs_native::file_identity(r.directory,r.identity,error);
        if status != 0 { return native(status,error); }
        r.directory_identified = true;
    }
    if r.manifest != 0 && !r.manifest_identified {
        let status = gs_native::file_identity(r.manifest,r.manifest_identity,error);
        if status != 0 { return native(status,error); }
        r.manifest_identified = true;
    }
    for i in r.files.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if r.files[i].active && !r.files[i].identified {
            if r.files[i].handle == 0 { return Result { status: MISUSE }; }
            let status = gs_native::file_identity(r.files[i].handle,r.files[i].identity,error);
            if status != 0 { return native(status,error); }
            r.files[i].identified = true;
        }
    }
    return Result {};
}
// This name/identity check is part of preflight, not a deletion-time allocating
// fallback. The host serializes mutations of its parent namespace through the
// whole operation, including retries. POSIX has no identity-conditional rmdir.
fn verify_directory(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&) -> Result {
    let drained = close_probe(b,t,r);
    if drained.status != 0 { return drained; }
    let opened = gs_temporary_native::open(b,t,r.parent,r.name,false,r.probe);
    if opened.status != 0 { return tracked(opened); }
    var observed = gs_native::FileInfo {}; var error = gs_native::Error {};
    let status = gs_native::file_identity(r.probe,observed,error);
    var result = native(status,error);
    if status == 0 && !same_file(observed,r.identity) { result.status = BUSY; }
    return close_after(b,t,r,result);
}
// Final per-file identity preflight is broker-tracked. Its probe is closed
// before the nonallocating destructive phase; uncertain bytes remain charged.
fn unlink_owned(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, q: Quota&, i: i64) -> Result {
    file_name(r.entry_name[..17],r.files[i].id);
    var observed = gs_native::FileInfo {};
    let verified = verify_name(b,t,r,r.entry_name[..17],r.files[i].identity,observed);
    if verified.status != 0 { return verified; }
    if r.files[i].handle != 0 {
        let closed = gs_native_budget::close(b,t,r.files[i].handle);
        if closed.status != 0 { return tracked(closed); }
    }
    if r.files[i].descriptor_credit {
        q.descriptor_used -= 1; r.files[i].descriptor_credit = false;
    }
    file_name(r.entry_name[..17],r.files[i].id);
    var error = gs_native::Error {};
    let removed = gs_native::unlink(r.directory,r.entry_name[..17],error);
    if removed != 0 && removed != gs_native::NOT_FOUND { return native(removed,error); }
    let released = uncharge(q,r.files[i].bytes);
    if released != 0 { return Result { status: released }; }
    r.files[i].active = false; r.files[i].bytes = 0;
    return Result {};
}
fn remove_file(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, q: Quota&, h: Handle) -> Result {
    let i = lookup(r,h);
    if !check(r,q) || r.recovering || i < 0 { return Result { status: MISUSE }; }
    if !r.files[i].identified {
        var error = gs_native::Error {};
        let status = gs_native::file_identity(r.files[i].handle,r.files[i].identity,error);
        if status != 0 { return native(status,error); }
        r.files[i].identified = true;
    }
    return unlink_owned(b,t,r,q,i);
}
fn known(r: const Run&, id: u64) -> bool {
    for f in r.files { if f.active && f.id == id { return true; } }
    return false;
}
// No unowned entry is removed, including in an otherwise genuine run directory.
// O(entries*retained file slots) time/O(1) additional space.
fn preflight_metered<C,Poll>(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&,
                            meter: gs_work::Meter&, context: C&) -> Result {
    let identified = identify_owned(r,meter,context,Poll);
    if identified.status != 0 { return identified; }
    let directory = verify_directory(b,t,r);
    if directory.status != 0 { return directory; }
    var cursor: u64 = 0; var length: u64 = 0; var kind: u32 = 0;
    var error = gs_native::Error {};
    loop {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let status = gs_temporary_native::next(r.directory,cursor,r.entry_name,length,kind,error);
        if status != 0 { return native(status,error); }
        if length == 0 { return Result {}; }
        if length > r.entry_name.len as u64 || kind != 1 { return Result { status: BUSY }; }
        let name = r.entry_name[..length as i64];
        var observed = gs_native::FileInfo {};
        if name == "manifest" {
            if r.manifest == 0 { return Result { status: BUSY }; }
            let verified = verify_name(b,t,r,name,r.manifest_identity,observed);
            if verified.status != 0 { return verified; }
            continue;
        }
        let id, parsed = file_id(name);
        if parsed != 0 { return Result { status: BUSY }; }
        var found = false;
        for i in r.files.len {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            if r.files[i].active && r.files[i].id == id {
                let verified = verify_name(b,t,r,name,r.files[i].identity,observed);
                if verified.status != 0 { return verified; }
                found = true; break;
            }
        }
        if !found { return Result { status: BUSY }; }
    }
}
fn preflight(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return preflight_metered(b,t,r,meter,context,gs_work::uninterrupted);
}
// Terminal namespace state is recorded before every fallible close. In
// particular, never reopen a Windows delete-pending manifest on a retry.
fn finish_cleanup(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, q: Quota&) -> Result {
    if !r.manifest_removed {
        if r.manifest != 0 {
            var observed = gs_native::FileInfo {};
            let verified = verify_name(b,t,r,"manifest",r.manifest_identity,observed);
            if verified.status != 0 { return verified; }
            var error = gs_native::Error {};
            let removed = gs_native::unlink(r.directory,"manifest",error);
            if removed != 0 && removed != gs_native::NOT_FOUND { return native(removed,error); }
        }
        r.manifest_removed = true;
    }
    if r.manifest != 0 {
        let closed = gs_native_budget::close(b,t,r.manifest);
        if closed.status != 0 { return tracked(closed); }
    }
    if !r.directory_removed {
        if r.parent != 0 && r.owns_directory {
            var error = gs_native::Error {};
            // A failed terminal close may be retried much later. Re-prove the
            // parent name still denotes our retained directory before rmdir.
            let verified = verify_directory(b,t,r);
            if verified.status != 0 { return verified; }
            let removed = gs_temporary_native::remove(r.parent,r.name,error);
            if removed != 0 && removed != gs_native::NOT_FOUND { return native(removed,error); }
        }
        r.directory_removed = true;
    }
    if r.directory != 0 {
        let closed = gs_native_budget::close(b,t,r.directory);
        if closed.status != 0 { return tracked(closed); }
    }
    let released = uncharge(q,if r.recovering { r.recovery_bytes } else { r.manifest_bytes });
    if released != 0 { return Result { status: released }; }
    r.manifest_bytes = 0; r.recovery_bytes = 0;
    q.descriptor_used -= r.descriptor_credits; r.descriptor_credits = 0;
    r.parent = 0; r.active = false;
    r.owns_directory = false; r.writable = false;
    return Result {};
}
fn metered_cleanup<C,Poll>(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, q: Quota&,
                          meter: gs_work::Meter&, context: C&) -> Result {
    if !r.active { return Result {}; }
    if !check(r,q) || r.recovering { return Result { status: MISUSE }; }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    r.writable = false;
    let drained = close_probe(b,t,r);
    if drained.status != 0 { return drained; }
    if r.directory != 0 && !r.manifest_removed {
        let safe = preflight_metered(b,t,r,meter,context,Poll);
        if safe.status != 0 { return safe; }
        for i in r.files.len {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            if r.files[i].active {
                let removed = unlink_owned(b,t,r,q,i);
                if removed.status != 0 { return removed; }
            }
        }
    }
    return finish_cleanup(b,t,r,q);
}
fn cleanup(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, q: Quota&) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return metered_cleanup(b,t,r,q,meter,context,gs_work::uninterrupted);
}

// Recovery is a bounded-memory, positioned-record protocol. The only variable
// metadata is already admitted ordinary File storage; recovery never appends
// slots or retains a file-offset/name list. Every probe uses the shared native
// tracker. scratch/entry_name and recovery progress fit the admitted Run root.
//
// The host enumerates candidate child names and calls recover once per Run.
// Success includes complete cleanup. Any failure leaves Run owning all returned
// handles; retry recover_resume with this SAME Quota after resolving the error
// (and reconciling an in-flight native Tracker). abandon_probe closes rejected,
// uncharged candidates only. Once stale bytes are discovered, the Run cannot be
// abandoned: retain its charge until the entire directory is proved removed.
//
// A private parent/run namespace must be serialized by the host against other
// same-UID mutations for the entire operation and its retries. OS identity
// checks do not make name-based unlink/rmdir atomic against hostile renames.
// The exclusive nonblocking manifest lock is the liveness authority; PID/birth
// words also reject this process's own runs, without unsafe PID-only guesses.
// This is crash reclamation, not durable recovery: all durable flags stay false.
fn stale_charge(r: Run&, q: Quota&, bytes: u64) -> i32 {
    if !check(r,q) || !r.recovering { return MISUSE; }
    // Existing stale usage may exceed the configured quota. Only arithmetic
    // overflow prevents admission; new spill reservations still obey q.limit.
    if bytes > 18446744073709551615 - q.used || bytes > 18446744073709551615 - r.recovery_bytes { return LIMIT; }
    q.used += bytes; r.recovery_bytes += bytes;
    return 0;
}
fn recovery_header<C,Poll>(r: Run&, q: Quota&, meter: gs_work::Meter&, context: C&,
                          io: gs_native::IOBudget&) -> Result {
    var error = gs_native::Error {};
    var manifest = gs_native::FileInfo {};
    var status = gs_native::file_identity(r.manifest,manifest,error);
    if status != 0 { return native(status,error); }
    if manifest.link_count != 1 || manifest.size < MANIFEST_BYTES as u64 ||
       manifest.size > 9223372036854775807 || (manifest.size - MANIFEST_BYTES as u64) % ENTRY_BYTES as u64 != 0 {
        return Result { status: CORRUPT };
    }
    let read = gs_native::read_all(r.manifest,r.scratch,0,io);
    gs_work::count(meter.physical.spill_bytes_read,read.bytes);
    if read.status != 0 { return native(read.status,read.error); }
    if read.bytes != MANIFEST_BYTES as u64 { return Result { status: CORRUPT }; }
    let expected = identity(r);
    let decoded = gs_spill_format::validate_metered(r.scratch[..96],r.scratch[96..],expected,0,meter,context,Poll);
    if decoded.status != 0 { return Result { status: decoded.status }; }
    if decoded.header.kind != gs_spill_format::MANIFEST || decoded.header.rows != 0 || gs_page::read_u64(r.scratch,96) == 0 {
        return Result { status: CORRUPT };
    }
    for i in 192..MANIFEST_BYTES { if r.scratch[i] != 0 { return Result { status: CORRUPT }; } }
    var parent = gs_native::FileInfo {};
    status = gs_native::file_identity(r.parent,parent,error);
    if status != 0 { return native(status,error); }
    if !same_file(get_identity(r.scratch,120),r.identity) || !same_file(get_identity(r.scratch,144),parent) ||
       !same_file(get_identity(r.scratch,168),manifest) { return Result { status: BUSY }; }
    var pid: u64 = 0; var high: u64 = 0; var low: u64 = 0;
    status = gs_temporary_native::process_identity(pid,high,low,error);
    if status != 0 { return native(status,error); }
    if gs_page::read_u64(r.scratch,96) == pid && gs_page::read_u64(r.scratch,104) == high &&
       gs_page::read_u64(r.scratch,112) == low { return Result { status: BUSY }; }
    let charged = stale_charge(r,q,manifest.size);
    if charged != 0 { return Result { status: charged }; }
    r.manifest_identity = manifest; r.manifest_identified = true;
    r.manifest_bytes = manifest.size;
    r.next_id = (manifest.size - MANIFEST_BYTES as u64) / ENTRY_BYTES as u64;
    r.header_checked = true;
    return Result {};
}
fn recovery_entry<C,Poll>(r: Run&, id: u64, meter: gs_work::Meter&, context: C&,
                         io: gs_native::IOBudget&) -> Result {
    if id >= r.next_id { return Result { status: CORRUPT }; }
    if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
    let read = gs_native::read_all(r.manifest,r.scratch[..ENTRY_BYTES],MANIFEST_BYTES as u64 + id * ENTRY_BYTES as u64,io);
    gs_work::count(meter.physical.spill_bytes_read,read.bytes);
    if read.status != 0 { return native(read.status,read.error); }
    if read.bytes != ENTRY_BYTES as u64 { return Result { status: CORRUPT }; }
    let expected = identity(r);
    let decoded = gs_spill_format::validate_metered(r.scratch[..96],r.scratch[96..ENTRY_BYTES],expected,id,meter,context,Poll);
    if decoded.status != 0 { return Result { status: decoded.status }; }
    if decoded.header.kind != gs_spill_format::OWNED_FILE || decoded.header.rows != 0 || gs_page::read_u64(r.scratch,96) != id {
        return Result { status: CORRUPT };
    }
    for i in 128..ENTRY_BYTES { if r.scratch[i] != 0 { return Result { status: CORRUPT }; } }
    return Result {};
}
// Validate every record, including records whose files were removed before the
// crash. Account each proved file exactly once before advancing the on-Run
// cursor. A failed probe close still leaves its discovered bytes charged.
fn recovery_account<C,Poll>(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, q: Quota&,
                           meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Result {
    while r.recovery_scan < r.next_id {
        let entry = recovery_entry(r,r.recovery_scan,meter,context,io,Poll);
        if entry.status != 0 { return entry; }
        let expected = get_identity(r.scratch,104);
        file_name(r.entry_name[..17],r.recovery_scan);
        var observed = gs_native::FileInfo {};
        let verified = verify_name(b,t,r,r.entry_name[..17],expected,observed);
        if observed.link_count == 1 && same_file(observed,expected) {
            let charged = stale_charge(r,q,observed.size);
            if charged != 0 {
                var result = Result { status: charged };
                if verified.status != 0 {
                    result.secondary = verified.status; result.secondary_native_status = verified.native_status; result.secondary_error = verified.error;
                    result.cleanup = gs_native_budget::Result { status: verified.status, native_status: verified.native_status,
                        error: verified.error, secondary_status: verified.secondary,
                        secondary_native_status: verified.secondary_native_status, secondary_error: verified.secondary_error };
                }
                return result;
            }
            r.recovery_scan += 1;
        } else if verified.status == 0 {
            // An absent owned file has no bytes to charge.
            r.recovery_scan += 1;
        }
        if verified.status != 0 { return verified; }
    }
    r.recovery_accounted = true;
    return Result {};
}
// Full namespace preflight is mandatory before the first destructive action,
// and repeated before resuming a partially completed deletion. Each filename
// maps directly to its ordinal record: bounded scratch, no offset list.
fn recovery_preflight<C,Poll>(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&,
                             meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Result {
    let directory = verify_directory(b,t,r);
    if directory.status != 0 { return directory; }
    var cursor: u64 = 0; var length: u64 = 0; var kind: u32 = 0;
    var manifest_seen = false; var error = gs_native::Error {};
    loop {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let status = gs_temporary_native::next(r.directory,cursor,r.entry_name,length,kind,error);
        if status != 0 { return native(status,error); }
        if length == 0 {
            if !manifest_seen { return Result { status: BUSY }; }
            r.trusted = true; r.owns_directory = true;
            return Result {};
        }
        if length > r.entry_name.len as u64 || kind != 1 { return Result { status: BUSY }; }
        let name = r.entry_name[..length as i64];
        var observed = gs_native::FileInfo {};
        if name == "manifest" {
            let verified = verify_name(b,t,r,name,r.manifest_identity,observed);
            if verified.status != 0 { return verified; }
            if observed.link_count != 1 || observed.size != r.manifest_bytes { return Result { status: BUSY }; }
            manifest_seen = true; continue;
        }
        let id, parsed = file_id(name);
        if parsed != 0 || id >= r.next_id { return Result { status: BUSY }; }
        let entry = recovery_entry(r,id,meter,context,io,Poll);
        if entry.status != 0 { return entry; }
        let verified = verify_name(b,t,r,name,get_identity(r.scratch,104),observed);
        if verified.status != 0 { return verified; }
        if observed.link_count != 1 { return Result { status: BUSY }; }
    }
}
fn recover_resume<C,Poll>(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, q: Quota&,
                         meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Result {
    if !r.active { return Result {}; }
    if !check(r,q) || !r.recovering { return Result { status: MISUSE }; }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    let drained = close_probe(b,t,r);
    if drained.status != 0 { return drained; }
    if r.manifest_removed { return finish_cleanup(b,t,r,q); }
    if r.directory == 0 {
        let opened = gs_temporary_native::open(b,t,r.parent,r.name,false,r.directory);
        if opened.status != 0 { return tracked(opened); }
    }
    var error = gs_native::Error {};
    if !r.directory_identified {
        let status = gs_native::file_identity(r.directory,r.identity,error);
        if status != 0 { return native(status,error); }
        r.directory_identified = true;
    }
    if r.manifest == 0 {
        let opened = gs_native_budget::open_existing(b,t,r.directory,"manifest",true,r.manifest);
        if opened.status != 0 { return tracked(opened); }
    }
    if !r.recovery_locked {
        let status = gs_native::lock_exclusive(r.manifest,error);
        if status != 0 { return native(status,error); }
        r.recovery_locked = true;
    }
    if !r.header_checked {
        let header = recovery_header(r,q,meter,context,io,Poll);
        if header.status != 0 { return header; }
    }
    if !r.recovery_accounted {
        let accounted = recovery_account(b,t,r,q,meter,context,io,Poll);
        if accounted.status != 0 { return accounted; }
    }
    r.trusted = false;
    let safe = recovery_preflight(b,t,r,meter,context,io,Poll);
    if safe.status != 0 { return safe; }
    while r.recovery_delete < r.next_id {
        let entry = recovery_entry(r,r.recovery_delete,meter,context,io,Poll);
        if entry.status != 0 { return entry; }
        file_name(r.entry_name[..17],r.recovery_delete);
        // Final identity preflight immediately precedes this exact-name unlink.
        var observed = gs_native::FileInfo {};
        let verified = verify_name(b,t,r,r.entry_name[..17],get_identity(r.scratch,104),observed);
        if verified.status != 0 { return verified; }
        let removed = gs_native::unlink(r.directory,r.entry_name[..17],error);
        if removed != 0 && removed != gs_native::NOT_FOUND { return native(removed,error); }
        r.recovery_delete += 1;
    }
    // Aggregate stale charge is deliberately retained even for removed files:
    // retries need no mutable manifest, per-file byte list or double accounting.
    return finish_cleanup(b,t,r,q);
}
fn recover<C,Poll>(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, owner: gs_memory::Handle,
                  q: Quota&, parent: u64, name: const u8[:], meter: gs_work::Meter&, context: C&,
                  io: gs_native::IOBudget&) -> Result {
    if parent == 0 || name.len != 36 || name[..4] != "run-" { return Result { status: MISUSE }; }
    for i in 4..36 {
        let c = name[i];
        if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') { return Result { status: MISUSE }; }
    }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    let prepared = prepare(b,r,owner,q);
    if prepared != 0 { return Result { status: prepared }; }
    r.recovering = true; r.parent = parent;
    for i in 36 { r.name[i] = name[i]; }
    for i in 16 {
        let a = name[4 + 2 * i]; let z = name[5 + 2 * i];
        r.nonce[i] = ((if a <= '9' { a - '0' } else { a - 'a' + 10 }) << 4) |
            (if z <= '9' { z - '0' } else { z - 'a' + 10 });
    }
    return recover_resume(b,t,r,q,meter,context,io,Poll);
}
fn abandon_probe(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: Run&, q: Quota&) -> Result {
    if !r.active { return Result {}; }
    if !check(r,q) || !r.recovering || r.recovery_bytes != 0 { return Result { status: MISUSE }; }
    let drained = close_probe(b,t,r);
    if drained.status != 0 { return drained; }
    if r.manifest != 0 {
        let closed = gs_native_budget::close(b,t,r.manifest);
        if closed.status != 0 { return tracked(closed); }
    }
    if r.directory != 0 {
        let closed = gs_native_budget::close(b,t,r.directory);
        if closed.status != 0 { return tracked(closed); }
    }
    q.descriptor_used -= r.descriptor_credits; r.descriptor_credits = 0;
    r.parent = 0; r.active = false; r.owns_directory = false; r.recovery_locked = false;
    return Result {};
}
