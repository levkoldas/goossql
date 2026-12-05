#include "goossql.h"

#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define HEADER(type) { .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION }
#define SQL(text) (const uint8_t *)(text), sizeof(text) - 1
#define BYTES(text) {(const uint8_t *)(text), sizeof(text) - 1}

enum { MAX_INPUT = 4096 };
static gs_connection connection;
static gs_statement valid, lookup;

static void close_runtime(void)
{
    assert(gs_finalize(&lookup) == GS_OK && gs_finalize(&valid) == GS_OK);
    assert(gs_close(&connection) == GS_OK && gs_shutdown() == GS_OK);
}

int LLVMFuzzerInitialize(int *argc, char ***argv)
{
    (void)argc;
    (void)argv;
    gs_runtime_options runtime = HEADER(gs_runtime_options);
    gs_open_options options = HEADER(gs_open_options);
    assert(gs_runtime_options_default(&runtime) == GS_OK && gs_init(&runtime) == GS_OK);
    assert(gs_open_options_default(&options) == GS_OK);
    options.flags = GS_OPEN_MEMORY;
    options.execution.work_units = 4000000;
    assert(gs_open(NULL, 0, &options, &connection) == GS_OK);
    assert(gs_prepare(connection, SQL("SELECT JSON_VALID(CAST(? AS TEXT))"), &valid) == GS_OK);
    assert(gs_prepare(connection, SQL("SELECT JSON_TYPE(CAST(:doc AS TEXT),CAST(:path AS TEXT)),"
                                     "JSON_EXISTS(CAST(:doc AS TEXT),CAST(:path AS TEXT))"), &lookup) == GS_OK);
    assert(atexit(close_runtime) == 0);
    return 0;
}

static void error_is(gs_statement statement, int32_t status, uint32_t subcode)
{
    gs_error_details error = HEADER(gs_error_details);
    assert(gs_error_info(statement, &error) == GS_OK && error.category == status && error.subcode == subcode);
}

static bool bind_text(gs_statement statement, uint32_t index, gs_bytes bytes)
{
    const gs_value value = {.descriptor = {.tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY}, .bytes = bytes};
    const int32_t status = gs_bind(statement, index, &value);
    if (status == GS_TYPE) error_is(statement, GS_TYPE, GS_SUBCODE_TYPE_INVALID_UTF8);
    else assert(status == GS_OK);
    return status == GS_OK;
}

static bool pointer_syntax(gs_bytes pointer)
{
    if (pointer.size && pointer.data[0] != '/') return false;
    for (size_t at = 0; at < pointer.size; ++at) {
        if (pointer.data[at] != '~') continue;
        if (++at == pointer.size || (pointer.data[at] != '0' && pointer.data[at] != '1')) return false;
    }
    return true;
}

static const char *fixed_kind(gs_bytes pointer)
{
    /* RFC 6901 has one spelling for each path in this known document:
     * the slash and tilde in member names are escaped, the NUL is a byte. */
    static const struct { gs_bytes pointer; const char *kind; } paths[] = {
        {BYTES(""), "object"}, {BYTES("/a"), "null"},
        {BYTES("/a~1b"), "object"}, {BYTES("/a~1b/~0"), "number"},
        {BYTES("/v"), "array"}, {BYTES("/v/0"), "string"}, {BYTES("/v/1"), "boolean"},
        {BYTES("/é"), "number"}, {BYTES("/\0"), "boolean"},
    };
    for (size_t i = 0; i < sizeof paths / sizeof *paths; ++i)
        if (pointer.size == paths[i].pointer.size && memcmp(pointer.data, paths[i].pointer.data, pointer.size) == 0)
            return paths[i].kind;
    return NULL;
}

static bool boolean(gs_statement statement, uint32_t index)
{
    gs_value value;
    assert(gs_column(statement, index, &value) == GS_OK && value.descriptor.tag == GS_TYPE_BOOLEAN &&
           value.is_null == 0 && (value.integer == 0 || value.integer == 1));
    return value.integer == 1;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    if (!size || size > MAX_INPUT) return -1;
    static const gs_bytes fixed = BYTES("{\"a\":null,\"a/b\":{\"~\":7},\"v\":[\"\",false],\"é\":3,\"\\u0000\":true}");
    const gs_bytes input = {data + 1, size - 1};
    const bool pointer_mode = (data[0] & 1) != 0;
    const gs_bytes document = pointer_mode ? fixed : input;
    const gs_bytes pointer = pointer_mode ? input : (gs_bytes)BYTES("");
    bool valid_document = true;
    if (!pointer_mode) {
        if (!bind_text(valid, 1, document)) return 0;
        const int32_t status = gs_step(valid);
        if (status == GS_LIMIT) {
            assert(gs_reset(valid) == GS_OK);
            return 0;
        }
        assert(status == GS_ROW);
        valid_document = boolean(valid, 0);
        assert(gs_step(valid) == GS_DONE && gs_reset(valid) == GS_OK);
    }
    assert(bind_text(lookup, 1, document));
    if (!bind_text(lookup, 2, pointer)) return 0;
    const int32_t status = gs_step(lookup);
    if (status == GS_LIMIT) {
        /* Lookup validates the document again, including for JSON_EXISTS. */
        assert(!pointer_mode);
    } else if (!valid_document) {
        assert(status == GS_TYPE);
        error_is(lookup, GS_TYPE, GS_SUBCODE_TYPE_INVALID_JSON);
    } else if (pointer_mode && !pointer_syntax(pointer)) {
        assert(status == GS_TYPE);
        error_is(lookup, GS_TYPE, GS_SUBCODE_TYPE_INVALID_JSON_POINTER);
    } else {
        assert(status == GS_ROW);
        gs_value kind;
        assert(gs_column(lookup, 0, &kind) == GS_OK && kind.descriptor.tag == GS_TYPE_TEXT && kind.is_null <= 1);
        assert(boolean(lookup, 1) == !kind.is_null);
        if (pointer_mode) {
            const char *expected = fixed_kind(pointer);
            if (!expected) assert(kind.is_null == 1);
            else assert(kind.is_null == 0 && kind.bytes.data != NULL && kind.bytes.size == strlen(expected) &&
                        memcmp(kind.bytes.data, expected, kind.bytes.size) == 0);
        } else assert(kind.is_null == 0);
        assert(gs_step(lookup) == GS_DONE);
    }
    assert(gs_reset(lookup) == GS_OK);
    return 0;
}
