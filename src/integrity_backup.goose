import .backup;
import .integrity_logical;
namespace gs_integrity_backup;

struct Options { cache_identity: u64, key0: u64, key1: u64 }
// Numeric cleanup receipt, not an fd owner. The backup job retains the immutable
// unpublished fd and source pin until this attachment is successfully closed.
struct Attachment { db: i64 = -1 }
fn close(pager: gs_pager::Store&, broker: gs_memory::Broker&, attachment: Attachment&) -> i32 {
    if attachment.db < 0 { return 0; }
    let status = gs_pager::close(pager,broker,attachment.db);
    if status == 0 { attachment.db = -1; } return status;
}
// No recovery, journal probing, fd close, unlink, publication or source writes.
// The caller owns the fd even if the pager retains a failed attachment.
fn attach<A>(pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, file: u64, manifest: const gs_backup::Manifest&, options: Options, attachment: Attachment&,
    meter: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> gs_integrity::Result {
    if attachment.db >= 0 { return gs_integrity::Result { status: gs_memory::MISUSE }; }
    let image = gs_pager::UnpublishedImage { file: file, uuid: manifest.backup_uuid, sequence: manifest.source_sequence,
        bytes: manifest.file_bytes, contract: gs_format::Contract { digest: manifest.registry } };
    let opened = gs_pager::attach_unpublished_native(pager,broker,owner,adapter,image,2,2,
        gs_pager::DIRTY_DEFAULT,options.cache_identity,options.key0,options.key1,meter,polling,io);
    attachment.db = opened.index;
    return gs_integrity::Result { status: opened.status, cleanup_status: opened.cleanup_status,
        native_status: opened.recovery.native_status, native_error: opened.recovery.error };
}

fn verify<A,C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, file: u64, manifest: const gs_backup::Manifest&, options: Options, attachment: Attachment&,
    polling: gs_polling::Native&, io: gs_native::IOBudget&, physical_lease: gs_host::Lease, logical_lease: gs_host::Lease,
    cache: gs_catalog::Cache&, physical_scratch: gs_integrity::Scratch&, logical_scratch: gs_integrity_logical::Scratch&,
    defaults: gs_value::Value[:], row: gs_value::Value[:], registers: gs_value::Value[:], terms: gs_key::Term[:], included: gs_value::Value[:],
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, json: gs_json::Budget?,
    external: gs_query_sort::Workspace, comparison: gs_integrity_logical::Comparison&,
    meter: gs_work::Meter&, context: C&) -> gs_integrity::Result {
    if attachment.db >= 0 || !gs_memory::same(owner,physical_lease.owner) || !gs_memory::same(owner,logical_lease.owner) {
        return gs_integrity::Result { status: gs_memory::MISUSE };
    }
    var result = attach(pager,broker,owner,adapter,file,manifest,options,attachment,meter,polling,io);
    if result.status == 0 {
        result = gs_integrity_logical::full(pager,broker,attachment.db,gs_format::Contract { digest: manifest.registry },
            physical_lease,logical_lease,cache,physical_scratch,logical_scratch,defaults,row,registers,terms,included,
            programs,accounting,json,external,comparison,meter,context,Poll);
    }
    let closed = close(pager,broker,attachment);
    if closed != 0 { if result.cleanup_status == 0 { result.cleanup_status = closed; } if result.status == 0 { result.status = closed; } }
    return result;
}
