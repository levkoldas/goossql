#define _POSIX_C_SOURCE 200809L
#include "shell.h"
#include "recovery_fixture.h"
#include <sqlite3.h>
#include <openssl/evp.h>
#include <json-c/json.h>
#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* The driver never parses SQL expressions. Shell's bounded lexer splits scripts;
 * both engines prepare and execute every statement through their public C API.
 * Hashes and JSON are produced only in untimed validation/observation phases. */
#define MIB UINT64_C(1048576)
#define COPY_BYTES ((size_t)33554432)
#define WORK_LIMIT UINT64_C(10000)
#define LOAD_BATCH_ROWS ((size_t)128)
#define MAX_STATEMENTS ((size_t)4096)
#define MAX_CASE_BYTES ((size_t)67108864)
/* src/calendar.goose::UNIX_DAY; normalize hashes, never SQL/SDK values. */
#define DATE_UNIX_ORDINAL INT64_C(719162)
typedef struct json_object json;
typedef struct { char *sql; size_t bytes; } sql_text;
typedef struct { sql_text *items; size_t count, capacity; } program;
typedef enum { SQL, BIND, ROWCOPY, CALLBACK, OPEN, INTEGRITY, BACKUP, RESTORE, COMPACT, RECOVER_PREPARED, RECOVER_COMMITTED, WORKLIMIT } kind;
typedef struct {
    char *name;
    program setup, measured, teardown;
    kind operation;
    int connection_fresh;
} workload;
typedef struct {
    uint64_t prepare_calls, bind_calls, step_calls, execute_calls, column_calls;
    uint64_t column_copy_calls, copied_bytes, reset_calls, finalize_calls;
    uint64_t result_statements, no_result_statements, readonly_statements;
    uint64_t affected_rows, rows, callback_calls, transaction_begins, transaction_ends;
    uint64_t sqlite_vm_steps, sqlite_fullscan_steps, sqlite_sorts, sqlite_autoindex;
    uint64_t first_row_ns;
    gs_statement_counters_info *statements;
    size_t statement_count;
} sample;
typedef struct {
    gs_statement goose;
    sqlite3_stmt *sqlite;
    uint64_t columns;
} statement;
typedef struct {
    int goose, memory, initialized, repetitions;
    const char *dataset, *database, *workloads, *output, *build_metadata;
    sh_shell shell;
    sqlite3 *sqlite;
    gs_runtime_options runtime;
    gs_open_options options;
    gs_capability_info capabilities;
    gs_function callback;
    uint64_t callbacks, callback_errors, progress_calls;
    unsigned char *copy;
    int error_status;
    const char *error_operation;
    char error_message[512];
    gs_error_details details;
    json *manifest, *build;
    json *result_schema;
    gs_statement retained_statement;
    gs_backup_job retained_job;
    gs_connection retained_connection;
    char *retained_directory;
    uint64_t dataset_bytes, dataset_rows;
} driver;
static void allocation_error(void)
{
    fputs("native benchmark: host allocation/JSON failure\n",stderr);
    exit(SH_RESOURCE);
}
static json *object(void) { json *j=json_object_new_object(); if (!j) allocation_error(); return j; }
static json *array(void) { json *j=json_object_new_array(); if (!j) allocation_error(); return j; }
static json *number(uint64_t n) { json *j=json_object_new_uint64(n); if (!j) allocation_error(); return j; }
static json *signed_number(int64_t n) { json *j=json_object_new_int64(n); if (!j) allocation_error(); return j; }
static json *string(const char *s) { json *j=json_object_new_string(s); if (!j) allocation_error(); return j; }
static void field(json *j, const char *key, json *v) { if (json_object_object_add(j,key,v)) allocation_error(); }
static void item(json *j, json *v) { if (json_object_array_add(j,v)) allocation_error(); }
static json *member(json *j, const char *key)
{
    json *v=NULL;
    return json_object_object_get_ex(j,key,&v) ? v : NULL;
}
static int fail(driver *d, int code, const char *operation, const char *message)
{
    if (!d->error_status) {
        d->error_status=code;
        d->error_operation=operation;
        snprintf(d->error_message,sizeof d->error_message,"%s",message);
    }
    return code;
}
static int goose_error(driver *d, gs_statement s, int32_t status, const char *operation)
{
    if (!d->error_status) {
        d->details=(gs_error_details)SH_HEADER(gs_error_details);
        int32_t observed;
        if (s.object_id) observed=gs_error_info(s,&d->details);
        else if (d->shell.connection.object_id) observed=gs_connection_error_info(d->shell.connection,&d->details);
        else observed=gs_runtime_error_info(&d->details);
        if (observed != GS_OK) d->details.category=observed;
    }
    sh_error(&d->shell,s,status,operation);
    return fail(d,(int)status,operation,"public Goose API returned an error; structured details retained");
}
static int goose_connection_error(driver *d, gs_connection connection, int32_t status, const char *operation)
{
    gs_connection saved=d->shell.connection;
    d->shell.connection=connection;
    int result=goose_error(d,(gs_statement){0},status,operation);
    d->shell.connection=saved;
    return result;
}
static int sqlite_error(driver *d, sqlite3 *db, int status, const char *operation)
{
    return fail(d,status,operation,db ? sqlite3_errmsg(db) : sqlite3_errstr(status));
}
static int clock_ns(driver *d, uint64_t *out)
{
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC,&t)) return fail(d,SH_IO,"clock_gettime",strerror(errno));
    *out=(uint64_t)t.tv_sec*UINT64_C(1000000000)+(uint64_t)t.tv_nsec;
    return 0;
}
static char *path_join(const char *directory, const char *name)
{
    size_t a=strlen(directory), b=strlen(name);
    if (a > SIZE_MAX-b-2) allocation_error();
    char *p=malloc(a+b+2);
    if (!p) allocation_error();
    memcpy(p,directory,a); p[a]='/'; memcpy(p+a+1,name,b+1);
    return p;
}
static void program_free(program *p)
{
    for (size_t i=0; i<p->count; i++) free(p->items[i].sql);
    free(p->items); memset(p,0,sizeof *p);
}
static int collect_statement(void *context, const char *sql, size_t n)
{
    program *p=context;
    if (p->count == MAX_STATEMENTS) return SH_RESOURCE;
    if (p->count == p->capacity) {
        size_t capacity=p->capacity ? p->capacity*2 : 8;
        sql_text *items=realloc(p->items,capacity*sizeof *items);
        if (!items) return SH_RESOURCE;
        p->items=items; p->capacity=capacity;
    }
    char *copy=malloc(n+1);
    if (!copy) return SH_RESOURCE;
    memcpy(copy,sql,n); copy[n]=0;
    p->items[p->count++]=(sql_text){copy,n};
    return 0;
}
static int split_text(driver *d, program *p, char *text)
{
    size_t n=strlen(text);
    if (!n) return 0;
    FILE *f=fmemopen(text,n,"rb");
    if (!f) return fail(d,SH_IO,"SQL input",strerror(errno));
    int rc=sh_split(f,p,collect_statement,NULL,NULL);
    if (fclose(f) && !rc) rc=SH_IO;
    return rc ? fail(d,rc,"SQL splitting","invalid, oversized, or non-SQL workload input") : 0;
}
static int digest_add(driver *d, EVP_MD_CTX *hash, const void *p, size_t n)
{
    return !n || EVP_DigestUpdate(hash,p,n) == 1 ? 0 : fail(d,SH_INTERNAL,"SHA-256","EVP_DigestUpdate failed");
}
static int digest_integer(driver *d, EVP_MD_CTX *hash, uint64_t value, size_t n)
{
    unsigned char bytes[16];
    for (size_t i=0; i<n; i++) bytes[i]=i < 8 ? (unsigned char)(value >> (i*8)) : (value >> 63 ? 255 : 0);
    return digest_add(d,hash,bytes,n);
}
static EVP_MD_CTX *digest_begin(driver *d, const char *prefix, size_t bytes)
{
    EVP_MD_CTX *hash=EVP_MD_CTX_new();
    if (!hash) { fail(d,SH_RESOURCE,"SHA-256","EVP_MD_CTX_new failed"); return NULL; }
    if (EVP_DigestInit_ex(hash,EVP_sha256(),NULL) != 1 || digest_add(d,hash,prefix,bytes)) {
        fail(d,SH_INTERNAL,"SHA-256","EVP_DigestInit_ex failed"); EVP_MD_CTX_free(hash); return NULL;
    }
    return hash;
}
static int digest_end(driver *d, EVP_MD_CTX *hash, char out[65])
{
    unsigned char bytes[EVP_MAX_MD_SIZE]; unsigned int n=0;
    int good=EVP_DigestFinal_ex(hash,bytes,&n) == 1 && n == 32;
    EVP_MD_CTX_free(hash);
    if (!good) return fail(d,SH_INTERNAL,"SHA-256","EVP_DigestFinal_ex failed");
    static const char hex[]="0123456789abcdef";
    for (size_t i=0; i<32; i++) { out[2*i]=hex[bytes[i] >> 4]; out[2*i+1]=hex[bytes[i]&15]; }
    out[64]=0;
    return 0;
}
static int prepare(driver *d, const sql_text *text, kind operation, statement *s, sample *m)
{
    memset(s,0,sizeof *s); m->prepare_calls++;
    if (d->goose) {
        gs_execution_options options=d->options.execution;
        if (operation == WORKLIMIT) options.work_units=WORK_LIMIT;
        int32_t rc=gs_prepare_with_options(d->shell.connection,(const uint8_t *)text->sql,text->bytes,&options,&s->goose);
        if (rc != GS_OK) return goose_error(d,s->goose,rc,"prepare");
        rc=gs_column_count(s->goose,&s->columns);
        if (rc != GS_OK) return goose_error(d,s->goose,rc,"column count");
    } else {
        const char *tail=NULL;
        int rc=sqlite3_prepare_v2(d->sqlite,text->sql,(int)text->bytes,&s->sqlite,&tail);
        if (rc != SQLITE_OK) return sqlite_error(d,d->sqlite,rc,"prepare");
        if (!s->sqlite || tail != text->sql+text->bytes) return fail(d,SH_DATA,"prepare","SQLite did not consume the complete split statement");
        s->columns=(uint64_t)sqlite3_column_count(s->sqlite);
    }
    if (s->columns > SH_COLUMNS_MAX) return fail(d,SH_RESOURCE,"column count","result exceeds bounded driver column capacity");
    return 0;
}
static int finish_statement(driver *d, statement *s, sample *m, int reset, int expected)
{
    int result=0;
    if (d->goose && s->goose.object_id) {
        if (reset) {
            m->reset_calls++;
            int32_t rc=gs_reset(s->goose);
            if (rc != GS_OK) result=goose_error(d,s->goose,rc,"reset");
        }
        m->finalize_calls++;
        int32_t rc=gs_finalize(&s->goose);
        if (rc != GS_OK) {
            d->retained_statement=s->goose;
            if (!result) result=goose_error(d,s->goose,rc,"finalize");
        }
    } else if (!d->goose && s->sqlite) {
        if (reset) {
            m->reset_calls++;
            int rc=sqlite3_reset(s->sqlite);
            if (rc != SQLITE_OK) result=sqlite_error(d,d->sqlite,rc,"reset");
        }
        m->finalize_calls++;
        int rc=sqlite3_finalize(s->sqlite); s->sqlite=NULL;
        if (rc != SQLITE_OK && rc != expected && !result) result=sqlite_error(d,d->sqlite,rc,"finalize");
    }
    return result;
}
static int transaction(driver *d, uint32_t *state)
{
    if (!d->goose) { *state=sqlite3_get_autocommit(d->sqlite) ? GS_STATE_AUTOCOMMIT : GS_STATE_TRANSACTION; return 0; }
    int32_t rc=gs_transaction_state(d->shell.connection,state);
    return rc == GS_OK ? 0 : goose_error(d,(gs_statement){0},rc,"transaction state");
}
static int value_at(driver *d, statement *s, uint32_t i, gs_value *v, sample *m)
{
    memset(v,0,sizeof *v); m->column_calls++;
    if (d->goose) {
        int32_t rc=gs_column(s->goose,i,v);
        return rc == GS_OK ? 0 : goose_error(d,s->goose,rc,"column");
    }
    int type=sqlite3_column_type(s->sqlite,(int)i);
    switch (type) {
    case SQLITE_NULL: v->is_null=1; break;
    case SQLITE_INTEGER: v->descriptor.tag=GS_TYPE_BIGINT; v->integer=sqlite3_column_int64(s->sqlite,(int)i); break;
    case SQLITE_FLOAT: v->descriptor.tag=GS_TYPE_DOUBLE; v->real=sqlite3_column_double(s->sqlite,(int)i); break;
    case SQLITE_TEXT: v->descriptor.tag=GS_TYPE_TEXT; v->bytes.data=sqlite3_column_text(s->sqlite,(int)i); break;
    case SQLITE_BLOB: v->descriptor.tag=GS_TYPE_BLOB; v->bytes.data=sqlite3_column_blob(s->sqlite,(int)i); break;
    default: return fail(d,SH_INTERNAL,"column","unknown SQLite storage class");
    }
    if (type == SQLITE_TEXT || type == SQLITE_BLOB) {
        v->bytes.size=(uint64_t)sqlite3_column_bytes(s->sqlite,(int)i);
        if (!v->bytes.data && (type == SQLITE_TEXT || v->bytes.size)) return sqlite_error(d,d->sqlite,SQLITE_NOMEM,"column bytes");
    }
    return 0;
}
static int hash_value(driver *d, EVP_MD_CTX *hash, const gs_value *v)
{
    if (v->is_null) return digest_add(d,hash,"N",1);
    if (v->descriptor.tag == GS_TYPE_TEXT || v->descriptor.tag == GS_TYPE_BLOB) {
        int rc=digest_add(d,hash,v->descriptor.tag == GS_TYPE_TEXT ? "T" : "B",1);
        if (!rc) rc=digest_integer(d,hash,v->bytes.size,8);
        return rc ? rc : digest_add(d,hash,v->bytes.data,(size_t)v->bytes.size);
    }
    if (v->descriptor.tag == GS_TYPE_DOUBLE) {
        uint64_t bits; memcpy(&bits,&v->real,sizeof bits);
        int rc=digest_add(d,hash,"F",1);
        return rc ? rc : digest_integer(d,hash,bits,8);
    }
    if (v->descriptor.tag != GS_TYPE_BOOLEAN && v->descriptor.tag != GS_TYPE_BIGINT && v->descriptor.tag != GS_TYPE_DECIMAL &&
        v->descriptor.tag != GS_TYPE_DATE && v->descriptor.tag != GS_TYPE_TIMESTAMP)
        return fail(d,SH_DATA,"checksum","unsupported public value descriptor");
    int rc=digest_add(d,hash,"I",1);
    return rc ? rc : digest_integer(d,hash,(uint64_t)(v->integer-
        (v->descriptor.tag == GS_TYPE_DATE ? DATE_UNIX_ORDINAL : 0)),8);
}
static int progress(void *context)
{
    driver *d=context;
    d->progress_calls++;
    return d->progress_calls >= WORK_LIMIT/100;
}
static int capture_types(driver *d, statement *s)
{
    json *columns=array();
    for (uint32_t i=0; i<s->columns; i++) {
        json *column=object();
        if (d->goose) {
            gs_type type={0};
            int32_t rc=gs_column_type(s->goose,i,&type);
            if (rc != GS_OK) { json_object_put(column); json_object_put(columns); return goose_error(d,s->goose,rc,"result descriptor"); }
            field(column,"tag",number(type.tag));
            field(column,"precision",number(type.precision));
            field(column,"scale",number(type.scale));
            field(column,"collation",number(type.collation));
        } else {
            const char *type=sqlite3_column_decltype(s->sqlite,(int)i);
            field(column,"sqlite_declared_type",type ? string(type) : NULL);
            field(column,"dynamic_storage_classes",string("NULL/INTEGER/FLOAT/TEXT/BLOB; checksum tags reflect each actual value"));
        }
        item(columns,column);
    }
    item(d->result_schema,columns);
    return 0;
}
static int execute_statement(driver *d, statement *s, kind operation, sample *m, EVP_MD_CTX *hash, uint64_t start)
{
    uint32_t before=0, after=0;
    int result=transaction(d,&before);
    sqlite3_int64 total_before=d->goose ? 0 : sqlite3_total_changes64(d->sqlite);
    if (result) return result;
    uint64_t parameters=0;
    if (d->goose) {
        int32_t rc=gs_parameter_count(s->goose,&parameters);
        if (rc != GS_OK) return goose_error(d,s->goose,rc,"parameter count");
    } else parameters=(uint64_t)sqlite3_bind_parameter_count(s->sqlite);
    if (parameters != (operation == BIND ? 1u : 0u)) return fail(d,SH_DATA,"parameters","only @embedding:bind accepts exactly one BIGINT parameter");
    if (operation == BIND) {
        m->bind_calls++;
        if (d->goose) {
            gs_value v={.descriptor={.tag=GS_TYPE_BIGINT},.integer=1};
            int32_t rc=gs_bind(s->goose,1,&v);
            if (rc != GS_OK) return goose_error(d,s->goose,rc,"bind BIGINT");
        } else {
            int rc=sqlite3_bind_int64(s->sqlite,1,1);
            if (rc != SQLITE_OK) return sqlite_error(d,d->sqlite,rc,"bind BIGINT");
        }
    }
    if (hash) {
        if (d->result_schema && (result=capture_types(d,s))) return result;
        if ((result=digest_add(d,hash,"S",1)) || (result=digest_integer(d,hash,s->columns,8))) return result;
    }
    if (s->columns) m->result_statements++; else m->no_result_statements++;
    if (!d->goose && sqlite3_stmt_readonly(s->sqlite)) m->readonly_statements++;
    uint64_t callbacks=d->callbacks;
    if (!d->goose && operation == WORKLIMIT) {
        d->progress_calls=0;
        sqlite3_progress_handler(d->sqlite,100,progress,d);
    }
    int status=0;
    if (d->goose && !s->columns) {
        uint64_t affected=0; m->execute_calls++;
        status=gs_execute(s->goose,&affected);
        if (status == GS_OK) { m->affected_rows+=affected; status=GS_DONE; }
    } else {
        for (;;) {
            m->step_calls++;
            status=d->goose ? gs_step(s->goose) : sqlite3_step(s->sqlite);
            if (status != (d->goose ? GS_ROW : SQLITE_ROW)) break;
            if (!m->rows && start && (result=clock_ns(d,&m->first_row_ns))) break;
            if (!m->rows && start) m->first_row_ns-=start;
            m->rows++;
            if (hash && (result=digest_add(d,hash,"R",1))) break;
            for (uint32_t col=0; col<s->columns; col++) {
                gs_value v;
                if ((result=value_at(d,s,col,&v,m))) break;
                if (operation == ROWCOPY && !v.is_null && (v.descriptor.tag == GS_TYPE_TEXT || v.descriptor.tag == GS_TYPE_BLOB)) {
                    if (v.bytes.size > COPY_BYTES) { result=fail(d,SH_RESOURCE,"column copy","value exceeds preadmitted copy buffer"); break; }
                    if (d->goose || v.bytes.size) m->column_copy_calls++;
                    m->copied_bytes+=v.bytes.size;
                    if (d->goose) {
                        uint64_t required=0;
                        int32_t rc=gs_column_copy(s->goose,col,d->copy,v.bytes.size,&required);
                        if (rc != GS_OK) { result=goose_error(d,s->goose,rc,"column copy"); break; }
                        if (required != v.bytes.size) { result=fail(d,SH_INTERNAL,"column copy","copy size changed"); break; }
                    } else if (v.bytes.size) memcpy(d->copy,v.bytes.data,(size_t)v.bytes.size);
                    v.bytes.data=d->copy;
                }
                if (hash && (result=hash_value(d,hash,&v))) break;
            }
            if (result) break;
        }
        if (!d->goose) {
            if (operation == WORKLIMIT) sqlite3_progress_handler(d->sqlite,0,NULL,NULL);
            if (status == SQLITE_DONE && sqlite3_total_changes64(d->sqlite) != total_before)
                m->affected_rows+=(uint64_t)sqlite3_changes64(d->sqlite);
        } else if (status == GS_DONE) {
            uint64_t affected=0;
            int32_t rc=gs_affected_rows(s->goose,&affected);
            if (rc != GS_OK) result=goose_error(d,s->goose,rc,"affected rows");
            else m->affected_rows+=affected;
        }
    }
    m->callback_calls+=d->callbacks-callbacks;
    if (!result && d->callback_errors) result=fail(d,SH_INTERNAL,"callback","host result builder failed");
    if (!result && operation == WORKLIMIT) {
        int expected=d->goose ? GS_LIMIT : SQLITE_INTERRUPT;
        if (status != expected) result=fail(d,SH_DATA,"work limit","expected bounded work interruption did not occur");
        else if (d->goose) {
            gs_error_details details=SH_HEADER(gs_error_details);
            int32_t rc=gs_error_info(s->goose,&details);
            if (rc != GS_OK) result=goose_error(d,s->goose,rc,"work limit details");
            else if (details.category != GS_LIMIT || details.subcode != GS_SUBCODE_LIMIT_WORK)
                result=fail(d,SH_DATA,"work limit","LIMIT was not the admitted work-unit limit");
        }
    } else if (!result && status != (d->goose ? GS_DONE : SQLITE_DONE)) {
        result=d->goose ? goose_error(d,s->goose,status,"execute/step") : sqlite_error(d,d->sqlite,status,"step");
    }
    if (d->goose && m->statements && m->statement_count < MAX_STATEMENTS) {
        gs_statement_counters_info *c=&m->statements[m->statement_count];
        *c=(gs_statement_counters_info)SH_HEADER(gs_statement_counters_info);
        int32_t rc=gs_statement_counters(s->goose,c);
        if (rc != GS_OK && !(operation == WORKLIMIT && rc == GS_LIMIT) && !result)
            result=goose_error(d,s->goose,rc,"statement counters");
        else if (rc == GS_OK) m->statement_count++;
    } else if (!d->goose) {
        m->sqlite_vm_steps+=(uint64_t)sqlite3_stmt_status(s->sqlite,SQLITE_STMTSTATUS_VM_STEP,1);
        m->sqlite_fullscan_steps+=(uint64_t)sqlite3_stmt_status(s->sqlite,SQLITE_STMTSTATUS_FULLSCAN_STEP,1);
        m->sqlite_sorts+=(uint64_t)sqlite3_stmt_status(s->sqlite,SQLITE_STMTSTATUS_SORT,1);
        m->sqlite_autoindex+=(uint64_t)sqlite3_stmt_status(s->sqlite,SQLITE_STMTSTATUS_AUTOINDEX,1);
    }
    if (!result) result=transaction(d,&after);
    if (!result) {
        if (before == GS_STATE_AUTOCOMMIT && after != GS_STATE_AUTOCOMMIT) m->transaction_begins++;
        if (before != GS_STATE_AUTOCOMMIT && after == GS_STATE_AUTOCOMMIT) m->transaction_ends++;
    }
    return result;
}
static int execute_program(driver *d, const program *p, kind operation, sample *m, EVP_MD_CTX *hash, uint64_t start)
{
    for (size_t i=0; i<p->count; i++) {
        statement s;
        int result=prepare(d,&p->items[i],operation,&s,m);
        if (!result) result=execute_statement(d,&s,operation,m,hash,start);
        int cleanup=finish_statement(d,&s,m,result == 0 && operation != WORKLIMIT,
            operation == WORKLIMIT && !result && !d->goose ? SQLITE_INTERRUPT : SQLITE_OK);
        if (!result) result=cleanup;
        if (result) return result;
    }
    return 0;
}
static int auxiliary(driver *d, const program *p)
{
    if (d->retained_statement.object_id)
        return fail(d,GS_BUSY,"native cleanup prerequisite","a retained statement must be finalized before further SQL");
    sample m={0};
    return execute_program(d,p,SQL,&m,NULL,0);
}
static void goose_identity(void *context, uint64_t count, const gs_value *arguments, gs_result_builder *builder)
{
    driver *d=context; d->callbacks++;
    if (count != 1) { d->callback_errors++; return; }
    int32_t rc=gs_host_result_value(builder,&arguments[0]);
    if (rc != GS_OK) d->callback_errors++;
}
static void sqlite_identity(sqlite3_context *context, int count, sqlite3_value **arguments)
{
    driver *d=sqlite3_user_data(context); d->callbacks++;
    if (count != 1) { sqlite3_result_error(context,"bench_identity arity",-1); return; }
    sqlite3_result_value(context,arguments[0]);
}
static int register_callback(driver *d)
{
    if (d->goose) {
        static const uint8_t name[]="bench_identity";
        static const gs_type argument={.tag=GS_TYPE_BIGINT};
        gs_host_definition definition=SH_HEADER(gs_host_definition);
        definition.metadata=(gs_host_metadata)SH_HEADER(gs_host_metadata);
        definition.metadata.kind=GS_HOST_SCALAR; definition.metadata.volatility=GS_VOLATILE;
        definition.metadata.name=(gs_bytes){name,sizeof name-1};
        definition.metadata.argument_count=1; definition.metadata.arguments=&argument;
        definition.metadata.result_type=argument; definition.context=d; definition.scalar=goose_identity;
        int32_t rc=gs_register_scalar(d->shell.connection,&definition,&d->callback);
        return rc == GS_OK ? 0 : goose_error(d,(gs_statement){0},rc,"register scalar");
    }
    int rc=sqlite3_create_function_v2(d->sqlite,"bench_identity",1,SQLITE_UTF8,d,sqlite_identity,NULL,NULL,NULL);
    return rc == SQLITE_OK ? 0 : sqlite_error(d,d->sqlite,rc,"register scalar");
}
static int close_connection(driver *d)
{
    int result=0;
    if (d->goose) {
        if (d->callback.object_id) {
            int32_t rc=gs_unregister_scalar(&d->callback);
            if (rc != GS_OK) result=goose_error(d,(gs_statement){0},rc,"unregister scalar");
        }
        if (d->shell.connection.object_id) {
            int32_t rc=gs_close(&d->shell.connection);
            if (rc != GS_OK && !result) result=goose_error(d,(gs_statement){0},rc,"close");
        }
    } else if (d->sqlite) {
        int rc=sqlite3_close(d->sqlite);
        if (rc != SQLITE_OK) result=sqlite_error(d,d->sqlite,rc,"close");
        else d->sqlite=NULL;
    }
    return result;
}
static int sqlite_configuration(driver *d)
{
    const char *sql=d->memory ?
        "PRAGMA foreign_keys=ON;PRAGMA locking_mode=EXCLUSIVE;PRAGMA journal_mode=MEMORY;PRAGMA synchronous=FULL;PRAGMA temp_store=MEMORY;PRAGMA cache_size=-65536;PRAGMA mmap_size=0;" :
        "PRAGMA foreign_keys=ON;PRAGMA locking_mode=EXCLUSIVE;PRAGMA journal_mode=DELETE;PRAGMA synchronous=FULL;PRAGMA temp_store=MEMORY;PRAGMA cache_size=-65536;PRAGMA mmap_size=0;";
    int rc=sqlite3_exec(d->sqlite,sql,NULL,NULL,NULL);
    return rc == SQLITE_OK ? 0 : sqlite_error(d,d->sqlite,rc,"SQLite configuration");
}
static int copy_sqlite(driver *d, sqlite3 *destination, sqlite3 *source)
{
    sqlite3_backup *backup=sqlite3_backup_init(destination,"main",source,"main");
    if (!backup) return sqlite_error(d,destination,sqlite3_errcode(destination),"backup init");
    int rc=sqlite3_backup_step(backup,-1);
    int cleanup=sqlite3_backup_finish(backup);
    if (rc != SQLITE_DONE) return sqlite_error(d,destination,rc,"backup step");
    return cleanup == SQLITE_OK ? 0 : sqlite_error(d,destination,cleanup,"backup finish");
}
static int open_connection(driver *d, int create)
{
    if (d->goose) {
        int32_t rc;
        if (d->memory) rc=gs_open(NULL,0,&d->options,&d->shell.connection);
        else if (create) rc=gs_create((const uint8_t *)d->database,strlen(d->database),&d->options,&d->shell.connection);
        else rc=gs_open((const uint8_t *)d->database,strlen(d->database),&d->options,&d->shell.connection);
        if (rc != GS_OK) return goose_error(d,(gs_statement){0},rc,"open/create");
        rc=gs_set_temporary_directory(d->shell.connection,(const uint8_t *)d->dataset,strlen(d->dataset));
        return rc == GS_OK ? 0 : goose_error(d,(gs_statement){0},rc,"temporary directory");
    }
    int rc=sqlite3_open_v2(d->memory ? ":memory:" : d->database,&d->sqlite,SQLITE_OPEN_READWRITE|(d->memory ? SQLITE_OPEN_CREATE : 0),NULL);
    if (rc != SQLITE_OK) return sqlite_error(d,d->sqlite,rc,"open");
    if (d->memory) {
        sqlite3 *source=NULL;
        rc=sqlite3_open_v2(d->database,&source,SQLITE_OPEN_READONLY,NULL);
        int result=rc == SQLITE_OK ? copy_sqlite(d,d->sqlite,source) : sqlite_error(d,source,rc,"preload open");
        if (source) {
            rc=sqlite3_close(source);
            if (rc != SQLITE_OK && !result) result=sqlite_error(d,source,rc,"preload close");
        }
        if (result) return result;
    }
    return sqlite_configuration(d);
}
static int read_manifest(driver *d)
{
    static const char *tables[]={"customers","products","orders","order_lines","stock_movements","empty_rows"};
    char *path=path_join(d->dataset,"manifest.json");
    d->manifest=json_object_from_file(path); free(path);
    if (!d->manifest) return fail(d,SH_DATA,"dataset manifest","cannot parse manifest.json");
    json *order=member(d->manifest,"load_order"), *entries=member(d->manifest,"tables"), *rows=member(d->manifest,"rows");
    if (!json_object_is_type(order,json_type_array) || json_object_array_length(order) != 6 ||
        !json_object_is_type(entries,json_type_object) || !json_object_is_type(rows,json_type_int) || json_object_get_int64(rows) < 1 ||
        json_object_get_int64(member(d->manifest,"version")) != 1)
        return fail(d,SH_DATA,"dataset manifest","dataset version/load order/row count contract mismatch");
    d->dataset_rows=(uint64_t)json_object_get_int64(rows);
    uint64_t sum=0;
    for (size_t i=0; i<6; i++) {
        json *name=json_object_array_get_idx(order,i), *entry=member(entries,tables[i]);
        if (!json_object_is_type(name,json_type_string) || strcmp(json_object_get_string(name),tables[i]) || !entry)
            return fail(d,SH_DATA,"dataset manifest","canonical table load order mismatch");
        json *count=member(entry,"rows");
        if (!json_object_is_type(count,json_type_int) || json_object_get_int64(count) < 0)
            return fail(d,SH_DATA,"dataset manifest","invalid table row count");
        sum+=(uint64_t)json_object_get_int64(count);
        char filename[64]; snprintf(filename,sizeof filename,"%s.csv",tables[i]);
        path=path_join(d->dataset,filename);
        struct stat st;
        int rc=stat(path,&st); free(path);
        if (rc || st.st_size < 0) return fail(d,SH_IO,"dataset CSV stat",strerror(errno));
        if ((uint64_t)st.st_size > UINT64_C(8589934592)-d->dataset_bytes)
            return fail(d,SH_RESOURCE,"dataset admission","encoded dataset exceeds explicit 8 GiB input bound");
        d->dataset_bytes+=(uint64_t)st.st_size;
    }
    if (sum != d->dataset_rows) return fail(d,SH_DATA,"dataset manifest","total rows differ from table rows");
    return 0;
}
static void configure_goose(driver *d)
{
    uint64_t private_bytes=d->dataset_bytes*4+512*MIB;
    d->runtime=(gs_runtime_options)SH_HEADER(gs_runtime_options);
    d->runtime.native_metadata_bytes=64*MIB; d->runtime.export_bytes=64*MIB;
    d->runtime.runtime_limit=private_bytes+2048*MIB;
    d->options=(gs_open_options)SH_HEADER(gs_open_options);
    d->options.flags=d->memory ? GS_OPEN_MEMORY : 0;
    d->options.limits=(gs_limits)SH_HEADER(gs_limits);
    d->options.limits.clean_bytes=64*MIB; d->options.limits.dirty_bytes=256*MIB;
    d->options.limits.query_bytes=512*MIB; d->options.limits.metadata_bytes=128*MIB;
    d->options.limits.private_database_bytes=private_bytes;
    /* Broker domains share its 1 GiB connection ceiling, not a summed grant. */
    d->options.limits.total_bytes=1024*MIB;
    d->options.memory_bytes=private_bytes; d->options.dirty_bytes=256*MIB;
    /* 15360 4 KiB frames plus cache control/pin/directory metadata fit within clean_bytes (64 MiB). */
    d->options.clean_frames=15360; d->options.pin_capacity=1024;
    d->options.catalog_bytes=128*MIB; d->options.temporary_bytes=2048*MIB; d->options.temporary_descriptors=128;
    d->options.execution=(gs_execution_options)SH_HEADER(gs_execution_options);
}
static int initialize(driver *d)
{
    int result=read_manifest(d);
    if (result) return result;
    configure_goose(d);
    int32_t status=gs_execution_options_default(&d->options.execution);
    if (status != GS_OK) return fail(d,status,"execution options","public default record initialization failed");
    /* Dataset-derived finite admission, selected before initialization/loading.
     * No retry raises a budget after an observed failure. */
    d->options.execution.work_units=UINT64_C(10000000000);
    d->options.execution.io_calls=UINT64_C(1000000000);
    d->options.execution.compilation_bytes=64*MIB;
    d->options.execution.execution_bytes=128*MIB;
    d->options.execution.compilation_work=UINT64_C(100000000);
    d->options.execution.recursive_rows=UINT64_C(10000000);
    d->options.execution.recursive_iterations=UINT64_C(1000000);
    if (d->goose) {
        status=gs_init(&d->runtime);
        if (status != GS_OK) return goose_error(d,(gs_statement){0},status,"runtime initialization");
        d->initialized=1;
        d->capabilities=(gs_capability_info)SH_HEADER(gs_capability_info);
        status=gs_capabilities(&d->capabilities);
        if (status != GS_OK) return goose_error(d,(gs_statement){0},status,"capabilities");
        if (!d->memory && !d->capabilities.qualified_durable)
            return fail(d,GS_UNSUPPORTED,"native qualification","qualified_durable is zero; native SQL/durability benchmarks are not admitted");
    }
    return open_connection(d,1);
}

static int verify_loaded_table(driver *d, const char *name, json *entry)
{
    json *columns=member(entry,"columns"), *expected=member(entry,"typed_sha256");
    if (!json_object_is_type(columns,json_type_array) || !json_object_is_type(expected,json_type_string) ||
        strlen(json_object_get_string(expected)) != 64)
        return fail(d,SH_DATA,"dataset verification","missing typed schema/digest");
    for (size_t i=0; i<json_object_array_length(columns); i++) {
        json *col=json_object_array_get_idx(columns,i);
        if (!json_object_is_type(col,json_type_array) || json_object_array_length(col) != 2 ||
            !json_object_is_type(json_object_array_get_idx(col,0),json_type_string) ||
            !json_object_is_type(json_object_array_get_idx(col,1),json_type_string))
            return fail(d,SH_DATA,"dataset verification","invalid column schema");
    }
    static const char domain[]="goossql-benchmark-v1";
    EVP_MD_CTX *hash=digest_begin(d,domain,sizeof domain);
    if (!hash) return d->error_status;
    const char *encoded=json_object_to_json_string_ext(columns,JSON_C_TO_STRING_PLAIN|JSON_C_TO_STRING_NOSLASHESCAPE);
    int result=digest_add(d,hash,"[\"",2);
    if (!result) result=digest_add(d,hash,name,strlen(name));
    if (!result) result=digest_add(d,hash,"\",",2);
    if (!result) result=digest_add(d,hash,encoded,strlen(encoded));
    if (!result) result=digest_add(d,hash,"]",1);
    char sql[192];
    int n=snprintf(sql,sizeof sql,"SELECT * FROM \"%s\" ORDER BY %s",name,
        !strcmp(name,"order_lines") ? "order_id,line_no" : "id");
    sql_text text={sql,(size_t)n};
    statement s={0}; sample m={0};
    if (!result) result=prepare(d,&text,SQL,&s,&m);
    if (!result && s.columns != json_object_array_length(columns))
        result=fail(d,SH_DATA,"dataset verification","loaded column count differs from manifest");
    int32_t status=d->goose ? GS_DONE : SQLITE_DONE;
    uint64_t rows=0;
    while (!result && (status=d->goose ? gs_step(s.goose) : sqlite3_step(s.sqlite)) == (d->goose ? GS_ROW : SQLITE_ROW)) {
        rows++;
        result=digest_add(d,hash,"R",1);
        for (uint32_t i=0; !result && i<s.columns; i++) {
            gs_value v;
            result=value_at(d,&s,i,&v,&m);
            if (result) break;
            if (v.is_null) { result=digest_add(d,hash,"\0",1); continue; }
            json *col=json_object_array_get_idx(columns,i);
            const char *type=json_object_get_string(json_object_array_get_idx(col,1));
            size_t bytes=0;
            if (!strcmp(type,"BIGINT") && v.descriptor.tag == GS_TYPE_BIGINT) bytes=8;
            else if (!strcmp(type,"DECIMAL(18,2)") &&
                ((!d->goose && v.descriptor.tag == GS_TYPE_BIGINT) || (v.descriptor.tag == GS_TYPE_DECIMAL &&
                v.descriptor.precision == 18 && v.descriptor.scale == 2))) bytes=16;
            else if (!strcmp(type,"DATE") && (v.descriptor.tag == GS_TYPE_DATE ||
                (!d->goose && v.descriptor.tag == GS_TYPE_BIGINT))) bytes=4;
            else if ((!strcmp(type,"TEXT") && v.descriptor.tag == GS_TYPE_TEXT) ||
                (!strcmp(type,"BLOB") && v.descriptor.tag == GS_TYPE_BLOB)) bytes=(size_t)v.bytes.size;
            else { result=fail(d,SH_DATA,"dataset verification","loaded exact type differs from manifest"); break; }
            result=digest_add(d,hash,"\1",1);
            if (!result) result=digest_integer(d,hash,bytes,8);
            if (!result) {
                if (v.descriptor.tag == GS_TYPE_TEXT || v.descriptor.tag == GS_TYPE_BLOB)
                    result=digest_add(d,hash,v.bytes.data,bytes);
                else result=digest_integer(d,hash,(uint64_t)(v.integer-
                    (v.descriptor.tag == GS_TYPE_DATE ? DATE_UNIX_ORDINAL : 0)),bytes);
            }
        }
    }
    if (!result && status != (d->goose ? GS_DONE : SQLITE_DONE))
        result=d->goose ? goose_error(d,s.goose,status,"dataset verification step") :
            sqlite_error(d,d->sqlite,status,"dataset verification step");
    int cleanup=finish_statement(d,&s,&m,result == 0,0);
    if (!result) result=cleanup;
    char checksum[65];
    if (!result) result=digest_end(d,hash,checksum);
    else EVP_MD_CTX_free(hash);
    if (!result && (rows != (uint64_t)json_object_get_int64(member(entry,"rows")) ||
        strcmp(checksum,json_object_get_string(expected))))
        result=fail(d,SH_DATA,"dataset verification","loaded row count/typed SHA-256 differs from canonical manifest");
    return result;
}
static int load_goose(driver *d)
{
    char *path=path_join(d->dataset,"schema.sql");
    FILE *f=fopen(path,"rb"); free(path);
    if (!f) return fail(d,SH_IO,"schema open",strerror(errno));
    program schema={0};
    int result=sh_split(f,&schema,collect_statement,NULL,NULL);
    if (fclose(f) && !result) result=SH_IO;
    if (!result) result=auxiliary(d,&schema);
    program_free(&schema);
    if (result) return fail(d,result,"schema load","canonical schema execution failed");
    /* Dataset construction is untimed, with fixed committed batches chosen
     * before loading. Measured workloads own their separate transaction sizes;
     * no failed load is retried or converted from atomic to per-batch mode. */
    sh_csv_options csv={.header=1,.delimiter=',',.quote='"',.null_marker="\\N",.newline="\n",
        .max_field=1048576,.max_row=8388608,.batch_bytes=16777216,.batch_rows=LOAD_BATCH_ROWS,.atomic=0};
    json *order=member(d->manifest,"load_order"), *tables=member(d->manifest,"tables");
    for (size_t i=0; i<json_object_array_length(order); i++) {
        const char *name=json_object_get_string(json_object_array_get_idx(order,i));
        char filename[64]; snprintf(filename,sizeof filename,"%s.csv",name);
        path=path_join(d->dataset,filename);
        result=sh_import(&d->shell,path,name,&csv);
        free(path);
        if (result) return fail(d,result,"CSV import","bounded shared CSV importer failed; no budget retry");
        result=verify_loaded_table(d,name,member(tables,name));
        if (result) return result;
    }
    return 0;
}

typedef struct {
    char *directory, *target, *source, *journal;
    gs_connection goose_source;
    sqlite3 *sqlite_source;
    gs_connection goose_recovered;
    int original_closed;
    gs_backup_progress_info progress;
    gs_integrity_result integrity;
    int target_created, source_created;
} operation_state;
static int administration(driver *d, kind operation, const char *path, gs_connection source, operation_state *state)
{
    gs_administration_options options=SH_HEADER(gs_administration_options);
    int32_t rc=gs_administration_options_default(&options);
    if (rc != GS_OK) return goose_error(d,(gs_statement){0},rc,"administration defaults");
    options.execution=d->options.execution; options.integrity=GS_INTEGRITY_FULL;
    gs_backup_job cleanup={0};
    state->progress=(gs_backup_progress_info)SH_HEADER(gs_backup_progress_info);
    state->progress.manifest=(gs_backup_manifest)SH_HEADER(gs_backup_manifest);
    state->integrity=(gs_integrity_result)SH_HEADER(gs_integrity_result);
    if (operation == INTEGRITY)
        rc=gs_integrity_check(d->shell.connection,&options,&state->integrity,&cleanup);
    else if (operation == BACKUP)
        rc=gs_backup(d->shell.connection,(const uint8_t *)path,strlen(path),&options,&state->progress,&cleanup);
    else if (operation == RESTORE)
        rc=gs_restore(source,(const uint8_t *)path,strlen(path),NULL,&options,&state->progress,&cleanup);
    else rc=gs_compact_to(d->shell.connection,(const uint8_t *)path,strlen(path),&options,&state->progress,&cleanup);
    gs_connection diagnostics=operation == RESTORE ? source : d->shell.connection;
    int result=rc == GS_OK ? 0 : goose_connection_error(d,diagnostics,rc,"administration");
    if (cleanup.object_id) {
        rc=gs_retry_job_cleanup(&cleanup);
        if (rc != GS_OK) {
            d->retained_job=cleanup;
            if (!result) result=goose_connection_error(d,diagnostics,rc,"administration cleanup");
        }
    }
    if (!result && operation == INTEGRITY && (state->integrity.category != GS_OK || state->integrity.finding_code))
        result=fail(d,GS_CORRUPT,"integrity","full integrity returned a finding");
    return result;
}
static int sqlite_backup_file(driver *d, const char *path, sqlite3 *source)
{
    sqlite3 *destination=NULL;
    int rc=sqlite3_open_v2(path,&destination,SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE,NULL);
    int result=rc == SQLITE_OK ? 0 : sqlite_error(d,destination,rc,"backup destination open");
    if (!result) {
        rc=sqlite3_exec(destination,"PRAGMA synchronous=FULL;PRAGMA journal_mode=DELETE",NULL,NULL,NULL);
        if (rc != SQLITE_OK) result=sqlite_error(d,destination,rc,"backup destination configuration");
    }
    if (!result) result=copy_sqlite(d,destination,source);
    if (destination) {
        rc=sqlite3_close(destination);
        if (rc != SQLITE_OK && !result) result=sqlite_error(d,destination,rc,"backup destination close");
    }
    return result;
}
static int case_admission(driver *d, const workload *w)
{
    if (d->memory && (w->operation == OPEN || w->connection_fresh))
        return fail(d,GS_UNSUPPORTED,"reopen prerequisite","private memory has no persistent page-cache reopen experiment");
    if ((w->operation == RECOVER_PREPARED || w->operation == RECOVER_COMMITTED) && (!d->goose || d->memory))
        return fail(d,GS_UNSUPPORTED,"recovery prerequisite","Goose PREPARED/COMMITTED recovery requires qualified native Goose storage");
    if (d->goose && (w->operation == BACKUP || w->operation == RESTORE || w->operation == COMPACT) && !d->capabilities.qualified_durable)
        return fail(d,GS_UNSUPPORTED,"publication prerequisite","native output publication requires qualified durable storage");
    return 0;
}
static int operation_setup(driver *d, kind operation, operation_state *s)
{
    memset(s,0,sizeof *s);
    int recovering=operation == RECOVER_PREPARED || operation == RECOVER_COMMITTED;
    if (operation != BACKUP && operation != RESTORE && operation != COMPACT && !recovering) return 0;
    size_t n=strlen(d->database);
    s->directory=malloc(n+15);
    if (!s->directory) allocation_error();
    snprintf(s->directory,n+15,"%s.bench-XXXXXX",d->database);
    if (!mkdtemp(s->directory)) {
        free(s->directory); s->directory=NULL;
        return fail(d,SH_IO,"operation directory",strerror(errno));
    }
    s->target=path_join(s->directory,"output.db");
    if (recovering) {
        size_t bytes=strlen(s->target);
        s->journal=malloc(bytes+11);
        if (!s->journal) allocation_error();
        memcpy(s->journal,s->target,bytes); memcpy(s->journal+bytes,".gsjournal",11);
        s->target_created=1;
        bench_fixture_result fixture=bench_recovery_fixture(d->database,s->target,s->journal,operation == RECOVER_COMMITTED);
        if (fixture.cleanup_error) fprintf(stderr,"recovery fixture cleanup: %s\n",strerror(fixture.cleanup_error));
        if (fixture.error) return fail(d,SH_IO,"recovery fixture construction",strerror(fixture.error));
        return 0;
    }
    if (operation != RESTORE) return 0;
    s->source=path_join(s->directory,"source.db");
    int result;
    s->source_created=1;
    if (d->goose) {
        result=administration(d,BACKUP,s->source,(gs_connection){0},s);
        if (!result) {
            gs_open_options open=d->options; open.flags=GS_OPEN_READ_ONLY;
            int32_t rc=gs_open((const uint8_t *)s->source,strlen(s->source),&open,&s->goose_source);
            if (rc != GS_OK) result=goose_connection_error(d,s->goose_source,rc,"restore source open");
            if (!result) {
                rc=gs_set_temporary_directory(s->goose_source,(const uint8_t *)d->dataset,strlen(d->dataset));
                if (rc != GS_OK) result=goose_connection_error(d,s->goose_source,rc,"restore source temporary directory");
            }
        }
    } else {
        result=sqlite_backup_file(d,s->source,d->sqlite);
        if (!result) {
            int rc=sqlite3_open_v2(s->source,&s->sqlite_source,SQLITE_OPEN_READONLY,NULL);
            if (rc != SQLITE_OK) result=sqlite_error(d,s->sqlite_source,rc,"restore source open");
        }
    }
    return result;
}
static int operation_execute(driver *d, kind operation, operation_state *s)
{
    if (operation == RECOVER_PREPARED || operation == RECOVER_COMMITTED) {
        int result=close_connection(d);
        if (result) return result;
        s->original_closed=1;
        gs_open_options open=d->options; open.flags=0;
        int32_t rc=gs_open((const uint8_t *)s->target,strlen(s->target),&open,&s->goose_recovered);
        return rc == GS_OK ? 0 : goose_connection_error(d,s->goose_recovered,rc,"journal recovery open");
    }
    if (operation == OPEN) {
        int result=close_connection(d);
        if (!result) result=open_connection(d,0);
        if (!result) result=register_callback(d);
        return result;
    }
    if (d->goose) {
        if (s->target) s->target_created=1;
        return administration(d,operation,s->target,s->goose_source,s);
    }
    if (operation == INTEGRITY) {
        sqlite3_stmt *stmt=NULL;
        int rc=sqlite3_prepare_v2(d->sqlite,"PRAGMA integrity_check",-1,&stmt,NULL);
        int result=rc == SQLITE_OK ? 0 : sqlite_error(d,d->sqlite,rc,"integrity prepare");
        if (!result) {
            rc=sqlite3_step(stmt);
            if (rc != SQLITE_ROW) result=sqlite_error(d,d->sqlite,rc,"integrity step");
            else {
                const unsigned char *finding=sqlite3_column_text(stmt,0);
                if (!finding || strcmp((const char *)finding,"ok")) result=fail(d,SQLITE_CORRUPT,"integrity","SQLite full integrity returned a finding");
                else if ((rc=sqlite3_step(stmt)) != SQLITE_DONE) result=fail(d,rc,"integrity","SQLite integrity returned extra findings or error");
            }
        }
        if (stmt) {
            rc=sqlite3_finalize(stmt);
            if (rc != SQLITE_OK && !result) result=sqlite_error(d,d->sqlite,rc,"integrity finalize");
        }
        return result;
    }
    s->target_created=1;
    if (operation == BACKUP || operation == RESTORE)
        return sqlite_backup_file(d,s->target,operation == RESTORE ? s->sqlite_source : d->sqlite);
    sqlite3_stmt *stmt=NULL;
    int rc=sqlite3_prepare_v2(d->sqlite,"VACUUM INTO ?",-1,&stmt,NULL);
    if (rc == SQLITE_OK) rc=sqlite3_bind_text(stmt,1,s->target,-1,SQLITE_STATIC);
    if (rc == SQLITE_OK) rc=sqlite3_step(stmt);
    int result=rc == SQLITE_DONE ? 0 : sqlite_error(d,d->sqlite,rc,"compact VACUUM INTO");
    if (stmt) {
        rc=sqlite3_finalize(stmt);
        if (rc != SQLITE_OK && !result) result=sqlite_error(d,d->sqlite,rc,"compact finalize");
    }
    return result;
}
/* Persistent lock sidecars may be removed only here: this is our exclusive
 * unpublished directory, after all connections/jobs using it have closed. */
static int remove_operation_database(driver *d, const char *path)
{
    const char *suffixes[]={"",".gslock",".gsjournal"};
    size_t bytes=strlen(path);
    char *name=malloc(bytes+11);
    if (!name) allocation_error();
    memcpy(name,path,bytes);
    int result=0;
    for (size_t i=0;i<(d->goose ? 3u : 1u);i++) {
        memcpy(name+bytes,suffixes[i],strlen(suffixes[i])+1);
        if (unlink(name) && errno!=ENOENT) {
            if (!result) result=fail(d,SH_IO,"operation file removal",strerror(errno));
            else fprintf(stderr,"additional operation cleanup failure: %s: %s\n",name,strerror(errno));
        }
    }
    free(name);
    return result;
}
static int operation_cleanup(driver *d, operation_state *s)
{
    int result=0;
    if (s->goose_recovered.object_id) {
        int32_t rc=gs_close(&s->goose_recovered);
        if (rc != GS_OK) {
            d->retained_connection=s->goose_recovered;
            result=goose_connection_error(d,s->goose_recovered,rc,"recovered connection close");
        }
    }
    if (s->goose_source.object_id) {
        int32_t rc=gs_close(&s->goose_source);
        if (rc != GS_OK) {
            d->retained_connection=s->goose_source;
            result=goose_connection_error(d,s->goose_source,rc,"restore source close");
        }
    }
    if (s->sqlite_source) {
        int rc=sqlite3_close(s->sqlite_source);
        if (rc != SQLITE_OK && !result) result=sqlite_error(d,s->sqlite_source,rc,"restore source close");
    }
    if (d->retained_job.object_id || d->retained_connection.object_id) {
        d->retained_directory=s->directory; s->directory=NULL;
        free(s->target); free(s->source); free(s->journal);
        return result ? result : fail(d,GS_BUSY,"operation cleanup","owned native resources retained with their output directory");
    }
    if (s->original_closed) {
        int reopened=open_connection(d,0);
        if (!reopened) reopened=register_callback(d);
        if (!result) result=reopened;
        else if (reopened) fprintf(stderr,"recovery source reopen failed: %d\n",reopened);
    }
    if (s->target_created) {
        int removed=remove_operation_database(d,s->target);
        if (!result) result=removed;
        else if (removed) fprintf(stderr,"operation target cleanup failed: %d\n",removed);
    }
    if (s->source_created) {
        int removed=remove_operation_database(d,s->source);
        if (!result) result=removed;
        else if (removed) fprintf(stderr,"operation source cleanup failed: %d\n",removed);
    }
    if (s->directory && rmdir(s->directory) && !result)
        result=fail(d,SH_IO,"operation directory removal",strerror(errno));
    if (result && s->directory) {
        free(d->retained_directory);
        d->retained_directory=s->directory; s->directory=NULL;
    }
    free(s->target); free(s->source); free(s->journal); free(s->directory);
    return result;
}

static json *u64_array(const uint64_t *values, size_t count)
{
    json *a=array();
    for (size_t i=0; i<count; i++) item(a,number(values[i]));
    return a;
}
static json *counter_json(const gs_statement_counters_info *c)
{
    json *j=object();
#define COUNTER(name) field(j,#name,number(c->name))
    COUNTER(version); COUNTER(epoch); COUNTER(rows_scanned); COUNTER(rows_emitted);
    COUNTER(index_probes); COUNTER(key_comparisons); COUNTER(decoded_bytes);
    COUNTER(cache_hits); COUNTER(cache_misses); COUNTER(peak_live_bytes); COUNTER(peak_retained_bytes);
    COUNTER(spill_bytes_written); COUNTER(spill_bytes_read); COUNTER(hash_partitions); COUNTER(sort_runs); COUNTER(work_units);
    COUNTER(native_read_bytes); COUNTER(native_write_bytes); COUNTER(sync_operations); COUNTER(journal_bytes_written);
    COUNTER(logical_mutation_bytes);
#undef COUNTER
    field(j,"timings_ns",u64_array(c->timings_ns,4));
    json *active=array();
    for (size_t i=0; i<4; i++) item(active,number(c->active[i]));
    field(j,"active",active);
    return j;
}
static int sum_counter(uint64_t *total, uint64_t delta)
{
    if (UINT64_MAX-*total < delta) { *total=UINT64_MAX; return 1; }
    *total+=delta;
    return *total == UINT64_MAX;
}
static json *sample_json(const driver *d, const sample *m)
{
    json *j=object();
#define CALL(name) field(j,#name,number(m->name))
    CALL(prepare_calls); CALL(bind_calls); CALL(step_calls); CALL(execute_calls); CALL(column_calls);
    CALL(column_copy_calls); CALL(copied_bytes); CALL(reset_calls); CALL(finalize_calls);
    CALL(result_statements); CALL(no_result_statements); CALL(affected_rows); CALL(rows);
    CALL(callback_calls); CALL(transaction_begins); CALL(transaction_ends);
    if (!d->goose) {
        CALL(readonly_statements); CALL(sqlite_vm_steps); CALL(sqlite_fullscan_steps); CALL(sqlite_sorts); CALL(sqlite_autoindex);
    } else field(j,"readonly_statements",NULL);
#undef CALL
    field(j,"first_row_ns",m->rows ? number(m->first_row_ns) : NULL);
    json *counters=array();
    for (size_t i=0; i<m->statement_count; i++) item(counters,counter_json(&m->statements[i]));
    field(j,"gs_statement_counters",d->goose ? counters : NULL);
    if (!d->goose) json_object_put(counters);
    uint64_t sync_calls=0, native_write_bytes=0, logical_mutation_bytes=0;
    int saturated=0;
    for (size_t i=0; i<m->statement_count; i++) {
        sum_counter(&sync_calls,m->statements[i].sync_operations);
        saturated|=sum_counter(&native_write_bytes,m->statements[i].native_write_bytes);
        saturated|=sum_counter(&logical_mutation_bytes,m->statements[i].logical_mutation_bytes);
    }
    int available=d->goose && m->statement_count;
    field(j,"sync_calls",available ? number(sync_calls) : NULL);
    field(j,"native_write_bytes",available ? number(native_write_bytes) : NULL);
    field(j,"logical_mutation_bytes",available ? number(logical_mutation_bytes) : NULL);
    field(j,"write_counter_totals_saturated",available ? number((uint64_t)saturated) : NULL);
    field(j,"counter_snapshot_scope",string("after execute/step, before reset/finalize; cleanup timing is not included in this snapshot"));
    if (available && logical_mutation_bytes && !saturated) {
        json *ratio=json_object_new_double((double)native_write_bytes/(double)logical_mutation_bytes);
        if (!ratio) allocation_error();
        field(j,"write_amplification",ratio);
        field(j,"write_amplification_unavailable_reason",NULL);
    } else {
        field(j,"write_amplification",NULL);
        field(j,"write_amplification_unavailable_reason",string(!available ? "no public native statement counters" :
            saturated ? "saturated transfer or logical-mutation byte total" : "zero applied-DML row-image bytes"));
    }
    field(j,"write_amplification_definition",string("sum(native_write_bytes)/sum(logical_mutation_bytes). Logical work is canonical NEW row-image bytes per applied INSERT/UPDATE and OLD per DELETE, including triggers/cascades and later rolled-back work, excluding coalesced no-ops; not committed user payload. Ratio unavailable for zero denominator or saturation."));
    field(j,"unavailable",string(d->goose ?
        "public ABI exposes transfer/sync/journal/logical-DML counters but no dirty/undo peak, merge-pass or readonly-classifier field" :
        "SQLite statement API has no fsync count, sync duration, decoded byte count, retained-capacity or undo-peak field"));
    return j;
}
static json *goose_memory_json(const gs_memory_statistics *m)
{
    json *engine=object();
    field(engine,"live_bytes",u64_array(m->live_bytes,6));
    field(engine,"retained_bytes",u64_array(m->retained_bytes,6));
    field(engine,"pending_bytes",u64_array(m->pending_bytes,6));
    field(engine,"grants",u64_array(m->grants,6));
    field(engine,"runtime_retained_bytes",number(m->runtime_retained_bytes));
    field(engine,"runtime_peak_bytes",number(m->runtime_peak_bytes));
    field(engine,"runtime_limit_bytes",number(m->runtime_limit_bytes));
    return engine;
}
static int memory_observation(driver *d, json *j)
{
    struct rusage usage;
    if (getrusage(RUSAGE_SELF,&usage)) return fail(d,SH_IO,"RSS peak",strerror(errno));
    field(j,"process_peak_rss_bytes",number((uint64_t)usage.ru_maxrss*1024));
    FILE *f=fopen("/proc/self/statm","rb");
    if (!f) return fail(d,SH_IO,"RSS current",strerror(errno));
    unsigned long pages=0, resident=0;
    int fields=fscanf(f,"%lu %lu",&pages,&resident);
    int closed=fclose(f);
    long page_bytes=sysconf(_SC_PAGESIZE);
    if (fields != 2 || closed || page_bytes < 1) return fail(d,SH_IO,"RSS current","cannot read Linux resident pages");
    field(j,"process_rss_bytes",number((uint64_t)resident*(uint64_t)page_bytes));
    if (d->goose) {
        gs_memory_statistics m=SH_HEADER(gs_memory_statistics);
        int32_t rc=gs_memory_stats(d->shell.connection,&m);
        if (rc != GS_OK) return goose_error(d,(gs_statement){0},rc,"memory statistics");
        field(j,"engine_memory",goose_memory_json(&m));
    } else {
        sqlite3_int64 current=0, peak=0;
        int rc=sqlite3_status64(SQLITE_STATUS_MEMORY_USED,&current,&peak,0);
        if (rc != SQLITE_OK) return sqlite_error(d,d->sqlite,rc,"memory statistics");
        json *engine=object();
        field(engine,"sqlite_allocator_current_bytes",number((uint64_t)current));
        field(engine,"sqlite_allocator_highwater_bytes",number((uint64_t)peak));
        field(engine,"retained_capacity_bytes",NULL);
        const int selectors[]={SQLITE_DBSTATUS_CACHE_USED,SQLITE_DBSTATUS_SCHEMA_USED,SQLITE_DBSTATUS_STMT_USED,
            SQLITE_DBSTATUS_CACHE_HIT,SQLITE_DBSTATUS_CACHE_MISS,SQLITE_DBSTATUS_CACHE_WRITE};
        const char *names[]={"cache_bytes","schema_bytes","statement_bytes","cache_hits_cumulative","cache_misses_cumulative","cache_writes_cumulative"};
        for (size_t i=0; i<sizeof selectors/sizeof selectors[0]; i++) {
            int value=0, highwater=0;
            rc=sqlite3_db_status(d->sqlite,selectors[i],&value,&highwater,0);
            if (rc != SQLITE_OK) { json_object_put(engine); return sqlite_error(d,d->sqlite,rc,"database statistics"); }
            field(engine,names[i],number((uint64_t)value));
        }
        field(j,"engine_memory",engine);
    }
    return 0;
}
static int disk_observation(driver *d, json *j)
{
    uint64_t logical=0, allocated=0;
    if (!d->memory) {
        const char *suffixes[]={"","-journal","-wal"};
        for (size_t i=0; i<(d->goose ? 1 : sizeof suffixes/sizeof suffixes[0]); i++) {
            size_t n=strlen(d->database)+strlen(suffixes[i])+1;
            char *path=malloc(n);
            if (!path) allocation_error();
            snprintf(path,n,"%s%s",d->database,suffixes[i]);
            struct stat st;
            int rc=stat(path,&st); free(path);
            if (rc && errno != ENOENT) return fail(d,SH_IO,"database size",strerror(errno));
            if (!rc) { logical+=(uint64_t)st.st_size; allocated+=(uint64_t)st.st_blocks*512; }
        }
    }
    field(j,"database_logical_bytes",number(logical));
    field(j,"database_allocated_bytes",number(allocated));
    field(j,"disk_observation_scope",string("Goose main file, or SQLite main plus journal/WAL siblings; sampled outside timing, not peak space or physical write bytes"));
    return 0;
}
static json *execution_json(const gs_execution_options *o)
{
    json *j=object();
#define OPTION(name) field(j,#name,number(o->name))
    OPTION(flags); OPTION(work_units); OPTION(poll_interval); OPTION(io_calls); OPTION(deadline_ns);
    OPTION(compilation_bytes); OPTION(execution_bytes); OPTION(allowed_capabilities); OPTION(allow_external_effects);
    OPTION(sql_bytes); OPTION(identifier_bytes); OPTION(parse_tokens); OPTION(parse_nodes); OPTION(parse_edges); OPTION(parse_nesting);
    OPTION(compilation_work); OPTION(bind_nodes); OPTION(bind_instructions); OPTION(constant_bytes); OPTION(bind_nesting);
    OPTION(row_bytes); OPTION(expression_bytes); OPTION(execution_nesting); OPTION(recursive_rows); OPTION(recursive_iterations); OPTION(merge_fan_in);
    OPTION(provider_batch_rows); OPTION(provider_batch_bytes); OPTION(provider_error_bytes); OPTION(scalar_arguments);
    OPTION(max_result_bytes); OPTION(max_error_bytes);
#undef OPTION
    field(j,"cancel_token",NULL);
    return j;
}
static json *settings_json(driver *d)
{
    json *j=object();
    if (d->goose) {
        json *runtime=object(), *open=object(), *limits=object(), *capabilities=object();
#define RUNTIME(name) field(runtime,#name,number(d->runtime.name))
        RUNTIME(flags); RUNTIME(runtime_limit); RUNTIME(native_metadata_bytes); RUNTIME(export_bytes);
#undef RUNTIME
#define OPENOPT(name) field(open,#name,number(d->options.name))
        OPENOPT(flags); OPENOPT(memory_bytes); OPENOPT(dirty_bytes); OPENOPT(clean_frames); OPENOPT(pin_capacity);
        OPENOPT(catalog_bytes); OPENOPT(temporary_bytes); OPENOPT(temporary_descriptors);
#undef OPENOPT
#define LIMIT(name) field(limits,#name,number(d->options.limits.name))
        LIMIT(clean_bytes); LIMIT(dirty_bytes); LIMIT(query_bytes); LIMIT(metadata_bytes); LIMIT(private_database_bytes); LIMIT(total_bytes);
#undef LIMIT
        field(open,"limits",limits);
        field(open,"execution",execution_json(&d->options.execution));
        field(j,"runtime",runtime); field(j,"open",open);
        field(capabilities,"platform",number(d->capabilities.platform));
        field(capabilities,"qualified_durable",number(d->capabilities.qualified_durable));
        field(capabilities,"implemented_primitives",number(d->capabilities.implemented_primitives));
        field(capabilities,"qualified_primitives",number(d->capabilities.qualified_primitives));
        field(j,"capabilities",capabilities);
        field(j,"dataset_admission",string("private_bytes=4*encoded_CSV_bytes+512MiB; finite limits chosen once before load; no limit escalation"));
        json *preload=object();
        field(preload,"transaction_mode",string("fixed committed CSV batches, selected before loading; no retry"));
        field(preload,"maximum_rows_per_transaction",number(LOAD_BATCH_ROWS));
        field(preload,"maximum_variable_bytes_per_batch",number(16777216));
        field(preload,"timing_scope",string("untimed dataset construction only; measured workload transactions unchanged"));
        field(j,"preload",preload);
    } else {
        field(j,"sqlite_version",string(sqlite3_libversion()));
        if (d->sqlite) {
            const char *names[]={"foreign_keys","locking_mode","journal_mode","synchronous","temp_store","cache_size","mmap_size","page_size"};
            for (size_t i=0; i<sizeof names/sizeof names[0]; i++) {
                char sql[80]; snprintf(sql,sizeof sql,"PRAGMA %s",names[i]);
                sqlite3_stmt *s=NULL;
                int rc=sqlite3_prepare_v2(d->sqlite,sql,-1,&s,NULL);
                if (rc == SQLITE_OK) rc=sqlite3_step(s);
                if (rc == SQLITE_ROW) {
                    if (sqlite3_column_type(s,0) == SQLITE_INTEGER) field(j,names[i],signed_number(sqlite3_column_int64(s,0)));
                    else {
                        const unsigned char *value=sqlite3_column_text(s,0);
                        if (value) field(j,names[i],string((const char *)value));
                        else fail(d,SQLITE_NOMEM,"runtime options","SQLite pragma text allocation failed");
                    }
                } else if (rc == SQLITE_DONE && !strcmp(names[i],"mmap_size") && d->memory) field(j,names[i],NULL);
                else sqlite_error(d,d->sqlite,rc,"read runtime options");
                if (s) {
                    rc=sqlite3_finalize(s);
                    if (rc != SQLITE_OK) sqlite_error(d,d->sqlite,rc,"runtime options finalize");
                }
            }
        }
    }
    field(j,"durability",string(d->memory ? "private memory; non-durable; not a durable or cold-OS comparison" :
        d->goose ? "qualified native adapter required; synchronous engine commits, no synchronization override" :
        "lifetime-exclusive writer; rollback DELETE journal; synchronous FULL"));
    field(j,"timing_scope",string("CLOCK_MONOTONIC wall time; SQL split excluded; prepare/bind/execute/step/column/counters/reset/finalize included; bind-reuse prepare excluded; setup/teardown/hash/JSON/memory sampling excluded"));
    field(j,"checksum_format",string("SHA256(goossql-native-result-v1\\0; each statement S,u64LE(columncount); each row R; null N; integer-family I,i64LE; double F,binary64LE; text T or blob B,u64LE(bytes),payload). DATE hashes subtract src/calendar.goose::UNIX_DAY=719162 to epoch days; SQL/SDK values unchanged. DECIMAL hashes its coefficient; exact descriptors disclosed separately; restrict or explicitly adapt peer types."));
    field(j,"sqlite_type_adaptation",string("SQLite has dynamic storage classes; orchestrator stores DECIMAL as scaled BIGINT coefficients and DATE as BIGINT epoch days. Loaded tables are checked against canonical typed dataset SHA under that explicit adaptation; matching bytes alone does not prove exact SQL type semantics."));
    if (d->goose) field(j,"temporary_directory",string(d->dataset));
    return j;
}
static int parse_kind(driver *d, workload *w, char **text)
{
    if (!strncmp(*text,"@worklimit:",11)) { w->operation=WORKLIMIT; *text+=11; return 0; }
    if (!strncmp(*text,"@enginecold:",12)) { w->connection_fresh=1; *text+=12; return 0; }
    if (**text != '@') return 0;
    char *space=strchr(*text,' ');
    if (!space) return fail(d,SH_DATA,"workload directive","directive requires a following SQL verification/measurement statement");
    *space=0;
    const char *directive=*text;
    const char *names[]={"@embedding:bind","@embedding:rowcopy","@embedding:callback","@operation:open","@operation:integrity",
        "@operation:backup","@operation:restore","@operation:compact","@operation:recover_prepared","@operation:recover_committed"};
    const kind kinds[]={BIND,ROWCOPY,CALLBACK,OPEN,INTEGRITY,BACKUP,RESTORE,COMPACT,RECOVER_PREPARED,RECOVER_COMMITTED};
    for (size_t i=0; i<sizeof kinds/sizeof kinds[0]; i++) {
        if (!strcmp(directive,names[i])) { w->operation=kinds[i]; *text=space+1; return 0; }
    }
    return fail(d,SH_DATA,"workload directive","unknown native benchmark operation");
}
static int read_workloads(driver *d, workload **out, size_t *count)
{
    FILE *f=fopen(d->workloads,"rb");
    if (!f) return fail(d,SH_IO,"workload open",strerror(errno));
    size_t capacity=0, total=0;
    const size_t bound=3*SH_SQL_MAX+512;
    char *line=malloc(bound+1);
    if (!line) allocation_error();
    int result=0, c;
    while (!result) {
        size_t n=0;
        while ((c=fgetc(f)) != EOF && c != '\n') {
            if (n == bound || !c || c == '\r') { result=fail(d,SH_DATA,"workload TSV","oversized line, NUL or CR in workload"); break; }
            line[n++]=(char)c;
        }
        if (result || (!n && c == EOF)) break;
        line[n]=0; total+=n;
        if (total > MAX_CASE_BYTES || !sh_utf8((const unsigned char *)line,n)) { result=fail(d,SH_RESOURCE,"workload TSV","workload exceeds 64 MiB bound or is not UTF-8"); break; }
        char *fields[4]={line,NULL,NULL,NULL};
        size_t columns=1;
        for (size_t i=0; i<n; i++) if (line[i] == '\t') {
            if (columns == 4) { result=fail(d,SH_DATA,"workload TSV","expected exactly four TSV fields"); break; }
            line[i]=0; fields[columns++]=line+i+1;
        }
        if (result) break;
        if (columns != 4 || !*fields[0] || strlen(fields[0]) > 255 || !*fields[2]) {
            result=fail(d,SH_DATA,"workload TSV","expected name, setup SQL, measured SQL, teardown SQL"); break;
        }
        if (*count == capacity) {
            capacity=capacity ? capacity*2 : 16;
            workload *grown=realloc(*out,capacity*sizeof *grown);
            if (!grown) allocation_error();
            *out=grown;
        }
        workload *w=&(*out)[(*count)++];
        memset(w,0,sizeof *w);
        w->name=strdup(fields[0]);
        if (!w->name) allocation_error();
        result=parse_kind(d,w,&fields[2]);
        if (!result) result=split_text(d,&w->setup,fields[1]);
        if (!result) result=split_text(d,&w->measured,fields[2]);
        if (!result) result=split_text(d,&w->teardown,fields[3]);
        if (!result && (!w->measured.count || ((w->operation == BIND || w->operation == WORKLIMIT) && w->measured.count != 1)))
            result=fail(d,SH_DATA,"workload TSV","bind/work-limit requires exactly one nonempty statement");
    }
    if (ferror(f) && !result) result=fail(d,SH_IO,"workload read",strerror(errno));
    if (fclose(f) && !result) result=fail(d,SH_IO,"workload close",strerror(errno));
    free(line);
    if (!result && !*count) result=fail(d,SH_DATA,"workload TSV","no workload records");
    return result;
}

static int checksum_program(driver *d, const program *p, kind operation, sample *m, char out[65])
{
    static const char domain[]="goossql-native-result-v1";
    EVP_MD_CTX *hash=digest_begin(d,domain,sizeof domain);
    if (!hash) return d->error_status;
    int result=execute_program(d,p,operation,m,hash,0);
    if (result) { EVP_MD_CTX_free(hash); return result; }
    return digest_end(d,hash,out);
}
static int dataset_state(driver *d, char out[65])
{
    program p={0};
    json *order=member(d->manifest,"load_order");
    int result=0;
    for (size_t i=0; i<json_object_array_length(order); i++) {
        const char *name=json_object_get_string(json_object_array_get_idx(order,i));
        char sql[192];
        int n=snprintf(sql,sizeof sql,"SELECT * FROM \"%s\" ORDER BY %s",name,
            !strcmp(name,"order_lines") ? "order_id,line_no" : "id");
        int rc=collect_statement(&p,sql,(size_t)n);
        if (rc) { result=fail(d,rc,"operation equivalence","cannot construct canonical table scans"); break; }
    }
    sample m={0};
    if (!result) result=checksum_program(d,&p,SQL,&m,out);
    program_free(&p);
    return result;
}
static int operation_verify(driver *d, const workload *w, operation_state *state, sample *m, char out[65], const char before[65])
{
    gs_connection original_goose=d->shell.connection, destination_goose={0};
    sqlite3 *original_sqlite=d->sqlite, *destination_sqlite=NULL;
    int result=0;
    if (state->goose_recovered.object_id) d->shell.connection=state->goose_recovered;
    else if (state->target) {
        if (d->goose) {
            gs_open_options open=d->options; open.flags=GS_OPEN_READ_ONLY;
            int32_t rc=gs_open((const uint8_t *)state->target,strlen(state->target),&open,&destination_goose);
            if (rc != GS_OK) result=goose_connection_error(d,destination_goose,rc,"operation result open");
            else d->shell.connection=destination_goose;
            if (!result) {
                rc=gs_set_temporary_directory(destination_goose,(const uint8_t *)d->dataset,strlen(d->dataset));
                if (rc != GS_OK) result=goose_connection_error(d,destination_goose,rc,"operation temporary directory");
            }
        } else {
            int rc=sqlite3_open_v2(state->target,&destination_sqlite,SQLITE_OPEN_READONLY,NULL);
            if (rc != SQLITE_OK) result=sqlite_error(d,destination_sqlite,rc,"operation result open");
            else d->sqlite=destination_sqlite;
        }
    }
    if (!result) result=checksum_program(d,&w->measured,SQL,m,out);
    char after[65];
    json *schema=d->result_schema; d->result_schema=NULL;
    if (!result) result=dataset_state(d,after);
    d->result_schema=schema;
    if (!result && strcmp(before,after)) result=fail(d,SH_DATA,"operation equivalence","all six canonical dataset tables differ after native operation");
    if (!result && state->goose_recovered.object_id) {
        bench_fixture_result verified=bench_recovery_fixture_verify(d->database,state->target,state->journal,w->operation == RECOVER_COMMITTED);
        if (verified.cleanup_error) fprintf(stderr,"recovery outcome inspection cleanup: %s\n",strerror(verified.cleanup_error));
        if (verified.error) result=fail(d,verified.error == EINVAL || verified.error == EEXIST ? SH_DATA : SH_IO,
            "recovery outcome and journal cleanup",strerror(verified.error));
    }
    if (destination_goose.object_id) {
        int32_t rc=gs_close(&destination_goose);
        if (rc != GS_OK) {
            d->retained_connection=destination_goose;
            if (!result) result=goose_error(d,(gs_statement){0},rc,"operation result close");
        }
    }
    if (destination_sqlite) {
        int rc=sqlite3_close(destination_sqlite);
        if (rc != SQLITE_OK && !result) result=sqlite_error(d,destination_sqlite,rc,"operation result close");
    }
    d->shell.connection=original_goose; d->sqlite=original_sqlite;
    return result;
}
static int reset_reuse(driver *d, statement *s, sample *m)
{
    m->reset_calls++;
    if (d->goose) {
        int32_t rc=gs_reset(s->goose);
        return rc == GS_OK ? 0 : goose_error(d,s->goose,rc,"bind reuse reset");
    }
    int rc=sqlite3_reset(s->sqlite);
    return rc == SQLITE_OK ? 0 : sqlite_error(d,d->sqlite,rc,"bind reuse reset");
}
static int connection_fresh(driver *d)
{
    int result=close_connection(d);
    if (!result) result=open_connection(d,0);
    if (!result) result=register_callback(d);
    return result;
}
static int run_pass(driver *d, const workload *w, int timed, statement *reuse, sample *m, uint64_t *elapsed, char checksum[65], json **operation_metrics)
{
    int result=auxiliary(d,&w->setup);
    int teardown=0;
    uint64_t begin=0, end=0;
    if (!result && w->connection_fresh) result=connection_fresh(d);
    if (result) goto cleanup;
    int is_operation=w->operation >= OPEN && w->operation <= RECOVER_COMMITTED;
    if (is_operation) {
        operation_state state;
        result=operation_setup(d,w->operation,&state);
        char before[65];
        json *schema=d->result_schema; d->result_schema=NULL;
        if (!result) result=dataset_state(d,before);
        d->result_schema=schema;
        if (!result && timed) result=clock_ns(d,&begin);
        if (!result) result=operation_execute(d,w->operation,&state);
        if (timed && begin) {
            int rc=clock_ns(d,&end);
            if (!result) result=rc;
            if (!rc) *elapsed=end-begin;
        }
        if (!result) result=operation_verify(d,w,&state,m,checksum,before);
        if (operation_metrics && !result) {
            json *j=object();
            field(j,"operation_calls",number(1));
            field(j,"verification_scope",string("supplied ordered SELECT and all six dataset tables; not a catalog-schema equivalence claim"));
            if (state.target) {
                struct stat st;
                if (stat(state.target,&st)) result=fail(d,SH_IO,"operation output size",strerror(errno));
                else {
                    field(j,"output_file_bytes",number((uint64_t)st.st_size));
                    field(j,"output_allocated_bytes",number((uint64_t)st.st_blocks*512));
                }
            }
            field(j,"sync_calls",NULL);
            field(j,"native_transfer_bytes",NULL);
            field(j,"write_amplification",NULL);
            field(j,"unavailable",string("administration APIs expose progress/integrity pages, not operation-scoped sync/transfer counters or peak space"));
            if (d->goose && w->operation != OPEN && w->operation != INTEGRITY) {
                field(j,"copied_pages",number(state.progress.copied_pages));
                field(j,"total_pages",number(state.progress.total_pages));
            }
            if (d->goose && w->operation == INTEGRITY) {
                field(j,"integrity_pages_read",number(state.integrity.pages_read));
                field(j,"integrity_rows_checked",number(state.integrity.rows_checked));
                field(j,"integrity_index_entries",number(state.integrity.index_entries));
            }
            *operation_metrics=j;
        }
        int rc=operation_cleanup(d,&state);
        if (!result) result=rc;
    } else if (timed) {
        result=clock_ns(d,&begin);
        if (!result && reuse && w->operation == BIND) {
            result=execute_statement(d,reuse,BIND,m,NULL,begin);
            if (!result) result=reset_reuse(d,reuse,m);
        } else if (!result) result=execute_program(d,&w->measured,w->operation,m,NULL,begin);
        int rc=clock_ns(d,&end);
        if (!result) result=rc;
        if (!rc) *elapsed=end-begin;
    } else if (w->operation == WORKLIMIT) result=execute_program(d,&w->measured,WORKLIMIT,m,NULL,0);
    else result=checksum_program(d,&w->measured,w->operation,m,checksum);
cleanup:
    teardown=auxiliary(d,&w->teardown);
    if (!result) result=teardown;
    uint32_t state=0;
    int rc=transaction(d,&state);
    if (!result) result=rc;
    if (!rc && state != GS_STATE_AUTOCOMMIT) {
        sql_text text={(char *)"ROLLBACK",8}; program rollback={&text,1,1};
        int cleanup=auxiliary(d,&rollback);
        if (!result) result=cleanup ? cleanup : fail(d,SH_DATA,"transaction fixture","case left an open transaction after teardown; rollback performed");
    }
    return result;
}
static json *verification_json(const sample *verified, const sample *measured, const char *checksum, int limited)
{
    json *j=object();
    field(j,"rows",number(verified->rows));
    field(j,"affected_rows",number(verified->affected_rows));
    field(j,"timed_rows",number(measured->rows));
    field(j,"checksum",limited ? NULL : string(checksum));
    return j;
}
static json *error_json(const driver *d)
{
    json *j=object();
    field(j,"category",number((uint64_t)d->error_status));
    field(j,"operation",string(d->error_operation ? d->error_operation : "driver"));
    field(j,"message",string(d->error_message));
    if (d->goose) {
        field(j,"subcode",number(d->details.subcode)); field(j,"phase",number(d->details.phase));
        field(j,"effect",signed_number(d->details.effect));
        field(j,"native_status",signed_number(d->details.native_status));
        field(j,"platform_code",number(d->details.platform_code));
        field(j,"required_bytes",number(d->details.required_bytes));
        field(j,"available_bytes",number(d->details.available_bytes));
        field(j,"cleanup_status",signed_number(d->details.cleanup_status));
        field(j,"rollback_status",signed_number(d->details.rollback_status));
    }
    return j;
}
static int run_case(driver *d, const workload *w, FILE *output, int startup)
{
    json *record=object(), *times=array(), *metrics=array(), *verifications=array(), *types=array();
    field(record,"format",string("goossql-native-benchmark-v1"));
    field(record,"name",string(w->name)); field(record,"backend",string(d->goose ? "goose" : "sqlite"));
    field(record,"mode",string(d->memory ? "memory" : "native"));
    field(record,"dataset_rows",number(d->dataset_rows)); field(record,"dataset_encoded_bytes",number(d->dataset_bytes));
    field(record,"repetitions_requested",number((uint64_t)d->repetitions));
    field(record,"cache_state",string(w->connection_fresh ?
        "connection reopened before query; catalog/configuration reads may warm engine pages; OS cache uncontrolled, not evicted" :
        "engine warm after untimed canonical validation; OS cache uncontrolled, not evicted"));
    field(record,"runtimeoptions",settings_json(d));
    if (d->build) {
        const char *encoded=json_object_to_json_string_ext(d->build,JSON_C_TO_STRING_PLAIN);
        field(record,"build_metadata_json",string(encoded));
    } else field(record,"build_metadata_json",NULL);
    int result=startup ? startup : d->error_status;
    if (!result) result=case_admission(d,w);
    if (w->operation == RECOVER_PREPARED || w->operation == RECOVER_COMMITTED) {
        json *fixture=object();
        field(fixture,"before_image_pages",number(1));
        field(fixture,"construction_scope",string("untimed private copy of the full dataset; authenticated original state-page image"));
        field(fixture,"main_change",string(w->operation == RECOVER_PREPARED ? "torn state page requiring undo" : "state sequence only; logical dataset unchanged"));
        field(fixture,"timing_scope",string("close original connection and open/recover fixture; source reopen and checksum validation untimed"));
        field(record,"recovery_fixture",fixture);
    }
    sample baseline={0}; char baseline_checksum[65]={0};
    statement reuse={0};
    if (!result) {
        d->result_schema=types;
        uint64_t untimed=0;
        result=run_pass(d,w,0,NULL,&baseline,&untimed,baseline_checksum,NULL);
        d->result_schema=NULL;
    }
    if (!result && w->operation == BIND) {
        sample preparation={0};
        result=prepare(d,&w->measured.items[0],BIND,&reuse,&preparation);
        if (!result) result=reset_reuse(d,&reuse,&preparation);
        field(record,"untimed_reuse_prepare_calls",number(preparation.prepare_calls));
    }
    gs_statement_counters_info *snapshots=NULL;
    if (!result && d->goose) {
        snapshots=calloc(w->measured.count,sizeof *snapshots);
        if (!snapshots) allocation_error();
    }
    for (int repetition=0; !result && repetition<d->repetitions; repetition++) {
        sample measured={0}; measured.statements=snapshots;
        uint64_t elapsed=0; char operation_checksum[65]={0}; json *op_metrics=NULL;
        result=run_pass(d,w,1,&reuse,&measured,&elapsed,operation_checksum,&op_metrics);
        if (elapsed) item(times,number(elapsed));
        if (!result) {
            int is_operation=w->operation >= OPEN && w->operation <= RECOVER_COMMITTED;
            json *observation=is_operation ? object() : sample_json(d,&measured);
            field(observation,"observation_phase",string("after measured pass teardown, before independent verification replay; process peaks cover full lifetime"));
            if (op_metrics) field(observation,"operation",op_metrics);
            int rc=memory_observation(d,observation);
            if (!rc) rc=disk_observation(d,observation);
            item(metrics,observation);
            if (rc) result=rc;
        } else if (op_metrics) json_object_put(op_metrics);
        if (!result && w->operation >= OPEN && w->operation <= RECOVER_COMMITTED &&
            (strcmp(operation_checksum,baseline_checksum) || measured.rows != baseline.rows))
            result=fail(d,SH_DATA,"operation verification","timed operation's untimed destination verification differs from pre-timing validation");
        if (!result) {
            sample verified={0}; char checksum[65]={0}; uint64_t ignored=0;
            result=run_pass(d,w,0,NULL,&verified,&ignored,checksum,NULL);
            if (!result && w->operation != WORKLIMIT &&
                (verified.rows != baseline.rows || verified.affected_rows != baseline.affected_rows || strcmp(checksum,baseline_checksum)))
                result=fail(d,SH_DATA,"verification","untimed repeated result differs from pre-timing canonical validation");
            if (!result && !(w->operation >= OPEN && w->operation <= RECOVER_COMMITTED) && w->operation != WORKLIMIT &&
                (measured.rows != verified.rows || measured.affected_rows != verified.affected_rows))
                result=fail(d,SH_DATA,"verification","timed drain rows/affected count differs from independently replayed result");
            if (!result) item(verifications,verification_json(&verified,&measured,checksum,w->operation == WORKLIMIT));
        }
    }
    sample cleanup={0};
    int rc=finish_statement(d,&reuse,&cleanup,0,0);
    if (!result) result=rc;
    free(snapshots);
    field(record,"rawsamples_ns",times); field(record,"metrics",metrics);
    field(record,"verification_samples",verifications);
    field(record,"result_types",types);
    field(record,"retained_statement_at_record",number(d->retained_statement.object_id));
    field(record,"retained_job_at_record",number(d->retained_job.object_id));
    field(record,"retained_connection_at_record",number(d->retained_connection.object_id));
    field(record,"retained_operation_directory",d->retained_directory ? string(d->retained_directory) : NULL);
    field(record,"rows",number(baseline.rows));
    field(record,"affected_rows",number(baseline.affected_rows));
    field(record,"checksum",w->operation == WORKLIMIT || result ? NULL : string(baseline_checksum));
    if (w->operation == WORKLIMIT) {
        field(record,"work_limit",number(WORK_LIMIT));
        field(record,"work_limit_units",string(d->goose ? "engine work units; GS_LIMIT required" : "SQLite VM instructions through progress-handler interval 100; SQLITE_INTERRUPT required; not equivalent units"));
    }
    field(record,"status",string(result ? "error" : w->operation == WORKLIMIT ? "expected_limit" : "ok"));
    if (result) field(record,"error",error_json(d));
    if (result && d->goose && d->shell.connection.object_id) {
        gs_memory_statistics m=SH_HEADER(gs_memory_statistics);
        int32_t observed=gs_memory_stats(d->shell.connection,&m);
        json *failure_memory=object();
        field(failure_memory,"category",signed_number(observed));
        field(failure_memory,"scope",string("after failure cleanup and before connection close; retained capacity is not an instantaneous live-byte sample at the failing instruction"));
        if (observed == GS_OK) field(failure_memory,"engine_memory",goose_memory_json(&m));
        field(record,"failure_memory",failure_memory);
    }
    const char *encoded=json_object_to_json_string_ext(record,JSON_C_TO_STRING_PLAIN|JSON_C_TO_STRING_NOSLASHESCAPE);
    if (fputs(encoded,output) == EOF || fputc('\n',output) == EOF || fflush(output)) {
        if (!result) result=fail(d,SH_IO,"JSONL output",strerror(errno));
    }
    json_object_put(record);
    return result;
}

static void usage(FILE *f)
{
    fputs("native --backend goose|sqlite --dataset DIR --mode memory|native --database PATH --workloads FILE --output FILE --repetitions N [--build-metadata FILE]\n",f);
}
int main(int argc, char **argv)
{
    driver d={0}; int have_backend=0, have_mode=0;
    for (int i=1; i<argc; i++) {
        if (!strcmp(argv[i],"--help")) { usage(stdout); return 0; }
        if (i+1 == argc) { usage(stderr); return SH_USAGE; }
        const char *option=argv[i], *value=argv[++i];
        if (!strcmp(option,"--backend")) {
            if (strcmp(value,"goose") && strcmp(value,"sqlite")) { usage(stderr); return SH_USAGE; }
            d.goose=!strcmp(value,"goose"); have_backend=1;
        } else if (!strcmp(option,"--mode")) {
            if (strcmp(value,"memory") && strcmp(value,"native")) { usage(stderr); return SH_USAGE; }
            d.memory=!strcmp(value,"memory"); have_mode=1;
        } else if (!strcmp(option,"--dataset")) d.dataset=value;
        else if (!strcmp(option,"--database")) d.database=value;
        else if (!strcmp(option,"--workloads")) d.workloads=value;
        else if (!strcmp(option,"--output")) d.output=value;
        else if (!strcmp(option,"--build-metadata")) d.build_metadata=value;
        else if (!strcmp(option,"--repetitions")) {
            char *end=NULL; errno=0; long n=strtol(value,&end,10);
            if (errno || !*value || *end || n < 1 || n > 100000) { usage(stderr); return SH_USAGE; }
            d.repetitions=(int)n;
        } else { usage(stderr); return SH_USAGE; }
    }
    if (!have_backend || !have_mode || !d.dataset || !d.database || !d.workloads || !d.output || !d.repetitions) {
        usage(stderr); return SH_USAGE;
    }
    FILE *output=fopen(d.output,"wbx");
    if (!output) { perror("native benchmark output"); return SH_IO; }
    workload *cases=NULL; size_t count=0;
    int result=read_workloads(&d,&cases,&count);
    if (!result && d.build_metadata) {
        d.build=json_object_from_file(d.build_metadata);
        if (!json_object_is_type(d.build,json_type_object)) result=fail(&d,SH_DATA,"build metadata","metadata must be a JSON object");
    }
    if (!result) result=initialize(&d);
    if (!result && d.goose) result=load_goose(&d);
    if (!result && !d.goose) {
        json *order=member(d.manifest,"load_order"), *tables=member(d.manifest,"tables");
        for (size_t i=0; !result && i<json_object_array_length(order); i++) {
            const char *name=json_object_get_string(json_object_array_get_idx(order,i));
            result=verify_loaded_table(&d,name,member(tables,name));
        }
    }
    if (!result) result=register_callback(&d);
    d.copy=malloc(COPY_BYTES);
    if (!d.copy && !result) result=fail(&d,SH_RESOURCE,"copy buffer","cannot preadmit 32 MiB row-copy buffer");
    int startup=result, any=result;
    int startup_status=d.error_status;
    const char *startup_operation=d.error_operation;
    char startup_message[sizeof d.error_message]; memcpy(startup_message,d.error_message,sizeof startup_message);
    gs_error_details startup_details=d.details;
    for (size_t i=0; i<count; i++) {
        d.error_status=startup_status; d.error_operation=startup_operation;
        memcpy(d.error_message,startup_message,sizeof d.error_message); d.details=startup_details;
        d.callback_errors=0;
        if (!startup && (d.retained_statement.object_id || d.retained_job.object_id || d.retained_connection.object_id))
            fail(&d,GS_BUSY,"resource cleanup prerequisite","an earlier case retained a native handle; subsequent cases cannot execute safely");
        int rc=run_case(&d,&cases[i],output,startup);
        if (rc && !any) any=rc;
    }
    if (!count) {
        workload input_error={.name=(char *)"__driver__"};
        run_case(&d,&input_error,output,result);
    }
    if (d.retained_statement.object_id) {
        int32_t rc=gs_finalize(&d.retained_statement);
        if (rc != GS_OK) goose_error(&d,d.retained_statement,rc,"retained statement cleanup");
    }
    if (d.retained_job.object_id) {
        int32_t rc=gs_retry_job_cleanup(&d.retained_job);
        if (rc != GS_OK) goose_error(&d,(gs_statement){0},rc,"retained administration cleanup");
    }
    if (d.retained_connection.object_id) {
        int32_t rc=gs_close(&d.retained_connection);
        if (rc != GS_OK) goose_error(&d,(gs_statement){0},rc,"retained connection cleanup");
    }
    int cleanup=close_connection(&d);
    if (cleanup && !any) any=cleanup;
    if (d.initialized) {
        int32_t rc=gs_shutdown();
        if (rc != GS_OK) {
            int error=goose_error(&d,(gs_statement){0},rc,"runtime shutdown");
            if (!any) any=error;
        }
    }
    if (fclose(output) && !any) any=SH_IO;
    for (size_t i=0; i<count; i++) {
        free(cases[i].name); program_free(&cases[i].setup); program_free(&cases[i].measured); program_free(&cases[i].teardown);
    }
    free(cases); free(d.copy); free(d.retained_directory);
    json_object_put(d.manifest); json_object_put(d.build);
    return any ? 1 : 0;
}
