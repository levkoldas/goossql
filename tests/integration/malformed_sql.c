#include "goossql.h"

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define HEADER(type) .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION
#define BYTES(text) (const uint8_t *)(text), sizeof(text) - 1
enum { QUERY_MEMORY_DOMAIN = 2 };

static gs_error_details reject(gs_connection connection, const uint8_t *sql, size_t length,
                               const gs_execution_options *options, int32_t expected, const char *label, unsigned sample)
{
    gs_statement statement = {0};
    int32_t status = gs_prepare_with_options(connection, sql, length, options, &statement);
    if (status != expected) fprintf(stderr, "%s case %u: expected %d, got %d\n", label, sample, expected, status);
    assert(status == expected && !statement.object_id && !statement.runtime_id);
    gs_error_details info = { HEADER(gs_error_details) };
    assert(gs_connection_error_info(connection, &info) == GS_OK);
    assert(info.category == expected && info.phase == GS_PHASE_PREPARE && info.cleanup_status == GS_OK);
    return info;
}

static int64_t scalar(gs_connection connection, const char *sql, const gs_execution_options *options)
{
    gs_statement statement = {0};
    assert(gs_prepare_with_options(connection, (const uint8_t *)sql, strlen(sql), options, &statement) == GS_OK);
    gs_value value;
    assert(gs_step(statement) == GS_ROW && gs_column(statement, 0, &value) == GS_OK);
    assert(!value.is_null && value.descriptor.tag == GS_TYPE_BIGINT);
    assert(gs_step(statement) == GS_DONE && gs_finalize(&statement) == GS_OK);
    return value.integer;
}

static uint32_t next(uint32_t *seed)
{
    *seed ^= *seed << 13;
    *seed ^= *seed >> 17;
    *seed ^= *seed << 5;
    return *seed;
}

static unsigned malformed_bytes(gs_connection connection, const gs_execution_options *options)
{
    static const char *const prefixes[] = { "SELECT '", "SELECT 7 AS \"", "SELECT 7; --", "SELECT 7 /*" };
    static const char *const suffixes[] = { "'", "\"", "\n", "*/" };
    /* NUL and malformed RFC 3629 sequences have no spelling even inside
     * quoted identifiers, SQL text literals, or comments. */
    static const struct { uint8_t bytes[4]; uint8_t length; } poisons[] = {
        {{0}, 1}, {{0x80}, 1}, {{0xff}, 1}, {{0xc0, 0xaf}, 2}, {{0xe0, 0x80, 0x80}, 3},
        {{0xed, 0xa0, 0x80}, 3}, {{0xf0, 0x80, 0x80, 0x80}, 4}, {{0xf4, 0x90, 0x80, 0x80}, 4},
        {{0xc2}, 1}, {{0xe2, 0x82}, 2}, {{0xf0, 0x9f, 0x92}, 3},
    };
    uint32_t seed = UINT32_C(0x4753514c);
    unsigned sample = 0;
    for (unsigned context = 0; context < sizeof prefixes / sizeof *prefixes; ++context) {
        for (size_t poison = 0; poison < sizeof poisons / sizeof *poisons; ++poison) {
            for (unsigned repeat = 0; repeat < 8; ++repeat) {
                uint8_t sql[80];
                size_t length = strlen(prefixes[context]);
                memcpy(sql, prefixes[context], length);
                const uint32_t padding = next(&seed) % 29;
                for (uint32_t i = 0; i < padding; ++i) sql[length++] = (uint8_t)('a' + next(&seed) % 26);
                const size_t invalid_byte = length;
                memcpy(sql + length, poisons[poison].bytes, poisons[poison].length);
                length += poisons[poison].length;
                const size_t suffix = strlen(suffixes[context]);
                memcpy(sql + length, suffixes[context], suffix);
                const gs_error_details error = reject(connection, sql, length + suffix, options, GS_SYNTAX, "invalid SQL bytes", sample++);
                assert(error.subcode == (poison == 0 ? 0 : GS_SUBCODE_SYNTAX_INVALID_UTF8));
                assert(error.span_start == (int64_t)invalid_byte && error.span_end == (int64_t)invalid_byte + 1);
            }
        }
    }
    return sample;
}

static gs_statement prepare_json(gs_connection connection, const char *sql)
{
    gs_statement s = {0};
    assert(gs_prepare(connection, (const uint8_t *)sql, strlen(sql), &s) == GS_OK);
    return s;
}

static void bind_text(gs_statement s, uint32_t index, const uint8_t *text, size_t length)
{
    gs_value value = {
        .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY },
        .bytes = {text, length}
    };
    assert(gs_bind(s, index, &value) == GS_OK);
}

static void malformed_binding(gs_connection c)
{
    static const uint8_t invalid[] = {0xed, 0xa0, 0x80}; /* UTF-16 surrogate spelling */
    static const uint8_t overlong[] = {0xc0, 0xaf}; /* Overlong U+002F */
    static const uint8_t valid[] = {'a', 0, 0xc3, 0xa9};
    gs_statement s = prepare_json(c, "SELECT CAST(:text AS TEXT)");
    bind_text(s, 1, valid, sizeof valid);
    gs_value value = {.descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY },
                      .bytes = {invalid, sizeof invalid}};
    assert(gs_bind_name(s, BYTES("text"), &value) == GS_TYPE);
    gs_error_details info = { HEADER(gs_error_details) };
    assert(gs_error_info(s, &info) == GS_OK && info.category == GS_TYPE &&
           info.subcode == GS_SUBCODE_TYPE_INVALID_UTF8 && info.phase == GS_PHASE_BIND &&
           info.effect == GS_EFFECT_UNCHANGED && info.cleanup_status == GS_OK);
    value.bytes = (gs_bytes){overlong, sizeof overlong};
    assert(gs_bind(s, 1, &value) == GS_TYPE);
    assert(gs_error_info(s, &info) == GS_OK && info.category == GS_TYPE &&
           info.subcode == GS_SUBCODE_TYPE_INVALID_UTF8 && info.phase == GS_PHASE_BIND &&
           info.effect == GS_EFFECT_UNCHANGED && info.cleanup_status == GS_OK);
    value.descriptor = (gs_type){.tag = GS_TYPE_BLOB};
    assert(gs_bind(s, 1, &value) == GS_TYPE);
    assert(gs_error_info(s, &info) == GS_OK && info.category == GS_TYPE && info.subcode == 0);
    assert(gs_step(s) == GS_ROW && gs_column(s, 0, &value) == GS_OK);
    assert(!value.is_null && value.bytes.size == sizeof valid && memcmp(value.bytes.data, valid, sizeof valid) == 0);
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);
    s = prepare_json(c, "SELECT CAST(? AS BLOB)");
    value = (gs_value){.descriptor = {.tag = GS_TYPE_BLOB}, .bytes = {overlong, sizeof overlong}};
    assert(gs_bind(s, 1, &value) == GS_OK && gs_step(s) == GS_ROW && gs_column(s, 0, &value) == GS_OK);
    assert(!value.is_null && value.bytes.size == sizeof overlong && memcmp(value.bytes.data, overlong, sizeof overlong) == 0);
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);
    puts("public TEXT binding rejects invalid UTF-8 atomically; BLOB and embedded TEXT NUL remain valid");
}

static void step_rejection(gs_statement statement, int32_t expected, uint32_t subcode)
{
    int32_t status = gs_step(statement);
    if (status != expected) fprintf(stderr, "JSON execution: expected %d, got %d\n", expected, status);
    assert(status == expected);
    gs_error_details info = { HEADER(gs_error_details) };
    assert(gs_error_info(statement, &info) == GS_OK && info.category == expected && info.subcode == subcode &&
           info.phase == GS_PHASE_EXECUTE && info.effect == GS_EFFECT_UNCHANGED && info.cleanup_status == GS_OK);
    assert(gs_reset(statement) == GS_OK);
}

static void malformed_cast(gs_connection c)
{
    gs_statement s = prepare_json(c, "SELECT CAST(X'C0AF' AS TEXT)");
    step_rejection(s, GS_TYPE, GS_SUBCODE_TYPE_INVALID_UTF8);
    assert(gs_finalize(&s) == GS_OK);
}

static void json_valid(gs_statement statement, const uint8_t *document, size_t length, int64_t expected)
{
    bind_text(statement, 1, document, length);
    assert(gs_step(statement) == GS_ROW);
    gs_value result;
    assert(gs_column(statement, 0, &result) == GS_OK &&
           result.descriptor.tag == GS_TYPE_BOOLEAN && !result.is_null && result.integer == expected);
    assert(gs_step(statement) == GS_DONE && gs_reset(statement) == GS_OK);
}

static void invalid_document(gs_statement valid, gs_statement query, const uint8_t *document, size_t length)
{
    json_valid(valid, document, length, 0);
    bind_text(query, 1, document, length);
    step_rejection(query, GS_TYPE, GS_SUBCODE_TYPE_INVALID_JSON);
}

static void malformed_json(gs_connection connection)
{
    gs_statement valid = prepare_json(connection, "SELECT JSON_VALID(CAST(? AS TEXT))");
    gs_statement query = prepare_json(connection, "SELECT JSON_QUERY(CAST(? AS TEXT), CAST(? AS TEXT))");
    bind_text(query, 2, BYTES("/selected"));
    /* RFC 8259 plus Goose SQL's exact decoded-name uniqueness and Unicode
     * scalar rules. The error can occur after the requested value. */
    static const char *const invalid[] = {
        "", " \r\n\t", "{} []", "[0,]", "{\"x\":1,}", "[01]", "[-1.]",
        "[1e+]", "[Infinity]", "[NaN]", "\"\\x00\"", "\"\\uDC00\"",
        "\"\\uD800\\u0041\"", "{\"selected\":42,\"a\":1,\"\\u0061\":2}",
        "{\"selected\":42,\"a/b\":1,\"a\\/b\":2}", "{\"selected\":42,\"later\":[false,]}"
    };
    for (size_t i = 0; i < sizeof invalid / sizeof *invalid; ++i)
        invalid_document(valid, query, (const uint8_t *)invalid[i], strlen(invalid[i]));
    for (uint8_t control = 0; control < 32; ++control) {
        const uint8_t document[] = {'[', '"', 'x', control, 'y', '"', ']'};
        invalid_document(valid, query, document, sizeof document);
    }

    /* RFC 6901 escape errors must be detected even after a missing token. */
    static const char *const pointers[] = {"#/", "selected", "/~", "/~2", "/missing/~x"};
    bind_text(query, 1, BYTES("{\"selected\":42}"));
    for (size_t i = 0; i < sizeof pointers / sizeof *pointers; ++i) {
        bind_text(query, 2, (const uint8_t *)pointers[i], strlen(pointers[i]));
        step_rejection(query, GS_TYPE, GS_SUBCODE_TYPE_INVALID_JSON_POINTER);
    }
    bind_text(query, 1, BYTES("{\"\\u0000\":1e+02,\"~1\":null}"));
    bind_text(query, 2, BYTES("/\0"));
    assert(gs_step(query) == GS_ROW);
    gs_value fragment;
    assert(gs_column(query, 0, &fragment) == GS_OK && !fragment.is_null &&
           fragment.descriptor.tag == GS_TYPE_TEXT && fragment.bytes.size == 5 &&
           memcmp(fragment.bytes.data, "1e+02", 5) == 0);
    assert(gs_step(query) == GS_DONE && gs_finalize(&query) == GS_OK);

    /* Maximum container nesting accepts a leaf; one additional container
     * reports LIMIT even from JSON_VALID, which only masks syntax errors. */
    uint8_t nested[515];
    memset(nested, '[', 257); nested[257] = '0'; memset(nested + 258, ']', 257);
    json_valid(valid, nested + 1, sizeof nested - 2, 1);
    bind_text(valid, 1, nested, sizeof nested);
    step_rejection(valid, GS_LIMIT, 0);
    json_valid(valid, BYTES("{\"a\":1,\"A\":2}"), 1);
    assert(gs_finalize(&valid) == GS_OK);
    puts("public malformed JSON: syntax, decoded names, 32 raw controls, pointers and exact nesting passed");
}

static void execute_sql(gs_connection c, const char *sql)
{
    gs_statement s = prepare_json(c, sql);
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);
}

static void json_subcodes(gs_connection c, const gs_execution_options *options)
{
    const struct { const char *sql; uint32_t subcode; } queries[] = {
        {"SELECT JSON_VALUE_BIGINT('\"1\"','')", GS_SUBCODE_TYPE_JSON_KIND},
        {"SELECT JSON_VALUE_DECIMAL('{\"a\":1,\"a\":2}','/a',4,2)", GS_SUBCODE_TYPE_INVALID_JSON},
        {"SELECT JSON_VALUE_DOUBLE('13','/~2')", GS_SUBCODE_TYPE_INVALID_JSON_POINTER},
        {"SELECT (SELECT JSON_VALUE_TEXT('bad',''))", GS_SUBCODE_TYPE_INVALID_JSON},
    };
    for (size_t i = 0; i < sizeof queries / sizeof *queries; ++i) {
        gs_statement s = prepare_json(c, queries[i].sql);
        step_rejection(s, GS_TYPE, queries[i].subcode);
        assert(gs_finalize(&s) == GS_OK);
    }
    const uint8_t bad_default[] = "CREATE TABLE bad_default(v BIGINT DEFAULT JSON_VALUE_BIGINT('bad',''))";
    assert(reject(c, bad_default, sizeof bad_default - 1, options, GS_TYPE, "invalid JSON default", 0).subcode ==
           GS_SUBCODE_TYPE_INVALID_JSON);
    execute_sql(c, "CREATE TABLE generated_docs(doc TEXT,v BIGINT GENERATED ALWAYS AS (JSON_VALUE_BIGINT(doc,'/n')) STORED)");
    execute_sql(c, "CREATE TABLE indexed_docs(doc TEXT)");
    execute_sql(c, "CREATE INDEX indexed_number ON indexed_docs(JSON_VALUE_BIGINT(doc,'/n'))");
    execute_sql(c, "CREATE TABLE triggered_docs(doc TEXT)");
    execute_sql(c, "CREATE TABLE trigger_audit(n BIGINT)");
    execute_sql(c, "CREATE TRIGGER json_probe AFTER INSERT ON triggered_docs FOR EACH ROW "
                   "WHEN (JSON_EXISTS(NEW.doc,'/~2')) BEGIN INSERT INTO trigger_audit VALUES(1); END");
    const struct { const char *sql; const char *remaining; uint32_t subcode; } writes[] = {
        {"INSERT INTO generated_docs VALUES('{\"n\":7}'),('{\"n\":1,\"n\":2}') RETURNING v",
         "SELECT COUNT(*) FROM generated_docs", GS_SUBCODE_TYPE_INVALID_JSON},
        {"INSERT INTO indexed_docs VALUES('{\"n\":7}'),('bad') RETURNING doc",
         "SELECT COUNT(*) FROM indexed_docs", GS_SUBCODE_TYPE_INVALID_JSON},
        {"INSERT INTO triggered_docs VALUES('{}') RETURNING doc",
         "SELECT COUNT(*) FROM triggered_docs", GS_SUBCODE_TYPE_INVALID_JSON_POINTER},
    };
    for (size_t i = 0; i < sizeof writes / sizeof *writes; ++i) {
        gs_statement s = prepare_json(c, writes[i].sql);
        assert(gs_step(s) == GS_TYPE); /* No RETURNING row from a rejected write. */
        gs_error_details info = { HEADER(gs_error_details) };
        assert(gs_error_info(s, &info) == GS_OK && info.category == GS_TYPE && info.subcode == writes[i].subcode &&
               info.effect == GS_EFFECT_TRANSACTION_ROLLED_BACK && info.cleanup_status == GS_OK);
        assert(gs_finalize(&s) == GS_OK && scalar(c, writes[i].remaining, options) == 0);
    }
    assert(scalar(c, "SELECT COUNT(*) FROM trigger_audit", options) == 0);
    puts("JSON diagnostic subcodes preserved through scalar, nested, DEFAULT, generated, index and trigger paths");
}

static void json_generated_budget(gs_connection connection, const uint8_t *document, size_t length,
                                  uint64_t ceiling, int constrained)
{
    gs_statement statement = prepare_json(connection,
        "CREATE TABLE docs(id BIGINT PRIMARY KEY, doc TEXT, "
        "valid BOOLEAN GENERATED ALWAYS AS (JSON_VALID(doc)) STORED)");
    assert(gs_step(statement) == GS_DONE && gs_finalize(&statement) == GS_OK);
    statement = prepare_json(connection, "INSERT INTO docs(id,doc) VALUES (1,'[]'),(2,CAST(? AS TEXT))");
    gs_execution_options options = { HEADER(gs_execution_options) };
    assert(gs_execution_options_default(&options) == GS_OK);
    bind_text(statement, 1, document, length);
    gs_memory_statistics before = { HEADER(gs_memory_statistics) };
    assert(gs_memory_stats(connection, &before) == GS_OK);
    assert(gs_step(statement) == (constrained ? GS_LIMIT : GS_DONE));
    if (constrained) {
        gs_error_details error = { HEADER(gs_error_details) };
        assert(gs_error_info(statement, &error) == GS_OK && error.category == GS_LIMIT &&
               error.subcode == GS_SUBCODE_LIMIT_QUERY_MEMORY &&
               error.phase == GS_PHASE_EXECUTE && error.effect == GS_EFFECT_TRANSACTION_ROLLED_BACK &&
               error.object_id != 0 && error.cleanup_status == GS_OK);
    }
    gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
    assert(gs_statement_counters(statement, &counters) == GS_OK);
    assert(counters.spill_bytes_written == 0 && counters.spill_bytes_read == 0);
    if (constrained) {
        /* The statement's delta excludes capacity already retained on entry. */
        assert(counters.peak_retained_bytes <= ceiling &&
               counters.peak_retained_bytes + before.retained_bytes[QUERY_MEMORY_DOMAIN] > ceiling - 4096);
    } else {
        assert(counters.peak_retained_bytes > ceiling);
    }
    assert(gs_finalize(&statement) == GS_OK);
    assert(scalar(connection, "SELECT COUNT(*) FROM docs", &options) == (constrained ? 0 : 2));
    statement = prepare_json(connection, "INSERT INTO docs(id,doc) VALUES (3,'[]')");
    assert(gs_step(statement) == GS_DONE && gs_finalize(&statement) == GS_OK);
    assert(scalar(connection, "SELECT COUNT(*) FROM docs WHERE valid", &options) == (constrained ? 1 : 3));
}

static void json_budget(void)
{
    /* 32767 values fit the default VM byte arena but exceed 2 MiB of JSON nodes. */
    static uint8_t document[65535];
    document[0] = '[';
    for (size_t i = 1; i < sizeof document; i += 2) {
        document[i] = '0';
        document[i + 1] = ',';
    }
    document[sizeof document - 1] = ']';
    const uint64_t ceiling = UINT64_C(2097152);
    gs_open_options options = { HEADER(gs_open_options) };
    assert(gs_open_options_default(&options) == GS_OK);
    options.flags = GS_OPEN_MEMORY;
    for (unsigned constrained = 0; constrained < 2; ++constrained) {
        if (constrained) options.limits.query_bytes = ceiling;
        gs_connection c = {0};
        assert(gs_open(NULL, 0, &options, &c) == GS_OK);
        gs_statement s = prepare_json(c, "SELECT JSON_VALID(CAST(? AS TEXT))");
        bind_text(s, 1, document, sizeof document);
        if (constrained) {
            assert(gs_step(s) == GS_LIMIT);
            gs_error_details error = { HEADER(gs_error_details) };
            assert(gs_error_info(s, &error) == GS_OK && error.effect == GS_EFFECT_UNCHANGED &&
                   error.category == GS_LIMIT && error.subcode == GS_SUBCODE_LIMIT_QUERY_MEMORY &&
                   error.cleanup_status == GS_OK);
        } else {
            assert(gs_step(s) == GS_ROW);
            gs_value valid;
            assert(gs_column(s, 0, &valid) == GS_OK && !valid.is_null &&
                   valid.descriptor.tag == GS_TYPE_BOOLEAN && valid.integer == 1);
            assert(gs_step(s) == GS_DONE);
        }
        gs_statement_counters_info counters = { HEADER(gs_statement_counters_info) };
        assert(gs_statement_counters(s, &counters) == GS_OK);
        assert(counters.spill_bytes_written == 0 && counters.spill_bytes_read == 0);
        assert(constrained ? counters.peak_retained_bytes <= ceiling : counters.peak_retained_bytes > ceiling);
        assert(gs_reset(s) == GS_OK);
        json_valid(s, BYTES("[]"), 1);
        assert(gs_finalize(&s) == GS_OK);
        json_generated_budget(c, document, sizeof document, ceiling, (int)constrained);
        gs_memory_statistics stats = { HEADER(gs_memory_statistics) };
        assert(gs_memory_stats(c, &stats) == GS_OK);
        assert(stats.live_bytes[QUERY_MEMORY_DOMAIN] == 0);
        if (constrained) assert(stats.retained_bytes[QUERY_MEMORY_DOMAIN] <= ceiling);
        for (size_t i = 0; i < sizeof stats.pending_bytes / sizeof *stats.pending_bytes; ++i)
            assert(stats.pending_bytes[i] == 0 && stats.grants[i] == 0);
        assert(gs_close(&c) == GS_OK);
    }
    // Supply the same document and work cap to an ordinary TEXT expression
    // and to the JSON parser. The refusal must come from validation, not
    // binding or decoding the input, and must never become BOOLEAN FALSE.
    char object[4096] = "{";
    size_t used = 1;
    for (unsigned i = 0; i < 400; ++i) {
        const int wrote = snprintf(object + used, sizeof object - used, "%s\"n%03u\":0", i ? "," : "", i);
        assert(wrote > 0 && (size_t)wrote < sizeof object - used);
        used += (size_t)wrote;
    }
    object[used++] = '}';
    gs_connection work = {0};
    gs_open_options work_options = { HEADER(gs_open_options) };
    assert(gs_open_options_default(&work_options) == GS_OK);
    work_options.flags = GS_OPEN_MEMORY;
    assert(gs_open(NULL, 0, &work_options, &work) == GS_OK);
    gs_execution_options limited = { HEADER(gs_execution_options) };
    assert(gs_execution_options_default(&limited) == GS_OK);
    limited.work_units = UINT64_C(25000);
    gs_statement s = {0};
    assert(gs_prepare_with_options(work, BYTES("SELECT OCTET_LENGTH(CAST(? AS TEXT))"), &limited, &s) == GS_OK);
    bind_text(s, 1, (const uint8_t *)object, used);
    gs_value length;
    assert(gs_step(s) == GS_ROW && gs_column(s, 0, &length) == GS_OK && !length.is_null &&
           length.descriptor.tag == GS_TYPE_BIGINT && length.integer == (int64_t)used);
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);
    assert(gs_prepare_with_options(work, BYTES("SELECT JSON_VALID(CAST(? AS TEXT))"), &limited, &s) == GS_OK);
    bind_text(s, 1, (const uint8_t *)object, used);
    step_rejection(s, GS_LIMIT, GS_SUBCODE_LIMIT_WORK);
    json_valid(s, BYTES("[]"), 1);
    assert(gs_finalize(&s) == GS_OK);
    s = prepare_json(work, "SELECT JSON_VALID(CAST(? AS TEXT))");
    json_valid(s, (const uint8_t *)object, used, 1);
    assert(gs_finalize(&s) == GS_OK && gs_close(&work) == GS_OK);
    puts("JSON work and memory refusal, cleanup and generated-column rollback passed");
}

static void sort_without_spill(gs_connection connection, const gs_execution_options *defaults)
{
    execute_sql(connection, "CREATE TABLE quota_order(id BIGINT)");
    execute_sql(connection, "INSERT INTO quota_order WITH RECURSIVE n(i) AS "
                            "(SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<180) SELECT i FROM n");
    static const uint8_t sql[] = "SELECT id FROM quota_order ORDER BY -id";
    gs_execution_options limited = *defaults;
    limited.execution_bytes = 4096;
    gs_statement s = {0};
    assert(gs_prepare_with_options(connection, sql, sizeof sql - 1, &limited, &s) == GS_OK);
    step_rejection(s, GS_LIMIT, GS_SUBCODE_LIMIT_QUERY_MEMORY);
    assert(gs_finalize(&s) == GS_OK);

    assert(gs_prepare_with_options(connection, sql, sizeof sql - 1, defaults, &s) == GS_OK);
    for (int64_t expected = 180; expected > 0; --expected) {
        gs_value value;
        assert(gs_step(s) == GS_ROW && gs_column(s, 0, &value) == GS_OK &&
               value.descriptor.tag == GS_TYPE_BIGINT && !value.is_null && value.integer == expected);
    }
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);
}

int main(void)
{
    gs_runtime_options runtime = { HEADER(gs_runtime_options) };
    assert(gs_runtime_options_default(&runtime) == GS_OK && gs_init(&runtime) == GS_OK);
    gs_open_options open = { HEADER(gs_open_options) };
    assert(gs_open_options_default(&open) == GS_OK); open.flags = GS_OPEN_MEMORY;
    gs_connection connection = {0};
    assert(gs_open(NULL, 0, &open, &connection) == GS_OK);
    gs_execution_options defaults = { HEADER(gs_execution_options) };
    assert(gs_execution_options_default(&defaults) == GS_OK);
    const unsigned samples = malformed_bytes(connection, &defaults);

    static const uint8_t sql[] = "SELECT 7";
    gs_execution_options limit = defaults;
    limit.sql_bytes = sizeof sql - 1;
    assert(scalar(connection, (const char *)sql, &limit) == 7);
    --limit.sql_bytes;
    reject(connection, sql, sizeof sql - 1, &limit, GS_LIMIT, "SQL byte boundary", 0);
    limit = defaults; limit.parse_tokens = 3;
    assert(scalar(connection, (const char *)sql, &limit) == 7);
    --limit.parse_tokens;
    reject(connection, sql, sizeof sql - 1, &limit, GS_LIMIT, "SQL token boundary", 0);
    static const uint8_t unclosed[] = "SELECT 7 /*";
    reject(connection, unclosed, sizeof unclosed - 1, &defaults, GS_SYNTAX, "unclosed comment", 0);
    static const uint8_t trailing[] = "SELECT 7; SELECT 8";
    reject(connection, trailing, sizeof trailing - 1, &defaults, GS_SYNTAX, "multiple statements", 0);

    malformed_binding(connection);
    malformed_cast(connection);
    malformed_json(connection);
    json_subcodes(connection, &defaults);
    json_budget();
    sort_without_spill(connection, &defaults);

    uint32_t state = UINT32_MAX;
    assert(gs_transaction_state(connection, &state) == GS_OK && state == GS_STATE_AUTOCOMMIT);
    gs_memory_statistics stats = { HEADER(gs_memory_statistics) };
    assert(gs_memory_stats(connection, &stats) == GS_OK);
    for (size_t i = 0; i < sizeof stats.pending_bytes / sizeof *stats.pending_bytes; ++i)
        assert(stats.pending_bytes[i] == 0 && stats.grants[i] == 0);
    assert(scalar(connection, "SELECT 73", &defaults) == 73);
    assert(gs_close(&connection) == GS_OK && gs_shutdown() == GS_OK);
    printf("public malformed SQL: %u seeded UTF-8/NUL cases plus exact byte/token bounds passed\n", samples);
}
