#define _POSIX_C_SOURCE 200809L
#include "goossql.h"
#include <assert.h>
#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define HEADER(T) { .struct_size = sizeof(T), .abi_revision = GS_ABI_REVISION }
#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)
#define OK(x) REQUIRE((x) == GS_OK)

static gs_open_options open_defaults;

static gs_backup_progress_info make_progress(void)
{
    gs_backup_progress_info p = HEADER(gs_backup_progress_info);
    p.manifest = (gs_backup_manifest)HEADER(gs_backup_manifest);
    return p;
}

static gs_statement prepare(gs_connection c, const char *sql, const gs_execution_options *opts)
{
    gs_statement s = {0};
    int32_t st = opts ? gs_prepare_with_options(c, (const uint8_t *)sql, strlen(sql), opts, &s)
                      : gs_prepare(c, (const uint8_t *)sql, strlen(sql), &s);
    if (st != GS_OK) {
        fprintf(stderr, "prepare failed (%d): %s\n", st, sql);
        exit(1);
    }
    return s;
}

static void exec_sql(gs_connection c, const char *sql)
{
    gs_statement s = prepare(c, sql, NULL);
    REQUIRE(gs_step(s) == GS_DONE);
    OK(gs_finalize(&s));
}

static int32_t exec_status(gs_connection c, const char *sql, gs_error_details *out_err)
{
    gs_statement s = prepare(c, sql, NULL);
    int32_t st = gs_step(s);
    if (out_err) {
        *out_err = (gs_error_details)HEADER(gs_error_details);
        OK(gs_error_info(s, out_err));
    }
    OK(gs_finalize(&s));
    return st;
}

static int64_t scalar_i64(gs_connection c, const char *sql)
{
    gs_statement s = prepare(c, sql, NULL);
    REQUIRE(gs_step(s) == GS_ROW);
    gs_value v = {0};
    OK(gs_column(s, 0, &v));
    REQUIRE(!v.is_null && v.descriptor.tag == GS_TYPE_BIGINT);
    REQUIRE(gs_step(s) == GS_DONE);
    OK(gs_finalize(&s));
    return v.integer;
}

static void check_full_integrity(gs_connection c)
{
    gs_administration_options a = HEADER(gs_administration_options);
    OK(gs_administration_options_default(&a));
    a.integrity = GS_INTEGRITY_FULL;
    gs_integrity_result res = HEADER(gs_integrity_result);
    gs_backup_job cleanup = {0};
    OK(gs_integrity_check(c, &a, &res, &cleanup));
    REQUIRE(res.category == GS_OK && res.finding_code == 0 && cleanup.object_id == 0);
}

static void init_runtime(void)
{
    gs_runtime_options rt = HEADER(gs_runtime_options);
    OK(gs_runtime_options_default(&rt));
    OK(gs_init(&rt));
    open_defaults = (gs_open_options)HEADER(gs_open_options);
    OK(gs_open_options_default(&open_defaults));
    gs_capability_info caps = HEADER(gs_capability_info);
    OK(gs_capabilities(&caps));
    REQUIRE(caps.qualified_durable == 1);
}

static gs_connection open_db(const char *path, int create, uint64_t flags)
{
    gs_open_options opts = open_defaults;
    opts.flags = flags;
    gs_connection c = {0};
    int32_t st = create ? gs_create((const uint8_t *)path, strlen(path), &opts, &c)
                        : gs_open((const uint8_t *)path, strlen(path), &opts, &c);
    if (st != GS_OK) {
        fprintf(stderr, "%s %s failed: %d\n", create ? "create" : "open", path, st);
        exit(1);
    }
    return c;
}

/* T24: two live handles (in-process alias and two-process) under lifetime-exclusive locks. */
static void test_t24_locks(const char *dir)
{
    char path[512];
    snprintf(path, sizeof path, "%s/t24.gs", dir);

    pid_t pid = fork();
    REQUIRE(pid >= 0);
    if (pid == 0) {
        init_runtime();
        gs_connection c = open_db(path, 1, 0);
        exec_sql(c, "CREATE TABLE t(id BIGINT PRIMARY KEY)");
        exec_sql(c, "INSERT INTO t VALUES(7)");
        OK(gs_close(&c));
        OK(gs_shutdown());
        _exit(0);
    }
    int status = 0;
    REQUIRE(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);

    /* Case 1: Parent holds RW; child RW and child RO both fail GS_BUSY; in-process alias fails GS_BUSY. */
    int ready[2], done[2];
    REQUIRE(pipe(ready) == 0 && pipe(done) == 0);
    pid = fork();
    REQUIRE(pid >= 0);
    if (pid == 0) {
        close(ready[0]); close(done[1]);
        init_runtime();
        gs_connection c = open_db(path, 0, 0);
        /* In-process alias check */
        gs_connection alias = {0};
        REQUIRE(gs_open((const uint8_t *)path, strlen(path), &open_defaults, &alias) == GS_BUSY && alias.object_id == 0);
        char b = 1;
        REQUIRE(write(ready[1], &b, 1) == 1);
        REQUIRE(read(done[0], &b, 1) == 1);
        OK(gs_close(&c));
        OK(gs_shutdown());
        _exit(0);
    }
    close(ready[1]); close(done[0]);
    char b = 0;
    REQUIRE(read(ready[0], &b, 1) == 1);

    pid_t child2 = fork();
    REQUIRE(child2 >= 0);
    if (child2 == 0) {
        init_runtime();
        gs_connection c = {0};
        REQUIRE(gs_open((const uint8_t *)path, strlen(path), &open_defaults, &c) == GS_BUSY && c.object_id == 0);
        gs_open_options ro = open_defaults; ro.flags = GS_OPEN_READ_ONLY;
        REQUIRE(gs_open((const uint8_t *)path, strlen(path), &ro, &c) == GS_BUSY && c.object_id == 0);
        OK(gs_shutdown());
        _exit(0);
    }
    REQUIRE(waitpid(child2, &status, 0) == child2 && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    REQUIRE(write(done[1], &b, 1) == 1);
    REQUIRE(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    close(ready[0]); close(done[1]);

    /* Case 2: Two concurrent RO processes succeed while a third RW process fails GS_BUSY. */
    REQUIRE(pipe(ready) == 0 && pipe(done) == 0);
    pid = fork();
    REQUIRE(pid >= 0);
    if (pid == 0) {
        close(ready[0]); close(done[1]);
        init_runtime();
        gs_connection c = open_db(path, 0, GS_OPEN_READ_ONLY);
        REQUIRE(scalar_i64(c, "SELECT id FROM t") == 7);
        char s = 1;
        REQUIRE(write(ready[1], &s, 1) == 1);
        REQUIRE(read(done[0], &s, 1) == 1);
        OK(gs_close(&c));
        OK(gs_shutdown());
        _exit(0);
    }
    close(ready[1]); close(done[0]);
    REQUIRE(read(ready[0], &b, 1) == 1);

    child2 = fork();
    REQUIRE(child2 >= 0);
    if (child2 == 0) {
        init_runtime();
        gs_connection ro = open_db(path, 0, GS_OPEN_READ_ONLY);
        REQUIRE(scalar_i64(ro, "SELECT id FROM t") == 7);
        OK(gs_close(&ro));
        gs_connection rw = {0};
        REQUIRE(gs_open((const uint8_t *)path, strlen(path), &open_defaults, &rw) == GS_BUSY && rw.object_id == 0);
        OK(gs_shutdown());
        _exit(0);
    }
    REQUIRE(waitpid(child2, &status, 0) == child2 && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    REQUIRE(write(done[1], &b, 1) == 1);
    REQUIRE(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    close(ready[0]); close(done[1]);
    puts("T24 native two-process and alias locks passed");
}

/* F11: Two processes simultaneously back up A->B and B->A: no deadlock, no live overwrite. */
static void test_f11_two_process_backup(const char *dir)
{
    char path_a[512], path_b[512];
    snprintf(path_a, sizeof path_a, "%s/f11_a.gs", dir);
    snprintf(path_b, sizeof path_b, "%s/f11_b.gs", dir);

    pid_t seed = fork();
    REQUIRE(seed >= 0);
    if (seed == 0) {
        init_runtime();
        gs_connection a = open_db(path_a, 1, 0);
        exec_sql(a, "CREATE TABLE tag(v BIGINT PRIMARY KEY)");
        exec_sql(a, "INSERT INTO tag VALUES(101)");
        OK(gs_close(&a));
        gs_connection b = open_db(path_b, 1, 0);
        exec_sql(b, "CREATE TABLE tag(v BIGINT PRIMARY KEY)");
        exec_sql(b, "INSERT INTO tag VALUES(202)");
        OK(gs_close(&b));
        OK(gs_shutdown());
        _exit(0);
    }
    int status = 0;
    REQUIRE(waitpid(seed, &status, 0) == seed && WIFEXITED(status) && WEXITSTATUS(status) == 0);

    int p1_ready[2], p2_ready[2], go[2], p1_done[2], p2_done[2], release_go[2];
    REQUIRE(pipe(p1_ready) == 0 && pipe(p2_ready) == 0 && pipe(go) == 0 &&
            pipe(p1_done) == 0 && pipe(p2_done) == 0 && pipe(release_go) == 0);
    pid_t child1 = fork();
    REQUIRE(child1 >= 0);
    if (child1 == 0) {
        close(p1_ready[0]); close(p2_ready[0]); close(p2_ready[1]); close(go[1]);
        close(p1_done[0]); close(p2_done[0]); close(p2_done[1]); close(release_go[1]);
        init_runtime();
        gs_connection a = open_db(path_a, 0, GS_OPEN_READ_ONLY);
        char sig = 1;
        REQUIRE(write(p1_ready[1], &sig, 1) == 1);
        REQUIRE(read(go[0], &sig, 1) == 1);
        gs_administration_options opts = HEADER(gs_administration_options);
        OK(gs_administration_options_default(&opts));
        gs_backup_progress_info prog = make_progress();
        gs_backup_job cleanup = {0};
        int32_t st = gs_backup(a, (const uint8_t *)path_b, strlen(path_b), &opts, &prog, &cleanup);
        REQUIRE(st == GS_BUSY && cleanup.object_id == 0);
        REQUIRE(write(p1_done[1], &sig, 1) == 1);
        REQUIRE(read(release_go[0], &sig, 1) == 1);
        OK(gs_close(&a));
        OK(gs_shutdown());
        _exit(0);
    }
    pid_t child2 = fork();
    REQUIRE(child2 >= 0);
    if (child2 == 0) {
        close(p2_ready[0]); close(p1_ready[0]); close(p1_ready[1]); close(go[1]);
        close(p2_done[0]); close(p1_done[0]); close(p1_done[1]); close(release_go[1]);
        init_runtime();
        gs_connection b = open_db(path_b, 0, GS_OPEN_READ_ONLY);
        char sig = 1;
        REQUIRE(write(p2_ready[1], &sig, 1) == 1);
        REQUIRE(read(go[0], &sig, 1) == 1);
        gs_administration_options opts = HEADER(gs_administration_options);
        OK(gs_administration_options_default(&opts));
        gs_backup_progress_info prog = make_progress();
        gs_backup_job cleanup = {0};
        int32_t st = gs_backup(b, (const uint8_t *)path_a, strlen(path_a), &opts, &prog, &cleanup);
        REQUIRE(st == GS_BUSY && cleanup.object_id == 0);
        REQUIRE(write(p2_done[1], &sig, 1) == 1);
        REQUIRE(read(release_go[0], &sig, 1) == 1);
        OK(gs_close(&b));
        OK(gs_shutdown());
        _exit(0);
    }
    close(p1_ready[1]); close(p2_ready[1]); close(go[0]);
    close(p1_done[1]); close(p2_done[1]); close(release_go[0]);
    char sig = 0;
    REQUIRE(read(p1_ready[0], &sig, 1) == 1);
    REQUIRE(read(p2_ready[0], &sig, 1) == 1);
    REQUIRE(write(go[1], "GG", 2) == 2);
    REQUIRE(read(p1_done[0], &sig, 1) == 1);
    REQUIRE(read(p2_done[0], &sig, 1) == 1);
    REQUIRE(write(release_go[1], "RR", 2) == 2);
    REQUIRE(waitpid(child1, &status, 0) == child1 && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    REQUIRE(waitpid(child2, &status, 0) == child2 && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    close(p1_ready[0]); close(p2_ready[0]); close(go[1]);
    close(p1_done[0]); close(p2_done[0]); close(release_go[1]);

    pid_t check = fork();
    REQUIRE(check >= 0);
    if (check == 0) {
        init_runtime();
        gs_connection a = open_db(path_a, 0, GS_OPEN_READ_ONLY);
        REQUIRE(scalar_i64(a, "SELECT v FROM tag") == 101);
        check_full_integrity(a);
        OK(gs_close(&a));
        gs_connection b = open_db(path_b, 0, GS_OPEN_READ_ONLY);
        REQUIRE(scalar_i64(b, "SELECT v FROM tag") == 202);
        check_full_integrity(b);
        OK(gs_close(&b));
        OK(gs_shutdown());
        _exit(0);
    }
    REQUIRE(waitpid(check, &status, 0) == check && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    puts("F11 two-process opposite-direction backup contention passed");
}

struct cancel_arg { gs_cancel_token *token; uint64_t generation; };
static void *do_cancel(void *p)
{
    struct cancel_arg *a = p;
    gs_cancel_request(a->token, a->generation);
    return NULL;
}

/* Native T32-T34, T38, T50, T52, I14, I16 + tmpfs unqualified refusal */
static void test_native_lifecycle(const char *dir)
{
    char path[512], backup_path[512];
    snprintf(path, sizeof path, "%s/lifecycle.gs", dir);
    snprintf(backup_path, sizeof backup_path, "%s/backup_existing.gs", dir);

    pid_t p = fork();
    REQUIRE(p >= 0);
    if (p == 0) {
        init_runtime();
        /* Unqualified tmpfs refusal */
        if (access("/dev/shm", W_OK) == 0) {
            char shm_path[128];
            snprintf(shm_path, sizeof shm_path, "/dev/shm/goossql-t-%ld.gs", (long)getpid());
            unlink(shm_path);
            gs_connection denied = {0};
            REQUIRE(gs_create((const uint8_t *)shm_path, strlen(shm_path), &open_defaults, &denied) == GS_UNSUPPORTED);
            if (denied.object_id) OK(gs_close(&denied));
            struct stat st;
            REQUIRE(stat(shm_path, &st) != 0 && errno == ENOENT);
        }

        /* T32-T34: partial UNIQUE expression index + INCLUDE split + exact cell limit + native reopen */
        gs_connection c = open_db(path, 1, 0);
        exec_sql(c, "CREATE TABLE items(id BIGINT PRIMARY KEY, code TEXT NOT NULL, active BOOLEAN, payload TEXT NOT NULL,"
                    " norm TEXT GENERATED ALWAYS AS(LOWER(code)) STORED)");
        exec_sql(c, "CREATE UNIQUE INDEX active_norm ON items(norm) WHERE active = TRUE");
        exec_sql(c, "CREATE INDEX items_cover ON items(id) INCLUDE(payload)");
        exec_sql(c, "INSERT INTO items(id,code,active,payload) VALUES"
                    "(1,'Alpha',FALSE,'p1'),(2,'ALPHA',NULL,'p2'),(3,'Alpha',TRUE,'p3')");
        /* Transition excluded duplicate to active -> UNIQUE conflict rolls back */
        gs_error_details err = HEADER(gs_error_details);
        REQUIRE(exec_status(c, "UPDATE items SET active=TRUE WHERE id=1", &err) == GS_CONSTRAINT && err.subcode == GS_SUBCODE_CONSTRAINT_UNIQUE);
        /* Update INCLUDE payloads large enough to force index leaf splits */
        char big[701];
        memset(big, 'x', 700); big[700] = 0;
        gs_statement ins = prepare(c, "INSERT INTO items(id,code,active,payload) VALUES(?, ?, FALSE, ?)", NULL);
        for (int64_t i = 10; i < 30; ++i) {
            char code[32]; snprintf(code, sizeof code, "code-%" PRId64, i);
            gs_value v_id = { .descriptor = { .tag = GS_TYPE_BIGINT }, .integer = i };
            gs_value v_c = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY }, .bytes = { (const uint8_t *)code, strlen(code) } };
            gs_value v_p = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY }, .bytes = { (const uint8_t *)big, 700 } };
            OK(gs_bind(ins, 1, &v_id)); OK(gs_bind(ins, 2, &v_c)); OK(gs_bind(ins, 3, &v_p));
            REQUIRE(gs_step(ins) == GS_DONE); OK(gs_reset(ins));
        }
        OK(gs_finalize(&ins));
        /* Payload-only update on an INCLUDE column */
        exec_sql(c, "UPDATE items SET payload='updated-cover-payload' WHERE id=15");
        /* Oversized INCLUDE cell > 2000 bytes -> GS_LIMIT/GS_SUBCODE_LIMIT_INDEX_CELL and rollback */
        char huge[2100]; memset(huge, 'z', 2099); huge[2099] = 0;
        gs_statement ov = prepare(c, "UPDATE items SET payload=? WHERE id=15", NULL);
        gs_value v_h = { .descriptor = { .tag = GS_TYPE_TEXT, .collation = GS_COLLATION_BINARY }, .bytes = { (const uint8_t *)huge, 2099 } };
        OK(gs_bind(ov, 1, &v_h));
        REQUIRE(gs_step(ov) == GS_LIMIT);
        OK(gs_error_info(ov, &err));
        REQUIRE(err.subcode == GS_SUBCODE_LIMIT_INDEX_CELL);
        OK(gs_finalize(&ov));

        /* T38: Autocommit RETURNING reset after first row */
        gs_statement ret = prepare(c, "UPDATE items SET payload='t38-updated' WHERE id IN (10,11,12) RETURNING id, payload", NULL);
        REQUIRE(gs_step(ret) == GS_ROW);
        OK(gs_reset(ret));
        OK(gs_finalize(&ret));

        /* T52 / I14: Autocommit RETURNING cancelled from foreign pthread during spool read */
        gs_cancel_token *tok = NULL;
        OK(gs_cancel_token_create(&tok));
        uint64_t gen = gs_cancel_generation(tok);
        REQUIRE(gen != 0);
        gs_execution_options eopts = open_defaults.execution;
        eopts.cancel_token = tok; eopts.poll_interval = 1;
        gs_statement ret2 = prepare(c, "UPDATE items SET payload='t52-updated' WHERE id IN (20,21,22) RETURNING id", &eopts);
        REQUIRE(gs_step(ret2) == GS_ROW);
        pthread_t thr;
        struct cancel_arg arg = { tok, gen };
        REQUIRE(pthread_create(&thr, NULL, do_cancel, &arg) == 0);
        REQUIRE(pthread_join(thr, NULL) == 0);
        REQUIRE(gs_step(ret2) == GS_CANCELLED);
        OK(gs_error_info(ret2, &err));
        REQUIRE(err.category == GS_CANCELLED && err.effect == GS_EFFECT_COMMITTED);
        OK(gs_finalize(&ret2));
        OK(gs_cancel_token_destroy(&tok));

        /* T50 / I16: Incremental backup pause -> writes/DDL/BEGIN return BUSY_BACKUP_ACTIVE, reads ok, cancel preserves old dest */
        gs_connection dest = open_db(backup_path, 1, 0);
        exec_sql(dest, "CREATE TABLE keep(v BIGINT PRIMARY KEY)");
        exec_sql(dest, "INSERT INTO keep VALUES(999)");
        OK(gs_close(&dest));

        gs_administration_options aopts = HEADER(gs_administration_options);
        OK(gs_administration_options_default(&aopts)); aopts.pages_per_step = 1;
        gs_backup_job job = {0};
        OK(gs_backup_begin(c, (const uint8_t *)backup_path, strlen(backup_path), &aopts, &job));
        OK(gs_backup_step(job, 1));
        gs_backup_progress_info prog = make_progress();
        OK(gs_backup_progress(job, &prog));
        REQUIRE(prog.state == GS_BACKUP_COPYING && prog.copied_pages == 1 && prog.total_pages > 1);
        /* Writes, DDL, BEGIN blocked with BUSY_BACKUP_ACTIVE */
        REQUIRE(exec_status(c, "UPDATE items SET payload='no' WHERE id=1", &err) == GS_BUSY && err.subcode == GS_SUBCODE_BUSY_BACKUP_ACTIVE);
        REQUIRE(exec_status(c, "CREATE TABLE blocked(x BIGINT PRIMARY KEY)", &err) == GS_BUSY && err.subcode == GS_SUBCODE_BUSY_BACKUP_ACTIVE);
        REQUIRE(exec_status(c, "BEGIN", &err) == GS_BUSY && err.subcode == GS_SUBCODE_BUSY_BACKUP_ACTIVE);
        /* Reads succeed while pinned */
        REQUIRE(scalar_i64(c, "SELECT COUNT(*) FROM items") == 23);
        /* Cancel preserves existing destination and unpins source */
        OK(gs_backup_cancel(&job)); REQUIRE(job.object_id == 0);
        exec_sql(c, "UPDATE items SET payload='post-cancel' WHERE id=1");
        OK(gs_close(&c));
        OK(gs_shutdown());
        _exit(0);
    }
    int status = 0;
    REQUIRE(waitpid(p, &status, 0) == p && WIFEXITED(status) && WEXITSTATUS(status) == 0);

    /* Reopen BOTH databases in a fresh process to prove native durability & FULL integrity! */
    p = fork();
    REQUIRE(p >= 0);
    if (p == 0) {
        init_runtime();
        gs_connection c = open_db(path, 0, GS_OPEN_READ_ONLY);
        check_full_integrity(c);
        /* T33 covering index read after native reopen */
        REQUIRE(scalar_i64(c, "SELECT COUNT(*) FROM items WHERE id=15 AND payload='updated-cover-payload'") == 1);
        /* T38 all 3 rows survived native reopen */
        REQUIRE(scalar_i64(c, "SELECT COUNT(*) FROM items WHERE id IN (10,11,12) AND payload='t38-updated'") == 3);
        /* T52 all 3 rows survived native reopen after spool cancel */
        REQUIRE(scalar_i64(c, "SELECT COUNT(*) FROM items WHERE id IN (20,21,22) AND payload='t52-updated'") == 3);
        /* T50 post-cancel write survived */
        REQUIRE(scalar_i64(c, "SELECT COUNT(*) FROM items WHERE id=1 AND payload='post-cancel'") == 1);
        OK(gs_close(&c));

        /* T50 cancelled backup left existing closed destination intact */
        gs_connection dest = open_db(backup_path, 0, GS_OPEN_READ_ONLY);
        check_full_integrity(dest);
        REQUIRE(scalar_i64(dest, "SELECT v FROM keep") == 999);
        OK(gs_close(&dest));
        OK(gs_shutdown());
        _exit(0);
    }
    REQUIRE(waitpid(p, &status, 0) == p && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    puts("Native T32-T34, T38, T50, T52, I14, I16 and tmpfs refusal passed");
}

/* Subcommands for T39: native RETURNING commit-unknown under marker-sync EIO */
static int run_t39(const char *mode, const char *path)
{
    init_runtime();
    if (strcmp(mode, "t39-init") == 0) {
        gs_connection c = open_db(path, 1, 0);
        exec_sql(c, "CREATE TABLE t39(id BIGINT PRIMARY KEY, v BIGINT NOT NULL)");
        exec_sql(c, "INSERT INTO t39 VALUES(1,10),(2,20)");
        OK(gs_close(&c));
        OK(gs_shutdown());
        return 0;
    }
    if (strcmp(mode, "t39-mutate") == 0) {
        gs_connection c = open_db(path, 0, 0);
        gs_statement s = prepare(c, "UPDATE t39 SET v = v + 100 RETURNING id, v", NULL);
        int32_t st = gs_step(s);
        if (st == GS_COMMIT_UNKNOWN) {
            gs_error_details err = HEADER(gs_error_details);
            OK(gs_error_info(s, &err));
            REQUIRE(err.category == GS_COMMIT_UNKNOWN && err.effect == GS_EFFECT_UNKNOWN);
            uint32_t tx_state = 0;
            OK(gs_transaction_state(c, &tx_state));
            REQUIRE(tx_state == GS_STATE_RETIRED);
            OK(gs_finalize(&s));
            OK(gs_close(&c));
            OK(gs_shutdown());
            return 17;
        }
        REQUIRE(st == GS_ROW);
        REQUIRE(gs_step(s) == GS_ROW);
        REQUIRE(gs_step(s) == GS_DONE);
        OK(gs_finalize(&s));
        OK(gs_close(&c));
        OK(gs_shutdown());
        return 0;
    }
    if (strcmp(mode, "t39-verify") == 0) {
        gs_connection c = open_db(path, 0, 0);
        check_full_integrity(c);
        REQUIRE(scalar_i64(c, "SELECT SUM(v) FROM t39") == 230);
        OK(gs_close(&c));
        OK(gs_shutdown());
        return 0;
    }
    return 2;
}

int main(int argc, char **argv)
{
    if (argc == 2) {
        test_t24_locks(argv[1]);
        test_f11_two_process_backup(argv[1]);
        test_native_lifecycle(argv[1]);
        return 0;
    }
    if (argc == 3 && strncmp(argv[1], "t39-", 4) == 0) {
        return run_t39(argv[1], argv[2]);
    }
    fprintf(stderr, "usage: %s DIR | t39-init|t39-mutate|t39-verify DB\n", argv[0]);
    return 2;
}
