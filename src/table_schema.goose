import .query_catalog;
import .row_layout;
import .generated_row;
namespace gs_table_schema;

// Catalog descriptors pin their validated catalog View until release. Stable-ID
// sorting uses insertion sort (https://en.wikipedia.org/wiki/Insertion_sort):
// O(C²) preparation, O(1) auxiliary storage, C<=1024. Layout preparation is
// O(L*C log C); reads use row_layout's O(C + encoded bytes) decoder. Generated
// dependency ordering/evaluation is delegated to generated_row, not duplicated.
struct Column { dropped: bool = false, generated: u8 = 0, expression: const u8[:] = "" }
struct Physical { version: u32 = 0, fields: i64 = 0, start: i64 = 0 }
struct Storage {
    bindings: gs_schema_compile::Binding[:], defaults: gs_value::Value[:], columns: Column[:],
    layouts: Physical[:], ordinals: i64[:], targets: gs_generated_row::Target[:], order: i64[:]
}
struct Descriptor {
    object: u64, db: i64, epoch: u64, owner: gs_memory::Handle,
    tree: gs_btree::Tree, storage: Storage, registers: i64 = 0, ready: bool = false, view_generation: u64 = 0,
    catalog: gs_catalog::View
}
struct Result { status: i32 = 0, cleanup_status: i32 = 0, subcode: u32 = 0 }
struct Requirements { status: i32 = 0, columns: i64 = 0, layouts: i64 = 0, virtuals: i64 = 0, bytes: u64 = 0 }
fn requirements<C,Poll>(schema: const gs_catalog::View&, object: u64, meter: gs_work::Meter&, context: C&) -> Requirements {
    let bytes = gs_catalog::lookup_id(schema,object);
    if bytes.len == 0 { return Requirements { status: gs_catalog::NAME }; }
    let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 || record.kind != gs_catalog::TABLE {
        return Requirements { status: if record.status != 0 { record.status } else { gs_catalog::NAME } };
    }
    let columns = gs_catalog::data(bytes,record,103); var cursor = gs_catalog::list(columns,1024);
    let layouts = gs_catalog::list(gs_catalog::data(bytes,record,104),4096);
    if cursor.status != 0 || layouts.status != 0 { return Requirements { status: gs_catalog::CORRUPT }; }
    var result = Requirements { columns: cursor.count, layouts: layouts.count };
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return Requirements { status: meter.status }; }
        let span = gs_catalog::next(columns,cursor); if cursor.status != 0 { return Requirements { status: cursor.status }; }
        let column = gs_catalog::decode_column_metered(columns[span.offset..span.offset + span.length],meter,context,Poll);
        if column.status != 0 { return Requirements { status: column.status }; }
        if column.generated == 2 && !column.dropped { result.virtuals += 1; }
    }
    // Includes fixed DFS scratch, padded slice-bearing descriptors, and all
    // caller-supplied arrays. Compilation/program storage has separate grants.
    result.bytes = 65536 + result.columns as u64 * 320 + result.layouts as u64 * 32 +
        result.columns as u64 * result.layouts as u64 * 8 + result.virtuals as u64 * 128;
    return result;
}
fn install_metered<C,Poll>(encoded: const u8[:], bindings: const gs_schema_compile::Binding[:],
    pool: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, broker: gs_memory::Broker&,
    owner: gs_memory::Handle, meter: gs_work::Meter&, context: C&) -> gs_schema_program::Result {
    let need = gs_schema_compile::requirements(encoded,bindings.len);
    if need.status != 0 { return gs_schema_program::Result { status: need.status }; }
    var lease = gs_host::Lease {};
    let admitted = gs_host::admit(broker,owner,gs_memory::METADATA,need.bytes,lease);
    if admitted.status != 0 { return gs_schema_program::Result { status: admitted.status }; }
    var result = gs_schema_program::Result {};
    {
        var workspace = gs_schema_compile::Workspace {}; var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
        let options = gs_binder::Options { mode: gs_binder::SCHEMA };
        let prepared = gs_schema_compile::prepare_metered(encoded,bindings,workspace,ast,plan,broker,lease,options,meter,context,Poll);
        result.status = prepared.status;
        if result.status == 0 { result = gs_schema_program::install_metered(pool,accounting,broker,owner,plan,meter,context,Poll); }
    }
    let released = gs_host::release(broker,lease);
    if released != 0 { if result.status == 0 { result.status = released; } else { result.cleanup_status = released; } }
    return result;
}
// Arrays and catalog backing must outlive descriptor and all its cursors. Admit
// requirements.bytes before constructing Storage backing. Pass the borrowed
// catalog header by value to preserve payload origins. Writable reference-bearing
// planes are explicit destinations, not reloaded through Descriptor.storage.
// On failure release() tears down installed programs; no descriptor is published.
fn populate_metered<C,Poll>(schema: gs_catalog::View, descriptor: Descriptor&, defaults: gs_value::Value[:], columns_out: Column[:],
    pager: gs_pager::Store&, broker: gs_memory::Broker&, lease: gs_host::Lease,
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&,
    meter: gs_work::Meter&, context: C&) -> Result {
    if descriptor.ready || descriptor.epoch == 0 || !gs_pager::valid(pager,descriptor.db) ||
       !gs_memory::same(descriptor.owner,pager.databases[descriptor.db].owner) ||
       gs_memory::connection_index(broker,descriptor.owner) < 0 || lease.category != gs_memory::METADATA ||
       !gs_memory::same(lease.owner,descriptor.owner) { return Result { status: gs_catalog::MISUSE }; }
    let need = requirements(schema,descriptor.object,meter,context,Poll);
    if need.status != 0 { return Result { status: need.status }; }
    if !gs_host::lease_valid(broker,lease,need.bytes) { return Result { status: gs_catalog::LIMIT }; }
    let s = descriptor.storage;
    if s.bindings.len != need.columns || s.defaults.len != need.columns || s.columns.len != need.columns ||
       s.layouts.len != need.layouts || s.ordinals.len != need.columns * need.layouts ||
       s.targets.len != need.virtuals || s.order.len != need.virtuals { return Result { status: gs_catalog::MISUSE }; }
    if defaults.len != s.defaults.len || (defaults.len > 0 && !(defaults[0] .== s.defaults[0])) ||
       columns_out.len != s.columns.len || (columns_out.len > 0 && !(columns_out[0] .== s.columns[0])) {
        return Result { status: gs_catalog::MISUSE };
    }
    for i in s.targets.len { s.targets[i] = gs_generated_row::Target {}; }
    let bytes = gs_catalog::lookup_id(schema,descriptor.object); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 { return Result { status: record.status }; }
    let root = gs_catalog::data(bytes,record,100);
    if root.len != 8 { return Result { status: gs_catalog::CORRUPT }; }
    descriptor.tree = gs_btree::Tree { db: descriptor.db, root: gs_page::read_u64(root,0), owner: descriptor.object };
    descriptor.view_generation = pager.databases[descriptor.db].view_generation;
    descriptor.catalog = schema;
    let columns = gs_catalog::data(bytes,record,103); var cursor = gs_catalog::list(columns,1024);
    for i in need.columns {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let span = gs_catalog::next(columns,cursor); if cursor.status != 0 { return Result { status: cursor.status }; }
        let encoded = columns[span.offset..span.offset + span.length];
        let column = gs_catalog::decode_column_metered(encoded,meter,context,Poll);
        if column.status != 0 { return Result { status: column.status }; }
        var value = gs_value::Value { descriptor: column.descriptor };
        if column.default_value.length != 0 {
            let decoded = gs_schema_expression::decode_default_metered(encoded[column.default_value.offset..column.default_value.offset + column.default_value.length],meter,context,Poll);
            if decoded.status != 0 { return Result { status: decoded.status }; } value = decoded.value;
        }
        s.bindings[i] = gs_schema_compile::Binding { object_id: descriptor.object, column_id: column.id, descriptor: column.descriptor };
        defaults[i] = value;
        columns_out[i] = Column { dropped: column.dropped, generated: column.generated,
            expression: encoded[column.expression.offset..column.expression.offset + column.expression.length] };
        var at = i;
        while at > 0 && s.bindings[at - 1].column_id > s.bindings[at].column_id {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            let binding = s.bindings[at - 1]; s.bindings[at - 1] = s.bindings[at]; s.bindings[at] = binding;
            let old_value = defaults[at - 1]; defaults[at - 1] = defaults[at]; defaults[at] = old_value;
            let old_column = columns_out[at - 1]; columns_out[at - 1] = columns_out[at]; columns_out[at] = old_column; at -= 1;
        }
    }
    let layouts = gs_catalog::data(bytes,record,104); var versions = gs_catalog::list(layouts,4096);
    for i in need.layouts {
        let span = gs_catalog::next(layouts,versions); if versions.status != 0 { return Result { status: versions.status }; }
        let encoded = layouts[span.offset..span.offset + span.length]; if encoded.len < 8 { return Result { status: gs_catalog::CORRUPT }; }
        let prepared = gs_row_layout::prepare_metered(encoded,gs_page::read_u32(encoded,0),0,descriptor.object,s.bindings,s.defaults,
            s.ordinals[i * need.columns..(i + 1) * need.columns],meter,context,Poll);
        if prepared.status != 0 { return Result { status: prepared.status }; }
        s.layouts[i] = Physical { version: prepared.version, fields: prepared.stored_fields, start: i * need.columns };
    }
    var target: i64 = 0; var result = Result {};
    for i in need.columns {
        if columns_out[i].generated != 2 || columns_out[i].dropped { continue; }
        let installed = install_metered(columns_out[i].expression,s.bindings,programs,accounting,broker,descriptor.owner,meter,context,Poll);
        s.targets[target] = gs_generated_row::Target { column: i, program: installed.handle }; target += 1;
        if installed.status != 0 { result.status = installed.status; result.cleanup_status = installed.cleanup_status; break; }
    }
    if result.status == 0 && need.virtuals > 0 {
        var mapping: i64[1024] = [-1;1024]; var nodes: gs_generated_row::Node[1024] = [gs_generated_row::Node {};1024];
        let prepared = gs_generated_row::order_metered(programs,broker,s.targets,need.columns,mapping[..need.columns],nodes[..need.virtuals],s.order,meter,context,Poll);
        result.status = prepared.status; result.subcode = prepared.subcode; descriptor.registers = prepared.registers;
    }
    if result.status != 0 { let cleanup = release(descriptor,programs,broker); if cleanup != 0 { result.cleanup_status = cleanup; } return result; }
    descriptor.ready = true; return result;
}
fn release(descriptor: Descriptor&, programs: gs_schema_program::Pool&, broker: gs_memory::Broker&) -> i32 {
    var status: i32 = 0;
    for i in descriptor.storage.targets.len {
        if descriptor.storage.targets[i].program.pool == 0 { continue; }
        let released = gs_schema_program::release(programs,broker,descriptor.storage.targets[i].program);
        if status == 0 { status = released; }
    }
    descriptor.ready = false; return status;
}
fn layout<C,Poll>(descriptor: const Descriptor&, version: u32, meter: gs_work::Meter&, context: C&) -> i64 {
    for i in descriptor.storage.layouts.len {
        if !gs_work::spend(meter,context,1,Poll) { return -1; }
        if descriptor.storage.layouts[i].version == version { return i; }
    }
    return -1;
}
// DML may move a table root without changing its semantic schema epoch. Refresh
// only between source cursors, from a newly loaded validated catalog snapshot;
// the descriptor's original column/default/expression backing remains pinned.
fn refresh_root_metered<C,Poll>(schema: gs_catalog::View, descriptor: Descriptor&, epoch: u64,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !descriptor.ready || descriptor.epoch != epoch || !gs_pager::valid(pager,descriptor.db) ||
       !gs_memory::same(descriptor.owner,pager.databases[descriptor.db].owner) ||
       gs_memory::connection_index(broker,descriptor.owner) < 0 { return gs_catalog::MISUSE; }
    let bytes = gs_catalog::lookup_id(schema,descriptor.object);
    if bytes.len == 0 { return gs_catalog::NAME; }
    let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 { return record.status; }
    let root = gs_catalog::data(bytes,record,100);
    if record.kind != gs_catalog::TABLE || root.len != 8 { return gs_catalog::CORRUPT; }
    let tree = gs_btree::Tree { db: descriptor.db, root: gs_page::read_u64(root,0), owner: descriptor.object };
    let validated = gs_btree::node(pager,broker,tree,tree.root);
    if validated.status != 0 { return validated.status; }
    descriptor.tree = tree; descriptor.catalog = schema;
    descriptor.view_generation = pager.databases[descriptor.db].view_generation; return 0;
}
