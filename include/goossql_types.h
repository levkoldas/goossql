#ifndef GOOSSQL_TYPES_H
#define GOOSSQL_TYPES_H

#include <stdint.h>

/* Only the documented C boundary is exported by shared SDK builds. Consumers
 * need no import annotation; static linking uses the same declarations. */
#if defined(_WIN32) && defined(GOOSSQL_BUILDING_LIBRARY)
#define GS_API __declspec(dllexport)
#elif !defined(_WIN32) && (defined(__GNUC__) || defined(__clang__))
#define GS_API __attribute__((visibility("default")))
#else
#define GS_API
#endif

#define GS_ABI_REVISION UINT32_C(2)
#define GS_OK INT32_C(0)
#define GS_ROW INT32_C(1)
#define GS_DONE INT32_C(2)
#define GS_SYNTAX INT32_C(1001)
#define GS_UNSUPPORTED INT32_C(1002)
#define GS_NAME INT32_C(1003)
#define GS_TYPE INT32_C(1004)
#define GS_RANGE INT32_C(1005)
#define GS_CONSTRAINT INT32_C(1006)
#define GS_BUSY INT32_C(1007)
#define GS_READ_ONLY INT32_C(1008)
#define GS_SCHEMA_CHANGED INT32_C(1009)
#define GS_CANCELLED INT32_C(1010)
#define GS_LIMIT INT32_C(1011)
#define GS_IO INT32_C(1012)
#define GS_CORRUPT INT32_C(1013)
#define GS_FORMAT_UNSUPPORTED INT32_C(1014)
#define GS_RECOVERY_REQUIRED INT32_C(1015)
#define GS_MISUSE INT32_C(1016)
#define GS_COMMIT_UNKNOWN INT32_C(1017)

/* Subcodes qualify their status category; zero means no finer classification. */
#define GS_SUBCODE_DECIMAL_DIVISION UINT32_C(1) /* GS_UNSUPPORTED, PDF section 10 */
#define GS_SUBCODE_SCALAR_CARDINALITY UINT32_C(1) /* GS_RANGE, PDF section 11 */
#define GS_SUBCODE_DIVIDE_BY_ZERO UINT32_C(2) /* GS_RANGE, PDF section 10 */

#define GS_TYPE_BOOLEAN UINT16_C(1)
#define GS_TYPE_BIGINT UINT16_C(2)
#define GS_TYPE_DOUBLE UINT16_C(3)
#define GS_TYPE_DECIMAL UINT16_C(4)
#define GS_TYPE_TEXT UINT16_C(5)
#define GS_TYPE_BLOB UINT16_C(6)
#define GS_TYPE_DATE UINT16_C(7)
#define GS_TYPE_TIMESTAMP UINT16_C(8)
#define GS_COLLATION_BINARY UINT32_C(1)
#define GS_IMMUTABLE UINT32_C(0)
#define GS_STABLE UINT32_C(1)
#define GS_VOLATILE UINT32_C(2)
#define GS_CALL_ON_NULL UINT32_C(0)
#define GS_STRICT UINT32_C(1)

/* Handles are distinct by-value types. All-zero is null. Fields are reserved. */
typedef struct gs_connection { uint64_t runtime_id, object_id; } gs_connection;
typedef struct gs_statement { uint64_t runtime_id, object_id; } gs_statement;
typedef struct gs_backup_job { uint64_t runtime_id, object_id; } gs_backup_job;
typedef struct gs_function { uint64_t runtime_id, object_id; } gs_function;
typedef struct gs_table_function { uint64_t runtime_id, object_id; } gs_table_function;
typedef struct gs_cancel_token gs_cancel_token;
typedef struct gs_result_builder gs_result_builder;

typedef struct gs_type {
    uint16_t tag;
    uint8_t precision;
    uint8_t scale;
    uint32_t collation;
} gs_type;

typedef struct gs_bytes { const uint8_t *data; uint64_t size; } gs_bytes;
typedef struct gs_i64_view { const int64_t *data; uint64_t size; } gs_i64_view;
typedef struct gs_f64_view { const double *data; uint64_t size; } gs_f64_view;
typedef struct gs_u64_view { const uint64_t *data; uint64_t size; } gs_u64_view;

/* BOOLEAN, BIGINT, DECIMAL coefficient, DATE ordinal and TIMESTAMP use integer.
 * DOUBLE uses real. TEXT/BLOB use bytes. is_null is exactly zero or one.
 * Unused scalar fields and reserved are zero. NULL retains its descriptor.
 * Every pointer is borrowed and accompanied by an explicit element/byte count.
 */
typedef struct gs_value {
    gs_type descriptor;
    uint32_t is_null;
    uint32_t reserved;
    int64_t integer;
    double real;
    gs_bytes bytes;
} gs_value;

typedef struct gs_field {
    gs_type descriptor;
    uint32_t nullable;
    uint32_t reserved;
    gs_bytes name;
} gs_field;

/* Native interchange input, not persisted rows and not Arrow buffers.
 * Integer-family columns have rows int64 elements; DOUBLE has rows doubles.
 * TEXT/BLOB have rows+1 monotone uint64 offsets into bytes, beginning at zero
 * and ending at bytes.size. Unused views are empty. Validity is either empty
 * (all valid) or exactly ceil(rows/8) bytes, LSB-first, one meaning valid;
 * unused high bits are zero. Engine code validates SQL scalar domains.
 */
typedef struct gs_column_view {
    gs_type descriptor;
    gs_i64_view integers;
    gs_f64_view reals;
    gs_bytes bytes;
    gs_u64_view offsets;
    gs_bytes validity;
} gs_column_view;

typedef struct gs_batch_view {
    uint32_t struct_size;
    uint32_t abi_revision;
    uint64_t rows;
    uint64_t column_count;
    const gs_column_view *columns;
} gs_batch_view;

#endif
