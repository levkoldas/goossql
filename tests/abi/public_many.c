#include "goossql.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define HEADER(type) .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION
static gs_statement prepare(gs_connection c, const char *sql)
{
    gs_statement s = {0};
    assert(gs_prepare(c, (const uint8_t *)sql, strlen(sql), &s) == GS_OK);
    return s;
}
static void command(gs_connection c, const char *sql)
{
    gs_statement s = prepare(c, sql); uint64_t affected = UINT64_MAX;
    assert(gs_execute(s, &affected) == GS_OK);
    assert(gs_finalize(&s) == GS_OK);
}
static int64_t count(gs_connection c)
{
    static const uint8_t sql[] = "SELECT COUNT(*) FROM items";
    gs_statement s = {0}; gs_value value;
    assert(gs_query(c, sql, sizeof sql - 1, NULL, &s) == GS_ROW);
    assert(gs_column(s, 0, &value) == GS_OK && value.descriptor.tag == GS_TYPE_BIGINT);
    int64_t result = value.integer;
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK); return result;
}
static gs_value integer(int64_t value)
{
    return (gs_value){ .descriptor = { .tag = GS_TYPE_BIGINT }, .integer = value };
}
static gs_value text(const char *value)
{
    return (gs_value){ .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY },
        .bytes = { (const uint8_t *)value, strlen(value) } };
}
static gs_execute_many_result result_record(void)
{
    return (gs_execute_many_result){ HEADER(gs_execute_many_result) };
}
static void mutation_trace(void *context, const gs_trace_event *event)
{
    if (event->event == GS_TRACE_AFTER_STEP)
        *(uint64_t *)context = event->logical_mutation_bytes;
}
static void logical_mutations(gs_connection c)
{
    command(c, "CREATE TABLE metric_rows(k BIGINT PRIMARY KEY, v TEXT)");
    uint64_t traced = UINT64_MAX;
    gs_trace_options trace = { HEADER(gs_trace_options), .callback = mutation_trace, .context = &traced };
    assert(gs_set_trace(&trace) == GS_OK);
    const char *sql[] = {
        "INSERT INTO metric_rows VALUES(1, 'abc'),(2, NULL)",
        "UPDATE metric_rows SET v='abcde' WHERE k=1",
        "UPDATE metric_rows SET v='abcde' WHERE k=1",
        "DELETE FROM metric_rows WHERE k=1",
        "DELETE FROM metric_rows WHERE k=2",
        "UPDATE metric_rows SET v='none' WHERE k=9"
    };
    /* Two fields: 21 canonical directory/bitmap bytes + 8 BIGINT bytes,
     * plus the TEXT payload (zero for NULL). A recursive identical action
     * coalesces, but each separately applied UPDATE still counts its image. */
    const uint64_t expected[] = { 61, 34, 34, 34, 29, 0 };
    for (unsigned i = 0; i < sizeof expected / sizeof expected[0]; ++i) {
        gs_statement s = prepare(c, sql[i]); uint64_t affected = UINT64_MAX;
        assert(gs_execute(s, &affected) == GS_OK);
        gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
        assert(gs_statement_counters(s, &counters) == GS_OK);
        assert(counters.logical_mutation_bytes == expected[i] && traced == expected[i]);
        assert(gs_finalize(&s) == GS_OK);
        if (i == 0)
            command(c, "CREATE TRIGGER metric_repeat AFTER UPDATE ON metric_rows FOR EACH ROW BEGIN UPDATE metric_rows SET v=NEW.v WHERE k=NEW.k; END");
    }
    trace = (gs_trace_options){ HEADER(gs_trace_options) };
    assert(gs_set_trace(&trace) == GS_OK);
}
int main(void)
{
    gs_runtime_options runtime = { HEADER(gs_runtime_options) };
    assert(gs_runtime_options_default(&runtime) == GS_OK && gs_init(&runtime) == GS_OK);
    gs_open_options options = { HEADER(gs_open_options) };
    assert(gs_open_options_default(&options) == GS_OK); options.flags = GS_OPEN_MEMORY;
    gs_connection c = {0}; assert(gs_open(NULL, 0, &options, &c) == GS_OK);
    command(c, "CREATE TABLE items (id BIGINT PRIMARY KEY, value TEXT NOT NULL)");
    gs_value values[3][2] = { {integer(1),text("one")}, {integer(1),text("duplicate")}, {integer(2),text("two")} };
    gs_parameter_set sets[3];
    for (unsigned i = 0; i < 3; ++i)
        sets[i] = (gs_parameter_set){ HEADER(gs_parameter_set), .count = 2, .values = values[i] };
    gs_statement s = prepare(c, "INSERT INTO items VALUES (?, ?)");
    gs_execute_many_result result = result_record();
    assert(gs_execute_many(s, sets, 3, GS_ATOMIC, &result) == GS_CONSTRAINT);
    assert(result.category == GS_CONSTRAINT && result.failed_index == 1 && result.completed == 1);
    assert(count(c) == 0);
    gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
    assert(gs_statement_counters(s, &counters) == GS_OK && counters.logical_mutation_bytes == 70);
    uint32_t state = UINT32_MAX;
    assert(gs_transaction_state(c, &state) == GS_OK && state == GS_STATE_AUTOCOMMIT);
    gs_error_details error = { HEADER(gs_error_details) };
    assert(gs_error_info(s, &error) == GS_OK && error.category == GS_CONSTRAINT && error.effect == GS_EFFECT_TRANSACTION_ROLLED_BACK);
    assert(gs_finalize(&s) == GS_OK);
    s = prepare(c, "INSERT INTO items VALUES (?, ?)"); result = result_record();
    assert(gs_execute_many(s, sets, 3, GS_EACH_AUTOCOMMIT, &result) == GS_CONSTRAINT);
    assert(result.failed_index == 1 && result.completed == 1 && count(c) == 1);
    assert(gs_statement_counters(s, &counters) == GS_OK && counters.logical_mutation_bytes == 70);
    assert(gs_finalize(&s) == GS_OK);
    command(c, "BEGIN"); command(c, "INSERT INTO items VALUES (99, 'prior transaction work')");
    values[0][0] = integer(2); values[1][0] = integer(2); values[2][0] = integer(3);
    s = prepare(c, "INSERT INTO items VALUES (?, ?)"); result = result_record();
    assert(gs_execute_many(s, sets, 3, GS_ATOMIC, &result) == GS_CONSTRAINT);
    assert(result.failed_index == 1 && count(c) == 2);
    assert(gs_transaction_state(c, &state) == GS_OK && state == GS_STATE_TRANSACTION);
    assert(gs_finalize(&s) == GS_OK); command(c, "COMMIT");
    values[0][0] = integer(3); values[1][0] = integer(4);
    s = prepare(c, "INSERT INTO items VALUES (?, ?)"); result = result_record();
    assert(gs_execute_many(s, sets, 2, GS_ATOMIC, &result) == GS_OK);
    assert(result.failed_index == UINT64_MAX && result.completed == 2 && result.affected_rows == 2 && count(c) == 4);
    assert(gs_statement_counters(s, &counters) == GS_OK && counters.logical_mutation_bytes == 70);
    assert(gs_reset(s) == GS_OK);
    assert(gs_statement_counters(s, &counters) == GS_OK && counters.logical_mutation_bytes == 0);
    assert(gs_finalize(&s) == GS_OK);
    s = prepare(c, "SELECT CAST(? AS BIGINT)"); result = result_record();
    assert(gs_execute_many(s, sets, 3, GS_ATOMIC, &result) == GS_MISUSE);
    uint64_t affected = 0; assert(gs_execute(s, &affected) == GS_MISUSE);
    assert(gs_finalize(&s) == GS_OK);
    s = prepare(c, "INSERT INTO items VALUES (?, ?) RETURNING id"); result = result_record();
    assert(gs_execute_many(s, sets, 2, GS_ATOMIC, &result) == GS_MISUSE && count(c) == 4);
    assert(gs_finalize(&s) == GS_OK);
    s = prepare(c, "INSERT INTO items VALUES (?, ?)"); result = result_record();
    assert(gs_execute_many(s, NULL, 0, GS_ATOMIC, &result) == GS_OK && result.completed == 0 && count(c) == 4);
    sets[0].abi_revision += 1;
    assert(gs_execute_many(s, sets, 1, GS_ATOMIC, &result) == GS_MISUSE);
    assert(gs_execute_many(s, sets, UINT64_MAX, GS_ATOMIC, &result) == GS_MISUSE);
    assert(gs_finalize(&s) == GS_OK);
    logical_mutations(c);
    assert(gs_close(&c) == GS_OK && gs_shutdown() == GS_OK);
    puts("public execute_many preserves atomic and per-input commit boundaries");
    return 0;
}
