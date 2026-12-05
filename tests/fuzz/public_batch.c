#include "goossql.h"

#include <assert.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define HEADER(type) .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION
#define BYTES(text) {(const uint8_t *)(text), sizeof(text) - 1}
#define SQL(text) (const uint8_t *)(text), sizeof(text) - 1

static gs_connection connection;

static uint8_t input(const uint8_t *data, size_t size, size_t index)
{
    return index < size ? data[index] : 0;
}

#ifdef GOOSSQL_FUZZ_PROVIDER
static const gs_type bigint = {.tag = GS_TYPE_BIGINT};
static const gs_type text = {.tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY};
static const gs_type boolean = {.tag = GS_TYPE_BOOLEAN};
static gs_table_function registration;
static struct trial {
    unsigned mode, rows, nulls, letter, begins, nexts, ends;
    uint32_t reason;
} trial;

static int32_t begin(void *ctx, uint64_t count, const gs_value *arguments, void **snapshot, gs_result_builder *error)
{
    (void)arguments; (void)error;
    assert(count == 0 && ctx == &trial && ++trial.begins == 1);
    *snapshot = ctx;
    return GS_OK;
}

static int32_t next(void *ctx, void *snapshot, uint64_t max_rows, uint64_t budget,
                    gs_host_batch_builder *builder, gs_result_builder *error)
{
    (void)error;
    assert(ctx == &trial && snapshot == ctx && max_rows >= trial.rows && budget > 0);
    if (++trial.nexts > 1)
        return GS_DONE;
    const unsigned rows = trial.rows;
    int64_t ids[7], flags[7];
    uint64_t offsets[8] = {0};
    uint8_t payload[7];
    uint8_t validity = (uint8_t)(((1u << rows) - 1u) & ~trial.nulls);
    for (unsigned i = 0; i < rows; ++i) {
        ids[i] = i + 1;
        flags[i] = i % 2;
        offsets[i + 1] = offsets[i];
        if (validity & (1u << i))
            payload[offsets[i + 1]++] = (uint8_t)trial.letter;
    }
    gs_column_view columns[] = {
        {.descriptor = bigint, .integers = {ids, rows}},
        {.descriptor = text, .bytes = {offsets[rows] ? payload : NULL, offsets[rows]},
         .offsets = {offsets, rows + 1}, .validity = {&validity, 1}},
        {.descriptor = boolean, .integers = {flags, rows}},
    };
    gs_batch_view batch = {HEADER(gs_batch_view), .rows = rows, .column_count = 3, .columns = columns};
    switch (trial.mode) {
    case 1: batch.rows = 0; break;
    case 2: columns[0].integers.size -= 1; break;
    case 3: validity |= 0x80; break;
    case 4: offsets[0] = 1; break;
    case 5: flags[rows - 1] = 2; break;
    case 6: /* Use a non-null TEXT slot; offset and length stay in bounds. */
        validity |= 1; payload[0] = 0xff;
        for (unsigned i = 1; i <= rows; ++i) offsets[i] = 1;
        columns[1].bytes = (gs_bytes){payload, 1};
        break;
    case 7: columns[2].descriptor = bigint; break;
    default: break;
    }
    int32_t status = gs_host_batch_publish(builder, &batch);
    return status == GS_OK ? GS_ROW : status;
}

static int32_t end(void *ctx, void *snapshot, uint32_t reason, gs_result_builder *error)
{
    (void)error;
    assert(ctx == &trial && snapshot == ctx && ++trial.ends == 1);
    trial.reason = reason;
    return GS_OK;
}

static void configure(void)
{
    const gs_field fields[] = {{.descriptor = bigint, .name = BYTES("id")},
        {.descriptor = text, .nullable = 1, .name = BYTES("txt")},
        {.descriptor = boolean, .name = BYTES("flag")}};
    const gs_host_definition definition = {HEADER(gs_host_definition),
        .metadata = {HEADER(gs_host_metadata), .kind = GS_HOST_PROVIDER, .volatility = GS_VOLATILE,
            .name = BYTES("fuzz_rows"), .column_count = 3, .columns = fields, .estimated_rows = 7},
        .context = &trial, .begin = begin, .next_batch = next, .end = end};
    assert(gs_register_table_function(connection, &definition, &registration) == GS_OK);
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    trial = (struct trial){.mode = input(data, size, 0) % 8u, .rows = 1u + input(data, size, 1) % 7u,
        .nulls = input(data, size, 2), .letter = input(data, size, 3) % 128u};
    gs_statement statement = {0};
    assert(gs_prepare(connection, SQL("SELECT id,txt,flag FROM fuzz_rows()"), &statement) == GS_OK);
    if (trial.mode == 0) {
        for (unsigned i = 0; i < trial.rows; ++i) {
            gs_value value = {0};
            assert(gs_step(statement) == GS_ROW && gs_column(statement, 0, &value) == GS_OK);
            assert(!value.is_null && value.integer == i + 1);
            assert(gs_column(statement, 1, &value) == GS_OK);
            assert(value.is_null == ((trial.nulls >> i) & 1u));
            if (!value.is_null) assert(value.bytes.size == 1 && value.bytes.data[0] == trial.letter);
            assert(gs_column(statement, 2, &value) == GS_OK && !value.is_null && value.integer == i % 2u);
        }
        assert(gs_step(statement) == GS_DONE && trial.reason == GS_HOST_END_DONE && trial.nexts == 2);
    } else {
        const int32_t status = gs_step(statement);
        assert(status == (trial.mode == 1 ? GS_MISUSE : trial.mode == 5 ? GS_RANGE : GS_TYPE));
        assert(trial.reason == GS_HOST_END_ERROR && trial.nexts == 1);
        gs_error_details error = {HEADER(gs_error_details)};
        assert(gs_error_info(statement, &error) == GS_OK && error.category == status && error.cleanup_status == GS_OK);
    }
    assert(gs_finalize(&statement) == GS_OK && trial.begins == 1 && trial.ends == 1);
    return 0;
}
#else
struct packet {
    struct ArrowSchema schema;
    struct ArrowArray array;
    struct ArrowSchema field_schema;
    struct ArrowArray field_array;
    int schema_first;
};

static void release_schema(struct ArrowSchema *schema)
{
    if (schema->release) schema->release(schema);
    assert(!schema->release);
}

static void release_array(struct ArrowArray *array)
{
    if (array->release) array->release(array);
    assert(!array->release);
}

static void *release_packet(void *opaque)
{
    struct packet *packet = opaque;
    if (packet->schema_first) release_schema(&packet->schema);
    release_array(&packet->array);
    if (!packet->schema_first) release_schema(&packet->schema);
    if (packet->field_schema.release) assert(strcmp(packet->field_schema.format, "u") == 0);
    if (packet->field_array.release) assert(packet->field_array.length >= 1 && packet->field_array.n_buffers == 3);
    release_array(&packet->field_array);
    release_schema(&packet->field_schema);
    return NULL;
}

static void configure(void)
{
    gs_statement setup = {0};
    assert(gs_prepare(connection, SQL("CREATE TABLE packets(id BIGINT PRIMARY KEY,txt TEXT,flag BOOLEAN)"), &setup) == GS_OK);
    assert(gs_step(setup) == GS_DONE && gs_finalize(&setup) == GS_OK);
    assert(gs_prepare(connection, SQL("INSERT INTO packets VALUES(1,'a',TRUE),(2,'',NULL),(3,NULL,FALSE),(4,'é',TRUE)"), &setup) == GS_OK);
    assert(gs_step(setup) == GS_DONE && gs_finalize(&setup) == GS_OK);
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    const unsigned max_rows = 1u + input(data, size, 0) % 4u;
    const uint64_t budget = input(data, size, 1) ? UINT64_C(4096) : UINT64_C(1);
    struct packet packets[4] = {0};
    unsigned count = 0, emitted = 0;
    gs_statement statement = {0};
    assert(gs_prepare(connection, SQL("SELECT id,txt,flag FROM packets ORDER BY id"), &statement) == GS_OK);
    for (;;) {
        struct ArrowSchema schema = {0}; struct ArrowArray array = {0};
        const int32_t status = gs_step_batch(statement, max_rows, budget, &schema, &array);
        if (status != GS_ROW) {
            assert(!schema.release && !array.release);
            assert(budget == 1 ? status == GS_LIMIT && emitted == 0 : status == GS_DONE && emitted == 4);
            break;
        }
        assert(count < 4 && schema.n_children == 3 && array.n_children == 3 && array.offset == 0 &&
               array.length > 0 && array.length <= max_rows && array.length <= 4 - emitted);
        assert(strcmp(schema.children[1]->format, "u") == 0 && strcmp(schema.children[2]->format, "b") == 0);
        const struct ArrowArray *ids = array.children[0], *text = array.children[1], *flags = array.children[2];
        const gs_bytes expected[] = {BYTES("a"), BYTES(""), {0}, BYTES("é")};
        for (int64_t i = 0; i < array.length; ++i) {
            int64_t id; int32_t offsets[2];
            memcpy(&id, (const uint8_t *)ids->buffers[1] + i * sizeof id, sizeof id);
            assert(id == (int64_t)emitted + 1);
            memcpy(offsets, (const uint8_t *)text->buffers[1] + i * sizeof *offsets, sizeof offsets);
            const gs_bytes want = expected[emitted];
            assert(offsets[0] >= 0 && offsets[1] >= offsets[0] && (uint64_t)(offsets[1] - offsets[0]) == want.size);
            const unsigned bit = 1u << i;
            assert((!text->buffers[0] || (*(const uint8_t *)text->buffers[0] & bit) != 0) == (emitted != 2));
            assert((!flags->buffers[0] || (*(const uint8_t *)flags->buffers[0] & bit) != 0) == (emitted != 1));
            if (emitted != 1) assert(((*(const uint8_t *)flags->buffers[1] & bit) != 0) == (emitted != 2));
            if (want.size) assert(memcmp((const uint8_t *)text->buffers[2] + offsets[0], want.data, want.size) == 0);
            ++emitted;
        }
        const uint8_t action = input(data, size, 2 + count);
        struct packet *packet = &packets[count++];
        if (action & 1u) { packet->field_schema = *schema.children[1]; schema.children[1]->release = NULL; }
        if (action & 2u) { packet->field_array = *array.children[1]; array.children[1]->release = NULL; }
        packet->schema = schema; packet->array = array;
        packet->schema_first = (action & 4u) != 0;
    }
    assert(gs_finalize(&statement) == GS_OK);
    while (count) {
        struct packet *packet = &packets[--count];
        if (input(data, size, 6) & 1u) {
            pthread_t worker;
            assert(pthread_create(&worker, NULL, release_packet, packet) == 0);
            assert(pthread_join(worker, NULL) == 0);
        } else release_packet(packet);
    }
    gs_export_memory_statistics stats = {HEADER(gs_export_memory_statistics)};
    assert(gs_export_memory_stats(&stats) == GS_OK && !stats.live_schema_nodes && !stats.live_array_nodes);
    return 0;
}
#endif

static void shutdown_runtime(void)
{
#ifdef GOOSSQL_FUZZ_PROVIDER
    assert(gs_unregister_table_function(&registration) == GS_OK);
#endif
    assert(gs_close(&connection) == GS_OK);
    assert(gs_shutdown() == GS_OK);
}

int LLVMFuzzerInitialize(int *argc, char ***argv)
{
    (void)argc; (void)argv;
    gs_runtime_options runtime = {HEADER(gs_runtime_options)};
    assert(gs_runtime_options_default(&runtime) == GS_OK);
    runtime.runtime_limit = UINT64_C(512) * 1024 * 1024;
    assert(gs_init(&runtime) == GS_OK);
    gs_open_options options = {HEADER(gs_open_options)};
    assert(gs_open_options_default(&options) == GS_OK);
    options.flags = GS_OPEN_MEMORY;
    options.execution.work_units = 2000000;
    options.execution.compilation_work = 2000000;
    assert(gs_open(NULL, 0, &options, &connection) == GS_OK);
    configure();
    assert(atexit(shutdown_runtime) == 0);
    return 0;
}
