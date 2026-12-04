#include "goossql.h"
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define HEADER(T) { .struct_size = sizeof(T), .abi_revision = GS_ABI_REVISION }
#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "inventory report line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
#define OK(x) REQUIRE((x) == GS_OK)

/* The host wire report is deliberately not an engine file format. Each column
 * carries its public descriptor; text/blob/name bytes are hex, NULL is N.
 * Ordered row traversal is O(rows * columns), bounded by the borrowed row and
 * a fixed 256-byte name buffer. No compiler-generated header is consumed. */
static const char *queries[] = {
    "SELECT id,sku,stock,initial_stock,price_cents,active,category FROM products ORDER BY id",
    "SELECT id,operation_uuid,product_id,quantity,unit_price_cents,total,note,receipt FROM orders ORDER BY id",
    "SELECT id,order_id,product_id,delta,operation_uuid FROM stock_movements ORDER BY id",
    "SELECT o.id,p.sku,o.total,SUM(o.total) OVER (PARTITION BY p.category ORDER BY o.id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_total FROM orders o JOIN products p ON p.id=o.product_id ORDER BY o.id"
};
static void hex(const uint8_t *bytes, uint64_t count)
{
    static const char digits[] = "0123456789abcdef";
    for (uint64_t i = 0; i < count; ++i) {
        REQUIRE(putchar(digits[bytes[i] >> 4]) != EOF);
        REQUIRE(putchar(digits[bytes[i] & 15]) != EOF);
    }
}
int inventory_public_report(void)
{
    const char *path = getenv("INVENTORY_DATABASE");
    REQUIRE(path && *path);
    gs_runtime_options runtime = HEADER(gs_runtime_options);
    OK(gs_runtime_options_default(&runtime)); OK(gs_init(&runtime));
    gs_open_options options = HEADER(gs_open_options);
    OK(gs_open_options_default(&options)); options.flags = GS_OPEN_READ_ONLY;
    gs_connection connection = {0};
    OK(gs_open((const uint8_t *)path, strlen(path), &options, &connection));
    for (size_t q = 0; q < sizeof(queries) / sizeof(queries[0]); ++q) {
        gs_statement s = {0}; OK(gs_prepare(connection, (const uint8_t *)queries[q], strlen(queries[q]), &s));
        uint64_t count = 0; OK(gs_column_count(s, &count));
        REQUIRE(printf("Q\t%zu\n", q) > 0);
        for (uint32_t i = 0; i < count; ++i) {
            gs_type type = {0}; OK(gs_column_type(s, i, &type));
            uint64_t required = 0; OK(gs_column_name(s, i, NULL, 0, &required));
            REQUIRE(required <= 256); uint8_t name[256];
            OK(gs_column_name(s, i, name, required, &required));
            REQUIRE(printf("C\t%u\t%u\t%u\t", type.tag, type.precision, type.scale) > 0);
            hex(name, required); REQUIRE(putchar('\n') != EOF);
        }
        int32_t status;
        while ((status = gs_step(s)) == GS_ROW) {
            REQUIRE(putchar('R') != EOF);
            for (uint32_t i = 0; i < count; ++i) {
                gs_value value = {0}; OK(gs_column(s, i, &value)); REQUIRE(putchar('\t') != EOF);
                if (value.is_null) REQUIRE(putchar('N') != EOF);
                else if (value.descriptor.tag == GS_TYPE_TEXT || value.descriptor.tag == GS_TYPE_BLOB) {
                    REQUIRE(putchar('X') != EOF); hex(value.bytes.data, value.bytes.size);
                } else if (value.descriptor.tag == GS_TYPE_BOOLEAN || value.descriptor.tag == GS_TYPE_BIGINT) {
                    REQUIRE(printf("I%" PRId64, value.integer) > 0);
                } else { fprintf(stderr, "unexpected inventory report type %u\n", value.descriptor.tag); exit(1); }
            }
            REQUIRE(putchar('\n') != EOF);
        }
        REQUIRE(status == GS_DONE); OK(gs_finalize(&s));
    }
    OK(gs_close(&connection)); OK(gs_shutdown());
    REQUIRE(fflush(stdout) == 0); return 0;
}
#ifndef INVENTORY_GOOSE
int main(int argc, char **argv)
{
    (void)argv;
    if (argc != 1) { fprintf(stderr, "set INVENTORY_DATABASE and invoke inventory-report without arguments\n"); return 2; }
    return inventory_public_report();
}
#endif
