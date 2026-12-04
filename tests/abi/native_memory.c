#include "native.h"
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Allocation interception is confined to this translation unit. Compile this
 * fixture with platform/linux/io.c (not a second native.c), -Iplatform -pthread.
 * The real native implementation runs against real malloc/free, with exact
 * requested-byte observations and deterministic ENOMEM injection. No OS handles
 * or namespace artifacts are needed to exercise registry reservations. */
#define CHECK(expression) do { \
    if (!(expression)) { \
        fprintf(stderr, "native memory check failed at line %d: %s\n", __LINE__, #expression); \
        exit(1); \
    } \
} while (0)
#define HEADER(type) .struct_size = sizeof(type), .abi_revision = GS_NATIVE_ABI_REVISION

struct observed_allocation { void *pointer; size_t bytes; };
static struct observed_allocation observed[8];
static uint64_t observed_retained, observed_peak, allocation_calls;
static int reject_allocation;

static void *observed_malloc(size_t bytes)
{
    ++allocation_calls;
    if (reject_allocation) {
        errno = ENOMEM;
        return NULL;
    }
    void *pointer = malloc(bytes);
    if (pointer == NULL)
        return NULL;
    size_t i;
    for (i = 0; i < sizeof(observed) / sizeof(observed[0]); ++i)
        if (observed[i].pointer == NULL)
            break;
    CHECK(i < sizeof(observed) / sizeof(observed[0]));
    observed[i] = (struct observed_allocation){pointer, bytes};
    observed_retained += bytes;
    if (observed_retained > observed_peak)
        observed_peak = observed_retained;
    return pointer;
}

static void observed_free(void *pointer)
{
    if (pointer == NULL)
        return;
    size_t i;
    for (i = 0; i < sizeof(observed) / sizeof(observed[0]); ++i)
        if (observed[i].pointer == pointer)
            break;
    CHECK(i < sizeof(observed) / sizeof(observed[0]));
    observed_retained -= observed[i].bytes;
    observed[i] = (struct observed_allocation){0};
    free(pointer);
}

#define malloc observed_malloc
#define free observed_free
#include "../../platform/native.c"
#undef malloc
#undef free

_Static_assert(sizeof(gs_native_memory_plan_result) == 72, "Goose plan carrier");
_Static_assert(sizeof(gs_native_memory_stats_result) == 80, "Goose stats carrier");

static gs_native_memory_stats_result stats(void)
{
    gs_native_memory_stats_result out = {HEADER(gs_native_memory_stats_result)};
    CHECK(gs_native_memory_stats(&out, NULL) == GS_NATIVE_OK);
    CHECK(out.retained_bytes == observed_retained);
    CHECK(out.peak_bytes == observed_peak);
    CHECK(out.live_bytes <= out.retained_bytes);
    return out;
}

static gs_native_memory_plan_result plan(uint64_t resource_add, uint64_t token_add)
{
    gs_native_memory_plan_result out = {HEADER(gs_native_memory_plan_result)};
    uint64_t calls = allocation_calls;
    CHECK(gs_native_memory_plan(resource_add, token_add, &out, NULL) == GS_NATIVE_OK);
    CHECK(allocation_calls == calls);
    return out;
}

static void unchanged(gs_native_memory_stats_result before)
{
    gs_native_memory_stats_result after = stats();
    CHECK(memcmp(&before, &after, sizeof(before)) == 0);
}

struct foreign_results { int32_t plan_status, stats_status, ceiling_status; };
static void *foreign_owner(void *argument)
{
    struct foreign_results *result = argument;
    gs_native_memory_plan_result p = {HEADER(gs_native_memory_plan_result)};
    gs_native_memory_stats_result s = {HEADER(gs_native_memory_stats_result)};
    gs_native_memory_plan_result p_before = p;
    gs_native_memory_stats_result s_before = s;
    result->plan_status = gs_native_memory_plan(1, 1, &p, NULL);
    result->stats_status = gs_native_memory_stats(&s, NULL);
    result->ceiling_status = gs_native_set_metadata_ceiling(0, NULL);
    CHECK(memcmp(&p, &p_before, sizeof(p)) == 0);
    CHECK(memcmp(&s, &s_before, sizeof(s)) == 0);
    return NULL;
}

int main(void)
{
    gs_native_error error = {0};
    gs_native_handle handles[65] = {0}, out = 0;
    gs_native_cancel_token *token = NULL, *second_token = NULL;
    CHECK(gs_native_init(&error) == GS_NATIVE_OK);
    gs_native_memory_stats_result before = stats();
    CHECK(before.retained_bytes == 0 && before.live_resources == 0 && before.live_tokens == 0);
    CHECK(before.ceiling_bytes == GS_NATIVE_DEFAULT_METADATA_CEILING);
    CHECK(gs_native_cancel_token_required() == sizeof(gs_native_cancel_token));
    gs_native_memory_plan_result empty = plan(0, 0);
    CHECK(empty.retained_bytes == 0 && empty.incremental_peak_bytes == 0 && empty.retained_after_bytes == 0);

    /* Every exact-current header/reserved field is checked without mutation. */
    for (unsigned i = 0; i < 4; ++i) {
        gs_native_memory_plan_result p = {HEADER(gs_native_memory_plan_result)};
        gs_native_memory_stats_result s = {HEADER(gs_native_memory_stats_result)};
        if (i == 0) { --p.struct_size; --s.struct_size; }
        if (i == 1) { ++p.abi_revision; ++s.abi_revision; }
        if (i == 2) { p.reserved[0] = 1; s.reserved[0] = 1; }
        if (i == 3) { p.reserved[1] = 1; s.reserved[1] = 1; }
        gs_native_memory_plan_result p_before = p;
        gs_native_memory_stats_result s_before = s;
        CHECK(gs_native_memory_plan(1, 1, &p, &error) == GS_NATIVE_INVALID);
        CHECK(gs_native_memory_stats(&s, &error) == GS_NATIVE_INVALID);
        CHECK(memcmp(&p, &p_before, sizeof(p)) == 0);
        CHECK(memcmp(&s, &s_before, sizeof(s)) == 0);
    }
    CHECK(gs_native_memory_plan(0, 0, NULL, &error) == GS_NATIVE_INVALID);
    CHECK(gs_native_memory_stats(NULL, &error) == GS_NATIVE_INVALID);
    gs_native_memory_plan_result excessive = empty;
    CHECK(gs_native_memory_plan(UINT64_MAX, 0, &excessive, &error) == GS_NATIVE_EXHAUSTED);
    CHECK(memcmp(&excessive, &empty, sizeof(empty)) == 0);
    CHECK(gs_native_memory_plan(0, UINT64_MAX, &excessive, &error) == GS_NATIVE_EXHAUSTED);
    CHECK(memcmp(&excessive, &empty, sizeof(empty)) == 0);
    unchanged(before);

    gs_native_memory_plan_result first = plan(1, 0);
    uint64_t slot_bytes = sizeof(struct native_resource);
    uint64_t token_bytes = gs_native_cancel_token_required();
    CHECK(first.resource_capacity_after == 16 && first.retained_after_bytes == 16 * slot_bytes);
    CHECK(first.incremental_peak_bytes == first.retained_after_bytes);
    CHECK(gs_native_set_metadata_ceiling(0, &error) == GS_NATIVE_OK);
    before = stats();
    uint64_t calls = allocation_calls;
    CHECK(gs_native_reserve(&out, &error) == GS_NATIVE_EXHAUSTED && out == 0);
    CHECK(gs_native_cancel_token_create(&token, &error) == GS_NATIVE_EXHAUSTED && token == NULL);
    CHECK(allocation_calls == calls && error.platform_code == 0 && error.cleanup_platform_code == 0);
    unchanged(before);
    CHECK(gs_native_set_metadata_ceiling(first.retained_after_bytes - 1, &error) == GS_NATIVE_OK);
    before = stats();
    CHECK(gs_native_reserve(&out, &error) == GS_NATIVE_EXHAUSTED && out == 0);
    unchanged(before);
    CHECK(gs_native_set_metadata_ceiling(first.retained_after_bytes, &error) == GS_NATIVE_OK);
    before = stats();
    reject_allocation = 1;
    CHECK(gs_native_reserve(&out, &error) == GS_NATIVE_NOMEM && out == 0);
    CHECK(error.code == GS_NATIVE_NOMEM && error.platform_code == ENOMEM && error.cleanup_platform_code == 0);
    unchanged(before);
    reject_allocation = 0;
    CHECK(gs_native_reserve(&handles[0], &error) == GS_NATIVE_OK && handles[0] == 1);
    calls = allocation_calls;
    for (size_t i = 1; i < 16; ++i)
        CHECK(gs_native_reserve(&handles[i], &error) == GS_NATIVE_OK);
    CHECK(allocation_calls == calls);
    before = stats();
    CHECK(before.retained_bytes == first.retained_after_bytes && before.live_bytes == 16 * slot_bytes);

    /* Double growth needs old+new, not just the final retained registry. */
    gs_native_memory_plan_result growth = plan(1, 0);
    CHECK(growth.retained_bytes == before.retained_bytes);
    CHECK(growth.resource_capacity_after == 32 && growth.retained_after_bytes == 32 * slot_bytes);
    CHECK(growth.incremental_peak_bytes == 32 * slot_bytes);
    CHECK(gs_native_set_metadata_ceiling(growth.retained_after_bytes, &error) == GS_NATIVE_OK);
    before = stats();
    CHECK(gs_native_reserve(&out, &error) == GS_NATIVE_EXHAUSTED && out == 0);
    unchanged(before);
    uint64_t admitted_peak = growth.retained_bytes + growth.incremental_peak_bytes;
    CHECK(gs_native_set_metadata_ceiling(admitted_peak - 1, &error) == GS_NATIVE_OK);
    before = stats();
    CHECK(gs_native_reserve(&out, &error) == GS_NATIVE_EXHAUSTED && out == 0);
    unchanged(before);
    CHECK(gs_native_set_metadata_ceiling(admitted_peak, &error) == GS_NATIVE_OK);
    before = stats();
    reject_allocation = 1;
    CHECK(gs_native_reserve(&out, &error) == GS_NATIVE_NOMEM && out == 0);
    unchanged(before);
    reject_allocation = 0;
    CHECK(gs_native_reserve(&handles[16], &error) == GS_NATIVE_OK && handles[16] == handles[15] + 1);
    before = stats();
    CHECK(before.retained_bytes == growth.retained_after_bytes && before.peak_bytes == admitted_peak);
    CHECK(before.live_resources == 17 && before.resource_capacity == 32);
    CHECK(gs_native_set_metadata_ceiling(before.retained_bytes - 1, &error) == GS_NATIVE_EXHAUSTED);
    unchanged(before);
    CHECK(gs_native_set_metadata_ceiling(before.retained_bytes, &error) == GS_NATIVE_OK);

    /* Slot churn retains one capacity plateau, never a growing tombstone list. */
    calls = allocation_calls;
    gs_native_handle stale = handles[0];
    gs_native_activate(stale, 123, GS_NATIVE_KIND_FILE);
    for (size_t i = 0; i < 10000; ++i) {
        gs_native_handle previous = handles[0];
        gs_native_forget(previous);
        CHECK(gs_native_reserve(&handles[0], &error) == GS_NATIVE_OK && handles[0] > previous);
    }
    intptr_t ignored;
    CHECK(gs_native_lookup(stale, 0, &ignored, &error) == GS_NATIVE_INVALID);
    CHECK(allocation_calls == calls);
    before = stats();
    CHECK(before.retained_bytes == growth.retained_after_bytes && before.peak_bytes == admitted_peak);

    /* Exact token budget and ENOMEM are independent, unchanged failure paths. */
    gs_native_memory_plan_result token_plan = plan(0, 1);
    CHECK(token_plan.incremental_peak_bytes == token_bytes);
    CHECK(token_plan.retained_after_bytes == before.retained_bytes + token_bytes);
    CHECK(gs_native_set_metadata_ceiling(token_plan.retained_after_bytes - 1, &error) == GS_NATIVE_OK);
    before = stats();
    CHECK(gs_native_cancel_token_create(&token, &error) == GS_NATIVE_EXHAUSTED && token == NULL);
    unchanged(before);
    CHECK(gs_native_set_metadata_ceiling(token_plan.retained_after_bytes, &error) == GS_NATIVE_OK);
    before = stats();
    reject_allocation = 1;
    CHECK(gs_native_cancel_token_create(&token, &error) == GS_NATIVE_NOMEM && token == NULL);
    CHECK(error.platform_code == ENOMEM);
    unchanged(before);
    reject_allocation = 0;
    CHECK(gs_native_cancel_token_create(&token, &error) == GS_NATIVE_OK);
    before = stats();
    CHECK(before.live_tokens == 1 && before.live_bytes == 17 * slot_bytes + token_bytes);
    CHECK(gs_native_cancel_token_create(&second_token, &error) == GS_NATIVE_EXHAUSTED && second_token == NULL);
    unchanged(before);
    CHECK(gs_native_shutdown(&error) == GS_NATIVE_BUSY);
    unchanged(before);
    CHECK(gs_native_cancel_token_destroy(&token, &error) == GS_NATIVE_OK && token == NULL);
    CHECK(stats().retained_bytes == token_plan.retained_after_bytes - token_bytes);
    CHECK(gs_native_cancel_token_create(&token, &error) == GS_NATIVE_OK);
    atomic_store_explicit(&token->generation, UINT64_MAX, memory_order_release);
    uint64_t generation = 77;
    CHECK(gs_native_cancel_reset(token, &generation, &error) == GS_NATIVE_EXHAUSTED);
    CHECK(generation == 77);
    CHECK(gs_native_cancel_generation(token, &generation, &error) == GS_NATIVE_OK && generation == UINT64_MAX);
    gs_native_cancel_request(token, UINT64_MAX);
    uint32_t requested = 0;
    CHECK(gs_native_cancel_poll(token, &requested, &error) == GS_NATIVE_OK && requested == 1);
    CHECK(gs_native_cancel_token_destroy(&token, &error) == GS_NATIVE_OK);

    /* Multi-growth planning includes the final old+new pair and any ordering of
     * tokens and resources. Token-first realizes the planned maximum. */
    gs_native_memory_plan_result multiple = plan(48, 2);
    CHECK(multiple.resource_capacity_after == 128);
    CHECK(multiple.retained_after_bytes == 128 * slot_bytes + 2 * token_bytes);
    CHECK(multiple.incremental_peak_bytes + multiple.retained_bytes == 192 * slot_bytes + 2 * token_bytes);
    CHECK(gs_native_set_metadata_ceiling(multiple.retained_bytes + multiple.incremental_peak_bytes, &error) == GS_NATIVE_OK);
    CHECK(gs_native_cancel_token_create(&token, &error) == GS_NATIVE_OK);
    CHECK(gs_native_cancel_token_create(&second_token, &error) == GS_NATIVE_OK);
    for (size_t i = 17; i < 65; ++i)
        CHECK(gs_native_reserve(&handles[i], &error) == GS_NATIVE_OK);
    before = stats();
    CHECK(before.retained_bytes == multiple.retained_after_bytes);
    CHECK(before.peak_bytes == multiple.retained_bytes + multiple.incremental_peak_bytes);
    CHECK(before.live_resources == 65 && before.live_tokens == 2);

    struct foreign_results foreign = {0};
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, foreign_owner, &foreign) == 0);
    CHECK(pthread_join(thread, NULL) == 0);
    CHECK(foreign.plan_status == GS_NATIVE_WRONG_THREAD && foreign.stats_status == GS_NATIVE_WRONG_THREAD);
    CHECK(foreign.ceiling_status == GS_NATIVE_WRONG_THREAD);
    unchanged(before);

    /* Cleanup makes no allocator calls, even when all new mallocs would fail. */
    calls = allocation_calls;
    reject_allocation = 1;
    CHECK(gs_native_cancel_token_destroy(&token, &error) == GS_NATIVE_OK);
    CHECK(gs_native_cancel_token_destroy(&second_token, &error) == GS_NATIVE_OK);
    for (size_t i = 0; i < 65; ++i)
        gs_native_forget(handles[i]);
    before = stats();
    CHECK(before.live_resources == 0 && before.live_tokens == 0 && before.live_bytes == 0);
    CHECK(before.retained_bytes == 128 * slot_bytes);
    CHECK(gs_native_set_metadata_ceiling(before.retained_bytes, &error) == GS_NATIVE_OK);
    CHECK(gs_native_shutdown(&error) == GS_NATIVE_OK);
    CHECK(observed_retained == 0 && allocation_calls == calls);
    CHECK(gs_native_init(&error) == GS_NATIVE_OK);
    observed_peak = 0;
    before = stats();
    CHECK(before.retained_bytes == 0 && before.peak_bytes == 0 && before.resource_capacity == 0);
    CHECK(before.ceiling_bytes == GS_NATIVE_DEFAULT_METADATA_CEILING);
    reject_allocation = 0;
    CHECK(gs_native_reserve(&out, &error) == GS_NATIVE_OK && out > handles[64]);
    CHECK(gs_native_lookup(stale, 0, &ignored, &error) == GS_NATIVE_INVALID);
    gs_native_forget(out);
    /* Exhaust the synthetic issuance boundary without iterating 2^64 times. */
    next_id = UINT64_MAX - 1;
    CHECK(gs_native_reserve(&out, &error) == GS_NATIVE_OK && out == UINT64_MAX - 1);
    before = stats();
    gs_native_handle exhausted = 0;
    CHECK(gs_native_reserve(&exhausted, &error) == GS_NATIVE_EXHAUSTED && exhausted == 0);
    unchanged(before);
    CHECK(plan(0, 0).incremental_peak_bytes == 0);
    gs_native_forget(out);
    CHECK(gs_native_shutdown(&error) == GS_NATIVE_OK && observed_retained == 0);
    puts("native metadata admission, exact peaks, failure atomicity and cleanup passed");
    return 0;
}
