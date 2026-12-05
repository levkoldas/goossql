import .mutation_apply;
import .query_rows;
namespace gs_mutation_rows;

// PDF §13 target materialization is an eager spool barrier (the standard
// Halloween-protection technique), never a live cursor over a mutating tree.
// https://learn.microsoft.com/en-us/archive/blogs/craigfr/halloween-protection
// Reuse query_rows' bounded block/spill store, not a second allocation system.
// Materialization O(input bytes + external spool merges), bounded query memory;
// source/candidate evaluation MUST finish and seal() succeed before any change.
// UPDATE/DELETE callers enumerate the row-ID tree ascending (or externally sort
// selected IDs before append); duplicates/out-of-order IDs are rejected.
const SELECTING: u8 = 0;
const SEALED: u8 = 1;
const APPLYING: u8 = 2;
const COMPLETE: u8 = 3;
const FAILED: u8 = 4;
struct Snapshot {
    kind: u16 = 0, table: u64 = 0, rows: u64 = 0, last_row: u64 = 0, phase: u8 = SELECTING,
    identity: gs_query_rows::Handle = gs_query_rows::Handle {}, old: gs_query_rows::Handle = gs_query_rows::Handle {},
    new: gs_query_rows::Handle = gs_query_rows::Handle {}, returning: gs_query_rows::Handle = gs_query_rows::Handle {},
    next: u64 = 0, affected: u64 = 0
}
struct Row { status: i32 = 0, row: u64 = 0, version: u64 = 0, end: bool = false }
fn open(broker: gs_memory::Broker&, rows: gs_query_rows::Pool&, owner: gs_memory::Handle, runtime: u64, invocation: u64,
    kind: u16, table: u64, memory_bytes: i64, hard_row_bytes: i64, returning: bool, snapshot: Snapshot&) -> i32 {
    if snapshot.identity.runtime != 0 || snapshot.old.runtime != 0 || snapshot.new.runtime != 0 || snapshot.returning.runtime != 0 ||
       kind < gs_mutation_compile::INSERT || kind > gs_mutation_compile::DELETE || !gs_page::valid_object_id(table) { return gs_memory::MISUSE; }
    snapshot.kind = kind; snapshot.table = table;
    let identity = gs_query_rows::open(broker,rows,owner,runtime,invocation,memory_bytes,64); snapshot.identity = identity.handle;
    if identity.status != 0 { snapshot.phase = FAILED; return identity.status; }
    if kind != gs_mutation_compile::INSERT {
        let old = gs_query_rows::open(broker,rows,owner,runtime,invocation,memory_bytes,hard_row_bytes); snapshot.old = old.handle;
        if old.status != 0 { snapshot.phase = FAILED; return old.status; }
    }
    if kind != gs_mutation_compile::DELETE {
        let new = gs_query_rows::open(broker,rows,owner,runtime,invocation,memory_bytes,hard_row_bytes); snapshot.new = new.handle;
        if new.status != 0 { snapshot.phase = FAILED; return new.status; }
    }
    if returning {
        let output = gs_query_rows::open(broker,rows,owner,runtime,invocation,memory_bytes,hard_row_bytes); snapshot.returning = output.handle;
        if output.status != 0 { snapshot.phase = FAILED; return output.status; }
    }
    return 0;
}
fn append_metered<C,Poll>(snapshot: Snapshot&, row: u64, version: u64, old: const gs_value::Value[:], new: const gs_value::Value[:],
    broker: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&, quota: gs_temporary::Quota&,
    rows: gs_query_rows::Pool&, parent: u64, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if snapshot.phase != SELECTING || (snapshot.kind != gs_mutation_compile::INSERT && (!gs_tree_page::valid_row_id(row) || row <= snapshot.last_row)) ||
       version > gs_catalog::MAX_ROW_ID || (snapshot.kind == gs_mutation_compile::INSERT && row != 0) { return gs_temporary::Result { status: gs_memory::MISUSE }; }
    let identity = [gs_value::Value { is_null: false, integer: row as i64 },gs_value::Value { is_null: false, integer: version as i64 }];
    var result = gs_query_rows::append(broker,slab,tracker,run,quota,rows,snapshot.identity,identity,parent,meter,context,io,Poll);
    if result.status == 0 && snapshot.old.runtime != 0 { result = gs_query_rows::append(broker,slab,tracker,run,quota,rows,snapshot.old,old,parent,meter,context,io,Poll); }
    if result.status == 0 && snapshot.new.runtime != 0 { result = gs_query_rows::append(broker,slab,tracker,run,quota,rows,snapshot.new,new,parent,meter,context,io,Poll); }
    if result.status != 0 { snapshot.phase = FAILED; return result; }
    snapshot.rows += 1; snapshot.last_row = row; return result;
}
fn seal_metered<C,Poll>(snapshot: Snapshot&, broker: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
    run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&, meter: gs_work::Meter&, context: C&,
    io: gs_native::IOBudget&) -> gs_temporary::Result {
    if snapshot.phase != SELECTING { return gs_temporary::Result { status: gs_memory::MISUSE }; }
    var result = gs_query_rows::seal(broker,slab,tracker,run,quota,rows,snapshot.identity,meter,context,io,Poll);
    if result.status == 0 && snapshot.old.runtime != 0 { result = gs_query_rows::seal(broker,slab,tracker,run,quota,rows,snapshot.old,meter,context,io,Poll); }
    if result.status == 0 && snapshot.new.runtime != 0 { result = gs_query_rows::seal(broker,slab,tracker,run,quota,rows,snapshot.new,meter,context,io,Poll); }
    snapshot.phase = if result.status == 0 { SEALED } else { FAILED }; return result;
}
fn decode_metered<C,Poll>(encoded: const u8[:], bindings: const gs_schema_compile::Binding[:], row: gs_value::Value[:],
    meter: gs_work::Meter&, context: C&) -> i32 {
    if row.len != bindings.len { return gs_memory::MISUSE; }
    let directory = gs_value::validate_directory_metered(encoded,meter,context,Poll); if directory.status != 0 { return directory.status; }
    if directory.fields != row.len { return gs_catalog::CORRUPT; }
    for i in row.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let value = gs_value::decode_field_metered(encoded,directory,i,bindings[i].descriptor,meter,context,Poll);
        if value.status != 0 { return value.status; } row[i] = value.value;
    }
    return 0;
}
// Copy bytes to admitted caller-rooted arenas before another row-store read.
// Returned Value byte views then remain stable throughout physical page/index
// edits, generated actions and capture. No evictable page references escape.
fn read_metered<C,Poll>(snapshot: Snapshot&, bindings: const gs_schema_compile::Binding[:],
    old: gs_value::Value[:], new: gs_value::Value[:], old_bytes: u8[:], new_bytes: u8[:],
    broker: gs_memory::Broker&, slab: gs_slab::Pool&, run: gs_temporary::Run&, rows: gs_query_rows::Pool&,
    meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Row {
    if snapshot.phase != SEALED && snapshot.phase != APPLYING { return Row { status: gs_memory::MISUSE }; }
    if snapshot.next == snapshot.rows { return Row { end: true }; }
    snapshot.phase = APPLYING;
    let identity = gs_query_rows::read(broker,slab,run,rows,snapshot.identity,snapshot.next,meter,context,io,Poll);
    if identity.status != 0 || identity.end { snapshot.phase = FAILED; return Row { status: if identity.status != 0 { identity.status } else { gs_catalog::CORRUPT } }; }
    let directory = gs_value::validate_directory_metered(identity.bytes,meter,context,Poll);
    if directory.status != 0 || directory.fields != 2 { snapshot.phase = FAILED; return Row { status: if directory.status != 0 { directory.status } else { gs_catalog::CORRUPT } }; }
    let row = gs_value::decode_field_metered(identity.bytes,directory,0,gs_value::Type {},meter,context,Poll);
    let version = gs_value::decode_field_metered(identity.bytes,directory,1,gs_value::Type {},meter,context,Poll);
    if row.status != 0 || version.status != 0 || row.value.is_null || version.value.is_null || row.value.integer < 0 || version.value.integer < 0 {
        snapshot.phase = FAILED; return Row { status: gs_catalog::CORRUPT };
    }
    if snapshot.old.runtime != 0 {
        let encoded = gs_query_rows::read(broker,slab,run,rows,snapshot.old,snapshot.next,meter,context,io,Poll);
        if encoded.status != 0 || encoded.end { snapshot.phase = FAILED; return Row { status: if encoded.status != 0 { encoded.status } else { gs_catalog::CORRUPT } }; }
        if encoded.bytes.len > old_bytes.len { snapshot.phase = FAILED; return Row { status: gs_memory::LIMIT }; }
        let copied = gs_catalog::copy_metered(old_bytes[..encoded.bytes.len],encoded.bytes,meter,context,Poll);
        if copied != 0 { snapshot.phase = FAILED; return Row { status: copied }; }
        let status = decode_metered(old_bytes[..encoded.bytes.len],bindings,old,meter,context,Poll);
        if status != 0 { snapshot.phase = FAILED; return Row { status: status }; }
    }
    if snapshot.new.runtime != 0 {
        let encoded = gs_query_rows::read(broker,slab,run,rows,snapshot.new,snapshot.next,meter,context,io,Poll);
        if encoded.status != 0 || encoded.end { snapshot.phase = FAILED; return Row { status: if encoded.status != 0 { encoded.status } else { gs_catalog::CORRUPT } }; }
        if encoded.bytes.len > new_bytes.len { snapshot.phase = FAILED; return Row { status: gs_memory::LIMIT }; }
        let copied = gs_catalog::copy_metered(new_bytes[..encoded.bytes.len],encoded.bytes,meter,context,Poll);
        if copied != 0 { snapshot.phase = FAILED; return Row { status: copied }; }
        let status = decode_metered(new_bytes[..encoded.bytes.len],bindings,new,meter,context,Poll);
        if status != 0 { snapshot.phase = FAILED; return Row { status: status }; }
    }
    return Row { row: row.value.integer as u64, version: version.value.integer as u64 };
}
// Advance only after the direct edit, one-time RETURNING capture and all its
// nested actions complete. Skipped upserts pass affected=false and emit no row.
fn advance(snapshot: Snapshot&, affected: bool) -> i32 {
    if snapshot.phase != APPLYING || snapshot.next >= snapshot.rows { return gs_memory::MISUSE; }
    snapshot.next += 1; if affected { snapshot.affected += 1; } return 0;
}
fn capture_metered<C,Poll>(snapshot: Snapshot&, values: const gs_value::Value[:], broker: gs_memory::Broker&, slab: gs_slab::Pool&,
    tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&, parent: u64,
    meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if snapshot.phase != APPLYING || snapshot.returning.runtime == 0 { return gs_temporary::Result { status: gs_memory::MISUSE }; }
    let result = gs_query_rows::append(broker,slab,tracker,run,quota,rows,snapshot.returning,values,parent,meter,context,io,Poll);
    if result.status != 0 { snapshot.phase = FAILED; } return result;
}
// Call only after actual immediate validation succeeds. Public orchestration
// additionally completes its statement/autocommit before exposing this handle.
fn finish_metered<C,Poll>(snapshot: Snapshot&, broker: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
    run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&, meter: gs_work::Meter&, context: C&,
    io: gs_native::IOBudget&) -> gs_temporary::Result {
    if (snapshot.phase != APPLYING && snapshot.phase != SEALED) || snapshot.next != snapshot.rows { return gs_temporary::Result { status: gs_memory::MISUSE }; }
    var result = gs_temporary::Result {};
    if snapshot.returning.runtime != 0 { result = gs_query_rows::seal(broker,slab,tracker,run,quota,rows,snapshot.returning,meter,context,io,Poll); }
    snapshot.phase = if result.status == 0 { COMPLETE } else { FAILED }; return result;
}
// Cleanup retains every failed resource handle for retry and never hides a
// primary execution status. The result contains the actual temporary IO error.
fn close_metered<C,Poll>(snapshot: Snapshot&, broker: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
    run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&, meter: gs_work::Meter&, context: C&,
    io: gs_native::IOBudget&) -> gs_temporary::Result {
    if snapshot.identity.runtime != 0 { let closed = gs_query_rows::close(broker,slab,tracker,run,quota,rows,snapshot.identity,meter,context,io,Poll); if closed.status != 0 { return closed; } }
    if snapshot.old.runtime != 0 { let closed = gs_query_rows::close(broker,slab,tracker,run,quota,rows,snapshot.old,meter,context,io,Poll); if closed.status != 0 { return closed; } }
    if snapshot.new.runtime != 0 { let closed = gs_query_rows::close(broker,slab,tracker,run,quota,rows,snapshot.new,meter,context,io,Poll); if closed.status != 0 { return closed; } }
    if snapshot.returning.runtime != 0 { let closed = gs_query_rows::close(broker,slab,tracker,run,quota,rows,snapshot.returning,meter,context,io,Poll); if closed.status != 0 { return closed; } }
    snapshot = Snapshot {};
    return gs_temporary::Result {};
}
