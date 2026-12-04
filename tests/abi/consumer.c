#include "foundation.h"
#include <assert.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
    goose_init(argc, argv);
    int64_t output = 42;
    assert(goose_sql_probe_add(INT64_MAX, 1, &output) == 1005);
    assert(output == 42);
    assert(goose_sql_probe_add(INT64_MIN, INT64_MAX, &output) == 0);
    assert(output == -1);
    uint8_t check[] = "123456789";
    assert(goose_sql_probe_crc((sl_u8){check, 9}) == UINT32_C(0xe3069283));
    uint8_t invalid[] = {0xed, 0xa0, 0x80};
    assert(goose_sql_probe_utf8((sl_u8){invalid, sizeof invalid}) == 1004);
    uint8_t valid[] = {0, 0xf0, 0x9f, 0xa6, 0x86};
    assert(goose_sql_probe_utf8((sl_u8){valid, sizeof valid}) == 0);
    a32_u8 digest;
    uint8_t abc[] = "abc";
    const uint8_t expected[32] = {
        0xba,0x78,0x16,0xbf,0x8f,0x01,0xcf,0xea,
        0x41,0x41,0x40,0xde,0x5d,0xae,0x22,0x23,
        0xb0,0x03,0x61,0xa3,0x96,0x17,0x7a,0x9c,
        0xb4,0x10,0xff,0x61,0xf2,0x00,0x15,0xad
    };
    assert(goose_sql_probe_sha256((sl_u8){abc, 3}, &digest) == 0);
    assert(memcmp(digest.e, expected, sizeof expected) == 0);
    goose_exit();
    goose_init(argc, argv);
    assert(goose_sql_probe_add(1, 2, &output) == 0 && output == 3);
    goose_exit();
    puts("independent C foundation consumer passed");
    return 0;
}
