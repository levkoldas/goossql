import .runtime;
import .backup;
import .database_create;
import .integrity_backup;
import .operation;
namespace gs_c_administration_state;

const BACKUP: u8 = 1;
const RESTORE: u8 = 2;
const COMPACT: u8 = 3;
const INTEGRITY: u8 = 4;
const CREATE: u8 = 5;
const SLOT_CHARGE: u64 = 8192;
struct Options {
    operation: gs_operation::Options = gs_operation::Options {},
    integrity: u8 = gs_integrity::FULL, pages_per_step: u64 = 128,
    sort_bytes: i64 = 262144, bitmap_bytes: i64 = 262144,
    byte_limit: u64 = 9223372036854775807
}
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0,
    subcode: u32 = 0, restore_status: i32 = 0,
    job: gs_runtime::Handle = gs_runtime::Handle {},
    backup: gs_backup::Result = gs_backup::Result {},
    integrity: gs_integrity::Result = gs_integrity::Result {},
    recovery: gs_recovery::Result = gs_recovery::Result {},
    polling: gs_polling::Native = gs_polling::Native {},
    accounting: gs_native_budget::Result = gs_native_budget::Result {}
}
struct Record {
    active: bool = false, ledger_live: bool = false, kind: u8 = 0, next_free: i64 = -1,
    connection: gs_runtime::Handle = gs_runtime::Handle {}, job: gs_runtime::Handle = gs_runtime::Handle {},
    owner: gs_memory::Handle = gs_memory::Handle {}, options: Options = Options {},
    source: gs_backup::Source = gs_backup::Source { connection_id: 0, directory: 0, file: 0, name: "",
        uuid: [0;16], sequence: 0, bytes: 0, contract: gs_format::Contract { digest: [0;16] } },
    handle: gs_backup::Handle = gs_backup::Handle {}, directory: u64 = 0,
    polling: gs_polling::Native = gs_polling::Native {}, io: gs_native::IOBudget = gs_native::IOBudget {},
    creation: gs_database_create::Context = gs_database_create::Context {},
    creation_lease: gs_host::Lease = gs_host::Lease {},
    build_lease: gs_host::Lease = gs_host::Lease {},
    physical_lease: gs_host::Lease = gs_host::Lease {}, logical_lease: gs_host::Lease = gs_host::Lease {},
    attachment: gs_integrity_backup::Attachment = gs_integrity_backup::Attachment {},
    run: gs_temporary::RunHandle = gs_temporary::RunHandle {},
    ownership_input: gs_query_rows::Handle = gs_query_rows::Handle {},
    ownership_sorted: gs_query_sort::Handle = gs_query_sort::Handle {},
    comparison: gs_integrity_logical::Comparison = gs_integrity_logical::Comparison {},
    result: Result = Result {}
}
root struct Directory {
    identity: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {}, broker: u64 = 0,
    closed: bool = false, free_slot: i64 = -1, records: Record[>..] = []
}
var directory = Directory {};
var backups = gs_backup::Pool {};
var backup_accounting = gs_backup::Accounting {};

// These are actual program-lifetime owners, never a borrowed-reference carrier.
// Ledger capacity belongs to the runtime metadata account, not a closed source.
fn initialize(b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if directory.identity != 0 || identity == 0 || identity >= 9223372036854775807 { return gs_memory::MISUSE; }
    let status = gs_backup::init(backups,backup_accounting,b,owner,identity + 1);
    if status != 0 { return status; }
    directory.identity = identity; directory.owner = owner; directory.broker = b.identity; return 0;
}
fn allocate(b: gs_memory::Broker&) -> i64, i32 {
    if directory.identity == 0 || directory.closed || directory.broker != b.identity { return -1,gs_memory::MISUSE; }
    var index = directory.free_slot;
    if index < 0 {
        if directory.records.len as u64 >= gs_memory::MAX_LIMIT / SLOT_CHARGE { return -1,gs_memory::LIMIT; }
        var admitted = gs_memory::reserve(b,directory.owner,gs_memory::METADATA,SLOT_CHARGE,SLOT_CHARGE);
        if admitted.status != 0 { return -1,admitted.status; }
        let status = gs_memory::commit(b,admitted.handle); if status != 0 { return -1,status; }
        index = directory.records.len; directory.records.push(Record {});
    } else {
        let status = gs_memory::reuse_live(b,directory.owner,gs_memory::METADATA,SLOT_CHARGE);
        if status != 0 { return -1,status; }
        directory.free_slot = directory.records[index].next_free;
    }
    directory.records[index].active = true; directory.records[index].ledger_live = true;
    directory.records[index].next_free = -1; return index,0;
}
fn uncharge(b: gs_memory::Broker&, index: i64) -> i32 {
    if index < 0 || index >= directory.records.len || !directory.records[index].active { return gs_memory::MISUSE; }
    if !directory.records[index].ledger_live { return 0; }
    let status = gs_memory::release_live(b,directory.owner,gs_memory::METADATA,SLOT_CHARGE);
    if status == 0 { directory.records[index].ledger_live = false; } return status;
}
fn release(b: gs_memory::Broker&, index: i64) -> i32 {
    if index < 0 || index >= directory.records.len || !directory.records[index].active { return gs_memory::MISUSE; }
    let status = uncharge(b,index); if status != 0 { return status; }
    directory.records[index] = Record { next_free: directory.free_slot }; directory.free_slot = index; return 0;
}
fn retire(b: gs_memory::Broker&) -> i32 {
    if directory.identity == 0 || directory.closed || directory.broker != b.identity { return gs_memory::MISUSE; }
    for record in directory.records { if record.active { return gs_memory::BUSY; } }
    let status = gs_backup::retire(backups,backup_accounting,b); if status != 0 { return status; }
    directory.closed = true; return 0;
}
