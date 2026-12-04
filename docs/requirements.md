# Goose SQL implementation ledger

Source: `Goose_SQL_Research_Design_and_Implementation_Revised.pdf`, revision 3.
The project is **incomplete and unreleased**. No engine, SQL, durability or ABI
completion claim follows from a foundation-module test. All unlisted acceptance
evidence is unresolved. There are no reduced implementation profiles.

## Governing requirements

| ID | Deliverable | Current state |
|---|---|---|
| R01 | Goose-native compiler, execution, indexes, transactions, recovery | Unresolved |
| R02 | Qualified durable storage and acknowledged-commit guarantee | Unresolved |
| R03 | Complete included relational SQL | Unresolved |
| R04 | Atomic constraints, indexes, triggers and migrations | Unresolved |
| R05 | Checked memory, capacity, work, file and nesting limits | Shared broker/slabs and metered kernels verified; whole-engine admission unresolved |
| R06 | Exact C ABI, independent native consumers, Goose package, shell | Unresolved |
| R07 | Backup, restore, compaction and structured inspection | Unresolved |
| R08 | Independent codecs, differential SQL, crash testing | Unresolved |
| R09 | All section 24 features integrated before completion | Unresolved |
| R10 | Current-only contracts, precise mismatch rejection | Unresolved |

## Compiler and language gates

The current build pins [Goose v2026.5](https://github.com/aardappel/goose/releases/tag/v2026.5)
at source commit `3fcfb2fd38d8b96d21d7e6baa32c666ce0d60d22`. The bootstrap
builds `build/tools/goose-v2026.5/goose` and still runs the concrete-root/opaque-alias
regression. The earlier evidence collected with `build/tools/goose-pinned/goose`
used patched commit `495f9e6235170f53309c60dabf46b9fe31e6704f`; it does not
establish compatibility with v2026.5. See the [current build status](../README.md#build).

The original Goose v2026.4 binary, runtime `dce889723a23`, SHA-256
`3d584165b790da8aab9169936b9c97262f0be6537866825f02e12169fad9251c`,
was used for historical commands below. It crashes on later multi-owner schema
and administrative compilation and is no longer the build's selected compiler.

The compiler does not permit nested owning root structs. `src/runtime.goose`
uses one owning root with independent flat arrays and ID-only fixed records.
`goose run tests/unit/runtime.goose --debug` passed: two independent connection
records, independent statement records, monotonic tokens, stale rejection and
10,000-slot reuse. Intrusive free links make release allocation-free; memory
accounting belongs to `gs_memory`, not a duplicate connection counter.
This is partial G01 evidence, not SQL databases or full G06 evidence.
Independent C consumers of the compiler-generated foundation probe passed against
static and shared libraries (`make check-abi`). This is G02 feasibility evidence,
not the complete SQL ABI. Goose rejects `gs_*` export names as reserved; public
`gs_*` functions therefore require native wrappers around `goose_sql_*` exports.
Native pthread cancellation and Goose/native pointer/struct interchange passed.
The compiled `tests/abi/execution.goose` fixture also interrupted an active VM
POSITION byte kernel from a real native thread, checked generation/deadline
handling, and preserved native failure details. This does not establish every
operation's cancellation/cleanup path. Full public G03/G05, whole-engine G06 and
platform durability G07 remain unresolved. Recoverable runtime allocation failure
remains an embedding limitation, not a qualified guarantee.

## Initial foundation baseline (historical)

The following original units passed debug and the optimized `make check-release`
loop before subsequent integrations. This is historical evidence, not a claim
that the current expanded aggregate verifier has passed:

| NAME | Implementation / evidence boundary |
|---|---|
| runtime | Handle/record ownership, not SQL lifecycle |
| scalars | Checked BIGINT arithmetic, strict UTF-8 including all Unicode scalars |
| lexer | Source spans, literals, comments, operators and lexical limits |
| parser | Included syntax AST; binding, planning and SQL execution unresolved |
| calendar | Every supported Gregorian date round trip and timestamp boundaries |
| pages | LE scalars, CRC32C, common header and slotted interval validation |
| sha256 | Known answers, million-byte vector and streaming boundaries |
| siphash | Pinned SipHash-2-4 vectors and streaming boundaries |
| values | Typed scalar/row wire encoding, directory corruption and NULL/empty |
| decimal | Eight-limb arithmetic, exact decimals, binary64 rounding, SUM/AVG kernels |
| casts | Explicit conversion matrix, assignment, strict parsing, UTC rendering |
| builtins | Pure scalar catalog, typed NULLs, bounded Unicode LIKE |
| expression | Typed scalar register VM, branches, lazy errors and copied results |
| json | Strict parser, decoded duplicate keys, pointers and exact BIGINT |
| json_value | Exact decimal and finite-double extraction integration |
| formats | Identity/state envelopes and sealed-journal wire codec, not recovery I/O |
| keys | Canonical ordered key goldens and ordering |
| tree_page | Cell envelopes, routing, scratch mutations and byte-balanced splits |

`make check-model` passed seed `0x4753504732303236`: 167 hash/CRC messages,
1325 UTF-8 inputs, 4217 additions, 36 page fixtures and 3480 page mutations.
The 224 row and 2380 key cases in that run exercised the independent reference
only; they are not yet a differential of the production row/key modules.

`make check-native` passed real Linux I/O, publication, alias/lock, clock and
cross-thread cancellation fixtures. `goose build tests/abi/io.goose -o
build/abi/goose-io` followed by execution in a Python-owned temporary directory
passed the Goose/native FFI, completion loops, cancellation and work ceilings.
macOS and Windows implementations exist but have not been compiled/executed.
All native durable-qualification flags remain false; process tests do not prove
power-loss durability.

Parser fixtures were corrected to permit same-category ROWS offsets yielding an
empty frame (§11); the earlier tests incorrectly rejected these syntactically.
BLOB-to-TEXT invalid UTF-8 tests now require TYPE, matching §31's text boundary,
not a numeric RANGE error. No test was weakened to accept either category.

## Current narrow integration evidence

The following debug unit checks passed with the historical Goose v2026.4
release (`./goose-v2026.4-linux-x64/goose run tests/unit/NAME.goose --debug`).
For the compiler used by the current build, see the [build instructions](../README.md#build).

| NAME | Proven boundary |
|---|---|
| literals, lexer, parser | Decoded byte caps, minimal decimal literal precision and included AST syntax |
| values, casts, builtins, expression | Typed row/scalar kernels and metered register VM; every typed NULL may CAST to every supported target |
| json, json_value | Logical-prefix reuse, strict JSON/pointers and exact extraction |
| binder | Scalar AST type inference/lowering, lazy errors, cumulative preparation work and every lower work boundary |
| equivalence, hash_table | Typed NULL modes, decimal/signed-zero hash coherence; valid unpublished partial resize targets and 18,000-key actual-work resize |
| memory | Shared reservations, live slot metadata, retained credits, stable physical owners across closed leases, 4,000-cycle exact-cap plateau and revocation |
| schema_expression, catalog | Current expression/TLV codecs, complete prospective-schema callbacks, rename/reopen/rollback and a restricted complete fixture binding oracle |
| cancellation | Actual-loop scripted polling, work limits and metered VM cancellation |
| registry | Independent identity goldens, exact revision/digest mismatch rejection |
| arrow | All eight physical conversions, both endian orders, NULL/empty, UTC boundaries and bounded copy cancellation |
| batch | Dense/constant/local dictionary vectors, selections, lifetime-keyed UTF-8 memo, oversize admission and metered kernels |
| expression_resolved | Reached-only operand dispatch, CASE side-effect counts, successive owned TEXT results, reached failures and arena limits |
| preparation_cancellation | Interruptions inside lexical, parser, numeric, binding and lowering loops with one cumulative ledger |
| aggregate, window | Exact final-range integer sums/averages, decimal ties, finite compensated doubles, owned extrema, peers, clipped/empty ROWS, offsets and deque eviction |
| spill | Independent multi-row DATA golden, CRC/identity/framing rejection and bounded cancellation |

The current-only statistics revision 2 registry is 22,642 bytes; SHA256 is
`d2bf87b118960a47b42a0b5cfaba2ef0dc63bf7da5952ab2d35ffa0cd264874d`.
`gs_format::production_contract()` and current-identity wrappers bind production
identity codecs to that registry. Explicit foreign-contract codecs remain for
negative fixtures. Revision 2 adds independent per-index population/sample and
exact-census labels, leaf pages and logical bytes, preventing partial-index
prefix estimates from incorrectly using the table reservoir population.
Updated registry/identity goldens were generated independently with Python
hashlib/struct and the reference CRC writer; revision 2 checks have not yet run.
This changes statistics payloads, not ordinary row encoding, and adds no
historical-format reader.
The debug and optimized catalog units pass the four-field statistics payload.
Core binder execution tests cover hard contexts overriding CAST hints, both
occurrence orders, ambiguous CAST-only hints and concrete metadata arriving
after partial inference. Late and nested scalar-overload regressions pass in
checked and optimized compiler fixtures; complete provider-wide binding and
public database integration remain in progress.

The `page_cache` unit passes `goose run --debug` and a compiled optimized
executable. It exercises sparse/high PageIds, pin/stale-handle lifetimes,
all-pinned limits, scan admissions, bad/checksum/short fills, metadata-inclusive
admission and interrupted wrapped probe-chain deletion. Fixed frame/free lists
and a scan-resident hint avoid a directory-wide search on ordinary misses.
The cache is a real loader-driven component, not yet the production pager.

The `statistics` unit passes `goose run --debug` and a compiled optimized
executable. It exercises deterministic bounded reservoir replacement, typed
bounds/MCVs/histograms, NULL/empty samples, singleton-aware distinct estimates,
composite prefixes, payload reopening/corruption and saturating staleness.
Collection is caller-fed; SQL ANALYZE scanning and transactional publication
still require database integration.

The immutable relational `View` separates execution from the compiler's owning
`Plan`. The parsed-SQL debug fixture now copies compiled plans into program-owned
typed storage and keeps view descriptors alongside persistent executor leases.

The `plan_store` unit passes debug and optimized execution after source owners
leave scope, simultaneous connection owners, bounded varied-size reuse,
stale handles, denied/cancelled installation and closed-owner cleanup.
Twenty-six typed lanes preserve local indices; free operations allocate nothing.
Installation never shrinks backing borrowed by another statement. Cancellation
retains only actually constructed inactive tails, reuses them on retry, and
discards the admitted but unconstructed remainder. A live borrowed view survives
another installation; cancellation preserves logical live charges and existing
payloads while physical cached capacity remains bounded.
Retirement now preserves every retained charge while owning arrays are alive.
External numeric receipts reclaim those charges only after the Store scope ends;
debug and optimized regression scenarios verify unchanged accounting before
destruction, exact floors afterward, closed owners and retry-safe completion.
The former `close` entry point was replaced by `retire`/`finish_after_scope`;
clearing a growable array never proves its backing was freed.

The memory unit passes both modes with an additive bookkeeping-floor guard:
live/promised payload and structural metadata never share reusable capacity.
Closed retained accounts can relinquish genuinely returned backing without
reviving a connection or weakening live-handle generation checks.

`goose build tests/unit/storage.goose -o build/tests/storage &&
build/tests/storage` passed new-root growth/shrink, catalog-root publication,
undo/savepoints, stale cursor epochs and corrupt freelist rejection. The debug
`tree_page`, `testfs` and `recovery` units passed their narrow page/fault/recovery
scenarios. These are a private pager and streaming protocol, not a durable SQL
database or qualified filesystem.

`make check-native check-goose-native` passed Linux primitive, native metadata
old+new admission, host callback/snapshot, Arrow move/release/thread, Goose I/O
and actual VM cancellation fixtures. The additional compiled
`tests/abi/native_budget.goose` passed real broker/native reservation,
registry/token growth/failure reconciliation, cleanup and plateau scenarios.
These are boundary/module proofs, not SQL callback/provider execution.

The compiled `tests/abi/host_goose.goose` fixture passed actual Goose-to-C
dispatch, STRICT/CALL_ON_NULL, copied metadata/results, all eight provider
types, an actual 2048-row batch, concurrent snapshots, exactly-once cleanup,
secondary diagnostics, cancellation and real admission denial. Writable
provider vectors and their typed backing arrays are direct parameters, preserving
the compiler's exact root relationships; no opaque record erases that lifetime.
The production native package does not compile allocation-test hooks.

`goose build tests/abi/spill.goose -o build/abi/spill` and execution in a
Python-owned temporary directory passed sequential/seek roundtrips, corruption,
shared quota, cancellation and foreign/live ownership preservation. Separate
`leave`/`recover RUN_NAME` processes proved stale-run recovery after creator exit.
This is not power-loss qualification. Cleanup requires host serialization against
hostile same-UID namespace renames; incomplete/unprovable ownership is preserved.
The current compiled spill fixture also passed a shared descriptor ceiling:
denial precedes native construction, multiple runs share credits, close recycles
file credits, and cleanup succeeds at full quota. Each active run reserves three
credits for its directory, manifest and transient probe/enumerator; data/index
files consume one each. The borrowed host parent is outside this temporary-file
quota. This is not a process-wide OS descriptor guarantee.

The compiled `query_rows`, `query_order`, `query_join` and `query_sort` fixtures
passed their typed memory/filesystem scenarios, including wide hidden schemas,
NULL/decimal equivalence, interleaved borrowing, hash partitions and external
sorting/Top K. Filesystem parents were empty after cleanup. Triggering rows now
own their encoded payload before compaction; sort decoder references remain
lexical rather than escaping into reusable metadata. These are physical-kernel
proofs, not parsed SQL execution or a public database API.

`make check-query` now also passes the compiled physical executor fixture with
both its memory scenarios and supplied filesystem path. The runner checks an
empty temporary parent after each executable. Recursive CTE/subquery execution,
lazy host operands and cursor lifecycle are exercised against fixture sources;
these fixtures use manually built plans and do not supply a production backend.

`make check-prepare` passes the complete compiler fixture as both checked/debug
and optimized compiled executables. It covers lexical scopes, semantic catalog
binding, aggregates/windows, recursive CTEs, shared parameters, canonical SQL,
stable-ID rename manifests and preparation without invoking host callbacks.
The compiler's mutable workspace, AST, scalar plan and relational plan remain
independent owners captured directly by the shared preparation coordinator.

`goose run tests/unit/query_sql.goose --debug` passes actual parsed SQL through
typed lowering and the physical executor: arithmetic, lazy CASE, scalar
subqueries including empty/multiple rows, COUNT/SUM, ROW_NUMBER and a recursive
CTE. This is not a public database API or production table/provider backend.

`src/goossql.build` supplies one production native backend to both `goose run`
and compiled users. ABI sidecars contain only their unique fixture C; consumers
must not compile a second copy of the common backend. Standalone generated-C
recipes explicitly link the native sources they use.
The host-callback compiler fixture is compiled rather than run through a native
sidecar: the separate `goose run --debug` fixture DSO cannot resolve the backend's
`gs_host_result_value` symbol. `check-prepare` links the genuine callback and one
backend into each executable; it does not stub callbacks or duplicate state.

`python3 tests/abi/arrow_consumers.py` passed both independent consumers against
real Goose measure/pack/marshal output: all eight types, NULL/empty, UTC
boundaries, producer-frame reuse, detached child lifetime and foreign release.
PyArrow is pinned to 26.0.1. nanoarrow 0.9.0 had a genuine unsigned negative
decimal conversion bug; expectations were unchanged. The tool now builds the
[upstream fix](https://github.com/apache/arrow-nanoarrow/pull/1008) at commit
`06a4646813dc3a9687219299e6f09cf18942c4a9` (0.10.0.dev0), source archive SHA256
`f07d54512c6c2eb956778f5e6e3aa598235b0d8e3f1c72d77ecc8845bf6717c5`.
Tools, build dependencies and download caches live under `build/tools/`.

An earlier expanded `make check-release` optimized build/run inventory passed
before the latest preparation, deferred-input, aggregate/window and spill
integrations were added. It is not a current whole-inventory receipt, nor does
it establish the complete SQL engine, durable pager, public API or shell.

## SQL production coverage (all unresolved)

- Query: SELECT, DISTINCT, star/qualified star, aliases, FROM, WHERE, GROUP BY,
  HAVING, ORDER BY directions/null placement, LIMIT/OFFSET.
- Relations: tables, aliased derived queries, grouped joins, table functions;
  INNER, LEFT, RIGHT, FULL, CROSS, ON, USING.
- Sets: UNION DISTINCT/ALL, INTERSECT, EXCEPT, precedence and parenthesization.
- CTE: lexical scopes, reusable materialization, recursive frontier execution.
- Writes: INSERT VALUES/query/DEFAULT VALUES; DEFAULT fields; UPDATE; DELETE;
  ON CONFLICT DO NOTHING/UPDATE/WHERE; RETURNING.
- DDL: CREATE TABLE, all column/table constraints and FK actions/deferral;
  CREATE INDEX expressions/directions/INCLUDE/predicate; CREATE VIEW;
  CREATE AFTER INSERT/UPDATE/DELETE TRIGGER, WHEN and multi-statement body;
  ALTER ADD/DROP/RENAME COLUMN, RENAME TABLE, ADD/DROP CONSTRAINT;
  DROP TABLE/INDEX/VIEW/TRIGGER; IF EXISTS/IF NOT EXISTS.
- Transactions: BEGIN, COMMIT, ROLLBACK, SAVEPOINT, ROLLBACK TO, RELEASE.
- Diagnostics: ANALYZE, EXPLAIN TEXT/JSON without execution.
- Expressions: all precedence operators, checked arithmetic, three-valued logic,
  concatenation, comparisons, BETWEEN, IN, LIKE/ESCAPE, IS tests, CASE,
  CAST, scalar/correlated subqueries, EXISTS, COALESCE, NULLIF.
- Aggregates: COUNT/SUM/AVG/MIN/MAX, DISTINCT, FILTER and empty-group semantics.
- Windows: ROW_NUMBER/RANK/DENSE_RANK/LAG/LEAD; aggregate windows; partitions,
  peers, default RANGE and every legal ROWS bound combination.
- Parameters: lexical numbering, named repetition/case, style mixing rejection,
  inference across occurrences, typed NULL and copied binding ownership.
- Types: BOOLEAN/BIGINT/DOUBLE/DECIMAL/TEXT/BLOB/DATE/TIMESTAMP; every explicit
  CAST matrix entry, assignment rules, exact wide sums and decimal half-even.
- Built-ins: ABS, SIGN, ROUND, DECIMAL_DIV, LENGTH, OCTET_LENGTH, SUBSTRING,
  POSITION, LOWER, UPPER, TRIM, REPLACE, CONCAT, HEX, UNHEX, date/timestamp
  arithmetic, EXTRACT, CURRENT_TIMESTAMP and all section 24 JSON functions.
- Precise recognition/rejection of excluded syntax and features.

## Persisted records and algorithms (production integration unresolved)

- Exact registry and digest; identity/state pages; typed page headers/checksums.
- Slotted internal/leaf table/index/catalog pages; separators and sibling links.
- Row directories/null bitmaps; all scalar encodings; ordered keys and suffixes.
- Overflow chains; free-list trunks/free pages; ownership partition.
- Catalog envelope/TLVs: tables, indexes, constraints, views, triggers, statistics;
  columns/layouts/defaults; expressions/opcodes; binding manifests/dependencies.
- B+ tree lookup, forward/reverse range, insertion/byte split, root growth,
  deletion/redistribution/merge/root shrink, bulk build and bounded height.
- Clean cache/CLOCK/scan admission; no-steal overlay; physical image undo;
  allocation/catalog/pending-check undo; nested savepoints and schema epochs.
- Sealed rollback journal header/records/padding/PREPARED/COMMITTED;
  SHA-256, marker alignment, barriers, all failure outcomes and recovery.
- Native I/O, namespace/inode locks, alias registry, no-replace publication;
  creation/replacement, read-only/immutable capabilities and target qualification.
- Temp ownership manifests, checksummed spill blocks, quotas, row spools.
- Typed VM, masks/laziness; scalar oracle and batch executor.
- Hash tables/SipHash, all join algorithms and skew spill fallback; aggregation,
  DISTINCT/sets, external sort/Top K, windows, correlated queries and recursion.
- Statistics sampling/histograms/MCVs; access paths and implication proofs;
  bounded subset DP/beam planning; legal rewrites and structured EXPLAIN.
- Statement-start mutation materialization; constraints/final checks; mutation
  versions; explicit trigger/cascade work stack; deferred repair; affected counts.

## Section 24 (all unresolved)

| Feature | Mandatory combined evidence |
|---|---|
| Partial/expression indexes | Predicate transitions, unique subsets, forced-scan equivalence |
| INCLUDE | Payload-only update, split/reopen/rollback, exact 2000-byte limit |
| Generated columns | Dependency DAG, cycles, stored/virtual parity, cascade recomputation |
| RETURNING | Trigger capture timing, no precommit rows, deferred failure, postcommit cancel |
| JSON | Full strict validation, duplicate decoded names, pointers, exact numeric extraction |
| Providers | One snapshot/rescan spool, exactly-once end, spill/error/cancel lifecycle |
| Arrow | Every scalar, independent lifetime, moved structs, foreign-thread release, two consumers |
| Incremental backup | Source pin, bounded steps, nonblocking locks, cancel/fault publication |

## API groups (all unresolved)

Runtime init/shutdown/version/capabilities; connection open/close/state/limits/
memory; prepare/binding/metadata/row and batch step/column/copy/reset/finalize;
execute/query/execute_many modes; affected rows/errors/counters; generation-bound
native cancellation; scalar registration/builders; table provider registration;
Arrow release/export capacity; backup job lifecycle/blocking helper; restore;
compact/integrity/retry cleanup; explain/trace/build metadata.

### Preparation kernel API (not the public SQL engine)

`gs_lexer::lex_metered`, `gs_parser::parse_metered`/`decode_metered`,
`gs_literal::decode_metered`/`integer_metered`/`word_metered`, and
`gs_binder::bind_metered`/`compile_metered`/`prepare_metered` accept caller-owned
`gs_work::Meter&`, polling context, and trailing static `Poll`. Their nonmetered
entry points specialize those same algorithms with uninterrupted polling.
Pass the **same meter and context** through parsing and preparation; neither
phase resets its countdown or restores consumed work. Native callers can pass
`gs_polling::Native` with `gs_polling::poll`; the original native error context
remains available to the caller and poll failure statuses are not reclassified.

`ParseLimits.metadata_bytes` bounds already-admitted AST backing independently
of SQL payload size. `storage_bytes` retains per-array high-water charges;
`admit_storage` gates synthetic AST growth and `sync_storage` preserves them
before external clears. One lexical pass uses its affordable token capacity,
then nodes/edges/query-heads check before append. The current debug parser,
preparation-cancellation and binder fixtures passed; the optimized parser passed.
A maximal 1MiB SQL literal fits the same 20KiB AST credit as `SELECT 1`.

`Options.work` additionally caps binding plus lowering in `prepare_metered`.
`Diagnostic.work_used` counts the work of that binder call (both phases for
prepare), excluding earlier parsing; the shared meter records the entire
operation. Failed parsing leaves `Ast.statement == -1`. Failed binding/lowering
leaves no published `Plan.expressions`, although diagnostic scratch may remain.
`constrain_metered` exposes the same fixed-point solver without publishing an
executable plan; `validate_bound_metered` completes it and sets `bound_ready`.
Unresolved external signatures cannot compile even if their result type is
known. SUM/AVG/COUNT and scalar-subquery type links use this shared solver.

For FULL JOIN USING, the user selected a lossless mixed-DECIMAL rule:
`s=max(s1,s2)`, `p=max(p1-s1,p2-s2)+s`. Preparation returns TYPE when `p>18`,
requiring explicit casts; there is no lossy fallback. The verified binder rule
`INPUT_JOIN_COALESCE` preserves both input descriptors and waits for independent
shared parameter constraints before deriving their common result. Other joins
and ordinary COALESCE retain their existing descriptor rules.
The public header assigns `GS_SUBCODE_SCALAR_CARDINALITY=1` under GS_RANGE;
zero means no finer classification. Header compilation passed; integrated
public SQL diagnostic delivery is still unresolved.

The current `values` debug fixture passed a 2049-field internal execution-row
roundtrip, including NULLs and fields beyond index 1024. Generic rows retain the
existing u16 field-count/zero-flags header; SQL table/result schemas and durable
table layouts remain capped at 1024. Hidden execution fields are not SQL columns.
Strict DOUBLE literals use the shared bounded-canonical conversion rather than
passing an unbounded SQL spelling to the standard floating parser.

The deterministic debug fixture passed. It interrupts UTF-8, payload scanning
after token publication, query classification/grammar, numeric decoding, name
binding, and partially copied lowering; it also exercises exact cumulative
budgets and all-expression parameter propagation. Historical commands using Goose v2026.4:

```
./goose-v2026.4-linux-x64/goose run tests/unit/preparation_cancellation.goose --debug
./goose-v2026.4-linux-x64/goose build tests/unit/preparation_cancellation.goose -o build/tests/preparation_cancellation
build/tests/preparation_cancellation
```
Persisted-expression/default sizing, validation, encoding and decoding now have
metered entry points. Catalog record/column codecs and their nested validators
share the same ledger, including duplicate detection, layout lookup, manifests,
UTF-8/default/expression payloads and statistics comparisons. Current debug and
optimized `schema_expression`/`catalog` fixtures passed exact work boundaries,
interruption inside payload copies and preservation of polling failures.
Initial catalog reload/reference validation and durable I/O integration still
need the metered workflow; codec proofs do not establish that workflow.

Persisted schema-expression trees now lower through the same typed scalar
compiler and VM as parsed SQL (`schema_compile`); stable `(scope,ObjectId,
ColumnId)` bindings avoid SQL re-rendering and preserve exact typed literals.
The debug and optimized `tests/unit/schema_compile.goose` fixtures passed
column/scope/type validation, lazy CASE/COALESCE error avoidance, OLD/NEW rows,
NULLIF/IS NULL, UTF-8 LENGTH, DATE EXTRACT, exact DECIMAL/DOUBLE/TEXT literals
after encoded-source destruction, insufficient/invalid admission, interruption
inside a literal payload, and reset/retry after cancellation.
Commands: `goose run tests/unit/schema_compile.goose --debug`,
`goose build tests/unit/schema_compile.goose -o build/tests/schema_compile`,
`build/tests/schema_compile` (using the pinned repository compiler).
This is the stored-tree execution frontend, not integrated table projection,
generated-column evaluation, expression-index maintenance, or trigger execution.

`vector_pool` supplies brokered reusable typed regions for persistent executor
state, with allocation-free release, generational region validation, metered
relocation and scope-ordered physical/accounting teardown. Debug and optimized
`tests/unit/vector_pool.goose` fixtures passed interleaved regions, separate
QUERY/METADATA quotas, admission denial without row loss, closed-connection
reuse, bounded mid-relocation cancellation, borrowed SQL-value payloads, and persistent context
records passed by reference without copying the execution context per call.
After backing-owner scope exit, all payload charges return to bookkeeping floors.
Commands: `goose run tests/unit/vector_pool.goose --debug`,
`goose build tests/unit/vector_pool.goose -o build/tests/vector_pool`,
`build/tests/vector_pool` (pinned repository compiler).
The relational executor now uses these pooled regions. Its dedicated
`query_cursors` fixture passes debug and optimized runs with alternating
connection-owned cursors, early finalization and stale-slot rejection, reuse
while another cursor remains live, and cancellation/reset isolation.
`make check-query` now passes the complete optimized memory/filesystem
rows/join/sort/executor scenarios, including correlated subqueries after
recursive register relocation. These proofs do not establish a public database API.

Temporary runs now have persistent fixed contexts and independently pooled
typed file directories. Simultaneous runs share capacity but not native handles
or quotas; globally increasing pool file generations reject cross-run stale
tokens. Native cleanup preserves the fixed metadata lease until explicit run
finalization. Capacity admission precedes growth, and receipt retirement follows
backing-owner scope exit. `make check-query` and the compiled native spill fixture
pass filesystem rows/seek/corruption/shared-quota/cancellation/ownership,
including two active runs in one pool and process-exit orphan recovery.
Commands: `make build/abi/spill`, then its normal, `leave`, and `recover`
invocations against one fresh private directory.

`row_layout` prepares stable-column-ID to physical-ordinal mappings with the
same metered binary search used by stored schema expressions. Its debug and
optimized fixtures pass reordered old layouts, absent-column defaults versus
stored typed NULL, unknown/duplicate IDs, version mismatch and work exhaustion.
Preparation costs O(columns + stored fields × log(columns) + default bytes);
row overlay is allocation-free O(columns + row bytes). This is the physical/
default decoding component; production table source integration remains unfinished.

`schema_program` owns copied stored-schema bytecode, types and literal regions
using the shared typed allocator. Published literal regions never relocate while
constant values borrow them. Debug and optimized fixtures pass execution after
compiler/wire destruction, independent programs, closed-owner reuse, stale
handles, admission denial, interrupted installation, bounded repeated retries
and scope-ordered teardown. The scalar VM remains the shared interpreter.
Commands: pinned `goose run tests/unit/schema_program.goose --debug`,
`goose build tests/unit/schema_program.goose -o build/tests/schema_program`,
`build/tests/schema_program`. Production table/constraint integration is pending.

`generated_row` composes the physical/default decoder and owned schema programs.
An iterative, three-colour dependency traversal rejects cycles without recursion
or an allocated edge list: O(columns + targets + instructions) time and
O(columns + targets) caller-provided scratch. Evaluation uses the same scalar VM.
Debug and optimized fixtures pass reversed dependency order, chained generated
values over an old physical row, duplicate targets, cycles and work exhaustion.
Commands: pinned `goose run tests/unit/generated_row.goose --debug`,
`goose build tests/unit/generated_row.goose -o build/tests/generated_row`,
`build/tests/generated_row`. This is not yet a public SQL generated-column path.

`make check-prepare` passes debug and optimized provider-schema fixed-point
inference, including differing overload result schemas, derived/CTE/correlated
constraints, hard-context-before-CAST-fallback typing, cancellation and work
limits. No public SQL engine completion is implied.

`make check-pager` passes a real native sparse 4 GiB read-only database with two
cache frames, distant-page eviction, corruption detection, retained-capacity
reuse, deadlines and stale-generation cancellation. Debug and optimized storage,
recovery, catalog and budget-I/O fixtures pass. Durable writable success remains
verified only in the deterministic VFS; native qualification is not claimed.

The same pager now attaches caller-pinned unpublished immutable images without
inventing a journal namespace or probing/recovering a sibling journal. It checks
the manifest's UUID, contract, sequence and exact length before cache admission;
fd ownership stays with the backup job. `make check-pager` passes both modes,
including deliberately present sibling-journal preservation, rejected identity
mismatches and read-only cache reuse.

The VM-backed integrity kernel now checks physical ownership/free/overflow/tree
invariants, typed layouts, generated values, row-ID monotonicity and exact
ordinary/expression/partial/unique/INCLUDE index equivalence. Debug and optimized
`tests/unit/integrity.goose` fixtures pass clean images and individually corrupted
CRC, siblings, owners, overflow, separator, free-list, missing/extra index and
included-value cases. Disk-backed ownership sorting passes both modes, including
duplicate/orphan detection and interrupted cleanup; the combined 300-second run
timed out after the debug pass, and the optimized-only run passed in 48.95s.
`make check-integrity` reproduces these checks. FULL currently rejects persisted
VIEW/TRIGGER catalogs until canonical SQL-manifest rebinding is integrated.
Debug and optimized `tests/unit/integrity_backup.goose` now instantiate the real
private-image wrapper against native files: clean VM index equivalence passes,
wrong manifest sequences and checksummed logical index damage are rejected,
and the backup-owned fd remains usable after every check.

The runtime handle registry now uses broker-admitted reusable slots and keyed
intrusive hashing, with allocation-free expected-O(1) validation and monotonically
issued IDs. Debug and optimized `tests/unit/runtime.goose` pass admission rollback,
large live populations, stale/wrong-kind IDs, overflow, reuse and scope accounting.
A native owner-thread identity issuer survives native/Goose teardown; a compiled
C smoke test passed 100 restart cycles, invalid-call output preservation and
wrong-thread rejection. This is groundwork, not a completed public SQL lifecycle.

The native `connection_io` boundary now establishes persistent sibling namespace
locks before inode locks, rejects live namespace/file aliases and multiple hard
links, checks current identity/recovery and attaches the bounded pager. Explicit
immutable mode never occurs as an automatic read-only fallback. Statements and
backup pins block close; cleanup retains nonzero handles on failure. Debug and
optimized native fixtures pass actual open/read, close guards, alias rejection
without disturbing the first reader, reopen, work exhaustion, qualification
refusal and empty-directory fixture teardown. Commands: pinned `goose build
--debug tests/unit/connection_io.goose -o build/tests/connection_io_debug` and
its optimized build, each run through `python3 tests/abi/query_fixtures.py`.
This descriptor-relative file boundary is not yet the public SQL open API;
catalog loading and the SQL lifecycle still require orchestration.

`bindings` now owns copied typed parameters in reusable metadata-accounted
regions. Replacement is atomic under cancellation/admission failure; typed NULL
counts as bound, and only assignment conversions are accepted. Frozen execution
views reject bind/clear until cursor cleanup and thaw. Debug and optimized
fixtures pass source destruction, 256 work-boundary replacement attempts,
closed-owner reuse, stale handles, quota denial and scope-ordered teardown.
Commands: pinned `goose run tests/unit/bindings.goose --debug`,
`goose build tests/unit/bindings.goose -o build/tests/bindings`,
`build/tests/bindings`. Public statement orchestration is still pending.

Host registries now use a shared typed metadata pool with separate live-scope
leases and scope-ordered retirement receipts. Concurrent namespaces, entry-lane
relocation, stale IDs, busy-close guards and closed-owner reuse pass the debug
and optimized `tests/abi/host_goose.goose` executables. `make check-prepare`
also passes in both modes with the pooled registry. Registry payload charges
remain retained until their physical pool owner dies.

The production source adapter now reads physical table layouts by stable column
ID, fills added-column defaults, prunes unused virtual expressions, and executes
selected generated expressions through the schema VM. Provider batches and
scalar results are validated and copied; correlated invocations replay a
statement-wide bounded/spillable provider cache without repeating begin/end.
Debug and optimized `tests/unit/query_source.goose` executables pass concurrent
cursors, retry-preserved pending rows, joins, correlated subqueries, cancellation,
quota denial, stale identities, full callback diagnostics and cleanup.
Reproduce with `make check-source`. Indexed source scans and the public SQL
lifecycle are still pending.

Incremental backup and restore now implement pinned-source jobs, nonblocking
destination namespace/inode locks, bounded page steps, fresh UUID/checksums,
manifest authentication, validate/sync/publish, retryable cleanup and explicit
UNKNOWN inspection. Debug and optimized deterministic scenarios pass opposite
direction contention, aliases, unresolved journals, cancellation/resource errors,
corrupt temporary images, cleanup failures and uncertain publication resolution.
An independent Python decoder verifies the published manifest, SHA-256 and page
CRC32C. Native qualification refusal and real accounted temporary/replacement IO
also pass. Commands: pinned builds of `tests/unit/backup.goose` in both modes,
each through `python3 tests/abi/backup_manifest.py`; optimized
`tests/unit/backup_native.goose` through `tests/abi/query_fixtures.py`.
Full logical integrity requires the engine's checker callback; public connection
pin orchestration and compaction remain unfinished.



## Distribution and completion evidence (all unresolved)

- Static/shared libraries, exact public header, independent external C and Goose
  consumers, sample inventory application and API-driven shell.
- CSV import/export, type-preserving JSON export and stable shell exit classes.
- Independent format/numeric/relational oracles; T01–T52 and F01–F12 expanded
  fixtures; I01–I16 executable invariants; complete transition/failure coverage.
- Deterministic volatile/durable VFS model; real interruption/locking tests;
  corruption fuzzing, reservation faults, cancellation, lifetime/resource churn.
- Debug/release, generated C/native sanitizers, Linux/macOS/Windows target matrix;
  unexecuted platform qualification must remain explicitly unverified.
- Million-row seeded generator, workload suite, raw baseline, logical checksums,
  memory/retained capacity, durability and peer-comparison settings.
- SQL/API/error/lifecycle/format/operations manuals; reproducible build and full
  verification commands; current-contract goldens and mismatch preservation.
- Complete integrated inventory scenario in section 28; requirement-to-current-
  code/test evidence audit before declaring completion.

## Research decisions

- Bounds-before-operation integer arithmetic: [CERT INT32-C](https://cmu-sei.github.io/secure-coding-standards/sei-cert-c-coding-standard/rules/integers-int/int32-c/).
  O(1) time/space, no allocation; never invoke a potentially overflowing native
  signed operation before establishing its representability.
- Flat reusable slots with intrusive free links: pinned Goose root ownership
  rules. Release and slot reuse are O(1), allocation-free; current foundation
  token lookup is O(retained slots). Shared capacity accounting and retained
  grants live in the broker/slab layer; public lifecycle integration is pending.
- Single-pass maximal-munch lexical scanning: [Crafting Interpreters, Scanning](https://www.craftinginterpreters.com/scanning.html).
  O(input bytes) time and O(tokens) space, source-backed byte spans; strict UTF-8
  validation precedes tokenization. Keyword/name binding belongs to the parser.
- Shared variable-parameter inference follows PostgreSQL's
  [parse_param.c](https://github.com/postgres/postgres/blob/master/src/backend/parser/parse_param.c):
  contextual constraints precede final consistency checks. Derived relational
  operands participate in the existing bounded fixed point rather than running
  independent scalar inference.
- Parameter CAST defaults follow [GHC's deferred type defaulting](https://ghc.gitlab.haskell.org/ghc/doc/users_guide/exts/type_defaulting.html):
  solve hard contexts first, then collect fallback hints without publishing
  transient node types. A unique hint may determine an otherwise unknown input;
  differing hints fail TYPE unless a hard context determines the input.
  Compiler-generated conversions are not source hints. The bounded propagation
  costs O(passes × visited expression nodes), with O(parameters) hint metadata.
- Grouped fingerprint probing: [Abseil Swiss tables](https://abseil.io/about/design/swisstables).
  Expected O(1) lookup, worst O(capacity); actual-work resizing has expected
  O(old capacity + entries), O(1) auxiliary space besides admitted destination.
- Arrow conversion: [Arrow columnar format 1.5](https://arrow.apache.org/docs/format/Columnar.html)
  and [C Data Interface](https://arrow.apache.org/docs/format/CDataInterface.html).
  Two linear Goose passes, O(cells + payload bytes), caller-owned O(columns)
  metadata; native code owns only copied already-converted exports and releases.
- Recursive scalar dispatch follows the pinned
  [Goose ownership/recursion specification](https://github.com/aardappel/goose/blob/495f9e6235170f53309c60dabf46b9fe31e6704f/docs/goose_spec.md).
  The single interpreter passes borrowed operands down to nonrecursive register
  writers and returns register-only completion metadata to recursive relational
  callers. Dispatch uses O(executed instructions + reached resolver work) time
  and O(1) temporary space beyond caller-owned registers/arenas. Both scalar and
  deferred-expression debug unit fixtures and the parsed-SQL fixture pass.
  Public SQL C ABI and mutation orchestration remain unresolved.
- Relocatable VM workspaces follow the reference-invalidation rule of
  [vector growth](https://en.cppreference.com/cpp/container/vector/reserve):
  after a deferred resolver can recursively grow storage, reacquire register and
  defined-bit spans before continuing the outer VM. Immutable program metadata
  remains plan-owned. This adds O(1) work per reached deferred input, with no
  allocation or register copying; ordinary scalar callers use stable spans.

### Additional checked integration paths

- Indexed source execution passes `make check-source` in debug and optimized
  builds, including expression/partial/composite bounds and typed rebinding.
  `make check-prepare` also passes after extending source/scalar inference.
- Shared scalar execution and source-then-expression provider replay pass both
  builds of `tests/unit/query_expression.goose`; schema-expression lowering passes
  both builds of `tests/unit/schema_lower.goose`. Both are registered unit paths.
- `tests/unit/engine_runtime.goose` passes debug and optimized startup/shutdown,
  live-connection/token BUSY preflight, runtime-limit failure unwind, stale
  initialization rejection and retained global-root accounting. These are private
  owner-lifecycle checks, not a completed public SQL runtime or C ABI.
- Physical mutation fixtures pass debug and optimized executions
  (`build/tests/mutations_debug`, `build/tests/mutations`): typed frontend,
  default/STORED/VIRTUAL evaluation, real table/index changes, RETURNING,
  generated actions and deferred repair. Row lookup/delete reuse the canonical
  numeric-cell probe, including NULL overflow and nonzero layout fields.
  Trigger VM inputs use the complete typed input schema, not an assumed
  one-column binder implementation.
- Raw compaction fixtures pass debug and optimized executions
  (`build/tests/compaction_debug`, `build/tests/compaction`), and native private
  fd scenarios pass `python3 tests/abi/query_fixtures.py` for
  `build/tests/compaction_native_debug` and `build/tests/compaction_native`.
  These prove actual row/overflow/layout/index equivalence and FULL rejection of
  copied logical corruption. Verification consumes the original shared I/O
  budget and restores cancellation masking. Native durable publication remains
  unqualified (`qualified_durable=0`); these are not published-database proofs.
- Initial creation passes `python3 tests/abi/database_create.py` against both
  `build/tests/database_create_debug` and `build/tests/database_create_release`.
  The decoder independently checks CRC32C, the current registry, UUID,
  sequence-zero state and empty catalog. Model cases cover namespace locking,
  no-replace publication, uncertain outcomes, inspection and before/after
  fault boundaries. Native debug/optimized gates retain qualification zero and
  prove no filesystem effects; they do not certify durable publication.
- A temporary 1,000-cycle real memory-database/pool probe passed stale-handle
  rejection, interrupted cache growth, retained-memory stabilization and
  shutdown BUSY preflight. Its source was removed after verification; public
  connection orchestration is a separate integration still in progress.
- Connection lifecycle and native ownership checks pass debug and optimized
  builds with `make -j2 check-engine check-pager check-connection check-backup
  check-prepare check-source check-create check-compaction-native`. This includes
  actual memory/native-readonly opens, cancellation/deadlines, stale handles,
  retained-capacity churn and retryable account cleanup after pool release.
  `make -j2 check-engine` also passes after integrating the persistent DDL,
  mutation, statement-state and table-descriptor pool roots. These private
  lifecycle kernels do not yet constitute the public SQL statement/C API.
- The detached DDL store passes `build/tests/ddl_store_debug`: original parser
  and blueprint owners die before real materialization/publication; stale
  handles, interrupted admission and 1,000-cycle capacity reuse are checked.
- Stored-blueprint physical DDL passes `build/tests/engine_ddl_debug` after
  original compiler owners die: expression/partial/INCLUDE indexes, generated
  backfill, 5,000-byte overflow payloads, ALTER, atomic constraint/backing-index
  retirement, dependent-FK rejection, cancellation and statement rollback.
- Native byte interval checks use ordered start-address subtraction, avoiding
  overflowing end addresses ([CERT INT30-C](https://cmu-sei.github.io/secure-coding-standards/sei-cert-c-coding-standard/rules/integers-int/int30-c)).
  On the supported flat 64-bit ABIs this is O(1) time/storage, not a scan of the
  entire output arena on every VM input. The real DDL fixture now completes with
  the unchanged default 100-million-unit work bound. `build/abi/host-goose`,
  `goose run tests/unit/expression.goose --debug` and
  `goose run tests/unit/expression_resolved.goose --debug` pass. Interval tests
  cover partial overlap, containment, adjacency, reverse order and empty input.
  An incidental assertion that 150 units must fail was removed, not repinned;
  zero-budget, bounded-backedge, cancellation and output-capacity tests remain.
- `build/tests/engine_connection_debug` passes after transaction-pool lifecycle
  integration, including cleanup-only retired active overlays and their real
  transaction ledgers. This is not native COMMIT_UNKNOWN qualification evidence.
- A temporary common-statement owner probe passed token allocation, connection
  BUSY preflight, consumed-budget preservation, reset, finalization and stale
  rejection; its source was removed. Preparation/step/public C ABI integration
  remains separate from this lifecycle proof.
- The production transaction coordinator passes
  `make build/tests/engine_transaction_debug`,
  `build/tests/engine_transaction_debug`, and
  `python3 tests/abi/query_fixtures.py build/tests/engine_transaction_debug`.
  Evidence includes real undo, duplicate savepoint names, schema-epoch restore,
  deferred-FK repair, bounded work, read-only operation and retained reuse.
- Recursive expression execution passes
  `./build/tools/goose-pinned/goose run tests/unit/expression_resolved.goose --debug`
  with independently borrowed instruction/type/constant spans. Younger metadata
  no longer weakens the lifetime of globally pinned literal bytes; the regression
  checks zero-copy byte identity and register relocation through recursive reads.
- `statement_metrics.goose` and `statement_observation.goose` pass in debug mode.
  Statement peaks use allocation-event deltas, not a connection-wide high-water
  value mislabeled as an individual statement's workspace. Tracking is O(1)
  time/storage, includes admitted overlap and reused capacity, and isolates
  interleaved/nested statement scopes. These are conservative broker capacities,
  not RSS ([jemalloc counter precedent](https://jemalloc.net/jemalloc.3.html)).
- `make -f validation/native/native.mk native-interrupt-tools` builds both real
  POSIX interception tools with `-Wall -Wextra -Werror`. The subsequent probe
  campaign passed 116 cases: seven baseline operations, before/after mutation
  and first-reopen cuts, plus two post-success sync-EIO cases.
  `build/evidence/native-probe-1794822230351848745/evidence.json` records the run;
  `make check-native-interrupt` creates fresh, exclusive evidence.
  This proves the primitive/interposer workflow only: SQL recovery, emulated
  power-loss and hardware durability qualification are explicitly not claimed,
  and no native qualification bit changed.
- `make build/tests/engine_statement_debug && build/tests/engine_statement_debug`
  passes the unified SQL prepare/bind/step/reset/finalize path, committed
  RETURNING, reader blocking, duplicate savepoints, batch-mode guards, EXPLAIN,
  ANALYZE and schema-epoch diagnostics. Full trigger/cascade and independent
  frontend acceptance remain separate from this proof.
- `./build/tools/goose-pinned/goose run tests/unit/catalog.goose --debug`
  and `./build/tools/goose-pinned/goose run tests/unit/generated_row.goose --debug`
  pass after structured validation diagnostics: generated-column cycles report
  their stable portable subcode and catalog object, rather than an untyped
  constraint failure.
- The same transaction commands above pass with the distinct
  `STATEMENT_ROLLED_BACK` effect for failed explicit-transaction statements.
  The regression preserves prior uncommitted changes while undoing only the
  failed statement; deferred-COMMIT rejection still reports `TRANSACTION_OPEN`.
  `./build/tools/goose-pinned/goose run tests/unit/mutations.goose --debug`
  also passes portable constraint diagnostics and directly owned numeric-region
  workspace growth/reuse/interrupted-admission checks. Full trigger/cascade
  execution acceptance remains separate from those workspace checks.
- `make public && make check-public` passes all six independent consumers with
  both static and shared linkage: basic boundary, host/provider/bounded Arrow,
  native-thread cancellation, administration, execute-many and trace/counters.
  Multirow scalar requests now use their direct expression span, not unrelated
  ID-directory entries; nonnull SELECT columns retain nullability end to end.
- The emulated-device campaign passes 200 real KVM guest power-cut/reopen cases:
  `python3 validation/native/powercut.py --guest build/tools/native-vm-image-1794823001 --output build/evidence/vm-matrix-1794823002`.
  Its evidence records 14 mutation boundaries and one interrupted-recovery
  generation. Ten deterministic NBD cases and a real ELF-loader-alias regression
  also pass. Scope is Linux/ext4 on a flush-honoring **emulated** block device,
  not physical hardware or native SQL qualification; native flags remain zero.
- `bench/dataset.py` generates and verifies one-million-row uniform and Zipf-like
  datasets in `build/evidence/dataset-{uniform,zipf}-1794823008`. Published CSVs
  include explicit dependency load order, canonical `0x` BLOB hex, schema,
  seed/tool identity, file hashes and typed logical SHA-256. The sampler uses
  bounded integer rejection over
  logarithmic buckets ([PRNG precedent](https://docs.python.org/3/library/random.html)):
  expected O(rows + bytes) time, O(maximum row bytes) scratch.
  A separate SQLite relationship oracle passed foreign keys, exact-cent order
  totals, movement balance and full integrity for all one million uniform rows.
  This is dataset validation, **not** measured engine benchmark evidence.
- `make all` builds the SDK, shell, independent C inventory/report programs and
  standalone Goose report. `make check-inventory-memory` passes the separately
  copied SDK consumer project, transaction-effect scenarios, providers and Arrow.
- Explicit invocation of the existing shell `splitter`, `interchange` and
  `csv_failures` fixtures passes in memory mode. The complete shell fixture still
  fails at native database creation: this backend reports zero durability
  qualification. Native transaction/administration cases were not skipped or
  declared passing. The fixture's reserved `FIRST` alias is now quoted, and its
  differing-precision decimal literal uses the explicit CAST required by §10.
- `python3 validation/model/sql_differential.py --output build/evidence/sql-differential-1794823006`
  passes 104 independent typed SQL comparisons against SQLite over four seeds:
  three-valued predicates, joins, aggregates, set operations, windows, correlated
  subqueries and recursive CTEs. The bounded shared integer/text/boolean subset,
  boolean adaptation and excluded dialect-specific column labels are explicit.
  This is semantic evidence, not throughput or native-durability evidence.

### Optimized and independent verification continuation

- `make check-release check-sql-kernels` passes the complete optimized unit
  targets and SQL kernels in both debug and optimized modes.
- `make check-abi check-native check-model check-registry` passes Linux native
  primitive/ABI checks, metadata admission, the independent model corpus and
  the 22,642-byte canonical registry comparison. These are not physical-device
  durability certification.
- `make check-goose-native check-query check-prepare check-source` passes the
  bridge/I/O/spill, query, prepare and source execution targets in their declared
  build modes.
- The new statement metric and recovery unit commands and `build/abi/goose-io`
  pass actual-transfer, synchronization/journal accounting and cancellation
  checks. Public many-execution verification exposed counter retrieval after
  reset attempting to spend an uninitialized work budget; retrieval now uses
  the existing one-time statement budget initializer. The corrected SDK passes
  all six independent consumers with both static and shared linking at `-O2`;
  the strict native C benchmark driver build also passes.
- Three-sample, 1,000-row-dataset DuckDB 1.4.2 and H2 2.3.232 memory peer smoke
  runs each return the same 100 ordered join rows and typed checksum as the
  independent SQLite oracle. These are adapter checks, not million-row or
  native-C throughput results; wrapper/JVM scope remains separately labelled.

### Indexed mutation and benchmark integration

- The real 1,000-row C-driver load originally exhausted its unchanged ten-billion
  work-unit budget while revalidating whole FK indexes after each row. Immediate
  mutation validation now journals relevant changed encoded keys and uses final
  exact-key/RowId and UNIQUE/FK probes. Deferred and DDL existing-data validation
  retain their full validators. Debug mutation fixtures cover swaps, replacement
  parents, self-FKs, obsolete entries, composite/differing-direction keys,
  unrelated-row scaling and journal spilling; the corrected public SDK passes
  all twelve static/shared consumers at `-O2`.
- `make check-integrity check-pager check-connection check-backup
  check-arrow-consumers check-create check-compaction-native` passes after scoped
  validation reuse. Warmed RAM pages still detect direct corruption; native
  immutable cache images can retain validation, with identity/invalidation
  checks. This is not production native durability qualification.
- The four-backend `scan.integer` smoke campaign at
  `build/evidence/benchmark-matrix-smoke-1794823012` passes four cases against the
  independent typed oracle. The complete small-scale C corpus records 156
  passes and 24 failures, not a full-matrix pass. Subsequent corrected recursive
  cases pass six Goose/SQLite cases at
  `build/evidence/benchmark-recursive-smoke-1794823015`: the contract requires
  UNION ALL and one recursive reference, not implicit cycle deduplication.
- Actual work exhaustion now carries the existing portable WORK subcode before
  cleanup. Unsupported reopen/publication cases are admitted or rejected before
  expensive benchmark setup, rather than timing out building an unusable case.
- The 24-column/9,000-byte-default schema fixture exposed an oversized single
  work step in the DDL bump arena; charging actual bounded zeroing steps fixes
  it without increasing a budget. The corrected schema preparation fixture
  passes, including rollback epoch invalidation and explicit reprepare.
- Actual administration and relational EXPLAIN fixtures pass after distinguishing
  scalar-only DML VM plans from relational-root plans. Scalar-only writes report
  a null relational root, not a fabricated operator or an execution.
- `make check-bench-recovery` passes independently checked journal CRC/SHA,
  padding/images, torn-state undo, nonzero committed sequence, wrong-undo
  rejection, sequence exhaustion and exclusive output checks. The C driver
  constructs these fixtures outside timing and verifies state plus journal
  cleanup after recovery. Public native replay remains blocked by qualification.
- Million-row admission is still under verification. Its first run exposed
  oversized mutation snapshot copy work steps; the existing bounded copy helper
  now handles them, with a passing 5,000-byte INSERT/UPDATE/DELETE RETURNING
  regression. A subsequent run exposed missing prepared-statement reset between
  completed CSV batch executions. `make check-shell-csv` now proves whole-file
  rollback, per-batch commits and preservation of prior committed rows across
  those resets. The whole-file transaction/dirty-page quota is not reset and no
  failed batch receives a larger budget.

### Cross-target native adapter compilation

- Zig 0.17.1 initially rejected `platform/windows/io.c`: the source overwrote
  its configured `_WIN32_WINNT`, and random-byte chunking used an unavailable
  `MAXULONG`. The adapter now preserves supported configured API targets,
  rejects targets below Windows 8, and uses standard `ULONG_MAX`.
- The exact commands in `docs/operations.md` compile/link the native registry
  and Windows adapter into `build/validation/windows/native.dll`, compile its
  explicit Windows 8 API configuration, and compile/link the macOS adapter into
  `build/validation/macos/libnative.dylib`, all with strict warnings as errors.
  These commands pass using actual cross-target headers/import libraries.
- Neither artifact has executed on its target OS. Full target SDK builds,
  real filesystem/locking/recovery tests and durability qualification remain
  unverified; capability flags are unchanged at zero.

### Current integrated engine acceptance

`TMPDIR="$PWD/build/tools/tmp" make check-engine` passes in debug and optimized
builds after the indexed constraint journal, bounded wide-row copies, schema
reserve and EXPLAIN fixes. This includes actual memory/native query sources,
transaction/deferred repair and savepoint state, parsed DML/schema preparation,
administration and unified statement lifecycle. It is not public native durable
commit qualification.

### Public shared-library boundary and loader admission

- The ABI audit found compiler/runtime and private adapter functions in the
  public shared library's dynamic symbol table. Public declarations now carry
  `GS_API`, and the SDK build uses hidden visibility plus the library-building
  macro. `tests/abi/public_exports.py` compares the actual symbol table with
  all current public declarations; missing or extra exports fail the build.
- `TMPDIR="$PWD/build/tools/tmp" make public check-public
  CFLAGS='-O2 -march=native -mtune=native'` passes: exactly 73 public exports,
  no private exports, and all twelve static/shared C consumers. This includes
  real SQL, callbacks/providers, detached Arrow release, cross-thread
  cancellation, administration, batch transactions and tracing.
- Million-row campaign `benchmark-million-admission-1794823018` is a recorded
  failure, not a passing baseline: customers/products/orders completed, then
  whole-table atomic order-line loading returned LIMIT at CSV row 294017.
  Its failure record does not identify the exhausted resource domain.
- Untimed benchmark construction now chooses fixed committed CSV batches from
  the outset and records that policy separately from measured transactions.
  It neither raises limits nor retries a failed batch with different settings.
  Whole-file atomic import remains unchanged. New small/full-scale admission
  campaigns are under verification; no million-row pass is claimed here.

### Independent production row/key comparisons

`TMPDIR="$PWD/build/tools/tmp" make check-model` now passes direct production
row/key comparisons as well as the prior foundation/page campaign. Test-only
exports construct typed scalars from a separate fixed-record input arena;
they do not decode an expected row and feed that result back to its writer.
The Python reference independently specifies expected bytes and scalar values.
The run covers 224 randomized rows (including bitmap boundaries and empty rows),
2,380 scalar/composite logical keys, PDF byte goldens and production truncated
row/key rejection. Projected values are checked independently of writer output.
The 512 row-ID suffix cases still use the reference; they are not claimed as
production tree-cell/suffix differential coverage. Other malformed reference
cases retain their separate scope. This is not full-engine/crash qualification.

The extended optimized codec run
`TMPDIR="$PWD/build/tools/tmp" make check-model
CFLAGS='-O2 -march=native -mtune=native'` also passes 1,023/1,024-field rows
and the actual tree-page separator writer/decoder: 226 production row cases,
2,380 production logical-key cases and 512 production row-ID suffix cases.
Expected separator bytes come from the independent Python codec, and an
independently constructed internal-cell envelope checks decoded row IDs and
logical-prefix lengths. This supersedes the earlier reference-only suffix scope.

The subsequent optimized model run also passes production malformed directory,
fixed-width/domain/UTF-8 scalar, escaped key, noncanonical DOUBLE key, zero-row-ID
separator and exact/oversized index-key checks, plus DECIMAL boundaries across
every supported precision and endpoint scale. Two independent-oracle mistakes
were corrected explicitly: §10 and `scalar.DOUBLE` require scalar zero
normalization (ordered keys still require exact canonical re-encoding), and
`row.codec` declares a reserved zero word, not negotiable row flags. Reserved
word violations remain rejected as CORRUPT. No production check or numerical
budget was relaxed.

### Cross-target shared SDK boundary

Complete x86-64 Windows and Darwin core/boundary libraries link with the current
public header annotations. Actual PE exports and the LLVM-linked Mach-O export
trie match all 73 documented functions. Darwin's install name is
`@rpath/libgoossql.dylib`; its build recipe generates an exact header-derived
export list. `build/validation/cross-sdk-evidence.json` records artifact hashes,
tool versions, earlier linker failures and unexecuted/unqualified target scope.
The Zig Mach-O linker omitted the supplied export-list option; `ld64.lld` with
`-Z` and actual Darwin stubs provides the checked artifact. Neither cross target
has executed, and generated-code Clang alignment/parentheses warnings remain
visible. No durable capability is enabled by this linkage evidence.

### Append-density investigation

The full fixed-batch million-row campaign
`benchmark-million-admission-1794823020` completed customers, products, orders
and all 449,000 order lines, then failed the stock-movement batch commit with
LIMIT. No exhausted domain was captured in that earlier record. The benchmark
now records a separately categorized, post-cleanup `failure_memory` observation;
a deliberate public-SQL RANGE failure preserves its primary error and records
actual memory data in `admission-failure-1794823021.jsonl`.

A candidate rightmost-leaf append split targets 90% left occupancy instead of
leaving completed ascending-key pages half full; other splits retain byte
balance. It uses the incoming cell and preserves both-page/nonempty bounds,
O(slots) work and O(1) auxiliary space. The algorithm rationale is
[PostgreSQL's split-location discussion](https://doxygen.postgresql.org/nbtsplitloc_8c_source.html)
and specification §16, not a raised quota.

Debug/optimized page-kernel and private-storage transaction/ordered-map checks
pass, followed by the independent codec campaign. The storage fixture now uses
1,024 rather than 512 sorted rows to continue forcing a parent split; its
three-level-tree assertion and rollback/cursor checks remain intact. The
candidate still requires dependent integration checks and relevant measured
packing/admission improvement before acceptance.
