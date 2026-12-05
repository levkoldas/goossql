import .catalog;
import .host;
import .relational;
import .statistics;
namespace gs_query_catalog;

// Catalog access is metadata-only. No provider begin or scalar dispatch occurs.
// Names are normalized by the parser; IDs override spelling for stored SQL.
// Every View must come from a successful catalog load/validation and remain
// immutable at its pinned schema epoch. The two *_view readers below accept
// ONLY direct record/column subslices of that View, never raw persisted input.
// They deliberately do not revalidate defaults, expressions, or duplicate
// columns: that work belongs to the metered catalog-load boundary.
fn record_view<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> gs_catalog::Record {
    if bytes.len < 16 || bytes.len > gs_catalog::MAX_RECORD_BYTES { return gs_catalog::Record { status: gs_catalog::CORRUPT }; }
    var record = gs_catalog::Record { kind: gs_page::read_u16(bytes,2), id: gs_page::read_u64(bytes,8) }; var offset: i64 = 16;
    while offset < bytes.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_catalog::Record { status: meter.status }; }
        if !gs_page::contains(bytes,offset,8) || record.count == record.fields.len { return gs_catalog::Record { status: gs_catalog::CORRUPT }; }
        let tag = gs_page::read_u16(bytes,offset); let length: i64 = gs_page::read_u32(bytes,offset + 4); offset += 8;
        if !gs_page::contains(bytes,offset,length) { return gs_catalog::Record { status: gs_catalog::CORRUPT }; }
        record.fields[record.count] = gs_catalog::Field { tag,offset,length }; record.count += 1; offset += length;
    }
    return record;
}
fn table_statistics<C,Poll>(schema: const gs_catalog::View&, object: u64,
    meter: gs_work::Meter&, context: C&) -> gs_statistics::Stored {
    for entry in schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { return gs_statistics::Stored { status: meter.status }; }
        if entry.kind != gs_catalog::STATISTICS { continue; }
        if !gs_page::contains(schema.bytes,entry.offset,entry.length) { return gs_statistics::Stored { status: gs_catalog::CORRUPT }; }
        let bytes = schema.bytes[entry.offset..entry.offset + entry.length];
        let record = record_view(bytes,meter,context,Poll);
        if record.status != 0 { return gs_statistics::Stored { status: record.status }; }
        let table = gs_catalog::data(bytes,record,150); let sequence = gs_catalog::data(bytes,record,152);
        if table.len != 8 || sequence.len != 8 { return gs_statistics::Stored { status: gs_catalog::CORRUPT }; }
        if gs_page::read_u64(table,0) == object {
            return gs_statistics::decode_view(gs_catalog::data(bytes,record,153),gs_page::read_u64(sequence,0),meter,context,Poll);
        }
    }
    return gs_statistics::Stored { summary: gs_statistics::Summary { absent: true, stale: true } };
}

fn column_view<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> gs_catalog::Column {
    if !gs_work::spend(meter,context,1,Poll) { return gs_catalog::Column { status: meter.status }; }
    if bytes.len < 36 { return gs_catalog::Column { status: gs_catalog::CORRUPT }; }
    let descriptor, status = gs_value::decode_type(bytes[12..20]); if status != 0 { return gs_catalog::Column { status: status }; }
    let length: i64 = gs_page::read_u32(bytes,20);
    if length < 1 || length > 1024 || !gs_page::contains(bytes,24,length) { return gs_catalog::Column { status: gs_catalog::CORRUPT }; }
    return gs_catalog::Column { id: gs_page::read_u64(bytes,0), dropped: gs_page::read_u32(bytes,8) != 0,
        descriptor: descriptor, name: gs_catalog::Span { 24,length } };
}
struct Relation { status: i32 = 0, id: u64 = 0, kind: u16 = 0 }
struct Binding {
    status: i32 = 0,
    node: i64 = -1, object_id: u64 = 0, column_id: u64 = 0,
    descriptor: gs_value::Type = gs_value::Type {}, used: bool = false
}
struct Host {
    kind: u32 = 0, name: gs_relational::Span = gs_relational::Span {},
    arguments: gs_relational::Span = gs_relational::Span {}, fields: gs_relational::Span = gs_relational::Span {},
    registry_id: u64 = 0, function_id: u64 = 0,
    descriptor: gs_value::Type = gs_value::Type {}, effects: gs_binder::Effects = gs_binder::Effects {},
    estimated_rows: u64 = 0, estimated_bytes: u64 = 0
}
root struct Hosts {
    entries: Host[>..] = [], types: gs_value::Type[>..] = [],
    fields: gs_relational::Field[>..] = [], bytes: u8[>..] = [],
    entries_high: i64 = 0, types_high: i64 = 0, fields_high: i64 = 0, bytes_high: i64 = 0,
    charged: u64 = 0
}
fn relation<C,Poll>(schema: const gs_catalog::View&, name: const u8[:], stable: u64,
    meter: gs_work::Meter&, context: C&) -> Relation {
    if stable != 0 {
        let bytes = gs_catalog::lookup_id(schema,stable);
        if bytes.len == 0 { return Relation { status: gs_catalog::NAME }; }
        let record = record_view(bytes,meter,context,Poll);
        return Relation { status: if record.status != 0 { record.status } else if record.kind != gs_catalog::TABLE && record.kind != gs_catalog::VIEW { gs_catalog::NAME } else { 0 }, id: stable, kind: record.kind };
    }
    for entry in schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { return Relation { status: meter.status }; }
        if entry.kind != gs_catalog::TABLE && entry.kind != gs_catalog::VIEW { continue; }
        let bytes = schema.bytes[entry.offset..entry.offset + entry.length];
        let record = record_view(bytes,meter,context,Poll);
        if record.status != 0 { return Relation { status: record.status }; }
        if gs_catalog::equal(name,gs_catalog::data(bytes,record,1)) { return Relation { id: record.id, kind: record.kind }; }
    }
    return Relation { status: gs_catalog::NAME };
}
fn binding<C,Poll>(bindings: const Binding[:], node: i64, meter: gs_work::Meter&, context: C&) -> Binding {
    for item in bindings {
        if !gs_work::spend(meter,context,1,Poll) { return Binding { status: meter.status }; }
        if item.node == node { return item; }
    }
    return Binding {};
}
// Resolve persisted child-ordinal paths against the freshly parsed canonical
// query. Copy only stable identities; callers retain neither catalog slices nor
// pointers into a temporary parser. Storage admission precedes this operation.
fn manifest<C,Poll>(bytes: const u8[:], ast: gs_parser::Ast&, root: i64, node_base: i64,
    output: Binding[>..]&, meter: gs_work::Meter&, context: C&) -> i32 {
    var cursor = gs_catalog::list(bytes,4096);
    if cursor.status != 0 { return cursor.status; }
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = gs_catalog::next(bytes,cursor); if cursor.status != 0 { return cursor.status; }
        let item = bytes[span.offset..span.offset + span.length]; if item.len < 28 { return gs_catalog::CORRUPT; }
        let depth: i64 = gs_page::read_u16(item,0); var node = root;
        if depth < 1 || depth > 256 || item.len != 28 + 4 * depth { return gs_catalog::CORRUPT; }
        if gs_page::read_u16(item,2) != 0 { return gs_catalog::FORMAT_UNSUPPORTED; }
        for j in depth {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if node < 0 || node >= ast.nodes.len { return gs_catalog::CORRUPT; }
            var edge = ast.nodes[node].first; let ordinal: i64 = gs_page::read_u32(item,4 + 4 * j);
            for k in ordinal {
                if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                if edge < 0 || edge >= ast.edges.len { return gs_catalog::CORRUPT; }
                edge = ast.edges[edge].next;
            }
            if edge < 0 || edge >= ast.edges.len { return gs_catalog::CORRUPT; }
            node = ast.edges[edge].child;
        }
        let base = 4 + depth * 4; let descriptor, status = gs_value::decode_type(item[base + 16..]);
        if status != 0 { return status; }
        if !gs_page::valid_object_id(gs_page::read_u64(item,base)) ||
           (gs_page::read_u64(item,base + 8) != gs_catalog::MAX_ID && !gs_catalog::column_id(gs_page::read_u64(item,base + 8))) { return gs_catalog::CORRUPT; }
        for previous in output {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if previous.node == node + node_base { return gs_catalog::CORRUPT; }
        }
        output.push(Binding { node: node + node_base, object_id: gs_page::read_u64(item,base),
            column_id: gs_page::read_u64(item,base + 8), descriptor: descriptor });
    }
    return if cursor.offset != bytes.len { gs_catalog::CORRUPT } else { cursor.status };
}
// The caller admits the destination snapshot before constructing it. Native
// describe_copy is an immutable metadata copy, never a user callback.
fn append_host<C,Poll>(registry: gs_host::Registry&, broker: gs_memory::Broker&, id: gs_host::Id,
    scratch: u8[:], scratch_lease: gs_host::Lease, destination_lease: gs_host::Lease,
    output: Hosts&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let described = gs_host::describe(registry,broker,id,scratch,scratch_lease);
    if described.status != 0 { return described.status; }
    let metadata = described.metadata; let name = gs_ffi::recover(metadata.name,scratch);
    if name.status != 0 { return name.status; }
    var byte_count = output.bytes.len + name.bytes.len;
    for i in metadata.column_count as i64 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let field = gs_host::field(metadata,scratch,i); if field.status != 0 { return field.status; }
        if byte_count as u64 > gs_memory::MAX_LIMIT - field.name.len as u64 { return gs_catalog::LIMIT; }
        byte_count += field.name.len;
    }
    let entries = output.entries.len + 1; let types = output.types.len + metadata.argument_count as i64; let fields = output.fields.len + metadata.column_count as i64;
    let entries_high = if entries > output.entries_high { entries } else { output.entries_high };
    let types_high = if types > output.types_high { types } else { output.types_high };
    let fields_high = if fields > output.fields_high { fields } else { output.fields_high };
    let bytes_high = if byte_count > output.bytes_high { byte_count } else { output.bytes_high };
    let required = 4096 as u64 + gs_parser::array_storage(entries_high,Host {}) + gs_parser::array_storage(types_high,gs_value::Type {}) +
        gs_parser::array_storage(fields_high,gs_relational::Field {}) + gs_parser::array_storage(bytes_high,0 as u8);
    if required > gs_memory::MAX_LIMIT || !gs_host::lease_valid(broker,destination_lease,required) { return gs_catalog::LIMIT; }
    output.entries_high = entries_high; output.types_high = types_high; output.fields_high = fields_high; output.bytes_high = bytes_high; output.charged = required;
    var item = Host { kind: metadata.kind, name: gs_relational::Span { output.bytes.len,name.bytes.len },
        arguments: gs_relational::Span { output.types.len,metadata.argument_count as i64 },
        fields: gs_relational::Span { output.fields.len,metadata.column_count as i64 },
        registry_id: id.registry, function_id: id.object, descriptor: metadata.result_type,
        effects: gs_binder::Effects { volatility: metadata.volatility as u8, may_error: true,
            external_effects: metadata.external_effects != 0, schema_safe: false },
        estimated_rows: metadata.estimated_rows, estimated_bytes: metadata.estimated_bytes };
    for byte in name.bytes { if !gs_work::spend(meter,context,1,Poll) { return meter.status; } output.bytes.push(byte); }
    for i in metadata.argument_count as i64 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let argument = gs_host::argument(metadata,scratch,i); if argument.status != 0 { return argument.status; }
        output.types.push(argument.descriptor);
    }
    for i in metadata.column_count as i64 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let field = gs_host::field(metadata,scratch,i); if field.status != 0 { return field.status; }
        let start = output.bytes.len;
        for byte in field.name { if !gs_work::spend(meter,context,1,Poll) { return meter.status; } output.bytes.push(byte); }
        output.fields.push(gs_relational::Field { descriptor: field.descriptor, nullable: field.nullable,
            name: gs_relational::Span { start,field.name.len } });
    }
    output.entries.push(item); return 0;
}
fn nullable<C,Poll>(schema: const gs_catalog::View&, object: u64, column: u64,
    meter: gs_work::Meter&, context: C&) -> bool, i32 {
    for entry in schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { return true,meter.status; }
        if entry.kind != gs_catalog::CONSTRAINT_OBJECT { continue; }
        let bytes = schema.bytes[entry.offset..entry.offset + entry.length]; let record = record_view(bytes,meter,context,Poll);
        if record.status != 0 { return true,record.status; }
        if gs_page::read_u64(gs_catalog::data(bytes,record,121),0) != object { continue; }
        let kind = gs_page::read_u16(gs_catalog::data(bytes,record,120),0);
        if kind != 1 && kind != 2 { continue; }
        let columns = gs_catalog::data(bytes,record,122); let count: i64 = gs_page::read_u32(columns,0);
        for i in count {
            if !gs_work::spend(meter,context,1,Poll) { return true,meter.status; }
            if gs_page::read_u64(columns,4 + 8 * i) == column { return false,0; }
        }
    }
    return true,0;
}
