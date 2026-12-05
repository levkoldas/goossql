# Inventory public-SDK consumer

This project exercises the integrated inventory scenario in specification section 28. The C applications consume public headers and an already-built library. The Goose report builds the importable source package and uses its application API; it does not call the C report program or link the C SDK.

## Build a fresh consuming project

Build the package and shell in the package repository first:

```sh
make public shell
```

Copy the public headers and library for the C consumers. The integration driver also stages `src/`, `platform/`, `include/` and `examples/inventory/` with their relative layout for the Goose consumer:

```sh
python3 tests/integration/inventory.py --mode memory --output /tmp/inventory-memory-evidence
python3 tests/integration/inventory.py --mode native --output /tmp/inventory-native-evidence
```

Output directories must not already exist. Override `--sdk-include`, `--sdk-library`, `--goose` and `--shell` to consume another build of the same contract. In the copied layout:

```sh
make -C /path/to/copied/examples/inventory \
  SDK_INCLUDE=/path/to/sdk/include SDK_LIBRARY=/path/to/sdk/lib/libgoossql.a all
make -C /path/to/copied/examples/inventory GOOSE=/path/to/goose goose-report
```

`inventory-goose-report --memory` reads a seeded private database. Without arguments the report reads an existing database named by `INVENTORY_DATABASE`. The memory integration check compares its typed output against the same expected rows used for the native cross-interface report checks.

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

The native gate is intentionally not bypassed: the integrated `native` scenario and commands that write or publish a database fail when `gs_capabilities().qualified_durable == 0`. Read-only format inspection does not require write qualification. A memory pass, compilation or an implemented capability bit is not a native qualification pass.

The physical commit/recovery-boundary harness owns actual native interruption scheduling and platform qualification. It can invoke these real public-SDK operations:

```sh
inventory create /fresh/run/inventory.gs
inventory place /fresh/run/inventory.gs 4d5aa000-0000-4000-8000-000000000001 1 1 2
inventory reconcile /fresh/run/inventory.gs
```

Creation seeds product 1 at stock 100/price 1250 and product 2 at stock 50/price 200. For the example order, a fully committed image contains order 1 (quantity 2, unit price 1250, generated total 2500, UUID above, receipt BLOB `00ff`), movement 1 (order/product 1, delta -2, same UUID), and product 1 stock 98. A precommit image contains neither row and stock 100. Product 2 remains stock 50. Partial combinations must never pass reconciliation.

`place` exits 0 for committed success or an already-present UUID whose ID/product/quantity match and whose database reconciles. It exits 17 on COMMIT_UNKNOWN, without retrying or querying that connection. Invoke the **identical** `place` command in a fresh process: its UUID lookup and argument validation occur before BEGIN; if present it reconciles without mutating, otherwise it performs the transaction once. Successful `reconcile` exits 0 only when every product's stock equals initial stock plus its movement sum, every order has exactly one matching movement (UUID, product and negative quantity), no movement is orphaned, and FULL integrity succeeds. Any violated assertion or unqualified native backend exits nonzero. Other engine errors stop rather than being retried as unknown commits.

A real harness must interrupt each journal preparation/before-image/data-sync/commit-marker/publication/cleanup boundary and each recovery write/sync/unlink boundary; reopen, reconcile, perform the UUID-aware retry, and require the committed example state exactly once. Modeled `tests/unit/recovery.goose` and `validation/model/testfs.goose` are not process-interruption evidence. This application adds no fault knobs and does not relabel modeled coverage as physical coverage.

## Isolated native publication commands

```sh
inventory create-empty DB
inventory inspect-empty DB
inventory backup SOURCE DEST
inventory restore SOURCE DEST
inventory compact SOURCE DEST
```

`create-empty` exclusively creates a fresh database without installing or seeding the inventory schema. `inspect-empty` requires an existing database, opens it read-only, and succeeds only after FULL integrity and verification of the initial sequence-zero, three-page state and empty user catalog.

`make check-inventory-format` opens an independently encoded current empty image and rejects six separately checksummed identity mismatches through the real read-only SDK. It does not call `create-empty` or exercise native writes.

Backup, restore and compaction open a clean, committed source read-only and publish a separate, closed destination; use a different path in an existing directory. Use the backup image as `restore`'s source. These two-path commands require confirmed publication and a returned manifest; they do not write a manifest sidecar or require one on restore. For a seeded inventory source, check each destination in a separate process with `inventory reconcile DEST` (including FULL integrity) and `INVENTORY_DATABASE=DEST ./inventory-report` (ordered, typed business rows). A publication error exits nonzero; an unknown publication outcome is not permission to retry without inspecting the destination.

## Verification status

Use `make check-inventory-memory` for the copied C scenario and independent Goose report. Use `make check-inventory-native` and the [native interruption campaigns](../../docs/operations.md#real-process-interruption) for separately recorded native evidence. A memory pass does not qualify the native backend.
