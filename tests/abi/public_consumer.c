#include "goossql.h"
#include <assert.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define HEADER(type) { .struct_size = sizeof(type), .abi_revision = GS_ABI_REVISION }
#define SQL(text) (const uint8_t *)(text), (uint64_t)(sizeof(text) - 1)

static gs_statement prepare(gs_connection c, const char *sql)
{
    gs_statement s = {0};
    assert(gs_prepare(c, (const uint8_t *)sql, strlen(sql), &s) == GS_OK);
    assert(s.runtime_id != 0 && s.object_id != 0);
    return s;
}
static void command(gs_connection c, const char *sql)
{
    gs_statement s = prepare(c, sql);
    assert(gs_step(s) == GS_DONE);
    assert(gs_finalize(&s) == GS_OK && s.runtime_id == 0 && s.object_id == 0);
}
static void *wrong_thread(void *context)
{
    gs_statement *s = context;
    uint64_t count = UINT64_MAX;
    assert(gs_parameter_count(*s, &count) == GS_MISUSE && count == UINT64_MAX);
    assert(gs_shutdown() == GS_MISUSE);
    return NULL;
}
static void *cancel_thread(void *context)
{
    gs_cancel_token *token = context;
    gs_cancel_request(token, 1);
    return NULL;
}
static void typed_bindings(gs_connection c)
{
    const char *sql[] = {
        "SELECT CAST(:v AS BOOLEAN)", "SELECT CAST(:v AS BIGINT)",
        "SELECT CAST(:v AS DOUBLE)", "SELECT CAST(:v AS DECIMAL(8,2))",
        "SELECT CAST(:v AS TEXT)", "SELECT CAST(:v AS BLOB)",
        "SELECT CAST(:v AS DATE)", "SELECT CAST(:v AS TIMESTAMP)"
    };
    const uint8_t payload[] = {'a', 0, 'z'};
    for (uint16_t tag = GS_TYPE_BOOLEAN; tag <= GS_TYPE_TIMESTAMP; ++tag) {
        gs_statement s = prepare(c, sql[tag - 1]);
        gs_value value = { .descriptor = { .tag = tag } };
        if (tag == GS_TYPE_TEXT) value.descriptor.collation = GS_COLLATION_BINARY;
        if (tag == GS_TYPE_DECIMAL) { value.descriptor.precision = 8; value.descriptor.scale = 2; value.integer = -1234; }
        else if (tag == GS_TYPE_DOUBLE) value.real = 1.25;
        else if (tag == GS_TYPE_TEXT || tag == GS_TYPE_BLOB) value.bytes = (gs_bytes){payload, sizeof payload};
        else value.integer = tag == GS_TYPE_BOOLEAN ? 1 : 0;
        assert(gs_bind(s, 1, &value) == GS_OK);
        assert(gs_step(s) == GS_ROW);
        gs_value result;
        assert(gs_column(s, 0, &result) == GS_OK && result.descriptor.tag == tag && result.is_null == 0);
        if (tag == GS_TYPE_TEXT || tag == GS_TYPE_BLOB)
            assert(result.bytes.size == sizeof payload && memcmp(result.bytes.data, payload, sizeof payload) == 0);
        else if (tag == GS_TYPE_DOUBLE) assert(result.real == 1.25);
        else assert(result.integer == value.integer);
        assert(gs_reset(s) == GS_OK);
        value.is_null = 1; value.integer = 0; value.real = 0; value.bytes = (gs_bytes){0};
        assert(gs_bind(s, 1, &value) == GS_OK && gs_step(s) == GS_ROW);
        assert(gs_column(s, 0, &result) == GS_OK && result.is_null == 1 && result.descriptor.tag == tag);
        assert(gs_finalize(&s) == GS_OK);
    }
}

static void failure(gs_statement s, int32_t status, uint32_t subcode, uint32_t phase, int32_t effect)
{
    gs_error_details details = HEADER(gs_error_details);
    assert(gs_step(s) == status);
    assert(gs_error_info(s, &details) == GS_OK && details.category == status &&
           details.subcode == subcode && details.phase == phase && details.effect == effect);
}
static void scalar(gs_connection c, const char *sql, int64_t expected)
{
    gs_statement s = prepare(c, sql);
    gs_value actual;
    assert(gs_step(s) == GS_ROW && gs_column(s, 0, &actual) == GS_OK);
    assert(actual.descriptor.tag == GS_TYPE_BIGINT && !actual.is_null && actual.integer == expected);
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);
}
static void statement_lifecycle(gs_connection c)
{
    command(c, "CREATE TABLE composite_pk(a BIGINT,b BIGINT,PRIMARY KEY(a,b))");
    gs_statement s = prepare(c, "INSERT INTO composite_pk VALUES(1,1),(1,NULL)");
    failure(s,GS_CONSTRAINT,GS_SUBCODE_CONSTRAINT_NOT_NULL,GS_PHASE_EXECUTE,GS_EFFECT_TRANSACTION_ROLLED_BACK);
    assert(gs_finalize(&s) == GS_OK);
    scalar(c, "SELECT COUNT(*) FROM composite_pk", 0);

    command(c, "CREATE TABLE parent_keys(id BIGINT PRIMARY KEY)");
    command(c, "CREATE TABLE child_keys(id BIGINT PRIMARY KEY,p BIGINT "
               "REFERENCES parent_keys(id) DEFERRABLE INITIALLY DEFERRED)");
    command(c, "BEGIN");
    command(c, "ALTER TABLE parent_keys ADD COLUMN transient_value BIGINT");
    gs_statement transient = prepare(c, "SELECT transient_value FROM parent_keys");
    command(c, "ROLLBACK");
    assert(gs_step(transient) == GS_SCHEMA_CHANGED && gs_finalize(&transient) == GS_OK);

    s = prepare(c, "INSERT INTO parent_keys VALUES(1),(2) RETURNING id");
    gs_value first;
    assert(gs_step(s) == GS_ROW && gs_column(s, 0, &first) == GS_OK && !first.is_null && first.integer == 1);
    assert(gs_reset(s) == GS_OK && gs_finalize(&s) == GS_OK);
    scalar(c, "SELECT SUM(id) FROM parent_keys", 3);

    gs_statement live = prepare(c, "SELECT id FROM parent_keys ORDER BY id");
    assert(gs_step(live) == GS_ROW);
    s = prepare(c, "UPDATE parent_keys SET id=id+2 WHERE id=2");
    failure(s, GS_BUSY, GS_SUBCODE_BUSY_ACTIVE_CURSOR, GS_PHASE_EXECUTE, GS_EFFECT_UNCHANGED);
    assert(gs_finalize(&s) == GS_OK && gs_finalize(&live) == GS_OK);
    command(c, "UPDATE parent_keys SET id=id+2 WHERE id=2");
    scalar(c, "SELECT SUM(id) FROM parent_keys", 5);

    command(c, "BEGIN");
    gs_statement returning = prepare(c, "INSERT INTO child_keys VALUES(1,1),(2,9) RETURNING id");
    assert(gs_step(returning) == GS_ROW);
    s = prepare(c, "COMMIT");
    failure(s, GS_BUSY, GS_SUBCODE_BUSY_ACTIVE_CURSOR, GS_PHASE_EXECUTE, GS_EFFECT_UNCHANGED);
    assert(gs_finalize(&s) == GS_OK);
    assert(gs_reset(returning) == GS_OK && gs_finalize(&returning) == GS_OK);
    s = prepare(c, "COMMIT");
    failure(s, GS_CONSTRAINT, GS_SUBCODE_CONSTRAINT_FOREIGN_KEY, GS_PHASE_COMMIT, GS_EFFECT_TRANSACTION_OPEN);
    assert(gs_finalize(&s) == GS_OK);
    uint32_t state = UINT32_MAX;
    assert(gs_transaction_state(c, &state) == GS_OK && state == GS_STATE_TRANSACTION);
    scalar(c, "SELECT SUM(p) FROM child_keys", 10);
    command(c, "INSERT INTO parent_keys VALUES(9)");
    command(c, "COMMIT");
    scalar(c, "SELECT COUNT(*) FROM child_keys", 2);
}

static void row_ceiling(gs_connection c)
{
    command(c, "CREATE TABLE row_budget(id BIGINT, payload TEXT)");
    uint8_t text[4080]; memset(text, 'x', sizeof text);
    gs_value value = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY },
                       .bytes = {text, 4067} };
    gs_statement seed = prepare(c, "INSERT INTO row_budget VALUES(1,CAST(? AS TEXT)),(2,CAST(? AS TEXT))");
    assert(gs_bind(seed, 1, &value) == GS_OK);
    ++value.bytes.size;
    assert(gs_bind(seed, 2, &value) == GS_OK && gs_step(seed) == GS_DONE && gs_finalize(&seed) == GS_OK);

    gs_execution_options options = HEADER(gs_execution_options);
    assert(gs_execution_options_default(&options) == GS_OK);
    options.row_bytes = options.expression_bytes = 4096;
    gs_statement scan = {0};
    assert(gs_prepare_with_options(c, SQL("SELECT id FROM row_budget"), &options, &scan) == GS_OK);
    for (unsigned run = 0; run < 2; ++run) {
        gs_value id;
        assert(gs_step(scan) == GS_ROW && gs_column(scan, 0, &id) == GS_OK && !id.is_null && id.integer == 1);
        failure(scan, GS_LIMIT, GS_SUBCODE_LIMIT_ROW_BYTES, GS_PHASE_EXECUTE, GS_EFFECT_UNCHANGED);
        gs_error_details error = HEADER(gs_error_details);
        assert(gs_error_info(scan, &error) == GS_OK && error.required_bytes == 4097 && error.available_bytes == 4096);
        assert(error.cleanup_status == GS_OK && gs_reset(scan) == GS_OK);
    }
    for (uint64_t maximum = 1; maximum <= 2; ++maximum) {
        struct ArrowSchema schema = {0};
        struct ArrowArray array = {0};
        if (maximum == 1) {
            assert(gs_step_batch(scan, maximum, 4096, &schema, &array) == GS_ROW && array.length == 1);
            int64_t id = 0;
            memcpy(&id, array.children[0]->buffers[1], sizeof id);
            assert(id == 1);
            schema.release(&schema);
            array.release(&array);
        }
        assert(gs_step_batch(scan, maximum, 4096, &schema, &array) == GS_LIMIT);
        assert(!schema.release && !array.release);
        gs_error_details error = HEADER(gs_error_details);
        assert(gs_error_info(scan, &error) == GS_OK &&
               error.category == GS_LIMIT && error.subcode == GS_SUBCODE_LIMIT_ROW_BYTES &&
               error.required_bytes == 4097 && error.available_bytes == 4096 &&
               error.effect == GS_EFFECT_UNCHANGED && error.cleanup_status == GS_OK);
        gs_statement_counters_info counters = HEADER(gs_statement_counters_info);
        assert(gs_statement_counters(scan, &counters) == GS_OK && counters.rows_emitted == 2 - maximum);
        assert(gs_reset(scan) == GS_OK);
    }
    assert(gs_finalize(&scan) == GS_OK);

    gs_statement projection = {0};
    assert(gs_prepare_with_options(c, SQL("SELECT CAST(? AS TEXT),CAST(? AS TEXT)"), &options, &projection) == GS_OK);
    value.bytes.size = 2037;
    assert(gs_bind(projection, 1, &value) == GS_OK);
    value.bytes.size = 2038;
    assert(gs_bind(projection, 2, &value) == GS_OK);
    gs_value output;
    assert(gs_step(projection) == GS_ROW && gs_column(projection, 1, &output) == GS_OK &&
           !output.is_null && output.bytes.size == 2038 && memcmp(output.bytes.data, text, 2038) == 0);
    assert(gs_step(projection) == GS_DONE && gs_reset(projection) == GS_OK);
    assert(gs_bind(projection, 1, &value) == GS_OK);
    failure(projection, GS_LIMIT, GS_SUBCODE_LIMIT_ROW_BYTES, GS_PHASE_EXECUTE, GS_EFFECT_UNCHANGED);
    gs_error_details error = HEADER(gs_error_details);
    assert(gs_error_info(projection, &error) == GS_OK && error.required_bytes == 4097 && error.available_bytes == 4096);
    assert(error.cleanup_status == GS_OK && gs_finalize(&projection) == GS_OK);

    command(c, "BEGIN");
    command(c, "INSERT INTO row_budget VALUES(9,'earlier')");
    gs_statement returning = {0};
    assert(gs_prepare_with_options(c, SQL("INSERT INTO row_budget VALUES(3,'a'),(4,'b') RETURNING "
                                          "CASE WHEN id=3 THEN 'small' ELSE CAST(? AS TEXT) END"),
                                   &options, &returning) == GS_OK);
    value.bytes.size = sizeof text;
    assert(gs_bind(returning, 1, &value) == GS_OK);
    failure(returning, GS_LIMIT, GS_SUBCODE_LIMIT_ROW_BYTES, GS_PHASE_EXECUTE, GS_EFFECT_STATEMENT_ROLLED_BACK);
    assert(gs_error_info(returning, &error) == GS_OK && error.required_bytes == 4097 && error.available_bytes == 4096);
    assert(error.rollback_status == GS_OK && error.cleanup_status == GS_OK && gs_reset(returning) == GS_OK);
    assert(gs_bind(returning, 1, &value) == GS_OK);
    struct ArrowSchema schema = {0};
    struct ArrowArray array = {0};
    assert(gs_step_batch(returning, 1, 4096, &schema, &array) == GS_LIMIT && !schema.release && !array.release);
    assert(gs_error_info(returning, &error) == GS_OK &&
           error.category == GS_LIMIT && error.phase == GS_PHASE_EXECUTE &&
           error.subcode == GS_SUBCODE_LIMIT_ROW_BYTES && error.effect == GS_EFFECT_STATEMENT_ROLLED_BACK &&
           error.required_bytes == 4097 && error.available_bytes == 4096 &&
           error.rollback_status == GS_OK && error.cleanup_status == GS_OK);
    assert(gs_finalize(&returning) == GS_OK);
    uint32_t state = UINT32_MAX;
    assert(gs_transaction_state(c, &state) == GS_OK && state == GS_STATE_TRANSACTION);
    scalar(c, "SELECT SUM(id) FROM row_budget", 12);
    command(c, "COMMIT");
    scalar(c, "SELECT COUNT(*) FROM row_budget", 3);
}

static void recursion_limits(gs_connection c)
{
    const char chain[] = "WITH RECURSIVE walk(n) AS (SELECT 1 UNION ALL "
                         "SELECT n+1 FROM walk WHERE n<3) SELECT n FROM walk";
    gs_execution_options options = HEADER(gs_execution_options);
    assert(gs_execution_options_default(&options) == GS_OK);
    options.recursive_rows = options.recursive_iterations = 3;
    gs_statement s = {0};
    assert(gs_prepare_with_options(c, SQL(chain), &options, &s) == GS_OK);
    for (int64_t wanted = 1; wanted <= 3; ++wanted) {
        gs_value value;
        assert(gs_step(s) == GS_ROW && gs_column(s, 0, &value) == GS_OK &&
               value.descriptor.tag == GS_TYPE_BIGINT && !value.is_null && value.integer == wanted);
    }
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);

    for (unsigned limit = 0; limit < 4; ++limit) {
        options.recursive_rows = limit == 0 ? 0 : limit == 1 ? 2 : 3;
        options.recursive_iterations = limit == 2 ? 2 : 3;
        options.execution_nesting = limit == 3 ? 1 : 128;
        assert(gs_prepare_with_options(c, SQL(chain), &options, &s) == GS_OK);
        for (unsigned repeat = 0; repeat < 2; ++repeat) {
            failure(s, GS_LIMIT, GS_SUBCODE_LIMIT_RECURSION, GS_PHASE_EXECUTE, GS_EFFECT_UNCHANGED);
            gs_error_details details = HEADER(gs_error_details);
            assert(gs_error_info(s, &details) == GS_OK && details.cleanup_status == GS_OK &&
                   details.required_bytes == 0 && details.available_bytes == 0);
            gs_statement_counters_info counters = HEADER(gs_statement_counters_info);
            assert(gs_statement_counters(s, &counters) == GS_OK && counters.rows_emitted == 0);
            assert(gs_reset(s) == GS_OK);
        }
        assert(gs_finalize(&s) == GS_OK);
    }
    scalar(c, "SELECT 42", 42);
}

static void decimal_division_hint(gs_connection c)
{
    const char hint[] = "Use DECIMAL_DIV(a,b,literal_scale) for DECIMAL division";
    gs_statement s = {0};
    assert(gs_prepare(c, SQL("SELECT CAST(1 AS DECIMAL(9,2)) / 2.0"), &s) == GS_UNSUPPORTED && s.object_id == 0);
    gs_error_details error = HEADER(gs_error_details);
    assert(gs_connection_error_info(c, &error) == GS_OK && error.category == GS_UNSUPPORTED &&
           error.phase == GS_PHASE_PREPARE && error.subcode == GS_SUBCODE_DECIMAL_DIVISION);
    uint64_t bytes = 0;
    uint8_t actual[sizeof hint - 1];
    assert(gs_connection_error_message_copy(c, NULL, 0, &bytes) == GS_OK && bytes == sizeof actual);
    assert(gs_connection_error_message_copy(c, actual, bytes, &bytes) == GS_OK &&
           bytes == sizeof actual && memcmp(actual, hint, sizeof actual) == 0);

    assert(gs_prepare(c, SQL("SELECT 1.0 % 2.0"), &s) == GS_UNSUPPORTED && s.object_id == 0);
    assert(gs_connection_error_info(c, &error) == GS_OK && error.phase == GS_PHASE_PREPARE && error.subcode == 0);
}


static void window_parameters(gs_connection c)
{
    command(c, "CREATE TABLE window_offsets(n BIGINT)");
    command(c, "INSERT INTO window_offsets VALUES (3),(1),(2)");
    gs_statement s = prepare(c, "SELECT n,"
        "SUM(n) OVER(ORDER BY n ROWS BETWEEN :history PRECEDING AND :future FOLLOWING),"
        "LAG(n,:look,99) OVER(ORDER BY n ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING),"
        "LEAD(n,:lead,99) OVER(ORDER BY n ROWS CURRENT ROW)"
        " FROM window_offsets ORDER BY n");
    for (uint32_t bad = 1; bad <= 4; ++bad) {
        for (int nil = 0; nil <= 1; ++nil) {
            for (uint32_t slot = 1; slot <= 4; ++slot) {
                gs_type type;
                assert(gs_parameter_type(s, slot, &type) == GS_OK && type.tag == GS_TYPE_BIGINT);
                const gs_value value = { .descriptor = type, .integer = bad == slot && !nil ? -1 : 0,
                                         .is_null = bad == slot && nil };
                assert(gs_bind(s, slot, &value) == GS_OK);
            }
            failure(s, GS_RANGE, 0, GS_PHASE_EXECUTE, GS_EFFECT_UNCHANGED);
            gs_statement_counters_info counters = HEADER(gs_statement_counters_info);
            assert(gs_statement_counters(s, &counters) == GS_OK && counters.rows_scanned == 0 && counters.rows_emitted == 0);
            assert(gs_reset(s) == GS_OK);
        }
    }
    const int64_t options[][4] = { {INT64_MAX,0,1,1}, {0,INT64_MAX,INT64_MAX,0} };
    const int64_t answers[][3][4] = { {{1,1,99,2},{2,3,1,3},{3,6,2,99}}, {{1,6,99,1},{2,5,99,2},{3,3,99,3}} };
    for (size_t arm = 0; arm < sizeof options / sizeof options[0]; ++arm) {
        for (uint32_t slot = 1; slot <= 4; ++slot) {
            const gs_value value = { .descriptor = { .tag = GS_TYPE_BIGINT }, .integer = options[arm][slot - 1] };
            assert(gs_bind(s, slot, &value) == GS_OK);
        }
        for (size_t row = 0; row < 3; ++row) {
            assert(gs_step(s) == GS_ROW);
            for (uint32_t col = 0; col < 4; ++col) {
                gs_value value;
                assert(gs_column(s, col, &value) == GS_OK && value.descriptor.tag == GS_TYPE_BIGINT &&
                       !value.is_null && value.integer == answers[arm][row][col]);
            }
        }
        assert(gs_step(s) == GS_DONE && gs_reset(s) == GS_OK);
    }
    assert(gs_finalize(&s) == GS_OK);
}


int main(void)
{
    uint32_t abi = 0;
    assert(gs_version_info(&abi, 0, NULL) == GS_OK && abi == GS_ABI_REVISION);
    gs_version_details version = HEADER(gs_version_details);
    assert(gs_version_info(&abi, sizeof version - 1, &version) == GS_MISUSE && abi == GS_ABI_REVISION && version.api_revision == 0);
    assert(gs_version_info(&abi, sizeof version, NULL) == GS_MISUSE);
    version.abi_revision = abi - 1;
    assert(gs_version_info(&abi, sizeof version, &version) == GS_MISUSE && version.abi_revision == abi - 1);
    version.abi_revision = abi;
    assert(gs_version_info(&abi, sizeof version, &version) == GS_OK && version.api_revision == GS_API_REVISION);
    assert(version.abi_revision == abi && version.format_revision == 1 && version.sql_revision == 1 &&
           version.catalog_revision == 1 && version.key_revision == 1 && version.statistics_revision == 2);
    assert(version.registry_bytes == 22736 && version.compiler_revision.size > 6 &&
           memcmp(version.compiler_revision.data, "goose ", 6) == 0);
    assert(memcmp(version.build_sha256, (uint8_t[32]){0}, 32) != 0);
    gs_runtime_options runtime = HEADER(gs_runtime_options);
    assert(gs_runtime_options_default(&runtime) == GS_OK);
    gs_runtime_options bad_runtime = runtime; bad_runtime.reserved[1] = 1;
    assert(gs_init(&bad_runtime) == GS_MISUSE);
    assert(gs_init(&runtime) == GS_OK && gs_init(&runtime) == GS_MISUSE);
    gs_capability_info caps = HEADER(gs_capability_info);
    assert(gs_capabilities(&caps) == GS_OK);
    assert((caps.qualified_primitives & caps.implemented_primitives) == caps.qualified_primitives);
    assert(caps.platform != 1 || (caps.qualified_durable == 1 && caps.qualified_primitives == caps.implemented_primitives));
    assert(version.platform == caps.platform && version.qualified_durable == caps.qualified_durable &&
           version.qualified_primitives == caps.qualified_primitives);
    gs_open_options options = HEADER(gs_open_options);
    assert(gs_open_options_default(&options) == GS_OK);
    options.flags = GS_OPEN_MEMORY;
    gs_connection first = {0}, second = {0};
    gs_open_options invalid = options; invalid.abi_revision += 1;
    assert(gs_open(NULL, 0, &invalid, &first) == GS_MISUSE && first.object_id == 0);
    invalid = options; invalid.execution.reserved[0] = 1;
    assert(gs_open(NULL, 0, &invalid, &first) == GS_MISUSE && first.object_id == 0);
    assert(gs_open(NULL, UINT64_MAX, &options, &first) == GS_MISUSE);
    assert(gs_open(NULL, 0, &options, &first) == GS_OK);
    assert(gs_open(NULL, 0, &options, &second) == GS_OK);
    assert(first.object_id != second.object_id);
    assert(gs_shutdown() == GS_BUSY);
    gs_statement s = prepare(first, "SELECT CAST(:value AS TEXT) AS result");
    uint64_t count = 0;
    assert(gs_parameter_count(s, &count) == GS_OK && count == 1);
    assert(gs_column_count(s, &count) == GS_OK && count == 1);
    uint64_t required = 0;
    assert(gs_parameter_name(s, 1, NULL, 0, &required) == GS_OK && required == 5);
    uint8_t name[5];
    assert(gs_parameter_name(s, 1, name, sizeof name, &required) == GS_OK && memcmp(name, "value", 5) == 0);
    assert(gs_parameter_name(s, 1, name, sizeof name - 1, &required) == GS_MISUSE);
    gs_type descriptor;
    assert(gs_parameter_type(s, 1, &descriptor) == GS_OK && descriptor.tag == GS_TYPE_TEXT);
    assert(gs_column_type(s, 0, &descriptor) == GS_OK && descriptor.tag == GS_TYPE_TEXT);
    uint8_t source[] = "owned";
    gs_value value = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY },
        .bytes = {source, sizeof source - 1} };
    assert(gs_bind(s, 1, &value) == GS_OK);
    memset(source, 'x', sizeof source - 1);
    pthread_t thread;
    assert(pthread_create(&thread, NULL, wrong_thread, &s) == 0 && pthread_join(thread, NULL) == 0);
    assert(gs_step(s) == GS_ROW);
    /* One live statement: flipping an object bit can only name an
     * unissued token or a different kind. Neither may touch this row. */
    for (unsigned bit = 0; bit < 64; ++bit) {
        const uint64_t mask = UINT64_C(1) << bit;
        gs_statement forged[] = {
            {s.runtime_id ^ mask, s.object_id},
            {s.runtime_id, s.object_id ^ mask}
        };
        for (unsigned i = 0; i < sizeof forged / sizeof *forged; ++i) {
            uint8_t blocked = 7;
            uint64_t needed = UINT64_MAX;
            assert(gs_column_copy(forged[i], 0, &blocked, 1, &needed) == GS_MISUSE &&
                   blocked == 7 && needed == UINT64_MAX);
            assert(gs_reset(forged[i]) == GS_MISUSE && gs_finalize(&forged[i]) == GS_MISUSE);
        }
    }
    gs_connection statement_as_connection = {s.runtime_id, s.object_id};
    assert(gs_close(&statement_as_connection) == GS_MISUSE);
    gs_value result;
    assert(gs_column(s, 0, &result) == GS_OK && result.bytes.size == 5 && memcmp(result.bytes.data, "owned", 5) == 0);
    uint8_t copy[5];
    assert(gs_column_copy(s, 0, copy, sizeof copy, &required) == GS_OK && required == 5);
    assert(gs_bind(s, 1, &value) == GS_BUSY);
    assert(gs_reset(s) == GS_OK && memcmp(copy, "owned", 5) == 0);
    assert(gs_clear_bindings(s) == GS_OK);
    assert(gs_step(s) == GS_MISUSE);
    assert(gs_finalize(&s) == GS_OK);
    s = prepare(first, "SELECT 1");
    gs_statement stale = s;
    assert(gs_close(&first) == GS_BUSY);
    assert(gs_finalize(&s) == GS_OK && s.object_id == 0);
    gs_statement successor = prepare(first, "SELECT 41");
    assert(gs_step(stale) == GS_MISUSE && gs_finalize(&stale) == GS_MISUSE);
    gs_value successor_value;
    assert(gs_step(successor) == GS_ROW && gs_column(successor, 0, &successor_value) == GS_OK &&
           !successor_value.is_null && successor_value.integer == 41);
    assert(gs_finalize(&successor) == GS_OK);
    gs_statement wrong_kind = {first.runtime_id, first.object_id};
    assert(gs_step(wrong_kind) == GS_MISUSE);
    s = (gs_statement){0};
    assert(gs_prepare(first, NULL, 1, &s) == GS_MISUSE);
    assert(gs_prepare(first, (const uint8_t *)"x", UINT64_MAX, &s) == GS_MISUSE);
    typed_bindings(first);
    statement_lifecycle(first);
    row_ceiling(first);
    recursion_limits(first);
    decimal_division_hint(first);
    window_parameters(first);
    command(first, "CREATE TABLE items (id BIGINT PRIMARY KEY, text_value TEXT)");
    command(first, "INSERT INTO items VALUES (1, 'one'), (2, 'two')");
    s = prepare(first, "SELECT COUNT(*) FROM items");
    assert(gs_step(s) == GS_ROW && gs_column(s, 0, &result) == GS_OK && result.integer == 2);
    assert(gs_step(s) == GS_DONE && gs_step(s) == GS_MISUSE && gs_finalize(&s) == GS_OK);
    gs_cancel_token *token = NULL;
    assert(gs_cancel_token_create(&token) == GS_OK && gs_cancel_generation(token) == 1);
    assert(pthread_create(&thread, NULL, cancel_thread, token) == 0 && pthread_join(thread, NULL) == 0);
    uint64_t generation = 0;
    assert(gs_cancel_reset(token, &generation) == GS_OK && generation == 2);
    gs_cancel_request(token, 1);
    assert(gs_cancel_generation(token) == 2);
    assert(gs_cancel_token_destroy(&token) == GS_OK && token == NULL);
    gs_connection old = first;
    assert(gs_close(&first) == GS_OK && first.object_id == 0);
    assert(gs_close(&old) == GS_MISUSE);
    assert(gs_close(&second) == GS_OK && gs_shutdown() == GS_OK);
    assert(gs_init(&runtime) == GS_MISUSE);
    puts("independent stable C boundary consumer passed");
    return 0;
}
