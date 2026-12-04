#ifndef BENCH_RECOVERY_FIXTURE_H
#define BENCH_RECOVERY_FIXTURE_H

typedef struct {
    int error;
    int cleanup_error;
} bench_fixture_result;

/* Source is a closed or host-locked, validated current-format database.
 * Both destinations must be absent and belong to a private benchmark directory.
 * Generates a real one-before-image journal outside measured engine execution;
 * this does not qualify a filesystem or bypass the public native-open gate. */
bench_fixture_result bench_recovery_fixture(const char *source, const char *database,
                                           const char *journal, int committed);
/* Untimed outcome check distinguishes undo from commit even though this fixture
 * deliberately leaves logical SQL rows unchanged. Requires journal cleanup. */
bench_fixture_result bench_recovery_fixture_verify(const char *source, const char *database,
                                                  const char *journal, int committed);
#endif
