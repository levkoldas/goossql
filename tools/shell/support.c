#include "shell.h"
#include <inttypes.h>

int sh_status(int32_t status)
{
    switch (status) {
    case GS_OK: case GS_ROW: case GS_DONE: return 0;
    case GS_IO: case GS_CORRUPT: case GS_FORMAT_UNSUPPORTED: case GS_RECOVERY_REQUIRED: case GS_COMMIT_UNKNOWN: return SH_IO;
    case GS_LIMIT: case GS_CANCELLED: return SH_RESOURCE;
    case GS_MISUSE: return SH_INTERNAL;
    default: return SH_SQL;
    }
}
int sh_error(sh_shell *s, gs_statement statement, int32_t status, const char *operation)
{
    gs_error_details error=SH_HEADER(gs_error_details);
    int32_t details;
    if (statement.object_id) details=gs_error_info(statement,&error);
    else if (s->connection.object_id) details=gs_connection_error_info(s->connection,&error);
    else details=gs_runtime_error_info(&error);
    fprintf(stderr,"shell: %s: category=%" PRId32,operation,status);
    if (details == GS_OK) fprintf(stderr," subcode=%" PRIu32 " phase=%" PRIu32 " effect=%" PRId32
        " span=%" PRId64 ":%" PRId64 " object=%" PRIu64 " row=%" PRIu64 " native=%" PRId32
        " platform=%" PRIu32 " cleanup=%" PRId32 " rollback=%" PRId32,
        error.subcode,error.phase,error.effect,error.span_start,error.span_end,error.object_id,error.row,
        error.native_status,error.platform_code,error.cleanup_status,error.rollback_status);
    /* Print the engine's fixed prepare hint, never value-bearing messages. */
    if (details == GS_OK && !statement.object_id && s->connection.object_id && status == GS_UNSUPPORTED &&
        error.category == status && error.phase == GS_PHASE_PREPARE && error.subcode == GS_SUBCODE_DECIMAL_DIVISION) {
        uint8_t hint[96];
        uint64_t bytes;
        if (gs_connection_error_message_copy(s->connection,NULL,0,&bytes) == GS_OK &&
            bytes && bytes <= sizeof hint && gs_connection_error_message_copy(s->connection,hint,bytes,&bytes) == GS_OK) {
            fprintf(stderr," hint=%.*s",(int)bytes,(const char *)hint);
        }
    }
    fputc('\n',stderr);
    return sh_status(status);
}
int sh_finish(sh_shell *s, gs_statement *statement, int result)
{
    if (statement->object_id) {
        int32_t status=gs_finalize(statement);
        if (status != GS_OK) { int cleanup=sh_error(s,*statement,status,"finalize"); if (!result) result=cleanup; }
    }
    return result;
}
int sh_exec(sh_shell *s, const char *sql, size_t n)
{
    gs_statement statement={0};
    int32_t status=gs_prepare(s->connection,(const uint8_t *)sql,n,&statement);
    int result=0;
    if (status == GS_OK) { uint64_t affected=0; status=gs_execute(statement,&affected); }
    if (status != GS_OK) result=sh_error(s,statement,status,"execute");
    return sh_finish(s,&statement,result);
}
int sh_json_string(FILE *out, const unsigned char *p, size_t n)
{
    /* RFC 8259 section 7. TEXT is UTF-8, BLOB is never passed here. */
    if (fputc('"',out) == EOF) return SH_IO;
    for (size_t i=0; i<n; i++) {
        unsigned c=p[i];
        if (c == '"' || c == '\\') { if (fputc('\\',out) == EOF || fputc((int)c,out) == EOF) return SH_IO; }
        else if (c < 32) { if (fprintf(out,"\\u%04x",c) < 0) return SH_IO; }
        else if (fputc((int)c,out) == EOF) return SH_IO;
    }
    return fputc('"',out) == EOF ? SH_IO : 0;
}
int sh_print_counters(FILE *out, const gs_statement_counters_info *c)
{
    fprintf(out,"statement version=%" PRIu32 " epoch=%" PRIu64
        " rows_scanned=%" PRIu64 " rows_emitted=%" PRIu64 " index_probes=%" PRIu64
        " key_comparisons=%" PRIu64 " decoded_bytes=%" PRIu64 " cache_hits=%" PRIu64 " cache_misses=%" PRIu64
        " peak_live_bytes=%" PRIu64 " peak_retained_bytes=%" PRIu64
        " spill_bytes_written=%" PRIu64 " spill_bytes_read=%" PRIu64
        " hash_partitions=%" PRIu64 " sort_runs=%" PRIu64 " work_units=%" PRIu64
        " native_read_bytes=%" PRIu64 " native_write_bytes=%" PRIu64 " sync_operations=%" PRIu64
        " journal_bytes_written=%" PRIu64 " logical_mutation_bytes=%" PRIu64 "\n",
        c->version,c->epoch,c->rows_scanned,c->rows_emitted,c->index_probes,c->key_comparisons,c->decoded_bytes,
        c->cache_hits,c->cache_misses,c->peak_live_bytes,c->peak_retained_bytes,c->spill_bytes_written,
        c->spill_bytes_read,c->hash_partitions,c->sort_runs,c->work_units,c->native_read_bytes,c->native_write_bytes,
        c->sync_operations,c->journal_bytes_written,c->logical_mutation_bytes);
    static const char *phases[]={"prepare","execution","sync","cleanup"};
    for (unsigned i=0; i<4; i++) fprintf(out,"timing phase=%s ns=%" PRIu64 " active=%" PRIu32 "\n",phases[i],c->timings_ns[i],c->active[i]);
    return ferror(out) ? SH_IO : 0;
}
int sh_snapshot(sh_shell *s, gs_statement statement, int result)
{
    if (!s->stats) return result;
    gs_statement_counters_info c=SH_HEADER(gs_statement_counters_info);
    int32_t status=gs_statement_counters(statement,&c);
    if (status != GS_OK) {
        int error=sh_error(s,statement,status,"statement counters");
        return result ? result : error;
    }
    s->last_counters=c; s->has_counters=1;
    int output=sh_print_counters(stderr,&c);
    return result ? result : output;
}
