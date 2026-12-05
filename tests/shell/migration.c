#include "shell.h"

#include <assert.h>
#include <string.h>

#define SQL(s, text) assert(sh_exec((s), (text), sizeof(text) - 1) == 0)

static void open_database(sh_shell *shell, const char *path)
{
    gs_open_options options = SH_HEADER(gs_open_options);
    assert(gs_open_options_default(&options) == GS_OK);
    options.flags = path ? GS_OPEN_READ_ONLY : GS_OPEN_MEMORY;
    assert(gs_open((const uint8_t *)path,path ? strlen(path) : 0,&options,&shell->connection) == GS_OK);
}

static int plan(sh_shell *source, sh_shell *stage, const char *text)
{
    FILE *script = tmpfile();
    assert(script && fputs(text,script) >= 0 && fseek(script,0,SEEK_SET) == 0);
    int result = sh_migration_plan(source,stage,script);
    assert(fclose(script) == 0);
    uint32_t transaction;
    assert(gs_transaction_state(stage->connection,&transaction) == GS_OK && transaction == GS_STATE_AUTOCOMMIT);
    return result;
}

static void integers(sh_shell *shell, const char *sql, const int64_t *values, size_t count)
{
    gs_statement statement = {0};
    assert(gs_prepare(shell->connection,(const uint8_t *)sql,strlen(sql),&statement) == GS_OK);
    for (size_t i = 0; i < count; i++) {
        gs_value value;
        assert(gs_step(statement) == GS_ROW && gs_column(statement,0,&value) == GS_OK);
        assert(value.descriptor.tag == GS_TYPE_BIGINT && !value.is_null && value.integer == values[i]);
    }
    assert(gs_step(statement) == GS_DONE && gs_finalize(&statement) == GS_OK);
}

static void typed(sh_shell *source, sh_shell *stage)
{
    SQL(source,"CREATE TABLE seed(id BIGINT PRIMARY KEY, label TEXT, raw BLOB, amount DECIMAL(18,2),"
               " d DATE, moment TIMESTAMP, ratio DOUBLE, live BOOLEAN)");
    SQL(source,"INSERT INTO seed VALUES"
               "(1,'café',X'00ff',CAST(-0.25 AS DECIMAL(18,2)),DATE '0001-01-01',TIMESTAMP '1969-12-31T23:59:59.999999Z',-1.25e0,TRUE),"
               "(2,'',X'',CAST(0.00 AS DECIMAL(18,2)),DATE '9999-12-31',NULL,0.0e0,FALSE),"
               "(3,NULL,NULL,NULL,NULL,NULL,NULL,NULL),"
               "(4,'standalone',X'01',CAST(3.99 AS DECIMAL(18,2)),NULL,NULL,0.5e0,TRUE),"
               "(5,'last',X'00',CAST(1.25 AS DECIMAL(18,2)),NULL,NULL,100e0,TRUE)");
    assert(plan(source,stage,
        "CREATE TABLE target(k BIGINT PRIMARY KEY, note TEXT, raw BLOB, amount DECIMAL(18,2),"
        " d DATE, moment TIMESTAMP, ratio DOUBLE, live BOOLEAN, doubled BIGINT GENERATED ALWAYS AS (k*2) STORED);\n"
        "CREATE INDEX target_cover ON target(k) INCLUDE(note,doubled) WHERE live;\n"
        ".copy 2\nSELECT id+100,label,raw,amount,d,moment,ratio,live FROM seed ORDER BY id;\n"
        "INSERT INTO target(k,note,raw,amount,d,moment,ratio,live) VALUES (?,?,?,?,?,?,?,?);\n"
        ".check\nSELECT COUNT(*)=5 FROM target;\n"
        ".check\nSELECT doubled=202 FROM target WHERE live AND k=101; -- assertions read only the staged database\n") == 0);
    integers(stage,"SELECT k FROM target WHERE live AND k>=101 ORDER BY k",(int64_t[]){101,104,105},3);
    integers(source,"SELECT id FROM seed ORDER BY id",(int64_t[]){1,2,3,4,5},5);
    gs_statement statement = {0};
    const char query[] = "SELECT note,raw,amount,d,moment,ratio,live FROM target WHERE k<=103 ORDER BY k";
    assert(gs_prepare(stage->connection,(const uint8_t *)query,sizeof query - 1,&statement) == GS_OK);
    gs_value cells[7];
    assert(gs_step(statement) == GS_ROW);
    for (uint32_t i = 0; i < 7; i++) assert(gs_column(statement,i,&cells[i]) == GS_OK && !cells[i].is_null);
    assert(cells[0].descriptor.tag == GS_TYPE_TEXT && cells[0].bytes.size == 5 && !memcmp(cells[0].bytes.data,"café",5));
    assert(cells[1].descriptor.tag == GS_TYPE_BLOB && cells[1].bytes.size == 2 && !memcmp(cells[1].bytes.data,"\x00\xff",2));
    assert(cells[2].descriptor.tag == GS_TYPE_DECIMAL && cells[2].descriptor.precision == 18 && cells[2].descriptor.scale == 2 && cells[2].integer == -25);
    assert(cells[3].descriptor.tag == GS_TYPE_DATE && cells[3].integer == 0);
    assert(cells[4].descriptor.tag == GS_TYPE_TIMESTAMP && cells[4].integer == -1);
    assert(cells[5].descriptor.tag == GS_TYPE_DOUBLE && cells[5].real == -1.25);
    assert(cells[6].descriptor.tag == GS_TYPE_BOOLEAN && cells[6].integer == 1);
    assert(gs_step(statement) == GS_ROW);
    for (uint32_t i = 0; i < 2; i++) assert(gs_column(statement,i,&cells[i]) == GS_OK && !cells[i].is_null && !cells[i].bytes.size);
    assert(gs_step(statement) == GS_ROW);
    for (uint32_t i = 0; i < 7; i++) assert(gs_column(statement,i,&cells[i]) == GS_OK && cells[i].is_null);
    assert(gs_step(statement) == GS_DONE && gs_finalize(&statement) == GS_OK);
    gs_administration_options options = SH_HEADER(gs_administration_options);
    gs_integrity_result integrity = SH_HEADER(gs_integrity_result);
    gs_backup_job cleanup = {0};
    assert(gs_administration_options_default(&options) == GS_OK);
    assert(gs_integrity_check(stage->connection,&options,&integrity,&cleanup) == GS_OK && !cleanup.object_id);
    assert(integrity.rows_checked == 5 && integrity.index_entries == 8);
}

static void failed(sh_shell *source, sh_shell *stage)
{
    assert(plan(source,stage,
        "CREATE TABLE partial(k BIGINT PRIMARY KEY);\n"
        ".copy 2\nSELECT CASE WHEN id=4 THEN 2 ELSE id END FROM seed ORDER BY id;\n"
        "INSERT INTO partial VALUES (?);\n.check\nSELECT TRUE;\n") == SH_SQL);
    integers(stage,"SELECT k FROM partial ORDER BY k",(int64_t[]){1,2},2);
    assert(plan(source,stage,".check\nDELETE FROM partial RETURNING TRUE;\n") == SH_SQL);
    assert(plan(source,stage,".check\nSELECT CAST(NULL AS BOOLEAN);\n") == SH_DATA);
    assert(plan(source,stage,".check\nSELECT TRUE WHERE FALSE;\n") == SH_DATA);
    assert(plan(source,stage,".check\nSELECT TRUE UNION ALL SELECT TRUE;\n") == SH_DATA);
    assert(plan(source,stage,".check\nSELECT TRUE;\nDELETE FROM partial;\n") == SH_USAGE);
    assert(plan(source,stage,".copy 2\nSELECT id FROM seed;\n") == SH_USAGE);
    assert(plan(source,stage,".copy 0\n") == SH_USAGE);
    assert(plan(source,stage,".copy 4097\n") == SH_USAGE);
    assert(plan(source,stage,"BEGIN;\n.check\nSELECT TRUE;\n") == SH_USAGE);
    integers(stage,"SELECT k FROM partial ORDER BY k",(int64_t[]){1,2},2);
    assert(plan(source,stage,
        ".copy 1\nSELECT id FROM seed WHERE id=100;\nINSERT INTO partial VALUES (?);\n"
        ".check\nSELECT COUNT(*)=2 FROM partial;\n") == 0);
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    gs_runtime_options runtime = SH_HEADER(gs_runtime_options);
    assert(gs_runtime_options_default(&runtime) == GS_OK && gs_init(&runtime) == GS_OK);
    sh_shell source = {0}, stage = {0};
    open_database(&source,NULL);
    open_database(&stage,NULL);
    typed(&source,&stage);
    failed(&source,&stage);
    assert(gs_close(&source.connection) == GS_OK);
    open_database(&source,argv[1]);
    assert(plan(&source,&stage,
        "CREATE TABLE native_copy(id BIGINT PRIMARY KEY, title TEXT, raw BLOB);\n"
        ".copy 3\nSELECT id,title,data FROM document ORDER BY id;\nINSERT INTO native_copy VALUES (?,?,?);\n"
        ".check\nSELECT OCTET_LENGTH(raw)=6200 FROM native_copy WHERE id=1;\n") == 0);
    integers(&stage,"SELECT id FROM native_copy ORDER BY id",(int64_t[]){1,2,3,4},4);
    assert(gs_close(&stage.connection) == GS_OK && gs_close(&source.connection) == GS_OK);
    assert(gs_shutdown() == GS_OK);
    puts("offline migration: typed copy, native read-only source, bounded rollback, and read-only assertions passed");
}
