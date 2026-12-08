#define _POSIX_C_SOURCE 200809L
#include "shell.h"

#include <errno.h>
#include <inttypes.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

enum PlanStep { STAGED_SQL, COPY_SOURCE, COPY_TARGET, CHECK_RESULT };
typedef struct {
    sh_shell *source, *stage;
    enum PlanStep step;
    gs_statement input;
    uint32_t batch;
    int validating, checked;
} migration_plan;

static int autocommit(sh_shell *shell)
{
    uint32_t state;
    int32_t status = gs_transaction_state(shell->connection,&state);
    if (status != GS_OK) return sh_error(shell,(gs_statement){0},status,"migration transaction state");
    if (state == GS_STATE_AUTOCOMMIT) return 0;
    fputs("shell: migration requires autocommit between plan steps\n",stderr);
    return SH_USAGE;
}

static void rollback(sh_shell *stage)
{
    uint32_t state;
    int32_t status = gs_transaction_state(stage->connection,&state);
    if (status != GS_OK) sh_error(stage,(gs_statement){0},status,"migration rollback state");
    else if (state == GS_STATE_TRANSACTION || state == GS_STATE_ROLLBACK_ONLY) sh_exec(stage,"ROLLBACK",8);
}

static int shape(sh_shell *shell, gs_statement statement, uint64_t *columns, uint64_t *parameters)
{
    int32_t status = gs_column_count(statement,columns);
    if (status == GS_OK) status = gs_parameter_count(statement,parameters);
    return status == GS_OK ? 0 : sh_error(shell,statement,status,"migration statement shape");
}

/* gs_bind copies the column while the source row is still retained. Only one
 * row's bindings are live in the target. Transaction memory still obeys the
 * engine's normal dirty ceiling, independently of this batch row ceiling. */
static int copy_rows(migration_plan *plan, const char *sql, size_t bytes)
{
    sh_shell *stage = plan->stage;
    gs_statement output = {0};
    int32_t status = gs_prepare(stage->connection,(const uint8_t *)sql,bytes,&output);
    int result = status == GS_OK ? 0 : sh_error(stage,output,status,"prepare migration write");
    uint64_t columns = 0, source_parameters = 0, target_columns = 0, target_parameters = 0;
    if (!result) result = shape(plan->source,plan->input,&columns,&source_parameters);
    if (!result) result = shape(stage,output,&target_columns,&target_parameters);
    if (!result && (!columns || source_parameters || target_columns || target_parameters != columns)) {
        fputs("shell: .copy needs an unbound query and a result-free write with one parameter per source column\n",stderr);
        result = SH_USAGE;
    }
    uint32_t in_batch = 0;
    uint64_t copied = 0;
    while (!result) {
        status = gs_step(plan->input);
        if (status == GS_DONE) break;
        if (status != GS_ROW) { result = sh_error(plan->source,plan->input,status,"read migration row"); break; }
        if (!in_batch && (result = sh_exec(stage,"BEGIN",5))) break;
        for (uint32_t i = 0; i < columns; i++) {
            gs_value value;
            status = gs_column(plan->input,i,&value);
            if (status != GS_OK) { result = sh_error(plan->source,plan->input,status,"read migration column"); break; }
            status = gs_bind(output,i + 1,&value);
            if (status != GS_OK) { result = sh_error(stage,output,status,"bind migration column"); break; }
        }
        if (result) break;
        uint64_t affected = 0;
        status = gs_execute(output,&affected);
        if (status != GS_OK) { result = sh_error(stage,output,status,"write migration row"); break; }
        if (affected != 1) {
            fputs("shell: migration write did not affect exactly one target row\n",stderr);
            result = SH_DATA; break;
        }
        status = gs_reset(output);
        if (status != GS_OK) { result = sh_error(stage,output,status,"reset migration write"); break; }
        in_batch++; copied++;
        if (in_batch == plan->batch) {
            result = sh_exec(stage,"COMMIT",6);
            in_batch = 0;
        }
    }
    result = sh_finish(stage,&output,result);
    result = sh_finish(plan->source,&plan->input,result);
    if (!result && in_batch) result = sh_exec(stage,"COMMIT",6);
    if (!result) fprintf(stderr,"shell: copied migration rows=%" PRIu64 "\n",copied);
    return result;
}

static int check_result(sh_shell *stage, const char *sql, size_t bytes)
{
    /* Enforce a query at the SQL grammar boundary, not by guessing from
     * its first keyword. A write with RETURNING must not satisfy a check. */
    static const char prefix[] = "SELECT * FROM (", suffix[] = "\n) AS migration_check";
    if (bytes && sql[bytes - 1] == ';') bytes--;
    const size_t wrapped_bytes = sizeof prefix - 1 + bytes + sizeof suffix - 1;
    if (wrapped_bytes > SH_SQL_MAX) return SH_RESOURCE;
    char *wrapped = malloc(wrapped_bytes);
    if (!wrapped) return SH_RESOURCE;
    memcpy(wrapped,prefix,sizeof prefix - 1);
    memcpy(wrapped + sizeof prefix - 1,sql,bytes);
    memcpy(wrapped + sizeof prefix - 1 + bytes,suffix,sizeof suffix - 1);
    gs_statement statement = {0};
    int32_t status = gs_prepare(stage->connection,(const uint8_t *)wrapped,wrapped_bytes,&statement);
    free(wrapped);
    int result = status == GS_OK ? 0 : sh_error(stage,statement,status,"prepare migration check");
    uint64_t columns = 0, parameters = 0;
    if (!result) result = shape(stage,statement,&columns,&parameters);
    if (!result && (columns != 1 || parameters)) result = SH_DATA;
    if (!result) {
        status = gs_step(statement);
        if (status == GS_ROW) {
            gs_value truth;
            status = gs_column(statement,0,&truth);
            if (status != GS_OK) result = sh_error(stage,statement,status,"read migration check");
            else if (truth.descriptor.tag != GS_TYPE_BOOLEAN || truth.is_null || truth.integer != 1) result = SH_DATA;
            else {
                status = gs_step(statement);
                if (status == GS_ROW) result = SH_DATA;
                else if (status != GS_DONE) result = sh_error(stage,statement,status,"drain migration check");
            }
        } else if (status == GS_DONE) result = SH_DATA;
        else result = sh_error(stage,statement,status,"execute migration check");
    }
    if (result == SH_DATA) fputs("shell: migration check must return exactly one non-NULL TRUE\n",stderr);
    return sh_finish(stage,&statement,result);
}

static int plan_sql(void *context, const char *sql, size_t bytes)
{
    migration_plan *plan = context;
    switch (plan->step) {
    case COPY_SOURCE: {
        int32_t status = gs_prepare(plan->source->connection,(const uint8_t *)sql,bytes,&plan->input);
        if (status != GS_OK) return sh_error(plan->source,plan->input,status,"prepare migration read");
        plan->step = COPY_TARGET; return 0;
    }
    case COPY_TARGET:
        plan->step = STAGED_SQL; return copy_rows(plan,sql,bytes);
    case CHECK_RESULT: {
        int result = check_result(plan->stage,sql,bytes);
        plan->step = STAGED_SQL; plan->checked = !result;
        return result;
    }
    case STAGED_SQL:
        if (!plan->validating) {
            int result = sh_exec(plan->stage,sql,bytes);
            return result ? result : autocommit(plan->stage);
        }
        fputs("shell: only .check statements may follow the first migration check\n",stderr);
        return SH_USAGE;
    }
    return SH_INTERNAL;
}

static int plan_command(void *context, char *line)
{
    migration_plan *plan = context;
    char *end = line + strlen(line);
    while (end != line && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r')) *--end = 0;
    if (plan->step == STAGED_SQL) {
        if (!strcmp(line,".check")) { plan->step = CHECK_RESULT; plan->validating = 1; return 0; }
        if (!plan->validating && !strncmp(line,".copy",5) && (line[5] == ' ' || line[5] == '\t')) {
            const char *digits = line + 5 + strspn(line + 5," \t");
            uint32_t rows = 0;
            for (; *digits >= '0' && *digits <= '9' && rows <= 4096; digits++) rows = rows * 10 + (uint32_t)(*digits - '0');
            if (!*digits && rows > 0 && rows <= 4096) { plan->batch = rows; plan->step = COPY_SOURCE; return 0; }
        }
    }
    fputs("shell: expected .copy ROWS (1..4096), or .check after all writes\n",stderr);
    return SH_USAGE;
}

int sh_migration_plan(sh_shell *source, sh_shell *stage, FILE *input)
{
    int result = autocommit(source);
    if (result) return result;
    result = autocommit(stage);
    if (result) return result;
    migration_plan plan = {.source = source, .stage = stage};
    result = sh_split(input,&plan,plan_sql,plan_command,NULL);
    if (!result && (plan.step != STAGED_SQL || !plan.checked)) {
        fputs("shell: unfinished migration plan or missing final .check\n",stderr);
        result = SH_USAGE;
    }
    result = sh_finish(source,&plan.input,result);
    if (result) rollback(stage);
    return result;
}

static int close_database(sh_shell *shell, int result)
{
    if (shell->connection.object_id) {
        int32_t status = gs_close(&shell->connection);
        if (status != GS_OK) {
            int error = sh_error(shell,(gs_statement){0},status,"close migration database");
            if (!result) result = error;
        }
    }
    return result;
}

static int migration_destination(const char *source, FILE *plan, const char *destination)
{
    struct stat output;
    if (stat(destination,&output) != 0) {
        if (errno == ENOENT) return 0;
        perror("shell: inspect migration destination"); return SH_IO;
    }
    struct stat input, program;
    if (stat(source,&input) != 0 || fstat(fileno(plan),&program) != 0) {
        perror("shell: inspect migration inputs"); return SH_IO;
    }
    if ((input.st_dev == output.st_dev && input.st_ino == output.st_ino) ||
        (program.st_dev == output.st_dev && program.st_ino == output.st_ino)) {
        fputs("shell: migration destination aliases the source database or plan\n",stderr);
        return SH_USAGE;
    }
    return 0;
}

int sh_migrate(const char *source_path, const char *destination, const char *plan_path)
{
    const size_t length = strlen(destination);
    if (length == 0 || length > SH_SQL_MAX || destination[length - 1] == '/') return SH_USAGE;
    sh_shell source = {0}, stage = {0};
    gs_runtime_options runtime = SH_HEADER(gs_runtime_options);
    int32_t status = gs_runtime_options_default(&runtime);
    if (status == GS_OK) status = gs_init(&runtime);
    if (status != GS_OK) return sh_error(&source,(gs_statement){0},status,"initialize migration runtime");
    gs_capability_info caps = SH_HEADER(gs_capability_info);
    gs_open_options open = SH_HEADER(gs_open_options);
    gs_administration_options admin = SH_HEADER(gs_administration_options);
    status = gs_capabilities(&caps);
    int result = 0;
    if (status != GS_OK) result = sh_error(&source,(gs_statement){0},status,"migration capabilities");
    else if (!caps.qualified_durable) {
        fprintf(stderr,"shell: offline migration requires qualified durable storage (category=%" PRId32 ")\n",GS_UNSUPPORTED);
        result = sh_status(GS_UNSUPPORTED);
    }
    if (!result) {
        status = gs_open_options_default(&open);
        if (status == GS_OK) status = gs_administration_options_default(&admin);
        if (status != GS_OK) result = sh_error(&source,(gs_statement){0},status,"migration defaults");
    }
    FILE *plan = NULL;
    if (!result) {
        plan = fopen(plan_path,"rb");
        if (!plan) { perror("shell: migration plan open"); result = SH_IO; }
    }
    if (!result) {
        open.flags = GS_OPEN_READ_ONLY;
        status = gs_open((const uint8_t *)source_path,strlen(source_path),&open,&source.connection);
        if (status != GS_OK) result = sh_error(&source,(gs_statement){0},status,"open migration source");
    }
    if (!result) result = migration_destination(source_path,plan,destination);
    /* Create a private sibling, never the destination itself. Separate the
     * directory prefix even if the destination uses a staging-like name. */
    const char *last_slash = strrchr(destination,'/');
    const size_t parent = last_slash ? (size_t)(last_slash - destination + 1) : 0;
    const char *leaf = destination + parent;
    const char *suffix = strncmp(leaf,".goossql-migration-",19) == 0
        ? ".goossql-candidate-XXXXXX" : ".goossql-migration-XXXXXX";
    const size_t suffix_bytes = strlen(suffix), directory_bytes = parent + suffix_bytes;
    static const char name[] = "/image.gs";
    char *directory = NULL, *image = NULL;
    int staged = 0;
    if (!result) {
        directory = malloc(directory_bytes + 1);
        image = malloc(directory_bytes + sizeof name + sizeof ".gslock");
        if (!directory || !image) result = SH_RESOURCE;
    }
    if (!result) {
        memcpy(directory,destination,parent); memcpy(directory + parent,suffix,suffix_bytes + 1);
        if (!mkdtemp(directory)) { perror("shell: create private migration directory"); result = SH_IO; }
        else {
            staged = 1;
            memcpy(image,directory,directory_bytes);
            memcpy(image + directory_bytes,name,sizeof name);
            open.flags = 0;
            status = gs_create((const uint8_t *)image,strlen(image),&open,&stage.connection);
            if (status != GS_OK) result = sh_error(&stage,(gs_statement){0},status,"create staging database");
            if (!result) {
                status = gs_set_temporary_directory(source.connection,(const uint8_t *)directory,directory_bytes);
                if (status != GS_OK) result = sh_error(&source,(gs_statement){0},status,"authorize source migration spill");
            }
            if (!result) {
                status = gs_set_temporary_directory(stage.connection,(const uint8_t *)directory,directory_bytes);
                if (status != GS_OK) result = sh_error(&stage,(gs_statement){0},status,"authorize staged migration spill");
            }
        }
    }
    if (!result) result = sh_migration_plan(&source,&stage,plan);
    if (plan && fclose(plan) != 0) { perror("shell: migration plan close"); if (!result) result = SH_IO; }
    if (!result) {
        gs_backup_progress_info progress = SH_HEADER(gs_backup_progress_info);
        progress.manifest = (gs_backup_manifest)SH_HEADER(gs_backup_manifest);
        gs_backup_job cleanup = {0};
        /* The source lock outlives FULL checking and publication. The backup
         * publisher validates its own unpublished copy before the rename. */
        status = gs_backup(stage.connection,(const uint8_t *)destination,length,&admin,&progress,&cleanup);
        if (status != GS_OK) result = sh_error(&stage,(gs_statement){0},status,"publish migration");
        if (progress.state == GS_BACKUP_UNKNOWN)
            fputs("shell: migration publication is unknown; inspect the destination before retrying\n",stderr);
        if (cleanup.object_id) {
            status = gs_retry_job_cleanup(&cleanup);
            if (status != GS_OK) { int error = sh_error(&stage,(gs_statement){0},status,"migration publication cleanup"); if (!result) result = error; }
        }
        if (!result) fprintf(stdout,"migration pages=%" PRIu64 "\n",progress.total_pages);
    }
    result = close_database(&stage,result);
    result = close_database(&source,result);
    if (staged && !result) {
        if (unlink(image) != 0) { perror("shell: remove staged image"); result = SH_IO; }
        else {
            strcat(image,".gslock");
            if (unlink(image) != 0 || rmdir(directory) != 0) { perror("shell: remove staging namespace"); result = SH_IO; }
        }
    }
    if (staged && result) fprintf(stderr,"shell: migration staging directory retained: %s\n",directory);
    free(directory); free(image);
    status = gs_shutdown();
    if (status != GS_OK) { int error = sh_error(&source,(gs_statement){0},status,"shutdown migration runtime"); if (!result) result = error; }
    if (fflush(stdout) != 0 && !result) { perror("shell: migration output flush"); result = SH_IO; }
    return result;
}
