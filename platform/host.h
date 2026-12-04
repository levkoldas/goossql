#ifndef GOOSSQL_PLATFORM_HOST_H
#define GOOSSQL_PLATFORM_HOST_H

#include "../include/goossql_host.h"
#include "native.h"

#ifdef __cplusplus
extern "C" {
#endif


/* Fixed capacities deliberately avoid replacement growth: one allocation holds
 * context, generational slots, and aligned per-registration metadata regions.
 * allocation_size is the exact retained/requested allocation, including padding;
 * peak equals retained. Reserve this through gs_memory BEFORE create. No later
 * registry/snapshot operation allocates. Native's global token table is owned
 * and accounted by native.c separately. Host contexts are never freed by us.
 * Context IDs are never reused native tokens; local IDs encode slot+generation.
 * Exhausted generations retire rather than wrap. Changing capacities requires a
 * separately admitted new context; there is no hidden realloc/old+new peak. */
int32_t gs_host_allocation_size(const gs_host_config *, uint64_t *bytes);
int32_t gs_host_create(const gs_host_config *, uint64_t *context, gs_native_error *);
int32_t gs_host_destroy(uint64_t *context);
int32_t gs_host_get_stats(uint64_t context, gs_host_stats *);
int32_t gs_host_epoch(uint64_t context, uint64_t *epoch);
/* Parent synchronizes these absolute runtime-wide counts before mutations.
 * Registration changes require both zero; an execution stays active while
 * building its first batch, not merely while exposing a result row. */
int32_t gs_host_set_activity(uint64_t context, uint64_t executions, uint64_t cursors);
int32_t gs_host_register(uint64_t context, const gs_host_definition *, uint64_t *id);
int32_t gs_host_unregister(uint64_t context, uint64_t id);
/* Names are already SQL-normalized; comparisons are exact bytes. Overloads
 * differ by exact argument descriptors, never by return type. No callback runs.
 * Metadata pointers are registry-owned until unregister/destroy. */
int32_t gs_host_lookup(uint64_t context, uint32_t kind, gs_bytes name,
                       uint64_t argument_count, const gs_type *, uint64_t *id);
int32_t gs_host_describe(uint64_t context, uint64_t id, gs_host_metadata *);
/* Exact metadata admission/copy for the Goose boundary. required validates the
 * complete definition metadata without callbacks. describe_copy writes one
 * aligned, caller-reserved region; every returned metadata pointer targets that
 * region and none references the original registration. Never partially copies. */
int32_t gs_host_metadata_required(const gs_host_metadata *, uint64_t *bytes);
int32_t gs_host_describe_copy(uint64_t context, uint64_t id,
    const gs_host_storage *, gs_host_metadata *, uint64_t *required_bytes);
/* Validate identity, kind, permission and exact argument descriptors without a
 * callback. STRICT skipping belongs to Goose, never to the native invocation. */
int32_t gs_host_check_call(uint64_t context, uint64_t id, uint32_t kind,
    uint64_t argument_count, const gs_value *, const gs_host_policy *,
    gs_host_metadata *);
/* Cheap guard for EVERY parent public C wrapper, before entering Goose. It
 * checks owner first, then returns MISUSE for API reentry during any callback.
 * Result setters and batch_publish are the only callback-time boundary calls. */
int32_t gs_host_api_guard(void);

/* Caller supplies bounded storage; callback executes exactly once, including
 * insufficient-buffer cases. Setter copies BEFORE returning to host code. No
 * size-query retry is permitted for volatile/effectful calls. required_bytes is
 * the actual requested output/message size even on LIMIT. No partial result is
 * published on failure. SQL domain/UTF-8 validation remains the Goose caller's
 * responsibility after success. Args are borrowed only for the callback. */
int32_t gs_host_invoke(uint64_t context, uint64_t id, uint64_t argument_count,
                        const gs_value *, const gs_host_policy *,
                        const gs_host_storage *, gs_host_result *);
int32_t gs_host_result_value(gs_result_builder *, const gs_value *);
int32_t gs_host_result_null(gs_result_builder *, const gs_type *);
int32_t gs_host_result_error(gs_result_builder *, const gs_host_error *);

/* Bookkeeping is reserved BEFORE begin; success owns a snapshot even when the
 * host snapshot pointer is NULL. A callback begin failure never calls end.
 * If host begin succeeds but bridge validation fails, native immediately ends
 * exactly once and reports any secondary error in result.cleanup_*; every
 * failed API begin leaves snapshot zero. After DONE or error, next is forbidden;
 * the caller MUST explicitly end successful snapshots on
 * done/error/cancel/reset/finalize. end consumes its token even on callback error
 * and is never retried. primary_status, if nonzero, wins the return value;
 * cleanup_result separately preserves the end error/message. End cannot be
 * denied by capability policy after begin has acquired a resource. */
int32_t gs_host_snapshot_begin(uint64_t context, uint64_t provider,
    uint64_t argument_count, const gs_value *, const gs_host_policy *,
    const gs_host_storage *, gs_host_result *, uint64_t *snapshot);
int32_t gs_host_snapshot_next(uint64_t context, uint64_t snapshot,
    uint64_t max_rows, uint64_t byte_budget, const gs_host_policy *,
    const gs_host_storage *batch_storage, gs_host_batch_result *,
    const gs_host_storage *error_storage, gs_host_result *error_result);
int32_t gs_host_snapshot_end(uint64_t context, uint64_t *snapshot,
    uint32_t reason, int32_t primary_status, const gs_host_policy *,
    const gs_host_storage *, gs_host_result *cleanup_result);
/* next calls publish exactly once for GS_ROW, never for GS_DONE. A failed
 * publish may be returned directly as its error status; it is never retried.
 * Host calls publish while all borrowed data is live; copying occurs inside.
 * Destination must be aligned to _Alignof(max_align_t), does not overlap source
 * views, and holds columns plus payload/validity/offset arrays and padding.
 * byte_budget and policy.max_result_bytes bound that COMPLETE representation.
 * Reported required_bytes includes all padding, never just host payload bytes.
 * GS_ROW must contain >0 rows. All lengths/offsets/bitmaps/schema are checked. */
int32_t gs_host_batch_publish(gs_host_batch_builder *, const gs_batch_view *);

#ifdef GS_HOST_TESTING
/* Deterministic hooks exist only when compiling host.c and fixture with this
 * macro. fail_allocation(1) fails the next context allocation; zero disables. */
void gs_host_test_fail_allocation(uint64_t ordinal);
int32_t gs_host_test_epoch(uint64_t context, uint64_t epoch);
int32_t gs_host_test_generation(uint64_t context, uint64_t id, uint32_t generation,
                                uint64_t *replacement_id);
int32_t gs_host_test_snapshot_generation(uint64_t context, uint64_t id, uint32_t generation,
                                         uint64_t *replacement_id);
#endif

#ifdef __cplusplus
}
#endif
#endif
