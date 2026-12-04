#include "../../platform/host.h"
#include <math.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define HEADER(T) .struct_size = sizeof(T), .abi_revision = GS_ABI_REVISION
#define REQUIRE(e) do { if (!(e)) { fprintf(stderr,"host Goose callback line %d: %s\n",__LINE__,#e); abort(); } } while (0)
#define BYTES(s) ((gs_bytes){(const uint8_t *)(s),sizeof(s)-1})
_Static_assert(sizeof(gs_host_config) == 40, "config ABI");
_Static_assert(sizeof(gs_host_metadata) == 104, "metadata ABI");
_Static_assert(offsetof(gs_host_metadata, null_policy) == 20, "null policy ABI");
_Static_assert(sizeof(gs_host_definition) == 160, "definition ABI");
_Static_assert(sizeof(gs_host_policy) == 40, "policy ABI");
_Static_assert(sizeof(gs_host_storage) == 24, "storage ABI");
_Static_assert(sizeof(gs_host_error) == 48, "error ABI");
_Static_assert(sizeof(gs_host_result) == 144, "result ABI");
_Static_assert(sizeof(gs_host_batch_result) == 48, "batch result ABI");
_Static_assert(sizeof(gs_host_stats) == 88, "stats ABI");

struct fixture_state { uint64_t calls, begins, nexts, ends, reason, mode, rows, position; };
static struct fixture_state scalar_state, provider_state;
static uint64_t cancel_token, cancel_generation;
static gs_type argument_type;
static gs_field fields[8];
static uint8_t definition_name[16], field_names[8][8];
static const gs_type types[8] = {
    {GS_TYPE_BOOLEAN,0,0,0}, {GS_TYPE_BIGINT,0,0,0}, {GS_TYPE_DOUBLE,0,0,0},
    {GS_TYPE_DECIMAL,18,2,0}, {GS_TYPE_TEXT,0,0,GS_COLLATION_BINARY},
    {GS_TYPE_BLOB,0,0,0}, {GS_TYPE_DATE,0,0,0}, {GS_TYPE_TIMESTAMP,0,0,0}
};
extern int32_t goose_sql_host_fixture_ordinary(void);
int32_t gs_host_fixture_guarded_export(void)
{
    int32_t status = gs_host_api_guard();
    if (status != GS_OK) return status;
    return goose_sql_host_fixture_ordinary();
}
static void reentry(void)
{
    REQUIRE(gs_host_api_guard() == GS_MISUSE);
    REQUIRE(gs_host_fixture_guarded_export() == GS_MISUSE);
}
static int32_t callback_error(gs_result_builder *builder, int end)
{
    uint8_t message[] = "callback error";
    uint8_t end_message[] = "end error";
    gs_host_error error = { HEADER(gs_host_error), .code = GS_IO, .subcode = end ? 43 : 42,
        .object_id = end ? 100 : 99, .message = end ? (gs_bytes){end_message,9} : (gs_bytes){message,14} };
    int32_t status = gs_host_result_error(builder,&error);
    REQUIRE(status == GS_IO || status == GS_LIMIT);
    memset(message,'x',sizeof(message)); memset(end_message,'x',sizeof(end_message));
    return GS_IO;
}
static void scalar(void *user, uint64_t count, const gs_value *args, gs_result_builder *builder)
{
    struct fixture_state *s = user; ++s->calls; reentry();
    REQUIRE(count == 1 && args != NULL && args[0].descriptor.tag == GS_TYPE_TEXT);
    if (s->mode == 1) { REQUIRE(gs_host_result_null(builder,&types[4]) == GS_OK); return; }
    if (s->mode == 2) { (void)callback_error(builder,0); return; }
    if (s->mode == 3) return;
    uint8_t text[] = "temporary";
    gs_value value = {.descriptor = types[4], .bytes = {text,9}};
    if (s->mode == 5) { text[0] = 0xff; value.bytes.size = 1; }
    if (s->mode == 6) value = (gs_value){.descriptor = types[2],.real = INFINITY};
    if (s->mode == 8) value.bytes.size = 0;
    if (s->mode == 9) value.descriptor = types[5];
    int32_t status = gs_host_result_value(builder,&value);
    REQUIRE(status == GS_OK || status == GS_LIMIT || status == GS_TYPE);
    if (s->mode == 4) REQUIRE(gs_host_result_value(builder,&value) == GS_MISUSE);
    memset(text,'x',sizeof(text));
}
static int32_t begin(void *user, uint64_t count, const gs_value *args, void **snapshot, gs_result_builder *error)
{
    struct fixture_state *s = user; ++s->begins; s->position = 0; reentry();
    REQUIRE(count == 0 && args == NULL); *snapshot = NULL;
    if (s->mode == 1) return callback_error(error,0);
    if (s->mode == 7) { (void)callback_error(error,0); return GS_OK; }
    return GS_OK;
}
static int32_t next(void *user, void *snapshot, uint64_t max_rows, uint64_t budget,
                    gs_host_batch_builder *builder, gs_result_builder *error)
{
    struct fixture_state *s = user; ++s->nexts; reentry(); REQUIRE(snapshot == NULL);
    if (s->mode == 9 || s->position++) return GS_DONE;
    if (s->mode == 2) return callback_error(error,0);
    if (s->mode == 8) return GS_ROW;
    const uint64_t rows = s->rows;
    REQUIRE(rows > 0 && rows <= 2048 && max_rows > 0);
    int64_t integers[5][2048]; double reals[2048];
    uint8_t text[6144], blob[6144], validity[256];
    uint64_t offsets[2049];
    memset(validity,0,sizeof(validity));
    offsets[0] = 0;
    for (uint64_t i = 0; i < rows; ++i) {
        integers[0][i] = (int64_t)(i & 1); integers[1][i] = INT64_MIN + (int64_t)i;
        integers[2][i] = -12345; integers[3][i] = 719162; integers[4][i] = -1;
        reals[i] = 1.5; if (i != 2) validity[i / 8] |= (uint8_t)(1u << (i % 8));
        offsets[i+1] = offsets[i] + (i == 1 || i == 2 ? 0 : 3);
        if (offsets[i+1] != offsets[i]) {
            memcpy(text + offsets[i],"abc",3); blob[offsets[i]] = 0xff;
            blob[offsets[i]+1] = 0; blob[offsets[i]+2] = 7;
        }
    }
    if (s->mode == 4) offsets[rows]++;
    if (s->mode == 5) text[0] = 0xff;
    if (s->mode == 6) reals[0] = INFINITY;
    gs_column_view columns[8] = {0};
    unsigned integer_column = 0;
    for (unsigned c = 0; c < 8; ++c) {
        columns[c].descriptor = types[c]; columns[c].validity = (gs_bytes){validity,(rows+7)/8};
        if (c == 2) columns[c].reals = (gs_f64_view){reals,rows};
        else if (c == 4 || c == 5) {
            columns[c].bytes = (gs_bytes){c == 4 ? text : blob,offsets[rows]};
            columns[c].offsets = (gs_u64_view){offsets,rows+1};
        } else columns[c].integers = (gs_i64_view){integers[integer_column++],rows};
    }
    if (s->mode == 4) columns[4].bytes.size--;
    gs_batch_view batch = {HEADER(gs_batch_view), .rows = rows,.column_count = 8,.columns = columns};
    int32_t status = gs_host_batch_publish(builder,&batch);
    REQUIRE(status == GS_OK || status == GS_LIMIT || status == GS_TYPE);
    if (s->mode == 10 && status == GS_OK)
        gs_native_cancel_request((gs_native_cancel_token *)(uintptr_t)cancel_token,cancel_generation);
    memset(text,'x',sizeof(text)); memset(blob,0,sizeof(blob)); memset(offsets,0,sizeof(offsets));
    memset(integers,0,sizeof(integers)); memset(reals,0,sizeof(reals)); memset(validity,0,sizeof(validity));
    (void)budget;
    return status == GS_OK ? GS_ROW : status;
}
static int32_t end(void *user, void *snapshot, uint32_t reason, gs_result_builder *error)
{
    struct fixture_state *s = user; ++s->ends; s->reason = reason; reentry(); REQUIRE(snapshot == NULL);
    return s->mode == 3 || s->mode == 7 || s->mode == 2 ? callback_error(error,1) : GS_OK;
}
void gs_host_fixture_definition(uint32_t which, uint32_t null_policy, gs_host_definition *out)
{
    *out = (gs_host_definition){HEADER(gs_host_definition),
        .metadata = {HEADER(gs_host_metadata),.null_policy = null_policy,.volatility = GS_VOLATILE}};
    memcpy(definition_name,which == 1 ? "provider" : "echo",which == 1 ? 8 : 4);
    out->metadata.name = (gs_bytes){definition_name,which == 1 ? 8 : 4};
    if (which == 1) {
        out->metadata.kind = GS_HOST_PROVIDER; out->metadata.column_count = 8; out->metadata.columns = fields;
        out->metadata.estimated_rows = 2048; out->metadata.estimated_bytes = 100000;
        for (unsigned c = 0; c < 8; ++c) {
            field_names[c][0] = (uint8_t)('a'+c);
            fields[c] = (gs_field){.descriptor = types[c],.nullable = 1,.name = {field_names[c],1}};
        }
        out->context = &provider_state; out->begin = begin; out->next_batch = next; out->end = end;
    } else {
        argument_type = types[4]; out->metadata.kind = GS_HOST_SCALAR;
        out->metadata.argument_count = 1; out->metadata.arguments = &argument_type;
        out->metadata.result_type = types[which == 2 ? 2 : which == 3 ? 5 : 4];
        out->context = &scalar_state; out->scalar = scalar;
    }
}
void gs_host_fixture_overwrite_metadata(void)
{
    memset(definition_name,'x',sizeof(definition_name)); memset(fields,0,sizeof(fields));
    memset(field_names,'x',sizeof(field_names)); memset(&argument_type,0,sizeof(argument_type));
}
void gs_host_fixture_mode(uint32_t provider, uint32_t mode, uint64_t rows)
{
    struct fixture_state *s = provider ? &provider_state : &scalar_state; s->mode = mode; s->rows = rows;
}
void gs_host_fixture_counts(uint32_t provider, uint64_t *calls, uint64_t *begins, uint64_t *nexts,
                             uint64_t *ends, uint64_t *reason)
{
    struct fixture_state *s = provider ? &provider_state : &scalar_state;
    *calls = s->calls; *begins = s->begins; *nexts = s->nexts; *ends = s->ends; *reason = s->reason;
}
void gs_host_fixture_cancel_after_publish(uint64_t token, uint64_t generation)
{
    cancel_token = token; cancel_generation = generation;
}
