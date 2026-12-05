import .mutation_apply;
namespace gs_mutation_workspace;

// The nonrecursive driver owns this entire typed storage root (§7.8).
// Segregated power-of-two regions: https://gee.cs.oswego.edu/dl/html/malloc.html
// Fixed-element grow-only arrays retain their addresses across nested growth
// (Goose spec §§3.3,5.1,10.4). Numeric directories select slices of the ACTUAL
// owning component; stored-reference read-back would retain only a lifetime
// bound (§9.5), not that destination identity. No lane ever shrinks.
// Siblings reuse inactive regions. Capacity stays charged until root death.
const FRAME_CHARGE: u64 = 2048;
struct Region { slot: i64 = -1 }
struct Chunk { start: i64 = 0, capacity: i64 = 0, length: i64 = 0, active: bool = false }
struct Storage<T> { values: T[>..] = [] }
struct Index { entries: Chunk[>..] = [] }
struct Frame {
    bytes: Region[10] = [Region {};10], values: Region[10] = [Region {};10],
    defined: Region = Region {}, terms: Region = Region {}
}
root struct Workspace {
    owner: gs_memory::Handle = gs_memory::Handle {}, depth: i64 = 0, retired: bool = false,
    frames: Frame[>..] = [],
    byte_storage: Storage<u8> = Storage<u8> {}, byte_index: Index = Index {},
    value_storage: Storage<gs_value::Value> = Storage<gs_value::Value> {}, value_index: Index = Index {},
    defined_storage: Storage<bool> = Storage<bool> {}, defined_index: Index = Index {},
    term_storage: Storage<gs_key::Term> = Storage<gs_key::Term> {}, term_index: Index = Index {}
}
root struct Accounting {
    frames: gs_host::Lease = gs_host::Lease {}, payload: gs_host::Lease = gs_host::Lease {},
    retired: bool = false
}
fn init(w: Workspace&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> i32 {
    if a.frames.active || a.payload.active || w.frames.len != 0 || w.retired { return gs_memory::MISUSE; }
    let admitted = gs_host::admit(b,owner,gs_memory::METADATA,1024,a.frames);
    if admitted.status != 0 { return admitted.status; }
    w.owner = owner;
    let payload = gs_host::admit(b,owner,gs_memory::QUERY,4096,a.payload).status;
    if payload != 0 { return payload; }
    w.byte_index.entries.push(Chunk {}); w.value_index.entries.push(Chunk {});
    w.defined_index.entries.push(Chunk {}); w.term_index.entries.push(Chunk {});
    return 0;
}
fn charge(b: gs_memory::Broker&, lease: gs_host::Lease&, extra: u64) -> i32 {
    if !lease.active || extra > gs_memory::MAX_LIMIT - lease.capacity { return gs_memory::LIMIT; }
    var admission = gs_memory::reserve(b,lease.owner,lease.category,extra,extra);
    if admission.status != 0 { return admission.status; }
    let status = gs_memory::commit(b,admission.handle);
    if status != 0 {
        let cleaned = gs_memory::release_reservation(b,admission.handle);
        return if cleaned != 0 { cleaned } else { status };
    }
    lease.capacity += extra; return 0;
}
fn fill<T>(storage: Storage<T>&, index: Index&, region: Region&, a: Accounting&, b: gs_memory::Broker&,
    count: i64, width: u64, initial: T, meter: gs_work::Meter&, polling: gs_polling::Native&) -> i32 {
    if count < 0 || a.retired { return gs_memory::MISUSE; }
    if meter.status != 0 { return meter.status; }
    if count == 0 { if region.slot < 0 { region.slot = 0; } return 0; }
    let previous = region.slot;
    var selected = previous;
    if previous < 0 || index.entries[previous].capacity < count {
        var wanted: i64 = 4;
        while wanted < count {
            if wanted as u64 > gs_memory::MAX_LIMIT / width / 2 { return gs_memory::LIMIT; }
            wanted *= 2;
        }
        selected = -1;
        for i in index.entries.len {
            if !gs_work::spend(meter,polling,1,gs_polling::poll) { return meter.status; }
            if !index.entries[i].active && index.entries[i].capacity == wanted { selected = i; break; }
        }
        if selected < 0 {
            let bytes = gs_parser::array_storage_bytes(wanted,width);
            if bytes > gs_memory::MAX_LIMIT - 256 { return gs_memory::LIMIT; }
            // Keep the old region admitted while constructing its replacement.
            let status = charge(b,a.payload,bytes + 256); if status != 0 { return status; }
            let start = storage.values.len; let end = start + wanted;
            while storage.values.len < end {
                let added = min(end - storage.values.len,1024);
                if !gs_work::spend(meter,polling,added as u64,gs_polling::poll) { return meter.status; }
                for i in added { storage.values.push(initial); }
            }
            selected = index.entries.len; index.entries.push(Chunk { start: start, capacity: wanted });
        }
        index.entries[selected].active = true; region.slot = selected;
        if previous >= 0 {
            let old = index.entries[previous]; let start = index.entries[selected].start;
            for i in old.length {
                if !gs_work::spend(meter,polling,1,gs_polling::poll) { return meter.status; }
                storage.values[start + i] = storage.values[old.start + i];
                index.entries[selected].length = i + 1;
            }
            for i in old.length { storage.values[old.start + i] = initial; }
            index.entries[previous].length = 0; index.entries[previous].active = false;
        }
    }
    // New capacity was initialized once; release resets every used element.
    // The unused suffix therefore already contains this lane's initial value.
    index.entries[selected].length = max(count,index.entries[selected].length);
    return 0;
}
fn enter(w: Workspace&, a: Accounting&, b: gs_memory::Broker&, bytes: const i64[:], values: const i64[:], defined: i64,
    meter: gs_work::Meter&, polling: gs_polling::Native&) -> i64, i32 {
    if bytes.len != 10 || values.len != 10 || w.retired || !a.payload.active { return -1,gs_memory::MISUSE; }
    let frame = w.depth;
    if frame == w.frames.len {
        let status = charge(b,a.frames,FRAME_CHARGE); if status != 0 { return -1,status; }
        w.frames.push(Frame {});
    }
    w.depth += 1;
    for i in bytes.len {
        let status = fill(w.byte_storage,w.byte_index,w.frames[frame].bytes[i],a,b,bytes[i],1,0 as u8,meter,polling);
        if status != 0 { return frame,status; }
    }
    for i in values.len {
        let status = fill(w.value_storage,w.value_index,w.frames[frame].values[i],a,b,values[i],128,gs_value::Value {},meter,polling);
        if status != 0 { return frame,status; }
    }
    let status = fill(w.defined_storage,w.defined_index,w.frames[frame].defined,a,b,defined,1,false,meter,polling); if status != 0 { return frame,status; }
    return frame,fill(w.term_storage,w.term_index,w.frames[frame].terms,a,b,32,192,gs_key::Term { value: gs_value::Value {} },meter,polling);
}
fn bytes(w: Workspace&, frame: i64, slot: i64) -> u8[:] {
    let at = w.frames[frame].bytes[slot].slot;
    assert(at >= 0);
    let chunk = w.byte_index.entries[at]; return w.byte_storage.values[chunk.start..chunk.start + chunk.length];
}
// Recursive dispatch threads the owner once and passes only numeric row spans.
// A span remains valid until its frame leaves; nested growth never moves it.
fn value_span(w: Workspace&, frame: i64, slot: i64) -> gs_relational::Span {
    let at = w.frames[frame].values[slot].slot;
    assert(at >= 0);
    let chunk = w.value_index.entries[at]; return gs_relational::Span { start: chunk.start, count: chunk.length };
}
fn row_values(w: Workspace&, span: gs_relational::Span) -> gs_value::Value[:] {
    return w.value_storage.values[span.start..span.start + span.count];
}
fn values(w: Workspace&, frame: i64, slot: i64) -> gs_value::Value[:] {
    return row_values(w,value_span(w,frame,slot));
}
fn defined(w: Workspace&, frame: i64) -> bool[:] {
    let at = w.frames[frame].defined.slot;
    assert(at >= 0);
    let chunk = w.defined_index.entries[at]; return w.defined_storage.values[chunk.start..chunk.start + chunk.length];
}
fn terms(w: Workspace&, frame: i64) -> gs_key::Term[:] {
    let at = w.frames[frame].terms.slot;
    assert(at >= 0);
    let chunk = w.term_index.entries[at]; return w.term_storage.values[chunk.start..chunk.start + chunk.length];
}
fn grow_bytes(w: Workspace&, a: Accounting&, b: gs_memory::Broker&, frame: i64, slot: i64, count: i64,
    meter: gs_work::Meter&, polling: gs_polling::Native&) -> i32 {
    return fill(w.byte_storage,w.byte_index,w.frames[frame].bytes[slot],a,b,count,1,0 as u8,meter,polling);
}
fn release<T>(storage: Storage<T>&, index: Index&, region: Region&, initial: T) {
    if region.slot < 0 { return; }
    let chunk = index.entries[region.slot];
    // Erase retained Value/Term byte borrows before recycling their storage.
    for i in chunk.length { storage.values[chunk.start + i] = initial; }
    index.entries[region.slot].length = 0; index.entries[region.slot].active = false; region.slot = -1;
}
fn leave(w: Workspace&, b: gs_memory::Broker&, frame: i64) -> i32 {
    if frame < 0 || frame != w.depth - 1 || gs_memory::connection_index(b,w.owner) < 0 { return gs_memory::MISUSE; }
    for i in 10 { release(w.value_storage,w.value_index,w.frames[frame].values[i],gs_value::Value {}); }
    release(w.term_storage,w.term_index,w.frames[frame].terms,gs_key::Term { value: gs_value::Value {} });
    release(w.defined_storage,w.defined_index,w.frames[frame].defined,false);
    for i in 10 { release(w.byte_storage,w.byte_index,w.frames[frame].bytes[i],0 as u8); }
    w.depth -= 1; return 0;
}
fn clear<T>(storage: Storage<T>&, index: Index&, initial: T) {
    for i in index.entries.len {
        let chunk = index.entries[i];
        for j in chunk.length { storage.values[chunk.start + j] = initial; }
        index.entries[i].length = 0; index.entries[i].active = false;
    }
}
fn retire(w: Workspace&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    while w.depth != 0 { let status = leave(w,b,w.depth - 1); if status != 0 { return status; } }
    // A cancelled growth can leave an unpublished old chunk. Retire every
    // actual owner, not only regions still named by an activation's frame.
    clear(w.value_storage,w.value_index,gs_value::Value {}); clear(w.term_storage,w.term_index,gs_key::Term { value: gs_value::Value {} });
    clear(w.defined_storage,w.defined_index,false); clear(w.byte_storage,w.byte_index,0 as u8);
    w.retired = true; a.retired = true; return 0;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if !a.retired { return gs_memory::MISUSE; }
    if a.payload.active { let status = gs_host::release(b,a.payload); if status != 0 { return status; } }
    return if a.frames.active { gs_host::release(b,a.frames) } else { 0 };
}
