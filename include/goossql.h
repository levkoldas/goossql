#ifndef GOOSSQL_H
#define GOOSSQL_H

#include "goossql_types.h"
#include "goossql_host.h"
#include "goossql_arrow.h"

#ifdef __cplusplus
extern "C" {
#endif

#define GS_API_REVISION UINT32_C(1)
#define GS_OPEN_MEMORY UINT64_C(1)
#define GS_OPEN_READ_ONLY UINT64_C(2)
#define GS_OPEN_IMMUTABLE UINT64_C(4)
#define GS_EACH_AUTOCOMMIT UINT32_C(1)
#define GS_ATOMIC UINT32_C(2)
#define GS_EXECUTE_MANY_DEFAULT UINT32_C(0)
#define GS_SUBCODE_ABI_MISMATCH UINT32_C(1)
#define GS_SUBCODE_INVALID_HANDLE UINT32_C(2)
#define GS_SUBCODE_WRONG_THREAD UINT32_C(3)
#define GS_SUBCODE_SYNTAX_INVALID_UTF8 UINT32_C(1)
#define GS_SUBCODE_TYPE_INVALID_JSON UINT32_C(1)
#define GS_SUBCODE_TYPE_INVALID_JSON_POINTER UINT32_C(2)
#define GS_SUBCODE_TYPE_JSON_KIND UINT32_C(3)
#define GS_SUBCODE_TYPE_INVALID_UTF8 UINT32_C(4)
#define GS_SUBCODE_CORRUPT_INVALID_UTF8 UINT32_C(1)
#define GS_EFFECT_UNCHANGED INT32_C(0)
#define GS_EFFECT_STATEMENT_ROLLED_BACK INT32_C(1)
#define GS_EFFECT_TRANSACTION_ROLLED_BACK INT32_C(2)
#define GS_EFFECT_TRANSACTION_OPEN INT32_C(3)
#define GS_EFFECT_COMMITTED INT32_C(4)
#define GS_EFFECT_RETIRED INT32_C(5)
#define GS_EFFECT_UNKNOWN INT32_C(6)
#define GS_STATE_AUTOCOMMIT UINT32_C(0)
#define GS_STATE_TRANSACTION UINT32_C(1)
#define GS_STATE_COMMITTING UINT32_C(2)
#define GS_STATE_CLEANUP_PENDING UINT32_C(3)
#define GS_STATE_RETIRED UINT32_C(4)
#define GS_STATE_ROLLBACK_ONLY UINT32_C(5)
#define GS_PHASE_OPEN UINT32_C(1)
#define GS_PHASE_PREPARE UINT32_C(2)
#define GS_PHASE_BIND UINT32_C(3)
#define GS_PHASE_EXECUTE UINT32_C(4)
#define GS_PHASE_COMMIT UINT32_C(5)
#define GS_PHASE_ROLLBACK UINT32_C(6)
#define GS_PHASE_CLEANUP UINT32_C(7)
#define GS_PHASE_CLOSE UINT32_C(8)
#define GS_PHASE_COPY UINT32_C(9)
#define GS_PHASE_SOURCE UINT32_C(10)
#define GS_SUBCODE_CONSTRAINT_UNIQUE UINT32_C(1)
#define GS_SUBCODE_CONSTRAINT_FOREIGN_KEY UINT32_C(2)
#define GS_SUBCODE_CONSTRAINT_NOT_NULL UINT32_C(3)
#define GS_SUBCODE_CONSTRAINT_CHECK UINT32_C(4)
#define GS_SUBCODE_CONSTRAINT_GENERATED_CYCLE UINT32_C(5)
#define GS_SUBCODE_CONSTRAINT_MUTATION_CONFLICT UINT32_C(6)
#define GS_SUBCODE_CONSTRAINT_UPSERT_CARDINALITY UINT32_C(7)
#define GS_SUBCODE_CONSTRAINT_GENERATED_COLUMN UINT32_C(8)
#define GS_SUBCODE_LIMIT_QUERY_MEMORY UINT32_C(1)
#define GS_SUBCODE_LIMIT_TRANSACTION_MEMORY UINT32_C(2)
#define GS_SUBCODE_LIMIT_INDEX_KEY UINT32_C(3)
#define GS_SUBCODE_LIMIT_METADATA UINT32_C(4)
#define GS_SUBCODE_LIMIT_ROW_BYTES UINT32_C(5)
#define GS_SUBCODE_LIMIT_VALUE_BYTES UINT32_C(6)
#define GS_SUBCODE_LIMIT_WORK UINT32_C(7)
#define GS_SUBCODE_LIMIT_RECURSION UINT32_C(8)
#define GS_SUBCODE_LIMIT_NATIVE_IO UINT32_C(9)
#define GS_SUBCODE_LIMIT_TEMP_BYTES UINT32_C(10)
#define GS_SUBCODE_LIMIT_TEMP_DESCRIPTORS UINT32_C(11)
#define GS_SUBCODE_LIMIT_INDEX_CELL UINT32_C(12)
#define GS_SUBCODE_BUSY_ACTIVE_CURSOR UINT32_C(1)
#define GS_SUBCODE_BUSY_BACKUP_ACTIVE UINT32_C(2)
#define GS_SUBCODE_BUSY_ACTIVE_STATEMENT UINT32_C(3)
#define GS_SUBCODE_BUSY_LOCK UINT32_C(4)
#define GS_SUBCODE_IO_OPEN UINT32_C(1)
#define GS_SUBCODE_IO_READ UINT32_C(2)
#define GS_SUBCODE_IO_WRITE UINT32_C(3)
#define GS_SUBCODE_IO_SYNC UINT32_C(4)
#define GS_SUBCODE_IO_RENAME UINT32_C(5)
#define GS_SUBCODE_IO_UNLINK UINT32_C(6)
#define GS_SUBCODE_IO_CLOSE UINT32_C(7)

/* Exact-current records: zero-initialize, set both header words, then configure.
 * Unknown sizes/revisions/flags and nonzero reserved words are rejected before
 * configuration fields are consumed. Fixed gs_type/gs_value descriptors are
 * shared unchanged with callback and native batch builders. */
typedef struct gs_runtime_options {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint64_t runtime_limit, native_metadata_bytes, export_bytes;
} gs_runtime_options;

typedef struct gs_limits {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint64_t clean_bytes, dirty_bytes, query_bytes, metadata_bytes;
    uint64_t private_database_bytes, total_bytes;
} gs_limits;

typedef struct gs_execution_options {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint64_t work_units, poll_interval, io_calls, deadline_ns;
    gs_cancel_token *cancel_token;
    uint64_t compilation_bytes, execution_bytes;
    uint64_t allowed_capabilities;
    uint32_t allow_external_effects, reserved32;
    uint64_t sql_bytes, identifier_bytes, parse_tokens, parse_nodes, parse_edges, parse_nesting;
    uint64_t compilation_work, bind_nodes, bind_instructions, constant_bytes, bind_nesting;
    uint64_t row_bytes, expression_bytes, execution_nesting, recursive_rows, recursive_iterations, merge_fan_in;
    uint64_t provider_batch_rows, provider_batch_bytes, provider_error_bytes, scalar_arguments;
    uint64_t max_result_bytes, max_error_bytes;
} gs_execution_options;

typedef struct gs_open_options {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    gs_limits limits;
    gs_execution_options execution;
    uint64_t memory_bytes, dirty_bytes, clean_frames, pin_capacity;
    uint64_t catalog_bytes, temporary_bytes, temporary_descriptors;
} gs_open_options;

typedef struct gs_capability_info {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint32_t platform, qualified_durable;
    uint64_t implemented_primitives, qualified_primitives;
} gs_capability_info;

typedef struct gs_error_details {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    int32_t category;
    uint32_t subcode, phase;
    int32_t effect;
    int64_t span_start, span_end;
    uint64_t object_id, constraint_id, row;
    int32_t native_status;
    uint32_t platform_code, native_cleanup_code;
    int32_t cleanup_status, rollback_status, restore_status, thaw_status;
    int32_t secondary_native_status;
    uint32_t secondary_platform_code, secondary_subcode;
    int32_t host_code;
    uint32_t reserved32;
    uint64_t required_bytes, available_bytes;
} gs_error_details;

typedef struct gs_memory_statistics {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint64_t live_bytes[6], retained_bytes[6], pending_bytes[6], grants[6];
    uint64_t runtime_retained_bytes, runtime_peak_bytes, runtime_limit_bytes;
} gs_memory_statistics;

typedef struct gs_statement_counters_info {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint32_t version, reserved32;
    uint64_t epoch;
    uint64_t rows_scanned, rows_emitted, index_probes, key_comparisons, decoded_bytes;
    uint64_t cache_hits, cache_misses, peak_live_bytes, peak_retained_bytes;
    uint64_t spill_bytes_written, spill_bytes_read, hash_partitions, sort_runs, work_units;
    /* Actual completed native transfers, including known failed prefixes.
     * Sync counts file/directory fsync attempts, even failures; journal bytes
     * include staging/seal/marker writes only (a subset of native writes). */
    uint64_t native_read_bytes, native_write_bytes, sync_operations, journal_bytes_written;
    /* Canonical NEW row-image bytes for applied DML INSERT/UPDATE, OLD for
     * DELETE; includes trigger/cascade work later rolled back, excludes
     * coalesced no-ops. Native write amplification is native_write_bytes /
     * logical_mutation_bytes only when this denominator is nonzero. */
    uint64_t logical_mutation_bytes;
    uint64_t timings_ns[4];
    uint32_t active[4];
} gs_statement_counters_info;
GS_API int32_t gs_statement_counters(gs_statement, gs_statement_counters_info *);

typedef struct gs_administration_options {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    gs_execution_options execution;
    uint32_t integrity, reserved32;
    uint64_t pages_per_step, sort_bytes, bitmap_bytes, byte_limit;
} gs_administration_options;
#define GS_INTEGRITY_QUICK UINT32_C(1)
#define GS_INTEGRITY_FULL UINT32_C(2)
#define GS_BACKUP_COPYING INT32_C(1)
#define GS_BACKUP_READY_TO_PUBLISH INT32_C(2)
#define GS_BACKUP_PUBLISHED INT32_C(3)
#define GS_BACKUP_CANCELLED INT32_C(4)
#define GS_BACKUP_FAILED INT32_C(5)
#define GS_BACKUP_UNKNOWN INT32_C(6)
#define GS_BACKUP_PHASE_PREFLIGHT INT32_C(0)
#define GS_BACKUP_PHASE_COPY INT32_C(1)
#define GS_BACKUP_PHASE_VALIDATION INT32_C(2)
#define GS_BACKUP_PHASE_PUBLICATION INT32_C(3)
#define GS_BACKUP_PHASE_CLEANUP INT32_C(4)

typedef struct gs_backup_manifest {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint8_t source_uuid[16], backup_uuid[16];
    uint64_t source_sequence;
    uint32_t format_revision, page_bytes, sql_revision, catalog_revision;
    uint32_t key_revision, checksum_revision;
    uint8_t registry[16];
    uint64_t file_bytes;
    uint8_t sha256[32];
    uint32_t restored, reserved32;
} gs_backup_manifest;

typedef struct gs_backup_progress_info {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    int32_t category;
    uint32_t subcode;
    int32_t state, effect, phase, cleanup_status, native_status;
    uint32_t platform_code, cleanup_platform_code, cleanup_pending;
    uint64_t copied_pages, total_pages;
    uint32_t has_manifest, reserved32;
    gs_backup_manifest manifest;
} gs_backup_progress_info;

typedef struct gs_integrity_result {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    int32_t category, cleanup_status, native_status;
    uint32_t platform_code, finding_code, reserved32;
    uint64_t page_id, object_id, row_id;
    uint64_t pages_read, rows_checked, index_entries;
    uint64_t detail_bytes;
    uint8_t detail[96];
} gs_integrity_result;

typedef struct gs_parameter_set {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint64_t count;
    const gs_value *values;
} gs_parameter_set;
typedef struct gs_execute_many_result {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    int32_t category, cleanup_status;
    uint64_t failed_index, completed, affected_rows;
} gs_execute_many_result;

#define GS_TRACE_BEFORE_PREPARE UINT32_C(1)
#define GS_TRACE_AFTER_PREPARE UINT32_C(2)
#define GS_TRACE_BEFORE_STEP UINT32_C(3)
#define GS_TRACE_AFTER_STEP UINT32_C(4)
#define GS_TRACE_BEFORE_RESET UINT32_C(5)
#define GS_TRACE_AFTER_RESET UINT32_C(6)
#define GS_TRACE_BEFORE_FINALIZE UINT32_C(7)
#define GS_TRACE_AFTER_FINALIZE UINT32_C(8)
typedef struct gs_trace_event {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint32_t event;
    int32_t kind, category;
    uint32_t reserved32;
    uint64_t runtime_id, object_id;
    uint64_t rows_scanned, rows_emitted, work_units, peak_live_bytes, peak_retained_bytes;
    uint64_t native_read_bytes, native_write_bytes, sync_operations, journal_bytes_written;
    uint64_t logical_mutation_bytes;
} gs_trace_event;
typedef void (*gs_trace_callback)(void *, const gs_trace_event *);
typedef struct gs_trace_options {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    gs_trace_callback callback;
    void *context;
} gs_trace_options;
GS_API int32_t gs_set_trace(const gs_trace_options *);

typedef struct gs_version_details {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint32_t api_revision, format_revision, sql_revision, catalog_revision, key_revision;
    uint32_t checksum_revision, schema_expression_revision, statistics_revision;
    uint32_t platform, qualified_durable;
    uint64_t registry_bytes, qualified_primitives;
    uint8_t registry_sha256[32], build_sha256[32];
    gs_bytes compiler_revision; /* Library-owned UTF-8 bytes, no terminator. */
} gs_version_details;

/* Pass details_bytes=0 and details=NULL to discover the exact ABI. Otherwise
 * pass the exact record size and a current header. Both outputs are unchanged
 * on failure. This stateless call is safe before initialization and from any thread.
 * Initialization is once per loaded library. Other calls except cancel_request
 * and Arrow releases require the initializing thread; callback reentry fails.
 * Shutdown is BUSY while any connection, registration, token, job or Arrow node
 * remains. Successful shutdown releases the Goose runtime after its last frame. */
GS_API int32_t gs_version_info(uint32_t *abi_revision, uint64_t details_bytes, gs_version_details *details);
GS_API int32_t gs_runtime_options_default(gs_runtime_options *out);
GS_API int32_t gs_open_options_default(gs_open_options *out);
GS_API int32_t gs_execution_options_default(gs_execution_options *out);
GS_API int32_t gs_init(const gs_runtime_options *options);
GS_API int32_t gs_shutdown(void);
GS_API int32_t gs_capabilities(gs_capability_info *out);
GS_API int32_t gs_open(const uint8_t *path, uint64_t path_len,
                const gs_open_options *options, gs_connection *out);
GS_API int32_t gs_close(gs_connection *connection);
GS_API int32_t gs_transaction_state(gs_connection, uint32_t *out);
GS_API int32_t gs_get_limits(gs_connection, gs_limits *out);
GS_API int32_t gs_set_limits(gs_connection, const gs_limits *);
GS_API int32_t gs_memory_stats(gs_connection, gs_memory_statistics *out);
GS_API int32_t gs_set_temporary_directory(gs_connection, const uint8_t *path, uint64_t path_len);

GS_API int32_t gs_prepare(gs_connection connection, const uint8_t *sql,
                   uint64_t sql_len, gs_statement *out);
GS_API int32_t gs_prepare_with_options(gs_connection connection, const uint8_t *sql,
    uint64_t sql_len, const gs_execution_options *options, gs_statement *out);
GS_API int32_t gs_bind(gs_statement statement, uint32_t index, const gs_value *value);
GS_API int32_t gs_bind_name(gs_statement statement, const uint8_t *name,
                     uint64_t name_len, const gs_value *value);
GS_API int32_t gs_step(gs_statement statement);
GS_API int32_t gs_column(gs_statement statement, uint32_t index, gs_value *out);
GS_API int32_t gs_column_copy(gs_statement statement, uint32_t index, uint8_t *output,
                       uint64_t capacity, uint64_t *required);
GS_API int32_t gs_reset(gs_statement statement);
GS_API int32_t gs_clear_bindings(gs_statement statement);
GS_API int32_t gs_finalize(gs_statement *statement);
/* execute/many reject result columns before execution. Many's zero/default
 * mode is ATOMIC; failed_index is zero-based, UINT64_MAX when no input failed.
 * completed counts successful inputs, even when ATOMIC later rolls them back.
 * EACH_AUTOCOMMIT rejects an already-open caller transaction.
 * query prepares, copies the optional parameter set, and returns the first
 * ROW/DONE plus an owned iterator statement; finalize it after consumption. */
GS_API int32_t gs_execute(gs_statement, uint64_t *affected_rows);
GS_API int32_t gs_execute_many(gs_statement, const gs_parameter_set *, uint64_t count,
                        uint32_t mode, gs_execute_many_result *);
GS_API int32_t gs_query(gs_connection, const uint8_t *sql, uint64_t sql_len,
                 const gs_parameter_set *, gs_statement *out);
GS_API int32_t gs_parameter_count(gs_statement statement, uint64_t *out);
GS_API int32_t gs_parameter_name(gs_statement statement, uint32_t index,
                          uint8_t *output, uint64_t capacity, uint64_t *required);
GS_API int32_t gs_parameter_type(gs_statement statement, uint32_t index, gs_type *out);
GS_API int32_t gs_column_count(gs_statement statement, uint64_t *out);
GS_API int32_t gs_column_name(gs_statement statement, uint32_t index,
                       uint8_t *output, uint64_t capacity, uint64_t *required);
GS_API int32_t gs_column_type(gs_statement statement, uint32_t index, gs_type *out);
GS_API int32_t gs_affected_rows(gs_statement statement, uint64_t *out);
GS_API int32_t gs_error_info(gs_statement statement, gs_error_details *out);
GS_API int32_t gs_connection_error_info(gs_connection connection, gs_error_details *out);
GS_API int32_t gs_error_message_copy(gs_statement statement, uint8_t *output,
                              uint64_t capacity, uint64_t *required);
GS_API int32_t gs_connection_error_message_copy(gs_connection connection,
    uint8_t *output, uint64_t capacity, uint64_t *required);
GS_API int32_t gs_runtime_error_info(gs_error_details *out);
GS_API int32_t gs_runtime_error_message_copy(uint8_t *output, uint64_t capacity, uint64_t *required);

/* Copy APIs exclude a trailing NUL. (NULL,0) queries the exact byte count.
 * Non-query copies require exactly that capacity; no partial copy is published.
 * gs_column returns borrowed bytes valid until this statement advances/resets.
 * gs_bind copies variable bytes before returning. Parameter indices start at
 * one; column indices start at zero. Failed cleanup can retain a nonzero handle
 * for retry; successful finalize/close zeros the caller's handle. */
/* Request is the sole cross-thread function. The owner must join/quiesce every
 * requester before reset/destroy. Destroy is BUSY while a statement, connection
 * default or administration job retains the token. Generations never wrap. */
GS_API int32_t gs_cancel_token_create(gs_cancel_token **out);
GS_API uint64_t gs_cancel_generation(gs_cancel_token *token);
GS_API int32_t gs_cancel_reset(gs_cancel_token *token, uint64_t *generation);
GS_API void gs_cancel_request(gs_cancel_token *token, uint64_t expected_generation);
GS_API int32_t gs_cancel_token_destroy(gs_cancel_token **token);

GS_API int32_t gs_register_scalar(gs_connection connection, const gs_host_definition *, gs_function *out);
GS_API int32_t gs_register_table_function(gs_connection connection, const gs_host_definition *, gs_table_function *out);
GS_API int32_t gs_unregister_scalar(gs_function *);
GS_API int32_t gs_unregister_table_function(gs_table_function *);

GS_API int32_t gs_administration_options_default(gs_administration_options *);
/* create is exclusive and never replaces a file; open only opens existing
 * native files (or the explicit private-memory mode). Administrative paths name
 * a CLOSED destination. For restore, connection is the opened BACKUP SOURCE,
 * not an open destination. A nonzero cleanup/job handle always remains owned,
 * including failure; retry/cancel it before source close. Publication is gated
 * by actual qualified native capabilities, never by implemented bits alone. */
GS_API int32_t gs_create(const uint8_t *path, uint64_t path_len,
                  const gs_open_options *, gs_connection *out);
GS_API int32_t gs_backup_begin(gs_connection, const uint8_t *path, uint64_t path_len,
                        const gs_administration_options *, gs_backup_job *out);
GS_API int32_t gs_restore_begin(gs_connection, const uint8_t *path, uint64_t path_len,
    const gs_backup_manifest *optional_manifest, const gs_administration_options *, gs_backup_job *out);
GS_API int32_t gs_backup_step(gs_backup_job, uint64_t pages);
GS_API int32_t gs_backup_progress(gs_backup_job, gs_backup_progress_info *);
GS_API int32_t gs_backup_finish(gs_backup_job *);
GS_API int32_t gs_backup_cancel(gs_backup_job *);
GS_API int32_t gs_retry_job_cleanup(gs_backup_job *);
GS_API int32_t gs_backup(gs_connection, const uint8_t *path, uint64_t path_len,
                  const gs_administration_options *, gs_backup_progress_info *, gs_backup_job *cleanup);
GS_API int32_t gs_restore(gs_connection, const uint8_t *path, uint64_t path_len,
    const gs_backup_manifest *optional_manifest, const gs_administration_options *,
    gs_backup_progress_info *, gs_backup_job *cleanup);
GS_API int32_t gs_compact_to(gs_connection, const uint8_t *path, uint64_t path_len,
    const gs_administration_options *, gs_backup_progress_info *, gs_backup_job *cleanup);
GS_API int32_t gs_integrity_check(gs_connection, const gs_administration_options *,
                          gs_integrity_result *, gs_backup_job *cleanup);
GS_API int32_t gs_retry_cleanup(gs_connection, const gs_execution_options *);

#ifdef __cplusplus
}
#endif
#endif
