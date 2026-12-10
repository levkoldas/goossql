import .page;
import .database_format;
import .page_cache;
import .recovery;
import .tree_page;
import .polling;
namespace gs_pager;

const OK: i32 = 0;
const BUSY: i32 = 1007;
const LIMIT: i32 = 1011;
const CORRUPT: i32 = 1013;
const MISUSE: i32 = 1016;
const MEMORY_DEFAULT: u64 = 268435456;
const DIRTY_DEFAULT: u64 = 67108864;
// The pinned native compiler appends each frame to a reserved data stack in
// place; it never retains an old copy of the array. Charge a 64-byte-aligned
// upper bound for the 4096-byte image, six 64-bit fields and three flags.
// Runtime address-space/OS-page granularity is not connection-owned storage.
const FRAME_CHARGE: u64 = 4160;
// Keep both old and new hash-directory capacity charged; old buckets remain
// in the grow-only backing until the store is destroyed.
const SLOT_CHARGE: u64 = 192;
const BUCKET_CHARGE: u64 = 32;
const MARK_CHARGE: u64 = 128;
const DATABASE_CHARGE: u64 = 1024;
const MAX_U64: u64 = 18446744073709551615;
const MAX_PAGES: u64 = 2251799813685247;
struct Page {
    page_id: u64 = gs_page::NULL_PAGE, committed: i64 = -1, overlay: i64 = -1,
    next: i64 = -1, hash_next: i64 = -1, free_next: i64 = -1,
    dirty_next: i64 = -1, dirty_previous: i64 = -1, dirty: bool = false
}
struct Frame {
    bytes: u8[4096] = [0;4096],
    next: i64 = -1, prior: i64 = -1, undo: i64 = -1, slot: i64 = -1,
    epoch: u64 = 0, frozen_sequence: u64 = 0, sequenced: bool = false,
    collecting: bool = false, needed: bool = false,
    valid: bool = false, tree_validated: bool = false
}
struct Mark { name: u64 = 0, undo: i64 = -1, previous: i64 = -1, next: i64 = -1 }
struct AdmissionFailure { subcode: u32 = 0, required: u64 = 0, available: u64 = 0 }
struct Database {
    owner: gs_memory::Handle = gs_memory::Handle {},
    committed_count: u64 = 3, committed_sequence: u64 = 0,
    committed_state: gs_format::State = gs_format::State {},
    // A successful typed write or decode authenticates exactly one overlay
    // version. This same record becomes the frozen commit state.
    overlay_state: gs_format::State = gs_format::State {}, overlay_state_frame: i64 = -1,
    memory_limit: u64 = MEMORY_DEFAULT, dirty_limit: u64 = DIRTY_DEFAULT,
    memory_retained: u64 = 0, dirty_retained: u64 = 0, metadata_retained: u64 = 0,
    head: i64 = -1, free_pages: i64 = -1, page_slots: u64 = 0, page_count: u64 = 0,
    dirty_head: i64 = -1,
    frozen_cursor: i64 = -1, frozen_first: u64 = 0,
    bucket_base: i64 = 0, bucket_count: i64 = 0, bucket_retained: u64 = 0,
    key0: u64 = 0, key1: u64 = 0, cache: i64 = -1,
    file: u64 = 0, budget: gs_native::IOBudget = gs_native::IOBudget {},
    work: gs_work::Meter = gs_work::Meter { remaining: 18446744073709551615 },
    polling: gs_polling::Native = gs_polling::Native {},
    native_status: i32 = 0, native_error: gs_native::Error = gs_native::Error {},
    admission: AdmissionFailure = AdmissionFailure {},
    native: bool = false, readonly: bool = false, retired: bool = false, closed: bool = false,
    cleanup_pending: bool = false,
    private_free: i64 = -1, committed_free: i64 = -1,
    active: bool = false, statement: bool = false, frozen: bool = false,
    epoch: u64 = 0, undo: i64 = -1, statement_undo: i64 = -1, view_generation: u64 = 0,
    marks: i64 = -1, free_marks: i64 = -1
}
// Sparse PageId directory: keyed separate chaining, at most 1/2 load.
// SipHash protects attacker-selected PageIds; resize doubles buckets and repairs
// links without moving page/version slots. Expected O(1) lookup, amortized O(1)
// insertion, worst O(resident pages); space O(private pages + dirty high-water).
// http://cr.yp.to/siphash/siphash-20120918.pdf ; CLRS §11.2 (chained hashing).
// Native clean pages live ONLY in the separately admitted CLOCK cache (§16).
// No directory, commit or rollback loop is proportional to native file length.
root struct Store {
    retired: bool = false,
    databases: Database[>..] = [], pages: Page[>..] = [],
    frames: Frame[>..] = [], marks: Mark[>..] = [], buckets: i64[>..] = [],
    caches: gs_page_cache::Storage[>..] = [], cache_index: gs_page_cache::Storage&[>..] = []
}
struct Result { status: i32 = OK, index: i64 = -1, cleanup_status: i32 = OK }
struct PageResult { status: i32 = OK, page_id: u64 = gs_page::NULL_PAGE }
fn valid(s: Store&, db: i64) -> bool {
    return !s.retired && db >= 0 && db < s.databases.len && !s.databases[db].retired && !s.databases[db].closed;
}
fn charge(s: Store&, b: gs_memory::Broker&, db: i64, category: i32, bytes: u64) -> i32 {
    let d .= s.databases[db];
    if bytes == 0 { return OK; }
    let retained = if category == gs_memory::PRIVATE_DB { d.memory_retained } else if category == gs_memory::DIRTY { d.dirty_retained } else { d.metadata_retained };
    let limit = if category == gs_memory::PRIVATE_DB { d.memory_limit } else if category == gs_memory::DIRTY { d.dirty_limit } else { gs_memory::MAX_LIMIT };
    let available = if retained < limit { limit - retained } else { 0 as u64 };
    if bytes > available {
        d.admission = AdmissionFailure { subcode: gs_memory::limit_subcode(category), required: bytes, available: available };
        return LIMIT;
    }
    var reservation = gs_memory::reserve(b,d.owner,category,bytes,bytes);
    if reservation.status != OK {
        if reservation.status == LIMIT {
            d.admission = AdmissionFailure { subcode: reservation.subcode, required: reservation.required, available: reservation.available };
        }
        return reservation.status;
    }
    let status = gs_memory::commit(b,reservation.handle);
    if status != OK { return status; }
    if category == gs_memory::PRIVATE_DB { d.memory_retained += bytes; }
    else if category == gs_memory::DIRTY { d.dirty_retained += bytes; }
    else { d.metadata_retained += bytes; }
    return OK;
}
fn directory_category(s: Store&, db: i64) -> i32 {
    return if s.databases[db].native { gs_memory::DIRTY } else { gs_memory::PRIVATE_DB };
}
fn hash(s: Store&, db: i64, id: u64) -> i64 {
    let d .= s.databases[db];
    var h = (id ^ d.key0) * 0x9e3779b97f4a7c15;
    h = (h ^ (h >> 30)) * 0xbf58476d1ce4e5b9;
    h = (h ^ (h >> 27) ^ d.key1) * 0x94d049bb133111eb;
    h = h ^ (h >> 31);
    return d.bucket_base + (h & (d.bucket_count - 1) as u64) as i64;
}
fn lookup(s: Store&, db: i64, id: u64) -> i64 {
    if !spend(s,db,1) { return -1; }
    if s.databases[db].bucket_count == 0 { return -1; }
    var slot = s.buckets[hash(s,db,id)];
    while slot >= 0 {
        if !spend(s,db,1) { return -1; }
        if s.pages[slot].page_id == id { return slot; }
        slot = s.pages[slot].hash_next;
    }
    return -1;
}
fn ensure_page(s: Store&, b: gs_memory::Broker&, db: i64, id: u64) -> Result {
    let found = lookup(s,db,id);
    if s.databases[db].work.status != OK { return Result { status: s.databases[db].work.status }; }
    if found >= 0 { return Result { index: found }; }
    let d .= s.databases[db];
    let grow = d.bucket_count == 0 || (d.page_count + 1) * 2 > d.bucket_count as u64;
    let buckets = if d.bucket_count == 0 { 8 } else { d.bucket_count * 2 };
    let bytes = (if d.free_pages < 0 { SLOT_CHARGE } else { 0 }) +
        (if grow { buckets as u64 * BUCKET_CHARGE } else { 0 });
    let charged = charge(s,b,db,directory_category(s,db),bytes);
    if charged != OK { return Result { status: charged }; }
    if grow {
        d.bucket_base = s.buckets.len; d.bucket_count = buckets;
        d.bucket_retained += buckets as u64;
        // Once growth starts, finish the bounded directory repair even after a
        // poll fails; an empty partially repaired directory must never hide pages.
        for i in buckets {
            if d.work.status == OK { spend(s,db,1); }
            s.buckets.push(-1);
        }
        var current = d.head;
        while current >= 0 {
            if d.work.status == OK { spend(s,db,1); }
            let home = hash(s,db,s.pages[current].page_id);
            s.pages[current].hash_next = s.buckets[home]; s.buckets[home] = current;
            current = s.pages[current].next;
        }
    }
    var slot = d.free_pages;
    if slot >= 0 { d.free_pages = s.pages[slot].free_next; }
    else { slot = s.pages.len; s.pages.push(Page {}); d.page_slots += 1; }
    let home = hash(s,db,id);
    s.pages[slot] = Page { page_id: id, next: d.head, hash_next: s.buckets[home] };
    s.buckets[home] = slot; d.head = slot; d.page_count += 1;
    return Result { status: d.work.status, index: slot };
}
fn invalidate_view(s: Store&, db: i64) {
    if s.databases[db].view_generation != MAX_U64 { s.databases[db].view_generation += 1; }
}
fn acquire(s: Store&, b: gs_memory::Broker&, db: i64, committed: bool) -> Result {
    let d .= s.databases[db]; let free = d.private_free;
    if committed && d.committed_free >= 0 {
        let frame = d.committed_free; d.committed_free = s.frames[frame].next;
        s.frames[frame].next = -1; s.frames[frame].valid = false; s.frames[frame].tree_validated = false;
        return Result { index: frame };
    }
    if !committed && free >= 0 {
        d.private_free = s.frames[free].next;
        s.frames[free].next = -1; s.frames[free].prior = -1;
        s.frames[free].undo = -1; s.frames[free].slot = -1;
        s.frames[free].sequenced = false;
        s.frames[free].valid = false; s.frames[free].tree_validated = false;
        return Result { index: free };
    }
    let status = charge(s,b,db,if committed { gs_memory::PRIVATE_DB } else { gs_memory::DIRTY },FRAME_CHARGE);
    if status != OK { return Result { status: status }; }
    let index = s.frames.len; s.frames.push(Frame {}); return Result { index: index };
}
fn recycle(s: Store&, db: i64, frame: i64) {
    if s.databases[db].overlay_state_frame == frame { s.databases[db].overlay_state_frame = -1; }
    s.frames[frame].valid = false; s.frames[frame].tree_validated = false;
    s.frames[frame].next = s.databases[db].private_free;
    s.databases[db].private_free = frame;
}
// Copy the consumed state back even on an interrupted, partially owned create.
// Once a database is live, every failure names that database, never a page slot.
fn created(s: Store&, db: i64, work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&, status: i32) -> Result {
    let d .= s.databases[db]; work = d.work; polling = d.polling; io = d.budget;
    return Result { status: status, index: db };
}
fn create_metered(s: Store&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    identity: const gs_format::Identity&, contract: const gs_format::Contract&, memory: u64, dirty: u64,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> Result {
    if s.retired { return Result { status: MISUSE }; }
    let initial = DATABASE_CHARGE + 3 * (FRAME_CHARGE + SLOT_CHARGE) + 8 * BUCKET_CHARGE;
    if memory < initial || dirty < 4 * FRAME_CHARGE || memory > gs_memory::MAX_LIMIT ||
        dirty > gs_memory::MAX_LIMIT { return Result { status: LIMIT }; }
    if gs_memory::connection_index(b,owner) < 0 { return Result { status: MISUSE }; }
    if work.interval < 1 || work.interval > 1024 || io.cancel_token != polling.token { return Result { status: MISUSE }; }
    if !gs_work::spend(work,polling,3,gs_polling::poll) { return Result { status: work.status }; }
    var db: i64 = -1;
    for i in s.databases.len {
        if !gs_work::spend(work,polling,1,gs_polling::poll) { return Result { status: work.status }; }
        let d .= s.databases[i];
        if d.closed && !d.native && d.owner.broker == owner.broker && d.owner.index == owner.index &&
            d.memory_retained <= memory && d.dirty_retained <= dirty {
            db = i; break;
        }
    }
    let reused = db >= 0;
    if db >= 0 {
        // Both independent retained planes must fit before changing either.
        let account .= gs_memory::account(b,owner);
        if s.databases[db].memory_retained > gs_memory::unused_payload(account,gs_memory::PRIVATE_DB,false) ||
           s.databases[db].dirty_retained > gs_memory::unused_payload(account,gs_memory::DIRTY,false) { return Result { status: LIMIT }; }
        let memory_reused = gs_memory::reuse_live(b,owner,gs_memory::PRIVATE_DB,s.databases[db].memory_retained);
        if memory_reused != OK { return Result { status: memory_reused }; }
        let dirty_reused = gs_memory::reuse_live(b,owner,gs_memory::DIRTY,s.databases[db].dirty_retained);
        if dirty_reused != OK {
            let cleanup = gs_memory::release_live(b,owner,gs_memory::PRIVATE_DB,s.databases[db].memory_retained);
            return Result { status: dirty_reused, cleanup_status: cleanup };
        }
        s.databases[db].owner = owner; s.databases[db].closed = false; s.databases[db].retired = false;
        s.databases[db].memory_limit = memory; s.databases[db].dirty_limit = dirty;
        s.databases[db].key0 = gs_page::read_u64(identity.uuid,0); s.databases[db].key1 = gs_page::read_u64(identity.uuid,8);
        s.databases[db].work = work; s.databases[db].budget = io; s.databases[db].polling = polling;
        s.databases[db].epoch = 0; s.databases[db].native_status = 0; s.databases[db].native_error = gs_native::Error {};
        for id in 3 {
            let slot = ensure_page(s,b,db,id as u64);
            if slot.status != OK { return created(s,db,work,polling,io,slot.status); }
            let frame = acquire(s,b,db,true);
            if frame.status != OK { return created(s,db,work,polling,io,frame.status); }
            s.pages[slot.index].committed = frame.index;
        }
    } else {
        var reservation = gs_memory::reserve(b,owner,gs_memory::PRIVATE_DB,initial,initial);
        if reservation.status != OK { return Result { status: reservation.status }; }
        let committed = gs_memory::commit(b,reservation.handle);
        if committed != OK {
            let cleanup = gs_memory::release_reservation(b,reservation.handle);
            return Result { status: committed, cleanup_status: cleanup };
        }
        db = s.databases.len;
        s.databases.push(Database { owner: owner, memory_limit: memory, dirty_limit: dirty, memory_retained: initial,
            key0: gs_page::read_u64(identity.uuid,0), key1: gs_page::read_u64(identity.uuid,8), work: work, polling: polling, budget: io });
        s.databases[db].bucket_base = s.buckets.len; s.databases[db].bucket_count = 8;
        s.databases[db].bucket_retained = 8;
        for i in 8 { s.buckets.push(-1); }
        for id in 3 {
            let slot = s.pages.len; let frame = s.frames.len; let home = hash(s,db,id as u64);
            s.frames.push(Frame {});
            s.pages.push(Page { page_id: id as u64, committed: frame, next: s.databases[db].head,
                hash_next: s.buckets[home] });
            s.databases[db].head = slot; s.buckets[home] = slot;
        }
        s.databases[db].page_slots = 3; s.databases[db].page_count = 3;
    }
    s.databases[db].committed_count = 3; s.databases[db].committed_sequence = 0;
    s.databases[db].committed_state = gs_format::State {};
    s.databases[db].overlay_state_frame = -1;
    var frames: i64[3] = [-1;3];
    for id in 3 {
        let slot = lookup(s,db,id as u64);
        if s.databases[db].work.status != OK { return created(s,db,work,polling,io,s.databases[db].work.status); }
        if slot < 0 || s.pages[slot].committed < 0 { return created(s,db,work,polling,io,CORRUPT); }
        frames[id] = s.pages[slot].committed;
    }
    let zero = frames[0]; let one = frames[1]; let two = frames[2];
    let encoded = gs_format::encode_identity(s.frames[zero].bytes,identity,contract);
    if encoded != OK { return created(s,db,work,polling,io,encoded); }
    let initial_state = gs_format::State {};
    let state_status = gs_format::encode_state(s.frames[one].bytes,initial_state);
    if state_status != OK { return created(s,db,work,polling,io,state_status); }
    if reused { for &byte in s.frames[two].bytes[64..] { byte = 0; } }
    let initial_catalog = gs_page::Header {
        type_id: gs_page::LEAF, page_id: 2, owner_id: 1, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 };
    let catalog_status = gs_page::encode_common_header(s.frames[two].bytes,initial_catalog);
    return created(s,db,work,polling,io,catalog_status);
}
fn create(s: Store&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    identity: const gs_format::Identity&, contract: const gs_format::Contract&, memory: u64, dirty: u64) -> Result {
    var work = gs_work::unlimited(); var polling = gs_polling::Native {}; var io = gs_native::IOBudget {};
    return create_metered(s,b,owner,identity,contract,memory,dirty,work,polling,io);
}
struct Loader {
    file: u64, budget: gs_native::IOBudget&, polling: gs_polling::Native&,
    native_status: i32&, native_error: gs_native::Error&
}
fn poll_loader(loader: Loader&) -> i32 {
    if loader.budget.mask_cancellation { return OK; }
    loader.polling.native_status = 0; loader.polling.error = gs_native::Error {};
    let status = gs_polling::poll(loader.polling);
    if status != OK { loader.native_status = loader.polling.native_status; loader.native_error = loader.polling.error; }
    return status;
}
fn spend(s: Store&, db: i64, units: u64) -> bool {
    let d .= s.databases[db];
    var loader = Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    return gs_work::spend(d.work,loader,units,poll_loader);
}
fn poll_operation(s: Store&, db: i64) -> bool {
    let d .= s.databases[db];
    var loader = Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    return gs_work::poll(d.work,loader,poll_loader);
}
fn validate_private(s: Store&, db: i64, bytes: const u8[:], id: u64, sequence: u64) -> gs_page::DecodedHeader {
    let d .= s.databases[db];
    var loader = Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    return gs_page_cache::validate_fill(bytes,id,sequence,d.work,loader,poll_loader);
}
// Unscoped integrity and raw-format reads always authenticate RAM frames.
// Only a serialized SQL scan can reuse a validated leaf via its view epoch.
fn validate_tree(s: Store&, db: i64, bytes: const u8[:], h: const gs_page::Header&, kind: u32, owner: u64) -> i32 {
    let d .= s.databases[db];
    var loader = Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    return gs_tree_page::validate_authenticated_metered(bytes,h,kind,owner,d.work,loader,poll_loader).status;
}
fn validate_private_tree(s: Store&, db: i64, bytes: const u8[:], id: u64, sequence: u64,
    kind: u32, owner: u64) -> gs_page::DecodedHeader {
    let decoded = validate_private(s,db,bytes,id,sequence);
    if decoded.status != OK || kind == 0 { return decoded; }
    let status = validate_tree(s,db,bytes,decoded.header,kind,owner);
    return gs_page::DecodedHeader { status: status, header: decoded.header };
}
// Unscoped raw/integrity reads (kind == 0) always re-hash RAM frames. Tree
// navigation caches checksum and structural validation per private frame,
// matching native page_cache::with_tree_page.
fn validate_frame_tree(s: Store&, db: i64, frame: i64, id: u64, sequence: u64,
    kind: u32, owner: u64) -> gs_page::DecodedHeader {
    let bytes = s.frames[frame].bytes[..];
    if kind == 0 { return validate_private(s,db,bytes,id,sequence); }
    if s.frames[frame].valid {
        let decoded = gs_page::decode_checksummed_header(bytes,id,sequence);
        if decoded.status != OK { return decoded; }
        let h = decoded.header;
        if (h.type_id != gs_page::LEAF && h.type_id != gs_page::INTERNAL) ||
           h.flags != kind || h.owner_id != owner {
            return gs_page::DecodedHeader { status: CORRUPT };
        }
        if s.frames[frame].tree_validated {
            if !spend(s,db,1) { return gs_page::DecodedHeader { status: s.databases[db].work.status }; }
            return decoded;
        }
        let status = validate_tree(s,db,bytes,h,kind,owner);
        if status == OK { s.frames[frame].tree_validated = true; }
        return gs_page::DecodedHeader { status: status, header: h };
    }
    let decoded = validate_private_tree(s,db,bytes,id,sequence,kind,owner);
    if decoded.status == OK {
        s.frames[frame].valid = true;
        s.frames[frame].tree_validated = true;
    }
    return decoded;
}
fn load_native<Poll>(loader: Loader&, id: u64, output: u8[:], meter: gs_work::Meter&) -> gs_page_cache::LoadResult {
    if id >= MAX_PAGES { return gs_page_cache::LoadResult { status: CORRUPT }; }
    let transferred = gs_native::read_all(loader.file,output,id * 4096,loader.budget);
    loader.native_status = transferred.status; loader.native_error = transferred.error;
    if transferred.cancelled { return gs_page_cache::LoadResult { status: 1010, bytes: transferred.bytes }; }
    return gs_page_cache::LoadResult { status: gs_host::sql_native(transferred.status), bytes: transferred.bytes };
}
struct Copy { output: u8[:] }
fn copy_page(copy: Copy&, bytes: const u8[:], header: gs_page::Header) -> i32 {
    copy.output.move_from(bytes); return OK;
}
fn with_committed<C,Visit>(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, scan: bool, context: C&) -> i32 {
    return with_committed_tree(s,b,db,id,scan,context,0,0,Visit);
}
fn with_committed_tree<C,Visit>(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, scan: bool, context: C&,
    tree_kind: u32, tree_owner: u64) -> i32 {
    if !valid(s,db) || id >= s.databases[db].committed_count ||
        gs_memory::connection_index(b,s.databases[db].owner) < 0 { return MISUSE; }
    if !s.databases[db].native {
        let slot = lookup(s,db,id);
        if s.databases[db].work.status != OK { return s.databases[db].work.status; }
        if slot < 0 || s.pages[slot].committed < 0 { return CORRUPT; }
        let frame = s.pages[slot].committed;
        let decoded = validate_frame_tree(s,db,frame,id,s.databases[db].committed_sequence,tree_kind,tree_owner);
        if decoded.status != OK { return decoded.status; }
        return Visit(context,s.frames[frame].bytes[..],decoded.header);
    }
    let d .= s.databases[db];
    d.native_status = 0; d.native_error = gs_native::Error {};
    var loader = Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    let cache = gs_page_cache::view(s.cache_index[d.cache]);
    var acquired = gs_page_cache::acquire_metered(cache,b,id,d.committed_sequence,scan,d.work,loader,load_native,poll_loader);
    if acquired.status != OK { return acquired.status; }
    let status = if tree_kind == 0 { gs_page_cache::with_page(cache,b,acquired.handle,context,Visit) }
        else { gs_page_cache::with_tree_page(cache,b,acquired.handle,tree_kind,tree_owner,context,d.work,loader,Visit,poll_loader) };
    let released = gs_page_cache::release(cache,b,acquired.handle);
    return if status != OK { status } else { released };
}
fn committed_read(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, output: u8[:], scan: bool) -> i32 {
    if output.len != 4096 { return MISUSE; }
    var copy = Copy { output: output };
    return with_committed(s,b,db,id,scan,copy,copy_page);
}
fn state(s: Store&, b: gs_memory::Broker&, db: i64) -> gs_format::StateResult {
    if !valid(s,db) || gs_memory::connection_index(b,s.databases[db].owner) < 0 { return gs_format::StateResult { status: MISUSE }; }
    if s.databases[db].dirty_head < 0 { return gs_format::StateResult { state: s.databases[db].committed_state }; }
    let slot = lookup(s,db,1);
    if s.databases[db].work.status != OK { return gs_format::StateResult { status: s.databases[db].work.status }; }
    if slot < 0 || s.pages[slot].overlay < 0 { return gs_format::StateResult { state: s.databases[db].committed_state }; }
    if !poll_operation(s,db) { return gs_format::StateResult { status: s.databases[db].work.status }; }
    let frame = s.pages[slot].overlay;
    let d .= s.databases[db];
    if d.overlay_state_frame == frame { return gs_format::StateResult { state: d.overlay_state }; }
    let bytes = s.frames[frame].bytes[..];
    let count = gs_page::read_u64(bytes,88);
    if count > MAX_PAGES { return gs_format::StateResult { status: CORRUPT }; }
    let decoded = gs_format::decode_state(bytes,count * 4096);
    if decoded.status == OK {
        d.overlay_state = decoded.state;
        d.overlay_state_frame = frame;
    }
    return decoded;
}
// Visit receives only a scoped immutable page. It must not retain any bytes;
// native pins are released even when Visit fails.
fn with_page<C,Visit>(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, scan: bool, context: C&) -> i32 {
    return with_tree_page(s,b,db,id,scan,context,0,0,Visit);
}
// Non-scan callers do not carry private frame identity between visits.
fn with_tree_page<C,Visit>(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, scan: bool, context: C&,
    tree_kind: u32, tree_owner: u64) -> i32 {
    var leaf = LeafView {};
    return with_tree_page_view(s,b,db,id,scan,context,tree_kind,tree_owner,leaf,Visit);
}

// Only table scans with a serial SQL read lease enable this witness. It
// carries no pointer or pin. Every supported write/rollback invalidates the
// view before its changed page can be observed; raw integrity paths opt out.
struct LeafView {
    enabled: bool = false, db: i64 = -1, epoch: u64 = 0, frame: i64 = -1,
    header: gs_page::Header = gs_page::Header {}
}
fn with_tree_page_view<C,Visit>(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, scan: bool, context: C&,
    tree_kind: u32, tree_owner: u64, leaf: LeafView&) -> i32 {
    if !valid(s,db) { return MISUSE; }
    let d .= s.databases[db];
    let reuse = leaf.enabled && (tree_kind == gs_page::TREE_TABLE || tree_kind == gs_page::TREE_INDEX) && !d.native && !d.frozen && d.view_generation != MAX_U64;
    if reuse && leaf.frame >= 0 && leaf.db == db && leaf.epoch == d.view_generation &&
       leaf.header.page_id == id && leaf.header.owner_id == tree_owner && leaf.header.flags == tree_kind {
        if gs_memory::connection_index(b,d.owner) < 0 { return MISUSE; }
        if !spend(s,db,1) { return d.work.status; }
        return Visit(context,s.frames[leaf.frame].bytes[..],leaf.header);
    }
    if d.dirty_head < 0 && d.native {
        if id >= d.committed_count { return CORRUPT; }
        return with_committed_tree(s,b,db,id,scan,context,tree_kind,tree_owner,Visit);
    }
    let st = state(s,b,db); if st.status != OK { return st.status; }
    if id >= st.state.page_count { return CORRUPT; }
    let slot = lookup(s,db,id);
    if s.databases[db].work.status != OK { return s.databases[db].work.status; }
    var frame = if slot < 0 { -1 } else { s.pages[slot].overlay };
    var sequence = st.state.sequence;
    if frame < 0 {
        if id >= d.committed_count { return CORRUPT; }
        if d.native { return with_committed_tree(s,b,db,id,scan,context,tree_kind,tree_owner,Visit); }
        if slot < 0 || s.pages[slot].committed < 0 { return CORRUPT; }
        frame = s.pages[slot].committed; sequence = d.committed_sequence;
    }
    let decoded = validate_frame_tree(s,db,frame,id,sequence,tree_kind,tree_owner);
    if decoded.status != OK { return decoded.status; }
    let status = Visit(context,s.frames[frame].bytes[..],decoded.header);
    if reuse && status == OK && decoded.header.type_id == gs_page::LEAF {
        leaf = LeafView { true,db,d.view_generation,frame,decoded.header };
    }
    return status;
}
fn read(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, output: u8[:], scan: bool = false) -> i32 {
    if output.len != 4096 { return MISUSE; }
    var copy = Copy { output: output };
    return with_page(s,b,db,id,scan,copy,copy_page);
}
struct HeaderRead { header: gs_page::Header = gs_page::Header {} }
fn copy_header(read: HeaderRead&, bytes: const u8[:], header: gs_page::Header) -> i32 {
    read.header = header; return OK;
}
fn page_header(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, scan: bool = false) -> gs_page::DecodedHeader {
    var read = HeaderRead {};
    let status = with_page(s,b,db,id,scan,read,copy_header);
    return gs_page::DecodedHeader { status: status, header: read.header };
}
fn begin(s: Store&, b: gs_memory::Broker&, db: i64) -> i32 {
    if !valid(s,db) || s.databases[db].active || gs_memory::connection_index(b,s.databases[db].owner) < 0 { return MISUSE; }
    if s.databases[db].readonly { return 1008; }
    if s.databases[db].cleanup_pending { return BUSY; }
    s.databases[db].active = true; return OK;
}
fn begin_statement(s: Store&, b: gs_memory::Broker&, db: i64) -> i32 {
    if !valid(s, db) { return MISUSE; }
    let d .= s.databases[db];
    if !d.active || d.statement || d.frozen { return MISUSE; }
    if d.epoch == MAX_U64 { return LIMIT; }
    d.epoch += 1; d.statement = true; d.statement_undo = d.undo; return OK;
}
// Every non-fresh caller replaces all 4096 bytes synchronously. Undo retains
// the old overlay by link; copying an old page only to overwrite it is needless.
fn writable(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, fresh: bool) -> Result {
    if !valid(s,db) || id == 0 || id >= MAX_PAGES { return Result { status: MISUSE }; }
    let d .= s.databases[db];
    if d.cleanup_pending { return Result { status: BUSY }; }
    if !d.statement || d.frozen || d.readonly { return Result { status: MISUSE }; }
    if d.view_generation == MAX_U64 { return Result { status: LIMIT }; }
    let entry = ensure_page(s,b,db,id); if entry.status != OK { return entry; }
    let slot = entry.index; let old = s.pages[slot].overlay;
    if id == 1 { d.overlay_state_frame = -1; }
    if old >= 0 && s.frames[old].epoch == d.epoch {
        invalidate_view(s,db);
        s.frames[old].valid = false; s.frames[old].tree_validated = false;
        if fresh { for &byte in s.frames[old].bytes { byte = 0; } }
        return Result { index: old };
    }
    let prior_capacity = s.frames.len;
    let frame = acquire(s,b,db,false); if frame.status != OK { return frame; }
    let index = frame.index;
    if fresh && index < prior_capacity { for &byte in s.frames[index].bytes { byte = 0; } }
    // Fresh allocations expose a common header before their final tree image,
    // so their unused body is explicitly zeroed above.
    invalidate_view(s,db);
    if !s.pages[slot].dirty {
        s.pages[slot].dirty = true; s.pages[slot].dirty_next = d.dirty_head; s.pages[slot].dirty_previous = -1;
        if d.dirty_head >= 0 { s.pages[d.dirty_head].dirty_previous = slot; }
        d.dirty_head = slot;
    }
    s.frames[index].prior = old; s.frames[index].slot = slot;
    s.frames[index].undo = d.undo; s.frames[index].epoch = d.epoch;
    d.undo = index; s.pages[slot].overlay = index;
    return frame;
}
fn write(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, bytes: const u8[:]) -> i32 {
    if bytes.len != 4096 { return MISUSE; }
    let st = state(s,b,db);
    if st.status != OK { return st.status; }
    if id >= st.state.page_count { return CORRUPT; }
    let checked = gs_page::validate_common_page(bytes, id, st.state.sequence);
    if checked.status != OK { return checked.status; }
    let frame = writable(s,b,db,id,false);
    if frame.status != OK { return frame.status; }
    s.frames[frame.index].bytes[..].move_from(bytes);
    s.frames[frame.index].valid = true; s.frames[frame.index].tree_validated = false;
    return OK;
}
// Internal B-tree write path: caller just produced and CRC-sealed a valid
// LEAF/INTERNAL page via gs_tree_page/gs_page. Avoids re-hashing 4096 bytes
// and re-validating every cell on the next tree access while keeping header
// checks intact and raw/integrity reads (kind == 0) fully CRC-authenticated.
fn write_tree(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, bytes: const u8[:]) -> i32 {
    if bytes.len != 4096 { return MISUSE; }
    let st = state(s,b,db);
    if st.status != OK { return st.status; }
    if id >= st.state.page_count { return CORRUPT; }
    if bytes[0] != 'G' || bytes[1] != 'S' || bytes[2] != 'P' || bytes[3] != 'G' { return CORRUPT; }
    let checked = gs_page::decode_checksummed_header(bytes, id, st.state.sequence);
    if checked.status != OK { return checked.status; }
    if checked.header.type_id != gs_page::LEAF && checked.header.type_id != gs_page::INTERNAL { return CORRUPT; }
    let frame = writable(s,b,db,id,false);
    if frame.status != OK { return frame.status; }
    s.frames[frame.index].bytes[..].move_from(bytes);
    s.frames[frame.index].valid = true; s.frames[frame.index].tree_validated = true;
    return OK;
}
fn put_state(s: Store&, b: gs_memory::Broker&, db: i64, st: const gs_format::State&) -> i32 {
    if !gs_format::valid_state(st) { return CORRUPT; }
    let frame = writable(s,b,db,1,false);
    if frame.status != OK { return frame.status; }
    let encoded = gs_format::encode_state(s.frames[frame.index].bytes,st);
    if encoded == OK {
        s.databases[db].overlay_state = st;
        s.databases[db].overlay_state_frame = frame.index;
    }
    return encoded;
}
fn undo_to(s: Store&, db: i64, mark: i64) {
    while s.databases[db].undo != mark {
        let index = s.databases[db].undo;
        let slot = s.frames[index].slot;
        s.pages[slot].overlay = s.frames[index].prior;
        if s.pages[slot].overlay < 0 {
            let previous = s.pages[slot].dirty_previous; let next = s.pages[slot].dirty_next;
            if previous >= 0 { s.pages[previous].dirty_next = next; } else { s.databases[db].dirty_head = next; }
            if next >= 0 { s.pages[next].dirty_previous = previous; }
            s.pages[slot].dirty = false; s.pages[slot].dirty_next = -1; s.pages[slot].dirty_previous = -1;
        }
        s.databases[db].undo = s.frames[index].undo;
        recycle(s, db, index);
    }
}
fn discard_history(s: Store&, db: i64) {
    var cutoff = s.databases[db].undo;
    var oldest = s.databases[db].marks;
    if oldest >= 0 {
        while s.marks[oldest].previous >= 0 { oldest = s.marks[oldest].previous; }
        cutoff = s.marks[oldest].undo;
    }
    if cutoff < 0 { return; }
    // Mark history older than the earliest surviving savepoint. A frame still
    // visible now, or referenced as the baseline of retained undo, stays alive.
    var index = cutoff;
    while index >= 0 {
        s.frames[index].collecting = true;
        s.frames[index].needed = s.pages[s.frames[index].slot].overlay == index;
        index = s.frames[index].undo;
    }
    index = s.databases[db].undo; var last: i64 = -1;
    while index != cutoff {
        let prior = s.frames[index].prior;
        if prior >= 0 && s.frames[prior].collecting { s.frames[prior].needed = true; }
        last = index; index = s.frames[index].undo;
    }
    if last >= 0 { s.frames[last].undo = -1; } else { s.databases[db].undo = -1; }
    var mark = s.databases[db].marks;
    while mark >= 0 {
        if s.marks[mark].undo == cutoff { s.marks[mark].undo = -1; }
        mark = s.marks[mark].previous;
    }
    index = cutoff;
    while index >= 0 {
        let next = s.frames[index].undo; let prior = s.frames[index].prior;
        // Prior outside the collected chain is a superseded baseline left by
        // an earlier collection. No retained version can reference it now.
        if prior >= 0 && !s.frames[prior].collecting { recycle(s, db, prior); }
        s.frames[index].collecting = false;
        if !s.frames[index].needed { recycle(s, db, index); }
        else { s.frames[index].prior = -1; s.frames[index].undo = -1; }
        index = next;
    }
}
fn rollback_statement(s: Store&, b: gs_memory::Broker&, db: i64) -> i32 {
    if !valid(s, db) || !s.databases[db].statement || s.databases[db].frozen { return MISUSE; }
    undo_to(s, db, s.databases[db].statement_undo);
    invalidate_view(s,db);
    s.databases[db].statement = false; return OK;
}
fn commit_statement(s: Store&, b: gs_memory::Broker&, db: i64) -> i32 {
    if !valid(s, db) || !s.databases[db].statement { return MISUSE; }
    s.databases[db].statement = false; discard_history(s, db); return OK;
}
fn savepoint(s: Store&, b: gs_memory::Broker&, db: i64, name: u64) -> i32 {
    if !valid(s, db) || !s.databases[db].active || s.databases[db].statement || s.databases[db].frozen { return MISUSE; }
    let d .= s.databases[db];
    var index = d.free_marks;
    if index >= 0 { d.free_marks = s.marks[index].next; }
    else {
        let status = charge(s,b,db,gs_memory::DIRTY,MARK_CHARGE); if status != OK { return status; }
        index = s.marks.len; s.marks.push(Mark {});
    }
    s.marks[index] = Mark { name: name, undo: d.undo, previous: d.marks };
    d.marks = index; return OK;
}
fn find_mark(s: Store&, db: i64, name: u64) -> i64 {
    var index = s.databases[db].marks;
    while index >= 0 { if s.marks[index].name == name { return index; } index = s.marks[index].previous; }
    return -1;
}
fn remove_marks(s: Store&, db: i64, until: i64) {
    while s.databases[db].marks != until {
        let index = s.databases[db].marks;
        s.databases[db].marks = s.marks[index].previous;
        s.marks[index].next = s.databases[db].free_marks; s.databases[db].free_marks = index;
    }
}
fn rollback_to(s: Store&, b: gs_memory::Broker&, db: i64, name: u64) -> i32 {
    if !valid(s, db) || !s.databases[db].active || s.databases[db].statement || s.databases[db].frozen { return MISUSE; }
    let mark = find_mark(s, db, name); if mark < 0 { return MISUSE; }
    undo_to(s, db, s.marks[mark].undo); remove_marks(s, db, mark);
    invalidate_view(s,db); return OK;
}
fn release(s: Store&, b: gs_memory::Broker&, db: i64, name: u64) -> i32 {
    if !valid(s, db) || !s.databases[db].active || s.databases[db].statement || s.databases[db].frozen { return MISUSE; }
    let mark = find_mark(s, db, name); if mark < 0 { return MISUSE; }
    remove_marks(s, db, s.marks[mark].previous); discard_history(s, db); return OK;
}
fn rollback(s: Store&, b: gs_memory::Broker&, db: i64) -> i32 {
    if !valid(s, db) || !s.databases[db].active { return MISUSE; }
    // Current frames may no longer be in history after successful statements.
    undo_to(s, db, -1);
    var slot = s.databases[db].dirty_head;
    while slot >= 0 {
        if s.pages[slot].overlay >= 0 { recycle(s,db,s.pages[slot].overlay); s.pages[slot].overlay = -1; }
        let next = s.pages[slot].dirty_next; s.pages[slot].dirty = false;
        s.pages[slot].dirty_next = -1; s.pages[slot].dirty_previous = -1; slot = next;
    }
    s.databases[db].dirty_head = -1;
    if s.databases[db].native { clear_native_directory(s,db); }
    remove_marks(s, db, -1);
    invalidate_view(s,db);
    s.databases[db].active = false; s.databases[db].statement = false; s.databases[db].frozen = false; return OK;
}
// Free-list trunks use the exact format-1 sorted u64 directory (§15).
fn validate_free_trunk(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, st: const gs_format::State&, bytes: u8[:]) -> gs_page::DecodedHeader {
    let status = read(s,b,db,id,bytes);
    if status != OK { return gs_page::DecodedHeader { status: status }; }
    let decoded = gs_page::validate_common_page(bytes,id,st.sequence);
    if decoded.status != OK { return decoded; }
    let h = decoded.header;
    if h.type_id != gs_page::FREE_TRUNK ||
       (h.auxiliary_zero != gs_page::NULL_PAGE && (h.auxiliary_zero >= st.page_count || h.auxiliary_zero == st.catalog_root)) {
        return gs_page::DecodedHeader { status: CORRUPT };
    }
    var previous: u64 = 0;
    for i in h.item_count {
        let entry = gs_page::read_u64(bytes,64 + 8 * i);
        if entry < 2 || entry <= previous || entry >= st.page_count || entry == id ||
           entry == st.catalog_root || entry == h.auxiliary_zero {
            return gs_page::DecodedHeader { status: CORRUPT };
        }
        previous = entry;
    }
    if !gs_format::zero(bytes[64 + 8 * h.item_count..]) { return gs_page::DecodedHeader { status: CORRUPT }; }
    return decoded;
}
fn allocate(s: Store&, b: gs_memory::Broker&, db: i64) -> PageResult {
    let decoded = state(s,b,db); if decoded.status != OK { return PageResult { status: decoded.status }; }
    var st = decoded.state; var id = st.page_count;
    var trunk: u8[4096] = [0;4096];
    if st.free_head != gs_page::NULL_PAGE {
        id = st.free_head;
        let header = validate_free_trunk(s,b,db,id,st,trunk);
        if header.status != OK { return PageResult { status: header.status }; }
        var h = header.header;
        if h.item_count == 0 { st.free_head = h.auxiliary_zero; }
        else {
            id = gs_page::read_u64(trunk, 64 + 8 * (h.item_count - 1));
            var destination: u8[4096] = [0;4096];
            let status = read(s,b,db,id,destination);
            if status != OK { return PageResult { status: status }; }
            let free = gs_page::validate_common_page(destination,id,st.sequence);
            if free.status != OK || free.header.type_id != gs_page::FREE || !gs_format::zero(destination[64..]) {
                return PageResult { status: CORRUPT };
            }
            h.item_count -= 1; gs_page::write_u64(trunk, 64 + 8 * h.item_count, 0);
            gs_page::encode_common_header(trunk, h);
            let status = write(s,b,db,st.free_head,trunk); if status != OK { return PageResult { status: status }; }
        }
    } else {
        if id >= MAX_PAGES { return PageResult { status: LIMIT }; }
        st.page_count += 1;
    }
    let target = writable(s,b,db,id,true); if target.status != OK { return PageResult { status: target.status }; }
    let status = put_state(s,b,db,st); if status != OK { return PageResult { status: status }; }
    let header = gs_page::Header { page_id: id, sequence: st.sequence };
    gs_page::encode_common_header(s.frames[target.index].bytes, header);
    return PageResult { page_id: id };
}
fn free_page(s: Store&, b: gs_memory::Broker&, db: i64, id: u64) -> i32 {
    let decoded = state(s,b,db); if decoded.status != OK { return decoded.status; }
    var st = decoded.state;
    if id < 2 || id >= st.page_count || id == st.catalog_root { return MISUSE; }
    let existing = page_header(s,b,db,id,true);
    if existing.status != OK { return existing.status; }
    if existing.header.type_id == gs_page::FREE || existing.header.type_id == gs_page::FREE_TRUNK { return CORRUPT; }
    var bytes: u8[4096] = [0;4096];
    var trunk: u8[4096] = [0;4096];
    var append = false; var h = gs_page::Header {};
    if st.free_head != gs_page::NULL_PAGE {
        let decoded = validate_free_trunk(s,b,db,st.free_head,st,trunk);
        if decoded.status != OK { return decoded.status; }
        h = decoded.header; append = h.item_count < 504;
        for i in h.item_count { if gs_page::read_u64(trunk,64 + 8 * i) == id { return CORRUPT; } }
    }
    var free_header = gs_page::Header { page_id: id, sequence: st.sequence };
    if append {
        var position: i64 = h.item_count;
        while position > 0 && gs_page::read_u64(trunk, 64 + 8 * (position - 1)) > id {
            gs_page::write_u64(trunk, 64 + 8 * position, gs_page::read_u64(trunk, 64 + 8 * (position - 1))); position -= 1;
        }
        gs_page::write_u64(trunk, 64 + 8 * position, id); h.item_count += 1;
        gs_page::encode_common_header(trunk, h);
        let status = write(s,b,db,st.free_head,trunk); if status != OK { return status; }
    } else {
        free_header.type_id = gs_page::FREE_TRUNK;
        free_header.auxiliary_zero = st.free_head;
        st.free_head = id;
    }
    gs_page::encode_common_header(bytes, free_header);
    let written = write(s,b,db,id,bytes); if written != OK { return written; }
    return put_state(s,b,db,st);
}
// Bottom-up intrusive list mergesort: O(dirty slots log dirty slots),
// O(1) scratch, no copied page payload or capacity growth.
// https://www.chiark.greenend.org.uk/~sgtatham/algorithms/listsort.html
fn sort_pages(s: Store&, db: i64) -> i32 {
    let d .= s.databases[db]; var width: i64 = 1; var head = d.dirty_head; var status: i32 = OK;
    var loader = Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    loop {
        var left = head; var tail: i64 = -1; var output: i64 = -1; var merges: i64 = 0;
        while left >= 0 {
            merges += 1; var right = left; var left_count: i64 = 0;
            for i in width {
                if right < 0 { break; }
                if status == OK && !gs_work::spend(d.work,loader,1,poll_loader) { status = d.work.status; }
                left_count += 1; right = s.pages[right].dirty_next;
            }
            var right_count = width;
            while left_count > 0 || (right_count > 0 && right >= 0) {
                if status == OK && !gs_work::spend(d.work,loader,1,poll_loader) { status = d.work.status; }
                var selected: i64 = -1;
                if left_count == 0 { selected = right; right = s.pages[right].dirty_next; right_count -= 1; }
                else if right_count == 0 || right < 0 || s.pages[left].page_id <= s.pages[right].page_id {
                    selected = left; left = s.pages[left].dirty_next; left_count -= 1;
                } else { selected = right; right = s.pages[right].dirty_next; right_count -= 1; }
                if tail >= 0 { s.pages[tail].dirty_next = selected; } else { output = selected; }
                s.pages[selected].dirty_previous = tail;
                tail = selected;
            }
            left = right;
        }
        if tail >= 0 { s.pages[tail].dirty_next = -1; }
        head = output;
        d.dirty_head = head;
        if status != OK || merges <= 1 { return status; }
        width *= 2;
    }
}
// Freeze reserves private committed destinations and final state before changing
// sequence bytes. Native publication needs no resident committed destinations.
fn seal_frozen(s: Store&, db: i64, frame: i64) -> i32 {
    let d .= s.databases[db];
    var loader = Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    let crc, status = gs_page::crc32c_update_metered(0xffffffff,s.frames[frame].bytes,32,d.work,loader,poll_loader);
    if status != OK { return status; }
    return gs_page::write_u32(s.frames[frame].bytes,32,crc ^ 0xffffffff);
}
fn freeze(s: Store&, b: gs_memory::Broker&, db: i64) -> i32 {
    if !valid(s,db) || !s.databases[db].active || s.databases[db].statement || s.databases[db].frozen { return MISUSE; }
    let decoded = state(s,b,db); if decoded.status != OK { return decoded.status; }
    if decoded.state.sequence == MAX_U64 { return LIMIT; }
    if s.databases[db].native && s.cache_index[s.databases[db].cache].control.pin_count != 0 { return BUSY; }
    if !s.databases[db].native {
        var slot = s.databases[db].dirty_head;
        while slot >= 0 {
            if !poll_operation(s,db) || !spend(s,db,1) { return s.databases[db].work.status; }
            if s.pages[slot].overlay >= 0 && s.pages[slot].committed < 0 {
                let frame = acquire(s,b,db,true); if frame.status != OK { return frame.status; }
                s.pages[slot].committed = frame.index;
            }
            slot = s.pages[slot].dirty_next;
        }
    }
    let started = begin_statement(s,b,db); if started != OK { return started; }
    var st = decoded.state; st.sequence += 1;
    let written = put_state(s,b,db,st);
    if written != OK { rollback_statement(s,b,db); return written; }
    s.databases[db].statement = false;
    var slot = s.databases[db].dirty_head; var sealed: i32 = OK;
    while slot >= 0 {
        let index = s.pages[slot].overlay;
        // put_state already encoded/sealed page one at the final sequence.
        if index >= 0 && s.pages[slot].page_id != 1 {
            s.frames[index].frozen_sequence = gs_page::read_u64(s.frames[index].bytes,24); s.frames[index].sequenced = true;
            gs_page::write_u64(s.frames[index].bytes,24,st.sequence);
            sealed = seal_frozen(s,db,index); if sealed != OK { break; }
        }
        slot = s.pages[slot].dirty_next;
    }
    s.databases[db].frozen = true;
    if sealed != OK { let restored = thaw(s,b,db); return if restored != OK { restored } else { sealed }; }
    let sorted = sort_pages(s,db);
    if sorted != OK { let restored = thaw(s,b,db); return if restored != OK { restored } else { sorted }; }
    s.databases[db].frozen_cursor = s.databases[db].dirty_head; s.databases[db].frozen_first = 0;
    return OK;
}
fn thaw(s: Store&, b: gs_memory::Broker&, db: i64) -> i32 {
    if !valid(s,db) || !s.databases[db].frozen { return MISUSE; }
    var slot = s.databases[db].dirty_head;
    while slot >= 0 {
        let frame = s.pages[slot].overlay;
        if frame >= 0 && s.frames[frame].sequenced {
            if s.pages[slot].page_id >= 2 {
                gs_page::write_u64(s.frames[frame].bytes,24,s.frames[frame].frozen_sequence);
                gs_page::seal_page(s.frames[frame].bytes);
            }
            s.frames[frame].sequenced = false;
        }
        slot = s.pages[slot].dirty_next;
    }
    undo_to(s,db,s.databases[db].statement_undo); invalidate_view(s,db);
    s.databases[db].frozen = false; return OK;
}
// Inclusive seek; sequential calls and every recovery replay visit O(dirty slots)
// total, not O(PageId) or O(changed²). No evictable frame index is exposed.
fn copy_frozen(s: Store&, db: i64, first: u64, output: u8[:], metered: bool) -> PageResult {
    if output.len != 4096 || !valid(s,db) || !s.databases[db].frozen { return PageResult { status: MISUSE }; }
    let d .= s.databases[db];
    if first <= d.frozen_first { d.frozen_cursor = d.dirty_head; }
    d.frozen_first = first;
    var slot = d.frozen_cursor;
    while slot >= 0 {
        if metered && !spend(s,db,1) { return PageResult { status: d.work.status }; }
        if s.pages[slot].page_id >= first && s.pages[slot].overlay >= 0 {
            output.move_from(s.frames[s.pages[slot].overlay].bytes[..]);
            d.frozen_cursor = slot; return PageResult { page_id: s.pages[slot].page_id };
        }
        slot = s.pages[slot].dirty_next;
    }
    d.frozen_cursor = -1; return PageResult {};
}
fn frozen_image(s: Store&, b: gs_memory::Broker&, db: i64, first: u64, output: u8[:]) -> PageResult {
    return copy_frozen(s,db,first,output,true);
}
fn before_image(s: Store&, b: gs_memory::Broker&, db: i64, id: u64, output: u8[:]) -> i32 {
    return committed_read(s,b,db,id,output,false);
}
fn clear_native_directory(s: Store&, db: i64) {
    let d .= s.databases[db]; var slot = d.head;
    while slot >= 0 {
        let next = s.pages[slot].next;
        s.pages[slot] = Page { free_next: d.free_pages }; d.free_pages = slot; slot = next;
    }
    d.head = -1; d.dirty_head = -1; d.page_count = 0;
    for i in d.bucket_count { s.buckets[d.bucket_base + i] = -1; }
}
fn publish_images(s: Store&, b: gs_memory::Broker&, db: i64, durable: bool) -> i32 {
    if !valid(s,db) || !s.databases[db].frozen || (s.databases[db].native && !durable) { return MISUSE; }
    let final .= s.databases[db].overlay_state;
    remove_marks(s,db,-1); discard_history(s,db); invalidate_view(s,db);
    var slot = s.databases[db].dirty_head;
    while slot >= 0 {
        if s.pages[slot].overlay >= 0 {
            let overlay = s.pages[slot].overlay;
            if s.databases[db].native { recycle(s,db,overlay); }
            else {
                let committed = s.pages[slot].committed;
                s.pages[slot].committed = overlay; recycle(s,db,committed);
            }
            s.pages[slot].overlay = -1;
        }
        let next = s.pages[slot].dirty_next; s.pages[slot].dirty = false;
        s.pages[slot].dirty_next = -1; s.pages[slot].dirty_previous = -1; slot = next;
    }
    s.databases[db].dirty_head = -1;
    s.databases[db].committed_count = final.page_count;
    s.databases[db].committed_sequence = final.sequence;
    s.databases[db].committed_state = final;
    s.databases[db].overlay_state_frame = -1;
    if s.databases[db].native { clear_native_directory(s,db); }
    s.databases[db].active = false; s.databases[db].statement = false; s.databases[db].frozen = false;
    return OK;
}
fn publish(s: Store&, b: gs_memory::Broker&, db: i64) -> i32 {
    return publish_images(s,b,db,false);
}
fn commit(s: Store&, b: gs_memory::Broker&, db: i64) -> i32 {
    if !valid(s,db) || s.databases[db].native { return MISUSE; }
    let status = freeze(s,b,db); if status != OK { return status; } return publish(s,b,db);
}
struct OpenResult { status: i32 = OK, index: i64 = -1, recovery: gs_recovery::Result = gs_recovery::Result {}, cleanup_status: i32 = OK }
// The lifetime namespace/inode locks, alias registry, handles and journal-name
// ownership belong to the connection, not the pager. Its Context MUST keep them
// alive through close/recovery. This operation performs bounded validation only:
// identity, recovery state, state page and catalog root, never a whole-file load.
// Native cache identities are issued by the runtime, unique across live Stores.
struct UnpublishedImage {
    file: u64, uuid: u8[16], sequence: u64, bytes: u64, contract: gs_format::Contract
}
fn attachment_capacity(s: Store&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    clean_frames: i64, pin_capacity: i64, dirty_limit: u64, cache_identity: u64,
    work: const gs_work::Meter&, polling: const gs_polling::Native&, io: const gs_native::IOBudget&) -> gs_page_cache::Capacity {
    if s.retired || gs_memory::connection_index(b,owner) < 0 || cache_identity == 0 { return gs_page_cache::Capacity { status: MISUSE }; }
    if dirty_limit < 4 * FRAME_CHARGE || dirty_limit > gs_memory::MAX_LIMIT { return gs_page_cache::Capacity { status: LIMIT }; }
    let shape = gs_page_cache::capacity(clean_frames,pin_capacity);
    if shape.status != OK { return shape; }
    if work.interval < 1 || work.interval > 1024 || io.cancel_token != polling.token { return gs_page_cache::Capacity { status: MISUSE }; }
    return shape;
}
// PDF §§23–24: only for an unpublished temporary image whose owner pins the
// immutable fd through pager close. No journal namespace or publication exists.
// Three header reads plus bounded CLOCK storage: O(cache capacity) setup space
// and work, independent of image length; subsequent reads share the native pager.
// The caller retains fd/lock/name ownership, including every failed attachment.
fn attach_unpublished_native<A>(s: Store&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, image: const UnpublishedImage&, clean_frames: i64, pin_capacity: i64,
    dirty_limit: u64, cache_identity: u64, key0: u64, key1: u64,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> OpenResult {
    let shape = attachment_capacity(s,b,owner,clean_frames,pin_capacity,dirty_limit,cache_identity,work,polling,io);
    if shape.status != OK { return OpenResult { status: shape.status }; }
    if image.file == 0 { return OpenResult { status: MISUSE }; }
    var native_status: i32 = 0; var native_error = gs_native::Error {};
    var loader = Loader { file: image.file, budget: io, polling: polling, native_status: native_status, native_error: native_error };
    if !gs_work::spend(work,loader,1,poll_loader) { return OpenResult { status: work.status }; }
    var info = gs_native::FileInfo {}; var error = gs_native::Error {};
    let inspected = adapter.file_info(image.file,info,error);
    if inspected != OK {
        let failure = gs_recovery::failure(inspected,error,gs_recovery::VALIDATION);
        return OpenResult { status: failure.status, recovery: failure };
    }
    if info.link_count != 1 || info.size != image.bytes { return OpenResult { status: CORRUPT }; }
    let identity = gs_recovery::identity_file(adapter,image.file,image.uuid,image.contract);
    if identity.status != OK { return OpenResult { status: identity.status, recovery: identity }; }
    let recovered = gs_recovery::Result {};
    return attach_validated_native(s,b,owner,adapter,image.file,image.bytes,image.sequence,true,false,
        clean_frames,pin_capacity,dirty_limit,cache_identity,key0,key1,shape,work,polling,io,loader,recovered);
}
fn attach_native<A>(s: Store&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, context: gs_recovery::Context&, readonly: bool, clean_frames: i64,
    pin_capacity: i64, dirty_limit: u64, cache_identity: u64, key0: u64, key1: u64,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> OpenResult {
    let shape = attachment_capacity(s,b,owner,clean_frames,pin_capacity,dirty_limit,cache_identity,work,polling,io);
    if shape.status != OK { return OpenResult { status: shape.status }; }
    var native_status: i32 = 0; var native_error = gs_native::Error {};
    var loader = Loader { file: context.file, budget: io, polling: polling, native_status: native_status, native_error: native_error };
    if !gs_work::spend(work,loader,1,poll_loader) { return OpenResult { status: work.status }; }
    if !readonly {
        let supported = gs_recovery::qualified_directory(adapter,context.directory);
        if supported.status != OK { return OpenResult { status: supported.status, recovery: supported }; }
    }
    let recovered = gs_recovery::recover(adapter,context,!readonly);
    if recovered.status != OK { return OpenResult { status: recovered.status, recovery: recovered }; }
    return attach_validated_native(s,b,owner,adapter,context.file,context.original_bytes,context.original_sequence,readonly,
        context.cleanup_pending || context.cleanup_owned || context.pending_handle != 0,
        clean_frames,pin_capacity,dirty_limit,cache_identity,key0,key1,shape,work,polling,io,loader,recovered);
}
fn attach_validated_native<A>(s: Store&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    adapter: A&, file: u64, database_bytes: u64, sequence: u64, readonly: bool, cleanup_pending: bool,
    clean_frames: i64, pin_capacity: i64, dirty_limit: u64, cache_identity: u64, key0: u64, key1: u64,
    shape: const gs_page_cache::Capacity&, work: gs_work::Meter&, polling: gs_polling::Native&,
    io: gs_native::IOBudget&, loader: Loader&, recovered: const gs_recovery::Result&) -> OpenResult {
    var bytes: u8[4096] = [0;4096];
    let loaded = gs_recovery::read_exact(adapter,file,bytes,4096,gs_recovery::VALIDATION);
    if loaded.status != OK { return OpenResult { status: loaded.status, recovery: loaded }; }
    let decoded = gs_format::decode_state(bytes,database_bytes);
    if decoded.status != OK { return OpenResult { status: decoded.status }; }
    if decoded.state.sequence != sequence { return OpenResult { status: CORRUPT }; }
    let root_read = gs_recovery::read_exact(adapter,file,bytes,decoded.state.catalog_root * 4096,gs_recovery::VALIDATION);
    if root_read.status != OK { return OpenResult { status: root_read.status, recovery: root_read }; }
    let root = gs_tree_page::validate_page(bytes,decoded.state.catalog_root,decoded.state.sequence,gs_page::TREE_CATALOG,1);
    if root.status != OK { return OpenResult { status: root.status }; }
    var db: i64 = -1; var cache_status: i32 = OK;
    for i in s.databases.len {
        if !gs_work::spend(work,loader,1,poll_loader) { return OpenResult { status: work.status }; }
        let d .= s.databases[i];
        if d.closed && d.native && d.owner.broker == owner.broker && d.owner.index == owner.index &&
            d.dirty_retained <= dirty_limit && s.cache_index[d.cache].control.frame_count >= clean_frames &&
            s.cache_index[d.cache].control.pin_capacity >= pin_capacity { db = i; break; }
    }
    if db >= 0 {
        let d .= s.databases[db];
        let dirty = gs_memory::reuse_live(b,owner,gs_memory::DIRTY,d.dirty_retained);
        if dirty != OK { return OpenResult { status: dirty }; }
        let metadata = gs_memory::reuse_live(b,owner,gs_memory::METADATA,d.metadata_retained);
        if metadata != OK {
            let cleanup = gs_memory::release_live(b,owner,gs_memory::DIRTY,d.dirty_retained);
            return OpenResult { status: metadata, cleanup_status: cleanup };
        }
        let reused = gs_page_cache::reuse_storage_metered(s.cache_index[d.cache],b,owner,cache_identity,key0,key1,work,loader,poll_loader);
        cache_status = reused.status;
        if reused.status != OK && s.cache_index[d.cache].control.closed {
            let dirty_cleanup = gs_memory::release_live(b,owner,gs_memory::DIRTY,d.dirty_retained);
            let metadata_cleanup = gs_memory::release_live(b,owner,gs_memory::METADATA,d.metadata_retained);
            return OpenResult { status: reused.status, cleanup_status: if dirty_cleanup != OK { dirty_cleanup } else { metadata_cleanup } };
        }
        d.owner = owner; d.closed = false; d.retired = false;
    } else {
        var metadata = gs_memory::reserve(b,owner,gs_memory::METADATA,DATABASE_CHARGE,DATABASE_CHARGE);
        if metadata.status != OK { return OpenResult { status: metadata.status }; }
        var control = gs_page_cache::Control {};
        let admitted = gs_page_cache::admit(control,b,owner,cache_identity,clean_frames,pin_capacity,key0,key1);
        if admitted.status != OK {
            let cleanup = gs_memory::release_reservation(b,metadata.handle);
            return OpenResult { status: admitted.status, cleanup_status: cleanup };
        }
        let committed = gs_memory::commit(b,metadata.handle);
        if committed != OK {
            let clean = gs_host::release(b,control.lease);
            let pending = gs_memory::release_reservation(b,metadata.handle);
            return OpenResult { status: committed, cleanup_status: if clean != OK { clean } else { pending } };
        }
        let cache = s.cache_index.len;
        let storage: gs_page_cache::Storage& = s.caches.push(gs_page_cache::create_storage_metered(control,clean_frames,pin_capacity,shape.slots,work,loader,poll_loader));
        s.cache_index.push(storage);
        db = s.databases.len;
        s.databases.push(Database { owner: owner, metadata_retained: DATABASE_CHARGE, cache: cache, native: true });
    }
    let d .= s.databases[db];
    d.file = file; d.readonly = readonly; d.dirty_limit = dirty_limit;
    d.committed_count = decoded.state.page_count; d.committed_sequence = decoded.state.sequence;
    d.committed_state = decoded.state;
    d.overlay_state_frame = -1;
    d.key0 = key0; d.key1 = key1; d.budget = io;
    d.work = work; d.epoch = 0; d.polling = polling;
    d.cleanup_pending = cleanup_pending;
    if cache_status != OK || work.status != OK {
        let closed = close(s,b,db);
        return OpenResult { status: if cache_status != OK { cache_status } else { work.status }, index: db, recovery: recovered, cleanup_status: closed };
    }
    return OpenResult { index: db, recovery: recovered };
}
struct Operation {
    status: i32 = OK,
    work: gs_work::Meter = gs_work::Meter { remaining: MAX_U64 },
    polling: gs_polling::Native = gs_polling::Native {}, io: gs_native::IOBudget = gs_native::IOBudget {}
}
// Copy fixed operation state in/out; no external callback or owner reference is
// retained. The adapter and CPU kernels share token generation, deadline and
// remaining work. Cleanup/publication never acquires fresh operation budget.
fn set_operation(s: Store&, db: i64, work: const gs_work::Meter&, polling: const gs_polling::Native&, io: const gs_native::IOBudget&) -> i32 {
    if !valid(s,db) || work.interval < 1 || work.interval > 1024 || io.cancel_token != polling.token { return MISUSE; }
    s.databases[db].work = work; s.databases[db].polling = polling; s.databases[db].budget = io; return OK;
}
fn operation(s: Store&, db: i64) -> Operation {
    if db < 0 || db >= s.databases.len { return Operation { status: MISUSE }; }
    let d .= s.databases[db];
    return Operation { work: d.work, polling: d.polling, io: d.budget };
}
struct FrozenSource { store: Store&, db: i64 }
fn source_image(source: FrozenSource&, first: u64, output: u8[:]) -> gs_recovery::SourceResult {
    let image = copy_frozen(source.store,source.db,first,output,false);
    return gs_recovery::SourceResult { status: image.status, page_id: image.page_id };
}
fn abandon_unpublished(s: Store&, b: gs_memory::Broker&, db: i64, context: gs_recovery::Context&, result: gs_recovery::Result&) {
    var cleaned: i32 = OK;
    if context.explicit_transaction {
        if s.databases[db].frozen { cleaned = thaw(s,b,db); }
        result.effect = gs_recovery::TRANSACTION_OPEN;
    } else {
        cleaned = rollback(s,b,db); result.effect = gs_recovery::TRANSACTION_ROLLED_BACK;
    }
    if cleaned != OK {
        gs_recovery::secondary(result,cleaned,gs_native::Error {});
        gs_recovery::retire(context,result,gs_recovery::RETIRED); s.databases[db].retired = true;
    }
}
// One real durable path: no O(changed pages) borrowed write-array and no native
// write outside recovery's sealed rollback-journal/marker protocol (§18).
fn commit_native<A>(s: Store&, b: gs_memory::Broker&, db: i64, adapter: A&, context: gs_recovery::Context&,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> gs_recovery::Result {
    if !valid(s,db) || !s.databases[db].native || !s.databases[db].active ||
        s.databases[db].statement || s.databases[db].frozen { return gs_recovery::Result { status: MISUSE }; }
    let d .= s.databases[db];
    let configured = set_operation(s,db,work,polling,io);
    if configured != OK { return gs_recovery::Result { status: configured }; }
    if d.readonly { return gs_recovery::Result { status: 1008 }; }
    if context.retired {
        d.retired = true;
        return gs_recovery::Result { status: gs_recovery::RECOVERY_REQUIRED, effect: gs_recovery::RETIRED, recovery_required: true };
    }
    if context.file != d.file || context.original_bytes != d.committed_count * 4096 ||
        context.original_sequence != d.committed_sequence || !context.locks_held ||
        context.cleanup_pending || context.cleanup_owned || context.pending_handle != 0 {
        var failed = gs_recovery::Result { status: MISUSE };
        abandon_unpublished(s,b,db,context,failed); return failed;
    }
    let status = freeze(s,b,db);
    work = d.work; polling = d.polling; io = d.budget;
    if status != OK {
        var failed = gs_recovery::Result { status: status, native_status: d.native_status, error: d.native_error };
        abandon_unpublished(s,b,db,context,failed); return failed;
    }
    let final_bytes = d.overlay_state.page_count * 4096;
    // Invalidate just the changed pages before durable I/O. Frozen-source
    // callbacks never load clean pages, so publication cannot leave stale hits.
    let cache = gs_page_cache::view(s.cache_index[d.cache]); var slot = d.dirty_head;
    var loader = Loader { file: d.file, budget: d.budget, polling: d.polling, native_status: d.native_status, native_error: d.native_error };
    while slot >= 0 {
        if s.pages[slot].overlay >= 0 {
            let invalidated = gs_page_cache::invalidate_metered(cache,b,s.pages[slot].page_id,d.work,loader,poll_loader);
            if invalidated != OK {
                var failed = gs_recovery::Result { status: invalidated, native_status: d.native_status, error: d.native_error };
                abandon_unpublished(s,b,db,context,failed);
                work = d.work; polling = d.polling; io = d.budget;
                return failed;
            }
        }
        slot = s.pages[slot].dirty_next;
    }
    work = d.work; polling = d.polling; io = d.budget;
    var source = FrozenSource { store: s, db: db };
    var result = gs_recovery::commit_source(adapter,context,source,final_bytes,source_image);
    d.work = work; d.polling = polling; d.budget = io;
    d.cleanup_pending = context.cleanup_pending || context.cleanup_owned || context.pending_handle != 0;
    if result.effect == gs_recovery::COMMITTED {
        let published = publish_images(s,b,db,true);
        if published != OK { result.status = published; gs_recovery::retire(context,result,gs_recovery::COMMITTED); d.retired = true; }
    } else if result.effect == gs_recovery::TRANSACTION_ROLLED_BACK {
        let rolled_back = rollback(s,b,db);
        if rolled_back != OK { result.secondary_status = rolled_back; gs_recovery::retire(context,result,gs_recovery::RETIRED); d.retired = true; }
    } else if context.retired || result.effect == gs_recovery::RETIRED || result.effect == gs_recovery::UNKNOWN { d.retired = true; }
    else { abandon_unpublished(s,b,db,context,result); }
    return result;
}
// Reads stay available while an acknowledged commit awaits journal retirement;
// a new write transaction remains BUSY until this explicit maintenance succeeds.
fn retry_cleanup<A>(s: Store&, b: gs_memory::Broker&, db: i64, adapter: A&, context: gs_recovery::Context&,
    work: gs_work::Meter&, polling: gs_polling::Native&, io: gs_native::IOBudget&) -> gs_recovery::Result {
    if s.retired || db < 0 || db >= s.databases.len { return gs_recovery::Result { status: MISUSE }; }
    let d .= s.databases[db];
    if !d.native || d.closed || context.file != d.file || gs_memory::connection_index(b,d.owner) < 0 ||
        (d.retired && !context.retired) || work.interval < 1 || work.interval > 1024 || io.cancel_token != polling.token {
        return gs_recovery::Result { status: MISUSE };
    }
    let result = gs_recovery::retry_cleanup(adapter,context);
    d.work = work; d.polling = polling; d.budget = io;
    d.cleanup_pending = context.cleanup_pending || context.cleanup_owned || context.pending_handle != 0;
    if context.retired { d.retired = true; }
    return result;
}
// Close drops logical ownership, not shared pool backing. Retained bytes remain
// charged and can be reactivated by the same broker account on the next open.
// It does not close connection-owned file/lock handles or remove recovery files.
fn close(s: Store&, b: gs_memory::Broker&, db: i64) -> i32 {
    if db < 0 || db >= s.databases.len || s.retired { return MISUSE; }
    let d .= s.databases[db]; if d.closed { return OK; }
    if d.native {
        let cache = gs_page_cache::view(s.cache_index[d.cache]);
        let closed = gs_page_cache::close(cache,b); if closed != OK { return closed; }
    }
    undo_to(s,db,-1); remove_marks(s,db,-1);
    var slot = d.head;
    while slot >= 0 {
        if s.pages[slot].overlay >= 0 { recycle(s,db,s.pages[slot].overlay); s.pages[slot].overlay = -1; }
        if s.pages[slot].committed >= 0 {
            let frame = s.pages[slot].committed; s.frames[frame].next = d.committed_free; d.committed_free = frame;
            s.pages[slot].committed = -1;
        }
        slot = s.pages[slot].next;
    }
    clear_native_directory(s,db);
    let memory = gs_memory::release_live(b,d.owner,gs_memory::PRIVATE_DB,d.memory_retained); if memory != OK { return memory; }
    let dirty = gs_memory::release_live(b,d.owner,gs_memory::DIRTY,d.dirty_retained); if dirty != OK { return dirty; }
    let metadata = gs_memory::release_live(b,d.owner,gs_memory::METADATA,d.metadata_retained); if metadata != OK { return metadata; }
    if d.native {
        let clean = gs_memory::release_live(b,d.owner,gs_memory::CLEAN,s.cache_index[d.cache].control.lease.capacity);
        if clean != OK { return clean; }
    }
    invalidate_view(s,db); d.closed = true; d.retired = true; d.active = false; d.statement = false; d.frozen = false;
    return OK;
}
struct Receipt {
    owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    memory: u64 = 0, dirty: u64 = 0, metadata: u64 = 0, clean: u64 = 0
}
struct Receipts { retired: bool = false, closed: bool = false, entries: Receipt[>..] = [] }
// Declare Receipts outside Store's owning scope. No references escape this
// allocation-free data teardown; numeric receipt capacity is in DATABASE_CHARGE.
fn retire(s: Store&, b: gs_memory::Broker&, receipts: Receipts&) -> i32 {
    if s.retired || receipts.closed { return MISUSE; }
    for db in s.databases.len {
        let closed = close(s,b,db); if closed != OK { return closed; }
    }
    for db in s.databases.len {
        let d .= s.databases[db];
        receipts.entries.push(Receipt { owner: gs_memory::RetainedOwner { broker: d.owner.broker, index: d.owner.index },
            memory: d.memory_retained, dirty: d.dirty_retained, metadata: d.metadata_retained,
            clean: if d.native { s.cache_index[d.cache].control.lease.capacity } else { 0 } });
    }
    s.retired = true; receipts.retired = true; return OK;
}
// Invoke ONLY after Store, its reference index and all cache views are dead.
fn finish_after_scope(receipts: Receipts&, b: gs_memory::Broker&) -> i32 {
    if !receipts.retired || receipts.closed { return MISUSE; }
    while receipts.entries.len != 0 {
        let r .= receipts.entries[receipts.entries.len - 1];
        if r.memory != 0 { let status = gs_memory::discard_retained_owner(b,r.owner,gs_memory::PRIVATE_DB,r.memory); if status != OK { return status; } r.memory = 0; }
        if r.dirty != 0 { let status = gs_memory::discard_retained_owner(b,r.owner,gs_memory::DIRTY,r.dirty); if status != OK { return status; } r.dirty = 0; }
        if r.metadata != 0 { let status = gs_memory::discard_retained_owner(b,r.owner,gs_memory::METADATA,r.metadata); if status != OK { return status; } r.metadata = 0; }
        if r.clean != 0 { let status = gs_memory::discard_retained_owner(b,r.owner,gs_memory::CLEAN,r.clean); if status != OK { return status; } r.clean = 0; }
        receipts.entries.pop();
    }
    receipts.closed = true; return OK;
}
struct Stats {
    status: i32 = OK,
    memory_live: u64 = 0, memory_retained: u64 = 0,
    dirty_live: u64 = 0, dirty_retained: u64 = 0
}
// Charged live/retained capacity, not process RSS. O(retained free slots).
fn stats(s: Store&, db: i64) -> Stats {
    if !valid(s, db) { return Stats { status: MISUSE }; }
    let d .= s.databases[db]; var free_capacity: u64 = 0; var frame = d.private_free;
    while frame >= 0 { free_capacity += FRAME_CHARGE; frame = s.frames[frame].next; }
    var mark = d.free_marks;
    while mark >= 0 { free_capacity += MARK_CHARGE; mark = s.marks[mark].next; }
    let directory = d.page_slots * SLOT_CHARGE + d.bucket_count as u64 * BUCKET_CHARGE;
    return Stats { memory_live: if d.native { 0 } else { DATABASE_CHARGE + directory + d.committed_count * FRAME_CHARGE },
        memory_retained: d.memory_retained, dirty_live: d.dirty_retained - free_capacity -
            (if d.native { (d.page_slots - d.page_count) * SLOT_CHARGE } else { 0 }), dirty_retained: d.dirty_retained };
}
