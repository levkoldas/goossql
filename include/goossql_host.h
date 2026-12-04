#ifndef GOOSSQL_HOST_H
#define GOOSSQL_HOST_H

#include "goossql_types.h"

#ifdef __cplusplus
extern "C" {
#endif

#define GS_HOST_SCALAR UINT32_C(1)
#define GS_HOST_PROVIDER UINT32_C(2)
#define GS_HOST_END_DONE UINT32_C(1)
#define GS_HOST_END_ERROR UINT32_C(2)
#define GS_HOST_END_CANCEL UINT32_C(3)
#define GS_HOST_END_RESET UINT32_C(4)

typedef struct gs_host_batch_builder gs_host_batch_builder;
typedef void (*gs_host_scalar_callback)(void *, uint64_t, const gs_value *, gs_result_builder *);
typedef int32_t (*gs_host_begin_callback)(void *, uint64_t, const gs_value *, void **,
                                         gs_result_builder *);
typedef int32_t (*gs_host_next_callback)(void *, void *, uint64_t, uint64_t,
                                        gs_host_batch_builder *, gs_result_builder *);
typedef int32_t (*gs_host_end_callback)(void *, void *, uint32_t, gs_result_builder *);

/* Every new boundary record requires the exact header before any other member
 * is read. Initialize output records to zero, then set their two header words.
 * Shared gs_type/gs_value/gs_field/gs_column_view are fixed-layout descriptors,
 * not extensible option records. All reserved members must remain zero. */
typedef struct gs_host_config {
    uint32_t struct_size, abi_revision;
    uint32_t registration_capacity, snapshot_capacity;
    uint64_t metadata_bytes_per_registration;
    uint64_t memory_budget;
    uint64_t reserved;
} gs_host_config;

typedef struct gs_host_metadata {
    uint32_t struct_size, abi_revision;
    uint32_t kind, volatility;
    uint32_t external_effects, null_policy;
    uint64_t required_capabilities;
    gs_bytes name;
    uint64_t argument_count;
    const gs_type *arguments;
    gs_type result_type;
    uint64_t column_count;
    const gs_field *columns;
    uint64_t estimated_rows, estimated_bytes;
} gs_host_metadata;

typedef struct gs_host_definition {
    uint32_t struct_size, abi_revision;
    gs_host_metadata metadata;
    void *context;
    gs_host_scalar_callback scalar;
    gs_host_begin_callback begin;
    gs_host_next_callback next_batch;
    gs_host_end_callback end;
    uint64_t reserved;
} gs_host_definition;

typedef struct gs_host_policy {
    uint32_t struct_size, abi_revision;
    uint64_t allowed_capabilities;
    uint32_t allow_external_effects, reserved;
    uint64_t max_result_bytes, max_error_bytes;
} gs_host_policy;

typedef struct gs_host_storage {
    uint32_t struct_size, abi_revision;
    uint8_t *data;
    uint64_t capacity;
} gs_host_storage;

typedef struct gs_host_error {
    uint32_t struct_size, abi_revision;
    int32_t code;
    uint32_t subcode;
    uint64_t object_id;
    gs_bytes message;
    uint64_t reserved;
} gs_host_error;

typedef struct gs_host_result {
    uint32_t struct_size, abi_revision;
    gs_value value;
    int32_t code;
    uint32_t subcode;
    uint64_t object_id, required_bytes;
    gs_bytes message;
    /* host_code preserves a callback error even if copying its message fails.
     * Failed begin after host success reports its internal end separately.
     * cleanup_message shares storage after the primary message; insufficient
     * tail space reports cleanup_code=LIMIT, never truncates either message. */
    int32_t host_code, cleanup_code, cleanup_host_code;
    uint32_t cleanup_subcode;
    uint64_t cleanup_object_id, cleanup_required_bytes;
    gs_bytes cleanup_message;
} gs_host_result;

typedef struct gs_host_batch_result {
    uint32_t struct_size, abi_revision;
    gs_batch_view batch;
    uint64_t required_bytes;
} gs_host_batch_result;

typedef struct gs_host_stats {
    uint32_t struct_size, abi_revision;
    uint64_t retained_bytes, peak_bytes, epoch;
    uint64_t registrations, snapshots, callbacks;
    uint64_t retired_registrations, retired_snapshots;
    uint64_t active_executions, active_cursors;
} gs_host_stats;
/* Callback builders are borrowed only during their callback. Setters copy
 * bytes before returning; no volatile callback is replayed to size a result. */
GS_API int32_t gs_host_result_value(gs_result_builder *, const gs_value *);
GS_API int32_t gs_host_result_null(gs_result_builder *, const gs_type *);
GS_API int32_t gs_host_result_error(gs_result_builder *, const gs_host_error *);
GS_API int32_t gs_host_batch_publish(gs_host_batch_builder *, const gs_batch_view *);

#ifdef __cplusplus
}
#endif
#endif
