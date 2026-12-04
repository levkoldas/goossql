import .schema_compile;
import .vector_pool;
namespace gs_schema_program;

// A stored-schema program is immutable after publication. Its literal byte
// region never relocates while constant values borrow it. Distinct programs
// use distinct regions in the existing typed allocator, not a second heap.
// Segregated capacity: https://gee.cs.oswego.edu/dl/html/malloc.html
// Install O(instructions + types + constants + literal bytes); lookup/release
// O(1); retained teardown O(chunks). Caller owns VM scratch, not this store.
const SLOT_CHARGE: u64 = 1024;
struct Handle { pool: u64 = 0, index: i64 = -1, generation: u64 = 0, owner: gs_memory::Handle = gs_memory::Handle {} }
struct Result { status: i32 = 0, cleanup_status: i32 = 0, handle: Handle = Handle {} }
struct Slot {
    active: bool = false, generation: u64 = 0, next_free: i64 = -1,
    owner: gs_memory::Handle = gs_memory::Handle {}, physical: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    regions: gs_vector_pool::Region[4] = [gs_vector_pool::Region {};4]
}
struct Context {
    instructions: gs_vector_pool::Vector<gs_expression::Instruction>, types: gs_vector_pool::Vector<gs_value::Type>,
    constants: gs_vector_pool::Vector<gs_value::Value>, bytes: gs_vector_pool::Vector<u8>, program: gs_expression::Program
}
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false,
    free_slot: i64 = -1, next_generation: u64 = 1,
    instruction_storage: gs_vector_pool::Storage<gs_expression::Instruction> = gs_vector_pool::Storage<gs_expression::Instruction> {},
    instruction_index: gs_vector_pool::Index<gs_expression::Instruction> = gs_vector_pool::Index<gs_expression::Instruction> {},
    instruction_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    type_storage: gs_vector_pool::Storage<gs_value::Type> = gs_vector_pool::Storage<gs_value::Type> {},
    type_index: gs_vector_pool::Index<gs_value::Type> = gs_vector_pool::Index<gs_value::Type> {},
    type_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    constant_storage: gs_vector_pool::Storage<gs_value::Value> = gs_vector_pool::Storage<gs_value::Value> {},
    constant_index: gs_vector_pool::Index<gs_value::Value> = gs_vector_pool::Index<gs_value::Value> {},
    constant_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    byte_storage: gs_vector_pool::Storage<u8> = gs_vector_pool::Storage<u8> {},
    byte_index: gs_vector_pool::Index<u8> = gs_vector_pool::Index<u8> {},
    byte_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    slots: Slot[>..] = [], contexts: Context[>..] = []
}
root struct Accounting {
    instructions: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}, types: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    constants: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}, bytes: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    slots: gs_vector_pool::Receipts = gs_vector_pool::Receipts {}
}
fn init(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || a.slots.identity != 0 || identity == 0 || identity > 2305843009213693951 ||
       gs_memory::connection_index(b,owner) < 0 { return gs_memory::MISUSE; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return committed; }
    p.identity = identity; p.broker = b.identity;
    a.slots.identity = identity * 8; a.slots.broker = b.identity; a.slots.owner = gs_memory::retained_owner(b,owner);
    var status = gs_vector_pool::init(gs_vector_pool::lane(p.instruction_storage,p.instruction_index,p.instruction_registry),a.instructions,b,owner,identity * 8 + 1,112,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.type_storage,p.type_index,p.type_registry),a.types,b,owner,identity * 8 + 2,8,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.constant_storage,p.constant_index,p.constant_registry),a.constants,b,owner,identity * 8 + 3,96,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),a.bytes,b,owner,identity * 8 + 4,1,gs_memory::METADATA);
    if status != 0 { return status; }
    p.ready = true; return 0;
}
fn index(p: const Pool&, b: const gs_memory::Broker&, h: Handle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || h.pool != p.identity || h.index < 0 || h.index >= p.slots.len ||
       gs_memory::connection_index(b,h.owner) < 0 { return -1; }
    let slot .= p.slots[h.index];
    return if slot.active && slot.generation == h.generation && gs_memory::same(slot.owner,h.owner) { h.index } else { -1 };
}
fn empty(c: Context&) -> gs_expression::Program {
    let types = gs_vector_pool::items(c.types);
    return gs_expression::Program { instructions: gs_vector_pool::items(c.instructions)[..0], register_types: types[..0],
        constants: gs_vector_pool::items(c.constants)[..0], column_types: types[..0], parameter_types: types[..0] };
}
fn release(p: Pool&, b: gs_memory::Broker&, h: Handle&) -> i32 {
    let i = index(p,b,h); if i < 0 { return gs_memory::MISUSE; } let c .= p.contexts[i];
    var status = gs_vector_pool::release(c.constants,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.instructions,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.types,b); if status != 0 { return status; }
    status = gs_vector_pool::release(c.bytes,b); if status != 0 { return status; }
    c.program = empty(c);
    status = gs_memory::release_live(b,h.owner,gs_memory::METADATA,SLOT_CHARGE); if status != 0 { return status; }
    p.slots[i].active = false; p.slots[i].next_free = p.free_slot; p.free_slot = i; h = Handle {}; return 0;
}
fn allocate(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> Result {
    if !p.ready || p.closed || p.broker != b.identity || a.slots.identity != p.identity * 8 || a.slots.retired ||
       gs_memory::connection_index(b,owner) < 0 { return Result { status: gs_memory::MISUSE }; }
    if p.next_generation == 18446744073709551615 { return Result { status: gs_memory::LIMIT }; }
    var i = p.free_slot; let physical = gs_memory::retained_owner(b,owner);
    if i < 0 {
        var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,SLOT_CHARGE,SLOT_CHARGE);
        if admission.status != 0 { return Result { status: admission.status }; }
        let committed = gs_memory::commit(b,admission.handle); if committed != 0 { return Result { status: committed }; }
        i = p.slots.len; p.slots.push(Slot { physical: physical });
        a.slots.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: SLOT_CHARGE, category: gs_memory::METADATA });
        let instructions = gs_vector_pool::vector(gs_vector_pool::lane(p.instruction_storage,p.instruction_index,p.instruction_registry),owner,p.slots[i].regions[0]);
        let types = gs_vector_pool::vector(gs_vector_pool::lane(p.type_storage,p.type_index,p.type_registry),owner,p.slots[i].regions[1]);
        let constants = gs_vector_pool::vector(gs_vector_pool::lane(p.constant_storage,p.constant_index,p.constant_registry),owner,p.slots[i].regions[2]);
        let bytes = gs_vector_pool::vector(gs_vector_pool::lane(p.byte_storage,p.byte_index,p.byte_registry),owner,p.slots[i].regions[3]);
        let empty_types = gs_vector_pool::items(types);
        p.contexts.push(Context { instructions: instructions, types: types, constants: constants, bytes: bytes,
            program: gs_expression::Program { instructions: gs_vector_pool::items(instructions), register_types: empty_types,
                constants: gs_vector_pool::items(constants), column_types: empty_types, parameter_types: empty_types } });
    } else {
        if !gs_memory::same_retained(p.slots[i].physical,physical) {
            let transferred = gs_memory::transfer_retained(b,p.slots[i].physical,gs_memory::METADATA,owner,gs_memory::METADATA,SLOT_CHARGE);
            if transferred != 0 { return Result { status: transferred }; }
            p.slots[i].physical = physical; a.slots.entries[i].owner = physical;
        }
        let reused = gs_memory::reuse_live(b,owner,gs_memory::METADATA,SLOT_CHARGE); if reused != 0 { return Result { status: reused }; }
        p.free_slot = p.slots[i].next_free;
        p.contexts[i].instructions.owner = owner; p.contexts[i].types.owner = owner;
        p.contexts[i].constants.owner = owner; p.contexts[i].bytes.owner = owner;
    }
    let generation = p.next_generation; p.next_generation += 1;
    p.slots[i].active = true; p.slots[i].owner = owner; p.slots[i].generation = generation; p.slots[i].next_free = -1;
    return Result { handle: Handle { p.identity,i,generation,owner } };
}
fn install_metered<C,Poll>(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle,
    source: const gs_binder::Plan&, meter: gs_work::Meter&, context: C&) -> Result {
    if source.expressions.len != 1 || source.parameter_types.len != 0 || !source.bound_ready ||
       source.expressions[0].start != 0 || source.expressions[0].end != source.instructions.len {
        return Result { status: gs_memory::MISUSE };
    }
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    let work = source.instructions.len as u64 + source.register_types.len as u64 + source.column_types.len as u64 +
        source.constants.len as u64 + source.bytes.len as u64;
    if work > meter.remaining { meter.status = gs_memory::LIMIT; return Result { status: meter.status }; }
    var result = allocate(p,a,b,owner); if result.status != 0 { return result; }
    let c .= p.contexts[result.handle.index];
    var status = gs_vector_pool::reserve_metered(c.instructions,a.instructions,b,source.instructions.len,meter,context,Poll);
    if status == 0 { status = gs_vector_pool::reserve_metered(c.types,a.types,b,source.register_types.len + source.column_types.len,meter,context,Poll); }
    if status == 0 { status = gs_vector_pool::reserve_metered(c.constants,a.constants,b,source.constants.len,meter,context,Poll); }
    if status == 0 { status = gs_vector_pool::reserve_metered(c.bytes,a.bytes,b,source.bytes.len,meter,context,Poll); }
    if status == 0 {
        for byte in source.bytes {
            if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
            gs_vector_pool::push_reserved(c.bytes,byte);
        }
    }
    if status == 0 { for instruction in source.instructions {
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        gs_vector_pool::push_reserved(c.instructions,instruction);
    } }
    if status == 0 { for descriptor in source.register_types {
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        gs_vector_pool::push_reserved(c.types,descriptor);
    } }
    if status == 0 { for descriptor in source.column_types {
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        gs_vector_pool::push_reserved(c.types,descriptor);
    } }
    if status == 0 {
        let bytes = gs_vector_pool::items(c.bytes);
        for literal in source.constants {
            if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
            if literal.start < 0 || literal.end < literal.start || literal.end > bytes.len { status = gs_memory::MISUSE; break; }
            gs_vector_pool::push_reserved(c.constants,gs_value::Value { descriptor: literal.descriptor, is_null: literal.is_null,
                integer: literal.integer, real: literal.real, bytes: bytes[literal.start..literal.end] });
        }
    }
    if status != 0 {
        result.status = status; result.cleanup_status = release(p,b,result.handle); return result;
    }
    let types = gs_vector_pool::items(c.types);
    c.program = gs_expression::Program { instructions: gs_vector_pool::items(c.instructions),
        register_types: types[..source.register_types.len], constants: gs_vector_pool::items(c.constants),
        column_types: types[source.register_types.len..], parameter_types: types[..0] };
    return result;
}
fn retire(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity { return gs_memory::MISUSE; }
    for slot in p.slots { if slot.active { return gs_memory::BUSY; } }
    var status: i32 = 0;
    if p.instruction_registry.identity != 0 && !p.instruction_registry.closed { status = gs_vector_pool::retire(p.instruction_registry,a.instructions,b); if status != 0 { return status; } }
    if p.type_registry.identity != 0 && !p.type_registry.closed { status = gs_vector_pool::retire(p.type_registry,a.types,b); if status != 0 { return status; } }
    if p.constant_registry.identity != 0 && !p.constant_registry.closed { status = gs_vector_pool::retire(p.constant_registry,a.constants,b); if status != 0 { return status; } }
    if p.byte_registry.identity != 0 && !p.byte_registry.closed { status = gs_vector_pool::retire(p.byte_registry,a.bytes,b); if status != 0 { return status; } }
    a.slots.retired = true; p.closed = true; return 0;
}
fn finish_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    var status: i32 = 0;
    if a.instructions.identity != 0 && !a.instructions.closed { status = gs_vector_pool::finish_after_scope(a.instructions,b); if status != 0 { return status; } }
    if a.types.identity != 0 && !a.types.closed { status = gs_vector_pool::finish_after_scope(a.types,b); if status != 0 { return status; } }
    if a.constants.identity != 0 && !a.constants.closed { status = gs_vector_pool::finish_after_scope(a.constants,b); if status != 0 { return status; } }
    if a.bytes.identity != 0 && !a.bytes.closed { status = gs_vector_pool::finish_after_scope(a.bytes,b); if status != 0 { return status; } }
    return gs_vector_pool::finish_after_scope(a.slots,b);
}
