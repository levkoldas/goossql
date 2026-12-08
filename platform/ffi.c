#include "ffi.h"
#include "../include/goossql_types.h"
#include "native.h"
#include <stddef.h>
#include <string.h>

_Static_assert(sizeof(void *) == 8, "Goose SQL requires a 64-bit pointer ABI");
_Static_assert(sizeof(uintptr_t) == 8, "Goose SQL requires 64-bit uintptr_t");
_Static_assert(sizeof(double) == 8, "Goose SQL requires binary64 storage");
_Static_assert(sizeof(gs_type) == 8, "gs_type ABI");
_Static_assert(sizeof(gs_bytes) == 16, "gs_bytes ABI");
_Static_assert(sizeof(gs_value) == 48, "gs_value ABI");
_Static_assert(offsetof(gs_value, integer) == 16, "gs_value integer ABI");
_Static_assert(offsetof(gs_value, real) == 24, "gs_value real ABI");
_Static_assert(offsetof(gs_value, bytes) == 32, "gs_value bytes ABI");
_Static_assert(sizeof(gs_field) == 32, "gs_field ABI");
_Static_assert(sizeof(gs_column_view) == 88, "gs_column_view ABI");
_Static_assert(sizeof(gs_batch_view) == 32, "gs_batch_view ABI");

uint64_t goose_sql_native_address(const uint8_t *byte)
{
    return (uint64_t)(uintptr_t)byte;
}

uint32_t goose_sql_native_little_endian(void)
{
    const uint16_t one = 1;
    return *(const uint8_t *)&one;
}

uint32_t goose_sql_native_alignment(void)
{
    return (uint32_t)_Alignof(max_align_t);
}

/* Goose references can point to packed fields, even when the corresponding
 * carrier has the same size and offsets as a C record. Marshal fixed-size
 * operands through naturally aligned C objects. Variable byte buffers remain
 * borrowed, with no copy or change to the native storage/qualification policy. */
_Static_assert(sizeof(gs_native_error) == 16 && sizeof(gs_native_capabilities) == 32 &&
    sizeof(gs_native_file_info) == 40 && sizeof(gs_native_memory_plan_result) == 72 &&
    sizeof(gs_native_memory_stats_result) == 80, "Goose native carrier sizes");

#define NATIVE_COPY(dst, value) memcpy((dst), &(value), sizeof(value))
#define NATIVE_READ(value, src) memcpy(&(value), (src), sizeof(value))
#define NATIVE_CALL(operation) \
    gs_native_error error; \
    int32_t status = (operation); \
    NATIVE_COPY(goose_error, error)
#define NATIVE_STATUS(name, parameters, arguments) \
    int32_t goose_sql_native_##name parameters { \
        NATIVE_CALL(gs_native_##name arguments); \
        return status; \
    }
#define NATIVE_OUTPUT(name, parameters, type, arguments) \
    int32_t goose_sql_native_##name parameters { \
        type result; \
        NATIVE_CALL(gs_native_##name arguments); \
        if (status == GS_NATIVE_OK) NATIVE_COPY(out, result); \
        return status; \
    }
#define NATIVE_INITIALIZED(name, parameters, type, arguments) \
    int32_t goose_sql_native_##name parameters { \
        type result; \
        NATIVE_READ(result, out); \
        NATIVE_CALL(gs_native_##name arguments); \
        NATIVE_COPY(out, result); \
        return status; \
    }

NATIVE_STATUS(init, (void *goose_error), (&error))
NATIVE_STATUS(shutdown, (void *goose_error), (&error))
NATIVE_STATUS(set_metadata_ceiling, (uint64_t bytes, void *goose_error), (bytes, &error))
NATIVE_OUTPUT(runtime_identity, (void *out, void *goose_error), uint64_t, (&result, &error))
NATIVE_OUTPUT(get_capabilities, (void *out, void *goose_error),
    gs_native_capabilities, (&result, &error))
NATIVE_OUTPUT(directory_durable_qualified, (uint64_t directory, void *out, void *goose_error),
    uint32_t, (directory, &result, &error))
NATIVE_INITIALIZED(memory_plan, (uint64_t resources, uint64_t tokens, void *out, void *goose_error),
    gs_native_memory_plan_result, (resources, tokens, &result, &error))
NATIVE_INITIALIZED(memory_stats, (void *out, void *goose_error),
    gs_native_memory_stats_result, (&result, &error))
NATIVE_INITIALIZED(open_directory, (const uint8_t *path, uint64_t length, void *out, void *goose_error),
    gs_native_handle, (path, length, &result, &error))
NATIVE_INITIALIZED(open_existing, (uint64_t directory, const uint8_t *name, uint64_t length,
    uint32_t access, void *out, void *goose_error), gs_native_handle, (directory, name, length, access, &result, &error))
NATIVE_INITIALIZED(create_exclusive, (uint64_t directory, const uint8_t *name, uint64_t length,
    void *out, void *goose_error), gs_native_handle, (directory, name, length, &result, &error))
NATIVE_INITIALIZED(create_private_directory, (uint64_t directory, const uint8_t *name, uint64_t length,
    void *out, void *goose_error), gs_native_handle, (directory, name, length, &result, &error))
NATIVE_INITIALIZED(open_child_directory, (uint64_t directory, const uint8_t *name, uint64_t length,
    void *out, void *goose_error), gs_native_handle, (directory, name, length, &result, &error))
NATIVE_INITIALIZED(close, (void *out, void *goose_error), gs_native_handle, (&result, &error))
NATIVE_INITIALIZED(pread, (uint64_t file, uint8_t *buffer, uint64_t length, uint64_t offset,
    void *out, void *goose_error), uint64_t, (file, buffer, length, offset, &result, &error))
NATIVE_INITIALIZED(pwrite, (uint64_t file, const uint8_t *buffer, uint64_t length, uint64_t offset,
    void *out, void *goose_error), uint64_t, (file, buffer, length, offset, &result, &error))
NATIVE_STATUS(truncate, (uint64_t file, uint64_t size, void *goose_error), (file, size, &error))
NATIVE_STATUS(file_sync, (uint64_t file, void *goose_error), (file, &error))
NATIVE_STATUS(directory_sync, (uint64_t directory, void *goose_error), (directory, &error))
NATIVE_STATUS(atomic_publish_no_replace, (uint64_t directory, const uint8_t *from, uint64_t from_length,
    const uint8_t *to, uint64_t to_length, void *goose_error), (directory, from, from_length, to, to_length, &error))
NATIVE_STATUS(atomic_replace, (uint64_t directory, const uint8_t *from, uint64_t from_length,
    const uint8_t *to, uint64_t to_length, void *goose_error), (directory, from, from_length, to, to_length, &error))
NATIVE_STATUS(unlink, (uint64_t directory, const uint8_t *name, uint64_t length, void *goose_error),
    (directory, name, length, &error))
NATIVE_STATUS(remove_directory, (uint64_t directory, const uint8_t *name, uint64_t length, void *goose_error),
    (directory, name, length, &error))
NATIVE_OUTPUT(file_identity, (uint64_t file, void *out, void *goose_error), gs_native_file_info, (file, &result, &error))
NATIVE_STATUS(lock_shared, (uint64_t file, void *goose_error), (file, &error))
NATIVE_STATUS(lock_exclusive, (uint64_t file, void *goose_error), (file, &error))
NATIVE_STATUS(unlock, (uint64_t file, void *goose_error), (file, &error))
NATIVE_STATUS(random_bytes, (uint8_t *buffer, uint64_t length, void *goose_error), (buffer, length, &error))
NATIVE_OUTPUT(monotonic_clock, (void *out, void *goose_error), uint64_t, (&result, &error))
NATIVE_OUTPUT(utc_clock, (void *out, void *goose_error), int64_t, (&result, &error))

int32_t goose_sql_native_directory_next(uint64_t directory, void *goose_cursor,
    uint8_t *name, uint64_t capacity, void *goose_length, void *goose_kind, void *goose_error)
{
    uint64_t cursor, length;
    uint32_t kind;
    NATIVE_READ(cursor, goose_cursor);
    NATIVE_CALL(gs_native_directory_next(directory, &cursor, name, capacity, &length, &kind, &error));
    NATIVE_COPY(goose_cursor, cursor);
    NATIVE_COPY(goose_length, length);
    NATIVE_COPY(goose_kind, kind);
    return status;
}

int32_t goose_sql_native_process_identity(void *goose_pid, void *goose_high,
    void *goose_low, void *goose_error)
{
    uint64_t pid, high, low;
    NATIVE_CALL(gs_native_process_identity(&pid, &high, &low, &error));
    if (status == GS_NATIVE_OK) {
        NATIVE_COPY(goose_pid, pid);
        NATIVE_COPY(goose_high, high);
        NATIVE_COPY(goose_low, low);
    }
    return status;
}

int32_t goose_sql_native_secure_temp_create(uint64_t directory, uint8_t *name,
    uint64_t capacity, void *goose_length, void *out, void *goose_error)
{
    uint64_t length, handle;
    NATIVE_READ(length, goose_length);
    NATIVE_READ(handle, out);
    NATIVE_CALL(gs_native_secure_temp_create(directory, name, capacity, &length, &handle, &error));
    NATIVE_COPY(goose_length, length);
    NATIVE_COPY(out, handle);
    return status;
}

int32_t goose_sql_native_cancel_token_create(void *out, void *goose_error)
{
    uint64_t id;
    NATIVE_READ(id, out);
    gs_native_cancel_token *token = (gs_native_cancel_token *)(uintptr_t)id;
    NATIVE_CALL(gs_native_cancel_token_create(&token, &error));
    id = (uintptr_t)token;
    NATIVE_COPY(out, id);
    return status;
}

NATIVE_OUTPUT(cancel_generation, (uint64_t token, void *out, void *goose_error), uint64_t,
    ((gs_native_cancel_token *)(uintptr_t)token, &result, &error))
NATIVE_OUTPUT(cancel_reset, (uint64_t token, void *out, void *goose_error), uint64_t,
    ((gs_native_cancel_token *)(uintptr_t)token, &result, &error))
NATIVE_OUTPUT(cancel_poll, (uint64_t token, void *out, void *goose_error), uint32_t,
    ((gs_native_cancel_token *)(uintptr_t)token, &result, &error))

void goose_sql_native_cancel_request(uint64_t token, uint64_t generation)
{
    gs_native_cancel_request((gs_native_cancel_token *)(uintptr_t)token, generation);
}

int32_t goose_sql_native_cancel_token_destroy(void *out, void *goose_error)
{
    uint64_t id;
    NATIVE_READ(id, out);
    gs_native_cancel_token *token = (gs_native_cancel_token *)(uintptr_t)id;
    NATIVE_CALL(gs_native_cancel_token_destroy(&token, &error));
    if (status == GS_NATIVE_OK) {
        id = 0;
        NATIVE_COPY(out, id);
    }
    return status;
}
