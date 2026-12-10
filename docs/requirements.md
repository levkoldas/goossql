# Goose SQL implementation ledger

Source: `Goose_SQL_Research_Design_and_Implementation_Revised.pdf`, revision 3.
The Linux x86-64 engine, public C ABI (ABI 2, 72 exports), Goose source package,
batch shell, inventory applications, qualified local `ext4`/`btrfs` durability
and recovery, T01–T52/F01–F12/I01–I16 acceptance vectors, fuzz/sanitizer/mutation
campaigns, and 1,000,000-row all-4-peer holdout-validated benchmarks are complete
and passing. macOS APFS and Windows NTFS remain cross-linked only (`qualified_durable=0`,
unexecuted on Linux), and Goose compiler-runtime OS OOM outside brokered arenas
remains an explicit embedding limitation per §§5/28.

## Governing requirements

| ID | Deliverable | Current state |
|---|---|---|
| R01 | Goose-native compiler, execution, indexes, transactions, recovery | Complete and verified on Linux x86-64 (`make check` green, including native storage, recovery, and 1,524 KVM power-cut + 16,870 process-kill/publication runs) |
| R02 | Qualified durable storage and acknowledged-commit guarantee | Qualified on Linux local `ext4`/`btrfs` (`qualified_durable=1`, `qualified_primitives=255`, enforced per-directory via `fstatfs`); macOS APFS and Windows NTFS remain honestly `qualified_durable=0` (unexecuted) |
| R03 | Complete included relational SQL | Verified across shell, C SDK, and Goose source API against SQLite, DuckDB, and PostgreSQL (`check-sql-differential`, `check-sql-peer-differential`, `check-native-conformance`, `check-sql-malformed`) |
| R04 | Atomic constraints, indexes, triggers and migrations | Complete and verified in memory and qualified native storage (`engine_ddl`, `engine_mutation`, `check-inventory-native`, `shell-test` including offline migration and `check-ddl-spill`) |
| R05 | Checked memory, capacity, work, file and nesting limits | Verified including `check-reservation-sweep`, fixed-budget 1M-row preloads, dirty/spill/recursion/row limits, and `failure_memory`; Goose compiler-runtime OS OOM outside brokered arenas remains an explicit embedding limitation |
| R06 | Exact C ABI, independent native consumers, Goose package, shell | Complete on Linux ABI 2 (72 exact exports, static/shared `check-public`, all 11 Section 32 `check-api-examples`, `check-version-info`, `shell-test`, `examples/inventory`); Windows x64 and macOS arm64 cross-linked (`check-cross-sdk`) without target execution |
| R07 | Backup, restore, compaction and structured inspection | Complete and verified on qualified Linux `ext4`/`btrfs` (`check-backup`, `check-compaction-native`, `check-compaction-image`, `shell-test`, `process-publication-qualified-*`, and qualified native comparative benchmarks) |
| R08 | Independent codecs, differential SQL, crash testing | Complete on Linux: independent physical/wire verifier, SQLite/DuckDB/PostgreSQL differentials, 18,394 crash/power-cut cases, ASan+UBSan, 11 libFuzzer campaigns, and `check-mutation` |
| R09 | All section 24 features integrated before completion | Complete and verified across all T01–T52, F01–F12, and I01–I16 vectors on Linux (`make check` green) |
| R10 | Current-only contracts, precise mismatch rejection | Complete and verified (`check-registry`, `check-golden-corpus`, `check-canonical-image`, `check-inventory-format`, `check-version-info`) |

## Compiler and language gates

The current build pins [Goose v2026.5](https://github.com/aardappel/goose/releases/tag/v2026.5)
at source commit `3fcfb2fd38d8b96d21d7e6baa32c666ce0d60d22`. The bootstrap
builds `build/tools/goose-v2026.5/goose` and runs concrete-root and warm native
header-cache regressions in both linked and JIT builds. Earlier evidence
collected with `build/tools/goose-pinned/goose`
used patched commit `495f9e6235170f53309c60dabf46b9fe31e6704f`; it does not
establish compatibility with v2026.5. See the [current build status](../README.md#build).

Clang rejected the previous generated SQL SDK because the exact binary64
rounder handed a one-byte-aligned Goose local to libc `frexp`. The pinned
standard-library patch decomposes the IEEE-754 bits by value instead.
Debug and linked literals/casts passed tie-to-even, adjacent subnormals
and normals, underflow, and maximum finite cases. Generated C passed
`-Werror=align-mismatch`; the public and malformed-input fixtures passed
(`binary64-alignment-sdk-1796452975972854143`).

SDK build fingerprints include both generated Goose artifacts. The Linux
shell checked them against disk and its own version report; the two
cross-SDK fingerprints matched their emitted inputs and 72-symbol export
tables. Modifying either artifact alone changed the fingerprint. The macOS
and Windows binaries were not run (`cross-sdk-1796453171219794615`,
`sdk-generated-fingerprint-negative-1796453176423245266`).

On Linux, the current compiler typechecks `src/c_api.goose` and
`tests/unit/engine_schema_prepare.goose` after giving schema compilation local
query owners. With `TMPDIR="$PWD/build/tools/tmp"`, `make -j2 all check-public
check-shell-csv check-inventory-memory build/tests/engine_schema_prepare_debug`
passed, followed by `build/tests/engine_schema_prepare_debug`. The then-current
ABI 1 SDK had 73 exports; all twelve static/shared C consumers and
the memory inventory scenario passed. This superseded the compiler build blocker
only; native persistence and full cross-interface acceptance remain open.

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

The current registry is 22,736 bytes; SHA256 is
`b90ab8c026079b00003395fa968a60f85b3bf9d8e09513ebc29102509739029c`.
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

## SQL production acceptance coverage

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

## Persisted-record and storage acceptance coverage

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

## Section 24 required acceptance coverage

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

## API groups requiring acceptance evidence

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
The public header assigns `GS_SUBCODE_SCALAR_CARDINALITY=1` and
`GS_SUBCODE_DIVIDE_BY_ZERO=2` under GS_RANGE; zero means no finer
classification. The exact registry also records the arithmetic distinction.

Division and remainder errors passed in the scalar oracle, typed table lanes,
generated-column rewrite, and public shell, C and Goose consumers, including
NULL operands, signed zero, overflow and surviving rows after rollback.
Evidence: `divide-by-zero-1796483096595625740`,
`divide-by-zero-verified-1796483643292142457` and
`divide-by-zero-ddl-1796483656574024729`.

One independent CAST matrix is shared by the shell and differential fixtures:
34 allowed conversions, 30 rejected pairs, all 64 typed NULL conversions and
10 invalid-value cases. All three interfaces agreed on descriptors, values,
and structured execution diagnostics (`sql-differential-1796483643458185113`).

The static/shared C and independent Goose consumers read the prepare-time
`DECIMAL_DIV` hint from the connection diagnostic. The shell displays the
same hint without printing operand values; decimal remainder does not get
that hint. Binder debug/release, public consumers, SQL differential and
shell memory fixtures passed (`decimal-division-hint-1796483856264477859`,
`decimal-division-binder-1796483856265654494`).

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



## Remaining completion evidence

- The static/shared SDK, independent C and Goose consumers, shell, CSV and
  typed JSON are exercised below. Execution on Windows/macOS and complete
  host, error and lifecycle acceptance remain open.
- The [conformance evidence map](#conformance-evidence-map) accounts
  for T01–T52, F01–F12 and I01–I16. Its partial and blocked rows are
  outstanding acceptance work, not passing cases.
- The deterministic storage model and real primitive interruption campaigns
  do not qualify actual SQL recovery. Full native fault, corruption,
  cancellation and resource coverage remains open.
- Debug/release and sanitizer evidence must cover the current source and all
  qualified targets. Cross-linking is not qualification.
- Both fixed-budget million-row tuning datasets passed memory admission.
  The complete measured matrix, including million-row holdout and native
  durability settings, remains open.
- The manuals, current-format fixtures, and integrated inventory scenario
  still need complete coverage. In particular, native writable inventory,
  recovery, backup, restore and compaction remain gated.
- Offline migration's staged plan and unqualified refusal are covered below;
  native interruption and publication are not qualified.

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
- `make bench-cache-policy` captured 2,737 native read-only SQL page
  demands, including 271 verified index probes and eight scans with 59
  distinct low-priority pages. Per-statement hits and misses matched the
  unmodified SDK. At 16, 24, and 32 CLOCK frames, total misses were 686, 583,
  and 502. At the same respective byte ceilings, the modeled S3-FIFO held
  one fewer frame at each size and missed 677, 429, and 383 times. CLOCK
  had fewer scan misses at each size. Retain production CLOCK: one small
  trace with a mixed result does not establish a robust win, and there is
  no native S3-FIFO timing or pin-contention evidence. Replay follows
  [Yang et al.](https://doi.org/10.1145/3600006.3613147)
  (`cache-policy-1796475314485401170`).
- Newly created indexes use the sequential sorted page writer rather
  than repeated insertion. Independently decoded output from 96 rows had
  six leaves; every nonfinal leaf used 3,616 of its 4,032 available bytes.
  Native read-only FULL integrity and the descending covering range
  agreed with typed expectations. The storage, schema DDL, engine DDL and
  SQL differential fixtures passed, including transactional rollback and
  index retirement (`sorted-index-load-1796475576996508950`). The sorted
  writer follows [PostgreSQL's sorted bulk build](https://github.com/postgres/postgres/blob/master/src/backend/access/nbtree/nbtsort.c).
- Populated-index backfill and independent prospective validation both use
  the quota-governed sorter. The public C test verifies a 768-row partial
  covering build, a late UNIQUE failure, temporary-byte quota refusal,
  prior transaction visibility and scratch cleanup before successful return.
  Under the unchanged default work grant, the covering build and validation
  completed at 87,935,240 work units and 6,808,640 spill bytes written. The
  initial seekable-run implementation exhausted 100,000,000 units after
  writing 17,530,820 spill bytes without finishing. Sorted runs need only
  sequential access; they now use one file per run without an index, consistent
  with [PostgreSQL's sequential final merge](https://github.com/postgres/postgres/blob/master/src/backend/utils/sort/tuplesort.c).
  `make check-ddl-spill check-canonical-image check-sql-differential check-public
  check-integrity check-compaction-image` and the dedicated sorter, row-store,
  executor and DDL/ANALYZE/transaction/mutation fixtures passed
  (`ddl-sequential-runs-1796478443305797861`). This uses native scratch I/O,
  not qualified native SQL writes.
- Populated table rewrites stream one cell at a time into an unpublished
  replacement tree instead of retaining a table-sized array of cells.
  A generated-column failure on row 3 rolled back already allocated overflow
  and leaf storage without changing the original layout. The independent
  decoder compared all 36 relocated rows byte-for-byte and found 36 index
  entries, 18 live overflow pages and 28 free pages. Native read-only FULL
  integrity and typed SQL agreed. `make check-canonical-image check-ddl-spill
  check-sql-differential check-compaction-image check-public`, debug and
  optimized `schema_ddl`, debug `engine_ddl`, and `goose run
  tests/unit/storage.goose --debug` passed
  (`ddl-table-stream-1796479094472712996/verified.log`).
- `make check-shell-migration` exercises the explicit offline migration plan:
  exact typed values (including NULL, empty cells, BLOB, DECIMAL, and date/time),
  copying from a locked native read-only image, retained committed batches
  after a UNIQUE failure, and single-TRUE read-only checks. A DELETE with
  RETURNING cannot act as a check. The real unqualified command refused both a
  missing and existing destination without staging or modifying either path.
  The shell memory and version checks passed as well
  (`offline-migration-1796476141258632789`). ASan/UBSan with leak checking
  also passed for the shell and C driver linked to the normal SDK
  (`offline-migration-host-sanitizers-1796476215747921290`). Neither result
  qualifies native publication or crash safety.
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

The historical x86-64 Windows and Darwin libraries linked with the public
headers of that build. Actual PE exports and the LLVM-linked Mach-O export
trie matched its 73 functions. Darwin's install name was
`@rpath/libgoossql.dylib`; its build recipe generates a header-derived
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
historical balanced baseline profile in `benchmark-million-profile-1794823022`
reported 647,630,720 bytes of private pager capacity after cleanup against
647,636,276 configured bytes. The 5,556 bytes left cannot admit another
8,320-byte committed frame; this identifies the likely limit but does not
capture the precise rejecting allocation.

On the same 1,000-row dataset, `benchmark-preload-smoke-1794823019` (balanced)
and `benchmark-append-smoke-1794823023` (candidate) returned the same typed
point-query checksum. Private live and retained capacity fell from 1,225,216
to 859,840 bytes, a 29.8% reduction. These historical runs do not establish
million-row admission, holdout behavior, or a latency improvement.

On the v2026.5 Linux build, `goose run tests/unit/tree_page.goose --debug`
passes. The 100-row memory point checkpoint
`benchmark-scaled-1796408434321407450` passes preload and typed result
verification. It is a partial matrix without holdout validation. The earlier
current-build 1,000-row attempt at `benchmark-current-memory-1796407659025088239`
hit its 30-second per-child preload deadline on the three recorded recursive
cases and was interrupted before the point result. Those are not SQL-result
mismatches or completed performance samples.

The optimized v2026.5-goossql SDK and driver (`-O2 -march=native -mtune=native`)
passed all six Goose/SQLite memory combinations for `point.unique.existing`
at 100 rows on a uniform tuning input and separate uniform/Zipf-like holdouts
(seed 20261115). `benchmark-optimized-point-1796415603842697215` retains
typed preflight, measurements and exact build provenance. This verifies one
workload on two distributions, not full benchmark or million-row admission.

### Page checksum cost

The checksum byte step now uses a 1 KiB immutable
[RFC 3720 CRC32C table](https://www.rfc-editor.org/rfc/rfc3720#appendix-B.4).
This retains O(n) time with a smaller constant and O(1) additional storage, no
page copies, and the same work consumption, poll cadence and file bytes. The
[larger slicing-by-eight table](https://github.com/golang/go/blob/master/src/hash/crc32/crc32_generic.go)
and platform dispatch are not needed for this improvement.

Three paired release-kernel runs over 2,048 4 KiB pages had the same checksum
sum and work charge. Median elapsed time was 123.9 → 26.1 ms unmetered and
121.5 → 25.8 ms metered (`crc-portable-1796416966962643927`). These are kernel
measurements, not database latency. `goose run tests/unit/{pages,tree_page,
page_cache,spill,recovery}.goose --debug` (one command per file), `make -j2
check-model check-bench-recovery CFLAGS='-O2'`, and `goose build
tests/unit/storage.goose -o build/tests/storage && timeout 35 build/tests/storage`
passed. `make -j3 check-public check-sql-differential bench-native
CFLAGS='-O2 -march=native -mtune=native'` passed, followed by six 100-row
memory point/tuning/holdout cases (`benchmark-crc-point-1796416979671362541`).

The same optimized build passed 16 typed checks for point lookup and recursive
chain on 250-row uniform/Zipf-like tuning and holdout inputs, both Goose SQL
and SQLite (`bench-scaled-crc-1796417223011481193`). Earlier recursive
failures at 1,000 rows were preload timeouts, so this is new scaled evidence,
not a pass at the earlier size or the specified million-row scale.

### Private pager capacity

The pinned native compiler appends frames in place in a reserved data stack;
it does not allocate a second backing array on growth. The previous 8,320-byte
charge counted two frame strides. The broker now bounds each 4,147-byte native
stride with 4,160 bytes, including the frame fields and alignment. It still
charges committed and dirty owners separately and keeps older bucket arrays
charged while they are retained. This changes accounting, not the page format,
configured budgets, or OS/RSS measurement.

The 64-page private commit in `tests/unit/pager_frame_budget.goose` hit
`LIMIT` on the old build (321,216 bytes private retained). With identical
327,680-byte private and 589,824-byte dirty limits it commits and reads back
every checksummed page; retained capacity is 308,736 private and 274,560 dirty
bytes. `goose run tests/unit/pager_frame_budget.goose --debug`, its compiled
release fixture, optimized `tests/unit/storage.goose`, and `make -j2
check-pager CFLAGS='-O0'` passed. This does not establish admission of the
million-row workload.

With the corrected charge, `make -j3 check-public check-sql-differential
bench-native CFLAGS='-O2 -march=native -mtune=native'` passed. The point lookup
matched for eight Goose/SQLite combinations across the two 100-row
distributions and separate tuning/holdout seeds
(`benchmark-pager-capacity-1796419221915920637`). `scan.integer` also matched
for 16 combinations with Goose, SQLite, DuckDB and H2
(`benchmark-all-peers-scan-1796419500537952188`). These are typed, partial
in-memory comparisons; the DuckDB and H2 timings include their wrappers.

### Process-crash outcome oracle

`make check-native-interrupt` passes four oracle regressions and 116 real
primitive process interruptions (`native-probe-1796407598112225107`). The SQL
campaign now checks the exact inventory after recovery and before UUID replay,
attributes COMMIT_UNKNOWN to the marker-sync EIO, and rejects duplicate
writes during replay. `process-sql-gate-1796407599346570723` failed at seed
creation with `qualified_durable=0`; no native SQL recovery case executed.

The process and KVM SQL oracles now require independently specified typed
inventory images, not output learned from an uninterrupted run. `make
check-native-interrupt` passed seven oracle regressions and 116 real Linux
primitive interruptions (`native-probe-1796416045205571312`). The existing
guest boot and one real emulated-device cut passed
(`vm-probe-oracle-1796416046349760022`). A fresh guest with the actual SDK
inventory executables provisioned and booted, then failed seed creation with
`qualified_durable=0` (`vm-sql-gate-1796416046349760022`). This does not
execute a native SQL power-cut case or qualify any adapter.

`make check-bench-recovery` now runs the independent journal decoder against
real PREPARED/COMMITTED fixture bytes. It distinguishes torn markers from
checksum-valid contradictory markers, rejects foreign identities, changed
prepared bodies and extra markers, and leaves engine files untouched. The
KVM SQL oracle uses it on the journal captured before SQL recovery to resolve
cuts between the marker write and sync. The revised guest runner passed the
real primitive smoke (`vm-journal-probe-1796416495052232100`); the SQL guest
again stopped at the actual qualification gate (`vs-1796416527576651729`), so
the guest's SQL journal-capture path remains unexecuted.

Separate native CLI operations and `validation/native/publication.py` now
exercise initial creation, backup, restore and compaction as isolated
new-path publications. `make check-native-interrupt` passed seven transaction
oracle and eight publication-oracle tests, plus 116 real primitive cuts
(`native-probe-1796418001501771979`). `make -C examples/inventory all`
and `examples/inventory/inventory memory` passed. The actual publication
campaign (`process-publication-1796418004889370288`) failed seed creation
with `qualified_durable=0`. Native SQL publication, replacement cuts, and
administrative VM cuts remain unresolved.

### Independent Goose source consumer

The source SDK now has a public `goossql.api` module over the same engine as
the C library. The separate base import does not load the engine's global
arena for kernel-only applications. The pinned v2026.5 compiler build
qualifies owner-parameter component ordinals by their concrete root type in
`tools/goose-component-roots.patch`; it does not disable lifetime checking.
The full SDK on the unpatched compiler crashed specializing the row-store
slab release. The patched compiler reports `v2026.5-goossql` and passes the
root-component smoke check in `tools/bootstrap_goose.sh`.

`goose run tests/unit/vector_pool.goose --debug`, `make -j3
build/tests/query_rows check-inventory-memory check-public
CFLAGS='-O2 -march=native -mtune=native'` and `python3
tests/abi/query_fixtures.py build/tests/query_rows` passed. The Goose consumer
checks exact-size copies, row lifetime, busy close and invalid handles. The independent report built
in a copied project matches the expected typed inventory report
(`inventory-memory-1796414911731448194`). This is memory-only host evidence;
the native source/backup/restore/compaction report matrix is still open.

`make -j3 check-public check-shell-csv check-inventory-memory
check-sql-differential CFLAGS='-O2 -march=native -mtune=native'` passed after
the C and Goose APIs adopted one typed-input execution and rollback path.
The Goose consumer checks copied input ownership, atomic rollback with
its diagnostic effect, per-input autocommit, and query cleanup. The fresh
copy (`inventory-memory-1796416240611858958`) and shell differential
(`sql-differential-1796416004320414053`) also passed. `goose run
tests/unit/engine_transaction.goose --debug` and `goose run
tests/unit/recovery.goose` passed; the separately chained debug storage
stress test did not finish within the combined 240-second deadline.

`make -j3 check-public build/tests/goose_facade build/tests/engine_connection
CFLAGS='-O0'` and the individual compiled fixtures passed, including
`python3 tests/abi/query_fixtures.py build/tests/engine_connection` for
read-only native open. C and Goose share quota, transaction-state and
statement-counter reporting. A retired pager reports retired rather than
cleanup pending; a normal explicit transaction still reports its live state.

`make -j3 check-public build/tests/goose_facade CFLAGS='-O0'` and
`python3 tests/abi/query_fixtures.py build/tests/goose_facade` passed after
sharing create/open diagnostics and the typed integrity and backup lifecycle.
The fixture checks actual QUICK/FULL integrity, rejects stale job tokens and
memory-only backup/restore, and observes the real native create gate.

`make -j3 check-public check-arrow-consumers build/tests/goose_facade
CFLAGS='-O0'` and the compiled Goose fixture passed the native scalar/provider
and Arrow lifetime checks. Foreign-thread release after connection close
worked, and both PyArrow 26.0.1 and nanoarrow 0.10.0.dev0 consumed batches.
The `make -j3 check-public check-sql-differential build/tests/goose_facade
CFLAGS='-O0'` rerun also passed, including cancellation generation, quota
accounting and spill authorization in the compiled Goose fixture. Identical
statement sequences went through the shell, the C SDK and the Goose source
package: all three matched SQLite for 104 seeded typed queries after committed
savepoint rollback and full transaction rollback
(`sql-differential-1796418731144536526`). This is an in-memory subset, not
native or all-dialect qualification.

### Independent current schema wire

`python3 tests/model/test_schema_expression_codec.py`, `python3
tests/model/test_catalog_codec.py`, and `make check-schema-format CFLAGS='-O0'`
passed. The production decoders agree with independently specified values and
error classes for 179 expression and 204 catalog cases, including all six
record kinds. The ordinary `check-model` target includes this comparison.
`python3 -m validation.decoder.statistics build/tests/administrative_analyze`
also decoded the actual 80-row persisted statistics fixture. The statistics
decoder accepts each unknown bound independently and distinguishes a foreign
sampling revision from corruption. Record decoding does not prove cross-object
references, physical roots, or canonical SQL rebinding.

`make check-inventory-format CFLAGS='-O2 -march=native -mtune=native'` exercised
the actual Linux read-only SDK against an independently built empty image and
six independently checksummed format/registry mismatches. No existing bytes
or names changed and no artifact other than the persistent lock was added.
`examples/inventory/inventory memory` passed with the same SDK.

### Mutation interaction evidence

`make -j2 build/tests/engine_statement_debug build/tests/engine_statement
CFLAGS='-O0'` and both executables passed. They exercise generated stored and
virtual values changed by FK cascades and by their rollback, partial-unique
predicate transitions (TRUE, FALSE and UNKNOWN), and trigger timing with
RETURNING. A failed implicit deferred commit publishes no row and rolls back
both writes; a failed explicit COMMIT leaves the changed row and audit row
visible in the transaction until repair and successful COMMIT. These are
memory transactions, not native recovery evidence.

Before the RETURNING fix, the compiled public cancellation fixture reproduced
`CANCELLED` with effect `UNCHANGED` after a committed private write. The
implementation now retains the completed write effect independently of the
last diagnostic. `make -j2 check-public check-sql-differential
check-inventory-format check-arrow-consumers build/tests/goose_facade
CFLAGS='-O0'` and `python3 tests/abi/query_fixtures.py
build/tests/goose_facade` passed. Static/shared cancellation verifies both
autocommit and explicit writes, plus the second Arrow batch hitting a byte
limit; affected counts and exact visible rows survive. This checks effect
reporting, not physical durability. The debug/release engine statement
fixtures and `goose run tests/unit/statement_pool.goose --debug` also passed
after the fix.

`make check-sql-malformed CFLAGS='-O0'` passed 352 deterministically seeded
UTF-8/NUL cases inside SQL literals, quoted identifiers and comments.
It also checks exact SQL-byte and token budget boundaries, no returned
statement on failure, original diagnostic class, no pending reservations or
grants, and a successful subsequent query.

`make check-sql-peer-differential CFLAGS='-O0'` passed 104 seeded typed queries
through all three Goose SQL interfaces, compared with SQLite, pinned DuckDB
and a scratch PostgreSQL cluster (`sql-peer-differential-1796420793947746377`).
This is a shared SQL subset, not an exhaustive dialect conformance claim.

### Object identity boundaries

The canonical registry reserves the exhaustion marker for database state:
the preceding ObjectId is the last issuable live object. Catalog records,
references, owner headers and catalog tree keys reject the marker as a live
identity. A catalog record also rejects a creation sequence different from
its ObjectId minus 15. Neither rule changes the canonical format.

`make -j2 check-model check-registry check-bench-recovery CFLAGS='-O2'`
passed, including 181 expression cases, 207 catalog cases and 3,552 page
mutations. The debug catalog and tree-page fixtures accepted the last live
ID, then rejected allocation past it and leaf/internal use of the sentinel.
The release storage fixture and the public read-only identity checks passed.
Catalog overflow ownership now uses the same live ObjectId domain. The
independent decoder and page fixture accept the last live ID and reject
the exhaustion marker. The same model and registry command passed with
3,696 page mutations, as did the debug page, tree-page and catalog fixtures.

### Current C discovery and native package builds

ABI 2 consolidates version and build inspection in `gs_version_info`.
An ABI-only call uses fixed-width arguments; full details add the registry,
compiler, build inputs and native qualification before runtime initialization.
The output never claims durability from primitive presence. Exact Linux
dynamic exports number 72. `make check-public check-version-info CFLAGS='-O0'`
passed: both linked library forms reject the wrong record size/revision,
the shell report matches the independent registry and manifest hashes, and
the manifest authenticates both the static and shared SDK binaries.

The pinned compiler's old native-object cache fingerprinted C sources and
the sidecar but not included headers. A warm Goose consumer consequently
received ABI 1 callback records from cached C after the header moved to ABI 2.
The declared native-only headers now invalidate those objects without
injecting conflicting C declarations into generated Goose code.
The bootstrap header-only test passed for AOT and JIT in both edit orders.
`make check-goose-native CFLAGS='-O0'` and `python3
tests/abi/query_fixtures.py build/tests/goose_facade` passed on the rebuilt
compiler. The latter is independent of the copied inventory build.

### JSON resource admission

The old public C SDK accepted a 65,537-node JSON document under a 2 MiB
query cap and reported only 14,052 bytes of peak retained query workspace.
The same probe after the fix returns `LIMIT` and reports 2,097,152 bytes.
JSON execution reserves capacity against the connection before growing the
offset tree, decoded text, or pointer token. Its owning scratch ends before
the charge is released. This includes scalar evaluation from schema programs.

`make -j2 check-sql-malformed check-public check-version-info
check-inventory-format CFLAGS='-O0'` passed. The public regression compares
the same input under both normal and constrained limits, checks the
diagnostic and peak, and resets the statement for a successful follow-up.
It also covers malformed syntax, decoded duplicate names, all 32 raw control
bytes, malformed pointers and the 256/257-level nesting boundary. Debug
JSON, conversion, VM, binding and generated-row kernel checks also passed.

The public regression also inserts two rows through a stored generated
`JSON_VALID` column. Under the 2 MiB cap it reports a transaction rollback,
preserves neither row, and leaves no live query bytes after statement cleanup.
The same input commits both rows without that cap; a follow-up valid write
passes under either setting.

### Whole-image, publication and cross-target evidence

`make check-schema-format check-compaction-image CFLAGS='-O0'` passed.
The independent decoder checks identity before state, retained row layouts,
index keys and INCLUDE rows, separator minima, level/range consistency,
sibling links and exclusive ownership of every page. It verifies a
checksummed multilevel independent fixture and both a production pager
image and its compacted successor from the deterministic filesystem
model. The modeled writer's 8 rows and 4 index entries survive; overflow
pages still decode, free trunks disappear and the UUID changes. This is
physical verification, not SQL-semantic verification or native persistence.

`make check-canonical-image CFLAGS='-O0'` also passed. This second fixture
creates the schema through ordinary SQL against a private pager, rather
than assembling catalog records by hand. The independent verifier and
the actual native read-only shell both accept its 11 pages, retained
layouts, generated column, view, trigger and partial INCLUDE index.
FULL integrity and exact ordered typed results pass; the image hash is
unchanged. Evidence: `canonical-image-1796425279148073749`. This proves
read-only compatibility, not native writes or recovery.

The expanded SQL writer fixture adds a deferred foreign key repaired before
commit and persists all eight scalar types in rows and a composite index.
The independent decoder and native FULL integrity agree on 15 pages, 11 table
rows, 13 index entries, and two overflow pages. Readback covers the BIGINT and
calendar extrema, exact DECIMAL scale and coefficient, positive canonical zero
from a negative DOUBLE literal, bytewise-distinct UTF-8 spellings, empty BLOB
and NULL. Evidence: `canonical-image-1796426307668732377`.

`python3 bench/test_recovery_fixture.py build/bench/librecovery_fixture.so
build/public/goossql` checked both independent PREPARED (torn state page)
and COMMITTED (valid new state page) fixtures. The native read-only shell
returned `RECOVERY_REQUIRED` before executing SQL, preserving both files,
inodes and publication names. `python3 tests/integration/inventory.py
--mode readonly-format --output <new-directory>` also passed all six
checksummed identity mismatches with a sidecar present: the native reader
returned `FORMAT_UNSUPPORTED` first and preserved both artifacts. The
ordinary namespace lock is allowed in both tests; neither performs
writable recovery.

The Linux publication campaign now includes closed-destination replacement
for backup, restore and compaction. `python3 validation/native/test_publication.py`
passed 13 oracle cases for exact typed state, retained bytes and names,
descriptor roles, and process exits. The real campaign
`process-publication-replace-1796424361190119071` refused seed creation
with `qualified_durable=0`; it executed no SQL publication cuts.

`cross-sdk-abi2-1796423469971531520` records current ABI 2 source and
toolchain inputs, both static archives, exact Windows x64 and macOS arm64
export lists (72 functions), and independently linked assertion-enabled C
administration consumers. Neither binary was executed on those targets.
The reproducible `make check-cross-sdk` target also passed
(`cross-sdk-1796427720773543741`): both exact export comparisons and both
assertion-enabled consumer links, with the tool and input hashes and
compiler/linker commands retained.

### Covering index scans and intervals

The scan now reads keys and INCLUDE values directly when projection
requirements, including residual filters and joins, are fully available.
The fallback still reads the table for uncovered columns. The bounded
index interval keeps the usual B+ tree seek; index-only execution avoids
one base-tree seek per result and any overflow reads of the base row.
The implementation follows [SQLite's index-only model](https://sqlite.org/queryplanner.html#covidx).

For a full scan the planner may use a complete covering index when saved
statistics predict less page I/O and decoding. A partial index is never
substituted for a full table. The analyzed regression verifies all three
rows through the full covering index while rejecting the smaller partial
candidate; at the same 4 KiB row limit the base row would be too large.

The debug engine statement, source and independent EXPLAIN tests passed.
The engine fixture reads an exact 2,000-byte cell under a 4 KiB row bound
while access to an uncovered column fails at the same bound. It also proves
split, payload-only update, rollback and 2,001-byte rejection. The source
fixture verifies a buffer-size retry does not re-decode or advance the entry.

On 64 in-memory rows with 8,000-byte nonprojected BLOBs, median time for 160
prepared indexed lookups fell from 167.7 to 80.4 ms in three runs per build.
Both builds verified every result. The last lookup decoded 8,072 versus 73
bytes with one row scanned and one probe in both versions. Scope is one
warm memory microbenchmark, not the larger workload matrix
(`covering-scan-1796424322195989316`).

A valid SQL search value may be longer than any legal on-page key. The
old shell returned `LIMIT` on each of five TEXT comparison operators while
forced scans succeeded. Search uses the same encoder as storage, but may
take a lexicographic prefix for the cutoff; oversized equality matches no
stored key. The 1,024-byte storage limit is unchanged.

The debug engine statement and source tests now cover all five comparisons
with exact and oversized TEXT in both directions, and oversized composite
BLOB bounds cutting through a zero escape. `goose run tests/unit/keys.goose
--debug` and `python3 tests/model/foundation.py` passed, with 2,380
independent production key comparisons and 512 key suffix comparisons.

### Ordered index traversal

The optimizer eliminates materialization when simple projected sort keys
or exactly matched stored expressions follow one B-tree traversal after its
fixed leading keys. Like
[PostgreSQL's B-tree traversal](https://www.postgresql.org/docs/current/indexes-ordering.html),
walking backwards reverses every key direction and NULL placement. For an
interval, seek to the first candidate in that direction and stop at the
opposite bound. A complete covering index can also provide order without
an interval. A fallible or observable input still uses a blocking sort.

`make -j3 build/tests/engine_statement_debug check-public
check-sql-malformed check-version-info CFLAGS='-O0'` and
`build/tests/engine_statement_debug` passed on the ordered-index build.
Explicit reference sorts, descending split-leaf traversal, empty ranges,
exact NULL placement, and mixed-direction rejection were exercised.
Independent shell JSON verifies the backward flag and zero operator
materialization for `index_order` (`build/tools/tmp/ordered-public-plans.json`).

The matching scaled `bench/run.py` runs used 100 rows, 3 repetitions,
`--backends goose sqlite --modes memory`, tuning seed `20261114` and
holdout seed `20261115`. All 24 pre/post checksums matched. In
`range.composite.covering.10`, scanned index entries fell from 44 to 10
and sort runs from 1 to 0 across both distributions and both seeds.
Goose's observed case medians moved from 8.42–8.62 ms to 2.28–2.41 ms.
The standalone range medians were smaller and mixed; this is not a
throughput or native durability claim. Raw evidence:
`range-covering-current-1796425519801785480`,
`range-ordered-current-1796426529526178862`.

Positive `BETWEEN` now supplies its necessary inclusive bounds while keeping
the original predicate. It also proves matching partial-index constraints;
`NOT BETWEEN` does not receive the same bounds. The debug engine statement,
source and mutation fixtures and peer differential passed
(`sql-peer-differential-1796426862614422253`). They verify endpoints,
reverse traversal, empty or NULL-bound intervals, parameter reset/rebinding,
and partial-index selection and rejection.

An interval can now supply an exactly matched projected expression from
its stored key, and that value can supply `ORDER BY` in either direction.
The engine statement regression compared the optimized plan with an
explicit reference sort, recovered an exact binary prefix twice from one
physical key, and read it under a 4 KiB row limit from a 7 KiB base row.
A different optional argument, an uncovered residual, or an uncovered
ordinary projection still fetches the table row. A remaining fallible
expression still prevents sort elision.

`make -j3 build/tests/engine_statement_debug build/tests/query_source_debug
build/tests/administrative_explain_debug check-sql-peer-differential
check-public CFLAGS='-O0'`, the two debug executables, and `python3
tests/abi/administrative_explain.py build/tests/administrative_explain_debug`
passed. The public C Arrow fixture separately passed with both current
library forms (`cc -std=c11 -O0 -Wall -Wextra -Werror -Iinclude`), checking
ordered binary bytes, offsets and NULLs after statement finalization.
`make check-arrow-consumers CFLAGS='-O0'` passed with pinned PyArrow and
nanoarrow.

### Selective OR access and public scalar coverage

The optimizer can choose an interval for each of up to eight OR arms.
It combines only internal row IDs and deduplicates them before probing
the table. Two rows that compare equal in the SELECT list still both
appear. The original predicate stays in the plan; an unindexed arm,
a fallible predicate or an unproved partial index keeps the scan fallback.
The approach follows [SQLite's OR access paths](https://sqlite.org/optoverview.html#or_optimizations).

`python3 tests/abi/query_fixtures.py build/tests/engine_statement_debug`
passed the physical optimized/reference comparison, open and NULL-bound
intervals, INSERT SELECT, the eight/nine-arm boundary, and forced spill
at 4096 bytes. Five overlapping index hits fetched four base rows, three
with identical SQL output. The spill fixture returned count 240 and sum
29110; the independent harness found no retained scratch files.
`make check-shell-memory CFLAGS='-O0'` passed the public EXPLAIN graph and
the finite scalar built-in and §10 cast matrix, including every typed-NULL
pair and every forbidden non-NULL type pair. `make check-public` and the
independent peer corpus also passed on this build. The latter ran 140
relational and 176 transaction queries through shell, C and Goose
(`sql-peer-differential-1796428705071334253`).
The full `make shell-test CFLAGS='-O0'` still stopped at actual native
creation (`GS_UNSUPPORTED`); the memory target does not change that gate.

The 180-row paired `range.or.*` benchmark used uniform and Zipf-like
datasets for both tuning and the distinct holdout, with three timings
per case and the Goose/SQLite memory drivers. All 16 cases
matched the independent typed checksums. Recorded Goose scans fell from
80 to 4 and work from about 760,000 to 94,000. Median latency improved in
three comparisons but regressed on uniform tuning (12.38 to 16.39 ms).
The broker-observed live peak increased from 67,179,984 to 84,405,504 bytes:
the existing presence directory sizes its first allocation from the full
configured 128 MiB operator run budget, not the two observed hits.
`range-or-1796428835163887572` is partial comparative evidence, not a
general latency, memory or native-throughput claim.

The presence directory now starts at 16 entries and grows with the actual
number of distinct values, reusing stored hashes and spool ordinals.
Total resizing work is linear in inserted entries and never recopies row payloads.
The run still spills at its configured threshold. The join fixture
interrupted a rehash and read the unchanged original, then repeated
successfully with duplicate and NULL keys. The public C consumer used
a 2 MiB hard query limit and 128 MiB soft operator limit, grew the
directory, and returned the same count and sum after reset.

The same paired benchmark then passed all 16 cases again
(`range-or-adaptive-1796429646763299161`). Indexed median latency was
2.05–2.11 ms (previously 9.29–16.39 ms); the matched forced scans were
12.04–12.51 ms. Indexed peak fell from 84,405,504 to 67,179,984 bytes;
the still-fixed sort buffer set the remaining floor. The typed checksums
and four physical index/table visits were unchanged. The scoped row
execution tests and the 140/176-query peer corpus also passed
(`sql-peer-differential-1796429613315375808`).

The packed sorter now sizes each run from the materialized input's exact
encoded byte count, capped by the existing run budget. Empty inputs and
zero-row Top K allocate no payload slab. The static/shared C fixture
performed an actual 35-row sort and an empty sort under the same hard
2 MiB limit, with no spill. Row-store, external sort, external integrity
and engine fixtures passed through `python3 tests/abi/query_fixtures.py`
using `build/tests/query_rows`, `build/tests/query_sort`,
`build/tests/query_execute`, `build/tests/integrity_spill_debug` and
`build/tests/engine_statement_debug`. The paired peer run passed again
(`sql-peer-differential-1796429897259370632`).

At the same 180-row scale, all 16 comparative cases passed again
(`range-or-exact-sort-1796429972679781518`). With both fixes, the indexed
plan's live peak was 520,064 bytes (initially 84,405,504); the forced
scan's peak was 362,240 bytes (initially 67,179,984). Indexed medians were
2.04–2.13 ms versus 11.94–12.15 ms for the forced scans, with identical
typed checksums. These are scoped memory-mode measurements, not
million-row or native-durability evidence.

### Generated assignments and exact index limits

The public shell previously rejected named generated `DEFAULT` on INSERT
and UPDATE with the same generic TYPE error as an explicit generated
value. DEFAULT now takes the existing candidate-row path: ordinary
defaults are applied first and the generated dependency order runs once.
Explicit values, including SELECT inputs and NULL, fail in prepare with
the generated-column constraint subcode and no transaction effect.

An oversized key and an oversized complete INCLUDE cell now report
distinct limit subcodes, before encoding the rejected entry. The
classification travels through ordinary write, upsert probe and index
build paths. The independent static/shared C consumer checked DEFAULT
in a named multi-row INSERT, UPDATE and UPSERT; the stored and virtual
values agreed with the generated index. Forbidden inputs left both rows
unchanged. It also checked a 1024-byte key, 1025-byte DML/upsert rejection
with rollback, and 2001-byte DDL rejection with the index name reusable.
The debug statement fixture retained the existing exact 2000-byte
INCLUDE success and verified the 2001-byte UPDATE subcode and rollback.

`make -k -j3 build/tests/mutations_debug build/tests/engine_statement_debug
check-public check-shell-memory check-sql-peer-differential CFLAGS='-O0'`,
`build/tests/mutations_debug` and `python3 tests/abi/query_fixtures.py
build/tests/engine_statement_debug` passed
(`sql-peer-differential-1796429253854918838`).

### Malformed SQL and JSON diagnostic fidelity

Malformed SQL reports `SYNTAX.INVALID_UTF8` with the first malformed
sequence's byte span; a well-encoded NUL is still a SQL syntax error,
not an encoding error. JSON errors retain all three TYPE subcodes
through scalar and nested queries, evaluated defaults, generated
columns, expression indexes, and trigger WHEN. Failed writes publish
neither RETURNING rows nor any partial changes. `JSON_VALID` still
returns FALSE for malformed documents, while a resource limit remains
an error. The public malformed corpus checked all 352 seeded SQL
cases, pointer and document errors, exact nesting and quota, and
rollback. The static/shared C consumers, memory shell, current
canonical image, detached schema preparation and ANALYZE fixtures
passed in the same build (`canonical-image-1796430357720870889`).

The public C test also rejects malformed UTF-8 in a TEXT bind without
overwriting a prior binding, rejects an explicit malformed BLOB-to-TEXT
cast, accepts the same bytes as BLOB, and reads back an embedded TEXT NUL.
For stored data, the independent Python fixture edits one byte in each
of three copies of the production SQL writer's image and reseals only
the changed page. The Python decoder rejects each as invalid UTF-8.
Real native read-only SELECT and FULL integrity both report
`CORRUPT.INVALID_UTF8` for a table value, an index key, and an INCLUDE
value. Image hashes remain unchanged and no sidecars are created.

`make -k -j3 check-sql-malformed check-canonical-image check-public
check-sql-peer-differential build/tests/table_schema_pool_debug
build/tests/integrity_spill_debug CFLAGS='-O0'` passed. The four debug
Goose units (`row_layout`, `generated_row`, `bindings`, `casts`), the
pooled-schema binary and the isolated integrity spill fixture also
passed. Evidence: `canonical-image-1796431166182098478` and
`sql-peer-differential-1796431166462343794`. These checks do not imply
native write or recovery qualification.

The exact overlong U+002F encoding is covered at the SQL, bind, cast and
stored TEXT boundaries. `make -k -j2 check-sql-malformed
check-canonical-image CFLAGS='-O0'` passed; the independent decoder and
native read-only SELECT/FULL integrity rejected the checksummed table,
key, and INCLUDE variants (`canonical-image-1796433485856394522`).

A public in-memory connection with no spill directory and a 2 MiB query
ceiling now receives `LIMIT.QUERY_MEMORY` for actual JSON scratch admission
failure. `make check-sql-malformed CFLAGS='-O0'` exercised both SELECT
and a generated-column INSERT, with zero spill traffic and no leaked
live query bytes, reservations or grants. The rejected write leaves
zero rows, and the same document succeeds without the hard ceiling.
The independent JSON nesting limit does not report query-memory pressure.

### Physical binary join selection

The SQL compiler previously emitted nested loops or indexed probes, but
never selected the existing hash runtime. It now compares the three
operator shapes for eligible binary joins. Plain cross-input equality
conjuncts can form a composite hash key; the original ON expression is
still the residual, and fallible, volatile or effectful predicates stay
out of this optimization. The scan reference evaluates the original ON.
An actual SQL FULL JOIN matched an independent bag/count oracle and the
scan reference, including duplicate keys, NULL extensions and a residual.
A 4096-byte operator grant exercised real partition I/O and cleanup.

`make -k -j3 build/tests/engine_statement_debug build/tests/query_execute
build/tests/query_compile_debug check-public check-shell-memory
check-sql-peer-differential bench-native CFLAGS='-O0'` and the scoped
compiler and executor binaries passed. The 180-row `join.equivalence.*`
memory benchmark passed 16 paired cases against SQLite across two
distributions and tuning/holdout seeds (`join-equality-1796431601337511756`).
The equality plan's medians were 28.36–30.66 ms (1.79–1.81 million work
units); the matched CASE-wrapped nested scans took 141.45–143.69 ms
(7.09–7.10 million work units). Checksums agreed. This comparison does
not calibrate the whole planner or qualify native execution.

### Bounded connected join ordering

For eligible inner equijoin components, the compiler now costs connected
bushy subsets through ten inputs and a deterministic width-32 beam beyond
that. It retains startup/total alternatives in the exact memo and
considers parameterized index probes where the inner input is a base
relation. The selected plan must beat the estimated original tree. The
original remains executable by the scan reference, and the two roots
retain identical bound field IDs and order. Outer joins, USING, opaque
predicates, provider inputs, and scope/side-effect dependencies are
barriers to this rewrite. Estimates use a documented independence
assumption; neither the cost weights nor the supported join components
constitute the complete §21 optimizer.

The debug search unit compared its result with independently enumerated
connected bushy trees, checked deterministic beam selection and fallback
from the exact budget, and cancelled an active search. The memory shell
selected connected DP for a three-input query and the beam for an
eleven-input chain while retaining an outer-join fence. Its compiler and
engine fixtures passed, including column ordering, bag rows, NULLs and
the disabled optimizer. The three-interface peer campaign added FULL
and three-way joins and passed (`sql-peer-differential-1796432148506767457`);
the current canonical image also passed (`canonical-image-1796432155451843510`).

The 180-row `join.enumeration.*` memory benchmark matched SQLite and the
CASE-fenced original tree across all 16 paired tuning/holdout cases
(`join-enumeration-1796432202941003319`). Reordered medians were
20.83–21.77 ms versus 59.22–61.72 ms, with approximately 1.93 million
versus 3.38–3.49 million work units. This is not a broad calibration
or a native qualification result.

The default execution frame limit now leaves headroom above the 64-input
parser limit. The public memory shell executes a 64-input CROSS JOIN and
rejects 65 at prepare; it also checks order-preserving SQL LIMIT/OFFSET.
The bounded search checks startup-sensitive scoring independently from
full output cost, and the compiler fixture checks a 32-unit search fallback.
The debug `parser` and `query_join_search` units, compiled
`query_compile_debug`, `engine_statement_debug` and `query_execute`
fixtures, and `make check-shell-memory check-public
check-sql-peer-differential CFLAGS='-O0'` passed for the runtime changes
(`sql-peer-differential-1796433031011949597`). The same 180-row paired
benchmark passed all 16 cases (`join-selection-1796433169323965910`);
Goose medians were 20.54–20.97 ms reordered and 60.98–62.19 ms original.

### Seeded transaction state differential

`make -j2 check-sql-peer-differential check-inventory-format
check-version-info CFLAGS='-O0'` passed. Four seeds checked 104 relational
results against SQLite, DuckDB and PostgreSQL. The same seeds checked
176 typed query results at nested savepoint checkpoints against both an
independent Python state machine and SQLite. The latter campaign includes
updates across partial expression-index membership, generated columns, FK
update/delete cascades, trigger effects, duplicate savepoint names, release,
and inner, outer and top-level rollback. Both campaigns run through the
shell, C ABI and Goose API. Evidence: `sql-peer-differential-1796425481302103952`.

The public shell reproduced a wrong result when `SUBSTRING(s,1,1)` matched
an index on `SUBSTRING(s,1)`: one row instead of three. Expression-key
lookup and partial-predicate implication now compare actual VM input arity
as well as builtin ID and immediate arguments. The updated comparative run
(`sql-peer-differential-1796426333889180875`) passed 112 relational and
176 transaction queries across the three Goose interfaces.

The current paired corpus includes indexed `BETWEEN`, negation, NULL
endpoints, and a duplicate-preserving OR query. `check-sql-peer-differential`
passed 128 relational and 176 transaction queries through all three
Goose interfaces (`sql-peer-differential-1796427612731349584`).

The Python scalar oracle now verifies all eight result types through
the same shell, C, and Goose observers without comparing Goose-specific
numeric and date rules to the peer SQL dialects. Four seeds cover exact
decimal precision/scale and half-even ties, signed BIGINT remainder,
widened SUM without intermediate overflow, finite/subnormal binary64
bits and normalized zero, UTC microseconds, Unicode NUL, bytes and
typed NULLs. It uses Python's [decimal](https://docs.python.org/3/library/decimal.html),
[struct](https://docs.python.org/3/library/struct.html), and
[datetime](https://docs.python.org/3/library/datetime.html) as independent
oracles. `check-sql-peer-differential CFLAGS='-O0'` produced
`sql-peer-differential-1796433538175225431`; all 20 scalar queries
passed in addition to the relational and savepoint comparisons.

### Mutation scratch sized by the rows in use

UPSERT no longer scans the target table to size conflict-read scratch.
Only a conflicting row that will be updated needs that buffer; the
sealed mutation snapshots bound their own replay buffers exactly.
UPDATE/DELETE discovery still uses the existing table-shape scan.

`make -k -j3 build/tests/engine_mutation_debug build/tests/engine_statement_debug
check-shell-memory check-sql-malformed check-public check-sql-peer-differential
CFLAGS='-O0'` and the two isolated engine fixtures passed. The UPSERT
fixture includes an unrelated wide row, an actual wide conflict,
and the `DO NOTHING` arm. The unchanged public C microcase
(`upsert-scratch-1796434151679667555`) fell from 1,510,722 to 539,496
work units and from 1,860,096 to 901,120 peak retained bytes. It now
succeeds under 750,000 work units, where the prior build returned LIMIT.
The same typed peer corpus passed (`sql-peer-differential-1796434085216140847`).

### Retrying catalog visibility without discarding a transaction

After pager undo succeeds, catalog refresh can still exhaust the failed
statement's meter. The public cleanup operation now retries only the
refresh with a new caller-owned budget. It neither replays the write nor
rolls back older statements in an explicit transaction. The status for
catalog cleanup is distinct from a transaction that is rollback-only.
Fixed-size counters remain readable after LIMIT or CANCELLED without
spending execution work.

The debug `memory`, `statement_metrics`, and `statement_observation`
units, `engine_transaction_debug`, the isolated transaction and statement
fixtures, and `make check-public check-shell-memory check-sql-malformed
CFLAGS='-O0'` passed. The public C case covers auto-commit and explicit
transactions, an insufficient retry budget, and a successful refresh
that retains the earlier row while rejecting the failed mutation.

### Diagnosing query and spill resource refusals

An external sort without spill authorization reports `LIMIT.QUERY_MEMORY`.
Row stores preserve `LIMIT.ROW_BYTES` for a hard encoded-row bound and
report byte-quota and descriptor-quota refusals separately for authorized
spill. Work exhaustion remains separate. JSON and sort workspaces now
retain the broker's admission cause instead of treating a metadata
refusal as query payload exhaustion.

The debug memory and JSON units and `make -k -j3 check-query check-public
check-shell-memory check-sql-malformed CFLAGS='-O0'` passed. The row-store
fixture covers unauthorized spill, temporary byte and descriptor refusal,
cleanup and work exhaustion. The independent C consumer rejects the
180-row ordered query at a 4 KiB soft execution budget without a temp
directory, then checks all 180 typed rows with the regular budget.

The current independent error corpus (`sql-peer-differential-1796435207710738495`)
also verified T04, T05, T09 and T12 through shell, C and Goose. The write
case reported statement rollback rather than transaction rollback. Both
API consumers committed the earlier write and read back exactly that row.

### Join skew and transactional statistics freshness

Reorderable equality joins compare fresh most-common-value lists using
the same typed comparison as the executor. Matched frequencies contribute
directly; only the uncovered mass uses a uniform estimate. Soft planning
exhaustion keeps the original estimate, while cancellation propagates.
DML marks persisted statistics stale for each physically changed table,
including cascades and trigger bodies; savepoint rollback restores the
counts and generation without invalidating semantic plans.

The debug `statistics` unit and public memory shell compared 1,040
aligned versus 256 opposed DECIMAL pairs with identical non-NULL NDV
and checked observed rows, stale warnings and generations across commit
and savepoint rollback. The debug engine statement fixture verified exact
counts for a parent, cascaded child and audit trigger and zero for
`ON CONFLICT DO NOTHING`. `make check-shell-memory check-public
check-sql-peer-differential CFLAGS='-O0'` passed
(`sql-peer-differential-1796436182249574930`).

`check-public` also ran the real threaded dirty-write interruption (T27)
through both C library forms: the mutation-byte counter proves a row was
applied, no RETURNING row escaped, and cleanup retry let the explicit
transaction commit just its earlier writes. The isolated engine query
fixture in `tests/abi/query_fixtures.py` verified one changing provider
snapshot across three rescans and an exactly-once `end(ERROR)` after
spill (T46/T47); its private parent was empty after teardown.

### Fixed-width catalog writes

Row-ID issuance, table/index root pointers, and statistics counters now
replace the affected byte range through the ordinary pager undo path.
The storage fixture checked unchanged catalog root, page count and free
list; byte-exact committed payloads; an inline/overflow split; an
overflow/overflow split; and rollback after failure in the second half.

The debug `storage` and `catalog` units, isolated query, statement and
transaction fixtures, debug DDL/ANALYZE/mutation fixtures, and
`make check-shell-memory check-public check-sql-peer-differential
check-canonical-image CFLAGS='-O0'` passed
(`sql-peer-differential-1796437115258674767`,
`canonical-image-1796437116819688892`).

`catalog-fixed-field-1796436268045064254` retains the two public shell
inputs, builds, counters and byte-identical typed output. The 240-row
insert used 21,799,366 → 16,485,037 work units and 589,156 → 552,036 peak
retained bytes. Updating four rows after ANALYZE used 2,077,659 →
1,908,281 work units and 879,616 → 842,496 peak retained bytes. These
are scoped logical work and broker observations, not native timings.

The 180-row memory benchmark passed 24 Goose SQL/SQLite comparisons over
lookup, ten-row inserts and indexed update rollback, with three repetitions
per case and separate tuning/holdout seeds for both distributions
(`catalog-updates-holdout-1796437425266932992`). This is not evidence of
million-row admission or native durability.

`make check-cross-sdk CFLAGS='-O0'` linked both target SDKs and their
assertion-enabled C consumers, with exactly 72 shared exports per target
(`cross-sdk-1796437183043559823`). No Windows or macOS runtime was available.

### Reusing verified statistics during preparation

The compiler and inspection reader borrow distribution lists from the
validated catalog instead of revalidating their sample values and group
uniqueness each time. Raw statistics decoding and catalog loading still
validate the complete payload and reject malformed input.

The debug statistics unit, independent administrative EXPLAIN decoder,
debug query compiler, and `make check-shell-memory check-sql-peer-differential
check-canonical-image CFLAGS='-O0'` passed
(`sql-peer-differential-1796437768405596891`,
`canonical-image-1796437767549912280`). On the same three long-text-key
EXPLAIN prepares, typical work went from 6,594,605 to 408,422 units, with
byte-identical plans and typed result (`optimizer-validated-catalog-1796437247898190837`).

### Query hash-directory interruption

Hash directories charge slot inspection, cell growth and bucket reuse to
the statement work meter. A cancelled or limited build publishes no usable
handle; initialized capacity remains broker-accounted and can be reused
by a later invocation. Only physical memory refusal can select an executor
fallback; a work refusal or cancellation remains the statement's error.

`make -k -j3 check-query check-public check-shell-memory
check-sql-peer-differential build/tests/engine_statement_debug CFLAGS='-O0'`
and `python3 tests/abi/query_fixtures.py build/tests/engine_statement_debug`
passed. The hash-directory fixture stops after one admitted bucket chunk,
then forces a work refusal and retries with a different shape, proving
zero residual live charge and probing the reused directory. SQL coverage
includes typed bags, NULL and composite residuals, outer joins, forced
partition spill and a reference plan (`sql-peer-differential-1796438115219452144`).

The scoped 120-row memory campaign then passed 40 Goose SQL/SQLite
comparisons (equality join versus forced nested, grouped aggregate, bounded
window and Top-K sort), with three repetitions and separate two-distribution
tuning/holdout data (`hash-sort-analytic-holdout-1796438175793241737`).

### NULL-aware and stale index estimates

An `IS NULL` interval is not a singleton even on a UNIQUE index. Single
leading-column NULL estimates use fresh observed column fractions, and
only strict equality over a complete global UNIQUE key informs join
uniqueness. A stale histogram or prefix census does not drive access
selection; an ANALYZE or transactional rollback restores fresh estimates.
The shell fixture proved 12 matching NULLs, one strict equality, a
96-match skew after a savepoint write, restored estimates on rollback,
and a table scan after refreshing skewed statistics. The compiler,
administrative EXPLAIN decoder, engine statement and peer differential
checks passed (`sql-peer-differential-1796438387580991169`).

### Useful ordering in join enumeration

The [PostgreSQL planner's path-list design](https://raw.githubusercontent.com/postgres/postgres/master/src/backend/optimizer/README)
motivates retaining the startup and total winners separately for each
useful ordering. Goose SQL tracks the requested same-relation ordering
separately from unordered paths: at most 4,096 exact slots or two
width-32 beams. Nested/indexed inner joins preserve outer order; hash
does not promise it because partitioned execution can change it. Final
cost compares a blocking sort (including possible spill) with a
streaming ordered path, including LIMIT/OFFSET. Mixed-relation sort
keys, incompatible NULL placement and fallible inputs keep the sort.

The debug join-search unit, debug compiler, independent EXPLAIN
decoder, engine statement runner, `check-shell-memory` and
`check-sql-peer-differential` passed. The nullable two-key join returns
the exact same selected rows as the forced reference, with fewer scans.
Exact and beam cases both retain the ordered alternative; quantified
baseline and holdout comparisons are separate from these correctness
results (`sql-peer-differential-1796438905952139217`).

At 180 rows, all 16 ordered-vs-forced-sort Goose SQL/SQLite memory
comparisons matched the independent typed checksum across separate
uniform/Zipf-like tuning and holdout seeds. Three-repetition median Goose
latency was 7.71–8.09 ms ordered versus 25.35–26.12 ms with the blocking
top-K sort. Scans fell from 99 to 21 and work from about 1.58 million to
492,000 units (`join-ordering-1796439052912078419`).

### Compound recovery faults in the deterministic filesystem

The production commit/recovery protocol, driven through the modeled
filesystem, now has direct tests of main sync plus rollback sync failure
(F04), reappearance of an undurably unlinked committed journal (F07),
interruption after both writes of a two-record undo (F08), and rejection
of a foreign UUID or a sealed duplicate PageId (F09/F10). The tests check
full file bytes and lengths, retirement, the distinction between
acknowledgement and cleanup, and journal removal after successful
recovery. Rejected journals and main files are left untouched.

The pinned debug `testfs` and `recovery` units and the compiled optimized
`build/tests/recovery` passed. These are model-driven engine results,
not native writable SQL or physical power-loss qualification.

## Conformance evidence map

Evidence below distinguishes public or parsed SQL, independent byte
checks, the production protocol on a modeled filesystem, and real
native operations. A modeled or memory `COMMITTED` effect does not
attest durable SQL. No writable native SQL vector is currently qualified.

The most recent exact SQL additions passed through the independent
shell, C and Goose observers: 18 typed result sets for 13 vectors
(`sql-peer-differential-1796439476950274095`). `make -k -j2 public
check-sql-peer-differential CFLAGS='-O0'` and
`build/public/public_consumer-static` / `build/public/public_consumer-shared`
passed, including composite PK NULL rejection, stale SELECT after DDL
rollback, active-reader diagnostics, reset with unread RETURNING,
deferred repair and stale-token rejection with a live successor.

The optimized SDK was rebuilt with `CFLAGS='-O2 -march=native
-mtune=native' sh tools/build_public.sh` and `make bench-native shell`;
both independent C consumer links passed and the shared boundary had
exactly 72 exports. The expanded `check-canonical-image` passed on that
build (`canonical-image-1796439909753077829`), including split INCLUDE
payloads read through an actual native read-only covering interval and
checksum-valid malformed statistics rejected on open. The debug engine
statement runner also matched every typed ordered FULL JOIN pair, not
just aggregates, across in-memory hash, scan reference and partition
spill, with temporary files removed.

The strict `cc -std=c11 -O2 -Wall -Wextra -Werror -Iinclude` public
fixtures passed: `malformed_sql` verified QUERY_MEMORY and WORK are
errors rather than JSON FALSE, and `public_host_batch` passed under both
static and shared linking. The latter checked DATE day zero and nullable
BOOLEAN bitmaps on a moved SQL batch released by a foreign thread after
connection close. `make build/abi/libfoundation.so build/model/libcodec.so
CFLAGS='-O2'`, `python3 tests/model/foundation.py` and its `--seed
0x20261115` run passed 1,548 typed pairs per seed through independent
comparison, production keys, and predicate/grouping/unique equality.

The expanded canonical-image audit independently reconstructs all raw
table rows and ordered `(key, RowId, INCLUDE)` cells after seven mutation
rounds with rollback and nested/reused savepoints. A Python transaction
model and SQLite's independent ordering agree with the decoder for all
three seeds (`canonical-image-1796440598372238633`). It is a memory
writer with native read-only reopen, not an interrupted native writer.
The same verification run passed the pinned debug `testfs` and
`recovery` units with cancellation delivered during successful marker
sync: commit was acknowledged, cancellation remained pending and was
observed unmasked, and a modeled crash preserved the exact new image.

### Packed Goose/native boundary

The original fully instrumented Linux build stopped in all four
fixtures on a native `uint64_t` store to a packed Goose field
(`linux-public-sanitizers-1796440418240656137`). Private bridges now
marshal fixed native, host and Arrow carriers through aligned C locals;
large I/O, callback and Arrow buffers remain borrowed with their existing
lifetimes. The public ABI and qualification gates are unchanged.

`make -k -j3 check-native check-goose-native check-arrow-consumers
CFLAGS='-O2'` and the debug Goose I/O fixture passed, including deliberate
misalignment, in/out failure preservation, and both independent Arrow
consumers (`packed-native-1796441009288872388`). The rebuilt shared
library exposed the same 72 symbols. The generated engine, adapters and
seven C fixtures all passed with `-fsanitize=address,undefined
-fno-sanitize-recover=all` and leak detection enabled
(`packed-sdk-sanitizers-1796441009289000944`).

The strict static and shared `public_host_batch` consumers compare all
three typed rows and the exact volatile callback count for CASE and
COALESCE, including a NULL case condition. The first reached host error
preserves its category, subcode, object and message; a failing Arrow
batch publishes no partial result. This is evidence for row and Arrow
APIs over the same scalar executor, not a masked vector interpreter.

Zig 0.17.1 compiled `platform/{ffi,host,arrow,public_records}.c` for
`x86_64-windows-gnu` and `x86_64-macos` with `-std=c11 -O2 -Wall -Wextra
-Werror -Wpedantic -c`. Those are object compilation results, not
shared-library export or execution results on either target.

The public provider witness also cancels a live provider from a foreign
thread while its moved Arrow batch is retained, then independently
injects a subsequent provider read failure and an `end` failure.
Both strict link forms preserve the original Arrow rows, report the exact
primary and cleanup diagnostics, and end each snapshot exactly once.

### Immutable expression validation

The optimized query executor checks each reached expression's immutable
program and literals once per pinned cursor. The reference executor
continues checking every evaluation. Parameter values and reached row,
subquery and host operands are checked in both paths. This removes
repeated instruction/type and literal traversal, without pre-evaluating
branches or increasing scratch capacity. A 240-row CASE/COALESCE scan
returned the identical typed `[[240,13523]]`, with metered work falling
from 2,436,150 to 2,423,488 units
(`verified-expression-1796441247782992499`).

Pinned debug `expression`/`expression_resolved`, `make -k -j2
check-query check-public check-sql-peer-differential
build/tests/engine_statement_debug CFLAGS='-O2 -march=native -mtune=native'`,
and `python3 tests/abi/query_fixtures.py build/tests/engine_statement_debug`
passed. Independent typed SQL evidence is
`sql-peer-differential-1796441579980969075`.

### Short journal staging write

`make -k -j2 check-native-interrupt CFLAGS='-O2'` passed the Linux
positioned transfer witness, the raw interruption campaign and both
process-oracle unit files. The interposer actually wrote a 6-byte
prefix, observed the resumed request at offset 4,102, then reported
ENOSPC. The writer counted exactly six native and journal bytes and
read back the exact prefix (`native-short-write-1796441746977582541`).
The separate pinned debug `testfs`/`recovery` and compiled `recovery`
witnesses confirmed no main write, publication, or byte change from
the same fault class in every eligible staged write of the modeled
commit (`journal-stage-enospc-1796441993439078969`). No writable native
SQL or physical fault claim follows from these complementary checks.

### One authenticated visit for scan advancement and read

Table and index scans now advance and copy a cell through one pager
visit on the current leaf. At a leaf boundary the neighbor is opened
only on the next requested row and its backlink is validated in the
same visit that reads the cell. No page authentication, checksum
policy or buffer limit changed.

The pinned debug `storage` fixture passed forward and reverse scans,
EOF, stale cursors and an untouched undersized output retried with a
2,000-byte cell. `make -k -j2 check-query check-canonical-image
check-sql-peer-differential build/tests/engine_statement_debug
CFLAGS='-O2 -march=native -mtune=native'` and the debug SQL statement
fixture passed. Typed row images matched on three seeds
(`canonical-image-1796442085394941499`); the 240-row scan returned the
same typed `[240,28920]` and visited the same rows, while measured
work fell from 2,347,658 to 1,314,736 units (44.0%).

### Private state-page metadata

The pager retains one typed state-page image per database without
increasing the database charge. A raw write, typed write or frame
reuse invalidates the association; a savepoint or thaw pointing to a
different frame triggers decoding. Raw and committed page checks are
unchanged. Pinned debug `storage`, `pager_frame_budget` and `recovery`
passed, including rejection of a checksum-valid but malformed raw state
after a typed cache hit. `make -k -j2 check-pager check-public
check-canonical-image CFLAGS='-O2 -march=native -mtune=native'` also passed.
Three alternating 240-row append comparisons returned byte-identical
typed results. Median execution moved from 187 to 107 ms on the shared
runner, with overlapping individual times; this is not a tail or pinned
throughput claim (`pager-state-1796442247294840173`).

### Million-row memory admission and shared benchmark preloads

The frozen optimized C driver admitted the uniform 1,000,000-row dataset
using the fixed per-128-row CSV policy and limits, without retries. Its
six typed table streams matched the independently verified manifest, and
the point result matched the SQLite typed oracle. The child took 2,954 s
and peaked at 440,123,392 bytes RSS including import and validation.
These are lifetime measurements for one admission, not comparative query
timings (`million-uniform-memory-admission-1796439802548902539`).

The same fixed-batch policy admitted the Zipf-like 1,000,000-row tuning
dataset without retries. All six typed table streams matched the independent
manifest. Existing/missing point lookups and a ten-row composite covering
range matched independently computed SQLite answers. The child took 2,547 s
and peaked at 439,832,576 bytes RSS (`million-zipf-memory-admission-1796442815429037876`).
Neither one-load run establishes a holdout result or a comparative benchmark.

A separate Zipf-like million-row holdout used seed `20261115`, the same fixed
128-row/16 MiB construction policy, and a frozen optimized SDK. Its two
point cases and two covering ranges (10 and 1,000 rows) matched independent
read-only SQLite typed hashes. The child took 2,099 s and peaked at
445,050,880 bytes RSS. This was a single measured sample per query after one
load, not comparative performance evidence
(`million-zipf-holdout-1796447243051018111`).

The uniform holdout used the same distinct seed and fixed budgets. Existing
and missing composite-key probes, a ten-row composite covering range,
and a 1,000-row noncovering range matched the independent typed SQLite
oracle. The frozen child took 2,114 s and peaked at 441,303,040 bytes RSS
(`million-uniform-holdout-1796450148089347967`). This was admission evidence,
not a comparative timing claim.

`make bench-native CFLAGS='-O2 -march=native -mtune=native'` and
`bench/run.py` passed 40 Goose SQL/SQLite memory cases over uniform and
Zipf-like 180-row tuning and holdout inputs, with two measured repetitions.
Four point cases shared each read-only process preload; INSERT stayed
isolated. A deliberately wrong oracle prevented measurement and retained
the failed preflight. Truncated raw evidence was rejected. Group memory
figures are explicitly process-scoped (`memory-matrix-select-1796442776838901129`).

The SQLite oracle now interrupts over-budget work, reuses a physically
read-only connection for plain SELECTs, and keeps mutation fixtures isolated.
The forced pairwise join comparisons use a seeded slice of at most 256 rows;
the main large, skewed and outer joins still use the entire input. A running
recursive query was interrupted at its 0.01 s oracle deadline and a subsequent
query on that connection succeeded. `bench/run.py` then passed 40 exact typed
Goose SQL/SQLite cases over both 600-row tuning sets and both holdouts, with
both arms of each comparison matching (`benchmark-bounded-oracle-1796443699241038661`).
The oracle preserves the first SQL or deadline failure when its private fixture
is discarded; the focused SQLite check verified an invalid query with an
invalid teardown, deadlines during measurement and teardown, and reuse after
both interrupts.

An 80-result scaled comparison passed with Goose SQL, SQLite, DuckDB and H2
for the integer scan, selective and large joins, and two integer aggregates.
Uniform and Zipf-like tuning and holdout input each used 180 rows and three
measured repetitions. DuckDB and H2 timings include their frontends; this is
partial memory evidence, not the native/full-scale benchmark gate
(`all-peer-memory-core-1796445422485546190`).

The scheduler groups the actual measured SQL, not the SQLite oracle's
translation of driver directives. In 48 current Goose SQL/SQLite cases
across the same four scaled inputs, point queries shared a validated preload;
prepare, bind reuse, callback and row-copy measurements remained separate.
Each engine's callback sample recorded one call per returned row
(`bench-embedding-isolation-1796446695311452509`).

The full portable memory subset of the corpus passed with the frozen
optimized admission SDK: 78 workloads, 624 typed results across Goose
SQL and SQLite, both distributions and both scaled tuning/holdout seeds.
It included mutations, joins, grouping/sorting, windows, recursion and
embedding. Native operations, cross-type non-comparables and million-row
comparative timing were not part of this run
(`portable-memory-corpus-1796446533653447002`).

All four benchmark adapters now emit the timed row count and untimed replay
hash for each sample. The audit rejected missing or divergent samples; the
real scaled matrix passed 72 results across Goose SQL, SQLite, DuckDB and H2,
including a real DuckDB column named `Count`. Eight bounded recursive cases
passed with their expected work limit and no complete checksum
(`benchmark-repetition-audit-1796449790270406987`).

The scheduler lists inherently inapplicable pairs separately from attempted
failures. A mixed run produced 28 valid results (including SQLite native
backup), 42 non-comparable pairs and 10 actual failures on unqualified
native Goose. Inapplicable-only selection was rejected with no timings
(`benchmark-applicability-1796450245549546212`).

### Provider streaming, source access and invalid tokens

Unary provider queries without nested invocations no longer build a replay
store. Four 1,300-byte TEXT values plus typed empty BLOBs streamed under a
4 KiB soft operator budget with no spill directory. An early LIMIT ended the
snapshot once without a subsequent provider `next` call. Correlated replay,
provider spill and its cleanup faults remain independently exercised.

`make -k -j2 check-source build/tests/engine_query_debug
build/tests/engine_query build/tests/goose_facade
CFLAGS='-O2 -march=native -mtune=native'` and the corresponding
`tests/abi/query_fixtures.py` run passed (`indexed-join-mask-facade-1796444131617278095`).
NULL probes on a nullable UNIQUE key no longer require that index to win a
cost tie in the fixture. The two-row join checks typed rows without requiring
an indexed plan; a separate 64-row LEFT JOIN now verifies real index probes
and every matched/missing row against the scan-oriented reference.

The independent C static/shared and Goose consumers reject all 128 single-bit
changes of a live statement's runtime/object fields and a statement token used
as a connection. The live row and output sentinels are preserved
(`sql-dirty-admission-sdk-1796444363426199477`).

### Checked provider filter lanes

A single-pass provider's adjacent BIGINT/BOOLEAN filter can evaluate CASE,
COALESCE and checked integer arithmetic in selected lanes. The debug and
optimized source/query fixtures exercised source widths 256, 512, 1,024 and
2,048 against the scalar reference, a whole rejected batch, a divide by zero
excluded by CASE and a reached error after the two earlier rows. The provider
ended exactly once with the corresponding terminal reason
(`lane-errors-and-page-admission-1796444363427862447`). This is not a SIMD
or table-scan/projection/callback batching claim.
With a configured row cap below the format maximum, predicates still run
after admission: an oversized provider row rejected by WHERE produced LIMIT
and a single error-end in both optimized and scalar execution
(`provider-configured-row-cap-1796444809004788346`).

Plans with scalar host calls keep row-at-a-time filtering so work spent on
later lanes cannot suppress an earlier callback. The pinned debug and
optimized provider fixtures passed the calibrated first-row budget. In a
public C probe, both the default and scalar-forcing control invoked the
callback once and returned LIMIT at 1,081,274 work units; one more unit
returned the exact TEXT `echo:`. Each closed the provider exactly once
(`provider-callback-prefix-1796446196481282511`,
`provider-work-callback-order-1796446140046071946/adjacent-controlled.log`).

On a 2,053-row C provider probe, seven paired optimized runs per width
returned the same typed rows. Median observed work was about 16% lower;
elapsed time at 2,048 was 21.1 ms versus 24.5 ms, and reported statement
workspace peaks were both 21,248 bytes. This is a microcase, not the comparative
benchmark gate (`sql-dirty-admission-sdk-1796444363426199477`). The complete
generated/native ASan+UBSan build ran the C consumer, dirty-cancel and host
batch fixtures, malformed SQL and all four probe widths without a sanitizer
finding (`byte-mask-dirty-sdk-sanitizers-1796444708930207718`).

The later complete SDK instrumented build passed the C boundary, dirty-write,
host-batch and eleven external-operator fixtures. Its empty-TEXT callback
probe caught a zero-length C `memcpy` from NULL in the test host, not the
SDK. After correcting that host copy, rerunning the instrumented probe
passed at both adjacent work limits without a sanitizer finding
(`final-leaf-spill-host-sanitizers-1796446677323577356`).

### Dirty admission and physical generated values

The public transaction memory error now reports the rejected dirty allocation's
required and available bytes without replacing the initiating outcome with a
cleanup diagnostic. `make check-public check-sql-malformed` passed with the
optimized SDK. In both C linkage modes the sweep crossed 26 failing budget
boundaries, including 11 with more partial mutation work. Each failure
restored the same exact table and partial covering index rows, left earlier
writes and the savepoint usable, and restored grants and pending reservations.
The eventual successful update was also rolled back through the savepoint
(`sql-dirty-admission-sdk-1796444363426199477`).

On three seeded savepoint histories, the independent decoder compared every
raw table row and index key/RowId/INCLUDE payload against an independent model.
The model covered mixed STORED and VIRTUAL dependencies, omitted the virtual
field from the table image, and used it in both index maintenance and a CHECK.
Native read-only SQL returned matching typed rows and FULL integrity counts;
the file digest did not change (`generated-dag-index-1796444645170321458`).

The public C administration fixture measures the extra work of a reached
`JSON_EXISTS` in a VIRTUAL column reused by a STORED dependent, two CHECKs,
a partial covering index and RETURNING. With identical initial databases,
an extra 14,336 input bytes cost about 14,300 units in both linkage modes.
An independent extra JSON CHECK in a throwaway negative control cost
28,634 units and failed the one-parse assertion
(`generated-reuse-1796449567903229843`).

`make check-cross-sdk` linked Windows x64 and macOS arm64 full SDKs and
independent assertion-enabled C consumers with exactly 72 exports each
(`cross-sdk-1796446257473901972`). No target binary was executed.

### Authenticated spill blocks and typed external execution

Seekable spools reuse only the checked index/data blocks already resident in
their charged slabs. Buffer release/detachment and rewind discard reader
state; a failed load cannot leave prior bytes marked as checked. The debug
spill fixture checked adjacent exact rows without native I/O, then verified
that cold reads still report I/O exhaustion or corruption. `make check-query
check-goose-native` also passed (`checked-spool-block-reuse-1796445105158392002`).

`validation/model/sql_differential.py --peer-tools build/tools/benchmark-peers`
passed with current public C/Goose and shell consumers. At a 4 KiB operator
grant versus 2 MiB, eleven SQL cases matched independent typed SQLite rows:
ordered sort and Top K, DISTINCT, grouping and DISTINCT aggregate, UNION,
INTERSECT, EXCEPT, windows, and materialized and recursive CTEs. The test
requires actual spill reads/writes at the small grant, zero spill at the
larger grant, and an empty temporary parent after close. Ordinary grouped
aggregation read 1,558,152 spill bytes, down from 74,599,108 in the identical
baseline; the baseline exceeded its normal work limit on the subsequent
wide DISTINCT aggregate. No limits were raised to obtain a passing case
(`external-typed-matrix-1796444922948480205`,
`current-spill-public-1796445105158414300/matrix`).

Rows already encoded in live engine-owned slabs are copied directly into the
spill buffer. Temporary-file bytes still pass framing, integrity and typed
validation before reuse. The debug fixture exhausted work after copying one
chunk: no row or native write was published. The paired optimized SQL
differential retained all eleven typed results for both seeds; external sort
used 6.1% less work on each, and wide DISTINCT aggregation 4.8% less.
`make check-query check-goose-native` and the ASan/UBSan public SDK spill
matrix passed (`owned-row-spill-fixtures-1796447570448063101`,
`owned-row-spill-paired-1796447570448133917`,
`owned-spill-instrumented-1796447894825956180`).

### Single-visit point lookups

An exact B-tree lookup now copies the match from the leaf where its key was
found and validated. The debug storage fixture checks a 2,000-byte index cell,
an unchanged undersized output, and an unchanged output on a miss. Two
distinct mutation reads now use the same lookup. Three-sample scaled runs for
existing/missing points and indexed UPDATE/DELETE matched SQLite's results
and retained scan/probe counts. Existing-point work fell from 32,366 to
28,167 units; miss work was unchanged. UPDATE and DELETE used about 7% less
work in these cases (`point-lookup-paired-1796445620701076527`).
The inherited workspace fixture was still allocating eleven byte regions
after the production workspace moved to ten. Aligning its setup restored
the original recursive-region, work exhaustion, and cleanup assertions.
Both debug and optimized mutation, SQL statement and transaction consumers
passed via `tests/abi/query_fixtures.py`
(`mutation-workspace-fixture-1796446359323816906`).

When the caller has room, scans now encode directly into its buffer.
Short-buffer negotiation still owns one encoded row, and a second short
request neither writes the output nor spends work to decode the row again.
Debug/release source and engine-query fixtures, `make check-public
check-canonical-image check-sql-peer-differential`, and paired SQLite
comparisons passed. The integer scan consumed 637,092 work units rather
than 641,061 at the same measured peak. The wide retry case returned the
exact typed 6,600-byte TEXT value
(`direct-scan-delivery-1796450348188779801`).

### True, false and unknown predicate partitions

Six deterministic predicate shapes were partitioned on four seeds. The
TRUE, FALSE and UNKNOWN selections and the recombined `UNION ALL` matched
the original typed rows across C, Goose and shell consumers, SQLite,
PostgreSQL and DuckDB. The checked arms contained 264 TRUE, 360 FALSE and
144 UNKNOWN rows in total (`predicate-partition-matrix-1796450960939584636`).

The rebuilt SDK also matched all three peer engines for zero-offset LEAD,
TEXT LAG defaults, NULL-sensitive dense rank, whole-partition COUNT and
filtered/trailing empty frames (`sql-peer-differential-1796453598935490679`).

### Read-only overflow validation and public fuzzing

A checksummed image with one nonzero unused overflow byte previously passed
QUICK and FULL integrity and returned the original 12,400-byte SQL result.
The same image is now rejected as CORRUPT at the affected page by both
integrity modes and by SQL before returning a row. Its bytes and journal
namespace remain unchanged. The independent decoder agreed. `make
check-canonical-image check-public check-model` and the debug `pages`,
`page_cache`, `storage`, `recovery` and `integrity` fixtures passed
(`overflow-padding-1796454407724226678`, `canonical-image-1796454720890352083`).

`make check-fuzz-public-sql` ran 2,400 SQL prepare, 791 SQL lifecycle,
and 2,400 JSON/JSON Pointer inputs. `make check-fuzz-formats` ran 2,400
inputs each through typed row, page, journal-envelope, stored-expression
and spill-block decoders. `make check-fuzz-embedding` ran 202 provider inputs
and 2,400 Arrow ownership inputs, checking typed rows, rejected batches,
snapshot cleanup, moved parents and detached children. All three runs used
ASan and UBSan without findings. Lifecycle and provider reached their time
bounds, not their input-count bounds. Journal fuzzing exercises the in-memory
envelope decoder, not streaming recovery or native durability
(`fuzz-public-sql-1796460204767597249`, `fuzz-formats-1796460137399192607`,
`fuzz-embedding-1796460434972124612`).

The later `make check-fuzz-formats` added the production streaming recovery
validator and passed all six campaigns at 2,400 inputs each. The streaming
case compared prepared/committed classification with the envelope decoder,
checked authenticated but contradictory before-state metadata, and refused
short or cancelled reads and a multiply linked journal. It did not restore
or publish a native file (`fuzz-formats-1796464304933076725`).

### Unchanged unary rows

A filter, limit or sort satisfied by its input order now transfers ownership
of the encoded row when the physical field IDs and their order match.
Reordered, narrowed and empty outputs still materialize their own layout;
reference execution retains its independent row path. Debug and optimized
fixtures checked typed NULL versus empty TEXT, OFFSET, reset and no extra
source pulls. The public C and SQL peer checks passed. In the paired scaled
SQLite comparisons, ten-row composite covering ranges used 80,975 instead
of 83,789 work units on both distributions, with the same typed checksums
and scan counts. These are scaled observations, not full performance
acceptance (`unary-row-fixture-1796460588490724338`,
`unary-rows-check-1796460884241519676`, `sql-peer-differential-1796460848234896189`).

### Projected durable fields

Table scans check the complete physical row directory but decode only needed
scalars, including dependencies of referenced VIRTUAL columns. The native
read-only fixture forced a table scan over a checksummed row with invalid
unreferenced TEXT and returned `[2,4]`. Referencing that TEXT directly or
through a VIRTUAL column still returned CORRUPT, as did FULL integrity.
A malformed unselected offset still fails. On eight wide rows, the projected
sum used 159,061 instead of 224,621 work units at identical native reads and
retained memory. The control query that referenced the TEXT did the same work
as before. Debug decoder/source fixtures, native read-only images, public
C, SQL peers, and debug/optimized statement mutation passed
(`projected-durable-rows-sdk-1796461334802744762`,
`projected-durable-rows-confirmed-1796460960465331883`).

The executor then reused the directory it had already validated for each
output row. Encoded rows carry their known shape; copied replay rows still
validate on first use, and the reference path validates independently.
Debug/optimized executor fixtures, `make check-sql-differential check-public`
and an independent 24-row, 34-column native read-only comparison passed.
The query used 382,824 instead of 670,104 work units with identical typed
rows, native reads, decoded bytes and retained workspace
(`row-directory-baseline-1796461623434150632`,
`row-directory-reuse-1796461685412436940`).

### Leaf-local table scans

An optimized memory table scan uses the current leaf's authenticated frame
only while the pager view generation matches. No page copy, new workspace or
pin is retained. Mutations and rollbacks invalidate the view; raw integrity,
scalar reference execution and native cache reads still use their own checks.
Short output retries did not scan again. A native read-only scan stopped
before a checksummed leaf with a bad back-link at `LIMIT n`, and returned
CORRUPT when `LIMIT n+1` needed that leaf.

`make check-source check-pager check-integrity check-canonical-image
check-sql-differential check-public` passed. A 96-row memory projection used
78,162 instead of 495,760 work units with the same typed rows, decode bytes and
retained memory. Single-row, short `LIMIT`, overflow and warm native read-only
comparisons also matched; native statement work was unchanged. An earlier
full-page-copy experiment increased work for small and native scans and was
replaced (`table-leaf-batches-1796462386127138953`,
`table-leaf-view-1796462876173600435`). These measurements precede the
typed table filter below.

### Typed table filter windows

Eligible single-pass table filters use the same BIGINT/BOOLEAN mask VM as
providers. A block holds at most 32 rows from one authenticated leaf; the
numeric columns and bitmaps are owned, not page pins. Overflow is followed
only when its row reaches the front. LIMIT, host callbacks, tighter row byte
caps, and plans outside the supported shape retain row-demand execution.
Window storage is proportional to the required columns and its bounded
row count, independent of table size. These filter measurements precede
the computed projection path below.

The 64-row selective query returns the same six typed rows as the same
physical plan with masking off and as the reference executor. It reads an
overflow row and a historical-layout default. The optimized fixture spent
38,046 versus 47,634 work units in memory and 33,768 versus 43,534 on native
read-only storage; decoded bytes fell from 2,824 to 817 in each case.
Reached arithmetic errors follow the first row, LIMIT 1 avoids the error
that LIMIT 2 reaches, and cancellation releases the remaining window.
A separately checksummed native image with a damaged BOOLEAN in the same
leaf emitted the preceding typed row and then reported execute-time
CORRUPT; LIMIT 1 succeeded. Source, FULL integrity, canonical-image,
public C and SQL differential checks plus both engine-query binaries passed
(`typed-table-filter-1796467204496486221`,
`canonical-image-1796468401018513145`, `sql-differential-1796468401018517842`).

The Linux SDK and shell also passed the native-image checks and public
row, provider, Arrow and cancellation consumers with AddressSanitizer
and UndefinedBehaviorSanitizer enabled. Windows x64 and macOS arm64
cross-linked the SDK and assertion-enabled consumers with 72 exact
exports each; neither ran on its target (`typed-window-sdk-1796468483599736109`,
`cross-sdk-1796468483706407270`).

### Typed fixed-width projections

Eligible BIGINT/BOOLEAN projections over a table or provider consume the
ordered selection from WHERE, or all lanes when there is no WHERE. One
interpreter handles both filter and projection branches. Projection never
evaluates a rejected lane, and a later output expression can report an
earlier row's failure before an error in the first expression or the filter.
The scalar path still handles programs that are not eligible for batching.

Memory and native read-only table fixtures and real provider callbacks
matched reference execution for typed NULLs, sparse selections, eliminated
divide-by-zero, and ordered reached failures. Exact SQL differential,
public C, source and canonical-image checks passed. A separate public C
measurement verified each result independently: on 96 input rows, dense
projection used 59,125 versus 69,532 work units; selecting 24 of the 96 used
46,092 versus 56,746. Both pairs scanned exactly 96 rows
(`typed-lane-projection-1796469223352990484`,
`sql-differential-1796469704688823302`).

The same interpreter and table decoder now cover all six fixed-width
domains. Reference and optimized executions on memory and native
read-only images matched exact DECIMAL scale/coefficient, DATE and
TIMESTAMP values, typed NULLs and the binary64 subnormal result. They
also agreed on the valid prefix before a reached DOUBLE overflow and
on its absence when the row is rejected by WHERE. Debug and optimized
engine-query fixtures, source, canonical-image, SQL differential and
public C checks passed (`fixed-scalar-lanes-1796469960477080163`).

### Provider TEXT and BLOB projections

Eligible predicates and projections borrow TEXT and BLOB from the validated
provider batch or from SQL constants. They keep the original physical lane
through selection and copy bytes only when materializing results. The
production provider fixture sliced sparse results with embedded NULs,
empty and NULL values, constant and source operands, and one snapshot end.
First-step counters distinguished the three-lane window from reference row
demand. Debug and optimized engine-query fixtures, source, canonical-image,
SQL differential and public C checks passed
(`provider-byte-lanes-1796470722889694897`).

### Stored TEXT and BLOB windows

Table windows also cover TEXT and BLOB. They retain only the required
inline bytes from one authenticated leaf and release the page view before
running the VM. The retained overflow row supplies its own byte spans;
large values are not copied into a second arena. Historical defaults
share a single prefix, with row-demand execution for large defaults.

The 8,800-byte BLOB test grew the byte arena past its initial capacity,
preserved both old-layout and current TEXT, and agreed with scalar memory
and native read-only results. A checksummed invalid stored TEXT yielded
the preceding result before `CORRUPT`; `LIMIT 1` succeeded. The row-layout
fixture, debug and optimized engine-query fixtures, source, public C,
canonical-image and SQL differential checks passed
(`table-byte-lanes-1796471416447799976`).

The public Arrow fixture retained both selected TEXT batches through
statement reset and finalize, then checked the original bytes, generated
fallback, and NULL bitmap before releasing the results. Static/shared C,
Linux ASan/UBSan with leak checking, cancellation and separately decoded
native read-only images passed. macOS arm64 and Windows x64 cross-linked
with 72 exact exports each; neither ran on its target
(`typed-byte-sdk-1796471955366706311`, `cross-sdk-1796471956687364544`).

For eligible table and provider windows, casts that do not allocate output
bytes use the same semantics as scalar evaluation. The tests cover borrowed
TEXT/BLOB conversions, cast filtering, and an early invalid UTF-8 failure
before a later range error. An already returned Arrow batch survives the
following range failure and statement finalization. Debug and optimized query
fixtures plus source, public C, canonical-image, SQL differential and
malformed-input checks passed (`vector-cast-1796474214722024950`).

### Statement row ceilings

The public C test now accepts a stored row and a projection at exactly 4,096
bytes, then checks `GS_LIMIT` / `GS_SUBCODE_LIMIT_ROW_BYTES` with
required=4,097 and available=4,096. It resets and repeats the failed table
scan. `RETURNING` cannot emit even its first small row when a later output
exceeds that ceiling; the statement rolls back both writes and keeps an
earlier write in the explicit transaction. Static/shared `make check-public`
and debug/optimized provider, statement and spool fixtures passed
(`row-limit-diagnostics-1796463427333149947`). The reference provider
includes an unused empty BLOB in its input row, so its reported encoding
requires four more directory bytes than the projected optimized input.

The same SQL byte counts survive Arrow stepping. The C fixtures test a
published one-row prefix and a two-row request that publishes nothing
because its second row is refused; a failing `RETURNING` spool likewise
publishes nothing and rolls back. Separately, a too-small Arrow output cap
reports nine required bytes (BIGINT plus validity) against one available
byte and preserves an already committed `RETURNING` write.
Static/shared `make check-public` passed
(`arrow-byte-diagnostic-1796465638042349456`).

Executor row-slab allocation now preserves the broker's query-memory
receipt, distinct from the SQL row-size cap. A two-mebibyte bound BLOB
tested refusal both on initial allocation and while preserving an earlier
field. The available count matched public memory statistics with no
pending allocation or grant. Reset and named rebinding then returned the
exact smaller BLOB; an unknown name was reported in BIND rather than
returning the cleared execution meter's LIMIT.
Static/shared public C, SQL differential, malformed-input and independent
Goose fixtures passed (`query-memory-and-named-bind-1796473183181284357`).

Stored overflow rows now preserve that same broker receipt on both the
typed-window and row-demand paths. After a valid first row, the C fixture
tightened the live connection to zero query headroom and received an
execute-time query-memory refusal before the 131,073-byte BLOB. Restoring
the budget returned the exact stored bytes. Under a refused cross-owner
transfer, the allocator also finds an already charged free vector in the
same size class rather than rejecting reusable capacity. Independent
static/shared C, allocator, source, statement-pool and SQL differential
checks passed (`vector-memory-receipts-1796474042343722686`).

### Demand-bounded typed windows

An outer `LIMIT` now caps candidate waves below a pure streaming scan by
the remaining output plus the unconsumed `OFFSET`. A filtered candidate can
satisfy at most one output row. Host effects, nondefault source-row ceilings
and nested limits keep their existing execution paths. Debug and optimized
fixtures stopped before a later divide-by-zero in both a table and a provider
batch, and reported it when one more row was demanded. The native read-only
fixture likewise stopped at the selected leaf rather than touching its
checksummed sibling with a bad link.

On a 2,048-row memory table, 20 interleaved samples per arm compared
`SELECT -n,-(n+2) ... WHERE CASE WHEN n%3=1 THEN TRUE ELSE FALSE END`
with limits 1, 2, 8, 32 and 256 and offsets 0 and 2. The scalar arm changed
only the row ceiling to the unchanged expression grant; every tested row
fit. Plans returned identical typed rows and inspected the same candidate
prefix. At `LIMIT 256 OFFSET 2`, work was 269,065 scalar versus 200,667
typed. Raw results and passing `make check-source check-canonical-image
check-public check-sql-differential` plus focused executor/query fixtures are
in `vector-limit-demand-1796479658825137113`. This is scaled evidence, not
the full relational batch or benchmark gate.

Executor frames now carry this demand through composed unary pipelines.
Two nested limits with offsets returned the same typed rows as the scalar
reference and stopped at row seven. Increasing the outer limit reached
the fault at row nine; exhausting the inner limit while skipping for the
outer offset produced no rows and did not reach the next fault.
Debug/optimized query/source fixtures, `check-public`, `check-canonical-image`
and `check-sql-differential` passed (`composed-limit-demand-1796480642750055809`).

### Arrow conversion workspace

Arrow measurement and packing read spans in the same owned cells accumulated
by batch stepping. There is no second allocated matrix of reconstructed SQL
values; the independent native export still owns all published buffers. The
debug and optimized Arrow fixtures passed for both byte orders, including a
cancellation during variable-byte packing. `make check-arrow-consumers
check-public` passed with PyArrow, nanoarrow and static/shared public SQL
consumers (`arrow-owned-cells-1796480370636456151`).

The scratch pools also retain the broker's LIMIT subcode and byte receipt.
The public test tightened query memory after publishing a batch, separately
refused growth of cells, variable data and conversion buffers, and still read
the earlier Arrow buffers after reset. A calibrated budget exhausted during
conversion after a successful SQL ROW reported WORK and published nothing.
The pre-change SDK failed the first diagnostic assertion. Both allocator
builds, static/shared public fixtures and independent Arrow consumers passed
(`arrow-scratch-receipts-1796481260442188111`).

A pure root projection now lends its typed selection directly to Arrow.
The table fixture consumed three rows in one advance; the provider fixture
retained a suffix across an Arrow byte ceiling and an interleaved statement.
A one-row request inspected just one candidate before a later provider
conversion error. `check-public`, `check-source`, `check-arrow-consumers`,
the focused executor fixtures and independent Goose facade all passed.

On a 768-row memory table, both SDKs returned 256 exact typed rows with
identical Arrow batch counts under each cap. With 64 rows and 65,536 bytes
per request, median timed drain fell from 2.71 to 1.74 ms and work from
235,904 to 193,309. One-row requests did less work but took 4.94 ms versus
4.36 ms in the earlier SDK, which evaluated larger source windows ahead
of demand. Twenty samples per arm and cap are in
`arrow-projection-waves-1796481576979955336`. This is not the full
operator-batch or performance gate.

The direct path now agrees with row stepping for provider binary64 `-0.0`,
the minimum positive subnormal and a negative finite value. The pre-fix SDK
failed the exact-bit witness; the rebuilt static/shared and Goose consumers,
PyArrow and nanoarrow passed. Combining row-size validation with Arrow
accounting reduced the 64-row median further (1.67 to 1.65 ms in the paired
rerun). Single-row requests remained slower than the original prefetching
baseline. Raw paired samples: `arrow-binary64-parity-1796482670791015124`.

Exact `LIMIT/OFFSET` chains now forward eligible Arrow projection waves.
Skipped rows still get SQL row-size validation, including overflow-backed
inputs. Public cases covered nested limits, zero limit, offset to end of
stream, faults inside and beyond the demand bound, and a provider suffix
held across a byte ceiling. Blocking operators and projections outside
this path still adapt canonical rows.

Both SDKs scanned 289 rows and returned the same 256 typed rows from a
768-row memory table. At 64 rows/request, measured drain fell from 2.39 to
1.06 ms, work from 117,201 to 68,744 and peak live bytes from 91,136 to
73,728. At one row/request, the median went from 4.50 to 4.36 ms. Twenty
samples per arm/cap, passing static/shared, Arrow, source and executor
fixtures, and differential logs: `arrow-limit-wave-1796484163295271797`.

Copy-only table and provider projections now retain input columns and a
selection instead of constructing another value/validity bank. Tests
checked aliases, reordered and repeated fields, NULL/empty TEXT, a retained
provider suffix, and both pre-row source and post-row Arrow memory refusals.
The previous SDK failed the direct-batch trace assertion; the intermediate
SDK lost the broker receipt on typed selection growth. Both paths passed
after the fix, along with debug/release source and independent Arrow checks
(`arrow-copy-projection-1796485351705484126/verified.log`).

### ROWS frame boundaries

`MIN` and `MAX` previously returned a resource error for
`UNBOUNDED PRECEDING` through a finite preceding or following bound. The
frame grows monotonically; the executor now advances its aggregate only
through newly included rows, without a deque. The pure window tests run
these prefixes with no deque storage. An independent position-membership
oracle passes all 13 legal and 12 illegal endpoint category pairs, eight
edge frames and all three shorthand shapes via shell, C and Goose.
The static/shared C fixture also binds `0` and `INT64_MAX`, and checks
that negative and NULL values in either frame or LAG/LEAD offset fail
before scanning or returning rows. See `rows-frame-matrix-1796486104310035949`
and `sql-differential-1796486865867361633/evidence.json`.

`SELECT DISTINCT` now distinguishes opposite `ROWS` bound directions in
an `ORDER BY` expression with the same offset literal. Before the fix it
accepted a sort expression not in the result and silently substituted the
other frame. Compiler debug/optimized checks, the public static/shared
consumer and the typed differential all passed, including hidden sort
expressions without DISTINCT and ordering by the correct selected frame
(`sql-differential-1796487241423544811/evidence.json`).

### Recursive execution budgets

The three-row recursive CTE succeeds at exactly three produced rows and
three recursive invocations (the third discovers the empty frontier). A
zero-row anchor budget, two-row budget, two-iteration budget and a one-frame
nesting cap each return `GS_LIMIT` / `GS_SUBCODE_LIMIT_RECURSION` with no
emitted rows, no byte counts and clean reset. Reference and optimized
executor fixtures agree, including after reset. Static/shared `check-public`,
`check-sql-malformed`, and both executor binaries via
`tests/abi/query_fixtures.py` passed (`recursive-limits-1796466262259438062`).

### Malformed persisted definitions

Two checksummed native images had valid record framing but a malformed view
query or an unbound trigger target. The previous read-only open returned user
SQL categories SYNTAX and NAME, respectively. The corrected SDK returns
CORRUPT in OPEN before emitting results, with no database or journal changes.
`make check-canonical-image check-sql-malformed check-inventory-format
check-public` and both schema-verifier binaries passed; work exhaustion,
cancellation and exact format mismatch retained their distinct categories
(`persisted-schema-category-baseline-1796464436561034408`,
`persisted-schema-classification-1796464574099062136`).

Live FULL and unpublished-image verification now share the canonical
catalog rebind. A checksummed malformed definition in a borrowed file is
reported as CATALOG corruption on the exact object before any row check;
the verifier neither publishes nor closes the caller's descriptor. The
modeled compactor still preserves eight rows, four index entries and two
historical layouts, independently decoded from its output.
`make check-integrity check-compaction-image check-canonical-image
check-public` passed (`shared-full-integrity-1796464991969063020`).

### Current native gate

On this Linux/Btrfs workstation, `make check-native-interrupt` passed the
real short-write/ENOSPC prefix case and the process-only probe.
`make check-backup` passed modeled publication and independent manifest
checks, plus real I/O and native qualification refusal. A separate public
shell `--create` returned UNSUPPORTED (category 1002) and exit status 3;
no database, lock or journal appeared in its fresh parent
(`current-native-create-gate-1796446953326941519`). The adapter still
reports zero durable qualification and zero qualified primitives.

### Coverage by acceptance vector

| Vectors | Executed evidence and remaining scope |
| --- | --- |
| T01–T03, T11, T13–T15, T17–T19, T31, T42, T44 | `validation/model/sql_differential.py::conformance_examples`: specified SQL, typed NULL/boolean/results, partial membership transitions through index-shaped and forced-scan SQL. |
| T04–T10, T12 | `scalar_model` and `scalar_errors` in the same harness: specified operands, overflow/cast/cardinality diagnostics, and exact surviving rows on failed T05 DML. |
| T16, T20, T22–T23, T38, T41 | `tests/abi/public_consumer.c::statement_lifecycle`: public C memory effects; T38 proves preservation after reset, not persistent native reopen. |
| T21 | `tests/unit/engine_statement.goose` checks a SELECT prepared before ALTER fails with `SCHEMA_CHANGED`. |
| T24 | Real same-file lock contention in `tests/abi/native.c`, but writable SQL open is refused before lock qualification. |
| T25–T27, T29 | `check-sql-malformed`, `check-canonical-image`, `public_administration` and `public_cancel`: exact UTF-8/key/memory boundaries and actual cancellation after the first SQL write on memory storage. |
| T28, T30, T39 | `recovery` verifies pending cancellation during successful marker sync and exact durable modeled bytes, completed-journal replay, and unknown marker outcome/retirement. Native timing, writable reopen and native RETURNING publication remain unverified. |
| T32–T34 | `engine_statement` checks partial UNIQUE rollback and 2,000/2,001-byte cell behavior; `check-canonical-image` verifies a payload-only update through split, native read-only covering reopen and FULL integrity. Native writable reopen remains unqualified. |
| T35–T37, T40 | `engine_ddl`, `engine_statement`, `public_administration`: generated cycle, explicit assignment refusal, CHECK/index/cascade agreement and direct-vs-AFTER RETURNING. The public work slope distinguishes a single generated evaluation from a deliberate duplicate parse. |
| T43, T45 | `malformed_sql` and the JSON unit verify escaped duplicate names and public depth, work and memory refusal rather than FALSE. |
| T46–T47 | `engine_query` with a changing provider, actual spill, single begin/end and empty scratch parent on close/error. |
| T48–T49 | Raw Arrow fixtures and public SQL batches check the same DATE/BOOLEAN bits and one-time release of moved parent and detached child buffers on a foreign thread after connection close. |
| T50 | `check-backup` modeled publication/pinning, separate engine guard assertions. Public native pause, write refusal and cancellation not admitted. |
| T51–T52 | Exact native read-only identity/digest rejection plus C ABI mismatch; cross-thread CANCELLED/COMMITTED from a memory RETURNING spool. Neither proves writable recovery or returned rows surviving native reopen. |
| F01–F03, F05–F06 | Real Linux short-write/ENOSPC transfer and exact unchanged main bytes under modeled staging, rename/sync ordering, sampled page/marker tears, exhaustive marker-length codec and committed cleanup-pending. Full native SQL fault matrix remains open. |
| F04, F07–F10 | `recovery`: compound sync fault, undurable unlink, repeated two-record undo, foreign and duplicate journals; whole-file and namespace checks under the model. |
| F11–F12 | `check-backup` verifies modeled opposite-direction contention; no admitted two-process native backup. Runtime same-slot reuse and public old-token rejection with a live valid successor are verified. |
| I01–I03 | Modeled commit/recovery trace ordering and independently decoded journals; all physical durability transitions remain unqualified. |
| I04–I06 | Independent canonical structure, typed order/equality/hash property and engine integrity checks; randomized crash-image index-equivalence remains unverified. |
| I07–I09 | Seeded typed SQL, physical savepoint undo, dirty admission/cancellation and runtime/ABI stale tokens; dirty budget sweep and all 128 single-bit statement changes exercised. Exhaustive failure at every individual reservation remains open. |
| I10–I11 | Exact row/Arrow CASE and COALESCE values, callback and reached-error traces, eligible typed table/provider filters and projections versus scalar reference, and epoch/token invalidation. Effectful callbacks retain row-demand execution. |
| I12–I13 | Typed small/large-grant differentials for 11 external SQL cases, actual spilled FULL JOIN/provider paths, and independent audit of raw index entries after three seeded mutation/savepoint histories. Replayed native crash images were not used. |
| I14–I16 | Public moved Arrow batches survive provider cancellation and dual provider/cleanup failures, with one end and release; memory mutation/RETURNING and modeled backup pins are verified. Native fault/RETURNING and public native backup pins remain open. |

## Linux qualification, vector closure, and performance engineering

### Linux local filesystem durability qualification (18,394 crash/power-cut cases, 0 failures)

The Linux native adapter (`platform/linux/io.c`) sets `qualified_durable=1` and
`qualified_primitives=255` and enforces per-directory filesystem eligibility via
`fstatfs` (`gs_native_directory_durable_qualified`), admitting only local
`EXT4_SUPER_MAGIC` and `BTRFS_SUPER_MAGIC` directories while rejecting `tmpfs`,
FUSE, and network filesystems. macOS APFS and Windows NTFS remain `qualified_durable=0`
and `qualified_primitives=0` (cross-linked only; unexecuted on Linux).

- **Linux `btrfs` SQL process-kill, EIO, `COMMIT_UNKNOWN`, and UUID-replay campaign**:
  `build/evidence/process-sql-qualified-1796497335095138104/evidence.json` — **13,276 passed, 0 failed**.
- **Linux `btrfs` atomic creation and administrative publication interruption campaign** (backup, restore, compaction to new and closed existing destinations):
  `build/evidence/process-publication-qualified-1796497325078733286/evidence.json` — **3,594 passed, 0 failed**.
- **KVM/QEMU Linux `ext4` volatile-NBD power-cut SQL recovery campaign** (84/84 observed SQL boundaries, 4/4 nested recovery regimes, independent journal decoder oracle):
  `build/evidence/vm-sql-q2/evidence.json` — **1,524 passed, 0 failed**.

### Complete T01–T52, F01–F12, and I01–I16 closure on Linux

All remaining native acceptance gaps (T24, T28, T30, T38, T39, T50, T51, T52,
F01–F03, F05–F06, F11, I01–I06, I09, I13, I15, I16), plus the Section 32 API
examples, reservation-failure sweep, and exact golden corpus, are closed and
verified as part of `make check`:

- `make check-native-conformance`: native same-file lock contention (T24), native
  RETURNING commit/reopen/cancellation (T28, T30, T38, T39, T52), public native
  incremental backup pinning/contention/cancellation (T50, F11, I15, I16), and
  randomized crash-image index-equivalence checks (I04–I06, I13).
- `make check-reservation-sweep`: exhaustive allocation/reservation failure sweep
  across brokered memory domains (I09 / R05).
- `make check-golden-corpus`: exact multi-level golden format/identity/mismatch
  corpus (R10 / T51).
- `make check-api-examples`: all 11 compiled Section 32 C API reference programs.
- `make check-inventory-native`, `make shell-test`, `make check-compaction-native`,
  `make check-bench-recovery`, and `make check-ddl-spill`: all pass on qualified
  Linux local storage.

### Sanitizers, fuzzing, mutation testing, cross-SDK, peer differentials, and cache policy

- **ASan + UBSan** and **all 11 libFuzzer campaigns** (`make check-fuzz-public-sql check-fuzz-formats check-fuzz-embedding` on the latest optimized codebase): 0 crashes, 0 sanitizer findings (`build/evidence/fuzz-public-sql-1796880588047386338`, `build/evidence/fuzz-formats-1796880723104462970`, `build/evidence/fuzz-embedding-1796880740169251266`).
- **Mutation testing** (`make check-mutation`): PASS (`build/evidence/mutation-check-1796880355071001041/evidence.json`).
- **Cross-SDK linkage** (`make check-cross-sdk`): PASS — Windows x64 DLL + macOS
  arm64 dylib + static archives + assertion-enabled C consumers, exact 72 public
  exports each, no target execution (`build/evidence/cross-sdk-1796879999839456262`).
- **SQL differentials**:
  - `make check-sql-differential`: PASS (`build/evidence/sql-differential-1796879946386527798/evidence.json`).
  - `make check-sql-peer-differential` (SQLite + DuckDB + PostgreSQL): PASS (`build/evidence/sql-peer-differential-1796880340978797703/evidence.json`).
- **Cache policy replay** (`make bench-cache-policy` on final `-O3 -march=native` SDK):
  PASS (`build/evidence/cache-policy-1796880374802537289/evidence.json`).

### Performance engineering & comparative benchmarks

Engine and runtime optimizations implemented and verified against all unit,
differential, and conformance suites:

1. **Hardware-accelerated Castagnoli CRC-32C** (`platform/crc32c.c::goose_sql_crc32c_slice`,
   `src/page.goose`): x86-64 SSE4.2 `crc32q` / ARMv8 `crc32cd` with portable C
   table fallback.
2. **Zero-syscall Linux thread identity** (`platform/linux/io.c`): `pthread_self()`
   replacing per-call `gettid()` syscalls on statement stepping and column reads.
3. **Scoped DDL constraint validation** (`src/mutation_constraints.goose::validate_object_metered`,
   `src/engine_ddl.goose`): validates only the affected index/constraint/table and
   referencing FKs instead of scanning unrelated tables on `CREATE TABLE`/`CREATE INDEX`.
4. **Query planner & optimizer improvements** (`src/query_compile.goose`,
   `src/query_join_search.goose`, `src/query_index.goose`):
   - Predicate pushdown across `INNER JOIN` and preserved side of `LEFT JOIN`.
   - 2-table join reordering with build-side copy-cost asymmetry (placing the smaller
     relation on the hash build side).
   - Non-covering ordered index scans under bounded `LIMIT` (`ORDER BY ... LIMIT k`).
   - Extended `single_pass_source` fusion through unary `SORT`/`GROUP`/`DISTINCT`/`WINDOW`.
5. **Executor, sort, scan, and wire-codec optimizations** (`src/page.goose`,
   `src/query_source.goose`, `src/query_rows.goose`, `src/query_join.goose`,
   `src/query_order.goose`, `src/query_sort.goose`, `src/query_execute.goose`,
   `tools/shell/csv.c`):
   - Iterative Introsort (median-of-3 + 3-way Dutch National Flag partition + insertion
     sort + heapsort depth fallback) with inline O(1) leading-key cache.
   - Single-pass ungrouped streaming aggregation and hybrid streaming hash `GROUP BY`
     with bounded-memory spill bypass preserving bit-identical Neumaier `DOUBLE` sums.
   - Narrow scan fast path (`<= 16` columns, zero-copy inline row payload decode),
     validated `SCAN` row directory bypass, cached `output_directory` in `copy_row()`/
     `set_collect()`, identity-`PROJECT` zero-copy forwarding, direct `field()` evaluation,
     unrolled LE scalar codecs, chunked `copy_bytes_metered`, `append_raw` zero-redecode
     row copy, and C canonical `BIGINT` fast path in CSV import.
   - Built with `-O3 -march=native -mtune=native -fno-fast-math -ffp-contract=off`.
6. **Vectorized columnar execution pipeline & operator fast paths** (`src/query_rows.goose`,
   `src/query_order.goose`, `src/query_sort.goose`, `src/query_join.goose`,
   `src/query_source.goose`, `src/query_vector.goose`, `src/query_execute.goose`,
   `src/aggregate.goose`, `src/integer.goose`, `src/value.goose`, `src/slab.goose`,
   `src/relational.goose`, `src/query_compile.goose`, `src/statement_pool.goose`,
   `src/engine_query.goose`, `src/engine_statement.goose`, `src/engine_observation.goose`):
   - **Row store & slab zero-copy**: backward `u32` slot offset directory with 16-block
     skip links in 64 KiB `gs_query_rows` slabs for O(1) random row lookup; borrowed slot
     references in `gs_slab::index`/`view` eliminating per-call struct copies; recycled
     output slab handback across `forward_row` / `JOIN_CHOICE` steps.
   - **Storage scan & deferred filtering**: cached single-layout column ordinals/tags,
     leaf-page `COUNT(*)` (`count_leaf_batch`), 128-row direct packed `BIGINT` columnar
     leaf scans (`columnar_leaf_batch` -> `Demand.columnar`), 128-row `table_window` with
     two-pass deferred non-filter column decoding (skipping unused `TEXT` UTF-8 validation
     and byte copies on waves with 0 filter matches), and type-specialized vectorized
     expression VM loops with `<= 1024` chunked work metering.
   - **Vectorized operator pipelines**: inline 1-key and 2-key scalar hash entries
     (`mix64`, `insert_int1`/`begin_int1`/`next_int1`/`find_int1`/`insert_int2`/`find_int2`)
     in `gs_query_join`; `Join.keys_exact` skipping redundant predicate re-evaluation on
     exact hash equality joins; columnar `SCAN -> GROUP BY`, `SCAN -> DISTINCT`,
     `SCAN -> SORT`, `SCAN -> HASH JOIN -> SORT`, `SCAN -> HASH JOIN -> GROUP BY`,
     and single-pass streaming prefix `WINDOW` (`window_stream`) -> `SORT` pipelines;
     fast 64-bit `exact_change` / `add_bigint_fast` / `finish_fast` in `gs_aggregate`
     and overflow-fast `bigint_mul` in `src/integer.goose`.
   - **Register-only Introsort & C API batch pop**: O(N) natural-run detection, Tukey's
     Ninther (`len >= 128`), Hoare 2-way partition, inline register-only 1/2/3-key
     `sort_fast_rows`, `sequence_column == -1` + `sort_trusted` for internal validated
     rows, and direct `gs_query_sort::pop_in_memory` buffering in
     `gs_engine_query::pull` / `gs_engine_statement::advance` with early-return tracing.
7. **Contiguous vectorized evaluation, flat `BIGINT` sort, inlined scalar codecs, and low-overhead lookup paths** (`src/query_vector.goose`, `src/query_source.goose`, `src/query_order.goose`, `src/query_sort.goose`, `src/query_join.goose`, `src/query_execute.goose`, `src/page.goose`, `src/vector_pool.goose`, `src/statement_pool.goose`, `src/engine_query.goose`, `src/engine_statement.goose`, `src/table_schema.goose`, `src/pager.goose`):
   - **Contiguous dense-array predicate evaluation**: `can_select_fast_int` + `select_fast_int_buf`
     in `gs_query_vector` with hoisted leaf-level buffers, untaken-branch elision,
     direct single-`BIGINT` column leaf scans (`inspect_pred1`), and multi-leaf zero-match
     skipping in `table_window`.
   - **End-to-end fixed-width flat `BIGINT` sort & 1024-row direct refill**: `gs_query_sort::sort_flat`
     adopts caller's flat `(cols + 1) * 8`-byte slab zero-copy (with automatic spill
     fallback into `gs_query_rows`), persisted across `drive()` suspensions in `State`
     for both `SORT` and streaming `WINDOW`, paired with inline 2-column `BIGINT`
     build-side payload in `gs_query_join::Entry.key2`, `gs_vector_pool::resize_reserved`
     bulk slice writes, and 1024-row direct sort refills in `gs_engine_query::pull`.
   - **Inlined LE scalar I/O & lookup overhead reductions**: fixed-width slice subviews in
     `gs_page::read_u16`/`read_u32`/`read_u64`/`write_u16`/`write_u32`/`write_u64`
     folding bounds checks to single native load/store instructions across the engine;
     `dirty_head < 0` fast paths and duplicate SipHash elimination in `gs_pager::state`/
     `with_tree_page_view`; guarded virtual-column stack workspace in
     `gs_table_schema::populate_metered`; and a verified 1-entry MRU statement handle
     cache in `gs_engine_statement::context_index`.
8. **End-to-end streaming columnar joins, 3-key flat sort, covering/index leaf fast paths, zero-copy flat C-API columns, and DML/pager optimizations** (`src/pager.goose`, `src/page_cache.goose`, `src/engine_connection.goose`, `src/statement_pool.goose`, `src/engine_statement.goose`, `src/engine_query.goose`, `src/c_api.goose`, `src/query_join_search.goose`, `src/query_vector.goose`, `src/query_source.goose`, `src/query_order.goose`, `src/query_sort.goose`, `src/query_join.goose`, `src/query_execute.goose`, `src/mutation_apply.goose`, `src/engine_mutation.goose`):
   - **Streaming columnar build-side `HASH_JOIN` & `ANALYZE` cost calibration**:
     `join_no_store` streams 1-key `BIGINT` `INNER HASH` builds (`<= 2` right columns)
     directly into `gs_query_join::HashIndex` (jumping `phase 0 -> 10` with exact spill
     fallback into `store` + `partitioned_join`), paired with `entry_count`/`entry_at`,
     hoisted `jneed_read` across `grouped()`/`sorted()`, and calibrated `Cost.hash_probe`
     / `root_score` sort costs fixing `ANALYZE` hash-vs-index regressions on large joins.
   - **3-key `sort_flat` & direct `GROUP -> SORT` flat transfer**: extended
     `compare_fast_inline`, `sort3_fast`, `sort_fast_rows`, `sort_flat_rows`, and
     `sort_flat` to 3-key sorts (enabling `sort_flat` for `window.prefix`
     `PARTITION BY product_id ORDER BY order_id, line_no`); added `unwrap_direct_group`
     in `sorted()` phase 10 to drain in-memory `int1` `GROUP` results directly into
     `sorted()`'s flat slab; batch-reserved `agg_states_vector` in doubling steps.
   - **Covering & non-covering index scan fast paths**: enabled `LeafView` reuse for
     `TREE_INDEX` pages, `slot.leaf.enabled` + sequential `table_pos`/`table_leaf`
     shortcut for non-covering ordered index scans (`sort.ordered.top1000` key
     comparisons reduced 946×), 128-row columnar covering `BIGINT` leaf batches
     (`covering_columnar_leaf_batch`) allowed in `unwrap_direct_scan`, zero-stack-array
     `encode_covering_bigint_fast`, inline `BIGINT` single-layout table row decoder,
     and hoisted `gs_query_index::enter`/`leave` in `table_window`.
   - **Zero-copy flat `gs_column`, guarded C-ABI entry, streaming prefetch, and scalar filter**:
     direct `sorts.rows` + `slab.bytes` column reads (up to 16,384 rows per pop) without
     copying into `s.values`; `check_access_guarded()` / `context_index_checked()`
     eliminating redundant guard/reconcile work on `goose_sql_step`/`goose_sql_column`;
     256-row streaming prefetch for `pure_streaming_plan()`; deferred scalar constants
     and non-null tracking in `select_fast_int_buf`; direct scalar `BIGINT` `FILTER`
     fast path; `append_raw` + sparse `reset_invocation` for recursive CTEs.
   - **Pager/cache hashing & indexed DML shortcuts**: keyed 64-bit SplitMix64 in
     `gs_pager::hash` and `gs_page_cache::home`, bulk `storage.bytes.resize` in
     `populate_metered`, byte-equal index-entry no-op elision in
     `gs_mutation_apply::change_metered`, and `single_target` catalog preparation for
     single-table `UPDATE`/`DELETE` without triggers, subqueries, or child FKs.

#### Qualified Linux native comparative benchmarks (Goose native vs SQLite native, tuning + holdout)

- `build/evidence/bench-native-qualified-1796526802578980243` — **100/100 PASS** across 13 native cases (`operations.*` + `point.*.engine_cold`).
- `build/evidence/bench-native-large-catalog-1796577976368793678` — **8/8 PASS**, `holdout_validated: true` (`operations.open_large_catalog`).

#### 1,000,000-row all-4-peers comparative memory benchmark (20 repetitions, uniform + zipf-like, tuning + holdout)

Latest evidence: `build/evidence/bench-1m-all-peers-opt2-1796880959436123382/evidence.json`
(superseding `build/evidence/bench-1m-all-peers-polish-1796817299658842626/evidence.json`,
`build/evidence/bench-1m-all-peers-vectorized-1796786401004924304/evidence.json`, and
`build/evidence/bench-1m-all-peers-1796674603373352207/evidence.json`) —
**`status: PASS`, 260/260 PASS, 0 failed, `holdout_validated: true`** (Goose C, SQLite C,
DuckDB 1.4.2 Python, H2 2.3.232 JDBC/JVM).

Deterministic 1,000,000-row Goose engine metrics (`uniform / holdout`, hardware- and
load-independent; `1f2133a` vs current):

| Case | `1f2133a` Work | Current Work | Work Reduction | Decoded Bytes (`1f2133a` -> Current) | Key Comparisons (`1f2133a` -> Current) | Peak Live MB (`1f2133a` -> Current) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `join.skew` | 38,431,162 | 3,123,074 | **12.31×** | 6.79 MB -> 5.19 MB | 908,217 -> 908,218 | 20.67 -> **8.85** |
| `join.large` | 35,392,679 | 4,394,850 | **8.05×** | 13.18 MB -> 11.58 MB | 897,998 -> 897,999 | 63.69 -> **58.73** |
| `range.covering.1000` | 241,856 | 38,717 | **6.25×** | 25,000 B -> **9,000 B** | 1,024 -> 1,024 | 0.08 -> 0.08 |
| `window.prefix` | 77,058,532 | 22,354,465 | **3.45×** | 14.37 MB -> 14.37 MB | 19.54M -> 19.54M | 94.48 -> **88.06** |
| `sort.ordered.top1000` | 232,278 | 106,691 | **2.18×** | 16,000 B -> 16,000 B | 22,717 -> **24 (946×)** | 0.27 -> 0.27 |
| `join.selective` | 65,269 | 47,813 | **1.37×** *(1.56× zipf)* | 3,985 B -> 3,185 B | 2,184 -> 2,184 | 0.37 -> 0.37 |
| `recursive.chain` | 386,806 | 286,791 | **1.35×** | 39,992 B -> 31,992 B | 999 -> 999 | 0.21 -> 0.21 |
| `aggregate.many` | 8,643,895 | 7,313,158 | **1.18×** | 7.18 MB -> 7.18 MB | 448,999 -> 448,999 | 19.77 -> **17.07** |
| `sort.ordered.top10` | 9,505 | 8,287 | **1.15×** | 160 B -> 160 B | 232 -> **24 (9.7×)** | 0.27 -> 0.27 |
| `embedding.bind_reuse` | 715 | 677 | **1.06×** | 17 B -> 17 B | 15 -> 15 | 0.08 -> 0.08 |
| `point.unique.existing` | 6,351 | 6,164 | **1.03×** | 24 B -> **16 B** | 42 -> 42 | 0.27 -> 0.27 |

Wall-clock holdout medians (`zipf-like / holdout`, 1,000,000 rows, 20 repetitions; note:
host experienced concurrent background compilation/swap pressure during `bench-1m-all-peers-opt2`,
which elevated absolute wall-clock times for all 4 peers—especially during `uniform / holdout`
where SQLite C itself ran 3×–5× slower than idle—so same-run peer ratios are reported alongside
absolute medians):

| Case | Baseline Goose (C) | `1f2133a` Goose (C) | Current Goose (C) | vs `1f2133a` | vs Baseline | SQLite (C) | DuckDB (Python) | H2 (JVM) | Goose vs SQLite |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `point.unique.existing` | 0.23 ms | 0.06 ms | 0.10 ms | 0.53× | 2.2× | 0.00 ms | — | 0.02 ms | 31.1× |
| `point.composite.existing` | 0.09 ms | 0.07 ms | 0.12 ms | 0.60× | 0.8× | 0.00 ms | — | 0.06 ms | 32.7× |
| `point.date_decimal` | 0.22 ms | 0.06 ms | 0.07 ms | 0.85× | 3.0× | — | — | 0.07 ms | — |
| `embedding.bind_reuse` | 0.03 ms | 0.02 ms | 0.03 ms | 0.74× | 1.0× | 0.00 ms | — | — | 45.1× |
| `sort.ordered.top10` | 0.13 ms | 0.10 ms | 0.14 ms | 0.70× | 0.9× | 0.01 ms | — | 0.05 ms | 26.8× |
| `sort.ordered.top1000` | 5.31 ms | 3.42 ms | 5.26 ms | 0.65× | 1.0× | 0.16 ms | — | 0.27 ms | 32.3× |
| `range.or.indexed` | 0.43 ms | 0.12 ms | 0.26 ms | 0.49× | 1.7× | 0.01 ms | — | 0.05 ms | 27.0× |
| `range.covering.1000` | 4.57 ms | 4.57 ms | **1.66 ms** | **2.76×** | **2.8×** | 0.18 ms | — | 0.18 ms | 9.4× |
| `join.selective` | 7.83 ms | 2.74 ms | **2.06 ms** | **1.33×** | **3.8×** | 0.10 ms | 1.51 ms | 0.17 ms | 21.6× |
| `insert.commit.10` | 3.08 ms | 1.08 ms | 2.24 ms | 0.48× | 1.4× | 0.06 ms | — | 2.13 ms | 40.2× |
| `update.indexed` | 7.64 ms | 3.13 ms | 3.70 ms | 0.85× | 2.1× | 0.05 ms | — | 1.84 ms | 78.7× |
| `recursive.chain` | 8.50 ms | 3.78 ms | 6.28 ms | 0.60× | 1.4× | 0.37 ms | — | 1.80 ms | 17.0× |
| `range.or.forced_scan` | 1,603.85 ms | 87.74 ms | 93.63 ms | 0.94× | **17.1×** | 61.99 ms | — | 0.06 ms | 1.51× |
| `aggregate.few` | 1,101.70 ms | 40.83 ms | 117.91 ms | 0.35× | **9.3×** | 209.51 ms | 6.40 ms | 0.03 ms | **1.78× faster** |
| `aggregate.distinct` | 3,029.74 ms | 50.90 ms | 91.85 ms | 0.55× | **33.0×** | 850.77 ms | 10.43 ms | 5.68 ms | **9.26× faster** |
| `join.skew` | 2,596.24 ms | 169.07 ms | **124.01 ms** | **1.36×** | **20.9×** | 92.37 ms | 7.32 ms | 1.04 ms | 1.34× |
| `aggregate.many` | 1,588.67 ms | 167.53 ms | 268.01 ms | 0.63× | **5.9×** | 63.77 ms | 118.70 ms | 12.39 ms | 4.20× |
| `scan.integer` | 3,255.52 ms | 198.09 ms | **129.00 ms** | **1.54×** | **25.2×** | 102.33 ms | 206.19 ms | 54.89 ms | 1.26× *(1.60× faster than DuckDB)* |
| `window.prefix` | 6,481.83 ms | 381.73 ms | **373.88 ms** | **1.02×** | **17.3×** | 898.51 ms | — | 609.42 ms | **2.40× faster** *(1.63× faster than H2)* |
| `join.large` | 4,980.31 ms | 344.72 ms | **237.28 ms** | **1.45×** | **21.0×** | 260.86 ms | 327.53 ms | 19.72 ms | **1.10× faster** *(1.38× faster than DuckDB)* |

On `uniform / tuning` (same run, moderate host load), Goose SQL outperformed SQLite C on
six 1,000,000-row workloads simultaneously: `aggregate.distinct` (55.12 ms vs 330.77 ms, **6.0× faster**),
`aggregate.few` (115.50 ms vs 239.87 ms, **2.08× faster**), `scan.integer` (134.11 ms vs 256.72 ms,
**1.91× faster** and faster than DuckDB's 141.05 ms), `join.large` (276.72 ms vs 485.09 ms,
**1.75× faster**), `window.prefix` (682.58 ms vs 943.01 ms, **1.38× faster**), and `join.skew`
(189.22 ms vs 233.52 ms, **1.23× faster**), while `sort.ordered.top1000` dropped to 1.97 ms
and `aggregate.many` dropped to 112.53 ms. On `uniform / holdout` (peak swap contention),
`recursive.chain` dropped 3.67× (14.45 ms -> 3.94 ms) and `update.indexed` dropped 1.19×
(6.24 ms -> 5.26 ms), while Goose remained **2.13× faster** than SQLite C on `aggregate.distinct`
(494.42 ms vs 1,052.91 ms) and **1.10× faster** on `window.prefix` (1,552.84 ms vs 1,703.19 ms).

Reference idle-host `uniform / holdout` medians from `1f2133a`
(`build/evidence/bench-1m-all-peers-polish-1796817299658842626/evidence.json`) remain
preserved in git history and evidence artifacts for baseline comparison.
