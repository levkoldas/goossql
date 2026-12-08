import .backup;
import .host;
namespace gs_database_create;

// PDF §19 Initial creation. Namespace-before-inode locks and the same private
// name ownership/close helpers as backup/recovery; no transaction or SQL layer.
// Exactly three page encodes/writes: O(page bytes + name bytes), O(1) storage.
// The caller admits CHARGE before constructing Context and its 4096-byte page,
// retains that lease and the borrowed directory through cleanup/inspection, and
// uses the SAME adapter/work/I/O budgets as the enclosing public operation.
// With budget_io, the owner must also inspect adapter.accounting_failure and
// reconcile its tracker before retrying; pending native handles remain in c.
const CHARGE: u64 = 8192;
const PREFLIGHT: i32 = 0;
const BUILD: i32 = 1;
const VALIDATION: i32 = 2;
const CREATION_PUBLICATION: i32 = 3;
const CLEANUP: i32 = 4;
const CREATED: i32 = 4;
struct Context {
    active: bool = false, unknown: bool = false, published: bool = false,
    directory: u64 = 0, namespace_file: u64 = 0, file: u64 = 0, probe: u64 = 0,
    temp_owned: bool = false, removal_pending: bool = false,
    name: u8[255] = [0;255], name_length: i64 = 0,
    temporary: u8[255] = [0;255], temporary_length: i64 = 0,
    uuid: u8[16] = [0;16], result: gs_backup::Result = gs_backup::Result {}
}
fn resources(c: const Context&) -> bool {
    return c.namespace_file != 0 || c.file != 0 || c.probe != 0 || c.temp_owned;
}
fn snapshot(c: const Context&) -> gs_backup::Result {
    var r = c.result; r.cleanup_pending = c.active; return r;
}
fn charge<A>(adapter: A&, work: gs_work::Meter&, units: u64) -> i32 {
    var left = units;
    while left != 0 {
        let step = min(left,1024);
        if work.status != 0 { return work.status; }
        if work.until_poll < step {
            let cancelled = adapter.poll();
            if cancelled != 0 { work.status = cancelled; return cancelled; }
        }
        var pure = gs_work::Pure {};
        if !gs_work::spend(work,pure,step,gs_work::uninterrupted) { return work.status; }
        left -= step;
    }
    return 0;
}
// UNKNOWN is not cleanup authorization. All names and handles survive until
// inspect proves either our published inode or an absent destination. The lock
// inode is persistent and is NEVER removed, even after failed initial creation.
fn cleanup<A>(adapter: A&, c: Context&) -> gs_backup::Result {
    if !c.active { return gs_backup::Result { status: gs_backup::MISUSE }; }
    if c.unknown { return snapshot(c); }
    var r = c.result; r.cleanup_status = 0; r.cleanup_error = gs_native::Error {};
    gs_backup::close_owned(adapter,c.probe,r); gs_backup::close_owned(adapter,c.file,r);
    if c.temp_owned && c.file == 0 && c.probe == 0 {
        var error = gs_native::Error {}; var status: i32 = 0;
        if !c.removal_pending {
            status = adapter.unlink(c.directory,c.temporary[..c.temporary_length],error);
            if status == 0 || status == gs_native::NOT_FOUND { c.removal_pending = true; status = 0; }
        }
        if status == 0 { status = adapter.sync_directory(c.directory,error); }
        if status == 0 { c.temp_owned = false; }
        else if r.cleanup_status == 0 { r.cleanup_status = status; r.cleanup_error = error; }
    }
    if r.cleanup_status == 0 && c.file == 0 && c.probe == 0 && !c.temp_owned {
        gs_backup::close_owned(adapter,c.namespace_file,r);
    }
    c.result = r;
    if !resources(c) && r.cleanup_status == 0 { c.active = false; }
    return snapshot(c);
}
fn failed<A>(adapter: A&, c: Context&, result: gs_backup::Result) -> gs_backup::Result {
    c.result = result; return cleanup(adapter,c);
}
fn admitted(broker: const gs_memory::Broker&, lease: gs_host::Lease, page: const u8[:]) -> bool {
    return page.len == 4096 && gs_host::lease_valid(broker,lease,CHARGE) && lease.category == gs_memory::METADATA;
}
fn encode(page: u8[:], id: u64, uuid: u8[16]) -> i32 {
    if id == 0 { let identity = gs_format::Identity { uuid: uuid }; return gs_format::encode_current_identity(page,identity); }
    if id == 1 { let state = gs_format::State {}; return gs_format::encode_state(page,state); }
    if id != 2 { return gs_backup::MISUSE; }
    gs_tree_page::zero_page(page);
    let header = gs_page::Header { type_id: gs_page::LEAF, page_id: 2, owner_id: 1,
        sequence: 0, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 };
    return gs_page::encode_common_header(page,header);
}
// A complete verifier for the initial format, not a general FULL checker: there
// are no cells, free pages, user objects or overflow chains to traverse.
fn validate<A>(adapter: A&, c: Context&, page: u8[:], work: gs_work::Meter&) -> gs_backup::Result {
    var info = gs_native::FileInfo {}; var error = gs_native::Error {};
    let stat = adapter.file_info(c.file,info,error);
    if stat != 0 { return gs_backup::native_failure(stat,error,VALIDATION); }
    if info.size != 12288 || info.link_count != 1 { return gs_backup::Result { status: gs_backup::CORRUPT, phase: VALIDATION }; }
    for id in 3 as u64 {
        let spent = charge(adapter,work,8192);
        if spent != 0 { return gs_backup::Result { status: spent, phase: VALIDATION }; }
        let read = gs_backup::exact_read(adapter,c.file,page,id * 4096,VALIDATION);
        if read.status != 0 { return read; }
        if id == 0 {
            let decoded = gs_format::decode_current_identity(page);
            if decoded.status != 0 { return gs_backup::Result { status: decoded.status, phase: VALIDATION }; }
            if !gs_bytes::matches(decoded.identity.uuid,0,c.uuid) || gs_format::zero(c.uuid) {
                return gs_backup::Result { status: gs_backup::CORRUPT, phase: VALIDATION };
            }
        } else if id == 1 {
            let decoded = gs_format::decode_state(page,12288); let state = decoded.state;
            if decoded.status != 0 { return gs_backup::Result { status: decoded.status, phase: VALIDATION }; }
            if state.sequence != 0 || state.catalog_root != 2 || state.page_count != 3 || state.free_head != gs_page::NULL_PAGE ||
               state.next_object_id != 16 || state.catalog_generation != 0 || state.statistics_generation != 0 || state.application_version != 0 {
                return gs_backup::Result { status: gs_backup::CORRUPT, phase: VALIDATION };
            }
        } else {
            let decoded = gs_tree_page::validate_page(page,2,0,gs_page::TREE_CATALOG,1); let h = decoded.header;
            if decoded.status != 0 { return gs_backup::Result { status: decoded.status, phase: VALIDATION }; }
            if h.type_id != gs_page::LEAF || h.item_count != 0 || h.level != 0 || h.lower != 64 || h.upper != 4096 ||
               h.auxiliary_zero != gs_page::NULL_PAGE || h.auxiliary_one != gs_page::NULL_PAGE {
                return gs_backup::Result { status: gs_backup::CORRUPT, phase: VALIDATION };
            }
        }
    }
    return gs_backup::Result {};
}
// directory is already opened/accounted by the public owner. No default UUID or
// explicit foreign contract is accepted: secure adapter randomness and the
// current checked-in registry are mandatory. Native qualification remains zero.
fn create<A>(adapter: A&, c: Context&, broker: const gs_memory::Broker&, lease: gs_host::Lease,
    directory: u64, name: const u8[:], page: u8[:], work: gs_work::Meter&) -> gs_backup::Result {
    if c.active || resources(c) || directory == 0 || !gs_backup::valid_name(name) || !admitted(broker,lease,page) {
        return gs_backup::Result { status: gs_backup::MISUSE };
    }
    let qualified = gs_recovery::qualified_directory(adapter,directory);
    if qualified.status != 0 { return gs_backup::Result { status: qualified.status, native_status: qualified.native_status, error: qualified.error }; }
    let initial = adapter.poll(); if initial != 0 { return gs_backup::Result { status: initial }; }
    let spent = charge(adapter,work,name.len as u64 + 10);
    if spent != 0 { return gs_backup::Result { status: spent }; }
    c.active = true; c.unknown = false; c.published = false; c.removal_pending = false; c.result = gs_backup::Result {};
    c.directory = directory; c.name_length = name.len; c.name[..name.len].move_from(name);
    // Reuse admitted page bytes for derived names before the first page encode.
    page[..name.len].move_from(name); page[name.len..name.len + 7].move_from(".gslock");
    var opened = adapter.open(directory,page[..name.len + 7],true); var created_lock = false;
    if opened.status == gs_native::NOT_FOUND && opened.handle == 0 {
        opened = adapter.create(directory,page[..name.len + 7]); created_lock = opened.status == 0;
        if opened.status == gs_native::EXISTS && opened.handle == 0 { opened = adapter.open(directory,page[..name.len + 7],true); }
    }
    c.namespace_file = opened.handle;
    if opened.status != 0 { return failed(adapter,c,gs_backup::native_failure(opened.status,opened.error,PREFLIGHT)); }
    var error = gs_native::Error {}; var status = adapter.lock(c.namespace_file,error);
    if status != 0 { return failed(adapter,c,gs_backup::native_failure(status,error,PREFLIGHT)); }
    var lock_info = gs_native::FileInfo {}; status = adapter.file_info(c.namespace_file,lock_info,error);
    if status != 0 { return failed(adapter,c,gs_backup::native_failure(status,error,PREFLIGHT)); }
    if lock_info.link_count != 1 { return failed(adapter,c,gs_backup::Result { status: gs_backup::MISUSE, subcode: gs_backup::ALIAS }); }
    if created_lock {
        status = adapter.sync_file(c.namespace_file,error);
        if status == 0 { status = adapter.sync_directory(directory,error); }
        if status != 0 { return failed(adapter,c,gs_backup::native_failure(status,error,PREFLIGHT)); }
    }
    opened = adapter.open(directory,name,false); c.probe = opened.handle;
    if opened.status == 0 { return failed(adapter,c,gs_backup::native_failure(gs_native::EXISTS,gs_native::Error { code: gs_native::EXISTS },PREFLIGHT)); }
    if opened.status != gs_native::NOT_FOUND || c.probe != 0 { return failed(adapter,c,gs_backup::native_failure(opened.status,opened.error,PREFLIGHT)); }
    page[name.len..name.len + 10].move_from(".gsjournal");
    opened = adapter.open(directory,page[..name.len + 10],false); c.probe = opened.handle;
    if opened.status == 0 { return failed(adapter,c,gs_backup::Result { status: gs_backup::RECOVERY_REQUIRED }); }
    if opened.status != gs_native::NOT_FOUND || c.probe != 0 { return failed(adapter,c,gs_backup::native_failure(opened.status,opened.error,PREFLIGHT)); }
    opened = adapter.temp_create(directory,c.temporary,c.temporary_length); c.file = opened.handle;
    c.temp_owned = gs_recovery::owned_stage_name(c.temporary,c.temporary_length);
    if opened.status != 0 { return failed(adapter,c,gs_backup::native_failure(opened.status,opened.error,BUILD)); }
    if !c.temp_owned || c.file == 0 { return failed(adapter,c,gs_backup::Result { status: gs_backup::IO, phase: BUILD }); }
    status = adapter.lock(c.file,error);
    if status != 0 { return failed(adapter,c,gs_backup::native_failure(status,error,BUILD)); }
    status = adapter.random(c.uuid,error);
    if status != 0 { return failed(adapter,c,gs_backup::native_failure(status,error,BUILD)); }
    if gs_format::zero(c.uuid) { return failed(adapter,c,gs_backup::Result { status: gs_backup::IO, phase: BUILD }); }
    for id in 3 as u64 {
        let charged = charge(adapter,work,8192);
        if charged != 0 { return failed(adapter,c,gs_backup::Result { status: charged, phase: BUILD }); }
        let encoded = encode(page,id,c.uuid);
        if encoded != 0 { return failed(adapter,c,gs_backup::Result { status: encoded, phase: BUILD }); }
        let transfer = adapter.write(c.file,page,id * 4096);
        if transfer.cancelled { return failed(adapter,c,gs_backup::Result { status: 1010, phase: BUILD }); }
        if transfer.status != 0 { return failed(adapter,c,gs_backup::native_failure(transfer.status,transfer.error,BUILD)); }
        if transfer.bytes != 4096 { return failed(adapter,c,gs_backup::Result { status: gs_backup::IO, phase: BUILD }); }
    }
    let checked = validate(adapter,c,page,work); if checked.status != 0 { return failed(adapter,c,checked); }
    status = adapter.sync_file(c.file,error);
    if status != 0 { return failed(adapter,c,gs_backup::native_failure(status,error,VALIDATION)); }
    let cancelled = adapter.poll(); if cancelled != 0 { return failed(adapter,c,gs_backup::Result { status: cancelled, phase: VALIDATION }); }
    // Same publication critical section as backup: only no-replace rename and
    // directory sync are cancellation-masked. No retry ever repeats publication.
    adapter.mask_cancellation(true);
    status = adapter.publish(directory,c.temporary[..c.temporary_length],c.name[..c.name_length],error);
    if status == 0 { c.temp_owned = false; c.published = true; status = adapter.sync_directory(directory,error); }
    adapter.mask_cancellation(false);
    if !c.published && (status == gs_native::EXISTS || status == gs_native::BUSY || status == gs_native::INVALID || status == gs_native::UNSUPPORTED) {
        return failed(adapter,c,gs_backup::native_failure(status,error,CREATION_PUBLICATION));
    }
    if status != 0 {
        c.unknown = true; c.result = gs_backup::native_failure(status,error,CREATION_PUBLICATION);
        c.result.effect = gs_backup::UNKNOWN_EFFECT; c.result.requires_validation = true; return snapshot(c);
    }
    c.result = gs_backup::Result { effect: CREATED, phase: CREATION_PUBLICATION };
    return cleanup(adapter,c);
}
// Check destination BEFORE any new create attempt. Compare real inode identity,
// then authenticate all three pages and repeat only sync barriers. An unexpected
// destination is not ours to delete or replace; retain UNKNOWN for the owner.
fn inspect<A>(adapter: A&, c: Context&, broker: const gs_memory::Broker&, lease: gs_host::Lease,
    page: u8[:], work: gs_work::Meter&) -> gs_backup::Result {
    if !c.active || !c.unknown || !admitted(broker,lease,page) { return gs_backup::Result { status: gs_backup::MISUSE }; }
    var error = gs_native::Error {}; c.result.cleanup_status = 0; c.result.cleanup_error = gs_native::Error {};
    gs_backup::close_owned(adapter,c.probe,c.result);
    if c.result.cleanup_status != 0 || c.probe != 0 { return snapshot(c); }
    let opened = adapter.open(c.directory,c.name[..c.name_length],false); c.probe = opened.handle;
    var ours = false; var absent = opened.status == gs_native::NOT_FOUND && c.probe == 0;
    if opened.status == 0 {
        var current = gs_native::FileInfo {}; var temporary = gs_native::FileInfo {};
        var status = adapter.file_info(c.probe,current,error);
        if status == 0 { status = adapter.file_info(c.file,temporary,error); }
        if status != 0 { c.result.cleanup_status = status; c.result.cleanup_error = error; return snapshot(c); }
        ours = gs_backup::same_file(current,temporary);
        if !ours { c.result.cleanup_status = gs_backup::CORRUPT; return snapshot(c); }
    } else if !absent { c.result.cleanup_status = opened.status; c.result.cleanup_error = opened.error; return snapshot(c); }
    if absent && c.published { c.result.cleanup_status = gs_backup::CORRUPT; return snapshot(c); }
    if ours {
        let checked = validate(adapter,c,page,work);
        if checked.status != 0 { c.result.cleanup_status = checked.status; c.result.cleanup_error = checked.error; return snapshot(c); }
        let status = adapter.sync_file(c.file,error);
        if status != 0 { c.result.cleanup_status = status; c.result.cleanup_error = error; return snapshot(c); }
    }
    let synced = adapter.sync_directory(c.directory,error);
    if synced != 0 { c.result.cleanup_status = synced; c.result.cleanup_error = error; return snapshot(c); }
    c.unknown = false;
    if ours { c.published = true; c.temp_owned = false; c.result = gs_backup::Result { effect: CREATED, phase: CREATION_PUBLICATION }; }
    else { c.result.effect = gs_backup::UNCHANGED; c.result.requires_validation = false; }
    return cleanup(adapter,c);
}
