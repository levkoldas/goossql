# Public C API shell

The shell links only `include/goossql.h` and the public library. It does not include generated or private headers, call native controller functions, or open files through SQL. CSV and script files are host-owned streams.

## Build and fixtures

After building `build/public/libgoossql.a`, compile the shell with the same platform link libraries as the public consumers:

```sh
cc -std=c11 -O2 -Wall -Wextra -Werror -Iinclude \
  tools/shell/main.c tools/shell/split.c tools/shell/csv.c tools/shell/support.c \
  tools/shell/migrate.c \
  build/public/libgoossql.a -o build/public/goossql -lm -pthread
python3 tests/shell/behavior.py build/public/goossql
```

The Make target is `shell`, producing `build/public/goossql`. `check-shell-csv` runs the in-process memory CSV transaction consumer; `shell-test` also runs the Python command above, including native cases that require actual durable qualification and currently fail that prerequisite. The Python fixture accepts an explicit executable path and needs only Python's standard library. Source creation is not runtime verification.

## Invocation and scripts

```text
goossql [--create|--read-only] [--json] [DATABASE|-] [SCRIPT|-]
goossql --migrate SOURCE CLOSED_DEST PLAN
```

Omitted `DATABASE` or `-` selects a private memory database. Otherwise the database must exist, unless `--create` explicitly requests creation. Omitted `SCRIPT` or `-` reads standard input. This is a streaming batch shell; it deliberately has no prompt that would contaminate redirected output. `--json` selects JSON query results; otherwise results are CSV with a header.

One forward, bounded lexical scan follows specification section 9: single-quoted strings and double-quoted identifiers escape quotes by doubling, backslashes have no SQL escape meaning, `--` comments end at LF, and `/* */` comments do not nest. Parentheses and CREATE TRIGGER bodies retain their internal semicolons. CASE/END expression nesting is distinguished from the trigger's final END. An optional final top-level semicolon is not required. The library remains responsible for SQL grammar/type checking. Each statement or dot command is limited to 1,048,576 bytes. Unterminated constructs, NUL and invalid UTF-8 are errors.

A dot command must start a line (leading horizontal whitespace is allowed), outside SQL and comments. Arguments may be single- or double-quoted, doubling the corresponding quote to include it. Backslash escapes the next byte only outside a quoted argument. SQL passed to `.export` is exactly one argument, so its own quotes must survive dot-command quoting. For example:

```text
.export json report.json "SELECT id, 'it''s valid SQL' AS message FROM events"
```

The shell stops immediately after its first error, including command, stream and cleanup errors. It never runs subsequent statements to recover. On exit an open transaction is closed by the library's normal connection cleanup. A failed COMMIT_UNKNOWN is never retried as a mutation.

Stable exit classes:

| Status | Meaning |
|---|---|
| 0 | Success |
| 2 | Invocation, dot-command or option error |
| 3 | SQL, schema, constraint, busy or read-only error |
| 4 | Host/library I/O, corrupt/unsupported format, recovery-required or unknown commit outcome |
| 5 | CSV structure, header, UTF-8 or field-conversion error; NUL script byte |
| 6 | Resource/budget limit or cancellation |
| 7 | Public API misuse/internal boundary error |

Engine failures print numeric category, subcode, phase, effect, span, object/row IDs and available cleanup/platform information. SQL text, bound values and engine error messages are not logged. Parser/import errors identify the logical CSV record and field without echoing its contents.

## Commands

```text
.help
.quit
.mode csv|json
.csv [CSV_OPTIONS...]
.export csv|json FILE SQL [CSV_OPTIONS...]
.import FILE TABLE [CSV_OPTIONS...]
.backup DEST [MANIFEST]
.compact DEST [MANIFEST]
.restore SOURCE CLOSED_DEST [MANIFEST]
.integrity quick|full
.diagnostics memory|limits|state|capabilities|build|statement
.trace on|off
.stats on|off
```

`.csv` changes defaults for future queries/imports/exports. Command-local options do not persist. `FILE=-` exports to standard output or imports standard input. Use a separate script file when importing standard input: the importer consumes the input through EOF. Export and manifest outputs are created exclusively and refuse existing files, preventing accidental truncation of databases or earlier backups. A failed export can leave a partial file; a failed backup/restore/compaction follows the library's publication/cleanup guarantees. `.export` rejects statements without result columns before executing them.

Backup, restore, compaction and integrity call their public administration APIs, not SQL. Restore opens SOURCE read-only, validates an optional manifest through the library, publishes CLOSED_DEST, and closes SOURCE after administration cleanup. It does not replace or reopen the shell's current connection. Open/live destination aliases are rejected by the engine. Integrity defaults to FULL and reports finding category/code, page/object/row and counts without repairs. Trace is opt-in and prints only event/handle IDs, categories and counters. Memory and limits diagnostics print the actual public records, and capabilities reports qualification rather than assuming durability.

`.stats on` snapshots the public statement-counter record after each SQL result or imported INSERT batch, before reset/finalization, and prints its actual version/epoch, counters (including completed native transfers, sync attempts, journal bytes and logical mutation bytes), four nanosecond phase totals (prepare/execution/sync/cleanup), and active-phase flags to standard error. It stores the last snapshot for `.diagnostics statement`; requesting that diagnostic before a snapshot is an error. Finalization itself occurs after this snapshot, so its additional cleanup time is not included; active/incomplete intervals are never synthesized. `.stats off` stops collection/output without discarding the stored snapshot. `.diagnostics build` reports the current revisions, registry length and SHA-256, compiler identity, build-input hash and native qualification. Neither diagnostic includes SQL text or values.

The optional manifest is a portable 132-byte shell wire record: eight bytes `GSMAN001`, source UUID (16), backup UUID (16), source sequence (u64), six u32 revisions (format, page bytes, SQL, catalog, key, checksum), registry (16), file bytes (u64), SHA-256 (32), restored flag (u32). Integers are little-endian; UUID/registry/hash bytes are unchanged. Public ABI size/revision/reserved words are not serialized. Unexpected length/magic and stream errors fail; authenticity, file hash, format and structural checks remain library responsibilities. Failure to write a manifest is reported even when the database backup was already published.

## Offline application-schema migration

`goossql --migrate SOURCE CLOSED_DEST PLAN` holds the source's ordinary
read-only locks through validation and publication. It builds a new
database in a private directory beside the destination, then publishes
a FULL-checked copy through the normal backup publisher. The plan
describes the desired schema and data transformations; it is not a file
format upgrade, and it does not preserve internal row/object IDs.

```sql
CREATE TABLE orders(id BIGINT PRIMARY KEY, customer BIGINT, note TEXT);
CREATE INDEX by_customer ON orders(customer) INCLUDE(note);
.copy 128
SELECT id, customer_id, memo FROM old_orders ORDER BY id;
INSERT INTO orders VALUES (?, ?, ?);
.check
SELECT COUNT(*) = 1200 FROM orders;
```

- Ordinary statements run against the staging database in autocommit.
  Create large indexes on empty staging tables before loading them.
- `.copy N` takes two SQL statements: an unparameterized query on the
  locked source, then a result-free staging write with one positional
  parameter per result column. Columns transfer as typed values, including
  NULL and empty bytes. Each input must affect exactly one target row.
  Each staging transaction consumes no more than `N` source rows (1–4096).
  Writes, including triggered work, still obey the engine's resource and
  constraint limits.
- Finish with at least one `.check` and no more writes. Each check is a
  staging query that must return exactly one non-NULL BOOLEAN `TRUE`.
  These application checks supplement the final database integrity check.

Source, destination and plan must be distinct. Use a trusted destination
directory. Prepublication failures never expose a partial replacement;
an error after staging starts retains the private directory for inspection. Do not
rerun after an unknown publication until the destination is reconciled.
On an unqualified backend the command refuses before opening the source
or creating staging state. `make check-shell-migration` exercises the plan
and checks native admission; a refusal is not a publication test.

## CSV interchange and bounded imports

Defaults are explicit and configurable:

```text
--header=on|off          default on
--delimiter=CHAR|tab     default comma; one ASCII byte
--quote=CHAR             default double quote; one printable ASCII byte
--null=TEXT              default \N, recognized only when unquoted
--newline=lf|crlf        default lf; exact record delimiter, not autodetection
--utf8=strict|blob       default strict
--max-field=N            default 1048576 decoded bytes
--max-row=N              default 8388608 decoded bytes
--batch-rows=N           default 128; maximum 65536
--batch-bytes=N          default 16777216 variable-value bytes
--transaction=atomic|per-batch   default atomic
```

Quote and delimiter must differ; delimiter cannot be CR/LF/NUL, and the NULL marker cannot contain quote, delimiter or CR/LF. Empty NULL markers are supported: a quoted empty field remains non-NULL. Quoting is applied whenever necessary, including a non-NULL value identical to the NULL marker. Quotes are doubled. Record parsing is strict: no quotes inside unquoted fields, no whitespace/data after a closing quote, no silent column-count changes, no newline autodetection, and no repair of malformed records. Quoted fields can contain arbitrary CR/LF bytes independently of the record delimiter. A final record need not end in a newline. The first row is a header only when explicitly enabled.

Header names must exactly match actual table column names (case-sensitive), cannot repeat, and may reorder or omit columns. Omitted columns retain their SQL defaults/generated behavior. Without a header, fields follow every table column in metadata order, so use a header to omit generated columns. The host quotes table/column identifiers; input cannot inject SQL syntax. Values are never interpolated into SQL. Each non-text/non-blob descriptor has a reused prepared CAST query using the library's exact conversion semantics; the final typed values enter one reused prepared INSERT through `gs_execute_many(..., GS_ATOMIC, ...)`. Conversion errors identify the input field. Constraint/batch-wide failures report column 0 (no unique source field), with row 0 when the failure belongs to batch setup/commit rather than one input. Row/column numbers are one-based otherwise and include the header record.

`strict` requires well-formed RFC 3629 UTF-8 for input fields; U+0000 is valid TEXT. BLOB values use `0x` plus even hexadecimal digits in strict-mode CSV. `blob` still requires valid UTF-8 TEXT but imports/exports BLOB fields as raw bytes; CSV structural quoting remains active. JSON always represents BLOBs as hex. Neither policy replaces malformed UTF-8 or normalizes text. DATE uses `YYYY-MM-DD`; TIMESTAMP uses UTC RFC3339 with six fractional digits; BOOLEAN uses `true`/`false`; DECIMAL is exact fixed-scale decimal text; DOUBLE uses 17 significant digits. NULL remains independent of these representations.

Direct SQL follows specification §10's strict assignment rules: decimal precision and scale are part of the type. For a `DECIMAL(18,2)` column, write `CAST(-0.01 AS DECIMAL(18,2))`; the uncast literal has type `DECIMAL(2,2)` and is rejected even though its value fits. CSV import performs that explicit target-type conversion itself.

Imports require an autocommit connection: the host owns the transaction mode explicitly. ATOMIC owns one transaction from first data row through EOF and rolls back the entire import on parse/conversion/INSERT failure. Batches bound host memory but never commit that transaction or reset its dirty-page/runtime allocator quotas. Each submitted batch is a separate bounded `execute_many` execution; counters are captured and the prepared INSERT is reset before its next reuse. No failed batch is retried or given a larger budget. Per-batch uses a separate atomic engine transaction for every submitted batch; already committed batches survive later input errors, but the pending unsubmitted batch does not. The next complete input record is read before a full pending batch is submitted. The last batch is submitted only after successful EOF. Errors stop the script and are not retried as data mutations.

Memory is bounded independently of file length: one row arena (`max-row`), one variable-byte batch arena (`batch-bytes`), configured row/column descriptor arrays, at most 1,024 input/table columns, bounded names/SQL, and reused prepared conversion/INSERT statements. `max-row`, `batch-bytes`, and descriptor storage each have a 64 MiB ceiling; oversized descriptor batches fail with a request to reduce `batch-rows`. These host bounds do not replace the engine's own allocator/dirty-page limits.

## Type-preserving JSON

Every result is one JSON document, terminated by LF:

```json
{"format":"goossql-json-1","columns":[{"name":"id","type":"BIGINT","precision":0,"scale":0,"encoding":"number-or-decimal-string"}],"rows":[["9223372036854775807"],[42],[null]]}
```

Column order and duplicate names are preserved by using row arrays, not JSON object keys. Every column records its SQL type, precision, scale and encoding. BIGINT values in `[-9007199254740991,9007199254740991]` are JSON numbers; others are exact base-10 strings. DECIMAL is always an exact fixed-scale string with `decimal-string` metadata, including zero and scale. BOOLEAN/DOUBLE are native JSON booleans/numbers; TEXT is an escaped string; NULL is JSON null. BLOB is a `0x-hex` string, DATE an `iso8601-date` string, and TIMESTAMP an `rfc3339-utc-microseconds` string. Nonfinite DOUBLE is rejected rather than emitting invalid JSON. Multiple script results are newline-delimited documents, not one combined array. Failed output is not advertised as a complete JSON document.

Algorithm references: [RFC 4180 §2](https://www.rfc-editor.org/rfc/rfc4180#section-2), [RFC 3629 §4](https://www.rfc-editor.org/rfc/rfc3629#section-4), [RFC 8259 §§6–7](https://www.rfc-editor.org/rfc/rfc8259#section-6), the existing `src/lexer.goose` lexical contract, and `src/calendar.goose` ordinal conversion. The repository's Goose CSV helper cannot be called by an independent C/public-API-only shell; no existing C CSV/splitter helper was present.
