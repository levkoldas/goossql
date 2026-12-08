/* Private implementation shared by the Linux and macOS translation units.
 * Feature-test macros and target-specific primitives are supplied before this
 * include. OS errors are returned once, including EINTR; Goose owns I/O loops.
 * References: man7.org linux openat(2), pread(2), fsync(2), rename(2),
 * fcntl_locking(2); Apple fcntl(2), flock(2), sys/stdio.h renameatx_np.
 */
#include "internal.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

_Static_assert(sizeof(off_t) == 8, "native boundary requires 64-bit off_t");

static int32_t posix_error(int code, gs_native_error *error)
{
    int32_t status = GS_NATIVE_IO;
    switch (code) {
    case EEXIST: status = GS_NATIVE_EXISTS; break;
    case ENOENT: status = GS_NATIVE_NOT_FOUND; break;
    case EAGAIN: status = GS_NATIVE_BUSY; break;
    case EINTR: status = GS_NATIVE_INTERRUPTED; break;
    case ENOSYS: case ENOTSUP: status = GS_NATIVE_UNSUPPORTED; break;
    case ENOMEM: status = GS_NATIVE_NOMEM; break;
    case EOVERFLOW: case EFBIG: status = GS_NATIVE_RANGE; break;
    }
    return gs_native_result(error, status, (uint32_t)code);
}

static int32_t posix_component(const uint8_t *name, uint64_t length,
                                char out[NAME_MAX + 1], gs_native_error *error)
{
    int32_t status = gs_native_validate_name(name, length, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (length > NAME_MAX)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    memcpy(out, name, (size_t)length);
    out[length] = 0;
    return GS_NATIVE_OK;
}

static int32_t posix_descriptor(gs_native_handle id, uint32_t kind, int *fd,
                                 gs_native_error *error)
{
    intptr_t value;
    int32_t status = gs_native_lookup(id, kind, &value, error);
    if (status == GS_NATIVE_OK)
        *fd = (int)value;
    return status;
}

static int32_t posix_reject_open(gs_native_handle *out, int fd, int saved,
                                  gs_native_error *error)
{
    gs_native_forget(*out);
    *out = 0;
    int cleanup = close(fd) == 0 ? 0 : errno;
    int32_t status = saved == 0
        ? gs_native_result(error, GS_NATIVE_INVALID, 0) : posix_error(saved, error);
    if (error != NULL)
        error->cleanup_platform_code = (uint32_t)cleanup;
    return status;
}

void gs_native_build_capabilities(gs_native_capabilities *out)
{
    *out = (gs_native_capabilities){
        .abi_revision = GS_NATIVE_ABI_REVISION, .platform = GS_POSIX_PLATFORM,
        .implemented_primitives = GS_NATIVE_CAP_RELATIVE_OPEN | GS_NATIVE_CAP_POSITIONED_IO |
            GS_NATIVE_CAP_FILE_SYNC | GS_NATIVE_CAP_DIRECTORY_SYNC | GS_NATIVE_CAP_NOREPLACE |
            GS_NATIVE_CAP_REPLACE | GS_NATIVE_CAP_LOCKS | GS_NATIVE_CAP_RANDOM |
            GS_POSIX_STRONG_FLUSH_CAP,
        .qualified_primitives = GS_POSIX_QUALIFIED_PRIMITIVES,
        .qualified_durable = GS_POSIX_QUALIFIED_DURABLE
    };
}

int32_t gs_native_directory_durable_qualified(gs_native_handle directory,
                                              uint32_t *qualified,
                                              gs_native_error *error)
{
    int fd;
    if (qualified == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *qualified = 0;
    int32_t status = posix_descriptor(directory, GS_NATIVE_KIND_DIRECTORY, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (GS_POSIX_QUALIFIED_DURABLE == 0)
        return gs_native_result(error, GS_NATIVE_OK, 0);
    return gs_posix_directory_qualified(fd, qualified, error);
}

int32_t gs_native_get_capabilities(gs_native_capabilities *out, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    gs_native_build_capabilities(out);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_open_directory(const uint8_t *path, uint64_t length,
                                 gs_native_handle *out, gs_native_error *error)
{
    char terminated[PATH_MAX];
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *out = 0;
    if (path == NULL || length == 0 || length >= sizeof(terminated))
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    if (memchr(path, 0, (size_t)length) != NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    memcpy(terminated, path, (size_t)length);
    terminated[length] = 0;
    int32_t status = gs_native_reserve(out, error);
    if (status != GS_NATIVE_OK)
        return status;
    int fd = open(terminated, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) {
        int saved = errno;
        gs_native_forget(*out);
        *out = 0;
        return posix_error(saved, error);
    }
    gs_native_activate(*out, fd, GS_NATIVE_KIND_DIRECTORY);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

/* Descriptor-relative namespace operations use one NAME_MAX + 1 byte component
 * stack buffer, O(length) validation, and no auxiliary heap. Reservation precedes
 * mkdir so a registry admission failure cannot leave a namespace artifact.
 * The caller holds its namespace lock across mkdir/open/rollback: POSIX has no
 * atomic mkdir-and-open operation. Never adopt an already existing directory. */
static int32_t posix_child_directory(gs_native_handle directory, const uint8_t *name,
    uint64_t length, int create, gs_native_handle *out, gs_native_error *error)
{
    int parent;
    char component[NAME_MAX + 1];
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *out = 0;
    int32_t status = posix_descriptor(directory, GS_NATIVE_KIND_DIRECTORY, &parent, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = posix_component(name, length, component, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = gs_native_reserve(out, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (create && mkdirat(parent, component, 0700) != 0) {
        int saved = errno;
        gs_native_forget(*out);
        *out = 0;
        return posix_error(saved, error);
    }
    int fd = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    int saved = fd < 0 ? errno : 0;
    if (fd >= 0 && create && fchmod(fd, 0700) != 0)
        saved = errno;
    if (saved != 0) {
        int cleanup = 0;
        if (fd >= 0 && close(fd) != 0)
            cleanup = errno;
        if (create && unlinkat(parent, component, AT_REMOVEDIR) != 0 && cleanup == 0)
            cleanup = errno;
        gs_native_forget(*out);
        *out = 0;
        status = posix_error(saved, error);
        if (error != NULL)
            error->cleanup_platform_code = (uint32_t)cleanup;
        return status;
    }
    gs_native_activate(*out, fd, GS_NATIVE_KIND_DIRECTORY);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_create_private_directory(gs_native_handle directory, const uint8_t *name,
    uint64_t length, gs_native_handle *out, gs_native_error *error)
{
    return posix_child_directory(directory, name, length, 1, out, error);
}

int32_t gs_native_open_child_directory(gs_native_handle directory, const uint8_t *name,
    uint64_t length, gs_native_handle *out, gs_native_error *error)
{
    return posix_child_directory(directory, name, length, 0, out, error);
}

int32_t gs_native_remove_directory(gs_native_handle directory, const uint8_t *name,
    uint64_t length, gs_native_error *error)
{
    int parent;
    char component[NAME_MAX + 1];
    int32_t status = posix_descriptor(directory, GS_NATIVE_KIND_DIRECTORY, &parent, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = posix_component(name, length, component, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (unlinkat(parent, component, AT_REMOVEDIR) != 0)
        return posix_error(errno, error);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

/* The retained descriptor and opaque cursor jointly own one enumeration.
 * Zero restarts it; no DIR/readdir allocation or pathname reopening is used.
 * Target helpers document their fixed raw-entry stacks. This wrapper adds
 * sizeof(struct stat) bytes only when the filesystem reports DT_UNKNOWN.
 * Names are returned as native UTF-8 bytes without locale conversion; POSIX
 * permits arbitrary non-NUL filename bytes, which are preserved verbatim. */
int32_t gs_native_directory_next(gs_native_handle directory, uint64_t *cursor,
    uint8_t *name, uint64_t capacity, uint64_t *length, uint32_t *kind,
    gs_native_error *error)
{
    int fd;
    if (length != NULL)
        *length = 0;
    if (kind != NULL)
        *kind = 0;
    if (cursor == NULL || name == NULL || length == NULL || kind == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    if (capacity < 1024)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    int32_t status = posix_descriptor(directory, GS_NATIVE_KIND_DIRECTORY, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    unsigned char type;
    uint64_t count = 0;
    if (gs_posix_directory_entry(fd, cursor, name, capacity, &count, &type) != 0)
        return posix_error(errno, error);
    if (count == 0)
        return gs_native_result(error, GS_NATIVE_OK, 0);
    uint32_t entry_kind = type == DT_REG ? 1 : type == DT_DIR ? 2 : 3;
    if (type == DT_UNKNOWN) {
        struct stat info;
        if (fstatat(fd, (const char *)name, &info, AT_SYMLINK_NOFOLLOW) != 0)
            return posix_error(errno, error);
        entry_kind = S_ISREG(info.st_mode) ? 1 : S_ISDIR(info.st_mode) ? 2 : 3;
    }
    *length = count;
    *kind = entry_kind;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_process_identity(uint64_t *pid, uint64_t *birth_high,
    uint64_t *birth_low, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (pid == NULL || birth_high == NULL || birth_low == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    uint64_t high, low;
    status = gs_posix_process_birth(&high, &low, error);
    if (status != GS_NATIVE_OK)
        return status;
    *pid = (uint64_t)getpid();
    *birth_high = high;
    *birth_low = low;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

static int32_t posix_open(gs_native_handle directory, const uint8_t *name,
    uint64_t length, uint32_t access, int create, gs_native_handle *out,
    gs_native_error *error)
{
    int parent;
    char component[NAME_MAX + 1];
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *out = 0;
    if (access != GS_NATIVE_READ_ONLY && access != GS_NATIVE_READ_WRITE)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    int32_t status = posix_descriptor(directory, GS_NATIVE_KIND_DIRECTORY, &parent, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = posix_component(name, length, component, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = gs_native_reserve(out, error);
    if (status != GS_NATIVE_OK)
        return status;
    int flags = (access == GS_NATIVE_READ_WRITE ? O_RDWR : O_RDONLY) |
        O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK;
    if (create)
        flags |= O_CREAT | O_EXCL;
    int fd = openat(parent, component, flags, 0600);
    if (fd < 0) {
        int saved = errno;
        gs_native_forget(*out);
        *out = 0;
        return posix_error(saved, error);
    }
    struct stat info;
    if (fstat(fd, &info) != 0)
        return posix_reject_open(out, fd, errno, error);
    if (!S_ISREG(info.st_mode))
        return posix_reject_open(out, fd, 0, error);
    gs_native_activate(*out, fd, GS_NATIVE_KIND_FILE);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_open_existing(gs_native_handle directory, const uint8_t *name,
    uint64_t length, uint32_t access, gs_native_handle *out, gs_native_error *error)
{
    return posix_open(directory, name, length, access, 0, out, error);
}

int32_t gs_native_create_exclusive(gs_native_handle directory, const uint8_t *name,
    uint64_t length, gs_native_handle *out, gs_native_error *error)
{
    return posix_open(directory, name, length, GS_NATIVE_READ_WRITE, 1, out, error);
}

int32_t gs_native_close(gs_native_handle *handle, gs_native_error *error)
{
    int fd;
    if (handle == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    int32_t status = posix_descriptor(*handle, 0, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    gs_native_forget(*handle);
    *handle = 0;
    /* Linux releases the descriptor even for EINTR. Never retry a descriptor
     * which another library might have acquired. macOS close-error lifetime
     * remains part of its unverified qualification, not a retry fallback. */
    if (close(fd) != 0)
        return posix_error(errno, error);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

static int32_t posix_io_arguments(gs_native_handle file, const void *buffer,
    uint64_t length, uint64_t offset, uint64_t *actual, int *fd, gs_native_error *error)
{
    if (actual == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *actual = 0;
    if ((buffer == NULL && length != 0) || length > SIZE_MAX || offset > INT64_MAX ||
        length > (uint64_t)INT64_MAX - offset)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    return posix_descriptor(file, GS_NATIVE_KIND_FILE, fd, error);
}

int32_t gs_native_pread(gs_native_handle file, uint8_t *buffer, uint64_t length,
                        uint64_t offset, uint64_t *actual, gs_native_error *error)
{
    int fd;
    int32_t status = posix_io_arguments(file, buffer, length, offset, actual, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    size_t count = length > (uint64_t)SSIZE_MAX ? (size_t)SSIZE_MAX : (size_t)length;
    ssize_t result = pread(fd, buffer, count, (off_t)offset);
    if (result < 0)
        return posix_error(errno, error);
    *actual = (uint64_t)result;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_pwrite(gs_native_handle file, const uint8_t *buffer, uint64_t length,
                         uint64_t offset, uint64_t *actual, gs_native_error *error)
{
    int fd;
    int32_t status = posix_io_arguments(file, buffer, length, offset, actual, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    size_t count = length > (uint64_t)SSIZE_MAX ? (size_t)SSIZE_MAX : (size_t)length;
    ssize_t result = pwrite(fd, buffer, count, (off_t)offset);
    if (result < 0)
        return posix_error(errno, error);
    *actual = (uint64_t)result;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_truncate(gs_native_handle file, uint64_t size, gs_native_error *error)
{
    int fd;
    int32_t status = posix_descriptor(file, GS_NATIVE_KIND_FILE, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (size > INT64_MAX)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    if (ftruncate(fd, (off_t)size) != 0)
        return posix_error(errno, error);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_file_sync(gs_native_handle file, gs_native_error *error)
{
    int fd;
    int32_t status = posix_descriptor(file, GS_NATIVE_KIND_FILE, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (gs_posix_sync_file(fd) != 0)
        return posix_error(errno, error);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_directory_sync(gs_native_handle directory, gs_native_error *error)
{
    int fd;
    int32_t status = posix_descriptor(directory, GS_NATIVE_KIND_DIRECTORY, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (fsync(fd) != 0)
        return posix_error(errno, error);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

static int32_t posix_rename(gs_native_handle directory, const uint8_t *source,
    uint64_t source_length, const uint8_t *destination, uint64_t destination_length,
    int replace, gs_native_error *error)
{
    int fd;
    char old_name[NAME_MAX + 1], new_name[NAME_MAX + 1];
    int32_t status = posix_descriptor(directory, GS_NATIVE_KIND_DIRECTORY, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = posix_component(source, source_length, old_name, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = posix_component(destination, destination_length, new_name, error);
    if (status != GS_NATIVE_OK)
        return status;
    int result = replace ? renameat(fd, old_name, fd, new_name)
        : gs_posix_rename_no_replace(fd, old_name, new_name);
    if (result != 0)
        return posix_error(errno, error);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_atomic_publish_no_replace(gs_native_handle directory,
    const uint8_t *source, uint64_t source_length, const uint8_t *destination,
    uint64_t destination_length, gs_native_error *error)
{
    return posix_rename(directory, source, source_length, destination, destination_length, 0, error);
}

int32_t gs_native_atomic_replace(gs_native_handle directory,
    const uint8_t *source, uint64_t source_length, const uint8_t *destination,
    uint64_t destination_length, gs_native_error *error)
{
    return posix_rename(directory, source, source_length, destination, destination_length, 1, error);
}

int32_t gs_native_unlink(gs_native_handle directory, const uint8_t *name,
                          uint64_t length, gs_native_error *error)
{
    int fd;
    char component[NAME_MAX + 1];
    int32_t status = posix_descriptor(directory, GS_NATIVE_KIND_DIRECTORY, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = posix_component(name, length, component, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (unlinkat(fd, component, 0) != 0)
        return posix_error(errno, error);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_file_identity(gs_native_handle file, gs_native_file_info *out,
                                gs_native_error *error)
{
    int fd;
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    int32_t status = posix_descriptor(file, 0, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    struct stat info;
    if (fstat(fd, &info) != 0)
        return posix_error(errno, error);
    if (info.st_size < 0)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    out->volume = (uint64_t)info.st_dev;
    out->file_high = 0;
    out->file_low = (uint64_t)info.st_ino;
    out->link_count = (uint64_t)info.st_nlink;
    out->size = (uint64_t)info.st_size;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

static int32_t posix_lock(gs_native_handle file, int mode, gs_native_error *error)
{
    int fd;
    int32_t status = posix_descriptor(file, GS_NATIVE_KIND_FILE, &fd, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (gs_posix_lock(fd, mode) != 0) {
        int saved = errno;
        if (saved == EACCES)
            return gs_native_result(error, GS_NATIVE_BUSY, (uint32_t)saved);
        return posix_error(saved, error);
    }
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_lock_shared(gs_native_handle file, gs_native_error *error)
{
    return posix_lock(file, 1, error);
}

int32_t gs_native_lock_exclusive(gs_native_handle file, gs_native_error *error)
{
    return posix_lock(file, 2, error);
}

int32_t gs_native_unlock(gs_native_handle file, gs_native_error *error)
{
    return posix_lock(file, 0, error);
}

int32_t gs_native_monotonic_clock(uint64_t *nanoseconds, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (nanoseconds == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    struct timespec stamp;
    if (clock_gettime(CLOCK_MONOTONIC, &stamp) != 0)
        return posix_error(errno, error);
    if (stamp.tv_sec < 0 || (uint64_t)stamp.tv_sec >
        (UINT64_MAX - (uint64_t)stamp.tv_nsec) / UINT64_C(1000000000))
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    *nanoseconds = (uint64_t)stamp.tv_sec * UINT64_C(1000000000) + (uint64_t)stamp.tv_nsec;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_utc_clock(int64_t *microseconds, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (microseconds == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    struct timespec stamp;
    if (clock_gettime(CLOCK_REALTIME, &stamp) != 0)
        return posix_error(errno, error);
    if (stamp.tv_sec < INT64_C(-62135596800) ||
        stamp.tv_sec > INT64_C(253402300799) ||
        stamp.tv_nsec < 0 || stamp.tv_nsec >= 1000000000)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    *microseconds = (int64_t)stamp.tv_sec * INT64_C(1000000) +
                    (int64_t)stamp.tv_nsec / 1000;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_random_bytes(uint8_t *buffer, uint64_t length, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if ((buffer == NULL && length != 0) || length > SIZE_MAX)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    uint64_t done = 0;
    while (done < length) {
        size_t count = length - done > 256 ? 256 : (size_t)(length - done);
        ssize_t result = gs_posix_random(buffer + done, count);
        if (result < 0)
            return posix_error(errno, error);
        if (result == 0)
            return gs_native_result(error, GS_NATIVE_IO, 0);
        done += (uint64_t)result;
    }
    return gs_native_result(error, GS_NATIVE_OK, 0);
}
