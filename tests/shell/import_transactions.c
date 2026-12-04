#define _POSIX_C_SOURCE 200809L
#include "shell.h"
#include <assert.h>
#include <stdlib.h>
#include <unistd.h>

static void check_count(gs_connection connection, int64_t expected)
{
    const char sql[]="SELECT COUNT(*) FROM records";
    gs_statement statement={0};
    assert(gs_prepare(connection,(const uint8_t *)sql,sizeof sql-1,&statement)==GS_OK);
    assert(gs_step(statement)==GS_ROW);
    gs_value value;
    assert(gs_column(statement,0,&value)==GS_OK && value.descriptor.tag==GS_TYPE_BIGINT && !value.is_null && value.integer==expected);
    assert(gs_step(statement)==GS_DONE && gs_finalize(&statement)==GS_OK);
}
int main(void)
{
    char directory[]="build/tools/tmp/shell-import-XXXXXX";
    assert(mkdtemp(directory));
    char input[sizeof directory+16];
    assert(snprintf(input,sizeof input,"%s/input.csv",directory)>0);
    FILE *file=fopen(input,"wx"); assert(file);
    assert(fputs("a\n1\n2\n1\n",file)>=0 && fclose(file)==0);
    gs_runtime_options runtime=SH_HEADER(gs_runtime_options);
    assert(gs_runtime_options_default(&runtime)==GS_OK && gs_init(&runtime)==GS_OK);
    for (int atomic=0;atomic<=1;atomic++) {
        sh_shell shell={0};
        gs_open_options options=SH_HEADER(gs_open_options);
        assert(gs_open_options_default(&options)==GS_OK); options.flags=GS_OPEN_MEMORY;
        assert(gs_open(NULL,0,&options,&shell.connection)==GS_OK);
        const char create[]="CREATE TABLE records(a BIGINT PRIMARY KEY)";
        const char seed[]="INSERT INTO records VALUES(99)";
        assert(sh_exec(&shell,create,sizeof create-1)==0 && sh_exec(&shell,seed,sizeof seed-1)==0);
        sh_csv_options csv={.header=1,.delimiter=',',.quote='"',.null_marker="\\N",.newline="\n",
            .max_field=1024,.max_row=4096,.batch_bytes=4096,.batch_rows=2,.atomic=atomic};
        assert(sh_import(&shell,input,"records",&csv)==SH_SQL);
        uint32_t state=UINT32_MAX;
        assert(gs_transaction_state(shell.connection,&state)==GS_OK && state==GS_STATE_AUTOCOMMIT);
        check_count(shell.connection,atomic ? 1 : 3);
        assert(gs_close(&shell.connection)==GS_OK);
    }
    assert(gs_shutdown()==GS_OK);
    assert(unlink(input)==0 && rmdir(directory)==0);
    puts("CSV batch resets preserve whole-file rollback, per-batch commits and prior committed rows");
    return 0;
}
