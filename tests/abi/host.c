#include "host.h"

#include <pthread.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Independent native fixture; compile host.c, native.c, linux/io.c and this file
 * with -std=c11 -DGS_HOST_TESTING -Iplatform -pthread. No Goose runtime or SQL
 * implementation is linked. The assignment intentionally leaves execution to
 * the integrating parent. */
#ifndef GS_HOST_TESTING
#error Compile the host fixture with GS_HOST_TESTING
#endif
#define HEADER(T) .struct_size = sizeof(T), .abi_revision = GS_ABI_REVISION
#define REQUIRE(e) do { if (!(e)) { \
    fprintf(stderr, "host check failed at line %d: %s\n", __LINE__, #e); exit(1); \
} } while (0)
#define BYTES(s) ((gs_bytes){ (const uint8_t *)(s), sizeof(s) - 1 })

static const gs_type text_type = { GS_TYPE_TEXT, 0, 0, GS_COLLATION_BINARY };
static const gs_type blob_type = { GS_TYPE_BLOB, 0, 0, 0 };
static const gs_type int_type = { GS_TYPE_BIGINT, 0, 0, 0 };
static const gs_type double_type = { GS_TYPE_DOUBLE, 0, 0, 0 };
static const gs_type decimal_type = { GS_TYPE_DECIMAL, 18, 2, 0 };

enum scalar_mode { SCALAR_TEXT, SCALAR_NULL, SCALAR_ERROR, SCALAR_MISSING,
    SCALAR_TWICE, SCALAR_WRONG_TYPE, SCALAR_BAD_ERROR_ABI, SCALAR_BAD_ERROR_RESERVED,
    SCALAR_BAD_UNUSED, SCALAR_BLOB, SCALAR_INTEGER };
struct scalar_state {
    uint64_t context, registration, calls;
    enum scalar_mode mode;
    gs_result_builder *expired;
};
static void scalar(void *context, uint64_t count, const gs_value *args, gs_result_builder *builder)
{
    struct scalar_state *s = context;
    ++s->calls;
    s->expired = builder;
    REQUIRE(gs_host_api_guard() == GS_MISUSE);
    REQUIRE(gs_host_unregister(s->context, s->registration) == GS_MISUSE);
    uint64_t token = s->context, ignored;
    REQUIRE(gs_host_destroy(&token) == GS_MISUSE && token == s->context);
    REQUIRE(gs_host_lookup(s->context, GS_HOST_SCALAR, BYTES("echo"), 0, NULL, &ignored) == GS_MISUSE);
    if (count) REQUIRE(args != NULL);
    if (s->mode == SCALAR_MISSING) return;
    if (s->mode == SCALAR_NULL) {
        REQUIRE(gs_host_result_null(builder, &text_type) == GS_OK);
        return;
    }
    if (s->mode == SCALAR_ERROR || s->mode == SCALAR_BAD_ERROR_ABI ||
        s->mode == SCALAR_BAD_ERROR_RESERVED) {
        uint8_t message[] = "failure";
        gs_host_error error = { HEADER(gs_host_error), .code = GS_CONSTRAINT,
            .subcode = 42, .object_id = 99, .message = {message, 7} };
        if (s->mode == SCALAR_BAD_ERROR_ABI) error.abi_revision++;
        if (s->mode == SCALAR_BAD_ERROR_RESERVED) error.reserved = 1;
        int32_t status = gs_host_result_error(builder, &error);
        REQUIRE(status == GS_CONSTRAINT || status == GS_LIMIT || status == GS_MISUSE);
        memset(message, 'x', sizeof(message));
        return;
    }
    uint8_t bytes[] = "live output";
    gs_value value = { .descriptor = text_type, .bytes = {bytes, sizeof(bytes) - 1} };
    if (s->mode == SCALAR_WRONG_TYPE) value.descriptor = int_type;
    if (s->mode == SCALAR_BAD_UNUSED) value.integer = 1;
    if (s->mode == SCALAR_BLOB) value.descriptor = blob_type;
    if (s->mode == SCALAR_INTEGER) {
        value = (gs_value){ .descriptor = int_type, .integer = 17 };
    }
    int32_t status = gs_host_result_value(builder, &value);
    REQUIRE(status == GS_OK || status == GS_LIMIT || status == GS_TYPE);
    if (s->mode == SCALAR_TWICE)
        REQUIRE(gs_host_result_value(builder, &value) == GS_MISUSE);
    memset(bytes, 'x', sizeof(bytes));
}

enum provider_mode { PROVIDER_NORMAL, PROVIDER_EMPTY, PROVIDER_BEGIN_ERROR,
    PROVIDER_NEXT_ERROR, PROVIDER_ZERO, PROVIDER_BAD_ABI, PROVIDER_BAD_OFFSETS,
    PROVIDER_BAD_VALIDITY, PROVIDER_BAD_NULLABILITY, PROVIDER_BAD_TYPE,
    PROVIDER_BAD_LENGTH, PROVIDER_TWICE, PROVIDER_MISSING, PROVIDER_NATIVE_STATUS,
    PROVIDER_BEGIN_PROTOCOL, PROVIDER_BEGIN_PROTOCOL_END_ERROR, PROVIDER_END_ERROR };
struct provider_state {
    uint64_t context, registration, begins, nexts, ends, position;
    uint32_t last_reason;
    enum provider_mode mode;
    gs_host_batch_builder *expired;
};
static int32_t provider_error(gs_result_builder *builder)
{
    uint8_t message[] = "provider failure";
    gs_host_error error = { HEADER(gs_host_error), .code = GS_IO, .subcode = 7,
        .object_id = 81, .message = {message, sizeof(message) - 1} };
    int32_t status = gs_host_result_error(builder, &error);
    REQUIRE(status == GS_IO || status == GS_LIMIT);
    memset(message, 'x', sizeof(message));
    return GS_IO;
}
static int32_t provider_begin(void *context, uint64_t count, const gs_value *args,
                               void **snapshot, gs_result_builder *error)
{
    struct provider_state *s = context;
    ++s->begins;
    s->position = 0;
    REQUIRE(count == 0 && args == NULL);
    REQUIRE(gs_host_api_guard() == GS_MISUSE);
    REQUIRE(gs_host_unregister(s->context, s->registration) == GS_MISUSE);
    *snapshot = NULL; /* NULL is deliberately a successfully owned snapshot. */
    if (s->mode == PROVIDER_BEGIN_ERROR) return provider_error(error);
    if (s->mode == PROVIDER_BEGIN_PROTOCOL || s->mode == PROVIDER_BEGIN_PROTOCOL_END_ERROR) {
        (void)provider_error(error);
        return GS_OK;
    }
    return GS_OK;
}
static int32_t provider_next(void *context, void *snapshot, uint64_t rows, uint64_t budget,
                              gs_host_batch_builder *builder, gs_result_builder *error)
{
    struct provider_state *s = context;
    ++s->nexts;
    s->expired = builder;
    REQUIRE(snapshot == NULL && rows != 0);
    REQUIRE(gs_host_api_guard() == GS_MISUSE);
    REQUIRE(gs_host_unregister(s->context, s->registration) == GS_MISUSE);
    if (s->mode == PROVIDER_EMPTY || s->position++) return GS_DONE;
    if (s->mode == PROVIDER_NEXT_ERROR) return provider_error(error);
    if (s->mode == PROVIDER_NATIVE_STATUS) return GS_NATIVE_IO;
    if (s->mode == PROVIDER_MISSING) return GS_ROW;
    uint8_t bytes[] = "abc";
    uint64_t offsets[] = {0, 3};
    int64_t integers[] = {27};
    uint8_t validity[] = {1};
    gs_column_view columns[] = {
        { .descriptor = text_type, .bytes = {bytes, 3}, .offsets = {offsets, 2},
          .validity = {validity, 1} },
        { .descriptor = int_type, .integers = {integers, 1} }
    };
    gs_batch_view batch = { HEADER(gs_batch_view), .rows = 1, .column_count = 2, .columns = columns };
    if (s->mode == PROVIDER_ZERO) batch.rows = 0;
    if (s->mode == PROVIDER_BAD_ABI) {
        batch.struct_size--;
        batch.columns = (const gs_column_view *)(uintptr_t)1;
    }
    if (s->mode == PROVIDER_BAD_OFFSETS) offsets[1] = 4;
    if (s->mode == PROVIDER_BAD_VALIDITY) validity[0] = 0x81;
    if (s->mode == PROVIDER_BAD_NULLABILITY) validity[0] = 0;
    if (s->mode == PROVIDER_BAD_TYPE) columns[1].descriptor = double_type;
    if (s->mode == PROVIDER_BAD_LENGTH) columns[1].integers.size = UINT64_MAX;
    int32_t status = gs_host_batch_publish(builder, &batch);
    REQUIRE(status == GS_OK || status == GS_LIMIT || status == GS_TYPE || status == GS_MISUSE);
    if (s->mode == PROVIDER_TWICE)
        REQUIRE(gs_host_batch_publish(builder, &batch) == GS_MISUSE);
    memset(bytes, 'x', sizeof(bytes));
    offsets[1] = 0;
    integers[0] = -1;
    validity[0] = 0;
    (void)budget;
    return status == GS_LIMIT ? GS_LIMIT : GS_ROW;
}
static int32_t provider_end(void *context, void *snapshot, uint32_t reason,
                             gs_result_builder *error)
{
    struct provider_state *s = context;
    ++s->ends;
    s->last_reason = reason;
    REQUIRE(snapshot == NULL);
    REQUIRE(gs_host_api_guard() == GS_MISUSE);
    REQUIRE(gs_host_unregister(s->context, s->registration) == GS_MISUSE);
    return s->mode == PROVIDER_END_ERROR || s->mode == PROVIDER_BEGIN_PROTOCOL_END_ERROR ?
        provider_error(error) : GS_OK;
}

static gs_host_definition scalar_definition(struct scalar_state *state)
{
    return (gs_host_definition){ HEADER(gs_host_definition), .context = state, .scalar = scalar,
        .metadata = { HEADER(gs_host_metadata), .kind = GS_HOST_SCALAR,
            .volatility = GS_VOLATILE, .name = BYTES("echo"), .result_type = text_type } };
}
static gs_host_definition provider_definition(struct provider_state *state, gs_field *fields)
{
    fields[0] = (gs_field){ .descriptor = text_type, .name = BYTES("label") };
    fields[1] = (gs_field){ .descriptor = int_type, .nullable = 1, .name = BYTES("number") };
    return (gs_host_definition){ HEADER(gs_host_definition), .context = state,
        .begin = provider_begin, .next_batch = provider_next, .end = provider_end,
        .metadata = { HEADER(gs_host_metadata), .kind = GS_HOST_PROVIDER,
            .volatility = GS_STABLE, .name = BYTES("source"), .column_count = 2,
            .columns = fields, .estimated_rows = 37, .estimated_bytes = 99 } };
}
struct foreign_request { uint64_t context, registration; int32_t guard, invoke, define, stats; };
static void *foreign_call(void *context)
{
    struct foreign_request *request = context;
    request->guard = gs_host_api_guard();
    request->invoke = gs_host_invoke(request->context, request->registration, 0,
        (const gs_value *)(uintptr_t)1, (const gs_host_policy *)(uintptr_t)1,
        (const gs_host_storage *)(uintptr_t)1, (gs_host_result *)(uintptr_t)1);
    request->define = gs_host_register(request->context,
        (const gs_host_definition *)(uintptr_t)1, (uint64_t *)(uintptr_t)1);
    request->stats = gs_host_get_stats(request->context, (gs_host_stats *)(uintptr_t)1);
    REQUIRE(gs_host_result_value((gs_result_builder *)(uintptr_t)1,
        (const gs_value *)(uintptr_t)1) == GS_MISUSE);
    REQUIRE(gs_host_batch_publish((gs_host_batch_builder *)(uintptr_t)1,
        (const gs_batch_view *)(uintptr_t)1) == GS_MISUSE);
    return NULL;
}

int main(void)
{
    REQUIRE(gs_native_init(NULL) == GS_NATIVE_OK);
    gs_host_config config = { HEADER(gs_host_config), .registration_capacity = 4,
        .snapshot_capacity = 1, .metadata_bytes_per_registration = 512, .memory_budget = UINT64_MAX };
    uint64_t required, context = 0;
    REQUIRE(gs_host_allocation_size(&config, &required) == GS_OK && required > 2048);
    config.memory_budget = required - 1;
    REQUIRE(gs_host_create(&config, &context, NULL) == GS_LIMIT && context == 0);
    config.memory_budget = required;
    gs_host_test_fail_allocation(1);
    REQUIRE(gs_host_create(&config, &context, NULL) == GS_LIMIT && context == 0);
    REQUIRE(gs_host_create(&config, &context, NULL) == GS_OK);
    REQUIRE(gs_native_shutdown(NULL) == GS_NATIVE_BUSY);
    gs_host_stats stats = { HEADER(gs_host_stats) };
    REQUIRE(gs_host_get_stats(context, &stats) == GS_OK && stats.retained_bytes == required &&
        stats.peak_bytes == required && stats.epoch == 1 && stats.registrations == 0);
    struct scalar_state state = { .context = context, .mode = SCALAR_TEXT };
    gs_host_definition definition = scalar_definition(&state);
    uint64_t strict_required;
    definition.metadata.null_policy = 2;
    REQUIRE(gs_host_register(context, &definition, &strict_required) == GS_MISUSE);
    definition.metadata.null_policy = GS_STRICT;
    REQUIRE(gs_host_metadata_required(&definition.metadata, &strict_required) == GS_OK && strict_required == 4);
    definition.metadata.null_policy = GS_CALL_ON_NULL;
    uint8_t mutable_name[] = "echo";
    definition.metadata.name = (gs_bytes){mutable_name, 4};
    REQUIRE(gs_host_register(context, &definition, &state.registration) == GS_OK);
    memset(mutable_name, 'x', 4);
    uint64_t found, epoch;
    REQUIRE(gs_host_epoch(context, &epoch) == GS_OK && epoch == 2);
    REQUIRE(gs_host_lookup(context, GS_HOST_SCALAR, BYTES("echo"), 0, NULL, &found) == GS_OK &&
        found == state.registration && state.calls == 0);
    REQUIRE(gs_host_lookup(context, GS_HOST_SCALAR, BYTES("ECHO"), 0, NULL, &found) == GS_NAME);
    definition = scalar_definition(&state);
    REQUIRE(gs_host_register(context, &definition, &found) == GS_NAME);
    definition.metadata.result_type = int_type;
    REQUIRE(gs_host_register(context, &definition, &found) == GS_NAME); /* ambiguous return-only overload */
    definition.metadata.argument_count = 1;
    gs_type mutable_argument = decimal_type;
    definition.metadata.arguments = &mutable_argument;
    uint64_t overload;
    REQUIRE(gs_host_register(context, &definition, &overload) == GS_OK);
    mutable_argument = int_type;
    REQUIRE(gs_host_lookup(context, GS_HOST_SCALAR, BYTES("echo"), 1, &decimal_type, &found) == GS_OK && found == overload);
    REQUIRE(gs_host_lookup(context, GS_HOST_SCALAR, BYTES("echo"), 1, &int_type, &found) == GS_NAME);
    gs_host_metadata metadata = { HEADER(gs_host_metadata) };
    REQUIRE(gs_host_describe(context, state.registration, &metadata) == GS_OK &&
        metadata.volatility == GS_VOLATILE && metadata.name.size == 4 && state.calls == 0);
    gs_host_policy policy = { HEADER(gs_host_policy), .max_result_bytes = 1024, .max_error_bytes = 64 };
    union { max_align_t alignment; uint8_t bytes[2048]; } memory;
    memset(memory.bytes, 0xa5, sizeof(memory.bytes));
    gs_host_storage storage = { HEADER(gs_host_storage), .data = memory.bytes, .capacity = 1024 };
    uint64_t copied_required;
    gs_host_storage short_metadata = storage;
    short_metadata.capacity = 3;
    REQUIRE(gs_host_describe_copy(context, state.registration, &short_metadata, &metadata,
        &copied_required) == GS_LIMIT && copied_required == 4 && memory.bytes[0] == 0xa5);
    REQUIRE(gs_host_describe_copy(context, state.registration, &storage, &metadata,
        &copied_required) == GS_OK && copied_required == 4 &&
        metadata.name.data == storage.data && memcmp(metadata.name.data, "echo", 4) == 0 &&
        metadata.null_policy == GS_CALL_ON_NULL && state.calls == 0);
    REQUIRE(gs_host_check_call(context, state.registration, GS_HOST_SCALAR, 0, NULL,
        &policy, &metadata) == GS_OK && state.calls == 0);
    REQUIRE(gs_host_check_call(context, state.registration, GS_HOST_SCALAR, 1, NULL,
        &policy, &metadata) == GS_TYPE && state.calls == 0);
    REQUIRE(gs_host_check_call(context, state.registration, GS_HOST_PROVIDER, 0, NULL,
        &policy, &metadata) == GS_MISUSE && state.calls == 0);
    gs_host_result result = { HEADER(gs_host_result) };
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_OK);
    REQUIRE(state.calls == 1 && result.value.bytes.size == 11 &&
        result.value.bytes.data == storage.data && memcmp(result.value.bytes.data, "live output", 11) == 0);
    REQUIRE(gs_host_result_value(state.expired, NULL) == GS_MISUSE);
    REQUIRE(gs_host_invoke(context, state.registration, 1, NULL, &policy, &storage, &result) == GS_TYPE && state.calls == 1);
    state.mode = SCALAR_NULL;
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_OK &&
        result.value.is_null == 1 && result.value.descriptor.tag == GS_TYPE_TEXT);
    state.mode = SCALAR_ERROR;
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_CONSTRAINT &&
        result.subcode == 42 && result.object_id == 99 && result.message.size == 7 &&
        memcmp(result.message.data, "failure", 7) == 0);
    storage.capacity = 3;
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_LIMIT &&
        result.required_bytes == 7 && result.message.size == 0);
    state.mode = SCALAR_TEXT;
    uint64_t calls = state.calls;
    memset(memory.bytes, 0xa5, sizeof(memory.bytes));
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_LIMIT &&
        result.required_bytes == 11 && state.calls == calls + 1 && memory.bytes[0] == 0xa5 && memory.bytes[3] == 0xa5);
    storage.capacity = 1024;
    policy.max_result_bytes = 2;
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_LIMIT && result.required_bytes == 11);
    policy.max_result_bytes = 1024;
    enum scalar_mode bad_scalars[] = { SCALAR_MISSING, SCALAR_TWICE, SCALAR_WRONG_TYPE,
        SCALAR_BAD_ERROR_ABI, SCALAR_BAD_ERROR_RESERVED, SCALAR_BAD_UNUSED };
    int32_t bad_scalar_status[] = { GS_MISUSE, GS_MISUSE, GS_TYPE, GS_MISUSE, GS_MISUSE, GS_TYPE };
    for (size_t i = 0; i < sizeof(bad_scalars) / sizeof(bad_scalars[0]); ++i) {
        state.mode = bad_scalars[i];
        REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == bad_scalar_status[i]);
        REQUIRE(result.value.descriptor.tag == 0); /* never an invented typed NULL */
    }
    gs_host_policy bad_policy = policy;
    bad_policy.struct_size--;
    calls = state.calls;
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &bad_policy, &storage, &result) == GS_MISUSE && state.calls == calls);
    bad_policy = policy;
    bad_policy.reserved = 1;
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &bad_policy, &storage, &result) == GS_MISUSE);
    struct foreign_request request = { .context = context, .registration = state.registration };
    pthread_t thread;
    REQUIRE(pthread_create(&thread, NULL, foreign_call, &request) == 0);
    REQUIRE(pthread_join(thread, NULL) == 0 && request.guard == GS_MISUSE && request.invoke == GS_MISUSE &&
        request.define == GS_MISUSE && request.stats == GS_MISUSE);
    REQUIRE(gs_host_set_activity(context, 1, 0) == GS_OK);
    REQUIRE(gs_host_unregister(context, overload) == GS_BUSY);
    definition = scalar_definition(&state);
    REQUIRE(gs_host_register(context, &definition, &found) == GS_BUSY);
    REQUIRE(gs_host_set_activity(context, 0, 1) == GS_OK);
    REQUIRE(gs_host_unregister(context, overload) == GS_BUSY);
    REQUIRE(gs_host_set_activity(context, 0, 0) == GS_OK);
    state.mode = SCALAR_INTEGER;
    gs_value argument = { .descriptor = decimal_type, .is_null = 1 };
    REQUIRE(gs_host_invoke(context, overload, 1, &argument, &policy, &storage, &result) == GS_OK &&
        result.value.integer == 17);
    argument.descriptor.scale = 3;
    REQUIRE(gs_host_invoke(context, overload, 1, &argument, &policy, &storage, &result) == GS_TYPE);
    argument.descriptor = decimal_type;
    argument.reserved = 1;
    REQUIRE(gs_host_invoke(context, overload, 1, &argument, &policy, &storage, &result) == GS_TYPE);
    REQUIRE(gs_host_unregister(context, overload) == GS_OK);
    REQUIRE(gs_host_invoke(context, overload, 0, NULL, &policy, &storage, &result) == GS_MISUSE);
    REQUIRE(gs_host_destroy(&context) == GS_BUSY);
    REQUIRE(gs_host_unregister(context, state.registration) == GS_OK);

    /* Capabilities/effects are actual call inputs, denied by the zero policy. */
    definition = scalar_definition(&state);
    definition.metadata.external_effects = 1;
    definition.metadata.required_capabilities = UINT64_C(8);
    REQUIRE(gs_host_register(context, &definition, &state.registration) == GS_OK);
    state.mode = SCALAR_TEXT;
    calls = state.calls;
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_READ_ONLY && state.calls == calls);
    policy.allowed_capabilities = 8;
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_READ_ONLY);
    policy.allow_external_effects = 1;
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_OK);
    REQUIRE(gs_host_unregister(context, state.registration) == GS_OK);
    policy.allowed_capabilities = 0;
    policy.allow_external_effects = 0;
    definition = scalar_definition(&state);
    definition.metadata.result_type = blob_type;
    state.mode = SCALAR_BLOB;
    REQUIRE(gs_host_register(context, &definition, &state.registration) == GS_OK);
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_OK && result.value.descriptor.tag == GS_TYPE_BLOB);
    REQUIRE(gs_host_unregister(context, state.registration) == GS_OK);
    definition = scalar_definition(&state);
    definition.metadata.result_type = int_type;
    state.mode = SCALAR_INTEGER;
    REQUIRE(gs_host_register(context, &definition, &state.registration) == GS_OK);
    REQUIRE(gs_host_invoke(context, state.registration, 0, NULL, &policy, &storage, &result) == GS_OK && result.value.integer == 17);
    REQUIRE(gs_host_unregister(context, state.registration) == GS_OK);

    struct provider_state provider = { .context = context, .mode = PROVIDER_NORMAL };
    gs_field fields[2];
    definition = provider_definition(&provider, fields);
    definition.metadata.null_policy = GS_STRICT;
    REQUIRE(gs_host_register(context, &definition, &provider.registration) == GS_MISUSE);
    definition.metadata.null_policy = GS_CALL_ON_NULL;
    REQUIRE(gs_host_register(context, &definition, &provider.registration) == GS_OK);
    fields[0].descriptor = int_type;
    REQUIRE(gs_host_describe(context, provider.registration, &metadata) == GS_OK &&
        metadata.columns[0].descriptor.tag == GS_TYPE_TEXT && metadata.estimated_rows == 37 &&
        metadata.estimated_bytes == 99 && provider.begins == 0);
    uint64_t snapshot = 0;
    gs_host_batch_result batch = { HEADER(gs_host_batch_result) };
    uint8_t error_bytes[64];
    gs_host_storage error_storage = { HEADER(gs_host_storage), .data = error_bytes, .capacity = sizeof(error_bytes) };
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_OK && snapshot != 0 && provider.begins == 1);
    REQUIRE(gs_host_unregister(context, provider.registration) == GS_BUSY);
    uint64_t second = UINT64_MAX;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &second) == GS_LIMIT && second == 0 && provider.begins == 1);
    REQUIRE(gs_host_snapshot_next(context, snapshot, 8, 1024, &policy, &storage, &batch,
        &error_storage, &result) == GS_ROW);
    REQUIRE(batch.batch.rows == 1 && batch.batch.columns[1].integers.data[0] == 27 &&
        batch.batch.columns[0].offsets.data[1] == 3 && batch.batch.columns[0].validity.data[0] == 1 &&
        memcmp(batch.batch.columns[0].bytes.data, "abc", 3) == 0 && batch.required_bytes > 3);
    REQUIRE(gs_host_batch_publish(provider.expired, NULL) == GS_MISUSE);
    REQUIRE(gs_host_snapshot_next(context, snapshot, 8, 1024, &policy, &storage, &batch,
        &error_storage, &result) == GS_DONE);
    uint64_t nexts = provider.nexts, stale = snapshot;
    REQUIRE(gs_host_snapshot_next(context, snapshot, 8, 1024, &policy, &storage, &batch,
        &error_storage, &result) == GS_MISUSE && provider.nexts == nexts);
    REQUIRE(gs_host_snapshot_end(context, &snapshot, GS_HOST_END_DONE, GS_OK, &policy,
        &error_storage, &result) == GS_OK && snapshot == 0 && provider.ends == 1);
    REQUIRE(gs_host_snapshot_end(context, &stale, GS_HOST_END_DONE, GS_OK, &policy,
        &error_storage, &result) == GS_MISUSE && provider.ends == 1);

    enum provider_mode modes[] = { PROVIDER_EMPTY, PROVIDER_NEXT_ERROR, PROVIDER_ZERO,
        PROVIDER_BAD_ABI, PROVIDER_BAD_OFFSETS, PROVIDER_BAD_VALIDITY, PROVIDER_BAD_NULLABILITY,
        PROVIDER_BAD_TYPE, PROVIDER_BAD_LENGTH, PROVIDER_TWICE, PROVIDER_MISSING, PROVIDER_NATIVE_STATUS };
    int32_t statuses[] = { GS_DONE, GS_IO, GS_MISUSE, GS_MISUSE, GS_TYPE, GS_TYPE,
        GS_TYPE, GS_TYPE, GS_TYPE, GS_MISUSE, GS_MISUSE, GS_MISUSE };
    for (size_t i = 0; i < sizeof(modes) / sizeof(modes[0]); ++i) {
        provider.mode = modes[i];
        uint64_t ends = provider.ends;
        REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
            &error_storage, &result, &snapshot) == GS_OK);
        REQUIRE(gs_host_snapshot_next(context, snapshot, 8, 1024, &policy, &storage, &batch,
            &error_storage, &result) == statuses[i]);
        REQUIRE(provider.ends == ends && batch.batch.rows == 0);
        if (statuses[i] == GS_IO) REQUIRE(result.message.size == 16 &&
            memcmp(result.message.data, "provider failure", 16) == 0);
        REQUIRE(gs_host_snapshot_end(context, &snapshot,
            statuses[i] == GS_DONE ? GS_HOST_END_DONE : GS_HOST_END_ERROR,
            statuses[i] == GS_DONE ? GS_OK : statuses[i], &policy, &error_storage, &result) ==
            (statuses[i] == GS_DONE ? GS_OK : statuses[i]));
        REQUIRE(provider.ends == ends + 1 && result.code == GS_OK);
    }
    provider.mode = PROVIDER_BEGIN_ERROR;
    uint64_t ends = provider.ends;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_IO && snapshot == 0 && provider.ends == ends);
    error_storage.capacity = 2;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_LIMIT && snapshot == 0 && result.required_bytes == 16);
    error_storage.capacity = sizeof(error_bytes);
    provider.mode = PROVIDER_BEGIN_PROTOCOL;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_MISUSE && snapshot == 0 &&
        provider.ends == ends + 1 && result.code == GS_MISUSE && result.cleanup_code == GS_OK);
    provider.mode = PROVIDER_BEGIN_PROTOCOL_END_ERROR;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_MISUSE && snapshot == 0 &&
        provider.ends == ends + 2 && result.code == GS_MISUSE && result.cleanup_code == GS_IO &&
        result.cleanup_host_code == GS_IO && result.cleanup_subcode == 7 &&
        result.message.size == 16 && result.cleanup_message.size == 16 &&
        memcmp(result.message.data, "provider failure", 16) == 0 &&
        memcmp(result.cleanup_message.data, "provider failure", 16) == 0);
    error_storage.capacity = 16;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_MISUSE && snapshot == 0 &&
        provider.ends == ends + 3 && result.cleanup_code == GS_LIMIT &&
        result.cleanup_host_code == GS_IO && result.cleanup_required_bytes == 16 &&
        result.cleanup_message.size == 0 && result.message.size == 16);
    error_storage.capacity = sizeof(error_bytes);
    provider.mode = PROVIDER_END_ERROR;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_OK);
    REQUIRE(gs_host_snapshot_end(context, &snapshot, GS_HOST_END_CANCEL, GS_CANCELLED,
        &policy, &error_storage, &result) == GS_CANCELLED && snapshot == 0 && result.code == GS_IO &&
        result.subcode == 7 && provider.last_reason == GS_HOST_END_CANCEL);
    provider.mode = PROVIDER_NORMAL;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_OK);
    REQUIRE(gs_host_snapshot_end(context, &snapshot, GS_HOST_END_RESET, GS_OK,
        &policy, &error_storage, &result) == GS_OK && provider.last_reason == GS_HOST_END_RESET);
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_OK);
    storage.capacity = 1;
    memset(memory.bytes, 0xa5, sizeof(memory.bytes));
    REQUIRE(gs_host_snapshot_next(context, snapshot, 8, 1024, &policy, &storage, &batch,
        &error_storage, &result) == GS_LIMIT && batch.required_bytes > storage.capacity &&
        memory.bytes[0] == 0xa5 && memory.bytes[1] == 0xa5);
    storage.capacity = 1024;
    REQUIRE(gs_host_snapshot_end(context, &snapshot, GS_HOST_END_ERROR, GS_LIMIT,
        &policy, &error_storage, &result) == GS_LIMIT);
    /* A pending allocation failure cannot affect begin/next/end: they allocate
     * nothing, and the failure remains pending for the next context create. */
    gs_host_test_fail_allocation(1);
    for (unsigned i = 0; i < 2000; ++i) {
        REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
            &error_storage, &result, &snapshot) == GS_OK);
        REQUIRE(gs_host_snapshot_end(context, &snapshot, GS_HOST_END_RESET, GS_OK,
            &policy, &error_storage, &result) == GS_OK);
    }
    uint64_t other = 0;
    REQUIRE(gs_host_create(&config, &other, NULL) == GS_LIMIT && other == 0);
    REQUIRE(gs_host_get_stats(context, &stats) == GS_OK && stats.snapshots == 0 &&
        stats.retained_bytes == required && stats.peak_bytes == required);
    REQUIRE(gs_host_unregister(context, provider.registration) == GS_OK);
    definition = provider_definition(&provider, fields);
    definition.metadata.required_capabilities = 4;
    definition.metadata.external_effects = 1;
    REQUIRE(gs_host_register(context, &definition, &provider.registration) == GS_OK);
    uint64_t denied_begins = provider.begins;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_READ_ONLY && provider.begins == denied_begins);
    policy.allowed_capabilities = 4;
    policy.allow_external_effects = 1;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_OK);
    policy.allowed_capabilities = 0;
    policy.allow_external_effects = 0;
    nexts = provider.nexts;
    REQUIRE(gs_host_snapshot_next(context, snapshot, 8, 1024, &policy, &storage, &batch,
        &error_storage, &result) == GS_READ_ONLY && provider.nexts == nexts);
    REQUIRE(gs_host_snapshot_end(context, &snapshot, GS_HOST_END_ERROR, GS_READ_ONLY,
        &policy, &error_storage, &result) == GS_READ_ONLY && result.code == GS_OK);
    REQUIRE(gs_host_unregister(context, provider.registration) == GS_OK);
    definition = provider_definition(&provider, fields);
    REQUIRE(gs_host_register(context, &definition, &provider.registration) == GS_OK);
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_OK);
    REQUIRE(gs_host_test_snapshot_generation(context, snapshot, UINT32_MAX, &found) == GS_OK);
    snapshot = found;
    REQUIRE(gs_host_snapshot_end(context, &snapshot, GS_HOST_END_RESET, GS_OK,
        &policy, &error_storage, &result) == GS_OK);
    uint64_t begins = provider.begins;
    REQUIRE(gs_host_snapshot_begin(context, provider.registration, 0, NULL, &policy,
        &error_storage, &result, &snapshot) == GS_LIMIT && snapshot == 0 && provider.begins == begins);
    REQUIRE(gs_host_get_stats(context, &stats) == GS_OK && stats.retired_snapshots == 1);
    REQUIRE(gs_host_unregister(context, provider.registration) == GS_OK);
    definition = scalar_definition(&state);
    for (unsigned i = 0; i < 2000; ++i) {
        REQUIRE(gs_host_register(context, &definition, &state.registration) == GS_OK);
        stale = state.registration;
        REQUIRE(gs_host_unregister(context, state.registration) == GS_OK);
        REQUIRE(gs_host_describe(context, stale, &metadata) == GS_MISUSE);
    }
    REQUIRE(gs_host_get_stats(context, &stats) == GS_OK && stats.registrations == 0 &&
        stats.retained_bytes == required && stats.peak_bytes == required);
    REQUIRE(gs_host_register(context, &definition, &state.registration) == GS_OK);
    REQUIRE(gs_host_test_generation(context, state.registration, UINT32_MAX, &found) == GS_OK);
    REQUIRE(gs_host_unregister(context, found) == GS_OK);
    REQUIRE(gs_host_get_stats(context, &stats) == GS_OK && stats.retired_registrations == 1);
    REQUIRE(gs_host_register(context, &definition, &state.registration) == GS_OK);
    REQUIRE((uint32_t)state.registration != (uint32_t)found);
    REQUIRE(gs_host_test_epoch(context, UINT64_MAX) == GS_OK);
    REQUIRE(gs_host_unregister(context, state.registration) == GS_LIMIT);
    REQUIRE(gs_host_epoch(context, &epoch) == GS_OK && epoch == UINT64_MAX);
    REQUIRE(gs_host_describe(context, state.registration, &metadata) == GS_OK);
    definition.metadata.name = BYTES("different");
    REQUIRE(gs_host_register(context, &definition, &found) == GS_LIMIT);
    REQUIRE(gs_host_test_epoch(context, 1) == GS_OK);
    REQUIRE(gs_host_unregister(context, state.registration) == GS_OK);
    stale = context;
    REQUIRE(gs_host_destroy(&context) == GS_OK && context == 0);
    REQUIRE(gs_host_get_stats(stale, &stats) == GS_MISUSE);
    REQUIRE(gs_host_create(&config, &context, NULL) == GS_OK && context != stale);
    gs_host_definition invalid = { .struct_size = 0, .abi_revision = GS_ABI_REVISION,
        .context = (void *)(uintptr_t)1 };
    REQUIRE(gs_host_register(context, &invalid, &found) == GS_MISUSE);
    config.registration_capacity = 1;
    config.snapshot_capacity = 0;
    config.metadata_bytes_per_registration = 1;
    REQUIRE(gs_host_allocation_size(&config, &required) == GS_OK);
    REQUIRE(gs_host_destroy(&context) == GS_OK);
    REQUIRE(gs_host_create(&config, &context, NULL) == GS_OK);
    definition = scalar_definition(&state);
    definition.metadata.name = BYTES("metadata exceeds region");
    REQUIRE(gs_host_register(context, &definition, &found) == GS_LIMIT);
    REQUIRE(gs_host_get_stats(context, &stats) == GS_OK && stats.registrations == 0 && stats.epoch == 1);
    REQUIRE(gs_host_destroy(&context) == GS_OK);
    config.metadata_bytes_per_registration = 512;
    REQUIRE(gs_host_create(&config, &context, NULL) == GS_OK);
    definition = scalar_definition(&state);
    definition.reserved = 1;
    REQUIRE(gs_host_register(context, &definition, &found) == GS_MISUSE);
    definition.reserved = 0;
    definition.metadata.abi_revision++;
    definition.metadata.arguments = (const gs_type *)(uintptr_t)1;
    definition.metadata.argument_count = 1;
    REQUIRE(gs_host_register(context, &definition, &found) == GS_MISUSE);
    definition = scalar_definition(&state);
    REQUIRE(gs_host_register(context, &definition, &found) == GS_OK);
    definition.metadata.name = BYTES("another");
    REQUIRE(gs_host_register(context, &definition, &overload) == GS_LIMIT);
    REQUIRE(gs_host_unregister(context, found) == GS_OK);
    REQUIRE(gs_host_destroy(&context) == GS_OK);
    REQUIRE(gs_native_shutdown(NULL) == GS_NATIVE_OK);
    puts("host ABI checks passed");
    return 0;
}
