#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#include "formats.h"

int LLVMFuzzerInitialize(int *argc, char ***argv)
{
    goose_init(*argc, *argv);
    if (atexit(goose_exit) != 0)
        abort();
    return 0;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    if (size <= INT64_MAX)
        GOOSSQL_FORMAT_ENTRY((sl_u8){.data = (uint8_t *)data, .len = (int64_t)size});
    return 0;
}
