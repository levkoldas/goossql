import .spool;
import .cast;
namespace gs_query_rows;

// Flat, reusable ownership. A row borrows its store until the next append,
// read, seal or close of that store; operations on other stores preserve it.
// memory_bytes bounds committed framed bytes, not the slab allocator's retained
// size classes. Crossing it spills actual rows, including the triggering row.
// Blocks group up to 1024 rows/64KiB; an oversize row gets one bounded block.
// A descending binary-tier segment chain has at most 63 live segments. Merging
// needs only one input and one output spool's buffers, never a row directory.
// seal compacts disk segments for append-all/read-many operators; recursive
// consumers can instead interleave append and read without sealing the store.
const BLOCK_BYTES: i64 = 65536;
const BLOCK_ROWS: u64 = 1024;
// Typed spans grow only after broker admission. Schema cells are METADATA;
// decoder and triggering-input cells are QUERY, never fixed-width stack frames.
const STORE_CHARGE: u64 = 1024;
const TYPE_CHARGE: u64 = 8;
const VALUE_CHARGE: u64 = 64;
const BLOCK_CHARGE: u64 = 256;
const SEGMENT_CHARGE: u64 = 192;
const MAX_ROWS: u64 = 9223372036854775807;
struct Handle { runtime: u64 = 0, invocation: u64 = 0, index: i64 = -1, generation: u64 = 0 }
struct Result { status: i32 = 0, handle: Handle = Handle {} }
struct Index { status: i32 = 0, index: i64 = -1, subcode: u32 = 0 }
struct Cells {
    start: i64 = 0, capacity: i64 = 0, retained: u64 = 0, live: bool = false,
    owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {}
}
struct BlockCursor {
    block_id: i64 = -1, block_first: u64 = 0, row_in_block: u64 = 0, offset: i64 = 0
}
struct Store {
    generation: u64 = 1, active: bool = false, failed: bool = false, sealed: bool = false,
    invocation: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {},
    charge_owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {}, free_next: i64 = -1,
    schema: Cells = Cells {}, workspace: Cells = Cells {},
    memory_bytes: i64 = 0, hard_row_bytes: i64 = 0, memory_used: i64 = 0, max_row_bytes: i64 = 0,
    spill_buffer_bytes: i64 = gs_spool::DEFAULT_BUFFER,
    rows: u64 = 0, first_block: i64 = -1, last_block: i64 = -1,
    encoded_bytes: u64 = 0,
    first_spool: i64 = -1, last_spool: i64 = -1, loaded_spool: i64 = -1,
    borrow_buffer: gs_slab::Handle = gs_slab::Handle {}, pending_row: gs_slab::Handle = gs_slab::Handle {},
    schema_set: bool = false, fields: i64 = 0,
    read_cursors: BlockCursor[2] = [BlockCursor {}, BlockCursor {}], read_slot: i64 = 0,
    block_count: i64 = 0, skip_anchor: i64 = -1, skip_acc: u64 = 0
}
struct Block {
    active: bool = false, charge_owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    data: gs_slab::Handle = gs_slab::Handle {}, next: i64 = -1, free_next: i64 = -1,
    used: i64 = 0, rows: u64 = 0, indexed: bool = false,
    skip_next: i64 = -1, skip_rows: u64 = 0
}
struct Segment {
    active: bool = false, charge_owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    next: i64 = -1, previous: i64 = -1, free_next: i64 = -1,
    spool: gs_spool::Spool = gs_spool::Spool {}
}
root struct Pool {
    runtime: u64 = 0, broker: u64 = 0,
    free_stores: i64 = -1, free_blocks: i64 = -1, free_spools: i64 = -1,
    stores: Store[>..] = [], blocks: Block[>..] = [], spools: Segment[>..] = [],
    types: gs_value::Type[>..] = [], values: gs_value::Value[>..] = []
}
fn index(p: const Pool&, h: Handle) -> i64 {
    if p.runtime == 0 || h.runtime != p.runtime || h.invocation == 0 || h.index < 0 || h.index >= p.stores.len { return -1; }
    let s .= p.stores[h.index];
    return if s.active && h.invocation == s.invocation && h.generation == s.generation { h.index } else { -1 };
}
fn checked(b: const gs_memory::Broker&, p: const Pool&, h: Handle) -> i64 {
    let i = index(p,h);
    return if i >= 0 && p.broker == b.identity && gs_memory::connection_index(b,p.stores[i].owner) >= 0 { i } else { -1 };
}
fn reactivate(b: gs_memory::Broker&, from: gs_memory::RetainedOwner, owner: gs_memory::Handle, bytes: u64) -> i32 {
    return if gs_memory::same_retained(from,gs_memory::retained_owner(b,owner)) {
        gs_memory::reuse_live(b,owner,gs_memory::METADATA,bytes)
    } else { gs_memory::transfer_retained(b,from,gs_memory::METADATA,owner,gs_memory::METADATA,bytes,bytes) };
}
fn open(b: gs_memory::Broker&, p: Pool&, owner: gs_memory::Handle, runtime: u64, invocation: u64,
        memory_bytes: i64, hard_row_bytes: i64) -> Result {
    if runtime == 0 || invocation == 0 || gs_memory::connection_index(b,owner) < 0 ||
       (p.runtime != 0 && (p.runtime != runtime || p.broker != b.identity)) { return Result { status: gs_temporary::MISUSE }; }
    if memory_bytes < 0 || memory_bytes > gs_memory::MAX_LIMIT as i64 || hard_row_bytes < 12 || hard_row_bytes > gs_value::MAX_ROW_BYTES {
        return Result { status: gs_temporary::LIMIT };
    }
    var i = p.free_stores;
    var generation: u64 = 1;
    var schema = Cells {}; var workspace = Cells {};
    if i >= 0 {
        let status = reactivate(b,p.stores[i].charge_owner,owner,STORE_CHARGE);
        if status != 0 { return Result { status: status }; }
        generation = p.stores[i].generation + 1; p.free_stores = p.stores[i].free_next;
        schema = p.stores[i].schema; workspace = p.stores[i].workspace;
    } else {
        if p.stores.len as u64 >= gs_memory::MAX_LIMIT / STORE_CHARGE { return Result { status: gs_temporary::LIMIT }; }
        let status = gs_temporary::admit(b,owner,STORE_CHARGE);
        if status != 0 { return Result { status: status }; }
        i = p.stores.len; p.stores.push(Store {});
    }
    p.runtime = runtime; p.broker = b.identity;
    p.stores[i] = Store { generation: generation, active: true, invocation: invocation, owner: owner,
        charge_owner: gs_memory::retained_owner(b,owner), memory_bytes: memory_bytes, hard_row_bytes: hard_row_bytes,
        schema: schema, workspace: workspace };
    return Result { handle: Handle { runtime, invocation, i, generation } };
}
fn count(p: const Pool&, h: Handle) -> u64 {
    let i = index(p,h); return if i < 0 { 0 } else { p.stores[i].rows };
}
// Observed canonical row width, excluding the block's four-byte row framing.
// Empty stores and invalid handles return zero; closing/reopening resets it.
fn max_row_bytes(p: const Pool&, h: Handle) -> i64 {
    let i = index(p,h); return if i < 0 { 0 } else { p.stores[i].max_row_bytes };
}
// Canonical payload bytes across memory and disk, excluding spill framing.
// Saturation is sufficient for all consumers, whose budget is below u64 max.
fn encoded_bytes(p: const Pool&, h: Handle) -> u64 {
    let i = index(p,h); return if i < 0 { 0 } else { p.stores[i].encoded_bytes };
}
fn record_row(s: Store&, bytes: i64) {
    s.rows += 1; gs_work::count(s.encoded_bytes,bytes as u64);
    if bytes > s.max_row_bytes { s.max_row_bytes = bytes; }
}
fn fail(p: Pool&, i: i64, result: gs_temporary::Result) -> gs_temporary::Result {
    p.stores[i].failed = true; return result;
}
fn ensure_cells<T,C,Poll>(b: gs_memory::Broker&, owner: gs_memory::Handle, cells: Cells&, array: T[>..]&,
                          fields: i64, category: i32, charge: u64, empty: T,
                          meter: gs_work::Meter&, context: C&) -> i32 {
    if fields < 0 || fields > gs_value::MAX_ROW_FIELDS { return gs_temporary::LIMIT; }
    if meter.status != 0 { return meter.status; }
    if fields == 0 { return 0; }
    let retained = gs_memory::retained_owner(b,owner);
    if cells.retained != 0 && !gs_memory::same_retained(cells.owner,retained) {
        if cells.live { return gs_temporary::MISUSE; }
        let status = gs_memory::transfer_retained(b,cells.owner,category,owner,category,cells.retained);
        if status != 0 { return status; }
    }
    cells.owner = retained;
    if cells.capacity < fields && cells.start + cells.capacity != array.len {
        if cells.live {
            let status = gs_memory::release_live(b,owner,category,cells.capacity as u64 * charge);
            if status != 0 { return status; }
        }
        cells.start = array.len; cells.capacity = 0; cells.live = false;
    }
    if !cells.live && cells.capacity != 0 {
        let status = gs_memory::reuse_live(b,owner,category,cells.capacity as u64 * charge);
        if status != 0 { return status; }
        cells.live = true;
    }
    if cells.capacity >= fields { return 0; }
    var target: i64 = 1;
    while target < fields {
        if target > gs_value::MAX_ROW_FIELDS / 2 { target = gs_value::MAX_ROW_FIELDS; }
        else { target *= 2; }
    }
    while cells.capacity < target {
        let count = if target - cells.capacity > 1024 { 1024 } else { target - cells.capacity };
        if array.len as u64 + count as u64 > gs_memory::MAX_LIMIT / charge { return gs_temporary::LIMIT; }
        let bytes = count as u64 * charge;
        let admitted = gs_memory::reserve(b,owner,category,bytes,bytes);
        if admitted.status != 0 { return admitted.status; }
        var reservation = admitted.handle;
        if !gs_work::spend(meter,context,count as u64,Poll) {
            let released = gs_memory::release_reservation(b,reservation);
            return if released != 0 { released } else { meter.status };
        }
        let committed = gs_memory::commit(b,reservation);
        if committed != 0 { return committed; }
        for cell in count { array.push(empty); }
        cells.capacity += count; cells.retained += bytes; cells.live = true;
    }
    return 0;
}
fn release_cells(b: gs_memory::Broker&, owner: gs_memory::Handle, cells: Cells&, category: i32, charge: u64) -> i32 {
    if !cells.live { return 0; }
    let status = gs_memory::release_live(b,owner,category,cells.capacity as u64 * charge);
    if status == 0 { cells.live = false; }
    return status;
}
fn clear_values<C,Poll>(values: gs_value::Value[:], meter: gs_work::Meter&, context: C&) -> i32 {
    for field in values.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        values[field] = gs_value::Value {};
    }
    return 0;
}
fn ensure_workspace<C,Poll>(b: gs_memory::Broker&, p: Pool&, store: i64,
                            meter: gs_work::Meter&, context: C&) -> i32 {
    return ensure_cells(b,p.stores[store].owner,p.stores[store].workspace,p.values,p.stores[store].fields,
        gs_memory::QUERY,VALUE_CHARGE,gs_value::Value {},meter,context,Poll);
}
fn drop_buffers(b: gs_memory::Broker&, slab: gs_slab::Pool&, p: Pool&, segment: i64) -> i32 {
    let s .= p.spools[segment].spool;
    gs_spool::discard_read(s);
    if s.data_buffer.pool != 0 {
        let status = gs_slab::release(slab,b,s.data_buffer); if status != 0 { return status; }
    }
    if s.index_buffer.pool != 0 {
        let status = gs_slab::release(slab,b,s.index_buffer); if status != 0 { return status; }
    }
    if s.growth_buffer.pool != 0 {
        let status = gs_slab::release(slab,b,s.growth_buffer); if status != 0 { return status; }
    }
    return 0;
}
fn invalidate(b: gs_memory::Broker&, slab: gs_slab::Pool&, p: Pool&, store: i64) -> i32 {
    let loaded = p.stores[store].loaded_spool;
    if loaded < 0 { return 0; }
    let status = drop_buffers(b,slab,p,loaded);
    if status == 0 { p.stores[store].loaded_spool = -1; }
    return status;
}
// Descriptor compaction may consume the segment supplying append's values.
// Detach its existing data slab instead of copying a row or retaining recipes.
fn protect_borrow(b: gs_memory::Broker&, slab: gs_slab::Pool&, p: Pool&, store: i64) -> i32 {
    let loaded = p.stores[store].loaded_spool;
    if p.stores[store].borrow_buffer.pool != 0 || loaded < 0 { return 0; }
    p.stores[store].borrow_buffer = p.spools[loaded].spool.data_buffer;
    p.spools[loaded].spool.data_buffer = gs_slab::Handle {};
    return invalidate(b,slab,p,store);
}
fn release_borrow(b: gs_memory::Broker&, slab: gs_slab::Pool&, p: Pool&, store: i64) -> i32 {
    if p.stores[store].borrow_buffer.pool == 0 { return 0; }
    return gs_slab::release(slab,b,p.stores[store].borrow_buffer);
}
fn load_buffers(b: gs_memory::Broker&, slab: gs_slab::Pool&, p: Pool&, store: i64, segment: i64) -> i32 {
    if p.stores[store].loaded_spool != segment {
        let status = invalidate(b,slab,p,store); if status != 0 { return status; }
        p.stores[store].loaded_spool = segment;
    }
    let s .= p.spools[segment].spool;
    if s.data_buffer.pool == 0 {
        let data = gs_slab::allocate_checked(slab,b,s.owner,gs_memory::QUERY,gs_slab::BYTES,
            if s.seekable { gs_spool::MIN_BUFFER } else { s.soft_buffer },gs_memory::Handle {},false);
        if data.status != 0 { return data.status; }
        s.data_buffer = data.handle;
    }
    if s.seekable && s.index_buffer.pool == 0 {
        let data = gs_slab::allocate_checked(slab,b,s.owner,gs_memory::QUERY,gs_slab::BYTES,
            gs_spill_format::INDEX_BYTES,gs_memory::Handle {},false);
        if data.status != 0 { return data.status; }
        s.index_buffer = data.handle;
    }
    return 0;
}
fn new_block(b: gs_memory::Broker&, slab: gs_slab::Pool&, p: Pool&, store: i64, framed: i64) -> Index {
    let owner = p.stores[store].owner;
    var i = p.free_blocks;
    if i >= 0 {
        let status = reactivate(b,p.blocks[i].charge_owner,owner,BLOCK_CHARGE);
        if status != 0 { return Index { status: status }; }
        p.free_blocks = p.blocks[i].free_next;
    } else {
        if p.blocks.len as u64 >= gs_memory::MAX_LIMIT / BLOCK_CHARGE { return Index { status: gs_temporary::LIMIT }; }
        let status = gs_temporary::admit(b,owner,BLOCK_CHARGE);
        if status != 0 { return Index { status: status }; }
        i = p.blocks.len; p.blocks.push(Block {});
    }
    p.blocks[i] = Block { active: true, charge_owner: gs_memory::retained_owner(b,owner) };
    let prev = p.stores[store].last_block;
    if prev >= 0 {
        p.blocks[prev].next = i;
        p.stores[store].skip_acc += p.blocks[prev].rows;
        if p.stores[store].block_count % 16 == 0 {
            if p.stores[store].skip_anchor >= 0 {
                p.blocks[p.stores[store].skip_anchor].skip_next = i;
                p.blocks[p.stores[store].skip_anchor].skip_rows = p.stores[store].skip_acc;
            }
            p.stores[store].skip_anchor = i;
            p.stores[store].skip_acc = 0;
        }
    } else {
        p.stores[store].first_block = i;
        p.stores[store].skip_anchor = i;
        p.stores[store].skip_acc = 0;
    }
    p.stores[store].last_block = i;
    p.stores[store].block_count += 1;
    var bytes = p.stores[store].memory_bytes;
    if bytes > BLOCK_BYTES { bytes = BLOCK_BYTES; }
    if bytes < framed { bytes = framed; }
    let data = gs_slab::allocate_checked(slab,b,owner,gs_memory::QUERY,gs_slab::BYTES,bytes,gs_memory::Handle {},false);
    if data.status != 0 { return Index { status: data.status, subcode: data.subcode }; }
    p.blocks[i].data = data.handle;
    p.blocks[i].indexed = bytes >= framed + 4;
    return Index { index: i };
}
fn release_blocks<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, p: Pool&, store: i64,
                          meter: gs_work::Meter&, context: C&) -> i32 {
    p.stores[store].read_cursors = [BlockCursor {}, BlockCursor {}];
    p.stores[store].read_slot = 0;
    p.stores[store].block_count = 0;
    p.stores[store].skip_anchor = -1;
    p.stores[store].skip_acc = 0;
    while p.stores[store].first_block >= 0 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let i = p.stores[store].first_block;
        if p.blocks[i].data.pool != 0 {
            let status = gs_slab::release(slab,b,p.blocks[i].data); if status != 0 { return status; }
        }
        let status = gs_memory::release_live(b,p.stores[store].owner,gs_memory::METADATA,BLOCK_CHARGE);
        if status != 0 { return status; }
        p.stores[store].memory_used -= p.blocks[i].used;
        p.stores[store].first_block = p.blocks[i].next;
        p.blocks[i].active = false; p.blocks[i].free_next = p.free_blocks; p.free_blocks = i;
    }
    p.stores[store].last_block = -1; return 0;
}
fn spill_admission(r: const gs_temporary::Run&, q: const gs_temporary::Quota&, owner: gs_memory::Handle, parent: u64, query_limited: bool) -> gs_temporary::Result {
    if q.identity == 0 || !gs_memory::same(q.owner,owner) { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    if !r.active && parent == 0 {
        return gs_temporary::Result { status: gs_temporary::LIMIT, subcode: if query_limited { gs_error::QUERY_MEMORY } else { 0 } };
    }
    if q.limit == 0 { return gs_temporary::Result { status: gs_temporary::LIMIT, subcode: gs_error::TEMP_BYTES }; }
    return gs_temporary::Result {};
}
fn ensure_run<C,Poll>(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: gs_temporary::Run&,
                      q: gs_temporary::Quota&, owner: gs_memory::Handle, parent: u64, query_limited: bool,
                      meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let admitted = spill_admission(r,q,owner,parent,query_limited);
    if admitted.status != 0 { return admitted; }
    if r.active {
        return gs_temporary::Result { status: if gs_temporary::check(r,q) && r.writable &&
            gs_memory::same(r.owner,owner) && r.parent == parent { 0 } else { gs_temporary::MISUSE } };
    }
    return gs_temporary::create(b,t,r,owner,q,parent,meter,context,io,Poll);
}
fn allocate_segment<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                       r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, store: i64,
                       meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&, seekable: bool = true) -> gs_temporary::Result {
    if !gs_temporary::check(r,q) { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    if gs_temporary::descriptors_available(q) < (if seekable { 2 } else { 1 }) { return gs_temporary::Result { status: gs_temporary::LIMIT, subcode: gs_error::TEMP_DESCRIPTORS }; }
    let owner = p.stores[store].owner;
    var i = p.free_spools;
    if i >= 0 {
        // Spool's reusable record and its wrapper have separate retained leases.
        let s .= p.spools[i].spool;
        if s.charged && !gs_memory::same(s.owner,owner) {
            let transferred = gs_memory::transfer_retained(b,gs_memory::RetainedOwner { s.owner.broker,s.owner.index },
                gs_memory::METADATA,owner,gs_memory::METADATA,gs_spool::METADATA_CHARGE);
            if transferred != 0 { return gs_temporary::Result { status: transferred }; }
            s.owner = owner;
        }
        let status = reactivate(b,p.spools[i].charge_owner,owner,SEGMENT_CHARGE);
        if status != 0 { return gs_temporary::Result { status: status }; }
        p.free_spools = p.spools[i].free_next;
    } else {
        if p.spools.len as u64 >= gs_memory::MAX_LIMIT / SEGMENT_CHARGE { return gs_temporary::Result { status: gs_temporary::LIMIT }; }
        let status = gs_temporary::admit(b,owner,SEGMENT_CHARGE);
        if status != 0 { return gs_temporary::Result { status: status }; }
        i = p.spools.len; p.spools.push(Segment {});
    }
    let previous = p.stores[store].last_spool;
    p.spools[i].active = true; p.spools[i].charge_owner = gs_memory::retained_owner(b,owner);
    p.spools[i].next = -1; p.spools[i].previous = previous; p.spools[i].free_next = -1;
    if previous >= 0 { p.spools[previous].next = i; } else { p.stores[store].first_spool = i; }
    p.stores[store].last_spool = i;
    let buffer = p.stores[store].spill_buffer_bytes;
    let row = p.stores[store].hard_row_bytes + 100;
    let hard = max(if seekable { gs_spool::MIN_BUFFER } else { buffer },row);
    return gs_spool::create(b,t,slab,r,q,p.spools[i].spool,store as u64,p.stores[store].generation,
        seekable,min(buffer,hard),hard,gs_memory::Handle {},meter,context,io,Poll);
}

// A sorted run is read only once, in order. Use the same ownership and
// reclamation as random-access stores, but one sequential spool: no row
// blocks, seek index, segment compaction or repeated rewrites.
fn open_run<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&, r: gs_temporary::Run&,
    q: gs_temporary::Quota&, p: Pool&, h: Handle&, owner: gs_memory::Handle, runtime: u64, invocation: u64,
    hard_row_bytes: i64, buffer_bytes: i64, parent: u64, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let ready = ensure_run(b,t,r,q,owner,parent,true,meter,context,io,Poll);
    if ready.status != 0 { return ready; }
    let opened = open(b,p,owner,runtime,invocation,0,hard_row_bytes);
    if opened.status != 0 { return gs_temporary::Result { status: opened.status }; }
    h = opened.handle;
    p.stores[h.index].spill_buffer_bytes = buffer_bytes;
    return allocate_segment(b,slab,t,r,q,p,h.index,meter,context,io,false,Poll);
}
fn run_segment(b: const gs_memory::Broker&, p: const Pool&, h: Handle) -> i64 {
    let store = checked(b,p,h); if store < 0 { return -1; }
    let segment = p.stores[store].first_spool;
    return if segment >= 0 && segment == p.stores[store].last_spool && !p.spools[segment].spool.seekable { segment } else { -1 };
}
fn append_run<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, r: gs_temporary::Run&,
    q: gs_temporary::Quota&, p: Pool&, h: Handle, row: const u8[:], meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let segment = run_segment(b,p,h); if segment < 0 { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    return gs_spool::append_owned_row(b,slab,r,q,p.spools[segment].spool,row,meter,context,io,Poll);
}
fn seal_run<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, r: gs_temporary::Run&,
    q: gs_temporary::Quota&, p: Pool&, h: Handle, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let segment = run_segment(b,p,h); if segment < 0 { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    return finish_segment(b,slab,r,q,p,segment,meter,context,io,Poll);
}
fn next_run<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, r: gs_temporary::Run&,
    p: Pool&, h: Handle, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_spool::Row {
    let segment = run_segment(b,p,h); if segment < 0 { return gs_spool::Row { status: gs_temporary::MISUSE }; }
    let ready = load_buffers(b,slab,p,h.index,segment);
    if ready != 0 { return gs_spool::Row { status: ready }; }
    return gs_spool::next(b,slab,r,p.spools[segment].spool,meter,context,io,Poll);
}
fn remove_segment(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                  r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, store: i64, segment: i64) -> gs_temporary::Result {
    let closed = gs_spool::close(b,t,slab,r,q,p.spools[segment].spool);
    if closed.status != 0 { return closed; }
    let status = gs_memory::release_live(b,p.stores[store].owner,gs_memory::METADATA,SEGMENT_CHARGE);
    if status != 0 { return gs_temporary::Result { status: status }; }
    let previous = p.spools[segment].previous; let next = p.spools[segment].next;
    if previous >= 0 { p.spools[previous].next = next; } else { p.stores[store].first_spool = next; }
    if next >= 0 { p.spools[next].previous = previous; } else { p.stores[store].last_spool = previous; }
    if p.stores[store].loaded_spool == segment { p.stores[store].loaded_spool = -1; }
    p.spools[segment].active = false; p.spools[segment].free_next = p.free_spools; p.free_spools = segment;
    return gs_temporary::Result {};
}
fn emit_encoded<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, r: gs_temporary::Run&,
                        q: gs_temporary::Quota&, p: Pool&, store: i64, output: i64, bytes: const u8[:],
                        meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let directory = gs_value::validate_directory_metered(bytes,meter,context,Poll);
    if directory.status != 0 { return gs_temporary::Result { status: directory.status }; }
    if directory.fields != p.stores[store].fields || directory.fields > p.stores[store].workspace.capacity {
        return gs_temporary::Result { status: gs_temporary::CORRUPT };
    }
    let start = p.stores[store].workspace.start; let schema = p.stores[store].schema.start;
    for field in directory.fields {
        let decoded = gs_value::decode_field_metered(bytes,directory,field,p.types[schema + field],meter,context,Poll);
        if decoded.status != 0 { return gs_temporary::Result { status: decoded.status }; }
        p.values[start + field] = decoded.value;
    }
    let appended = gs_spool::append(b,slab,r,q,p.spools[output].spool,p.values[start..start + directory.fields],meter,context,io,Poll);
    if appended.status != 0 { return appended; }
    var cleanup_meter = gs_work::unlimited(); var cleanup_context = gs_work::Pure {};
    return gs_temporary::Result { status: clear_values(p.values[start..start + directory.fields],cleanup_meter,cleanup_context,gs_work::uninterrupted) };
}
fn finish_segment<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, r: gs_temporary::Run&,
                          q: gs_temporary::Quota&, p: Pool&, segment: i64,
                          meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let sealed = gs_spool::seal(b,slab,r,q,p.spools[segment].spool,meter,context,io,Poll);
    if sealed.status != 0 { return sealed; }
    return gs_temporary::Result { status: drop_buffers(b,slab,p,segment) };
}
fn copy_segment<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, r: gs_temporary::Run&,
                        q: gs_temporary::Quota&, p: Pool&, store: i64, input: i64, output: i64,
                        meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let buffered = load_buffers(b,slab,p,store,input);
    if buffered != 0 { return gs_temporary::Result { status: buffered }; }
    let rewound = gs_spool::rewind(p.spools[input].spool);
    if rewound != 0 { return gs_temporary::Result { status: rewound }; }
    for row_number in p.spools[input].spool.rows {
        if !gs_work::spend(meter,context,1,Poll) { return gs_temporary::Result { status: meter.status }; }
        let row = gs_spool::next(b,slab,r,p.spools[input].spool,meter,context,io,Poll);
        if row.status != 0 { return gs_temporary::Result { status: row.status, native_status: row.native_status, error: row.error }; }
        if row.end { return gs_temporary::Result { status: gs_temporary::CORRUPT }; }
        let appended = emit_encoded(b,slab,r,q,p,store,output,row.bytes,meter,context,io,Poll);
        if appended.status != 0 { return appended; }
    }
    let end = gs_spool::next(b,slab,r,p.spools[input].spool,meter,context,io,Poll);
    if end.status != 0 { return gs_temporary::Result { status: end.status, native_status: end.native_status, error: end.error }; }
    if !end.end { return gs_temporary::Result { status: gs_temporary::CORRUPT }; }
    return gs_temporary::Result { status: invalidate(b,slab,p,store) };
}
fn merge_tail<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                      r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, store: i64,
                      meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let workspace = ensure_workspace(b,p,store,meter,context,Poll);
    if workspace != 0 { return gs_temporary::Result { status: workspace }; }
    let right = p.stores[store].last_spool; let left = p.spools[right].previous;
    let created = allocate_segment(b,slab,t,r,q,p,store,meter,context,io,Poll);
    if created.status != 0 { return created; }
    let output = p.stores[store].last_spool;
    let first = copy_segment(b,slab,r,q,p,store,left,output,meter,context,io,Poll);
    if first.status != 0 { return first; }
    let second = copy_segment(b,slab,r,q,p,store,right,output,meter,context,io,Poll);
    if second.status != 0 { return second; }
    let sealed = finish_segment(b,slab,r,q,p,output,meter,context,io,Poll);
    if sealed.status != 0 { return sealed; }
    let removed = remove_segment(b,slab,t,r,q,p,store,left);
    if removed.status != 0 { return removed; }
    return remove_segment(b,slab,t,r,q,p,store,right);
}
fn new_segment<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                       r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, store: i64,
                       meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if !gs_temporary::check(r,q) { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    // Leave two credits for the merge output before admitting two new files.
    // Each successful two-input merge returns a net pair of shared credits.
    while gs_temporary::descriptors_available(q) < 4 {
        if !gs_work::spend(meter,context,1,Poll) { return gs_temporary::Result { status: meter.status }; }
        let tail = p.stores[store].last_spool;
        if gs_temporary::descriptors_available(q) < 2 || tail < 0 || p.spools[tail].previous < 0 {
            return gs_temporary::Result { status: gs_temporary::LIMIT, subcode: gs_error::TEMP_DESCRIPTORS };
        }
        let protected = protect_borrow(b,slab,p,store);
        if protected != 0 { return gs_temporary::Result { status: protected }; }
        let merged = merge_tail(b,slab,t,r,q,p,store,meter,context,io,Poll);
        if merged.status != 0 { return merged; }
    }
    return allocate_segment(b,slab,t,r,q,p,store,meter,context,io,Poll);
}
fn tier(rows: u64) -> u64 {
    var value = rows; var result: u64 = 0;
    while value > 1 { value >>= 1; result += 1; }
    return result;
}
fn balance<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                   r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, store: i64,
                   meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    while p.stores[store].last_spool >= 0 {
        if !gs_work::spend(meter,context,1,Poll) { return gs_temporary::Result { status: meter.status }; }
        let right = p.stores[store].last_spool; let left = p.spools[right].previous;
        if left < 0 || tier(p.spools[left].spool.rows) > tier(p.spools[right].spool.rows) { break; }
        let merged = merge_tail(b,slab,t,r,q,p,store,meter,context,io,Poll);
        if merged.status != 0 { return merged; }
    }
    return gs_temporary::Result {};
}
fn write_memory<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, r: gs_temporary::Run&,
                       q: gs_temporary::Quota&, p: Pool&, store: i64, output: i64,
                       meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    var block_index = p.stores[store].first_block;
    while block_index >= 0 {
        if !gs_work::spend(meter,context,1,Poll) { return gs_temporary::Result { status: meter.status }; }
        // A refused slab admission leaves its metadata block owned for cleanup.
        if p.blocks[block_index].rows == 0 {
            if p.blocks[block_index].used != 0 { return gs_temporary::Result { status: gs_temporary::CORRUPT }; }
            block_index = p.blocks[block_index].next; continue;
        }
        let view = gs_slab::view(slab,b,p.blocks[block_index].data);
        if view.status != 0 { return gs_temporary::Result { status: view.status }; }
        var offset: i64 = 0;
        for number in p.blocks[block_index].rows {
            if !gs_work::spend(meter,context,1,Poll) { return gs_temporary::Result { status: meter.status }; }
            let row = gs_spill_format::row_at(view.bytes[..p.blocks[block_index].used],offset);
            if row.status != 0 { return gs_temporary::Result { status: row.status }; }
            let written = gs_spool::append_owned_row(b,slab,r,q,p.spools[output].spool,
                view.bytes[row.offset..row.offset + row.length],meter,context,io,Poll);
            if written.status != 0 { return written; }
            offset = row.offset + row.length;
        }
        if offset != p.blocks[block_index].used { return gs_temporary::Result { status: gs_temporary::CORRUPT }; }
        block_index = p.blocks[block_index].next;
    }
    return gs_temporary::Result {};
}
fn spill_memory<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                        r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, store: i64,
                        meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if p.stores[store].memory_used == 0 { return gs_temporary::Result {}; }
    let invalidated = invalidate(b,slab,p,store);
    if invalidated != 0 { return gs_temporary::Result { status: invalidated }; }
    let created = new_segment(b,slab,t,r,q,p,store,meter,context,io,Poll);
    if created.status != 0 { return created; }
    let output = p.stores[store].last_spool;
    let written = write_memory(b,slab,r,q,p,store,output,meter,context,io,Poll);
    if written.status != 0 { return written; }
    let sealed = finish_segment(b,slab,r,q,p,output,meter,context,io,Poll);
    if sealed.status != 0 { return sealed; }
    return gs_temporary::Result { status: release_blocks(b,slab,p,store,meter,context,Poll) };
}
// Encode the triggering row while every possible source borrow is still live.
// Admission pressure cannot be handled by flushing/freeing and re-evaluating a
// caller's values: those values may borrow this store's disk or grouped rows.
fn spill_append<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                        r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, store: i64,
                        values: const gs_value::Value[:], bytes: i64, parent: u64,
                        meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let ready = ensure_run(b,t,r,q,p.stores[store].owner,parent,p.stores[store].memory_bytes != 0,meter,context,io,Poll);
    if ready.status != 0 { return ready; }
    let staged = p.stores[store].memory_used != 0 || gs_temporary::descriptors_available(q) < 4;
    if staged {
        // Own the complete row, not just Value headers: compaction can overwrite
        // both decoder cells and the disk/group buffer supplying variable data.
        let allocated = gs_slab::allocate(slab,b,p.stores[store].owner,gs_memory::QUERY,gs_slab::BYTES,bytes);
        if allocated.status != 0 { return gs_temporary::Result { status: allocated.status, subcode: allocated.subcode }; }
        p.stores[store].pending_row = allocated.handle;
        let view = gs_slab::view(slab,b,p.stores[store].pending_row);
        if view.status != 0 { return gs_temporary::Result { status: view.status }; }
        let encoded = gs_value::encode_validated_row_metered(values,view.bytes[..bytes],meter,context,Poll);
        if encoded != 0 { return gs_temporary::Result { status: encoded }; }
    }
    let created = new_segment(b,slab,t,r,q,p,store,meter,context,io,Poll);
    if created.status != 0 { return created; }
    let output = p.stores[store].last_spool;
    if p.stores[store].memory_used != 0 {
        let written = write_memory(b,slab,r,q,p,store,output,meter,context,io,Poll);
        if written.status != 0 { return written; }
    }
    var appended = gs_temporary::Result {};
    if staged {
        let view = gs_slab::view(slab,b,p.stores[store].pending_row);
        if view.status != 0 { return gs_temporary::Result { status: view.status }; }
        appended = gs_spool::append_owned_row(b,slab,r,q,p.spools[output].spool,view.bytes[..bytes],meter,context,io,Poll);
    } else { appended = gs_spool::append(b,slab,r,q,p.spools[output].spool,values,meter,context,io,Poll); }
    if appended.status != 0 { return appended; }
    if staged {
        let released = gs_slab::release(slab,b,p.stores[store].pending_row);
        if released != 0 { return gs_temporary::Result { status: released }; }
    }
    let borrowed = release_borrow(b,slab,p,store);
    if borrowed != 0 { return gs_temporary::Result { status: borrowed }; }
    let sealed = finish_segment(b,slab,r,q,p,output,meter,context,io,Poll);
    if sealed.status != 0 { return sealed; }
    record_row(p.stores[store],bytes);
    let invalidated = invalidate(b,slab,p,store);
    if invalidated != 0 { return gs_temporary::Result { status: invalidated }; }
    let released = release_blocks(b,slab,p,store,meter,context,Poll);
    if released != 0 { return gs_temporary::Result { status: released }; }
    return balance(b,slab,t,r,q,p,store,meter,context,io,Poll);
}
// parent is an already-open host directory, borrowed only if spill is needed.
// A supplied inactive Run is created lazily. The invocation owner cleans Run
// and Quota after closing all stores; closing one store never closes shared Run.
fn append<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                  r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, h: Handle,
                  values: const gs_value::Value[:], parent: u64,
                  meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let store = checked(b,p,h);
    if store < 0 || p.stores[store].failed || p.stores[store].sealed { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    if p.stores[store].rows == MAX_ROWS { return fail(p,store,gs_temporary::Result { status: gs_temporary::LIMIT }); }
    let size = gs_value::row_size_metered(values,meter,context,Poll);
    if size.status != 0 { return fail(p,store,gs_temporary::Result { status: size.status }); }
    if size.bytes > p.stores[store].hard_row_bytes {
        return fail(p,store,gs_temporary::Result { status: gs_temporary::LIMIT, subcode: gs_error::ROW_BYTES,
            required: size.bytes as u64, available: p.stores[store].hard_row_bytes as u64 });
    }
    if p.stores[store].schema_set && values.len != p.stores[store].fields { return fail(p,store,gs_temporary::Result { status: gs_value::TYPE }); }
    if !p.stores[store].schema_set {
        let admitted = ensure_cells(b,p.stores[store].owner,p.stores[store].schema,p.types,values.len,
            gs_memory::METADATA,TYPE_CHARGE,gs_value::Type {},meter,context,Poll);
        if admitted != 0 { return fail(p,store,gs_temporary::Result { status: admitted }); }
    }
    let schema = p.stores[store].schema.start;
    for field in values.len {
        if !gs_work::spend(meter,context,1,Poll) { return fail(p,store,gs_temporary::Result { status: meter.status }); }
        if p.stores[store].schema_set {
            if !gs_cast::identical(p.types[schema + field],values[field].descriptor) {
                return fail(p,store,gs_temporary::Result { status: gs_value::TYPE });
            }
        } else { p.types[schema + field] = values[field].descriptor; }
    }
    p.stores[store].schema_set = true; p.stores[store].fields = values.len;
    if p.stores[store].memory_bytes == 0 {
        let spilled = spill_append(b,slab,t,r,q,p,store,values,size.bytes,parent,meter,context,io,Poll);
        return if spilled.status != 0 { fail(p,store,spilled) } else { spilled };
    }
    let framed = size.bytes + 4;
    var block_index = p.stores[store].last_block;
    if block_index >= 0 {
        let view = gs_slab::view(slab,b,p.blocks[block_index].data);
        if view.status != 0 { return fail(p,store,gs_temporary::Result { status: view.status }); }
        let slot_bytes: i64 = if p.blocks[block_index].indexed { (p.blocks[block_index].rows as i64 + 1) * 4 } else { 0 };
        if !p.blocks[block_index].indexed || p.blocks[block_index].rows == BLOCK_ROWS ||
           framed + slot_bytes > view.bytes.len - p.blocks[block_index].used { block_index = -1; }
    }
    if block_index < 0 {
        let allocated = new_block(b,slab,p,store,framed);
        if allocated.status != 0 {
            if allocated.subcode == gs_error::QUERY_MEMORY && meter.status == 0 {
                // Use minimum-sized grouped spool buffers after broker pressure;
                // retrying the refused 64KiB group would not reclaim retained
                // backing. Actual rows, including this row, are committed once.
                p.stores[store].spill_buffer_bytes = gs_spool::MIN_BUFFER;
                let spilled = spill_append(b,slab,t,r,q,p,store,values,size.bytes,parent,meter,context,io,Poll);
                return if spilled.status != 0 { fail(p,store,spilled) } else { spilled };
            }
            return fail(p,store,gs_temporary::Result { status: allocated.status, subcode: allocated.subcode });
        }
        block_index = allocated.index;
    }
    let view = gs_slab::view(slab,b,p.blocks[block_index].data);
    if view.status != 0 { return fail(p,store,gs_temporary::Result { status: view.status }); }
    let start = p.blocks[block_index].used;
    gs_page::write_u32(view.bytes,start,size.bytes as u32);
    let encoded = gs_value::encode_validated_row_metered(values,view.bytes[start + 4..start + framed],meter,context,Poll);
    if encoded != 0 { return fail(p,store,gs_temporary::Result { status: encoded }); }
    p.blocks[block_index].used += framed; p.blocks[block_index].rows += 1;
    if p.blocks[block_index].indexed {
        gs_page::write_u32(view.bytes,view.bytes.len - p.blocks[block_index].rows as i64 * 4,start as u32);
    }
    p.stores[store].memory_used += framed; record_row(p.stores[store],size.bytes);
    let invalidated = invalidate(b,slab,p,store);
    if invalidated != 0 { return fail(p,store,gs_temporary::Result { status: invalidated }); }
    if p.stores[store].memory_used <= p.stores[store].memory_bytes { return gs_temporary::Result {}; }
    let ready = ensure_run(b,t,r,q,p.stores[store].owner,parent,true,meter,context,io,Poll);
    if ready.status != 0 { return fail(p,store,ready); }
    let spilled = spill_memory(b,slab,t,r,q,p,store,meter,context,io,Poll);
    if spilled.status != 0 { return fail(p,store,spilled); }
    let balanced = balance(b,slab,t,r,q,p,store,meter,context,io,Poll);
    return if balanced.status != 0 { fail(p,store,balanced) } else { balanced };
}
// Fast path for appending an already-validated canonical row without decoding
// and re-encoding every column. Preserves exact framing, schema, memory/spill
// bounds, and metering.
fn spill_append_raw<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                            r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, store: i64,
                            row: const u8[:], parent: u64,
                            meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let ready = ensure_run(b,t,r,q,p.stores[store].owner,parent,p.stores[store].memory_bytes != 0,meter,context,io,Poll);
    if ready.status != 0 { return ready; }
    let staged = p.stores[store].memory_used != 0 || gs_temporary::descriptors_available(q) < 4;
    if staged {
        let allocated = gs_slab::allocate(slab,b,p.stores[store].owner,gs_memory::QUERY,gs_slab::BYTES,row.len);
        if allocated.status != 0 { return gs_temporary::Result { status: allocated.status, subcode: allocated.subcode }; }
        p.stores[store].pending_row = allocated.handle;
        let view = gs_slab::view(slab,b,p.stores[store].pending_row);
        if view.status != 0 { return gs_temporary::Result { status: view.status }; }
        let copied = gs_page::copy_bytes_metered(view.bytes[..row.len],row,meter,context,Poll);
        if copied != 0 { return gs_temporary::Result { status: copied }; }
    }
    let created = new_segment(b,slab,t,r,q,p,store,meter,context,io,Poll);
    if created.status != 0 { return created; }
    let output = p.stores[store].last_spool;
    if p.stores[store].memory_used != 0 {
        let written = write_memory(b,slab,r,q,p,store,output,meter,context,io,Poll);
        if written.status != 0 { return written; }
    }
    var appended = gs_temporary::Result {};
    if staged {
        let view = gs_slab::view(slab,b,p.stores[store].pending_row);
        if view.status != 0 { return gs_temporary::Result { status: view.status }; }
        appended = gs_spool::append_owned_row(b,slab,r,q,p.spools[output].spool,view.bytes[..row.len],meter,context,io,Poll);
    } else {
        appended = gs_spool::append_owned_row(b,slab,r,q,p.spools[output].spool,row,meter,context,io,Poll);
    }
    if appended.status != 0 { return appended; }
    if staged {
        let released = gs_slab::release(slab,b,p.stores[store].pending_row);
        if released != 0 { return gs_temporary::Result { status: released }; }
    }
    let borrowed = release_borrow(b,slab,p,store);
    if borrowed != 0 { return gs_temporary::Result { status: borrowed }; }
    let sealed = finish_segment(b,slab,r,q,p,output,meter,context,io,Poll);
    if sealed.status != 0 { return sealed; }
    record_row(p.stores[store],row.len);
    let invalidated = invalidate(b,slab,p,store);
    if invalidated != 0 { return gs_temporary::Result { status: invalidated }; }
    let released = release_blocks(b,slab,p,store,meter,context,Poll);
    if released != 0 { return gs_temporary::Result { status: released }; }
    return balance(b,slab,t,r,q,p,store,meter,context,io,Poll);
}
fn append_raw<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                      r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, h: Handle,
                      row: const u8[:], types: const gs_value::Type[:], parent: u64,
                      meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let store = checked(b,p,h);
    if store < 0 || p.stores[store].failed || p.stores[store].sealed { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    if p.stores[store].rows == MAX_ROWS { return fail(p,store,gs_temporary::Result { status: gs_temporary::LIMIT }); }
    if row.len > p.stores[store].hard_row_bytes {
        return fail(p,store,gs_temporary::Result { status: gs_temporary::LIMIT, subcode: gs_error::ROW_BYTES,
            required: row.len as u64, available: p.stores[store].hard_row_bytes as u64 });
    }
    if p.stores[store].schema_set && types.len != p.stores[store].fields { return fail(p,store,gs_temporary::Result { status: gs_value::TYPE }); }
    if !p.stores[store].schema_set {
        let admitted = ensure_cells(b,p.stores[store].owner,p.stores[store].schema,p.types,types.len,
            gs_memory::METADATA,TYPE_CHARGE,gs_value::Type {},meter,context,Poll);
        if admitted != 0 { return fail(p,store,gs_temporary::Result { status: admitted }); }
        let schema = p.stores[store].schema.start;
        for field in types.len {
            if !gs_work::spend(meter,context,1,Poll) { return fail(p,store,gs_temporary::Result { status: meter.status }); }
            p.types[schema + field] = types[field];
        }
        p.stores[store].schema_set = true; p.stores[store].fields = types.len;
    } else {
        let schema = p.stores[store].schema.start;
        for field in types.len {
            if !gs_cast::identical(p.types[schema + field],types[field]) {
                return fail(p,store,gs_temporary::Result { status: gs_value::TYPE });
            }
        }
    }
    if p.stores[store].memory_bytes == 0 {
        let spilled = spill_append_raw(b,slab,t,r,q,p,store,row,parent,meter,context,io,Poll);
        return if spilled.status != 0 { fail(p,store,spilled) } else { spilled };
    }
    let framed = row.len + 4;
    var block_index = p.stores[store].last_block;
    if block_index >= 0 {
        let view = gs_slab::view(slab,b,p.blocks[block_index].data);
        if view.status != 0 { return fail(p,store,gs_temporary::Result { status: view.status }); }
        let slot_bytes: i64 = if p.blocks[block_index].indexed { (p.blocks[block_index].rows as i64 + 1) * 4 } else { 0 };
        if !p.blocks[block_index].indexed || p.blocks[block_index].rows == BLOCK_ROWS ||
           framed + slot_bytes > view.bytes.len - p.blocks[block_index].used { block_index = -1; }
    }
    if block_index < 0 {
        let allocated = new_block(b,slab,p,store,framed);
        if allocated.status != 0 {
            if allocated.subcode == gs_error::QUERY_MEMORY && meter.status == 0 {
                p.stores[store].spill_buffer_bytes = gs_spool::MIN_BUFFER;
                let spilled = spill_append_raw(b,slab,t,r,q,p,store,row,parent,meter,context,io,Poll);
                return if spilled.status != 0 { fail(p,store,spilled) } else { spilled };
            }
            return fail(p,store,gs_temporary::Result { status: allocated.status, subcode: allocated.subcode });
        }
        block_index = allocated.index;
    }
    let view = gs_slab::view(slab,b,p.blocks[block_index].data);
    if view.status != 0 { return fail(p,store,gs_temporary::Result { status: view.status }); }
    let start = p.blocks[block_index].used;
    gs_page::write_u32(view.bytes,start,row.len as u32);
    let copied = gs_page::copy_bytes_metered(view.bytes[start + 4..start + framed],row,meter,context,Poll);
    if copied != 0 { return fail(p,store,gs_temporary::Result { status: copied }); }
    p.blocks[block_index].used += framed; p.blocks[block_index].rows += 1;
    if p.blocks[block_index].indexed {
        gs_page::write_u32(view.bytes,view.bytes.len - p.blocks[block_index].rows as i64 * 4,start as u32);
    }
    p.stores[store].memory_used += framed; record_row(p.stores[store],row.len);
    let invalidated = invalidate(b,slab,p,store);
    if invalidated != 0 { return fail(p,store,gs_temporary::Result { status: invalidated }); }
    if p.stores[store].memory_used <= p.stores[store].memory_bytes { return gs_temporary::Result {}; }
    let ready = ensure_run(b,t,r,q,p.stores[store].owner,parent,true,meter,context,io,Poll);
    if ready.status != 0 { return fail(p,store,ready); }
    let spilled = spill_memory(b,slab,t,r,q,p,store,meter,context,io,Poll);
    if spilled.status != 0 { return fail(p,store,spilled); }
    let balanced = balance(b,slab,t,r,q,p,store,meter,context,io,Poll);
    return if balanced.status != 0 { fail(p,store,balanced) } else { balanced };
}
fn read<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, r: gs_temporary::Run&, p: Pool&,
                h: Handle, row_number: u64, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_spool::Row {
    let store = checked(b,p,h);
    if store < 0 || p.stores[store].failed || row_number > p.stores[store].rows { return gs_spool::Row { status: gs_temporary::MISUSE }; }
    if !gs_work::spend(meter,context,1,Poll) { return gs_spool::Row { status: meter.status }; }
    if row_number == p.stores[store].rows {
        let status = invalidate(b,slab,p,store);
        return gs_spool::Row { status: status, end: status == 0 };
    }
    var remaining = row_number; var segment = p.stores[store].first_spool;
    while segment >= 0 {
        if !gs_work::spend(meter,context,1,Poll) { return gs_spool::Row { status: meter.status }; }
        let rows = p.spools[segment].spool.rows;
        if remaining < rows {
            let buffered = load_buffers(b,slab,p,store,segment);
            if buffered != 0 { return gs_spool::Row { status: buffered }; }
            let source .= p.spools[segment].spool;
            if remaining != 0 && source.cursor.returned == remaining && !source.cursor.ended {
                return gs_spool::next(b,slab,r,source,meter,context,io,Poll);
            }
            return gs_spool::seek(b,slab,r,source,remaining,meter,context,io,Poll);
        }
        remaining -= rows; segment = p.spools[segment].next;
    }
    let invalidated = invalidate(b,slab,p,store);
    if invalidated != 0 { return gs_spool::Row { status: invalidated }; }
    let target = remaining;
    var block_index: i64 = -1; var block_first: u64 = 0;
    var start_row: u64 = 0; var offset: i64 = 0; var matched_slot: i64 = -1;
    var best_distance: u64 = MAX_ROWS;
    // Two-slot cursor cache keeps sequential scans and sliding two-pointer
    // window frames O(1) per row without extra heap allocation.
    for slot in 2 {
        let c = p.stores[store].read_cursors[slot];
        if c.block_id < 0 { continue; }
        let block_rows = p.blocks[c.block_id].rows;
        if target >= c.block_first && target < c.block_first + block_rows {
            let local = target - c.block_first;
            if local >= c.row_in_block && local - c.row_in_block < best_distance {
                best_distance = local - c.row_in_block;
                block_index = c.block_id; block_first = c.block_first;
                start_row = c.row_in_block; offset = c.offset; matched_slot = slot;
            } else if block_index < 0 {
                block_index = c.block_id; block_first = c.block_first;
                start_row = 0; offset = 0;
            }
        }
    }
    if block_index < 0 {
        block_index = p.stores[store].first_block; block_first = 0;
        for slot in 2 {
            let c = p.stores[store].read_cursors[slot];
            if c.block_id >= 0 && c.block_first <= target && c.block_first >= block_first {
                block_index = c.block_id; block_first = c.block_first; matched_slot = slot;
            }
        }
        while block_index >= 0 {
            if !gs_work::spend(meter,context,1,Poll) { return gs_spool::Row { status: meter.status }; }
            let blk = p.blocks[block_index];
            if blk.skip_next >= 0 && target >= block_first + blk.skip_rows {
                block_first += blk.skip_rows; block_index = blk.skip_next; continue;
            }
            if target < block_first + blk.rows { break; }
            block_first += blk.rows; block_index = blk.next;
        }
        if block_index < 0 { return gs_spool::Row { status: gs_temporary::CORRUPT }; }
        start_row = 0; offset = 0;
    }
    let view = gs_slab::view(slab,b,p.blocks[block_index].data);
    if view.status != 0 { return gs_spool::Row { status: view.status }; }
    let want_in_block = target - block_first;
    if p.blocks[block_index].indexed {
        offset = gs_page::read_u32(view.bytes,view.bytes.len - (want_in_block as i64 + 1) * 4) as i64;
    } else {
        for step in want_in_block - start_row {
            if !gs_work::spend(meter,context,1,Poll) { return gs_spool::Row { status: meter.status }; }
            let row = gs_spill_format::row_at(view.bytes[..p.blocks[block_index].used],offset);
            if row.status != 0 { return gs_spool::Row { status: row.status }; }
            offset = row.offset + row.length;
        }
    }
    let row = gs_spill_format::row_at(view.bytes[..p.blocks[block_index].used],offset);
    if row.status != 0 { return gs_spool::Row { status: row.status }; }
    var save_slot = matched_slot;
    if save_slot < 0 {
        save_slot = p.stores[store].read_slot;
        p.stores[store].read_slot = 1 - save_slot;
    }
    p.stores[store].read_cursors[save_slot] = BlockCursor {
        block_id: block_index, block_first: block_first, row_in_block: want_in_block, offset: offset };
    return gs_spool::Row { bytes: view.bytes[row.offset..row.offset + row.length] };
}
fn seal<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, h: Handle,
                meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let store = checked(b,p,h);
    if store < 0 || p.stores[store].failed { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    if p.stores[store].sealed { return gs_temporary::Result {}; }
    let invalidated = invalidate(b,slab,p,store);
    if invalidated != 0 { return fail(p,store,gs_temporary::Result { status: invalidated }); }
    // Memory-only stores stay memory-only, including with a zero temp quota.
    if p.stores[store].first_spool >= 0 {
        let spilled = spill_memory(b,slab,t,r,q,p,store,meter,context,io,Poll);
        if spilled.status != 0 { return fail(p,store,spilled); }
        while p.spools[p.stores[store].last_spool].previous >= 0 {
            if !gs_work::spend(meter,context,1,Poll) { return fail(p,store,gs_temporary::Result { status: meter.status }); }
            let merged = merge_tail(b,slab,t,r,q,p,store,meter,context,io,Poll);
            if merged.status != 0 { return fail(p,store,merged); }
        }
    }
    p.stores[store].sealed = true; return gs_temporary::Result {};
}
fn close<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, t: gs_native_budget::Tracker&,
                 r: gs_temporary::Run&, q: gs_temporary::Quota&, p: Pool&, h: Handle&,
                 meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let store = checked(b,p,h);
    if store < 0 { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    p.stores[store].failed = true;
    // Cancellation must not prevent allocation-free reclamation. Like Run's
    // cleanup(), use an independent noncancellable meter for bounded steps.
    var cleanup_meter = gs_work::unlimited(); var cleanup_context = gs_work::Pure {};
    if p.stores[store].workspace.live {
        let cells = p.stores[store].workspace;
        let cleared = clear_values(p.values[cells.start..cells.start + cells.capacity],cleanup_meter,cleanup_context,gs_work::uninterrupted);
        if cleared != 0 { return gs_temporary::Result { status: cleared }; }
    }
    if p.stores[store].pending_row.pool != 0 {
        let released = gs_slab::release(slab,b,p.stores[store].pending_row);
        if released != 0 { return gs_temporary::Result { status: released }; }
    }
    let invalidated = invalidate(b,slab,p,store);
    if invalidated != 0 { return gs_temporary::Result { status: invalidated }; }
    let borrowed = release_borrow(b,slab,p,store);
    if borrowed != 0 { return gs_temporary::Result { status: borrowed }; }
    let released = release_blocks(b,slab,p,store,cleanup_meter,cleanup_context,gs_work::uninterrupted);
    if released != 0 { return gs_temporary::Result { status: released }; }
    while p.stores[store].first_spool >= 0 {
        if !gs_work::spend(cleanup_meter,cleanup_context,1,gs_work::uninterrupted) { return gs_temporary::Result { status: cleanup_meter.status }; }
        let removed = remove_segment(b,slab,t,r,q,p,store,p.stores[store].first_spool);
        if removed.status != 0 { return removed; }
    }
    let workspace = release_cells(b,p.stores[store].owner,p.stores[store].workspace,gs_memory::QUERY,VALUE_CHARGE);
    if workspace != 0 { return gs_temporary::Result { status: workspace }; }
    let schema = release_cells(b,p.stores[store].owner,p.stores[store].schema,gs_memory::METADATA,TYPE_CHARGE);
    if schema != 0 { return gs_temporary::Result { status: schema }; }
    let status = gs_memory::release_live(b,p.stores[store].owner,gs_memory::METADATA,STORE_CHARGE);
    if status != 0 { return gs_temporary::Result { status: status }; }
    p.stores[store].active = false;
    if p.stores[store].generation < gs_memory::MAX_GENERATION {
        p.stores[store].free_next = p.free_stores; p.free_stores = store;
    }
    h = Handle {}; return gs_temporary::Result {};
}
