import .engine_statement;
import .parser;
namespace gs_engine_c_host;

// PDF §§8,24,32: registration owns a typed child token independently of its
// native registration. Failed cleanup retains that token for unregister retry.
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0,
    handle: gs_runtime::Handle = gs_runtime::Handle {},
    host: gs_host::Result = gs_host::Result {}
}
var normalized: u8[1024] = [0;1024];
fn activity() -> gs_host::Activity {
    var result = gs_host::Activity {};
    for i in gs_engine_runtime::statements.slots.len {
        if !gs_engine_runtime::statements.slots[i].active { continue; }
        let s .= gs_engine_runtime::statements.contexts[i];
        if s.read_counted || s.returning_active || s.cursor.pool != 0 || s.spill.pool != 0 || s.state == gs_statement_pool::ROW {
            result.cursors += 1;
        }
    }
    for i in gs_engine_runtime::hosts.slots.len {
        if !gs_engine_runtime::hosts.slots[i].active { continue; }
        for entry in gs_engine_runtime::hosts.contexts[i].entries {
            if entry.snapshots != 0 { result.cursors += 1; }
        }
    }
    return result;
}
// The public spelling is one SQL identifier, including optional double quotes.
// Reuse parser/lexer normalization; native registration copies this scratch.
fn normalize(name: const u8[:], c: gs_connection_pool::Context&) -> gs_value::SizeResult {
    if name.len == 0 { return gs_value::SizeResult { status: gs_memory::MISUSE }; }
    let valid = goossql::utf8_validate_metered(name,c.work,c.polling,gs_polling::poll);
    if valid.status != 0 { return gs_value::SizeResult { status: valid.status }; }
    let quoted = name[0] == '"';
    if quoted && (name.len < 2 || name[name.len - 1] != '"') { return gs_value::SizeResult { status: gs_memory::MISUSE }; }
    var at: i64 = if quoted { 1 } else { 0 };
    let end = name.len - (if quoted { 1 } else { 0 });
    var count: i64 = 0;
    while at < end {
        if !gs_work::spend(c.work,c.polling,1,gs_polling::poll) { return gs_value::SizeResult { status: c.work.status }; }
        let byte = name[at];
        if byte == 0 || (!quoted && (if at == 0 { !gs_lexer::ascii_letter(byte) } else { !gs_lexer::identifier_byte(byte) })) {
            return gs_value::SizeResult { status: gs_memory::MISUSE };
        }
        if count == normalized.len { return gs_value::SizeResult { status: gs_memory::LIMIT }; }
        normalized[count] = if quoted { byte } else { gs_parser::lower(byte) };
        count += 1; at += 1;
        if quoted && byte == '"' {
            if at >= end || name[at] != '"' { return gs_value::SizeResult { status: gs_memory::MISUSE }; }
            at += 1;
        }
    }
    return gs_value::SizeResult { status: if count == 0 { gs_memory::MISUSE } else { 0 }, bytes: count };
}
fn remember(handle: gs_runtime::Handle, kind: i32, result: gs_host::Result, cleanup: i32 = 0) -> i32 {
    return gs_runtime::remember(gs_engine_runtime::runtime,handle,kind,gs_error::Info {
        status: result.status, phase: gs_error::SOURCE, subcode: result.primary.subcode,
        object: result.primary.object_id, host_code: result.primary.host_code,
        required: result.required_bytes, available: result.available,
        native_status: result.native.native_status, platform_code: result.native.error.platform_code,
        cleanup_status: if cleanup != 0 { cleanup } else if result.cleanup_status != 0 { result.cleanup_status } else { result.accounting_status },
        secondary_native_status: result.cleanup_native.native_status,
        secondary_platform_code: result.cleanup_native.error.platform_code });
}
fn register(connection: gs_runtime::Handle, name: const u8[:], definition: const gs_host_native::Definition&, kind: i32) -> Result {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return Result { status: guarded }; }
    if definition.struct_size != 160 || definition.abi_revision != gs_ffi::ABI_REVISION || definition.reserved != 0 ||
       definition.metadata.struct_size != 104 || definition.metadata.abi_revision != gs_ffi::ABI_REVISION {
        return Result { status: gs_memory::MISUSE };
    }
    if (kind != gs_runtime::FUNCTION && kind != gs_runtime::TABLE_FUNCTION) ||
       definition.metadata.kind != (if kind == gs_runtime::FUNCTION { gs_host_native::SCALAR } else { gs_host_native::PROVIDER }) {
        return Result { status: gs_memory::MISUSE };
    }
    let ci = gs_engine_connection::context_index(connection); if ci < 0 { return Result { status: gs_memory::MISUSE }; }
    let c .= gs_engine_runtime::connections.contexts[ci]; if c.retiring { return Result { status: gs_memory::MISUSE }; }
    let active = activity(); if gs_host::busy(active) { return Result { status: gs_memory::BUSY }; }
    var status = gs_engine_connection::begin(c,c.statement_options.operation);
    if status != 0 { return Result { status: status }; }
    let name_result = normalize(name,c); if name_result.status != 0 { return Result { status: name_result.status }; }
    status = gs_engine_query::ensure_hosts(gs_engine_connection::pool_handle(ci));
    if status != 0 { return Result { status: status }; }
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
    if hi < 0 { return Result { status: gs_memory::MISUSE }; }
    let allocated = gs_runtime::allocate_child(gs_engine_runtime::runtime,gs_engine_runtime::runtime_accounting,
        gs_engine_runtime::broker,connection,kind);
    if allocated.status != 0 { return Result { status: allocated.status }; }
    var handle = allocated.handle;
    let ti = gs_runtime::child_index(gs_engine_runtime::runtime,handle,kind);
    gs_engine_runtime::runtime.slots[ti].owner = c.hosts.owner;
    var canonical = definition; canonical.metadata.name = gs_ffi::bytes(normalized[..name_result.bytes]);
    let registered = gs_host::register(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,gs_engine_runtime::tracker,canonical,active);
    if registered.id.object != 0 {
        gs_engine_runtime::runtime.slots[ti].context = hi;
        gs_engine_runtime::runtime.slots[ti].pool_generation = registered.id.object;
    }
    var result = Result { status: registered.status, handle: handle, host: registered };
    let remembered = remember(handle,kind,registered);
    if result.status == 0 { result.status = remembered; } else { result.cleanup_status = remembered; }
    if registered.id.object == 0 {
        let released = gs_runtime::release_child(gs_engine_runtime::runtime,gs_engine_runtime::broker,handle,kind);
        if result.cleanup_status == 0 { result.cleanup_status = released; }
        result.handle = handle;
    }
    return result;
}
fn register_scalar(connection: gs_runtime::Handle, name: const u8[:], definition: const gs_host_native::Definition&) -> Result {
    return register(connection,name,definition,gs_runtime::FUNCTION);
}
fn register_table_function(connection: gs_runtime::Handle, name: const u8[:], definition: const gs_host_native::Definition&) -> Result {
    return register(connection,name,definition,gs_runtime::TABLE_FUNCTION);
}
fn unregister(handle: gs_runtime::Handle&, kind: i32) -> Result {
    let guarded = gs_engine_connection::check_access(); if guarded != 0 { return Result { status: guarded }; }
    let ti = gs_runtime::child_index(gs_engine_runtime::runtime,handle,kind);
    if ti < 0 || (kind != gs_runtime::FUNCTION && kind != gs_runtime::TABLE_FUNCTION) { return Result { status: gs_memory::MISUSE }; }
    let slot .= gs_engine_runtime::runtime.slots[ti];
    let parent = gs_runtime::Handle { handle.runtime_id,slot.connection_token };
    let ci = gs_engine_connection::context_index(parent); if ci < 0 { return Result { status: gs_memory::MISUSE }; }
    let c .= gs_engine_runtime::connections.contexts[ci];
    if c.retiring || !gs_memory::same(slot.owner,c.hosts.owner) { return Result { status: gs_memory::MISUSE }; }
    var result = Result { handle: handle };
    if slot.context >= 0 {
        let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
        if hi < 0 || hi != slot.context { return Result { status: gs_memory::MISUSE }; }
        let id = gs_host::Id { gs_engine_runtime::hosts.contexts[hi].identity,slot.pool_generation };
        result.host = gs_host::unregister(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,gs_engine_runtime::tracker,id,activity());
        result.status = result.host.status;
        if gs_host::index(gs_engine_runtime::hosts.contexts[hi],gs_engine_runtime::broker,id) < 0 {
            slot.context = -1; slot.pool_generation = 0;
        }
        let remembered = remember(handle,kind,result.host);
        if result.status == 0 { result.status = remembered; } else { result.cleanup_status = remembered; }
        if result.status != 0 { return result; }
    }
    result.status = gs_runtime::release_child(gs_engine_runtime::runtime,gs_engine_runtime::broker,handle,kind);
    result.handle = handle; return result;
}
fn unregister_scalar(handle: gs_runtime::Handle&) -> Result { return unregister(handle,gs_runtime::FUNCTION); }
fn unregister_table_function(handle: gs_runtime::Handle&) -> Result { return unregister(handle,gs_runtime::TABLE_FUNCTION); }
