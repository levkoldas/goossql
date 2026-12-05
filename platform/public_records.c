#include "public_records.h"

/* Stable-record marshalling only. This backend also serves ordinary Goose/JIT
 * users and deliberately does not include any generated compiler header. */
int32_t goose_sql_public_many_count(uint64_t pointer, uint64_t row, void *out)
{
    const struct public_many_input *input = (const void *)(uintptr_t)pointer;
    if (input == NULL || out == NULL || row >= input->count) return GS_MISUSE;
    memcpy(out, &input->sets[row].count, sizeof input->sets[row].count);
    return GS_OK;
}
int32_t goose_sql_public_many_value(uint64_t pointer, uint64_t row, uint64_t column, void *out)
{
    const struct public_many_input *input = (const void *)(uintptr_t)pointer;
    if (input == NULL || out == NULL || row >= input->count || column >= input->sets[row].count) return GS_MISUSE;
    const gs_value *v = &input->sets[row].values[column];
    if (!value_shape(v)) return GS_MISUSE;
    memcpy(out, v, sizeof *v);
    return GS_OK;
}
int32_t goose_sql_public_many_copy(uint64_t pointer, uint64_t row, uint64_t column, uint64_t offset, gs_public_slice output)
{
    const struct public_many_input *input = (const void *)(uintptr_t)pointer;
    if (input == NULL || row >= input->count || column >= input->sets[row].count || output.len < 0) return GS_MISUSE;
    gs_bytes source = input->sets[row].values[column].bytes;
    if (offset > source.size || (uint64_t)output.len > source.size - offset) return GS_MISUSE;
    if (output.len != 0) memcpy(output.data, source.data + offset, (size_t)output.len);
    return GS_OK;
}
int32_t goose_sql_public_manifest_read(uint64_t address, gs_public_slice source_uuid, gs_public_slice backup_uuid,
    gs_public_slice registry, gs_public_slice sha256, void *sequence, void *format, void *page_bytes,
    void *sql, void *catalog, void *key, void *checksum, void *file_bytes, void *restored)
{
    const gs_backup_manifest *p = (const void *)(uintptr_t)address;
    if (!manifest_header_valid(p) || p->restored > 1 || source_uuid.len != 16 || backup_uuid.len != 16 ||
        registry.len != 16 || sha256.len != 32) return GS_MISUSE;
    memcpy(source_uuid.data, p->source_uuid, 16); memcpy(backup_uuid.data, p->backup_uuid, 16);
    memcpy(registry.data, p->registry, 16); memcpy(sha256.data, p->sha256, 32);
    memcpy(sequence, &p->source_sequence, sizeof p->source_sequence);
    memcpy(format, &p->format_revision, sizeof p->format_revision);
    memcpy(page_bytes, &p->page_bytes, sizeof p->page_bytes);
    memcpy(sql, &p->sql_revision, sizeof p->sql_revision);
    memcpy(catalog, &p->catalog_revision, sizeof p->catalog_revision);
    memcpy(key, &p->key_revision, sizeof p->key_revision);
    memcpy(checksum, &p->checksum_revision, sizeof p->checksum_revision);
    memcpy(file_bytes, &p->file_bytes, sizeof p->file_bytes);
    memcpy(restored, &p->restored, sizeof p->restored);
    return GS_OK;
}
int32_t goose_sql_public_progress_write(uint64_t address, int32_t category, uint32_t subcode,
    int32_t state, int32_t effect, int32_t phase, int32_t cleanup, int32_t native,
    uint32_t platform, uint32_t cleanup_platform, uint32_t pending, uint64_t copied, uint64_t total, uint32_t has_manifest)
{
    gs_backup_progress_info *p = (void *)(uintptr_t)address;
    if (!record(p, sizeof *p, 0) || p->reserved32 != 0 || !manifest_header_valid(&p->manifest)) return GS_MISUSE;
    p->category = category; p->subcode = subcode; p->state = state; p->effect = effect;
    p->phase = phase; p->cleanup_status = cleanup; p->native_status = native;
    p->platform_code = platform; p->cleanup_platform_code = cleanup_platform; p->cleanup_pending = pending;
    p->copied_pages = copied; p->total_pages = total; p->has_manifest = has_manifest;
    p->manifest = (gs_backup_manifest){ .struct_size = sizeof p->manifest, .abi_revision = GS_ABI_REVISION };
    return GS_OK;
}
int32_t goose_sql_public_progress_manifest(uint64_t address, gs_public_slice source_uuid, gs_public_slice backup_uuid,
    gs_public_slice registry, gs_public_slice sha256, uint64_t sequence, uint32_t format, uint32_t page_bytes,
    uint32_t sql, uint32_t catalog, uint32_t key, uint32_t checksum, uint64_t file_bytes, uint32_t restored)
{
    gs_backup_progress_info *p = (void *)(uintptr_t)address;
    if (!record(p, sizeof *p, 0) || !manifest_header_valid(&p->manifest) || restored > 1 ||
        source_uuid.len != 16 || backup_uuid.len != 16 || registry.len != 16 || sha256.len != 32) return GS_MISUSE;
    gs_backup_manifest *m = &p->manifest;
    memcpy(m->source_uuid, source_uuid.data, 16); memcpy(m->backup_uuid, backup_uuid.data, 16);
    memcpy(m->registry, registry.data, 16); memcpy(m->sha256, sha256.data, 32);
    m->source_sequence = sequence; m->format_revision = format; m->page_bytes = page_bytes;
    m->sql_revision = sql; m->catalog_revision = catalog; m->key_revision = key;
    m->checksum_revision = checksum; m->file_bytes = file_bytes; m->restored = restored;
    return GS_OK;
}
int32_t goose_sql_public_integrity_write(uint64_t address, int32_t category, int32_t cleanup,
    int32_t native, uint32_t platform, uint32_t finding, uint64_t page, uint64_t object, uint64_t row,
    uint64_t pages_read, uint64_t rows_checked, uint64_t entries, gs_public_slice detail)
{
    gs_integrity_result *p = (void *)(uintptr_t)address;
    if (!record(p, sizeof *p, 0) || p->reserved32 != 0 || detail.len < 0 ||
        (uint64_t)detail.len > sizeof p->detail) return GS_MISUSE;
    p->category = category; p->cleanup_status = cleanup; p->native_status = native; p->platform_code = platform;
    p->finding_code = finding; p->page_id = page; p->object_id = object; p->row_id = row;
    p->pages_read = pages_read; p->rows_checked = rows_checked; p->index_entries = entries;
    p->detail_bytes = (uint64_t)detail.len;
    memset(p->detail, 0, sizeof p->detail);
    if (detail.len != 0) memcpy(p->detail, detail.data, (size_t)detail.len);
    return GS_OK;
}
