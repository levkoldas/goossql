#define _GNU_SOURCE
#include "native.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

/* Linux real-kernel primitive evidence only, not a power-loss qualification.
 * Compile with native.c, linux/io.c, -Iplatform and -pthread. Every namespace
 * artifact is inside this process's mkdtemp directory. No wildcard cleanup. */
#define BYTES(s) (const uint8_t *)(s), (uint64_t)(sizeof(s) - 1)
#define REQUIRE(expression) do { \
    if (!(expression)) { \
        fprintf(stderr, "native check failed at line %d: %s (native=%d OS=%u cleanup=%u errno=%d)\n", \
            __LINE__, #expression, error.code, error.platform_code, error.cleanup_platform_code, errno); \
        failed = 1; goto cleanup; \
    } \
} while (0)

struct requester {
    gs_native_cancel_token *token;
    uint64_t generation;
    uint64_t identity;
    int32_t owner_status;
};

static void *request_cancel(void *argument)
{
    struct requester *request = argument;
    uint64_t ignored;
    request->identity = gs_native_thread_identity();
    request->owner_status = gs_native_cancel_generation(request->token, &ignored, NULL);
    gs_native_cancel_request(request->token, request->generation);
    return NULL;
}

static int child_lock(const char *directory)
{
    gs_native_error error = {0};
    gs_native_handle parent = 0, file = 0;
    int failed = 0, initialized = 0;
    REQUIRE(gs_native_init(&error) == GS_NATIVE_OK);
    initialized = 1;
    REQUIRE(gs_native_open_directory((const uint8_t *)directory, strlen(directory), &parent, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_open_existing(parent, BYTES("a"), GS_NATIVE_READ_WRITE, &file, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_lock_exclusive(file, &error) == GS_NATIVE_BUSY);
    REQUIRE(error.platform_code == EAGAIN || error.platform_code == EACCES);
    REQUIRE(gs_native_lock_shared(file, &error) == GS_NATIVE_BUSY);
cleanup:
    if (file != 0 && gs_native_close(&file, &error) != GS_NATIVE_OK) failed = 1;
    if (parent != 0 && gs_native_close(&parent, &error) != GS_NATIVE_OK) failed = 1;
    if (initialized && gs_native_shutdown(&error) != GS_NATIVE_OK) failed = 1;
    return failed;
}

int main(int argc, char **argv)
{
    if (argc == 3 && strcmp(argv[1], "--locked-child") == 0)
        return child_lock(argv[2]);
    gs_native_error error = {0};
    gs_native_handle parent = 0, a = 0, second = 0, b = 0, temp = 0, reopened = 0;
    gs_native_cancel_token *token = NULL;
    gs_native_capabilities capabilities;
    gs_native_memory_plan_result native_plan = {
        .struct_size = sizeof(native_plan), .abi_revision = GS_NATIVE_ABI_REVISION
    };
    gs_native_memory_stats_result native_stats = {
        .struct_size = sizeof(native_stats), .abi_revision = GS_NATIVE_ABI_REVISION
    };
    gs_native_file_info first_identity, second_identity, replacement_identity;
    uint8_t temp_name[GS_NATIVE_TEMP_NAME_BYTES], buffer[32];
    uint64_t temp_length = 0, actual = 0, first_clock, last_clock, generation;
    uint32_t requested;
    int failed = 0, initialized = 0, rawdir = -1;
    int a_owned = 0, b_owned = 0, c_owned = 0, temp_owned = 0;
    int symlink_owned = 0, alias_owned = 0, fifo_owned = 0;
    int limit_changed = 0, signal_changed = 0;
    struct rlimit original_limit;
    struct sigaction original_signal;
    char directory[] = "/tmp/goossql-native-XXXXXX";
    int directory_owned = mkdtemp(directory) != NULL;
    REQUIRE(directory_owned);
    REQUIRE(gs_native_init(&error) == GS_NATIVE_OK);
    initialized = 1;
    REQUIRE(gs_native_init(&error) == GS_NATIVE_BUSY);
    REQUIRE(gs_native_get_capabilities(&capabilities, &error) == GS_NATIVE_OK);
    REQUIRE(capabilities.abi_revision == GS_NATIVE_ABI_REVISION);
    REQUIRE(capabilities.platform == GS_NATIVE_PLATFORM_LINUX);
    REQUIRE(capabilities.qualified_durable == 1 &&
            capabilities.qualified_primitives == capabilities.implemented_primitives);
    REQUIRE(gs_native_memory_stats(&native_stats, &error) == GS_NATIVE_OK);
    REQUIRE(native_stats.retained_bytes == 0 && native_stats.live_bytes == 0);
    REQUIRE(native_stats.ceiling_bytes == GS_NATIVE_DEFAULT_METADATA_CEILING);
    REQUIRE(gs_native_memory_plan(1, 0, &native_plan, &error) == GS_NATIVE_OK);
    REQUIRE(native_plan.retained_bytes == 0 && native_plan.incremental_peak_bytes == native_plan.retained_after_bytes);
    REQUIRE(gs_native_open_directory((const uint8_t *)directory, strlen(directory), &parent, &error) == GS_NATIVE_OK);
    uint32_t dir_qualified = 0;
    REQUIRE(gs_native_directory_durable_qualified(parent, &dir_qualified, &error) == GS_NATIVE_OK && dir_qualified == 1);
    REQUIRE(gs_native_directory_durable_qualified(parent, NULL, &error) == GS_NATIVE_INVALID);
    gs_native_handle shm_dir = 0;
    if (gs_native_open_directory(BYTES("/dev/shm"), &shm_dir, &error) == GS_NATIVE_OK) {
        uint32_t shm_qualified = 1;
        REQUIRE(gs_native_directory_durable_qualified(shm_dir, &shm_qualified, &error) == GS_NATIVE_OK && shm_qualified == 0);
        REQUIRE(gs_native_close(&shm_dir, &error) == GS_NATIVE_OK);
    }
    REQUIRE(gs_native_memory_stats(&native_stats, &error) == GS_NATIVE_OK);
    REQUIRE(native_stats.retained_bytes == native_plan.retained_after_bytes && native_stats.live_resources == 1);
    REQUIRE(gs_native_shutdown(&error) == GS_NATIVE_BUSY);
    rawdir = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    REQUIRE(rawdir >= 0);
    REQUIRE(gs_native_create_exclusive(parent, BYTES("a"), &a, &error) == GS_NATIVE_OK);
    a_owned = 1;
    REQUIRE(gs_native_create_exclusive(parent, BYTES("a"), &reopened, &error) == GS_NATIVE_EXISTS);
    REQUIRE(reopened == 0);
    REQUIRE(gs_native_open_existing(parent, BYTES("missing"), GS_NATIVE_READ_ONLY, &reopened, &error) == GS_NATIVE_NOT_FOUND);
    REQUIRE(error.platform_code == ENOENT);
    REQUIRE(gs_native_memory_stats(&native_stats, &error) == GS_NATIVE_OK);
    REQUIRE(native_stats.live_resources == 2 && native_stats.retained_bytes == native_plan.retained_after_bytes);
    REQUIRE(gs_native_open_existing(parent, BYTES("../a"), GS_NATIVE_READ_ONLY, &reopened, &error) == GS_NATIVE_INVALID);
    REQUIRE(gs_native_open_existing(parent, BYTES("."), GS_NATIVE_READ_ONLY, &reopened, &error) == GS_NATIVE_INVALID);
    const uint8_t embedded_nul[] = {'a', 0, 'b'};
    REQUIRE(gs_native_open_existing(parent, embedded_nul, sizeof(embedded_nul), GS_NATIVE_READ_ONLY, &reopened, &error) == GS_NATIVE_INVALID);
    REQUIRE(gs_native_pwrite(a, BYTES("abcdef"), 0, &actual, &error) == GS_NATIVE_OK && actual == 6);
    memset(buffer, 0x7f, sizeof(buffer));
    REQUIRE(gs_native_pread(a, buffer, sizeof(buffer), 4, &actual, &error) == GS_NATIVE_OK && actual == 2);
    REQUIRE(buffer[0] == 'e' && buffer[1] == 'f' && buffer[2] == 0x7f);
    REQUIRE(gs_native_pread(a, buffer, sizeof(buffer), 6, &actual, &error) == GS_NATIVE_OK && actual == 0);
    REQUIRE(gs_native_pwrite(a, NULL, 0, 0, &actual, &error) == GS_NATIVE_OK && actual == 0);
    REQUIRE(gs_native_pread(a, buffer, 1, UINT64_MAX, &actual, &error) == GS_NATIVE_RANGE && actual == 0);
    REQUIRE(gs_native_pread(UINT64_MAX, buffer, 1, 0, &actual, &error) == GS_NATIVE_INVALID && actual == 0);
    REQUIRE(gs_native_pread(parent, buffer, 1, 0, &actual, &error) == GS_NATIVE_INVALID);
    REQUIRE(gs_native_truncate(a, 3, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_file_identity(a, &first_identity, &error) == GS_NATIVE_OK);
    REQUIRE(first_identity.size == 3 && first_identity.link_count == 1);
    REQUIRE(linkat(rawdir, "a", rawdir, "alias", 0) == 0);
    alias_owned = 1;
    REQUIRE(gs_native_file_identity(a, &first_identity, &error) == GS_NATIVE_OK && first_identity.link_count == 2);
    REQUIRE(gs_native_unlink(parent, BYTES("alias"), &error) == GS_NATIVE_OK);
    alias_owned = 0;
    REQUIRE(symlinkat("a", rawdir, "sym") == 0);
    symlink_owned = 1;
    REQUIRE(gs_native_open_existing(parent, BYTES("sym"), GS_NATIVE_READ_ONLY, &reopened, &error) != GS_NATIVE_OK);
    REQUIRE(reopened == 0 && error.platform_code == ELOOP);
    REQUIRE(mkfifoat(rawdir, "fifo", 0600) == 0);
    fifo_owned = 1;
    REQUIRE(gs_native_open_existing(parent, BYTES("fifo"), GS_NATIVE_READ_ONLY, &reopened, &error) == GS_NATIVE_INVALID);
    REQUIRE(reopened == 0);

    /* Real short pwrite, not an adapter mock: RLIMIT_FSIZE limits the first
     * transfer to four bytes; another write makes zero progress with EFBIG. */
    REQUIRE(gs_native_truncate(a, 0, &error) == GS_NATIVE_OK);
    REQUIRE(getrlimit(RLIMIT_FSIZE, &original_limit) == 0);
    REQUIRE(original_limit.rlim_max == RLIM_INFINITY || original_limit.rlim_max >= 4);
    struct sigaction ignore;
    memset(&ignore, 0, sizeof(ignore));
    ignore.sa_handler = SIG_IGN;
    REQUIRE(sigemptyset(&ignore.sa_mask) == 0);
    REQUIRE(sigaction(SIGXFSZ, &ignore, &original_signal) == 0);
    signal_changed = 1;
    struct rlimit limited = original_limit;
    limited.rlim_cur = 4;
    REQUIRE(setrlimit(RLIMIT_FSIZE, &limited) == 0);
    limit_changed = 1;
    REQUIRE(gs_native_pwrite(a, BYTES("12345678"), 0, &actual, &error) == GS_NATIVE_OK && actual == 4);
    REQUIRE(gs_native_pwrite(a, BYTES("5"), 4, &actual, &error) == GS_NATIVE_RANGE && actual == 0);
    REQUIRE(error.platform_code == EFBIG);
    REQUIRE(setrlimit(RLIMIT_FSIZE, &original_limit) == 0);
    limit_changed = 0;
    REQUIRE(sigaction(SIGXFSZ, &original_signal, NULL) == 0);
    signal_changed = 0;
    REQUIRE(gs_native_file_sync(a, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_directory_sync(parent, &error) == GS_NATIVE_OK);

    REQUIRE(gs_native_open_existing(parent, BYTES("a"), GS_NATIVE_READ_WRITE, &second, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_file_identity(second, &second_identity, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_file_identity(a, &first_identity, &error) == GS_NATIVE_OK);
    REQUIRE(first_identity.volume == second_identity.volume && first_identity.file_low == second_identity.file_low);
    REQUIRE(gs_native_lock_shared(a, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_lock_shared(second, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_lock_exclusive(a, &error) == GS_NATIVE_BUSY);
    REQUIRE(gs_native_unlock(second, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_unlock(a, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_lock_exclusive(a, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_lock_shared(second, &error) == GS_NATIVE_BUSY);
    REQUIRE(gs_native_lock_exclusive(second, &error) == GS_NATIVE_BUSY);
    pid_t child = fork();
    REQUIRE(child >= 0);
    if (child == 0) {
        char *arguments[] = {argv[0], "--locked-child", directory, NULL};
        execv(argv[0], arguments);
        _exit(127);
    }
    int child_status;
    REQUIRE(waitpid(child, &child_status, 0) == child);
    REQUIRE(WIFEXITED(child_status) && WEXITSTATUS(child_status) == 0);
    REQUIRE(gs_native_unlock(a, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_lock_exclusive(second, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_unlock(second, &error) == GS_NATIVE_OK);
    gs_native_handle stale = second;
    REQUIRE(gs_native_close(&second, &error) == GS_NATIVE_OK && second == 0);
    REQUIRE(gs_native_file_identity(stale, &second_identity, &error) == GS_NATIVE_INVALID);

    REQUIRE(gs_native_create_exclusive(parent, BYTES("b"), &b, &error) == GS_NATIVE_OK);
    b_owned = 1;
    REQUIRE(gs_native_pwrite(b, BYTES("replacement"), 0, &actual, &error) == GS_NATIVE_OK && actual == 11);
    REQUIRE(gs_native_file_identity(b, &replacement_identity, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_atomic_publish_no_replace(parent, BYTES("b"), BYTES("a"), &error) == GS_NATIVE_EXISTS);
    REQUIRE(gs_native_file_identity(a, &second_identity, &error) == GS_NATIVE_OK && second_identity.size == 4);
    REQUIRE(gs_native_atomic_publish_no_replace(parent, BYTES("b"), BYTES("c"), &error) == GS_NATIVE_OK);
    b_owned = 0;
    c_owned = 1;
    REQUIRE(gs_native_atomic_replace(parent, BYTES("c"), BYTES("a"), &error) == GS_NATIVE_OK);
    c_owned = 0;
    REQUIRE(gs_native_directory_sync(parent, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_open_existing(parent, BYTES("a"), GS_NATIVE_READ_ONLY, &reopened, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_file_identity(reopened, &second_identity, &error) == GS_NATIVE_OK);
    REQUIRE(second_identity.size == 11 && second_identity.file_low == replacement_identity.file_low &&
            second_identity.volume == replacement_identity.volume);
    REQUIRE(gs_native_pwrite(reopened, BYTES("x"), 0, &actual, &error) == GS_NATIVE_IO && actual == 0 && error.platform_code == EBADF);
    REQUIRE(gs_native_secure_temp_create(parent, temp_name, sizeof(temp_name), &temp_length, &temp, &error) == GS_NATIVE_OK);
    temp_owned = 1;
    REQUIRE(temp_length == GS_NATIVE_TEMP_NAME_BYTES && memcmp(temp_name, ".gs-temp-", 9) == 0);
    REQUIRE(gs_native_file_identity(temp, &second_identity, &error) == GS_NATIVE_OK && second_identity.link_count == 1);
    REQUIRE(gs_native_random_bytes(buffer, sizeof(buffer), &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_monotonic_clock(&first_clock, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_monotonic_clock(&last_clock, &error) == GS_NATIVE_OK && last_clock >= first_clock);
    int64_t utc;
    REQUIRE(gs_native_utc_clock(&utc, &error) == GS_NATIVE_OK);
    REQUIRE(utc >= INT64_C(-62135596800000000) && utc <= INT64_C(253402300799999999));
    REQUIRE(gs_native_utc_clock(NULL, &error) == GS_NATIVE_INVALID);

    REQUIRE(gs_native_cancel_token_create(&token, &error) == GS_NATIVE_OK);
    REQUIRE(gs_native_memory_stats(&native_stats, &error) == GS_NATIVE_OK);
    REQUIRE(native_stats.live_tokens == 1 && native_stats.retained_bytes ==
        native_plan.retained_after_bytes + gs_native_cancel_token_required());
    REQUIRE(gs_native_cancel_generation(token, &generation, &error) == GS_NATIVE_OK && generation == 1);
    REQUIRE(gs_native_cancel_poll(token, &requested, &error) == GS_NATIVE_OK && requested == 0);
    struct requester request = {token, generation, 0, 0};
    pthread_t thread;
    REQUIRE(pthread_create(&thread, NULL, request_cancel, &request) == 0);
    int joined = pthread_join(thread, NULL);
    if (joined != 0) {
        /* No token can be destroyed without requester quiescence. A join
         * failure is fatal host-lifetime failure, not a passing cleanup. */
        fprintf(stderr, "pthread_join failed: %d\n", joined);
        _exit(1);
    }
    REQUIRE(request.identity != 0 && request.identity != gs_native_thread_identity());
    REQUIRE(request.owner_status == GS_NATIVE_WRONG_THREAD);
    REQUIRE(gs_native_cancel_poll(token, &requested, &error) == GS_NATIVE_OK && requested == 1);
    REQUIRE(gs_native_cancel_reset(token, &generation, &error) == GS_NATIVE_OK && generation == 2);
    gs_native_cancel_request(token, 1);
    gs_native_cancel_request(token, 0);
    gs_native_cancel_request(token, 3);
    REQUIRE(gs_native_cancel_poll(token, &requested, &error) == GS_NATIVE_OK && requested == 0);
    request.generation = generation;
    REQUIRE(pthread_create(&thread, NULL, request_cancel, &request) == 0);
    joined = pthread_join(thread, NULL);
    if (joined != 0) {
        fprintf(stderr, "pthread_join failed: %d\n", joined);
        _exit(1);
    }
    gs_native_cancel_request(token, 1);
    REQUIRE(gs_native_cancel_poll(token, &requested, &error) == GS_NATIVE_OK && requested == 1);
    REQUIRE(gs_native_cancel_token_destroy(&token, &error) == GS_NATIVE_OK && token == NULL);
    REQUIRE(gs_native_memory_stats(&native_stats, &error) == GS_NATIVE_OK && native_stats.live_tokens == 0);
cleanup:
    if (limit_changed && setrlimit(RLIMIT_FSIZE, &original_limit) != 0) failed = 1;
    if (signal_changed && sigaction(SIGXFSZ, &original_signal, NULL) != 0) failed = 1;
    if (token != NULL && gs_native_cancel_token_destroy(&token, &error) != GS_NATIVE_OK) failed = 1;
    if (reopened != 0 && gs_native_close(&reopened, &error) != GS_NATIVE_OK) failed = 1;
    if (temp != 0 && gs_native_close(&temp, &error) != GS_NATIVE_OK) failed = 1;
    if (b != 0 && gs_native_close(&b, &error) != GS_NATIVE_OK) failed = 1;
    if (second != 0 && gs_native_close(&second, &error) != GS_NATIVE_OK) failed = 1;
    if (a != 0 && gs_native_close(&a, &error) != GS_NATIVE_OK) failed = 1;
    if (temp_owned && gs_native_unlink(parent, temp_name, temp_length, &error) != GS_NATIVE_OK) failed = 1;
    if (b_owned && gs_native_unlink(parent, BYTES("b"), &error) != GS_NATIVE_OK) failed = 1;
    if (c_owned && gs_native_unlink(parent, BYTES("c"), &error) != GS_NATIVE_OK) failed = 1;
    if (a_owned && gs_native_unlink(parent, BYTES("a"), &error) != GS_NATIVE_OK) failed = 1;
    if (symlink_owned && gs_native_unlink(parent, BYTES("sym"), &error) != GS_NATIVE_OK) failed = 1;
    if (alias_owned && gs_native_unlink(parent, BYTES("alias"), &error) != GS_NATIVE_OK) failed = 1;
    if (fifo_owned && gs_native_unlink(parent, BYTES("fifo"), &error) != GS_NATIVE_OK) failed = 1;
    if (parent != 0 && gs_native_close(&parent, &error) != GS_NATIVE_OK) failed = 1;
    if (rawdir >= 0 && close(rawdir) != 0) failed = 1;
    if (initialized && gs_native_shutdown(&error) != GS_NATIVE_OK) failed = 1;
    if (directory_owned && rmdir(directory) != 0) failed = 1;
    if (!failed) puts("native Linux primitives and cross-thread cancellation passed (not power-loss qualification)");
    return failed;
}
