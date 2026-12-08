GOOSE := ./build/tools/goose-v2026.5/goose
CC ?= cc
CFLAGS ?= -O2
UNIT_NAMES := runtime scalars lexer parser literals calendar pages page_cache sha256 siphash values decimal casts builtins expression expression_resolved json json_value formats registry keys tree_page equivalence hash_table memory vector_pool bindings testfs recovery storage binder schema_expression schema_compile schema_program schema_lower row_layout generated_row catalog statistics cancellation preparation_cancellation arrow batch aggregate window spill query_order plan_store query_sql query_expression query_cursors budget_io
UNIT_NAMES += statement_metrics statement_observation pager_frame_budget query_join_search
SQL_KERNEL_NAMES := schema_binding schema_ddl schema_verify ddl_store mutation_store statement_pool table_schema_pool engine_ddl administrative_analyze administrative_explain mutations compaction
ENGINE_STATEMENT_NAMES := engine_mutation engine_schema_prepare engine_administration engine_statement
EXTRA_UNIT_NAMES := $(SQL_KERNEL_NAMES) schema_ddl_readonly engine_connection engine_query engine_transaction $(ENGINE_STATEMENT_NAMES) database_create database_create_native compaction_native
EXTRA_PROGRAMS := $(addprefix build/tests/,$(EXTRA_UNIT_NAMES))
NATIVE_SOURCES := platform/native.c platform/native.h platform/internal.h platform/posix_io.h platform/linux/io.c
NATIVE_PACKAGE := src/goossql.build platform/ffi.c platform/ffi.h platform/crc32c.c platform/host.c platform/host.h platform/arrow.c platform/arrow.h platform/trace.c platform/public_records.c platform/public_records.h include/goossql.h include/goossql_host.h include/goossql_arrow.h include/goossql_types.h $(NATIVE_SOURCES)
SCALAR_SOURCES := src/goossql.goose src/runtime.goose src/value.goose src/error.goose src/integer.goose src/unicode.goose src/work.goose src/bytes.goose src/calendar.goose src/wide.goose src/decimal.goose src/cast.goose src/builtins.goose src/page.goose
QUERY_PROGRAMS := build/tests/query_rows build/tests/query_join build/tests/query_sort build/tests/query_execute
QUERY_COMMON := $(SCALAR_SOURCES) src/memory.goose src/vector_pool.goose src/slab.goose src/native.goose src/native_budget.goose src/spill_format.goose src/temporary_native.goose src/temporary.goose src/spool.goose src/query_rows.goose src/equivalence.goose src/siphash.goose $(NATIVE_PACKAGE)

.PHONY: check check-debug check-release check-abi check-model check-native check-goose-native check-query check-prepare check-source check-engine check-integrity check-pager check-connection check-backup check-registry check-arrow-consumers check-sql-kernels check-create check-compaction-native clean
.PHONY: all public check-public shell shell-test examples check-inventory-memory check-inventory-native
all: shell examples

check: check-debug check-release check-abi check-model check-native check-goose-native check-query check-prepare check-source check-engine check-integrity check-pager check-connection check-backup check-registry check-arrow-consumers check-sql-kernels check-create check-compaction-native
check: check-ddl-spill

check-debug: $(GOOSE)
	@set -eu; for name in $(UNIT_NAMES); do $(GOOSE) run tests/unit/$$name.goose --debug; done

check-release: $(GOOSE)
	@set -eu; for name in $(UNIT_NAMES); do $(GOOSE) build tests/unit/$$name.goose -o build/tests/$$name; build/tests/$$name; done

build/abi/foundation.c build/abi/foundation.h &: tests/abi/foundation.goose src/integer.goose src/unicode.goose src/page.goose src/sha256.goose src/goossql.goose src/runtime.goose src/work.goose $(GOOSE)
	@mkdir -p build/abi
	$(GOOSE) -o build/abi/foundation.c --header build/abi/foundation.h --standalone tests/abi/foundation.goose

build/abi/foundation.o: build/abi/foundation.c
	$(CC) $(CFLAGS) -fPIC -c $< -o $@ -pthread

build/abi/crc32c.o: platform/crc32c.c platform/ffi.h
	@mkdir -p build/abi
	$(CC) -std=c11 $(CFLAGS) -fPIC -c $< -o $@

build/abi/libfoundation.a: build/abi/foundation.o build/abi/crc32c.o
	ar rcs $@ $^

build/abi/libfoundation.so: build/abi/foundation.o build/abi/crc32c.o
	$(CC) -shared $^ -o $@ -lm -pthread

build/abi/consumer-static: tests/abi/consumer.c build/abi/foundation.h build/abi/libfoundation.a
	$(CC) $(CFLAGS) -Wall -Wextra -Werror -Ibuild/abi $< build/abi/libfoundation.a -o $@ -lm -pthread

build/abi/consumer-shared: tests/abi/consumer.c build/abi/foundation.h build/abi/libfoundation.so
	$(CC) $(CFLAGS) -Wall -Wextra -Werror -Ibuild/abi $< -Lbuild/abi -lfoundation -Wl,-rpath,'$$ORIGIN' -o $@ -lm -pthread

check-abi: build/abi/consumer-static build/abi/consumer-shared
	build/abi/consumer-static
	build/abi/consumer-shared

build/model/codec.c build/model/codec.h &: tests/model/codec.goose $(SCALAR_SOURCES) src/key.goose src/tree_page.goose src/equivalence.goose src/siphash.goose $(GOOSE)
	@mkdir -p build/model
	$(GOOSE) -o build/model/codec.c --header build/model/codec.h --standalone tests/model/codec.goose

build/model/libcodec.so: build/model/codec.c platform/crc32c.c platform/ffi.h
	$(CC) $(CFLAGS) -fPIC -shared build/model/codec.c platform/crc32c.c -o $@ -lm -pthread

check-model: build/abi/libfoundation.so build/model/libcodec.so
	python3 tests/model/foundation.py

build/model/schema_codec.c build/model/schema_codec.h &: tests/model/schema_codec.goose $(wildcard src/*.goose) $(GOOSE)
	@mkdir -p build/model
	$(GOOSE) -o build/model/schema_codec.c --header build/model/schema_codec.h --standalone $<

build/model/libschema_codec.so: build/model/schema_codec.c platform/crc32c.c platform/ffi.h
	$(CC) $(CFLAGS) -fPIC -shared build/model/schema_codec.c platform/crc32c.c -o $@ -lm -pthread

.PHONY: check-schema-format
check-schema-format: build/model/libschema_codec.so
	python3 tests/model/test_schema_expression_codec.py
	python3 tests/model/test_catalog_codec.py
	python3 tests/model/schema_format.py
	python3 tests/model/test_image.py

check-model: check-schema-format

build/abi/native: platform/native.h platform/internal.h platform/native.c platform/posix_io.h platform/linux/io.c tests/abi/native.c
	@mkdir -p build/abi
	$(CC) -std=c11 -O2 -Wall -Wextra -Werror -Iplatform platform/native.c platform/linux/io.c tests/abi/native.c -pthread -o $@

build/abi/native-memory: tests/abi/native_memory.c $(NATIVE_SOURCES)
	@mkdir -p build/abi
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Iplatform tests/abi/native_memory.c platform/linux/io.c -pthread -o $@

build/abi/host: tests/abi/host.c platform/host.c platform/host.h include/goossql_types.h $(NATIVE_SOURCES)
	@mkdir -p build/abi
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -DGS_HOST_TESTING -Iplatform platform/host.c platform/native.c platform/linux/io.c tests/abi/host.c -pthread -o $@

build/abi/arrow: tests/abi/arrow.c platform/arrow.c platform/arrow.h include/goossql_types.h $(NATIVE_SOURCES)
	@mkdir -p build/abi
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -DGS_ARROW_TESTING -Iplatform platform/arrow.c platform/native.c platform/linux/io.c tests/abi/arrow.c -pthread -o $@

check-native: build/abi/native build/abi/native-memory build/abi/host build/abi/arrow
	build/abi/native
	build/abi/native-memory
	build/abi/host
	build/abi/arrow

build/abi/goose-io: tests/abi/io.goose src/native.goose $(NATIVE_PACKAGE) $(GOOSE)
	$(GOOSE) build tests/abi/io.goose -o $@

build/abi/execution: tests/abi/execution.goose tests/abi/execution.build tests/abi/execution_cancel.c $(SCALAR_SOURCES) src/expression.goose src/polling.goose src/native.goose src/equivalence.goose src/siphash.goose src/json.goose src/json_value.goose src/prefix.goose $(NATIVE_PACKAGE) $(GOOSE)
	$(GOOSE) build tests/abi/execution.goose -o $@

build/abi/native-budget: tests/abi/native_budget.goose src/native_budget.goose src/native.goose src/memory.goose src/goossql.goose src/runtime.goose $(NATIVE_PACKAGE) $(GOOSE)
	$(GOOSE) build tests/abi/native_budget.goose -o $@

build/abi/host-goose: tests/abi/host_goose.goose tests/abi/host_goose.build tests/abi/host_goose.c src/host.goose src/host_pool.goose src/host_native.goose src/vector_pool.goose src/batch.goose src/ffi.goose src/native_budget.goose src/memory.goose $(SCALAR_SOURCES) $(NATIVE_PACKAGE) $(GOOSE)
	$(GOOSE) build tests/abi/host_goose.goose -o $@

build/abi/spill: tests/abi/spill.goose src/spool.goose src/spill_format.goose src/temporary.goose src/vector_pool.goose src/temporary_native.goose src/slab.goose src/native_budget.goose src/memory.goose $(SCALAR_SOURCES) $(NATIVE_PACKAGE) $(GOOSE)
	$(GOOSE) build tests/abi/spill.goose -o $@

check-goose-native: build/abi/goose-io build/abi/execution build/abi/native-budget build/abi/host-goose build/abi/spill
	python3 -c 'import subprocess,tempfile; from pathlib import Path; exe=Path("build/abi/goose-io").resolve(); d=tempfile.TemporaryDirectory(); subprocess.run([str(exe),d.name],check=True); d.cleanup()'
	build/abi/execution
	python3 -c 'import subprocess,tempfile; from pathlib import Path; exe=Path("build/abi/native-budget").resolve(); d=tempfile.TemporaryDirectory(); subprocess.run([str(exe),d.name,str(Path(d.name)/"absent")],check=True); d.cleanup()'
	build/abi/host-goose
	python3 -c 'import subprocess,tempfile; from pathlib import Path; exe=Path("build/abi/spill").resolve(); d=tempfile.TemporaryDirectory(); subprocess.run([str(exe),d.name],check=True); run=subprocess.check_output([str(exe),d.name,"leave"],text=True).strip(); assert run.startswith("run-") and len(run)==36; subprocess.run([str(exe),d.name,"recover",run],check=True); assert not list(Path(d.name).iterdir()); d.cleanup()'

build/tests/query_rows: tests/abi/query_rows.goose tests/fixtures/query_rows_fixture.goose $(QUERY_COMMON) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $< -o $@

build/tests/query_join: tests/abi/query_join.goose tests/fixtures/query_join_fixture.goose src/query_order.goose src/query_join.goose $(QUERY_COMMON) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $< -o $@

build/tests/query_sort: tests/abi/query_sort.goose tests/fixtures/query_sort_fixture.goose src/query_order.goose src/query_sort.goose $(QUERY_COMMON) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $< -o $@

build/tests/query_execute: tests/abi/query_execute.goose tests/fixtures/query_execute_fixture.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $< -o $@

check-query: $(QUERY_PROGRAMS)
	python3 tests/abi/query_fixtures.py $(QUERY_PROGRAMS)

build/tests/pager_native build/tests/pager_native_debug: tests/unit/pager_native.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $(if $(filter %_debug,$@),--debug) $< -o $@

check-pager: build/tests/pager_native_debug build/tests/pager_native
	python3 tests/abi/query_fixtures.py $^

build/tests/connection_io build/tests/connection_io_debug: tests/unit/connection_io.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $(if $(filter %_debug,$@),--debug) $< -o $@

check-connection: build/tests/connection_io_debug build/tests/connection_io
	python3 tests/abi/query_fixtures.py $^

build/tests/backup build/tests/backup_debug: tests/unit/backup.goose tests/fixtures/backup_fixture.goose validation/model/testfs.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $(if $(filter %_debug,$@),--debug) $< -o $@

build/tests/backup_native: tests/unit/backup_native.goose tests/fixtures/backup_fixture.goose validation/model/testfs.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $< -o $@

check-backup: build/tests/backup_debug build/tests/backup build/tests/backup_native
	python3 tests/abi/backup_manifest.py build/tests/backup_debug
	python3 tests/abi/backup_manifest.py build/tests/backup
	python3 tests/abi/query_fixtures.py build/tests/backup_native

build/tests/query_compile build/tests/query_compile_debug: tests/unit/query_compile.goose tests/unit/query_compile_host.c tests/unit/query_compile.build $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $(if $(filter %_debug,$@),--debug) $< -o $@

check-prepare: build/tests/query_compile_debug build/tests/query_compile
	build/tests/query_compile_debug
	build/tests/query_compile

build/tests/engine_runtime build/tests/engine_runtime_debug: tests/unit/engine_runtime.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $(if $(filter %_debug,$@),--debug) $< -o $@

check-engine: build/tests/engine_runtime_debug build/tests/engine_runtime build/tests/engine_connection_debug build/tests/engine_connection build/tests/engine_query_debug build/tests/engine_query build/tests/engine_transaction_debug build/tests/engine_transaction \
    $(addprefix build/tests/,$(ENGINE_STATEMENT_NAMES)) $(addsuffix _debug,$(addprefix build/tests/,$(ENGINE_STATEMENT_NAMES)))
	build/tests/engine_runtime_debug
	build/tests/engine_runtime_debug limited
	build/tests/engine_runtime
	build/tests/engine_runtime limited
	build/tests/engine_connection_debug
	build/tests/engine_connection
	python3 tests/abi/query_fixtures.py build/tests/engine_connection_debug build/tests/engine_connection
	build/tests/engine_query_debug
	build/tests/engine_query
	python3 tests/abi/query_fixtures.py build/tests/engine_query_debug build/tests/engine_query
	build/tests/engine_transaction_debug
	build/tests/engine_transaction
	python3 tests/abi/query_fixtures.py build/tests/engine_transaction_debug build/tests/engine_transaction
	@set -eu; for name in $(filter-out engine_statement,$(ENGINE_STATEMENT_NAMES)); do build/tests/$${name}_debug; build/tests/$$name; done
	python3 tests/abi/query_fixtures.py build/tests/engine_statement_debug build/tests/engine_statement

build/tests/query_source build/tests/query_source_debug: tests/unit/query_source.goose tests/unit/query_source_host.c tests/unit/query_source.build $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $(if $(filter %_debug,$@),--debug) $< -o $@

check-source: build/tests/query_source_debug build/tests/query_source
	build/tests/query_source_debug
	build/tests/query_source

build/tests/integrity build/tests/integrity_debug: tests/unit/integrity.goose tests/fixtures/integrity_fixture.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $(if $(filter %_debug,$@),--debug) $< -o $@

build/tests/integrity_spill build/tests/integrity_spill_debug: tests/unit/integrity_spill.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $(if $(filter %_debug,$@),--debug) $< -o $@

build/tests/integrity_backup build/tests/integrity_backup_debug: tests/unit/integrity_backup.goose tests/fixtures/integrity_fixture.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $(if $(filter %_debug,$@),--debug) $< -o $@

check-integrity: build/tests/integrity_debug build/tests/integrity build/tests/integrity_spill_debug build/tests/integrity_spill build/tests/integrity_backup_debug build/tests/integrity_backup
	build/tests/integrity_debug
	build/tests/integrity
	python3 tests/abi/query_fixtures.py build/tests/integrity_spill_debug build/tests/integrity_spill
	python3 tests/abi/query_fixtures.py build/tests/integrity_backup_debug build/tests/integrity_backup

check-registry:
	python3 validation/decoder/registry.py --check

build/abi/arrow_exports.c build/abi/arrow_exports.h &: tests/abi/arrow_exports.goose tests/fixtures/arrow_fixture.goose $(SCALAR_SOURCES) src/memory.goose src/arrow.goose src/arrow_native.goose src/ffi.goose src/native.goose $(GOOSE)
	@mkdir -p build/abi
	$(GOOSE) -o build/abi/arrow_exports.c --header build/abi/arrow_exports.h --standalone tests/abi/arrow_exports.goose

build/abi/libarrow_exports.so: build/abi/arrow_exports.c platform/arrow.c platform/arrow.h platform/ffi.c platform/ffi.h platform/crc32c.c include/goossql_types.h $(NATIVE_SOURCES)
	$(CC) -std=c11 $(CFLAGS) -fPIC -shared build/abi/arrow_exports.c platform/ffi.c platform/crc32c.c platform/arrow.c platform/native.c platform/linux/io.c -o $@ -lm -pthread

build/tools/python/.arrow-consumers-ready:
	@mkdir -p build/tools
	python3 -m pip install --target build/tools/python --report build/tools/python-install.json --disable-pip-version-check --no-input pyarrow==26.0.1
	@touch $@

# nanoarrow 0.9.0 decodes negative Decimal128 as unsigned. Pin the upstream
# general fix, not a changed expected value or local consumer workaround.
build/tools/nanoarrow-fixed/.arrow-consumers-ready:
	@mkdir -p build/tools/tmp build/tools/pip-cache
	TMPDIR="$(CURDIR)/build/tools/tmp" python3 -m pip --cache-dir build/tools/pip-cache install --target build/tools/nanoarrow-fixed --report build/tools/nanoarrow-fixed-install.json --disable-pip-version-check --no-input 'https://github.com/apache/arrow-nanoarrow/archive/06a4646813dc3a9687219299e6f09cf18942c4a9.tar.gz#subdirectory=python&sha256=f07d54512c6c2eb956778f5e6e3aa598235b0d8e3f1c72d77ecc8845bf6717c5'
	@touch $@

check-arrow-consumers: build/abi/libarrow_exports.so build/tools/python/.arrow-consumers-ready build/tools/nanoarrow-fixed/.arrow-consumers-ready
	python3 tests/abi/arrow_consumers.py

clean:
	rm -rf build

build/tools/goose-v2026.5/goose: tools/bootstrap_goose.sh tools/goose-component-roots.patch tools/goose-native-dependencies.patch tools/goose-binary64-alignment.patch tools/compiler_components.goose tools/compiler_native_dependencies.py
	sh tools/bootstrap_goose.sh

$(EXTRA_PROGRAMS): build/tests/%: tests/unit/%.goose $(wildcard src/*.goose) $(wildcard tests/fixtures/*.goose) validation/model/testfs.goose src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build $< -o $@

$(addsuffix _debug,$(EXTRA_PROGRAMS)): build/tests/%_debug: tests/unit/%.goose $(wildcard src/*.goose) $(wildcard tests/fixtures/*.goose) validation/model/testfs.goose src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build --debug $< -o $@

build/tests/engine_query_debug build/tests/engine_query: tests/unit/engine_query.build tests/unit/query_source_host.c
build/tests/engine_administration_debug build/tests/engine_administration: tests/unit/engine_administration.build tests/unit/query_source_host.c

check-sql-kernels: $(addprefix build/tests/,$(SQL_KERNEL_NAMES)) $(addsuffix _debug,$(addprefix build/tests/,$(SQL_KERNEL_NAMES))) build/tests/schema_ddl_readonly_debug build/tests/schema_ddl_readonly
	@set -eu; for name in $(SQL_KERNEL_NAMES); do build/tests/$${name}_debug; build/tests/$$name; done
	python3 tests/abi/query_fixtures.py build/tests/schema_ddl_readonly_debug build/tests/schema_ddl_readonly

check-create: build/tests/database_create_debug build/tests/database_create build/tests/database_create_native_debug build/tests/database_create_native
	python3 tests/abi/database_create.py build/tests/database_create_debug
	python3 tests/abi/database_create.py build/tests/database_create
	python3 tests/abi/query_fixtures.py build/tests/database_create_native_debug build/tests/database_create_native

check-compaction-native: build/tests/compaction_native_debug build/tests/compaction_native
	python3 tests/abi/query_fixtures.py build/tests/compaction_native_debug build/tests/compaction_native

build/public/.built: $(GOOSE) tools/build_public.sh tools/sdk_version.py validation/decoder/registry.py tests/abi/public_exports.py bench/build_metadata.py $(wildcard src/*.goose) src/contract.registry $(wildcard include/*.h) $(wildcard platform/*.c platform/*.h platform/*/*.c) $(wildcard tests/abi/public_*.c)
	GOOSE="$(GOOSE)" CC="$(CC)" CFLAGS="$(CFLAGS)" sh tools/build_public.sh
	@touch $@

public: build/public/.built

SHELL_COMMON := tools/shell/support.c tools/shell/split.c tools/shell/csv.c
SHELL_MIGRATION := tools/shell/migrate.c
build/public/goossql: build/public/.built tools/shell/main.c $(SHELL_COMMON) $(SHELL_MIGRATION) tools/shell/shell.h
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Iinclude tools/shell/main.c $(SHELL_COMMON) $(SHELL_MIGRATION) build/public/libgoossql.a -o $@ -lm -pthread

shell: build/public/goossql

check-public: public
	@set -eu; for fixture in public_consumer public_host_batch public_cancel public_administration public_many public_trace; do build/public/$$fixture-static; build/public/$$fixture-shared; done

shell-test: shell check-shell-csv check-shell-migration
	python3 tests/shell/behavior.py build/public/goossql

.PHONY: check-shell-memory
check-shell-memory: shell check-shell-csv
	python3 tests/shell/behavior.py build/public/goossql --memory-only

.PHONY: check-version-info
check-version-info: shell
	python3 tests/shell/behavior.py build/public/goossql --build-only

.PHONY: check-cross-sdk
check-cross-sdk: $(GOOSE)
	@mkdir -p build/evidence
	python3 tools/cross_sdk.py --goose "$(GOOSE)" --output "build/evidence/cross-sdk-$$(date +%s%N)"

build/tests/shell_import_transactions: build/public/.built tests/shell/import_transactions.c tools/shell/support.c tools/shell/csv.c tools/shell/shell.h
	@mkdir -p build/tests build/tools/tmp
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Wpedantic -Iinclude -Itools/shell tests/shell/import_transactions.c tools/shell/support.c tools/shell/csv.c build/public/libgoossql.a -o $@ -lm -pthread

.PHONY: check-shell-csv
check-shell-csv: build/tests/shell_import_transactions
	build/tests/shell_import_transactions

build/tests/shell_migration: build/public/.built tests/shell/migration.c $(SHELL_COMMON) $(SHELL_MIGRATION) tools/shell/shell.h
	@mkdir -p build/tests
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Wpedantic -Iinclude -Itools/shell tests/shell/migration.c $(SHELL_COMMON) $(SHELL_MIGRATION) build/public/libgoossql.a -o $@ -lm -pthread

.PHONY: check-shell-migration
check-shell-migration: build/tests/shell_migration build/tests/canonical_image shell
	@set -eu; d=$$(mktemp -d "$(CURDIR)/build/tests/migration.XXXXXXXX"); trap 'rm -r -- "$$d"' EXIT; \
		build/tests/canonical_image > "$$d/source.gs"; build/tests/shell_migration "$$d/source.gs"
	python3 tests/shell/behavior.py build/public/goossql --migration-only

build/tests/ddl_spill: build/public/.built tests/abi/ddl_spill.c include/goossql.h
	@mkdir -p build/tests
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Wpedantic -Iinclude tests/abi/ddl_spill.c build/public/libgoossql.a -o $@ -lm -pthread

.PHONY: check-ddl-spill
check-ddl-spill: build/tests/ddl_spill
	@set -eu; d=$$(mktemp -d "$(CURDIR)/build/tests/ddl-spill.XXXXXXXX"); trap 'rm -r -- "$$d"' EXIT; build/tests/ddl_spill "$$d"

examples: public
	$(MAKE) -C examples/inventory all goose-report GOOSE="$(abspath $(GOOSE))" CC="$(CC)"

build/tests/goose_facade: tests/integration/goose_facade.goose tests/integration/goose_facade.build tests/integration/goose_facade_native.c tests/unit/query_source_host.c $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build --debug $< -o $@

check-inventory-memory: shell examples build/tests/goose_facade
	python3 tests/abi/query_fixtures.py build/tests/goose_facade
	@mkdir -p build/evidence
	python3 tests/integration/inventory.py --mode memory --output "build/evidence/inventory-memory-$$(date +%s%N)"

check-inventory-native: shell examples
	@mkdir -p build/evidence
	python3 tests/integration/inventory.py --mode native --output "build/evidence/inventory-native-$$(date +%s%N)"

.PHONY: check-inventory-format
check-inventory-format: public
	$(MAKE) -C examples/inventory inventory CC="$(CC)"
	@mkdir -p build/evidence
	python3 tests/integration/inventory.py --mode readonly-format --output "build/evidence/inventory-format-$$(date +%s%N)"

.PHONY: check-compaction-image
check-compaction-image: build/tests/compaction_debug
	python3 tests/abi/compaction_image.py build/tests/compaction_debug

build/tests/canonical_image: tests/integration/canonical_image.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build --debug $< -o $@

.PHONY: check-canonical-image
check-canonical-image: build/tests/canonical_image shell
	@mkdir -p build/evidence
	python3 tests/abi/canonical_image.py build/tests/canonical_image build/public/goossql "build/evidence/canonical-image-$$(date +%s%N)"

check: check-compaction-image check-canonical-image

include validation/native/native.mk

.PHONY: check-native-interrupt
check-native-interrupt: native-interrupt-tools
	@mkdir -p build/evidence
	python3 validation/native/test_campaign.py
	python3 validation/native/test_publication.py
	python3 validation/native/campaign.py --mode probe --interposer $(BOUNDARY_BUILD)/interrupt.so --probe $(BOUNDARY_BUILD)/native-probe --output "build/evidence/native-probe-$$(date +%s%N)"

.PHONY: check-native-short-write
build/abi/goose-io-short: tests/abi/io_short.goose src/native.goose src/budget_io.goose $(NATIVE_PACKAGE) $(GOOSE)
	$(GOOSE) build $< -o $@
check-native-short-write: $(BOUNDARY_BUILD)/interrupt.so build/abi/goose-io-short
	@mkdir -p build/evidence
	python3 validation/native/short_write.py --interposer $(BOUNDARY_BUILD)/interrupt.so --runner build/abi/goose-io-short --output "build/evidence/native-short-write-$$(date +%s%N)"
check-native-interrupt: check-native-short-write

build/tests/differential_c: tests/integration/differential_c.c build/public/.built
	@mkdir -p build/tests
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Iinclude $< build/public/libgoossql.a -o $@ -lm -pthread

build/tests/differential_goose: tests/integration/differential_goose.goose $(wildcard src/*.goose) src/contract.registry $(NATIVE_PACKAGE) $(GOOSE)
	@mkdir -p build/tests
	$(GOOSE) build --debug $< -o $@

.PHONY: check-sql-differential check-sql-peer-differential check-dataset
check-sql-differential: shell build/tests/differential_c build/tests/differential_goose
	@mkdir -p build/evidence
	python3 validation/model/sql_differential.py --output "build/evidence/sql-differential-$$(date +%s%N)"

check-sql-peer-differential: shell build/tests/differential_c build/tests/differential_goose
	@mkdir -p build/evidence
	python3 validation/model/sql_differential.py --peer-tools build/tools/benchmark-peers --output "build/evidence/sql-peer-differential-$$(date +%s%N)"

build/tests/malformed_sql: tests/integration/malformed_sql.c build/public/.built
	@mkdir -p build/tests
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Iinclude $< build/public/libgoossql.a -o $@ -lm -pthread

.PHONY: check-sql-malformed
check-sql-malformed: build/tests/malformed_sql
	build/tests/malformed_sql

FUZZ_FLAGS := -std=c11 -O0 -gline-tables-only -fno-omit-frame-pointer -fno-fast-math -ffp-contract=off -fno-sanitize-recover=all -Werror=align-mismatch
FUZZ_PUBLIC_SOURCES := build/public/goossql_generated.c platform/public.c platform/public_records.c platform/native.c platform/ffi.c platform/crc32c.c platform/host.c platform/arrow.c platform/trace.c platform/linux/io.c

build/tests/fuzz/libgoossql.a: build/public/.built Makefile
	@mkdir -p $(@D)
	@set -eu; for source in $(FUZZ_PUBLIC_SOURCES); do \
		object="$(@D)/$$(basename "$$source" .c).o"; \
		set -x; clang $(FUZZ_FLAGS) -DGOOSSQL_BUILDING_LIBRARY -Ibuild/public -pthread \
			-fsanitize=fuzzer-no-link,address,undefined -c "$$source" -o "$$object"; set +x; \
	done
	$(AR) rcs $@ $(foreach source,$(FUZZ_PUBLIC_SOURCES),$(@D)/$(notdir $(source:.c=.o)))

build/tests/fuzz/sql-prepare build/tests/fuzz/sql-lifecycle: tests/fuzz/public_sql.c build/tests/fuzz/libgoossql.a
	clang $(FUZZ_FLAGS) -Wall -Wextra -Werror -Iinclude $(if $(filter %prepare,$@),-DGOOSSQL_FUZZ_PREPARE_ONLY) \
		-fsanitize=fuzzer,address,undefined $^ -o $@ -lm -pthread

build/tests/fuzz/json-pointer: tests/fuzz/public_json.c build/tests/fuzz/libgoossql.a
	clang $(FUZZ_FLAGS) -Wall -Wextra -Werror -Iinclude \
		-fsanitize=fuzzer,address,undefined $^ -o $@ -lm -pthread

.PHONY: check-fuzz-public-sql
check-fuzz-public-sql: build/tests/fuzz/sql-prepare build/tests/fuzz/sql-lifecycle build/tests/fuzz/json-pointer
	@mkdir -p build/evidence
	python3 tests/fuzz/campaign.py --output "build/evidence/fuzz-public-sql-$$(date +%s%N)" $^

build/tests/fuzz/provider-batch build/tests/fuzz/arrow-ownership: tests/fuzz/public_batch.c build/tests/fuzz/libgoossql.a
	clang $(FUZZ_FLAGS) -Wall -Wextra -Werror -Iinclude $(if $(filter %provider-batch,$@),-DGOOSSQL_FUZZ_PROVIDER) \
		-fsanitize=fuzzer,address,undefined $^ -o $@ -lm -pthread

.PHONY: check-fuzz-embedding
check-fuzz-embedding: build/tests/fuzz/provider-batch build/tests/fuzz/arrow-ownership
	@mkdir -p build/evidence
	python3 tests/fuzz/campaign.py --output "build/evidence/fuzz-embedding-$$(date +%s%N)" $^

FUZZ_FORMAT_TARGETS := row-format page-format journal-format journal-recovery schema-expression spill-format
FUZZ_FORMAT_ENTRY_row-format := goossql_fuzz_row
FUZZ_FORMAT_ENTRY_page-format := goossql_fuzz_page
FUZZ_FORMAT_ENTRY_journal-format := goossql_fuzz_journal
FUZZ_FORMAT_ENTRY_journal-recovery := goossql_fuzz_recovery
FUZZ_FORMAT_ENTRY_schema-expression := goossql_fuzz_expression
FUZZ_FORMAT_ENTRY_spill-format := goossql_fuzz_spill

build/tests/fuzz/formats.c build/tests/fuzz/formats.h &: tests/fuzz/formats.goose $(wildcard src/*.goose) src/contract.registry $(GOOSE)
	@mkdir -p $(@D)
	$(GOOSE) -o build/tests/fuzz/formats.c --header build/tests/fuzz/formats.h --standalone $<

build/tests/fuzz/formats.o: build/tests/fuzz/formats.c Makefile
	clang $(FUZZ_FLAGS) -fsanitize=fuzzer-no-link,address,undefined -c $< -o $@

build/tests/fuzz/crc32c.o: platform/crc32c.c platform/ffi.h Makefile
	@mkdir -p $(@D)
	clang $(FUZZ_FLAGS) -fsanitize=fuzzer-no-link,address,undefined -c $< -o $@

$(addprefix build/tests/fuzz/,$(FUZZ_FORMAT_TARGETS)): tests/fuzz/formats.c build/tests/fuzz/formats.h build/tests/fuzz/formats.o build/tests/fuzz/crc32c.o
	clang $(FUZZ_FLAGS) -Wall -Wextra -Werror -I$(@D) -DGOOSSQL_FORMAT_ENTRY=$(FUZZ_FORMAT_ENTRY_$(@F)) \
		-fsanitize=fuzzer,address,undefined $< $(word 3,$^) $(word 4,$^) -o $@ -lm -pthread

.PHONY: check-fuzz-formats
check-fuzz-formats: $(addprefix build/tests/fuzz/,$(FUZZ_FORMAT_TARGETS))
	@mkdir -p build/evidence
	python3 tests/fuzz/campaign.py --output "build/evidence/fuzz-formats-$$(date +%s%N)" $^

check-dataset:
	@mkdir -p build/evidence
	@set -eu; for distribution in uniform zipf-like; do \
		output="build/evidence/dataset-$$distribution-$$(date +%s%N)"; \
		python3 bench/dataset.py generate --distribution "$$distribution" --output "$$output"; \
		python3 bench/dataset.py verify --output "$$output"; \
	done

build/tests/native_conformance: tests/abi/native_conformance.c build/public/.built
	@mkdir -p build/tests
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Iinclude $< build/public/libgoossql.a -o $@ -lm -pthread

.PHONY: check-native-conformance
check-native-conformance: build/tests/native_conformance $(BOUNDARY_BUILD)/interrupt.so
	python3 tests/abi/native_conformance.py build/tests/native_conformance $(BOUNDARY_BUILD)/interrupt.so

build/tests/reservation_sweep: tests/abi/reservation_sweep.c build/public/.built
	@mkdir -p build/tests
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Iinclude $< build/public/libgoossql.a -o $@ -lm -pthread

.PHONY: check-reservation-sweep
check-reservation-sweep: build/tests/reservation_sweep
	build/tests/reservation_sweep

.PHONY: check-golden-corpus
check-golden-corpus: shell $(BOUNDARY_BUILD)/interrupt.so
	python3 tests/abi/golden_corpus.py build/public/goossql $(BOUNDARY_BUILD)/interrupt.so

build/tests/api_examples: tests/abi/api_examples.c build/public/.built
	@mkdir -p build/tests
	$(CC) -std=c11 $(CFLAGS) -Wall -Wextra -Werror -Iinclude $< build/public/libgoossql.a -o $@ -lm -pthread

.PHONY: check-api-examples
check-api-examples: build/tests/api_examples
	@set -eu; d=$$(mktemp -d "$(CURDIR)/build/tools/tmp/api-ex.XXXXXXXX"); trap 'rm -rf -- "$$d"' EXIT; build/tests/api_examples "$$d"

.PHONY: check-mutation
check-mutation: $(GOOSE)
	@mkdir -p build/evidence
	python3 validation/mutation_check.py --goose "$(GOOSE)" --output "build/evidence/mutation-check-$$(date +%s%N)"

check: check-native-interrupt check-public shell-test check-inventory-memory check-inventory-native check-inventory-format check-sql-differential check-sql-malformed check-dataset check-native-conformance check-reservation-sweep check-golden-corpus check-api-examples

include bench/native.mk
