import .c_administration_state;
import .error;
namespace gs_c_api_native;

// Only native code dereferences these borrowed public-record addresses. Fixed
// scalar/slice arguments describe every transfer; no Goose layout is exposed.
extern fn manifest_read(address: u64, source_uuid: u8[:], backup_uuid: u8[:], registry: u8[:], sha256: u8[:],
    sequence: u64&, format: u32&, page_bytes: u32&, sql: u32&, catalog: u32&, key: u32&, checksum: u32&,
    file_bytes: u64&, restored: u32&) -> i32 = "goose_sql_public_manifest_read";
extern fn progress_write(address: u64, category: i32, subcode: u32, state: i32, effect: i32, phase: i32,
    cleanup: i32, native: i32, platform: u32, cleanup_platform: u32, pending: u32,
    copied: u64, total: u64, has_manifest: u32) -> i32 = "goose_sql_public_progress_write";
extern fn progress_manifest(address: u64, source_uuid: const u8[:], backup_uuid: const u8[:],
    registry: const u8[:], sha256: const u8[:], sequence: u64, format: u32, page_bytes: u32,
    sql: u32, catalog: u32, key: u32, checksum: u32, file_bytes: u64, restored: u32) -> i32 = "goose_sql_public_progress_manifest";
extern fn integrity_write(address: u64, category: i32, cleanup: i32, native: i32, platform: u32,
    finding: u32, page: u64, object: u64, row: u64, pages_read: u64, rows_checked: u64,
    entries: u64, detail: const u8[:]) -> i32 = "goose_sql_public_integrity_write";

fn read_manifest(address: u64, out: gs_backup::Manifest&) -> i32 {
    var restored: u32 = 0;
    let status = manifest_read(address,out.source_uuid,out.backup_uuid,out.registry,out.sha256,out.source_sequence,
        out.format_revision,out.page_bytes,out.sql_revision,out.catalog_revision,out.key_revision,out.checksum_revision,out.file_bytes,restored);
    if status == 0 { out.restored = restored != 0; } return status;
}
fn write_progress(value: const gs_c_administration_state::Result&, address: u64) -> i32 {
    let b .= value.backup;
    var subcode = b.subcode as u32;
    if value.status == gs_memory::BUSY {
        if b.subcode == gs_backup::BUSY_BACKUP_ACTIVE { subcode = gs_error::BACKUP; }
        else if b.subcode == gs_backup::ALIAS { subcode = gs_error::LOCK; }
    }
    var effect = b.effect; var phase = b.phase; var pending = b.cleanup_pending;
    var native = b.native_status; var error = b.error;
    var cleanup = if value.cleanup_status != 0 { value.cleanup_status } else { b.cleanup_status };
    var cleanup_platform = b.cleanup_error.platform_code;
    if value.recovery.status != 0 || value.recovery.effect != gs_recovery::UNCHANGED {
        effect = value.recovery.effect; phase = gs_backup::CLEANUP;
        pending = pending || value.recovery.cleanup_pending;
        if native == 0 { native = value.recovery.native_status; error = value.recovery.error; }
        if cleanup == 0 { cleanup = value.recovery.secondary_status; }
        if cleanup_platform == 0 { cleanup_platform = value.recovery.secondary_error.platform_code; }
    }
    if native == 0 && value.accounting.native_status != 0 { native = value.accounting.native_status; error = value.accounting.error; }
    if native == 0 && value.polling.native_status != 0 { native = value.polling.native_status; error = value.polling.error; }
    let written = progress_write(address,value.status,subcode,b.state,effect,phase,cleanup,native,error.platform_code,
        cleanup_platform,if pending { 1 } else { 0 },b.copied,b.total,if b.has_manifest { 1 } else { 0 });
    if written != 0 || !b.has_manifest { return written; }
    let m .= b.manifest;
    return progress_manifest(address,m.source_uuid,m.backup_uuid,m.registry,m.sha256,m.source_sequence,
        m.format_revision,m.page_bytes,m.sql_revision,m.catalog_revision,m.key_revision,m.checksum_revision,m.file_bytes,
        if m.restored { 1 } else { 0 });
}
fn write_integrity(value: const gs_c_administration_state::Result&, address: u64) -> i32 {
    let r .= value.integrity; let f .= r.finding;
    if f.detail_bytes < 0 || f.detail_bytes > f.detail.len { return gs_pager::CORRUPT; }
    return integrity_write(address,value.status,if value.cleanup_status != 0 { value.cleanup_status } else { r.cleanup_status },
        r.native_status,r.native_error.platform_code,f.code,f.page_id,f.object_id,f.row_id,r.pages_read,r.rows_checked,r.index_entries,f.detail[..f.detail_bytes]);
}
