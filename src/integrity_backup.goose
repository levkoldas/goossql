import .backup;
import .integrity_logical;
namespace gs_integrity_backup;

struct Options {
    cache_identity: u64, key0: u64, key1: u64,
    clean_frames: i64 = 2, pin_capacity: i64 = 2, dirty_limit: u64 = gs_pager::DIRTY_DEFAULT
}
// Numeric cleanup receipt, not an fd owner. The backup job retains the immutable
// unpublished fd and source pin until this attachment is successfully closed.
struct Attachment { db: i64 = -1 }
fn close(pager: gs_pager::Store&, broker: gs_memory::Broker&, attachment: Attachment&) -> i32 {
    if attachment.db < 0 { return 0; }
    let status = gs_pager::close(pager,broker,attachment.db);
    if status == 0 { attachment.db = -1; } return status;
}
// Production implementation behind Verify(adapter,file,manifest,work,context).
// A runtime wrapper supplies its separately rooted pools and admitted scratch as
// direct arguments; in particular, it must not hide Broker& in an opaque view.
// No recovery, journal probing, fd close, unlink, publication or source writes.
// Adapter and IO polling/budgets must describe the same native operation. Retain
// Attachment and both scratch leases on cleanup failure and retry close().
fn verify<A,C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, file: u64, manifest: const gs_backup::Manifest&, options: Options, attachment: Attachment&,
    polling: gs_polling::Native&, io: gs_native::IOBudget&, physical_lease: gs_host::Lease, logical_lease: gs_host::Lease,
    cache: gs_catalog::Cache&, physical_scratch: gs_integrity::Scratch&, logical_scratch: gs_integrity_logical::Scratch&,
    defaults: gs_value::Value[:], row: gs_value::Value[:], registers: gs_value::Value[:], terms: gs_key::Term[:], included: gs_value::Value[:],
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, json: gs_json::JsonWorkspace&,
    external: gs_integrity_ownership::External, comparison: gs_integrity_logical::Comparison&,
    meter: gs_work::Meter&, context: C&) -> gs_integrity::Result {
    var result = gs_integrity::Result {};
    if attachment.db >= 0 || !gs_memory::same(owner,physical_lease.owner) || !gs_memory::same(owner,logical_lease.owner) {
        result.status = gs_memory::MISUSE; return result;
    }
    let image = gs_pager::UnpublishedImage { file: file, uuid: manifest.backup_uuid, sequence: manifest.source_sequence,
        bytes: manifest.file_bytes, contract: gs_format::Contract { digest: manifest.registry } };
    let attached = gs_pager::attach_unpublished_native(pager,broker,owner,adapter,image,options.clean_frames,options.pin_capacity,
        options.dirty_limit,options.cache_identity,options.key0,options.key1,meter,polling,io);
    if attached.index >= 0 && gs_pager::valid(pager,attached.index) { attachment.db = attached.index; }
    if attached.status == 0 {
        attachment.db = attached.index;
        result = gs_integrity_logical::full(pager,broker,attachment.db,image.contract,physical_lease,logical_lease,cache,physical_scratch,
            logical_scratch,defaults,row,registers,terms,included,programs,accounting,json,external,comparison,meter,context,Poll);
    } else {
        result.status = attached.status; result.cleanup_status = attached.cleanup_status;
        result.native_status = attached.recovery.native_status; result.native_error = attached.recovery.error;
    }
    let closed = close(pager,broker,attachment);
    if closed != 0 { if result.cleanup_status == 0 { result.cleanup_status = closed; } if result.status == 0 { result.status = closed; } }
    return result;
}
