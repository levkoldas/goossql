#include "goossql.h"
#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define HEADER(T) { .struct_size = sizeof(T), .abi_revision = GS_ABI_REVISION }
#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)
#define OK(x) REQUIRE((x) == GS_OK)

/* Transaction and ownership sequence: specification section 28, integrated
 * inventory scenario; Arrow ownership: https://arrow.apache.org/docs/format/CDataInterface.html.
 * This consumer never reads an engine handle's reserved fields. */
static const char *cover_index =
    "CREATE INDEX active_products ON products(sku) INCLUDE(stock,price_cents,category) WHERE active = TRUE";
static gs_open_options defaults;

static void error(gs_connection c, gs_statement s, int32_t status)
{
    gs_error_details d = HEADER(gs_error_details);
    int32_t copied = s.object_id ? gs_error_info(s, &d) : gs_connection_error_info(c, &d);
    fprintf(stderr, "status=%" PRId32 " details=%" PRId32 " subcode=%" PRIu32
        " phase=%" PRIu32 " effect=%" PRId32 " constraint=%" PRIu64 "\n",
        status, copied, d.subcode, d.phase, d.effect, d.constraint_id);
}
static gs_statement prepare(gs_connection c, const char *sql)
{
    gs_statement s = {0};
    int32_t status = gs_prepare(c, (const uint8_t *)sql, strlen(sql), &s);
    if (status != GS_OK) { error(c, s, status); exit(1); }
    return s;
}
static void finish(gs_statement *s) { OK(gs_finalize(s)); }
static int32_t command_status(gs_connection c, const char *sql)
{
    gs_statement s = prepare(c, sql);
    int32_t status = gs_step(s);
    if (status != GS_DONE) error(c, s, status);
    finish(&s);
    return status;
}
static void command(gs_connection c, const char *sql) { REQUIRE(command_status(c, sql) == GS_DONE); }
static void bind_integer(gs_statement s, uint32_t i, int64_t n)
{
    gs_value v = { .descriptor = { .tag = GS_TYPE_BIGINT }, .integer = n };
    OK(gs_bind(s, i, &v));
}
static void bind_text(gs_statement s, uint32_t i, const char *text)
{
    gs_value v = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY },
        .bytes = { (const uint8_t *)text, strlen(text) } };
    OK(gs_bind(s, i, &v));
}
static int64_t integer(gs_statement s, uint32_t i)
{
    gs_value v = {0};
    OK(gs_column(s, i, &v));
    REQUIRE(!v.is_null && v.descriptor.tag == GS_TYPE_BIGINT);
    return v.integer;
}
static void text_equals(gs_statement s, uint32_t i, const char *expected)
{
    gs_value v = {0};
    OK(gs_column(s, i, &v));
    REQUIRE(!v.is_null && v.descriptor.tag == GS_TYPE_TEXT);
    REQUIRE(v.bytes.size == strlen(expected) && memcmp(v.bytes.data, expected, v.bytes.size) == 0);
}
static int64_t scalar(gs_connection c, const char *sql)
{
    gs_statement s = prepare(c, sql);
    REQUIRE(gs_step(s) == GS_ROW);
    int64_t n = integer(s, 0);
    REQUIRE(gs_step(s) == GS_DONE);
    finish(&s);
    return n;
}
static void close_database(gs_connection *c)
{
    int32_t status = gs_close(c);
    if (status != GS_OK) { error(*c, (gs_statement){0}, status); exit(1); }
    REQUIRE(!c->runtime_id && !c->object_id);
}
static gs_connection open_database(const char *path, int create, uint64_t flags)
{
    gs_connection c = {0};
    gs_open_options options = defaults;
    options.flags = flags;
    int32_t status = create ? gs_create((const uint8_t *)path, strlen(path), &options, &c)
        : gs_open((const uint8_t *)path, strlen(path), &options, &c);
    if (status != GS_OK) {
        fprintf(stderr, "%s: %s\n", create ? "create" : "open", path);
        error(c, (gs_statement){0}, status);
        if (c.runtime_id || c.object_id) close_database(&c);
        exit(1);
    }
    return c;
}
static void schema(gs_connection c)
{
    command(c, "CREATE TABLE products (id BIGINT CONSTRAINT products_pk PRIMARY KEY,"
        "sku TEXT NOT NULL, stock BIGINT NOT NULL, initial_stock BIGINT NOT NULL,"
        "price_cents BIGINT NOT NULL, active BOOLEAN NOT NULL, attributes TEXT NOT NULL,"
        "category TEXT GENERATED ALWAYS AS(JSON_VALUE_TEXT(attributes,'/category')) STORED,"
        "CONSTRAINT stock_nonnegative CHECK(stock >= 0), CONSTRAINT price_nonnegative CHECK(price_cents >= 0))");
    command(c, "CREATE TABLE orders (id BIGINT CONSTRAINT orders_pk PRIMARY KEY,"
        "operation_uuid TEXT CONSTRAINT orders_operation UNIQUE, product_id BIGINT NOT NULL,"
        "quantity BIGINT NOT NULL, unit_price_cents BIGINT NOT NULL,"
        "total BIGINT GENERATED ALWAYS AS(quantity * unit_price_cents) STORED, note TEXT, receipt BLOB,"
        "CONSTRAINT order_quantity CHECK(quantity > 0),"
        "CONSTRAINT order_product FOREIGN KEY(product_id) REFERENCES products(id) DEFERRABLE INITIALLY DEFERRED)");
    command(c, "CREATE TABLE stock_movements (id BIGINT CONSTRAINT movements_pk PRIMARY KEY,"
        "order_id BIGINT CONSTRAINT movements_order UNIQUE, product_id BIGINT NOT NULL, delta BIGINT NOT NULL,"
        "operation_uuid TEXT CONSTRAINT movements_operation UNIQUE,"
        "CONSTRAINT movement_order FOREIGN KEY(order_id) REFERENCES orders(id) DEFERRABLE INITIALLY DEFERRED,"
        "CONSTRAINT movement_product FOREIGN KEY(product_id) REFERENCES products(id) DEFERRABLE INITIALLY DEFERRED,"
        "CONSTRAINT movement_negative CHECK(delta < 0))");
    command(c, cover_index);
    command(c, "INSERT INTO products(id,sku,stock,initial_stock,price_cents,active,attributes) VALUES"
        "(1,'widget',100,100,1250,TRUE,'{\"category\":\"hardware\"}'),"
        "(2,'cable',50,50,200,FALSE,'{\"category\":\"electrical\"}')");
}
static void reconcile(gs_connection c)
{
    REQUIRE(scalar(c, "SELECT COUNT(*) FROM products p WHERE p.stock <> p.initial_stock +"
        " COALESCE((SELECT SUM(m.delta) FROM stock_movements m WHERE m.product_id = p.id),0)") == 0);
    REQUIRE(scalar(c, "SELECT COUNT(*) FROM orders o LEFT JOIN stock_movements m ON m.order_id=o.id"
        " WHERE m.id IS NULL OR m.product_id <> o.product_id OR m.delta <> -o.quantity"
        " OR m.operation_uuid <> o.operation_uuid OR o.total <> o.quantity * o.unit_price_cents") == 0);
    REQUIRE(scalar(c, "SELECT COUNT(*) FROM stock_movements m LEFT JOIN orders o ON o.id=m.order_id WHERE o.id IS NULL") == 0);
}
static int existing_operation(gs_connection c, const char *uuid, int64_t id, int64_t product, int64_t quantity)
{
    gs_statement s = prepare(c, "SELECT id,product_id,quantity FROM orders WHERE operation_uuid=:uuid");
    bind_text(s, 1, uuid);
    int32_t status = gs_step(s);
    if (status == GS_ROW) {
        REQUIRE(integer(s, 0) == id && integer(s, 1) == product && integer(s, 2) == quantity);
        REQUIRE(gs_step(s) == GS_DONE);
        finish(&s);
        reconcile(c);
        return 1;
    }
    REQUIRE(status == GS_DONE);
    finish(&s);
    return 0;
}
static int32_t place_order(gs_connection c, const char *uuid, int64_t id, int64_t product, int64_t quantity)
{
    REQUIRE(strlen(uuid) == 36 && id > 0 && product > 0 && quantity > 0);
    /* This lookup is mandatory on a reopened connection after COMMIT_UNKNOWN;
     * retrying the mutation without it can double-decrement inventory. */
    if (existing_operation(c, uuid, id, product, quantity)) return GS_OK;
    command(c, "BEGIN");
    gs_statement check = prepare(c, "SELECT stock,price_cents FROM products WHERE id=:product");
    bind_integer(check, 1, product);
    REQUIRE(gs_step(check) == GS_ROW);
    int64_t stock = integer(check, 0), price = integer(check, 1);
    REQUIRE(gs_step(check) == GS_DONE);
    finish(&check);
    if (stock < quantity) { command(c, "ROLLBACK"); return GS_CONSTRAINT; }
    REQUIRE(price >= 0 && (price == 0 || quantity <= INT64_MAX / price));
    gs_statement update = prepare(c, "UPDATE products SET stock=stock-:quantity WHERE id=:product");
    bind_integer(update, 1, quantity); bind_integer(update, 2, product);
    REQUIRE(gs_step(update) == GS_DONE); finish(&update);
    gs_statement order = prepare(c, "INSERT INTO orders(id,operation_uuid,product_id,quantity,unit_price_cents,receipt)"
        " VALUES(:id,:uuid,:product,:quantity,:price,UNHEX('00ff')) RETURNING id,total");
    bind_integer(order, 1, id); bind_text(order, 2, uuid); bind_integer(order, 3, product);
    bind_integer(order, 4, quantity); bind_integer(order, 5, price);
    REQUIRE(gs_step(order) == GS_ROW);
    REQUIRE(integer(order, 0) == id && integer(order, 1) == quantity * price);
    REQUIRE(gs_step(order) == GS_DONE); /* fully consume before explicit COMMIT */
    finish(&order);
    gs_statement movement = prepare(c, "INSERT INTO stock_movements(id,order_id,product_id,delta,operation_uuid)"
        " VALUES(:id,:order,:product,:delta,:uuid)");
    bind_integer(movement, 1, id); bind_integer(movement, 2, id); bind_integer(movement, 3, product);
    bind_integer(movement, 4, -quantity); bind_text(movement, 5, uuid);
    REQUIRE(gs_step(movement) == GS_DONE); finish(&movement);
    int32_t committed = command_status(c, "COMMIT");
    if (committed == GS_COMMIT_UNKNOWN) return committed;
    REQUIRE(committed == GS_DONE);
    reconcile(c);
    return GS_OK;
}
static void failed_immediate_update(gs_connection c, int32_t expected_effect)
{
    gs_statement s = prepare(c, "UPDATE products SET stock=CASE WHEN id=1 THEN stock+1 ELSE -1 END WHERE id <= 2");
    REQUIRE(gs_step(s) == GS_CONSTRAINT);
    gs_error_details d = HEADER(gs_error_details);
    OK(gs_error_info(s, &d));
    REQUIRE(d.subcode == GS_SUBCODE_CONSTRAINT_CHECK && d.constraint_id != 0);
    REQUIRE(d.effect == expected_effect);
    finish(&s);
}
static void immediate_atomicity(gs_connection c)
{
    int64_t first = scalar(c, "SELECT stock FROM products WHERE id=1");
    int64_t second = scalar(c, "SELECT stock FROM products WHERE id=2");
    uint32_t state = UINT32_MAX;
    OK(gs_transaction_state(c, &state)); REQUIRE(state == GS_STATE_AUTOCOMMIT);
    /* Autocommit owns an implicit transaction: undo ends that entire
     * transaction, not merely a statement inside an existing transaction. */
    failed_immediate_update(c, GS_EFFECT_TRANSACTION_ROLLED_BACK);
    OK(gs_transaction_state(c, &state)); REQUIRE(state == GS_STATE_AUTOCOMMIT);
    REQUIRE(scalar(c, "SELECT stock FROM products WHERE id=1") == first);
    REQUIRE(scalar(c, "SELECT stock FROM products WHERE id=2") == second);

    command(c, "BEGIN");
    command(c, "UPDATE products SET stock=stock+1 WHERE id=1");
    /* The same failure inside BEGIN must preserve the earlier successful
     * write and leave the explicit transaction usable. */
    failed_immediate_update(c, GS_EFFECT_STATEMENT_ROLLED_BACK);
    OK(gs_transaction_state(c, &state)); REQUIRE(state == GS_STATE_TRANSACTION);
    REQUIRE(scalar(c, "SELECT stock FROM products WHERE id=1") == first + 1);
    REQUIRE(scalar(c, "SELECT stock FROM products WHERE id=2") == second);
    command(c, "ROLLBACK");
    OK(gs_transaction_state(c, &state)); REQUIRE(state == GS_STATE_AUTOCOMMIT);
    REQUIRE(scalar(c, "SELECT stock FROM products WHERE id=1") == first);
    REQUIRE(scalar(c, "SELECT stock FROM products WHERE id=2") == second);
}
static void failed_deferred_commit(gs_connection c)
{
    gs_statement s = prepare(c, "COMMIT");
    REQUIRE(gs_step(s) == GS_CONSTRAINT);
    gs_error_details d = HEADER(gs_error_details);
    OK(gs_error_info(s, &d));
    REQUIRE(d.subcode == GS_SUBCODE_CONSTRAINT_FOREIGN_KEY && d.constraint_id != 0);
    REQUIRE(d.effect == GS_EFFECT_TRANSACTION_OPEN);
    finish(&s);
    uint32_t state = UINT32_MAX;
    OK(gs_transaction_state(c, &state));
    REQUIRE(state == GS_STATE_TRANSACTION);
}
static void deferred_constraints(gs_connection c)
{
    command(c, "BEGIN");
    command(c, "INSERT INTO orders(id,operation_uuid,product_id,quantity,unit_price_cents) VALUES"
        "(20,'00000000-0000-0000-0000-000000000020',20,1,300)");
    failed_deferred_commit(c);
    REQUIRE(scalar(c, "SELECT COUNT(*) FROM orders WHERE id=20") == 1);
    command(c, "INSERT INTO products(id,sku,stock,initial_stock,price_cents,active,attributes)"
        " VALUES(20,'repair',9,10,300,TRUE,'{\"category\":\"repair\"}')");
    command(c, "INSERT INTO stock_movements VALUES(20,20,20,-1,'00000000-0000-0000-0000-000000000020')");
    command(c, "COMMIT");
    command(c, "BEGIN");
    command(c, "INSERT INTO orders(id,operation_uuid,product_id,quantity,unit_price_cents) VALUES"
        "(21,'00000000-0000-0000-0000-000000000021',21,1,300)");
    failed_deferred_commit(c);
    command(c, "ROLLBACK");
    REQUIRE(scalar(c, "SELECT COUNT(*) FROM orders WHERE id=21") == 0);
    reconcile(c);
}
static void autocommit_returning(gs_connection c)
{
    gs_statement s = prepare(c, "UPDATE products SET price_cents=price_cents+1 WHERE id <= 2 RETURNING id,price_cents");
    REQUIRE(gs_step(s) == GS_ROW);
    finish(&s); /* discard remaining rows, never undo the completed mutation */
    uint32_t state = UINT32_MAX;
    OK(gs_transaction_state(c, &state)); REQUIRE(state == GS_STATE_AUTOCOMMIT);
    REQUIRE(scalar(c, "SELECT price_cents FROM products WHERE id=1") == 1251);
    REQUIRE(scalar(c, "SELECT price_cents FROM products WHERE id=2") == 201);
}
static uint64_t product_report(gs_connection c, int indexed)
{
    gs_statement s = prepare(c, "SELECT sku,stock,price_cents,category FROM products"
        " WHERE active=TRUE AND sku=:sku AND stock >= :minimum ORDER BY sku");
    uint64_t probes = 0;
    for (int pass = 0; pass < 2; ++pass) {
        bind_text(s, 1, "widget"); bind_integer(s, 2, pass ? 200 : 1);
        int32_t status = gs_step(s);
        if (!pass) {
            REQUIRE(status == GS_ROW); text_equals(s, 0, "widget");
            REQUIRE(integer(s, 1) == 98 && integer(s, 2) == 1251); text_equals(s, 3, "hardware");
            status = gs_step(s);
        }
        REQUIRE(status == GS_DONE);
        gs_statement_counters_info counters = HEADER(gs_statement_counters_info);
        OK(gs_statement_counters(s, &counters)); probes += counters.index_probes;
        if (!indexed) REQUIRE(counters.index_probes == 0 && counters.rows_scanned >= 3);
        OK(gs_reset(s)); OK(gs_clear_bindings(s));
    }
    finish(&s);
    return probes;
}
static void reports(gs_connection c)
{
    REQUIRE(product_report(c, 1) > 0);
    /* Removing the only sku access path forces a scan without inventing a SQL
     * hint absent from the public grammar. PK indexes cannot satisfy sku. */
    command(c, "DROP INDEX active_products");
    REQUIRE(product_report(c, 0) == 0);
    command(c, cover_index);
    gs_statement joined = prepare(c, "SELECT o.id,p.sku,o.total,SUM(o.total) OVER"
        " (PARTITION BY p.category ORDER BY o.id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_total"
        " FROM orders o JOIN products p ON p.id=o.product_id WHERE o.quantity >= :minimum ORDER BY o.id");
    for (int pass = 0; pass < 2; ++pass) {
        bind_integer(joined, 1, pass ? 2 : 1);
        REQUIRE(gs_step(joined) == GS_ROW && integer(joined, 0) == 1);
        text_equals(joined, 1, "widget"); REQUIRE(integer(joined, 2) == 2500 && integer(joined, 3) == 2500);
        if (!pass) {
            REQUIRE(gs_step(joined) == GS_ROW && integer(joined, 0) == 20);
            text_equals(joined, 1, "repair"); REQUIRE(integer(joined, 2) == 300 && integer(joined, 3) == 300);
        }
        REQUIRE(gs_step(joined) == GS_DONE); OK(gs_reset(joined)); OK(gs_clear_bindings(joined));
    }
    finish(&joined);
}

/* A bounded, externally owned snapshot: fixed two-row copy, no allocation or
 * engine reentry during callbacks. Batch budget includes values and descriptors. */
struct supplier { int64_t live[2], snapshot[2]; uint64_t position, begins, ends; int active; };
static int32_t provider_begin(void *context, uint64_t count, const gs_value *arguments,
                              void **snapshot, gs_result_builder *error_builder)
{
    struct supplier *s = context; (void)arguments; (void)error_builder;
    REQUIRE(count == 0 && !s->active);
    memcpy(s->snapshot, s->live, sizeof(s->snapshot));
    s->live[0] = 999; /* external source changes after the snapshot was captured */
    s->position = 0; s->active = 1; ++s->begins; *snapshot = s;
    return GS_OK;
}
static int32_t provider_next(void *context, void *snapshot, uint64_t max_rows, uint64_t bytes,
                             gs_host_batch_builder *builder, gs_result_builder *error_builder)
{
    struct supplier *s = context; (void)error_builder;
    REQUIRE(snapshot == s && s->active && max_rows > 0);
    if (s->position == 2) return GS_DONE;
    /* One row is a deliberate bound, not replay or truncation of a batch. */
    if (bytes < sizeof(gs_column_view) * 2 + sizeof(int64_t) * 2) return GS_LIMIT;
    int64_t id = (int64_t)s->position + 1, available = s->snapshot[s->position];
    gs_column_view columns[2] = {
        { .descriptor = { .tag = GS_TYPE_BIGINT }, .integers = { &id, 1 } },
        { .descriptor = { .tag = GS_TYPE_BIGINT }, .integers = { &available, 1 } }
    };
    gs_batch_view batch = HEADER(gs_batch_view);
    batch.rows = 1; batch.column_count = 2; batch.columns = columns;
    int32_t status = gs_host_batch_publish(builder, &batch);
    if (status == GS_OK) ++s->position;
    return status == GS_OK ? GS_ROW : status;
}
static int32_t provider_end(void *context, void *snapshot, uint32_t reason, gs_result_builder *error_builder)
{
    struct supplier *s = context; (void)error_builder;
    REQUIRE(snapshot == s && s->active && reason == GS_HOST_END_DONE);
    s->active = 0; ++s->ends; return GS_OK;
}
struct exported { struct ArrowSchema schema; struct ArrowArray array; };
static void *release_arrow(void *context)
{
    struct exported *x = context;
    x->array.release(&x->array); x->schema.release(&x->schema);
    REQUIRE(!x->array.release && !x->schema.release);
    return NULL;
}
static void provider_and_arrow(gs_connection *c)
{
    struct supplier supplier = { .live = { 7, 11 } };
    gs_field columns[2] = {
        { .descriptor = { .tag = GS_TYPE_BIGINT }, .name = { (const uint8_t *)"product_id", 10 } },
        { .descriptor = { .tag = GS_TYPE_BIGINT }, .name = { (const uint8_t *)"available", 9 } }
    };
    gs_host_definition definition = HEADER(gs_host_definition);
    definition.metadata = (gs_host_metadata)HEADER(gs_host_metadata);
    definition.metadata.kind = GS_HOST_PROVIDER; definition.metadata.volatility = GS_STABLE;
    definition.metadata.name = (gs_bytes){ (const uint8_t *)"supplier_snapshot", 17 };
    definition.metadata.column_count = 2; definition.metadata.columns = columns;
    definition.metadata.estimated_rows = 2; definition.metadata.estimated_bytes = 32;
    definition.context = &supplier; definition.begin = provider_begin;
    definition.next_batch = provider_next; definition.end = provider_end;
    gs_table_function provider = {0}; OK(gs_register_table_function(*c, &definition, &provider));
    gs_execution_options execution = HEADER(gs_execution_options);
    OK(gs_execution_options_default(&execution));
    execution.provider_batch_rows = 1; execution.provider_batch_bytes = 4096;
    const char *sql = "SELECT p.id,p.stock,s.available FROM products p JOIN supplier_snapshot() s"
        " ON s.product_id=p.id ORDER BY p.id";
    gs_statement row = {0};
    OK(gs_prepare_with_options(*c, (const uint8_t *)sql, strlen(sql), &execution, &row));
    int64_t expected[2][3] = {{0}};
    for (int i = 0; i < 2; ++i) {
        REQUIRE(gs_step(row) == GS_ROW);
        for (int j = 0; j < 3; ++j) expected[i][j] = integer(row, (uint32_t)j);
    }
    REQUIRE(gs_step(row) == GS_DONE); finish(&row);
    REQUIRE(expected[0][0] == 1 && expected[0][1] == 98 && expected[0][2] == 7);
    REQUIRE(expected[1][0] == 2 && expected[1][1] == 50 && expected[1][2] == 11);
    supplier.live[0] = 7; /* start a second, identical external snapshot */
    gs_statement arrow = {0};
    OK(gs_prepare_with_options(*c, (const uint8_t *)sql, strlen(sql), &execution, &arrow));
    struct exported held = {0};
    int seen = 0;
    for (;;) {
        struct exported batch = {0};
        int32_t status = gs_step_batch(arrow, 2, 65536, &batch.schema, &batch.array);
        if (status == GS_DONE) break;
        REQUIRE(status == GS_ROW && batch.array.n_children == 3 && batch.schema.n_children == 3);
        REQUIRE(batch.array.length > 0);
        for (int64_t i = 0; i < batch.array.length; ++i) {
            REQUIRE(seen < 2);
            for (int j = 0; j < 3; ++j) {
                struct ArrowArray *child = batch.array.children[j];
                REQUIRE(strcmp(batch.schema.children[j]->format, "l") == 0 && child->null_count == 0);
                const int64_t *values = child->buffers[1];
                REQUIRE(values[child->offset + i] == expected[seen][j]);
            }
            ++seen;
        }
        if (!held.array.release) held = batch;
        else { batch.array.release(&batch.array); batch.schema.release(&batch.schema); }
    }
    REQUIRE(seen == 2); finish(&arrow);
    REQUIRE(supplier.begins == 2 && supplier.ends == 2 && !supplier.active);
    OK(gs_unregister_table_function(&provider));
    OK(gs_close(c));
    REQUIRE(gs_shutdown() == GS_BUSY); /* detached Arrow is the sole remaining owner */
    REQUIRE(held.array.release && held.schema.release);
    REQUIRE(((const int64_t *)held.array.children[0]->buffers[1])[held.array.children[0]->offset] == expected[0][0]);
    pthread_t thread; REQUIRE(pthread_create(&thread, NULL, release_arrow, &held) == 0);
    REQUIRE(pthread_join(thread, NULL) == 0);
}
static void complete_administration(gs_connection c, int32_t status, gs_backup_job *cleanup)
{
    if (status != GS_OK) error(c, (gs_statement){0}, status);
    if (cleanup->runtime_id || cleanup->object_id) {
        fprintf(stderr, "administration retained a cleanup job; retrying cleanup before source close\n");
        int32_t retry = gs_retry_job_cleanup(cleanup);
        if (retry != GS_OK) error(c, (gs_statement){0}, retry);
        REQUIRE(!cleanup->runtime_id && !cleanup->object_id);
    } else if (status == GS_OK) {
        return;
    }
    close_database(&c);
    exit(1);
}
static gs_integrity_result integrity(gs_connection c)
{
    gs_administration_options options = HEADER(gs_administration_options);
    OK(gs_administration_options_default(&options)); options.integrity = GS_INTEGRITY_FULL;
    gs_integrity_result result = HEADER(gs_integrity_result); gs_backup_job cleanup = {0};
    int32_t status = gs_integrity_check(c, &options, &result, &cleanup);
    complete_administration(c, status, &cleanup);
    REQUIRE(result.category == GS_OK && result.cleanup_status == GS_OK && result.finding_code == 0);
    return result;
}
static gs_backup_progress_info backup_progress_record(void)
{
    gs_backup_progress_info progress = HEADER(gs_backup_progress_info);
    progress.manifest = (gs_backup_manifest)HEADER(gs_backup_manifest);
    return progress;
}
static gs_backup_progress_info backup_progress(gs_backup_job job)
{
    gs_backup_progress_info progress = backup_progress_record();
    OK(gs_backup_progress(job, &progress)); return progress;
}
static void administration(gs_connection c, const char *backup, const char *restored, const char *compacted)
{
    gs_administration_options options = HEADER(gs_administration_options);
    OK(gs_administration_options_default(&options)); options.pages_per_step = 1;
    gs_backup_job job = {0};
    OK(gs_backup_begin(c, (const uint8_t *)backup, strlen(backup), &options, &job));
    OK(gs_backup_step(job, 1));
    gs_backup_progress_info progress = backup_progress(job);
    REQUIRE(progress.state == GS_BACKUP_COPYING && progress.copied_pages == 1 && progress.total_pages > 1);
    REQUIRE(command_status(c, "UPDATE products SET price_cents=price_cents+100") == GS_BUSY);
    REQUIRE(scalar(c, "SELECT price_cents FROM products WHERE id=1") == 1251);
    while (progress.state == GS_BACKUP_COPYING) {
        OK(gs_backup_step(job, 1)); progress = backup_progress(job);
    }
    REQUIRE(progress.state == GS_BACKUP_READY_TO_PUBLISH && progress.copied_pages == progress.total_pages);
    OK(gs_backup_finish(&job)); REQUIRE(!job.object_id);
    gs_connection source = open_database(backup, 0, 0);
    integrity(source); reconcile(source);
    gs_backup_progress_info restored_progress = backup_progress_record();
    OK(gs_restore(source, (const uint8_t *)restored, strlen(restored), NULL, &options, &restored_progress, &job));
    REQUIRE(restored_progress.state == GS_BACKUP_PUBLISHED && restored_progress.has_manifest && !job.object_id);
    OK(gs_close(&source));
    gs_connection copy = open_database(restored, 0, 0);
    integrity(copy); reconcile(copy);
    gs_backup_progress_info compact_progress = backup_progress_record();
    OK(gs_compact_to(copy, (const uint8_t *)compacted, strlen(compacted), &options, &compact_progress, &job));
    REQUIRE(compact_progress.state == GS_BACKUP_PUBLISHED && compact_progress.has_manifest && !job.object_id);
    OK(gs_close(&copy)); copy = open_database(compacted, 0, 0);
    integrity(copy); reconcile(copy); OK(gs_close(&copy));
}
static uint64_t little_endian_u64(const uint8_t bytes[8])
{
    uint64_t value = 0;
    for (unsigned i = 0; i < 8; ++i) value |= (uint64_t)bytes[i] << (8 * i);
    return value;
}
static int inspect_empty(gs_connection c, const char *path)
{
    gs_integrity_result result = integrity(c);
    if (result.rows_checked || result.index_entries) {
        fprintf(stderr, "%s: expected no rows or index entries\n", path);
        return 1;
    }

    /* FULL validates the format, checksums and length, but even a valid
     * database with zero rows need not be freshly created. While the SDK
     * read lock is held, check the Format 1 initial state and catalog (§15/19). */
    enum { page_bytes = 4096, state_fields = 64, slot_count = 44 };
    uint8_t state[64], leaf[64];
    FILE *file = fopen(path, "rb");
    if (!file) { perror(path); return 1; }
    int read_headers = fseek(file, page_bytes + state_fields, SEEK_SET) == 0
        && fread(state, sizeof state, 1, file) == 1
        && fseek(file, 2 * page_bytes, SEEK_SET) == 0
        && fread(leaf, sizeof leaf, 1, file) == 1;
    if (fclose(file) != 0) { perror(path); return 1; }
    if (!read_headers) {
        fprintf(stderr, "%s: could not read initial state and catalog headers\n", path);
        return 1;
    }
    const uint64_t expected[] = { 0, 2, UINT64_MAX, 3, 16, 0, 0, 0 };
    for (size_t i = 0; i < sizeof expected / sizeof *expected; ++i) {
        if (little_endian_u64(state + 8 * i) != expected[i]) {
            fprintf(stderr, "%s: expected initial database state (field %zu)\n", path, i);
            return 1;
        }
    }
    /* FULL has already validated page two as the catalog tree root. */
    if (leaf[slot_count] || leaf[slot_count + 1]) {
        fprintf(stderr, "%s: expected an empty user catalog\n", path);
        return 1;
    }
    return 0;
}
static void publish_database(const char *action, const char *source, const char *destination)
{
    gs_connection c = open_database(source, 0, GS_OPEN_READ_ONLY);
    gs_administration_options options = HEADER(gs_administration_options);
    OK(gs_administration_options_default(&options));
    gs_backup_progress_info progress = backup_progress_record();
    gs_backup_job cleanup = {0};
    const uint8_t *path = (const uint8_t *)destination;
    size_t length = strlen(destination);
    int32_t status;
    if (strcmp(action, "backup") == 0)
        status = gs_backup(c, path, length, &options, &progress, &cleanup);
    else if (strcmp(action, "restore") == 0)
        status = gs_restore(c, path, length, NULL, &options, &progress, &cleanup);
    else
        status = gs_compact_to(c, path, length, &options, &progress, &cleanup);
    if (status != GS_OK) {
        fprintf(stderr, "%s: %s -> %s: state=%" PRId32 " phase=%" PRId32
            " effect=%" PRId32 " cleanup=%" PRId32 "\n",
            action, source, destination, progress.state, progress.phase, progress.effect, progress.cleanup_status);
    }
    complete_administration(c, status, &cleanup);
    close_database(&c);
    REQUIRE(progress.category == GS_OK && progress.state == GS_BACKUP_PUBLISHED &&
        progress.has_manifest && !progress.cleanup_pending && progress.cleanup_status == GS_OK);
}
static void scenario(gs_connection c)
{
    schema(c);
    REQUIRE(place_order(c, "00000000-0000-0000-0000-000000000001", 1, 1, 2) == GS_OK);
    REQUIRE(place_order(c, "00000000-0000-0000-0000-000000000001", 1, 1, 2) == GS_OK);
    autocommit_returning(c); immediate_atomicity(c); deferred_constraints(c); reports(c); integrity(c);
}
static void qualified(void)
{
    gs_capability_info capabilities = HEADER(gs_capability_info);
    OK(gs_capabilities(&capabilities));
    if (!capabilities.qualified_durable) {
        fprintf(stderr, "Native inventory acceptance requires qualified durable backend; qualified_durable=0. No scenario skipped or qualification overridden.\n");
        exit(1);
    }
}
static int64_t positive_id(const char *text)
{
    errno = 0; char *end = NULL; int64_t value = strtoll(text, &end, 10);
    REQUIRE(!errno && end && !*end && value > 0); return value;
}
static int usage(void)
{
    fputs("usage: inventory memory | native DB BACKUP RESTORE COMPACT | create DB\n"
          "       inventory place DB UUID ORDER_ID PRODUCT_ID QUANTITY | reconcile DB | reject-format DB\n"
          "       inventory create-empty DB | inspect-empty DB\n"
          "       inventory backup SOURCE DEST | restore SOURCE DEST | compact SOURCE DEST\n", stderr);
    return 2;
}
int main(int argc, char **argv)
{
    if (argc < 2) return usage();
    gs_runtime_options runtime = HEADER(gs_runtime_options);
    OK(gs_runtime_options_default(&runtime)); OK(gs_init(&runtime));
    defaults = (gs_open_options)HEADER(gs_open_options); OK(gs_open_options_default(&defaults));
    if (argc == 2 && strcmp(argv[1], "memory") == 0) {
        gs_connection c = open_database("", 0, GS_OPEN_MEMORY); scenario(c); provider_and_arrow(&c);
    } else if (argc == 3 && strcmp(argv[1], "reject-format") == 0) {
        gs_open_options readonly = defaults; readonly.flags = GS_OPEN_READ_ONLY;
        gs_connection c = {0};
        REQUIRE(gs_open((const uint8_t *)argv[2], strlen(argv[2]), &readonly, &c) == GS_FORMAT_UNSUPPORTED);
        if (c.object_id) OK(gs_close(&c));
    } else if (strcmp(argv[1], "create-empty") == 0 || strcmp(argv[1], "inspect-empty") == 0) {
        if (argc != 3) return usage();
        int create = strcmp(argv[1], "create-empty") == 0;
        if (create) qualified();
        gs_connection c = open_database(argv[2], create, create ? 0 : GS_OPEN_READ_ONLY);
        int result = create ? 0 : inspect_empty(c, argv[2]);
        close_database(&c);
        OK(gs_shutdown());
        return result;
    } else if (strcmp(argv[1], "backup") == 0 || strcmp(argv[1], "restore") == 0 || strcmp(argv[1], "compact") == 0) {
        if (argc != 4) return usage();
        qualified();
        publish_database(argv[1], argv[2], argv[3]);
    } else {
        qualified();
        if (argc == 6 && strcmp(argv[1], "native") == 0) {
            gs_connection c = open_database(argv[2], 1, 0); scenario(c); provider_and_arrow(&c);
            c = open_database(argv[2], 0, 0);
            /* Reopen proves all rows of the finalized RETURNING mutation survived. */
            REQUIRE(scalar(c, "SELECT price_cents FROM products WHERE id=1") == 1251);
            REQUIRE(scalar(c, "SELECT price_cents FROM products WHERE id=2") == 201);
            reconcile(c); administration(c, argv[3], argv[4], argv[5]); OK(gs_close(&c));
        } else if (argc == 3 && strcmp(argv[1], "create") == 0) {
            gs_connection c = open_database(argv[2], 1, 0); schema(c); OK(gs_close(&c));
        } else if (argc == 3 && strcmp(argv[1], "reconcile") == 0) {
            gs_connection c = open_database(argv[2], 0, 0); reconcile(c); integrity(c); OK(gs_close(&c));
        } else if (argc == 7 && strcmp(argv[1], "place") == 0) {
            gs_connection c = open_database(argv[2], 0, 0);
            int32_t status = place_order(c, argv[3], positive_id(argv[4]), positive_id(argv[5]), positive_id(argv[6]));
            if (status == GS_COMMIT_UNKNOWN) {
                fprintf(stderr, "COMMIT_UNKNOWN: reopen and inspect this operation UUID using the same place command before retrying.\n");
                /* Never retry, inspect data, or assume outcome on this connection. */
                return 17;
            }
            REQUIRE(status == GS_OK); OK(gs_close(&c));
        } else { fprintf(stderr, "invalid inventory arguments\n"); return 2; }
    }
    OK(gs_shutdown()); return 0;
}
