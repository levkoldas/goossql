#ifndef GOOSSQL_SHELL_H
#define GOOSSQL_SHELL_H
#include "goossql.h"
#include <stddef.h>
#include <stdio.h>

#define SH_HEADER(T) { .struct_size = sizeof(T), .abi_revision = GS_ABI_REVISION }
#define SH_SQL_MAX ((size_t)1048576)
#define SH_COLUMNS_MAX 1024
/* Stable process classes, independent of engine category numbers. */
enum { SH_SUCCESS=0, SH_USAGE=2, SH_SQL=3, SH_IO=4, SH_DATA=5, SH_RESOURCE=6, SH_INTERNAL=7 };
typedef struct {
    int header;
    unsigned char delimiter, quote;
    const char *null_marker, *newline;
    size_t max_field, max_row, batch_bytes, batch_rows;
    int utf8_blob, atomic;
} sh_csv_options;
typedef struct {
    gs_connection connection;
    sh_csv_options csv;
    gs_statement_counters_info last_counters;
    int json, quit, stats, has_counters;
} sh_shell;
int sh_status(int32_t status);
int sh_error(sh_shell *, gs_statement, int32_t, const char *);
int sh_finish(sh_shell *, gs_statement *, int);
int sh_exec(sh_shell *, const char *, size_t);
int sh_query(sh_shell *, const char *, size_t, FILE *, int, int);
int sh_import(sh_shell *, const char *, const char *, const sh_csv_options *);
int sh_csv_options_parse(sh_csv_options *, int, char **);
int sh_csv_write(FILE *, const unsigned char *, size_t, int, const sh_csv_options *);
int sh_utf8(const unsigned char *, size_t);
int sh_script(sh_shell *, FILE *);
int sh_command(sh_shell *, char *);
int sh_json_string(FILE *, const unsigned char *, size_t);
int sh_migration_plan(sh_shell *source, sh_shell *stage, FILE *input);
int sh_migrate(const char *source_path, const char *destination, const char *plan_path);
int sh_snapshot(sh_shell *, gs_statement, int);
int sh_print_counters(FILE *, const gs_statement_counters_info *);
typedef int (*sh_statement_fn)(void *, const char *, size_t);
typedef int (*sh_command_fn)(void *, char *);
int sh_split(FILE *, void *, sh_statement_fn, sh_command_fn, const int *);
#endif
