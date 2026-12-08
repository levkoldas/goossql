#ifndef GOOSSQL_PLATFORM_NATIVE_H
#define GOOSSQL_PLATFORM_NATIVE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Internal native boundary, not the SQL ABI. Compile native.c and exactly one
 * platform/<target>/io.c. Windows links ntdll, bcrypt and advapi32.
 * All operations except cancel_request and thread_identity run on the thread
 * that called init. The host must serialize init/shutdown with every caller.
 * Invalid pointer arguments (other than NULL) are host misuse. Numeric resource
 * IDs are validated without dereferencing caller memory and are never reissued.
 * No primitive decides commit/recovery outcomes or interprets database bytes. */
#define GS_NATIVE_OK INT32_C(0)
#define GS_NATIVE_INVALID INT32_C(1)
#define GS_NATIVE_RANGE INT32_C(2)
#define GS_NATIVE_IO INT32_C(3)
#define GS_NATIVE_BUSY INT32_C(4)
#define GS_NATIVE_EXISTS INT32_C(5)
#define GS_NATIVE_NOT_FOUND INT32_C(6)
#define GS_NATIVE_UNSUPPORTED INT32_C(7)
#define GS_NATIVE_NOMEM INT32_C(8)
#define GS_NATIVE_INTERRUPTED INT32_C(9)
#define GS_NATIVE_EXHAUSTED INT32_C(10)
#define GS_NATIVE_WRONG_THREAD INT32_C(11)

#define GS_NATIVE_READ_ONLY UINT32_C(0)
#define GS_NATIVE_READ_WRITE UINT32_C(1)
#define GS_NATIVE_PLATFORM_LINUX UINT32_C(1)
#define GS_NATIVE_PLATFORM_MACOS UINT32_C(2)
#define GS_NATIVE_PLATFORM_WINDOWS UINT32_C(3)
#define GS_NATIVE_ABI_REVISION UINT32_C(1)
#define GS_NATIVE_TEMP_NAME_BYTES UINT64_C(41)
#define GS_NATIVE_DEFAULT_METADATA_CEILING UINT64_C(33554432)

#define GS_NATIVE_CAP_RELATIVE_OPEN UINT64_C(1)
#define GS_NATIVE_CAP_POSITIONED_IO UINT64_C(2)
#define GS_NATIVE_CAP_FILE_SYNC UINT64_C(4)
#define GS_NATIVE_CAP_DIRECTORY_SYNC UINT64_C(8)
#define GS_NATIVE_CAP_NOREPLACE UINT64_C(16)
#define GS_NATIVE_CAP_REPLACE UINT64_C(32)
#define GS_NATIVE_CAP_LOCKS UINT64_C(64)
#define GS_NATIVE_CAP_RANDOM UINT64_C(128)
#define GS_NATIVE_CAP_STRONG_FLUSH UINT64_C(256)

typedef uint64_t gs_native_handle; /* Zero is invalid; not an OS descriptor. */
typedef struct {
    int32_t code;
    uint32_t platform_code;
    uint32_t cleanup_platform_code;
    uint32_t reserved;
} gs_native_error;
typedef struct {
    uint32_t abi_revision;
    uint32_t platform;
    uint64_t implemented_primitives;
    uint64_t qualified_primitives;
    uint32_t qualified_durable;
    uint32_t reserved;
} gs_native_capabilities;
typedef struct {
    uint64_t volume;
    uint64_t file_high;
    uint64_t file_low;
    uint64_t link_count;
    uint64_t size;
} gs_native_file_info;
typedef struct gs_native_cancel_token gs_native_cancel_token;

typedef struct {
    uint32_t struct_size;
    uint32_t abi_revision;
    uint64_t retained_bytes;
    uint64_t incremental_peak_bytes;
    uint64_t retained_after_bytes;
    uint64_t resource_capacity_after;
    uint64_t live_resources_after;
    uint64_t live_tokens_after;
    uint64_t reserved[2];
} gs_native_memory_plan_result;
typedef struct {
    uint32_t struct_size;
    uint32_t abi_revision;
    uint64_t retained_bytes;
    uint64_t peak_bytes;
    uint64_t ceiling_bytes;
    uint64_t live_bytes;
    uint64_t resource_capacity;
    uint64_t live_resources;
    uint64_t live_tokens;
    uint64_t reserved[2];
} gs_native_memory_stats_result;

/* error is optional; if supplied it always receives the returned code and the
 * original errno/Win32 code (zero for native argument/lifetime errors).
 * cleanup_platform_code preserves a secondary close failure on a rejected open.
 * No production target is durability-qualified. Linux primitives are exercised;
 * macOS/Windows adapters cross-compile/link but have not executed on those OSes.
 * Runtime filesystem support can still reject an implemented primitive. Never
 * enable durable SQL writes from implemented_primitives alone. */
int32_t gs_native_init(gs_native_error *error);
int32_t gs_native_shutdown(gs_native_error *error);
/* SQL runtime IDs are nonzero and never reissued, including after shutdown/init.
 * Owner-thread, allocation-free; failure leaves *out unchanged. */
int32_t gs_native_runtime_identity(uint64_t *out, gs_native_error *error);
int32_t gs_native_get_capabilities(gs_native_capabilities *out, gs_native_error *error);
/* Immutable build capabilities only: no runtime ownership or OS calls. */
void gs_native_build_capabilities(gs_native_capabilities *out);

/* Owner-thread, allocation-free admission queries. Initialize output headers to
 * exactly sizeof(record), GS_NATIVE_ABI_REVISION and reserved words to zero.
 * Invalid records and failed plans leave outputs and accounting unchanged.
 * A plan covers successful additional reservations/tokens with no intervening
 * releases, including any order of creation and every old+new registry peak.
 * It ignores the current ceiling, so callers can size a new admission first.
 * Counts include reserved (not yet activated) resources; never-issued IDs are
 * checked too. Freed resource slots are reused; registry capacity is retained.
 *
 * Capacity counts every malloc-requested byte, not allocator-private overhead,
 * static globals, OS handles, or fixed bounded C call-stack frames. Registry
 * growth explicitly mallocs/copies/frees: realloc has no guaranteed peak bound
 * (POSIX.1-2024, functions/realloc). Tokens retain exactly token_required bytes
 * until destroy. These are the only heap allocations owned by native.c.
 *
 * Before an allocating call the runtime reserves incremental_peak_bytes in its
 * combined metadata/total/runtime budgets, then sets the ceiling to current
 * retained plus that admitted reservation. No allocation may exceed the ceiling,
 * even transiently. After every call (including OS failure), reconcile retained
 * from stats and release unused/transient admission; tighten the ceiling again.
 * An OS-rejected open may retain newly grown registry capacity but no live slot.
 * A ceiling below retained fails unchanged with EXHAUSTED; zero admits no heap.
 * Limit/overflow failures are EXHAUSTED, actual malloc failures are NOMEM with
 * errno preserved. Failed admission/allocation never consumes an ID or changes
 * accounting. Cleanup allocates nothing. Init restores the bounded default
 * ceiling and resets the session peak; shutdown frees all retained capacity.
 * Query stats before shutdown, or after reinitialization, on the owner thread. */
uint64_t gs_native_cancel_token_required(void);
int32_t gs_native_memory_plan(uint64_t additional_resources, uint64_t additional_tokens,
    gs_native_memory_plan_result *out, gs_native_error *error);
int32_t gs_native_memory_stats(gs_native_memory_stats_result *out, gs_native_error *error);
int32_t gs_native_set_metadata_ceiling(uint64_t bytes, gs_native_error *error);

/* Host paths have explicit lengths and no embedded NUL. open_directory follows
 * host path symlinks once through the OS, retains the resulting directory and
 * does not create it. All other names are single components: no slash, NUL,
 * dot/dot-dot (and on Windows no backslash, colon, trailing dot/space or device
 * name). Child opens reject symlinks/reparse points; the host/Goose path layer
 * resolves a desired symlink before selecting this parent and final name.
 * Caller owns namespace/identity locking and hard-link rejection policy. */
int32_t gs_native_open_directory(const uint8_t *path, uint64_t length,
                                 gs_native_handle *out, gs_native_error *error);
/* Per-directory durability qualification check. Sets *qualified=1 only when
 * both the platform adapter and the directory's backing filesystem have been
 * qualified for durable writes and publication (e.g. local ext4/btrfs on
 * Linux); network, FUSE, tmpfs, and unqualified targets return *qualified=0. */
int32_t gs_native_directory_durable_qualified(gs_native_handle directory,
                                              uint32_t *qualified,
                                              gs_native_error *error);
int32_t gs_native_open_existing(gs_native_handle directory, const uint8_t *name,
                                uint64_t length, uint32_t access,
                                gs_native_handle *out, gs_native_error *error);
int32_t gs_native_create_exclusive(gs_native_handle directory, const uint8_t *name,
                                   uint64_t length, gs_native_handle *out,
                                   gs_native_error *error);
/* Private temporary namespace operations. Child names obey the same component
 * rules as files; directory opens never follow symlinks/reparse points.
 * Constructors reserve one registry resource. mkdir is exclusive, mode 0700
 * on POSIX / a protected process-user-only DACL on Windows. A failed open after
 * successful mkdir can leave an empty owned directory; error preserves cleanup.
 * Enumeration allocates no heap: name capacity must be >=1024 bytes. Initialize
 * cursor to zero to restart; it is opaque and specific to this open directory.
 * A successful zero length means end. kind: 1 regular, 2 directory, 3 other.
 * Do not interleave enumerations on the same handle or mutate its namespace
 * during enumeration. remove_directory removes only an empty child directory.
 * Process identity is current PID plus its OS-recorded birth timestamp.
 * These primitives add no durable qualification. */
int32_t gs_native_create_private_directory(gs_native_handle parent,
    const uint8_t *name, uint64_t length, gs_native_handle *out, gs_native_error *error);
int32_t gs_native_open_child_directory(gs_native_handle parent,
    const uint8_t *name, uint64_t length, gs_native_handle *out, gs_native_error *error);
int32_t gs_native_remove_directory(gs_native_handle parent,
    const uint8_t *name, uint64_t length, gs_native_error *error);
int32_t gs_native_directory_next(gs_native_handle directory, uint64_t *cursor,
    uint8_t *name, uint64_t capacity, uint64_t *length, uint32_t *kind,
    gs_native_error *error);
int32_t gs_native_process_identity(uint64_t *pid, uint64_t *birth_high,
    uint64_t *birth_low, gs_native_error *error);
/* POSIX close consumes and zeros a valid handle even on an OS error; it never
 * retries a possibly recycled descriptor. Windows preserves the handle if
 * CloseHandle fails and zeros it only on success. */
int32_t gs_native_close(gs_native_handle *handle, gs_native_error *error);

/* One OS transfer only; no completion loops, EINTR retries or zero filling.
 * A successful zero-byte read is EOF; a successful zero-byte write is zero
 * progress. Both are distinguishable from an error. *actual is zero on failure.
 * Requests larger than the OS transfer maximum are shortened, not rejected.
 * Offset and requested length must fit signed 64-bit file addressability. */
int32_t gs_native_pread(gs_native_handle file, uint8_t *buffer, uint64_t length,
                        uint64_t offset, uint64_t *actual, gs_native_error *error);
int32_t gs_native_pwrite(gs_native_handle file, const uint8_t *buffer, uint64_t length,
                         uint64_t offset, uint64_t *actual, gs_native_error *error);
int32_t gs_native_truncate(gs_native_handle file, uint64_t size, gs_native_error *error);
int32_t gs_native_file_sync(gs_native_handle file, gs_native_error *error);
int32_t gs_native_directory_sync(gs_native_handle directory, gs_native_error *error);
/* Namespace operations do not implicitly sync. No link/unlink, copy, precheck,
 * delete-then-move, or cross-device fallback substitutes for atomic publication.
 * Windows rename is the native rename request only, not a durable-publication
 * claim; directory flush may fail. Windows unlink uses native disposition and
 * may remain pending until other open handles close. Goose must gate durable
 * use on qualification. */
int32_t gs_native_atomic_publish_no_replace(gs_native_handle directory,
    const uint8_t *source, uint64_t source_length,
    const uint8_t *destination, uint64_t destination_length, gs_native_error *error);
int32_t gs_native_atomic_replace(gs_native_handle directory,
    const uint8_t *source, uint64_t source_length,
    const uint8_t *destination, uint64_t destination_length, gs_native_error *error);
int32_t gs_native_unlink(gs_native_handle directory, const uint8_t *name,
                          uint64_t length, gs_native_error *error);
int32_t gs_native_file_identity(gs_native_handle file, gs_native_file_info *out,
                                gs_native_error *error);
/* Whole-file nonblocking locks: Linux advisory OFD; macOS advisory flock;
 * Windows mandatory LockFileEx. Acquire once, then unlock before changing mode
 * for portable semantics; Windows shared locks also prohibit owner writes.
 * No fallback to process-scoped POSIX record locks. A Goose identity registry
 * and one namespace-then-file protocol remain mandatory. */
int32_t gs_native_lock_shared(gs_native_handle file, gs_native_error *error);
int32_t gs_native_lock_exclusive(gs_native_handle file, gs_native_error *error);
int32_t gs_native_unlock(gs_native_handle file, gs_native_error *error);

/* Random fills completely or returns an error (buffer may then be partially
 * modified). Temporary names contain 128 random bits, are created exclusively
 * in the retained directory, mode 0600 on POSIX / protected owner ACL on Windows.
 * On success the caller owns exactly the returned name and handle; no implicit
 * unlink. The output name is bytes, without a NUL terminator. */
int32_t gs_native_random_bytes(uint8_t *buffer, uint64_t length, gs_native_error *error);
int32_t gs_native_secure_temp_create(gs_native_handle directory, uint8_t *name,
    uint64_t capacity, uint64_t *length, gs_native_handle *out, gs_native_error *error);
int32_t gs_native_monotonic_clock(uint64_t *nanoseconds, gs_native_error *error);
/* UTC Unix microseconds, truncated from the platform wall clock; not monotonic.
 * Values outside the SQL timestamp domain return RANGE. Goose snapshots this
 * once per statement; no SQL expression calls the wall clock independently. */
int32_t gs_native_utc_clock(int64_t *microseconds, gs_native_error *error);
uint64_t gs_native_thread_identity(void);

/* Token create/generation/reset/poll/destroy are owner-thread operations. Create
 * starts at generation 1. Reset is legal only when no operation executes and all
 * previous requesters are quiescent; at UINT64_MAX it fails without wrapping.
 * Request is the sole cross-thread operation, ignores zero/stale generations,
 * and never calls Goose. Generation and cancellation are independent atomics;
 * requests only advance the requested-generation watermark, so even a delayed
 * old request cannot overwrite a newer request. Cancellation does not stop an
 * OS call or choose transaction effects. Destroy requires all requesters to have
 * finished; a generation cannot make a dangling token pointer safe. */
int32_t gs_native_cancel_token_create(gs_native_cancel_token **out, gs_native_error *error);
int32_t gs_native_cancel_generation(gs_native_cancel_token *token, uint64_t *generation,
                                    gs_native_error *error);
int32_t gs_native_cancel_reset(gs_native_cancel_token *token, uint64_t *generation,
                               gs_native_error *error);
void gs_native_cancel_request(gs_native_cancel_token *token, uint64_t expected_generation);
int32_t gs_native_cancel_poll(gs_native_cancel_token *token, uint32_t *requested,
                              gs_native_error *error);
int32_t gs_native_cancel_token_destroy(gs_native_cancel_token **token, gs_native_error *error);

#ifdef __cplusplus
}
#endif
#endif
