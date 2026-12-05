#include "shell.h"

#include <inttypes.h>
#include <stdlib.h>
#include <string.h>

/* This symbol is used only by the separately built cache trace executable. */
void cache_trace_access(uint64_t cache, uint64_t pins, uint64_t page, unsigned scan,
                        unsigned hit, int32_t status)
{
    if (status != GS_OK) {
        fprintf(stderr, "cache acquire for page %" PRIu64 " failed: %" PRId32 "\n", page, status);
        exit(EXIT_FAILURE);
    }
    printf("A %" PRIu64 " %" PRIu64 " %" PRIu64 " %u %u\n", cache, pins, page, scan, hit);
}

static void expect(int32_t actual, int32_t expected, const char *action)
{
    if (actual != expected) {
        fprintf(stderr, "%s: got %" PRId32 ", expected %" PRId32 "\n", action, actual, expected);
        exit(EXIT_FAILURE);
    }
}

int main(int argc, char **argv)
{
    if (argc != 6) return EXIT_FAILURE;
    const uint64_t frames = strtoull(argv[2], NULL, 10), pins = strtoull(argv[3], NULL, 10);
    const int64_t rows = strtoll(argv[4], NULL, 10), payload = strtoll(argv[5], NULL, 10);
    if (!frames || !pins || rows < 1 || rows > 63 || payload < 1 || payload > 65536) return EXIT_FAILURE;
    gs_runtime_options runtime = SH_HEADER(gs_runtime_options);
    expect(gs_runtime_options_default(&runtime), GS_OK, "runtime defaults");
    expect(gs_init(&runtime), GS_OK, "init");
    gs_open_options options = SH_HEADER(gs_open_options);
    expect(gs_open_options_default(&options), GS_OK, "open defaults");
    options.flags = GS_OPEN_READ_ONLY;
    options.clean_frames = frames;
    options.pin_capacity = pins;
    gs_connection connection = {0};
    expect(gs_open((const uint8_t *)argv[1], strlen(argv[1]), &options, &connection), GS_OK, "read-only open");
    gs_memory_statistics memory = SH_HEADER(gs_memory_statistics);
    expect(gs_memory_stats(connection, &memory), GS_OK, "memory stats");
    /* Public category zero is the clean cache. Capture both charges. */
    printf("B %" PRIu64 " %" PRIu64 "\n", memory.live_bytes[0], memory.retained_bytes[0]);
    char kind;
    int64_t key;
    int rc;
    while ((rc = scanf(" %c %" SCNd64, &kind, &key)) == 2) {
        if ((kind == 'S' && key != 0) || (kind != 'S' &&
            ((kind != 'H' && kind != 'C') || key < 1 || key > rows))) return EXIT_FAILURE;
        static const char scan[] = "SELECT OCTET_LENGTH(payload)+id FROM cache_trace";
        static const char point[] = "SELECT OCTET_LENGTH(payload)+id FROM cache_trace WHERE id=?";
        const char *sql = kind == 'S' ? scan : point;
        gs_statement statement = {0};
        expect(gs_prepare(connection, (const uint8_t *)sql, strlen(sql), &statement), GS_OK, "prepare");
        if (kind != 'S') {
            gs_value parameter = {.descriptor = {.tag = GS_TYPE_BIGINT}, .integer = key};
            expect(gs_bind(statement, 1, &parameter), GS_OK, "bind point key");
        }
        printf("S %c %" PRId64 "\n", kind, key);
        uint64_t seen = 0;
        int32_t status;
        while ((status = gs_step(statement)) == GS_ROW) {
            gs_value result;
            expect(gs_column(statement, 0, &result), GS_OK, "column");
            if (result.descriptor.tag != GS_TYPE_BIGINT || result.is_null ||
                result.integer <= payload || result.integer > payload + rows) return EXIT_FAILURE;
            const uint64_t bit = UINT64_C(1) << (result.integer - payload - 1);
            if (seen & bit) return EXIT_FAILURE;
            seen |= bit;
        }
        expect(status, GS_DONE, "drain");
        const uint64_t expected = kind == 'S' ? (UINT64_C(1) << rows) - 1 : UINT64_C(1) << (key - 1);
        if (seen != expected) return EXIT_FAILURE;
        gs_statement_counters_info counters = SH_HEADER(gs_statement_counters_info);
        expect(gs_statement_counters(statement, &counters), GS_OK, "statement counters");
        if (!!counters.index_probes != (kind != 'S')) {
            fprintf(stderr, "%c query used %" PRIu64 " index probes\n", kind, counters.index_probes);
            return EXIT_FAILURE;
        }
        printf("E %" PRIu64 " %" PRIu64 " %" PRIu64 "\n", counters.cache_hits, counters.cache_misses,
               counters.index_probes);
        expect(gs_finalize(&statement), GS_OK, "finalize");
    }
    if (rc != EOF || ferror(stdin)) return EXIT_FAILURE;
    expect(gs_close(&connection), GS_OK, "close");
    expect(gs_shutdown(), GS_OK, "shutdown");
    return fflush(stdout) == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
