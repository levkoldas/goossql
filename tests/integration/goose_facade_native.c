#include "../../include/goossql_arrow.h"
#include "../../include/goossql_types.h"
#include <pthread.h>
#include <stdint.h>
#include <string.h>

struct pair { struct ArrowSchema *schema; struct ArrowArray *array; int32_t result; };

static void *inspect_and_release(void *data)
{
    struct pair *p = data;
    struct ArrowSchema *s = p->schema;
    struct ArrowArray *a = p->array;
    if (s->release == NULL || a->release == NULL) return NULL;
    if (strcmp(s->format, "+s") == 0 && s->n_children == 2 && a->n_children == 2 && a->length == 1) {
        const struct ArrowSchema *key = s->children[0], *name = s->children[1];
        const struct ArrowArray *ids = a->children[0], *strings = a->children[1];
        if (strcmp(key->format, "l") == 0 && strcmp(name->format, "u") == 0 &&
            ids->length == 1 && ids->n_buffers == 2 && strings->length == 1 && strings->n_buffers == 3 &&
            ((const int64_t *)ids->buffers[1])[0] == 1 &&
            ((const int32_t *)strings->buffers[1])[0] == 0 && ((const int32_t *)strings->buffers[1])[1] == 5 &&
            memcmp(strings->buffers[2], "caf\xc3\xa9", 5) == 0)
            p->result = GS_OK;
    }
    s->release(s);
    a->release(a);
    return NULL;
}

int32_t goossql_fixture_verify_and_release(struct ArrowSchema *schema, struct ArrowArray *array)
{
    struct pair p = { schema, array, GS_CORRUPT };
    pthread_t worker;
    if (pthread_create(&worker, NULL, inspect_and_release, &p) != 0) return GS_IO;
    if (pthread_join(worker, NULL) != 0) return GS_IO;
    return p.result;
}
