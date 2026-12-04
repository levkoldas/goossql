import .page;
import .tree_page;
import .host;
import .siphash;
import .work;
namespace gs_page_cache;

// PDF §16. CLOCK/pins and scan isolation: PostgreSQL buffer manager design,
// https://github.com/postgres/postgres/blob/master/src/backend/storage/buffer/README
// Linear probing with backward-shift deletion (no accumulating tombstones):
// https://github.com/vigna/fastutil/blob/master/drv/OpenHashMap.drv (shiftKeys).
// Directory load <= 1/2: expected O(1) lookup/insertion/deletion with keyed
// hashes, worst O(frames). Victim selection visits at most 3*frames; storage O(frames+pins),
// independent of PageId/file size. CRC validation is O(4096). No miss allocates.
// Scan admissions have no reference credit and preferentially recycle an
// existing scan frame. Ordinary hits promote scan pages into the hot set.
// Algorithms borrow View by value, never the wrapper or an owning root.
// Identity must be unique among instances whose handles can coexist. Closed
// caches cannot be initialized again. Dirty/undo bytes remain pager-owned.
const OK: i32 = 0;
const BUSY: i32 = 1007;
const LIMIT: i32 = 1011;
const CORRUPT: i32 = 1013;
const MISUSE: i32 = 1016;
const MAX: u64 = 18446744073709551615;
const ROOT_CHARGE: u64 = 512;
const FRAME_CHARGE: u64 = 160;
const PIN_CHARGE: u64 = 64;
const SLOT_CHARGE: u64 = 32;
struct Frame {
    page_id: u64 = gs_page::NULL_PAGE, generation: u64 = 0, pins: u64 = 0,
    valid: bool = false, referenced: bool = false, scan: bool = false, tree_validated: bool = false,
    directory: i64 = -1, header: gs_page::Header = gs_page::Header {},
    free_next: i64 = -1
}
struct Slot { page_id: u64 = gs_page::NULL_PAGE, frame: i64 = -1, home: i64 = 0 }
struct Pin { generation: u64 = 1, frame: i64 = -1, frame_generation: u64 = 0, next: i64 = -1, active: bool = false }
struct Handle { cache: u64 = 0, index: i64 = -1, generation: u64 = 0 }
// Fixed controls may be copied out as a teardown receipt; release their lease
// only after the corresponding owning arrays have actually been destroyed.
struct Control {
    identity: u64 = 0, ready: bool = false, closed: bool = false,
    lease: gs_host::Lease = gs_host::Lease {}, key0: u64 = 0, key1: u64 = 0,
    hand: i64 = 0, free_pin: i64 = -1, pin_count: u64 = 0, count: i64 = 0,
    free_frame: i64 = -1, scan_frame: i64 = -1,
    frame_count: i64 = 0, pin_capacity: i64 = 0, slot_count: i64 = 0
}
// Multiple resizable fields require an owning root (Goose spec §3.4).
root struct Cache {
    control: Control = Control {},
    bytes: u8[>..] = [], frames: Frame[>..] = [], slots: Slot[>..] = [], pins: Pin[>..] = []
}
// Limited arrays make Storage variable, not resizable: a pager can own a
// sequential Storage[>..] and a separate Storage&[>..] random-access index.
struct Storage { control: Control, bytes: u8[..], frames: Frame[..], slots: Slot[..], pins: Pin[..] }
struct View { control: Control&, bytes: u8[:], frames: Frame[:], slots: Slot[:], pins: Pin[:] }
fn view(storage: Storage&) -> View {
    return View { control: storage.control, bytes: storage.bytes[..], frames: storage.frames[..],
        slots: storage.slots[..], pins: storage.pins[..] };
}
fn cache_view(cache: Cache&) -> View {
    return View { control: cache.control, bytes: cache.bytes[..], frames: cache.frames[..],
        slots: cache.slots[..], pins: cache.pins[..] };
}
struct Capacity { status: i32 = 0, bytes: u64 = 0, slots: i64 = 0 }
struct Result {
    status: i32 = 0, handle: Handle = Handle {}, hit: bool = false,
    required: u64 = 0, available: u64 = 0, cleanup_status: i32 = 0
}
// Load(context, page_id, exact writable frame, meter, Poll) -> LoadResult.
// Return the actual byte count even on short reads. Status is the portable SQL
// status supplied by the caller's IO adapter. Load must not retain the output.
struct LoadResult { status: i32 = 0, bytes: u64 = 0 }
struct Probe { status: i32 = 0, slot: i64 = -1, found: bool = false }
fn capacity(frame_count: i64, pin_capacity: i64) -> Capacity {
    if frame_count < 1 || pin_capacity < 1 { return Capacity { status: MISUSE }; }
    if frame_count as u64 > gs_memory::MAX_LIMIT / (4096 + FRAME_CHARGE) ||
        pin_capacity as u64 > gs_memory::MAX_LIMIT / PIN_CHARGE { return Capacity { status: LIMIT }; }
    var slots: i64 = 2;
    while slots < frame_count * 2 { slots *= 2; }
    let bytes = ROOT_CHARGE + frame_count as u64 * (4096 + FRAME_CHARGE) +
        pin_capacity as u64 * PIN_CHARGE + slots as u64 * SLOT_CHARGE;
    return Capacity { status: if bytes > gs_memory::MAX_LIMIT { LIMIT } else { 0 }, bytes: bytes, slots: slots };
}
fn valid(c: View, b: const gs_memory::Broker&) -> bool {
    return c.control.ready && !c.control.closed && gs_host::lease_valid(b,c.control.lease,0) && c.control.lease.category == gs_memory::CLEAN;
}
// Logical close is allocation-free and unmetered, even after cancellation.
// Limited Storage retains capacity: after close, release its live CLEAN charge
// before closing the connection. Keep retained charged until reuse or owner
// destruction, then finish a copied fixed Control receipt. BUSY changes nothing.
fn close(c: View, b: const gs_memory::Broker&) -> i32 {
    if c.control.closed { return OK; }
    if c.control.identity == 0 || c.control.pin_count != 0 { return if c.control.pin_count != 0 { BUSY } else { MISUSE }; }
    if !gs_host::lease_valid(b,c.control.lease,0) { return MISUSE; }
    c.control.ready = false; c.control.closed = true;
    c.control.count = 0; c.control.free_pin = -1; c.control.free_frame = -1; c.control.scan_frame = -1;
    return OK;
}
fn finish(control: Control&, b: gs_memory::Broker&) -> i32 {
    if !control.closed || control.ready || control.pin_count != 0 { return MISUSE; }
    if !control.lease.active { return OK; }
    let owner = gs_memory::RetainedOwner { control.lease.owner.broker,control.lease.owner.index };
    let status = gs_memory::discard_retained_owner(b,owner,gs_memory::CLEAN,control.lease.capacity);
    if status == 0 { control.lease = gs_host::Lease {}; }
    return status;
}
// Standalone roots physically discard arrays and both live/retained charges.
fn close_cache(c: Cache&, b: gs_memory::Broker&) -> i32 {
    let status = close(cache_view(c),b); if status != 0 { return status; }
    c.bytes.clear(); c.frames.clear(); c.slots.clear(); c.pins.clear();
    if !c.control.lease.active { return OK; }
    return gs_host::release(b,c.control.lease);
}
fn admit_metered<C,Poll>(control: Control&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    identity: u64, frame_count: i64, pin_capacity: i64, key0: u64, key1: u64,
    meter: gs_work::Meter&, context: C&) -> Result {
    if control.identity != 0 || identity == 0 { return Result { status: MISUSE }; }
    let shape = capacity(frame_count,pin_capacity);
    if shape.status != 0 { return Result { status: shape.status, required: shape.bytes }; }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    let admitted = gs_host::admit(b,owner,gs_memory::CLEAN,shape.bytes,control.lease);
    if admitted.status != 0 {
        return Result { status: admitted.status, required: admitted.required_bytes, available: admitted.available,
            cleanup_status: admitted.accounting_status };
    }
    control.identity = identity; control.key0 = key0; control.key1 = key1;
    control.frame_count = frame_count; control.pin_capacity = pin_capacity; control.slot_count = shape.slots;
    return Result { required: shape.bytes };
}
fn admit(control: Control&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64,
    frame_count: i64, pin_capacity: i64, key0: u64, key1: u64) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return admit_metered(control,b,owner,identity,frame_count,pin_capacity,key0,key1,meter,context,gs_work::uninterrupted);
}
// Reset only metadata already present. A partial slab can have shorter lengths
// than its admitted shape; links name the final shape and are not usable until
// ready is published. One bounded metered step per fixed-size metadata record.
fn reset_metadata_metered<C,Poll>(c: View, meter: gs_work::Meter&, context: C&) -> i32 {
    for i in c.frames.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        c.frames[i] = Frame { free_next: if i + 1 == c.control.frame_count { -1 } else { i + 1 } };
    }
    for i in c.slots.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        c.slots[i] = Slot {};
    }
    for i in c.pins.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        c.pins[i] = Pin { next: if i + 1 == c.control.pin_capacity { -1 } else { i + 1 } };
    }
    return OK;
}
// Cache's root arrays and Storage's limited arrays share one construction
// kernel. Initial fill costs O(bytes + frames + slots + pins); resume charges
// only missing payload bytes plus metadata. Existing payload is never touched.
// Capacity has already been admitted. Pushes into Storage allocate nothing.
fn populate_metered<T,C,Poll>(storage: T&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::poll(meter,context,Poll) { return meter.status; }
    let current = View { control: storage.control, bytes: storage.bytes[..], frames: storage.frames[..],
        slots: storage.slots[..], pins: storage.pins[..] };
    let reset = reset_metadata_metered(current,meter,context,Poll);
    if reset != 0 { return reset; }
    let target_bytes = storage.control.frame_count * 4096;
    while storage.bytes.len < target_bytes {
        let remaining = target_bytes - storage.bytes.len;
        let count = if remaining < 512 { remaining } else { 512 };
        if !gs_work::spend(meter,context,count as u64,Poll) { return meter.status; }
        for i in count { storage.bytes.push(0); }
    }
    while storage.frames.len < storage.control.frame_count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let next = storage.frames.len + 1;
        storage.frames.push(Frame { free_next: if next == storage.control.frame_count { -1 } else { next } });
    }
    while storage.slots.len < storage.control.slot_count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        storage.slots.push(Slot {});
    }
    while storage.pins.len < storage.control.pin_capacity {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let next = storage.pins.len + 1;
        storage.pins.push(Pin { next: if next == storage.control.pin_capacity { -1 } else { next } });
    }
    storage.control.free_pin = 0; storage.control.free_frame = 0; storage.control.ready = true;
    return OK;
}
// Admission precedes construction; even an interrupted result owns its full
// physical capacity and lease. The caller stores/closes that partial Storage,
// examining meter.status before using it. Control transfers exactly once.
fn create_storage_metered<C,Poll>(control: Control&, frame_count: i64, pin_capacity: i64, slots: i64,
    meter: gs_work::Meter&, context: C&) -> Storage {
    assert(control.identity != 0 && control.lease.active && !control.ready && !control.closed &&
        control.frame_count == frame_count && control.pin_capacity == pin_capacity && control.slot_count == slots);
    var storage = Storage { control: control, bytes: [..frame_count * 4096],
        frames: [..frame_count], slots: [..slots], pins: [..pin_capacity] };
    control = Control {};
    // Failure is intentionally carried by meter.status alongside this owner.
    populate_metered(storage,meter,context,Poll);
    return storage;
}
fn create_storage(control: Control&, frame_count: i64, pin_capacity: i64, slots: i64) -> Storage {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return create_storage_metered(control,frame_count,pin_capacity,slots,meter,context,gs_work::uninterrupted);
}
// Closed slabs have had their live charge released. Transfer is atomic on
// limit/error and works after the old connection closes, without dropping the
// runtime retained charge. Keep the admitted shape even for partial arrays.
fn rebind(control: Control&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    identity: u64, key0: u64, key1: u64) -> Result {
    if !control.closed || control.ready || control.pin_count != 0 || !control.lease.active ||
        control.lease.category != gs_memory::CLEAN || identity == 0 || identity == control.identity {
        return Result { status: MISUSE };
    }
    let capacity = control.lease.capacity;
    let previous = gs_memory::RetainedOwner { control.lease.owner.broker,control.lease.owner.index };
    let transferred = gs_memory::transfer_retained(b,previous,gs_memory::CLEAN,owner,gs_memory::CLEAN,capacity,capacity);
    if transferred != 0 { return Result { status: transferred, required: capacity }; }
    let frames = control.frame_count; let pins = control.pin_capacity; let slots = control.slot_count;
    control = Control { identity: identity, key0: key0, key1: key1,
        lease: gs_host::Lease { owner: owner, category: gs_memory::CLEAN, capacity: capacity, active: true },
        frame_count: frames, pin_capacity: pins, slot_count: slots };
    return Result { required: capacity };
}
// Full-slab convenience: O(frames + pins + slots), O(1) scratch, no payload
// copies. Native callers use the storage-aware metered entry point below.
fn reuse(c: View, b: gs_memory::Broker&, owner: gs_memory::Handle,
    identity: u64, key0: u64, key1: u64) -> Result {
    if c.bytes.len != c.control.frame_count * 4096 || c.frames.len != c.control.frame_count ||
        c.slots.len != c.control.slot_count || c.pins.len != c.control.pin_capacity { return Result { status: MISUSE }; }
    let rebound = rebind(c.control,b,owner,identity,key0,key1);
    if rebound.status != 0 { return rebound; }
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let status = reset_metadata_metered(c,meter,context,gs_work::uninterrupted);
    if status != 0 { return Result { status: status, required: rebound.required }; }
    c.control.free_pin = 0; c.control.free_frame = 0; c.control.ready = true;
    return rebound;
}
fn reuse_storage_metered<C,Poll>(storage: Storage&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    identity: u64, key0: u64, key1: u64, meter: gs_work::Meter&, context: C&) -> Result {
    let rebound = rebind(storage.control,b,owner,identity,key0,key1);
    if rebound.status != 0 { return rebound; }
    let status = populate_metered(storage,meter,context,Poll);
    return Result { status: status, required: rebound.required };
}
fn init_metered<C,Poll>(c: Cache&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    identity: u64, frame_count: i64, pin_capacity: i64, key0: u64, key1: u64,
    meter: gs_work::Meter&, context: C&) -> Result {
    let admitted = admit_metered(c.control,b,owner,identity,frame_count,pin_capacity,key0,key1,meter,context,Poll);
    if admitted.status != 0 { return admitted; }
    let status = populate_metered(c,meter,context,Poll);
    if status != 0 {
        let cleanup = close_cache(c,b); return Result { status: status, cleanup_status: cleanup };
    }
    return admitted;
}
fn init(c: Cache&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64,
    frame_count: i64, pin_capacity: i64, key0: u64, key1: u64) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return init_metered(c,b,owner,identity,frame_count,pin_capacity,key0,key1,meter,context,gs_work::uninterrupted);
}
// Reuse SipHash's integer-word kernel directly, with the mandatory length/final
// block. No normalized key, temporary heap buffer, or SQL equality is needed.
fn home(c: View, page_id: u64) -> i64 {
    var state = gs_siphash::create(c.control.key0,c.control.key1);
    gs_siphash::compress(state,page_id);
    state.length = 8;
    return (gs_siphash::finish(state).value & (c.slots.len - 1) as u64) as i64;
}
fn probe<C,Poll>(c: View, page_id: u64, meter: gs_work::Meter&, context: C&) -> Probe {
    let mask = c.slots.len - 1;
    var slot = home(c,page_id);
    for i in c.slots.len {
        if !gs_work::spend(meter,context,1,Poll) { return Probe { status: meter.status }; }
        if c.slots[slot].frame < 0 { return Probe { slot: slot }; }
        if c.slots[slot].page_id == page_id { return Probe { slot: slot, found: true }; }
        slot = (slot + 1) & mask;
    }
    return Probe { status: LIMIT };
}
// Once removal starts, backshift repair must finish even if polling fails;
// otherwise an empty hole could conceal live entries. This bounded cleanup
// preserves a valid directory and returns the original cancellation/work error.
fn erase<C,Poll>(c: View, frame: i64, meter: gs_work::Meter&, context: C&) -> i32 {
    let mask = c.slots.len - 1;
    var hole = c.frames[frame].directory;
    var slot = (hole + 1) & mask;
    var status: i32 = 0;
    c.frames[frame].valid = false; c.frames[frame].directory = -1; c.control.count -= 1;
    c.frames[frame].tree_validated = false;
    if c.control.scan_frame == frame { c.control.scan_frame = -1; }
    while c.slots[slot].frame >= 0 {
        if status == 0 && !gs_work::spend(meter,context,1,Poll) { status = meter.status; }
        let origin = c.slots[slot].home;
        if ((hole - origin) & mask) < ((slot - origin) & mask) {
            c.slots[hole] = c.slots[slot];
            c.frames[c.slots[hole].frame].directory = hole;
            hole = slot;
        }
        slot = (slot + 1) & mask;
    }
    c.slots[hole] = Slot {};
    return status;
}
fn pin_index(c: View, b: const gs_memory::Broker&, handle: Handle) -> i64 {
    if !valid(c,b) || handle.cache != c.control.identity || handle.index < 0 || handle.index >= c.pins.len { return -1; }
    let pin .= c.pins[handle.index];
    if !pin.active || pin.generation != handle.generation || pin.frame < 0 || pin.frame >= c.frames.len { return -1; }
    let frame .= c.frames[pin.frame];
    return if frame.valid && frame.generation == pin.frame_generation && frame.pins != 0 { handle.index } else { -1 };
}
fn pin_frame(c: View, frame: i64) -> Result {
    if c.control.free_pin < 0 || c.control.pin_count == MAX || c.frames[frame].pins == MAX { return Result { status: LIMIT }; }
    let slot = c.control.free_pin;
    c.control.free_pin = c.pins[slot].next;
    c.pins[slot].active = true; c.pins[slot].frame = frame;
    c.pins[slot].frame_generation = c.frames[frame].generation; c.pins[slot].next = -1;
    c.frames[frame].pins += 1; c.control.pin_count += 1;
    return Result { handle: Handle { c.control.identity,slot,c.pins[slot].generation } };
}
fn release(c: View, b: const gs_memory::Broker&, handle: Handle&) -> i32 {
    if handle.cache == 0 && handle.index == -1 && handle.generation == 0 { return OK; }
    let slot = pin_index(c,b,handle);
    if slot < 0 { return MISUSE; }
    c.frames[c.pins[slot].frame].pins -= 1; c.control.pin_count -= 1;
    c.pins[slot].active = false; c.pins[slot].frame = -1;
    if c.pins[slot].generation != MAX {
        c.pins[slot].generation += 1;
        c.pins[slot].next = c.control.free_pin; c.control.free_pin = slot;
    }
    handle = Handle {}; return OK;
}
// Visit(context, const page bytes, decoded header) -> portable status. No view
// escapes this call. Callers must not release/evict while Visit executes or
// retain the borrowed bytes in callback context/results.
fn with_page<C,Visit>(c: View, b: const gs_memory::Broker&, handle: Handle, context: C&) -> i32 {
    let pin = pin_index(c,b,handle);
    if pin < 0 { return MISUSE; }
    let frame = c.pins[pin].frame;
    return Visit(context,c.bytes[frame * 4096..(frame + 1) * 4096],c.frames[frame].header);
}
// SQLite MemPage/isInit caches parsed state only for its current page image:
// https://sqlite.org/src/doc/trunk/src/btree.c . Here fill authenticates once,
// erase/replacement/rebind clear tree_validated, and pins forbid image mutation.
// Retain only successful structural validation; always check caller tree identity.
// First visit O(P+n), later visits O(1), excluding Visit; O(1) metadata/frame.
fn with_tree_page<C,Visit,P,Poll>(c: View, b: const gs_memory::Broker&, handle: Handle,
    kind: u32, owner: u64, context: C&, meter: gs_work::Meter&, polling: P&) -> i32 {
    let pin = pin_index(c,b,handle);
    if pin < 0 { return MISUSE; }
    if !gs_work::spend(meter,polling,1,Poll) { return meter.status; }
    let frame = c.pins[pin].frame; let h = c.frames[frame].header;
    if (h.type_id != gs_page::LEAF && h.type_id != gs_page::INTERNAL) || h.flags != kind || h.owner_id != owner {
        return CORRUPT;
    }
    let bytes = c.bytes[frame * 4096..(frame + 1) * 4096];
    if !c.frames[frame].tree_validated {
        let checked = gs_tree_page::validate_authenticated_metered(bytes,h,kind,owner,meter,polling,Poll);
        if checked.status != OK { return checked.status; }
        c.frames[frame].tree_validated = true;
    }
    return Visit(context,bytes,h);
}
fn victim<C,Poll>(c: View, scan: bool, meter: gs_work::Meter&, context: C&) -> i64, i32 {
    // Empty frames and the current scan resident need no directory-wide search.
    // CLOCK advances only on real replacement, amortizing reference-bit aging.
    while c.control.free_frame >= 0 {
        if !gs_work::spend(meter,context,1,Poll) { return -1, meter.status; }
        let index = c.control.free_frame; c.control.free_frame = c.frames[index].free_next; c.frames[index].free_next = -1;
        if c.frames[index].generation != MAX { return index, OK; }
    }
    if scan && c.control.scan_frame >= 0 {
        if !gs_work::spend(meter,context,1,Poll) { return -1, meter.status; }
        let index = c.control.scan_frame; let frame .= c.frames[index];
        if frame.valid && frame.scan && frame.pins == 0 && frame.generation != MAX { return index, OK; }
    }
    for step in c.frames.len * 2 {
        if !gs_work::spend(meter,context,1,Poll) { return -1, meter.status; }
        let index = c.control.hand; c.control.hand = (c.control.hand + 1) % c.frames.len;
        if c.frames[index].pins != 0 || c.frames[index].generation == MAX { continue; }
        if c.frames[index].referenced { c.frames[index].referenced = false; }
        else { return index, OK; }
    }
    return -1, LIMIT;
}
fn recycle(c: View, frame: i64) {
    if c.frames[frame].generation != MAX {
        c.frames[frame].free_next = c.control.free_frame; c.control.free_frame = frame;
    }
}
fn failed_fill(c: View, frame: i64, status: i32) -> Result {
    recycle(c,frame); return Result { status: status };
}
fn validate_fill<C,Poll>(bytes: const u8[:], page_id: u64, sequence: u64,
    meter: gs_work::Meter&, context: C&) -> gs_page::DecodedHeader {
    if bytes.len != gs_page::PAGE_BYTES { return gs_page::DecodedHeader { status: CORRUPT }; }
    let crc, status = gs_page::crc32c_update_metered(0xffffffff,bytes,32,meter,context,Poll);
    if status != 0 { return gs_page::DecodedHeader { status: status }; }
    if bytes[0] != 'G' || bytes[1] != 'S' || bytes[2] != 'P' || bytes[3] != 'G' ||
        (crc ^ 0xffffffff) != gs_page::read_u32(bytes,32) { return gs_page::DecodedHeader { status: CORRUPT }; }
    if gs_page::read_u16(bytes,6) != gs_page::HEADER_BYTES { return gs_page::DecodedHeader { status: gs_page::FORMAT_UNSUPPORTED }; }
    let header = gs_page::Header {
        type_id: gs_page::read_u16(bytes,4), page_id: gs_page::read_u64(bytes,8),
        owner_id: gs_page::read_u64(bytes,16), sequence: gs_page::read_u64(bytes,24),
        flags: gs_page::read_u32(bytes,36), lower: gs_page::read_u16(bytes,40),
        upper: gs_page::read_u16(bytes,42), item_count: gs_page::read_u16(bytes,44),
        level: gs_page::read_u16(bytes,46), auxiliary_zero: gs_page::read_u64(bytes,48),
        auxiliary_one: gs_page::read_u64(bytes,56)
    };
    return gs_page::DecodedHeader { gs_page::validate_header_fields(header,page_id,sequence),header };
}
fn acquire_metered<C,Load,Poll>(c: View, b: const gs_memory::Broker&, page_id: u64,
    committed_sequence: u64, scan: bool, meter: gs_work::Meter&, context: C&) -> Result {
    if !valid(c,b) || page_id == gs_page::NULL_PAGE { return Result { status: MISUSE }; }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    let found = probe(c,page_id,meter,context,Poll);
    if found.status != 0 { return Result { status: found.status }; }
    if found.found {
        gs_work::count(meter.physical.cache_hits);
        let index = c.slots[found.slot].frame;
        if c.frames[index].page_id != page_id || c.frames[index].header.page_id != page_id ||
            c.frames[index].header.sequence > committed_sequence { return Result { status: CORRUPT }; }
        var result = pin_frame(c,index);
        if result.status == 0 {
            result.hit = true;
            if !scan { c.frames[index].referenced = true; c.frames[index].scan = false; }
        }
        return result;
    }
    gs_work::count(meter.physical.cache_misses);
    if c.control.free_pin < 0 || c.control.pin_count == MAX { return Result { status: LIMIT }; }
    let index, selected = victim(c,scan,meter,context,Poll);
    if selected != 0 { return Result { status: selected }; }
    if c.frames[index].valid {
        let removed = erase(c,index,meter,context,Poll);
        if removed != 0 { return failed_fill(c,index,removed); }
    }
    c.frames[index].generation += 1;
    c.frames[index].tree_validated = false;
    if !gs_work::poll(meter,context,Poll) { return failed_fill(c,index,meter.status); }
    let loaded = Load(context,page_id,c.bytes[index * 4096..(index + 1) * 4096],meter,Poll);
    if loaded.status != 0 { return failed_fill(c,index,loaded.status); }
    if meter.status != 0 { return failed_fill(c,index,meter.status); }
    if loaded.bytes != 4096 { return failed_fill(c,index,CORRUPT); }
    let decoded = validate_fill(c.bytes[index * 4096..(index + 1) * 4096],page_id,committed_sequence,meter,context,Poll);
    if decoded.status != 0 { return failed_fill(c,index,decoded.status); }
    let destination = probe(c,page_id,meter,context,Poll);
    if destination.status != 0 { return failed_fill(c,index,destination.status); }
    if !gs_work::spend(meter,context,1,Poll) { return failed_fill(c,index,meter.status); }
    c.slots[destination.slot] = Slot { page_id,index,home(c,page_id) };
    c.frames[index].page_id = page_id; c.frames[index].valid = true;
    c.frames[index].directory = destination.slot; c.frames[index].header = decoded.header;
    c.frames[index].referenced = !scan; c.frames[index].scan = scan; c.control.count += 1;
    if scan { c.control.scan_frame = index; }
    return pin_frame(c,index);
}
// Commit/recovery integration: invalidate changed pages before future reads.
// BUSY requires the pager to release its read pins before publishing changes.
fn invalidate_metered<C,Poll>(c: View, b: const gs_memory::Broker&, page_id: u64,
    meter: gs_work::Meter&, context: C&) -> i32 {
    if !valid(c,b) { return MISUSE; }
    let found = probe(c,page_id,meter,context,Poll);
    if found.status != 0 || !found.found { return found.status; }
    let frame = c.slots[found.slot].frame;
    if c.frames[frame].pins != 0 { return BUSY; }
    let status = erase(c,frame,meter,context,Poll); recycle(c,frame); return status;
}
fn invalidate(c: View, b: const gs_memory::Broker&, page_id: u64) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return invalidate_metered(c,b,page_id,meter,context,gs_work::uninterrupted);
}
