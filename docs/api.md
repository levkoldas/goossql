# Embedding and public API

Use [`include/goossql.h`](../include/goossql.h) and its three included public headers. Link the built static or shared library; do not include `build/public/goossql_generated.h` or call compiler-generated exports. Those layouts are private. See the [build instructions](../README.md), [SQL manual](sql.md), and [operations manual](operations.md).

Shared SDK builds use hidden visibility and export only the functions declared
in these public headers, including callback builders and Arrow entrypoints.
`GS_API` marks that boundary; SDK compilation defines
`GOOSSQL_BUILDING_LIBRARY`, while applications leave it undefined. Private
`goose_*`, native resource-registry and callback-dispatch functions are not an
application ABI. The build checks the actual dynamic symbol table against all
current public function declarations before accepting the shared artifact.

## ABI, initialization and handles

`gs_version_info(uint32_t *, uint32_t *)` is the only pre-initialization inspection call. It reports exact ABI/format revisions, not a compatibility range. `GS_ABI_REVISION` is currently 1. For every extensible record, zero-initialize it, set `struct_size=sizeof(record_type)` and `abi_revision=GS_ABI_REVISION`, then call its default initializer where provided. Nested option records also require valid headers; the top-level default routines initialize them. Unknown sizes/revisions/flags and nonzero reserved members are rejected. Fixed `gs_type`, `gs_value`, field and batch descriptors are not extensible records.

Initialize with `gs_runtime_options_default` and `gs_init`. Initialization is once per loaded library: successful shutdown does not permit reinitialization. All API calls require the initializing thread except `gs_cancel_request` and Arrow release callbacks. User/trace/provider callback reentry into the same runtime is rejected; a mutex around calls from different threads does not transfer ownership.

Connections, statements, backup jobs, scalar registrations and table-function registrations are distinct **by-value numeric types**. Each has two reserved `uint64_t` words, `runtime_id` and `object_id`; all-zero is null. They are not object pointers or packed pool indices. Public object IDs are monotonically issued, while private pool generations independently prevent stale-slot reuse. Do not construct nonzero handles, cast one kind into another, serialize them, or infer an address from an ID. Stale/wrong-kind/wrong-runtime handles produce `GS_MISUSE`.

`gs_open` opens an existing native database, or a private database with `GS_OPEN_MEMORY` and `(NULL,0)` path. `gs_create` exclusively creates a native file and never replaces one. `GS_OPEN_READ_ONLY` is not immutable mode; `GS_OPEN_IMMUTABLE` additionally requires read-only and a host guarantee against writers, replacement and recovery artifacts. Native write/create/publication requires qualified capabilities; the current adapter has none. Paths and SQL are counted UTF-8 byte sequences, not implicitly NUL-terminated C strings.

Finalize statements, unregister functions and resolve administration jobs before `gs_close`. Successful pointer-taking destruction zeros the caller's handle. On failed cleanup a nonzero handle can remain owned and retryable: inspect it even when the call failed. Connection close is BUSY with live children. `gs_shutdown` is BUSY with any connection, registration, cancellation token, job or Arrow node still live.

## Prepare, bind and consume

1. `gs_prepare` or `gs_prepare_with_options` compiles one statement and publishes metadata without running host callbacks. Inspect parameter/column count, name and type with the corresponding APIs.
2. Bind all parameters with `gs_bind` or `gs_bind_name`. Parameter indices start at **1**; columns start at **0**. Name metadata excludes the `:` prefix. Binding copies TEXT/BLOB bytes before return. A NULL still needs its type descriptor; unused scalar/reserved fields must be zero. DECIMAL uses the integer coefficient, not a floating approximation. Inspect inferred parameter types; use SQL `CAST` when inference has no unique answer.
3. Call `gs_step`. Compare exact statuses: `GS_OK=0`, `GS_ROW=1`, `GS_DONE=2`; errors are not truthy success. At ROW, `gs_column` returns a typed value with borrowed TEXT/BLOB bytes valid only until that statement advances or resets. Copy before advancing if retention is required. At DONE or error, reset or finalize; stepping again after DONE is misuse.
4. `gs_reset` closes the cursor/execution resources and returns the prepared statement to reuse while preserving bindings. `gs_clear_bindings` explicitly removes them. Do not bind while a result cursor is active. Schema changes can invalidate prepared statements with `GS_SCHEMA_CHANGED`; finalize and prepare against the new schema rather than guessing new parameter/column layouts.
5. `gs_finalize(&statement)` releases ownership. Check its result and retained handle rather than assuming destruction cannot fail.

Copy functions (`gs_column_copy`, name/message copies) exclude a trailing NUL. `(NULL,0)` queries the exact byte count. A non-query copy requires **exactly** that capacity, not merely an oversized buffer; no partial copy is published. Column copy is for variable-width TEXT/BLOB data; fixed scalars are obtained through `gs_column`.

`RETURNING` is a completed write plus an output cursor, not an incremental mutation. Initial step executes every direct write, cascade and trigger before exposing any row; native autocommit must also have confirmed commit. Inside BEGIN it completes only the statement. Reset/finalize discards remaining output, **not the completed write**. A live result cursor blocks conflicting writes, DDL and transaction control; consume, reset or finalize it before COMMIT. Post-write output errors/cancellation preserve the write's actual effect.

## Convenience calls

- `gs_execute(statement, &affected_rows)` rejects result columns before execution. Use it for non-result statements, not `RETURNING`.
- `gs_execute_many(statement, sets, count, mode, &result)` copies typed parameter sets through one reused statement. Mode zero/`GS_EXECUTE_MANY_DEFAULT` is `GS_ATOMIC`; `GS_EACH_AUTOCOMMIT` rejects an existing caller transaction. Result columns are rejected before writes. `failed_index` is zero-based, `UINT64_MAX` when no input failed. `completed` counts successful inputs even if an atomic failure subsequently rolls them back; inspect category and cleanup status as well as counts.
- `gs_query(connection, sql, length, optional_parameters, &statement)` prepares, copies bindings and performs the **first** step. Its returned ROW/DONE already describes that first result; do not step past the first row before reading it. Finalize the returned iterator, including after DONE.

## Arrow ownership

`gs_step_batch(statement, max_rows, byte_budget, &schema, &array)` returns ROW with an independent owned Arrow C Data Interface schema/array pair. Initialize both `release` pointers to NULL. The first row or batch step selects consumption mode until reset; mixing the modes is misuse. No empty batch is emitted as progress. SELECT and completed RETURNING use the same rules.

Exports copy into native storage and survive statement reset/finalize, provider unregistration and connection close. They are not views into moving Goose memory. Release array and schema independently through their Arrow callbacks. Standard move means copying the base struct and nulling the original release pointer. To detach a child, move that child and clear the original child release pointer before releasing the parent; **every detached child remains owned** and must eventually be released. Do not release the same live object concurrently or twice.

Release callbacks may run on foreign native threads and never enter Goose. Join/quiesce consumers before unloading the library. Shutdown remains BUSY while any export node, including detached children, remains live. `gs_export_memory_stats` and `gs_set_export_limit` account retained export capacity separately from query workspace and against the runtime cap.

Mappings are BOOLEAN→`b`, BIGINT→`l`, DOUBLE→`g`, DECIMAL→`d:p,s` (sign-extended Decimal128), TEXT→`u`, BLOB→`z`, DATE→`tdD` (days since Unix epoch), TIMESTAMP→`tsu:UTC`, with a `+s` record batch. SQL DATE's native integer ordinal uses 0001-01-01 instead; never reinterpret it directly as Arrow date32. Export uses validity bitmaps and checked 32-bit variable offsets, not persisted row layout.

## Callbacks and capabilities

Register scalar callbacks with `gs_register_scalar` and read-only table functions with `gs_register_table_function`, using `gs_host_definition`/`gs_host_metadata`. Metadata fixes argument and output types, null policy, volatility, required capabilities and external-effect declaration. Keep callback/context storage alive for all executions retaining the registration. Unregister using the matching typed API and honor BUSY/retained ownership.

Scalar callbacks publish values/null/errors through `gs_host_result_value`, `gs_host_result_null` and `gs_host_result_error`. Provider callbacks implement `begin`, `next_batch` and `end`; `gs_host_batch_publish` publishes native typed columns. Builders and incoming references are borrowed only during the callback, and builder setters copy bytes before returning. A volatile callback is not replayed merely to determine output size.

Providers must establish a stable snapshot at successful begin, honor both row and byte bounds, make progress, and end exactly once after successful begin on DONE/error/cancel/reset. Engine validation/copying does not make malicious native code safe. Cancellation is cooperative while host code runs. External effects are denied by default and cannot be undone by SQL rollback. Only explicitly allowed capabilities/effects in execution options may be used. SQL cannot load extensions, open paths or grant itself capabilities. See [SQL provider scope](sql.md#json-providers-and-arrow).

## Limits, cancellation and observability

`gs_open_options` combines `gs_limits`, execution defaults, private-memory/cache/catalog sizing, temporary bytes and descriptor limits. `gs_get_limits`/`gs_set_limits` inspect/change connection grants; lowering a limit is not permission to discard live allocations. `gs_prepare_with_options` supplies per-statement limits for compilation/execution bytes, work, polls, I/O calls, deadlines, SQL/parser/binder size/nesting, rows/values, recursion, provider batches and callback result/error bytes. Use default initializers rather than treating zeroed options as unlimited. `deadline_ns` is a native monotonic-clock deadline, not wall-clock time.

`gs_memory_stats` reports live, retained, pending and grants for domains 0–5: clean pages, dirty pages, query, metadata, private database and exports. Retained capacity can outlive logical rows. Temporary spills require an explicitly configured host directory through `gs_set_temporary_directory`; quotas and descriptor limits remain separate. See [resource operations](operations.md#resources-and-temporary-storage).

Create a token with `gs_cancel_token_create`, capture `gs_cancel_generation`, and supply it in execution options. Only `gs_cancel_request(token, expected_generation)` is cross-thread callable. Before owner-thread reset/destroy, join or quiesce **every** requester; stale generation requests cannot cancel new work. Reset advances a nonwrapping generation. Destroy is BUSY while statements, connection defaults or administration retain the token. Cancellation during commit/publication cannot be interpreted as proof of rollback.

`gs_statement_counters` returns a versioned record with an epoch, work/row/index/cache/spill/memory counters, four phase timings (prepare, execution, sync, cleanup) and active flags. Read it before finalization; active timings are not fabricated completed intervals. `gs_build_info` exposes exact current format/SQL/catalog/key/checksum/schema-expression/statistics revisions and registry size/SHA-256; `build/public/build-metadata.json` records the compiler and link identity.

`native_read_bytes` and `native_write_bytes` count completed native transfers, including known prefixes before a later failure; they are not device-sector traffic. `sync_operations` counts actual file/directory synchronization attempts, including failed attempts. `journal_bytes_written` is the journal subset, not main-file or temporary-spool traffic.

`logical_mutation_bytes` counts canonical DML row images: NEW for successful INSERT/UPDATE, OLD for DELETE, including trigger/cascade work and changes later rolled back; coalesced actions are excluded. The benchmark's work-based write-amplification ratio is `native_write_bytes / logical_mutation_bytes`, not physical-device amplification. A zero or saturated denominator cannot establish an exact ratio.

`gs_set_trace` installs an optional native callback for before/after prepare, step, reset and finalize. Events contain handle IDs, status/kind and counters, not SQL text or bound values. The callback must not reenter the runtime.

## Errors and transaction effects

Read `gs_error_info` for a statement, `gs_connection_error_info` for connection operations, and `gs_runtime_error_info` for runtime/boundary failures. Each has an exact-size message-copy counterpart. Read diagnostics before another operation overwrites them. Primary category/subcode and phase are separate from cleanup, rollback, restore, thaw and native/platform failures; preserve secondary failures rather than replacing the primary error.

The current categories are `GS_SYNTAX`, `GS_UNSUPPORTED`, `GS_NAME`, `GS_TYPE`, `GS_RANGE`, `GS_CONSTRAINT`, `GS_BUSY`, `GS_READ_ONLY`, `GS_SCHEMA_CHANGED`, `GS_CANCELLED`, `GS_LIMIT`, `GS_IO`, `GS_CORRUPT`, `GS_FORMAT_UNSUPPORTED`, `GS_RECOVERY_REQUIRED`, `GS_MISUSE`, and `GS_COMMIT_UNKNOWN` (1001–1017 in that order). Subcodes qualify their category, not a shared global numbering scheme. Error spans are source byte offsets; object/constraint/row IDs and required/available bytes provide structured context.

Never infer transaction state solely from category. `effect` is `GS_EFFECT_UNCHANGED` (0), `STATEMENT_ROLLED_BACK` (1), `TRANSACTION_ROLLED_BACK` (2), `TRANSACTION_OPEN` (3), `COMMITTED` (4), `RETIRED` (5), or `UNKNOWN` (6), all with the `GS_EFFECT_` prefix. Inspect `gs_transaction_state` too: AUTOCOMMIT, TRANSACTION, COMMITTING, CLEANUP_PENDING, RETIRED and ROLLBACK_ONLY are distinct states.

A failing implicit write can report TRANSACTION_ROLLED_BACK; a failing statement inside BEGIN can preserve earlier pending writes and report STATEMENT_ROLLED_BACK. Deferred-constraint failure at COMMIT can leave TRANSACTION_OPEN for repair or rollback. A successful commit with cleanup failure is still committed. `GS_COMMIT_UNKNOWN` retires the connection: no same-connection retry, no assumption of either old or new state. [Reopen and reconcile using a business operation UUID](operations.md#unknown-commit-outcome).

## Administration and consuming examples

`gs_administration_options_default` initializes integrity mode, page-step and bounded sort/bitmap/byte workspaces. `gs_backup_begin`/`gs_restore_begin` return a source-owned job. `gs_backup_step` takes a positive page budget; inspect `gs_backup_progress` until READY_TO_PUBLISH, then `gs_backup_finish`. Copy completion is not publication. While a job pins the source, writes/DDL/transaction control are BUSY; read queries can run between steps. Use `gs_backup_cancel` before publication or `gs_retry_job_cleanup` for retained cleanup ownership. Nonzero jobs must be resolved before source close.

Blocking `gs_backup` and `gs_restore` drive that same state machine. Restore's connection is the opened **backup source**, not the destination; all administrative destination paths name closed databases. `gs_compact_to` rebuilds into another destination, not in-place vacuum. `gs_integrity_check` supports QUICK/FULL and never repairs. Blocking helpers return a cleanup handle separately: a failed call can still leave it nonzero. `gs_retry_cleanup` handles connection cleanup pending after transaction/file operations. Publication remains gated by real qualification. Manifest/state/unknown-publication handling is detailed in [operations](operations.md#backup-restore-and-compaction).

Real public-only entrypoints:

- [`tests/abi/public_consumer.c`](../tests/abi/public_consumer.c): initialization, typed binding, exact-size copies, ROW/DONE/reset and stale-handle checks; `make check-public` also exercises callback/batch, cancellation, administration, many and trace consumers, static/shared.
- [`examples/inventory/inventory.c`](../examples/inventory/inventory.c): `inventory memory`, plus qualified-native `create`, UUID-aware `place`, `reconcile`, and integrated `native` workflow.
- [`examples/inventory/report.c`](../examples/inventory/report.c): standalone `inventory-report`; set `INVENTORY_DATABASE` to an existing database.
- [`examples/inventory/report.goose`](../examples/inventory/report.goose): `inventory-goose-report`, an independent Goose program calling its own `inventory_public_report` C adapter against this same SDK. Build with `make examples`; its Makefile demonstrates `--standalone`, C adapter compilation and public-library linkage without private headers.

The source package's `import goossql from "../../src"` pattern appears in engine fixtures, but its internal modules and `gs_c_api` compiler ABI are not a second stable application SDK. The shipped independent Goose consuming example deliberately uses the public C boundary rather than promising an unimplemented high-level Goose facade.
