# Goose SQL

Goose SQL is an embedded SQL engine written in [Goose](https://github.com/aardappel/goose). It runs inside the host application, without a separate database server. Applications can use the [C SDK](docs/api.md) or the [Goose source package](docs/api.md#goose-source-package). A [batch shell](tools/shell/README.md) runs SQL scripts and emits CSV or JSON.

## Project status

> [!IMPORTANT]
> Goose SQL is built and verified on Linux x86-64 with the pinned Goose v2026.5 compiler. Linux local `ext4` and `btrfs` filesystems are qualified (`qualified_durable=1`, `qualified_primitives=255`), and the full Linux `make check` suite passes. macOS APFS and Windows NTFS remain unexecuted and unqualified (`qualified_durable=0`), and Goose compiler-runtime OS OOM outside brokered arenas remains an embedding limitation.

On Linux, the native adapter reports `qualified_durable=1` and verifies per-directory filesystem eligibility via `fstatfs` (admitting local `EXT4_SUPER_MAGIC` and `BTRFS_SUPER_MAGIC` only; tmpfs, FUSE, and network filesystems remain gated). macOS and Windows adapters cross-link cleanly with exact 72-symbol export tables but keep `qualified_durable=0` until executed and qualified on their target platforms. The SQL dialect, C ABI, and on-disk format may still change before a tagged release.

## Build

The SDK build recipe targets Linux and macOS. It requires GNU Make, Git, CMake 3.27 or later, C11 and C++20 compilers, an archiver, `tar`, `patch`, and Python 3. The first compiler bootstrap needs network access.

From the repository root, build and check the [pinned Goose v2026.5 compiler](https://github.com/aardappel/goose/releases/tag/v2026.5):

```sh
mkdir -p build/tools/tmp
export TMPDIR="$PWD/build/tools/tmp"
make build/tools/goose-v2026.5/goose
build/tools/goose-v2026.5/goose --version
```

The [bootstrap script](tools/bootstrap_goose.sh) builds the pinned upstream source with the [concrete-root compiler fix](tools/goose-component-roots.patch), [native header dependency tracking](tools/goose-native-dependencies.patch), and a [packed-alignment fix for binary64 rounding](tools/goose-binary64-alignment.patch). It leaves the upstream checkout unchanged and does not use the `goose` on your `PATH`.

`make all` builds the static and shared SDK libraries, the `goossql` shell, and the [inventory example](examples/inventory/README.md). SDK consumers include [`goossql.h`](include/goossql.h), not a compiler-generated header.

### Try memory SQL

After `make all`:

```sh
printf '%s\n' 'SELECT 1 AS answer;' | build/public/goossql
```

Omitting the database argument opens a private in-memory database. The shell does not create a database file implicitly.

## Verification

Run `make check` for the complete Linux verification suite (debug/release units, C ABI and public static/shared consumers, native I/O and interruption campaigns, shell behavior and CSV transactions, memory and native inventory apps, SQL differential, malformed inputs, native conformance T01–T52/F01–F12/I01–I16, reservation sweep, golden corpus, canonical/compaction images, and all 11 Section 32 API examples). Run `make check-public` for static and shared C consumers, `make check-shell-csv` for CSV transaction behavior, and `make check-registry` for a source-only registry comparison.

`make check-sql-differential` compares the shell, C SDK and Goose source API
against SQLite on a shared typed SQL subset, and against SQLite and a
seeded transaction model for nested savepoints and cascading writes.
`make check-sql-peer-differential` adds pinned DuckDB and PostgreSQL.
`make check-mutation` runs targeted mutation testing against the test suite.
`make check-sql-malformed` exercises invalid
SQL and JSON, prepare limits and the JSON query-memory limit.
`make check-fuzz-public-sql` uses Clang/libFuzzer with ASan and UBSan for
separate bounded SQL preparation, execution, and JSON/Pointer campaigns on
Linux.
`make check-fuzz-formats` covers rows, pages, journal envelopes, streaming
recovery validation, stored expressions and spill blocks.
`make check-fuzz-embedding` covers provider batch validation and Arrow
ownership. Campaigns retain logs, seeds and resulting corpora under
`build/evidence`; they do not test durable commits.
`make check-shell-memory` runs typed scalar, cast, EXPLAIN and interchange
fixtures without native database creation; `make shell-test` additionally
exercises qualified native transactions, backup/restore/compaction, and offline migration.
`make check-model check-inventory-format` checks independent wire fixtures
and real read-only format rejection.
`make check-compaction-image` runs the independent file verifier on images
from the production compaction writer using the deterministic storage model.
`make check-canonical-image` opens SQL-generated production bytes through
both the independent verifier and the real native read-only shell.
`make check-version-info` compares the shell's build report with the
canonical registry and SDK build manifest.
`make check-api-examples` compiles and runs all 11 Section 32 API reference examples.
`make check-cross-sdk` cross-links the Windows x64 and macOS arm64 SDKs
and checks their export tables; it does not run either target.
`make bench-cache-policy` replays native read-only page demands comparing CLOCK vs S3-FIFO under the clean-cache byte ceiling.

## Documentation

| Guide | What it covers |
| --- | --- |
| [SQL reference](docs/sql.md) | Supported syntax, types, queries, schema changes, and exclusions |
| [Embedding APIs](docs/api.md) | C SDK, Goose source package, ownership, errors, and Arrow integration |
| [Shell reference](tools/shell/README.md) | Batch invocation, dot commands, and CSV/JSON workflows |
| [Inventory example](examples/inventory/README.md) | Independent C SDK and Goose source-package consumers |
| [Operations](docs/operations.md) | Durability qualification, locking, recovery, backups, and benchmark reproduction |
| [Catalog and file format](docs/catalog-format.md) | Catalog records, schema expressions, and format identity |
| [Requirements ledger](docs/requirements.md) | Recorded test evidence and unresolved acceptance requirements |
| [Design specification (PDF)](Goose_SQL_Research_Design_and_Implementation_Revised.pdf) | Design goals and acceptance criteria, not proof that they have been met |

## Reporting issues

Include the revision, OS and architecture, output of `goose --version` for the compiler used, and the smallest command or SQL script that reproduces the problem. Note whether it uses an in-memory or native database, and include the expected and actual results.

## License

No project license is included. Public visibility on GitHub is not an open-source license.
