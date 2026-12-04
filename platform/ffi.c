#include "ffi.h"
#include "../include/goossql_types.h"
#include <stddef.h>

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
