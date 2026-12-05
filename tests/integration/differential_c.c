#include "goossql.h"
#include <assert.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

#define HEADER(type) .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION

static void hex(gs_bytes bytes)
{
    static const char digits[] = "0123456789abcdef";
    for (uint64_t i = 0; i < bytes.size; ++i) {
        fputc(digits[bytes.data[i] >> 4], stdout);
        fputc(digits[bytes.data[i] & 15], stdout);
    }
}

int main(int argc, char **argv)
{
    gs_runtime_options runtime = { HEADER(gs_runtime_options) };
    assert(gs_runtime_options_default(&runtime) == GS_OK && gs_init(&runtime) == GS_OK);
    gs_open_options options = { HEADER(gs_open_options) };
    assert(gs_open_options_default(&options) == GS_OK);
    options.flags = GS_OPEN_MEMORY;
    gs_connection connection = {0};
    assert(gs_open(NULL, 0, &options, &connection) == GS_OK);
    unsigned query = 0;
    int first = 1;
    gs_execution_options execution = { HEADER(gs_execution_options) };
    const int observe_spill = argc > 1 && strcmp(argv[1], "--observe-spill") == 0;
    if (observe_spill) {
        assert(argc >= 5 && gs_execution_options_default(&execution) == GS_OK);
        assert(strcmp(argv[2], "in-memory") == 0 || strcmp(argv[2], "external") == 0);
        execution.execution_bytes = strcmp(argv[2], "external") == 0 ? 4096 : 2 * 1024 * 1024;
        assert(gs_set_temporary_directory(connection, (const uint8_t *)argv[3], strlen(argv[3])) == GS_OK);
        first = 4;
    }
    for (int a = first; a < argc; ++a) {
        const int prepare_error = strcmp(argv[a], "--observe-prepare-error") == 0;
        const int observe_error = prepare_error || strcmp(argv[a], "--observe-error") == 0;
        if (observe_error) { ++a; assert(a < argc); }
        gs_statement s = {0};
        /* Use the normal grant for fixture DDL/DML; vary only observed SELECTs. */
        const uint8_t *sql = (const uint8_t *)argv[a];
        const int measured = observe_spill && (strncmp(argv[a], "SELECT ", 7) == 0 || strncmp(argv[a], "WITH ", 5) == 0);
        int32_t status = measured ? gs_prepare_with_options(connection, sql, strlen(argv[a]), &execution, &s)
                                  : gs_prepare(connection, sql, strlen(argv[a]), &s);
        if (status != GS_OK && !prepare_error) fprintf(stderr, "prepare %" PRId32 ": %s\n", status, argv[a]);
        if (observe_error) {
            gs_error_details error = { HEADER(gs_error_details) };
            if (prepare_error) {
                assert(s.object_id == 0 && gs_connection_error_info(connection, &error) == GS_OK);
            } else {
                assert(status == GS_OK);
                status = gs_step(s);
                assert(gs_error_info(s, &error) == GS_OK && gs_finalize(&s) == GS_OK);
            }
            assert(status != GS_ROW && status != GS_DONE && status != GS_OK && error.category == status);
            printf("E\t%" PRId32 "\t%" PRIu32 "\t%" PRIu32 "\t%" PRId32 "\t%" PRId32 "\t%" PRId32 "\t%" PRId32 "\n",
                   status, error.subcode, error.phase, error.effect, error.cleanup_status, error.rollback_status, error.restore_status);
            continue;
        }
        assert(status == GS_OK);
        uint64_t columns = 0;
        assert(gs_column_count(s, &columns) == GS_OK && columns <= UINT32_MAX);
        if (columns != 0) {
            printf("Q\t%u\n", query++);
            for (uint32_t column = 0; column < columns; ++column) {
                gs_type type;
                assert(gs_column_type(s, column, &type) == GS_OK);
                printf("C\t%u\t%u\t%u\t\n", (unsigned)type.tag, (unsigned)type.precision, (unsigned)type.scale);
            }
        }
        while ((status = gs_step(s)) == GS_ROW) {
            assert(columns != 0);
            fputc('R', stdout);
            for (uint32_t column = 0; column < columns; ++column) {
                gs_value value;
                assert(gs_column(s, column, &value) == GS_OK);
                if (value.is_null) fputs("\tN", stdout);
                else if (value.descriptor.tag == GS_TYPE_TEXT || value.descriptor.tag == GS_TYPE_BLOB) {
                    fputs("\tX", stdout);
                    hex(value.bytes);
                } else if (value.descriptor.tag == GS_TYPE_DOUBLE) {
                    uint64_t bits;
                    _Static_assert(sizeof bits == sizeof value.real, "binary64 ABI");
                    memcpy(&bits, &value.real, sizeof bits);
                    printf("\tF%016" PRIx64, bits);
                } else {
                    assert(value.descriptor.tag == GS_TYPE_BOOLEAN || value.descriptor.tag == GS_TYPE_BIGINT ||
                           value.descriptor.tag == GS_TYPE_DECIMAL || value.descriptor.tag == GS_TYPE_DATE ||
                           value.descriptor.tag == GS_TYPE_TIMESTAMP);
                    printf("\tI%" PRId64, value.integer);
                }
            }
            fputc('\n', stdout);
        }
        if (status != GS_DONE) {
            gs_error_details error = { HEADER(gs_error_details) };
            assert(gs_error_info(s, &error) == GS_OK);
            fprintf(stderr, "step %" PRId32 " subcode %" PRIu32 " required %" PRIu64 " available %" PRIu64 ": %s\n",
                    status, error.subcode, error.required_bytes, error.available_bytes, argv[a]);
        }
        assert(status == GS_DONE);
        if (measured) {
            gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
            assert(columns != 0 && gs_statement_counters(s, &counters) == GS_OK);
            fprintf(stderr, "spill\t%u\t%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\n",
                    query - 1, counters.spill_bytes_written, counters.spill_bytes_read, counters.sort_runs, counters.work_units);
        }
        assert(gs_finalize(&s) == GS_OK);
    }
    assert(gs_close(&connection) == GS_OK && gs_shutdown() == GS_OK);
    return fflush(stdout) == 0 ? 0 : 1;
}
