import .recovery;
import .tree_page;
import .vector_pool;
namespace gs_backup;

// PDF §§23/24; bounded incremental-copy precedent:
// https://www.sqlite.org/c3ref/backup_finish.html
// Sequential copy + independent reread authentication: O(file bytes) work/I/O,
// O(1) scratch per job. SHA-256 is RFC 6234 §6.2; publication ordering follows
// https://www.sqlite.org/atomiccommit.html . No destination name changes before
// the publication edge. Each state owns its resources until cleanup confirms
// their release; UNKNOWN never retries publication or unlinks either image.
const COPYING: i32 = 1;
const READY_TO_PUBLISH: i32 = 2;
const PUBLISHED: i32 = 3;
const CANCELLED: i32 = 4;
const FAILED: i32 = 5;
const UNKNOWN: i32 = 6;
const UNCHANGED: i32 = 0;
const REPLACED: i32 = 4;
const UNKNOWN_EFFECT: i32 = 6;
const PREFLIGHT: i32 = 0;
const COPY: i32 = 1;
const VALIDATION: i32 = 2;
const BACKUP_PUBLICATION: i32 = 3;
const CLEANUP: i32 = 4;
const BUSY: i32 = 1007;
const BUSY_BACKUP_ACTIVE: i32 = 1;
const ALIAS: i32 = 2;
const IO: i32 = 1012;
const CORRUPT: i32 = 1013;
const RECOVERY_REQUIRED: i32 = 1015;
const MISUSE: i32 = 1016;
const MAX_NAME: i64 = 255;
const METADATA_CHARGE: u64 = 4096;
const WORKSPACE_CHARGE: u64 = 4096;

// Connection owner populates this from its committed pager/recovery context.
// It must reject write/DDL/transaction-control/close while active_job != 0.
// Reads may interleave. Existing lifetime source locks are NEVER released here.
// Cleanup of a previous commit must complete before clearing cleanup_pending.
struct Source {
    connection_id: u64, directory: u64, file: u64, name: const u8[:],
    uuid: u8[16], sequence: u64, bytes: u64, contract: gs_format::Contract,
    locks_held: bool = false, write_active: bool = false, cursor_active: bool = false,
    cleanup_pending: bool = false, retired: bool = false,
    previous_cleanup: gs_recovery::Result = gs_recovery::Result {},
    active_pool: u64 = 0, active_job: u64 = 0,
    work: gs_work::Meter = gs_work::Meter { remaining: 100000000 }
}
struct Destination { directory: u64, name: const u8[:] }
struct Handle { pool: u64 = 0, index: i64 = -1, id: u64 = 0 }
struct Manifest {
    source_uuid: u8[16] = [0;16], backup_uuid: u8[16] = [0;16], source_sequence: u64 = 0,
    format_revision: u32 = gs_format::FORMAT_REVISION, page_bytes: u32 = 4096,
    sql_revision: u32 = gs_format::SQL_REVISION, catalog_revision: u32 = gs_format::CATALOG_REVISION,
    key_revision: u32 = gs_format::KEY_REVISION, checksum_revision: u32 = gs_format::CRC32C_ID,
    registry: u8[16] = [0;16], file_bytes: u64 = 0, sha256: u8[32] = [0;32],
    restored: bool = false
}
struct Result {
    status: i32 = 0, subcode: i32 = 0, state: i32 = 0, effect: i32 = UNCHANGED, phase: i32 = PREFLIGHT,
    native_status: i32 = 0, error: gs_native::Error = gs_native::Error {},
    cleanup_status: i32 = 0, cleanup_error: gs_native::Error = gs_native::Error {},
    cleanup_pending: bool = false, requires_validation: bool = false,
    copied: u64 = 0, total: u64 = 0, handle: Handle = Handle {},
    has_manifest: bool = false, manifest: Manifest = Manifest {}
}
struct Job {
    active: bool = false, id: u64 = 0, connection_id: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {},
    physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {}, next_free: i64 = -1,
    state: i32 = COPYING, directory: u64 = 0, source_file: u64 = 0,
    source_bytes: u64 = 0, private_builder: bool = false,
    destination: u8[MAX_NAME] = [0;MAX_NAME], destination_length: i64 = 0,
    temporary: u8[MAX_NAME] = [0;MAX_NAME], temporary_length: i64 = 0,
    temp_file: u64 = 0, destination_file: u64 = 0, namespace_file: u64 = 0, probe_file: u64 = 0,
    temp_owned: bool = false, removal_pending: bool = false, workspace_released: bool = false,
    destination_exists: bool = false, copied: u64 = 0, total: u64 = 0,
    hash: gs_sha256::State = gs_sha256::State {}, source_hash: gs_sha256::State = gs_sha256::State {},
    supplied: bool = false, supplied_manifest: Manifest = Manifest {}, manifest: Manifest = Manifest {},
    result: Result = Result {}, page: u8[4096] = [0;4096]
}
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, next_id: u64 = 1, free_slot: i64 = -1, closed: bool = false,
    jobs: Job[>..] = []
}
// External receipts survive physical Pool destruction; retire then destroy
// Pool, then finish_after_scope. Metadata and page workspace stay segregated.
root struct Accounting {
    metadata: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    workspace: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}
}
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || identity == 0 || identity > 9223372036854775807 || a.metadata.identity != 0 ||
       gs_memory::connection_index(b,owner) < 0 { return MISUSE; }
    var reservation = gs_memory::reserve(b,owner,gs_memory::METADATA,2 * gs_vector_pool::ROOT_CHARGE,0);
    if reservation.status != 0 { return reservation.status; }
    let status = gs_memory::commit(b,reservation.handle); if status != 0 { return status; }
    p.identity = identity; p.broker = b.identity;
    a.metadata.identity = identity * 2; a.metadata.broker = b.identity; a.metadata.owner = gs_memory::retained_owner(b,owner);
    a.workspace.identity = identity * 2 + 1; a.workspace.broker = b.identity; a.workspace.owner = gs_memory::retained_owner(b,owner);
    return 0;
}
fn valid_name(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > MAX_NAME - 10 || name == "." || name == ".." { return false; }
    for byte in name { if byte == 0 || byte == '/' || byte == '\\' { return false; } }
    return true;
}
fn same_file(a: const gs_native::FileInfo&, b: const gs_native::FileInfo&) -> bool {
    return a.volume == b.volume && a.file_high == b.file_high && a.file_low == b.file_low;
}
fn native_failure(status: i32, error: gs_native::Error, phase: i32) -> Result {
    return Result { status: if status == gs_native::BUSY { BUSY } else if status == gs_native::EXHAUSTED { 1011 } else { IO },
        native_status: status, error: error, phase: phase };
}
fn charge<A>(adapter: A&, source: Source&, units: u64) -> i32 {
    if source.work.status != 0 { return source.work.status; }
    if source.work.until_poll < units {
        let cancelled = adapter.poll(); if cancelled != 0 { source.work.status = cancelled; return cancelled; }
    }
    var pure = gs_work::Pure {};
    return if gs_work::spend(source.work,pure,units,gs_work::uninterrupted) { 0 } else { source.work.status };
}
fn hash_update<A>(adapter: A&, source: Source&, hash: gs_sha256::State&, bytes: const u8[:]) -> i32 {
    var pure = gs_work::Pure {}; var offset: i64 = 0;
    while offset < bytes.len {
        let cancelled = adapter.poll(); if cancelled != 0 { source.work.status = cancelled; return cancelled; }
        let count = if bytes.len - offset < 1024 { bytes.len - offset } else { 1024 };
        let status = gs_sha256::update_metered(hash,bytes[offset..offset + count],source.work,pure,gs_work::uninterrupted);
        if status != 0 { return status; } offset += count;
    }
    return 0;
}
fn hash_finish<A>(adapter: A&, source: Source&, hash: gs_sha256::State&) -> gs_sha256::Digest {
    let cancelled = adapter.poll(); if cancelled != 0 { source.work.status = cancelled; return gs_sha256::Digest { status: cancelled }; }
    var pure = gs_work::Pure {};
    return gs_sha256::finish_metered(hash,source.work,pure,gs_work::uninterrupted);
}
fn index(p: const Pool&, b: const gs_memory::Broker&, source: const Source&, h: Handle) -> i64 {
    if p.closed || h.pool != p.identity || p.broker != b.identity || h.index < 0 || h.index >= p.jobs.len ||
       source.active_pool != p.identity || source.active_job != h.id { return -1; }
    let j .= p.jobs[h.index];
    return if j.active && j.id == h.id && j.connection_id == source.connection_id && j.source_file == source.file &&
        j.manifest.source_sequence == source.sequence && j.source_bytes == source.bytes &&
        gs_bytes::matches(j.manifest.source_uuid,0,source.uuid) && gs_bytes::matches(j.manifest.registry,0,source.contract.digest) &&
        gs_memory::connection_index(b,j.owner) >= 0 { h.index } else { -1 };
}
fn snapshot(j: const Job&, h: Handle) -> Result {
    var r = j.result; r.state = j.state; r.copied = j.copied; r.total = j.total; r.handle = h;
    r.cleanup_pending = j.active && j.state != COPYING && j.state != READY_TO_PUBLISH;
    return r;
}
fn allocate(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> Result {
    if p.identity == 0 || p.closed || p.broker != b.identity || a.metadata.retired ||
       a.metadata.identity != p.identity * 2 || gs_memory::connection_index(b,owner) < 0 { return Result { status: MISUSE }; }
    if p.next_id == 18446744073709551615 { return Result { status: 1011 }; }
    var i = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if i < 0 {
        var metadata = gs_memory::reserve(b,owner,gs_memory::METADATA,METADATA_CHARGE,METADATA_CHARGE);
        if metadata.status != 0 { return Result { status: metadata.status }; }
        var workspace = gs_memory::reserve(b,owner,gs_memory::QUERY,WORKSPACE_CHARGE,WORKSPACE_CHARGE);
        if workspace.status != 0 {
            let cleanup = gs_memory::release_reservation(b,metadata.handle);
            return Result { status: workspace.status, cleanup_status: cleanup };
        }
        var status = gs_memory::commit(b,metadata.handle); if status != 0 { return Result { status: status }; }
        status = gs_memory::commit(b,workspace.handle); if status != 0 { return Result { status: status }; }
        i = p.jobs.len; p.jobs.push(Job { physical: physical });
        a.metadata.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: METADATA_CHARGE, category: gs_memory::METADATA });
        a.workspace.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: WORKSPACE_CHARGE, category: gs_memory::QUERY });
    } else {
        let previous = p.jobs[i].physical;
        if !gs_memory::same_retained(previous,physical) {
            var status = gs_memory::transfer_retained(b,previous,gs_memory::METADATA,owner,gs_memory::METADATA,METADATA_CHARGE);
            if status != 0 { return Result { status: status }; }
            p.jobs[i].physical = physical; a.metadata.entries[i].owner = physical;
        }
        if !gs_memory::same_retained(a.workspace.entries[i].owner,physical) {
            let status = gs_memory::transfer_retained(b,a.workspace.entries[i].owner,gs_memory::QUERY,owner,gs_memory::QUERY,WORKSPACE_CHARGE);
            if status != 0 { return Result { status: status }; }
            a.workspace.entries[i].owner = physical;
        }
        var status = gs_memory::reuse_live(b,owner,gs_memory::METADATA,METADATA_CHARGE);
        if status != 0 { return Result { status: status }; }
        status = gs_memory::reuse_live(b,owner,gs_memory::QUERY,WORKSPACE_CHARGE);
        if status != 0 {
            return Result { status: status, cleanup_status: gs_memory::release_live(b,owner,gs_memory::METADATA,METADATA_CHARGE) };
        }
        // Reuse page/name storage in place: clearing 4 KiB of scratch on every
        // new job would be wasted work; exact reads overwrite it before use.
        p.free_slot = p.jobs[i].next_free;
        let job .= p.jobs[i]; job.next_free = -1; job.state = COPYING;
        job.temporary_length = 0; job.temp_owned = false; job.removal_pending = false; job.workspace_released = false;
        job.destination_exists = false; job.copied = 0; job.total = 0; job.supplied = false;
        job.hash = gs_sha256::State {}; job.source_hash = gs_sha256::State {};
        job.private_builder = false;
    }
    p.jobs[i].active = true; p.jobs[i].owner = owner; p.jobs[i].id = p.next_id; p.next_id += 1;
    return Result { handle: Handle { p.identity,i,p.jobs[i].id } };
}
fn close_owned<A>(adapter: A&, handle: u64&, r: Result&) {
    if handle == 0 { return; }
    var error = gs_native::Error {}; let status = adapter.close(handle,error);
    if status != 0 && r.cleanup_status == 0 { r.cleanup_status = status; r.cleanup_error = error; }
}
fn cleanup<A>(p: Pool&, b: gs_memory::Broker&, adapter: A&, source: Source&, h: Handle&) -> Result {
    let i = index(p,b,source,h); if i < 0 { return Result { status: MISUSE }; }
    let j .= p.jobs[i]; var r = j.result; r.cleanup_status = 0; r.cleanup_error = gs_native::Error {};
    if j.state == UNKNOWN { return snapshot(j,h); }
    close_owned(adapter,j.probe_file,r); close_owned(adapter,j.temp_file,r);
    if j.temp_owned && j.temp_file == 0 {
        var error = gs_native::Error {}; var status: i32 = 0;
        if !j.removal_pending {
            status = adapter.unlink(j.directory,j.temporary[..j.temporary_length],error);
            if status == 0 || status == gs_native::NOT_FOUND { j.removal_pending = true; status = 0; }
        }
        if status == 0 { status = adapter.sync_directory(j.directory,error); }
        if status == 0 { j.temp_owned = false; }
        else if r.cleanup_status == 0 { r.cleanup_status = status; r.cleanup_error = error; }
    }
    // Retain destination locks and source pin until owned cleanup succeeds.
    if r.cleanup_status == 0 && j.temp_file == 0 && j.probe_file == 0 && !j.temp_owned {
        close_owned(adapter,j.destination_file,r); close_owned(adapter,j.namespace_file,r);
    }
    if r.cleanup_status != 0 || j.temp_file != 0 || j.probe_file != 0 || j.destination_file != 0 || j.namespace_file != 0 {
        r.cleanup_pending = true; j.result = r; return snapshot(j,h);
    }
    var status: i32 = 0;
    if !j.workspace_released {
        status = gs_memory::release_live(b,j.owner,gs_memory::QUERY,WORKSPACE_CHARGE);
        if status == 0 { j.workspace_released = true; }
    }
    if status == 0 { status = gs_memory::release_live(b,j.owner,gs_memory::METADATA,METADATA_CHARGE); }
    if status != 0 { r.cleanup_status = status; r.cleanup_pending = true; j.result = r; return snapshot(j,h); }
    r.state = j.state; r.copied = j.copied; r.total = j.total; r.cleanup_pending = false; r.handle = Handle {};
    source.active_job = 0; source.active_pool = 0; j.active = false; j.next_free = p.free_slot; p.free_slot = i; h = Handle {};
    return r;
}
fn failed<A>(p: Pool&, b: gs_memory::Broker&, adapter: A&, source: Source&, h: Handle&, r: Result) -> Result {
    let j .= p.jobs[h.index]; j.result = r; j.state = if r.status == 1010 { CANCELLED } else { FAILED };
    return cleanup(p,b,adapter,source,h);
}
fn exact_read<A>(adapter: A&, file: u64, page: u8[:], offset: u64, phase: i32) -> Result {
    let transfer = adapter.read(file,page,offset);
    if transfer.cancelled { return Result { status: 1010, phase: phase }; }
    if transfer.status != 0 { return native_failure(transfer.status,transfer.error,phase); }
    return if transfer.bytes == page.len as u64 { Result {} } else { Result { status: CORRUPT, phase: phase } };
}
fn source_header<A>(adapter: A&, source: Source&, j: Job&) -> Result {
    for chunk in 8 { let spent = charge(adapter,source,1024); if spent != 0 { return Result { status: spent }; } }
    var info = gs_native::FileInfo {}; var error = gs_native::Error {};
    let stat = adapter.file_info(source.file,info,error); if stat != 0 { return native_failure(stat,error,PREFLIGHT); }
    if info.size != source.bytes || info.link_count != 1 || source.bytes < 12288 || source.bytes % 4096 != 0 || source.bytes > 9223372036854775807 {
        return Result { status: CORRUPT };
    }
    var r = exact_read(adapter,source.file,j.page,0,PREFLIGHT); if r.status != 0 { return r; }
    let identity = gs_format::decode_identity(j.page,source.contract);
    if identity.status != 0 { return Result { status: identity.status }; }
    if !gs_bytes::matches(identity.identity.uuid,0,source.uuid) { return Result { status: CORRUPT }; }
    r = exact_read(adapter,source.file,j.page,4096,PREFLIGHT); if r.status != 0 { return r; }
    let state = gs_format::decode_state(j.page,source.bytes);
    if state.status != 0 || state.state.sequence != source.sequence { return Result { status: if state.status != 0 { state.status } else { CORRUPT } }; }
    return Result {};
}
fn begin<A>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, source: Source&, destination: Destination) -> Result {
    if source.active_job != 0 { return Result { status: BUSY, subcode: BUSY_BACKUP_ACTIVE }; }
    if !source.locks_held || source.connection_id == 0 || source.retired || source.write_active || source.cursor_active ||
       !valid_name(source.name) || !valid_name(destination.name) { return Result { status: MISUSE }; }
    if source.cleanup_pending {
        return Result { status: if source.previous_cleanup.status != 0 { source.previous_cleanup.status } else { RECOVERY_REQUIRED },
            native_status: source.previous_cleanup.native_status, error: source.previous_cleanup.error,
            cleanup_status: source.previous_cleanup.secondary_status, cleanup_error: source.previous_cleanup.secondary_error, cleanup_pending: true };
    }
    var error = gs_native::Error {}; let supported, qualified = adapter.directory_qualified(destination.directory,error);
    if qualified != 0 { return native_failure(qualified,error,PREFLIGHT); }
    if !supported { return Result { status: 1002, native_status: gs_native::UNSUPPORTED }; }
    let initial_poll = adapter.poll(); if initial_poll != 0 { return Result { status: initial_poll }; }
    for i in p.jobs.len {
        let job .= p.jobs[i];
        let spent = charge(adapter,source,1); if spent != 0 { return Result { status: spent }; }
        if job.active && job.connection_id == source.connection_id { return Result { status: BUSY, subcode: BUSY_BACKUP_ACTIVE }; }
    }
    var r = allocate(p,a,b,owner); if r.status != 0 { return r; }
    var h = r.handle; let j .= p.jobs[h.index];
    source.active_pool = p.identity; source.active_job = h.id; j.connection_id = source.connection_id;
    j.source_file = source.file; j.source_bytes = source.bytes; j.directory = destination.directory;
    j.destination_length = destination.name.len; for i in destination.name.len { j.destination[i] = destination.name[i]; }
    j.manifest = Manifest { source_uuid: source.uuid, source_sequence: source.sequence, registry: source.contract.digest, file_bytes: source.bytes };
    j.total = source.bytes / 4096;
    var source_directory = gs_native::FileInfo {}; var destination_directory = gs_native::FileInfo {};
    var status = adapter.file_info(source.directory,source_directory,error);
    if status == 0 { status = adapter.file_info(destination.directory,destination_directory,error); }
    if status != 0 { return failed(p,b,adapter,source,h,native_failure(status,error,PREFLIGHT)); }
    if same_file(source_directory,destination_directory) && source.name == destination.name {
        return failed(p,b,adapter,source,h,Result { status: MISUSE, subcode: ALIAS });
    }
    r = source_header(adapter,source,j); if r.status != 0 { return failed(p,b,adapter,source,h,r); }
    // Stable per-basename lock inode, shared with open. Never unlink this inode.
    var lock_name: u8[MAX_NAME] = [0;MAX_NAME]; let suffix = ".gslock";
    for i in destination.name.len { lock_name[i] = destination.name[i]; }
    for i in suffix.len { lock_name[destination.name.len + i] = suffix[i]; }
    let lock_length = destination.name.len + suffix.len;
    var opened = adapter.open(destination.directory,lock_name[..lock_length],true);
    if opened.status == gs_native::NOT_FOUND {
        opened = adapter.create(destination.directory,lock_name[..lock_length]);
        if opened.status == gs_native::EXISTS { opened = adapter.open(destination.directory,lock_name[..lock_length],true); }
    }
    j.namespace_file = opened.handle;
    if opened.status != 0 { return failed(p,b,adapter,source,h,native_failure(opened.status,opened.error,PREFLIGHT)); }
    status = adapter.lock(j.namespace_file,error);
    if status != 0 { return failed(p,b,adapter,source,h,native_failure(status,error,PREFLIGHT)); }
    var lock_info = gs_native::FileInfo {};
    status = adapter.file_info(j.namespace_file,lock_info,error);
    if status != 0 { return failed(p,b,adapter,source,h,native_failure(status,error,PREFLIGHT)); }
    if lock_info.link_count != 1 { return failed(p,b,adapter,source,h,Result { status: MISUSE, subcode: ALIAS }); }
    opened = adapter.open(destination.directory,destination.name,true); j.destination_file = opened.handle;
    if opened.status != 0 && opened.status != gs_native::NOT_FOUND { return failed(p,b,adapter,source,h,native_failure(opened.status,opened.error,PREFLIGHT)); }
    j.destination_exists = opened.status == 0;
    if j.destination_exists {
        var source_info = gs_native::FileInfo {}; var destination_info = gs_native::FileInfo {};
        status = adapter.file_info(source.file,source_info,error);
        if status == 0 { status = adapter.file_info(j.destination_file,destination_info,error); }
        if status != 0 { return failed(p,b,adapter,source,h,native_failure(status,error,PREFLIGHT)); }
        if same_file(source_info,destination_info) || destination_info.link_count != 1 {
            return failed(p,b,adapter,source,h,Result { status: MISUSE, subcode: ALIAS });
        }
        status = adapter.lock(j.destination_file,error);
        if status != 0 { return failed(p,b,adapter,source,h,native_failure(status,error,PREFLIGHT)); }
    }
    let journal_suffix = ".gsjournal";
    for i in journal_suffix.len { lock_name[destination.name.len + i] = journal_suffix[i]; }
    opened = adapter.open(destination.directory,lock_name[..destination.name.len + journal_suffix.len],false); j.probe_file = opened.handle;
    if opened.status == 0 { return failed(p,b,adapter,source,h,Result { status: RECOVERY_REQUIRED }); }
    if opened.status != gs_native::NOT_FOUND { return failed(p,b,adapter,source,h,native_failure(opened.status,opened.error,PREFLIGHT)); }
    opened = adapter.temp_create(destination.directory,j.temporary,j.temporary_length); j.temp_file = opened.handle;
    // secure_temp_create may fail after namespace creation. Its returned name
    // is owned even when no file handle could be installed.
    j.temp_owned = gs_recovery::owned_stage_name(j.temporary,j.temporary_length);
    if opened.status != 0 { return failed(p,b,adapter,source,h,native_failure(opened.status,opened.error,COPY)); }
    if !j.temp_owned || j.temp_file == 0 { return failed(p,b,adapter,source,h,Result { status: IO, phase: COPY }); }
    status = adapter.random(j.manifest.backup_uuid,error);
    if status != 0 { return failed(p,b,adapter,source,h,native_failure(status,error,COPY)); }
    if gs_format::zero(j.manifest.backup_uuid) || gs_bytes::matches(j.manifest.backup_uuid,0,source.uuid) {
        return failed(p,b,adapter,source,h,Result { status: IO, phase: COPY });
    }
    j.result = Result {}; return snapshot(j,h);
}
// Per-page physical decoder. All pointers must be in-file; tree slots/cells,
// ordering, free-list records and reserved payload bytes are checked. Global
// reachability, catalog semantics and index/table equivalence belong to Verify.
fn physical<A>(adapter: A&, source: Source&, page: const u8[:], id: u64, sequence: u64, pages: u64) -> i32 {
    if page.len != 4096 || !gs_bytes::matches(page,0,"GSPG") { return CORRUPT; }
    // Independent read-side decoding shares only the CRC byte kernel and
    // field/cell rules. Each CRC byte spends work; real host cancellation is
    // checked between 1024-byte chunks. No duplicate checksum pass.
    var crc: u32 = 0xffffffff; var pure = gs_work::Pure {};
    for chunk in 4 {
        let cancelled = adapter.poll(); if cancelled != 0 { source.work.status = cancelled; return cancelled; }
        let updated, status = gs_page::crc32c_update_metered(crc,page[chunk * 1024..(chunk + 1) * 1024],
            if chunk == 0 { 32 } else { -1 },source.work,pure,gs_work::uninterrupted);
        if status != 0 { return status; } crc = updated;
    }
    if (crc ^ 0xffffffff) != gs_page::read_u32(page,32) { return CORRUPT; }
    if gs_page::read_u16(page,6) != 64 { return 1014; }
    let h = gs_page::Header { type_id: gs_page::read_u16(page,4), page_id: gs_page::read_u64(page,8),
        owner_id: gs_page::read_u64(page,16), sequence: gs_page::read_u64(page,24), flags: gs_page::read_u32(page,36),
        lower: gs_page::read_u16(page,40), upper: gs_page::read_u16(page,42), item_count: gs_page::read_u16(page,44),
        level: gs_page::read_u16(page,46), auxiliary_zero: gs_page::read_u64(page,48), auxiliary_one: gs_page::read_u64(page,56) };
    let valid = gs_page::validate_header_fields(h,id,sequence); if valid != 0 { return valid; }
    if h.auxiliary_zero != gs_page::NULL_PAGE && h.auxiliary_zero >= pages { return CORRUPT; }
    if h.type_id == gs_page::INTERNAL || h.type_id == gs_page::LEAF {
        let intervals = gs_page::validate_slotted_intervals(page); if intervals != 0 { return intervals; }
        if h.type_id == gs_page::LEAF && h.auxiliary_one != gs_page::NULL_PAGE && h.auxiliary_one >= pages { return CORRUPT; }
        var previous = gs_tree_page::Cell {}; var previous_offset: i64 = 0;
        for i in h.item_count {
            let spent = charge(adapter,source,1); if spent != 0 { return spent; }
            let slot = gs_tree_page::slot_at(page,i);
            let cell = gs_tree_page::decode_cell(page[slot.offset..slot.offset + slot.length],h);
            if cell.status != 0 { return cell.status; }
            if (cell.right_child != gs_page::NULL_PAGE && cell.right_child >= pages) ||
               (cell.first_overflow != gs_page::NULL_PAGE && cell.first_overflow >= pages) { return CORRUPT; }
            if i > 0 {
                if h.flags != gs_page::TREE_INDEX {
                    if previous.numeric_key >= cell.numeric_key { return CORRUPT; }
                } else {
                    var order: i32 = 0; let common = if previous.key_length < cell.key_length { previous.key_length } else { cell.key_length };
                    for byte in common {
                        let compared = charge(adapter,source,1); if compared != 0 { return compared; }
                        let left = page[previous_offset + previous.key_offset + byte]; let right = page[slot.offset + cell.key_offset + byte];
                        if left != right { order = if left < right { -1 } else { 1 }; break; }
                    }
                    if order == 0 {
                        order = if previous.key_length < cell.key_length { -1 } else if previous.key_length > cell.key_length { 1 }
                            else if previous.row_id < cell.row_id { -1 } else if previous.row_id > cell.row_id { 1 } else { 0 };
                    }
                    if order >= 0 { return CORRUPT; }
                }
            }
            previous = cell; previous_offset = slot.offset;
        }
    } else if h.type_id == gs_page::FREE_TRUNK {
        // At most 504 entries: O(P²) bounded comparisons, O(1) storage.
        // Explicit metering keeps constant-space duplicate detection honest.
        for i in h.item_count {
            let spent = charge(adapter,source,1); if spent != 0 { return spent; }
            let pointer = gs_page::read_u64(page,64 + 8 * i);
            if pointer < 2 || pointer >= pages || pointer == id { return CORRUPT; }
            for previous in i {
                let compared = charge(adapter,source,1); if compared != 0 { return compared; }
                if gs_page::read_u64(page,64 + 8 * previous) == pointer { return CORRUPT; }
            }
        }
        if !gs_format::zero(page[64 + 8 * (h.item_count as i64)..]) { return CORRUPT; }
    } else if h.type_id == gs_page::FREE {
        if !gs_format::zero(page[64..]) { return CORRUPT; }
    } else if h.type_id == gs_page::OVERFLOW {
        if !gs_format::zero(page[64 + (h.item_count as i64)..]) { return CORRUPT; }
    }
    return 0;
}
fn step<A>(p: Pool&, b: gs_memory::Broker&, adapter: A&, source: Source&, h: Handle, page_budget: u64) -> Result {
    let i = index(p,b,source,h); if i < 0 || page_budget == 0 { return Result { status: MISUSE }; }
    let j .= p.jobs[i]; if j.state != COPYING || j.private_builder { return Result { status: MISUSE, state: j.state }; }
    var count: u64 = 0;
    while count < page_budget && j.copied < j.total {
        var r = exact_read(adapter,j.source_file,j.page,j.copied * 4096,COPY);
        if r.status == 0 { let status = physical(adapter,source,j.page,j.copied,j.manifest.source_sequence,j.total); if status != 0 { r = Result { status: status, phase: COPY }; } }
        if r.status == 0 && j.supplied {
            let status = hash_update(adapter,source,j.source_hash,j.page);
            if status != 0 { r = Result { status: status, phase: COPY }; }
        }
        if r.status == 0 && j.copied == 0 {
            let identity = gs_format::Identity { uuid: j.manifest.backup_uuid };
            let status = gs_format::encode_identity(j.page,identity,source.contract);
            if status != 0 { r = Result { status: status, phase: COPY }; }
        }
        if r.status == 0 {
            let status = hash_update(adapter,source,j.hash,j.page);
            if status != 0 { r = Result { status: status, phase: COPY }; }
        }
        if r.status == 0 {
            let transfer = adapter.write(j.temp_file,j.page,j.copied * 4096);
            if transfer.cancelled { r = Result { status: 1010, phase: COPY }; }
            else if transfer.status != 0 { r = native_failure(transfer.status,transfer.error,COPY); }
            else if transfer.bytes != 4096 { r = Result { status: IO, phase: COPY }; }
        }
        if r.status != 0 { j.result = r; j.state = if r.status == 1010 { CANCELLED } else { FAILED }; return snapshot(j,h); }
        j.copied += 1; count += 1;
    }
    if j.copied == j.total { j.state = READY_TO_PUBLISH; }
    return snapshot(j,h);
}
// Verify(adapter,file,manifest,work,context) -> status is mandatory, even for
// physical-only hosts: its selected integrity policy is explicit, never faked.
fn validate<A,C,Verify>(adapter: A&, source: Source&, j: Job&, context: C&) -> Result {
    var error = gs_native::Error {}; var info = gs_native::FileInfo {};
    let stat = adapter.file_info(j.temp_file,info,error); if stat != 0 { return native_failure(stat,error,VALIDATION); }
    if info.size != j.manifest.file_bytes || info.link_count != 1 { return Result { status: CORRUPT, phase: VALIDATION }; }
    var hash = gs_sha256::State {};
    for id in j.total {
        var r = exact_read(adapter,j.temp_file,j.page,id * 4096,VALIDATION); if r.status != 0 { return r; }
        let checked = physical(adapter,source,j.page,id,j.manifest.source_sequence,j.total);
        if checked != 0 { return Result { status: checked, phase: VALIDATION }; }
        if id == 0 {
            let identity = gs_format::decode_identity(j.page,source.contract);
            if identity.status != 0 || !gs_bytes::matches(identity.identity.uuid,0,j.manifest.backup_uuid) { return Result { status: CORRUPT, phase: VALIDATION }; }
        } else if id == 1 {
            let state = gs_format::decode_state(j.page,j.manifest.file_bytes);
            if state.status != 0 || state.state.sequence != j.manifest.source_sequence { return Result { status: CORRUPT, phase: VALIDATION }; }
        }
        let status = hash_update(adapter,source,hash,j.page);
        if status != 0 { return Result { status: status, phase: VALIDATION }; }
    }
    let digest = hash_finish(adapter,source,hash);
    if digest.status != 0 { return Result { status: digest.status, phase: VALIDATION }; }
    if !gs_bytes::matches(digest.bytes,0,j.manifest.sha256) { return Result { status: CORRUPT, phase: VALIDATION }; }
    let verified = Verify(adapter,j.temp_file,j.manifest,source.work,context);
    return Result { status: verified, phase: VALIDATION };
}
fn finish<A,C,Verify>(p: Pool&, b: gs_memory::Broker&, adapter: A&, source: Source&, h: Handle&, context: C&) -> Result {
    let i = index(p,b,source,h); if i < 0 { return Result { status: MISUSE }; }
    let j .= p.jobs[i];
    if j.state == PUBLISHED || j.state == UNKNOWN || j.state == FAILED || j.state == CANCELLED { return cleanup(p,b,adapter,source,h); }
    if j.state != READY_TO_PUBLISH { return Result { status: MISUSE, state: j.state }; }
    let digest = hash_finish(adapter,source,j.hash);
    if digest.status != 0 { return failed(p,b,adapter,source,h,Result { status: digest.status, phase: VALIDATION }); }
    j.manifest.sha256 = digest.bytes;
    if j.supplied {
        let original = hash_finish(adapter,source,j.source_hash);
        if original.status != 0 { return failed(p,b,adapter,source,h,Result { status: original.status, phase: VALIDATION }); }
        if !gs_bytes::matches(original.bytes,0,j.supplied_manifest.sha256) { return failed(p,b,adapter,source,h,Result { status: CORRUPT, phase: VALIDATION }); }
    }
    var r = validate(adapter,source,j,context,Verify); if r.status != 0 { return failed(p,b,adapter,source,h,r); }
    var error = gs_native::Error {}; let synced = adapter.sync_file(j.temp_file,error);
    if synced != 0 { return failed(p,b,adapter,source,h,native_failure(synced,error,VALIDATION)); }
    let cancelled = adapter.poll(); if cancelled != 0 { return failed(p,b,adapter,source,h,Result { status: cancelled, phase: VALIDATION }); }
    // Mask only rename + namespace-sync. No copying, validation or cleanup is
    // hidden under the mask, and cancellation never overrides their outcome.
    adapter.mask_cancellation(true);
    var status = if j.destination_exists {
        adapter.replace(j.directory,j.temporary[..j.temporary_length],j.destination[..j.destination_length],error)
    } else { adapter.publish(j.directory,j.temporary[..j.temporary_length],j.destination[..j.destination_length],error) };
    if status == 0 { j.temp_owned = false; status = adapter.sync_directory(j.directory,error); }
    adapter.mask_cancellation(false);
    if j.temp_owned && (status == gs_native::EXISTS || status == gs_native::BUSY || status == gs_native::INVALID || status == gs_native::UNSUPPORTED) {
        return failed(p,b,adapter,source,h,native_failure(status,error,BACKUP_PUBLICATION));
    }
    if status != 0 {
        j.state = UNKNOWN; j.result = native_failure(status,error,BACKUP_PUBLICATION);
        j.result.effect = UNKNOWN_EFFECT; j.result.requires_validation = true;
        return cleanup(p,b,adapter,source,h);
    }
    j.state = PUBLISHED; j.result = Result { effect: REPLACED, phase: BACKUP_PUBLICATION, has_manifest: true, manifest: j.manifest };
    return cleanup(p,b,adapter,source,h);
}
// Resolve an ambiguous publication without ever repeating rename. Native file
// identities distinguish our completed image, the retained previous image, and
// unexpected external interference. Failed inspection keeps every ownership
// receipt and lock available for another inspection attempt.
fn resolve_unknown<A,C,Verify>(p: Pool&, b: gs_memory::Broker&, adapter: A&, source: Source&, h: Handle&, context: C&) -> Result {
    let i = index(p,b,source,h); if i < 0 { return Result { status: MISUSE }; }
    let j .= p.jobs[i]; if j.state != UNKNOWN { return Result { status: MISUSE, state: j.state }; }
    var error = gs_native::Error {};
    if j.probe_file != 0 {
        let closed = adapter.close(j.probe_file,error);
        if closed != 0 { j.result.cleanup_status = closed; j.result.cleanup_error = error; return snapshot(j,h); }
    }
    j.result.cleanup_status = 0; j.result.cleanup_error = gs_native::Error {};
    let opened = adapter.open(j.directory,j.destination[..j.destination_length],false); j.probe_file = opened.handle;
    var ours = false; var unchanged = false;
    if opened.status == gs_native::NOT_FOUND && !j.destination_exists { unchanged = true; }
    else if opened.status != 0 {
        j.result.cleanup_status = opened.status; j.result.cleanup_error = opened.error; return snapshot(j,h);
    } else {
        var current = gs_native::FileInfo {}; var temporary = gs_native::FileInfo {}; var previous = gs_native::FileInfo {};
        var status = adapter.file_info(j.probe_file,current,error);
        if status == 0 { status = adapter.file_info(j.temp_file,temporary,error); }
        if status == 0 && j.destination_exists { status = adapter.file_info(j.destination_file,previous,error); }
        if status != 0 { j.result.cleanup_status = status; j.result.cleanup_error = error; return snapshot(j,h); }
        ours = same_file(current,temporary); unchanged = j.destination_exists && same_file(current,previous);
        if !ours && !unchanged { j.result.cleanup_status = CORRUPT; return snapshot(j,h); }
    }
    if ours {
        let checked = validate(adapter,source,j,context,Verify);
        if checked.status != 0 { j.result.cleanup_status = checked.status; j.result.cleanup_error = checked.error; return snapshot(j,h); }
        let synced = adapter.sync_file(j.temp_file,error);
        if synced != 0 { j.result.cleanup_status = synced; j.result.cleanup_error = error; return snapshot(j,h); }
    }
    let synced = adapter.sync_directory(j.directory,error);
    if synced != 0 { j.result.cleanup_status = synced; j.result.cleanup_error = error; return snapshot(j,h); }
    if ours {
        j.temp_owned = false; j.state = PUBLISHED;
        j.result = Result { effect: REPLACED, phase: BACKUP_PUBLICATION, has_manifest: true, manifest: j.manifest };
    } else {
        j.state = FAILED; j.result.effect = UNCHANGED; j.result.requires_validation = false;
    }
    return cleanup(p,b,adapter,source,h);
}
fn cancel<A>(p: Pool&, b: gs_memory::Broker&, adapter: A&, source: Source&, h: Handle&) -> Result {
    let i = index(p,b,source,h); if i < 0 { return Result { status: MISUSE }; }
    let j .= p.jobs[i];
    if j.state == COPYING || j.state == READY_TO_PUBLISH { j.state = CANCELLED; j.result = Result { state: CANCELLED, phase: CLEANUP }; }
    return cleanup(p,b,adapter,source,h);
}
fn blocking<A,C,Verify>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, source: Source&, destination: Destination, context: C&, pages_per_step: u64) -> Result {
    if pages_per_step == 0 { return Result { status: MISUSE }; }
    var result = begin(p,a,b,owner,adapter,source,destination); if result.status != 0 { return result; }
    var h = result.handle;
    while result.state == COPYING {
        result = step(p,b,adapter,source,h,pages_per_step);
        if result.status != 0 { return cancel(p,b,adapter,source,h); }
    }
    return finish(p,b,adapter,source,h,context,Verify);
}
fn manifest_supported(m: const Manifest&, source: const Source&) -> bool {
    return m.format_revision == gs_format::FORMAT_REVISION && m.page_bytes == 4096 && m.sql_revision == gs_format::SQL_REVISION &&
        m.catalog_revision == gs_format::CATALOG_REVISION && m.key_revision == gs_format::KEY_REVISION &&
        m.checksum_revision == gs_format::CRC32C_ID && gs_bytes::matches(m.registry,0,source.contract.digest) &&
        m.file_bytes == source.bytes && m.source_sequence == source.sequence && gs_bytes::matches(m.backup_uuid,0,source.uuid);
}
// The input backup must be opened read-only with its lifetime locks retained;
// Source describes that closed-to-SQL backup image. The destination is never
// an open SQL connection: its namespace/file exclusive locks prove closure.
fn restore_begin<A>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, source: Source&, destination: Destination, supplied: bool, manifest: const Manifest&) -> Result {
    if supplied && !manifest_supported(manifest,source) { return Result { status: CORRUPT, phase: VALIDATION }; }
    let r = begin(p,a,b,owner,adapter,source,destination);
    if r.status == 0 {
        let j .= p.jobs[r.handle.index]; j.manifest.restored = true;
        j.supplied = supplied; j.supplied_manifest = manifest;
    }
    return r;
}
fn restore<A,C,Verify>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, source: Source&, destination: Destination, supplied: bool, manifest: const Manifest&, context: C&, pages_per_step: u64) -> Result {
    if pages_per_step == 0 { return Result { status: MISUSE }; }
    var result = restore_begin(p,a,b,owner,adapter,source,destination,supplied,manifest); if result.status != 0 { return result; }
    var h = result.handle;
    while result.state == COPYING {
        result = step(p,b,adapter,source,h,pages_per_step);
        if result.status != 0 { return cancel(p,b,adapter,source,h); }
    }
    return finish(p,b,adapter,source,h,context,Verify);
}
// The same namespace/alias/journal/qualification preflight and resource owner
// serve compaction. The builder writes this exact fd, never a second image.
// Ordinary backup_step cannot consume a private build job.
fn private_begin<A>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, source: Source&, destination: Destination) -> Result {
    let result = begin(p,a,b,owner,adapter,source,destination);
    if result.status == 0 { p.jobs[result.handle.index].private_builder = true; p.jobs[result.handle.index].total = 0; }
    return result;
}
// Called only after the builder has independently proved ordered logical
// equivalence. Read/hash the completed image in place; finish still independently
// rereads/physically validates, invokes its mandatory FULL hook, syncs, then
// publishes. An error leaves the real job available for ordinary cleanup retry.
fn private_complete<A>(p: Pool&, b: gs_memory::Broker&, adapter: A&, source: Source&, h: Handle, bytes: u64) -> Result {
    let i = index(p,b,source,h); if i < 0 { return Result { status: MISUSE }; }
    let j .= p.jobs[i];
    if !j.private_builder || j.state != COPYING || bytes < 12288 || bytes % 4096 != 0 || bytes > 9223372036854775807 {
        return Result { status: MISUSE };
    }
    var error = gs_native::Error {}; var info = gs_native::FileInfo {};
    let stat = adapter.file_info(j.temp_file,info,error);
    if stat != 0 { j.result = native_failure(stat,error,VALIDATION); j.state = FAILED; return snapshot(j,h); }
    if info.size != bytes || info.link_count != 1 { j.result = Result { status: CORRUPT, phase: VALIDATION }; j.state = FAILED; return snapshot(j,h); }
    j.manifest.file_bytes = bytes; j.total = bytes / 4096; j.copied = 0; j.hash = gs_sha256::State {};
    while j.copied < j.total {
        var result = exact_read(adapter,j.temp_file,j.page,j.copied * 4096,VALIDATION);
        if result.status == 0 {
            let status = hash_update(adapter,source,j.hash,j.page);
            if status != 0 { result = Result { status: status, phase: VALIDATION }; }
        }
        if result.status != 0 { j.result = result; j.state = if result.status == 1010 { CANCELLED } else { FAILED }; return snapshot(j,h); }
        j.copied += 1;
    }
    j.state = READY_TO_PUBLISH; return snapshot(j,h);
}

fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity { return MISUSE; }
    for i in p.jobs.len { if p.jobs[i].active { return BUSY; } }
    a.metadata.retired = true; a.workspace.retired = true; p.closed = true; return 0;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    var status: i32 = 0;
    if !a.metadata.closed { status = gs_vector_pool::finish_after_scope(a.metadata,b); if status != 0 { return status; } }
    return gs_vector_pool::finish_after_scope(a.workspace,b);
}

// Fixed little-endian external value, not a second atomically-published file.
// Reserved bytes/flags are rejected, so identifiers cannot be silently lost.
const MANIFEST_BYTES: i64 = 160;
struct ManifestResult { status: i32 = 0, manifest: Manifest = Manifest {} }
fn encode_manifest(output: u8[:], m: const Manifest&) -> i32 {
    if output.len != MANIFEST_BYTES { return MISUSE; }
    for &byte in output { byte = 0; }
    let magic = "GSBAK001"; for i in 8 { output[i] = magic[i]; }
    gs_page::write_u32(output,8,1); gs_page::write_u32(output,12,if m.restored { 1 } else { 0 });
    for i in 16 { output[16 + i] = m.source_uuid[i]; output[32 + i] = m.backup_uuid[i]; output[80 + i] = m.registry[i]; }
    gs_page::write_u64(output,48,m.source_sequence);
    gs_page::write_u32(output,56,m.format_revision); gs_page::write_u32(output,60,m.page_bytes);
    gs_page::write_u32(output,64,m.sql_revision); gs_page::write_u32(output,68,m.catalog_revision);
    gs_page::write_u32(output,72,m.key_revision); gs_page::write_u32(output,76,m.checksum_revision);
    gs_page::write_u64(output,96,m.file_bytes); for i in 32 { output[104 + i] = m.sha256[i]; }
    return 0;
}
fn decode_manifest(bytes: const u8[:]) -> ManifestResult {
    if bytes.len != MANIFEST_BYTES || !gs_bytes::matches(bytes,0,"GSBAK001") { return ManifestResult { status: CORRUPT }; }
    if gs_page::read_u32(bytes,8) != 1 || gs_page::read_u32(bytes,12) > 1 { return ManifestResult { status: 1014 }; }
    if !gs_format::zero(bytes[136..]) { return ManifestResult { status: CORRUPT }; }
    var m = Manifest { source_sequence: gs_page::read_u64(bytes,48), format_revision: gs_page::read_u32(bytes,56),
        page_bytes: gs_page::read_u32(bytes,60), sql_revision: gs_page::read_u32(bytes,64),
        catalog_revision: gs_page::read_u32(bytes,68), key_revision: gs_page::read_u32(bytes,72),
        checksum_revision: gs_page::read_u32(bytes,76), file_bytes: gs_page::read_u64(bytes,96), restored: gs_page::read_u32(bytes,12) == 1 };
    for i in 16 { m.source_uuid[i] = bytes[16 + i]; m.backup_uuid[i] = bytes[32 + i]; m.registry[i] = bytes[80 + i]; }
    for i in 32 { m.sha256[i] = bytes[104 + i]; }
    if m.file_bytes < 12288 || m.file_bytes > 9223372036854775807 || m.file_bytes % 4096 != 0 { return ManifestResult { status: CORRUPT }; }
    return ManifestResult { manifest: m };
}
