#ifndef GOOSSQL_PLATFORM_INTERNAL_H
#define GOOSSQL_PLATFORM_INTERNAL_H

#include "native.h"
#include <stddef.h>
#include <stdint.h>

#define GS_NATIVE_KIND_FILE UINT32_C(1)
#define GS_NATIVE_KIND_DIRECTORY UINT32_C(2)

static inline int32_t gs_native_result(gs_native_error *error, int32_t code, uint32_t platform_code)
{
    if (error != NULL) {
        error->code = code;
        error->platform_code = platform_code;
        error->cleanup_platform_code = 0;
        error->reserved = 0;
    }
    return code;
}
int32_t gs_native_owner_check(gs_native_error *error);
int32_t gs_native_reserve(gs_native_handle *out, gs_native_error *error);
void gs_native_activate(gs_native_handle id, intptr_t value, uint32_t kind);
void gs_native_forget(gs_native_handle id);
int32_t gs_native_lookup(gs_native_handle id, uint32_t kind, intptr_t *value,
                          gs_native_error *error);
int32_t gs_native_validate_name(const uint8_t *name, uint64_t length,
                                gs_native_error *error);

#endif
