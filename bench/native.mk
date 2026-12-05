# Native C APIs only; no language-wrapper time is attributed to an engine.
BENCH_NATIVE_SOURCES := bench/native.c bench/recovery_fixture.c tools/shell/support.c tools/shell/csv.c tools/shell/split.c
BENCH_NATIVE_HEADERS := bench/recovery_fixture.h tools/shell/shell.h $(wildcard include/*.h)
BENCH_NATIVE_PACKAGES := sqlite3 libcrypto json-c
BENCH_NATIVE_CFLAGS = $(shell pkg-config --cflags $(BENCH_NATIVE_PACKAGES))
BENCH_NATIVE_LIBS = $(shell pkg-config --libs $(BENCH_NATIVE_PACKAGES))

build/bench/native: build/public/.built $(BENCH_NATIVE_SOURCES) $(BENCH_NATIVE_HEADERS) bench/native.mk bench/build_metadata.py
	@mkdir -p build/bench
	pkg-config --exists $(BENCH_NATIVE_PACKAGES)
	python3 bench/build_metadata.py --output build/bench/build-metadata.json --cflags='$(CFLAGS)' --engine build/public/libgoossql.a --goose $(GOOSE) --sdk-build-metadata build/public/build-metadata.json -- $(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Wpedantic -Iinclude -Itools/shell $(BENCH_NATIVE_CFLAGS) $(BENCH_NATIVE_SOURCES) build/public/libgoossql.a -o $@ $(BENCH_NATIVE_LIBS) -lm -pthread

.PHONY: bench-native
bench-native: build/bench/native

build/bench/librecovery_fixture.so: bench/recovery_fixture.c bench/recovery_fixture.h
	@mkdir -p build/bench
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Wpedantic -fPIC -shared $(shell pkg-config --cflags libcrypto) bench/recovery_fixture.c -o $@ $(shell pkg-config --libs libcrypto)

.PHONY: check-bench-recovery
check-bench-recovery: build/bench/librecovery_fixture.so build/public/goossql
	python3 bench/test_recovery_fixture.py $^

.PHONY: check-bench-results
check-bench-results:
	python3 bench/test_results.py

.PHONY: bench-cache-policy
bench-cache-policy: build/public/.built build/tests/canonical_image
	python3 bench/cache_policy.py --cc "$(CC)" --output "build/evidence/cache-policy-$$(date +%s%N)"

check: check-bench-recovery check-bench-results
