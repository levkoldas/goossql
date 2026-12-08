# Operations

This manual describes the public SDK and `build/public/goossql` shell. Build with [`make all`](../README.md). SQL is documented [separately](sql.md); file structures and exact registry rules are in [catalog-format.md](catalog-format.md). The design specification §§18–24 and 27–29 define the recovery/administration obligations, not evidence that a host platform has met them.

## Qualification and evidence

**On Linux local `ext4` and `btrfs` filesystems, the shipped Linux adapter reports `qualified_durable=1`, `qualified_primitives=255`.** Per-directory filesystem qualification is enforced at writable open, create, commit, and publication via `fstatfs` (`EXT4_SUPER_MAGIC` and `BTRFS_SUPER_MAGIC` only); `tmpfs`, FUSE, network filesystems, and other unqualified mounts are refused cleanly. **The macOS (APFS) and Windows (NTFS) adapters retain `qualified_durable=0`, `qualified_primitives=0`** because neither target has been executed or power-cut qualified here. Do not patch qualification flags on unqualified platforms, substitute a memory database, or report a native case as skipped to obtain a pass.

Read the actual capability record through `gs_capabilities` or the memory shell:

```sh
printf '%s\n' '.diagnostics capabilities' '.diagnostics build' | build/public/goossql
```

Consequences:

- On Linux local `ext4`/`btrfs`, the full `make check` suite—including persistent inventory (`check-inventory-native`), native shell transactions/administration/migration (`shell-test`), native conformance (`check-native-conformance`), and native comparative benchmarks—executes and passes.
- Linux qualification evidence consists of 18,394 real interruption and power-cut cases with zero failures: 1,524 KVM/QEMU Linux `ext4` volatile-NBD power-cut runs (`vm-sql-q2`, covering all 84/84 observed SQL edges and 4/4 nested recovery regimes), 13,276 Linux `btrfs` process-kill/EIO/`COMMIT_UNKNOWN`/UUID-replay SQL cases (`process-sql-qualified-1796497335095138104`), and 3,594 Linux `btrfs` atomic creation/backup/restore/compaction publication interruption cases (`process-publication-qualified-1796497325078733286`).
- A process crash leaves the host kernel/page cache running; a guest power cut on an emulated flush-honoring NBD disk tests a stronger bounded model (`ext4` mount replay + discarded unflushed sectors) rather than physical SSD/NVMe firmware power-loss capacitors.
- macOS and Windows native writable paths remain gated (`qualified_durable=0`) until executed and qualified on those operating systems. Network/user-space filesystems need separate qualification; browser/Wasm storage is outside scope.

See the [requirements ledger](requirements.md) for recorded commands/results. Retain failed evidence alongside successful cases. Do not equate a compiled tool, an empty campaign, a smoke run or raw primitive old/new oracle with a completed SQL acceptance matrix.

### Adapter cross-compilation

The native resource registry and Windows/macOS I/O adapters compile and link
with Zig 0.17.1's real target headers/import libraries. Reproduce from the root:

```sh
mkdir -p build/validation/windows build/validation/macos build/tools/zig-cache build/tools/tmp
export TMPDIR="$PWD/build/tools/tmp" ZIG_GLOBAL_CACHE_DIR="$PWD/build/tools/zig-cache"
zig cc --target=x86_64-windows-gnu -std=c11 -O2 -Wall -Wextra -Werror -Wpedantic -shared platform/native.c platform/windows/io.c -lntdll -lbcrypt -ladvapi32 -o build/validation/windows/native.dll
zig cc --target=x86_64-windows-gnu -U_WIN32_WINNT -D_WIN32_WINNT=0x0602 -std=c11 -O2 -Wall -Wextra -Werror -Wpedantic -c platform/windows/io.c -o build/validation/windows/io-win8.o
zig cc --target=x86_64-macos -std=c11 -O2 -Wall -Wextra -Werror -Wpedantic -dynamiclib platform/native.c platform/macos/io.c -o build/validation/macos/libnative.dylib
```

This checks native declarations and linkage, including the Windows 8 API floor;
it does not execute either target, build their entire Goose SDK, or qualify
their locks, recovery or persistence. All durability qualification flags remain
zero. Windows uses its configured API target when at least Windows 8; older
targets are rejected rather than silently overwritten.

Complete x86-64 cross-SDK artifacts were also linked from the generated Goose
core and all native boundary objects. Their artifact hashes, tool versions and
scope are recorded in `build/validation/cross-sdk-evidence.json`. Windows PE
exports and the LLVM-linked Darwin export trie each contain exactly the 73
documented functions. Darwin uses `@rpath/libgoossql.dylib` as its install name.
The Zig Mach-O linker did not preserve the supplied export-list policy; the
checked Darwin artifact instead uses `ld64.lld`, `-Z` to exclude host Linux
libraries, and actual Darwin stubs. Earlier failed link/export observations are
retained. These are binary linkage checks, not target execution or minimum-OS
qualification.

The later `cross-sdk-current-1796419610420898804` evidence includes static
archives, a Mach-O arm64 dylib (minimum macOS 15) and a Windows x64 DLL from
Zig 0.17.1 and LLD 23.1.5. Input hashes, compiler and linker argv, headers,
export tables and artifact hashes were retained. The Mach-O export trie
and PE export table each matched all 73 then-declared functions. These are
ABI 1 artifacts, not ABI 2 build or execution evidence. Neither target
executed here.

ABI 2 cross-link evidence is in `cross-sdk-abi2-1796423469971531520`.
It includes the same two targets, both static archives, exact 72-symbol
shared-library export comparisons, and independently linked C administration
consumers. The target consumers were compiled with assertions enabled.
This checks linkage and ABI declarations, not target execution or durability.

`make check-cross-sdk` rebuilds the current full SDK for both targets with
Zig and LLVM tools on PATH. It saves compiler/linker commands, build input
digests, exact export comparisons and artifact hashes in `build/evidence`.
It does not run either target.

The Windows directory handle has list/traverse/attribute rights.
[Microsoft documents](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-flushfilebuffers)
`GENERIC_WRITE` as mandatory for `FlushFileBuffers` and does not document
Unix-style durable namespace publication through a directory handle. The
adapter's directory flush call is therefore not evidence for either directory
sync or successful replacement after power loss. Windows needs an executed
publication qualification with a suitable primitive or a recoverable
publication protocol; do not substitute a volume-wide administrative flush.

### Real process interruption

The Linux interposer observes actual native I/O/publication boundaries and interrupts real processes before/after selected operations. It does not drop/reorder kernel writes or simulate physical power failure. From the repository root, with new output directories:

```sh
mkdir -p build/evidence
make native-interrupt-tools
python3 validation/native/campaign.py --mode probe \
  --interposer build/validation/native/interrupt.so \
  --probe build/validation/native/native-probe \
  --output build/evidence/process-probe
```

`make check-native-interrupt` runs the same probe with a unique evidence
path. It also runs `make check-native-short-write`, which independently
records a real short positioned write, the retry at the next offset,
injected ENOSPC and exact surviving bytes. These Linux primitive checks
do not qualify writable SQL, journal recovery or physical durability.
To run the actual inventory SQL campaign:

```sh
python3 validation/native/campaign.py --mode sql \
  --interposer build/validation/native/interrupt.so \
  --inventory examples/inventory/inventory \
  --report examples/inventory/inventory-report \
  --output build/evidence/process-sql
```

SQL mode passes on qualified Linux `ext4`/`btrfs` directories (13,276 cases recorded in `build/evidence/process-sql-qualified-1796497335095138104/evidence.json`) and fails cleanly on unqualified filesystems or platforms. The campaign compares the exact typed inventory after each mutation or recovery cut and **before** replay. It requires the old image before the full commit marker is written and the new image afterward: this process-kill model leaves the kernel cache intact. It then replays the UUID twice, checking the new image and rejecting writes for an already committed UUID. A reported EIO at the marker sync must produce COMMIT_UNKNOWN; the real sync ran before the injected error, so recovery must still see the new image. There is no same-connection mutation retry or qualification override.

`evidence.json` records scope/status; `cases.jsonl` indexes per-case `case.json`, commands, returns, bounded output and boundary traces. Campaign failure preserves its evidence. Linux `/proc` and `LD_PRELOAD` are required; time/output/trace limits are explicit CLI arguments in [`campaign.py`](../validation/native/campaign.py).

For separate process interrupts during initial creation and administrative
publication to both new paths and closed existing destinations, run:

```sh
python3 validation/native/publication.py \
  --interposer build/validation/native/interrupt.so \
  --inventory examples/inventory/inventory \
  --report examples/inventory/inventory-report \
  --output build/evidence/process-publication
```

The matrix verifies the staged file sync, rename, and directory sync, then
cuts every observed edge. New destinations must be absent before rename.
For backup, restore and compaction replacements, the old destination must
match the SDK-created seed byte-for-byte until rename. After rename the
destination must have the exact new typed data in a distinct file. Neither
case may create a recovery journal or modify the source database or its
artifacts. This is process-only, not an administrative VM or physical
power-loss check. An unqualified adapter fails during seed creation.

### KVM guest power cuts

The VM harness uses a real Linux/ext4 guest on a bounded volatile NBD device. At an observed application boundary the guest gate stops; the host freezes NBD request processing, kills QEMU, discards unflushed overlay sectors, and reboots for the actual verification command. An already in-flight flush can finish and is timestamped. ext4 mount replay is real, but not application-syscall instrumented. Serial-marker transport latency is not measured as exact guest instruction-boundary latency.

Requirements include `qemu-system-x86_64`, usable KVM, `mkfs.ext4`, Python 3 and network access for guest assets. No host raw device/mount, sudo or system package installation is used. Tools/assets/images/evidence stay inside the repository; every named output below must be new and its parent must exist:

```sh
mkdir -p build/tools build/evidence
make -f validation/native/powercut.mk native-vm-tools
python3 validation/native/test_virtualblock.py \
  --output build/evidence/native-vbd-cases
python3 validation/native/provision_vm.py fetch \
  --output build/tools/native-vm-assets
python3 validation/native/provision_vm.py image \
  --packages build/tools/native-vm-assets \
  --output build/tools/native-vm-image \
  --probe build/validation/native/native-probe \
  --interposer build/validation/native/interrupt.so \
  --gate build/validation/native/powercut-gate.so
python3 validation/native/powercut.py --guest build/tools/native-vm-image \
  --output build/evidence/native-vm-full
```

Add `--smoke` only for a baseline plus one mutation cut/reopen, choosing another new output; it is not a full matrix. Default full mode sweeps baseline mutation edges and first-reopen verification edges, followed by uninterrupted final verification. Bounds on images, requests, pending sectors, cases, output and execution time are enforced; exhaustion means incomplete evidence, not an implicitly smaller passing matrix.

Provisioning records HTTPS origin, package version/size/SHA-256 for the selected Alpine kernel/busybox assets; it does **not** claim APK signature verification. The guest manifest records exact asset/binary identities. Custom `--binary NAME=HOST_FILE` and `--scenario` argv arrays are supported by the provisioner, but a supplied program's oracle is not automatically SQL qualification. Current default VM evidence covers raw native probes only. Harness reports explicitly retain zero qualification and false hardware/SQL qualification flags even after a pass. See [`powercut.py`](../validation/native/powercut.py), [`provision_vm.py`](../validation/native/provision_vm.py) and [`virtualblock.py`](../validation/native/virtualblock.py) for mechanism and evidence schema.

To schedule the inventory SQL campaign in the VM, add `--inventory
examples/inventory/inventory --inventory-report examples/inventory/inventory-report`
to `provision_vm.py image`. The SQL guest fails at seed creation if the SDK is
unqualified. With a qualified SDK, the matrix requires the full typed old image
before the complete marker write and new after successful marker sync. Between
those boundaries, guest writeback can persist the marker early or lose it. The
guest captures the database identity and canonical journal after ext4 mounts,
before SQL recovery. The independent journal decoder picks the expected image
from the persisted marker, and reports fail if recovery disagrees. Each
interrupted recovery must converge to that same image before replay.
Two UUID replays must yield the new image without writes for an already
committed UUID. This emulated-device result does not qualify physical power loss.

## Files, locking and recovery

`gs_create`/shell `--create` are exclusive creation; ordinary open never creates a missing database. Native read-write open takes exclusive namespace and database locks; read-only takes shared locks. Locks are nonblocking, so contention is BUSY rather than an unbounded wait. File-identity checks reject aliases and multiply linked database files. Do not externally rename, replace, hard-link or copy a live database as a backup strategy.

For `db.gs`, `db.gs.gslock` is a persistent namespace lock sibling and `db.gs.gsjournal` is the recovery journal name. The lock file is not deleted on normal close. Do not remove it to force another open. Read-only use in an unwritable directory needs an already accessible lock file. `GS_OPEN_IMMUTABLE` is a separate host promise, never a fallback when ordinary read-only locking fails; it is unsafe if any writer/replacement/recovery artifact can exist.

Open validates the exact current identity/registry before interpreting or modifying recovery state. FORMAT_UNSUPPORTED is not a migration request; use the matching build or logical export through an appropriate tool, not revision-byte edits. A correctly checksummed but mismatched identity must still fail. Corruption is distinct from an unsupported current-contract identity.

Stored view or trigger definitions that fail to parse or bind are reported as
CORRUPT on open, not as an error in the user's query. Budget and cancellation
failures while validating a file are not corruption.

On qualified Linux `ext4`/`btrfs` directories, writable open drives journal recovery under locks (verified across process-kill and KVM `ext4` power-cut campaigns). Before-image restoration is repeatable if interrupted; a confirmed committed marker selects the committed state and cleanup rather than undo. Read-only open that needs writable recovery returns RECOVERY_REQUIRED. Preserve the database, journal and diagnostic evidence together; do not delete a journal merely because its filename looks stale. Unqualified filesystems and platforms still refuse writable recovery open.

`make check-bench-recovery` exercises native read-only refusal with both
PREPARED and COMMITTED journal fixtures. `make check-inventory-format`
checks that identity mismatches take precedence over an existing journal.
Neither check enables or exercises writable native recovery.

After errors, inspect both category and transaction effect/state. A known committed transaction with cleanup pending is **still committed**. Use `gs_retry_cleanup` and retain any nonzero connection/job handle until its owned cleanup completes. Preserve primary and secondary native/platform/rollback/cleanup codes. No manual repair command is provided, and integrity checking never deletes data to make a check pass.

If rollback succeeds but catalog visibility cannot be restored within the
statement's budget, `gs_transaction_state` reports `GS_STATE_CLEANUP_PENDING`.
Call `gs_retry_cleanup` with a fresh budget to finish restoring visibility
without replaying SQL or discarding earlier writes in an explicit transaction.
This applies to in-memory connections as well as native databases.

## Unknown commit outcome

`GS_COMMIT_UNKNOWN` means the engine cannot prove whether the transaction's durable commit point occurred. It retires the connection and exposes no RETURNING rows. Do not roll back, query or repeat a mutation on that connection, and do not translate this into an ordinary retryable BUSY.

For business-safe retry:

1. Generate an application operation UUID before the transaction.
2. Store it under a UNIQUE constraint in the **same transaction** as every business effect.
3. On unknown outcome, retain that UUID and original arguments, resolve owned handles, and reopen in a new usable connection/process so recovery can determine the image.
4. Query the UUID first. If present, verify its stored arguments and reconcile every related effect; report the existing result without mutating. If absent, retry the original transaction once using the same UUID. An inconsistent partial business state is an error, not permission to apply a repair heuristically.

The inventory program implements this protocol without engine fault knobs:

```sh
mkdir -p build/evidence/uuid-example
examples/inventory/inventory create build/evidence/uuid-example/inventory.gs
examples/inventory/inventory place build/evidence/uuid-example/inventory.gs \
  4d5aa000-0000-4000-8000-000000000001 1 1 2
examples/inventory/inventory reconcile build/evidence/uuid-example/inventory.gs
```

These native commands require a qualified filesystem (passing on Linux `ext4`/`btrfs` and failing cleanly on unqualified filesystems/platforms). `place` exits **17** for COMMIT_UNKNOWN, not a shell exit class. Reinvoke the identical `place` command in a fresh process; its lookup/argument checks precede BEGIN. Reconciliation checks stock against movement totals, one matching movement per order, absence of orphan movements and FULL integrity. UUID presence alone is not enough. The engine does not infer business idempotency or automatically replay transactions.

## Backup, restore and compaction

These are host APIs/dot commands, not SQL, and publication requires qualified capabilities. Sources must be clean committed images with no active write transaction/result cursor; finish prior committed cleanup first. Destinations name **closed** databases, cannot alias/live-open the source, and must have no unresolved recovery artifacts. Destination lock acquisition fails promptly on contention without releasing the source's locks.

Incremental backup sequence is begin → repeated positive-page-budget steps → READY_TO_PUBLISH → finish. `gs_backup_progress` reports copied/total pages, state, phase, effects and cleanup/native status. While pinned, source writes, DDL and transaction control return BUSY; reads may run between steps. One job pins a source at a time. Copy completion does not publish anything. Finish validates, synchronizes and publishes the image; this final phase is not a hard-real-time page step. Cancellation is checked before publication and masked over its critical interval.

Before confirmed publication, known failures preserve the old destination. UNKNOWN publication effect requires inspection/validation of the destination before any retry; never assume an old or new file from the error category alone. Cancel removes only owned temporary state before publication. Finish/cancel can fail cleanup and retain a nonzero job; use `gs_retry_job_cleanup`, and do not close the source first. Blocking backup/restore/compact/integrity calls can also return a separate nonzero cleanup handle on failure.

A successful backup manifest contains source/backup UUIDs, committed source sequence, exact format/page/SQL/catalog/key/checksum/registry identities, byte length and SHA-256. It verifies byte identity, not business correctness or authenticity. Saving the manifest is a separate host operation, not atomic publication of a second file. Keep the reported manifest with its image and validate it when restoring.

Restore opens the **backup source** read-only and publishes a closed destination after optional manifest/hash and structural validation. It creates a fresh restored UUID/provenance; without a manifest, structural validation is still required but external byte identity is unavailable. Compaction traverses live schema/rows, repacks values and rebuilds indexes into a new image. Logical data, row/object identities and schema semantics remain; physical page layout/free space/checksums/UUID can change. It is not in-place vacuum or secure erasure.

Shell commands (enabled on qualified Linux `ext4`/`btrfs`; gated on unqualified filesystems/platforms):

```text
.backup DEST [MANIFEST]
.compact DEST [MANIFEST]
.restore SOURCE CLOSED_DEST [MANIFEST]
.integrity quick|full
```

Restore does not replace/reopen the shell's current connection. Shell export/manifest outputs are exclusive: an existing host file is refused. The optional manifest is the shell's portable 132-byte `GSMAN001` record, little-endian integers, not a raw dumped C struct; its exact field order is documented in [`tools/shell/README.md`](../tools/shell/README.md). Failure to save a manifest is reported even if image publication already succeeded.

For a large application-schema change, run
`goossql --migrate SOURCE CLOSED_DEST PLAN`. Unlike `ALTER`, the
[offline plan](../tools/shell/README.md#offline-application-schema-migration)
can build the final indexes on empty staging tables and populate them
through bounded SQL transactions while the source remains locked.
Plan assertions and FULL integrity must succeed before publication.
Known failure before publication preserves the destination; UNKNOWN requires
inspection, not a retry. This command executes on qualified Linux `ext4`/`btrfs`
and refuses on unqualified filesystems/backends.

QUICK checks physical headers/checksums/bounds/reachability; FULL additionally checks row/layout/type validity, ownership, trees/overflow, constraints/FKs and table/index agreement. Findings identify category/code and page/object/row where known. FULL can need external workspace; it is a consistency check, not repair or a substitute for the application's UUID/business reconciliation.

A query validates page framing and row directories, but decodes only the
projected fields and their dependencies. A successful query is not proof
that unreferenced field payloads are valid; use FULL for that check.

## Resources and temporary storage

Initialize options with public defaults. Connection limits distinguish clean, dirty, query, metadata, private-database and total capacity; runtime native metadata/exports are also charged. `gs_memory_stats` separates live, retained and pending bytes. Low live row counts do not imply zero retained memory. Query spilling does not make an arbitrarily large write transaction fit its dirty-page/undo budget, and an import must not silently chunk an atomic transaction to evade limits.

Configure an existing host-authorized temporary parent using `gs_set_temporary_directory` **before preparing statements**. The setter is BUSY with any prepared statement, cursor, backup or charged temporary resources. An empty path clears the setting. There is no implicit ambient `/tmp` or SQL path fallback. The shell currently has no dot command/CLI option for this setter; use an embedding application when a workload needs explicit spill storage. Set byte/descriptor quotas through open options and observe work/I/O/deadline/cancellation limits too.

Engine temporary runs use private directories, restrictive permissions, exclusive files and ownership/liveness manifests. Ordinary cleanup removes only owned files; crash cleanup needs validated ownership/inactivity, not a filename-prefix guess. Retain failed cleanup diagnostics. Spill checksums detect corruption but provide no confidentiality. For repository validation, keep temporary parents and host tool `TMPDIR` under `build/`, not system temporary directories.

## Shell, imports and exports

```text
goossql [--create|--read-only] [--json] [DATABASE|-] [SCRIPT|-]
```

Omitted database or `-` means private memory. Omitted script or `-` means stdin. This is a streaming batch shell with no interactive prompt. CSV with header is the default result format; `--json` selects type-preserving JSON. The splitter respects quoted strings/identifiers, comments, parentheses and trigger-body semicolons. Dot commands start a line outside SQL; each statement/command is bounded to 1 MiB. Errors stop the script immediately, including cleanup/output errors; the shell never retries COMMIT_UNKNOWN as a mutation.

Useful memory-only session:

```sh
printf '%s\n' '.stats on' 'SELECT CAST(1 AS BIGINT) AS id;' \
  '.diagnostics statement' '.diagnostics memory' | build/public/goossql
```

Commands are `.help`, `.quit`, `.mode csv|json`, `.csv`, `.export`, `.import`, administration commands above, `.diagnostics memory|limits|state|capabilities|build|statement`, `.trace on|off` and `.stats on|off`. Trace/counter diagnostics omit SQL and bound values. Stats snapshot actual public counters before statement finalization; the last snapshot survives `.stats off`. `.diagnostics statement` before any snapshot is an error. Four timing totals are prepare/execution/sync/cleanup; unfinished active intervals and subsequent finalization are not synthesized into a snapshot.

Import/export syntax:

```text
.export csv|json FILE SQL [CSV_OPTIONS...]
.import FILE TABLE [CSV_OPTIONS...]
```

SQL for export is one quoted dot-command argument, for example:

```text
.export json build/evidence/report.json "SELECT 1 AS id"
```

`FILE=-` selects stdout/stdin. When importing stdin, provide the shell script as a separate file because the importer consumes its input through EOF. Failed exports can leave partial host files; never advertise them as complete JSON/CSV. SQL cannot directly open any of these filenames.

CSV options are `--header=on|off`, `--delimiter=CHAR|tab`, `--quote=CHAR`, `--null=TEXT`, `--newline=lf|crlf`, `--utf8=strict|blob`, `--max-field=N`, `--max-row=N`, `--batch-rows=N`, `--batch-bytes=N`, `--transaction=atomic|per-batch`. Defaults: header on, comma, double quote, unquoted `\N` NULL, LF, strict UTF-8, 1 MiB field, 8 MiB row, 128 rows/batch, 16 MiB variable batch bytes and atomic transaction. `.csv` changes defaults; local command options do not persist.

Parsing is strict: quoted NULL-marker text is not NULL; doubled quotes escape quotes; malformed records/column counts/UTF-8/conversions fail without repair. Header names match table metadata exactly, can reorder/omit columns, and cannot repeat. Use a header to omit generated columns and retain defaults. Without a header every table column is expected in metadata order. Values enter reused prepared CAST/INSERT statements, never SQL interpolation. Parse/conversion errors identify logical row/field without echoing contents.

Imports require autocommit so the host owns the transaction. Atomic mode commits only after successful EOF and rolls back the whole import on failure. Per-batch mode preserves earlier committed batches after a later failure; the pending unsubmitted batch is not committed. Memory is bounded by row/batch/descriptor limits independently of file length, but transaction and engine budgets still apply. `strict` BLOB CSV is `0x` hexadecimal; `blob` permits raw BLOB bytes but TEXT still requires UTF-8. Decimal text is exact fixed scale, dates are ISO, timestamps UTC microseconds, and doubles use round-trippable precision.

JSON results use `goossql-json-1` with ordered column metadata and row arrays, preserving duplicate column names and scalar descriptors. BIGINT outside JavaScript's exact integer range is a decimal string; DECIMAL is always a fixed-scale string; BLOB is hex; dates/timestamps have explicit encoding metadata. Multiple statement results are newline-delimited documents, not one combined array.

### Stable shell exit classes

| Exit | Meaning |
|---|---|
| 0 | Success |
| 2 | Invocation, command or option error |
| 3 | SQL/schema/constraint/BUSY/read-only failure |
| 4 | Host/library I/O, corrupt/unsupported format, recovery-required or unknown commit outcome |
| 5 | CSV structure/header/UTF-8/conversion error or NUL script byte |
| 6 | Resource limit or cancellation |
| 7 | Public API misuse/internal boundary error |

These are shell process classes, not `GS_*` category numbers or the inventory program's exit 17. Engine diagnostics report numeric category/subcode/phase/effect, spans/IDs and available cleanup/platform codes without logging SQL, bindings or engine message contents by default. Preserve stderr and exit status when collecting evidence. Exact shell options, wire encodings and CSV examples are in [`tools/shell/README.md`](../tools/shell/README.md); current implementation is [`tools/shell/main.c`](../tools/shell/main.c), [`csv.c`](../tools/shell/csv.c) and [`support.c`](../tools/shell/support.c).

## Reproducing benchmark evidence

The native C driver needs `pkg-config`, SQLite, libcrypto and json-c development files. Its Goose/SQLite measurements share one C frontend. DuckDB 1.4.2 uses a separately labelled Python frontend; H2 2.3.232 uses a separately labelled JDBC/JVM frontend. Do not present those wrapper/JVM timings as native-C engine speed.

Build before starting a campaign; do not replace its driver, SDK, peer libraries or build metadata while it runs. The explicit SDK build below records the actual commands and forces the requested flags rather than assuming that changing Make variables rebuilds an existing artifact:

```sh
make build/tools/goose-v2026.5/goose
CC=cc CFLAGS=-O2 sh tools/build_public.sh
make bench-native check-bench-recovery CFLAGS=-O2
python3 bench/peers.py install --tools build/tools/benchmark-peers
```

H2 additionally requires the exact JDK archive/home pinned in `bench/peers.lock.json`; the peer installer does not install that JDK. Keep the verified archive and extracted runtime inside the repository. The current pinned home is `build/tools/temurin-21.0.13-9/jdk-21.0.13+9`.

`make bench-cache-policy` records native read-only SQL page demands from
repeated noncovering index probes with hot and cold keys interleaved with
full scans. The comparison reproduces the
unmodified SDK's per-statement CLOCK hit and miss counts, then replays the
same demands against S3-FIFO at the same clean-cache byte ceiling, including
its ghost metadata. Keep the raw traces and `evidence.json`. This measures
miss ratios, not native S3-FIFO latency or writable durability.

The complete requested campaign generates million-row uniform/Zipf-like datasets, independent typed checksums, the seeded corpus and a distinct holdout:

```sh
python3 bench/run.py --output build/evidence/benchmark-campaign \
  --driver build/bench/native --build-metadata build/bench/build-metadata.json \
  --rows 1000000 --seed 20261114 --holdout-seed 20261115 --repetitions 20 \
  --timeout 21600 \
  --peer-tools build/tools/benchmark-peers \
  --java build/tools/temurin-21.0.13-9/jdk-21.0.13+9/bin/java
```

The output directory must be new. Preserve `evidence.json`, `results.jsonl`,
manifests, actual build identities, run order, child logs and raw samples.
Case/backend/mode selections, a smaller dataset, fewer than 20 repetitions,
or no distinct holdout are partial evidence, not the full matrix.

Each dataset records inherently inapplicable pairs in `not-applicable.json`
with their reason. SQLite is not timed for exact DECIMAL/DATE semantics or
Goose-specific journal recovery; peer frontends are not timed for native API
operations, and memory is not a substitute for persistent storage. An
applicable workload that fails a real prerequisite, including unqualified
native Goose, is a failed run. Selecting only inapplicable pairs also fails.

Setup, preload and typed checksum validation are outside the measured C interval. Result materialization/API calls remain inside it. Linux child RSS includes startup/preload/validation, while engine workspace peaks come from the statement counters. OS caches are not evicted; reopened engine caches may already be warmed by catalog reads. Output locking serializes this harness's children, not unrelated machine activity.

Each timing must have a matching verification sample. The driver records
the row count drained in the timed pass and the count and typed checksum
from an untimed replay. The scheduler rejects missing or inconsistent
samples and cross-checks complete results against the independent SQLite
oracle. Expected work-limit failures carry no complete result checksum.

Plain `SELECT` memory workloads without fixtures may share one validated preload
per engine and workload family. Preflight and measurement still use separate
processes; every preflight result in a group must match its independent oracle
before the measurement process starts. After earlier cases, engine caches and
process peaks can carry over within that group. Group process measurements are
stored once under the `process_scope.evidence` path, not attributed to individual
cases. Mutations, embedding directives, native/cold runs, expected failures
and peer frontend runs remain isolated. A failed group retains raw logs and
publishes no timing distribution.

`--timeout` covers a child from startup through teardown and separately bounds
each SQLite oracle using SQLite's virtual-machine progress checks. Choose it
before running; a timed-out oracle prevents measurement. The two forced
quadratic join comparisons use the same seeded slice on both sides (at most
256 movements), while the large, skewed and outer joins read the full inputs.

Failed Goose cases with an open connection also record `failure_memory` before
close. Its category says whether inspection succeeded; live/retained/pending
bytes and grants are actual public memory statistics after failure cleanup.
They are not an instantaneous sample at the failing instruction. The original
case error is preserved even if this separate observation is unavailable.

The Goose C driver's untimed preload uses fixed, committed CSV batches of at
most 128 rows/16 MiB variable bytes, selected before loading and recorded under
`runtimeoptions.preload`. It does not request a whole-table atomic import,
increase limits, retry a failed batch or change modes after failure. A failed
preload invalidates the case; partially constructed data is never measured.
This construction policy is separate from the transaction sizes in the measured
workloads. Other backends disclose their own preload/transaction adaptations.

Recovery fixtures use the full dataset copy with one authenticated original state-page image. PREPARED deliberately tears that state page; COMMITTED advances its sequence without changing SQL rows. Untimed validation checks the expected state/sequence, all canonical table results and journal removal, so incorrect undo cannot masquerade as successful committed recovery. Fixture construction/independent CRC/SHA checks do **not** qualify native SQL recovery or physical persistence.
