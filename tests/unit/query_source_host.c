#include "../../platform/host.h"
#include <assert.h>
#include <string.h>

#define HEADER(T) .struct_size = sizeof(T), .abi_revision = GS_ABI_REVISION
#define BYTES(s) ((gs_bytes){(const uint8_t *)(s),sizeof(s)-1})
static const gs_type text_type = {GS_TYPE_TEXT,0,0,GS_COLLATION_BINARY};
static const gs_field fields[] = {
    {{GS_TYPE_BIGINT,0,0,0},1,0,{(const uint8_t *)"n",1}},
    {{GS_TYPE_TEXT,0,0,GS_COLLATION_BINARY},1,0,{(const uint8_t *)"s",1}},
    {{GS_TYPE_BLOB,0,0,0},1,0,{(const uint8_t *)"b",1}}
};
struct snapshot { unsigned active, emitted; uint64_t sequence; };
static struct snapshot snapshots[8];
static uint64_t begins, nexts, ends, last_reason, calls;
static uint32_t mode;
static int32_t error(gs_result_builder *out, int cleanup)
{
    uint8_t message[] = "source callback error";
    uint8_t secondary[] = "source cleanup error";
    gs_host_error diagnostic = {HEADER(gs_host_error),.code = GS_IO,
        .subcode = cleanup ? 92 : 91,.object_id = cleanup ? 902 : 901,
        .message = cleanup ? (gs_bytes){secondary,sizeof(secondary)-1} : (gs_bytes){message,sizeof(message)-1}};
    assert(gs_host_result_error(out,&diagnostic) == GS_IO);
    memset(message,'x',sizeof(message)); memset(secondary,'x',sizeof(secondary));
    return GS_IO;
}
static int32_t begin(void *user, uint64_t count, const gs_value *args,
                     void **snapshot, gs_result_builder *out)
{
    (void)user; (void)args; ++begins; assert(count == 0);
    assert(gs_host_api_guard() == GS_MISUSE);
    if (mode == 1) return error(out,0);
    for (unsigned i = 0; i < 8; ++i) {
        if (!snapshots[i].active) {
            snapshots[i] = (struct snapshot){.active = 1, .sequence = begins};
            *snapshot = &snapshots[i]; return GS_OK;
        }
    }
    return GS_LIMIT;
}
static int32_t wide(struct snapshot *snapshot, uint64_t max_rows, uint64_t budget,
                    gs_host_batch_builder *out, gs_result_builder *diagnostic)
{
    const unsigned offset = snapshot->emitted++;
    if (offset >= (mode == 8 ? 2u : 1u)) return mode == 7 ? error(diagnostic,0) : GS_DONE;
    enum { rows = 4, width = 1300 };
    int64_t numbers[rows];
    uint8_t text[rows * width];
    uint64_t text_offsets[rows + 1], empty_offsets[rows + 1] = {0};
    assert(max_rows >= rows && budget > sizeof text);
    for (uint64_t i = 0; i < rows; ++i) {
        numbers[i] = (int64_t)(snapshot->sequence * 10 + rows * offset + i);
        memset(text + i * width, (int)('a' + i), width);
        text_offsets[i] = i * width;
    }
    text_offsets[rows] = sizeof text;
    gs_column_view columns[3] = {
        {.descriptor = fields[0].descriptor, .integers = {numbers, rows}},
        {.descriptor = fields[1].descriptor, .bytes = {text, sizeof text}, .offsets = {text_offsets, rows + 1}},
        {.descriptor = fields[2].descriptor, .offsets = {empty_offsets, rows + 1}}
    };
    gs_batch_view batch = {HEADER(gs_batch_view), .rows = rows, .column_count = 3, .columns = columns};
    int32_t status = gs_host_batch_publish(out,&batch);
    return status == GS_OK ? GS_ROW : status;
}
static int32_t dense(struct snapshot *snapshot, uint64_t max_rows, gs_host_batch_builder *out)
{
    enum { total = 2053, capacity = 2048 };
    assert(max_rows <= capacity);
    if (snapshot->emitted >= total) return GS_DONE;
    uint64_t remaining = total - snapshot->emitted;
    uint64_t rows = remaining < max_rows ? remaining : max_rows;
    int64_t numbers[capacity];
    uint8_t validity[capacity / 8] = {0};
    uint64_t offsets[capacity + 1] = {0};
    for (uint64_t i = 0; i < rows; ++i) {
        numbers[i] = (int64_t)(snapshot->emitted + i);
        if (numbers[i] % 5) validity[i / 8] |= (uint8_t)(1u << (i % 8));
    }
    snapshot->emitted += (unsigned)rows;
    gs_column_view columns[3] = {
        {.descriptor = fields[0].descriptor, .integers = {numbers, rows}, .validity = {validity, (rows + 7) / 8}},
        {.descriptor = fields[1].descriptor, .offsets = {offsets, rows + 1}},
        {.descriptor = fields[2].descriptor, .offsets = {offsets, rows + 1}}
    };
    gs_batch_view batch = {HEADER(gs_batch_view), .rows = rows, .column_count = 3, .columns = columns};
    int32_t status = gs_host_batch_publish(out,&batch);
    return status == GS_OK ? GS_ROW : status;
}
static int32_t next(void *user, void *opaque, uint64_t max_rows, uint64_t bytes,
                    gs_host_batch_builder *out, gs_result_builder *diagnostic)
{
    (void)user; ++nexts; struct snapshot *snapshot = opaque;
    assert(snapshot && snapshot->active && max_rows >= 3);
    if (mode >= 6 && mode <= 8) return wide(snapshot,max_rows,bytes,out,diagnostic);
    if (mode == 9) return dense(snapshot,max_rows,out);
    if (mode == 2) return error(diagnostic,0);
    if (snapshot->emitted++) return GS_DONE;
    int64_t integers[] = {1,0,3};
    uint8_t validity = 5, text[] = "abcxyz", blob[] = {255,0,7};
    uint64_t text_offsets[] = {0,3,3,6}, blob_offsets[] = {0,2,2,3};
    if (mode == 5) text[0] = 255;
    gs_column_view columns[3] = {
        {.descriptor = fields[0].descriptor,.integers = {integers,3},.validity = {&validity,1}},
        {.descriptor = fields[1].descriptor,.bytes = {text,6},.offsets = {text_offsets,4},.validity = {&validity,1}},
        {.descriptor = fields[2].descriptor,.bytes = {blob,3},.offsets = {blob_offsets,4}}
    };
    gs_batch_view batch = {HEADER(gs_batch_view),.rows = 3,.column_count = 3,.columns = columns};
    int32_t status = gs_host_batch_publish(out,&batch);
    memset(integers,0,sizeof(integers)); memset(text,'x',sizeof(text)); memset(blob,0,sizeof(blob));
    memset(text_offsets,0,sizeof(text_offsets)); memset(blob_offsets,0,sizeof(blob_offsets)); validity = 0;
    return status == GS_OK ? GS_ROW : status;
}
static int32_t end(void *user, void *opaque, uint32_t reason, gs_result_builder *out)
{
    (void)user; ++ends; last_reason = reason; struct snapshot *snapshot = opaque;
    assert(snapshot && snapshot->active); snapshot->active = 0;
    return mode == 2 || mode == 3 ? error(out,1) : GS_OK;
}
static void scalar(void *user, uint64_t count, const gs_value *arguments, gs_result_builder *out)
{
    (void)user; ++calls; assert(count == 1 && !arguments[0].is_null);
    if (mode == 4) { (void)error(out,0); return; }
    uint8_t bytes[512]; assert(arguments[0].bytes.size <= sizeof(bytes)-5);
    memcpy(bytes,"echo:",5);
    if (arguments[0].bytes.size)
        memcpy(bytes+5,arguments[0].bytes.data,(size_t)arguments[0].bytes.size);
    gs_value value = {.descriptor = text_type,.bytes = {bytes,5+arguments[0].bytes.size}};
    assert(gs_host_result_value(out,&value) == GS_OK); memset(bytes,'x',sizeof(bytes));
}
void gs_query_source_definition(uint32_t provider, gs_host_definition *out)
{
    *out = (gs_host_definition){HEADER(gs_host_definition),.metadata = {HEADER(gs_host_metadata)}};
    if (provider) {
        out->metadata.kind = GS_HOST_PROVIDER; out->metadata.name = BYTES("p");
        out->metadata.column_count = 3; out->metadata.columns = fields;
        out->begin = begin; out->next_batch = next; out->end = end;
    } else {
        out->metadata.kind = GS_HOST_SCALAR; out->metadata.name = BYTES("echo");
        out->metadata.argument_count = 1; out->metadata.arguments = &text_type;
        out->metadata.result_type = text_type; out->scalar = scalar;
    }
}
void gs_query_source_mode(uint32_t value)
{
    for (unsigned i = 0; i < 8; ++i) assert(!snapshots[i].active);
    mode = value; begins = nexts = ends = last_reason = calls = 0;
}
uint64_t gs_query_source_count(uint32_t field)
{
    switch (field) {
    case 0: return begins; case 1: return nexts; case 2: return ends;
    case 3: return last_reason; case 4: return calls; default: assert(0); return 0;
    }
}
