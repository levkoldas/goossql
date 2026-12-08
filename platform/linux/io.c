#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64

#include "../internal.h"
#include <dirent.h>
#include <errno.h>
#include <stddef.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/random.h>
#include <sys/syscall.h>
#include <sys/vfs.h>
#include <unistd.h>

#define GS_POSIX_PLATFORM GS_NATIVE_PLATFORM_LINUX
#define GS_POSIX_STRONG_FLUSH_CAP UINT64_C(0)
#define GS_POSIX_QUALIFIED_PRIMITIVES (GS_NATIVE_CAP_RELATIVE_OPEN | GS_NATIVE_CAP_POSITIONED_IO | \
    GS_NATIVE_CAP_FILE_SYNC | GS_NATIVE_CAP_DIRECTORY_SYNC | GS_NATIVE_CAP_NOREPLACE | \
    GS_NATIVE_CAP_REPLACE | GS_NATIVE_CAP_LOCKS | GS_NATIVE_CAP_RANDOM)
#define GS_POSIX_QUALIFIED_DURABLE UINT32_C(1)

/* No process-lock or link/unlink fallback: an unsupported kernel/filesystem
 * returns its actual error and cannot be used for durable publication. */
static int gs_posix_rename_no_replace(int parent, const char *source, const char *destination)
{
    return renameat2(parent, source, parent, destination, RENAME_NOREPLACE);
}

static int gs_posix_sync_file(int fd)
{
    return fsync(fd);
}

static int gs_posix_lock(int fd, int mode)
{
    struct flock lock = {0};
    lock.l_type = mode == 0 ? F_UNLCK : mode == 1 ? F_RDLCK : F_WRLCK;
    lock.l_whence = SEEK_SET;
    lock.l_start = 0;
    lock.l_len = 0;
    lock.l_pid = 0;
    return fcntl(fd, F_OFD_SETLK, &lock);
}

static ssize_t gs_posix_random(void *buffer, size_t count)
{
    return getrandom(buffer, count, 0);
}

/* getdents64's d_off is an opaque next-entry cookie, never byte arithmetic.
 * One 4096-byte, uint64_t-aligned stack block; no DIR or retained buffer.
 * Each call reads at most a fixed block per returned entry, seeks to that
 * entry's cookie, and discards the remainder. O(entries * 4096) bytes read,
 * O(entries) syscalls, O(1) space for an unchanged directory.
 * ABI: https://man7.org/linux/man-pages/man2/getdents.2.html */
struct gs_linux_dirent64 {
    uint64_t inode;
    int64_t next;
    unsigned short record_length;
    unsigned char type;
    char name[];
};

static int gs_posix_directory_entry(int fd, uint64_t *cursor, uint8_t *name,
    uint64_t capacity, uint64_t *length, unsigned char *type)
{
    union {
        uint64_t alignment;
        unsigned char bytes[4096];
    } block;
    if (*cursor == 0 && lseek(fd, 0, SEEK_SET) < 0)
        return -1;
    *cursor = 1;
    for (;;) {
        ssize_t count = syscall(SYS_getdents64, fd, block.bytes, sizeof(block.bytes));
        if (count < 0)
            return -1;
        if (count == 0)
            return 0;
        for (size_t offset = 0; offset < (size_t)count;) {
            size_t header = offsetof(struct gs_linux_dirent64, name);
            if ((size_t)count - offset <= header) {
                errno = EIO;
                return -1;
            }
            const struct gs_linux_dirent64 *entry =
                (const struct gs_linux_dirent64 *)(block.bytes + offset);
            size_t record = entry->record_length;
            if (record <= header || record > (size_t)count - offset ||
                record % sizeof(uint64_t) != 0) {
                errno = EIO;
                return -1;
            }
            const char *end = memchr(entry->name, 0, record - header);
            if (end == NULL) {
                errno = EIO;
                return -1;
            }
            size_t size = (size_t)(end - entry->name);
            offset += record;
            if (entry->inode == 0 || (size == 1 && entry->name[0] == '.') ||
                (size == 2 && entry->name[0] == '.' && entry->name[1] == '.'))
                continue;
            if (size == 0 || size >= capacity) {
                errno = size == 0 ? EIO : EOVERFLOW;
                return -1;
            }
            if (lseek(fd, (off_t)entry->next, SEEK_SET) < 0)
                return -1;
            memcpy(name, entry->name, size + 1);
            *length = size;
            *type = entry->type;
            return 0;
        }
    }
}

static int32_t gs_posix_process_birth(uint64_t *high, uint64_t *low,
    gs_native_error *error);
static int32_t gs_posix_directory_qualified(int fd, uint32_t *qualified,
    gs_native_error *error);

#include "../posix_io.h"

/* Only local Linux filesystems qualified by process-interruption and KVM/QEMU
 * power-cut testing (ext4: 0xEF53, btrfs: 0x9123683E) are durable-qualified.
 * Network, FUSE, tmpfs, overlayfs, and other filesystems return qualified=0. */
static int32_t gs_posix_directory_qualified(int fd, uint32_t *qualified,
    gs_native_error *error)
{
    struct statfs info;
    if (fstatfs(fd, &info) != 0)
        return posix_error(errno, error);
    uint64_t magic = (uint64_t)info.f_type;
    *qualified = (magic == UINT64_C(0xEF53) || magic == UINT64_C(0x9123683E)) ? 1U : 0U;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

/* Read-only proc descriptors are transient implementation details, never
 * returned handles. Preserve both a read failure and a secondary close error.
 * Stack storage is supplied by the caller; this helper adds scalars only. */
static int32_t linux_proc_close(int fd, int saved, gs_native_error *error)
{
    int cleanup = close(fd) == 0 ? 0 : errno;
    int32_t status = saved != 0 ? posix_error(saved, error) :
        cleanup != 0 ? posix_error(cleanup, error) : gs_native_result(error, GS_NATIVE_OK, 0);
    if (saved != 0 && error != NULL)
        error->cleanup_platform_code = (uint32_t)cleanup;
    return status;
}

/* Exactly one 1024-byte stack array, reused for both proc files, plus scalars.
 * O(1024) time/space. /proc/self/stat field 22 is the kernel birth timestamp in
 * clock ticks after boot, not a sampled clock. Parse after the LAST ')' since
 * comm may contain spaces or ')'. The high word XOR-folds the kernel's boot
 * UUID halves; unlike /proc/stat btime, it is stable across wall-clock changes.
 * This 64-bit boot discriminator is not an authorization/liveness proof.
 * References: https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html and
 * https://man7.org/linux/man-pages/man4/random.4.html .
 * Procfs must be mounted; denied/missing files and EINTR remain actual errors. */
static int32_t gs_posix_process_birth(uint64_t *high, uint64_t *low,
    gs_native_error *error)
{
    char buffer[1024];
    int fd = open("/proc/self/stat", O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return posix_error(errno, error);
    ssize_t count = read(fd, buffer, sizeof(buffer));
    int32_t status = linux_proc_close(fd, count < 0 ? errno : 0, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (count <= 0)
        return posix_error(EIO, error);
    size_t position = (size_t)count;
    while (position != 0 && buffer[position - 1] != ')')
        --position;
    if (position == 0)
        return posix_error(EIO, error);
    for (unsigned field = 3; field < 22; ++field) {
        while (position < (size_t)count && buffer[position] == ' ')
            ++position;
        size_t start = position;
        while (position < (size_t)count && buffer[position] != ' ')
            ++position;
        if (position == start || position == (size_t)count)
            return posix_error(EIO, error);
    }
    while (position < (size_t)count && buffer[position] == ' ')
        ++position;
    uint64_t ticks = 0;
    size_t start = position;
    while (position < (size_t)count && buffer[position] >= '0' && buffer[position] <= '9') {
        unsigned digit = (unsigned)(buffer[position++] - '0');
        if (ticks > (UINT64_MAX - digit) / 10)
            return posix_error(EOVERFLOW, error);
        ticks = ticks * 10 + digit;
    }
    if (position == start || position == (size_t)count || buffer[position] != ' ')
        return posix_error(EIO, error);
    fd = open("/proc/sys/kernel/random/boot_id", O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return posix_error(errno, error);
    count = read(fd, buffer, sizeof(buffer));
    status = linux_proc_close(fd, count < 0 ? errno : 0, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (count != 37 || buffer[36] != '\n')
        return posix_error(EIO, error);
    uint64_t boot = 0;
    for (size_t i = 0; i < 36; ++i) {
        char byte = buffer[i];
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (byte != '-')
                return posix_error(EIO, error);
            continue;
        }
        unsigned digit;
        if (byte >= '0' && byte <= '9')
            digit = (unsigned)(byte - '0');
        else if (byte >= 'a' && byte <= 'f')
            digit = (unsigned)(byte - 'a') + 10;
        else
            return posix_error(EIO, error);
        boot = ((boot << 4) | (boot >> 60)) ^ digit;
    }
    *high = boot;
    *low = ticks;
    return GS_NATIVE_OK;
}

uint64_t gs_native_thread_identity(void)
{
    return (uint64_t)pthread_self();
}
