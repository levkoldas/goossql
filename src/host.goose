import binary;
import .host_native;
import .native_budget;
import .batch;
import .cast;
import .vector_pool;
import .bytes;
namespace gs_host;

// PDF §§8,20,22,24; transient setter semantics follow
// https://sqlite.org/c3ref/result_blob.html and provider ownership follows
// https://sqlite.org/vtab.html (one begin/end per acquired snapshot).
// Each registration owns ONE exact metadata region and native registration;
// each snapshot clones ONE registration and ONE snapshot slot. No schema,
// registration, or concurrent-snapshot tuning ceiling is imposed here.
// Dispatch/lookup O(registrations + arity), O(1) scratch. Metadata validation is
// O(columns² + names + arity) in native; dense decoding O(cells + TEXT bytes),
// O(columns + fixed cells + variable cells) explicitly admitted caller storage.
const OK: i32 = 0;
const ROW: i32 = 1;
const DONE: i32 = 2;
const NAME: i32 = 1003;
const TYPE: i32 = 1004;
const BUSY: i32 = 1007;
const CANCELLED: i32 = 1010;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
struct Activity { executions: u64 = 0, cursors: u64 = 0 }
struct Id { registry: u64 = 0, object: u64 = 0 }
struct Lease {
    owner: gs_memory::Handle = gs_memory::Handle {}, category: i32 = gs_memory::QUERY,
    capacity: u64 = 0, active: bool = false
}
struct Context {
    id: u64 = 0, bytes: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {}
}
struct Entry {
    object: u64 = 0, active: bool = false, local: u64 = 0,
    context: Context = Context {}, metadata_bytes: u64 = 0, snapshots: u64 = 0,
    user: u64 = 0, scalar: u64 = 0, begin: u64 = 0, next_batch: u64 = 0, end: u64 = 0
}
// Fixed borrowed context: the flat host pool owns all Entry storage and region
// descriptors. Refresh entries after vector growth; never cache its old header.
struct Registry {
    identity: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {},
    next_object: u64 = 1, epoch: u64 = 1, closed: bool = false,
    entries: Entry[:], entries_vector: gs_vector_pool::Vector<Entry>,
    entries_receipts: gs_vector_pool::Receipts&
}
struct Snapshot {
    source: Id = Id {}, context: Context = Context {}, local: u64 = 0, token: u64 = 0,
    active: bool = false, counted: bool = false
}
struct Diagnostic {
    code: i32 = 0, host_code: i32 = 0, subcode: u32 = 0, storage_status: i32 = 0,
    object_id: u64 = 0, required_bytes: u64 = 0, message: const u8[:] = ""
}
struct Result {
    status: i32 = 0, id: Id = Id {}, value: gs_value::Value = gs_value::Value {},
    primary: Diagnostic = Diagnostic {}, secondary: Diagnostic = Diagnostic {},
    required_bytes: u64 = 0, available: u64 = 0,
    accounting_status: i32 = 0, cleanup_status: i32 = 0,
    native: gs_native_budget::Result = gs_native_budget::Result {},
    cleanup_native: gs_native_budget::Result = gs_native_budget::Result {}
}
struct MetadataResult {
    status: i32 = 0, required_bytes: u64 = 0,
    metadata: gs_host_native::Metadata = gs_host_native::Metadata {}
}
fn busy(activity: Activity) -> bool { return activity.executions != 0 || activity.cursors != 0; }
fn lease_valid(b: const gs_memory::Broker&, lease: Lease, required: u64) -> bool {
    return lease.active && gs_memory::connection_index(b,lease.owner) >= 0 && required <= lease.capacity;
}
// Call BEFORE constructing the corresponding caller arrays. Release only AFTER
// their storage is gone; keep the lease active while retaining arrays for reuse.
// Capacity is physical bytes including alignment slack, not SQL payload.
fn admit(b: gs_memory::Broker&, owner: gs_memory::Handle, category: i32, capacity: u64, lease: Lease&) -> Result {
    if lease.active { return Result { status: MISUSE }; }
    var reserved = gs_memory::reserve(b,owner,category,capacity,capacity);
    if reserved.status != 0 { return Result { status: reserved.status, required_bytes: reserved.required, available: reserved.available }; }
    let status = gs_memory::commit(b,reserved.handle);
    if status != 0 { return Result { status: status, accounting_status: gs_memory::release_reservation(b,reserved.handle) }; }
    lease = Lease { owner: owner, category: category, capacity: capacity, active: true };
    return Result {};
}
fn release(b: gs_memory::Broker&, lease: Lease&) -> i32 {
    if !lease_valid(b,lease,0) { return MISUSE; }
    let live = gs_memory::release_live(b,lease.owner,lease.category,lease.capacity);
    if live != 0 { return live; }
    let retained = gs_memory::discard_retained(b,lease.owner,lease.category,lease.capacity);
    if retained != 0 { return retained; }
    lease = Lease {}; return 0;
}
fn aligned(bytes: const u8[:]) -> bool {
    return bytes.len == 0 || gs_bytes::address_raw(bytes[0]) % gs_ffi::native_alignment() as u64 == 0;
}
fn align_buffer(bytes: u8[:]) -> u8[:] {
    if bytes.len == 0 { return bytes; }
    let alignment = gs_ffi::native_alignment() as u64;
    let padding = (alignment - gs_bytes::address_raw(bytes[0]) % alignment) % alignment;
    return if padding > bytes.len as u64 { bytes[..0] } else { bytes[(padding as i64)..] };
}
fn index(r: const Registry&, b: const gs_memory::Broker&, id: Id) -> i64 {
    if r.identity == 0 || r.closed || id.registry != r.identity || id.object == 0 || gs_memory::connection_index(b,r.owner) < 0 { return -1; }
    for i in r.entries.len { if r.entries[i].object == id.object { return i; } }
    return -1;
}
fn sql_native(status: i32) -> i32 {
    if status == 0 || status >= 1001 { return status; }
    if status == gs_native::BUSY { return BUSY; }
    if status == gs_native::NOMEM || status == gs_native::EXHAUSTED { return LIMIT; }
    if status == gs_native::IO { return 1012; }
    if status == gs_native::INTERRUPTED { return CANCELLED; }
    return MISUSE;
}
fn status_of(native: gs_native_budget::Result, primary: i32) -> i32 {
    return if primary != 0 { primary } else { sql_native(native.status) };
}
fn create_context(b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&, owner: gs_memory::Handle,
    metadata_bytes: u64, snapshot: bool, out: Context&) -> Result {
    if out.id != 0 || out.bytes != 0 || gs_memory::same(owner,tracker.owner) { return Result { status: MISUSE }; }
    var config = gs_host_native::Config { metadata_bytes_per_registration: metadata_bytes,
        snapshot_capacity: if snapshot { 1 } else { 0 } };
    var required: u64 = 0;
    let measured = gs_host_native::allocation_size(config,required);
    if measured != 0 { return Result { status: measured }; }
    var lease = Lease {};
    let admitted = admit(b,owner,gs_memory::METADATA,required,lease);
    if admitted.status != 0 { return admitted; }
    let native_admission = gs_native_budget::begin(b,tracker,1,0);
    if native_admission.status != 0 {
        return Result { status: sql_native(native_admission.status), accounting_status: release(b,lease), native: native_admission };
    }
    config.memory_budget = required;
    var error = gs_native::Error {};
    var token: u64 = 0;
    let created = gs_host_native::create(config,token,error);
    let finished = gs_native_budget::finish(b,tracker,created,error);
    var result = Result { status: status_of(finished,created), native: finished, required_bytes: required };
    if token != 0 { out = Context { id: token, bytes: required, owner: owner }; }
    else { result.accounting_status = release(b,lease); }
    return result;
}
fn destroy_context(b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&, context: Context&) -> Result {
    if context.id == 0 { return Result { status: MISUSE }; }
    let admitted = gs_native_budget::begin_cleanup(b,tracker);
    if admitted.status != 0 { return Result { status: sql_native(admitted.status), native: admitted }; }
    let status = gs_host_native::destroy(context.id);
    let finished = gs_native_budget::finish(b,tracker,status,gs_native::Error {});
    var result = Result { status: status_of(finished,status), native: finished };
    if context.id == 0 {
        var lease = Lease { owner: context.owner, category: gs_memory::METADATA, capacity: context.bytes, active: true };
        result.accounting_status = release(b,lease);
        if result.status == 0 { result.status = result.accounting_status; }
        context = Context {};
    }
    return result;
}
// Copy diagnostics before scratch exits; messages still borrow the admitted
// caller result buffer. Native primary/cleanup/host fields remain independent.
fn diagnostics(raw: gs_host_native::Result, storage: const u8[:], status: i32) -> Result {
    let message = gs_ffi::recover(raw.message,storage);
    let cleanup = gs_ffi::recover(raw.cleanup_message,storage);
    var result = Result { status: status,
        primary: Diagnostic { code: raw.code, host_code: raw.host_code, subcode: raw.subcode, storage_status: message.status,
            object_id: raw.object_id, required_bytes: raw.required_bytes, message: message.bytes },
        secondary: Diagnostic { code: raw.cleanup_code, host_code: raw.cleanup_host_code, storage_status: cleanup.status,
            subcode: raw.cleanup_subcode, object_id: raw.cleanup_object_id,
            required_bytes: raw.cleanup_required_bytes, message: cleanup.bytes } };
    if result.status == 0 && message.status != 0 { result.status = message.status; }
    if cleanup.status != 0 { result.cleanup_status = cleanup.status; }
    return result;
}
fn lookup(r: Registry&, b: gs_memory::Broker&, kind: u32, name: const u8[:], arguments: const gs_value::Type[:]) -> Result {
    let guarded = gs_host_native::api_guard();
    if guarded != 0 { return Result { status: guarded }; }
    if r.identity == 0 || r.closed || gs_memory::connection_index(b,r.owner) < 0 { return Result { status: MISUSE }; }
    if (kind != gs_host_native::SCALAR && kind != gs_host_native::PROVIDER) || name.len == 0 { return Result { status: MISUSE }; }
    for byte in name { if byte == 0 { return Result { status: MISUSE }; } }
    for descriptor in arguments { if !gs_value::valid_type(descriptor) { return Result { status: MISUSE }; } }
    let pointer = gs_ffi::bytes(bytes_of(arguments)).data;
    for i in r.entries.len {
        let e .= r.entries[i];
        if !e.active { continue; }
        var local: u64 = 0;
        let status = gs_host_native::lookup(e.context.id,kind,gs_ffi::bytes(name),arguments.len as u64,pointer,local);
        if status == 0 { return Result { id: Id { r.identity,e.object } }; }
        if status != NAME { return Result { status: status }; }
    }
    return Result { status: NAME };
}
fn register(r: Registry&, b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&,
    definition: const gs_host_native::Definition&, activity: Activity) -> Result {
    let guarded = gs_host_native::api_guard();
    if guarded != 0 { return Result { status: guarded }; }
    if r.identity == 0 || r.closed || gs_memory::connection_index(b,r.owner) < 0 { return Result { status: MISUSE }; }
    if busy(activity) { return Result { status: BUSY }; }
    if definition.struct_size != 160 || definition.abi_revision != gs_ffi::ABI_REVISION || definition.reserved != 0 { return Result { status: MISUSE }; }
    if r.next_object == 18446744073709551615 || r.epoch == 18446744073709551615 { return Result { status: LIMIT }; }
    var required: u64 = 0;
    let measured = gs_host_native::metadata_required(definition.metadata,required);
    if measured != 0 { return Result { status: measured }; }
    if definition.metadata.kind == gs_host_native::SCALAR {
        if definition.scalar == 0 || definition.begin != 0 || definition.next_batch != 0 || definition.end != 0 { return Result { status: MISUSE }; }
    } else if definition.scalar != 0 || definition.begin == 0 || definition.next_batch == 0 || definition.end == 0 {
        return Result { status: MISUSE };
    }
    for i in r.entries.len {
        if !r.entries[i].active { continue; }
        var found: u64 = 0;
        let duplicate = gs_host_native::lookup(r.entries[i].context.id,definition.metadata.kind,
            definition.metadata.name,definition.metadata.argument_count,definition.metadata.arguments,found);
        if duplicate == 0 { return Result { status: NAME }; }
        if duplicate != NAME { return Result { status: duplicate }; }
    }
    var slot: i64 = -1;
    for i in r.entries.len { if r.entries[i].object == 0 { slot = i; break; } }
    if slot < 0 {
        let pushed = gs_vector_pool::push(r.entries_vector,r.entries_receipts,b,Entry {});
        r.entries = gs_vector_pool::items(r.entries_vector);
        if pushed != 0 { return Result { status: pushed }; }
        slot = r.entries.len - 1;
    }
    let object = r.next_object; r.next_object += 1;
    r.entries[slot] = Entry { object: object, metadata_bytes: required };
    let id = Id { r.identity,object };
    var result = create_context(b,tracker,r.owner,required,false,r.entries[slot].context);
    result.id = id;
    if result.status == 0 {
        result.status = gs_host_native::register(r.entries[slot].context.id,definition,r.entries[slot].local);
        if result.status == 0 {
            r.entries[slot].active = true;
            r.entries[slot].user = definition.context; r.entries[slot].scalar = definition.scalar;
            r.entries[slot].begin = definition.begin; r.entries[slot].next_batch = definition.next_batch;
            r.entries[slot].end = definition.end; r.epoch += 1;
            return result;
        }
    }
    if r.entries[slot].context.id != 0 {
        let cleanup = destroy_context(b,tracker,r.entries[slot].context);
        result.cleanup_status = cleanup.status; result.cleanup_native = cleanup.native;
        if cleanup.accounting_status != 0 { result.accounting_status = cleanup.accounting_status; }
    }
    if r.entries[slot].context.id == 0 {
        r.entries[slot] = Entry {};
        result.id = Id {};
    }
    // A nonzero failure id owns cleanup-only state if reconciliation prevented
    // destruction. unregister that id after reconciling; never repeat register.
    return result;
}
fn unregister(r: Registry&, b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&, id: Id, activity: Activity) -> Result {
    let guarded = gs_host_native::api_guard();
    if guarded != 0 { return Result { status: guarded }; }
    let i = index(r,b,id);
    if i < 0 { return Result { status: MISUSE }; }
    if busy(activity) || r.entries[i].snapshots != 0 { return Result { status: BUSY }; }
    if r.entries[i].active {
        let removed = gs_host_native::unregister(r.entries[i].context.id,r.entries[i].local);
        if removed != 0 { return Result { status: removed }; }
        r.entries[i].active = false; r.entries[i].local = 0;
        // Exhaustion retires registration mutation, never resource cleanup.
        if r.epoch != 18446744073709551615 { r.epoch += 1; }
    }
    var result = destroy_context(b,tracker,r.entries[i].context);
    if r.entries[i].context.id == 0 {
        r.entries[i] = Entry {};
    }
    return result;
}
fn describe(r: Registry&, b: gs_memory::Broker&, id: Id, buffer: u8[:], lease: Lease) -> MetadataResult {
    let guarded = gs_host_native::api_guard();
    if guarded != 0 { return MetadataResult { status: guarded }; }
    let i = index(r,b,id);
    if i < 0 || !r.entries[i].active || !lease_valid(b,lease,buffer.len as u64) || !aligned(buffer) { return MetadataResult { status: MISUSE }; }
    var result = MetadataResult {};
    let storage = gs_host_native::storage(buffer);
    result.status = gs_host_native::describe_copy(r.entries[i].context.id,r.entries[i].local,
        storage,result.metadata,result.required_bytes);
    return result;
}
fn marshal<C,Poll>(arguments: const gs_value::Value[:], raw: gs_ffi::Value[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if arguments.len != raw.len { return MISUSE; }
    for i in arguments.len {
        let valid = gs_value::validate_metered(arguments[i],meter,context,Poll);
        if valid != 0 { return valid; }
        raw[i] = gs_ffi::scalar(arguments[i]);
    }
    return 0;
}
fn invoke<C,Poll>(r: Registry&, b: gs_memory::Broker&, id: Id, arguments: const gs_value::Value[:],
    raw: gs_ffi::Value[:], output: u8[:], lease: Lease, policy: const gs_host_native::Policy&,
    meter: gs_work::Meter&, context: C&) -> Result {
    let guarded = gs_host_native::api_guard();
    if guarded != 0 { return Result { status: guarded }; }
    let i = index(r,b,id);
    if i < 0 || !r.entries[i].active || !aligned(output) ||
        !lease_valid(b,lease,bytes_of(raw).len as u64 + output.len as u64) { return Result { status: MISUSE }; }
    let marshalled = marshal(arguments,raw,meter,context,Poll);
    if marshalled != 0 { return Result { status: marshalled }; }
    let pointer = gs_ffi::bytes(bytes_of(raw)).data;
    var metadata = gs_host_native::Metadata {};
    let described = gs_host_native::describe(r.entries[i].context.id,r.entries[i].local,metadata);
    if described != 0 { return Result { status: described }; }
    if metadata.kind != gs_host_native::SCALAR { return Result { status: MISUSE }; }
    // Every argument was evaluated and validated, even after a NULL is found.
    // Stale identity, wrong arity/types and permissions cannot hide behind NULL.
    if metadata.null_policy == gs_host_native::STRICT {
        for arg in arguments {
            if arg.is_null {
                let checked = gs_host_native::check_call(r.entries[i].context.id,r.entries[i].local,
                    gs_host_native::SCALAR,raw.len as u64,pointer,policy,metadata);
                if checked != 0 { return Result { status: checked }; }
                return Result { value: gs_value::Value { descriptor: metadata.result_type } };
            }
        }
    }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    var native = gs_host_native::Result {};
    let storage = gs_host_native::storage(output);
    let status = gs_host_native::invoke(r.entries[i].context.id,r.entries[i].local,
        raw.len as u64,pointer,policy,storage,native);
    var result = diagnostics(native,output,status);
    if result.status != 0 { return result; }
    let decoded = gs_ffi::scalar_metered(native.value,output,meter,context,Poll);
    result.status = decoded.status;
    if result.status == 0 && !gs_cast::identical(decoded.value.descriptor,metadata.result_type) { result.status = TYPE; }
    if result.status == 0 { result.value = decoded.value; }
    return result;
}

fn finish_snapshot(r: Registry&, b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&,
    snapshot: Snapshot&, reason: u32, primary: i32, policy: const gs_host_native::Policy&,
    errors: u8[:], lease: Lease) -> Result {
    let guarded = gs_host_native::api_guard();
    if guarded != 0 { return Result { status: guarded }; }
    if !lease_valid(b,lease,errors.len as u64) || !aligned(errors) { return Result { status: MISUSE }; }
    if reason < gs_host_native::END_DONE || reason > gs_host_native::END_RESET ||
        (primary != 0 && (primary < 1001 || primary > 1017)) { return Result { status: MISUSE }; }
    if snapshot.context.id == 0 && !snapshot.counted { return Result { status: primary }; }
    let i = index(r,b,snapshot.source);
    if i < 0 || !r.entries[i].active || (snapshot.counted && r.entries[i].snapshots == 0) { return Result { status: MISUSE }; }
    var result = Result { status: primary };
    if snapshot.token != 0 {
        var raw = gs_host_native::Result {};
        let storage = gs_host_native::storage(errors);
        let ended = gs_host_native::snapshot_end(snapshot.context.id,snapshot.token,reason,primary,
            policy,storage,raw);
        let diagnostic = diagnostics(raw,errors,ended);
        result.secondary = diagnostic.primary; result.cleanup_status = diagnostic.cleanup_status;
        if result.status == 0 { result.status = diagnostic.status; }
        if snapshot.token != 0 { return result; }
        snapshot.active = false;
    }
    if snapshot.local != 0 {
        let removed = gs_host_native::unregister(snapshot.context.id,snapshot.local);
        if removed != 0 {
            result.cleanup_status = removed;
            if result.status == 0 { result.status = removed; }
            return result;
        }
        snapshot.local = 0;
    }
    let destroyed = destroy_context(b,tracker,snapshot.context);
    result.cleanup_native = destroyed.native;
    result.accounting_status = destroyed.accounting_status;
    if destroyed.status != 0 { result.cleanup_status = destroyed.status; if result.status == 0 { result.status = destroyed.status; } }
    if snapshot.context.id == 0 {
        if snapshot.counted { r.entries[i].snapshots -= 1; }
        snapshot = Snapshot {};
    }
    return result;
}
fn with_cleanup(primary: Result, cleanup: Result) -> Result {
    var result = primary;
    if result.status == 0 { result.status = cleanup.status; }
    // An internal bridge begin failure may already have a secondary end error.
    // Do not replace it with the empty diagnostic from clone destruction.
    if cleanup.secondary.code != 0 || cleanup.secondary.host_code != 0 || cleanup.secondary.storage_status != 0 { result.secondary = cleanup.secondary; }
    result.cleanup_status = cleanup.cleanup_status;
    result.cleanup_native = cleanup.cleanup_native;
    if cleanup.accounting_status != 0 { result.accounting_status = cleanup.accounting_status; }
    return result;
}
fn snapshot_begin<C,Poll>(r: Registry&, b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&,
    id: Id, arguments: const gs_value::Value[:], raw: gs_ffi::Value[:],
    errors: u8[:], cleanup_errors: u8[:], lease: Lease, policy: const gs_host_native::Policy&,
    snapshot: Snapshot&, meter: gs_work::Meter&, context: C&) -> Result {
    let guarded = gs_host_native::api_guard();
    if guarded != 0 { return Result { status: guarded }; }
    let i = index(r,b,id);
    if i < 0 || !r.entries[i].active || snapshot.context.id != 0 || snapshot.counted || !aligned(errors) || !aligned(cleanup_errors) ||
        !lease_valid(b,lease,bytes_of(raw).len as u64 + errors.len as u64 + cleanup_errors.len as u64) {
        return Result { status: MISUSE };
    }
    let marshalled = marshal(arguments,raw,meter,context,Poll);
    if marshalled != 0 { return Result { status: marshalled }; }
    let pointer = gs_ffi::bytes(bytes_of(raw)).data;
    var metadata = gs_host_native::Metadata {};
    let checked = gs_host_native::check_call(r.entries[i].context.id,r.entries[i].local,
        gs_host_native::PROVIDER,raw.len as u64,pointer,policy,metadata);
    if checked != 0 { return Result { status: checked }; }
    if r.entries[i].snapshots == 18446744073709551615 { return Result { status: LIMIT }; }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    snapshot.source = id;
    var result = create_context(b,tracker,r.owner,r.entries[i].metadata_bytes,true,snapshot.context);
    if snapshot.context.id == 0 { snapshot = Snapshot {}; return result; }
    r.entries[i].snapshots += 1; snapshot.counted = true;
    if result.status == 0 {
        // Metadata is borrowed only across this synchronous register. C copies
        // it into the private clone; Snapshot retains no original pointers.
        let definition = gs_host_native::Definition { metadata: metadata, context: r.entries[i].user,
            scalar: r.entries[i].scalar, begin: r.entries[i].begin,
            next_batch: r.entries[i].next_batch, end: r.entries[i].end };
        result.status = gs_host_native::register(snapshot.context.id,definition,snapshot.local);
        if result.status == 0 {
            var native = gs_host_native::Result {};
            let storage = gs_host_native::storage(errors);
            let status = gs_host_native::snapshot_begin(snapshot.context.id,snapshot.local,raw.len as u64,
                pointer,policy,storage,native,snapshot.token);
            let diagnostic = diagnostics(native,errors,status);
            result.status = diagnostic.status; result.primary = diagnostic.primary; result.secondary = diagnostic.secondary;
            result.cleanup_status = diagnostic.cleanup_status;
            snapshot.active = snapshot.token != 0;
            if result.status == 0 && !gs_work::poll(meter,context,Poll) { result.status = meter.status; }
        }
    }
    if result.status != 0 {
        let cleanup = finish_snapshot(r,b,tracker,snapshot,
            if result.status == CANCELLED { gs_host_native::END_CANCEL } else { gs_host_native::END_ERROR },
            result.status,policy,cleanup_errors,lease);
        return with_cleanup(result,cleanup);
    }
    return result;
}

// Native layout readers only read already range-recovered caller storage.
// They are NOT a persisted/wire codec, and work on either native byte order.
fn word(source: const u8[:], offset: i64, width: i64, little: bool) -> u64 {
    var value: u64 = 0;
    for i in width { value |= source[offset + i] as u64 << ((if little { i } else { width - 1 - i }) * 8); }
    return value;
}
fn descriptor(source: const u8[:], offset: i64, little: bool) -> gs_value::Type {
    return gs_value::Type { tag: word(source,offset,2,little) as u16,
        precision: source[offset + 2], scale: source[offset + 3],
        collation: word(source,offset + 4,4,little) as u32 };
}
fn pair(source: const u8[:], offset: i64, little: bool) -> gs_ffi::Bytes {
    return gs_ffi::Bytes { data: word(source,offset,8,little), size: word(source,offset + 8,8,little) };
}
fn elements(source: gs_ffi::Bytes, storage: const u8[:], width: u64) -> gs_ffi::View {
    if source.size > gs_memory::MAX_LIMIT / width { return gs_ffi::View { status: LIMIT }; }
    return gs_ffi::recover(gs_ffi::Bytes { data: source.data, size: source.size * width },storage);
}
struct TypeResult { status: i32 = 0, descriptor: gs_value::Type = gs_value::Type {} }
struct FieldResult {
    status: i32 = 0, descriptor: gs_value::Type = gs_value::Type {},
    nullable: bool = true, name: const u8[:] = ""
}
fn argument(metadata: gs_host_native::Metadata, storage: const u8[:], index: i64) -> TypeResult {
    if index < 0 || index as u64 >= metadata.argument_count { return TypeResult { status: MISUSE }; }
    let recovered = elements(gs_ffi::Bytes { data: metadata.arguments, size: metadata.argument_count },storage,8);
    if recovered.status != 0 { return TypeResult { status: recovered.status }; }
    let result = descriptor(recovered.bytes,index * 8,gs_ffi::little_endian() != 0);
    return TypeResult { status: if gs_value::valid_type(result) { 0 } else { TYPE }, descriptor: result };
}
fn field(metadata: gs_host_native::Metadata, storage: const u8[:], index: i64) -> FieldResult {
    if index < 0 || index as u64 >= metadata.column_count { return FieldResult { status: MISUSE }; }
    let recovered = elements(gs_ffi::Bytes { data: metadata.columns, size: metadata.column_count },storage,32);
    if recovered.status != 0 { return FieldResult { status: recovered.status }; }
    let little = gs_ffi::little_endian() != 0;
    let at = index * 32;
    let name = gs_ffi::recover(pair(recovered.bytes,at + 16,little),storage);
    let result = descriptor(recovered.bytes,at,little);
    let nullable = word(recovered.bytes,at + 8,4,little);
    if name.status != 0 || nullable > 1 || word(recovered.bytes,at + 12,4,little) != 0 || !gs_value::valid_type(result) {
        return FieldResult { status: MISUSE };
    }
    return FieldResult { descriptor: result, nullable: nullable != 0, name: name.bytes };
}
struct DenseResult {
    status: i32 = 0, batch: gs_batch::Batch,
    integer_count: i64 = 0, real_count: i64 = 0, span_count: i64 = 0
}
// A Vector contains safe Goose slices and cannot be passed to bytes_of. Its
// fixed fields, fat views and scalar fit within 512 bytes on
// supported 64-bit targets; admit that conservative metadata bound explicitly.
const VECTOR_CHARGE: u64 = 512;
fn dense_capacity(vectors: const gs_batch::Vector[:], integers: const i64[:],
                  reals: const f64[:], spans: const gs_batch::Span[:]) -> u64 {
    if vectors.len as u64 > gs_memory::MAX_LIMIT / VECTOR_CHARGE ||
        integers.len as u64 > gs_memory::MAX_LIMIT / 8 ||
        reals.len as u64 > gs_memory::MAX_LIMIT / 8 ||
        spans.len as u64 > gs_memory::MAX_LIMIT / 16 { return gs_memory::MAX_LIMIT + 1; }
    return vectors.len as u64 * VECTOR_CHARGE + integers.len as u64 * 8 +
        reals.len as u64 * 8 + spans.len as u64 * 16;
}
// Fixed values and offset->span conversion require typed caller arrays because
// Goose cannot reinterpret a foreign byte pointer as a safe typed slice. Variable
// payload and validity remain zero-copy views into the native copied buffer.
// Keep writable vector storage a direct parameter: hiding it behind a record
// loses the pinned compiler's exact destination-root lifetime relationship.
fn dense<C,Poll>(raw: gs_host_native::BatchResult, buffer: const u8[:],
    vectors: gs_batch::Vector[:], integers: i64[:], reals: f64[:], spans: gs_batch::Span[:],
    meter: gs_work::Meter&, context: C&) -> DenseResult {
    let empty = gs_batch::Batch { columns: vectors[..0] };
    if raw.struct_size != 48 || raw.abi_revision != gs_ffi::ABI_REVISION || raw.batch.struct_size != 32 ||
        raw.batch.abi_revision != gs_ffi::ABI_REVISION || raw.required_bytes > buffer.len as u64 ||
        raw.batch.rows > gs_batch::MAX_ROWS as u64 || raw.batch.column_count > gs_batch::MAX_COLUMNS as u64 ||
        raw.batch.column_count != vectors.len as u64 { return DenseResult { status: MISUSE, batch: empty }; }
    let rows = raw.batch.rows as i64;
    let recovered = elements(gs_ffi::Bytes { data: raw.batch.columns, size: raw.batch.column_count },buffer,88);
    if recovered.status != 0 { return DenseResult { status: recovered.status, batch: empty }; }
    let little = gs_ffi::little_endian() != 0;
    var result = DenseResult { batch: empty };
    for c in vectors.len {
        if !gs_work::spend(meter,context,1,Poll) { return DenseResult { status: meter.status, batch: empty }; }
        let at = c * 88;
        let t = descriptor(recovered.bytes,at,little);
        if !gs_value::valid_type(t) { return DenseResult { status: TYPE, batch: empty }; }
        let ints_raw = pair(recovered.bytes,at + 8,little);
        let reals_raw = pair(recovered.bytes,at + 24,little);
        let bytes_raw = pair(recovered.bytes,at + 40,little);
        let offsets_raw = pair(recovered.bytes,at + 56,little);
        let validity = gs_ffi::recover(pair(recovered.bytes,at + 72,little),buffer);
        if validity.status != 0 || !gs_batch::bitmap_shape(validity.bytes,rows) { return DenseResult { status: MISUSE, batch: empty }; }
        var vector = gs_batch::Vector { descriptor: t, rows: rows, validity: validity.bytes };
        if t.tag == gs_value::TEXT || t.tag == gs_value::BLOB {
            if ints_raw.data != 0 || ints_raw.size != 0 || reals_raw.data != 0 || reals_raw.size != 0 ||
                offsets_raw.size != raw.batch.rows + 1 || rows > spans.len - result.span_count { return DenseResult { status: MISUSE, batch: empty }; }
            let offsets = elements(offsets_raw,buffer,8);
            let bytes = gs_ffi::recover(bytes_raw,buffer);
            if offsets.status != 0 || bytes.status != 0 || word(offsets.bytes,0,8,little) != 0 ||
                word(offsets.bytes,rows * 8,8,little) != bytes_raw.size { return DenseResult { status: MISUSE, batch: empty }; }
            for row in rows {
                if !gs_work::spend(meter,context,1,Poll) { return DenseResult { status: meter.status, batch: empty }; }
                let start = word(offsets.bytes,row * 8,8,little);
                let end = word(offsets.bytes,(row + 1) * 8,8,little);
                if start > end || end > bytes_raw.size { return DenseResult { status: MISUSE, batch: empty }; }
                spans[result.span_count + row] = gs_batch::Span { offset: start as i64, length: (end - start) as i64 };
            }
            vector.spans = spans[result.span_count..result.span_count + rows];
            vector.bytes = bytes.bytes; result.span_count += rows;
        } else if t.tag == gs_value::DOUBLE {
            if ints_raw.data != 0 || ints_raw.size != 0 || bytes_raw.data != 0 || bytes_raw.size != 0 ||
                offsets_raw.data != 0 || offsets_raw.size != 0 || reals_raw.size != raw.batch.rows ||
                rows > reals.len - result.real_count { return DenseResult { status: MISUSE, batch: empty }; }
            let values = elements(reals_raw,buffer,8);
            if values.status != 0 { return DenseResult { status: values.status, batch: empty }; }
            for row in rows {
                if !gs_work::spend(meter,context,1,Poll) { return DenseResult { status: meter.status, batch: empty }; }
                reals[result.real_count + row] = binary::f64_of_bits(word(values.bytes,row * 8,8,little));
            }
            vector.reals = reals[result.real_count..result.real_count + rows]; result.real_count += rows;
        } else {
            if reals_raw.data != 0 || reals_raw.size != 0 || bytes_raw.data != 0 || bytes_raw.size != 0 ||
                offsets_raw.data != 0 || offsets_raw.size != 0 || ints_raw.size != raw.batch.rows ||
                rows > integers.len - result.integer_count { return DenseResult { status: MISUSE, batch: empty }; }
            let values = elements(ints_raw,buffer,8);
            if values.status != 0 { return DenseResult { status: values.status, batch: empty }; }
            for row in rows {
                if !gs_work::spend(meter,context,1,Poll) { return DenseResult { status: meter.status, batch: empty }; }
                integers[result.integer_count + row] = word(values.bytes,row * 8,8,little) as! i64;
            }
            vector.integers = integers[result.integer_count..result.integer_count + rows]; result.integer_count += rows;
        }
        vectors[c] = vector;
    }
    let batch = gs_batch::Batch { rows: rows, columns: vectors };
    result.status = gs_batch::validate_metered(batch,meter,context,Poll);
    if result.status == 0 { result.batch = batch; }
    return result;
}
struct Next { result: Result = Result {}, batch: gs_batch::Batch }
fn snapshot_next<C,Poll>(r: Registry&, b: gs_memory::Broker&, tracker: gs_native_budget::Tracker&,
    snapshot: Snapshot&, max_rows: u64, byte_budget: u64, buffer: u8[:],
    vectors: gs_batch::Vector[:], integers: i64[:], reals: f64[:], spans: gs_batch::Span[:],
    errors: u8[:], cleanup_errors: u8[:], lease: Lease, policy: const gs_host_native::Policy&,
    meter: gs_work::Meter&, context: C&) -> Next {
    let empty = gs_batch::Batch { columns: vectors[..0] };
    let guarded = gs_host_native::api_guard();
    if guarded != 0 { return Next { result: Result { status: guarded }, batch: empty }; }
    let i = index(r,b,snapshot.source);
    if i < 0 || !r.entries[i].active || !snapshot.active || snapshot.token == 0 || !aligned(errors) || !aligned(cleanup_errors) ||
        !lease_valid(b,lease,buffer.len as u64 + errors.len as u64 + cleanup_errors.len as u64 + dense_capacity(vectors,integers,reals,spans)) {
        return Next { result: Result { status: MISUSE }, batch: empty };
    }
    var result = Result {};
    var raw = gs_host_native::BatchResult {};
    var native = gs_host_native::Result {};
    if max_rows == 0 || !aligned(buffer) { result.status = MISUSE; }
    else if !gs_work::poll(meter,context,Poll) { result.status = meter.status; }
    else {
        let storage = gs_host_native::storage(buffer);
        let error_storage = gs_host_native::storage(errors);
        let status = gs_host_native::snapshot_next(snapshot.context.id,snapshot.token,max_rows,byte_budget,
            policy,storage,raw,error_storage,native);
        result = diagnostics(native,errors,status); result.required_bytes = raw.required_bytes;
        if result.status == ROW {
            let decoded = dense(raw,buffer,vectors,integers,reals,spans,meter,context,Poll);
            if decoded.status == 0 { return Next { result: result, batch: decoded.batch }; }
            result.status = decoded.status;
        }
    }
    let primary = if result.status == DONE { 0 } else { result.status };
    let reason = if result.status == DONE { gs_host_native::END_DONE } else if result.status == CANCELLED {
        gs_host_native::END_CANCEL } else { gs_host_native::END_ERROR };
    let cleanup = finish_snapshot(r,b,tracker,snapshot,reason,primary,policy,cleanup_errors,lease);
    // DONE is returned only if end and clone destruction also succeeded.
    if result.status == DONE && cleanup.status != 0 { result.status = cleanup.status; }
    return Next { result: with_cleanup(result,cleanup), batch: empty };
}

// Return Entry backing to the shared cache without uncharging physical storage.
// The pool releases this registry's fixed live slot lease only after close.
fn close(r: Registry&, b: gs_memory::Broker&, activity: Activity) -> i32 {
    let guarded = gs_host_native::api_guard();
    if guarded != 0 { return guarded; }
    if r.identity == 0 || r.closed || gs_memory::connection_index(b,r.owner) < 0 { return MISUSE; }
    if busy(activity) { return BUSY; }
    for i in r.entries.len { if r.entries[i].object != 0 { return BUSY; } }
    let status = gs_vector_pool::release(r.entries_vector,b);
    if status == 0 { r.entries = gs_vector_pool::items(r.entries_vector); r.closed = true; }
    return status;
}
