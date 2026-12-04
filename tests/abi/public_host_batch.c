#include "goossql.h"
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define HEADER(type) .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION
#define BYTES(text) ((gs_bytes){(const uint8_t *)(text), sizeof(text) - 1})

static const gs_type text_type = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY };
static const gs_type integer_type = { .tag = GS_TYPE_BIGINT };
static const gs_type boolean_type = { .tag = GS_TYPE_BOOLEAN };
static const uint8_t scalar_bytes[] = {'l', 'o', 'c', 'a', 'l', 0, 'x'};
static gs_function callback_function;

struct state {
    gs_connection connection;
    gs_statement statement;
    gs_type result_type;
    uint64_t calls, begins, nexts, ends, position, rows;
    uint32_t reason;
    int return_null, return_error;
};

static void scalar(void *, uint64_t, const gs_value *, gs_result_builder *);

static gs_host_definition scalar_definition(struct state *s, gs_bytes name)
{
    return (gs_host_definition){ HEADER(gs_host_definition),
        .metadata = { HEADER(gs_host_metadata), .kind = GS_HOST_SCALAR,
            .volatility = GS_VOLATILE, .null_policy = GS_CALL_ON_NULL,
            .name = name, .argument_count = 1, .arguments = &text_type,
            .result_type = s->result_type },
        .context = s, .scalar = scalar };
}

static void reentry(struct state *s)
{
    gs_statement nested = {0};
    const uint8_t sql[] = "SELECT 1";
    assert(gs_prepare(s->connection, sql, sizeof(sql) - 1, &nested) == GS_MISUSE);
    assert(nested.runtime_id == 0 && nested.object_id == 0);
    assert(gs_step(s->statement) == GS_MISUSE);
    gs_host_definition definition = scalar_definition(s, BYTES("cannot_reenter"));
    gs_function extra = {0}, current = callback_function;
    assert(gs_register_scalar(s->connection, &definition, &extra) == GS_MISUSE);
    assert(extra.runtime_id == 0 && extra.object_id == 0);
    assert(gs_unregister_scalar(&current) == GS_MISUSE);
    assert(current.runtime_id == callback_function.runtime_id && current.object_id == callback_function.object_id);
    assert(gs_shutdown() == GS_MISUSE);
}

static void scalar(void *context, uint64_t count, const gs_value *arguments,
                   gs_result_builder *builder)
{
    struct state *s = context;
    ++s->calls;
    reentry(s);
    assert(count == 1 && arguments != NULL && arguments[0].descriptor.tag == GS_TYPE_TEXT);
    if (s->return_error) {
        uint8_t message[] = "owned error";
        gs_host_error error = { HEADER(gs_host_error), .code = GS_IO,
            .subcode = 77, .object_id = 91, .message = { message, sizeof(message) - 1 } };
        assert(gs_host_result_error(builder, &error) == GS_IO);
        memset(message, 'X', sizeof(message));
    } else if (s->return_null) {
        assert(gs_host_result_null(builder, &s->result_type) == GS_OK);
    } else {
        uint8_t bytes[sizeof(scalar_bytes)];
        memcpy(bytes, scalar_bytes, sizeof(bytes));
        gs_value value = { .descriptor = s->result_type, .bytes = { bytes, sizeof(bytes) } };
        assert(gs_host_result_value(builder, &value) == GS_OK);
        memset(bytes, 'X', sizeof(bytes));
    }
}

static gs_function register_scalar(struct state *s, const char *spelling)
{
    uint8_t name[32];
    size_t length = strlen(spelling);
    assert(length <= sizeof(name));
    memcpy(name, spelling, length);
    gs_type argument = text_type;
    gs_host_definition definition = scalar_definition(s, (gs_bytes){ name, length });
    definition.metadata.arguments = &argument;
    gs_function result = {0};
    assert(gs_register_scalar(s->connection, &definition, &result) == GS_OK);
    assert(result.runtime_id != 0 && result.object_id != 0);
    memset(name, 'X', sizeof(name));
    memset(&argument, 0, sizeof(argument));
    memset(&definition, 0, sizeof(definition));
    return result;
}

static int32_t begin(void *context, uint64_t count, const gs_value *arguments,
                     void **snapshot, gs_result_builder *error)
{
    struct state *s = context;
    (void)error;
    ++s->begins;
    reentry(s);
    assert(count == 1 && arguments != NULL && !arguments[0].is_null);
    assert(arguments[0].descriptor.tag == GS_TYPE_BIGINT);
    assert(arguments[0].integer == 3);
    s->rows = 3;
    s->position = 0;
    *snapshot = s;
    return GS_OK;
}

static int32_t next_batch(void *context, void *snapshot, uint64_t max_rows,
                          uint64_t budget, gs_host_batch_builder *builder,
                          gs_result_builder *error)
{
    struct state *s = context;
    (void)error;
    ++s->nexts;
    reentry(s);
    assert(snapshot == s && max_rows > 0 && budget > 0);
    if (s->position == s->rows)
        return GS_DONE;
    uint64_t rows = s->rows - s->position;
    if (rows > max_rows)
        rows = max_rows;
    int64_t numbers[3] = {0}, flags[3] = {0};
    uint64_t offsets[4] = {0};
    uint8_t text[3] = {0}, text_valid = 0, flag_valid = 0;
    for (uint64_t i = 0; i < rows; ++i) {
        uint64_t at = s->position + i;
        numbers[i] = (int64_t)(at + 1) * 10;
        flags[i] = at == 0;
        offsets[i + 1] = offsets[i];
        if (at != 2)
            text_valid |= (uint8_t)(1u << i);
        if (at != 1)
            flag_valid |= (uint8_t)(1u << i);
        if (at == 0) {
            memcpy(text, "one", 3);
            offsets[i + 1] += 3;
        }
    }
    gs_column_view columns[3] = {
        { .descriptor = integer_type, .integers = { numbers, rows } },
        { .descriptor = text_type, .bytes = { offsets[rows] ? text : NULL, offsets[rows] },
            .offsets = { offsets, rows + 1 }, .validity = { &text_valid, 1 } },
        { .descriptor = boolean_type, .integers = { flags, rows }, .validity = { &flag_valid, 1 } }
    };
    gs_batch_view batch = { HEADER(gs_batch_view), .rows = rows, .column_count = 3, .columns = columns };
    int32_t status = gs_host_batch_publish(builder, &batch);
    memset(numbers, 0, sizeof(numbers));
    memset(flags, 0, sizeof(flags));
    memset(offsets, 0, sizeof(offsets));
    memset(text, 'X', sizeof(text));
    text_valid = flag_valid = 0;
    if (status == GS_OK)
        s->position += rows;
    return status == GS_OK ? GS_ROW : status;
}

static int32_t end(void *context, void *snapshot, uint32_t reason, gs_result_builder *error)
{
    struct state *s = context;
    (void)error;
    assert(snapshot == s);
    ++s->ends;
    s->reason = reason;
    reentry(s);
    return GS_OK;
}

static gs_table_function register_provider(struct state *s)
{
    uint8_t name[] = "Host_Rows";
    uint8_t names[3][8] = { "n", "label", "flag" };
    gs_type argument = integer_type;
    gs_field fields[3] = {
        { .descriptor = integer_type, .name = { names[0], 1 } },
        { .descriptor = text_type, .nullable = 1, .name = { names[1], 5 } },
        { .descriptor = boolean_type, .nullable = 1, .name = { names[2], 4 } }
    };
    gs_host_definition definition = { HEADER(gs_host_definition),
        .metadata = { HEADER(gs_host_metadata), .kind = GS_HOST_PROVIDER,
            .volatility = GS_VOLATILE, .name = { name, sizeof(name) - 1 },
            .argument_count = 1, .arguments = &argument, .column_count = 3,
            .columns = fields, .estimated_rows = 3, .estimated_bytes = 64 },
        .context = s, .begin = begin, .next_batch = next_batch, .end = end };
    gs_table_function result = {0};
    assert(gs_register_table_function(s->connection, &definition, &result) == GS_OK);
    assert(result.runtime_id != 0 && result.object_id != 0);
    memset(name, 'X', sizeof(name));
    memset(names, 'X', sizeof(names));
    memset(fields, 0, sizeof(fields));
    memset(&argument, 0, sizeof(argument));
    memset(&definition, 0, sizeof(definition));
    return result;
}

static gs_statement prepare(struct state *s, const char *sql)
{
    gs_statement result = {0};
    uint64_t calls = s->calls, begins = s->begins;
    assert(gs_prepare(s->connection, (const uint8_t *)sql, strlen(sql), &result) == GS_OK);
    assert(s->calls == calls && s->begins == begins);
    s->statement = result;
    return result;
}

static void finish(gs_statement *statement)
{
    assert(gs_finalize(statement) == GS_OK);
    assert(statement->runtime_id == 0 && statement->object_id == 0);
}

static void scalar_values(struct state *s, const char *sql)
{
    gs_statement statement = prepare(s, sql);
    assert(gs_step(statement) == GS_ROW);
    gs_value value = {0};
    assert(gs_column(statement, 0, &value) == GS_OK && !value.is_null);
    assert(value.descriptor.tag == s->result_type.tag);
    assert(value.bytes.size == sizeof(scalar_bytes) && memcmp(value.bytes.data, scalar_bytes, sizeof(scalar_bytes)) == 0);
    uint8_t copy[sizeof(scalar_bytes)];
    uint64_t required = 0;
    assert(gs_column_copy(statement, 0, copy, sizeof(copy), &required) == GS_OK);
    assert(required == sizeof(copy) && memcmp(copy, scalar_bytes, sizeof(copy)) == 0);
    assert(gs_step(statement) == GS_DONE);
    finish(&statement);
    s->return_null = 1;
    statement = prepare(s, sql);
    assert(gs_step(statement) == GS_ROW && gs_column(statement, 0, &value) == GS_OK);
    assert(value.is_null && value.descriptor.tag == s->result_type.tag && value.bytes.size == 0);
    assert(gs_step(statement) == GS_DONE);
    finish(&statement);
    s->return_null = 0;
}

static void scalar_error(struct state *s)
{
    s->return_error = 1;
    gs_statement statement = prepare(s, "SELECT copy_text(CAST('input' AS TEXT))");
    assert(gs_step(statement) == GS_IO);
    gs_error_details error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &error) == GS_OK);
    assert(error.category == GS_IO && error.host_code == GS_IO && error.subcode == 77 && error.object_id == 91);
    uint8_t message[11];
    uint64_t required = 0;
    assert(gs_error_message_copy(statement, message, sizeof(message), &required) == GS_OK);
    assert(required == sizeof(message) && memcmp(message, "owned error", sizeof(message)) == 0);
    finish(&statement);
    s->return_error = 0;
}

static void provider_rows(struct state *s)
{
    uint64_t begins = s->begins, ends = s->ends;
    gs_statement statement = prepare(s, "SELECT n,label,flag FROM host_rows(3) ORDER BY n");
    for (int64_t row = 0; row < 3; ++row) {
        assert(gs_step(statement) == GS_ROW);
        gs_value number = {0}, label = {0}, flag = {0};
        assert(gs_column(statement, 0, &number) == GS_OK && number.integer == (row + 1) * 10);
        assert(gs_column(statement, 1, &label) == GS_OK && label.descriptor.tag == GS_TYPE_TEXT);
        assert(gs_column(statement, 2, &flag) == GS_OK && flag.descriptor.tag == GS_TYPE_BOOLEAN);
        assert(label.is_null == (row == 2) && flag.is_null == (row == 1));
        if (row == 0)
            assert(label.bytes.size == 3 && memcmp(label.bytes.data, "one", 3) == 0 && flag.integer == 1);
        else if (row == 1)
            assert(label.bytes.size == 0);
        else
            assert(flag.integer == 0);
    }
    assert(gs_step(statement) == GS_DONE);
    assert(s->begins == begins + 1 && s->ends == ends + 1 && s->reason == GS_HOST_END_DONE);
    finish(&statement);
}

static int64_t arrow_integer(const struct ArrowArray *array, int64_t row)
{
    int64_t value;
    memcpy(&value, (const uint8_t *)array->buffers[1] + row * sizeof(value), sizeof(value));
    return value;
}

static void release_pair(struct ArrowSchema *schema, struct ArrowArray *array)
{
    assert(schema->release != NULL && array->release != NULL);
    array->release(array);
    schema->release(schema);
    assert(schema->release == NULL && array->release == NULL);
}

static void byte_bounded_batches(struct state *s)
{
    gs_statement statement = prepare(s, "SELECT n,label,flag FROM host_rows(3)");
    for (int64_t row = 0; row < 3; ++row) {
        struct ArrowSchema schema = {0};
        struct ArrowArray array = {0};
        assert(gs_step_batch(statement, 3, 22, &schema, &array) == GS_ROW);
        assert(array.length == 1 && array.n_children == 3 && array.offset == 0);
        assert(arrow_integer(array.children[0], 0) == (row + 1) * 10);
        assert(strcmp(schema.children[1]->format, "u") == 0);
        release_pair(&schema, &array);
    }
    struct ArrowSchema schema = {0};
    struct ArrowArray array = {0};
    assert(gs_step_batch(statement, 3, 22, &schema, &array) == GS_DONE);
    assert(schema.release == NULL && array.release == NULL);
    assert(gs_step(statement) == GS_MISUSE);
    assert(gs_reset(statement) == GS_OK);
    assert(gs_step(statement) == GS_ROW);
    assert(gs_step_batch(statement, 3, 4096, &schema, &array) == GS_MISUSE);
    assert(schema.release == NULL && array.release == NULL);
    assert(gs_reset(statement) == GS_OK);
    finish(&statement);
}

struct detached {
    struct ArrowSchema schema;
    struct ArrowArray array;
    int release_array;
};

static void inspect_text(const struct detached *child)
{
    assert(strcmp(child->schema.format, "u") == 0 && strcmp(child->schema.name, "label") == 0);
    assert(child->array.length == 2 && child->array.offset == 0 && child->array.null_count == 0);
    assert(child->array.n_buffers == 3);
    int32_t offsets[3];
    memcpy(offsets, child->array.buffers[1], sizeof(offsets));
    assert(offsets[0] == 0 && offsets[1] == 3 && offsets[2] == 3);
    assert(memcmp(child->array.buffers[2], "one", 3) == 0);
}

static void *release_foreign(void *context)
{
    struct detached *child = context;
    gs_export_memory_statistics stats = { HEADER(gs_export_memory_statistics) };
    assert(gs_export_memory_stats(&stats) == GS_MISUSE);
    assert(gs_shutdown() == GS_MISUSE);
    if (child->release_array) {
        inspect_text(child);
        child->array.release(&child->array);
        assert(child->array.release == NULL);
    } else {
        assert(strcmp(child->schema.name, "label") == 0);
        child->schema.release(&child->schema);
        assert(child->schema.release == NULL);
    }
    return NULL;
}

int main(void)
{
    gs_runtime_options runtime = { HEADER(gs_runtime_options) };
    assert(gs_runtime_options_default(&runtime) == GS_OK);
    assert(runtime.export_bytes == UINT64_C(33554432));
    assert(gs_init(&runtime) == GS_OK);
    gs_open_options options = { HEADER(gs_open_options) };
    assert(gs_open_options_default(&options) == GS_OK);
    options.flags = GS_OPEN_MEMORY;
    gs_connection connection = {0}, other = {0};
    assert(gs_open(NULL, 0, &options, &connection) == GS_OK);
    assert(gs_open(NULL, 0, &options, &other) == GS_OK);
    struct state text = { .connection = connection, .result_type = text_type };
    struct state blob = { .connection = connection, .result_type = { .tag = GS_TYPE_BLOB } };
    struct state provider = { .connection = connection, .result_type = text_type };
    callback_function = register_scalar(&text, "Copy_Text");
    gs_function blob_function = register_scalar(&blob, "copy_blob");
    gs_table_function table_function = register_provider(&provider);

    gs_table_function wrong_table = { callback_function.runtime_id, callback_function.object_id };
    gs_function wrong_scalar = { table_function.runtime_id, table_function.object_id };
    assert(gs_unregister_table_function(&wrong_table) == GS_MISUSE);
    assert(wrong_table.object_id == callback_function.object_id);
    assert(gs_unregister_scalar(&wrong_scalar) == GS_MISUSE && wrong_scalar.object_id == table_function.object_id);
    gs_function wrong_runtime = callback_function;
    wrong_runtime.runtime_id ^= UINT64_C(1);
    assert(gs_unregister_scalar(&wrong_runtime) == GS_MISUSE);

    gs_statement old_plan = prepare(&text, "SELECT copy_text(CAST('input' AS TEXT))");
    gs_function extra = register_scalar(&text, "epoch_change");
    assert(gs_step(old_plan) == GS_SCHEMA_CHANGED);
    finish(&old_plan);
    gs_function stale = extra;
    assert(gs_unregister_scalar(&extra) == GS_OK && extra.object_id == 0 && extra.runtime_id == 0);
    extra = register_scalar(&text, "epoch_change");
    assert(extra.object_id != stale.object_id && gs_unregister_scalar(&stale) == GS_MISUSE);
    assert(gs_unregister_scalar(&extra) == GS_OK);

    gs_statement active = prepare(&text, "SELECT copy_text(CAST('input' AS TEXT))");
    assert(gs_step(active) == GS_ROW);
    gs_function retained = callback_function;
    assert(gs_unregister_scalar(&retained) == GS_BUSY && retained.object_id == callback_function.object_id);
    gs_host_definition definition = scalar_definition(&text, BYTES("blocked"));
    gs_function blocked = {0};
    assert(gs_register_scalar(other, &definition, &blocked) == GS_BUSY && blocked.object_id == 0);
    struct ArrowSchema unused_schema = {0};
    struct ArrowArray unused_array = {0};
    assert(gs_step_batch(active, 3, 4096, &unused_schema, &unused_array) == GS_MISUSE);
    assert(unused_schema.release == NULL && unused_array.release == NULL);
    assert(gs_step(active) == GS_DONE);
    finish(&active);

    scalar_values(&text, "SELECT copy_text(CAST('input' AS TEXT))");
    scalar_values(&blob, "SELECT copy_blob(CAST('input' AS TEXT))");
    scalar_error(&text);
    provider_rows(&provider);
    byte_bounded_batches(&provider);
    gs_export_memory_statistics stats = { HEADER(gs_export_memory_statistics) };
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.live_schema_nodes == 0 && stats.live_array_nodes == 0);
    assert(gs_set_export_limit(UINT64_C(67108864)) == GS_OK);
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.cap_bytes == UINT64_C(67108864));
    assert(gs_set_export_limit(UINT64_C(33554432)) == GS_OK);

    gs_statement statement = prepare(&provider, "SELECT n,label,flag FROM host_rows(3)");
    struct ArrowSchema schema = {0};
    struct ArrowArray array = {0};
    assert(gs_step_batch(statement, 2, 4096, &schema, &array) == GS_ROW);
    assert(strcmp(schema.format, "+s") == 0 && schema.n_children == 3 && array.length == 2);
    assert(arrow_integer(array.children[0], 0) == 10 && arrow_integer(array.children[0], 1) == 20);
    assert(array.children[2]->null_count == 1);
    assert(((const uint8_t *)array.children[2]->buffers[0])[0] == 1);
    assert(((const uint8_t *)array.children[2]->buffers[1])[0] == 1);
    assert(gs_set_export_limit(0) == GS_LIMIT);
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.live_schema_nodes == 4 && stats.live_array_nodes == 4);
    uint64_t pair_bytes = stats.retained_bytes;
    assert(gs_reset(statement) == GS_OK);
    finish(&statement);
    assert(gs_unregister_table_function(&table_function) == GS_OK && table_function.object_id == 0);
    assert(gs_unregister_table_function(&table_function) == GS_MISUSE);
    assert(gs_unregister_scalar(&blob_function) == GS_OK);
    retained = callback_function;
    assert(gs_unregister_scalar(&callback_function) == GS_OK);
    assert(gs_unregister_scalar(&retained) == GS_MISUSE);
    assert(gs_close(&connection) == GS_OK && connection.object_id == 0);
    assert(gs_close(&other) == GS_OK && other.object_id == 0);
    assert(gs_shutdown() == GS_BUSY);

    struct ArrowSchema moved_schema = schema;
    struct ArrowArray moved_array = array;
    schema.release = NULL;
    array.release = NULL;
    struct detached child = { .schema = *moved_schema.children[1], .array = *moved_array.children[1], .release_array = 1 };
    moved_schema.children[1]->release = NULL;
    moved_array.children[1]->release = NULL;
    inspect_text(&child);
    release_pair(&moved_schema, &moved_array);
    inspect_text(&child);
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.live_schema_nodes == 1 && stats.live_array_nodes == 1);
    assert(stats.retained_bytes < pair_bytes && gs_shutdown() == GS_BUSY);
    pthread_t thread;
    assert(pthread_create(&thread, NULL, release_foreign, &child) == 0);
    assert(pthread_join(thread, NULL) == 0);
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.live_schema_nodes == 1 && stats.live_array_nodes == 0);
    assert(gs_shutdown() == GS_BUSY);
    child.release_array = 0;
    assert(pthread_create(&thread, NULL, release_foreign, &child) == 0);
    assert(pthread_join(thread, NULL) == 0);
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.live_schema_nodes == 0 && stats.live_array_nodes == 0);
    assert(gs_shutdown() == GS_OK);
    puts("public host/batch ABI: copied callbacks, typed tokens, provider SQL, bounded batches and detached foreign release");
    return 0;
}
