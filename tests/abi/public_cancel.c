#include "goossql.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>

#define HEADER(type) .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION
struct cancellation { gs_cancel_token *token; uint64_t generation; atomic_int reached, requested; };
static void signal_execution(void *context, uint64_t count, const gs_value *arguments, gs_result_builder *builder)
{
    struct cancellation *c = context;
    assert(count == 0 && arguments == NULL);
    atomic_store_explicit(&c->reached, 1, memory_order_release);
    while (!atomic_load_explicit(&c->requested, memory_order_acquire)) { }
    gs_value result = { .descriptor = { .tag = GS_TYPE_BIGINT }, .integer = 0 };
    assert(gs_host_result_value(builder, &result) == GS_OK);
}
static void *request(void *context)
{
    struct cancellation *c = context;
    while (!atomic_load_explicit(&c->reached, memory_order_acquire)) { }
    gs_cancel_request(c->token, c->generation);
    atomic_store_explicit(&c->requested, 1, memory_order_release);
    return NULL;
}
int main(void)
{
    gs_runtime_options runtime = { HEADER(gs_runtime_options) };
    assert(gs_runtime_options_default(&runtime) == GS_OK && gs_init(&runtime) == GS_OK);
    gs_open_options open = { HEADER(gs_open_options) };
    assert(gs_open_options_default(&open) == GS_OK); open.flags = GS_OPEN_MEMORY;
    gs_connection connection = {0};
    assert(gs_open(NULL, 0, &open, &connection) == GS_OK);
    struct cancellation c = {0};
    assert(gs_cancel_token_create(&c.token) == GS_OK);
    c.generation = gs_cancel_generation(c.token); assert(c.generation != 0);
    static const uint8_t name[] = "signal_execution";
    gs_host_definition definition = { HEADER(gs_host_definition),
        .metadata = { HEADER(gs_host_metadata), .kind = GS_HOST_SCALAR,
            .volatility = GS_VOLATILE, .name = { name, sizeof name - 1 },
            .result_type = { .tag = GS_TYPE_BIGINT } }, .context = &c, .scalar = signal_execution };
    gs_function function = {0};
    assert(gs_register_scalar(connection, &definition, &function) == GS_OK);
    gs_execution_options options = { HEADER(gs_execution_options) };
    assert(gs_execution_options_default(&options) == GS_OK); options.cancel_token = c.token;
    static const uint8_t sql[] = "WITH RECURSIVE t(n) AS (SELECT signal_execution() UNION ALL SELECT n + 1 FROM t WHERE n < 10000) SELECT SUM(n) FROM t";
    gs_statement statement = {0};
    assert(gs_prepare_with_options(connection, sql, sizeof sql - 1, &options, &statement) == GS_OK);
    assert(gs_cancel_token_destroy(&c.token) == GS_BUSY && c.token != NULL);
    pthread_t thread;
    assert(pthread_create(&thread, NULL, request, &c) == 0);
    assert(gs_step(statement) == GS_CANCELLED);
    assert(pthread_join(thread, NULL) == 0);
    gs_error_details error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &error) == GS_OK && error.category == GS_CANCELLED);
    uint64_t required = 0;
    assert(gs_error_message_copy(statement, NULL, 0, &required) == GS_OK && required != 0);
    uint8_t message[128];
    assert(required <= sizeof message && gs_error_message_copy(statement, message, required, &required) == GS_OK);
    uint64_t next = 0;
    assert(gs_cancel_reset(c.token, &next) == GS_OK && next == c.generation + 1);
    gs_cancel_request(c.token, c.generation);
    assert(gs_reset(statement) == GS_OK && gs_finalize(&statement) == GS_OK);
    assert(gs_unregister_scalar(&function) == GS_OK);
    assert(gs_cancel_token_destroy(&c.token) == GS_OK && c.token == NULL);
    assert(gs_close(&connection) == GS_OK && gs_shutdown() == GS_OK);
    puts("public cancellation interrupted a running Goose execution from a native thread");
    return 0;
}
