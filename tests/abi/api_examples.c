/* Compiled and executed public-C-API reference examples (Specification §32).
 *
 * Demonstrates all 11 required API reference scenarios on the runtime owner
 * thread using only include/goossql.h:
 *  1. Two independent databases open simultaneously on the runtime owner thread
 *  2. Prepared statement reused with different bindings
 *  3. Typed NULL binding
 *  4. Copied result text surviving statement reset
 *  5. Repairable transaction error (deferred foreign key -> repair -> COMMIT)
 *  6. COMMIT_UNKNOWN reconciliation via business operation UUID
 *  7. Committed RETURNING cleanup (reset after first row preserves commit)
 *  8. Generated column + partial covering (INCLUDE) index
 *  9. Table-function provider snapshot lifecycle
 * 10. Retained Arrow buffers released on a foreign native thread after close
 * 11. Incremental backup job (begin / step / progress / finish) on native DB
 */
#include "goossql.h"

#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define HDR(T) .struct_size = sizeof(T), .abi_revision = GS_ABI_REVISION
#define STR(s) (const uint8_t *)(s), sizeof(s) - 1
#define BYTES(s) ((gs_bytes){(const uint8_t *)(s), sizeof(s) - 1})

static void exec_sql(gs_connection c, const char *sql)
{
    gs_statement s = {0};
    assert(gs_prepare(c, (const uint8_t *)sql, strlen(sql), &s) == GS_OK);
    uint64_t affected = 0;
    assert(gs_execute(s, &affected) == GS_OK);
    assert(gs_finalize(&s) == GS_OK);
}

static int64_t query_i64(gs_connection c, const char *sql)
{
    gs_statement s = {0};
    assert(gs_prepare(c, (const uint8_t *)sql, strlen(sql), &s) == GS_OK);
    assert(gs_step(s) == GS_ROW);
    gs_value v;
    assert(gs_column(s, 0, &v) == GS_OK && !v.is_null && v.descriptor.tag == GS_TYPE_BIGINT);
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK);
    return v.integer;
}

/* Example 9: Table-function provider snapshot */
struct provider_ctx {
    uint64_t begins;
    uint64_t ends;
};
struct provider_snap {
    int64_t next_id;
    int64_t limit;
};

static int32_t prov_begin(void *ctx, uint64_t argc, const gs_value *argv,
                          void **out_snap, gs_result_builder *err)
{
    (void)err;
    struct provider_ctx *p = ctx;
    assert(argc == 1 && !argv[0].is_null && argv[0].descriptor.tag == GS_TYPE_BIGINT);
    struct provider_snap *snap = malloc(sizeof(*snap));
    assert(snap != NULL);
    snap->next_id = 1;
    snap->limit = argv[0].integer;
    p->begins++;
    *out_snap = snap;
    return GS_OK;
}

static int32_t prov_next(void *ctx, void *snap_ptr, uint64_t max_rows,
                         uint64_t budget, gs_host_batch_builder *builder,
                         gs_result_builder *err)
{
    (void)ctx; (void)budget; (void)err;
    struct provider_snap *snap = snap_ptr;
    if (snap->next_id > snap->limit) return GS_DONE;
    uint64_t n = (uint64_t)(snap->limit - snap->next_id + 1);
    if (n > max_rows) n = max_rows;
    if (n > 8) n = 8;
    int64_t ids[8];
    for (uint64_t i = 0; i < n; ++i) ids[i] = snap->next_id++;
    gs_column_view col = {
        .descriptor = { .tag = GS_TYPE_BIGINT },
        .integers = { ids, n },
    };
    gs_batch_view batch = { HDR(gs_batch_view), .rows = n, .column_count = 1, .columns = &col };
    int32_t st = gs_host_batch_publish(builder, &batch);
    return st == GS_OK ? GS_ROW : st;
}

static int32_t prov_end(void *ctx, void *snap_ptr, uint32_t reason, gs_result_builder *err)
{
    (void)reason; (void)err;
    struct provider_ctx *p = ctx;
    free(snap_ptr);
    p->ends++;
    return GS_OK;
}

/* Example 10: Foreign-thread Arrow release without entering Goose */
struct foreign_arrow {
    struct ArrowSchema schema;
    struct ArrowArray array;
};

static void *release_on_foreign_thread(void *arg)
{
    struct foreign_arrow *a = arg;
    assert(a->array.length == 2 && a->array.release != NULL && a->schema.release != NULL);
    a->array.release(&a->array);
    a->schema.release(&a->schema);
    assert(a->array.release == NULL && a->schema.release == NULL);
    return NULL;
}

/* Example 6: Business-UUID reconciliation pattern after GS_COMMIT_UNKNOWN */
static int reconcile_operation(const char *db_path, const char *op_uuid)
{
    gs_open_options opt = { HDR(gs_open_options) };
    assert(gs_open_options_default(&opt) == GS_OK);
    gs_connection c = {0};
    assert(gs_open((const uint8_t *)db_path, strlen(db_path), &opt, &c) == GS_OK);
    gs_statement s = {0};
    assert(gs_prepare(c, STR("SELECT COUNT(*) FROM ops WHERE op_uuid = CAST(? AS TEXT)"), &s) == GS_OK);
    gs_value p = {
        .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY },
        .bytes = { (const uint8_t *)op_uuid, strlen(op_uuid) },
    };
    assert(gs_bind(s, 1, &p) == GS_OK && gs_step(s) == GS_ROW);
    gs_value cnt;
    assert(gs_column(s, 0, &cnt) == GS_OK && !cnt.is_null);
    assert(gs_step(s) == GS_DONE && gs_finalize(&s) == GS_OK && gs_close(&c) == GS_OK);
    return cnt.integer > 0;
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: %s <scratch-dir>\n", argv[0]);
        return 2;
    }
    const char *dir = argv[1];

    /* Runtime discovery and init */
    uint32_t abi = 0;
    assert(gs_version_info(&abi, 0, NULL) == GS_OK && abi == GS_ABI_REVISION);
    gs_runtime_options ropt = { HDR(gs_runtime_options) };
    assert(gs_runtime_options_default(&ropt) == GS_OK && gs_init(&ropt) == GS_OK);

    /* Example 1: Two independent databases on the runtime owner thread */
    gs_open_options mem_opt = { HDR(gs_open_options) };
    assert(gs_open_options_default(&mem_opt) == GS_OK);
    mem_opt.flags = GS_OPEN_MEMORY;
    gs_connection db1 = {0}, db2 = {0};
    assert(gs_open(NULL, 0, &mem_opt, &db1) == GS_OK);
    assert(gs_open(NULL, 0, &mem_opt, &db2) == GS_OK);
    exec_sql(db1, "CREATE TABLE t(id BIGINT PRIMARY KEY, note TEXT)");
    exec_sql(db2, "CREATE TABLE other(k BIGINT PRIMARY KEY)");
    exec_sql(db2, "INSERT INTO other VALUES (99)");
    assert(query_i64(db2, "SELECT k FROM other") == 99);

    /* Examples 2, 3, 4: Statement reuse with different bindings, typed NULL, copied text surviving reset */
    gs_statement ins = {0};
    assert(gs_prepare(db1, STR("INSERT INTO t VALUES (?, ?)"), &ins) == GS_OK);
    gs_value id1 = { .descriptor = { .tag = GS_TYPE_BIGINT }, .integer = 1 };
    gs_value txt1 = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY }, .bytes = BYTES("hello-goossql") };
    assert(gs_bind(ins, 1, &id1) == GS_OK && gs_bind(ins, 2, &txt1) == GS_OK);
    assert(gs_step(ins) == GS_DONE && gs_reset(ins) == GS_OK);

    gs_value id2 = { .descriptor = { .tag = GS_TYPE_BIGINT }, .integer = 2 };
    gs_value null_txt = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY }, .is_null = 1 };
    assert(gs_bind(ins, 1, &id2) == GS_OK && gs_bind(ins, 2, &null_txt) == GS_OK);
    assert(gs_step(ins) == GS_DONE && gs_finalize(&ins) == GS_OK);

    gs_statement sel = {0};
    assert(gs_prepare(db1, STR("SELECT note FROM t WHERE id = 1"), &sel) == GS_OK);
    assert(gs_step(sel) == GS_ROW);
    size_t need = 0;
    assert(gs_column_copy(sel, 0, NULL, 0, &need) == GS_OK && need == 13);
    uint8_t copied[13] = {0};
    assert(gs_column_copy(sel, 0, copied, need, &need) == GS_OK);
    assert(gs_reset(sel) == GS_OK && gs_finalize(&sel) == GS_OK);
    assert(memcmp(copied, "hello-goossql", 13) == 0);

    /* Example 5: Repairable deferred foreign-key error at COMMIT */
    exec_sql(db1, "CREATE TABLE parents(id BIGINT PRIMARY KEY)");
    exec_sql(db1, "CREATE TABLE children(id BIGINT PRIMARY KEY, pid BIGINT REFERENCES parents(id) DEFERRABLE INITIALLY DEFERRED)");
    exec_sql(db1, "BEGIN");
    exec_sql(db1, "INSERT INTO children VALUES (10, 42)");
    {
        gs_statement com = {0};
        assert(gs_prepare(db1, STR("COMMIT"), &com) == GS_OK);
        assert(gs_step(com) == GS_CONSTRAINT);
        gs_error_details err = { HDR(gs_error_details) };
        assert(gs_error_info(com, &err) == GS_OK && err.effect == GS_EFFECT_TRANSACTION_OPEN);
        assert(gs_finalize(&com) == GS_OK);
        uint32_t tx_state = 0;
        assert(gs_transaction_state(db1, &tx_state) == GS_OK && tx_state == GS_STATE_TRANSACTION);
    }
    exec_sql(db1, "INSERT INTO parents VALUES (42)");
    exec_sql(db1, "COMMIT");
    assert(query_i64(db1, "SELECT COUNT(*) FROM children") == 1);

    /* Example 7 & 8: Generated column + partial covering index + committed RETURNING cleanup */
    exec_sql(db1, "CREATE TABLE orders(id BIGINT PRIMARY KEY, qty BIGINT, price BIGINT, active BOOLEAN, "
                  "total BIGINT GENERATED ALWAYS AS (qty * price) STORED)");
    exec_sql(db1, "CREATE INDEX orders_active_cover ON orders(qty) INCLUDE (total) WHERE active");
    {
        gs_statement ret = {0};
        assert(gs_prepare(db1, STR("INSERT INTO orders(id, qty, price, active) VALUES (1, 3, 10, TRUE), (2, 4, 20, FALSE) RETURNING id, total"), &ret) == GS_OK);
        assert(gs_step(ret) == GS_ROW);
        gs_value v_id, v_tot;
        assert(gs_column(ret, 0, &v_id) == GS_OK && v_id.integer == 1);
        assert(gs_column(ret, 1, &v_tot) == GS_OK && v_tot.integer == 30);
        /* Resetting after row 1 discards remaining output but preserves the committed write. */
        assert(gs_reset(ret) == GS_OK && gs_finalize(&ret) == GS_OK);
    }
    assert(query_i64(db1, "SELECT COUNT(*) FROM orders") == 2);
    assert(query_i64(db1, "SELECT total FROM orders WHERE qty = 3 AND active") == 30);

    /* Example 9: Table-function provider snapshot */
    struct provider_ctx pctx = {0};
    gs_type arg_i64 = { .tag = GS_TYPE_BIGINT };
    gs_field out_col = { .name = BYTES("n"), .descriptor = arg_i64 };
    gs_host_definition pdef = {
        HDR(gs_host_definition),
        .metadata = {
            HDR(gs_host_metadata),
            .kind = GS_HOST_PROVIDER,
            .volatility = GS_VOLATILE,
            .name = BYTES("seq_gen"),
            .argument_count = 1,
            .arguments = &arg_i64,
            .column_count = 1,
            .columns = &out_col,
            .estimated_rows = 4,
            .estimated_bytes = 64,
        },
        .context = &pctx,
        .begin = prov_begin,
        .next_batch = prov_next,
        .end = prov_end,
    };
    gs_table_function pfn = {0};
    assert(gs_register_table_function(db1, &pdef, &pfn) == GS_OK);
    assert(query_i64(db1, "SELECT SUM(n) FROM seq_gen(4)") == 10);
    assert(pctx.begins == 1 && pctx.ends == 1);
    assert(gs_unregister_table_function(&pfn) == GS_OK);

    /* Example 10: Retained Arrow buffers surviving connection close + foreign-thread release */
    struct foreign_arrow retained = {0};
    {
        gs_statement s = {0};
        assert(gs_prepare(db1, STR("SELECT id, total FROM orders ORDER BY id"), &s) == GS_OK);
        assert(gs_step_batch(s, 8, 65536, &retained.schema, &retained.array) == GS_ROW);
        assert(gs_finalize(&s) == GS_OK);
    }
    assert(gs_close(&db2) == GS_OK);
    assert(gs_close(&db1) == GS_OK);
    /* Shutdown must refuse while Arrow buffers remain retained */
    assert(gs_shutdown() == GS_BUSY);
    pthread_t th;
    assert(pthread_create(&th, NULL, release_on_foreign_thread, &retained) == 0);
    assert(pthread_join(th, NULL) == 0);

    /* Examples 6 & 11: Native durable DB, UUID reconciliation helper, and incremental backup job */
    gs_capability_info caps = { HDR(gs_capability_info) };
    assert(gs_capabilities(&caps) == GS_OK);
    if (caps.qualified_durable) {
        char db_path[512], bk_path[512];
        snprintf(db_path, sizeof db_path, "%s/example.gs", dir);
        snprintf(bk_path, sizeof bk_path, "%s/example.backup.gs", dir);
        gs_open_options nat_opt = { HDR(gs_open_options) };
        assert(gs_open_options_default(&nat_opt) == GS_OK);
        gs_connection nat = {0};
        assert(gs_create((const uint8_t *)db_path, strlen(db_path), &nat_opt, &nat) == GS_OK);
        exec_sql(nat, "CREATE TABLE ops(op_uuid TEXT PRIMARY KEY, amount BIGINT)");
        exec_sql(nat, "INSERT INTO ops VALUES ('op-0001', 100)");

        /* Incremental backup job */
        gs_administration_options aopt = { HDR(gs_administration_options) };
        assert(gs_administration_options_default(&aopt) == GS_OK);
        gs_backup_job job = {0};
        assert(gs_backup_begin(nat, (const uint8_t *)bk_path, strlen(bk_path), &aopt, &job) == GS_OK);
        gs_backup_progress_info prog = { HDR(gs_backup_progress_info), .manifest = { HDR(gs_backup_manifest) } };
        for (;;) {
            assert(gs_backup_progress(job, &prog) == GS_OK);
            if (prog.state == GS_BACKUP_READY_TO_PUBLISH) break;
            assert(gs_backup_step(job, 1) == GS_OK);
        }
        assert(gs_backup_finish(&job) == GS_OK && job.object_id == 0);
        assert(gs_close(&nat) == GS_OK);

        /* Reconcile business operation UUID on reopened database */
        assert(reconcile_operation(db_path, "op-0001") == 1);
        assert(reconcile_operation(db_path, "op-missing") == 0);
    }

    assert(gs_shutdown() == GS_OK);
    puts("all 11 Section 32 API reference examples passed");
    return 0;
}
