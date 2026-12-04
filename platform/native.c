#include "internal.h"

#include <errno.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct native_resource {
    uint64_t id;
    intptr_t value;
    uint32_t kind;
};

struct gs_native_cancel_token {
    atomic_uint_least64_t generation;
    atomic_uint_least64_t requested;
    uint64_t owner;
};

/* File operations are serialized by the host on one owner thread. Requesters
 * touch only the atomics in their separately lifetime-managed cancel token. */
static struct native_resource *resources;
static size_t resource_capacity;
static uint64_t next_id = 1;
/* PDF §8: distinct SQL runtime identities survive Goose/native teardown.
 * Owner-thread issuance is allocation-free O(1); never reset or wrap. */
static uint64_t next_runtime_id = 1;
static uint64_t owner;
static uint64_t token_count;
static uint64_t resource_count;
static uint64_t retained_bytes;
static uint64_t peak_bytes;
static uint64_t metadata_ceiling = GS_NATIVE_DEFAULT_METADATA_CEILING;

uint64_t gs_native_cancel_token_required(void)
{
    return sizeof(gs_native_cancel_token);
}

static int32_t memory_plan(uint64_t additional_resources, uint64_t additional_tokens,
    gs_native_memory_plan_result *out, gs_native_error *error)
{
    if (additional_resources > UINT64_MAX - next_id ||
        additional_resources > UINT64_MAX - resource_count ||
        additional_tokens > UINT64_MAX - token_count)
        return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
    uint64_t count = resource_count + additional_resources;
    uint64_t tokens = token_count + additional_tokens;
    uint64_t capacity = resource_capacity;
    uint64_t previous = 0;
    const uint64_t max_capacity = SIZE_MAX / sizeof(*resources);
    while (capacity < count) {
        previous = capacity;
        if (capacity == 0) {
            capacity = 16;
            if (capacity > max_capacity)
                return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
        } else {
            if (capacity > max_capacity / 2)
                return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
            capacity *= 2;
        }
    }
    uint64_t registry_bytes = capacity * sizeof(*resources);
    uint64_t old_bytes = previous * sizeof(*resources);
    if (tokens > (UINT64_MAX - registry_bytes) / sizeof(gs_native_cancel_token))
        return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
    uint64_t after = registry_bytes + tokens * sizeof(gs_native_cancel_token);
    if (old_bytes > UINT64_MAX - after)
        return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
    *out = (gs_native_memory_plan_result){
        .struct_size = sizeof(*out), .abi_revision = GS_NATIVE_ABI_REVISION,
        .retained_bytes = retained_bytes,
        .incremental_peak_bytes = after + old_bytes - retained_bytes,
        .retained_after_bytes = after, .resource_capacity_after = capacity,
        .live_resources_after = count, .live_tokens_after = tokens
    };
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_memory_plan(uint64_t additional_resources, uint64_t additional_tokens,
    gs_native_memory_plan_result *out, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (out == NULL || out->struct_size != sizeof(*out) ||
        out->abi_revision != GS_NATIVE_ABI_REVISION ||
        out->reserved[0] != 0 || out->reserved[1] != 0)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    return memory_plan(additional_resources, additional_tokens, out, error);
}

int32_t gs_native_memory_stats(gs_native_memory_stats_result *out, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (out == NULL || out->struct_size != sizeof(*out) ||
        out->abi_revision != GS_NATIVE_ABI_REVISION ||
        out->reserved[0] != 0 || out->reserved[1] != 0)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *out = (gs_native_memory_stats_result){
        .struct_size = sizeof(*out), .abi_revision = GS_NATIVE_ABI_REVISION,
        .retained_bytes = retained_bytes, .peak_bytes = peak_bytes,
        .ceiling_bytes = metadata_ceiling,
        .live_bytes = resource_count * sizeof(*resources) +
            token_count * sizeof(gs_native_cancel_token),
        .resource_capacity = resource_capacity,
        .live_resources = resource_count, .live_tokens = token_count
    };
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_set_metadata_ceiling(uint64_t bytes, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (bytes < retained_bytes)
        return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
    metadata_ceiling = bytes;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}


int32_t gs_native_owner_check(gs_native_error *error)
{
    if (owner == 0)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    if (owner != gs_native_thread_identity())
        return gs_native_result(error, GS_NATIVE_WRONG_THREAD, 0);
    return GS_NATIVE_OK;
}

int32_t gs_native_init(gs_native_error *error)
{
    if (owner != 0)
        return gs_native_result(error, owner == gs_native_thread_identity()
            ? GS_NATIVE_BUSY : GS_NATIVE_WRONG_THREAD, 0);
    owner = gs_native_thread_identity();
    if (owner == 0)
        return gs_native_result(error, GS_NATIVE_IO, 0);
    metadata_ceiling = GS_NATIVE_DEFAULT_METADATA_CEILING;
    peak_bytes = 0;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_runtime_identity(uint64_t *out, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    if (next_runtime_id == UINT64_MAX)
        return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
    *out = next_runtime_id++;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_shutdown(gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (token_count != 0)
        return gs_native_result(error, GS_NATIVE_BUSY, 0);
    for (size_t i = 0; i < resource_capacity; ++i)
        if (resources[i].id != 0)
            return gs_native_result(error, GS_NATIVE_BUSY, 0);
    free(resources);
    resources = NULL;
    resource_capacity = 0;
    retained_bytes = 0;
    owner = 0;
    /* Do not reset next_id: stale handles stay invalid across runtime restarts. */
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_reserve(gs_native_handle *out, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *out = 0;
    gs_native_memory_plan_result plan;
    status = memory_plan(1, 0, &plan, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (plan.incremental_peak_bytes > metadata_ceiling - retained_bytes)
        return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
    size_t i;
    for (i = 0; i < resource_capacity; ++i)
        if (resources[i].id == 0)
            break;
    if (i == resource_capacity) {
        size_t capacity = (size_t)plan.resource_capacity_after;
        size_t bytes = capacity * sizeof(*resources);
        struct native_resource *grown = malloc(bytes);
        if (grown == NULL)
            return gs_native_result(error, GS_NATIVE_NOMEM, (uint32_t)errno);
        if (resource_capacity != 0)
            memcpy(grown, resources, resource_capacity * sizeof(*resources));
        memset(grown + resource_capacity, 0,
               (capacity - resource_capacity) * sizeof(*grown));
        uint64_t transient = retained_bytes + bytes;
        if (transient > peak_bytes)
            peak_bytes = transient;
        free(resources);
        resources = grown;
        resource_capacity = capacity;
        retained_bytes = plan.retained_after_bytes;
    }
    resources[i].id = next_id++;
    resources[i].value = -1;
    resources[i].kind = 0;
    *out = resources[i].id;
    ++resource_count;
    return GS_NATIVE_OK;
}

void gs_native_activate(gs_native_handle id, intptr_t value, uint32_t kind)
{
    for (size_t i = 0; i < resource_capacity; ++i) {
        if (resources[i].id == id) {
            resources[i].value = value;
            resources[i].kind = kind;
            return;
        }
    }
    abort(); /* Internal invariant, never driven by an unvalidated public ID. */
}

void gs_native_forget(gs_native_handle id)
{
    for (size_t i = 0; i < resource_capacity; ++i) {
        if (resources[i].id == id) {
            resources[i].id = 0;
            resources[i].kind = 0;
            --resource_count;
            return;
        }
    }
    abort();
}

int32_t gs_native_lookup(gs_native_handle id, uint32_t kind, intptr_t *value,
                          gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (id != 0) {
        for (size_t i = 0; i < resource_capacity; ++i) {
            if (resources[i].id == id && resources[i].kind != 0 &&
                (kind == 0 || resources[i].kind == kind)) {
                *value = resources[i].value;
                return GS_NATIVE_OK;
            }
        }
    }
    return gs_native_result(error, GS_NATIVE_INVALID, 0);
}

int32_t gs_native_validate_name(const uint8_t *name, uint64_t length,
                                gs_native_error *error)
{
    if (name == NULL || length == 0 || length > SIZE_MAX)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    if ((length == 1 && name[0] == '.') ||
        (length == 2 && name[0] == '.' && name[1] == '.'))
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    for (uint64_t i = 0; i < length; ++i)
        if (name[i] == 0 || name[i] == '/')
            return gs_native_result(error, GS_NATIVE_INVALID, 0);
    return GS_NATIVE_OK;
}

int32_t gs_native_secure_temp_create(gs_native_handle directory, uint8_t *name,
    uint64_t capacity, uint64_t *length, gs_native_handle *out, gs_native_error *error)
{
    static const uint8_t hex[] = "0123456789abcdef";
    uint8_t candidate[GS_NATIVE_TEMP_NAME_BYTES];
    uint8_t random[16];
    intptr_t ignored;
    if (length == NULL || out == NULL || name == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *out = 0;
    *length = GS_NATIVE_TEMP_NAME_BYTES;
    int32_t status = gs_native_lookup(directory, GS_NATIVE_KIND_DIRECTORY, &ignored, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (capacity < GS_NATIVE_TEMP_NAME_BYTES)
        return gs_native_result(error, GS_NATIVE_RANGE, 0);
    memcpy(candidate, ".gs-temp-", 9);
    for (uint32_t attempt = 0; attempt < 128; ++attempt) {
        status = gs_native_random_bytes(random, sizeof(random), error);
        if (status != GS_NATIVE_OK)
            return status;
        for (size_t i = 0; i < sizeof(random); ++i) {
            candidate[9 + i * 2] = hex[random[i] >> 4];
            candidate[10 + i * 2] = hex[random[i] & 15];
        }
        status = gs_native_create_exclusive(directory, candidate, sizeof(candidate), out, error);
        if (status == GS_NATIVE_OK) {
            memcpy(name, candidate, sizeof(candidate));
            return GS_NATIVE_OK;
        }
        if (status != GS_NATIVE_EXISTS)
            return status;
    }
    return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
}

static int32_t cancel_owner(gs_native_cancel_token *token, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (token == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    if (token->owner != owner)
        return gs_native_result(error, GS_NATIVE_WRONG_THREAD, 0);
    return GS_NATIVE_OK;
}

int32_t gs_native_cancel_token_create(gs_native_cancel_token **out, gs_native_error *error)
{
    int32_t status = gs_native_owner_check(error);
    if (status != GS_NATIVE_OK)
        return status;
    if (out == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *out = NULL;
    gs_native_memory_plan_result plan;
    status = memory_plan(0, 1, &plan, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (plan.incremental_peak_bytes > metadata_ceiling - retained_bytes)
        return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
    gs_native_cancel_token *token = malloc(sizeof(*token));
    if (token == NULL)
        return gs_native_result(error, GS_NATIVE_NOMEM, (uint32_t)errno);
    atomic_init(&token->generation, 1);
    atomic_init(&token->requested, 0);
    token->owner = owner;
    ++token_count;
    retained_bytes = plan.retained_after_bytes;
    if (retained_bytes > peak_bytes)
        peak_bytes = retained_bytes;
    *out = token;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_cancel_generation(gs_native_cancel_token *token, uint64_t *generation,
                                    gs_native_error *error)
{
    int32_t status = cancel_owner(token, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (generation == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    *generation = atomic_load_explicit(&token->generation, memory_order_acquire);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_cancel_reset(gs_native_cancel_token *token, uint64_t *generation,
                               gs_native_error *error)
{
    int32_t status = cancel_owner(token, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (generation == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    uint64_t previous = atomic_load_explicit(&token->generation, memory_order_relaxed);
    if (previous == UINT64_MAX)
        return gs_native_result(error, GS_NATIVE_EXHAUSTED, 0);
    *generation = previous + 1;
    atomic_store_explicit(&token->generation, *generation, memory_order_release);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

void gs_native_cancel_request(gs_native_cancel_token *token, uint64_t expected_generation)
{
    if (token == NULL || expected_generation == 0)
        return;
    if (atomic_load_explicit(&token->generation, memory_order_acquire) != expected_generation)
        return;
    uint_least64_t observed = atomic_load_explicit(&token->requested, memory_order_relaxed);
    while (observed < expected_generation &&
           !atomic_compare_exchange_weak_explicit(&token->requested, &observed,
               expected_generation, memory_order_release, memory_order_relaxed)) {
        /* observed is reloaded by the CAS; a newer request must never regress. */
    }
}

int32_t gs_native_cancel_poll(gs_native_cancel_token *token, uint32_t *requested,
                              gs_native_error *error)
{
    int32_t status = cancel_owner(token, error);
    if (status != GS_NATIVE_OK)
        return status;
    if (requested == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    uint64_t generation = atomic_load_explicit(&token->generation, memory_order_acquire);
    *requested = atomic_load_explicit(&token->requested, memory_order_acquire) == generation;
    return gs_native_result(error, GS_NATIVE_OK, 0);
}

int32_t gs_native_cancel_token_destroy(gs_native_cancel_token **token, gs_native_error *error)
{
    if (token == NULL)
        return gs_native_result(error, GS_NATIVE_INVALID, 0);
    int32_t status = cancel_owner(*token, error);
    if (status != GS_NATIVE_OK)
        return status;
    free(*token);
    *token = NULL;
    --token_count;
    retained_bytes -= sizeof(gs_native_cancel_token);
    return gs_native_result(error, GS_NATIVE_OK, 0);
}
