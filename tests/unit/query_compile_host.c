#include "../../platform/host.h"
#include <string.h>

static uint64_t callbacks;
static const gs_type integer_type = {GS_TYPE_BIGINT,0,0,0};
static const gs_type text_type = {GS_TYPE_TEXT,0,0,GS_COLLATION_BINARY};
static const gs_field integer_field = {{GS_TYPE_BIGINT,0,0,0},1,0,{(const uint8_t *)"x",1}};
static const gs_field text_fields[2] = {
    {{GS_TYPE_TEXT,0,0,GS_COLLATION_BINARY},1,0,{(const uint8_t *)"x",1}},
    {{GS_TYPE_TEXT,0,0,GS_COLLATION_BINARY},1,0,{(const uint8_t *)"text_only",9}}
};
static void scalar(void *user, uint64_t count, const gs_value *args, gs_result_builder *out)
{
    ++callbacks;
    if (count != 1) return;
    if (user == &callbacks) {
        gs_value value = {.descriptor = text_type, .bytes = {(const uint8_t *)"integer",7}};
        (void)gs_host_result_value(out,&value);
    } else {
        gs_value value = {.descriptor = integer_type, .integer = (int64_t)args[0].bytes.size};
        (void)gs_host_result_value(out,&value);
    }
}
static int32_t begin(void *user, uint64_t count, const gs_value *args, void **snapshot, gs_result_builder *error)
{
    (void)count; (void)args; (void)error; ++callbacks; *snapshot = user; return GS_OK;
}
static int32_t next(void *user, void *snapshot, uint64_t rows, uint64_t bytes,
                    gs_host_batch_builder *out, gs_result_builder *error)
{
    (void)user; (void)snapshot; (void)rows; (void)bytes; (void)out; (void)error;
    ++callbacks; return GS_DONE;
}
static int32_t end(void *user, void *snapshot, uint32_t reason, gs_result_builder *error)
{
    (void)user; (void)snapshot; (void)reason; (void)error; ++callbacks; return GS_OK;
}
uint64_t gs_query_fixture_callbacks(void) { return callbacks; }
void gs_query_fixture_definition(uint32_t which, gs_host_definition *out)
{
    memset(out,0,sizeof(*out));
    out->struct_size = sizeof(*out); out->abi_revision = GS_ABI_REVISION;
    out->metadata.struct_size = sizeof(out->metadata); out->metadata.abi_revision = GS_ABI_REVISION;
    out->metadata.kind = which < 2 ? GS_HOST_SCALAR : GS_HOST_PROVIDER;
    out->metadata.name = (gs_bytes){(const uint8_t *)(which < 2 ? "f" : "p"),1};
    out->metadata.argument_count = 1;
    out->metadata.arguments = (which & 1) ? &text_type : &integer_type;
    if (which < 2) {
        out->metadata.result_type = (which & 1) ? integer_type : text_type;
        out->metadata.volatility = 2;
        out->scalar = scalar; out->context = which == 0 ? &callbacks : NULL;
    } else {
        out->metadata.column_count = (which & 1) ? 2 : 1;
        out->metadata.columns = (which & 1) ? text_fields : &integer_field;
        out->begin = begin; out->next_batch = next; out->end = end;
    }
}
