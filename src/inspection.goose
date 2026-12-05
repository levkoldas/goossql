import .administrative_output;
import .query_catalog;
import .statistics;
namespace gs_inspection;

// PDF §23: structural catalog inspection, never SQL or stored scalar values.
// RFC 8259 encoding is shared with EXPLAIN. The input MUST be a validated,
// immutable catalog View pinned at the supplied generation, exactly as required
// by gs_query_catalog::record_view. Hidden constraint indexes are not filtered.
// O(catalog metadata + prefix count*log(prefix count) + payload validation +
// output), O(1) scratch beyond existing bounded readers. No execution or IO.
const VERSION: u32 = 1;
struct Metadata { schema_epoch: u64 = 0, statistics_generation: u64 = 0 }
fn number<C,Poll>(writer: gs_administrative_output::Writer&, key: const u8[:], value: u64,
    meter: gs_work::Meter&, context: C&) {
    gs_administrative_output::raw(writer,key,meter,context,Poll);
    gs_administrative_output::unsigned(writer,value,meter,context,Poll);
}
fn flag<C,Poll>(writer: gs_administrative_output::Writer&, key: const u8[:], value: bool,
    meter: gs_work::Meter&, context: C&) {
    gs_administrative_output::raw(writer,key,meter,context,Poll);
    gs_administrative_output::boolean(writer,value,meter,context,Poll);
}
fn describe_type<C,Poll>(writer: gs_administrative_output::Writer&, descriptor: gs_value::Type,
    meter: gs_work::Meter&, context: C&) {
    gs_administrative_output::raw(writer,"{",meter,context,Poll);
    number(writer,"\"tag\":",descriptor.tag as u64,meter,context,Poll);
    number(writer,",\"precision\":",descriptor.precision as u64,meter,context,Poll);
    number(writer,",\"scale\":",descriptor.scale as u64,meter,context,Poll);
    number(writer,",\"collation\":",descriptor.collation as u64,meter,context,Poll);
    gs_administrative_output::raw(writer,"}",meter,context,Poll);
}
fn id_list<C,Poll>(writer: gs_administrative_output::Writer&, bytes: const u8[:],
    meter: gs_work::Meter&, context: C&) {
    if bytes.len < 4 { writer.status = gs_catalog::CORRUPT; return; }
    let count: i64 = gs_page::read_u32(bytes,0);
    if count > 4096 || bytes.len != 4 + 8 * count { writer.status = gs_catalog::CORRUPT; return; }
    gs_administrative_output::raw(writer,"[",meter,context,Poll);
    for i in count {
        if writer.status != 0 { return; }
        if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
        gs_administrative_output::unsigned(writer,gs_page::read_u64(bytes,4 + 8 * i),meter,context,Poll);
    }
    gs_administrative_output::raw(writer,"]",meter,context,Poll);
}
fn columns<C,Poll>(writer: gs_administrative_output::Writer&, bytes: const u8[:],
    meter: gs_work::Meter&, context: C&) {
    var cursor = gs_catalog::list(bytes,1024);
    if cursor.status != 0 { writer.status = cursor.status; return; }
    gs_administrative_output::raw(writer,"[",meter,context,Poll);
    for i in cursor.count {
        if writer.status != 0 { return; }
        let span = gs_catalog::next(bytes,cursor);
        if cursor.status != 0 { writer.status = cursor.status; return; }
        let data = bytes[span.offset..span.offset + span.length];
        let column = gs_query_catalog::column_view(data,meter,context,Poll);
        if column.status != 0 { writer.status = column.status; return; }
        if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{",meter,context,Poll); number(writer,"\"id\":",column.id,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"name\":",meter,context,Poll);
        gs_administrative_output::string(writer,data[column.name.offset..column.name.offset + column.name.length],meter,context,Poll);
        flag(writer,",\"dropped\":",column.dropped,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"type\":",meter,context,Poll); describe_type(writer,column.descriptor,meter,context,Poll);
        let at = 24 + column.name.length;
        if !gs_page::contains(data,at,4) { writer.status = gs_catalog::CORRUPT; return; }
        let default_bytes: i64 = gs_page::read_u32(data,at);
        if !gs_page::contains(data,at + 4,default_bytes + 8) { writer.status = gs_catalog::CORRUPT; return; }
        flag(writer,",\"has_default\":",default_bytes != 0,meter,context,Poll);
        number(writer,",\"generated_kind\":",data[at + 4 + default_bytes] as u64,meter,context,Poll);
        number(writer,",\"generated_expression_bytes\":",gs_page::read_u32(data,at + 8 + default_bytes) as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
    }
    if cursor.offset != bytes.len { writer.status = gs_catalog::CORRUPT; return; }
    gs_administrative_output::raw(writer,"]",meter,context,Poll);
}
fn index_terms<C,Poll>(writer: gs_administrative_output::Writer&, bytes: const u8[:],
    meter: gs_work::Meter&, context: C&) {
    var cursor = gs_catalog::list(bytes,32);
    if cursor.status != 0 { writer.status = cursor.status; return; }
    gs_administrative_output::raw(writer,"[",meter,context,Poll);
    for i in cursor.count {
        if writer.status != 0 { return; }
        if !gs_work::spend(meter,context,1,Poll) { writer.status = meter.status; return; }
        let span = gs_catalog::next(bytes,cursor);
        if cursor.status != 0 { writer.status = cursor.status; return; }
        let item = bytes[span.offset..span.offset + span.length];
        if item.len < 16 || (item[0] == 0 && item.len != 24) { writer.status = gs_catalog::CORRUPT; return; }
        let descriptor, status = gs_value::decode_type(item[4..12]);
        if status != 0 { writer.status = status; return; }
        if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{",meter,context,Poll);
        number(writer,"\"ordinal\":",i as u64,meter,context,Poll);
        flag(writer,",\"expression\":",item[0] != 0,meter,context,Poll);
        flag(writer,",\"descending\":",item[1] != 0,meter,context,Poll);
        flag(writer,",\"nulls_first\":",item[2] != 0,meter,context,Poll);
        if item[0] == 0 { number(writer,",\"column_id\":",gs_page::read_u64(item,16),meter,context,Poll); }
        else { number(writer,",\"expression_bytes\":",(item.len - 16) as u64,meter,context,Poll); }
        gs_administrative_output::raw(writer,",\"type\":",meter,context,Poll); describe_type(writer,descriptor,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
    }
    if cursor.offset != bytes.len { writer.status = gs_catalog::CORRUPT; return; }
    gs_administrative_output::raw(writer,"]",meter,context,Poll);
}
fn summary<C,Poll>(writer: gs_administrative_output::Writer&, stored: gs_statistics::Stored,
    meter: gs_work::Meter&, context: C&) {
    if stored.status != 0 { writer.status = stored.status; return; }
    let value = stored.summary;
    gs_administrative_output::raw(writer,"{",meter,context,Poll);
    number(writer,"\"format_version\":",value.format_version as u64,meter,context,Poll);
    number(writer,",\"sampling_version\":",value.sampling_version as u64,meter,context,Poll);
    number(writer,",\"collection_sequence\":",value.collection_sequence,meter,context,Poll);
    number(writer,",\"seed\":",value.seed,meter,context,Poll);
    number(writer,",\"total_rows\":",value.total_rows,meter,context,Poll);
    number(writer,",\"sampled_rows\":",value.sampled_rows,meter,context,Poll);
    number(writer,",\"sample_capacity\":",value.sample_capacity,meter,context,Poll);
    number(writer,",\"logical_bytes\":",value.logical_bytes,meter,context,Poll);
    number(writer,",\"leaf_pages\":",value.leaf_pages,meter,context,Poll);
    // Rational form is exact, deterministic and requires no floating formatter.
    gs_administrative_output::raw(writer,",\"average_width\":{",meter,context,Poll);
    number(writer,"\"numerator\":",value.logical_bytes,meter,context,Poll);
    number(writer,",\"denominator\":",value.total_rows,meter,context,Poll);
    gs_administrative_output::raw(writer,"}",meter,context,Poll);
    number(writer,",\"changes_since_analyze\":",value.changes_since_analyze,meter,context,Poll);
    flag(writer,",\"sampled_estimates\":",value.sampled_estimates,meter,context,Poll);
    flag(writer,",\"stale\":",value.stale,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"columns\":[",meter,context,Poll);
    var cursor = gs_catalog::list(stored.columns,1024);
    if cursor.status != 0 { writer.status = cursor.status; return; }
    for i in cursor.count {
        if writer.status != 0 { return; }
        if !gs_work::spend(meter,context,1,Poll) { writer.status = meter.status; return; }
        let span = gs_catalog::next(stored.columns,cursor);
        if cursor.status != 0 { writer.status = cursor.status; return; }
        let bytes = stored.columns[span.offset..span.offset + span.length];
        if bytes.len < 64 { writer.status = gs_catalog::CORRUPT; return; }
        let descriptor, status = gs_value::decode_type(bytes[8..16]);
        if status != 0 { writer.status = status; return; }
        if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{",meter,context,Poll);
        number(writer,"\"column_id\":",gs_page::read_u64(bytes,0),meter,context,Poll);
        gs_administrative_output::raw(writer,",\"type\":",meter,context,Poll); describe_type(writer,descriptor,meter,context,Poll);
        number(writer,",\"sample_nulls\":",gs_page::read_u64(bytes,16),meter,context,Poll);
        number(writer,",\"sample_distinct_nonnull\":",gs_page::read_u64(bytes,24),meter,context,Poll);
        number(writer,",\"sample_singletons_nonnull\":",gs_page::read_u64(bytes,32),meter,context,Poll);
        flag(writer,",\"distinct_is_sampled\":",value.sampled_estimates,meter,context,Poll);
        var at: i64 = 40;
        for part in 4 {
            if !gs_work::spend(meter,context,1,Poll) { writer.status = meter.status; return; }
            if !gs_page::contains(bytes,at,4) { writer.status = gs_catalog::CORRUPT; return; }
            let length: i64 = gs_page::read_u32(bytes,at); at += 4;
            if !gs_page::contains(bytes,at,length) { writer.status = gs_catalog::CORRUPT; return; }
            if part == 0 { flag(writer,",\"has_minimum\":",length != 0,meter,context,Poll); }
            if part == 1 { flag(writer,",\"has_maximum\":",length != 0,meter,context,Poll); }
            if part >= 2 {
                let list = gs_catalog::list(bytes[at..at + length],256);
                if list.status != 0 { writer.status = list.status; return; }
                number(writer,if part == 2 { ",\"mcv_entries\":" } else { ",\"histogram_entries\":" },list.count as u64,meter,context,Poll);
            }
            at += length;
        }
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
    }
    gs_administrative_output::raw(writer,"],\"index_prefixes\":[",meter,context,Poll);
    if stored.metadata.len < 64 { writer.status = gs_catalog::CORRUPT; return; }
    let count: i64 = gs_page::read_u32(stored.metadata,56);
    if stored.metadata.len != 64 + count * gs_statistics::PREFIX_BYTES { writer.status = gs_catalog::CORRUPT; return; }
    for i in count {
        if writer.status != 0 { return; }
        let at = 64 + i * gs_statistics::PREFIX_BYTES;
        let index = gs_page::read_u64(stored.metadata,at); let terms = gs_page::read_u32(stored.metadata,at + 8);
        let decoded = gs_statistics::stored_prefix(stored,index,terms,meter,context,Poll);
        if decoded.status != 0 { writer.status = decoded.status; return; }
        let prefix = decoded.prefix;
        if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{",meter,context,Poll);
        number(writer,"\"index_id\":",decoded.index,meter,context,Poll);
        number(writer,",\"terms\":",prefix.terms as u64,meter,context,Poll);
        number(writer,",\"population\":",prefix.population,meter,context,Poll);
        number(writer,",\"sampled_rows\":",prefix.sampled,meter,context,Poll);
        number(writer,",\"leaf_pages\":",prefix.leaf_pages,meter,context,Poll);
        number(writer,",\"logical_bytes\":",prefix.logical_bytes,meter,context,Poll);
        number(writer,",\"sample_distinct\":",prefix.sample_distinct,meter,context,Poll);
        number(writer,",\"sample_null_tuples\":",prefix.sample_null_tuples,meter,context,Poll);
        number(writer,",\"sample_singletons\":",prefix.sample_singletons,meter,context,Poll);
        flag(writer,",\"distinct_is_sampled\":",prefix.distinct_is_sampled,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
    }
    gs_administrative_output::raw(writer,"]}",meter,context,Poll);
}
fn object<C,Poll>(writer: gs_administrative_output::Writer&, bytes: const u8[:], record: gs_catalog::Record,
    meter: gs_work::Meter&, context: C&) {
    gs_administrative_output::raw(writer,"{",meter,context,Poll); number(writer,"\"id\":",record.id,meter,context,Poll);
    number(writer,",\"kind\":",record.kind as u64,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"name\":",meter,context,Poll);
    gs_administrative_output::string(writer,gs_catalog::data(bytes,record,1),meter,context,Poll);
    if record.kind == gs_catalog::TABLE || record.kind == gs_catalog::VIEW {
        gs_administrative_output::raw(writer,",\"columns\":",meter,context,Poll);
        columns(writer,gs_catalog::data(bytes,record,if record.kind == gs_catalog::TABLE { 103 as u16 } else { 130 as u16 }),meter,context,Poll);
    }
    if record.kind == gs_catalog::TABLE {
        let root = gs_catalog::data(bytes,record,100); let layout = gs_catalog::data(bytes,record,102);
        if root.len != 8 || layout.len != 4 { writer.status = gs_catalog::CORRUPT; return; }
        number(writer,",\"root_page\":",gs_page::read_u64(root,0),meter,context,Poll);
        number(writer,",\"layout_version\":",gs_page::read_u32(layout,0) as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"constraint_ids\":",meter,context,Poll); id_list(writer,gs_catalog::data(bytes,record,105),meter,context,Poll);
    }
    if record.kind == gs_catalog::INDEX {
        let table = gs_catalog::data(bytes,record,110); let root = gs_catalog::data(bytes,record,111);
        let unique = gs_catalog::data(bytes,record,113); let constraint = gs_catalog::data(bytes,record,114);
        if table.len != 8 || root.len != 8 || unique.len != 4 || constraint.len != 8 { writer.status = gs_catalog::CORRUPT; return; }
        number(writer,",\"table_id\":",gs_page::read_u64(table,0),meter,context,Poll);
        number(writer,",\"root_page\":",gs_page::read_u64(root,0),meter,context,Poll);
        flag(writer,",\"unique\":",gs_page::read_u32(unique,0) != 0,meter,context,Poll);
        flag(writer,",\"hidden\":",gs_page::read_u64(constraint,0) != gs_catalog::MAX_ID,meter,context,Poll);
        number(writer,",\"constraint_id\":",gs_page::read_u64(constraint,0),meter,context,Poll);
        flag(writer,",\"partial\":",gs_catalog::data(bytes,record,115).len != 0,meter,context,Poll);
        number(writer,",\"predicate_expression_bytes\":",gs_catalog::data(bytes,record,115).len as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"terms\":",meter,context,Poll); index_terms(writer,gs_catalog::data(bytes,record,112),meter,context,Poll);
        gs_administrative_output::raw(writer,",\"include_column_ids\":",meter,context,Poll); id_list(writer,gs_catalog::data(bytes,record,116),meter,context,Poll);
    }
    if record.kind == gs_catalog::CONSTRAINT_OBJECT {
        let kind = gs_catalog::data(bytes,record,120); let table = gs_catalog::data(bytes,record,121);
        if kind.len != 2 || table.len != 8 { writer.status = gs_catalog::CORRUPT; return; }
        number(writer,",\"constraint_kind\":",gs_page::read_u16(kind,0) as u64,meter,context,Poll);
        number(writer,",\"table_id\":",gs_page::read_u64(table,0),meter,context,Poll);
        gs_administrative_output::raw(writer,",\"column_ids\":",meter,context,Poll); id_list(writer,gs_catalog::data(bytes,record,122),meter,context,Poll);
        number(writer,",\"definition_bytes\":",gs_catalog::data(bytes,record,123).len as u64,meter,context,Poll);
    }
    if record.kind == gs_catalog::TRIGGER {
        let table = gs_catalog::data(bytes,record,140); let event = gs_catalog::data(bytes,record,141);
        if table.len != 8 || event.len != 2 { writer.status = gs_catalog::CORRUPT; return; }
        number(writer,",\"table_id\":",gs_page::read_u64(table,0),meter,context,Poll);
        number(writer,",\"event\":",gs_page::read_u16(event,0) as u64,meter,context,Poll);
        flag(writer,",\"has_when\":",gs_catalog::data(bytes,record,142).len != 0,meter,context,Poll);
    }
    if record.kind == gs_catalog::STATISTICS {
        let table = gs_catalog::data(bytes,record,150); let sequence = gs_catalog::data(bytes,record,152);
        if table.len != 8 || sequence.len != 8 { writer.status = gs_catalog::CORRUPT; return; }
        number(writer,",\"table_id\":",gs_page::read_u64(table,0),meter,context,Poll);
        gs_administrative_output::raw(writer,",\"summary\":",meter,context,Poll);
        let stored = gs_statistics::decode_view(gs_catalog::data(bytes,record,153),gs_page::read_u64(sequence,0),meter,context,Poll);
        summary(writer,stored,meter,context,Poll);
    }
    gs_administrative_output::raw(writer,"}",meter,context,Poll);
}
fn render<C,Poll>(writer: gs_administrative_output::Writer&, schema: const gs_catalog::View&, metadata: Metadata,
    meter: gs_work::Meter&, context: C&) {
    if !gs_work::spend(meter,context,1,Poll) { writer.status = meter.status; return; }
    gs_administrative_output::raw(writer,"{\"version\":1",meter,context,Poll);
    number(writer,",\"schema_epoch\":",metadata.schema_epoch,meter,context,Poll);
    number(writer,",\"statistics_generation\":",metadata.statistics_generation,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"objects\":[",meter,context,Poll);
    for i in schema.entries.len {
        if writer.status != 0 { return; }
        if !gs_work::spend(meter,context,1,Poll) { writer.status = meter.status; return; }
        let entry = schema.entries[i];
        if !gs_page::contains(schema.bytes,entry.offset,entry.length) { writer.status = gs_catalog::CORRUPT; return; }
        let bytes = schema.bytes[entry.offset..entry.offset + entry.length];
        let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { writer.status = record.status; return; }
        if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
        object(writer,bytes,record,meter,context,Poll);
    }
    gs_administrative_output::raw(writer,"]}",meter,context,Poll);
}
fn required_size<C,Poll>(schema: const gs_catalog::View&, metadata: Metadata,
    meter: gs_work::Meter&, context: C&) -> gs_administrative_output::Result {
    var empty: u8[0] = []; var writer = gs_administrative_output::Writer { output: empty };
    render(writer,schema,metadata,meter,context,Poll); return gs_administrative_output::finish(writer);
}
fn copy<C,Poll>(schema: const gs_catalog::View&, metadata: Metadata,
    broker: const gs_memory::Broker&, lease: gs_host::Lease, output: u8[:],
    meter: gs_work::Meter&, context: C&) -> gs_administrative_output::Result {
    let sized = required_size(schema,metadata,meter,context,Poll); if sized.status != 0 { return sized; }
    if output.len < sized.required { return gs_administrative_output::Result { status: gs_catalog::LIMIT, required: sized.required }; }
    if !gs_administrative_output::admitted(broker,lease,output) { return gs_administrative_output::Result { status: gs_catalog::MISUSE, required: sized.required }; }
    let aliases = gs_bytes::overlaps_metered(output,schema.bytes,meter,context,Poll);
    if meter.status != 0 { return gs_administrative_output::Result { status: meter.status, required: sized.required }; }
    if aliases { return gs_administrative_output::Result { status: gs_catalog::MISUSE, required: sized.required }; }
    var writer = gs_administrative_output::Writer { output: output, copying: true };
    render(writer,schema,metadata,meter,context,Poll);
    var result = gs_administrative_output::finish(writer); result.required = sized.required; return result;
}
