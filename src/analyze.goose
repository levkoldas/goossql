import .statistics;
import .table_schema;
import .integrity_io;
import .key;
namespace gs_analyze;

// Catalog-driven ANALYZE: a single physical row scan plus Vitter Algorithm R
// in statistics.goose; https://doi.org/10.1145/3147.3165. B+tree traversal is
// O(rows + pages + payload bytes), https://doi.org/10.1007/BF00288683.
// Layout/default projection and virtual-column evaluation use the production
// schema decoder/VM. No user function/provider callback is part of this API.
// All backing belongs to caller-admitted scopes; the Collector metadata lease
// survives close until the Collector root itself has left scope.
const READONLY: i32 = 1008;
struct Guard { readonly: bool = false, active_cursors: u64 = 0, schema_epoch: u64 = 0 }
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, object: u64 = 0, required: i64 = 0,
    statistics_generation: u64 = 0, summary: gs_statistics::Summary = gs_statistics::Summary {}
}
struct Scratch { cell: u8[:], row: u8[:], arena: u8[:], defined: bool[:] }
fn validate_operation(pager: gs_pager::Store&, db: i64, policy: Guard, statement: bool) -> i32 {
    if !gs_pager::valid(pager,db) || policy.schema_epoch == 0 { return gs_catalog::MISUSE; }
    let d .= pager.databases[db];
    if policy.readonly || d.readonly { return READONLY; }
    if policy.active_cursors != 0 || d.frozen || d.cleanup_pending { return gs_pager::BUSY; }
    if !d.active || (statement && !d.statement) { return gs_catalog::MISUSE; }
    return 0;
}
// Returns all real tables, or one resolved table; no query/provider sampling.
// A sizing call passes an empty output; insufficient capacity never writes.
fn targets<C,Poll>(schema: const gs_catalog::View&, name: gs_catalog::Name, named: bool, output: u64[:],
    meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    if named {
        let found = gs_catalog::resolve_name_metered(schema,name,gs_catalog::TABLE,0,meter,context,Poll);
        if found.status != 0 { return Result { status: found.status }; }
        if output.len < 1 { return Result { status: gs_catalog::LIMIT, required: 1 }; }
        output[0] = found.id; return Result { object: found.id, required: 1 };
    }
    var count: i64 = 0;
    for entry in schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if entry.kind == gs_catalog::TABLE { count += 1; }
    }
    if output.len < count { return Result { status: gs_catalog::LIMIT, required: count }; }
    var position: i64 = 0;
    for entry in schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if entry.kind == gs_catalog::TABLE { output[position] = entry.id; position += 1; }
    }
    return Result { required: count };
}
fn definitions<C,Poll>(table: const gs_table_schema::Descriptor&, output: gs_statistics::Definition[:],
    meter: gs_work::Meter&, context: C&) -> Result {
    if !table.ready { return Result { status: gs_catalog::MISUSE }; }
    var count: i64 = 0;
    for column in table.storage.columns {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if !column.dropped { count += 1; }
    }
    if output.len < count { return Result { status: gs_catalog::LIMIT, required: count }; }
    var position: i64 = 0;
    for i in table.storage.columns.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if table.storage.columns[i].dropped { continue; }
        let binding = table.storage.bindings[i];
        output[position] = gs_statistics::Definition { id: binding.column_id, descriptor: binding.descriptor }; position += 1;
    }
    return Result { object: table.object, required: count };
}
fn scratch_bytes(columns: i64, registers: i64, s: Scratch) -> u64 {
    if columns < 0 || columns > 1024 || registers < 0 || s.cell.len < 2048 || s.row.len < 1 || s.defined.len < registers { return 0; }
    return 8192 + columns as u64 * 192 + registers as u64 * 96 +
        s.cell.len as u64 + s.row.len as u64 + s.arena.len as u64 + s.defined.len as u64;
}
// c is freshly opened with definitions(table), preserving stable-ID order.
// The Value banks are direct caller-rooted parameters, never hidden in a generic
// callback context. Their backing must not alias the sample slab or one another.
fn scan<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, sample: gs_slab::Pool&,
    programs: gs_schema_program::Pool&, table: const gs_table_schema::Descriptor&, c: gs_statistics::Collector&,
    policy: Guard, scratch: Scratch, values: gs_value::Value[:], selected: gs_value::Value[:], registers: gs_value::Value[:],
    json: gs_json::JsonWorkspace&, lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> Result {
    let checked = validate_operation(pager,table.db,policy,true); if checked != 0 { return Result { status: checked }; }
    let columns = table.storage.bindings.len;
    let charge = scratch_bytes(columns,table.registers,scratch);
    if !table.ready || table.epoch != policy.schema_epoch || table.view_generation != pager.databases[table.db].view_generation ||
       !gs_memory::same(table.owner,pager.databases[table.db].owner) || !gs_memory::same(c.owner,table.owner) ||
       charge == 0 || lease.category != gs_memory::QUERY || !gs_memory::same(lease.owner,table.owner) ||
       !gs_host::lease_valid(broker,lease,charge) || values.len != columns || selected.len != c.columns.len ||
       registers.len < table.registers || c.rows != 0 || c.sampled != 0 || c.prepared {
        return Result { status: gs_catalog::MISUSE };
    }
    let collector_status = gs_statistics::check(broker,c); if collector_status != 0 { return Result { status: collector_status }; }
    var visible: i64 = 0;
    for i in columns {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if table.storage.columns[i].dropped { continue; }
        if visible >= c.columns.len || c.columns[visible].definition.id != table.storage.bindings[i].column_id ||
           !gs_cast::identical(c.columns[visible].definition.descriptor,table.storage.bindings[i].descriptor) {
            return Result { status: gs_catalog::MISUSE };
        }
        visible += 1;
    }
    if visible != c.columns.len { return Result { status: gs_catalog::MISUSE }; }
    let first = gs_integrity_io::edge(pager,broker,table.tree,false,meter,context,Poll);
    if first.status != 0 && first.status != gs_btree::NOT_FOUND { return Result { status: first.status }; }
    var cursor = first.cursor; var status = first.status; var previous_leaf = gs_page::NULL_PAGE; var previous_row: u64 = 0;
    // edge returns the root leaf even for an empty table.
    if status == gs_btree::NOT_FOUND {
        let counted = gs_statistics::add_leaf_pages(broker,c,1,meter,context,Poll);
        return Result { status: counted, object: table.object, summary: gs_statistics::summary(c) };
    }
    let clock = gs_builtin::StatementClock {};
    while status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if cursor.leaf != previous_leaf {
            let counted = gs_statistics::add_leaf_pages(broker,c,1,meter,context,Poll); if counted != 0 { return Result { status: counted }; }
            previous_leaf = cursor.leaf;
        }
        let found = gs_integrity_io::current(pager,broker,table.tree,cursor,scratch.cell,meter,context,Poll);
        if found.status != 0 { return Result { status: found.status }; }
        let header = gs_btree::probe_header(table.tree); let cell = gs_tree_page::decode_cell(scratch.cell[..found.length],header);
        if cell.status != 0 { return Result { status: cell.status }; }
        if cell.row_id <= previous_row { return Result { status: gs_catalog::CORRUPT }; }
        previous_row = cell.row_id;
        let length, read = gs_integrity_io::read_row(pager,broker,table.tree,scratch.cell[..found.length],scratch.row,meter,context,Poll);
        if read != 0 { return Result { status: read, required: length }; }
        let index = gs_table_schema::layout(table,cell.layout_version,meter,context,Poll);
        if index < 0 { return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
        let physical = table.storage.layouts[index];
        let layout = gs_row_layout::Layout { version: physical.version, stored_fields: physical.fields,
            bindings: table.storage.bindings, defaults: table.storage.defaults,
            ordinals: table.storage.ordinals[physical.start..physical.start + columns] };
        let decoded = gs_row_layout::decode_metered(layout,scratch.row[..length],values,meter,context,Poll);
        if decoded != 0 { return Result { status: decoded }; }
        let generated = gs_generated_row::evaluate_metered(programs,broker,table.storage.targets,table.storage.order,
            values,registers,scratch.defined,scratch.arena,json,clock,meter,context,Poll);
        if generated.status != 0 { return Result { status: generated.status }; }
        var position: i64 = 0;
        for i in columns {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            if table.storage.columns[i].dropped { continue; }
            selected[position] = values[i]; position += 1;
        }
        let fed = gs_statistics::feed(broker,sample,c,selected,meter,context,Poll); if fed != 0 { return Result { status: fed }; }
        status = gs_integrity_io::advance(pager,broker,table.tree,cursor,false,meter,context,Poll);
    }
    return Result { status: if status == gs_btree::NOT_FOUND { 0 } else { status }, object: table.object, summary: gs_statistics::summary(c) };
}
// Full sorted-key census, including partial and expression indexes exactly as
// stored. Equal encoded prefixes are contiguous in the production ordered key
// codec. One previous key + 32 run counters gives O(index bytes*terms) time and
// O(1024+terms) scratch; no table-population independence assumption is used.
// logical_bytes counts key bytes + RowId bytes + INCLUDE ordinary-row bytes.
fn index_census<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    bytes: const u8[:], output: gs_statistics::PrefixRecord[:], meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_pager::valid(pager,db) { return Result { status: gs_catalog::MISUSE }; }
    let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 || record.kind != gs_catalog::INDEX {
        return Result { status: if record.status != 0 { record.status } else { gs_catalog::MISUSE } };
    }
    let encoded = gs_catalog::data(bytes,record,112); var terms = gs_catalog::list(encoded,32);
    if terms.status != 0 || terms.count < 1 { return Result { status: gs_catalog::CORRUPT }; }
    if output.len < terms.count { return Result { status: gs_catalog::LIMIT, required: terms.count }; }
    let tree = gs_btree::Tree { db: db, root: gs_page::read_u64(gs_catalog::data(bytes,record,111),0),
        owner: record.id, kind: gs_page::TREE_INDEX };
    var types: gs_value::Type[32] = [gs_value::Type {};32]; var descending: bool[32] = [false;32];
    for i in terms.count {
        let span = gs_catalog::next(encoded,terms); if terms.status != 0 { return Result { status: terms.status }; }
        let term = encoded[span.offset..span.offset + span.length]; let descriptor, status = gs_value::decode_type(term[4..12]);
        if status != 0 { return Result { status: status }; }
        types[i] = descriptor; descending[i] = term[1] == 1;
        output[i] = gs_statistics::PrefixRecord { index: record.id, terms: (i + 1) as u32 };
    }
    var cell_bytes: u8[2048] = [0;2048]; var previous: u8[1024] = [0;1024]; var decoded_bytes: u8[1024] = [0;1024];
    var ends: i64[32] = [0;32]; var runs: u64[32] = [0;32]; var previous_length: i64 = 0; var previous_row: u64 = 0;
    var population: u64 = 0; var logical: u64 = 0; var leaves: u64 = 0; var previous_leaf = gs_page::NULL_PAGE;
    let first = gs_integrity_io::edge(pager,broker,tree,false,meter,context,Poll);
    if first.status != 0 && first.status != gs_btree::NOT_FOUND { return Result { status: first.status }; }
    var cursor = first.cursor; var status = first.status;
    if status == gs_btree::NOT_FOUND { leaves = 1; }
    while status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if cursor.leaf != previous_leaf { leaves += 1; previous_leaf = cursor.leaf; }
        let found = gs_integrity_io::current(pager,broker,tree,cursor,cell_bytes,meter,context,Poll);
        if found.status != 0 { return Result { status: found.status }; }
        let header = gs_btree::probe_header(tree); let cell = gs_tree_page::decode_cell(cell_bytes[..found.length],header);
        if cell.status != 0 { return Result { status: cell.status }; }
        let key = cell_bytes[cell.key_offset..cell.key_offset + cell.key_length];
        if !gs_work::spend(meter,context,key.len as u64,Poll) { return Result { status: meter.status }; }
        if population != 0 {
            let compared = gs_key::compare_metered(previous[..previous_length],key,meter);
            if compared > 0 || (compared == 0 && previous_row >= cell.row_id) { return Result { status: gs_catalog::CORRUPT }; }
        }
        var offset: i64 = 0; var null_tuple = false;
        for i in terms.count {
            if !gs_work::spend(meter,context,(key.len - offset) as u64,Poll) { return Result { status: meter.status }; }
            let value = gs_key::decode_term_metered(key,offset,types[i],descending[i],decoded_bytes,meter,context,Poll);
            if value.status != 0 { return Result { status: value.status }; }
            null_tuple = null_tuple || value.value.is_null; offset = value.next;
            var same = false;
            if population != 0 && ends[i] == offset {
                gs_work::count(meter.physical.key_comparisons);
                same = gs_bytes::matches_metered(previous[..previous_length],0,key[..offset],meter,context,Poll);
                if meter.status != 0 { return Result { status: meter.status }; }
            }
            if same { runs[i] += 1; }
            else {
                if runs[i] == 1 { output[i].singletons += 1; }
                output[i].distinct += 1; runs[i] = 1;
            }
            if null_tuple { output[i].nulls += 1; }
            ends[i] = offset;
        }
        if offset != key.len { return Result { status: gs_catalog::CORRUPT }; }
        let size = (key.len + cell.payload_length + 8) as u64;
        if population == gs_statistics::MAX_ROWS || size > gs_statistics::MAX_U64 - logical { return Result { status: gs_catalog::LIMIT }; }
        population += 1; logical += size;
        let copied = gs_catalog::copy_metered(previous[..key.len],key,meter,context,Poll); if copied != 0 { return Result { status: copied }; }
        previous_length = key.len; previous_row = cell.row_id;
        status = gs_integrity_io::advance(pager,broker,tree,cursor,false,meter,context,Poll);
    }
    if status != gs_btree::NOT_FOUND { return Result { status: status }; }
    for i in terms.count {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if runs[i] == 1 { output[i].singletons += 1; }
        output[i].population = population; output[i].sampled = population;
        output[i].leaf_pages = leaves; output[i].logical_bytes = logical;
    }
    return Result { object: record.id, required: terms.count };
}
fn scan_indexes<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64,
    schema: const gs_catalog::View&, table: u64, c: gs_statistics::Collector&, policy: Guard,
    lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> Result {
    let checked = validate_operation(pager,db,policy,true); if checked != 0 { return Result { status: checked }; }
    if lease.category != gs_memory::QUERY || !gs_memory::same(lease.owner,c.owner) ||
       !gs_memory::same(c.owner,pager.databases[db].owner) || !gs_host::lease_valid(broker,lease,16384) {
        return Result { status: gs_catalog::MISUSE };
    }
    for entry in schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if entry.kind != gs_catalog::INDEX { continue; }
        let bytes = gs_catalog::lookup_id(schema,entry.id); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { return Result { status: record.status }; }
        if gs_page::read_u64(gs_catalog::data(bytes,record,110),0) != table { continue; }
        var prefixes: gs_statistics::PrefixRecord[32] = [gs_statistics::PrefixRecord {};32];
        let census = index_census(pager,broker,db,bytes,prefixes,meter,context,Poll);
        if census.status != 0 { return census; }
        let imported = gs_statistics::import_index(broker,c,prefixes[..census.required],meter,context,Poll);
        if imported != 0 { return Result { status: imported }; }
    }
    return Result { object: table, summary: gs_statistics::summary(c) };
}
// Existing advisory statistics objects are replaced, never multiplied by ANALYZE.
fn statistics_object<C,Poll>(schema: const gs_catalog::View&, table: u64, meter: gs_work::Meter&, context: C&) -> Result {
    var id: u64 = 0;
    for entry in schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if entry.kind != gs_catalog::STATISTICS { continue; }
        let bytes = gs_catalog::lookup_id(schema,entry.id); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { return Result { status: record.status }; }
        if gs_page::read_u64(gs_catalog::data(bytes,record,150),0) != table { continue; }
        if id != 0 { return Result { status: gs_catalog::CONSTRAINT }; }
        id = entry.id;
    }
    return Result { object: id };
}
// Record construction reuses the one production catalog encoder. A sizing pass
// returns exact encoded bytes before touching either caller buffer.
fn record<C,Poll>(id: u64, table: u64, sequence: u64, payload: const u8[:], body: u8[:], output: u8[:],
    meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_work::poll(meter,context,Poll) { return Result { status: meter.status }; }
    let prefix: i64 = 81; let required = 16 + 9 * 8 + prefix + payload.len;
    if !gs_catalog::object_id(id) || !gs_catalog::object_id(table) || payload.len > gs_catalog::MAX_RECORD_BYTES - 16 - 9 * 8 - prefix {
        return Result { status: gs_catalog::LIMIT };
    }
    if body.len < prefix + payload.len || output.len < required { return Result { status: gs_catalog::LIMIT, required: required }; }
    if gs_bytes::overlaps_metered(body,output,meter,context,Poll) || gs_bytes::overlaps_metered(body,payload,meter,context,Poll) {
        return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::MISUSE } };
    }
    if meter.status != 0 { return Result { status: meter.status }; }
    // name(10), creation(8), revision(4), canonical statement(7), dependency
    // list(32), target(8), stats revision(4), collection sequence(8) = 81.
    let name = "statistics"; let sql = "ANALYZE";
    var fields: gs_catalog::Field[9] = [gs_catalog::Field {};9]; var offset: i64 = 0;
    fields[0] = gs_catalog::Field { 1,offset,name.len };
    let copied_name = gs_catalog::copy_metered(body[offset..offset + name.len],name,meter,context,Poll);
    if copied_name != 0 { return Result { status: copied_name }; } offset += name.len;
    fields[1] = gs_catalog::Field { 2,offset,8 }; gs_page::write_u64(body,offset,id - 15); offset += 8;
    fields[2] = gs_catalog::Field { 3,offset,4 }; gs_page::write_u32(body,offset,1); offset += 4;
    fields[3] = gs_catalog::Field { 4,offset,sql.len };
    let copied_sql = gs_catalog::copy_metered(body[offset..offset + sql.len],sql,meter,context,Poll);
    if copied_sql != 0 { return Result { status: copied_sql }; } offset += sql.len;
    fields[4] = gs_catalog::Field { 5,offset,32 }; gs_page::write_u32(body,offset,1); gs_page::write_u32(body,offset + 4,24);
    gs_page::write_u64(body,offset + 8,table); gs_page::write_u64(body,offset + 16,gs_catalog::MAX_ID);
    gs_page::write_u32(body,offset + 24,gs_catalog::READ | gs_catalog::STRUCTURAL); gs_page::write_u32(body,offset + 28,0); offset += 32;
    fields[5] = gs_catalog::Field { 150,offset,8 }; gs_page::write_u64(body,offset,table); offset += 8;
    fields[6] = gs_catalog::Field { 151,offset,4 }; gs_page::write_u32(body,offset,gs_statistics::FORMAT_VERSION); offset += 4;
    fields[7] = gs_catalog::Field { 152,offset,8 }; gs_page::write_u64(body,offset,sequence); offset += 8;
    fields[8] = gs_catalog::Field { 153,offset,payload.len };
    let copied = gs_catalog::copy_metered(body[offset..offset + payload.len],payload,meter,context,Poll);
    if copied != 0 { return Result { status: copied }; } offset += payload.len;
    let encoded = gs_catalog::encode_metered(gs_catalog::STATISTICS,id,fields,body[..offset],output,meter,context,Poll);
    return Result { status: encoded.status, object: id, required: encoded.bytes };
}
// Caller owns the pager statement and real engine Validate callback. Any failure
// requires rollback_statement + restore_visibility; success is not a COMMIT.
// Stats publication advances only statistics_generation; semantic epoch stays.
fn persist<C,Poll,Validate,Verify>(pager: gs_pager::Store&, broker: gs_memory::Broker&, session: gs_catalog::Session&, cache: gs_catalog::Cache&,
    sample: gs_slab::Pool&, destination: gs_slab::Pool&, c: gs_statistics::Collector&, table: u64, policy: Guard,
    body: u8[:], output: u8[:], lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> Result {
    let checked = validate_operation(pager,session.db,policy,true); if checked != 0 { return Result { status: checked }; }
    if policy.schema_epoch != session.schema_epoch || !gs_memory::same(c.owner,pager.databases[session.db].owner) ||
       lease.category != gs_memory::QUERY || !gs_memory::same(lease.owner,c.owner) ||
       !gs_host::lease_valid(broker,lease,body.len as u64 + output.len as u64 + 262144) {
        return Result { status: gs_catalog::MISUSE };
    }
    pager.databases[session.db].work = meter;
    let ready = gs_catalog::ready(pager,broker,session,cache,true); meter = pager.databases[session.db].work;
    if ready != 0 { return Result { status: ready }; }
    let schema = gs_catalog::view(cache); let found = statistics_object(schema,table,meter,context,Poll);
    if found.status != 0 { return found; }
    let id = if found.object == 0 { session.next_object } else { found.object };
    let payload = gs_statistics::payload(broker,sample,destination,c,meter,context,Poll);
    if payload.status != 0 { return Result { status: payload.status }; }
    var handle = payload.handle; var result = Result {};
    {
        let view = gs_slab::view(destination,broker,handle);
        if view.status != 0 { result.status = view.status; }
        else {
            result = record(id,table,c.config.collection_sequence,view.bytes,body,output,meter,context,Poll);
            if result.status == 0 {
                pager.databases[session.db].work = meter; let offsets = [0 as i64,result.required];
                result.status = gs_catalog::publish(pager,broker,session,cache,output[..result.required],offsets,context,Validate,Verify);
                meter = pager.databases[session.db].work;
                if result.status == 0 {
                    let state = gs_pager::state(pager,broker,session.db); meter = pager.databases[session.db].work;
                    result.status = state.status; result.statistics_generation = state.state.statistics_generation;
                    result.summary = gs_statistics::summary(c);
                }
            }
        }
    }
    let released = gs_slab::release(destination,broker,handle);
    if result.status == 0 { result.status = released; } else { result.cleanup_status = released; }
    return result;
}
// DML calls this on a copied record and publishes it in its own statement.
// The original borrowed cache is never changed; generation is catalog-owned.
fn change_record<C,Poll>(bytes: const u8[:], changes: u64, output: u8[:], meter: gs_work::Meter&, context: C&) -> Result {
    let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 || record.kind != gs_catalog::STATISTICS {
        return Result { status: if record.status != 0 { record.status } else { gs_catalog::MISUSE } };
    }
    if output.len < bytes.len { return Result { status: gs_catalog::LIMIT, required: bytes.len }; }
    if gs_bytes::overlaps_metered(output,bytes,meter,context,Poll) { return Result { status: gs_catalog::MISUSE }; }
    if meter.status != 0 { return Result { status: meter.status }; }
    let copied = gs_catalog::copy_metered(output[..bytes.len],bytes,meter,context,Poll);
    if copied != 0 { return Result { status: copied }; }
    let span = gs_catalog::field(record,153);
    let status = gs_statistics::account_payload_changes(output[span.offset..span.offset + span.length],changes,meter,context,Poll);
    return Result { status: status, object: record.id, required: bytes.len };
}
