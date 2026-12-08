/* Windows 8+ SDK, C11 atomics in native.c; link ntdll, bcrypt, advapi32.
 * Cross-compiled and linked with Zig 0.17.1; Windows execution and persistence
 * qualification remain unverified.
 * No ReplaceFile/MoveFile copy or delete fallback, and no WRITE_THROUGH claim.
 * Sources: Microsoft Learn NtCreateFile (RootDirectory), FILE_RENAME_INFO,
 * SetFileInformationByHandle, ReadFile (synchronous OVERLAPPED offsets),
 * LockFileEx, FlushFileBuffers, FILE_ID_INFO and BCryptGenRandom.
 * Temporary directories: NtCreateFile, NtQueryDirectoryFile and
 * FILE_DIRECTORY_INFORMATION (Microsoft Learn, ntifs.h); process birth:
 * GetProcessTimes (100 ns FILETIME ticks since 1601-01-01).
 */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0602
#elif _WIN32_WINNT < 0x0602
#error "Goose SQL requires Windows 8 or later"
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winternl.h>
#include <bcrypt.h>
#include <limits.h>
#include <stddef.h>
#include <string.h>
#include "../internal.h"

/* The desktop SDK's winternl.h exposes FileDirectoryInformation but omits
 * this WDK-documented ntdll export and record. Keep its documented ABI local. */
NTSYSAPI NTSTATUS NTAPI NtQueryDirectoryFile(HANDLE file, HANDLE event,
    PIO_APC_ROUTINE apc, PVOID context, PIO_STATUS_BLOCK io, PVOID information,
    ULONG length, FILE_INFORMATION_CLASS information_class, BOOLEAN single,
    PUNICODE_STRING name, BOOLEAN restart);

struct windows_directory_entry {
    ULONG NextEntryOffset;
    ULONG FileIndex;
    LARGE_INTEGER CreationTime;
    LARGE_INTEGER LastAccessTime;
    LARGE_INTEGER LastWriteTime;
    LARGE_INTEGER ChangeTime;
    LARGE_INTEGER EndOfFile;
    LARGE_INTEGER AllocationSize;
    ULONG FileAttributes;
    ULONG FileNameLength;
    WCHAR FileName[256];
};

static int32_t windows_error(DWORD code, gs_native_error *error)
{
    int32_t status = GS_NATIVE_IO;
    switch (code) {
    case ERROR_FILE_EXISTS: case ERROR_ALREADY_EXISTS: status = GS_NATIVE_EXISTS; break;
    case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND: status = GS_NATIVE_NOT_FOUND; break;
    case ERROR_LOCK_VIOLATION: case ERROR_SHARING_VIOLATION: status = GS_NATIVE_BUSY; break;
    case ERROR_NOT_SUPPORTED: case ERROR_INVALID_FUNCTION: status = GS_NATIVE_UNSUPPORTED; break;
    case ERROR_NOT_ENOUGH_MEMORY: case ERROR_OUTOFMEMORY: status = GS_NATIVE_NOMEM; break;
    case ERROR_OPERATION_ABORTED: status = GS_NATIVE_INTERRUPTED; break;
    case ERROR_FILE_TOO_LARGE: status = GS_NATIVE_RANGE; break;
    }
    return gs_native_result(error, status, (uint32_t)code);
}

static int32_t windows_handle(gs_native_handle id, uint32_t kind, HANDLE *out,
                               gs_native_error *error)
{
    intptr_t value;
    int32_t status = gs_native_lookup(id, kind, &value, error);
    if (status == GS_NATIVE_OK)
        *out = (HANDLE)value;
    return status;
}

static int32_t windows_utf16(const uint8_t *bytes, uint64_t length, WCHAR *out,
    int capacity, int *written, gs_native_error *error)
{
    if (bytes == NULL || length == 0 || length > INT_MAX)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    if (memchr(bytes, 0, (size_t)length) != NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                    (const char *)bytes, (int)length, out, capacity - 1);
    if (count == 0)
        return windows_error(GetLastError(), error);
    out[count] = 0;
    *written = count;
    return GS_NATIVE_OK;
}

static int32_t windows_component(const uint8_t *name, uint64_t length,
    WCHAR out[256], int *written, gs_native_error *error)
{
    int32_t status = gs_native_validate_name(name, length, error);
    if (status != GS_NATIVE_OK)
        return status;
    for (uint64_t i = 0; i < length; ++i)
        if (name[i] == '\\' || name[i] == ':' || name[i] < 32 || name[i] == '*' ||
            name[i] == '?' || name[i] == '"' || name[i] == '<' || name[i] == '>' || name[i] == '|')
            return gs_native_result(error, GS_NATIVE_INVALID, 0);
    if (name[length - 1] == '.' || name[length - 1] == ' ')
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    /* Reject DOS devices even with an extension. Native NT relative paths do
     * not need them, and the boundary must not expose devices or ADS streams. */
    uint8_t stem[4] = {0};
    uint64_t stem_length = 0;
    while (stem_length < length && name[stem_length] != '.') {
        if (stem_length < sizeof(stem)) {
            uint8_t c = name[stem_length];
            stem[stem_length] = c >= 'a' && c <= 'z' ? (uint8_t)(c - 'a' + 'A') : c;
        }
        ++stem_length;
    }
    if ((stem_length == 3 && (memcmp(stem, "CON", 3) == 0 || memcmp(stem, "PRN", 3) == 0 ||
        memcmp(stem, "AUX", 3) == 0 || memcmp(stem, "NUL", 3) == 0)) ||
        (stem_length == 4 && (memcmp(stem, "COM", 3) == 0 || memcmp(stem, "LPT", 3) == 0) &&
         stem[3] >= '1' && stem[3] <= '9'))
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    return windows_utf16(name, length, out, 256, written, error);
}

/* The protected DACL names the process user explicitly; no inherited broad
 * directory permissions are accepted for newly created files or directories.
 * Token, SID, ACL and descriptor storage is fixed and stack-bounded. */
struct windows_security {
    SECURITY_DESCRIPTOR descriptor;
    union { void *alignment; BYTE bytes[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE]; } user;
    union { void *alignment; BYTE bytes[sizeof(ACL) + sizeof(ACCESS_ALLOWED_ACE) + SECURITY_MAX_SID_SIZE]; } acl;
};

static int32_t windows_security_init(struct windows_security *security, gs_native_error *error)
{
    HANDLE token;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token))
        return windows_error(GetLastError(), error);
    DWORD needed = 0;
    BOOL got = GetTokenInformation(token, TokenUser, security->user.bytes,
                                   sizeof(security->user.bytes), &needed);
    DWORD saved = got ? ERROR_SUCCESS : GetLastError();
    DWORD cleanup = CloseHandle(token) ? ERROR_SUCCESS : GetLastError();
    if (!got || cleanup != ERROR_SUCCESS) {
        int32_t status = windows_error(got ? cleanup : saved, error);
        if (!got && error != NULL)
            error->cleanup_platform_code = cleanup;
        return status;
    }
    TOKEN_USER *user = (TOKEN_USER *)security->user.bytes;
    ACL *acl = (ACL *)security->acl.bytes;
    if (!InitializeAcl(acl, sizeof(security->acl.bytes), ACL_REVISION) ||
        !AddAccessAllowedAce(acl, ACL_REVISION, FILE_ALL_ACCESS, user->User.Sid) ||
        !InitializeSecurityDescriptor(&security->descriptor, SECURITY_DESCRIPTOR_REVISION) ||
        !SetSecurityDescriptorDacl(&security->descriptor, TRUE, acl, FALSE) ||
        !SetSecurityDescriptorControl(&security->descriptor, SE_DACL_PROTECTED, SE_DACL_PROTECTED))
        return windows_error(GetLastError(), error);
    return GS_NATIVE_OK;
}

static int32_t windows_close_rejected(HANDLE handle, int32_t status, DWORD saved,
                                      gs_native_error *error)
{
    DWORD cleanup = CloseHandle(handle) ? ERROR_SUCCESS : GetLastError();
    gs_native_result(error, status, saved);
    if (error != NULL)
        error->cleanup_platform_code = cleanup;
    return status;
}

static int32_t windows_relative_open(HANDLE parent, const WCHAR *name, int length,
    ACCESS_MASK access, int create, int directory, HANDLE *out, gs_native_error *error)
{
    UNICODE_STRING unicode;
    unicode.Length = (USHORT)(length * sizeof(WCHAR));
    unicode.MaximumLength = unicode.Length;
    unicode.Buffer = (WCHAR *)name;
    OBJECT_ATTRIBUTES attributes;
    memset(&attributes, 0, sizeof(attributes));
    attributes.Length = sizeof(attributes);
    attributes.RootDirectory = parent;
    attributes.ObjectName = &unicode;
    attributes.Attributes = OBJ_CASE_INSENSITIVE;
    struct windows_security security;
    if (create) {
        int32_t status = windows_security_init(&security, error);
        if (status != GS_NATIVE_OK)
            return status;
        attributes.SecurityDescriptor = &security.descriptor;
    }
    IO_STATUS_BLOCK io;
    HANDLE file;
    NTSTATUS status = NtCreateFile(&file, access | SYNCHRONIZE, &attributes, &io,
        NULL, FILE_ATTRIBUTE_NORMAL, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        create ? FILE_CREATE : FILE_OPEN,
        (directory ? FILE_DIRECTORY_FILE : FILE_NON_DIRECTORY_FILE) |
        FILE_SYNCHRONOUS_IO_NONALERT | FILE_OPEN_REPARSE_POINT,
        NULL, 0);
    if (status < 0)
        return windows_error(RtlNtStatusToDosError(status), error);
    FILE_ATTRIBUTE_TAG_INFO tag;
    if (!GetFileInformationByHandleEx(file, FileAttributeTagInfo, &tag, sizeof(tag))) {
        DWORD saved = GetLastError();
        int32_t result = windows_error(saved, error);
        return windows_close_rejected(file, result, saved, error);
    }
    if ((tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 ||
        ((tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) != directory)
        return windows_close_rejected(file, GS_NATIVE_INVALID, 0, error);
    SetLastError(ERROR_SUCCESS);
    DWORD type = GetFileType(file);
    if (type != FILE_TYPE_DISK) {
        DWORD saved = type == FILE_TYPE_UNKNOWN ? GetLastError() : ERROR_SUCCESS;
        int32_t result = saved == ERROR_SUCCESS ? GS_NATIVE_INVALID : windows_error(saved, error);
        return windows_close_rejected(file, result, saved, error);
    }
    *out = file;
    return GS_NATIVE_OK;
}

void gs_native_build_capabilities(gs_native_capabilities *out)
{
    *out = (gs_native_capabilities){
        .abi_revision = GS_NATIVE_ABI_REVISION, .platform = GS_NATIVE_PLATFORM_WINDOWS,
        .implemented_primitives = GS_NATIVE_CAP_RELATIVE_OPEN | GS_NATIVE_CAP_POSITIONED_IO |
            GS_NATIVE_CAP_FILE_SYNC | GS_NATIVE_CAP_DIRECTORY_SYNC | GS_NATIVE_CAP_NOREPLACE |
            GS_NATIVE_CAP_REPLACE | GS_NATIVE_CAP_LOCKS | GS_NATIVE_CAP_RANDOM
    };
    /* Directory FlushFileBuffers is implemented but not a qualified guarantee. */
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

int32_t gs_native_directory_durable_qualified(gs_native_handle directory,
                                              uint32_t *qualified,
                                              gs_native_error *error)
{
    HANDLE handle;
    if (qualified == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *qualified = 0;
    int32_t status = windows_handle(directory, GS_NATIVE_KIND_DIRECTORY, &handle, error);
    if (status != GS_NATIVE_OK)
        return status;
    (void)handle;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_open_directory(const uint8_t *path, uint64_t length,
                                 gs_native_handle *out, gs_native_error *error)
{
    WCHAR wide[32768];
    int written;
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *out = 0;
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    status = windows_utf16(path, length, wide, 32768, &written, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = gs_native_reserve(out, error);
    if (status != GS_NATIVE_OK)
        return status;
    HANDLE directory = CreateFileW(wide, FILE_LIST_DIRECTORY | FILE_TRAVERSE | FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (directory == INVALID_HANDLE_VALUE) {
        DWORD saved = GetLastError();
        gs_native_forget(*out);
        *out = 0;
        return windows_error(saved, error);
    }
    FILE_STANDARD_INFO info;
    BOOL queried = GetFileInformationByHandleEx(directory, FileStandardInfo, &info, sizeof(info));
    if (!queried || !info.Directory) {
        DWORD saved = queried ? ERROR_SUCCESS : GetLastError();
        gs_native_forget(*out);
        *out = 0;
        return windows_close_rejected(directory, GS_NATIVE_INVALID, saved, error);
    }
    gs_native_activate(*out, (intptr_t)directory, GS_NATIVE_KIND_DIRECTORY);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

static int32_t windows_child_directory(gs_native_handle directory, const uint8_t *name,
    uint64_t length, int create, gs_native_handle *out, gs_native_error *error)
{
    HANDLE parent;
    WCHAR wide[256];
    int written;
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *out = 0;
    int32_t status = windows_handle(directory, GS_NATIVE_KIND_DIRECTORY, &parent, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = windows_component(name, length, wide, &written, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (create) {
        /* An accepted security descriptor alone does not imply enforcement:
         * FAT, for example, ignores ACLs. Fail before creating any artifact. */
        DWORD flags;
        if (!GetVolumeInformationByHandleW(parent, NULL, 0, NULL, NULL, &flags, NULL, 0))
            return windows_error(GetLastError(), error);
        if ((flags & FILE_PERSISTENT_ACLS) == 0)
            return gs_native_result(error, GS_NATIVE_UNSUPPORTED, ERROR_NOT_SUPPORTED);
    }
    status = gs_native_reserve(out, error);
    if (status != GS_NATIVE_OK)
        return status;
    HANDLE child;
    status = windows_relative_open(parent, wide, written,
        FILE_LIST_DIRECTORY | FILE_TRAVERSE | FILE_READ_ATTRIBUTES, create, 1, &child, error);
    if (status != GS_NATIVE_OK) {
        gs_native_forget(*out);
        *out = 0;
        return status;
    }
    gs_native_activate(*out, (intptr_t)child, GS_NATIVE_KIND_DIRECTORY);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_create_private_directory(gs_native_handle parent, const uint8_t *name,
    uint64_t length, gs_native_handle *out, gs_native_error *error)
{
    return windows_child_directory(parent, name, length, 1, out, error);
}

int32_t gs_native_open_child_directory(gs_native_handle parent, const uint8_t *name,
    uint64_t length, gs_native_handle *out, gs_native_error *error)
{
    return windows_child_directory(parent, name, length, 0, out, error);
}

int32_t gs_native_directory_next(gs_native_handle directory, uint64_t *cursor,
    uint8_t *name, uint64_t capacity, uint64_t *length, uint32_t *kind,
    gs_native_error *error)
{
    if (length == NULL || kind == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *length = 0;
    *kind = 0;
    if (cursor == NULL || name == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    if (capacity < 1024)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    HANDLE handle;
    int32_t status = windows_handle(directory, GS_NATIVE_KIND_DIRECTORY, &handle, error);
    if (status != GS_NATIVE_OK)
        return status;
    /* The scan position belongs to the retained OS directory handle. A cursor
     * is only a restart/active/end marker, not a portable seek cookie; do not
     * interleave scans on one retained directory. */
    if (*cursor > 2)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    if (*cursor == 2)
        return gs_native_result(error, GS_NATIVE_OK, 0);
    /* One entry per call, with a fixed 576-byte, 8-byte-aligned native record.
     * Its 256 UTF-16 code units fit in the caller's >=1024 UTF-8 bytes.
     * Larger filesystem entries fail rather than allocating or truncating. */
    struct windows_directory_entry entry;
    for (;;) {
        IO_STATUS_BLOCK io = {0};
        NTSTATUS queried = NtQueryDirectoryFile(handle, NULL, NULL, NULL, &io,
            &entry, sizeof(entry), FileDirectoryInformation, TRUE, NULL, *cursor == 0);
        if (queried < 0) {
            DWORD saved = RtlNtStatusToDosError(queried);
            if (saved == ERROR_NO_MORE_FILES) {
                *cursor = 2;
                return gs_native_result(error, GS_NATIVE_OK, 0);
            }
            if (saved == ERROR_MORE_DATA || saved == ERROR_INSUFFICIENT_BUFFER ||
                saved == ERROR_BUFFER_OVERFLOW)
                return gs_native_result(error, GS_NATIVE_RANGE, saved);
            return windows_error(saved, error);
        }
        if (io.Information == 0)
            return gs_native_result(error, GS_NATIVE_RANGE, ERROR_INSUFFICIENT_BUFFER);
        const size_t prefix = offsetof(struct windows_directory_entry, FileName);
        if (io.Information < prefix || io.Information > sizeof(entry) ||
            entry.NextEntryOffset != 0 || entry.FileNameLength == 0 ||
            entry.FileNameLength % sizeof(WCHAR) != 0 ||
            entry.FileNameLength > io.Information - prefix ||
            entry.FileNameLength > sizeof(entry.FileName))
            return gs_native_result(error, GS_NATIVE_IO, ERROR_INVALID_DATA);
        *cursor = 1;
        int characters = (int)(entry.FileNameLength / sizeof(WCHAR));
        if (entry.FileName[0] == L'.' && (characters == 1 ||
            (characters == 2 && entry.FileName[1] == L'.')))
            continue;
        int written = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, entry.FileName,
            characters, (char *)name, 1024, NULL, NULL);
        if (written == 0)
            return windows_error(GetLastError(), error);
        *length = (uint64_t)written;
        if ((entry.FileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE)) != 0)
            *kind = 3;
        else
            *kind = (entry.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0 ? 2 : 1;
        return gs_native_result(error, GS_NATIVE_OK, 0);
    }
}

static int32_t windows_open(gs_native_handle directory, const uint8_t *name,
    uint64_t length, uint32_t access, int create, gs_native_handle *out, gs_native_error *error)
{
    HANDLE parent;
    WCHAR wide[256];
    int written;
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *out = 0;
    if (access != GS_NATIVE_READ_ONLY && access != GS_NATIVE_READ_WRITE)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    int32_t status = windows_handle(directory, GS_NATIVE_KIND_DIRECTORY, &parent, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = windows_component(name, length, wide, &written, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = gs_native_reserve(out, error);
    if (status != GS_NATIVE_OK)
        return status;
    HANDLE file;
    ACCESS_MASK rights = FILE_GENERIC_READ;
    if (access == GS_NATIVE_READ_WRITE)
        rights |= FILE_GENERIC_WRITE | DELETE;
    status = windows_relative_open(parent, wide, written, rights, create, 0, &file, error);
    if (status != GS_NATIVE_OK) {
        gs_native_forget(*out);
        *out = 0;
        return status;
    }
    gs_native_activate(*out, (intptr_t)file, GS_NATIVE_KIND_FILE);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_open_existing(gs_native_handle directory, const uint8_t *name,
    uint64_t length, uint32_t access, gs_native_handle *out, gs_native_error *error)
{
    return windows_open(directory, name, length, access, 0, out, error);
}

int32_t gs_native_create_exclusive(gs_native_handle directory, const uint8_t *name,
    uint64_t length, gs_native_handle *out, gs_native_error *error)
{
    return windows_open(directory, name, length, GS_NATIVE_READ_WRITE, 1, out, error);
}

int32_t gs_native_close(gs_native_handle *handle, gs_native_error *error)
{
    HANDLE file;
    if (handle == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    int32_t status = windows_handle(*handle, 0, &file, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (!CloseHandle(file))
        return windows_error(GetLastError(), error);
    gs_native_forget(*handle);
    *handle = 0;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

static int32_t windows_io(gs_native_handle id, void *buffer, uint64_t length,
    uint64_t offset, uint64_t *actual, int write, gs_native_error *error)
{
    HANDLE file;
    if (actual == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *actual = 0;
    if ((buffer == NULL && length != 0) || length > SIZE_MAX || offset > INT64_MAX ||
        length > (uint64_t)INT64_MAX - offset)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    int32_t status = windows_handle(id, GS_NATIVE_KIND_FILE, &file, error);
    if (status != GS_NATIVE_OK)
        return status;
    OVERLAPPED position;
    memset(&position, 0, sizeof(position));
    position.Offset = (DWORD)offset;
    position.OffsetHigh = (DWORD)(offset >> 32);
    DWORD count = length > MAXDWORD ? MAXDWORD : (DWORD)length;
    DWORD transferred = 0;
    BOOL result = write ? WriteFile(file, buffer, count, &transferred, &position)
                        : ReadFile(file, buffer, count, &transferred, &position);
    if (!result) {
        DWORD saved = GetLastError();
        if (!write && saved == ERROR_HANDLE_EOF)
            return gs_native_result(error, GS_NATIVE_OK, 0);
        return windows_error(saved, error);
    }
    *actual = transferred;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_pread(gs_native_handle file, uint8_t *buffer, uint64_t length,
                        uint64_t offset, uint64_t *actual, gs_native_error *error)
{
    return windows_io(file, buffer, length, offset, actual, 0, error);
}

int32_t gs_native_pwrite(gs_native_handle file, const uint8_t *buffer, uint64_t length,
                         uint64_t offset, uint64_t *actual, gs_native_error *error)
{
    return windows_io(file, (void *)buffer, length, offset, actual, 1, error);
}

int32_t gs_native_truncate(gs_native_handle id, uint64_t size, gs_native_error *error)
{
    HANDLE file;
    int32_t status = windows_handle(id, GS_NATIVE_KIND_FILE, &file, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (size > INT64_MAX)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    FILE_END_OF_FILE_INFO info;
    info.EndOfFile.QuadPart = (LONGLONG)size;
    if (!SetFileInformationByHandle(file, FileEndOfFileInfo, &info, sizeof(info)))
        return windows_error(GetLastError(), error);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

static int32_t windows_sync(gs_native_handle id, uint32_t kind, gs_native_error *error)
{
    HANDLE file;
    int32_t status = windows_handle(id, kind, &file, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (!FlushFileBuffers(file))
        return windows_error(GetLastError(), error);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_file_sync(gs_native_handle file, gs_native_error *error)
{
    return windows_sync(file, GS_NATIVE_KIND_FILE, error);
}

int32_t gs_native_directory_sync(gs_native_handle directory, gs_native_error *error)
{
    return windows_sync(directory, GS_NATIVE_KIND_DIRECTORY, error);
}

static int32_t windows_namespace(gs_native_handle directory, const uint8_t *source,
    uint64_t source_length, const uint8_t *destination, uint64_t destination_length,
    int replace, int remove_directory, gs_native_error *error)
{
    HANDLE parent;
    WCHAR old_name[256], new_name[256];
    int old_length, new_length = 0;
    int32_t status = windows_handle(directory, GS_NATIVE_KIND_DIRECTORY, &parent, error);
    if (status != GS_NATIVE_OK)
        return status;
    status = windows_component(source, source_length, old_name, &old_length, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (destination != NULL) {
        status = windows_component(destination, destination_length, new_name, &new_length, error);
        if (status != GS_NATIVE_OK)
            return status;
    }
    HANDLE file;
    status = windows_relative_open(parent, old_name, old_length,
                                   DELETE | FILE_READ_ATTRIBUTES, 0, remove_directory, &file, error);
    if (status != GS_NATIVE_OK)
        return status;
    BOOL result;
    if (destination != NULL) {
        union {
            FILE_RENAME_INFO alignment;
            BYTE bytes[sizeof(FILE_RENAME_INFO) + sizeof(new_name)];
        } storage;
        memset(&storage, 0, sizeof(storage));
        FILE_RENAME_INFO *info = (FILE_RENAME_INFO *)storage.bytes;
        info->ReplaceIfExists = (BOOLEAN)replace;
        info->RootDirectory = parent;
        info->FileNameLength = (DWORD)(new_length * sizeof(WCHAR));
        memcpy(info->FileName, new_name, (size_t)info->FileNameLength);
        result = SetFileInformationByHandle(file, FileRenameInfo, info,
            (DWORD)(sizeof(FILE_RENAME_INFO) + (size_t)info->FileNameLength));
    } else {
        FILE_DISPOSITION_INFO info;
        info.DeleteFile = TRUE;
        result = SetFileInformationByHandle(file, FileDispositionInfo, &info, sizeof(info));
    }
    DWORD saved = result ? ERROR_SUCCESS : GetLastError();
    DWORD cleanup = CloseHandle(file) ? ERROR_SUCCESS : GetLastError();
    if (!result || cleanup != ERROR_SUCCESS) {
        status = windows_error(result ? cleanup : saved, error);
        if (!result && error != NULL)
            error->cleanup_platform_code = cleanup;
        return status;
    }
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_atomic_publish_no_replace(gs_native_handle directory,
    const uint8_t *source, uint64_t source_length, const uint8_t *destination,
    uint64_t destination_length, gs_native_error *error)
{
    if (destination == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    return windows_namespace(directory, source, source_length, destination, destination_length, 0, 0, error);
}

int32_t gs_native_atomic_replace(gs_native_handle directory,
    const uint8_t *source, uint64_t source_length, const uint8_t *destination,
    uint64_t destination_length, gs_native_error *error)
{
    if (destination == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    return windows_namespace(directory, source, source_length, destination, destination_length, 1, 0, error);
}

int32_t gs_native_unlink(gs_native_handle directory, const uint8_t *name,
                          uint64_t length, gs_native_error *error)
{
    /* Native Windows disposition: removal can remain pending until other open
     * handles close. Do not infer Unix unlink visibility or durable cleanup. */
    return windows_namespace(directory, name, length, NULL, 0, 0, 0, error);
}

int32_t gs_native_remove_directory(gs_native_handle directory, const uint8_t *name,
    uint64_t length, gs_native_error *error)
{
    /* The root-relative, non-reparse directory handle is marked for native
     * deletion. The OS rejects nonempty directories; no recursive fallback. */
    return windows_namespace(directory, name, length, NULL, 0, 0, 1, error);
}

int32_t gs_native_file_identity(gs_native_handle id, gs_native_file_info *out,
                                gs_native_error *error)
{
    HANDLE file;
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    int32_t status = windows_handle(id, 0, &file, error);
    if (status != GS_NATIVE_OK)
        return status;
    FILE_ID_INFO identity;
    FILE_STANDARD_INFO info;
    if (!GetFileInformationByHandleEx(file, FileIdInfo, &identity, sizeof(identity)) ||
        !GetFileInformationByHandleEx(file, FileStandardInfo, &info, sizeof(info)))
        return windows_error(GetLastError(), error);
    if (info.EndOfFile.QuadPart < 0)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    out->volume = identity.VolumeSerialNumber;
    memcpy(&out->file_low, identity.FileId.Identifier, sizeof(out->file_low));
    memcpy(&out->file_high, identity.FileId.Identifier + 8, sizeof(out->file_high));
    out->link_count = info.NumberOfLinks;
    out->size = (uint64_t)info.EndOfFile.QuadPart;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

static int32_t windows_lock(gs_native_handle id, int mode, gs_native_error *error)
{
    HANDLE file;
    int32_t status = windows_handle(id, GS_NATIVE_KIND_FILE, &file, error);
    if (status != GS_NATIVE_OK)
        return status;
    OVERLAPPED position;
    memset(&position, 0, sizeof(position));
    BOOL result = mode == 0 ? UnlockFileEx(file, 0, MAXDWORD, MAXDWORD, &position)
        : LockFileEx(file, LOCKFILE_FAIL_IMMEDIATELY |
            (mode == 2 ? LOCKFILE_EXCLUSIVE_LOCK : 0), 0, MAXDWORD, MAXDWORD, &position);
    if (!result)
        return windows_error(GetLastError(), error);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_lock_shared(gs_native_handle file, gs_native_error *error)
{
    return windows_lock(file, 1, error);
}

int32_t gs_native_lock_exclusive(gs_native_handle file, gs_native_error *error)
{
    return windows_lock(file, 2, error);
}

int32_t gs_native_unlock(gs_native_handle file, gs_native_error *error)
{
    return windows_lock(file, 0, error);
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
        ULONG count = length - done > ULONG_MAX ? ULONG_MAX : (ULONG)(length - done);
        NTSTATUS result = BCryptGenRandom(NULL, buffer + done, count, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
        if (result < 0)
            return windows_error(RtlNtStatusToDosError(result), error);
        done += count;
    }
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_monotonic_clock(uint64_t *nanoseconds, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (nanoseconds == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    LARGE_INTEGER ticks, rate;
    if (!QueryPerformanceCounter(&ticks) || !QueryPerformanceFrequency(&rate))
        return windows_error(GetLastError(), error);
    if (ticks.QuadPart < 0 || rate.QuadPart <= 0)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    uint64_t frequency = (uint64_t)rate.QuadPart;
    uint64_t seconds = (uint64_t)ticks.QuadPart / frequency;
    uint64_t remainder = (uint64_t)ticks.QuadPart % frequency;
    uint64_t fraction;
    if (remainder <= UINT64_MAX / UINT64_C(1000000000)) {
        fraction = remainder * UINT64_C(1000000000) / frequency;
    } else {
        /* Exact floor(remainder * 1e9 / frequency), without a native i128.
         * Frequency fits INT64_MAX, so doubling a residual cannot overflow. */
        uint64_t residual = 0;
        fraction = 0;
        for (int bit = 29; bit >= 0; --bit) {
            residual *= 2;
            fraction *= 2;
            if (residual >= frequency) {
                residual -= frequency;
                ++fraction;
            }
            if ((UINT64_C(1000000000) >> bit) & 1) {
                if (residual >= frequency - remainder) {
                    residual -= frequency - remainder;
                    ++fraction;
                } else {
                    residual += remainder;
                }
            }
        }
    }
    if (seconds > (UINT64_MAX - fraction) / UINT64_C(1000000000))
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    *nanoseconds = seconds * UINT64_C(1000000000) + fraction;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_utc_clock(int64_t *microseconds, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (microseconds == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    FILETIME stamp;
    GetSystemTimePreciseAsFileTime(&stamp);
    uint64_t ticks = ((uint64_t)stamp.dwHighDateTime << 32) | stamp.dwLowDateTime;
    int64_t value = (int64_t)(ticks / 10) - INT64_C(11644473600000000);
    if (value < INT64_C(-62135596800000000) ||
        value > INT64_C(253402300799999999))
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    *microseconds = value;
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
    FILETIME creation, exit, kernel, user;
    if (!GetProcessTimes(GetCurrentProcess(), &creation, &exit, &kernel, &user))
        return windows_error(GetLastError(), error);
    *pid = (uint64_t)GetCurrentProcessId();
    /* Preserve all 64 creation-time bits without epoch conversion or rounding. */
    *birth_high = 0;
    *birth_low = ((uint64_t)creation.dwHighDateTime << 32) | creation.dwLowDateTime;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

uint64_t gs_native_thread_identity(void)
{
    return (uint64_t)GetCurrentThreadId();
}
