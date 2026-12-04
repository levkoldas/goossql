import .query_rows;
import .query_order;
namespace gs_query_join;

// Candidate generation only: the executor owns residual predicates, matched
// records and outer/semi/anti emission. Keys are already evaluated physical
// columns of immutable canonical rows. No expressions or source recipes here.
// Duplicate chains follow the hybrid hash-join baseline:
// https://github.com/postgres/postgres/blob/master/src/backend/executor/nodeHashjoin.c
// Expected build O(B), probe O(P + candidates); worst O(B*P), including typed
// collision checks. Directory storage is O(capacity+buckets), admitted BEFORE
// any flat-root growth; no per-row allocation, borrowed view or callback retained.
// Partitioning uses successive HIGH hash bits, at most four binary levels.
// Unlike the reference's over-budget skew batches, nonshrinking batches use
// external merge passes and bounded equal-key Cartesian enumeration below.
const MISUSE: i32 = 1016;
const LIMIT: i32 = 1011;
const HASH: u8 = 0;
const SPLIT: u8 = 1;
const SORT: u8 = 2;
const MAX_DEPTH: i64 = 4;
struct Handle { runtime: u64 = 0, invocation: u64 = 0, index: i64 = -1, generation: u64 = 0 }
struct Result { status: i32 = 0, handle: Handle = Handle {} }
struct Entry { hash: u64 = 0, ordinal: u64 = 0, next: i64 = -1 }
struct Index {
    active: bool = false, generation: u64 = 1, invocation: u64 = 0,
    owner: gs_memory::Handle = gs_memory::Handle {}, retained: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    heads: i64 = 0, entries: i64 = 0, buckets: i64 = 0, capacity: i64 = 0,
    used: i64 = 0, charge: u64 = 0, key0: u64 = 0, key1: u64 = 0, mode: i32 = 0
}
root struct HashIndex {
    runtime: u64 = 0, broker: u64 = 0,
    indexes: Index[>..] = [], heads: i64[>..] = [], entries: Entry[>..] = []
}
struct Cursor { status: i32 = 0, handle: Handle = Handle {}, hash: u64 = 0, next: i64 = -1 }
struct Candidate {
    status: i32 = 0, end: bool = false, ordinal: u64 = 0,
    native_status: i32 = 0, error: gs_native::Error = gs_native::Error {}
}
fn index(p: const HashIndex&, h: Handle) -> i64 {
    if h.runtime == 0 || h.runtime != p.runtime || h.invocation == 0 || h.index < 0 || h.index >= p.indexes.len { return -1; }
    let s = p.indexes[h.index];
    return if s.active && s.generation == h.generation && s.invocation == h.invocation { h.index } else { -1 };
}
// capacity bounds ALL retained duplicates, not distinct keys. buckets is any
// positive power of two; one bucket is legal and useful for collision testing.
// Reopening reuses an inactive equally-shaped slot, including its retained lease.
// The entire directory workspace, including its descriptor, is charged QUERY.
// The caller chooses capacity/buckets within its Options.memory_bytes grant.
fn open(b: gs_memory::Broker&, p: HashIndex&, owner: gs_memory::Handle, runtime: u64, invocation: u64,
        capacity: i64, buckets: i64, key0: u64, key1: u64, mode: i32) -> Result {
    if runtime == 0 || invocation == 0 || gs_memory::connection_index(b,owner) < 0 ||
       (p.runtime != 0 && (p.runtime != runtime || p.broker != b.identity)) || capacity < 0 ||
       buckets < 1 || (buckets & (buckets - 1)) != 0 || mode < gs_equivalence::PREDICATE || mode > gs_equivalence::UNIQUE { return Result { status: MISUSE }; }
    if capacity as u64 > (gs_memory::MAX_LIMIT - 256) / 24 || buckets as u64 > (gs_memory::MAX_LIMIT - 256 - capacity as u64 * 24) / 8 { return Result { status: LIMIT }; }
    let charge = 256 + capacity as u64 * 24 + buckets as u64 * 8;
    var slot: i64 = -1;
    for i in p.indexes.len {
        if !p.indexes[i].active && p.indexes[i].generation < gs_memory::MAX_GENERATION &&
           p.indexes[i].capacity == capacity && p.indexes[i].buckets == buckets { slot = i; break; }
    }
    var first_head = p.heads.len; var first_entry = p.entries.len; var generation: u64 = 1;
    if slot >= 0 {
        let old = p.indexes[slot];
        let status = if gs_memory::same_retained(old.retained,gs_memory::retained_owner(b,owner)) {
            gs_memory::reuse_live(b,owner,gs_memory::QUERY,charge)
        } else { gs_memory::transfer_retained(b,old.retained,gs_memory::QUERY,owner,gs_memory::QUERY,charge,charge) };
        if status != 0 { return Result { status: status }; }
        first_head = old.heads; first_entry = old.entries; generation = old.generation + 1;
    } else {
        let admission = gs_memory::reserve(b,owner,gs_memory::QUERY,charge,charge);
        if admission.status != 0 { return Result { status: admission.status }; }
        var reservation = admission.handle;
        let status = gs_memory::commit(b,reservation);
        if status != 0 { return Result { status: status }; }
        slot = p.indexes.len; p.indexes.push(Index {});
        for i in buckets { p.heads.push(-1); }
        for i in capacity { p.entries.push(Entry {}); }
    }
    for i in buckets { p.heads[first_head + i] = -1; }
    p.runtime = runtime; p.broker = b.identity;
    p.indexes[slot] = Index { active: true, generation: generation, invocation: invocation,
        owner: owner, retained: gs_memory::retained_owner(b,owner), heads: first_head, entries: first_entry,
        buckets: buckets, capacity: capacity, charge: charge, key0: key0, key1: key1, mode: mode };
    return Result { handle: Handle { runtime,invocation,slot,generation } };
}
fn close(b: gs_memory::Broker&, p: HashIndex&, h: Handle&) -> i32 {
    let i = index(p,h);
    if i < 0 || p.broker != b.identity { return MISUSE; }
    let status = gs_memory::release_live(b,p.indexes[i].owner,gs_memory::QUERY,p.indexes[i].charge);
    if status != 0 { return status; }
    p.indexes[i].active = false; h = Handle {}; return 0;
}
fn insert<C,Poll>(p: HashIndex&, h: Handle, row: const u8[:], ordinal: u64,
                  types: const gs_value::Type[:], columns: const i64[:], scratch: gs_value::Value[:],
                  meter: gs_work::Meter&, context: C&) -> i32 {
    let i = index(p,h); if i < 0 { return MISUSE; }
    let s = p.indexes[i];
    let hash = gs_query_order::hash(row,types,columns,scratch,s.key0,s.key1,meter,context,Poll);
    if hash.status != 0 { return hash.status; }
    if hash.has_null && s.mode != gs_equivalence::GROUPING { return 0; }
    if s.used == s.capacity { return LIMIT; }
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let bucket = s.heads + (hash.value & (s.buckets - 1) as u64) as i64;
    p.entries[s.entries + s.used] = Entry { hash: hash.value, ordinal: ordinal, next: p.heads[bucket] };
    p.heads[bucket] = s.used; p.indexes[i].used += 1; return 0;
}
fn begin<C,Poll>(p: const HashIndex&, h: Handle, row: const u8[:], types: const gs_value::Type[:],
                 columns: const i64[:], scratch: gs_value::Value[:], meter: gs_work::Meter&, context: C&) -> Cursor {
    let i = index(p,h); if i < 0 { return Cursor { status: MISUSE }; }
    let s = p.indexes[i];
    let hash = gs_query_order::hash(row,types,columns,scratch,s.key0,s.key1,meter,context,Poll);
    if hash.status != 0 { return Cursor { status: hash.status }; }
    return Cursor { handle: h, hash: hash.value, next: if hash.has_null && s.mode != gs_equivalence::GROUPING { -1 }
        else { p.heads[s.heads + (hash.value & (s.buckets - 1) as u64) as i64] } };
}
// probe's storage MUST differ from build_store: reading that store invalidates
// its previous borrow. Each successful call returns one actual build ordinal;
// every duplicate survives, and every full-hash hit passes typed equality.
fn next<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, run: gs_temporary::Run&, rows: gs_query_rows::Pool&,
                p: const HashIndex&, h: Handle, build_store: gs_query_rows::Handle, cursor: Cursor&,
                probe: const u8[:], probe_types: const gs_value::Type[:], build_types: const gs_value::Type[:],
                probe_columns: const i64[:], build_columns: const i64[:], meter: gs_work::Meter&, context: C&,
                io: gs_native::IOBudget&) -> Candidate {
    let i = index(p,h);
    if i < 0 || p.broker != b.identity || cursor.handle.runtime != h.runtime || cursor.handle.invocation != h.invocation ||
       cursor.handle.index != h.index || cursor.handle.generation != h.generation { return Candidate { status: MISUSE }; }
    if cursor.status != 0 { return Candidate { status: cursor.status }; }
    let s = p.indexes[i];
    while cursor.next >= 0 {
        if cursor.next >= s.used { return Candidate { status: MISUSE }; }
        if !gs_work::spend(meter,context,1,Poll) { return Candidate { status: meter.status }; }
        let entry = p.entries[s.entries + cursor.next]; cursor.next = entry.next;
        if entry.hash != cursor.hash { continue; }
        let row = gs_query_rows::read(b,slab,run,rows,build_store,entry.ordinal,meter,context,io,Poll);
        if row.status != 0 { return Candidate { status: row.status, native_status: row.native_status, error: row.error }; }
        if row.end { return Candidate { status: gs_temporary::CORRUPT }; }
        let equal = gs_query_order::match_keys(probe,row.bytes,probe_types,build_types,probe_columns,build_columns,s.mode,meter,context,Poll);
        if equal.status != 0 { return Candidate { status: equal.status }; }
        if equal.truth == gs_equivalence::TRUE { return Candidate { ordinal: entry.ordinal }; }
    }
    return Candidate { end: true };
}

struct Options {
    owner: gs_memory::Handle = gs_memory::Handle {}, runtime: u64 = 0, invocation: u64 = 0,
    memory_bytes: i64 = 65536, hard_row_bytes: i64 = gs_value::MAX_ROW_BYTES,
    parent: u64 = 0, key0: u64 = 0, key1: u64 = 0
}
struct Partition {
    diagnostic: gs_temporary::Result = gs_temporary::Result {},
    children: gs_query_rows::Handle[2] = [gs_query_rows::Handle {};2],
    counts: u64[2] = [0;2], depth: i64 = 0, nonshrinking: bool = false
}
// Call for each side using identical secret keys and depth. Returned children
// contain RAW actual rows, with no recipes or deduplication (including NULLs).
// Caller closes both handles even on failure. depth is one-based; applying
// depth d to a child of d-1 tests bit 64-d, never a low directory bit.
fn partition<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
                     run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&,
                     source: gs_query_rows::Handle, options: Options, depth: i64,
                     types: const gs_value::Type[:], columns: const i64[:], values: gs_value::Value[:],
                     scratch: gs_value::Value[:], meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Partition {
    var result = Partition { depth: depth };
    if depth < 1 || depth > MAX_DEPTH || values.len < types.len || gs_query_rows::checked(b,rows,source) < 0 {
        result.diagnostic.status = MISUSE; return result;
    }
    for side in 2 {
        let opened = gs_query_rows::open(b,rows,options.owner,options.runtime,options.invocation,options.memory_bytes,options.hard_row_bytes);
        if opened.status != 0 { result.diagnostic.status = opened.status; return result; }
        result.children[side] = opened.handle;
        gs_work::count(meter.physical.hash_partitions);
    }
    let count = gs_query_rows::count(rows,source);
    for ordinal in count {
        let row = gs_query_rows::read(b,slab,run,rows,source,ordinal,meter,context,io,Poll);
        if row.status != 0 { result.diagnostic = gs_temporary::Result { status: row.status, native_status: row.native_status, error: row.error }; return result; }
        if row.end { result.diagnostic.status = gs_temporary::CORRUPT; return result; }
        let hash = gs_query_order::hash(row.bytes,types,columns,scratch,options.key0,options.key1,meter,context,Poll);
        if hash.status != 0 { result.diagnostic.status = hash.status; return result; }
        let side = ((hash.value >> (64 - depth)) & 1) as i64;
        result.diagnostic = append_encoded(b,slab,tracker,run,quota,rows,result.children[side],row.bytes,types,values,options.parent,meter,context,io,Poll);
        if result.diagnostic.status != 0 { return result; }
        result.counts[side] += 1;
    }
    for side in 2 {
        result.diagnostic = gs_query_rows::seal(b,slab,tracker,run,quota,rows,result.children[side],meter,context,io,Poll);
        if result.diagnostic.status != 0 { return result; }
    }
    result.nonshrinking = count > 0 && (result.counts[0] == count || result.counts[1] == count);
    return result;
}
// parent_rows is the previous BUILD bucket size. Empty input always fits.
fn plan(rows: u64, parent_rows: u64, capacity: u64, depth: i64) -> u8 {
    if rows <= capacity { return HASH; }
    return if depth >= MAX_DEPTH || (depth > 0 && rows >= parent_rows) { SORT } else { SPLIT };
}
fn append_encoded<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
                          run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&,
                          output: gs_query_rows::Handle, row: const u8[:], types: const gs_value::Type[:],
                          values: gs_value::Value[:], parent: u64, meter: gs_work::Meter&, context: C&,
                          io: gs_native::IOBudget&) -> gs_temporary::Result {
    if values.len < types.len { return gs_temporary::Result { status: MISUSE }; }
    let directory = gs_query_order::directory(row,types,meter,context,Poll);
    if directory.status != 0 { return gs_temporary::Result { status: directory.status }; }
    for column in types.len {
        let decoded = gs_value::decode_field_metered(row,directory,column,types[column],meter,context,Poll);
        if decoded.status != 0 { return gs_temporary::Result { status: decoded.status }; }
        values[column] = decoded.value;
    }
    return gs_query_rows::append(b,slab,tracker,run,quota,rows,output,values[..types.len],parent,meter,context,io,Poll);
}
// Null-first ascending key comparison across different physical schemas. Shared
// equivalence also normalizes decimal scale, finite double zeros and text bytes.
fn compare<C,Poll>(left: const u8[:], right: const u8[:], left_types: const gs_value::Type[:], right_types: const gs_value::Type[:],
                   left_columns: const i64[:], right_columns: const i64[:], meter: gs_work::Meter&, context: C&) -> gs_query_order::Compared {
    if left_columns.len != right_columns.len || left_columns.len > gs_value::MAX_ROW_FIELDS { return gs_query_order::Compared { status: MISUSE }; }
    let ld = gs_query_order::directory(left,left_types,meter,context,Poll);
    if ld.status != 0 { return gs_query_order::Compared { status: ld.status }; }
    let rd = gs_query_order::directory(right,right_types,meter,context,Poll);
    if rd.status != 0 { return gs_query_order::Compared { status: rd.status }; }
    gs_work::count(meter.physical.key_comparisons);
    for i in left_columns.len {
        let lc = left_columns[i]; let rc = right_columns[i];
        if lc < 0 || lc >= left_types.len || rc < 0 || rc >= right_types.len { return gs_query_order::Compared { status: MISUSE }; }
        let a = gs_value::decode_field_metered(left,ld,lc,left_types[lc],meter,context,Poll);
        if a.status != 0 { return gs_query_order::Compared { status: a.status }; }
        let z = gs_value::decode_field_metered(right,rd,rc,right_types[rc],meter,context,Poll);
        if z.status != 0 { return gs_query_order::Compared { status: z.status }; }
        let ordered = gs_equivalence::order_metered(a.value,z.value,gs_equivalence::SortOrder { nulls_first: true },meter,context,Poll);
        if ordered.status != 0 || ordered.order != 0 { return gs_query_order::Compared { ordered.status,ordered.order }; }
    }
    return gs_query_order::Compared {};
}
// One reusable row buffer per operation, never per source row. Its caller owns
// release, including every error path. hard_row_bytes is an explicit bound.
fn save<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, owner: gs_memory::Handle, buffer: gs_slab::Handle&,
                row: const u8[:], hard_row_bytes: i64, meter: gs_work::Meter&, context: C&) -> i32 {
    if row.len > hard_row_bytes { return LIMIT; }
    if buffer.pool == 0 {
        let allocation = gs_slab::allocate(slab,b,owner,gs_memory::QUERY,gs_slab::BYTES,row.len);
        if allocation.status != 0 { return allocation.status; }
        buffer = allocation.handle;
    } else {
        let view = gs_slab::view(slab,b,buffer); if view.status != 0 { return view.status; }
        if view.bytes.len < row.len { let status = gs_slab::resize(slab,b,buffer,row.len); if status != 0 { return status; } }
    }
    let view = gs_slab::view(slab,b,buffer); if view.status != 0 { return view.status; }
    for i in row.len { if !gs_work::spend(meter,context,1,Poll) { return meter.status; } view.bytes[i] = row[i]; }
    return 0;
}
struct Sorted {
    diagnostic: gs_temporary::Result = gs_temporary::Result {}, store: gs_query_rows::Handle = gs_query_rows::Handle {},
    owned: bool = false, pending: gs_query_rows::Handle = gs_query_rows::Handle {}
}
// Bottom-up external mergesort: O(log N) passes, O(N log N) comparisons plus
// query_rows seek cost; O(1) stores and one bounded saved row, not O(N) runs.
// https://github.com/postgres/postgres/blob/master/src/backend/utils/sort/tuplesort.c
// The input is borrowed, never closed. On every return caller closes store iff
// owned and closes pending if nonzero. buffer is caller-owned reusable scratch.
// A pass streams actual rows through query_rows; only that module touches disk.
fn external_sort<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
                         run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&,
                         input: gs_query_rows::Handle, options: Options, types: const gs_value::Type[:],
                         columns: const i64[:], values: gs_value::Value[:], buffer: gs_slab::Handle&,
                         meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Sorted {
    var result = Sorted { store: input };
    if gs_query_rows::checked(b,rows,input) < 0 || values.len < types.len { result.diagnostic.status = MISUSE; return result; }
    let count = gs_query_rows::count(rows,input); var width: u64 = 1;
    while width < count {
        let opened = gs_query_rows::open(b,rows,options.owner,options.runtime,options.invocation,options.memory_bytes,options.hard_row_bytes);
        if opened.status != 0 { result.diagnostic.status = opened.status; return result; }
        result.pending = opened.handle; var start: u64 = 0;
        while start < count {
            let middle = start + (if width < count - start { width } else { count - start });
            let end = middle + (if width < count - middle { width } else { count - middle });
            var left = start; var right = middle;
            var saved_bytes: i64 = 0; var saved_ordinal = count;
            while left < middle || right < end {
                if !gs_work::spend(meter,context,1,Poll) { result.diagnostic.status = meter.status; return result; }
                var take_left = right == end;
                if left < middle && left != saved_ordinal {
                    let row = gs_query_rows::read(b,slab,run,rows,result.store,left,meter,context,io,Poll);
                    if row.status != 0 { result.diagnostic = gs_temporary::Result { status: row.status, native_status: row.native_status, error: row.error }; return result; }
                    if row.end { result.diagnostic.status = gs_temporary::CORRUPT; return result; }
                    result.diagnostic.status = save(b,slab,options.owner,buffer,row.bytes,options.hard_row_bytes,meter,context,Poll);
                    if result.diagnostic.status != 0 { return result; }
                    saved_bytes = row.bytes.len;
                    saved_ordinal = left;
                }
                if right < end {
                    let row = gs_query_rows::read(b,slab,run,rows,result.store,right,meter,context,io,Poll);
                    if row.status != 0 { result.diagnostic = gs_temporary::Result { status: row.status, native_status: row.native_status, error: row.error }; return result; }
                    if row.end { result.diagnostic.status = gs_temporary::CORRUPT; return result; }
                    if left < middle {
                        let view = gs_slab::view(slab,b,buffer);
                        if view.status != 0 { result.diagnostic.status = view.status; return result; }
                        let ordered = compare(view.bytes[..saved_bytes],row.bytes,types,types,columns,columns,meter,context,Poll);
                        if ordered.status != 0 { result.diagnostic.status = ordered.status; return result; }
                        take_left = ordered.order <= 0;
                    }
                    if !take_left {
                        result.diagnostic = append_encoded(b,slab,tracker,run,quota,rows,result.pending,row.bytes,types,values,options.parent,meter,context,io,Poll);
                        if result.diagnostic.status != 0 { return result; }
                        right += 1;
                    }
                }
                if take_left {
                    let view = gs_slab::view(slab,b,buffer);
                    if view.status != 0 { result.diagnostic.status = view.status; return result; }
                    result.diagnostic = append_encoded(b,slab,tracker,run,quota,rows,result.pending,view.bytes[..saved_bytes],types,values,options.parent,meter,context,io,Poll);
                    if result.diagnostic.status != 0 { return result; }
                    left += 1;
                }
            }
            gs_work::count(meter.physical.sort_runs);
            start = end;
        }
        result.diagnostic = gs_query_rows::seal(b,slab,tracker,run,quota,rows,result.pending,meter,context,io,Poll);
        if result.diagnostic.status != 0 { return result; }
        if result.owned {
            result.diagnostic = gs_query_rows::close(b,slab,tracker,run,quota,rows,result.store,meter,context,io,Poll);
            if result.diagnostic.status != 0 { return result; }
        }
        result.store = result.pending; result.pending = gs_query_rows::Handle {}; result.owned = true;
        width = if width > count / 2 { count } else { width * 2 };
    }
    return result;
}

// Sorted stores MUST be different. For each equal-key group, enumerate its
// entire Cartesian product using random-access query_rows reads; a group can
// exceed memory arbitrarily. No group array and no unbounded duplicate buffer.
// O(L+R+candidate pairs) typed comparisons, plus query_rows seek cost; O(1)
// metadata and one hard-row-bounded saved left row. NULLs match only GROUPING.
// Match(context,left,right,meter,Poll)->gs_equivalence::Equality is the residual
// port. Emit(context,left,right,meter,Poll)->i32 consumes actual rows immediately.
// Views expire on the next call/read. Ordinals here are sorted positions, NOT
// original source identities; outer tracking must carry a private identity in
// materialized rows if required. This primitive emits candidates, not outer rows.
fn merge_candidates<C,Match,Emit,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, run: gs_temporary::Run&,
                                     rows: gs_query_rows::Pool&, left_store: gs_query_rows::Handle, right_store: gs_query_rows::Handle,
                                     options: Options, left_types: const gs_value::Type[:], right_types: const gs_value::Type[:],
                                     left_columns: const i64[:], right_columns: const i64[:], mode: i32,
                                     buffer: gs_slab::Handle&, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> i32 {
    let li = gs_query_rows::checked(b,rows,left_store); let ri = gs_query_rows::checked(b,rows,right_store);
    if li < 0 || ri < 0 || li == ri || mode < gs_equivalence::PREDICATE || mode > gs_equivalence::UNIQUE { return MISUSE; }
    let lc = gs_query_rows::count(rows,left_store); let rc = gs_query_rows::count(rows,right_store);
    var l: u64 = 0; var r: u64 = 0;
    while l < lc && r < rc {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let a = gs_query_rows::read(b,slab,run,rows,left_store,l,meter,context,io,Poll);
        if a.status != 0 { return a.status; } if a.end { return gs_temporary::CORRUPT; }
        let z = gs_query_rows::read(b,slab,run,rows,right_store,r,meter,context,io,Poll);
        if z.status != 0 { return z.status; } if z.end { return gs_temporary::CORRUPT; }
        let order = compare(a.bytes,z.bytes,left_types,right_types,left_columns,right_columns,meter,context,Poll);
        if order.status != 0 { return order.status; }
        if order.order < 0 { l += 1; continue; }
        if order.order > 0 { r += 1; continue; }
        var status = save(b,slab,options.owner,buffer,a.bytes,options.hard_row_bytes,meter,context,Poll);
        if status != 0 { return status; }
        let length = a.bytes.len; var right_end = r;
        while right_end < rc {
            let row = gs_query_rows::read(b,slab,run,rows,right_store,right_end,meter,context,io,Poll);
            if row.status != 0 { return row.status; } if row.end { return gs_temporary::CORRUPT; }
            let saved = gs_slab::view(slab,b,buffer); if saved.status != 0 { return saved.status; }
            let checked = compare(saved.bytes[..length],row.bytes,left_types,right_types,left_columns,right_columns,meter,context,Poll);
            if checked.status != 0 { return checked.status; } if checked.order != 0 { break; }
            right_end += 1;
        }
        // The first right key remains the group anchor while left advances.
        while l < lc {
            let left = gs_query_rows::read(b,slab,run,rows,left_store,l,meter,context,io,Poll);
            if left.status != 0 { return left.status; } if left.end { return gs_temporary::CORRUPT; }
            let anchor = gs_query_rows::read(b,slab,run,rows,right_store,r,meter,context,io,Poll);
            if anchor.status != 0 { return anchor.status; } if anchor.end { return gs_temporary::CORRUPT; }
            let checked = compare(left.bytes,anchor.bytes,left_types,right_types,left_columns,right_columns,meter,context,Poll);
            if checked.status != 0 { return checked.status; } if checked.order != 0 { break; }
            for offset in right_end - r {
                let right = gs_query_rows::read(b,slab,run,rows,right_store,r + offset,meter,context,io,Poll);
                if right.status != 0 { return right.status; } if right.end { return gs_temporary::CORRUPT; }
                let equal = gs_query_order::match_keys(left.bytes,right.bytes,left_types,right_types,left_columns,right_columns,mode,meter,context,Poll);
                if equal.status != 0 { return equal.status; }
                if equal.truth != gs_equivalence::TRUE { continue; }
                let matched = Match(context,left.bytes,right.bytes,meter,Poll);
                if matched.status != 0 { return matched.status; }
                if matched.truth == gs_equivalence::TRUE {
                    status = Emit(context,left.bytes,right.bytes,meter,Poll); if status != 0 { return status; }
                }
            }
            l += 1;
        }
        r = right_end;
    }
    return 0;
}
