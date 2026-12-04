# Inventory public-SDK consumer

This project implements the integrated inventory scenario in specification section 28 (PDF extraction lines 4061–4086). Its C sources include only `goossql.h`; the build consumes only public headers and an already-built public library. No engine source modules, generated SDK headers or private controller APIs are used. `report.goose` is a separate Goose application calling its own public-C-SDK host adapter, not importing engine internals.

## Build a fresh consuming project

Build the package and shell in the package repository first:

```sh
make public shell
```

Then copy this directory and the four public headers/library into a fresh project, or use the integration driver, which does exactly that before invoking this project's own Makefile:

```sh
python3 tests/integration/inventory.py --mode memory --output /tmp/inventory-memory-evidence
python3 tests/integration/inventory.py --mode native --output /tmp/inventory-native-evidence
```

Output directories must not already exist. Override `--sdk-include`, `--sdk-library`, `--goose` and `--shell` to consume a different SDK installation. Direct standalone builds use:

```sh
make -C /path/to/copied/inventory \
  SDK_INCLUDE=/path/to/sdk/include SDK_LIBRARY=/path/to/sdk/lib/libgoossql.a all
make -C /path/to/copied/inventory \
  SDK_INCLUDE=/path/to/sdk/include SDK_LIBRARY=/path/to/sdk/lib/libgoossql.a \
  GOOSE=/path/to/goose goose-report
```

The Goose report target emits its own standalone program with the public Goose compiler, compiles its C adapter against the public include directory, and links the public SDK. This does not use the SDK compiler-generated header.

## Scenario and independent oracles

`inventory memory` exercises the SQL, transaction, constraint, reused binding, provider, Arrow and FULL integrity portions using a real private-memory database. It does **not** claim native durability, backup or recovery qualification.

`inventory native DB BACKUP RESTORE COMPACT` creates DB and exercises the same SQL scenario, closes/reopens DB, performs a one-page incremental backup, attempts a write during the pause and requires BUSY, resumes/publishes, restores into the supplied fresh directory, compacts into another closed destination and runs FULL integrity on each opened image. Parent directories must exist and all four destination files must be absent.

The schema has named primary/unique/CHECK/deferred-FK constraints, a stored order total, a stored JSON-pointer-derived product category, and a partial `INCLUDE` index for active products. Reports reuse bound parameters; one report joins products/orders and computes a partitioned running window total. The same product query runs with the covering index and again after dropping its only matching access path: real statement counters require index probes for the former, zero probes and table rows scanned for the latter. Expected ordered values are checked in both paths before rebuilding the index.

The order operation checks available stock, changes stock, inserts the order and matching movement in one explicit transaction. Its generated-value `RETURNING` is fully consumed and finalized before COMMIT. A separate multirow autocommit `RETURNING` is finalized after its first row; both affected rows are verified and native mode rechecks them after reopening.

The immediate stock CHECK test runs the same failing multirow UPDATE in both transaction modes. In AUTOCOMMIT it requires `TRANSACTION_ROLLED_BACK`, unchanged stock in both rows and an AUTOCOMMIT connection: the failed write's implicit transaction has ended, so expecting `STATEMENT_ROLLED_BACK` there would misreport its scope. Inside BEGIN it first makes a successful uncommitted stock change, then requires `STATEMENT_ROLLED_BACK`, unchanged stock relative to that pending change and a still-open transaction. Explicit ROLLBACK must restore the original stocks and AUTOCOMMIT state. Deferred FK tests separately require `TRANSACTION_OPEN` after a failed COMMIT, preserving the pending row, then exercise repair/commit and a separate rollback.

The supplier provider snapshots exactly two external rows into fixed storage, changes the live external source after acquisition, respects both row and byte bounds, and reports from the captured snapshot. Its row and Arrow results are compared cell-for-cell. One Arrow batch remains readable after finalizing the statement, unregistering the provider and closing the connection; a native pthread releases it without any Goose entry. Shutdown must remain BUSY until that release is joined.

Native integration runs separate C, Goose and shell processes against source, backup, restore and compacted images. Reports preserve column order/names, public type/precision/scale, NULL, BOOLEAN versus BIGINT, TEXT versus BLOB and ordered row values; results must match both one another and independent expected business rows. The saved `typed-report.tsv` files are host interchange evidence, not engine file fixtures.

Finally, six copied database images independently mutate the current format, SQL, catalog, key, checksum or registry identity. Each image receives a **correct** CRC32C using the existing independent decoder oracle (RFC 3720 Appendix B.4). Opening must return FORMAT_UNSUPPORTED. Every preexisting artifact's name and bytes must remain unchanged, and only the documented persistent `.gslock` sibling may be newly published.

## Real process interruption and COMMIT_UNKNOWN

The native gate is intentionally not bypassed: create/place/reconcile/native commands fail when `gs_capabilities().qualified_durable == 0`. A memory pass, compilation or implemented capability bit is not a native qualification pass. No fake failure controls, successful no-ops or green skips are provided.

The physical commit/recovery-boundary harness owns actual native interruption scheduling and platform qualification. It can invoke these real public-SDK operations:

```sh
inventory create /fresh/run/inventory.gs
inventory place /fresh/run/inventory.gs 4d5aa000-0000-4000-8000-000000000001 1 1 2
inventory reconcile /fresh/run/inventory.gs
```

Creation seeds product 1 at stock 100/price 1250 and product 2 at stock 50/price 200. For the example order, a fully committed image contains order 1 (quantity 2, unit price 1250, generated total 2500, UUID above, receipt BLOB `00ff`), movement 1 (order/product 1, delta -2, same UUID), and product 1 stock 98. A precommit image contains neither row and stock 100. Product 2 remains stock 50. Partial combinations must never pass reconciliation.

`place` exits 0 for committed success or an already-present UUID whose ID/product/quantity match and whose database reconciles. It exits 17 on COMMIT_UNKNOWN, without retrying or querying that connection. Invoke the **identical** `place` command in a fresh process: its UUID lookup and argument validation occur before BEGIN; if present it reconciles without mutating, otherwise it performs the transaction once. Successful `reconcile` exits 0 only when every product's stock equals initial stock plus its movement sum, every order has exactly one matching movement (UUID, product and negative quantity), no movement is orphaned, and FULL integrity succeeds. Any violated assertion or unqualified native backend exits nonzero. Other engine errors stop rather than being retried as unknown commits.

A real harness must interrupt each journal preparation/before-image/data-sync/commit-marker/publication/cleanup boundary and each recovery write/sync/unlink boundary; reopen, reconcile, perform the UUID-aware retry, and require the committed example state exactly once. Modeled `tests/unit/recovery.goose` and `validation/model/testfs.goose` are not process-interruption evidence. This application adds no fault knobs and does not relabel modeled coverage as physical coverage.

## Verification status

These sources and commands are acceptance implementation, not executed evidence. No build, test, formatter or lint was run while adding them. The parent verification phase must build the public SDK first, then run both consuming-project modes and the real platform interruption harness. Until actual backend qualification and that physical harness pass, native acceptance remains incomplete, not skipped or overridden.
