import .query_rows;
import .query_order;
namespace gs_query_sort;

// Run payload and row directories are admitted before their fixed capacities
// grow. Binary-tier and host fan-in bounds cap the live run set; the selection heap
// is persistent, so LIMIT consumers never materialize an unconsumed suffix.
// memory_bytes bounds the run arena plus its row-view directory; one oversize
// row may enlarge the arena to hard_row_bytes. Entry records, schema metadata
// and bounded merge heads additionally use broker admission.
// Cursor is a flat multi-sort pool: never nest it in an executor node. Handles
// own no input rows; close every returned live handle before Run/Quota cleanup.
// Each sequential run takes one descriptor. Preserve one for merge output
// before admitting another independent run.
const ENTRY_CHARGE: u64 = 8192;
const ROW_CHARGE: u64 = 56;
const TYPE_CHARGE: u64 = 8;
const KEY_CHARGE: u64 = 24;
const MERGE_DESCRIPTORS: u64 = 1;
const RUN_ADMISSION_DESCRIPTORS: u64 = MERGE_DESCRIPTORS + 1;
struct Handle { runtime: u64 = 0, invocation: u64 = 0, index: i64 = -1, generation: u64 = 0 }
struct Result { diagnostic: gs_temporary::Result = gs_temporary::Result {}, handle: Handle = Handle {} }
struct Options {
    memory_bytes: i64 = 262144, hard_row_bytes: i64 = gs_value::MAX_ROW_BYTES,
    temp_parent: u64 = 0, limit: u64 = gs_query_rows::MAX_ROWS, offset: u64 = 0, top_k: bool = false,
    max_fan_in: i64 = 16
}
// An invocation's borrowed pools and budget. The caller owns the run and
// preserves its numeric input/sort handles across failed cleanup.
struct Workspace {
    slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&,
    quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&, sorter: Cursor&,
    io: gs_native::IOBudget&, owner: gs_memory::Handle, runtime: u64, invocation: u64,
    options: Options = Options {}
}
struct Entry {
    active: bool = false, ready: bool = false, generation: u64 = 1, invocation: u64 = 0,
    owner: gs_memory::Handle = gs_memory::Handle {}, charge_owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    start: i64 = 0, capacity: i64 = 0, count: i64 = 0, used: i64 = 0,
    metadata_live: bool = false, directory_live: bool = false,
    payload: gs_slab::Handle = gs_slab::Handle {}, options: Options = Options {},
    fields: i64 = 0, key_count: i64 = 0, sequence_column: i64 = 0,
    max_row_bytes: i64 = 0,
    type_start: i64 = 0, type_capacity: i64 = 0, key_start: i64 = 0, key_capacity: i64 = 0,
    runs: gs_query_rows::Handle[64] = [gs_query_rows::Handle {};64],
    sizes: u64[64] = [0;64], run_count: i64 = 0,
    heap: gs_query_order::Head[64] = [gs_query_order::Head {};64], heads: i64 = 0,
    pending_run: i64 = -1, output: gs_query_rows::Handle = gs_query_rows::Handle {},
    cursor: i64 = 0, skipped: u64 = 0, emitted: u64 = 0, top_k: bool = false, k: i64 = 0,
    flat: bool = false,
    diagnostic: gs_temporary::Result = gs_temporary::Result {}
}
root struct Cursor {
    runtime: u64 = 0, broker: u64 = 0,
    entries: Entry[>..] = [], rows: gs_query_order::Row[>..] = [], offsets: i64[>..] = [],
    types: gs_value::Type[>..] = [], keys: gs_query_order::Key[>..] = []
}
fn index(b: const gs_memory::Broker&, c: const Cursor&, h: Handle) -> i64 {
    if c.broker != b.identity || h.runtime != c.runtime || h.runtime == 0 || h.invocation == 0 || h.index < 0 || h.index >= c.entries.len { return -1; }
    let e .= c.entries[h.index];
    return if e.active && e.invocation == h.invocation && e.generation == h.generation && gs_memory::connection_index(b,e.owner) >= 0 { h.index } else { -1 };
}
fn remember(e: Entry&, r: gs_temporary::Result) -> i32 { e.diagnostic = r; return r.status; }
fn schema(c: const Cursor&, e: const Entry&) -> const gs_value::Type[:] {
    return c.types[e.type_start..e.type_start + e.fields];
}
fn ordering(c: const Cursor&, e: const Entry&) -> const gs_query_order::Key[:] {
    return c.keys[e.key_start..e.key_start + e.key_count];
}
fn metadata_bytes(e: const Entry&) -> u64 {
    return ENTRY_CHARGE + e.type_capacity as u64 * TYPE_CHARGE + e.key_capacity as u64 * KEY_CHARGE;
}
// TopK owns fixed-width payload slots. Heap permutations move the slot offset
// alongside its row view, allowing replacements without allocation or copying
// any retained winner other than the replaced root.
fn top_sift<C,Poll>(c: Cursor&, e: const Entry&, root: i64, meter: gs_work::Meter&, context: C&) -> i32 {
    var parent = root;
    while parent < e.count / 2 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        var child = parent * 2 + 1;
        if child + 1 < e.count {
            let compared = gs_query_order::compare_rows(c.rows[e.start + child],c.rows[e.start + child + 1],schema(c,e),ordering(c,e),meter,context,Poll);
            if compared.status != 0 { return compared.status; }
            if compared.order < 0 { child += 1; }
        }
        let compared = gs_query_order::compare_rows(c.rows[e.start + parent],c.rows[e.start + child],schema(c,e),ordering(c,e),meter,context,Poll);
        if compared.status != 0 { return compared.status; }
        if compared.order >= 0 { return 0; }
        let row = c.rows[e.start + parent]; c.rows[e.start + parent] = c.rows[e.start + child]; c.rows[e.start + child] = row;
        let offset = c.offsets[e.start + parent]; c.offsets[e.start + parent] = c.offsets[e.start + child]; c.offsets[e.start + child] = offset;
        parent = child;
    }
    return 0;
}
fn checked_row<C,Poll>(c: const Cursor&, e: const Entry&, bytes: const u8[:], external: bool,
    fallback_sequence: u64, meter: gs_work::Meter&, context: C&) -> gs_query_order::Next {
    if e.sequence_column < 0 && !external {
        return gs_query_order::Next { row: gs_query_order::Row { bytes: bytes, sequence: fallback_sequence } };
    }
    let types = schema(c,e);
    let directory = gs_query_order::directory(bytes,types,meter,context,Poll);
    if directory.status != 0 { return gs_query_order::Next { status: directory.status }; }
    var seq = fallback_sequence;
    if e.sequence_column >= 0 {
        let sequence = gs_value::decode_field_metered(bytes,directory,e.sequence_column,types[e.sequence_column],meter,context,Poll);
        if sequence.status != 0 { return gs_query_order::Next { status: sequence.status }; }
        if sequence.value.is_null || sequence.value.integer < 0 { return gs_query_order::Next { status: gs_temporary::CORRUPT }; }
        seq = sequence.value.integer as u64;
    }
    if external {
        for field in types.len {
            if field == e.sequence_column { continue; }
            let checked = gs_value::decode_field_metered(bytes,directory,field,types[field],meter,context,Poll);
            if checked.status != 0 { return gs_query_order::Next { status: checked.status }; }
        }
    }
    return gs_query_order::Next { row: gs_query_order::Row { bytes: bytes, sequence: seq } };
}
fn run_buffer(memory_bytes: i64) -> i64 { return max(gs_spool::MIN_BUFFER,min(gs_spool::DEFAULT_BUFFER,memory_bytes / 8)); }
fn open_run<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
    run: gs_temporary::Run&, quota: gs_temporary::Quota&, pool: gs_query_rows::Pool&, c: const Cursor&, e: Entry&,
    meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> i32 {
    return remember(e,gs_query_rows::open_run(b,slab,tracker,run,quota,pool,e.output,e.owner,c.runtime,e.invocation,
        e.options.hard_row_bytes,run_buffer(e.options.memory_bytes),e.options.temp_parent,meter,context,io,Poll));
}
fn read_run<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, run: gs_temporary::Run&,
                    pool: gs_query_rows::Pool&, c: const Cursor&, e: Entry&, number: i64, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_query_order::Next {
    let row = gs_query_rows::next_run(b,slab,run,pool,e.runs[number],meter,context,io,Poll);
    if row.status != 0 {
        e.diagnostic = gs_temporary::Result { status: row.status, native_status: row.native_status, error: row.error };
        return gs_query_order::Next { status: row.status };
    }
    if row.end { return gs_query_order::Next { end: true }; }
    return checked_row(c,e,row.bytes,true,0,meter,context,Poll);
}
// Include slab rounding, simultaneous old and new buffers during growth,
// and the merge head. A very small grant may only stream one final run.
fn memory_fan_in(e: const Entry&) -> i64 {
    let buffer = run_buffer(e.options.memory_bytes);
    let needed = e.max_row_bytes + 100;
    let data = gs_slab::class_capacity(gs_slab::size_class(max(buffer,needed))) as u64;
    let growth = if needed > buffer { gs_slab::class_capacity(gs_slab::size_class(buffer)) as u64 + gs_slab::SLOT_CHARGE } else { 0 as u64 };
    let head_bytes = data + growth + gs_slab::SLOT_CHARGE + 64;
    let directory_bytes = e.capacity as u64 * ROW_CHARGE;
    let budget = if directory_bytes < e.options.memory_bytes as u64 { e.options.memory_bytes as u64 - directory_bytes } else { 0 };
    let count = budget / head_bytes;
    return if count < 1 { 1 } else if count > e.options.max_fan_in as u64 { e.options.max_fan_in } else { count as i64 };
}
fn compact<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
                   run: gs_temporary::Run&, quota: gs_temporary::Quota&, pool: gs_query_rows::Pool&, c: Cursor&, e: Entry&, memory_input: bool,
                   meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> i32 {
    let disk_inputs = if memory_input { 1 } else { 2 };
    if e.run_count < disk_inputs { return gs_temporary::MISUSE; }
    if gs_temporary::descriptors_available(quota) < MERGE_DESCRIPTORS {
        return remember(e,gs_temporary::Result { status: gs_temporary::LIMIT, subcode: gs_error::TEMP_DESCRIPTORS });
    }
    let first = e.run_count - disk_inputs;
    let added = if memory_input { e.count as u64 } else { e.sizes[first + 1] };
    var memory_cursor: i64 = 0;
    let opened = open_run(b,slab,tracker,run,quota,pool,c,e,meter,context,io,Poll); if opened != 0 { return opened; }
    fn read<CC,PP>(entry: Entry&, number: i64, m: gs_work::Meter&, ctx: CC&) -> gs_query_order::Next {
        if memory_input && number == 1 {
            if !gs_work::spend(m,ctx,1,PP) { return gs_query_order::Next { status: m.status }; }
            if memory_cursor == entry.count { return gs_query_order::Next { end: true }; }
            let row = c.rows[entry.start + memory_cursor]; memory_cursor += 1;
            return gs_query_order::Next { row: row };
        }
        return read_run(b,slab,run,pool,c,entry,first + number,m,ctx,io,PP);
    }
    fn emit<CC,PP>(output: gs_query_rows::Handle&, row: gs_query_order::Row, m: gs_work::Meter&, ctx: CC&) -> i32 {
        return remember(e,gs_query_rows::append_run(b,slab,run,quota,pool,output,row.bytes,m,ctx,io,PP));
    }
    var heap: gs_query_order::Head[2] = [gs_query_order::Head {};2];
    let merged = gs_query_order::merge(e,e.output,2,heap,schema(c,e),ordering(c,e),meter,context,read,emit,Poll);
    if merged != 0 { return merged; }
    let sealed = remember(e,gs_query_rows::seal_run(b,slab,run,quota,pool,e.output,meter,context,io,Poll)); if sealed != 0 { return sealed; }
    gs_work::count(meter.physical.sort_runs);
    for number in first..first + disk_inputs {
        let closed = gs_query_rows::close(b,slab,tracker,run,quota,pool,e.runs[number],meter,context,io,Poll);
        if closed.status != 0 { return remember(e,closed); }
    }
    e.runs[first] = e.output; e.output = gs_query_rows::Handle {};
    e.sizes[first] += added;
    if memory_input { e.count = 0; e.used = 0; }
    else { e.run_count -= 1; }
    return 0;
}
fn flush<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
                 run: gs_temporary::Run&, quota: gs_temporary::Quota&, pool: gs_query_rows::Pool&, c: Cursor&, e: Entry&,
                 meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> i32 {
    let admitted = gs_query_rows::spill_admission(run,quota,e.owner,e.options.temp_parent,true);
    if admitted.status != 0 { return remember(e,admitted); }
    let sorted = gs_query_order::sort(c.rows[e.start..e.start + e.count],schema(c,e),ordering(c,e),meter,context,Poll);
    if sorted != 0 { return sorted; }
    let overhead = if run.active { 0 as u64 } else { gs_temporary::RUN_DESCRIPTORS };
    while e.run_count > 1 && gs_temporary::descriptors_available(quota) < overhead + RUN_ADMISSION_DESCRIPTORS {
        let status = compact(b,slab,tracker,run,quota,pool,c,e,false,meter,context,io,Poll);
        if status != 0 { return status; }
    }
    if gs_temporary::descriptors_available(quota) < overhead + RUN_ADMISSION_DESCRIPTORS {
        if e.run_count == 1 && gs_temporary::descriptors_available(quota) >= MERGE_DESCRIPTORS {
            return compact(b,slab,tracker,run,quota,pool,c,e,true,meter,context,io,Poll);
        }
        return remember(e,gs_temporary::Result { status: gs_temporary::LIMIT, subcode: gs_error::TEMP_DESCRIPTORS });
    }
    let opened = open_run(b,slab,tracker,run,quota,pool,c,e,meter,context,io,Poll); if opened != 0 { return opened; }
    for number in e.count {
        let status = remember(e,gs_query_rows::append_run(b,slab,run,quota,pool,e.output,c.rows[e.start + number].bytes,meter,context,io,Poll));
        if status != 0 { return status; }
    }
    let sealed = remember(e,gs_query_rows::seal_run(b,slab,run,quota,pool,e.output,meter,context,io,Poll)); if sealed != 0 { return sealed; }
    if e.run_count >= 64 { return gs_temporary::LIMIT; }
    e.runs[e.run_count] = e.output; e.output = gs_query_rows::Handle {};
    e.sizes[e.run_count] = e.count as u64; e.run_count += 1;
    gs_work::count(meter.physical.sort_runs);
    e.count = 0; e.used = 0;
    while e.run_count > 1 && (e.run_count >= e.options.max_fan_in ||
          gs_temporary::descriptors_available(quota) < RUN_ADMISSION_DESCRIPTORS ||
          gs_query_rows::tier(e.sizes[e.run_count - 2]) <= gs_query_rows::tier(e.sizes[e.run_count - 1])) {
        let status = compact(b,slab,tracker,run,quota,pool,c,e,false,meter,context,io,Poll); if status != 0 { return status; }
    }
    return 0;
}
struct InMemorySpan { status: i32 = 0, start: i64 = 0, count: i64 = 0, fields: i64 = 0, flat: bool = false, done: bool = false }
fn is_in_memory(b: const gs_memory::Broker&, c: const Cursor&, h: Handle) -> bool {
    let i = index(b,c,h);
    return i >= 0 && c.entries[i].ready && c.entries[i].run_count == 0;
}
fn is_flat(b: const gs_memory::Broker&, c: const Cursor&, h: Handle) -> bool {
    let i = index(b,c,h);
    return i >= 0 && c.entries[i].ready && c.entries[i].flat;
}
fn flat_payload(b: const gs_memory::Broker&, c: const Cursor&, h: Handle) -> gs_slab::Handle {
    let i = index(b,c,h);
    return if i >= 0 && c.entries[i].flat { c.entries[i].payload } else { gs_slab::Handle {} };
}
fn pop_flat_row<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Cursor&, h: Handle,
    vals: i64[:], pres: u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    let i = index(b,c,h);
    if i < 0 || !c.entries[i].ready || !c.entries[i].flat { return gs_temporary::MISUSE; }
    let e .= c.entries[i];
    loop {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if e.emitted == e.options.limit || e.cursor >= e.count { return 1; }
        let row_idx = c.rows[e.start + e.cursor].sequence as i64;
        e.cursor += 1;
        if e.skipped < e.options.offset { e.skipped += 1; continue; }
        let view = gs_slab::view(slab,b,e.payload);
        if view.status != 0 { return view.status; }
        let stride = (e.fields + 1) * 8;
        let base = row_idx * stride;
        let pmask = gs_page::read_u64(view.bytes,base + e.fields * 8);
        for col in e.fields {
            let p = (pmask & (1 as u64 << col)) != 0;
            pres[col] = if p { 1 } else { 0 };
            vals[col] = if p { gs_page::read_u64(view.bytes,base + col * 8) as! i64 } else { 0 };
        }
        e.emitted += 1;
        return 0;
    }
}
fn pop_in_memory<C,Poll>(b: const gs_memory::Broker&, c: Cursor&, h: Handle, max_rows: i64,
    meter: gs_work::Meter&, context: C&) -> InMemorySpan {
    let i = index(b,c,h);
    if i < 0 || !c.entries[i].ready || c.entries[i].run_count != 0 { return InMemorySpan { status: gs_temporary::MISUSE }; }
    let e .= c.entries[i];
    while e.skipped < e.options.offset && e.cursor < e.count {
        if !gs_work::spend(meter,context,1,Poll) { return InMemorySpan { status: meter.status }; }
        e.cursor += 1; e.skipped += 1;
    }
    if e.emitted == e.options.limit || e.cursor >= e.count { return InMemorySpan { fields: e.fields, flat: e.flat, done: true }; }
    let rem_rows = e.count - e.cursor;
    let rem_lim = e.options.limit - e.emitted;
    var take = min(max_rows, rem_rows);
    if rem_lim < take as u64 { take = rem_lim as i64; }
    if take <= 0 { return InMemorySpan { fields: e.fields, flat: e.flat, done: true }; }
    var pw = take as u64;
    while pw > 0 {
        let ch = if pw > 1024 { 1024 as u64 } else { pw };
        if !gs_work::spend(meter,context,ch,Poll) { return InMemorySpan { status: meter.status }; }
        pw -= ch;
    }
    let start = e.start + e.cursor;
    e.cursor += take;
    e.emitted += take as u64;
    let done = e.emitted == e.options.limit || e.cursor >= e.count;
    return InMemorySpan { start: start, count: take, fields: e.fields, flat: e.flat, done: done };
}
fn close<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
                 run: gs_temporary::Run&, quota: gs_temporary::Quota&, pool: gs_query_rows::Pool&, c: Cursor&, h: Handle&,
                 meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let i = index(b,c,h); if i < 0 { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    let e .= c.entries[i];
    for number in e.run_count {
        if e.runs[number].runtime != 0 {
            let closed = gs_query_rows::close(b,slab,tracker,run,quota,pool,e.runs[number],meter,context,io,Poll);
            if closed.status != 0 { return closed; }
        }
    }
    if e.output.runtime != 0 {
        let closed = gs_query_rows::close(b,slab,tracker,run,quota,pool,e.output,meter,context,io,Poll);
        if closed.status != 0 { return closed; }
    }
    if e.payload.pool != 0 {
        let status = gs_slab::release(slab,b,e.payload); if status != 0 { return gs_temporary::Result { status: status }; }
    }
    for number in e.capacity { c.rows[e.start + number] = gs_query_order::Row {}; }
    if e.directory_live {
        let status = gs_memory::release_live(b,e.owner,gs_memory::QUERY,e.capacity as u64 * ROW_CHARGE);
        if status != 0 { return gs_temporary::Result { status: status }; }
        e.directory_live = false;
    }
    if e.metadata_live {
        let status = gs_memory::release_live(b,e.owner,gs_memory::METADATA,metadata_bytes(e));
        if status != 0 { return gs_temporary::Result { status: status }; }
        e.metadata_live = false;
    }
    e.active = false; e.ready = false; h = Handle {}; return gs_temporary::Result {};
}
// Keys and the nonnull, nonnegative, unique private BIGINT sequence are already
// encoded by the executor. Neither expressions nor row recipes are retained.
// Input remains caller-owned. Failed construction cleans its partial resources;
// a nonzero returned handle identifies resources whose cleanup must be retried.
fn sort<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
                run: gs_temporary::Run&, quota: gs_temporary::Quota&, pool: gs_query_rows::Pool&, c: Cursor&,
                input: gs_query_rows::Handle, types: const gs_value::Type[:], keys: const gs_query_order::Key[:],
                sequence_column: i64, owner: gs_memory::Handle, runtime: u64, invocation: u64, options: Options,
                meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Result {
    if runtime == 0 || invocation == 0 || (c.runtime != 0 && (c.runtime != runtime || c.broker != b.identity)) ||
       gs_query_rows::checked(b,pool,input) < 0 || gs_memory::connection_index(b,owner) < 0 ||
       (sequence_column != -1 && (sequence_column < 0 || sequence_column >= types.len || types[sequence_column].tag != gs_value::BIGINT)) ||
       types.len > gs_value::MAX_ROW_FIELDS || keys.len > gs_value::MAX_ROW_FIELDS ||
       options.memory_bytes < 4096 || options.memory_bytes > gs_memory::MAX_LIMIT as i64 ||
       options.hard_row_bytes < 12 || options.hard_row_bytes > gs_value::MAX_ROW_BYTES ||
       options.offset > gs_query_rows::MAX_ROWS || options.limit > gs_query_rows::MAX_ROWS ||
       options.max_fan_in < 2 || options.max_fan_in > gs_query_order::MAX_FAN_IN {
        return Result { diagnostic: gs_temporary::Result { status: gs_temporary::MISUSE } };
    }
    let valid = gs_query_order::validate_keys(types,keys,meter,context,Poll);
    if valid != 0 { return Result { diagnostic: gs_temporary::Result { status: valid } }; }
    if options.top_k && options.limit > gs_query_rows::MAX_ROWS - options.offset {
        return Result { diagnostic: gs_temporary::Result { status: gs_temporary::LIMIT } };
    }
    let count = gs_query_rows::count(pool,input);
    var capacity = options.memory_bytes / 80;
    if count < capacity as u64 { capacity = count as i64; }
    if capacity < 1 { capacity = 1; }
    // Input is materialized already. Its exact canonical byte count bounds
    // a packed run; the configured run budget is a ceiling, not a reserve.
    var payload_bytes = min((options.memory_bytes / 2) as u64,gs_query_rows::encoded_bytes(pool,input)) as i64;
    var top = false; var k: i64 = 0;
    if options.top_k {
        let wanted = options.limit + options.offset;
        let width = options.hard_row_bytes as u64 + ROW_CHARGE;
        if wanted <= options.memory_bytes as u64 / width && wanted <= gs_memory::MAX_LIMIT / options.hard_row_bytes as u64 {
            k = wanted as i64;
            let bytes = if k == 0 { 32 } else { k * options.hard_row_bytes };
            let rounded = gs_slab::class_capacity(gs_slab::size_class(bytes)) as u64 + gs_slab::SLOT_CHARGE;
            if rounded + wanted * ROW_CHARGE <= options.memory_bytes as u64 &&
               rounded + wanted * ROW_CHARGE <= gs_memory::available(b,owner,gs_memory::QUERY) &&
               ENTRY_CHARGE + types.len as u64 * TYPE_CHARGE + keys.len as u64 * KEY_CHARGE +
                   wanted * ROW_CHARGE + rounded + gs_memory::RESERVATION_CHARGE * 2 <= gs_memory::available(b,owner,gs_memory::METADATA) {
                top = true; capacity = if k == 0 { 1 } else { k }; payload_bytes = bytes;
            }
        }
    }
    var i: i64 = -1;
    for candidate in c.entries.len {
        let old .= c.entries[candidate];
        if !old.active && old.generation < gs_memory::MAX_GENERATION && old.capacity >= capacity &&
           old.capacity as u64 * ROW_CHARGE <= gs_memory::available(b,owner,gs_memory::QUERY) &&
           old.type_capacity >= types.len && old.key_capacity >= keys.len &&
           gs_memory::same_retained(old.charge_owner,gs_memory::retained_owner(b,owner)) { i = candidate; break; }
    }
    var start = c.rows.len; var generation: u64 = 1;
    var type_start = c.types.len; var type_capacity: i64 = 0;
    var key_start = c.keys.len; var key_capacity: i64 = 0;
    let growing = i < 0;
    if i >= 0 {
        let old .= c.entries[i];
        start = old.start; capacity = old.capacity; generation = old.generation + 1;
        type_start = old.type_start; type_capacity = old.type_capacity;
        key_start = old.key_start; key_capacity = old.key_capacity;
        let admitted = gs_memory::reuse_live(b,owner,gs_memory::METADATA,metadata_bytes(old));
        if admitted != 0 { return Result { diagnostic: gs_temporary::Result { status: admitted } }; }
        let workspace = gs_memory::reuse_live(b,owner,gs_memory::QUERY,capacity as u64 * ROW_CHARGE);
        if workspace != 0 {
            let released = gs_memory::release_live(b,owner,gs_memory::METADATA,metadata_bytes(old));
            return Result { diagnostic: gs_temporary::Result { status: workspace, secondary: released } };
        }
    } else {
        if c.entries.len as u64 >= gs_memory::MAX_LIMIT / ENTRY_CHARGE ||
           c.rows.len as u64 > gs_memory::MAX_LIMIT / ROW_CHARGE - capacity as u64 ||
           c.types.len as u64 > gs_memory::MAX_LIMIT / TYPE_CHARGE - types.len as u64 ||
           c.keys.len as u64 > gs_memory::MAX_LIMIT / KEY_CHARGE - keys.len as u64 {
            return Result { diagnostic: gs_temporary::Result { status: gs_temporary::LIMIT } };
        }
        let admitted = gs_temporary::admit(b,owner,ENTRY_CHARGE);
        if admitted != 0 { return Result { diagnostic: gs_temporary::Result { status: admitted } }; }
        i = c.entries.len; c.entries.push(Entry {});
    }
    c.runtime = runtime; c.broker = b.identity;
    c.entries[i] = Entry { active: true, generation: generation, invocation: invocation, owner: owner,
        charge_owner: gs_memory::retained_owner(b,owner), start: start, capacity: if growing { 0 } else { capacity },
        metadata_live: true, directory_live: !growing, options: options, fields: types.len, key_count: keys.len,
        sequence_column: sequence_column, max_row_bytes: gs_query_rows::max_row_bytes(pool,input),
        type_start: type_start, type_capacity: type_capacity, key_start: key_start, key_capacity: key_capacity, top_k: top, k: k };
    let e .= c.entries[i];
    var h = Handle { runtime, invocation, i, generation };
    fn failure(status: i32) -> Result {
        var primary = e.diagnostic;
        if primary.status != status { primary = gs_temporary::Result { status: status }; }
        let cleanup = close(b,slab,tracker,run,quota,pool,c,h,meter,context,io,Poll);
        if primary.secondary == 0 {
            primary.secondary = if cleanup.status != 0 { cleanup.status } else { cleanup.secondary };
            primary.secondary_native_status = if cleanup.status != 0 { cleanup.native_status } else { cleanup.secondary_native_status };
            primary.secondary_error = if cleanup.status != 0 { cleanup.error } else { cleanup.secondary_error };
            primary.cleanup = cleanup.cleanup;
        }
        return Result { diagnostic: primary, handle: h };
    }
    if growing {
        while e.type_capacity < e.fields {
            let chunk = if e.fields - e.type_capacity > 1024 { 1024 } else { e.fields - e.type_capacity };
            if !gs_work::spend(meter,context,chunk as u64,Poll) { return failure(meter.status); }
            let admitted = gs_temporary::admit(b,owner,chunk as u64 * TYPE_CHARGE);
            if admitted != 0 { return failure(admitted); }
            for field in chunk { c.types.push(types[e.type_capacity + field]); }
            e.type_capacity += chunk;
        }
        while e.key_capacity < e.key_count {
            let chunk = if e.key_count - e.key_capacity > 1024 { 1024 } else { e.key_count - e.key_capacity };
            if !gs_work::spend(meter,context,chunk as u64,Poll) { return failure(meter.status); }
            let admitted = gs_temporary::admit(b,owner,chunk as u64 * KEY_CHARGE);
            if admitted != 0 { return failure(admitted); }
            for key in chunk { c.keys.push(keys[e.key_capacity + key]); }
            e.key_capacity += chunk;
        }
    } else {
        for field in e.fields {
            if !gs_work::spend(meter,context,1,Poll) { return failure(meter.status); }
            c.types[e.type_start + field] = types[field];
        }
        for key in e.key_count {
            if !gs_work::spend(meter,context,1,Poll) { return failure(meter.status); }
            c.keys[e.key_start + key] = keys[key];
        }
    }
    if growing {
        while e.capacity < capacity {
            let chunk = if capacity - e.capacity > 1024 { 1024 } else { capacity - e.capacity };
            if !gs_work::spend(meter,context,chunk as u64,Poll) { return failure(meter.status); }
            let bytes = chunk as u64 * ROW_CHARGE;
            let admission = gs_memory::reserve(b,owner,gs_memory::QUERY,bytes,bytes);
            if admission.status != 0 {
                return failure(remember(e,gs_temporary::Result { status: admission.status, subcode: admission.subcode }));
            }
            var reservation = admission.handle;
            let committed = gs_memory::commit(b,reservation);
            if committed != 0 { return failure(committed); }
            for number in chunk { c.rows.push(gs_query_order::Row {}); c.offsets.push(0); }
            e.capacity += chunk; e.directory_live = true;
        }
    }
    if count != 0 && (!top || k != 0) {
        let allocation = gs_slab::allocate_checked(slab,b,owner,gs_memory::QUERY,gs_slab::BYTES,payload_bytes,gs_memory::Handle {},false);
        if allocation.status != 0 {
            return failure(remember(e,gs_temporary::Result { status: allocation.status, subcode: allocation.subcode }));
        }
        e.payload = allocation.handle;
    }
    let external = pool.stores[input.index].first_spool >= 0;
    for number in count {
        let row = gs_query_rows::read(b,slab,run,pool,input,number,meter,context,io,Poll);
        if row.status != 0 {
            e.diagnostic = gs_temporary::Result { status: row.status, native_status: row.native_status, error: row.error };
            return failure(row.status);
        }
        if row.end || row.bytes.len > options.hard_row_bytes { return failure(gs_temporary::CORRUPT); }
        let decoded = checked_row(c,e,row.bytes,external,number as u64,meter,context,Poll); if decoded.status != 0 { return failure(decoded.status); }
        if top && k == 0 { continue; }
        var slot = e.count;
        if top && e.count == k {
            let compared = gs_query_order::compare_rows(decoded.row,c.rows[start],types,keys,meter,context,Poll);
            if compared.status != 0 { return failure(compared.status); }
            if compared.order >= 0 { continue; }
            slot = 0;
        }
        if !top && (e.count == e.capacity || row.bytes.len > payload_bytes - e.used) && e.count > 0 {
            let status = flush(b,slab,tracker,run,quota,pool,c,e,meter,context,io,Poll); if status != 0 { return failure(status); }
            slot = 0;
        }
        if !top && row.bytes.len > payload_bytes {
            let resized = gs_slab::resize(slab,b,e.payload,row.bytes.len); if resized != 0 { return failure(resized); }
            payload_bytes = row.bytes.len;
        }
        let destination = gs_slab::view(slab,b,e.payload); if destination.status != 0 { return failure(destination.status); }
        let offset = if top { if slot == 0 && e.count == k { c.offsets[start] } else { slot * options.hard_row_bytes } } else { e.used };
        let copied = gs_page::copy_bytes_metered(destination.bytes[offset..offset + row.bytes.len],row.bytes,meter,context,Poll);
        if copied != 0 { return failure(copied); }
        c.rows[start + slot] = gs_query_order::Row { bytes: destination.bytes[offset..offset + row.bytes.len], sequence: decoded.row.sequence };
        c.offsets[start + slot] = offset;
        if slot == e.count { e.count += 1; }
        if top {
            if e.count == k {
                if slot == 0 { let status = top_sift(c,e,0,meter,context,Poll); if status != 0 { return failure(status); } }
                else {
                    var parent = e.count / 2;
                    while parent > 0 { parent -= 1; let status = top_sift(c,e,parent,meter,context,Poll); if status != 0 { return failure(status); } }
                }
            }
        } else { e.used += row.bytes.len; }
    }
    if e.run_count > 0 && e.count > 0 {
        let status = flush(b,slab,tracker,run,quota,pool,c,e,meter,context,io,Poll); if status != 0 { return failure(status); }
    }
    if e.run_count == 0 {
        let status = if !external && e.sequence_column < 0 {
            gs_query_order::sort_trusted(c.rows[start..start + e.count],types,keys,meter,context,Poll)
        } else {
            gs_query_order::sort(c.rows[start..start + e.count],types,keys,meter,context,Poll)
        };
        if status != 0 { return failure(status); }
        if e.count > 0 { gs_work::count(meter.physical.sort_runs); }
    } else {
        for number in e.capacity { c.rows[start + number] = gs_query_order::Row {}; }
        let released = gs_slab::release(slab,b,e.payload); if released != 0 { return failure(released); }
        let fan_in = memory_fan_in(e);
        while e.run_count > fan_in {
            let status = compact(b,slab,tracker,run,quota,pool,c,e,false,meter,context,io,Poll);
            if status != 0 { return failure(status); }
        }
        for number in e.run_count {
            let row = read_run(b,slab,run,pool,c,e,number,meter,context,io,Poll); if row.status != 0 { return failure(row.status); }
            if row.end { continue; }
            var child = e.heads; e.heap[child] = gs_query_order::Head { run: number, row: row.row }; e.heads += 1;
            while child > 0 {
                let parent = (child - 1) / 2;
                let compared = gs_query_order::head_compare(e.heap[parent],e.heap[child],types,keys,meter,context,Poll);
                if compared.status != 0 { return failure(compared.status); }
                if compared.order <= 0 { break; }
                let saved = e.heap[parent]; e.heap[parent] = e.heap[child]; e.heap[child] = saved; child = parent;
            }
        }
    }
    e.ready = true; return Result { handle: h };
}
// In-memory flat BIGINT sort: adopts flat_slab directly as e.payload (zero copy)
// with layout [vals[0..cols], pres_mask] per row ((cols + 1) * 8 bytes).
fn sort_flat<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Cursor&,
    flat_slab: gs_slab::Handle&, row_count: i64, cols: i64,
    types: const gs_value::Type[:], keys: const gs_query_order::Key[:],
    owner: gs_memory::Handle, runtime: u64, invocation: u64, options: Options,
    meter: gs_work::Meter&, context: C&) -> Result {
    if runtime == 0 || invocation == 0 || (c.runtime != 0 && (c.runtime != runtime || c.broker != b.identity)) ||
       gs_memory::connection_index(b,owner) < 0 || cols < 1 || cols > 8 || types.len != cols ||
       keys.len < 1 || keys.len > 3 || row_count < 0 {
        return Result { diagnostic: gs_temporary::Result { status: gs_temporary::MISUSE } };
    }
    let capacity = if row_count < 1 { 1 } else { row_count };
    let dir_bytes = capacity as u64 * ROW_CHARGE;
    if dir_bytes > gs_memory::available(b,owner,gs_memory::QUERY) {
        return Result { diagnostic: gs_temporary::Result { status: gs_temporary::LIMIT, subcode: gs_error::QUERY_MEMORY } };
    }
    var i: i64 = -1;
    for candidate in c.entries.len {
        let old .= c.entries[candidate];
        if !old.active && old.generation < gs_memory::MAX_GENERATION && old.capacity >= capacity &&
           old.capacity as u64 * ROW_CHARGE <= gs_memory::available(b,owner,gs_memory::QUERY) &&
           old.type_capacity >= types.len && old.key_capacity >= keys.len &&
           gs_memory::same_retained(old.charge_owner,gs_memory::retained_owner(b,owner)) { i = candidate; break; }
    }
    var start = c.rows.len; var generation: u64 = 1;
    var type_start = c.types.len; var type_capacity: i64 = 0;
    var key_start = c.keys.len; var key_capacity: i64 = 0;
    let growing = i < 0;
    var cap = capacity;
    if i >= 0 {
        let old .= c.entries[i];
        start = old.start; cap = old.capacity; generation = old.generation + 1;
        type_start = old.type_start; type_capacity = old.type_capacity;
        key_start = old.key_start; key_capacity = old.key_capacity;
        let admitted = gs_memory::reuse_live(b,owner,gs_memory::METADATA,metadata_bytes(old));
        if admitted != 0 { return Result { diagnostic: gs_temporary::Result { status: admitted } }; }
        let workspace = gs_memory::reuse_live(b,owner,gs_memory::QUERY,cap as u64 * ROW_CHARGE);
        if workspace != 0 {
            let released = gs_memory::release_live(b,owner,gs_memory::METADATA,metadata_bytes(old));
            return Result { diagnostic: gs_temporary::Result { status: workspace, secondary: released } };
        }
    } else {
        if c.entries.len as u64 >= gs_memory::MAX_LIMIT / ENTRY_CHARGE ||
           c.rows.len as u64 > gs_memory::MAX_LIMIT / ROW_CHARGE - cap as u64 ||
           c.types.len as u64 > gs_memory::MAX_LIMIT / TYPE_CHARGE - types.len as u64 ||
           c.keys.len as u64 > gs_memory::MAX_LIMIT / KEY_CHARGE - keys.len as u64 {
            return Result { diagnostic: gs_temporary::Result { status: gs_temporary::LIMIT } };
        }
        let admitted = gs_temporary::admit(b,owner,ENTRY_CHARGE);
        if admitted != 0 { return Result { diagnostic: gs_temporary::Result { status: admitted } }; }
        i = c.entries.len; c.entries.push(Entry {});
    }
    c.runtime = runtime; c.broker = b.identity;
    c.entries[i] = Entry { active: true, generation: generation, invocation: invocation, owner: owner,
        charge_owner: gs_memory::retained_owner(b,owner), start: start, capacity: if growing { 0 } else { cap },
        metadata_live: true, directory_live: !growing, options: options, fields: types.len, key_count: keys.len,
        sequence_column: -1, max_row_bytes: (cols + 1) * 8,
        type_start: type_start, type_capacity: type_capacity, key_start: key_start, key_capacity: key_capacity,
        flat: true };
    var h = Handle { runtime,invocation,i,generation }; let e .= c.entries[i];
    fn fail_flat(status: i32) -> Result {
        if e.directory_live { let _ = gs_memory::release_live(b,e.owner,gs_memory::QUERY,e.capacity as u64 * ROW_CHARGE); e.directory_live = false; }
        if e.metadata_live { let _ = gs_memory::release_live(b,e.owner,gs_memory::METADATA,metadata_bytes(e)); e.metadata_live = false; }
        e.active = false; e.ready = false;
        return Result { diagnostic: gs_temporary::Result { status: status } };
    }
    if growing {
        if types.len > 0 {
            let admitted = gs_temporary::admit(b,owner,types.len as u64 * TYPE_CHARGE);
            if admitted != 0 { return fail_flat(admitted); }
            for number in types.len { c.types.push(types[number]); }
            e.type_capacity = types.len;
        }
        if keys.len > 0 {
            let admitted = gs_temporary::admit(b,owner,keys.len as u64 * KEY_CHARGE);
            if admitted != 0 { return fail_flat(admitted); }
            for number in keys.len { c.keys.push(keys[number]); }
            e.key_capacity = keys.len;
        }
        var grown: i64 = 0;
        while grown < cap {
            let chunk = min(1024,cap - grown);
            let bytes = chunk as u64 * ROW_CHARGE;
            var reservation = gs_memory::reserve(b,owner,gs_memory::QUERY,bytes,bytes);
            if reservation.status != 0 { return fail_flat(reservation.status); }
            let committed = gs_memory::commit(b,reservation.handle);
            if committed != 0 { return fail_flat(committed); }
            for _ in chunk { c.rows.push(gs_query_order::Row {}); c.offsets.push(0); }
            grown += chunk; e.capacity = grown; e.directory_live = true;
            if !gs_work::spend(meter,context,chunk as u64,Poll) { return fail_flat(meter.status); }
        }
    } else {
        for number in types.len { c.types[e.type_start + number] = types[number]; }
        for number in keys.len { c.keys[e.key_start + number] = keys[number]; }
    }
    if row_count > 0 {
        let view = gs_slab::view(slab,b,flat_slab);
        if view.status != 0 { return fail_flat(view.status); }
        let buf = view.bytes;
        let stride = (cols + 1) * 8;
        let k0 = keys[0]; let k0_col = k0.column; let k0_bit = 1 as u64 << k0_col;
        let has_k1 = keys.len >= 2;
        let k1 = if has_k1 { keys[1] } else { gs_query_order::Key {} };
        let k1_col = if has_k1 { k1.column } else { 0 }; let k1_bit = 1 as u64 << k1_col;
        let k2 = if keys.len == 3 { keys[2] } else { gs_query_order::Key {} };
        var all_nonnull = true;
        var pw: u64 = 0;
        for r in row_count {
            pw += 1;
            if pw == 1024 {
                if !gs_work::spend(meter,context,1024,Poll) { return fail_flat(meter.status); }
                pw = 0;
            }
            let base = r * stride;
            let pmask = gs_page::read_u64(buf,base + cols * 8);
            let p0 = (pmask & k0_bit) != 0;
            let v0 = if p0 { gs_page::read_u64(buf,base + k0_col * 8) as! i64 } else { 0 };
            if !p0 { all_nonnull = false; }
            var v1: i64 = 0; var s1: u8 = 0;
            if has_k1 {
                let p1 = (pmask & k1_bit) != 0;
                if p1 { v1 = gs_page::read_u64(buf,base + k1_col * 8) as! i64; s1 = 2; }
                else { s1 = 1; all_nonnull = false; }
            }
            c.rows[start + r] = gs_query_order::Row { sequence: r as u64, fast_key: v0, fast_key2: v1,
                fast_state: if p0 { 2 } else { 1 }, fast_state2: s1 };
        }
        if pw > 0 && !gs_work::spend(meter,context,pw,Poll) { return fail_flat(meter.status); }
        let status = gs_query_order::sort_flat_rows(c.rows[start..start + row_count],k0,k1,k2,keys.len,all_nonnull,
            buf,stride,cols,meter,context,Poll);
        if status != 0 { return fail_flat(status); }
        gs_work::count(meter.physical.sort_runs);
    }
    e.payload = flat_slab; flat_slab = gs_slab::Handle {};
    e.count = row_count; e.used = row_count * (cols + 1) * 8;
    e.ready = true; return Result { handle: h };
}
// Returned bytes survive operations on other sort handles. Advancing this
// handle may invalidate them; consume/copy before next or close. Schema/key
// arguments supply the integration shape; the admitted entry copies govern all
// comparisons. On failure close the handle rather than continuing iteration.
fn next<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, run: gs_temporary::Run&, pool: gs_query_rows::Pool&,
                c: Cursor&, h: Handle, types: const gs_value::Type[:], keys: const gs_query_order::Key[:],
                meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_spool::Row {
    let i = index(b,c,h); if i < 0 || !c.entries[i].ready { return gs_spool::Row { status: gs_temporary::MISUSE }; }
    let e .= c.entries[i];
    if types.len != e.fields || keys.len != e.key_count { return gs_spool::Row { status: gs_temporary::MISUSE }; }
    loop {
        if !gs_work::spend(meter,context,1,Poll) { return gs_spool::Row { status: meter.status }; }
        if e.emitted == e.options.limit { return gs_spool::Row { end: true }; }
        var row = gs_query_order::Row {};
        if e.run_count == 0 {
            if e.cursor == e.count { return gs_spool::Row { end: true }; }
            row = c.rows[e.start + e.cursor]; e.cursor += 1;
        } else {
            if e.pending_run >= 0 {
                let replacement = read_run(b,slab,run,pool,c,e,e.pending_run,meter,context,io,Poll);
                if replacement.status != 0 { return gs_spool::Row { status: replacement.status, native_status: e.diagnostic.native_status, error: e.diagnostic.error }; }
                if replacement.end { e.heads -= 1; if e.heads > 0 { e.heap[0] = e.heap[e.heads]; } }
                else { e.heap[0] = gs_query_order::Head { run: e.pending_run, row: replacement.row }; }
                e.pending_run = -1;
                let status = gs_query_order::sift_heads(e.heap,e.heads,schema(c,e),ordering(c,e),meter,context,Poll);
                if status != 0 { return gs_spool::Row { status: status }; }
            }
            if e.heads == 0 { return gs_spool::Row { end: true }; }
            row = e.heap[0].row; e.pending_run = e.heap[0].run;
        }
        if e.skipped < e.options.offset { e.skipped += 1; continue; }
        e.emitted += 1; return gs_spool::Row { bytes: row.bytes };
    }
}

fn close_pair(b: gs_memory::Broker&, e: Workspace, input: gs_query_rows::Handle&, sorted: Handle&) -> gs_temporary::Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let masked = e.io.mask_cancellation; e.io.mask_cancellation = true;
    defer e.io.mask_cancellation = masked;
    if sorted.runtime != 0 {
        let closed = close(b,e.slab,e.tracker,e.run,e.quota,e.rows,e.sorter,sorted,meter,context,e.io,gs_work::uninterrupted);
        if closed.status != 0 || closed.secondary != 0 { return closed; }
    }
    if input.runtime != 0 {
        return gs_query_rows::close(b,e.slab,e.tracker,e.run,e.quota,e.rows,input,meter,context,e.io,gs_work::uninterrupted);
    }
    return gs_temporary::Result {};
}
