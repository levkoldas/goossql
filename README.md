# Goose SQL

Goose SQL is an embedded SQL engine written in [Goose](https://github.com/aardappel/goose). It runs inside the host application, without a separate database server. Applications use the [C SDK](docs/api.md) for prepared statements, transactions, host-provided functions, and Arrow batch export. A [batch shell](tools/shell/README.md) runs SQL scripts and emits CSV or JSON.

## Project status

> [!IMPORTANT]
> Goose SQL is in development. The pinned Goose v2026.5 compiler builds, but it rejects a borrow during trigger preparation in [`src/engine_schema_prepare.goose`](src/engine_schema_prepare.goose#L191), so a fresh SDK build from this revision is blocked.

Native durability is not qualified on any platform. The native adapter reports `qualified_durable=0`, and persistent writes and publication are gated. Memory-only tests do not establish crash recovery or durability. The SQL dialect, C ABI, and on-disk format may change before release.

## Build

The SDK build recipe targets Linux and macOS. It requires GNU Make, Git, CMake 3.27 or later, C11 and C++20 compilers, an archiver, and Python 3. The first compiler bootstrap needs network access.

From the repository root, build and check the [pinned Goose v2026.5 compiler](https://github.com/aardappel/goose/releases/tag/v2026.5):

```sh
mkdir -p build/tools/tmp
export TMPDIR="$PWD/build/tools/tmp"
make build/tools/goose-v2026.5/goose
build/tools/goose-v2026.5/goose --version
```

The [bootstrap script](tools/bootstrap_goose.sh) pins the upstream source commit and builds it locally. It does not use the `goose` on your `PATH`.

`make all` is the entry point for building the static and shared SDK libraries, the `goossql` shell, and the [inventory example](examples/inventory/README.md). It currently stops at the SDK blocker above. SDK consumers include [`goossql.h`](include/goossql.h), not a compiler-generated header.

### Try memory SQL

If you already have a working `build/public/goossql` from a compatible build:

```sh
printf '%s\n' 'SELECT 1 AS answer;' | build/public/goossql
```

Omitting the database argument opens a private in-memory database. The shell does not create a database file implicitly.

## Verification

Run `make check-registry` for a source-only check of the format registry. `make check` is the complete verification suite; it is not green. SDK-dependent checks require a successful SDK build, and native persistence checks also require a qualified backend.

## Documentation

| Guide | What it covers |
| --- | --- |
| [SQL reference](docs/sql.md) | Supported syntax, types, queries, schema changes, and exclusions |
| [C API](docs/api.md) | Embedding, handles, ownership, errors, and Arrow integration |
| [Shell reference](tools/shell/README.md) | Batch invocation, dot commands, and CSV/JSON workflows |
| [Inventory example](examples/inventory/README.md) | Standalone C and Goose consumers of the C SDK |
| [Operations](docs/operations.md) | Durability qualification, locking, recovery, backups, and benchmark reproduction |
| [Catalog and file format](docs/catalog-format.md) | Catalog records, schema expressions, and format identity |
| [Requirements ledger](docs/requirements.md) | Recorded test evidence and unresolved acceptance requirements |
| [Design specification (PDF)](Goose_SQL_Research_Design_and_Implementation_Revised.pdf) | Design goals and acceptance criteria, not proof that they have been met |

## Reporting issues

Include the revision, OS and architecture, output of `goose --version` for the compiler used, and the smallest command or SQL script that reproduces the problem. Note whether it uses an in-memory or native database, and include the expected and actual results.

## License

No project license is included. Public visibility on GitHub is not an open-source license.
