#include "goossql.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define HEADER(type) { .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION }
#define SQL(text) (const uint8_t *)(text), (uint64_t)(sizeof(text) - 1)

static int null_job(gs_backup_job job)
{
    return job.runtime_id == 0 && job.object_id == 0;
}

static gs_backup_progress_info progress_record(void)
{
    gs_backup_progress_info result = HEADER(gs_backup_progress_info);
    result.manifest = (gs_backup_manifest)HEADER(gs_backup_manifest);
    return result;
}

static gs_statement prepare(gs_connection connection, const char *sql)
{
    gs_statement statement = {0};
    assert(gs_prepare(connection, (const uint8_t *)sql, (uint64_t)strlen(sql), &statement) == GS_OK);
    assert(statement.runtime_id != 0 && statement.object_id != 0);
    return statement;
}

static void command(gs_connection connection, const char *sql)
{
    gs_statement statement = prepare(connection, sql);
    int32_t status = gs_step(statement);
    if (status != GS_DONE) {
        gs_error_details info = HEADER(gs_error_details);
        assert(gs_error_info(statement, &info) == GS_OK);
        fprintf(stderr, "administration SQL failed (%d, subcode=%u, object=%llu, constraint=%llu, row=%llu): %s\n",
                (int)status, info.subcode, (unsigned long long)info.object_id,
                (unsigned long long)info.constraint_id, (unsigned long long)info.row, sql);
    }
    assert(status == GS_DONE);
    assert(gs_finalize(&statement) == GS_OK);
    assert(statement.runtime_id == 0 && statement.object_id == 0);
}

static void scalar(gs_connection connection, const char *sql, int64_t expected)
{
    gs_statement statement = prepare(connection, sql);
    gs_value value;
    assert(gs_step(statement) == GS_ROW);
    assert(gs_column(statement, 0, &value) == GS_OK);
    assert(value.descriptor.tag == GS_TYPE_BIGINT && value.is_null == 0 && value.integer == expected);
    assert(gs_step(statement) == GS_DONE);
    assert(gs_finalize(&statement) == GS_OK);
    assert(statement.runtime_id == 0 && statement.object_id == 0);
}

static void integrity(gs_connection connection, const gs_administration_options *defaults,
                      uint32_t mode, uint64_t minimum_rows, uint64_t minimum_entries)
{
    gs_administration_options options = *defaults;
    options.integrity = mode;
    gs_integrity_result result = HEADER(gs_integrity_result);
    gs_backup_job cleanup = {0};
    assert(gs_integrity_check(connection, &options, &result, &cleanup) == GS_OK);
    assert(null_job(cleanup));
    assert(result.category == GS_OK && result.cleanup_status == GS_OK);
    assert(result.finding_code == 0 && result.detail_bytes == 0 && result.pages_read >= 3);
    if (mode == GS_INTEGRITY_QUICK) {
        assert(result.rows_checked == 0 && result.index_entries == 0);
    } else {
        assert(result.rows_checked >= minimum_rows && result.index_entries >= minimum_entries);
    }
}

static void invalid_job(gs_backup_job job)
{
    gs_backup_progress_info progress = progress_record();
    assert(gs_backup_step(job, 1) == GS_MISUSE);
    assert(gs_backup_step(job, 0) == GS_MISUSE);
    assert(gs_backup_progress(job, &progress) == GS_MISUSE);
    gs_backup_job copy = job;
    assert(gs_backup_finish(&copy) == GS_MISUSE);
    copy = job;
    assert(gs_backup_cancel(&copy) == GS_MISUSE);
    copy = job;
    assert(gs_retry_job_cleanup(&copy) == GS_MISUSE);
}

static void abi_mismatch(void)
{
    gs_error_details error = HEADER(gs_error_details);
    assert(gs_runtime_error_info(&error) == GS_OK);
    assert(error.category == GS_MISUSE && error.subcode == GS_SUBCODE_ABI_MISMATCH);
}

static void invalid_records(gs_connection connection, const gs_administration_options *defaults)
{
    gs_administration_options bad[7];
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; ++i) bad[i] = *defaults;
    bad[0].struct_size -= 1;
    bad[1].abi_revision += 1;
    bad[2].flags = 1;
    bad[3].reserved[0] = 1;
    bad[4].reserved32 = 1;
    bad[5].execution.struct_size -= 1;
    bad[6].execution.reserved[1] = 1;
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; ++i) {
        gs_integrity_result result = HEADER(gs_integrity_result);
        gs_backup_job cleanup = {0};
        assert(gs_integrity_check(connection, &bad[i], &result, &cleanup) == GS_MISUSE);
        abi_mismatch();
        assert(null_job(cleanup));
        /* Exact option validation precedes even an unaddressable path length. */
        assert(gs_backup_begin(connection, NULL, UINT64_MAX, &bad[i], &cleanup) == GS_MISUSE);
        abi_mismatch();
        assert(null_job(cleanup));
    }
    gs_integrity_result result = HEADER(gs_integrity_result);
    result.reserved32 = 1;
    gs_backup_job cleanup = {0};
    assert(gs_integrity_check(connection, defaults, &result, &cleanup) == GS_MISUSE);
    abi_mismatch();
    assert(null_job(cleanup));
    gs_backup_progress_info progress = progress_record();
    progress.abi_revision += 1;
    assert(gs_backup_progress((gs_backup_job){0}, &progress) == GS_MISUSE);
    abi_mismatch();
    gs_backup_manifest manifest = HEADER(gs_backup_manifest);
    manifest.reserved32 = 1;
    assert(gs_restore_begin(connection, SQL("unused.gs"), &manifest, defaults, &cleanup) == GS_MISUSE);
    abi_mismatch();
    assert(null_job(cleanup));
}

static void invalid_arguments(gs_connection connection, const gs_administration_options *options,
                              const gs_open_options *native_options)
{
    gs_integrity_result result = HEADER(gs_integrity_result);
    gs_backup_progress_info progress = progress_record();
    gs_backup_job job = {0};
    gs_connection created = {0};
    assert(gs_administration_options_default(NULL) == GS_MISUSE);
    assert(gs_integrity_check(connection, NULL, &result, &job) == GS_MISUSE);
    assert(gs_integrity_check(connection, options, NULL, &job) == GS_MISUSE);
    assert(gs_integrity_check(connection, options, &result, NULL) == GS_MISUSE);
    assert(gs_backup_begin(connection, SQL("unused.gs"), NULL, &job) == GS_MISUSE);
    assert(gs_backup_begin(connection, SQL("unused.gs"), options, NULL) == GS_MISUSE);
    assert(gs_backup_begin(connection, NULL, 0, options, &job) == GS_MISUSE);
    assert(gs_backup_begin(connection, NULL, 1, options, &job) == GS_MISUSE);
    assert(gs_backup_begin(connection, (const uint8_t *)"x", UINT64_MAX, options, &job) == GS_MISUSE);
    assert(gs_restore_begin(connection, (const uint8_t *)"x", UINT64_MAX, NULL, options, &job) == GS_MISUSE);
    assert(gs_backup(connection, (const uint8_t *)"x", UINT64_MAX, options, &progress, &job) == GS_MISUSE);
    assert(gs_restore(connection, (const uint8_t *)"x", UINT64_MAX, NULL, options, &progress, &job) == GS_MISUSE);
    assert(gs_compact_to(connection, (const uint8_t *)"x", UINT64_MAX, options, &progress, &job) == GS_MISUSE);
    assert(gs_backup(connection, SQL("unused.gs"), options, NULL, &job) == GS_MISUSE);
    assert(gs_backup(connection, SQL("unused.gs"), options, &progress, NULL) == GS_MISUSE);
    assert(gs_restore(connection, SQL("unused.gs"), NULL, options, NULL, &job) == GS_MISUSE);
    assert(gs_restore(connection, SQL("unused.gs"), NULL, options, &progress, NULL) == GS_MISUSE);
    assert(gs_compact_to(connection, SQL("unused.gs"), options, NULL, &job) == GS_MISUSE);
    assert(gs_compact_to(connection, SQL("unused.gs"), options, &progress, NULL) == GS_MISUSE);
    assert(gs_backup_progress(job, NULL) == GS_MISUSE);
    assert(gs_backup_finish(NULL) == GS_MISUSE);
    assert(gs_backup_cancel(NULL) == GS_MISUSE);
    assert(gs_retry_job_cleanup(NULL) == GS_MISUSE);
    assert(gs_retry_cleanup(connection, NULL) == GS_MISUSE);
    assert(gs_retry_cleanup(connection, &options->execution) == GS_MISUSE);
    assert(gs_create(NULL, 0, native_options, &created) == GS_MISUSE);
    assert(gs_create(NULL, 1, native_options, &created) == GS_MISUSE);
    assert(gs_create((const uint8_t *)"x", UINT64_MAX, native_options, &created) == GS_MISUSE);
    assert(gs_create(SQL("unused.gs"), native_options, NULL) == GS_MISUSE);
    assert(null_job(job));
    assert(created.runtime_id == 0 && created.object_id == 0);
    invalid_job((gs_backup_job){0});
    invalid_job((gs_backup_job){UINT64_MAX, UINT64_MAX});
}

static void memory_database(const gs_open_options *native_options, const gs_administration_options *options)
{
    gs_open_options memory_options = *native_options;
    memory_options.flags = GS_OPEN_MEMORY;
    gs_connection connection = {0};
    assert(gs_open(NULL, 0, &memory_options, &connection) == GS_OK);
    command(connection, "CREATE TABLE items (id BIGINT PRIMARY KEY, text_value TEXT)");
    command(connection, "INSERT INTO items VALUES (1, 'one'), (2, 'two'), (3, NULL)");
    command(connection, "CREATE INDEX items_text ON items(text_value)");
    scalar(connection, "SELECT COUNT(*) FROM items", 3);
    integrity(connection, options, GS_INTEGRITY_QUICK, 0, 0);
    integrity(connection, options, GS_INTEGRITY_FULL, 3, 3);
    invalid_records(connection, options);
    invalid_arguments(connection, options, native_options);
    invalid_job((gs_backup_job){connection.runtime_id, connection.object_id});
    gs_statement statement = prepare(connection, "SELECT 42");
    invalid_job((gs_backup_job){statement.runtime_id, statement.object_id});
    gs_backup_job stale_statement = {statement.runtime_id, statement.object_id};
    gs_integrity_result result = HEADER(gs_integrity_result);
    gs_backup_job cleanup = {0};
    gs_connection wrong_kind = {statement.runtime_id, statement.object_id};
    assert(gs_integrity_check(wrong_kind, options, &result, &cleanup) == GS_MISUSE);
    assert(null_job(cleanup));
    assert(gs_close(&connection) == GS_BUSY);
    assert(gs_finalize(&statement) == GS_OK);
    invalid_job(stale_statement);
    /* A live result cursor forbids an administrative source pin. */
    statement = prepare(connection, "SELECT id FROM items ORDER BY id");
    assert(gs_step(statement) == GS_ROW);
    result = (gs_integrity_result)HEADER(gs_integrity_result);
    assert(gs_integrity_check(connection, options, &result, &cleanup) == GS_BUSY);
    assert(null_job(cleanup));
    assert(gs_finalize(&statement) == GS_OK);
    integrity(connection, options, GS_INTEGRITY_FULL, 3, 3);
    scalar(connection, "SELECT COUNT(*) FROM items", 3);
    assert(gs_shutdown() == GS_BUSY);
    gs_backup_job stale_connection = {connection.runtime_id, connection.object_id};
    assert(gs_close(&connection) == GS_OK);
    assert(connection.runtime_id == 0 && connection.object_id == 0);
    /* Qualification zero cannot issue a real backup token; retired public
     * directory tokens must still be rejected in every backup-job position. */
    invalid_job(stale_connection);
}

static void unsupported_progress(const gs_backup_progress_info *progress, gs_backup_job cleanup)
{
    assert(null_job(cleanup));
    assert(progress->category == GS_UNSUPPORTED && progress->effect == GS_EFFECT_UNCHANGED);
    assert(progress->has_manifest == 0 && progress->cleanup_pending == 0);
}

static void native_database(const char *source_path, const char *destination_path,
                            const gs_open_options *defaults, const gs_administration_options *options)
{
    gs_open_options readonly = *defaults;
    readonly.flags = GS_OPEN_READ_ONLY;
    gs_connection source = {0};
    const uint8_t *destination = (const uint8_t *)destination_path;
    uint64_t length = (uint64_t)strlen(destination_path);
    assert(gs_open((const uint8_t *)source_path, (uint64_t)strlen(source_path), &readonly, &source) == GS_OK);
    scalar(source, "SELECT 42 AS answer", 42);
    integrity(source, options, GS_INTEGRITY_QUICK, 0, 0);
    integrity(source, options, GS_INTEGRITY_FULL, 0, 0);
    gs_backup_job job = {0};
    assert(gs_backup_begin(source, destination, length, options, &job) == GS_UNSUPPORTED);
    assert(null_job(job));
    gs_error_details error = HEADER(gs_error_details);
    assert(gs_connection_error_info(source, &error) == GS_OK);
    assert(error.category == GS_UNSUPPORTED && error.effect == GS_EFFECT_UNCHANGED);
    assert(gs_restore_begin(source, destination, length, NULL, options, &job) == GS_UNSUPPORTED);
    assert(null_job(job));
    gs_backup_progress_info progress = progress_record();
    assert(gs_backup(source, destination, length, options, &progress, &job) == GS_UNSUPPORTED);
    unsupported_progress(&progress, job);
    progress = progress_record();
    assert(gs_restore(source, destination, length, NULL, options, &progress, &job) == GS_UNSUPPORTED);
    unsupported_progress(&progress, job);
    progress = progress_record();
    assert(gs_compact_to(source, destination, length, options, &progress, &job) == GS_UNSUPPORTED);
    unsupported_progress(&progress, job);
    gs_connection created = {0};
    assert(gs_create(destination, length, defaults, &created) == GS_UNSUPPORTED);
    /* A failed create may return its allocated cleanup owner. Consume it rather
     * than treating failure as evidence that no public resource was retained. */
    if (created.runtime_id != 0 || created.object_id != 0) {
        assert(created.runtime_id != 0 && created.object_id != 0);
        assert(gs_close(&created) == GS_OK);
        assert(created.runtime_id == 0 && created.object_id == 0);
    }
    scalar(source, "SELECT 42", 42);
    integrity(source, options, GS_INTEGRITY_FULL, 0, 0);
    assert(gs_close(&source) == GS_OK);
    assert(source.runtime_id == 0 && source.object_id == 0);
}

int main(int argc, char **argv)
{
    if (argc != 1 && argc != 3) {
        fprintf(stderr, "usage: %s [current-source-image closed-destination-path]\n", argv[0]);
        return 2;
    }
    uint32_t abi = 0, format = 0;
    assert(gs_version_info(&abi, &format) == GS_OK && abi == GS_ABI_REVISION && format == 1);
    gs_runtime_options runtime = HEADER(gs_runtime_options);
    assert(gs_runtime_options_default(&runtime) == GS_OK);
    assert(gs_init(&runtime) == GS_OK);
    gs_capability_info capabilities = HEADER(gs_capability_info);
    assert(gs_capabilities(&capabilities) == GS_OK && capabilities.qualified_durable == 0);
    gs_open_options open_options = HEADER(gs_open_options);
    assert(gs_open_options_default(&open_options) == GS_OK);
    gs_administration_options options = HEADER(gs_administration_options);
    assert(gs_administration_options_default(&options) == GS_OK);
    assert(options.integrity == GS_INTEGRITY_FULL && options.pages_per_step == 128);
    assert(options.sort_bytes == 262144 && options.bitmap_bytes == 262144 && options.byte_limit == INT64_MAX);
    assert(options.execution.work_units == 100000000 && options.execution.poll_interval == 1024);
    memory_database(&open_options, &options);
    if (argc == 3) native_database(argv[1], argv[2], &open_options, &options);
    assert(gs_shutdown() == GS_OK);
    puts("independent stable C administration consumer passed");
    return 0;
}
