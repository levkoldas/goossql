#include "native.h"

#include <stdint.h>
#include <stdio.h>
#include <string.h>

/* Physical primitive observer only: no SQL, journal replay, or durability
 * qualification. The campaign owns the pre-existing directory and all evidence.
 * Atomic replacement keeps state old/new even if a transfer fails or the process
 * exits before publication. Leftover pending is evidence, not a cleanup target.
 * fsync(file) is not fsync(directory):
 * https://man7.org/linux/man-pages/man2/fsync.2.html */
#define NAME(value) (const uint8_t *)(value), (uint64_t)(sizeof(value) - 1)
#define REQUIRE(expression) do { \
    if (!(expression)) { \
        fprintf(stderr, "native probe line %d: %s (native=%d OS=%u cleanup=%u)\n", \
            __LINE__, #expression, error.code, error.platform_code, error.cleanup_platform_code); \
        failed = 1; \
        goto cleanup; \
    } \
} while (0)

static void report_cleanup(const char *operation, const gs_native_error *error)
{
    fprintf(stderr, "native probe %s failed (native=%d OS=%u cleanup=%u)\n",
        operation, error->code, error->platform_code, error->cleanup_platform_code);
}

int main(int argc, char **argv)
{
    static const uint8_t old_bytes[8] = {'O', 'L', 'D', '0', '0', '0', '0', '0'};
    static const uint8_t new_bytes[8] = {'N', 'E', 'W', '0', '0', '0', '0', '0'};
    if (argc != 3 || (strcmp(argv[1], "init") != 0 &&
            strcmp(argv[1], "mutate") != 0 && strcmp(argv[1], "verify") != 0)) {
        fputs("usage: native-probe init|mutate|verify DIR\n", stderr);
        return 2;
    }
    int initialize = strcmp(argv[1], "init") == 0;
    int verify = strcmp(argv[1], "verify") == 0;
    int failed = 0, initialized = 0;
    const char *observed = NULL;
    gs_native_error error = {0};
    gs_native_handle directory = 0, file = 0;
    gs_native_capabilities capabilities;
    gs_native_file_info information;
    uint64_t actual = 0;
    uint8_t bytes[8];

    REQUIRE(gs_native_init(&error) == GS_NATIVE_OK);
    initialized = 1;
    REQUIRE(gs_native_get_capabilities(&capabilities, &error) == GS_NATIVE_OK);
    REQUIRE(capabilities.platform == GS_NATIVE_PLATFORM_LINUX);
    REQUIRE((capabilities.qualified_primitives & capabilities.implemented_primitives) ==
            capabilities.qualified_primitives);
    REQUIRE(gs_native_open_directory((const uint8_t *)argv[2], strlen(argv[2]),
        &directory, &error) == GS_NATIVE_OK);
    if (verify) {
        REQUIRE(gs_native_open_existing(directory, NAME("state"), GS_NATIVE_READ_ONLY,
            &file, &error) == GS_NATIVE_OK);
        REQUIRE(gs_native_file_identity(file, &information, &error) == GS_NATIVE_OK);
        REQUIRE(information.size == sizeof(bytes));
        REQUIRE(gs_native_pread(file, bytes, sizeof(bytes), 0, &actual, &error) == GS_NATIVE_OK);
        REQUIRE(actual == sizeof(bytes));
        REQUIRE(memcmp(bytes, old_bytes, sizeof(bytes)) == 0 ||
            memcmp(bytes, new_bytes, sizeof(bytes)) == 0);
        observed = memcmp(bytes, old_bytes, sizeof(bytes)) == 0 ? "old" : "new";
    } else {
        if (initialize) {
            REQUIRE(gs_native_create_exclusive(directory, NAME("state"), &file, &error) == GS_NATIVE_OK);
        } else {
            REQUIRE(gs_native_create_exclusive(directory, NAME("pending"), &file, &error) == GS_NATIVE_OK);
        }
        REQUIRE(gs_native_pwrite(file, initialize ? old_bytes : new_bytes,
            sizeof(bytes), 0, &actual, &error) == GS_NATIVE_OK);
        REQUIRE(actual == sizeof(bytes));
        REQUIRE(gs_native_truncate(file, sizeof(bytes), &error) == GS_NATIVE_OK);
        REQUIRE(gs_native_file_sync(file, &error) == GS_NATIVE_OK);
        if (!initialize) {
            REQUIRE(gs_native_atomic_replace(directory, NAME("pending"), NAME("state"),
                &error) == GS_NATIVE_OK);
        }
        REQUIRE(gs_native_directory_sync(directory, &error) == GS_NATIVE_OK);
    }
cleanup:
    if (file != 0 && gs_native_close(&file, &error) != GS_NATIVE_OK) {
        report_cleanup("close file", &error);
        failed = 1;
    }
    if (directory != 0 && gs_native_close(&directory, &error) != GS_NATIVE_OK) {
        report_cleanup("close directory", &error);
        failed = 1;
    }
    if (initialized && gs_native_shutdown(&error) != GS_NATIVE_OK) {
        report_cleanup("shutdown", &error);
        failed = 1;
    }
    if (!failed && observed != NULL && puts(observed) == EOF)
        return 1;
    return failed;
}
