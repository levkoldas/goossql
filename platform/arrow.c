#include "arrow.h"
#include "internal.h"

#include <limits.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ARROW_CONTEXT_KIND UINT32_C(4)

struct arrow_context {
    atomic_uint_least64_t retained;
    atomic_uint_least64_t nodes;
    atomic_uint_least64_t schemas;
    atomic_uint_least64_t arrays;
    uint64_t peak;
    uint64_t cap;
    uint64_t exports;
};
struct allocation {
    struct arrow_context *context;
    void *raw;
    uint64_t capacity;
};
struct schema_node {
    struct allocation allocation;
    struct ArrowSchema value;
};
struct array_node {
    struct allocation allocation;
    struct ArrowArray value;
    const void *buffers[3];
};

#ifdef GS_ARROW_TESTING
static uint64_t fail_after = UINT64_MAX;
void gs_arrow_test_fail_after(uint64_t n) { fail_after = n; }
#endif

static int32_t result(gs_native_error *error, int32_t code)
{
    return gs_native_result(error, code, 0);
}

static int32_t native_failure(int32_t status, gs_native_error *error)
{
    int32_t code;
    switch (status) {
    case GS_NATIVE_BUSY: code = GS_BUSY; break;
    case GS_NATIVE_NOMEM:
    case GS_NATIVE_EXHAUSTED: code = GS_LIMIT; break;
    case GS_NATIVE_IO: code = GS_IO; break;
    default: code = GS_MISUSE; break;
    }
    if (error != NULL)
        error->code = code;
    return code;
}

static int32_t context_lookup(gs_native_handle id, struct arrow_context **out,
                             gs_native_error *error)
{
    intptr_t value;
    int32_t status = gs_native_lookup(id, ARROW_CONTEXT_KIND, &value, error);
    if (status != GS_NATIVE_OK)
        return native_failure(status, error);
    *out = (struct arrow_context *)value;
    return GS_OK;
}

static int add(uint64_t *value, uint64_t amount)
{
    if (amount > UINT64_MAX - *value)
        return 0;
    *value += amount;
    return *value <= SIZE_MAX;
}

static int padded(uint64_t size, uint64_t *out)
{
    if (size > UINT64_MAX - 63)
        return 0;
    *out = (size + 63) & ~UINT64_C(63);
    return *out <= SIZE_MAX;
}

static int bytes_valid(gs_bytes bytes)
{
    return bytes.size <= SIZE_MAX && ((bytes.data == NULL) == (bytes.size == 0));
}

/* UTF-8 field names are schema metadata, not SQL scalar validation. */
static int name_valid(gs_bytes name)
{
    if (!bytes_valid(name) || name.size > INT32_MAX)
        return 0;
    uint64_t i = 0;
    while (i < name.size) {
        uint32_t c = name.data[i++];
        if (c == 0)
            return 0;
        if (c < 128)
            continue;
        unsigned count;
        uint32_t minimum;
        if (c >= 0xc2 && c <= 0xdf) { count = 1; minimum = 0x80; c &= 0x1f; }
        else if (c >= 0xe0 && c <= 0xef) { count = 2; minimum = 0x800; c &= 0x0f; }
        else if (c >= 0xf0 && c <= 0xf4) { count = 3; minimum = 0x10000; c &= 7; }
        else return 0;
        if (count > name.size - i)
            return 0;
        for (unsigned j = 0; j < count; ++j) {
            uint32_t next = name.data[i++];
            if ((next & 0xc0) != 0x80)
                return 0;
            c = (c << 6) | (next & 0x3f);
        }
        if (c < minimum || c > 0x10ffff || (c >= 0xd800 && c <= 0xdfff))
            return 0;
    }
    return 1;
}

static size_t format_of(gs_type type, char format[32])
{
    const char *text;
    switch (type.tag) {
    case GS_TYPE_BOOLEAN: text = "b"; break;
    case GS_TYPE_BIGINT: text = "l"; break;
    case GS_TYPE_DOUBLE: text = "g"; break;
    case GS_TYPE_DECIMAL:
        if (type.precision == 0 || type.precision > 38 || type.scale > type.precision)
            return 0;
        return (size_t)snprintf(format, 32, "d:%u,%u",
            (unsigned)type.precision, (unsigned)type.scale) + 1;
    case GS_TYPE_TEXT: text = "u"; break;
    case GS_TYPE_BLOB: text = "z"; break;
    case GS_TYPE_DATE: text = "tdD"; break;
    case GS_TYPE_TIMESTAMP: text = "tsu:UTC"; break;
    default: return 0;
    }
    if (type.precision != 0 || type.scale != 0)
        return 0;
    size_t length = strlen(text) + 1;
    memcpy(format, text, length);
    return length;
}

static int bitmap_shape(gs_bytes bytes, uint64_t rows)
{
    if (bytes.size != (rows + 7) / 8)
        return 0;
    unsigned remainder = (unsigned)(rows & 7);
    return remainder == 0 || (bytes.data[bytes.size - 1] >> remainder) == 0;
}

static int32_t validate_column(const gs_arrow_column *column, uint64_t rows)
{
    if (column->struct_size != sizeof(*column) || column->abi_revision != GS_ABI_REVISION)
        return GS_MISUSE;
    if (column->flags != 0 || column->reserved[0] != 0 || column->reserved[1] != 0 ||
        column->nullable > 1 || !name_valid(column->name) ||
        !bytes_valid(column->validity) || !bytes_valid(column->offsets) ||
        !bytes_valid(column->data))
        return GS_MISUSE;
    if (column->null_count > rows || (column->null_count != 0 && !column->nullable))
        return GS_MISUSE;
    if (column->validity.size == 0) {
        if (column->null_count != 0)
            return GS_MISUSE;
    } else {
        if (!bitmap_shape(column->validity, rows))
            return GS_MISUSE;
        uint64_t valid = 0;
        for (uint64_t i = 0; i < column->validity.size; ++i) {
            uint8_t bits = column->validity.data[i];
            for (unsigned j = 0; j < 8; ++j)
                valid += (bits >> j) & 1;
        }
        if (rows - valid != column->null_count)
            return GS_MISUSE;
    }
    char format[32];
    if (format_of(column->type, format) == 0)
        return GS_MISUSE;
    uint64_t width;
    switch (column->type.tag) {
    case GS_TYPE_BOOLEAN:
        if (!bitmap_shape(column->data, rows))
            return GS_MISUSE;
        width = 0;
        break;
    case GS_TYPE_DATE: width = 4; break;
    case GS_TYPE_DECIMAL: width = 16; break;
    case GS_TYPE_TEXT:
    case GS_TYPE_BLOB: {
        if (column->offsets.size != (rows + 1) * 4 || column->data.size > INT32_MAX)
            return GS_MISUSE;
        int32_t previous = 0;
        for (uint64_t i = 0; i <= rows; ++i) {
            int32_t offset;
            memcpy(&offset, column->offsets.data + i * 4, 4);
            if (offset < previous || (i == 0 && offset != 0) ||
                (uint64_t)offset > column->data.size)
                return GS_MISUSE;
            previous = offset;
        }
        return (uint64_t)previous == column->data.size ? GS_OK : GS_MISUSE;
    }
    default: width = 8; break;
    }
    if (column->offsets.size != 0 ||
        (width != 0 && column->data.size != rows * width))
        return GS_MISUSE;
    return GS_OK;
}

static int schema_size(uint64_t children, uint64_t name_bytes, uint64_t format_bytes,
                       uint64_t *capacity)
{
    uint64_t size = sizeof(struct schema_node);
    if (!add(&size, children * sizeof(struct ArrowSchema *)) ||
        !add(&size, name_bytes + 1) || !add(&size, format_bytes) || !add(&size, 63))
        return 0;
    *capacity = size;
    return 1;
}

static int array_size(uint64_t children, const gs_arrow_column *column, uint64_t *capacity)
{
    uint64_t size = sizeof(struct array_node);
    if (!add(&size, children * sizeof(struct ArrowArray *)))
        return 0;
    if (column != NULL) {
        if (!padded(size, &size))
            return 0;
        gs_bytes buffers[3] = { column->validity, column->offsets, column->data };
        for (unsigned i = 0; i < 3; ++i) {
            uint64_t length;
            if (!padded(buffers[i].size, &length) || !add(&size, length))
                return 0;
        }
    }
    if (!add(&size, 63))
        return 0;
    *capacity = size;
    return 1;
}

uint64_t gs_arrow_context_required(void) { return sizeof(struct arrow_context); }

int32_t gs_arrow_required(const gs_arrow_batch *batch, gs_arrow_capacity *out,
                         gs_native_error *error)
{
    if (batch == NULL || out == NULL || batch->struct_size != sizeof(*batch) ||
        batch->abi_revision != GS_ABI_REVISION || out->struct_size != sizeof(*out) ||
        out->abi_revision != GS_ABI_REVISION)
        return result(error, GS_MISUSE);
    if (batch->flags != 0 || batch->reserved[0] != 0 || batch->reserved[1] != 0 ||
        out->reserved[0] != 0 || out->reserved[1] != 0 ||
        batch->rows == 0 || batch->column_count == 0 || batch->columns == NULL)
        return result(error, GS_MISUSE);
    if (batch->rows > GS_ARROW_MAX_ROWS || batch->column_count > GS_ARROW_MAX_COLUMNS ||
        batch->column_count > SIZE_MAX / sizeof(gs_arrow_column))
        return result(error, GS_LIMIT);
    uint64_t schema, array;
    if (!schema_size(batch->column_count, 0, 3, &schema) ||
        !array_size(batch->column_count, NULL, &array))
        return result(error, GS_LIMIT);
    for (uint64_t i = 0; i < batch->column_count; ++i) {
        const gs_arrow_column *column = &batch->columns[i];
        int32_t status = validate_column(column, batch->rows);
        if (status != GS_OK)
            return result(error, status);
        char format[32];
        uint64_t size;
        if (!schema_size(0, column->name.size, format_of(column->type, format), &size) ||
            !add(&schema, size) || !array_size(0, column, &size) || !add(&array, size))
            return result(error, GS_LIMIT);
    }
    uint64_t total = schema;
    if (!add(&total, array))
        return result(error, GS_LIMIT);
    out->schema_bytes = schema;
    out->array_bytes = array;
    out->total_bytes = total;
    return result(error, GS_OK);
}

int32_t gs_arrow_context_create(uint64_t cap, uint64_t budget, uint64_t retained_ceiling,
                               gs_native_handle *out, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return native_failure(status, error);
    if (out == NULL || *out != 0)
        return result(error, GS_MISUSE);
    if (cap == 0)
        cap = GS_ARROW_DEFAULT_CAP;
    uint64_t size = gs_arrow_context_required();
    if (budget < size || cap < size || retained_ceiling < size || cap > SIZE_MAX)
        return result(error, GS_LIMIT);
    struct arrow_context *context = malloc(sizeof(*context));
    if (context == NULL)
        return result(error, GS_LIMIT);
    atomic_init(&context->retained, size);
    atomic_init(&context->nodes, 0);
    atomic_init(&context->schemas, 0);
    atomic_init(&context->arrays, 0);
    context->peak = size;
    context->cap = cap;
    context->exports = 0;
    gs_native_handle id;
    status = gs_native_reserve(&id, error);
    if (status != GS_NATIVE_OK) {
        free(context);
        return native_failure(status, error);
    }
    gs_native_activate(id, (intptr_t)context, ARROW_CONTEXT_KIND);
    *out = id;
    return result(error, GS_OK);
}

int32_t gs_arrow_context_destroy(gs_native_handle *id, gs_native_error *error)
{
    if (id == NULL)
        return result(error, GS_MISUSE);
    struct arrow_context *context;
    int32_t status = context_lookup(*id, &context, error);
    if (status != GS_OK)
        return status;
    /* Each release's final context access is its release-RMW on nodes. Acquire
     * observes all preceding frees/accounting before allowing context disposal. */
    if (atomic_load_explicit(&context->nodes, memory_order_acquire) != 0)
        return result(error, GS_BUSY);
    gs_native_forget(*id);
    free(context);
    *id = 0;
    return result(error, GS_OK);
}

int32_t gs_arrow_set_cap(gs_native_handle id, uint64_t cap, gs_native_error *error)
{
    struct arrow_context *context;
    int32_t status = context_lookup(id, &context, error);
    if (status != GS_OK)
        return status;
    if (cap > SIZE_MAX || cap < atomic_load_explicit(&context->retained, memory_order_relaxed))
        return result(error, GS_LIMIT);
    context->cap = cap;
    return result(error, GS_OK);
}

int32_t gs_arrow_memory_stats(gs_native_handle id, gs_arrow_stats *out, gs_native_error *error)
{
    struct arrow_context *context;
    int32_t status = context_lookup(id, &context, error);
    if (status != GS_OK)
        return status;
    if (out == NULL || out->struct_size != sizeof(*out) || out->abi_revision != GS_ABI_REVISION)
        return result(error, GS_MISUSE);
    if (out->reserved[0] != 0 || out->reserved[1] != 0)
        return result(error, GS_MISUSE);
    out->retained_bytes = atomic_load_explicit(&context->retained, memory_order_relaxed);
    out->peak_bytes = context->peak;
    out->cap_bytes = context->cap;
    out->live_schema_nodes = atomic_load_explicit(&context->schemas, memory_order_relaxed);
    out->live_array_nodes = atomic_load_explicit(&context->arrays, memory_order_relaxed);
    out->export_count = context->exports;
    return result(error, GS_OK);
}

static void *node_allocate(struct arrow_context *context, uint64_t capacity, int schema)
{
#ifdef GS_ARROW_TESTING
    if (fail_after != UINT64_MAX) {
        if (fail_after == 0)
            return NULL;
        --fail_after;
    }
#endif
    void *raw = malloc((size_t)capacity);
    if (raw == NULL)
        return NULL;
    uintptr_t aligned = ((uintptr_t)raw + 63) & ~(uintptr_t)63;
    struct allocation *allocation = (struct allocation *)aligned;
    allocation->context = context;
    allocation->raw = raw;
    allocation->capacity = capacity;
    uint64_t retained = atomic_fetch_add_explicit(&context->retained, capacity,
                                                 memory_order_relaxed) + capacity;
    if (retained > context->peak)
        context->peak = retained;
    atomic_fetch_add_explicit(schema ? &context->schemas : &context->arrays, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&context->nodes, 1, memory_order_relaxed);
    return allocation;
}

static void node_free(struct allocation *allocation, int schema)
{
    struct arrow_context *context = allocation->context;
    uint64_t capacity = allocation->capacity;
    void *raw = allocation->raw;
    free(raw);
    atomic_fetch_sub_explicit(&context->retained, capacity, memory_order_relaxed);
    atomic_fetch_sub_explicit(schema ? &context->schemas : &context->arrays, 1, memory_order_relaxed);
    /* MUST remain the last context use: owner may free context as soon as zero
     * is visible. Never add a statistic or callback after this decrement. */
    atomic_fetch_sub_explicit(&context->nodes, 1, memory_order_release);
}

static void schema_release(struct ArrowSchema *schema)
{
    if (schema == NULL || schema->release == NULL)
        return;
    struct schema_node *node = schema->private_data;
    for (int64_t i = 0; i < schema->n_children; ++i)
        if (schema->children[i]->release != NULL)
            schema->children[i]->release(schema->children[i]);
    schema->release = NULL;
    schema->private_data = NULL;
    node_free(&node->allocation, 1);
}

static void array_release(struct ArrowArray *array)
{
    if (array == NULL || array->release == NULL)
        return;
    struct array_node *node = array->private_data;
    for (int64_t i = 0; i < array->n_children; ++i)
        if (array->children[i]->release != NULL)
            array->children[i]->release(array->children[i]);
    array->release = NULL;
    array->private_data = NULL;
    node_free(&node->allocation, 0);
}

int32_t gs_arrow_release_export(struct ArrowSchema *schema, struct ArrowArray *array)
{
    if ((schema->release != NULL && schema->release != schema_release) ||
        (array->release != NULL && array->release != array_release))
        return GS_MISUSE;
    schema_release(schema);
    array_release(array);
    return GS_OK;
}

static struct schema_node *schema_create(struct arrow_context *context, uint64_t children,
                                         const gs_arrow_column *column)
{
    char format[32];
    uint64_t format_bytes = column == NULL ? 3 : format_of(column->type, format);
    uint64_t name_bytes = column == NULL ? 0 : column->name.size;
    uint64_t capacity;
    if (!schema_size(children, name_bytes, format_bytes, &capacity))
        return NULL;
    struct schema_node *node = node_allocate(context, capacity, 1);
    if (node == NULL)
        return NULL;
    struct ArrowSchema *schema = &node->value;
    *schema = (struct ArrowSchema){0};
    char *cursor = (char *)(node + 1);
    if (children != 0) {
        schema->children = (struct ArrowSchema **)cursor;
        cursor += children * sizeof(*schema->children);
    }
    schema->name = cursor;
    if (name_bytes != 0)
        memcpy(cursor, column->name.data, (size_t)name_bytes);
    cursor[name_bytes] = 0;
    cursor += name_bytes + 1;
    schema->format = cursor;
    memcpy(cursor, column == NULL ? "+s" : format, (size_t)format_bytes);
    schema->flags = column != NULL && column->nullable ? ARROW_FLAG_NULLABLE : 0;
    schema->private_data = node;
    schema->release = schema_release;
    /* n_children counts only fully initialized children during construction. */
    return node;
}

static struct array_node *array_create(struct arrow_context *context, uint64_t rows,
                                       uint64_t children, const gs_arrow_column *column)
{
    uint64_t capacity;
    if (!array_size(children, column, &capacity))
        return NULL;
    struct array_node *node = node_allocate(context, capacity, 0);
    if (node == NULL)
        return NULL;
    struct ArrowArray *array = &node->value;
    *array = (struct ArrowArray){0};
    memset(node->buffers, 0, sizeof(node->buffers));
    array->length = (int64_t)rows;
    array->buffers = node->buffers;
    array->n_buffers = column == NULL ? 1 :
        (column->type.tag == GS_TYPE_TEXT || column->type.tag == GS_TYPE_BLOB ? 3 : 2);
    if (children != 0)
        array->children = (struct ArrowArray **)(node + 1);
    if (column != NULL) {
        array->null_count = (int64_t)column->null_count;
        uint64_t position;
        if (!padded(sizeof(*node) + children * sizeof(*array->children), &position))
            abort(); /* Validated sizing invariant. */
        gs_bytes buffers[3] = { column->validity, column->offsets, column->data };
        for (unsigned i = 0; i < 3; ++i) {
            uint64_t length;
            if (!padded(buffers[i].size, &length))
                abort();
            if (buffers[i].size != 0) {
                unsigned index = i == 2 && array->n_buffers == 2 ? 1 : i;
                node->buffers[index] = (const uint8_t *)node + position;
                memcpy((uint8_t *)node + position, buffers[i].data, (size_t)buffers[i].size);
                memset((uint8_t *)node + position + buffers[i].size, 0,
                       (size_t)(length - buffers[i].size));
            }
            position += length;
        }
    }
    array->private_data = node;
    array->release = array_release;
    return node;
}

int32_t gs_arrow_export(gs_native_handle id, const gs_arrow_batch *batch,
    uint64_t budget, uint64_t retained_ceiling, struct ArrowSchema *schema,
    struct ArrowArray *array, gs_native_error *error)
{
    struct arrow_context *context;
    int32_t status = context_lookup(id, &context, error);
    if (status != GS_OK)
        return status;
    if (schema == NULL || array == NULL || schema->release != NULL || array->release != NULL)
        return result(error, GS_MISUSE);
    gs_arrow_capacity required = { .struct_size = sizeof(required), .abi_revision = GS_ABI_REVISION };
    status = gs_arrow_required(batch, &required, error);
    if (status != GS_OK)
        return status;
    uint64_t retained = atomic_load_explicit(&context->retained, memory_order_relaxed);
    uint64_t peak = retained;
    if (budget < required.total_bytes || !add(&peak, required.total_bytes) ||
        peak > context->cap || peak > retained_ceiling || context->exports == UINT64_MAX)
        return result(error, GS_LIMIT);
    struct schema_node *schema_root = schema_create(context, batch->column_count, NULL);
    struct array_node *array_root = NULL;
    if (schema_root == NULL)
        goto failure;
    array_root = array_create(context, batch->rows, batch->column_count, NULL);
    if (array_root == NULL)
        goto failure;
    for (uint64_t i = 0; i < batch->column_count; ++i) {
        struct schema_node *child_schema = schema_create(context, 0, &batch->columns[i]);
        if (child_schema == NULL)
            goto failure;
        schema_root->value.children[i] = &child_schema->value;
        ++schema_root->value.n_children;
        struct array_node *child_array = array_create(context, batch->rows, 0, &batch->columns[i]);
        if (child_array == NULL)
            goto failure;
        array_root->value.children[i] = &child_array->value;
        ++array_root->value.n_children;
    }
    *schema = schema_root->value;
    *array = array_root->value;
    ++context->exports;
    return result(error, GS_OK);
failure:
    if (schema_root != NULL)
        schema_release(&schema_root->value);
    if (array_root != NULL)
        array_release(&array_root->value);
    return result(error, GS_LIMIT);
}

/* Goose carries Arrow roots in packed records. Take ownership of neither the
 * caller's descriptor nor the borrowed column array while marshalling. */
_Static_assert(sizeof(gs_arrow_column) == 112 && sizeof(gs_arrow_batch) == 56 &&
    sizeof(gs_arrow_capacity) == 48 && sizeof(gs_arrow_stats) == 72 &&
    sizeof(struct ArrowSchema) == 72 && sizeof(struct ArrowArray) == 80, "Goose Arrow carriers");

#define FROM_GOOSE(type, name) type name; memcpy(&name, goose_##name, sizeof(name))
#define TO_GOOSE(name) memcpy(goose_##name, &name, sizeof(name))
#define ARROW_CALL(call) \
    gs_native_error error; \
    int32_t status = (call); \
    TO_GOOSE(error)

int32_t goose_sql_arrow_context_create(uint64_t cap, uint64_t budget, uint64_t ceiling,
    void *goose_id, void *goose_error)
{
    FROM_GOOSE(gs_native_handle, id);
    ARROW_CALL(gs_arrow_context_create(cap, budget, ceiling, &id, &error));
    if (status == GS_OK) TO_GOOSE(id);
    return status;
}

int32_t goose_sql_arrow_context_destroy(void *goose_id, void *goose_error)
{
    FROM_GOOSE(gs_native_handle, id);
    ARROW_CALL(gs_arrow_context_destroy(&id, &error));
    if (status == GS_OK) TO_GOOSE(id);
    return status;
}

int32_t goose_sql_arrow_set_cap(uint64_t id, uint64_t cap, void *goose_error)
{
    ARROW_CALL(gs_arrow_set_cap(id, cap, &error));
    return status;
}

int32_t goose_sql_arrow_memory_stats(uint64_t id, void *goose_out, void *goose_error)
{
    FROM_GOOSE(gs_arrow_stats, out);
    ARROW_CALL(gs_arrow_memory_stats(id, &out, &error));
    if (status == GS_OK) TO_GOOSE(out);
    return status;
}

int32_t goose_sql_arrow_required(const void *goose_batch, void *goose_out, void *goose_error)
{
    FROM_GOOSE(gs_arrow_batch, batch);
    FROM_GOOSE(gs_arrow_capacity, out);
    ARROW_CALL(gs_arrow_required(&batch, &out, &error));
    if (status == GS_OK) TO_GOOSE(out);
    return status;
}

int32_t goose_sql_arrow_export(uint64_t id, const void *goose_batch, uint64_t budget,
    uint64_t ceiling, void *goose_schema, void *goose_array, void *goose_error)
{
    FROM_GOOSE(gs_arrow_batch, batch);
    FROM_GOOSE(struct ArrowSchema, schema);
    FROM_GOOSE(struct ArrowArray, array);
    ARROW_CALL(gs_arrow_export(id, &batch, budget, ceiling, &schema, &array, &error));
    if (status == GS_OK) {
        TO_GOOSE(schema);
        TO_GOOSE(array);
    }
    return status;
}

int32_t goose_sql_arrow_release_export(void *goose_schema, void *goose_array)
{
    FROM_GOOSE(struct ArrowSchema, schema);
    FROM_GOOSE(struct ArrowArray, array);
    int32_t status = gs_arrow_release_export(&schema, &array);
    if (status == GS_OK) {
        TO_GOOSE(schema);
        TO_GOOSE(array);
    }
    return status;
}

#undef FROM_GOOSE
#undef TO_GOOSE
#undef ARROW_CALL

/* Sources: https://arrow.apache.org/docs/format/CDataInterface.html (ownership,
 * moving children/base structs, exact ABI) and
 * https://arrow.apache.org/docs/format/Columnar.html (LSB validity, monotone
 * int32 offsets, decimal128, alignment/padding). Required/validation takes
 * O(columns + bitmap bytes + variable-width rows + name bytes), no allocation.
 * Export additionally takes O(retained capacity) time/space for zeroing/copying;
 * release takes O(nodes), with no SQL/runtime calls and no new allocation. */
