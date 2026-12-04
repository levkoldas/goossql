#define _POSIX_C_SOURCE 200809L
#include "recovery_fixture.h"
#include <openssl/evp.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* RFC 3720 Appendix B.4 reflected Castagnoli recurrence. Fixture construction
 * is O(database bytes) copying plus O(4096) authentication, O(1) bounded scratch.
 * Wire offsets are the Revised PDF journal/state layout, not Goose ABI layouts. */
static uint32_t checksum(const unsigned char *bytes, size_t length, size_t zero)
{
    uint32_t crc=UINT32_MAX;
    for (size_t i=0;i<length;i++) {
        crc^=i>=zero && i-zero<4 ? 0 : bytes[i];
        for (unsigned bit=0;bit<8;bit++) crc=(crc>>1)^(UINT32_C(0x82f63b78)&(0u-(crc&1u)));
    }
    return crc^UINT32_MAX;
}
static uint64_t number(const unsigned char *bytes, size_t width)
{
    uint64_t value=0;
    for (size_t i=0;i<width;i++) value|=(uint64_t)bytes[i]<<(8*i);
    return value;
}
static void put(unsigned char *bytes, size_t width, uint64_t value)
{
    for (size_t i=0;i<width;i++) bytes[i]=(unsigned char)(value>>(8*i));
}
static int io_error(void) { return errno ? errno : EIO; }
static void close_file(FILE *file, bench_fixture_result *result)
{
    if (file && fclose(file)) {
        int error=io_error();
        if (!result->error) result->error=error;
        else if (!result->cleanup_error) result->cleanup_error=error;
    }
}
static int synchronize(FILE *file)
{
    if (fflush(file) || fsync(fileno(file))) return io_error();
    return 0;
}
bench_fixture_result bench_recovery_fixture(const char *source, const char *database,
                                           const char *journal, int committed)
{
    bench_fixture_result result={0};
    FILE *input=NULL,*main_file=NULL,*journal_file=NULL;
    unsigned char identity[4096],state[4096],envelope[20480],copy[65536];
    size_t journal_bytes=committed ? 20480 : 16384;
    memset(envelope,0,journal_bytes);
    struct stat info;
    input=fopen(source,"rb");
    if (!input) { result.error=io_error(); goto cleanup; }
    if (fstat(fileno(input),&info)) { result.error=io_error(); goto cleanup; }
    if (!S_ISREG(info.st_mode) || info.st_size<12288 || info.st_size%4096) {
        result.error=EINVAL; goto cleanup;
    }
    if (fread(identity,1,sizeof identity,input)!=sizeof identity || fread(state,1,sizeof state,input)!=sizeof state) {
        result.error=ferror(input) ? io_error() : EINVAL; goto cleanup;
    }
    uint64_t sequence=number(state+64,8),bytes=(uint64_t)info.st_size;
    if (memcmp(identity,"GSPG",4) || memcmp(identity+64,"GOOSESQL",8) ||
        number(identity+4,2)!=1 || number(identity+8,8)!=0 ||
        number(identity+32,4)!=checksum(identity,sizeof identity,32) ||
        memcmp(state,"GSPG",4) || number(state+4,2)!=2 || number(state+8,8)!=1 ||
        number(state+24,8)!=sequence || number(state+88,8)!=bytes/4096 ||
        number(state+32,4)!=checksum(state,sizeof state,32) || sequence==UINT64_MAX) {
        result.error=EINVAL; goto cleanup;
    }
    memcpy(envelope,"GSJOUR01",8); memcpy(envelope+8,identity+80,16);
    /* Deterministic fixture nonce, not a production transaction nonce. Each
     * repetition has a fresh private namespace and the identical input image. */
    memcpy(envelope+24,identity+80,16); envelope[24]^=0x42;
    for (size_t i=0;i<8;i++) envelope[32+i]^=(unsigned char)(sequence>>(8*i));
    put(envelope+40,8,bytes); put(envelope+48,8,sequence); put(envelope+56,8,sequence+1);
    put(envelope+64,8,1); put(envelope+72,8,12288); put(envelope+80,4,4096);
    put(envelope+84,4,checksum(envelope,4096,84));
    put(envelope+4096,8,1); put(envelope+4104,4,checksum(state,sizeof state,SIZE_MAX));
    memcpy(envelope+4112,state,sizeof state);
    unsigned char hash[32]; unsigned int hash_bytes=0;
    EVP_MD_CTX *digest=EVP_MD_CTX_new();
    if (!digest) { result.error=ENOMEM; goto cleanup; }
    int hashed=EVP_DigestInit_ex(digest,EVP_sha256(),NULL)==1 &&
        EVP_DigestUpdate(digest,envelope,12288)==1 && EVP_DigestFinal_ex(digest,hash,&hash_bytes)==1;
    EVP_MD_CTX_free(digest);
    if (!hashed || hash_bytes!=32) { result.error=EIO; goto cleanup; }
    unsigned char *seal=envelope+12288,*marker=envelope+16384;
    memcpy(seal,"GSPREP01",8); memcpy(seal+8,envelope+24,16);
    put(seal+24,8,12288); put(seal+32,8,1); memcpy(seal+40,hash,32);
    put(seal+72,4,checksum(seal,4096,72));
    if (committed) {
        memcpy(marker,"GSCOMT01",8); memcpy(marker+8,envelope+24,16); memcpy(marker+24,hash,32);
        put(marker+56,8,sequence+1); put(marker+64,8,bytes); put(marker+72,4,checksum(marker,4096,72));
    }
    main_file=fopen(database,"wbx");
    if (!main_file) { result.error=io_error(); goto cleanup; }
    if (fwrite(identity,1,sizeof identity,main_file)!=sizeof identity || fwrite(state,1,sizeof state,main_file)!=sizeof state) {
        result.error=io_error(); goto cleanup;
    }
    for (;;) {
        size_t count=fread(copy,1,sizeof copy,input);
        if (count && fwrite(copy,1,count,main_file)!=count) { result.error=io_error(); goto cleanup; }
        if (count<sizeof copy) {
            if (ferror(input)) { result.error=io_error(); goto cleanup; }
            break;
        }
    }
    journal_file=fopen(journal,"wbx");
    if (!journal_file) { result.error=io_error(); goto cleanup; }
    if (fwrite(envelope,1,journal_bytes,journal_file)!=journal_bytes) { result.error=io_error(); goto cleanup; }
    result.error=synchronize(journal_file); if (result.error) goto cleanup;
    if (committed) {
        put(state+24,8,sequence+1); put(state+64,8,sequence+1);
        put(state+32,4,checksum(state,sizeof state,32));
    } else {
        /* A genuinely torn state forces PREPARED recovery to replay its image. */
        memset(state,0,sizeof state/2);
    }
    if (fseek(main_file,4096,SEEK_SET) || fwrite(state,1,sizeof state,main_file)!=sizeof state) {
        result.error=io_error(); goto cleanup;
    }
    result.error=synchronize(main_file);
cleanup:
    close_file(journal_file,&result); close_file(main_file,&result); close_file(input,&result);
    return result;
}

bench_fixture_result bench_recovery_fixture_verify(const char *source, const char *database,
                                                  const char *journal, int committed)
{
    bench_fixture_result result={0};
    FILE *input=NULL,*recovered=NULL,*pending=NULL;
    unsigned char before[8192],after[8192];
    struct stat original_info,recovered_info;
    input=fopen(source,"rb");
    if (!input) { result.error=io_error(); goto cleanup; }
    recovered=fopen(database,"rb");
    if (!recovered) { result.error=io_error(); goto cleanup; }
    if (fstat(fileno(input),&original_info) || fstat(fileno(recovered),&recovered_info)) {
        result.error=io_error(); goto cleanup;
    }
    if (fread(before,1,sizeof before,input)!=sizeof before || fread(after,1,sizeof after,recovered)!=sizeof after) {
        result.error=ferror(input) || ferror(recovered) ? io_error() : EINVAL; goto cleanup;
    }
    unsigned char *expected=before+4096;
    if (original_info.st_size!=recovered_info.st_size || memcmp(before,after,4096) ||
        checksum(expected,4096,32)!=number(expected+32,4)) { result.error=EINVAL; goto cleanup; }
    uint64_t sequence=number(expected+64,8);
    if (committed) {
        if (sequence==UINT64_MAX) { result.error=EINVAL; goto cleanup; }
        put(expected+24,8,sequence+1); put(expected+64,8,sequence+1);
        put(expected+32,4,checksum(expected,4096,32));
    }
    if (memcmp(expected,after+4096,4096)) { result.error=EINVAL; goto cleanup; }
    pending=fopen(journal,"rb");
    if (pending) result.error=EEXIST;
    else if (errno!=ENOENT) result.error=io_error();
cleanup:
    close_file(pending,&result); close_file(recovered,&result); close_file(input,&result);
    return result;
}
