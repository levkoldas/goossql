#include "arrow.h"

#include <limits.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef GS_ARROW_TESTING
#error Compile this fixture and platform/arrow.c with GS_ARROW_TESTING
#endif

/* Independent native fixture. Compile with platform/arrow.c, platform/native.c,
 * platform/linux/io.c, -Iplatform -DGS_ARROW_TESTING -pthread. Also suitable for
 * address/undefined/thread sanitizers. No Goose runtime or Arrow library needed.
 * This fixture inspects the standard ABI, not implementation-private layouts. */
static gs_native_error error;
#define CHECK(expression) do { \
    if (!(expression)) { \
        fprintf(stderr, "Arrow fixture line %d: %s (status=%d native=%u)\n", \
                __LINE__, #expression, error.code, error.platform_code); \
        abort(); \
    } \
} while (0)
#define HEADER(type) .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION
#define VIEW(value) (gs_bytes){ (const uint8_t *)&(value), sizeof(value) }

struct input {
    gs_arrow_column columns[8];
    gs_arrow_batch batch;
    char names[8][16];
    uint8_t validity;
    uint8_t boolean;
    int64_t integers[3];
    double reals[3];
    uint8_t decimals[3][16];
    int32_t text_offsets[4];
    uint8_t text[2];
    int32_t blob_offsets[4];
    uint8_t blob[2];
    int32_t dates[3];
    int64_t timestamps[3];
};

static struct input *make_input(void)
{
    struct input *input = calloc(1, sizeof(*input));
    CHECK(input != NULL);
    for (unsigned i = 0; i < 8; ++i) {
        snprintf(input->names[i], sizeof(input->names[i]), "field_%u", i);
        input->columns[i] = (gs_arrow_column){ HEADER(gs_arrow_column),
            .type = { .tag = (uint16_t)(i + 1) },
            .name = { (const uint8_t *)input->names[i], strlen(input->names[i]) } };
    }
    input->batch = (gs_arrow_batch){ HEADER(gs_arrow_batch),
        .rows = 3, .columns = input->columns, .column_count = 8 };
    input->validity = 5;
    input->boolean = 5;
    input->columns[0].nullable = 1;
    input->columns[0].null_count = 1;
    input->columns[0].validity = VIEW(input->validity);
    input->columns[0].data = VIEW(input->boolean);
    input->integers[0] = INT64_MIN;
    input->integers[1] = 0;
    input->integers[2] = INT64_MAX;
    input->columns[1].data = VIEW(input->integers);
    input->reals[0] = -1.25;
    input->reals[1] = 0;
    input->reals[2] = 2.5;
    input->columns[2].data = VIEW(input->reals);
    memset(input->decimals[0], 0xff, 16);
    uint64_t positive = INT64_MAX;
    memcpy(input->decimals[2], &positive, sizeof(positive));
    input->columns[3].type.precision = 38;
    input->columns[3].type.scale = 2;
    input->columns[3].data = VIEW(input->decimals);
    input->text_offsets[3] = 2;
    memcpy(input->text, "hi", 2);
    input->columns[4].type.collation = GS_COLLATION_BINARY;
    input->columns[4].nullable = 1;
    input->columns[4].null_count = 1;
    input->columns[4].validity = VIEW(input->validity);
    input->columns[4].offsets = VIEW(input->text_offsets);
    input->columns[4].data = VIEW(input->text);
    input->blob_offsets[1] = input->blob_offsets[2] = 1;
    input->blob_offsets[3] = 2;
    input->blob[0] = 0;
    input->blob[1] = 255;
    input->columns[5].offsets = VIEW(input->blob_offsets);
    input->columns[5].data = VIEW(input->blob);
    input->dates[0] = -719162;
    input->dates[1] = 0;
    input->dates[2] = 2932896;
    input->columns[6].data = VIEW(input->dates);
    input->timestamps[0] = -62135596800000000LL;
    input->timestamps[1] = 0;
    input->timestamps[2] = 253402300799999999LL;
    input->columns[7].data = VIEW(input->timestamps);
    return input;
}

static gs_arrow_capacity required(const gs_arrow_batch *batch)
{
    gs_arrow_capacity capacity = { HEADER(gs_arrow_capacity) };
    CHECK(gs_arrow_required(batch, &capacity, &error) == GS_OK);
    CHECK(capacity.total_bytes == capacity.schema_bytes + capacity.array_bytes);
    return capacity;
}

static gs_arrow_stats stats(gs_native_handle context)
{
    gs_arrow_stats out = { HEADER(gs_arrow_stats) };
    CHECK(gs_arrow_memory_stats(context, &out, &error) == GS_OK);
    return out;
}

static gs_native_handle create_context(uint64_t cap)
{
    gs_native_handle context = 0;
    uint64_t size = gs_arrow_context_required();
    CHECK(gs_arrow_context_create(cap, size, size, &context, &error) == GS_OK);
    CHECK(context != 0);
    CHECK(stats(context).retained_bytes == size);
    return context;
}

static void buffer_equal(const void *actual, const void *expected, size_t length)
{
    if (length == 0) {
        CHECK(actual == NULL);
        return;
    }
    CHECK(actual != NULL);
    CHECK(((uintptr_t)actual & 63) == 0);
    CHECK(memcmp(actual, expected, length) == 0);
    const uint8_t *bytes = actual;
    for (size_t i = length; i < ((length + 63) & ~(size_t)63); ++i)
        CHECK(bytes[i] == 0);
}

static void inspect(const struct ArrowSchema *schema, const struct ArrowArray *array)
{
    const char *formats[8] = { "b", "l", "g", "d:38,2", "u", "z", "tdD", "tsu:UTC" };
    CHECK(schema->release != NULL && array->release != NULL);
    CHECK(strcmp(schema->format, "+s") == 0);
    CHECK(strcmp(schema->name, "") == 0);
    CHECK(schema->metadata == NULL && schema->dictionary == NULL && schema->flags == 0);
    CHECK(schema->n_children == 8 && array->n_children == 8);
    CHECK(array->length == 3 && array->offset == 0 && array->null_count == 0);
    CHECK(array->n_buffers == 1 && array->buffers[0] == NULL && array->dictionary == NULL);
    for (unsigned i = 0; i < 8; ++i) {
        const struct ArrowSchema *child_schema = schema->children[i];
        const struct ArrowArray *child_array = array->children[i];
        char name[16];
        snprintf(name, sizeof(name), "field_%u", i);
        CHECK(strcmp(child_schema->name, name) == 0);
        CHECK(strcmp(child_schema->format, formats[i]) == 0);
        CHECK(child_schema->n_children == 0 && child_schema->children == NULL);
        CHECK(child_schema->dictionary == NULL && child_schema->metadata == NULL);
        CHECK(child_schema->flags == (i == 0 || i == 4 ? ARROW_FLAG_NULLABLE : 0));
        CHECK(child_array->length == 3 && child_array->offset == 0);
        CHECK(child_array->n_children == 0 && child_array->children == NULL);
        CHECK(child_array->dictionary == NULL);
        CHECK(child_array->n_buffers == (i == 4 || i == 5 ? 3 : 2));
        CHECK(child_array->null_count == (i == 0 || i == 4 ? 1 : 0));
        uint8_t validity = 5;
        buffer_equal(child_array->buffers[0], &validity, i == 0 || i == 4 ? 1 : 0);
    }
    uint8_t boolean = 5;
    int64_t integers[3] = { INT64_MIN, 0, INT64_MAX };
    double reals[3] = { -1.25, 0, 2.5 };
    uint8_t decimals[3][16] = {{0}};
    memset(decimals[0], 255, 16);
    uint64_t positive = INT64_MAX;
    memcpy(decimals[2], &positive, 8);
    int32_t text_offsets[4] = { 0, 0, 0, 2 };
    int32_t blob_offsets[4] = { 0, 1, 1, 2 };
    uint8_t blob[2] = { 0, 255 };
    int32_t dates[3] = { -719162, 0, 2932896 };
    int64_t timestamps[3] = { -62135596800000000LL, 0, 253402300799999999LL };
    buffer_equal(array->children[0]->buffers[1], &boolean, 1);
    buffer_equal(array->children[1]->buffers[1], integers, sizeof(integers));
    buffer_equal(array->children[2]->buffers[1], reals, sizeof(reals));
    buffer_equal(array->children[3]->buffers[1], decimals, sizeof(decimals));
    buffer_equal(array->children[4]->buffers[1], text_offsets, sizeof(text_offsets));
    buffer_equal(array->children[4]->buffers[2], "hi", 2);
    buffer_equal(array->children[5]->buffers[1], blob_offsets, sizeof(blob_offsets));
    buffer_equal(array->children[5]->buffers[2], blob, sizeof(blob));
    buffer_equal(array->children[6]->buffers[1], dates, sizeof(dates));
    buffer_equal(array->children[7]->buffers[1], timestamps, sizeof(timestamps));
    /* Distinguish empty valid string at row 0 from NULL at row 1, despite the
     * same repeated offsets. This is not a C-string representation. */
    const uint8_t *validity = array->children[4]->buffers[0];
    CHECK((validity[0] & 1) != 0 && (validity[0] & 2) == 0);
}

struct release_pair {
    struct ArrowSchema *schema;
    struct ArrowArray *array;
    gs_native_handle context;
    int32_t owner_status;
};

static void *release_foreign(void *argument)
{
    struct release_pair *pair = argument;
    if (pair->context != 0) {
        gs_arrow_stats out = { HEADER(gs_arrow_stats) };
        gs_native_error local_error;
        pair->owner_status = gs_arrow_memory_stats(pair->context, &out, &local_error);
    }
    if (pair->schema != NULL)
        pair->schema->release(pair->schema);
    if (pair->array != NULL)
        pair->array->release(pair->array);
    return NULL;
}

static void ownership(void)
{
    gs_native_handle context = create_context(0);
    struct input *input = make_input();
    gs_arrow_capacity capacity = required(&input->batch);
    struct ArrowSchema schema = {0};
    struct ArrowArray array = {0};
    uint64_t base = gs_arrow_context_required();
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes,
                         base + capacity.total_bytes, &schema, &array, &error) == GS_OK);
    gs_arrow_stats live = stats(context);
    CHECK(live.retained_bytes == base + capacity.total_bytes);
    CHECK(live.peak_bytes == live.retained_bytes && live.export_count == 1);
    CHECK(live.live_schema_nodes == 9 && live.live_array_nodes == 9);
    CHECK(gs_arrow_context_destroy(&context, &error) == GS_BUSY);
    CHECK(gs_native_shutdown(&error) == GS_NATIVE_BUSY);
    CHECK(gs_arrow_set_cap(context, live.retained_bytes - 1, &error) == GS_LIMIT);
    CHECK(gs_arrow_set_cap(context, live.retained_bytes, &error) == GS_OK);
    CHECK(gs_arrow_set_cap(context, GS_ARROW_DEFAULT_CAP, &error) == GS_OK);
    /* Invalidate every producer byte and then dispose the complete producer. */
    memset(input, 0xa5, sizeof(*input));
    free(input);
    struct ArrowSchema moved_schema = schema;
    struct ArrowArray moved_array = array;
    schema.release = NULL;
    array.release = NULL;
    inspect(&moved_schema, &moved_array);
    moved_schema.release(&moved_schema);
    CHECK(moved_schema.release == NULL);
    live = stats(context);
    CHECK(live.retained_bytes == base + capacity.array_bytes);
    CHECK(live.live_schema_nodes == 0 && live.live_array_nodes == 9);
    int64_t integer;
    memcpy(&integer, moved_array.children[1]->buffers[1], 8);
    CHECK(integer == INT64_MIN);
    struct release_pair pair = { .array = &moved_array, .context = context };
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, release_foreign, &pair) == 0);
    CHECK(pthread_join(thread, NULL) == 0);
    CHECK(pair.owner_status == GS_MISUSE);
    CHECK(moved_array.release == NULL);
    CHECK(stats(context).retained_bytes == base);
    CHECK(gs_arrow_context_destroy(&context, &error) == GS_OK && context == 0);

    /* Opposite independent release order, plus moving a child before releasing
     * its parent as explicitly permitted by the Arrow ownership standard. */
    context = create_context(0);
    input = make_input();
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes, UINT64_MAX,
                         &schema, &array, &error) == GS_OK);
    free(input);
    struct ArrowArray child = *array.children[3];
    array.children[3]->release = NULL;
    array.release(&array);
    CHECK(array.release == NULL);
    CHECK(stats(context).live_array_nodes == 1);
    CHECK(stats(context).live_schema_nodes == 9);
    CHECK(gs_arrow_context_destroy(&context, &error) == GS_BUSY);
    struct ArrowSchema child_schema = *schema.children[3];
    schema.children[3]->release = NULL;
    schema.release(&schema);
    CHECK(stats(context).live_schema_nodes == 1);
    CHECK(strcmp(child_schema.format, "d:38,2") == 0);
    CHECK(strcmp(child_schema.name, "field_3") == 0);
    uint8_t decimals[3][16] = {{0}};
    memset(decimals[0], 255, 16);
    uint64_t positive = INT64_MAX;
    memcpy(decimals[2], &positive, 8);
    buffer_equal(child.buffers[1], decimals, sizeof(decimals));
    child.release(&child);
    CHECK(gs_arrow_context_destroy(&context, &error) == GS_BUSY);
    child_schema.release(&child_schema);
    CHECK(gs_arrow_context_destroy(&context, &error) == GS_OK);
}

static void failure_cleanup(void)
{
    gs_native_handle context = create_context(0);
    struct input *input = make_input();
    gs_arrow_capacity capacity = required(&input->batch);
    uint64_t base = gs_arrow_context_required();
    struct ArrowSchema schema = {0};
    struct ArrowArray array = {0};
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes - 1, UINT64_MAX,
                         &schema, &array, &error) == GS_LIMIT);
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes,
                         base + capacity.total_bytes - 1, &schema, &array, &error) == GS_LIMIT);
    CHECK(gs_arrow_set_cap(context, base + capacity.total_bytes - 1, &error) == GS_OK);
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes, UINT64_MAX,
                         &schema, &array, &error) == GS_LIMIT);
    CHECK(gs_arrow_set_cap(context, GS_ARROW_DEFAULT_CAP, &error) == GS_OK);
    /* Two roots plus two nodes per column: fail each allocation in turn. */
    for (uint64_t i = 0; i < 18; ++i) {
        gs_arrow_test_fail_after(i);
        CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes, UINT64_MAX,
                             &schema, &array, &error) == GS_LIMIT);
        CHECK(schema.release == NULL && array.release == NULL);
        gs_arrow_stats now = stats(context);
        CHECK(now.retained_bytes == base);
        CHECK(now.live_schema_nodes == 0 && now.live_array_nodes == 0 && now.export_count == 0);
    }
    gs_arrow_test_fail_after(UINT64_MAX);
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes, UINT64_MAX,
                         &schema, &array, &error) == GS_OK);
    struct ArrowSchema another_schema = {0};
    struct ArrowArray another_array = {0};
    gs_arrow_test_fail_after(3);
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes, UINT64_MAX,
                         &another_schema, &another_array, &error) == GS_LIMIT);
    CHECK(stats(context).retained_bytes == base + capacity.total_bytes);
    inspect(&schema, &array);
    gs_arrow_test_fail_after(UINT64_MAX);
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes,
                         base + capacity.total_bytes * 2 - 1,
                         &another_schema, &another_array, &error) == GS_LIMIT);
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes,
                         base + capacity.total_bytes * 2,
                         &another_schema, &another_array, &error) == GS_OK);
    CHECK(stats(context).retained_bytes == base + capacity.total_bytes * 2);
    CHECK(stats(context).peak_bytes == base + capacity.total_bytes * 2);
    another_array.release(&another_array);
    another_schema.release(&another_schema);
    schema.release(&schema);
    array.release(&array);
    CHECK(stats(context).retained_bytes == base);
    free(input);
    CHECK(gs_arrow_context_destroy(&context, &error) == GS_OK);
    gs_native_handle rejected = 0;
    CHECK(gs_arrow_context_create(0, base - 1, UINT64_MAX, &rejected, &error) == GS_LIMIT);
    CHECK(gs_arrow_context_create(0, base, base - 1, &rejected, &error) == GS_LIMIT);
    CHECK(rejected == 0);
}

static void invalid_inputs(void)
{
    struct input *input = make_input();
    gs_arrow_batch original = input->batch;
    gs_arrow_capacity capacity = { HEADER(gs_arrow_capacity), .total_bytes = 123 };
#define REJECT(code) do { \
    CHECK(gs_arrow_required(&input->batch, &capacity, &error) == (code)); \
    CHECK(capacity.total_bytes == 123); \
} while (0)
    input->batch.struct_size--;
    input->batch.columns = (const gs_arrow_column *)(uintptr_t)1;
    REJECT(GS_MISUSE);
    input->batch = original;
    input->batch.abi_revision++;
    input->batch.columns = (const gs_arrow_column *)(uintptr_t)1;
    REJECT(GS_MISUSE);
    input->batch = original;
    input->batch.flags = 1;
    REJECT(GS_MISUSE);
    input->batch = original;
    input->batch.reserved[1] = 1;
    REJECT(GS_MISUSE);
    input->batch = original;
    input->batch.rows = 0;
    REJECT(GS_MISUSE);
    input->batch = original;
    input->batch.rows = GS_ARROW_MAX_ROWS + 1;
    REJECT(GS_LIMIT);
    input->batch = original;
    input->batch.column_count = GS_ARROW_MAX_COLUMNS + 1;
    REJECT(GS_LIMIT);
    input->batch = original;
    input->columns[0].struct_size--;
    input->columns[0].data.data = (const uint8_t *)(uintptr_t)1;
    REJECT(GS_MISUSE);
    input->columns[0].struct_size++;
    input->columns[0].data = VIEW(input->boolean);
    input->columns[0].abi_revision++;
    REJECT(GS_MISUSE);
    input->columns[0].abi_revision--;
    input->columns[0].reserved[0] = 1;
    REJECT(GS_MISUSE);
    input->columns[0].reserved[0] = 0;
    input->columns[0].flags = 1;
    REJECT(GS_MISUSE);
    input->columns[0].flags = 0;
    input->columns[0].nullable = 2;
    REJECT(GS_MISUSE);
    input->columns[0].nullable = 0;
    REJECT(GS_MISUSE);
    input->columns[0].nullable = 1;
    input->columns[0].null_count = 2;
    REJECT(GS_MISUSE);
    input->columns[0].null_count = 1;
    input->validity = 0x85;
    REJECT(GS_MISUSE);
    input->validity = 5;
    input->boolean = 0x85;
    REJECT(GS_MISUSE);
    input->boolean = 5;
    input->columns[0].validity = (gs_bytes){0};
    REJECT(GS_MISUSE);
    input->columns[0].validity = VIEW(input->validity);
    input->columns[0].data.size++;
    REJECT(GS_MISUSE);
    input->columns[0].data.size--;
    input->columns[1].data.size--;
    REJECT(GS_MISUSE);
    input->columns[1].data.size++;
    input->columns[1].offsets = VIEW(input->blob_offsets);
    REJECT(GS_MISUSE);
    input->columns[1].offsets = (gs_bytes){0};
    input->columns[3].type.precision = 39;
    REJECT(GS_MISUSE);
    input->columns[3].type.precision = 38;
    input->columns[3].type.scale = 39;
    REJECT(GS_MISUSE);
    input->columns[3].type.scale = 2;
    input->text_offsets[0] = 1;
    REJECT(GS_MISUSE);
    input->text_offsets[0] = 0;
    input->text_offsets[1] = -1;
    REJECT(GS_MISUSE);
    input->text_offsets[1] = 0;
    input->text_offsets[2] = 2;
    input->text_offsets[3] = 1;
    REJECT(GS_MISUSE);
    input->text_offsets[2] = 0;
    input->text_offsets[3] = 3;
    REJECT(GS_MISUSE);
    input->text_offsets[3] = 1;
    REJECT(GS_MISUSE);
    input->text_offsets[3] = 2;
    input->columns[4].offsets.size--;
    REJECT(GS_MISUSE);
    input->columns[4].offsets.size++;
    input->columns[4].data.size = (uint64_t)INT32_MAX + 1;
    REJECT(GS_MISUSE);
    input->columns[4].data.size = 2;
    input->names[0][0] = 0;
    REJECT(GS_MISUSE);
    input->names[0][0] = (char)0xc0;
    REJECT(GS_MISUSE);
    input->names[0][0] = 'f';
    capacity.abi_revision++;
    REJECT(GS_MISUSE);
    capacity.abi_revision--;
    capacity.struct_size--;
    REJECT(GS_MISUSE);
    capacity.struct_size++;
    capacity.reserved[0] = 1;
    REJECT(GS_MISUSE);
    capacity.reserved[0] = 0;
    CHECK(gs_arrow_required(&input->batch, &capacity, &error) == GS_OK);
#undef REJECT
    free(input);
}

static void variable_and_extremes(void)
{
    gs_native_handle context = create_context(0);
    struct input *input = make_input();
    input->batch.columns = &input->columns[5];
    input->batch.column_count = 1;
    const size_t size = 131073;
    uint8_t *payload = malloc(size);
    CHECK(payload != NULL);
    for (size_t i = 0; i < size; ++i)
        payload[i] = (uint8_t)(i * 37);
    int32_t offsets[4] = { 0, 32768, 65536, 131073 };
    input->columns[5].offsets = VIEW(offsets);
    input->columns[5].data = (gs_bytes){ payload, size };
    gs_arrow_capacity capacity = required(&input->batch);
    struct ArrowSchema schema = {0};
    struct ArrowArray array = {0};
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes, UINT64_MAX,
                         &schema, &array, &error) == GS_OK);
    buffer_equal(array.children[0]->buffers[1], offsets, sizeof(offsets));
    buffer_equal(array.children[0]->buffers[2], payload, size);
    memset(payload, 0, size);
    free(payload);
    const uint8_t *copy = array.children[0]->buffers[2];
    for (size_t i = 0; i < size; ++i)
        CHECK(copy[i] == (uint8_t)(i * 37));
    array.release(&array);
    schema.release(&schema);
    input->batch.columns = &input->columns[6];
    input->dates[0] = INT32_MIN;
    input->dates[1] = 0;
    input->dates[2] = INT32_MAX;
    capacity = required(&input->batch);
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes, UINT64_MAX,
                         &schema, &array, &error) == GS_OK);
    buffer_equal(array.children[0]->buffers[1], input->dates, sizeof(input->dates));
    array.release(&array);
    schema.release(&schema);
    /* Entirely empty but valid binary values have offsets, no data buffer. */
    input->batch.columns = &input->columns[5];
    memset(offsets, 0, sizeof(offsets));
    input->columns[5].data = (gs_bytes){0};
    capacity = required(&input->batch);
    CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes, UINT64_MAX,
                         &schema, &array, &error) == GS_OK);
    CHECK(array.children[0]->buffers[2] == NULL);
    buffer_equal(array.children[0]->buffers[1], offsets, sizeof(offsets));
    array.release(&array);
    schema.release(&schema);
    free(input);
    CHECK(gs_arrow_context_destroy(&context, &error) == GS_OK);
}

static void bitmap_boundaries(void)
{
    gs_native_handle context = create_context(0);
    uint8_t validity[2] = { 255, 1 };
    uint8_t values[2] = { 0x55, 1 };
    const uint8_t name[] = "flag\xe2\x9c\x93";
    gs_arrow_column column = { HEADER(gs_arrow_column),
        .type = { .tag = GS_TYPE_BOOLEAN }, .nullable = 1,
        .name = { name, sizeof(name) - 1 }, .validity = VIEW(validity),
        .data = VIEW(values) };
    gs_arrow_batch batch = { HEADER(gs_arrow_batch),
        .rows = 9, .columns = &column, .column_count = 1 };
    for (unsigned variant = 0; variant < 4; ++variant) {
        if (variant == 1) {
            memset(validity, 0, sizeof(validity));
            column.null_count = 9;
        } else if (variant == 2) {
            batch.rows = 8;
            column.null_count = 8;
            column.validity.size = column.data.size = 1;
        } else if (variant == 3) {
            batch.rows = 1;
            values[0] = 1;
            column.null_count = 0;
            column.validity = (gs_bytes){0};
        }
        gs_arrow_capacity capacity = required(&batch);
        struct ArrowSchema schema = {0};
        struct ArrowArray array = {0};
        CHECK(gs_arrow_export(context, &batch, capacity.total_bytes, UINT64_MAX,
                             &schema, &array, &error) == GS_OK);
        CHECK(strcmp(schema.children[0]->name, (const char *)name) == 0);
        CHECK(array.children[0]->length == (int64_t)batch.rows);
        CHECK(array.children[0]->null_count == (int64_t)column.null_count);
        buffer_equal(array.children[0]->buffers[0], validity, column.validity.size);
        buffer_equal(array.children[0]->buffers[1], values, column.data.size);
        schema.release(&schema);
        array.release(&array);
    }
    CHECK(gs_arrow_context_destroy(&context, &error) == GS_OK);
}

static void churn_and_foreign_destruction(void)
{
    struct input *input = make_input();
    gs_arrow_capacity capacity = required(&input->batch);
    gs_native_handle previous = 0;
    for (unsigned iteration = 0; iteration < 256; ++iteration) {
        gs_native_handle context = create_context(0);
        CHECK(context > previous);
        if (previous != 0) {
            gs_arrow_stats invalid = { HEADER(gs_arrow_stats) };
            CHECK(gs_arrow_memory_stats(previous, &invalid, &error) == GS_MISUSE);
            CHECK(gs_arrow_set_cap(previous, GS_ARROW_DEFAULT_CAP, &error) == GS_MISUSE);
        }
        previous = context;
        struct ArrowSchema schema = {0};
        struct ArrowArray array = {0};
        CHECK(gs_arrow_export(context, &input->batch, capacity.total_bytes, UINT64_MAX,
                             &schema, &array, &error) == GS_OK);
        struct release_pair schema_pair = { .schema = &schema };
        struct release_pair array_pair = { .array = &array };
        pthread_t schema_thread, array_thread;
        CHECK(pthread_create(&schema_thread, NULL, release_foreign, &schema_pair) == 0);
        CHECK(pthread_create(&array_thread, NULL, release_foreign, &array_pair) == 0);
        /* Owner disposal races both independent foreign release trees. A
         * successful destroy must be safe even before pthread_join returns. */
        int32_t status;
        do {
            status = gs_arrow_context_destroy(&context, &error);
            CHECK(status == GS_OK || status == GS_BUSY);
            if (status == GS_BUSY)
                sched_yield();
        } while (status == GS_BUSY);
        CHECK(context == 0);
        CHECK(pthread_join(schema_thread, NULL) == 0);
        CHECK(pthread_join(array_thread, NULL) == 0);
        CHECK(schema.release == NULL && array.release == NULL);
    }
    free(input);
}

int main(void)
{
    /* The sizing/physical validator really is pure and usable before init. */
    struct input *input = make_input();
    (void)required(&input->batch);
    free(input);
    CHECK(gs_native_init(&error) == GS_NATIVE_OK);
    invalid_inputs();
    ownership();
    failure_cleanup();
    variable_and_extremes();
    bitmap_boundaries();
    churn_and_foreign_destruction();
    CHECK(gs_native_shutdown(&error) == GS_NATIVE_OK);
    puts("Arrow ownership fixtures passed");
    return 0;
}
