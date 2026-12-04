#include "../include/goossql.h"
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* Private native invocation, not a public entry point. The Goose controller
 * owns registration, owner-thread checks and callback reentry state. */
int32_t goose_sql_public_trace(uint64_t callback, uint64_t context, uint32_t event,
    int32_t kind, uint64_t runtime, uint64_t object, int32_t status,
    uint64_t rows_scanned, uint64_t rows_emitted, uint64_t work_units,
    uint64_t peak_live, uint64_t peak_retained, uint64_t native_read_bytes,
    uint64_t native_write_bytes, uint64_t sync_operations, uint64_t journal_bytes_written,
    uint64_t logical_mutation_bytes)
{
    if (callback == 0) return GS_MISUSE;
    gs_trace_callback call;
    _Static_assert(sizeof call == sizeof callback, "trace callback width");
    memcpy(&call, &callback, sizeof call);
    const gs_trace_event packet = {
        .struct_size = sizeof packet, .abi_revision = GS_ABI_REVISION,
        .event = event, .kind = kind, .category = status,
        .runtime_id = runtime, .object_id = object,
        .rows_scanned = rows_scanned, .rows_emitted = rows_emitted,
        .work_units = work_units, .peak_live_bytes = peak_live,
        .peak_retained_bytes = peak_retained, .native_read_bytes = native_read_bytes,
        .native_write_bytes = native_write_bytes, .sync_operations = sync_operations,
        .journal_bytes_written = journal_bytes_written, .logical_mutation_bytes = logical_mutation_bytes
    };
    call((void *)(uintptr_t)context, &packet);
    return GS_OK;
}
