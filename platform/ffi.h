#ifndef GOOSSQL_PLATFORM_FFI_H
#define GOOSSQL_PLATFORM_FFI_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Borrowed address only: Goose keeps the source live through the native call. */
uint64_t goose_sql_native_address(const uint8_t *byte);
uint32_t goose_sql_native_little_endian(void);
uint32_t goose_sql_native_alignment(void);
uint32_t goose_sql_crc32c_slice(uint32_t state, const uint8_t *data, uint64_t length);
#ifdef __cplusplus
}
#endif
#endif
