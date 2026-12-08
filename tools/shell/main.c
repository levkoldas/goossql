#include "shell.h"
#include <errno.h>
#include <inttypes.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>

static const char *typename_(uint16_t t)
{
    static const char *names[]={"INVALID","BOOLEAN","BIGINT","DOUBLE","DECIMAL","TEXT","BLOB","DATE","TIMESTAMP"};
    return t <= GS_TYPE_TIMESTAMP ? names[t] : "INVALID";
}
/* Same ordinal-to-civil algorithm as src/calendar.goose::civil: binary-search
 * Gregorian year starts, then at most twelve months; no timezone/locale state. */
static int64_t year_start(int year)
{
    int64_t previous=year-1;
    return previous*365+previous/4-previous/100+previous/400;
}
static int calendar_text(gs_value v, char *buf, size_t cap)
{
    int64_t ordinal=v.integer, micros=0;
    if (v.descriptor.tag == GS_TYPE_TIMESTAMP) {
        if (v.integer < -INT64_C(62135596800000000) || v.integer > INT64_C(253402300799999999)) return -1;
        int64_t days=v.integer/INT64_C(86400000000);
        micros=v.integer%INT64_C(86400000000);
        if (micros < 0) { micros+=INT64_C(86400000000); days--; }
        ordinal=days+719162;
    }
    if (ordinal < 0 || ordinal > 3652058) return -1;
    int lower=1, upper=10000;
    while (lower+1 < upper) {
        int middle=lower+(upper-lower)/2;
        if (year_start(middle) <= ordinal) lower=middle; else upper=middle;
    }
    int remaining=(int)(ordinal-year_start(lower)), month=1;
    static const int month_days[]={31,28,31,30,31,30,31,31,30,31,30,31};
    for (;;) {
        int days=month_days[month-1]+(month == 2 && lower%4 == 0 && (lower%100 != 0 || lower%400 == 0));
        if (remaining < days) break;
        remaining-=days; month++;
    }
    if (v.descriptor.tag == GS_TYPE_DATE) return snprintf(buf,cap,"%04d-%02d-%02d",lower,month,remaining+1);
    int hour=(int)(micros/INT64_C(3600000000));
    int minute=(int)(micros/INT64_C(60000000)%60);
    int second=(int)(micros/INT64_C(1000000)%60);
    return snprintf(buf,cap,"%04d-%02d-%02dT%02d:%02d:%02d.%06dZ",lower,month,remaining+1,hour,minute,second,(int)(micros%1000000));
}
static int value_text(gs_value v, char *buf, size_t cap, const unsigned char **p, size_t *n)
{
    int len=0;
    switch (v.descriptor.tag) {
    case GS_TYPE_TEXT: *p=v.bytes.data; *n=(size_t)v.bytes.size; return 0;
    case GS_TYPE_BOOLEAN: len=snprintf(buf,cap,"%s",v.integer ? "true" : "false"); break;
    case GS_TYPE_BIGINT: len=snprintf(buf,cap,"%" PRId64,v.integer); break;
    case GS_TYPE_DATE: case GS_TYPE_TIMESTAMP: len=calendar_text(v,buf,cap); break;
    case GS_TYPE_DOUBLE:
        if (!isfinite(v.real)) return SH_DATA;
        len=snprintf(buf,cap,"%.17g",v.real);
        /* Preserve the sign of binary64 negative zero. */
        break;
    case GS_TYPE_DECIMAL: {
        char digits[24];
        uint64_t mag=v.integer < 0 ? (uint64_t)(-(v.integer+1))+1 : (uint64_t)v.integer;
        int d=snprintf(digits,sizeof digits,"%" PRIu64,mag);
        size_t at=0; if (v.integer < 0) buf[at++]='-';
        unsigned scale=v.descriptor.scale;
        if ((unsigned)d <= scale) {
            buf[at++]='0';
            if (scale) buf[at++]='.';
            for (unsigned i=(unsigned)d; i<scale; i++) buf[at++]='0';
            memcpy(buf+at,digits,(size_t)d); at+=(size_t)d;
        } else {
            size_t whole=(size_t)d-scale;
            memcpy(buf+at,digits,whole); at+=whole;
            if (scale) { buf[at++]='.'; memcpy(buf+at,digits+whole,scale); at+=scale; }
        }
        *p=(const unsigned char *)buf; *n=at; return 0;
    }
    default: return SH_INTERNAL;
    }
    if (len < 0 || (size_t)len >= cap) return SH_INTERNAL;
    *p=(const unsigned char *)buf; *n=(size_t)len; return 0;
}
static unsigned char blob_hex(gs_value v, size_t offset)
{
    static const char digits[]="0123456789abcdef";
    if (offset < 2) return (unsigned char)(offset ? 'x' : '0');
    size_t byte=(offset-2)/2;
    return (unsigned char)digits[(offset%2) ? v.bytes.data[byte]&15 : v.bytes.data[byte]>>4];
}
static int blob_write(FILE *out, gs_value v, int json, const sh_csv_options *csv)
{
    if (v.bytes.size > (SIZE_MAX-2)/2) return SH_RESOURCE;
    size_t n=(size_t)v.bytes.size*2+2;
    int quoted=json, equals_null=n == strlen(csv->null_marker);
    if (!json && (equals_null || strchr("0123456789abcdefx",csv->quote) || strchr("0123456789abcdefx",csv->delimiter))) {
        for (size_t i=0; i<n; i++) {
            unsigned char c=blob_hex(v,i);
            if (c == csv->quote || c == csv->delimiter) quoted=1;
            if (equals_null && c != (unsigned char)csv->null_marker[i]) equals_null=0;
        }
        quoted|=equals_null;
    }
    int quote=json ? '"' : csv->quote;
    if (quoted && fputc(quote,out) == EOF) return SH_IO;
    for (size_t i=0; i<n; i++) {
        unsigned char c=blob_hex(v,i);
        if (!json && quoted && c == quote && fputc(quote,out) == EOF) return SH_IO;
        if (fputc(c,out) == EOF) return SH_IO;
    }
    return quoted && fputc(quote,out) == EOF ? SH_IO : 0;
}
static int write_value(FILE *out, gs_value v, int json, const sh_csv_options *csv)
{
    if (v.is_null) return json ? (fputs("null",out) == EOF ? SH_IO : 0) : sh_csv_write(out,(const unsigned char *)"",0,1,csv);
    if (!json && v.descriptor.tag == GS_TYPE_BLOB && csv->utf8_blob)
        return sh_csv_write(out,v.bytes.data,(size_t)v.bytes.size,0,csv);
    if (v.descriptor.tag == GS_TYPE_BLOB) return blob_write(out,v,json,csv);
    char buf[96]; const unsigned char *p=NULL; size_t n=0;
    int result=value_text(v,buf,sizeof buf,&p,&n); if (result) return result;
    if (!json) return sh_csv_write(out,p,n,0,csv);
    if (v.descriptor.tag == GS_TYPE_BIGINT && (v.integer < -INT64_C(9007199254740991) || v.integer > INT64_C(9007199254740991)))
        return sh_json_string(out,p,n);
    if (v.descriptor.tag == GS_TYPE_DECIMAL || v.descriptor.tag == GS_TYPE_TEXT || v.descriptor.tag == GS_TYPE_DATE || v.descriptor.tag == GS_TYPE_TIMESTAMP)
        return sh_json_string(out,p,n);
    return fwrite(p,1,n,out) == n ? 0 : SH_IO;
}
int sh_query(sh_shell *s, const char *sql, size_t bytes, FILE *out, int json, int require_rows)
{
    gs_statement statement={0};
    int32_t status=gs_prepare(s->connection,(const uint8_t *)sql,bytes,&statement);
    int result=0;
    if (status != GS_OK) return sh_finish(s,&statement,sh_error(s,statement,status,"prepare"));
    uint64_t columns=0;
    unsigned char *name=NULL;
    size_t name_capacity=0;
    status=gs_column_count(statement,&columns);
    if (status != GS_OK) { result=sh_error(s,statement,status,"column count"); goto cleanup; }
    if (!columns) {
        if (require_rows) { fputs("shell: export requires a result-producing statement\n",stderr); result=SH_USAGE; goto cleanup; }
        uint64_t affected=0; status=gs_execute(statement,&affected);
        if (status != GS_OK) result=sh_error(s,statement,status,"execute");
        goto cleanup;
    }
    if (json && fputs("{\"format\":\"goossql-json-1\",\"columns\":[",out) == EOF) { result=SH_IO; goto cleanup; }
    for (uint64_t i=0; (json || s->csv.header) && i<columns; i++) {
        uint64_t n=0;
        status=gs_column_name(statement,(uint32_t)i,NULL,0,&n);
        if (status != GS_OK) { result=sh_error(s,statement,status,"column name size"); goto cleanup; }
        if (n > SH_SQL_MAX) { result=SH_RESOURCE; goto cleanup; }
        size_t capacity=n ? (size_t)n : 1;
        if (capacity > name_capacity) {
            unsigned char *grown=realloc(name,capacity);
            if (!grown) { result=SH_RESOURCE; goto cleanup; }
            name=grown; name_capacity=capacity;
        }
        status=gs_column_name(statement,(uint32_t)i,name,n,&n);
        if (status != GS_OK) { result=sh_error(s,statement,status,"column name"); goto cleanup; }
        if (json) {
            gs_type t={0}; status=gs_column_type(statement,(uint32_t)i,&t);
            if (status != GS_OK) { result=sh_error(s,statement,status,"column type"); goto cleanup; }
            if (i) fputc(',',out);
            fputs("{\"name\":",out); result=sh_json_string(out,name,(size_t)n);
            fprintf(out,",\"type\":\"%s\",\"precision\":%u,\"scale\":%u,\"encoding\":\"%s\"}",
                typename_(t.tag),t.precision,t.scale,
                t.tag == GS_TYPE_BIGINT ? "number-or-decimal-string" : t.tag == GS_TYPE_DECIMAL ? "decimal-string" :
                t.tag == GS_TYPE_BLOB ? "0x-hex" : t.tag == GS_TYPE_DATE ? "iso8601-date" :
                t.tag == GS_TYPE_TIMESTAMP ? "rfc3339-utc-microseconds" : "native");
        } else if (s->csv.header) {
            if (i) fputc(s->csv.delimiter,out);
            result=sh_csv_write(out,name,(size_t)n,0,&s->csv);
        }
        if (result) goto cleanup;
    }
    if (json) fputs("],\"rows\":[",out);
    else if (s->csv.header) fputs(s->csv.newline,out);
    uint64_t row=0;
    while ((status=gs_step(statement)) == GS_ROW) {
        if (json) { if (row) fputc(',',out); fputc('[',out); }
        for (uint64_t i=0; i<columns; i++) {
            if (i) fputc(json ? ',' : s->csv.delimiter,out);
            gs_value value={0}; status=gs_column(statement,(uint32_t)i,&value);
            if (status != GS_OK) { result=sh_error(s,statement,status,"column value"); goto cleanup; }
            result=write_value(out,value,json,&s->csv); if (result) goto cleanup;
        }
        if (json) fputc(']',out); else fputs(s->csv.newline,out);
        row++;
        if (ferror(out)) { result=SH_IO; goto cleanup; }
    }
    if (status != GS_DONE) result=sh_error(s,statement,status,"step");
    if (!result && json) fputs("]}\n",out);
cleanup:
    free(name);
    if (!result && ferror(out)) result=SH_IO;
    result=sh_snapshot(s,statement,result);
    return sh_finish(s,&statement,result);
}
static void trace_event(void *context, const gs_trace_event *event)
{
    (void)context;
    fprintf(stderr,"trace event=%" PRIu32 " runtime=%" PRIu64 " object=%" PRIu64 " category=%" PRId32
        " scanned=%" PRIu64 " emitted=%" PRIu64 " work=%" PRIu64 " live=%" PRIu64 " retained=%" PRIu64 "\n",
        event->event,event->runtime_id,event->object_id,event->category,event->rows_scanned,event->rows_emitted,
        event->work_units,event->peak_live_bytes,event->peak_retained_bytes);
}
static int diagnostics(sh_shell *s, const char *what)
{
    int32_t status;
    if (!strcmp(what,"memory")) {
        gs_memory_statistics m=SH_HEADER(gs_memory_statistics); status=gs_memory_stats(s->connection,&m);
        if (status != GS_OK) return sh_error(s,(gs_statement){0},status,"memory stats");
        for (unsigned i=0; i<6; i++) fprintf(stdout,"domain=%u live=%" PRIu64 " retained=%" PRIu64 " pending=%" PRIu64 " grants=%" PRIu64 "\n",i,m.live_bytes[i],m.retained_bytes[i],m.pending_bytes[i],m.grants[i]);
        fprintf(stdout,"runtime retained=%" PRIu64 " peak=%" PRIu64 " limit=%" PRIu64 "\n",m.runtime_retained_bytes,m.runtime_peak_bytes,m.runtime_limit_bytes);
    } else if (!strcmp(what,"limits")) {
        gs_limits l=SH_HEADER(gs_limits); status=gs_get_limits(s->connection,&l);
        if (status != GS_OK) return sh_error(s,(gs_statement){0},status,"limits");
        fprintf(stdout,"clean=%" PRIu64 " dirty=%" PRIu64 " query=%" PRIu64 " metadata=%" PRIu64 " private=%" PRIu64 " total=%" PRIu64 "\n",l.clean_bytes,l.dirty_bytes,l.query_bytes,l.metadata_bytes,l.private_database_bytes,l.total_bytes);
    } else if (!strcmp(what,"state")) {
        uint32_t state=0; status=gs_transaction_state(s->connection,&state);
        if (status != GS_OK) return sh_error(s,(gs_statement){0},status,"transaction state");
        fprintf(stdout,"state=%" PRIu32 "\n",state);
    } else if (!strcmp(what,"capabilities")) {
        gs_capability_info c=SH_HEADER(gs_capability_info); status=gs_capabilities(&c);
        if (status != GS_OK) return sh_error(s,(gs_statement){0},status,"capabilities");
        fprintf(stdout,"platform=%" PRIu32 " qualified_durable=%" PRIu32 " implemented=%" PRIu64 " qualified=%" PRIu64 "\n",c.platform,c.qualified_durable,c.implemented_primitives,c.qualified_primitives);
    } else if (!strcmp(what,"statement")) {
        if (!s->has_counters) { fputs("shell: enable .stats on and execute a statement first\n",stderr); return SH_USAGE; }
        return sh_print_counters(stdout,&s->last_counters);
    } else if (!strcmp(what,"build")) {
        uint32_t abi=0;
        gs_version_details build=SH_HEADER(gs_version_details); status=gs_version_info(&abi,sizeof build,&build);
        if (status != GS_OK) return sh_error(s,(gs_statement){0},status,"build metadata");
        fprintf(stdout,"api=%" PRIu32 " abi=%" PRIu32 " format=%" PRIu32 " sql=%" PRIu32 " catalog=%" PRIu32 " key=%" PRIu32
            " checksum=%" PRIu32 " schema_expression=%" PRIu32 " statistics=%" PRIu32 " registry_bytes=%" PRIu64 " registry_sha256=",
            build.api_revision,abi,build.format_revision,build.sql_revision,build.catalog_revision,build.key_revision,
            build.checksum_revision,build.schema_expression_revision,build.statistics_revision,build.registry_bytes);
        for (unsigned i=0; i<32; i++) fprintf(stdout,"%02x",build.registry_sha256[i]);
        fputs(" build_sha256=",stdout);
        for (unsigned i=0; i<32; i++) fprintf(stdout,"%02x",build.build_sha256[i]);
        fprintf(stdout," platform=%" PRIu32 " qualified_durable=%" PRIu32 " qualified=%" PRIu64 " compiler=",
            build.platform,build.qualified_durable,build.qualified_primitives);
        if (fwrite(build.compiler_revision.data,1,(size_t)build.compiler_revision.size,stdout) != build.compiler_revision.size)
            return SH_IO;
        fputc('\n',stdout);
    } else return SH_USAGE;
    return ferror(stdout) ? SH_IO : 0;
}
/* Shell manifests are explicit little-endian wire records, not C struct dumps.
 * The engine remains responsible for hash/format/structural validation. */
static void wire(unsigned char **p, uint64_t *n, unsigned bytes, int reading)
{
    if (reading) { *n=0; for (unsigned i=0; i<bytes; i++) *n|=(uint64_t)(*p)[i]<<(8*i); }
    else for (unsigned i=0; i<bytes; i++) (*p)[i]=(unsigned char)(*n>>(8*i));
    *p+=bytes;
}
static int manifest_file(const char *path, gs_backup_manifest *m, int reading)
{
    unsigned char data[132]={0}, *p=data+8;
    memcpy(data,"GSMAN001",8);
    FILE *f=fopen(path,reading ? "rb" : "wbx");
    if (!f) { perror("shell: manifest open"); return SH_IO; }
    int result=0;
    if (reading && (fread(data,1,sizeof data,f) != sizeof data || memcmp(data,"GSMAN001",8) || fgetc(f) != EOF)) result=SH_DATA;
    if (!result) {
        if (reading) { memcpy(m->source_uuid,p,16); } else memcpy(p,m->source_uuid,16); p+=16;
        if (reading) { memcpy(m->backup_uuid,p,16); } else memcpy(p,m->backup_uuid,16); p+=16;
        wire(&p,&m->source_sequence,8,reading);
        uint32_t *revisions[]={&m->format_revision,&m->page_bytes,&m->sql_revision,&m->catalog_revision,&m->key_revision,&m->checksum_revision};
        for (size_t i=0; i<6; i++) { uint64_t n=*revisions[i]; wire(&p,&n,4,reading); if (reading) *revisions[i]=(uint32_t)n; }
        if (reading) memcpy(m->registry,p,16); else memcpy(p,m->registry,16); p+=16;
        wire(&p,&m->file_bytes,8,reading);
        if (reading) memcpy(m->sha256,p,32); else memcpy(p,m->sha256,32); p+=32;
        uint64_t restored=m->restored; wire(&p,&restored,4,reading); if (reading) m->restored=(uint32_t)restored;
        if (!reading && fwrite(data,1,sizeof data,f) != sizeof data) result=SH_IO;
    }
    if (ferror(f)) result=SH_IO;
    if (fclose(f) != 0) result=SH_IO;
    if (result) fprintf(stderr,"shell: manifest %s failed\n",reading ? "read" : "write");
    return result;
}
static int administration(sh_shell *s, const char *command, int argc, char **argv)
{
    gs_administration_options options=SH_HEADER(gs_administration_options);
    gs_backup_progress_info progress=SH_HEADER(gs_backup_progress_info);
    progress.manifest=(gs_backup_manifest)SH_HEADER(gs_backup_manifest);
    gs_backup_manifest manifest=SH_HEADER(gs_backup_manifest);
    gs_backup_job cleanup={0}; gs_connection source={0};
    int32_t status=gs_administration_options_default(&options);
    int result=0;
    if (status != GS_OK) return sh_error(s,(gs_statement){0},status,"administration options");
    if (!strcmp(command,".integrity")) {
        if (argc > 1 || (argc && strcmp(argv[0],"quick") && strcmp(argv[0],"full"))) return SH_USAGE;
        options.integrity=argc && !strcmp(argv[0],"quick") ? GS_INTEGRITY_QUICK : GS_INTEGRITY_FULL;
        gs_integrity_result finding=SH_HEADER(gs_integrity_result);
        status=gs_integrity_check(s->connection,&options,&finding,&cleanup);
        fprintf(stdout,"integrity category=%" PRId32 " code=%" PRIu32 " page=%" PRIu64 " object=%" PRIu64 " row=%" PRIu64
            " pages=%" PRIu64 " rows=%" PRIu64 " indexes=%" PRIu64 "\n",finding.category,finding.finding_code,
            finding.page_id,finding.object_id,finding.row_id,finding.pages_read,finding.rows_checked,finding.index_entries);
    } else if (!strcmp(command,".restore")) {
        if (argc < 2 || argc > 3) return SH_USAGE;
        if (argc == 3) { result=manifest_file(argv[2],&manifest,1); if (result) return result; }
        gs_open_options open=SH_HEADER(gs_open_options);
        status=gs_open_options_default(&open);
        if (status == GS_OK) { open.flags=GS_OPEN_READ_ONLY; status=gs_open((const uint8_t *)argv[0],strlen(argv[0]),&open,&source); }
        if (status == GS_OK) status=gs_restore(source,(const uint8_t *)argv[1],strlen(argv[1]),argc == 3 ? &manifest : NULL,&options,&progress,&cleanup);
    } else {
        if (argc < 1 || argc > 2) return SH_USAGE;
        if (!strcmp(command,".backup")) status=gs_backup(s->connection,(const uint8_t *)argv[0],strlen(argv[0]),&options,&progress,&cleanup);
        else status=gs_compact_to(s->connection,(const uint8_t *)argv[0],strlen(argv[0]),&options,&progress,&cleanup);
    }
    sh_shell diagnostics_shell=*s;
    if (!strcmp(command,".restore")) diagnostics_shell.connection=source;
    if (status != GS_OK) result=sh_error(&diagnostics_shell,(gs_statement){0},status,command);
    if (cleanup.object_id) {
        int32_t retry=gs_retry_job_cleanup(&cleanup);
        if (retry != GS_OK) { int e=sh_error(&diagnostics_shell,(gs_statement){0},retry,"administration cleanup"); if (!result) result=e; }
    }
    if (source.object_id) {
        int32_t close=gs_close(&source);
        if (close != GS_OK) { int e=sh_error(&diagnostics_shell,(gs_statement){0},close,"restore source close"); if (!result) result=e; }
    }
    if (!result && strcmp(command,".integrity")) {
        fprintf(stdout,"pages=%" PRIu64 "/%" PRIu64 " manifest=%u\n",progress.copied_pages,progress.total_pages,progress.has_manifest);
        const char *manifest_path=NULL;
        if (strcmp(command,".restore") && argc == 2) manifest_path=argv[1];
        if (manifest_path) {
            if (!progress.has_manifest) { fputs("shell: administration returned no manifest\n",stderr); result=SH_INTERNAL; }
            else result=manifest_file(manifest_path,&progress.manifest,0);
        }
    }
    if (!result && ferror(stdout)) result=SH_IO;
    return result;
}
static void help(FILE *f)
{
    fputs("goossql [--create|--read-only] [--json] [DATABASE|-] [SCRIPT|-]\n"
        "goossql --migrate SOURCE CLOSED_DEST PLAN\n"
        "Default database is private memory; an on-disk database is never implicitly created.\n"
        ".help | .quit | .mode csv|json\n"
        ".csv [--header=on|off --delimiter=CHAR|tab --quote=CHAR --null=TEXT --newline=lf|crlf]\n"
        ".export csv|json FILE SQL [CSV_OPTIONS...] (SQL is one quoted argument)\n"
        ".import FILE TABLE [CSV_OPTIONS...]\n"
        "  --transaction=atomic|per-batch --batch-rows=N --batch-bytes=N\n"
        "  --max-field=N --max-row=N --utf8=strict|blob\n"
        "  strict: UTF-8 TEXT, hexadecimal BLOB; blob: UTF-8 TEXT, raw BLOB bytes\n"
        ".backup DEST [MANIFEST] | .compact DEST [MANIFEST]\n"
        ".restore SOURCE CLOSED_DEST [MANIFEST] | .integrity quick|full\n"
        ".diagnostics memory|limits|state|capabilities|build|statement\n"
        ".trace on|off | .stats on|off\n"
        "Dot arguments support single/double quotes, doubled quote characters, and unquoted backslash escapes.\n"
        "Exports and manifest files must not already exist; failed exports may be partial.\n"
        "CSV defaults: header on, comma, double quote, unquoted \\N NULL, LF.\n",f);
}
int sh_command(sh_shell *s, char *line)
{
    char *argv[128]; int argc=0;
    char *p=line, *out=line;
    while (*p) {
        while (*p == ' ' || *p == '\t' || *p == '\r') p++;
        if (!*p) break;
        if (argc == 128) return SH_USAGE;
        argv[argc++]=out;
        int quote=0;
        while (*p) {
            int c=(unsigned char)*p++;
            if (quote) {
                if (c == quote) { if (*p == quote) { *out++=*p++; } else quote=0; }
                else *out++=(char)c;
            } else if (c == '\'' || c == '"') quote=c;
            else if (c == ' ' || c == '\t' || c == '\r') break;
            else if (c == '\\') { if (!*p) return SH_USAGE; *out++=*p++; }
            else *out++=(char)c;
        }
        if (quote) { fputs("shell: unterminated dot-command quote\n",stderr); return SH_USAGE; }
        *out++=0;
    }
    if (!argc) return 0;
    int result=SH_USAGE;
    if (!strcmp(argv[0],".help") && argc == 1) { help(stdout); return 0; }
    if (!strcmp(argv[0],".quit") && argc == 1) { s->quit=1; return 0; }
    if (!strcmp(argv[0],".mode") && argc == 2) {
        if (!strcmp(argv[1],"json")) s->json=1;
        else if (!strcmp(argv[1],"csv")) s->json=0;
        else return SH_USAGE;
        return 0;
    }
    if (!strcmp(argv[0],".csv")) {
        sh_csv_options options=s->csv;
        result=sh_csv_options_parse(&options,argc-1,argv+1);
        /* .csv strings must outlive this mutable command buffer. */
        if (!result) {
            char *null_marker=malloc(strlen(options.null_marker)+1);
            if (!null_marker) return SH_RESOURCE;
            strcpy(null_marker,options.null_marker); free((void *)s->csv.null_marker);
            options.null_marker=null_marker; s->csv=options;
        }
        return result;
    }
    if (!strcmp(argv[0],".stats") && argc == 2) {
        if (strcmp(argv[1],"on") && strcmp(argv[1],"off")) return SH_USAGE;
        s->stats=!strcmp(argv[1],"on");
        return 0;
    }
    if (!strcmp(argv[0],".trace") && argc == 2) {
        if (strcmp(argv[1],"on") && strcmp(argv[1],"off")) return SH_USAGE;
        gs_trace_options options=SH_HEADER(gs_trace_options);
        options.callback=!strcmp(argv[1],"on") ? trace_event : NULL;
        int32_t status=gs_set_trace(&options);
        return status == GS_OK ? 0 : sh_error(s,(gs_statement){0},status,"trace configuration");
    }
    if (!strcmp(argv[0],".diagnostics") && argc == 2) return diagnostics(s,argv[1]);
    if (!strcmp(argv[0],".backup") || !strcmp(argv[0],".restore") || !strcmp(argv[0],".compact") || !strcmp(argv[0],".integrity"))
        return administration(s,argv[0],argc-1,argv+1);
    if (!strcmp(argv[0],".import") && argc >= 3) {
        sh_csv_options options=s->csv;
        result=sh_csv_options_parse(&options,argc-3,argv+3);
        return result ? result : sh_import(s,argv[1],argv[2],&options);
    }
    if (!strcmp(argv[0],".export") && argc >= 4) {
        int json=!strcmp(argv[1],"json");
        if (!json && strcmp(argv[1],"csv")) return SH_USAGE;
        sh_csv_options saved=s->csv, options=s->csv;
        result=sh_csv_options_parse(&options,argc-4,argv+4); if (result) return result;
        FILE *out=!strcmp(argv[2],"-") ? stdout : fopen(argv[2],"wbx");
        if (!out) { perror("shell: export open"); return SH_IO; }
        s->csv=options;
        result=sh_query(s,argv[3],strlen(argv[3]),out,json,1); s->csv=saved;
        if (fflush(out) != 0) { perror("shell: export flush"); if (!result) result=SH_IO; }
        if (out != stdout && fclose(out) != 0) { perror("shell: export close"); if (!result) result=SH_IO; }
        return result;
    }
    fputs("shell: unknown command or invalid arguments; use .help\n",stderr);
    return result;
}
static int script_statement(void *context, const char *sql, size_t n)
{
    sh_shell *s=context;
    return sh_query(s,sql,n,stdout,s->json,0);
}
static int script_command(void *context, char *command)
{
    return sh_command(context,command);
}
int sh_script(sh_shell *s, FILE *input)
{
    return sh_split(input,s,script_statement,script_command,&s->quit);
}
int main(int argc, char **argv)
{
    if (argc > 1 && !strcmp(argv[1],"--migrate")) {
        if (argc != 5) { help(stderr); return SH_USAGE; }
        return sh_migrate(argv[2],argv[3],argv[4]);
    }
    sh_shell shell={0};
    shell.csv=(sh_csv_options){.header=1,.delimiter=',',.quote='"',.newline="\n",.max_field=1048576,.max_row=8388608,.batch_bytes=16777216,.batch_rows=128,.atomic=1};
    int create=0, read_only=0, arg=1, result=0;
    for (; arg<argc && argv[arg][0] == '-' && strcmp(argv[arg],"-"); arg++) {
        if (!strcmp(argv[arg],"--create")) create=1;
        else if (!strcmp(argv[arg],"--read-only")) read_only=1;
        else if (!strcmp(argv[arg],"--json")) shell.json=1;
        else if (!strcmp(argv[arg],"--help")) { help(stdout); return 0; }
        else { help(stderr); return SH_USAGE; }
    }
    if (argc-arg > 2 || (create && read_only)) { help(stderr); return SH_USAGE; }
    const char *database=arg<argc ? argv[arg++] : "-";
    const char *script=arg<argc ? argv[arg] : "-";
    if (!strcmp(database,"-") && (create || read_only)) return SH_USAGE;
    FILE *input=!strcmp(script,"-") ? stdin : fopen(script,"rb");
    if (!input) { perror("shell: script open"); return SH_IO; }
    shell.csv.null_marker=malloc(3);
    if (!shell.csv.null_marker) { if (input != stdin) fclose(input); return SH_RESOURCE; }
    memcpy((void *)shell.csv.null_marker,"\\N",3);
#ifdef SIGPIPE
    signal(SIGPIPE,SIG_IGN);
#endif
    gs_runtime_options runtime=SH_HEADER(gs_runtime_options);
    gs_open_options options=SH_HEADER(gs_open_options);
    int initialized=0;
    int32_t status=gs_runtime_options_default(&runtime);
    if (status == GS_OK) status=gs_init(&runtime);
    if (status == GS_OK) initialized=1;
    if (status == GS_OK) status=gs_open_options_default(&options);
    if (status == GS_OK) {
        if (!strcmp(database,"-")) { options.flags=GS_OPEN_MEMORY; status=gs_open(NULL,0,&options,&shell.connection); }
        else {
            options.flags=read_only ? GS_OPEN_READ_ONLY : 0;
            if (create) status=gs_create((const uint8_t *)database,strlen(database),&options,&shell.connection);
            else status=gs_open((const uint8_t *)database,strlen(database),&options,&shell.connection);
        }
    }
    if (status != GS_OK) result=sh_error(&shell,(gs_statement){0},status,"initialize/open");
    else result=sh_script(&shell,input);
    if (input != stdin && fclose(input) != 0) { perror("shell: script close"); if (!result) result=SH_IO; }
    if (fflush(stdout) != 0) { perror("shell: output flush"); if (!result) result=SH_IO; }
    if (shell.connection.object_id) {
        status=gs_close(&shell.connection);
        if (status != GS_OK) { int close=sh_error(&shell,(gs_statement){0},status,"close"); if (!result) result=close; }
    }
    if (initialized) {
        status=gs_shutdown();
        if (status != GS_OK) { int shutdown=sh_error(&shell,(gs_statement){0},status,"shutdown"); if (!result) result=shutdown; }
    }
    free((void *)shell.csv.null_marker);
    return result;
}
