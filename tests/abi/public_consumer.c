#include "goossql.h"
#include <assert.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define HEADER(type) { .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION }
#define SQL(text) (const uint8_t *)(text), (uint64_t)(sizeof(text) - 1)

static gs_statement prepare(gs_connection c, const char *sql)
{
    gs_statement s = {0};
    assert(gs_prepare(c, (const uint8_t *)sql, strlen(sql), &s) == GS_OK);
    assert(s.runtime_id != 0 && s.object_id != 0);
    return s;
}
static void command(gs_connection c, const char *sql)
{
    gs_statement s = prepare(c, sql);
    assert(gs_step(s) == GS_DONE);
    assert(gs_finalize(&s) == GS_OK && s.runtime_id == 0 && s.object_id == 0);
}
static void *wrong_thread(void *context)
{
    gs_statement *s = context;
    uint64_t count = UINT64_MAX;
    assert(gs_parameter_count(*s, &count) == GS_MISUSE && count == UINT64_MAX);
    assert(gs_shutdown() == GS_MISUSE);
    return NULL;
}
static void *cancel_thread(void *context)
{
    gs_cancel_token *token = context;
    gs_cancel_request(token, 1);
    return NULL;
}
static void typed_bindings(gs_connection c)
{
    const char *sql[] = {
        "SELECT CAST(:v AS BOOLEAN)", "SELECT CAST(:v AS BIGINT)",
        "SELECT CAST(:v AS DOUBLE)", "SELECT CAST(:v AS DECIMAL(8,2))",
        "SELECT CAST(:v AS TEXT)", "SELECT CAST(:v AS BLOB)",
        "SELECT CAST(:v AS DATE)", "SELECT CAST(:v AS TIMESTAMP)"
    };
    const uint8_t payload[] = {'a', 0, 'z'};
    for (uint16_t tag = GS_TYPE_BOOLEAN; tag <= GS_TYPE_TIMESTAMP; ++tag) {
        gs_statement s = prepare(c, sql[tag - 1]);
        gs_value value = { .descriptor = { .tag = tag } };
        if (tag == GS_TYPE_TEXT) value.descriptor.collation = GS_COLLATION_BINARY;
        if (tag == GS_TYPE_DECIMAL) { value.descriptor.precision = 8; value.descriptor.scale = 2; value.integer = -1234; }
        else if (tag == GS_TYPE_DOUBLE) value.real = 1.25;
        else if (tag == GS_TYPE_TEXT || tag == GS_TYPE_BLOB) value.bytes = (gs_bytes){payload, sizeof payload};
        else value.integer = tag == GS_TYPE_BOOLEAN ? 1 : 0;
        assert(gs_bind(s, 1, &value) == GS_OK);
        assert(gs_step(s) == GS_ROW);
        gs_value result;
        assert(gs_column(s, 0, &result) == GS_OK && result.descriptor.tag == tag && result.is_null == 0);
        if (tag == GS_TYPE_TEXT || tag == GS_TYPE_BLOB)
            assert(result.bytes.size == sizeof payload && memcmp(result.bytes.data, payload, sizeof payload) == 0);
        else if (tag == GS_TYPE_DOUBLE) assert(result.real == 1.25);
        else assert(result.integer == value.integer);
        assert(gs_reset(s) == GS_OK);
        value.is_null = 1; value.integer = 0; value.real = 0; value.bytes = (gs_bytes){0};
        assert(gs_bind(s, 1, &value) == GS_OK && gs_step(s) == GS_ROW);
        assert(gs_column(s, 0, &result) == GS_OK && result.is_null == 1 && result.descriptor.tag == tag);
        assert(gs_finalize(&s) == GS_OK);
    }
}
int main(void)
{
    uint32_t abi = 0, format = 0;
    assert(gs_version_info(&abi, &format) == GS_OK && abi == GS_ABI_REVISION && format == 1);
    gs_runtime_options runtime = HEADER(gs_runtime_options);
    assert(gs_runtime_options_default(&runtime) == GS_OK);
    gs_runtime_options bad_runtime = runtime; bad_runtime.reserved[1] = 1;
    assert(gs_init(&bad_runtime) == GS_MISUSE);
    assert(gs_init(&runtime) == GS_OK && gs_init(&runtime) == GS_MISUSE);
    gs_capability_info caps = HEADER(gs_capability_info);
    assert(gs_capabilities(&caps) == GS_OK && caps.qualified_durable == 0);
    gs_open_options options = HEADER(gs_open_options);
    assert(gs_open_options_default(&options) == GS_OK);
    options.flags = GS_OPEN_MEMORY;
    gs_connection first = {0}, second = {0};
    gs_open_options invalid = options; invalid.abi_revision += 1;
    assert(gs_open(NULL, 0, &invalid, &first) == GS_MISUSE && first.object_id == 0);
    invalid = options; invalid.execution.reserved[0] = 1;
    assert(gs_open(NULL, 0, &invalid, &first) == GS_MISUSE && first.object_id == 0);
    assert(gs_open(NULL, UINT64_MAX, &options, &first) == GS_MISUSE);
    assert(gs_open(NULL, 0, &options, &first) == GS_OK);
    assert(gs_open(NULL, 0, &options, &second) == GS_OK);
    assert(first.object_id != second.object_id);
    assert(gs_shutdown() == GS_BUSY);
    gs_statement s = prepare(first, "SELECT CAST(:value AS TEXT) AS result");
    uint64_t count = 0;
    assert(gs_parameter_count(s, &count) == GS_OK && count == 1);
    assert(gs_column_count(s, &count) == GS_OK && count == 1);
    uint64_t required = 0;
    assert(gs_parameter_name(s, 1, NULL, 0, &required) == GS_OK && required == 5);
    uint8_t name[5];
    assert(gs_parameter_name(s, 1, name, sizeof name, &required) == GS_OK && memcmp(name, "value", 5) == 0);
    assert(gs_parameter_name(s, 1, name, sizeof name - 1, &required) == GS_MISUSE);
    gs_type descriptor;
    assert(gs_parameter_type(s, 1, &descriptor) == GS_OK && descriptor.tag == GS_TYPE_TEXT);
    assert(gs_column_type(s, 0, &descriptor) == GS_OK && descriptor.tag == GS_TYPE_TEXT);
    uint8_t source[] = "owned";
    gs_value value = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY },
        .bytes = {source, sizeof source - 1} };
    assert(gs_bind(s, 1, &value) == GS_OK);
    memset(source, 'x', sizeof source - 1);
    pthread_t thread;
    assert(pthread_create(&thread, NULL, wrong_thread, &s) == 0 && pthread_join(thread, NULL) == 0);
    assert(gs_step(s) == GS_ROW);
    gs_value result;
    assert(gs_column(s, 0, &result) == GS_OK && result.bytes.size == 5 && memcmp(result.bytes.data, "owned", 5) == 0);
    uint8_t copy[5];
    assert(gs_column_copy(s, 0, copy, sizeof copy, &required) == GS_OK && required == 5);
    assert(gs_bind(s, 1, &value) == GS_BUSY);
    assert(gs_reset(s) == GS_OK && memcmp(copy, "owned", 5) == 0);
    assert(gs_clear_bindings(s) == GS_OK);
    assert(gs_step(s) == GS_MISUSE);
    assert(gs_finalize(&s) == GS_OK);
    s = prepare(first, "SELECT 1");
    gs_statement stale = s;
    assert(gs_close(&first) == GS_BUSY);
    assert(gs_finalize(&s) == GS_OK && s.object_id == 0);
    assert(gs_step(stale) == GS_MISUSE && gs_finalize(&stale) == GS_MISUSE);
    gs_statement wrong_kind = {first.runtime_id, first.object_id};
    assert(gs_step(wrong_kind) == GS_MISUSE);
    s = (gs_statement){0};
    assert(gs_prepare(first, NULL, 1, &s) == GS_MISUSE);
    assert(gs_prepare(first, (const uint8_t *)"x", UINT64_MAX, &s) == GS_MISUSE);
    typed_bindings(first);
    command(first, "CREATE TABLE items (id BIGINT PRIMARY KEY, text_value TEXT)");
    command(first, "INSERT INTO items VALUES (1, 'one'), (2, 'two')");
    s = prepare(first, "SELECT COUNT(*) FROM items");
    assert(gs_step(s) == GS_ROW && gs_column(s, 0, &result) == GS_OK && result.integer == 2);
    assert(gs_step(s) == GS_DONE && gs_step(s) == GS_MISUSE && gs_finalize(&s) == GS_OK);
    gs_cancel_token *token = NULL;
    assert(gs_cancel_token_create(&token) == GS_OK && gs_cancel_generation(token) == 1);
    assert(pthread_create(&thread, NULL, cancel_thread, token) == 0 && pthread_join(thread, NULL) == 0);
    uint64_t generation = 0;
    assert(gs_cancel_reset(token, &generation) == GS_OK && generation == 2);
    gs_cancel_request(token, 1);
    assert(gs_cancel_generation(token) == 2);
    assert(gs_cancel_token_destroy(&token) == GS_OK && token == NULL);
    gs_connection old = first;
    assert(gs_close(&first) == GS_OK && first.object_id == 0);
    assert(gs_close(&old) == GS_MISUSE);
    assert(gs_close(&second) == GS_OK && gs_shutdown() == GS_OK);
    assert(gs_init(&runtime) == GS_MISUSE);
    puts("independent stable C boundary consumer passed");
    return 0;
}
