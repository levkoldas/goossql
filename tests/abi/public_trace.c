#include "goossql.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>

#define HEADER(type) .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION
struct tracing { gs_connection connection; uint64_t events[9]; };
static void trace(void *context, const gs_trace_event *event)
{
    struct tracing *t = context;
    assert(event != NULL && event->struct_size == sizeof *event && event->abi_revision == GS_ABI_REVISION);
    assert(event->flags == 0 && event->reserved[0] == 0 && event->reserved[1] == 0 && event->reserved32 == 0);
    assert(event->event >= GS_TRACE_BEFORE_PREPARE && event->event <= GS_TRACE_AFTER_FINALIZE);
    assert(event->native_read_bytes == 0 && event->native_write_bytes == 0);
    assert(event->sync_operations == 0 && event->journal_bytes_written == 0);
    assert(event->logical_mutation_bytes == 0);
    ++t->events[event->event];
    gs_statement nested = {0};
    static const uint8_t sql[] = "SELECT 1";
    assert(gs_prepare(t->connection, sql, sizeof sql - 1, &nested) == GS_MISUSE && nested.object_id == 0);
    uint32_t state = 0;
    assert(gs_transaction_state(t->connection, &state) == GS_MISUSE);
    gs_trace_options unregister = { HEADER(gs_trace_options) };
    assert(gs_set_trace(&unregister) == GS_MISUSE);
}
int main(void)
{
    gs_runtime_options runtime = { HEADER(gs_runtime_options) };
    assert(gs_runtime_options_default(&runtime) == GS_OK && gs_init(&runtime) == GS_OK);
    gs_open_options options = { HEADER(gs_open_options) };
    assert(gs_open_options_default(&options) == GS_OK); options.flags = GS_OPEN_MEMORY;
    struct tracing t = {0};
    assert(gs_open(NULL, 0, &options, &t.connection) == GS_OK);
    gs_build_metadata metadata = { HEADER(gs_build_metadata) };
    assert(gs_build_info(&metadata) == GS_OK && metadata.format_revision == 1 && metadata.statistics_revision == 2 && metadata.registry_bytes == 22642);
    gs_trace_options registration = { HEADER(gs_trace_options), .callback = trace, .context = &t };
    assert(gs_set_trace(&registration) == GS_OK);
    static const uint8_t sql[] = "SELECT 42";
    gs_statement statement = {0};
    assert(gs_prepare(t.connection, sql, sizeof sql - 1, &statement) == GS_OK);
    assert(gs_step(statement) == GS_ROW && gs_step(statement) == GS_DONE);
    gs_statement_counters_info counters = { HEADER(gs_statement_counters_info),
        .native_read_bytes = UINT64_MAX, .native_write_bytes = UINT64_MAX,
        .sync_operations = UINT64_MAX, .journal_bytes_written = UINT64_MAX,
        .logical_mutation_bytes = UINT64_MAX };
    assert(gs_statement_counters(statement, &counters) == GS_OK);
    assert(counters.version == 1 && counters.rows_emitted == 1 && counters.work_units != 0);
    assert(counters.native_read_bytes == 0 && counters.native_write_bytes == 0);
    assert(counters.sync_operations == 0 && counters.journal_bytes_written == 0);
    assert(counters.logical_mutation_bytes == 0);
    counters.struct_size -= 5 * sizeof(uint64_t);
    assert(gs_statement_counters(statement, &counters) == GS_MISUSE);
    counters.struct_size = sizeof counters;
    assert(gs_statement_counters(statement, &counters) == GS_OK);
    assert(gs_reset(statement) == GS_OK);
    assert(gs_statement_counters(statement, &counters) == GS_OK && counters.epoch == 1);
    assert(counters.native_read_bytes == 0 && counters.native_write_bytes == 0);
    assert(counters.sync_operations == 0 && counters.journal_bytes_written == 0);
    assert(counters.logical_mutation_bytes == 0);
    assert(gs_finalize(&statement) == GS_OK && statement.object_id == 0);
    assert(t.events[GS_TRACE_BEFORE_PREPARE] == 1 && t.events[GS_TRACE_AFTER_PREPARE] == 1);
    assert(t.events[GS_TRACE_BEFORE_STEP] == 2 && t.events[GS_TRACE_AFTER_STEP] == 2);
    assert(t.events[GS_TRACE_BEFORE_RESET] == 1 && t.events[GS_TRACE_AFTER_RESET] == 1);
    assert(t.events[GS_TRACE_BEFORE_FINALIZE] == 1 && t.events[GS_TRACE_AFTER_FINALIZE] == 1);
    assert(gs_close(&t.connection) == GS_OK && gs_shutdown() == GS_BUSY);
    gs_trace_options unregister = { HEADER(gs_trace_options) };
    assert(gs_set_trace(&unregister) == GS_OK && gs_shutdown() == GS_OK);
    puts("public metadata-only tracing rejects reentry and reports real statement counters");
    return 0;
}
