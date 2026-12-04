#include "../../platform/native.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <sched.h>

/* No foreign-thread Goose entry. The owner announces real kernel polling;
 * the requester waits until validation has finished and matching is active. */
static pthread_t requester;
static gs_native_cancel_token *active_token;
static uint64_t active_generation;
static atomic_uint_fast64_t polls;
static atomic_int stop;
static atomic_int requested;
static int running;

static void *request(void *unused)
{
    (void)unused;
    while (atomic_load_explicit(&polls, memory_order_acquire) < UINT64_C(3000)) {
        if (atomic_load_explicit(&stop, memory_order_acquire)) return NULL;
        sched_yield();
    }
    gs_native_cancel_request(active_token, active_generation);
    atomic_store_explicit(&requested, 1, memory_order_release);
    return NULL;
}

int32_t gs_test_cancel_start(uint64_t token, uint64_t generation)
{
    if (running) return -1;
    active_token = (gs_native_cancel_token *)(uintptr_t)token;
    active_generation = generation;
    atomic_store(&polls, 0);
    atomic_store(&stop, 0);
    atomic_store(&requested, 0);
    int status = pthread_create(&requester, NULL, request, NULL);
    if (status == 0) running = 1;
    return status;
}

void gs_test_cancel_observe(void)
{
    atomic_fetch_add_explicit(&polls, 1, memory_order_release);
}

int32_t gs_test_cancel_join(void)
{
    if (!running) return -1;
    atomic_store_explicit(&stop, 1, memory_order_release);
    int status = pthread_join(requester, NULL);
    if (status != 0) return -status;
    running = 0;
    return atomic_load_explicit(&requested, memory_order_acquire);
}
