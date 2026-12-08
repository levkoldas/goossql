#define _DARWIN_C_SOURCE
#define _FILE_OFFSET_BITS 64

#include "../internal.h"
#include <dirent.h>
#include <errno.h>
#include <libproc.h>
#include <stddef.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/random.h>
#include <unistd.h>

#define GS_POSIX_PLATFORM GS_NATIVE_PLATFORM_MACOS
#define GS_POSIX_STRONG_FLUSH_CAP GS_NATIVE_CAP_STRONG_FLUSH
#define GS_POSIX_QUALIFIED_PRIMITIVES UINT64_C(0)
#define GS_POSIX_QUALIFIED_DURABLE UINT32_C(0)

/* Target: macOS 10.12+. Cross-compiled and linked with Zig 0.17.1; execution,
 * APFS persistence, full-flush behavior and lock qualification remain unverified.
 * Apple declarations: xnu/bsd/sys/stdio.h, fcntl(2), flock(2), getentropy(2).
 * F_FULLFSYNC failure is returned, never silently downgraded to fsync. */
static int gs_posix_rename_no_replace(int parent, const char *source, const char *destination)
{
    return renameatx_np(parent, source, parent, destination, RENAME_EXCL);
}

static int gs_posix_sync_file(int fd)
{
    return fcntl(fd, F_FULLFSYNC);
}

static int gs_posix_lock(int fd, int mode)
{
    return flock(fd, mode == 0 ? LOCK_UN : (mode == 1 ? LOCK_SH : LOCK_EX) | LOCK_NB);
}

static ssize_t gs_posix_random(void *buffer, size_t count)
{
    return getentropy(buffer, count) == 0 ? (ssize_t)count : -1;
}

/* This is libSystem's allocation-free inode64 syscall entry, declared with the
 * exact ABI used in Apple's Libc/gen/FreeBSD/telldir.h. The public getdirentries
 * interface deliberately refuses inode64 builds. No DIR allocation is used.
 * https://github.com/apple-oss-distributions/Libc/blob/main/gen/FreeBSD/telldir.h
 * https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/getdirentries.2.html
 * This libSystem entry remains an unqualified target-specific ABI dependency. */
extern size_t __getdirentries64(int fd, void *buffer, size_t size, off_t *base);

/* One exactly 8192-byte, uint64_t-aligned stack block (Apple libc's large
 * readdir block size). The fd retains the block's full-width seek cookie;
 * cursor retains one plus the consumed byte position within that block.
 * Re-read only this fixed block, never the directory prefix: O(entries * 8192)
 * bytes and O(entries) syscalls for an unchanged directory, O(1) space.
 * d_seekoff is optional on Darwin and MUST NOT be used as a universal cookie.
 * No snapshot is promised under namespace mutation; restart after mutation.
 * Filesystems requiring a larger read buffer return their real syscall error. */
static int gs_posix_directory_entry(int fd, uint64_t *cursor, uint8_t *name,
    uint64_t capacity, uint64_t *length, unsigned char *type)
{
    union {
        uint64_t alignment;
        unsigned char bytes[8192];
    } block;
    if (*cursor == UINT64_MAX)
        return 0;
    if (*cursor == 0 && lseek(fd, 0, SEEK_SET) < 0)
        return -1;
    uint64_t skip = *cursor == 0 ? 0 : *cursor - 1;
    if (skip > sizeof(block.bytes)) {
        errno = EINVAL;
        return -1;
    }
    for (;;) {
        off_t base = 0;
        size_t count = __getdirentries64(fd, block.bytes, sizeof(block.bytes), &base);
        if (count == (size_t)-1)
            return -1;
        if (count == 0) {
            *cursor = UINT64_MAX;
            return 0;
        }
        if (count > sizeof(block.bytes) || skip > count) {
            errno = EIO;
            return -1;
        }
        for (size_t offset = (size_t)skip; offset < count;) {
            size_t header = offsetof(struct dirent, d_name);
            if (count - offset <= header || offset % 4 != 0) {
                errno = EIO;
                return -1;
            }
            const struct dirent *entry = (const struct dirent *)(block.bytes + offset);
            size_t record = entry->d_reclen, size = entry->d_namlen;
            if (record <= header || record > count - offset || record % 4 != 0 ||
                size >= record - header || entry->d_name[size] != 0 ||
                memchr(entry->d_name, 0, size) != NULL) {
                errno = EIO;
                return -1;
            }
            offset += record;
            if (entry->d_ino == 0 || (size == 1 && entry->d_name[0] == '.') ||
                (size == 2 && entry->d_name[0] == '.' && entry->d_name[1] == '.'))
                continue;
            if (size == 0 || size >= capacity) {
                errno = size == 0 ? EIO : EOVERFLOW;
                return -1;
            }
            if (offset < count && lseek(fd, base, SEEK_SET) < 0)
                return -1;
            *cursor = offset < count ? offset + 1 : 1;
            memcpy(name, entry->d_name, size + 1);
            *length = size;
            *type = entry->d_type;
            return 0;
        }
        skip = 0;
        *cursor = 1;
    }
}

static int32_t gs_posix_process_birth(uint64_t *high, uint64_t *low,
    gs_native_error *error);
static int32_t gs_posix_directory_qualified(int fd, uint32_t *qualified,
    gs_native_error *error)
{
    (void)fd;
    *qualified = 0;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

#include "../posix_io.h"

/* Exactly sizeof(struct proc_bsdinfo) stack bytes plus scalars; one kernel
 * query, O(1) time/space. These are the kernel-recorded process creation
 * seconds and microseconds, not the time of our first identity query.
 * Source: Apple xnu/bsd/sys/proc_info.h and
 * xnu/libsyscall/wrappers/libproc/libproc.c (proc_pidinfo returns 0 on error). */
static int32_t gs_posix_process_birth(uint64_t *high, uint64_t *low,
    gs_native_error *error)
{
    struct proc_bsdinfo info;
    int count = proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, sizeof(info));
    if (count == 0)
        return posix_error(errno, error);
    if (count != (int)sizeof(info) || info.pbi_pid != (uint32_t)getpid() ||
        info.pbi_start_tvusec >= UINT64_C(1000000))
        return posix_error(EIO, error);
    *high = info.pbi_start_tvsec;
    *low = info.pbi_start_tvusec;
    return GS_NATIVE_OK;
}

uint64_t gs_native_thread_identity(void)
{
    uint64_t identity = 0;
    if (pthread_threadid_np(NULL, &identity) != 0)
        return 0;
    return identity;
}
