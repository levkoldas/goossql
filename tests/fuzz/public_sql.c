#include "goossql.h"

#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#define HEADER(type) { .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION }
#define SQL(text) (const uint8_t *)(text), sizeof(text) - 1

enum { MAX_INPUT = 4096 };

static gs_open_options options;
#ifdef GOOSSQL_FUZZ_PREPARE_ONLY
static gs_connection prepared_database;
#endif

static gs_connection open_seeded(void)
{
    gs_connection connection = {0};
    assert(gs_open(NULL, 0, &options, &connection) == GS_OK);
    gs_statement statement = {0};
    assert(gs_prepare(connection, SQL("CREATE TABLE t(id BIGINT PRIMARY KEY,n BIGINT,s TEXT,b BOOLEAN)"), &statement) == GS_OK);
    assert(gs_step(statement) == GS_DONE && gs_finalize(&statement) == GS_OK);
    assert(gs_prepare(connection, SQL("INSERT INTO t VALUES(1,5,'a',TRUE),(2,NULL,'é',NULL),(3,-9,'',FALSE)"), &statement) == GS_OK);
    assert(gs_step(statement) == GS_DONE && gs_finalize(&statement) == GS_OK);
    return connection;
}

static void shutdown_runtime(void)
{
#ifdef GOOSSQL_FUZZ_PREPARE_ONLY
    assert(gs_close(&prepared_database) == GS_OK);
#endif
    assert(gs_shutdown() == GS_OK);
}

int LLVMFuzzerInitialize(int *argc, char ***argv)
{
    (void)argc;
    (void)argv;
    gs_runtime_options runtime = HEADER(gs_runtime_options);
    assert(gs_runtime_options_default(&runtime) == GS_OK);
    runtime.runtime_limit = UINT64_C(512) * 1024 * 1024;
    assert(gs_init(&runtime) == GS_OK);
    options = (gs_open_options)HEADER(gs_open_options);
    assert(gs_open_options_default(&options) == GS_OK);
    options.flags = GS_OPEN_MEMORY;
    options.execution.sql_bytes = MAX_INPUT;
    options.execution.work_units = 2000000;
    options.execution.compilation_work = 2000000;
    options.execution.recursive_rows = 1024;
    options.execution.recursive_iterations = 1024;
#ifdef GOOSSQL_FUZZ_PREPARE_ONLY
    prepared_database = open_seeded();
#endif
    assert(atexit(shutdown_runtime) == 0);
    return 0;
}

#ifndef GOOSSQL_FUZZ_PREPARE_ONLY
static void consume(gs_statement statement)
{
    uint64_t parameters, columns;
    assert(gs_parameter_count(statement, &parameters) == GS_OK);
    for (uint32_t i = 1; i <= parameters; ++i) {
        gs_value value = { .is_null = 1 };
        assert(gs_parameter_type(statement, i, &value.descriptor) == GS_OK);
        assert(gs_bind(statement, i, &value) == GS_OK);
    }
    assert(gs_column_count(statement, &columns) == GS_OK);
    for (unsigned row = 0; row < 64; ++row) {
        const int32_t status = gs_step(statement);
        if (status != GS_ROW) {
            if (status != GS_DONE) {
                gs_error_details failure = HEADER(gs_error_details);
                assert(status >= GS_SYNTAX && status <= GS_COMMIT_UNKNOWN);
                assert(gs_error_info(statement, &failure) == GS_OK && failure.category == status);
            }
            break;
        }
        for (uint32_t i = 0; i < columns; ++i) {
            gs_type declared;
            gs_value value;
            assert(gs_column_type(statement, i, &declared) == GS_OK);
            assert(gs_column(statement, i, &value) == GS_OK && value.is_null <= 1);
            assert(value.descriptor.tag == declared.tag && value.descriptor.collation == declared.collation &&
                   value.descriptor.precision == declared.precision && value.descriptor.scale == declared.scale);
            assert(value.bytes.size == 0 || value.bytes.data != NULL);
        }
    }
}
#endif

int LLVMFuzzerTestOneInput(const uint8_t *bytes, size_t size)
{
    if (size > MAX_INPUT) return -1;
#ifdef GOOSSQL_FUZZ_PREPARE_ONLY
    /* Prepare/finalize cannot mutate the seeded catalog. Reuse it so schema
     * construction does not dominate the parser campaign. */
    gs_connection connection = prepared_database;
#else
    /* Isolate executed SQL, including writes and any still-open transaction.
     * Neither target gives SQL a filesystem or host callback capability. */
    gs_connection connection = open_seeded();
#endif
    gs_statement statement = {0};
    const int32_t status = gs_prepare(connection, bytes, size, &statement);
    if (status == GS_OK) {
        assert(statement.runtime_id != 0 && statement.object_id != 0);
#ifndef GOOSSQL_FUZZ_PREPARE_ONLY
        consume(statement);
#endif
        assert(gs_finalize(&statement) == GS_OK && statement.object_id == 0 && statement.runtime_id == 0);
    } else {
        gs_error_details failure = HEADER(gs_error_details);
        assert(status >= GS_SYNTAX && status <= GS_COMMIT_UNKNOWN);
        assert(!statement.object_id && !statement.runtime_id);
        assert(gs_connection_error_info(connection, &failure) == GS_OK && failure.category == status);
    }
    gs_memory_statistics memory = HEADER(gs_memory_statistics);
    assert(gs_memory_stats(connection, &memory) == GS_OK);
    for (size_t i = 0; i < sizeof memory.pending_bytes / sizeof *memory.pending_bytes; ++i)
        assert(memory.pending_bytes[i] == 0);
#ifndef GOOSSQL_FUZZ_PREPARE_ONLY
    assert(gs_close(&connection) == GS_OK && connection.object_id == 0 && connection.runtime_id == 0);
#endif
    return 0;
}
