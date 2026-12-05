#ifndef GOOSSQL_PLATFORM_ARROW_H
#define GOOSSQL_PLATFORM_ARROW_H

#include "../include/goossql_arrow.h"
#include "native.h"

#ifdef __cplusplus
extern "C" {
#endif


#define GS_ARROW_DEFAULT_CAP UINT64_C(33554432)
#define GS_ARROW_MAX_COLUMNS UINT64_C(1024)
#define GS_ARROW_MAX_ROWS UINT64_C(2147483647)
#define GS_ARROW_ALIGNMENT UINT64_C(64)

/* All descriptors start with an exact sizeof/revision header. No flags or
 * reserved words are currently accepted. Buffers are borrowed only for the
 * duration of required/export; they must not change during either call.
 *
 * Native-endian Arrow layout, with offset zero and EXACT logical byte lengths:
 * validity: may be absent only if null_count == 0; otherwise ceil(rows/8)
 * LSB-first bits (1=valid).
 * data: BOOLEAN ceil(rows/8) LSB-first bits; BIGINT/DOUBLE/TIMESTAMP rows*8;
 * DATE rows*4 signed Unix days; DECIMAL rows*16 signed two's-complement128.
 * TEXT/BLOB: offsets (rows+1)*4 signed int32, first=0, monotone, last=data.size.
 * Other types have absent offsets. Zero-length buffers have NULL data.
 * Unused high bitmap bits must be zero. Input has no trailing padding; output
 * buffers are independently 64-aligned, rounded to 64 bytes and zero-padded.
 * Names have explicit UTF-8 lengths, without NUL. TEXT values and scalar
 * domains/conversions are Goose's responsibility; native checks physical shape.
 */
typedef struct gs_arrow_column {
    uint32_t struct_size;
    uint32_t abi_revision;
    gs_type type;
    uint32_t nullable;
    uint32_t flags;
    gs_bytes name;
    uint64_t null_count;
    gs_bytes validity;
    gs_bytes offsets;
    gs_bytes data;
    uint64_t reserved[2];
} gs_arrow_column;

typedef struct gs_arrow_batch {
    uint32_t struct_size;
    uint32_t abi_revision;
    uint64_t rows;
    const gs_arrow_column *columns;
    uint64_t column_count;
    uint64_t flags;
    uint64_t reserved[2];
} gs_arrow_batch;

typedef struct gs_arrow_capacity {
    uint32_t struct_size;
    uint32_t abi_revision;
    uint64_t schema_bytes;
    uint64_t array_bytes;
    uint64_t total_bytes;
    uint64_t reserved[2];
} gs_arrow_capacity;

typedef struct gs_arrow_stats {
    uint32_t struct_size;
    uint32_t abi_revision;
    uint64_t retained_bytes;
    uint64_t peak_bytes;
    uint64_t cap_bytes;
    uint64_t live_schema_nodes;
    uint64_t live_array_nodes;
    uint64_t export_count;
    uint64_t reserved[2];
} gs_arrow_stats;

/* Every status is portable GS_*, not GS_NATIVE_*. Optional error preserves
 * native diagnostics on native failures. Calls except Arrow release require
 * the native owner thread. Use one context per SQL runtime. Context IDs are
 * never reused; stale IDs are MISUSE. Output descriptors require initialized
 * exact headers and zero reserved words; Arrow outputs must have release=NULL.
 * required is pure (no native initialization, allocations or accounting).
 *
 * Capacity is every malloc-requested byte: private headers, child structs,
 * pointer tables, copied names/formats, rounded buffer capacity and 63 bytes
 * alignment slack per node. Allocator-internal overhead is not addressable
 * capacity. Context bytes are separately queried and retained until destroy;
 * the shared native handle registry is accounted by its runtime owner.
 *
 * Before create/export, Goose reserves incremental required bytes in gs_memory,
 * retaining its conversion workspace reservation at the same time. budget is
 * that incremental reservation. retained_ceiling is the maximum Arrow retained
 * bytes allowed by the combined runtime budget (total cap minus all non-Arrow
 * reservations). Both it and the independent export cap must admit old+new.
 * Native release decrements retained bytes; Goose reconciles native stats when
 * making subsequent admissions, never from release callbacks. Failed calls
 * leave outputs and logical state unchanged. No zero-row export is published.
 */
uint64_t gs_arrow_context_required(void);
int32_t gs_arrow_context_create(uint64_t cap, uint64_t budget,
    uint64_t retained_ceiling, gs_native_handle *out, gs_native_error *error);
int32_t gs_arrow_context_destroy(gs_native_handle *context, gs_native_error *error);
int32_t gs_arrow_set_cap(gs_native_handle context, uint64_t cap, gs_native_error *error);
int32_t gs_arrow_memory_stats(gs_native_handle context, gs_arrow_stats *out,
    gs_native_error *error);
int32_t gs_arrow_required(const gs_arrow_batch *batch, gs_arrow_capacity *out,
    gs_native_error *error);
int32_t gs_arrow_export(gs_native_handle context, const gs_arrow_batch *batch,
    uint64_t budget, uint64_t retained_ceiling, struct ArrowSchema *schema,
    struct ArrowArray *array, gs_native_error *error);
int32_t gs_arrow_release_export(struct ArrowSchema *schema, struct ArrowArray *array);

/* Statistics are atomic observations, not a multi-counter snapshot while
 * foreign releases run. Peak includes actual partial allocation before failures;
 * export_count counts successful batch pairs (never wraps). Live node counts
 * include detached/moved children. Destroy is BUSY until EVERY node is released.
 * Distinct objects may release concurrently; concurrent release of one live
 * object is host misuse. Release performs no registry lookup/Goose call.
 */
#ifdef GS_ARROW_TESTING
/* Owner-thread fixture control: fail after n successful node allocations;
 * UINT64_MAX disables. Native registry allocation is outside this hook. */
void gs_arrow_test_fail_after(uint64_t n);
#endif

#ifdef __cplusplus
}
#endif
#endif
