#ifndef GOOSSQL_ARROW_H
#define GOOSSQL_ARROW_H

#include "goossql_types.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Canonical Apache Arrow C Data Interface, Apache License 2.0.
 * https://arrow.apache.org/docs/format/CDataInterface.html */
#ifndef ARROW_C_DATA_INTERFACE
#define ARROW_C_DATA_INTERFACE
#define ARROW_FLAG_DICTIONARY_ORDERED 1
#define ARROW_FLAG_NULLABLE 2
#define ARROW_FLAG_MAP_KEYS_SORTED 4
struct ArrowSchema {
    const char *format;
    const char *name;
    const char *metadata;
    int64_t flags;
    int64_t n_children;
    struct ArrowSchema **children;
    struct ArrowSchema *dictionary;
    void (*release)(struct ArrowSchema *);
    void *private_data;
};
struct ArrowArray {
    int64_t length;
    int64_t null_count;
    int64_t offset;
    int64_t n_buffers;
    int64_t n_children;
    const void **buffers;
    struct ArrowArray **children;
    struct ArrowArray *dictionary;
    void (*release)(struct ArrowArray *);
    void *private_data;
};
#endif
typedef struct gs_export_memory_statistics {
    uint32_t struct_size, abi_revision;
    uint64_t flags, reserved[2];
    uint64_t retained_bytes, peak_bytes, cap_bytes;
    uint64_t live_schema_nodes, live_array_nodes, export_count;
} gs_export_memory_statistics;

/* Each ROW owns one independent Arrow schema/array pair. Outputs must initially
 * have release=NULL. Move/release by the standard Arrow protocol; every detached
 * child must be released before runtime shutdown. Releases never enter Goose. */
GS_API int32_t gs_step_batch(gs_statement, uint64_t max_rows, uint64_t byte_budget,
                      struct ArrowSchema *, struct ArrowArray *);
GS_API int32_t gs_export_memory_stats(gs_export_memory_statistics *);
GS_API int32_t gs_set_export_limit(uint64_t bytes);

#ifdef __cplusplus
}
#endif
#endif
