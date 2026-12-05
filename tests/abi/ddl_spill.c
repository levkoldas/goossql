#include "goossql.h"

#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

#define HEADER(type) .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION

enum { row_count = 768, seed_batch = 48, payload_bytes = 896, buckets = 29, temp_budget = 64 * 1024 };

struct payloads { uint8_t bytes[2][payload_bytes]; };

static const char cover[] =
    "CREATE INDEX backfill ON records(k DESC,id) INCLUDE(body,live,marker) WHERE live";

static void empty_parent(const char *path)
{
    DIR *parent = opendir(path);
    assert(parent != NULL);
    errno = 0;
    const struct dirent *entry;
    while ((entry = readdir(parent)) != NULL) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        fprintf(stderr, "temporary parent is not empty: %s/%s\n", path, entry->d_name);
        assert(!"unexpected temporary directory entry");
    }
    assert(errno == 0);
    assert(closedir(parent) == 0);
}

static gs_statement prepare(gs_connection connection, const char *sql)
{
    gs_statement statement = {0};
    int32_t status = gs_prepare(connection, (const uint8_t *)sql, strlen(sql), &statement);
    if (status != GS_OK) fprintf(stderr, "prepare %" PRId32 ": %s\n", status, sql);
    assert(status == GS_OK);
    return statement;
}

static void expect_step_at(gs_statement statement, int32_t expected, int line)
{
    int32_t status = gs_step(statement);
    if (status != expected) {
        gs_error_details error = { HEADER(gs_error_details) };
        assert(gs_error_info(statement, &error) == GS_OK);
        gs_statement_counters_info c = { HEADER(gs_statement_counters_info) };
        assert(gs_statement_counters(statement, &c) == GS_OK);
        fprintf(stderr, "line %d: step %" PRId32 " (subcode=%" PRIu32 ", cleanup=%" PRId32
                ", work=%" PRIu64 ", spill=%" PRIu64 "), expected %" PRId32 "\n",
                line, status, error.subcode, error.cleanup_status, c.work_units, c.spill_bytes_written, expected);
    }
    assert(status == expected);
}
#define expect_step(statement, expected) expect_step_at((statement), (expected), __LINE__)

static void command(gs_connection connection, const char *sql)
{
    gs_statement statement = prepare(connection, sql);
    expect_step(statement, GS_DONE);
    assert(gs_finalize(&statement) == GS_OK);
}

static void authorize(gs_connection connection, const char *path)
{
    assert(gs_set_temporary_directory(connection, (const uint8_t *)path, strlen(path)) == GS_OK);
}

static void seed(gs_connection connection, const struct payloads *payload)
{
    command(connection, "CREATE TABLE records(id BIGINT,k BIGINT,live BOOLEAN,body BLOB,marker BIGINT)");
    command(connection, "BEGIN");
    gs_statement insert = prepare(connection,
        "INSERT INTO records WITH RECURSIVE q(i) AS "
        "(SELECT CAST(? AS BIGINT) UNION ALL SELECT i+1 FROM q WHERE i<CAST(? AS BIGINT)) "
        "SELECT i,(i*17)%29,CASE WHEN i%8=0 THEN NULL ELSE i%8<>7 END,"
        "CASE WHEN i%2=0 THEN CAST(? AS BLOB) ELSE CAST(? AS BLOB) END,"
        "CASE WHEN i%5=0 THEN NULL ELSE -i END FROM q");
    for (uint32_t i = 0; i < 2; ++i) {
        gs_value body = { .descriptor = { .tag = GS_TYPE_BLOB }, .bytes = {payload->bytes[i], payload_bytes} };
        assert(gs_bind(insert, i + 3, &body) == GS_OK);
    }
    /* Keep each seed statement below the normal in-memory mutation budget. */
    for (int64_t first = 1; first <= row_count; first += seed_batch) {
        gs_value bound = { .descriptor = { .tag = GS_TYPE_BIGINT }, .integer = first };
        assert(gs_bind(insert, 1, &bound) == GS_OK);
        bound.integer = first + seed_batch - 1;
        assert(gs_bind(insert, 2, &bound) == GS_OK);
        expect_step(insert, GS_DONE);
        uint64_t affected = 0;
        assert(gs_affected_rows(insert, &affected) == GS_OK && affected == seed_batch);
        assert(gs_reset(insert) == GS_OK);
    }
    assert(gs_finalize(&insert) == GS_OK);
}

static gs_value column(gs_statement statement, uint32_t index, uint16_t type)
{
    gs_value value;
    assert(gs_column(statement, index, &value) == GS_OK && value.descriptor.tag == type);
    return value;
}

static int64_t integer(gs_statement statement, uint32_t index)
{
    gs_value value = column(statement, index, GS_TYPE_BIGINT);
    assert(!value.is_null);
    return value.integer;
}

static int64_t key(int64_t id) { return (id * 17) % buckets; }
static int included(int64_t id) { return id % 8 != 0 && id % 8 != 7; }

static void check_row(gs_statement statement, int64_t id, const struct payloads *payload)
{
    assert(integer(statement, 1) == key(id));
    gs_value live = column(statement, 2, GS_TYPE_BOOLEAN);
    assert(live.is_null == (id % 8 == 0) && (live.is_null || live.integer == included(id)));
    gs_value body = column(statement, 3, GS_TYPE_BLOB);
    assert(!body.is_null && body.bytes.size == payload_bytes);
    assert(memcmp(body.bytes.data, payload->bytes[id % 2], payload_bytes) == 0);
    gs_value marker = column(statement, 4, GS_TYPE_BIGINT);
    assert(marker.is_null == (id % 5 == 0) && (marker.is_null || marker.integer == -id));
}

static void verify_table(gs_connection connection, const struct payloads *payload)
{
    gs_statement query = prepare(connection, "SELECT id,k,live,body,marker FROM records");
    uint8_t seen[row_count + 1] = {0};
    for (int i = 0; i < row_count; ++i) {
        expect_step(query, GS_ROW);
        int64_t id = integer(query, 0);
        assert(id >= 1 && id <= row_count && !seen[id]);
        seen[id] = 1;
        check_row(query, id, payload);
    }
    expect_step(query, GS_DONE);
    assert(gs_finalize(&query) == GS_OK);
}

static gs_statement_counters_info counters(gs_statement statement)
{
    gs_statement_counters_info result = { HEADER(gs_statement_counters_info) };
    assert(gs_statement_counters(statement, &result) == GS_OK);
    return result;
}

static void spilled(gs_statement statement)
{
    gs_statement_counters_info c = counters(statement);
    assert(c.spill_bytes_written > 0 && c.spill_bytes_read > 0 && c.sort_runs > 1);
    assert(c.native_write_bytes >= c.spill_bytes_written && c.native_read_bytes >= c.spill_bytes_read);
}

static void rejected(gs_statement statement, int32_t category, uint32_t subcode, int32_t effect)
{
    expect_step(statement, category);
    gs_error_details error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &error) == GS_OK);
    assert(error.category == category && error.subcode == subcode && error.phase == GS_PHASE_EXECUTE);
    assert(error.effect == effect && error.cleanup_status == GS_OK && error.rollback_status == GS_OK);
}

static void state_is(gs_connection connection, uint32_t expected)
{
    uint32_t state;
    assert(gs_transaction_state(connection, &state) == GS_OK && state == expected);
}

static void verify_cover(gs_connection connection, const struct payloads *payload)
{
    gs_statement query = prepare(connection,
        "SELECT id,k,live,body,marker FROM records WHERE live AND k>=0 AND k<29 ORDER BY k DESC,id");
    for (int k = buckets - 1; k >= 0; --k) {
        for (int64_t id = 1; id <= row_count; ++id) {
            if (!included(id) || key(id) != k) continue;
            expect_step(query, GS_ROW);
            assert(integer(query, 0) == id);
            check_row(query, id, payload);
        }
    }
    expect_step(query, GS_DONE);
    gs_statement_counters_info c = counters(query);
    assert(c.index_probes > 0 && c.sort_runs == 0);
    assert(gs_finalize(&query) == GS_OK);
}

static void external_backfills(gs_open_options options, const char *path, const struct payloads *payload)
{
    gs_connection connection = {0};
    assert(gs_open(NULL, 0, &options, &connection) == GS_OK);
    authorize(connection, path);
    seed(connection, payload);

    /* Two TRUE rows share a key near the end of the sorted stream. */
    gs_statement ddl = prepare(connection,
        "CREATE UNIQUE INDEX backfill ON records(CASE WHEN id=765 THEN 764 ELSE id END) INCLUDE(body) WHERE live");
    rejected(ddl, GS_CONSTRAINT, GS_SUBCODE_CONSTRAINT_UNIQUE, GS_EFFECT_STATEMENT_ROLLED_BACK);
    spilled(ddl);
    assert(gs_finalize(&ddl) == GS_OK);
    empty_parent(path);
    authorize(connection, path); /* No live temporary quota may survive the failure. */
    state_is(connection, GS_STATE_TRANSACTION);
    verify_table(connection, payload);

    /* The original transaction and even the failed CREATE's name are reusable. */
    ddl = prepare(connection, cover);
    expect_step(ddl, GS_DONE);
    empty_parent(path);
    spilled(ddl);
    assert(gs_finalize(&ddl) == GS_OK);
    command(connection, "COMMIT");
    state_is(connection, GS_STATE_AUTOCOMMIT);
    verify_cover(connection, payload);
    assert(gs_close(&connection) == GS_OK);
    empty_parent(path);
}

static void bounded_backfill(gs_open_options options, const char *path, const struct payloads *payload)
{
    options.temporary_bytes = temp_budget;
    gs_connection connection = {0};
    assert(gs_open(NULL, 0, &options, &connection) == GS_OK);
    authorize(connection, path);
    seed(connection, payload);
    command(connection, "COMMIT");

    gs_statement ddl = prepare(connection, cover);
    rejected(ddl, GS_LIMIT, GS_SUBCODE_LIMIT_TEMP_BYTES, GS_EFFECT_TRANSACTION_ROLLED_BACK);
    gs_statement_counters_info c = counters(ddl);
    assert(c.spill_bytes_written > 0 && c.native_write_bytes >= c.spill_bytes_written);
    assert(gs_finalize(&ddl) == GS_OK);
    empty_parent(path);
    state_is(connection, GS_STATE_AUTOCOMMIT);
    verify_table(connection, payload);
    authorize(connection, path); /* Replacing the grant requires no live temp quota. */
    command(connection, "CREATE INDEX backfill ON records(id) WHERE live");
    assert(gs_close(&connection) == GS_OK);
    empty_parent(path);
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: %s TEMP_PARENT (existing empty directory)\n", argv[0]);
        return 2;
    }
    empty_parent(argv[1]);
    gs_runtime_options runtime = { HEADER(gs_runtime_options) };
    assert(gs_runtime_options_default(&runtime) == GS_OK && gs_init(&runtime) == GS_OK);
    gs_open_options options = { HEADER(gs_open_options) };
    assert(gs_open_options_default(&options) == GS_OK);
    options.flags = GS_OPEN_MEMORY;

    struct payloads payload;
    for (unsigned i = 0; i < payload_bytes; ++i) {
        payload.bytes[0][i] = (uint8_t)(i * 13);
        payload.bytes[1][i] = (uint8_t)(255 - payload.bytes[0][i]);
    }
    external_backfills(options, argv[1], &payload);
    bounded_backfill(options, argv[1], &payload);
    assert(gs_shutdown() == GS_OK);
    return 0;
}
