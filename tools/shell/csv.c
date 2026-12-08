#include "shell.h"
#include <errno.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* RFC 3629 section 4 byte ranges, including overlong/surrogate exclusions. */
int sh_utf8(const unsigned char *p, size_t n)
{
    size_t i = 0;
    while (i < n) {
        unsigned c = p[i++], need, lo = 0x80, hi = 0xbf;
        if (c < 0x80) continue;
        if (c >= 0xc2 && c <= 0xdf) need = 1;
        else if (c >= 0xe0 && c <= 0xef) { need = 2; if (c == 0xe0) lo=0xa0; if (c == 0xed) hi=0x9f; }
        else if (c >= 0xf0 && c <= 0xf4) { need = 3; if (c == 0xf0) lo=0x90; if (c == 0xf4) hi=0x8f; }
        else return 0;
        if (n-i < need || p[i] < lo || p[i] > hi) return 0;
        i++;
        while (--need) { if (p[i] < 0x80 || p[i] > 0xbf) return 0; i++; }
    }
    return 1;
}
static int positive(const char *p, size_t *out)
{
    if (!*p) return 0;
    size_t n=0;
    for (; *p; p++) {
        if (*p < '0' || *p > '9' || n > (SIZE_MAX-(unsigned)(*p-'0'))/10) return 0;
        n=n*10+(unsigned)(*p-'0');
    }
    if (!n) return 0;
    *out=n; return 1;
}
int sh_csv_options_parse(sh_csv_options *o, int argc, char **argv)
{
    for (int i=0; i<argc; i++) {
        const char *a=argv[i];
        if (!strcmp(a,"--header=on")) o->header=1;
        else if (!strcmp(a,"--header=off")) o->header=0;
        else if (!strncmp(a,"--delimiter=",12)) {
            const char *v=a+12;
            if (!strcmp(v,"tab")) o->delimiter='\t';
            else if (v[0] && !v[1]) o->delimiter=(unsigned char)v[0];
            else goto invalid;
        } else if (!strncmp(a,"--quote=",8)) {
            const char *v=a+8;
            if (!v[0] || v[1]) goto invalid;
            o->quote=(unsigned char)v[0];
        } else if (!strncmp(a,"--null=",7)) o->null_marker=a+7;
        else if (!strcmp(a,"--newline=lf")) o->newline="\n";
        else if (!strcmp(a,"--newline=crlf")) o->newline="\r\n";
        else if (!strcmp(a,"--utf8=strict")) o->utf8_blob=0;
        else if (!strcmp(a,"--utf8=blob")) o->utf8_blob=1;
        else if (!strcmp(a,"--transaction=atomic")) o->atomic=1;
        else if (!strcmp(a,"--transaction=per-batch")) o->atomic=0;
        else if (!strncmp(a,"--max-field=",12)) { if (!positive(a+12,&o->max_field)) goto invalid; }
        else if (!strncmp(a,"--max-row=",10)) { if (!positive(a+10,&o->max_row)) goto invalid; }
        else if (!strncmp(a,"--batch-bytes=",14)) { if (!positive(a+14,&o->batch_bytes)) goto invalid; }
        else if (!strncmp(a,"--batch-rows=",13)) { if (!positive(a+13,&o->batch_rows)) goto invalid; }
        else goto invalid;
    }
    if (o->delimiter == o->quote || o->delimiter < 1 || o->delimiter >= 128 ||
        o->quote < 32 || o->quote >= 127 || o->delimiter == '\n' || o->delimiter == '\r' ||
        o->max_field > o->max_row || o->max_row > 64*1024*1024 || o->batch_bytes > 64*1024*1024 ||
        o->batch_rows > 65536) goto invalid;
    for (const unsigned char *p=(const unsigned char *)o->null_marker; *p; p++)
        if (*p == o->quote || *p == o->delimiter || *p == '\n' || *p == '\r') goto invalid;
    if (!sh_utf8((const unsigned char *)o->null_marker,strlen(o->null_marker))) goto invalid;
    return 0;
invalid:
    fputs("shell: invalid CSV option or bound\n",stderr); return SH_USAGE;
}
int sh_csv_write(FILE *f, const unsigned char *p, size_t n, int null, const sh_csv_options *o)
{
    if (null) return fputs(o->null_marker,f) == EOF ? SH_IO : 0;
    int quoted = n == strlen(o->null_marker) && !memcmp(p,o->null_marker,n);
    for (size_t i=0; i<n; i++) if (p[i] == o->delimiter || p[i] == o->quote || p[i] == '\n' || p[i] == '\r') quoted=1;
    if (quoted && fputc(o->quote,f) == EOF) return SH_IO;
    for (size_t i=0; i<n; i++) {
        if (p[i] == o->quote && fputc(o->quote,f) == EOF) return SH_IO;
        if (fputc(p[i],f) == EOF) return SH_IO;
    }
    return quoted && fputc(o->quote,f) == EOF ? SH_IO : 0;
}
typedef struct { size_t offset, size; int quoted; } field;
typedef struct {
    FILE *file;
    unsigned char *data;
    field fields[SH_COLUMNS_MAX];
    size_t size, count;
    uint64_t row;
} reader;
static int data_error(uint64_t row, size_t col, const char *why)
{
    fprintf(stderr,"shell: CSV row=%" PRIu64 " column=%zu: %s\n",row,col,why);
    return SH_DATA;
}
/* RFC 4180 section 2 escaped/non-escaped field automaton, generalized only by
 * explicit delimiter, quote and record-newline options. A record uses one
 * bounded arena; nothing grows with the length of the input file. */
static int record(reader *r, const sh_csv_options *o, int *eof)
{
    r->size=0; r->count=0; *eof=0;
    int c=fgetc(r->file);
    if (c == EOF) {
        if (ferror(r->file)) { perror("shell: CSV read"); return SH_IO; }
        *eof=1; return 0;
    }
    r->row++;
    for (;;) {
        if (r->count == SH_COLUMNS_MAX) return data_error(r->row,r->count+1,"column limit exceeded");
        field *v=&r->fields[r->count++];
        v->offset=r->size; v->size=0; v->quoted=c == o->quote;
        int state=v->quoted ? 1 : 0;
        if (v->quoted) c=fgetc(r->file);
        for (;;) {
            if (c == EOF) {
                if (ferror(r->file)) { perror("shell: CSV read"); return SH_IO; }
                if (state == 1) return data_error(r->row,r->count,"unterminated quoted field");
                return 0;
            }
            if (state == 1 && c == o->quote) {
                c=fgetc(r->file);
                if (c == o->quote) { /* doubled quote becomes one data byte */ }
                else { state=2; continue; }
            } else if (state != 1) {
                if (c == o->delimiter) { c=fgetc(r->file); break; }
                if (c == '\n' || c == '\r') {
                    if (!strcmp(o->newline,"\r\n")) {
                        if (c != '\r' || fgetc(r->file) != '\n') return data_error(r->row,r->count,"expected CRLF record delimiter");
                    } else if (c != '\n') return data_error(r->row,r->count,"expected LF record delimiter");
                    return 0;
                }
                if (state == 2) return data_error(r->row,r->count,"data after closing quote");
                if (c == o->quote) return data_error(r->row,r->count,"quote inside unquoted field");
            }
            if (v->size == o->max_field) return data_error(r->row,r->count,"maximum field size exceeded");
            if (r->size == o->max_row) return data_error(r->row,r->count,"maximum row size exceeded");
            r->data[r->size++]=(unsigned char)c; v->size++;
            c=fgetc(r->file);
        }
    }
}
static int quote_identifier(char *out, size_t capacity, size_t *n, const unsigned char *p, size_t bytes)
{
    if (!bytes || bytes > 1024 || memchr(p,0,bytes) || !sh_utf8(p,bytes)) return SH_DATA;
    if (*n >= capacity) return SH_RESOURCE;
    out[(*n)++]='"';
    for (size_t i=0; i<bytes; i++) {
        if (*n+2 >= capacity) return SH_RESOURCE;
        out[(*n)++]=(char)p[i];
        if (p[i] == '"') out[(*n)++]='"';
    }
    if (*n >= capacity) return SH_RESOURCE;
    out[(*n)++]='"'; return 0;
}
static const char *type_name(gs_type t, char *buf, size_t cap)
{
    switch (t.tag) {
    case GS_TYPE_BOOLEAN: return "BOOLEAN";
    case GS_TYPE_BIGINT: return "BIGINT";
    case GS_TYPE_DOUBLE: return "DOUBLE";
    case GS_TYPE_DECIMAL: snprintf(buf,cap,"DECIMAL(%u,%u)",t.precision,t.scale); return buf;
    case GS_TYPE_DATE: return "DATE";
    case GS_TYPE_TIMESTAMP: return "TIMESTAMP";
    default: return NULL;
    }
}
static int flush_batch(sh_shell *s, gs_statement statement, gs_parameter_set *sets, size_t count, uint64_t first_row)
{
    if (!count) return 0;
    gs_execute_many_result result=SH_HEADER(gs_execute_many_result);
    int32_t status=gs_execute_many(statement,sets,count,GS_ATOMIC,&result);
    if (status != GS_OK) {
        uint64_t row=result.failed_index < count ? first_row+result.failed_index : 0;
        fprintf(stderr,"shell: CSV row=%" PRIu64 " column=0 (statement/constraint) batch-first-row=%" PRIu64 " completed=%" PRIu64 "\n",
            row,first_row,result.completed);
        int error=sh_error(s,statement,status,"CSV INSERT batch");
        return sh_snapshot(s,statement,error);
    }
    int sampled=sh_snapshot(s,statement,0);
    if (sampled) return sampled;
    /* A completed execute_many call is one bounded execution. Reset before
     * reuse, not within its inputs; the caller's whole-file transaction and
     * retained dirty-page budget remain unchanged. Capture counters first. */
    status=gs_reset(statement);
    return status == GS_OK ? 0 : sh_error(s,statement,status,"CSV INSERT batch reset");
}
static int hex(unsigned char c)
{
    if (c >= '0' && c <= '9') return c-'0';
    if (c >= 'a' && c <= 'f') return c-'a'+10;
    if (c >= 'A' && c <= 'F') return c-'A'+10;
    return -1;
}
/* Exact fast path for canonical ASCII BIGINT literals; any non-canonical syntax
 * or overflow falls back to Goose's prepared SQL CAST statement so error codes
 * and diagnostics remain identical. */
static int parse_canonical_bigint(const unsigned char *p, size_t n, int64_t *out)
{
    if (!n) return 0;
    size_t i=0;
    int neg=0;
    if (p[0] == '-') { neg=1; i=1; if (i == n) return 0; }
    uint64_t limit=neg ? (uint64_t)INT64_MAX+1u : (uint64_t)INT64_MAX;
    uint64_t acc=0;
    for (; i<n; i++) {
        unsigned char c=p[i];
        if (c < '0' || c > '9') return 0;
        uint64_t digit=(uint64_t)(c-'0');
        if (acc > (limit-digit)/10u) return 0;
        acc=acc*10u+digit;
    }
    *out=neg ? (acc == (uint64_t)INT64_MAX+1u ? INT64_MIN : -(int64_t)acc) : (int64_t)acc;
    return 1;
}
int sh_import(sh_shell *s, const char *path, const char *table, const sh_csv_options *o)
{
    int result=0, eof=0, began=0;
    FILE *f=NULL;
    reader r={0};
    gs_statement metadata={0}, insert={0}, conversion[SH_COLUMNS_MAX]={{0}};
    gs_type types[SH_COLUMNS_MAX];
    unsigned char *names[SH_COLUMNS_MAX]={0}, *batch=NULL;
    size_t name_sizes[SH_COLUMNS_MAX]={0}, map[SH_COLUMNS_MAX], columns=0, selected=0, used=0, rows=0;
    size_t convert_map[SH_COLUMNS_MAX]={0};
    uint64_t first_row=0, total=0;
    gs_parameter_set *sets=NULL;
    gs_value *values=NULL;
    char *sql=NULL;
    uint32_t transaction=0;
    int32_t status=gs_transaction_state(s->connection,&transaction);
    if (status != GS_OK) return sh_error(s,(gs_statement){0},status,"import transaction state");
    if (transaction != GS_STATE_AUTOCOMMIT) {
        fputs("shell: import requires an autocommit connection (explicit transaction ownership)\n",stderr); return SH_USAGE;
    }
    f=!strcmp(path,"-") ? stdin : fopen(path,"rb");
    if (!f) { perror("shell: CSV open"); return SH_IO; }
    r.file=f;
    r.data=malloc(o->max_row); batch=malloc(o->batch_bytes); sql=malloc(SH_SQL_MAX+1);
    sets=calloc(o->batch_rows,sizeof *sets);
    if (!r.data || !batch || !sql || !sets) { result=SH_RESOURCE; goto cleanup; }
    size_t n=0;
    memcpy(sql,"SELECT * FROM ",14); n=14;
    result=quote_identifier(sql,SH_SQL_MAX-8192,&n,(const unsigned char *)table,strlen(table));
    if (result) goto cleanup;
    memcpy(sql+n," WHERE FALSE",12); n+=12;
    status=gs_prepare(s->connection,(const uint8_t *)sql,n,&metadata);
    if (status != GS_OK) { result=sh_error(s,metadata,status,"import table metadata"); goto cleanup; }
    uint64_t count=0;
    status=gs_column_count(metadata,&count);
    if (status != GS_OK) { result=sh_error(s,metadata,status,"import column count"); goto cleanup; }
    if (!count || count > SH_COLUMNS_MAX) { result=SH_RESOURCE; goto cleanup; }
    columns=(size_t)count;
    for (size_t i=0; i<columns; i++) {
        status=gs_column_type(metadata,(uint32_t)i,&types[i]);
        if (status != GS_OK) { result=sh_error(s,metadata,status,"import column type"); goto cleanup; }
        uint64_t size=0;
        status=gs_column_name(metadata,(uint32_t)i,NULL,0,&size);
        if (status != GS_OK) { result=sh_error(s,metadata,status,"import column name"); goto cleanup; }
        if (!size || size > 1024) { result=SH_RESOURCE; goto cleanup; }
        names[i]=malloc((size_t)size); name_sizes[i]=(size_t)size;
        if (!names[i]) { result=SH_RESOURCE; goto cleanup; }
        status=gs_column_name(metadata,(uint32_t)i,names[i],size,&size);
        if (status != GS_OK) { result=sh_error(s,metadata,status,"import column name"); goto cleanup; }
        map[i]=i;
    }
    result=sh_finish(s,&metadata,0); if (result) goto cleanup;
    selected=columns;
    if (o->header) {
        result=record(&r,o,&eof); if (result) goto cleanup;
        if (eof) { result=data_error(1,1,"missing required header"); goto cleanup; }
        selected=r.count;
        for (size_t i=0; i<selected; i++) {
            field v=r.fields[i]; size_t found=columns;
            for (size_t j=0; j<columns; j++) if (v.size == name_sizes[j] && !memcmp(r.data+v.offset,names[j],v.size)) { found=j; break; }
            if (found == columns) { result=data_error(r.row,i+1,"unknown header column (case-sensitive)"); goto cleanup; }
            for (size_t j=0; j<i; j++) if (map[j] == found) { result=data_error(r.row,i+1,"duplicate header column"); goto cleanup; }
            map[i]=found;
        }
    }
    if (selected > SIZE_MAX/o->batch_rows/sizeof *values ||
        selected*o->batch_rows > (64*1024*1024)/sizeof *values) {
        fputs("shell: CSV batch descriptor storage exceeds 64 MiB; reduce --batch-rows\n",stderr);
        result=SH_RESOURCE; goto cleanup;
    }
    values=calloc(selected*o->batch_rows,sizeof *values);
    if (!values) { result=SH_RESOURCE; goto cleanup; }
    n=12; memcpy(sql,"INSERT INTO ",12);
    result=quote_identifier(sql,SH_SQL_MAX-8192,&n,(const unsigned char *)table,strlen(table)); if (result) goto cleanup;
    sql[n++]='(';
    for (size_t i=0; i<selected; i++) {
        if (i) sql[n++]=',';
        result=quote_identifier(sql,SH_SQL_MAX-8192,&n,names[map[i]],name_sizes[map[i]]); if (result) goto cleanup;
    }
    memcpy(sql+n,") VALUES (",10); n+=10;
    for (size_t i=0; i<selected; i++) {
        if (i) sql[n++]=',';
        sql[n++]='?';
    }
    sql[n++]=')';
    status=gs_prepare(s->connection,(const uint8_t *)sql,n,&insert);
    if (status != GS_OK) { result=sh_error(s,insert,status,"prepare CSV INSERT"); goto cleanup; }
    for (size_t i=0; i<selected; i++) {
        gs_type t=types[map[i]];
        if (t.tag == GS_TYPE_TEXT || t.tag == GS_TYPE_BLOB) continue;
        convert_map[i]=i;
        for (size_t j=0; j<i; j++) {
            gs_type previous=types[map[j]];
            if (previous.tag == t.tag && previous.precision == t.precision && previous.scale == t.scale && previous.collation == t.collation) {
                convert_map[i]=convert_map[j]; break;
            }
        }
        if (convert_map[i] != i) continue;
        char type[40]; const char *name=type_name(t,type,sizeof type);
        if (!name) { result=SH_INTERNAL; goto cleanup; }
        int length=snprintf(sql,SH_SQL_MAX,"SELECT CAST(CAST(? AS TEXT) AS %s)",name);
        status=gs_prepare(s->connection,(const uint8_t *)sql,(uint64_t)length,&conversion[i]);
        if (status != GS_OK) { result=sh_error(s,conversion[i],status,"prepare CSV conversion"); goto cleanup; }
    }
    if (o->atomic) { result=sh_exec(s,"BEGIN",5); if (result) goto cleanup; began=1; }
    for (;;) {
        result=record(&r,o,&eof); if (result || eof) break;
        if (r.count != selected) { result=data_error(r.row,r.count+1,"wrong number of columns"); break; }
        size_t row_bytes=0;
        for (size_t i=0; i<selected; i++) {
            gs_type t=types[map[i]];
            if (t.tag == GS_TYPE_TEXT || t.tag == GS_TYPE_BLOB) row_bytes+=r.fields[i].size;
        }
        if (row_bytes > o->batch_bytes) { result=data_error(r.row,1,"row exceeds batch byte bound"); break; }
        if (rows && (rows == o->batch_rows || row_bytes > o->batch_bytes-used)) {
            result=flush_batch(s,insert,sets,rows,first_row); if (result) break;
            total+=rows; rows=0; used=0;
        }
        if (!rows) first_row=r.row;
        for (size_t i=0; i<selected; i++) {
            field v=r.fields[i]; unsigned char *p=r.data+v.offset;
            gs_value *out=&values[rows*selected+i]; memset(out,0,sizeof *out); out->descriptor=types[map[i]];
            if (!v.quoted && v.size == strlen(o->null_marker) && !memcmp(p,o->null_marker,v.size)) { out->is_null=1; continue; }
            if ((!o->utf8_blob || out->descriptor.tag != GS_TYPE_BLOB) && !sh_utf8(p,v.size)) {
                result=data_error(r.row,i+1,"invalid UTF-8"); break;
            }
            if (out->descriptor.tag == GS_TYPE_TEXT || out->descriptor.tag == GS_TYPE_BLOB) {
                out->bytes.data=batch+used;
                if (out->descriptor.tag == GS_TYPE_BLOB) {
                    if (o->utf8_blob) {
                        memcpy(batch+used,p,v.size); used+=v.size; out->bytes.size=v.size;
                        continue;
                    }
                    if (v.size < 2 || p[0] != '0' || p[1] != 'x' || v.size%2) { result=data_error(r.row,i+1,"BLOB requires 0x-prefixed even hexadecimal"); break; }
                    for (size_t j=2; j<v.size; j+=2) {
                        int a=hex(p[j]), b=hex(p[j+1]);
                        if (a < 0 || b < 0) { result=data_error(r.row,i+1,"invalid BLOB hex digit"); break; }
                        batch[used++]=(unsigned char)(a*16+b);
                    }
                    if (result) break;
                    out->bytes.size=(v.size-2)/2;
                } else { memcpy(batch+used,p,v.size); used+=v.size; out->bytes.size=v.size; }
            } else if (out->descriptor.tag == GS_TYPE_BIGINT && parse_canonical_bigint(p,v.size,&out->integer)) {
                out->is_null=0;
            } else {
                gs_value input={.descriptor={.tag=GS_TYPE_TEXT,.collation=GS_COLLATION_BINARY},.bytes={p,v.size}};
                gs_statement cast=conversion[convert_map[i]];
                status=gs_bind(cast,1,&input);
                if (status == GS_OK) status=gs_step(cast);
                if (status == GS_ROW) status=gs_column(cast,0,out);
                else if (status == GS_OK || status == GS_DONE) status=GS_MISUSE;
                if (status != GS_OK) {
                    data_error(r.row,i+1,"type conversion failed");
                    result=sh_error(s,cast,status,"CSV conversion");
                    if (status == GS_TYPE || status == GS_RANGE || status == GS_SYNTAX) result=SH_DATA;
                    break;
                }
                status=gs_reset(cast);
                if (status != GS_OK) { result=sh_error(s,cast,status,"CSV conversion reset"); break; }
            }
        }
        if (result) break;
        sets[rows]=(gs_parameter_set)SH_HEADER(gs_parameter_set);
        sets[rows].count=selected; sets[rows].values=values+rows*selected; rows++;
    }
    if (!result) { result=flush_batch(s,insert,sets,rows,first_row); if (!result) total+=rows; }
    /* Finalize before transaction completion: no statement may retain a cursor. */
cleanup:
    result=sh_finish(s,&metadata,result);
    result=sh_finish(s,&insert,result);
    for (size_t i=0; i<SH_COLUMNS_MAX; i++) result=sh_finish(s,&conversion[i],result);
    if (began) {
        if (!result) result=sh_exec(s,"COMMIT",6);
        if (result) {
            uint32_t state=0;
            status=gs_transaction_state(s->connection,&state);
            if (status != GS_OK) sh_error(s,(gs_statement){0},status,"CSV rollback state");
            else if (state == GS_STATE_TRANSACTION || state == GS_STATE_ROLLBACK_ONLY) sh_exec(s,"ROLLBACK",8);
        }
    }
    if (f && f != stdin && fclose(f) != 0) { perror("shell: CSV close"); if (!result) result=SH_IO; }
    for (size_t i=0; i<columns; i++) free(names[i]);
    free(r.data); free(batch); free(sql); free(sets); free(values);
    if (!result) fprintf(stderr,"shell: imported rows=%" PRIu64 " mode=%s\n",total,o->atomic ? "atomic" : "per-batch");
    return result;
}
