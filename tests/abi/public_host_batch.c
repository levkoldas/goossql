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
static const gs_type double_type = { .tag = GS_TYPE_DOUBLE };
static const uint8_t scalar_bytes[] = {'l', 'o', 'c', 'a', 'l', 0, 'x'};
static gs_function callback_function;

struct state {
    gs_connection connection;
    gs_statement statement;
    gs_type result_type;
    uint64_t calls, begins, nexts, ends, position, rows;
    uint32_t reason;
    int return_null, return_error, provider_fault;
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
    ++s->nexts;
    reentry(s);
    assert(snapshot == s && max_rows > 0 && budget > 0);
    if (s->provider_fault && s->position != 0) {
        const gs_host_error problem = { HEADER(gs_host_error), .code = GS_IO, .subcode = 81,
            .object_id = 901, .message = BYTES("provider read failed") };
        return gs_host_result_error(error, &problem);
    }
    if (s->position == s->rows)
        return GS_DONE;
    uint64_t rows = s->rows - s->position;
    if (rows > max_rows)
        rows = max_rows;
    if (s->provider_fault && rows > 2)
        rows = 2;
    int64_t numbers[3] = {0}, flags[3] = {0};
    double reals[3] = {0};
    uint64_t offsets[4] = {0};
    uint8_t text[3] = {0}, text_valid = 0, flag_valid = 0;
    for (uint64_t i = 0; i < rows; ++i) {
        uint64_t at = s->position + i;
        numbers[i] = (int64_t)(at + 1) * 10;
        flags[i] = at == 0;
        reals[i] = at == 0 ? -0.0 : at == 1 ? 0x0.0000000000001p-1022 : -0x1.8p0;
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
    gs_column_view columns[4] = {
        { .descriptor = integer_type, .integers = { numbers, rows } },
        { .descriptor = text_type, .bytes = { offsets[rows] ? text : NULL, offsets[rows] },
            .offsets = { offsets, rows + 1 }, .validity = { &text_valid, 1 } },
        { .descriptor = boolean_type, .integers = { flags, rows }, .validity = { &flag_valid, 1 } },
        { .descriptor = double_type, .reals = { reals, rows } }
    };
    gs_batch_view batch = { HEADER(gs_batch_view), .rows = rows, .column_count = 4, .columns = columns };
    int32_t status = gs_host_batch_publish(builder, &batch);
    memset(numbers, 0, sizeof(numbers));
    memset(flags, 0, sizeof(flags));
    memset(reals, 0, sizeof(reals));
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
    assert(snapshot == s);
    ++s->ends;
    s->reason = reason;
    reentry(s);
    if (s->provider_fault) {
        const gs_host_error problem = { HEADER(gs_host_error), .code = GS_IO, .subcode = 82,
            .object_id = 902, .message = BYTES("provider close failed") };
        return gs_host_result_error(error, &problem);
    }
    return GS_OK;
}

static gs_table_function register_provider(struct state *s)
{
    uint8_t name[] = "Host_Rows";
    uint8_t names[4][12] = { "n", "label", "flag", "real_value" };
    gs_type argument = integer_type;
    gs_field fields[4] = {
        { .descriptor = integer_type, .name = { names[0], 1 } },
        { .descriptor = text_type, .nullable = 1, .name = { names[1], 5 } },
        { .descriptor = boolean_type, .nullable = 1, .name = { names[2], 4 } },
        { .descriptor = double_type, .name = { names[3], 10 } }
    };
    gs_host_definition definition = { HEADER(gs_host_definition),
        .metadata = { HEADER(gs_host_metadata), .kind = GS_HOST_PROVIDER,
            .volatility = GS_VOLATILE, .name = { name, sizeof(name) - 1 },
            .argument_count = 1, .arguments = &argument, .column_count = 4,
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
    int32_t status = gs_prepare(s->connection, (const uint8_t *)sql, strlen(sql), &result);
    if (status != GS_OK) {
        gs_error_details info = { HEADER(gs_error_details) };
        assert(gs_connection_error_info(s->connection, &info) == GS_OK);
        fprintf(stderr, "prepare status %d, subcode %u, span %lld:%lld: %s\n",
            status, info.subcode, (long long)info.span_start, (long long)info.span_end, sql);
    }
    assert(status == GS_OK);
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

static void assert_scalar_diagnostic(gs_statement statement)
{
    gs_error_details error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &error) == GS_OK);
    assert(error.category == GS_IO && error.host_code == GS_IO && error.subcode == 77 && error.object_id == 91);
    uint8_t message[11];
    uint64_t required = 0;
    assert(gs_error_message_copy(statement, message, sizeof(message), &required) == GS_OK);
    assert(required == sizeof(message) && memcmp(message, "owned error", sizeof(message)) == 0);
}

static void scalar_error(struct state *s)
{
    s->return_error = 1;
    gs_statement statement = prepare(s, "SELECT copy_text(CAST('input' AS TEXT))");
    assert(gs_step(statement) == GS_IO);
    assert_scalar_diagnostic(statement);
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

static void assert_arrow_text(const struct ArrowArray *column, int64_t row, gs_bytes expected)
{
    assert(column->offset == 0 && column->n_buffers == 3 && row < column->length);
    if (column->buffers[0] != NULL)
        assert((((const uint8_t *)column->buffers[0])[row / 8] & (1u << (row % 8))) != 0);
    int32_t interval[2];
    memcpy(interval, (const uint8_t *)column->buffers[1] + row * sizeof(int32_t), sizeof interval);
    assert(interval[0] >= 0 && interval[1] >= interval[0] &&
           (uint64_t)(interval[1] - interval[0]) == expected.size);
    if (expected.size != 0) {
        assert(column->buffers[2] != NULL);
        assert(memcmp((const uint8_t *)column->buffers[2] + interval[0], expected.data, expected.size) == 0);
    }
}

static void encoded_result_lifetimes(struct state *s)
{
    gs_statement setup = prepare(s, "CREATE TABLE borrowed_rows(n BIGINT NOT NULL,v TEXT)");
    assert(gs_step(setup) == GS_DONE);
    finish(&setup);
    uint8_t contents[8192];
    for (size_t i = 0; i < sizeof contents; ++i)
        contents[i] = (uint8_t)('a' + i % 26);
    setup = prepare(s, "INSERT INTO borrowed_rows VALUES(3,NULL),(1,CAST(? AS TEXT)),(2,'')");
    const gs_value text = { .descriptor = text_type, .bytes = {contents, sizeof contents} };
    assert(gs_bind(setup, 1, &text) == GS_OK && gs_step(setup) == GS_DONE);
    finish(&setup);

    const char *sql = "SELECT n,v FROM borrowed_rows ORDER BY n";
    gs_statement query = prepare(s, sql);
    gs_value original, reused;
    assert(gs_step(query) == GS_ROW && gs_column(query, 1, &original) == GS_OK &&
           original.bytes.size == sizeof contents && memcmp(original.bytes.data, contents, sizeof contents) == 0);
    gs_statement other = prepare(s, "SELECT v||v||v FROM borrowed_rows WHERE n=1");
    assert(gs_step(other) == GS_ROW && gs_column(other, 0, &reused) == GS_OK && reused.bytes.size == 3 * sizeof contents);
    finish(&other);
    assert(memcmp(original.bytes.data, contents, sizeof contents) == 0);
    assert(gs_reset(query) == GS_OK);
    assert(gs_column(query, 1, &reused) == GS_MISUSE);

    struct ArrowSchema first_schema = {0}, second_schema = {0};
    struct ArrowArray first = {0}, second = {0};
    assert(gs_step_batch(query, 3, sizeof contents + 17, &first_schema, &first) == GS_ROW && first.length == 1);
    assert(arrow_integer(first.children[0], 0) == 1);
    assert(gs_step_batch(query, 3, 128, &second_schema, &second) == GS_ROW && second.length == 2);
    assert(arrow_integer(second.children[0], 0) == 2 && arrow_integer(second.children[0], 1) == 3);
    assert(second.children[1]->null_count == 1);
    assert(gs_step_batch(query, 1, 128, &(struct ArrowSchema){0}, &(struct ArrowArray){0}) == GS_DONE);
    finish(&query);
    assert_arrow_text(first.children[1], 0, text.bytes);
    assert_arrow_text(second.children[1], 0, BYTES(""));
    assert((((const uint8_t *)second.children[1]->buffers[0])[0] & 2u) == 0);
    release_pair(&first_schema, &first);
    release_pair(&second_schema, &second);
}

static void count_advance(void *context, const gs_trace_event *event);

static void batch_query_memory(struct state *s)
{
    const char *const commands[] = {
        "CREATE TABLE arrow_caps(n BIGINT,label TEXT)",
        "INSERT INTO arrow_caps VALUES (1,'one'),(2,'two'),(3,'tri'),(4,'for'),(5,'fiv'),(6,'six')"
    };
    for (size_t i = 0; i < sizeof commands / sizeof commands[0]; ++i) {
        gs_statement statement = prepare(s, commands[i]);
        assert(gs_step(statement) == GS_DONE);
        finish(&statement);
    }
    gs_limits original = { HEADER(gs_limits) };
    assert(gs_get_limits(s->connection, &original) == GS_OK);
    /* Typed source selection, then Arrow conversion buffers, cells and data.
     * A real blocking sort keeps the latter arms off the typed source path. */
    const uint64_t demand[] = {3, 3, 5, 2};
    for (size_t arm = 0; arm < sizeof demand / sizeof demand[0]; ++arm) {
        const int source = arm == 0, text = arm == 3;
        const char *sql = source ? "SELECT n FROM arrow_caps" :
            text ? "SELECT label FROM arrow_caps ORDER BY n" : "SELECT n FROM arrow_caps ORDER BY n";
        gs_statement statement = prepare(s, sql);
        struct ArrowSchema prior_schema = {0}, schema = {0};
        struct ArrowArray prior_array = {0}, array = {0};
        assert(gs_step_batch(statement, 1, 4096, &prior_schema, &prior_array) == GS_ROW && prior_array.length == 1);
        enum { query = 2 };
        gs_memory_statistics memory = { HEADER(gs_memory_statistics) };
        assert(gs_memory_stats(s->connection, &memory) == GS_OK);
        gs_limits capped = original;
        capped.query_bytes = memory.retained_bytes[query] + memory.pending_bytes[query] + memory.grants[query];
        assert(gs_set_limits(s->connection, &capped) == GS_OK);
        unsigned advanced = 0;
        gs_trace_options trace = { HEADER(gs_trace_options), .callback = count_advance, .context = &advanced };
        assert(gs_set_trace(&trace) == GS_OK);
        assert(gs_step_batch(statement, demand[arm], 4096, &schema, &array) == GS_LIMIT);
        assert(schema.release == NULL && array.release == NULL);
        assert(source ? advanced == 0 : advanced != 0);
        trace.callback = NULL;
        trace.context = NULL;
        assert(gs_set_trace(&trace) == GS_OK);
        gs_error_details error = { HEADER(gs_error_details) };
        assert(gs_error_info(statement, &error) == GS_OK && error.category == GS_LIMIT &&
               error.subcode == GS_SUBCODE_LIMIT_QUERY_MEMORY && error.phase == GS_PHASE_EXECUTE &&
               error.effect == GS_EFFECT_UNCHANGED && error.required_bytes > 0 &&
               error.available_bytes == 0 && error.cleanup_status == GS_OK);
        gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
        assert(gs_statement_counters(statement, &counters) == GS_OK && counters.rows_emitted == 1);
        assert(gs_set_limits(s->connection, &original) == GS_OK && gs_reset(statement) == GS_OK);
        assert(gs_step_batch(statement, 1, 4096, &schema, &array) == GS_ROW && array.length == 1);
        if (text) {
            assert_arrow_text(array.children[0], 0, BYTES("one"));
            assert_arrow_text(prior_array.children[0], 0, BYTES("one"));
        } else {
            assert(arrow_integer(array.children[0], 0) == 1);
            assert(arrow_integer(prior_array.children[0], 0) == 1);
        }
        release_pair(&schema, &array);
        release_pair(&prior_schema, &prior_array);
        finish(&statement);
    }
}

static void count_advance(void *context, const gs_trace_event *event)
{
    if (event->event == GS_TRACE_AFTER_STEP && event->category == GS_ROW)
        ++*(unsigned *)context;
}

static void batch_work_limit(struct state *s)
{
    const gs_bytes sql = BYTES("SELECT 42");
    gs_execution_options options = { HEADER(gs_execution_options) };
    assert(gs_execution_options_default(&options) == GS_OK);
    gs_statement statement = {0};
    struct ArrowSchema schema = {0};
    struct ArrowArray array = {0};
    assert(gs_prepare_with_options(s->connection, sql.data, sql.size, &options, &statement) == GS_OK);
    assert(gs_step_batch(statement, 1, 4096, &schema, &array) == GS_ROW &&
           array.length == 1 && arrow_integer(array.children[0], 0) == 42);
    gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
    assert(gs_statement_counters(statement, &counters) == GS_OK && counters.work_units > 1);
    options.work_units = counters.work_units - 1;
    release_pair(&schema, &array);
    finish(&statement);

    unsigned advanced = 0;
    gs_trace_options trace = { HEADER(gs_trace_options), .callback = count_advance, .context = &advanced };
    assert(gs_set_trace(&trace) == GS_OK);
    assert(gs_prepare_with_options(s->connection, sql.data, sql.size, &options, &statement) == GS_OK);
    assert(gs_step_batch(statement, 1, 4096, &schema, &array) == GS_LIMIT &&
           advanced == 1 && schema.release == NULL && array.release == NULL);
    gs_error_details error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &error) == GS_OK && error.category == GS_LIMIT &&
           error.subcode == GS_SUBCODE_LIMIT_WORK && error.phase == GS_PHASE_EXECUTE &&
           error.effect == GS_EFFECT_UNCHANGED && error.required_bytes == 0 && error.cleanup_status == GS_OK);
    finish(&statement);
    trace.callback = NULL;
    trace.context = NULL;
    assert(gs_set_trace(&trace) == GS_OK);
}

static void table_projection_wave(struct state *s)
{
    const struct {
        const char *sql;
        int64_t first, rows, sign;
        uint64_t scanned;
    } cases[] = {
        { "SELECT -n,COALESCE(label,'fallback') FROM arrow_caps", 1, 3, -1, 3 },
        { "SELECT -n,COALESCE(label,'fallback') FROM arrow_caps LIMIT 2 OFFSET 1", 2, 2, -1, 3 },
        { "(SELECT -n,COALESCE(label,'fallback') FROM arrow_caps LIMIT 4 OFFSET 1) LIMIT 2 OFFSET 1", 3, 2, -1, 4 },
        { "SELECT n,label FROM arrow_caps WHERE n>=1 LIMIT 2 OFFSET 1", 2, 2, 1, 3 },
    };
    const gs_bytes expected[] = { BYTES("one"), BYTES("two"), BYTES("tri"), BYTES("for") };
    unsigned advanced = 0;
    gs_trace_options trace = { HEADER(gs_trace_options), .callback = count_advance, .context = &advanced };
    assert(gs_set_trace(&trace) == GS_OK);
    for (size_t test = 0; test < sizeof cases / sizeof cases[0]; ++test) {
        gs_statement statement = prepare(s, cases[test].sql);
        struct ArrowSchema schema = {0};
        struct ArrowArray array = {0};
        advanced = 0;
        assert(gs_step_batch(statement, 3, 4096, &schema, &array) == GS_ROW &&
               advanced == 1 && array.length == cases[test].rows && array.n_children == 2);
        gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
        assert(gs_statement_counters(statement, &counters) == GS_OK &&
               counters.rows_scanned == cases[test].scanned && counters.rows_emitted == (uint64_t)cases[test].rows);
        for (int64_t i = 0; i < cases[test].rows; ++i) {
            int64_t n = cases[test].first + i;
            assert(arrow_integer(array.children[0], i) == n * cases[test].sign);
            assert_arrow_text(array.children[1], i, expected[n - 1]);
        }
        release_pair(&schema, &array);
        if (test != 0) assert(gs_step_batch(statement, 3, 4096, &schema, &array) == GS_DONE);
        finish(&statement);
    }
    trace.callback = NULL;
    trace.context = NULL;
    assert(gs_set_trace(&trace) == GS_OK);
}

static void discarded_projection_size(struct state *s)
{
    gs_statement statement = prepare(s, "CREATE TABLE arrow_wide(n BIGINT,b BLOB)");
    assert(gs_step(statement) == GS_DONE);
    finish(&statement);
    /* A small overflow-backed input repeated in the projection exceeds the
     * SQL row cap even though it could never appear in this Arrow output. */
    static const uint8_t bytes[262144] = {1};
    const gs_value input = { .descriptor = { .tag = GS_TYPE_BLOB }, .bytes = { bytes, sizeof bytes } };
    const gs_bytes insert = BYTES("INSERT INTO arrow_wide VALUES (1,?),(2,X'61')");
    gs_execution_options setup = { HEADER(gs_execution_options) };
    assert(gs_execution_options_default(&setup) == GS_OK);
    setup.expression_bytes = 2 * sizeof bytes;
    setup.execution_bytes = 4 * sizeof bytes;
    assert(gs_prepare_with_options(s->connection, insert.data, insert.size, &setup, &statement) == GS_OK);
    assert(gs_bind(statement, 1, &input) == GS_OK);
    assert(gs_step(statement) == GS_DONE);
    finish(&statement);
    const char prefix[] = "SELECT -n";
    const char suffix[] = " FROM arrow_wide LIMIT 1 OFFSET 1";
    enum { copies = 128 };
    char sql[sizeof prefix - 1 + copies * 2 + sizeof suffix];
    memcpy(sql, prefix, sizeof prefix - 1);
    for (size_t i = 0; i < copies; ++i) memcpy(sql + sizeof prefix - 1 + i * 2, ",b", 2);
    memcpy(sql + sizeof prefix - 1 + copies * 2, suffix, sizeof suffix);
    statement = prepare(s, sql);
    struct ArrowArray array = {0};
    struct ArrowSchema schema = {0};
    assert(gs_step(statement) == GS_LIMIT);
    gs_error_details row_error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &row_error) == GS_OK && row_error.category == GS_LIMIT);
    assert(gs_reset(statement) == GS_OK);
    assert(gs_step_batch(statement, 4, 4096, &schema, &array) == GS_LIMIT && !array.release && !schema.release);
    gs_error_details batch_error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &batch_error) == GS_OK && batch_error.category == row_error.category &&
           batch_error.subcode == row_error.subcode && batch_error.phase == GS_PHASE_EXECUTE &&
           batch_error.effect == GS_EFFECT_UNCHANGED && batch_error.cleanup_status == GS_OK &&
           batch_error.required_bytes == row_error.required_bytes && batch_error.available_bytes == row_error.available_bytes);
    gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
    assert(gs_statement_counters(statement, &counters) == GS_OK && counters.rows_scanned == 1 && counters.rows_emitted == 0);
    finish(&statement);
}

static void lazy_expression_callbacks(struct state *s)
{
    const char *const setup[] = {
        "CREATE TABLE lazy_lanes(n BIGINT PRIMARY KEY,flag BOOLEAN,fallback TEXT)",
        "INSERT INTO lazy_lanes VALUES (1,FALSE,'keep'),(2,TRUE,NULL),(3,NULL,NULL)"
    };
    for (size_t i = 0; i < sizeof setup / sizeof setup[0]; ++i) {
        gs_statement statement = prepare(s, setup[i]);
        assert(gs_step(statement) == GS_DONE);
        finish(&statement);
    }
    /* Rows are inserted in RowId order into this simple scan. The first
     * skips both calls, the second reaches both, and the third has NULL flag. */
    const char *sql =
        "SELECT n,CASE WHEN flag THEN copy_text(CAST('case' AS TEXT)) ELSE 'base' END AS k,"
        "COALESCE(fallback,copy_text(CAST('coalesce' AS TEXT))) AS v FROM lazy_lanes";
    const gs_bytes copied = { scalar_bytes, sizeof scalar_bytes };
    const gs_bytes expected[3][2] = {{BYTES("base"), BYTES("keep")}, {copied, copied}, {BYTES("base"), copied}};
    const uint64_t after[] = {0, 2, 3};
    uint64_t calls = s->calls;
    gs_statement statement = prepare(s, sql);
    for (int64_t row = 0; row < 3; ++row) {
        assert(gs_step(statement) == GS_ROW && s->calls == calls + after[row]);
        gs_value value = {0};
        assert(gs_column(statement, 0, &value) == GS_OK && value.descriptor.tag == GS_TYPE_BIGINT &&
               !value.is_null && value.integer == row + 1);
        for (int64_t col = 0; col < 2; ++col) {
            gs_bytes want = expected[row][col];
            assert(gs_column(statement, col + 1, &value) == GS_OK && value.descriptor.tag == GS_TYPE_TEXT &&
                   !value.is_null && value.bytes.size == want.size && memcmp(value.bytes.data, want.data, want.size) == 0);
        }
    }
    assert(gs_step(statement) == GS_DONE);
    finish(&statement);

    calls = s->calls;
    statement = prepare(s, sql);
    struct ArrowSchema schema = {0};
    struct ArrowArray array = {0};
    assert(gs_step_batch(statement, 3, 4096, &schema, &array) == GS_ROW && s->calls == calls + 3);
    assert(array.length == 3 && array.n_children == 3 && schema.n_children == 3);
    assert(strcmp(schema.children[1]->format, "u") == 0 && strcmp(schema.children[2]->format, "u") == 0);
    for (int64_t row = 0; row < 3; ++row) {
        assert(arrow_integer(array.children[0], row) == row + 1);
        assert_arrow_text(array.children[1], row, expected[row][0]);
        assert_arrow_text(array.children[2], row, expected[row][1]);
    }
    release_pair(&schema, &array);
    assert(gs_step_batch(statement, 3, 4096, &schema, &array) == GS_DONE);
    finish(&statement);

    s->return_error = 1;
    for (int mode = 0; mode < 3; ++mode) {
        calls = s->calls;
        statement = prepare(s, sql);
        int32_t status;
        if (mode == 0) {
            assert(gs_step(statement) == GS_ROW && s->calls == calls);
            status = gs_step(statement);
        } else {
            if (mode == 1) {
                assert(gs_step_batch(statement, 1, 4096, &schema, &array) == GS_ROW && s->calls == calls);
                assert(array.length == 1 && arrow_integer(array.children[0], 0) == 1);
                release_pair(&schema, &array);
            }
            status = gs_step_batch(statement, 3, 4096, &schema, &array);
            assert(schema.release == NULL && array.release == NULL);
        }
        assert(status == GS_IO && s->calls == calls + 1);
        assert_scalar_diagnostic(statement);
        finish(&statement);
    }
    s->return_error = 0;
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

static void selected_text_batches(struct state *s)
{
    uint64_t begins = s->begins, nexts = s->nexts, ends = s->ends;
    gs_statement statement = prepare(s,
        "SELECT n,COALESCE(label,'missing') AS display,label FROM host_rows(3) WHERE label='one' OR label IS NULL");
    struct ArrowSchema schemas[2] = {0}, done_schema = {0};
    struct ArrowArray arrays[2] = {0}, done_array = {0};
    assert(gs_step_batch(statement, 3, 34, &schemas[0], &arrays[0]) == GS_ROW);
    gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
    assert(gs_statement_counters(statement, &counters) == GS_OK && counters.rows_scanned == 3);
    /* The second selected row did not fit the first export. Interleave a
     * different plan before reading the retained projection suffix. */
    gs_statement other = prepare(s, "SELECT 904");
    gs_value scalar = {0};
    assert(gs_step(other) == GS_ROW && gs_column(other, 0, &scalar) == GS_OK && scalar.integer == 904);
    finish(&other);
    assert(gs_step_batch(statement, 1, 4096, &schemas[1], &arrays[1]) == GS_ROW);
    assert(gs_step_batch(statement, 1, 4096, &done_schema, &done_array) == GS_DONE);
    assert(done_schema.release == NULL && done_array.release == NULL);
    assert(s->begins == begins + 1 && s->nexts == nexts + 2 && s->ends == ends + 1 && s->reason == GS_HOST_END_DONE);
    assert(gs_reset(statement) == GS_OK);
    finish(&statement);

    for (size_t i = 0; i < 2; ++i) {
        assert(arrays[i].length == 1 && arrays[i].n_children == 3 && schemas[i].n_children == 3);
        assert(strcmp(schemas[i].children[1]->name, "display") == 0 &&
               strcmp(schemas[i].children[1]->format, "u") == 0 && strcmp(schemas[i].children[2]->format, "u") == 0);
    }
    assert(arrow_integer(arrays[0].children[0], 0) == 10 && arrow_integer(arrays[1].children[0], 0) == 30);
    assert_arrow_text(arrays[0].children[1], 0, BYTES("one"));
    assert_arrow_text(arrays[0].children[2], 0, BYTES("one"));
    assert_arrow_text(arrays[1].children[1], 0, BYTES("missing"));
    const struct ArrowArray *null_label = arrays[1].children[2];
    assert(null_label->null_count == 1 && (((const uint8_t *)null_label->buffers[0])[0] & 1) == 0);
    release_pair(&schemas[1], &arrays[1]);
    release_pair(&schemas[0], &arrays[0]);

    begins = s->begins; nexts = s->nexts; ends = s->ends;
    statement = prepare(s, "SELECT n,CAST(CASE WHEN n=10 THEN '1' ELSE label END AS BIGINT) FROM host_rows(3)");
    assert(gs_step_batch(statement, 1, 4096, &schemas[0], &arrays[0]) == GS_ROW);
    assert(gs_statement_counters(statement, &counters) == GS_OK && counters.rows_scanned == 1);
    assert(gs_step_batch(statement, 1, 4096, &done_schema, &done_array) == GS_RANGE);
    gs_error_details conversion = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &conversion) == GS_OK && conversion.category == GS_RANGE &&
           conversion.subcode == 0 && conversion.phase == GS_PHASE_EXECUTE && conversion.cleanup_status == GS_OK);
    assert(done_schema.release == NULL && done_array.release == NULL);
    assert(s->begins == begins + 1 && s->nexts == nexts + 1 && s->ends == ends + 1 && s->reason == GS_HOST_END_ERROR);
    finish(&statement);
    assert(arrow_integer(arrays[0].children[0], 0) == 10 && arrow_integer(arrays[0].children[1], 0) == 1);
    release_pair(&schemas[0], &arrays[0]);
}

static void limited_provider_wave(struct state *s)
{
    uint64_t begins = s->begins, nexts = s->nexts, ends = s->ends;
    gs_statement statement = prepare(s, "SELECT n,label FROM host_rows(3) LIMIT 2 OFFSET 1");
    struct ArrowSchema first_schema = {0}, schema = {0};
    struct ArrowArray first = {0}, array = {0};
    assert(gs_step_batch(statement, 4, 20, &first_schema, &first) == GS_ROW && first.length == 1);
    assert(s->begins == begins + 1 && s->nexts == nexts + 1 && s->ends == ends);
    gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
    assert(gs_statement_counters(statement, &counters) == GS_OK && counters.rows_scanned == 3 && counters.rows_emitted == 1);
    assert(gs_step_batch(statement, 1, 4096, &schema, &array) == GS_ROW && array.length == 1 &&
           arrow_integer(array.children[0], 0) == 30);
    assert(array.children[1]->null_count == 1 && (((const uint8_t *)array.children[1]->buffers[0])[0] & 1) == 0);
    release_pair(&schema, &array);
    assert(gs_step_batch(statement, 1, 4096, &schema, &array) == GS_DONE && !schema.release && !array.release);
    assert(s->nexts == nexts + 1 && s->ends == ends + 1 && s->reason == GS_HOST_END_RESET);
    finish(&statement);
    assert(arrow_integer(first.children[0], 0) == 20);
    assert_arrow_text(first.children[1], 0, BYTES(""));
    release_pair(&first_schema, &first);

    statement = prepare(s, "SELECT label,n,label AS repeated FROM host_rows(3) WHERE n<>20");
    unsigned advanced = 0;
    gs_trace_options trace = { HEADER(gs_trace_options), .callback = count_advance, .context = &advanced };
    assert(gs_set_trace(&trace) == GS_OK);
    assert(gs_step_batch(statement, 3, 4096, &schema, &array) == GS_ROW &&
           advanced == 1 && array.length == 2 && array.n_children == 3);
    assert(arrow_integer(array.children[1], 0) == 10 && arrow_integer(array.children[1], 1) == 30);
    for (size_t col = 0; col < 3; col += 2) {
        assert_arrow_text(array.children[col], 0, BYTES("one"));
        assert(array.children[col]->null_count == 1 && (((const uint8_t *)array.children[col]->buffers[0])[0] & 3) == 1);
    }
    assert(strcmp(schema.children[2]->name, "repeated") == 0);
    release_pair(&schema, &array);
    assert(gs_step_batch(statement, 3, 4096, &schema, &array) == GS_DONE);
    finish(&statement);
    trace.callback = NULL;
    trace.context = NULL;
    assert(gs_set_trace(&trace) == GS_OK);

    statement = prepare(s, "SELECT 20/(n-30) FROM host_rows(3) LIMIT 1 OFFSET 1");
    assert(gs_step_batch(statement, 4, 4096, &schema, &array) == GS_ROW && array.length == 1 &&
           arrow_integer(array.children[0], 0) == -2);
    release_pair(&schema, &array);
    assert(gs_step_batch(statement, 4, 4096, &schema, &array) == GS_DONE);
    assert(gs_statement_counters(statement, &counters) == GS_OK && counters.rows_scanned == 2);
    finish(&statement);

    statement = prepare(s, "SELECT 20/(n-10) FROM host_rows(3) LIMIT 1 OFFSET 1");
    assert(gs_step_batch(statement, 4, 4096, &schema, &array) == GS_RANGE && !schema.release && !array.release);
    gs_error_details error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &error) == GS_OK && error.category == GS_RANGE &&
           error.subcode == GS_SUBCODE_DIVIDE_BY_ZERO && error.cleanup_status == GS_OK && s->reason == GS_HOST_END_ERROR);
    finish(&statement);

    begins = s->begins; nexts = s->nexts; ends = s->ends;
    statement = prepare(s, "SELECT -n FROM host_rows(3) LIMIT 0 OFFSET 1");
    assert(gs_step_batch(statement, 4, 4096, &schema, &array) == GS_DONE && !schema.release && !array.release);
    assert(s->begins == begins && s->nexts == nexts && s->ends == ends);
    finish(&statement);

    statement = prepare(s, "SELECT -n FROM host_rows(3) LIMIT 1 OFFSET 3");
    assert(gs_step_batch(statement, 4, 4096, &schema, &array) == GS_DONE && !schema.release && !array.release);
    assert(gs_statement_counters(statement, &counters) == GS_OK && counters.rows_scanned == 3 && counters.rows_emitted == 0);
    assert(s->begins == begins + 1 && s->nexts == nexts + 2 && s->ends == ends + 1 && s->reason == GS_HOST_END_DONE);
    finish(&statement);
}

static void provider_binary64(struct state *s)
{
    gs_statement statement = prepare(s, "SELECT CASE WHEN n>0 THEN real_value ELSE 0.0e0 END FROM host_rows(3)");
    const uint64_t expected[] = {UINT64_C(0), UINT64_C(1), UINT64_C(0xbff8000000000000)};
    for (size_t i = 0; i < sizeof expected / sizeof expected[0]; ++i) {
        gs_value value = {0};
        assert(gs_step(statement) == GS_ROW && gs_column(statement, 0, &value) == GS_OK &&
               value.descriptor.tag == GS_TYPE_DOUBLE && !value.is_null);
        uint64_t bits;
        memcpy(&bits, &value.real, sizeof bits);
        assert(bits == expected[i]);
    }
    assert(gs_step(statement) == GS_DONE && gs_reset(statement) == GS_OK);
    struct ArrowSchema schema = {0};
    struct ArrowArray array = {0};
    assert(gs_step_batch(statement, 3, 4096, &schema, &array) == GS_ROW &&
           array.length == 3 && array.n_children == 1 && strcmp(schema.children[0]->format, "g") == 0);
    uint64_t bits[3];
    memcpy(bits, array.children[0]->buffers[1], sizeof bits);
    for (size_t i = 0; i < sizeof expected / sizeof expected[0]; ++i)
        assert(bits[i] == expected[i]);
    release_pair(&schema, &array);
    assert(gs_step_batch(statement, 3, 4096, &schema, &array) == GS_DONE);
    finish(&statement);
}

static void ordered_expression_batch(struct state *s)
{
    const char *const setup[] = {
        "CREATE TABLE batch_keys(g BIGINT,payload BLOB,n BIGINT)",
        "CREATE INDEX batch_prefix ON batch_keys(g,SUBSTRING(payload,1,2) DESC) INCLUDE(n)",
        "INSERT INTO batch_keys VALUES(1,X'00b099',10),(1,NULL,7),(1,X'ff0088',-3),(2,X'ffffaa',2)"
    };
    for (size_t i = 0; i < sizeof setup / sizeof setup[0]; ++i) {
        gs_statement statement = prepare(s, setup[i]);
        assert(gs_step(statement) == GS_DONE);
        finish(&statement);
    }
    gs_statement statement = prepare(s,
        "SELECT SUBSTRING(payload,1,2) AS prefix,n FROM batch_keys WHERE g=1 ORDER BY prefix DESC");
    struct ArrowSchema schema = {0}, done_schema = {0};
    struct ArrowArray array = {0}, done_array = {0};
    assert(gs_step_batch(statement, 3, 4096, &schema, &array) == GS_ROW);
    assert(gs_step_batch(statement, 3, 4096, &done_schema, &done_array) == GS_DONE);
    assert(done_schema.release == NULL && done_array.release == NULL);
    gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
    assert(gs_statement_counters(statement, &counters) == GS_OK);
    assert(counters.rows_scanned == 3 && counters.index_probes == 1 && counters.sort_runs == 0);
    finish(&statement);

    assert(array.length == 3 && array.n_children == 2 && schema.n_children == 2);
    assert(strcmp(schema.children[0]->format, "z") == 0 && strcmp(schema.children[0]->name, "prefix") == 0);
    const struct ArrowArray *blob = array.children[0];
    assert(blob->offset == 0 && blob->length == 3 && blob->null_count == 1 && blob->n_buffers == 3);
    assert((((const uint8_t *)blob->buffers[0])[0] & 7) == 6);
    int32_t offsets[4];
    const int32_t expected_offsets[] = {0, 0, 2, 4};
    const uint8_t expected_bytes[] = {0xff, 0, 0, 0xb0};
    memcpy(offsets, blob->buffers[1], sizeof offsets);
    for (size_t i = 0; i < sizeof offsets / sizeof offsets[0]; ++i)
        assert(offsets[i] == expected_offsets[i]);
    assert(memcmp(blob->buffers[2], expected_bytes, sizeof expected_bytes) == 0);
    const struct ArrowArray *integers = array.children[1];
    assert(arrow_integer(integers, 0) == 7 && arrow_integer(integers, 1) == -3 && arrow_integer(integers, 2) == 10);
    release_pair(&schema, &array);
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

struct arrow_pair {
    struct ArrowSchema schema;
    struct ArrowArray array;
};

static struct arrow_pair date_flags(struct state *s)
{
    gs_statement statement = prepare(s, "SELECT day_value,flag FROM ("
        "SELECT 1 AS seq,DATE '1970-01-01' AS day_value,TRUE AS flag UNION ALL "
        "SELECT 2,DATE '1969-12-31',CAST(NULL AS BOOLEAN) UNION ALL "
        "SELECT 3,DATE '1970-01-02',FALSE) AS sample ORDER BY seq");
    struct arrow_pair original = {0};
    assert(gs_step_batch(statement, 3, 4096, &original.schema, &original.array) == GS_ROW);
    finish(&statement);
    struct arrow_pair moved = original;
    original.schema.release = NULL;
    original.array.release = NULL;
    return moved;
}

static void *release_dated_batch(void *context)
{
    struct arrow_pair *batch = context;
    assert(batch->schema.n_children == 2 && batch->array.n_children == 2 && batch->array.length == 3);
    const struct ArrowArray *dates = batch->array.children[0], *flags = batch->array.children[1];
    assert(strcmp(batch->schema.children[0]->format, "tdD") == 0 && dates->null_count == 0);
    assert(strcmp(batch->schema.children[1]->format, "b") == 0 && flags->null_count == 1);
    const int32_t expected[3] = {0, -1, 1};
    int32_t days[3];
    memcpy(days, dates->buffers[1], sizeof days);
    for (size_t i = 0; i < sizeof days / sizeof days[0]; ++i) assert(days[i] == expected[i]);
    assert((((const uint8_t *)flags->buffers[0])[0] & 7) == 5);
    assert((((const uint8_t *)flags->buffers[1])[0] & 7) == 1);
    release_pair(&batch->schema, &batch->array);
    return NULL;
}

struct cancel_request { gs_cancel_token *token; uint64_t generation; };
static void *request_cancel(void *context)
{
    const struct cancel_request *request = context;
    gs_cancel_request(request->token, request->generation);
    return NULL;
}

static void *release_cancelled_provider_batch(void *context)
{
    struct arrow_pair *batch = context;
    assert(batch->array.length == 1 && batch->array.n_children == 2);
    assert(arrow_integer(batch->array.children[0], 0) == 10);
    assert_arrow_text(batch->array.children[1], 0, BYTES("one"));
    release_pair(&batch->schema, &batch->array);
    return NULL;
}

static void cancel_provider_with_retained_batch(struct state *s)
{
    struct cancel_request request = {0};
    assert(gs_cancel_token_create(&request.token) == GS_OK);
    request.generation = gs_cancel_generation(request.token);
    assert(request.generation != 0);
    gs_execution_options options = { HEADER(gs_execution_options) };
    assert(gs_execution_options_default(&options) == GS_OK);
    options.cancel_token = request.token;
    options.poll_interval = 1;
    static const uint8_t sql[] = "SELECT n,label FROM host_rows(3)";
    gs_statement statement = {0};
    uint64_t begins = s->begins, nexts = s->nexts, ends = s->ends;
    assert(gs_prepare_with_options(s->connection, sql, sizeof sql - 1, &options, &statement) == GS_OK);
    s->statement = statement;
    struct arrow_pair original = {0};
    assert(gs_step_batch(statement, 1, 4096, &original.schema, &original.array) == GS_ROW);
    assert(s->begins == begins + 1 && s->nexts == nexts + 1 && s->ends == ends);
    struct arrow_pair moved = original;
    original.schema.release = NULL;
    original.array.release = NULL;
    pthread_t thread;
    assert(pthread_create(&thread, NULL, request_cancel, &request) == 0);
    assert(pthread_join(thread, NULL) == 0);
    assert(gs_step_batch(statement, 2, 4096, &original.schema, &original.array) == GS_CANCELLED);
    assert(original.schema.release == NULL && original.array.release == NULL);
    gs_error_details info = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &info) == GS_OK && info.category == GS_CANCELLED && info.cleanup_status == GS_OK);
    assert(s->nexts == nexts + 1 && s->ends == ends + 1 && s->reason == GS_HOST_END_CANCEL);
    finish(&statement);
    assert(s->ends == ends + 1);
    assert(gs_cancel_token_destroy(&request.token) == GS_OK);
    assert(pthread_create(&thread, NULL, release_cancelled_provider_batch, &moved) == 0);
    assert(pthread_join(thread, NULL) == 0 && moved.schema.release == NULL && moved.array.release == NULL);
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
    batch_query_memory(&text);
    batch_work_limit(&text);
    encoded_result_lifetimes(&text);
    table_projection_wave(&text);
    discarded_projection_size(&text);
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
    lazy_expression_callbacks(&text);
    provider_rows(&provider);
    cancel_provider_with_retained_batch(&provider);
    byte_bounded_batches(&provider);
    selected_text_batches(&provider);
    limited_provider_wave(&provider);
    provider_binary64(&provider);
    ordered_expression_batch(&provider);
    gs_export_memory_statistics stats = { HEADER(gs_export_memory_statistics) };
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.live_schema_nodes == 0 && stats.live_array_nodes == 0);
    assert(gs_set_export_limit(UINT64_C(67108864)) == GS_OK);
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.cap_bytes == UINT64_C(67108864));
    assert(gs_set_export_limit(UINT64_C(33554432)) == GS_OK);

    provider.provider_fault = 1;
    uint64_t begins = provider.begins, nexts = provider.nexts, ends = provider.ends;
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
    struct ArrowSchema failed_schema = {0};
    struct ArrowArray failed_array = {0};
    assert(gs_step_batch(statement, 2, 4096, &failed_schema, &failed_array) == GS_IO);
    assert(failed_schema.release == NULL && failed_array.release == NULL);
    gs_error_details provider_error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &provider_error) == GS_OK);
    assert(provider_error.category == GS_IO && provider_error.host_code == GS_IO &&
           provider_error.subcode == 81 && provider_error.object_id == 901 &&
           provider_error.cleanup_status == GS_IO && provider_error.secondary_subcode == 82 &&
           provider_error.native_status == 0 && provider_error.secondary_native_status == 0);
    uint8_t message[sizeof("provider read failed") - 1];
    uint64_t required = 0;
    assert(gs_error_message_copy(statement, message, sizeof message, &required) == GS_OK);
    assert(required == sizeof message && memcmp(message, "provider read failed", sizeof message) == 0);
    assert(provider.begins == begins + 1 && provider.nexts == nexts + 2 &&
           provider.ends == ends + 1 && provider.reason == GS_HOST_END_ERROR);
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.live_schema_nodes == 4 &&
           stats.live_array_nodes == 4 && stats.retained_bytes == pair_bytes);
    assert(arrow_integer(array.children[0], 0) == 10 && arrow_integer(array.children[0], 1) == 20);
    assert(gs_reset(statement) == GS_OK && provider.ends == ends + 1);
    finish(&statement);
    assert(provider.ends == ends + 1);
    provider.provider_fault = 0;
    struct arrow_pair historical = date_flags(&provider);
    assert(gs_unregister_table_function(&table_function) == GS_OK && table_function.object_id == 0);
    assert(gs_unregister_table_function(&table_function) == GS_MISUSE);
    assert(gs_unregister_scalar(&blob_function) == GS_OK);
    retained = callback_function;
    assert(gs_unregister_scalar(&callback_function) == GS_OK);
    assert(gs_unregister_scalar(&retained) == GS_MISUSE);
    assert(gs_close(&connection) == GS_OK && connection.object_id == 0);
    assert(gs_close(&other) == GS_OK && other.object_id == 0);
    assert(gs_shutdown() == GS_BUSY);
    pthread_t thread;
    assert(pthread_create(&thread, NULL, release_dated_batch, &historical) == 0);
    assert(pthread_join(thread, NULL) == 0);
    assert(historical.schema.release == NULL && historical.array.release == NULL);
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.live_schema_nodes == 4 && stats.live_array_nodes == 4 &&
           stats.retained_bytes == pair_bytes);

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
    assert(pthread_create(&thread, NULL, release_foreign, &child) == 0);
    assert(pthread_join(thread, NULL) == 0);
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.live_schema_nodes == 1 && stats.live_array_nodes == 0);
    assert(gs_shutdown() == GS_BUSY);
    child.release_array = 0;
    assert(pthread_create(&thread, NULL, release_foreign, &child) == 0);
    assert(pthread_join(thread, NULL) == 0);
    assert(gs_export_memory_stats(&stats) == GS_OK && stats.live_schema_nodes == 0 && stats.live_array_nodes == 0);
    assert(gs_shutdown() == GS_OK);
    puts("public host/batch ABI: copied callbacks, typed tokens, provider SQL, DATE/BOOLEAN bits and foreign release");
    return 0;
}
