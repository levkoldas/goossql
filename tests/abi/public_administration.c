#include "goossql.h"
#include <assert.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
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

static void retry_rolled_back_catalog(const gs_open_options *defaults)
{
    gs_open_options open = *defaults;
    open.flags = GS_OPEN_MEMORY;
    for (unsigned explicit_tx = 0; explicit_tx <= 1; ++explicit_tx) {
        gs_connection connection = {0};
        assert(gs_open(NULL, 0, &open, &connection) == GS_OK);
        command(connection, "CREATE TABLE retry_target(id BIGINT PRIMARY KEY)");
        if (explicit_tx) command(connection, "BEGIN");
        command(connection, "INSERT INTO retry_target VALUES(1)");

        gs_execution_options limited = open.execution;
        limited.work_units = 65536;
        gs_statement s = {0};
        assert(gs_prepare_with_options(connection, SQL("INSERT INTO retry_target VALUES(2) RETURNING id"),
                                       &limited, &s) == GS_OK);
        assert(gs_step(s) == GS_LIMIT);
        gs_error_details error = HEADER(gs_error_details);
        assert(gs_error_info(s, &error) == GS_OK && error.category == GS_LIMIT && error.subcode == GS_SUBCODE_LIMIT_WORK &&
               error.phase == GS_PHASE_EXECUTE && error.rollback_status == GS_OK && error.restore_status == GS_LIMIT &&
               error.effect == (explicit_tx ? GS_EFFECT_STATEMENT_ROLLED_BACK : GS_EFFECT_TRANSACTION_ROLLED_BACK));
        gs_statement_counters_info counters = HEADER(gs_statement_counters_info);
        assert(gs_statement_counters(s, &counters) == GS_OK && counters.rows_emitted == 0 &&
               counters.work_units > 0 && counters.work_units <= limited.work_units);
        assert(gs_finalize(&s) == GS_OK);
        uint32_t state;
        assert(gs_transaction_state(connection, &state) == GS_OK && state == GS_STATE_CLEANUP_PENDING);
        assert(gs_prepare(connection, SQL("SELECT id FROM retry_target"), &s) == GS_BUSY && s.object_id == 0);

        limited.work_units = 1;
        assert(gs_retry_cleanup(connection, &limited) == GS_LIMIT);
        assert(gs_connection_error_info(connection, &error) == GS_OK && error.category == GS_LIMIT &&
               error.subcode == GS_SUBCODE_LIMIT_WORK && error.phase == GS_PHASE_CLEANUP && error.restore_status == GS_LIMIT);
        assert(gs_transaction_state(connection, &state) == GS_OK && state == GS_STATE_CLEANUP_PENDING);
        assert(gs_retry_cleanup(connection, &open.execution) == GS_OK);
        assert(gs_transaction_state(connection, &state) == GS_OK &&
               state == (explicit_tx ? GS_STATE_TRANSACTION : GS_STATE_AUTOCOMMIT));
        scalar(connection, "SELECT id FROM retry_target", 1);
        if (explicit_tx) command(connection, "COMMIT");
        assert(gs_transaction_state(connection, &state) == GS_OK && state == GS_STATE_AUTOCOMMIT);
        scalar(connection, "SELECT id FROM retry_target", 1);
        assert(gs_close(&connection) == GS_OK);
    }
}

static void generated_assignments(gs_connection connection)
{
    command(connection, "CREATE TABLE generated_test(id BIGINT PRIMARY KEY,a BIGINT DEFAULT 2,"
                        "g BIGINT GENERATED ALWAYS AS (a+1) STORED,v BIGINT GENERATED ALWAYS AS (g*2) VIRTUAL)");
    command(connection, "CREATE INDEX generated_idx ON generated_test(g) INCLUDE(v)");
    command(connection, "INSERT INTO generated_test(id,a,g,v) VALUES(1,5,DEFAULT,DEFAULT),(2,DEFAULT,DEFAULT,DEFAULT)");
    scalar(connection, "SELECT SUM(v) FROM generated_test WHERE g>=3", 18);
    command(connection, "UPDATE generated_test SET a=10,g=DEFAULT,v=DEFAULT WHERE id=1");
    scalar(connection, "SELECT SUM(v) FROM generated_test WHERE g>=3", 28);
    command(connection, "INSERT INTO generated_test(id,a) VALUES(1,3) ON CONFLICT(id) "
                        "DO UPDATE SET a=excluded.a,g=DEFAULT,v=DEFAULT");
    scalar(connection, "SELECT v FROM generated_test WHERE g=4", 8);
    command(connection, "UPDATE generated_test SET v=DEFAULT WHERE id=2");
    scalar(connection, "SELECT v FROM generated_test WHERE g=3", 6);
    const char *const forbidden[] = {
        "INSERT INTO generated_test(id,g) VALUES(3,DEFAULT),(4,99)",
        "INSERT INTO generated_test(id,v) SELECT 3,9",
        "UPDATE generated_test SET a=99,g=CAST(NULL AS BIGINT)",
        "INSERT INTO generated_test(id,a) VALUES(1,9) ON CONFLICT(id) DO UPDATE SET v=2",
    };
    for (size_t i = 0; i < sizeof forbidden / sizeof *forbidden; ++i) {
        gs_statement s = {0};
        assert(gs_prepare(connection, (const uint8_t *)forbidden[i], strlen(forbidden[i]), &s) == GS_CONSTRAINT);
        assert(s.object_id == 0 && s.runtime_id == 0);
        gs_error_details error = HEADER(gs_error_details);
        assert(gs_connection_error_info(connection, &error) == GS_OK);
        assert(error.category == GS_CONSTRAINT && error.subcode == GS_SUBCODE_CONSTRAINT_GENERATED_COLUMN &&
               error.phase == GS_PHASE_PREPARE && error.effect == GS_EFFECT_UNCHANGED && error.object_id != 0);
    }
    scalar(connection, "SELECT COUNT(*) FROM generated_test", 2);
    scalar(connection, "SELECT SUM(v) FROM generated_test WHERE g>=3", 14);
    command(connection, "DROP TABLE generated_test");
}

static void generated_reuse(const gs_open_options *memory_options)
{
    uint8_t document[16384];
    const size_t lengths[] = {2048, sizeof document};
    const char prefix[] = "{\"probe\":null,\"padding\":\"";
    gs_value input[] = {
        { .descriptor = { .tag = GS_TYPE_BOOLEAN } },
        { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY } }
    };

    uint64_t extra[2];
    for (size_t sample = 0; sample < sizeof lengths / sizeof *lengths; ++sample) {
        const size_t bytes = lengths[sample];
        memcpy(document, prefix, sizeof prefix - 1);
        memset(document + sizeof prefix - 1, 'x', bytes - (sizeof prefix - 1) - 2);
        memcpy(document + bytes - 2, "\"}", 2);
        input[1].bytes = (gs_bytes){document, bytes};
        uint64_t work[2];
        for (int active = 0; active < 2; ++active) {
            /* Both branches must begin with identical pager/cache history. */
            gs_connection connection = {0};
            assert(gs_open(NULL, 0, memory_options, &connection) == GS_OK);
            command(connection, "CREATE TABLE reuse_test(parse_doc BOOLEAN,doc TEXT,"
                                "seen BOOLEAN GENERATED ALWAYS AS(CASE WHEN parse_doc THEN JSON_EXISTS(doc,'/probe')"
                                " ELSE TRUE END) VIRTUAL,"
                                "k BIGINT GENERATED ALWAYS AS(CASE WHEN seen THEN 11 ELSE 22 END) STORED,"
                                "CHECK(seen),CHECK(k=11))");
            command(connection, "CREATE INDEX reuse_idx ON reuse_test(k) INCLUDE(seen) WHERE seen");
            command(connection, "BEGIN");
            gs_statement statement = prepare(connection, "INSERT INTO reuse_test(parse_doc,doc)"
                " VALUES(CAST(? AS BOOLEAN),CAST(? AS TEXT)) RETURNING seen,k");
            input[0].integer = active;
            assert(gs_bind(statement, 1, &input[0]) == GS_OK && gs_bind(statement, 2, &input[1]) == GS_OK);
            gs_value column;
            assert(gs_step(statement) == GS_ROW && gs_column(statement, 0, &column) == GS_OK);
            assert(column.descriptor.tag == GS_TYPE_BOOLEAN && column.is_null == 0 && column.integer == 1);
            assert(gs_column(statement, 1, &column) == GS_OK);
            assert(column.descriptor.tag == GS_TYPE_BIGINT && column.is_null == 0 && column.integer == 11);
            assert(gs_step(statement) == GS_DONE);
            gs_statement_counters_info counters = HEADER(gs_statement_counters_info);
            assert(gs_statement_counters(statement, &counters) == GS_OK);
            work[active] = counters.work_units;
            assert(gs_finalize(&statement) == GS_OK);
            scalar(connection, "SELECT COUNT(*) FROM reuse_test WHERE seen AND k=11", 1);
            command(connection, "ROLLBACK");
            scalar(connection, "SELECT COUNT(*) FROM reuse_test", 0);
            assert(gs_close(&connection) == GS_OK);
        }
        assert(work[1] > work[0]);
        extra[sample] = work[1] - work[0];
    }
    /* The extra ASCII bytes cost one unit each in JSON parsing. Differencing
     * by branch and by length removes common work. Compare the slope, not an
     * exact statement counter: the meter also includes page and VM work.
     * A ±25% band leaves a wide margin from zero or two full scans. */
    const uint64_t added = lengths[1] - lengths[0];
    assert(extra[1] > extra[0]);
    const uint64_t slope = extra[1] - extra[0];
    printf("generated reuse: %" PRIu64 " extra work for %" PRIu64 " added bytes with CHECK, index and RETURNING\n", slope, added);
    assert(slope >= added * 3 / 4 && slope <= added * 5 / 4);
}

static void index_limit(gs_connection connection, const char *sql, uint32_t subcode)
{
    gs_statement statement = prepare(connection, sql);
    assert(gs_step(statement) == GS_LIMIT);
    gs_error_details info = HEADER(gs_error_details);
    assert(gs_error_info(statement, &info) == GS_OK && info.category == GS_LIMIT &&
           info.subcode == subcode && info.object_id != 0);
    assert(gs_finalize(&statement) == GS_OK);
}

static void index_capacity(gs_connection connection)
{
    command(connection, "CREATE TABLE limit_keys(k TEXT PRIMARY KEY)");
    char text[1960], sql[2272];
    memset(text, 'x', sizeof text);
    text[1021] = 0; /* type byte + 1021 ASCII bytes + terminator = 1024 */
    int bytes = snprintf(sql, sizeof sql, "INSERT INTO limit_keys VALUES('%s')", text);
    assert(bytes > 0 && (size_t)bytes < sizeof sql); command(connection, sql);
    text[1021] = 'x'; text[1022] = 0;
    bytes = snprintf(sql, sizeof sql, "INSERT INTO limit_keys VALUES('would-pass'),('%s')", text);
    assert(bytes > 0 && (size_t)bytes < sizeof sql); index_limit(connection, sql, GS_SUBCODE_LIMIT_INDEX_KEY);
    bytes = snprintf(sql, sizeof sql, "INSERT INTO limit_keys VALUES('%s') ON CONFLICT(k) DO NOTHING", text);
    assert(bytes > 0 && (size_t)bytes < sizeof sql); index_limit(connection, sql, GS_SUBCODE_LIMIT_INDEX_KEY);
    scalar(connection, "SELECT COUNT(*) FROM limit_keys", 1);
    command(connection, "CREATE TABLE limit_cells(k BIGINT,payload TEXT)");
    text[1022] = 'x'; text[1959] = 0; /* 16 envelope + 9 key + 17 row framing + 1959 payload */
    bytes = snprintf(sql, sizeof sql, "INSERT INTO limit_cells VALUES(1,'%s')", text);
    assert(bytes > 0 && (size_t)bytes < sizeof sql); command(connection, sql);
    index_limit(connection, "CREATE INDEX rejected_cell ON limit_cells(k) INCLUDE(payload)", GS_SUBCODE_LIMIT_INDEX_CELL);
    command(connection, "CREATE INDEX rejected_cell ON limit_cells(k)");
    scalar(connection, "SELECT OCTET_LENGTH(payload) FROM limit_cells WHERE k=1", 1959);
    command(connection, "DROP TABLE limit_cells");
    command(connection, "DROP TABLE limit_keys");
}

static void small_membership(const gs_open_options *defaults)
{
    gs_open_options options = *defaults;
    options.flags = GS_OPEN_MEMORY;
    options.limits.query_bytes = UINT64_C(2) << 20;
    options.execution.execution_bytes = UINT64_C(128) << 20;
    gs_connection connection = {0};
    assert(gs_open(NULL, 0, &options, &connection) == GS_OK);
    command(connection, "CREATE TABLE membership(a BIGINT,b BIGINT)");
    command(connection, "CREATE INDEX member_a ON membership(a)");
    command(connection, "CREATE INDEX member_b ON membership(b)");
    command(connection, "INSERT INTO membership WITH RECURSIVE ids(i) AS "
                        "(SELECT 1 UNION ALL SELECT i+1 FROM ids WHERE i<40) SELECT i,i%2 FROM ids");
    gs_statement s = prepare(connection, "SELECT COUNT(*),SUM(a) FROM membership WHERE a<=30 OR b=1");
    for (unsigned run = 0; run < 2; ++run) {
        gs_value count, sum;
        assert(gs_step(s) == GS_ROW);
        assert(gs_column(s, 0, &count) == GS_OK && !count.is_null && count.integer == 35);
        assert(gs_column(s, 1, &sum) == GS_OK && !sum.is_null && sum.integer == 640);
        assert(gs_step(s) == GS_DONE);
        gs_statement_counters_info counters = HEADER(gs_statement_counters_info);
        assert(gs_statement_counters(s, &counters) == GS_OK && counters.index_probes == 2 && counters.rows_scanned == 85);
        assert(gs_reset(s) == GS_OK);
    }
    assert(gs_finalize(&s) == GS_OK);
    s = prepare(connection, "SELECT a FROM membership WHERE a<=30 OR b=1 ORDER BY a DESC");
    for (int64_t expected = 39; expected >= 1; --expected) {
        if (expected > 30 && expected % 2 == 0) continue;
        gs_value value;
        assert(gs_step(s) == GS_ROW);
        assert(gs_column(s, 0, &value) == GS_OK && !value.is_null && value.integer == expected);
    }
    assert(gs_step(s) == GS_DONE);
    gs_statement_counters_info ordered = HEADER(gs_statement_counters_info);
    assert(gs_statement_counters(s, &ordered) == GS_OK && ordered.sort_runs == 1 && ordered.spill_bytes_written == 0);
    assert(gs_finalize(&s) == GS_OK);
    s = prepare(connection, "SELECT a FROM membership WHERE a<0 OR b=9 ORDER BY a");
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);
    assert(gs_close(&connection) == GS_OK);
}

static void oversize_query_memory(const gs_open_options *defaults)
{
    gs_open_options options = *defaults;
    options.flags = GS_OPEN_MEMORY;
    options.limits.query_bytes = UINT64_C(2) << 20;
    gs_connection connection = {0};
    assert(gs_open(NULL, 0, &options, &connection) == GS_OK);
    const size_t payload_bytes = (size_t)options.limits.query_bytes;
    uint8_t *payload = malloc(payload_bytes);
    assert(payload != NULL);
    memset(payload, 0xa7, payload_bytes);
    const uint8_t small[] = {0x00, 0xff, 0x01};
    gs_value blob = { .descriptor = { .tag = GS_TYPE_BLOB }, .bytes = {small, sizeof small} };
    gs_value large = { .descriptor = { .tag = GS_TYPE_BLOB }, .bytes = {payload, payload_bytes} };
    uint64_t initial_requirement = 0;
    for (unsigned grow = 0; grow < 2; ++grow) {
        gs_statement s = prepare(connection, grow ?
            "SELECT CAST(:head AS BLOB),CAST(:body AS BLOB)" : "SELECT CAST(:body AS BLOB)");
        if (grow)
            assert(gs_bind_name(s, SQL("head"), &blob) == GS_OK);
        assert(gs_bind_name(s, SQL("body"), &large) == GS_OK);
        assert(gs_step(s) == GS_LIMIT);
        gs_error_details failure = HEADER(gs_error_details);
        assert(gs_error_info(s, &failure) == GS_OK && failure.category == GS_LIMIT &&
               failure.subcode == GS_SUBCODE_LIMIT_QUERY_MEMORY && failure.phase == GS_PHASE_EXECUTE &&
               failure.effect == GS_EFFECT_UNCHANGED && failure.cleanup_status == GS_OK);
        assert(failure.required_bytes > payload_bytes && failure.required_bytes > failure.available_bytes);
        if (grow)
            assert(failure.required_bytes > initial_requirement);
        else
            initial_requirement = failure.required_bytes;
        enum { query = 2 }; /* gs_memory_stats domain order */
        gs_memory_statistics memory = HEADER(gs_memory_statistics);
        assert(gs_memory_stats(connection, &memory) == GS_OK &&
               memory.pending_bytes[query] == 0 && memory.grants[query] == 0 &&
               memory.retained_bytes[query] + failure.available_bytes == options.limits.query_bytes);
        gs_value result = {0};
        assert(gs_column(s, 0, &result) == GS_MISUSE);
        assert(gs_reset(s) == GS_OK);
        assert(gs_bind_name(s, SQL("unknown"), &blob) == GS_NAME);
        gs_error_details bind_error = HEADER(gs_error_details);
        assert(gs_error_info(s, &bind_error) == GS_OK && bind_error.category == GS_NAME && bind_error.phase == GS_PHASE_BIND);
        assert(gs_bind_name(s, SQL("body"), &blob) == GS_OK);
        assert(gs_step(s) == GS_ROW);
        for (unsigned column = 0; column <= grow; ++column) {
            assert(gs_column(s, column, &result) == GS_OK && result.descriptor.tag == GS_TYPE_BLOB &&
                   !result.is_null && result.bytes.size == sizeof small && !memcmp(result.bytes.data, small, sizeof small));
        }
        assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);
    }
    free(payload);
    assert(gs_close(&connection) == GS_OK);
}

static void overflow_query_memory(const gs_open_options *defaults)
{
    gs_open_options options = *defaults;
    options.flags = GS_OPEN_MEMORY;
    gs_connection connection = {0};
    assert(gs_open(NULL, 0, &options, &connection) == GS_OK);
    command(connection, "CREATE TABLE overflow_receipt(n BIGINT,b BLOB)");
    command(connection, "INSERT INTO overflow_receipt VALUES(1,X'00')");
    enum { payload_bytes = 131073, query = 2 };
    uint8_t *payload = malloc(payload_bytes);
    assert(payload != NULL);
    memset(payload, 0xc3, payload_bytes);
    gs_value blob = { .descriptor = { .tag = GS_TYPE_BLOB }, .bytes = {payload, payload_bytes} };
    gs_execution_options setup = HEADER(gs_execution_options);
    assert(gs_execution_options_default(&setup) == GS_OK);
    /* Only the fixture INSERT needs a larger scalar materialization arena.
     * Leave SELECT defaults intact and constrain its broker after row one. */
    setup.expression_bytes = 262144;
    gs_statement insert = {0};
    assert(gs_prepare_with_options(connection, SQL("INSERT INTO overflow_receipt VALUES(2,?)"), &setup, &insert) == GS_OK);
    assert(gs_bind(insert, 1, &blob) == GS_OK);
    assert(gs_step(insert) == GS_DONE);
    assert(gs_finalize(&insert) == GS_OK);
    gs_limits original = HEADER(gs_limits);
    assert(gs_get_limits(connection, &original) == GS_OK);
    const char *sql[] = {
        "SELECT n,CASE WHEN n=2 THEN b ELSE X'00' END FROM overflow_receipt",
        "SELECT n,CASE WHEN n=2 THEN b ELSE X'00' END FROM overflow_receipt LIMIT 2"
    };
    for (size_t arm = 0; arm < sizeof sql / sizeof *sql; ++arm) {
        gs_statement s = prepare(connection, sql[arm]);
        gs_value first = {0};
        assert(gs_step(s) == GS_ROW && gs_column(s, 0, &first) == GS_OK && first.integer == 1);
        gs_memory_statistics memory = HEADER(gs_memory_statistics);
        assert(gs_memory_stats(connection, &memory) == GS_OK);
        gs_limits capped = original;
        capped.query_bytes = memory.retained_bytes[query] + memory.pending_bytes[query] + memory.grants[query];
        assert(gs_set_limits(connection, &capped) == GS_OK);
        assert(gs_step(s) == GS_LIMIT);
        gs_error_details error = HEADER(gs_error_details);
        assert(gs_error_info(s, &error) == GS_OK && error.category == GS_LIMIT &&
               error.subcode == GS_SUBCODE_LIMIT_QUERY_MEMORY && error.phase == GS_PHASE_EXECUTE &&
               error.required_bytes >= payload_bytes && error.available_bytes == 0 &&
               error.effect == GS_EFFECT_UNCHANGED && error.cleanup_status == GS_OK);
        assert(gs_column(s, 0, &first) == GS_MISUSE && gs_set_limits(connection, &original) == GS_OK);
        assert(gs_finalize(&s) == GS_OK);
    }
    gs_statement s = prepare(connection, sql[0]);
    assert(gs_step(s) == GS_ROW && gs_step(s) == GS_ROW);
    gs_value decoded = {0};
    assert(gs_column(s, 1, &decoded) == GS_OK && decoded.descriptor.tag == GS_TYPE_BLOB && !decoded.is_null &&
           decoded.bytes.size == payload_bytes && memcmp(decoded.bytes.data, payload, payload_bytes) == 0);
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);
    free(payload);
    assert(gs_close(&connection) == GS_OK);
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
    generated_assignments(connection);
    generated_reuse(&memory_options);
    index_capacity(connection);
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
                            const gs_open_options *defaults, const gs_administration_options *options,
                            uint32_t qualified_durable)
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
    if (!qualified_durable) {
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
        if (created.runtime_id != 0 || created.object_id != 0) {
            assert(created.runtime_id != 0 && created.object_id != 0);
            assert(gs_close(&created) == GS_OK);
            assert(created.runtime_id == 0 && created.object_id == 0);
        }
    } else {
        assert(gs_backup_begin(source, destination, length, options, &job) == GS_OK && !null_job(job));
        assert(gs_backup_step(job, 1) == GS_OK);
        assert(gs_backup_cancel(&job) == GS_OK && null_job(job));
        gs_backup_progress_info progress = progress_record();
        assert(gs_backup(source, destination, length, options, &progress, &job) == GS_OK);
        assert(null_job(job) && progress.state == GS_BACKUP_PUBLISHED && progress.has_manifest);
        progress = progress_record();
        assert(gs_compact_to(source, destination, length, options, &progress, &job) == GS_OK);
        assert(null_job(job) && progress.state == GS_BACKUP_PUBLISHED && progress.has_manifest);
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
    uint32_t abi = 0;
    assert(gs_version_info(&abi, 0, NULL) == GS_OK && abi == GS_ABI_REVISION);
    gs_runtime_options runtime = HEADER(gs_runtime_options);
    assert(gs_runtime_options_default(&runtime) == GS_OK);
    assert(gs_init(&runtime) == GS_OK);
    gs_capability_info capabilities = HEADER(gs_capability_info);
    assert(gs_capabilities(&capabilities) == GS_OK);
    assert((capabilities.qualified_primitives & capabilities.implemented_primitives) == capabilities.qualified_primitives);
    assert(capabilities.platform != 1 || capabilities.qualified_durable == 1);
    gs_open_options open_options = HEADER(gs_open_options);
    assert(gs_open_options_default(&open_options) == GS_OK);
    gs_administration_options options = HEADER(gs_administration_options);
    assert(gs_administration_options_default(&options) == GS_OK);
    assert(options.integrity == GS_INTEGRITY_FULL && options.pages_per_step == 128);
    assert(options.sort_bytes == 262144 && options.bitmap_bytes == 262144 && options.byte_limit == INT64_MAX);
    assert(options.execution.work_units == 100000000 && options.execution.poll_interval == 1024);
    memory_database(&open_options, &options);
    small_membership(&open_options);
    oversize_query_memory(&open_options);
    overflow_query_memory(&open_options);
    retry_rolled_back_catalog(&open_options);
    if (argc == 3) native_database(argv[1], argv[2], &open_options, &options, capabilities.qualified_durable);
    assert(gs_shutdown() == GS_OK);
    puts("independent stable C administration consumer passed");
    return 0;
}
