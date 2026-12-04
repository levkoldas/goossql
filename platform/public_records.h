#ifndef GOOSSQL_PUBLIC_RECORDS_H
#define GOOSSQL_PUBLIC_RECORDS_H

#include "../include/goossql.h"
#include <stddef.h>
#include <stdint.h>
#include <limits.h>
#include <string.h>

typedef struct { uint8_t *data; int64_t len; } gs_public_slice;
struct public_many_input { const gs_parameter_set *sets; uint64_t count; };
static int header(const void *record, size_t size)
{
    if (record == NULL) return 0;
    const uint32_t *words = record;
    return words[0] == size && words[1] == GS_ABI_REVISION;
}
static int record(const void *p, size_t size, uint64_t allowed)
{
    if (!header(p, size)) return 0;
    const uint64_t *words = (const uint64_t *)((const uint8_t *)p + 8);
    return (words[0] & ~allowed) == 0 && words[1] == 0 && words[2] == 0;
}
static int bytes(const void *p, uint64_t size)
{
    return size <= INT64_MAX && size <= PTRDIFF_MAX && size <= SIZE_MAX &&
        (size == 0 || (p != NULL && (uintptr_t)p <= UINTPTR_MAX - (uintptr_t)size));
}
static int value_shape(const gs_value *v)
{
    if (v == NULL || v->is_null > 1 || v->reserved != 0 || !bytes(v->bytes.data, v->bytes.size)) return 0;
    int variable = v->descriptor.tag == GS_TYPE_TEXT || v->descriptor.tag == GS_TYPE_BLOB;
    uint64_t real_bits; memcpy(&real_bits, &v->real, sizeof real_bits);
    if ((v->is_null || variable || v->descriptor.tag == GS_TYPE_DOUBLE) && v->integer != 0) return 0;
    if ((v->is_null || v->descriptor.tag != GS_TYPE_DOUBLE) && real_bits != 0) return 0;
    return !((v->is_null || !variable) && (v->bytes.data != NULL || v->bytes.size != 0));
}
static int manifest_header_valid(const gs_backup_manifest *p)
{
    return record(p, sizeof *p, 0) && p->reserved32 == 0;
}

#endif
