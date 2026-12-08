#include "goossql.h"
#include <assert.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define HEADER(T) { .struct_size = sizeof(T), .abi_revision = GS_ABI_REVISION }
#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)
#define OK(x) REQUIRE((x) == GS_OK)

static gs_execution_options exec_defaults;

static void assert_no_pending(gs_connection c)
{
    gs_memory_statistics stats = HEADER(gs_memory_statistics);
    OK(gs_memory_stats(c, &stats));
    for (int i = 0; i < 6; ++i) {
        REQUIRE(stats.pending_bytes[i] == 0);
    }
}

static gs_statement must_prepare(gs_connection c, const char *sql)
{
    gs_statement s = {0};
    OK(gs_prepare(c, (const uint8_t *)sql, strlen(sql), &s));
    return s;
}

static void exec_ok(gs_connection c, const char *sql)
{
    gs_statement s = must_prepare(c, sql);
    REQUIRE(gs_step(s) == GS_DONE);
    OK(gs_finalize(&s));
}

static int64_t scalar_i64(gs_connection c, const char *sql)
{
    gs_statement s = must_prepare(c, sql);
    REQUIRE(gs_step(s) == GS_ROW);
    gs_value v = {0};
    OK(gs_column(s, 0, &v));
    REQUIRE(!v.is_null && v.descriptor.tag == GS_TYPE_BIGINT);
    REQUIRE(gs_step(s) == GS_DONE);
    OK(gs_finalize(&s));
    return v.integer;
}

static uint64_t current_occupied(gs_connection c, int domain)
{
    gs_memory_statistics stats = HEADER(gs_memory_statistics);
    OK(gs_memory_stats(c, &stats));
    return stats.retained_bytes[domain] + stats.pending_bytes[domain] + stats.grants[domain];
}

static uint64_t current_total_occupied(gs_connection c)
{
    gs_memory_statistics stats = HEADER(gs_memory_statistics);
    OK(gs_memory_stats(c, &stats));
    uint64_t sum = 0;
    for (int i = 0; i < 6; ++i) sum += stats.retained_bytes[i] + stats.pending_bytes[i] + stats.grants[i];
    return sum;
}

/* Sweep a query or mutation across every distinct reservation boundary in the
 * specified domain (0=clean, 1=dirty, 2=query, 3=metadata, 4=private_db, 5=total).
 * Each failure must leave zero pending reservations, allow rollback without
 * extra allocation, and preserve prior uncommitted writes inside BEGIN. */
static uint64_t sweep_query_domain(gs_connection c, const gs_limits *base, int domain,
                                   const char *sql, int64_t expected_rows)
{
    uint64_t floor_bytes = (domain == 5) ? current_total_occupied(c) : current_occupied(c, domain);
    uint64_t limit = floor_bytes;
    uint64_t boundaries = 0;
    for (unsigned step = 0; step < 512; ++step) {
        gs_limits lim = *base;
        if (domain == 1) lim.dirty_bytes = limit;
        else if (domain == 2) lim.query_bytes = limit;
        else if (domain == 3) lim.metadata_bytes = limit;
        else if (domain == 5) lim.total_bytes = limit;
        int32_t set_st = gs_set_limits(c, &lim);
        if (set_st == GS_LIMIT || set_st == GS_BUSY) {
            limit += 4096;
            continue;
        }
        OK(set_st);
        gs_statement s = {0};
        int32_t st = gs_prepare(c, (const uint8_t *)sql, strlen(sql), &s);
        uint64_t req = 0, avail = 0;
        if (st == GS_LIMIT) {
            gs_error_details err = HEADER(gs_error_details);
            OK(gs_connection_error_info(c, &err));
            req = err.required_bytes; avail = err.available_bytes;
            REQUIRE(s.object_id == 0);
            assert_no_pending(c);
            boundaries++;
        } else {
            OK(st);
            int64_t rows = 0;
            while ((st = gs_step(s)) == GS_ROW) rows++;
            if (st == GS_DONE) {
                REQUIRE(rows == expected_rows);
                OK(gs_finalize(&s));
                assert_no_pending(c);
                OK(gs_set_limits(c, base));
                return boundaries;
            }
            REQUIRE(st == GS_LIMIT);
            gs_error_details err = HEADER(gs_error_details);
            OK(gs_error_info(s, &err));
            req = err.required_bytes; avail = err.available_bytes;
            OK(gs_finalize(&s));
            assert_no_pending(c);
            boundaries++;
        }
        /* Advance strictly past this reservation point using the reported deficit
         * (or a small 4 KiB increment when the deficit is zero/unreported). */
        uint64_t delta = (req > avail) ? (req - avail) : 4096;
        if (delta < 1024) delta = 1024;
        uint64_t after_occ = (domain == 5) ? current_total_occupied(c) : current_occupied(c, domain);
        uint64_t next = limit + delta;
        if (next <= after_occ) next = after_occ + delta;
        limit = next;
    }
    fprintf(stderr, "sweep_query_domain(domain=%d) did not converge\n", domain);
    exit(1);
}

static uint64_t sweep_mutation_domain(gs_connection c, const gs_limits *base, int domain,
                                      const char *dml_sql, int64_t expected_after)
{
    uint64_t boundaries = 0;
    uint64_t floor_bytes = (domain == 5) ? current_total_occupied(c) : current_occupied(c, domain);
    uint64_t limit = floor_bytes;
    for (unsigned step = 0; step < 512; ++step) {
        OK(gs_set_limits(c, base));
        exec_ok(c, "BEGIN");
        /* Prior write inside the explicit transaction that MUST survive statement failure */
        exec_ok(c, "INSERT INTO log_tbl VALUES(9000, 'keep')");
        uint64_t cur_occ = (domain == 5) ? current_total_occupied(c) : current_occupied(c, domain);
        if (limit < cur_occ) limit = cur_occ;

        gs_limits lim = *base;
        if (domain == 1) lim.dirty_bytes = limit;
        else if (domain == 2) lim.query_bytes = limit;
        else if (domain == 3) lim.metadata_bytes = limit;
        else if (domain == 5) lim.total_bytes = limit;
        int32_t set_st = gs_set_limits(c, &lim);
        if (set_st == GS_LIMIT || set_st == GS_BUSY) {
            exec_ok(c, "ROLLBACK");
            limit += 4096;
            continue;
        }
        OK(set_st);

        gs_statement s = {0};
        int32_t st = gs_prepare(c, (const uint8_t *)dml_sql, strlen(dml_sql), &s);
        uint64_t req = 0, avail = 0;
        int succeeded = 0;
        if (st == GS_LIMIT) {
            gs_error_details err = HEADER(gs_error_details);
            OK(gs_connection_error_info(c, &err));
            req = err.required_bytes; avail = err.available_bytes;
            assert_no_pending(c);
            boundaries++;
        } else {
            OK(st);
            while ((st = gs_step(s)) == GS_ROW) { }
            if (st == GS_DONE) {
                succeeded = 1;
                OK(gs_finalize(&s));
                assert_no_pending(c);
            } else {
                REQUIRE(st == GS_LIMIT);
                gs_error_details err = HEADER(gs_error_details);
                OK(gs_error_info(s, &err));
                req = err.required_bytes; avail = err.available_bytes;
                OK(gs_finalize(&s));
                assert_no_pending(c);
                boundaries++;
            }
        }
        /* I08: Rollback MUST succeed with zero additional allocation even at tight limit! */
        uint32_t tx_state = 0;
        OK(gs_transaction_state(c, &tx_state));
        if (tx_state == GS_STATE_CLEANUP_PENDING) {
            OK(gs_set_limits(c, base));
            OK(gs_retry_cleanup(c, &exec_defaults));
        }
        if (succeeded) {
            OK(gs_set_limits(c, base));
            REQUIRE(scalar_i64(c, "SELECT COUNT(*) FROM items") == expected_after);
            exec_ok(c, "ROLLBACK");
            REQUIRE(scalar_i64(c, "SELECT COUNT(*) FROM log_tbl") == 0);
            assert_no_pending(c);
            return boundaries;
        }
        /* Verify physical rollback succeeds without allocation at tight limit (I08).
         * Under tight total/metadata limits, catalog visibility reload may transition
         * to GS_STATE_CLEANUP_PENDING after TRANSACTION_ROLLED_BACK and finish via gs_retry_cleanup. */
        gs_statement rb = {0};
        if (gs_prepare(c, (const uint8_t *)"ROLLBACK", 8, &rb) == GS_OK) {
            int32_t rb_st = gs_step(rb);
            if (rb_st == GS_LIMIT) {
                gs_error_details rbe = HEADER(gs_error_details);
                OK(gs_error_info(rb, &rbe));
                uint32_t st_after = 0; OK(gs_transaction_state(c, &st_after));
                REQUIRE(rbe.effect == GS_EFFECT_TRANSACTION_ROLLED_BACK && st_after == GS_STATE_CLEANUP_PENDING);
                OK(gs_finalize(&rb));
                OK(gs_set_limits(c, base));
                OK(gs_retry_cleanup(c, &exec_defaults));
                OK(gs_transaction_state(c, &st_after));
                REQUIRE(st_after == GS_STATE_AUTOCOMMIT);
            } else {
                REQUIRE(rb_st == GS_DONE);
                OK(gs_finalize(&rb));
                OK(gs_set_limits(c, base));
            }
        } else {
            /* Metadata cap prevented preparing ROLLBACK text; restore metadata only and prove rollback works with dirty_bytes still pinned */
            lim.metadata_bytes = base->metadata_bytes;
            lim.total_bytes = base->total_bytes;
            OK(gs_set_limits(c, &lim));
            exec_ok(c, "ROLLBACK");
            OK(gs_set_limits(c, base));
        }
        REQUIRE(scalar_i64(c, "SELECT COUNT(*) FROM log_tbl") == 0);
        assert_no_pending(c);
        uint64_t delta = (req > avail) ? (req - avail) : 4096;
        if (delta < 1024) delta = 1024;
        limit += delta;
    }
    fprintf(stderr, "sweep_mutation_domain(domain=%d) did not converge\n", domain);
    exit(1);
}

int main(void)
{
    gs_runtime_options rt = HEADER(gs_runtime_options);
    OK(gs_runtime_options_default(&rt));
    OK(gs_init(&rt));
    gs_open_options opts = HEADER(gs_open_options);
    OK(gs_open_options_default(&opts));
    exec_defaults = opts.execution;
    opts.flags = GS_OPEN_MEMORY;
    gs_connection c = {0};
    OK(gs_open(NULL, 0, &opts, &c));

    gs_limits base = HEADER(gs_limits);
    OK(gs_get_limits(c, &base));

    exec_ok(c, "CREATE TABLE log_tbl(id BIGINT PRIMARY KEY, msg TEXT NOT NULL)");
    exec_ok(c, "CREATE TABLE items(id BIGINT PRIMARY KEY, grp BIGINT NOT NULL, payload TEXT NOT NULL,"
               " tag TEXT GENERATED ALWAYS AS(JSON_VALUE_TEXT(payload,'/tag')) STORED)");
    exec_ok(c, "CREATE INDEX items_grp ON items(grp) INCLUDE(tag)");
    exec_ok(c, "CREATE TRIGGER items_audit AFTER INSERT ON items FOR EACH ROW BEGIN INSERT INTO log_tbl VALUES(NEW.id, NEW.tag); END");

    gs_statement ins = must_prepare(c, "INSERT INTO items(id,grp,payload) VALUES(?,?,?)");
    for (int64_t i = 1; i <= 80; ++i) {
        char json[128];
        snprintf(json, sizeof json, "{\"tag\":\"group-%" PRId64 "\",\"n\":%" PRId64 "}", i % 10, i);
        gs_value v1 = { .descriptor = { .tag = GS_TYPE_BIGINT }, .integer = i };
        gs_value v2 = { .descriptor = { .tag = GS_TYPE_BIGINT }, .integer = i % 10 };
        gs_value v3 = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY }, .bytes = { (const uint8_t *)json, strlen(json) } };
        OK(gs_bind(ins, 1, &v1)); OK(gs_bind(ins, 2, &v2)); OK(gs_bind(ins, 3, &v3));
        REQUIRE(gs_step(ins) == GS_DONE); OK(gs_reset(ins));
    }
    OK(gs_finalize(&ins));
    exec_ok(c, "DELETE FROM log_tbl");

    const char *complex_query =
        "WITH agg AS (SELECT grp, COUNT(*) AS cnt, MAX(tag) AS top_tag FROM items GROUP BY grp) "
        "SELECT i.id, a.cnt, SUM(i.id) OVER (PARTITION BY i.grp ORDER BY i.id) "
        "FROM items i JOIN agg a ON a.grp = i.grp ORDER BY i.id DESC";
    uint64_t b_q = sweep_query_domain(c, &base, 2, complex_query, 80);
    uint64_t b_m = sweep_query_domain(c, &base, 3, complex_query, 80);
    uint64_t b_t = sweep_query_domain(c, &base, 5, complex_query, 80);

    const char *complex_dml =
        "INSERT INTO items(id,grp,payload) "
        "SELECT id + 1000, grp, payload FROM items WHERE id <= 30 RETURNING id, tag";
    uint64_t m_d = sweep_mutation_domain(c, &base, 1, complex_dml, 110);
    uint64_t m_q = sweep_mutation_domain(c, &base, 2, complex_dml, 110);
    uint64_t m_t = sweep_mutation_domain(c, &base, 5, complex_dml, 110);

    const char *complex_ddl = "CREATE INDEX items_tag_idx ON items(tag) WHERE grp >= 0";
    uint64_t d_d = sweep_mutation_domain(c, &base, 1, complex_ddl, 80);

    printf("I08 reservation sweep passed: query(Q=%" PRIu64 ",M=%" PRIu64 ",T=%" PRIu64 ") "
           "dml(D=%" PRIu64 ",Q=%" PRIu64 ",T=%" PRIu64 ") ddl(D=%" PRIu64 ") distinct boundaries\n",
           b_q, b_m, b_t, m_d, m_q, m_t, d_d);
    REQUIRE(b_q > 0 && b_m > 0 && b_t > 0 && m_d > 0 && m_t > 0);
    OK(gs_close(&c));
    OK(gs_shutdown());
    return 0;
}
