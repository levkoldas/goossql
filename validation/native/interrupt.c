#define _GNU_SOURCE
/* Deliberately no _FILE_OFFSET_BITS: export both the ordinary and *64 names.
 * platform/linux/io.c defines it to 64; glibc redirects its actual transfers to
 * pread64/pwrite64/ftruncate64. Interpose libc, not gs_native_* (which can be
 * statically linked into the application).
 *
 * Primary contracts:
 * https://man7.org/linux/man-pages/man3/dlsym.3.html (RTLD_NEXT and dlerror)
 * https://man7.org/linux/man-pages/man3/errno.3.html (preserve caller errno)
 * https://man7.org/linux/man-pages/man5/proc_pid_fd.5.html (actual fd targets)
 * https://man7.org/linux/man-pages/man2/_exit.2.html (process exit, not power loss)
 * https://man7.org/linux/man-pages/man2/fsync.2.html (sync EIO and directory sync)
 * https://sqlite.org/testing.html#crash_testing (enumerating interruption
 * points; unlike its power-loss VFS, this monitor never damages cached data)
 *
 * A cut is recorded before _exit(86), without application cleanup or stdio
 * flushing. Kernel caches survive: this is strictly process-interruption
 * evidence. A post-success sync EIO models uncertain completion, never rollback.
 * Monitor failures exit 87 instead of silently losing evidence.
 */
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

#if !defined(__linux__) || __SIZEOF_POINTER__ != 8
#error "The boundary monitor requires 64-bit Linux syscall argument conventions"
#endif
_Static_assert(sizeof(off_t) == 8 && sizeof(off64_t) == 8, "64-bit file offsets required");

static ssize_t (*next_pread)(int, void *, size_t, off_t);
static ssize_t (*next_pread64)(int, void *, size_t, off64_t);
static ssize_t (*next_pwrite)(int, const void *, size_t, off_t);
static ssize_t (*next_pwrite64)(int, const void *, size_t, off64_t);
static int (*next_fsync)(int);
static int (*next_fdatasync)(int);
static int (*next_ftruncate)(int, off_t);
static int (*next_ftruncate64)(int, off64_t);
static int (*next_renameat)(int, const char *, int, const char *);
static int (*next_renameat2)(int, const char *, int, const char *, unsigned int);
static int (*next_unlinkat)(int, const char *, int);
static int (*next_close)(int);

static pthread_once_t initialized = PTHREAD_ONCE_INIT;
static pthread_mutex_t trace_lock = PTHREAD_MUTEX_INITIALIZER;
static _Thread_local unsigned monitor_depth;
static int trace_fd = -1;
static char root[PATH_MAX];
static size_t root_length;
static uint64_t event_count, cut_event, fail_sync_event, short_write_event;
static int cut_before;

static _Noreturn void instrumentation_error(void)
{
    /* Constant, bounded diagnostics, independent of the possibly broken trace. */
    static const char message[] = "native boundary instrumentation error\n";
    (void)syscall(SYS_write, STDERR_FILENO, message, sizeof(message) - 1);
    _exit(87);
}

static uint64_t number(const char *text, int allow_zero)
{
    uint64_t value = 0;
    if (text == NULL || text[0] == '\0')
        instrumentation_error();
    for (size_t i = 0; i < 21; ++i) {
        unsigned char byte = (unsigned char)text[i];
        if (byte == '\0') {
            if (!allow_zero && value == 0)
                instrumentation_error();
            return value;
        }
        if (byte < '0' || byte > '9' || value > (UINT64_MAX - (byte - '0')) / 10)
            instrumentation_error();
        value = value * 10 + byte - '0';
    }
    instrumentation_error();
}

static void *symbol(const char *name)
{
    (void)dlerror();
    void *address = dlsym(RTLD_NEXT, name);
    const char *error = dlerror();
    if (error != NULL || address == NULL)
        instrumentation_error();
    return address;
}

static void initialize(void)
{
    ++monitor_depth;
    /* POSIX specifies conversion of dlsym's object pointer to function pointer.
     * memcpy avoids incompatible-pointer lvalues and aliasing violations. */
#define RESOLVE(name) do { \
    void *address = symbol(#name); \
    _Static_assert(sizeof(next_##name) == sizeof(address), "POSIX function pointer ABI"); \
    memcpy(&next_##name, &address, sizeof(address)); \
} while (0)
    RESOLVE(pread);
    RESOLVE(pread64);
    RESOLVE(pwrite);
    RESOLVE(pwrite64);
    RESOLVE(fsync);
    RESOLVE(fdatasync);
    RESOLVE(ftruncate);
    RESOLVE(ftruncate64);
    RESOLVE(renameat);
    RESOLVE(renameat2);
    RESOLVE(unlinkat);
    RESOLVE(close);
#undef RESOLVE
    const char *fd_text = getenv("GS_BOUNDARY_FD");
    const char *root_text = getenv("GS_BOUNDARY_ROOT");
    const char *cut_text = getenv("GS_BOUNDARY_CUT");
    const char *edge = getenv("GS_BOUNDARY_EDGE");
    const char *fail_text = getenv("GS_BOUNDARY_FAIL_SYNC");
    const char *short_text = getenv("GS_BOUNDARY_SHORT_WRITE");
    if (fd_text != NULL || root_text != NULL || cut_text != NULL || edge != NULL ||
        fail_text != NULL || short_text != NULL) {
        uint64_t fd = number(fd_text, 1);
        if (fd > INT_MAX || root_text == NULL || root_text[0] != '/')
            instrumentation_error();
        root_length = strnlen(root_text, sizeof(root));
        /* Require the canonical owned case prefix, never '/' or a lexical alias. */
        if (root_length < 2 || root_length >= sizeof(root) || root_text[root_length - 1] == '/')
            instrumentation_error();
        for (size_t i = 1; i < root_length; ++i) {
            if (root_text[i] == '/' && root_text[i - 1] == '/')
                instrumentation_error();
            if (root_text[i] == '.' && root_text[i - 1] == '/' &&
                (root_text[i + 1] == '/' || root_text[i + 1] == '\0' ||
                 (root_text[i + 1] == '.' &&
                  (root_text[i + 2] == '/' || root_text[i + 2] == '\0'))))
                instrumentation_error();
        }
        memcpy(root, root_text, root_length + 1);
        trace_fd = (int)fd;
        int flags = fcntl(trace_fd, F_GETFL);
        if (flags < 0 || (flags & O_ACCMODE) == O_RDONLY || (flags & O_NONBLOCK) != 0)
            instrumentation_error();
        if (cut_text != NULL)
            cut_event = number(cut_text, 0);
        if (fail_text != NULL)
            fail_sync_event = number(fail_text, 0);
        if (short_text != NULL) {
            short_write_event = number(short_text, 0);
            if (short_write_event == UINT64_MAX)
                instrumentation_error();
        }
        if (edge != NULL) {
            if (strcmp(edge, "before") == 0)
                cut_before = 1;
            else if (strcmp(edge, "after") != 0)
                instrumentation_error();
        }
    }
    --monitor_depth;
}

static void ensure_initialized(void)
{
    if (pthread_once(&initialized, initialize) != 0)
        instrumentation_error();
}

/* Every logger frame is bounded and contains metadata only, never names, SQL,
 * or file payload. One raw write keeps each record indivisible for pipe traces
 * (well below PIPE_BUF); short writes and EINTR are evidence failures. */
struct line {
    char bytes[384];
    size_t length;
};

static void text(struct line *line, const char *value)
{
    while (*value != '\0') {
        if (line->length == sizeof(line->bytes))
            instrumentation_error();
        line->bytes[line->length++] = *value++;
    }
}

static void unsigned_number(struct line *line, uint64_t value)
{
    char digits[20];
    size_t length = 0;
    do {
        digits[length++] = (char)('0' + value % 10);
        value /= 10;
    } while (value != 0);
    while (length != 0) {
        if (line->length == sizeof(line->bytes))
            instrumentation_error();
        line->bytes[line->length++] = digits[--length];
    }
}

static void signed_number(struct line *line, int64_t value)
{
    if (value < 0) {
        text(line, "-");
        unsigned_number(line, (uint64_t)(-(value + 1)) + 1);
    } else {
        unsigned_number(line, (uint64_t)value);
    }
}

static void emit(uint64_t event, int before, const char *operation, int fd,
    int64_t offset, uint64_t length, int64_t result, int failure)
{
    struct line line = {.length = 0};
    text(&line, "{\"event\":");
    unsigned_number(&line, event);
    text(&line, before ? ",\"edge\":\"before\",\"operation\":\"" : ",\"edge\":\"after\",\"operation\":\"");
    text(&line, operation);
    text(&line, "\",\"fd\":");
    signed_number(&line, fd);
    text(&line, ",\"offset\":");
    signed_number(&line, offset);
    text(&line, ",\"length\":");
    unsigned_number(&line, length);
    if (before) {
        text(&line, ",\"result\":null,\"errno\":null}\n");
    } else {
        text(&line, ",\"result\":");
        signed_number(&line, result);
        text(&line, ",\"errno\":");
        signed_number(&line, failure);
        text(&line, "}\n");
    }
    if (syscall(SYS_write, trace_fd, line.bytes, line.length) != (long)line.length)
        instrumentation_error();
    if (event == cut_event && before == cut_before)
        _exit(86);
}

static int under_root(const char *path, size_t length)
{
    return length >= root_length && memcmp(path, root, root_length) == 0 &&
        (length == root_length || path[root_length] == '/' ||
         (length == root_length + sizeof(" (deleted)") - 1 &&
          memcmp(path + root_length, " (deleted)", sizeof(" (deleted)") - 1) == 0));
}

static int target_fd(int fd)
{
    if (fd == trace_fd || fd < 0)
        return 0;
    struct line name = {.length = 0};
    text(&name, "/proc/self/fd/");
    unsigned_number(&name, (unsigned)fd);
    if (name.length == sizeof(name.bytes))
        instrumentation_error();
    name.bytes[name.length] = '\0';
    char path[PATH_MAX];
    long length = syscall(SYS_readlinkat, AT_FDCWD, name.bytes, path, sizeof(path));
    if (length < 0) {
        if (errno == ENOENT || errno == EBADF)
            return 0;
        instrumentation_error();
    }
    if ((size_t)length == sizeof(path))
        instrumentation_error();
    return under_root(path, (size_t)length);
}

static int target_cwd(void)
{
    char path[PATH_MAX];
    long length = syscall(SYS_readlinkat, AT_FDCWD, "/proc/self/cwd", path, sizeof(path));
    if (length < 0 || (size_t)length == sizeof(path))
        instrumentation_error();
    return under_root(path, (size_t)length);
}

/* Native IO passes single-component names and real parent descriptors. Resolve
 * a supplied path's parent as well, so AT_FDCWD, absolute names, and nested
 * relative names do not incorrectly inherit an unrelated dirfd's ownership. */
static int target_parent(int fd, const char *path)
{
    size_t length = strnlen(path, PATH_MAX);
    if (length == PATH_MAX)
        instrumentation_error();
    size_t slash = length;
    while (slash != 0 && path[slash - 1] != '/')
        --slash;
    if (slash == 0)
        return fd == AT_FDCWD ? target_cwd() : target_fd(fd);
    char parent[PATH_MAX];
    memcpy(parent, path, slash);
    parent[slash] = '\0';
    int opened = (int)syscall(SYS_openat, fd, parent, O_PATH | O_DIRECTORY | O_CLOEXEC, 0);
    if (opened < 0) {
        if (errno == ENOENT || errno == ENOTDIR || errno == EBADF || errno == ELOOP)
            return 0;
        instrumentation_error();
    }
    int target = target_fd(opened);
    if (syscall(SYS_close, opened) != 0)
        instrumentation_error();
    return target;
}

static uint64_t begin(const char *operation, int fd, int other_fd,
    const char *path, const char *other_path, int64_t offset, uint64_t length)
{
    if (trace_fd < 0)
        return 0;
    ++monitor_depth;
    int target = path == NULL ? target_fd(fd) : target_parent(fd, path);
    if (!target && other_path != NULL)
        target = target_parent(other_fd, other_path);
    uint64_t event = 0;
    if (target) {
        if (pthread_mutex_lock(&trace_lock) != 0)
            instrumentation_error();
        if (event_count == UINT64_MAX)
            instrumentation_error();
        event = ++event_count;
        emit(event, 1, operation, fd, offset, length, 0, 0);
        if (pthread_mutex_unlock(&trace_lock) != 0)
            instrumentation_error();
    }
    --monitor_depth;
    return event;
}

static void finish(uint64_t event, const char *operation, int fd,
    int64_t offset, uint64_t length, int64_t result, int failure)
{
    if (event == 0)
        return;
    ++monitor_depth;
    if (pthread_mutex_lock(&trace_lock) != 0)
        instrumentation_error();
    emit(event, 0, operation, fd, offset, length, result, failure);
    if (pthread_mutex_unlock(&trace_lock) != 0)
        instrumentation_error();
    --monitor_depth;
}

/* Only monitor-internal recursion takes raw syscalls. The actual libc call is
 * outside the guard: real application operations are never hidden by it.
 * Preserve the errno observed immediately after libc, including on success;
 * JSON errno is zero on success because errno then has no semantic meaning. */
#define WRAP_TRANSFER(name, buffer_type, offset_type, syscall_name, write_call) \
ssize_t name(int fd, buffer_type buffer, size_t length, offset_type offset) \
{ \
    if (monitor_depth != 0) \
        return (ssize_t)syscall(syscall_name, fd, buffer, length, offset); \
    int saved = errno; \
    ensure_initialized(); \
    uint64_t event = begin(#name, fd, -1, NULL, NULL, offset, length); \
    errno = saved; \
    ssize_t result; \
    if (write_call && short_write_event != 0 && event == short_write_event) { \
        if (length < 2) instrumentation_error(); \
        result = next_##name(fd, buffer, length / 2, offset); \
        if (result != (ssize_t)(length / 2)) instrumentation_error(); \
    } else if (write_call && short_write_event != 0 && event == short_write_event + 1) { \
        errno = ENOSPC; result = -1; \
    } else { \
        result = next_##name(fd, buffer, length, offset); \
    } \
    saved = errno; \
    finish(event, #name, fd, offset, length, result, result < 0 ? saved : 0); \
    errno = saved; \
    return result; \
}
WRAP_TRANSFER(pread, void *, off_t, SYS_pread64, 0)
WRAP_TRANSFER(pread64, void *, off64_t, SYS_pread64, 0)
WRAP_TRANSFER(pwrite, const void *, off_t, SYS_pwrite64, 1)
WRAP_TRANSFER(pwrite64, const void *, off64_t, SYS_pwrite64, 1)
#undef WRAP_TRANSFER

#define WRAP_SYNC(name, syscall_name) \
int name(int fd) \
{ \
    if (monitor_depth != 0) \
        return (int)syscall(syscall_name, fd); \
    int saved = errno; \
    ensure_initialized(); \
    uint64_t event = begin(#name, fd, -1, NULL, NULL, 0, 0); \
    errno = saved; \
    int result = next_##name(fd); \
    saved = errno; \
    if (event != 0 && event == fail_sync_event && result == 0) { \
        result = -1; \
        saved = EIO; \
    } \
    finish(event, #name, fd, 0, 0, result, result < 0 ? saved : 0); \
    errno = saved; \
    return result; \
}
WRAP_SYNC(fsync, SYS_fsync)
WRAP_SYNC(fdatasync, SYS_fdatasync)
#undef WRAP_SYNC

#define WRAP_TRUNCATE(name, offset_type) \
int name(int fd, offset_type length) \
{ \
    if (monitor_depth != 0) \
        return (int)syscall(SYS_ftruncate, fd, length); \
    int saved = errno; \
    ensure_initialized(); \
    uint64_t event = begin(#name, fd, -1, NULL, NULL, length, 0); \
    errno = saved; \
    int result = next_##name(fd, length); \
    saved = errno; \
    finish(event, #name, fd, length, 0, result, result < 0 ? saved : 0); \
    errno = saved; \
    return result; \
}
WRAP_TRUNCATE(ftruncate, off_t)
WRAP_TRUNCATE(ftruncate64, off64_t)
#undef WRAP_TRUNCATE

int renameat(int old_fd, const char *old_path, int new_fd, const char *new_path)
{
    if (monitor_depth != 0)
        return (int)syscall(SYS_renameat, old_fd, old_path, new_fd, new_path);
    int saved = errno;
    ensure_initialized();
    uint64_t event = begin("renameat", old_fd, new_fd, old_path, new_path, 0, 0);
    errno = saved;
    int result = next_renameat(old_fd, old_path, new_fd, new_path);
    saved = errno;
    finish(event, "renameat", old_fd, 0, 0, result, result < 0 ? saved : 0);
    errno = saved;
    return result;
}

int renameat2(int old_fd, const char *old_path, int new_fd, const char *new_path, unsigned int flags)
{
    if (monitor_depth != 0)
        return (int)syscall(SYS_renameat2, old_fd, old_path, new_fd, new_path, flags);
    int saved = errno;
    ensure_initialized();
    uint64_t event = begin("renameat2", old_fd, new_fd, old_path, new_path, 0, 0);
    errno = saved;
    int result = next_renameat2(old_fd, old_path, new_fd, new_path, flags);
    saved = errno;
    finish(event, "renameat2", old_fd, 0, 0, result, result < 0 ? saved : 0);
    errno = saved;
    return result;
}

int unlinkat(int fd, const char *path, int flags)
{
    if (monitor_depth != 0)
        return (int)syscall(SYS_unlinkat, fd, path, flags);
    int saved = errno;
    ensure_initialized();
    uint64_t event = begin("unlinkat", fd, -1, path, NULL, 0, 0);
    errno = saved;
    int result = next_unlinkat(fd, path, flags);
    saved = errno;
    finish(event, "unlinkat", fd, 0, 0, result, result < 0 ? saved : 0);
    errno = saved;
    return result;
}

int close(int fd)
{
    if (monitor_depth != 0)
        return (int)syscall(SYS_close, fd);
    int saved = errno;
    ensure_initialized();
    uint64_t event = begin("close", fd, -1, NULL, NULL, 0, 0);
    errno = saved;
    int result = next_close(fd);
    saved = errno;
    finish(event, "close", fd, 0, 0, result, result < 0 ? saved : 0);
    errno = saved;
    return result;
}
