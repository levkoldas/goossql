#include "goossql.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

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
static gs_statement prepare(gs_connection connection, const char *sql, const gs_execution_options *options)
{
    gs_statement statement = {0};
    const uint8_t *bytes = (const uint8_t *)sql;
    int32_t status = options ? gs_prepare_with_options(connection, bytes, strlen(sql), options, &statement)
                             : gs_prepare(connection, bytes, strlen(sql), &statement);
    if (status != GS_OK) fprintf(stderr, "prepare returned %d for %s\n", status, sql);
    assert(status == GS_OK);
    return statement;
}
static void command(gs_connection connection, const char *sql)
{
    gs_statement statement = prepare(connection, sql, NULL);
    assert(gs_step(statement) == GS_DONE && gs_finalize(&statement) == GS_OK);
}
static void row_count(gs_connection connection, int64_t wanted)
{
    gs_statement statement = prepare(connection, "SELECT COUNT(*) FROM saved_writes", NULL);
    gs_value value;
    assert(gs_step(statement) == GS_ROW && gs_column(statement, 0, &value) == GS_OK);
    assert(value.descriptor.tag == GS_TYPE_BIGINT && !value.is_null && value.integer == wanted);
    assert(gs_step(statement) == GS_DONE && gs_finalize(&statement) == GS_OK);
}
static void assert_effect(gs_statement statement, int32_t status, int32_t effect)
{
    gs_error_details error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &error) == GS_OK);
    if (error.category != status || error.effect != effect)
        fprintf(stderr, "after write: category=%d effect=%d, expected %d/%d\n", error.category, error.effect, status, effect);
    assert(error.category == status && error.effect == effect && error.cleanup_status == GS_OK);
    uint64_t affected = 0;
    assert(gs_affected_rows(statement, &affected) == GS_OK && affected == 2);
}
static void completed_writes(gs_connection connection, struct cancellation *c, gs_execution_options *options)
{
    command(connection, "CREATE TABLE saved_writes(id BIGINT PRIMARY KEY)");
    options->poll_interval = 1;
    for (unsigned explicit_tx = 0; explicit_tx <= 1; ++explicit_tx) {
        if (explicit_tx) command(connection, "BEGIN");
        const char *sql = explicit_tx ? "INSERT INTO saved_writes VALUES(3),(4) RETURNING id" :
                                       "INSERT INTO saved_writes VALUES(1),(2) RETURNING id";
        gs_statement statement = prepare(connection, sql, options);
        gs_value first;
        assert(gs_step(statement) == GS_ROW && gs_column(statement, 0, &first) == GS_OK);
        assert(first.descriptor.tag == GS_TYPE_BIGINT && !first.is_null && first.integer == (explicit_tx ? 3 : 1));
        assert(gs_cancel_reset(c->token, &c->generation) == GS_BUSY);
        pthread_t thread;
        assert(pthread_create(&thread, NULL, request, c) == 0);
        assert(pthread_join(thread, NULL) == 0);
        assert(gs_step(statement) == GS_CANCELLED);
        assert_effect(statement, GS_CANCELLED, explicit_tx ? GS_EFFECT_TRANSACTION_OPEN : GS_EFFECT_COMMITTED);
        assert(gs_finalize(&statement) == GS_OK);
        assert(gs_cancel_reset(c->token, &c->generation) == GS_OK);
        row_count(connection, explicit_tx ? 4 : 2);
        if (explicit_tx) command(connection, "ROLLBACK");
        row_count(connection, 2);
    }

    gs_statement statement = prepare(connection, "INSERT INTO saved_writes VALUES(5),(6) RETURNING id", NULL);
    struct ArrowSchema schema = {0};
    struct ArrowArray array = {0};
    assert(gs_step_batch(statement, 1, 4096, &schema, &array) == GS_ROW && array.length == 1);
    assert(schema.n_children == 1 && strcmp(schema.children[0]->format, "l") == 0);
    const uint64_t needed = sizeof(int64_t) + ((schema.children[0]->flags & ARROW_FLAG_NULLABLE) != 0);
    schema.release(&schema);
    array.release(&array);
    assert(gs_step_batch(statement, 2, 1, &schema, &array) == GS_LIMIT && !schema.release && !array.release);
    assert_effect(statement, GS_LIMIT, GS_EFFECT_COMMITTED);
    gs_error_details error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &error) == GS_OK &&
           error.required_bytes == needed && error.available_bytes == 1);
    assert(gs_finalize(&statement) == GS_OK);
    row_count(connection, 4);
}
static void interrupted_dirty_write(gs_connection connection, struct cancellation *c,
                                    const gs_execution_options *options)
{
    command(connection, "CREATE TABLE dirty_cancel(id BIGINT PRIMARY KEY)");
    command(connection, "INSERT INTO dirty_cancel VALUES(1)");
    command(connection, "BEGIN");
    command(connection, "INSERT INTO dirty_cancel VALUES(4)");
    atomic_store_explicit(&c->reached, 0, memory_order_relaxed);
    atomic_store_explicit(&c->requested, 0, memory_order_relaxed);
    gs_execution_options rapid = *options;
    rapid.poll_interval = 1;
    /* The callback runs while evaluating the second pending RETURNING row.
       The first write has reached the pager, but no row has been exposed. */
    gs_statement statement = prepare(connection, "INSERT INTO dirty_cancel VALUES(2),(3) "
        "RETURNING CASE WHEN id=3 THEN signal_execution() ELSE id END", &rapid);
    pthread_t thread;
    assert(pthread_create(&thread, NULL, request, c) == 0);
    assert(gs_step(statement) == GS_CANCELLED);
    assert(pthread_join(thread, NULL) == 0);
    gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
    assert(gs_statement_counters(statement, &counters) == GS_OK &&
           counters.logical_mutation_bytes > 0 && counters.rows_emitted == 0);
    gs_error_details error = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &error) == GS_OK && error.category == GS_CANCELLED &&
           error.effect == GS_EFFECT_STATEMENT_ROLLED_BACK && error.rollback_status == GS_OK &&
           error.restore_status == GS_CANCELLED);
    assert(gs_finalize(&statement) == GS_OK);
    uint32_t state;
    assert(gs_transaction_state(connection, &state) == GS_OK && state == GS_STATE_CLEANUP_PENDING);
    assert(gs_cancel_reset(c->token, &c->generation) == GS_OK);
    gs_execution_options maintenance = *options;
    maintenance.cancel_token = NULL;
    assert(gs_retry_cleanup(connection, &maintenance) == GS_OK);
    assert(gs_transaction_state(connection, &state) == GS_OK && state == GS_STATE_TRANSACTION);
    command(connection, "COMMIT");
    statement = prepare(connection, "SELECT id FROM dirty_cancel ORDER BY id", NULL);
    for (int64_t expected = 1; expected <= 4; expected += 3) {
        gs_value value;
        assert(gs_step(statement) == GS_ROW && gs_column(statement, 0, &value) == GS_OK &&
               value.descriptor.tag == GS_TYPE_BIGINT && !value.is_null && value.integer == expected);
    }
    assert(gs_step(statement) == GS_DONE && gs_finalize(&statement) == GS_OK);
}

static void admission_rows(gs_connection c, unsigned added, const uint8_t *payload, size_t size)
{
    const char *queries[] = {
        "SELECT id,k,body FROM admission ORDER BY id",
        "SELECT id,k,body FROM admission WHERE k>=0 ORDER BY k"
    };
    for (size_t arm = 0; arm < sizeof queries / sizeof *queries; ++arm) {
        gs_statement q = prepare(c, queries[arm], NULL);
        for (unsigned i = 0; i < added + 2; ++i) {
            const int64_t key = i < 2 ? i + 1 : i + 18;
            const uint8_t *expected = i < 2 ? (const uint8_t *)(i == 0 ? "stable" : "earlier") : payload;
            const size_t length = i == 0 ? 6 : i == 1 ? 7 : size;
            assert(gs_step(q) == GS_ROW);
            gs_value value;
            for (uint32_t column = 0; column < 2; ++column) {
                assert(gs_column(q, column, &value) == GS_OK && value.descriptor.tag == GS_TYPE_BIGINT &&
                       !value.is_null && value.integer == key);
            }
            assert(gs_column(q, 2, &value) == GS_OK && value.descriptor.tag == GS_TYPE_TEXT &&
                   !value.is_null && value.bytes.size == length && memcmp(value.bytes.data, expected, length) == 0);
        }
        assert(gs_step(q) == GS_DONE && gs_finalize(&q) == GS_OK);
    }
}

static void dirty_budget_sweep(gs_connection c)
{
    command(c, "CREATE TABLE admission(id BIGINT PRIMARY KEY,k BIGINT NOT NULL,body TEXT NOT NULL)");
    command(c, "CREATE INDEX admission_idx ON admission(k) INCLUDE(body) WHERE k>=0");
    command(c, "INSERT INTO admission VALUES(1,1,'stable')");
    command(c, "BEGIN");
    command(c, "INSERT INTO admission VALUES(2,2,'earlier')");
    command(c, "SAVEPOINT constrained");
    gs_statement mutation = prepare(c, "INSERT INTO admission VALUES"
        "(20,20,:body),(21,21,:body),(22,22,:body),(23,23,:body),(24,24,:body),(25,25,:body),"
        "(26,26,:body),(27,27,:body),(28,28,:body),(29,29,:body),(30,30,:body),(31,31,:body)", NULL);
    uint8_t payload[1400]; memset(payload, 'x', sizeof payload); payload[70] = 0;
    gs_value argument = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY },
                          .bytes = {payload, sizeof payload} };
    assert(gs_bind_name(mutation, (const uint8_t *)"body", 4, &argument) == GS_OK);
    enum { dirty = 1 }; /* gs_memory_stats domain order */
    gs_memory_statistics initial = { HEADER(gs_memory_statistics) };
    gs_limits original = { HEADER(gs_limits) };
    assert(gs_get_limits(c, &original) == GS_OK && gs_memory_stats(c, &initial) == GS_OK);
    const uint64_t base = initial.retained_bytes[dirty] + initial.pending_bytes[dirty] + initial.grants[dirty];
    unsigned refused = 0, progressed = 0;
    uint64_t prior_bytes = 0;
    int32_t outcome = GS_LIMIT;
    for (uint64_t extra = 0; extra <= 262144; extra += 4096) {
        gs_limits constrained = original;
        constrained.dirty_bytes = base + extra;
        assert(gs_set_limits(c, &constrained) == GS_OK);
        outcome = gs_step(mutation);
        if (outcome == GS_DONE) break;
        gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
        gs_error_details error = { HEADER(gs_error_details) };
        assert(gs_statement_counters(mutation, &counters) == GS_OK && gs_error_info(mutation, &error) == GS_OK);
        if (outcome != GS_LIMIT || error.subcode != GS_SUBCODE_LIMIT_TRANSACTION_MEMORY)
            fprintf(stderr, "dirty headroom=%llu category=%d subcode=%u effect=%d\n",
                    (unsigned long long)extra, outcome, error.subcode, error.effect);
        assert(outcome == GS_LIMIT && error.category == GS_LIMIT &&
               error.subcode == GS_SUBCODE_LIMIT_TRANSACTION_MEMORY && error.effect == GS_EFFECT_STATEMENT_ROLLED_BACK);
        assert(error.required_bytes > error.available_bytes);
        assert(error.rollback_status == GS_OK && error.cleanup_status == GS_OK && counters.rows_emitted == 0);
        if (counters.logical_mutation_bytes > prior_bytes) {
            ++progressed;
            prior_bytes = counters.logical_mutation_bytes;
        }
        ++refused;
        assert(gs_reset(mutation) == GS_OK);
        uint32_t state = GS_STATE_AUTOCOMMIT;
        assert(gs_transaction_state(c, &state) == GS_OK && state == GS_STATE_TRANSACTION);
        gs_memory_statistics after = { HEADER(gs_memory_statistics) };
        assert(gs_memory_stats(c, &after) == GS_OK &&
               after.live_bytes[dirty] <= after.retained_bytes[dirty] &&
               after.pending_bytes[dirty] == initial.pending_bytes[dirty] && after.grants[dirty] == initial.grants[dirty] &&
               after.retained_bytes[dirty] + after.pending_bytes[dirty] + after.grants[dirty] <= constrained.dirty_bytes);
        admission_rows(c, 0, payload, sizeof payload);
    }
    assert(outcome == GS_DONE && refused >= 3 && progressed >= 2);
    assert(gs_finalize(&mutation) == GS_OK);
    admission_rows(c, 12, payload, sizeof payload);
    command(c, "ROLLBACK TO constrained");
    command(c, "RELEASE constrained");
    command(c, "COMMIT");
    assert(gs_set_limits(c, &original) == GS_OK);
    admission_rows(c, 0, payload, sizeof payload);
    printf("dirty-budget sweep: %u rollback boundaries, %u deeper partial writes\n", refused, progressed);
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
    gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
    assert(gs_statement_counters(statement, &counters) == GS_OK && counters.work_units > 0 && counters.rows_emitted == 0);
    uint64_t required = 0;
    assert(gs_error_message_copy(statement, NULL, 0, &required) == GS_OK && required != 0);
    uint8_t message[128];
    assert(required <= sizeof message && gs_error_message_copy(statement, message, required, &required) == GS_OK);
    uint64_t next = 0;
    assert(gs_cancel_reset(c.token, &next) == GS_OK && next == c.generation + 1);
    gs_cancel_request(c.token, c.generation);
    assert(gs_reset(statement) == GS_OK && gs_finalize(&statement) == GS_OK);
    c.generation = next;
    interrupted_dirty_write(connection, &c, &options);
    assert(gs_unregister_scalar(&function) == GS_OK);
    completed_writes(connection, &c, &options);
    dirty_budget_sweep(connection);
    assert(gs_cancel_token_destroy(&c.token) == GS_OK && c.token == NULL);
    assert(gs_close(&connection) == GS_OK && gs_shutdown() == GS_OK);
    puts("public cancellation interrupted a dirty write, preserved its explicit transaction, and did not undo completed RETURNING writes");
    return 0;
}
