import .administrative_output;
import .query_catalog;
import .query_execute;
import .parser;
namespace gs_explain;

// PDF §§21,23. Metadata-only graph traversal; never imports a source adapter
// or invokes executor ports. JSON syntax: RFC 8259, administrative_output.goose.
// Memory models use the CURRENT admission formulas in query_join.goose::open,
// query_sort.goose::metadata_bytes, query_rows.goose::open and executor presence
// capacity (memory_bytes/64). They are conservative estimates, NOT measured
// peaks or broker grants. Sort/merge and hash algorithm sources are cited in
// those modules. O(nodes*catalog entries + VM instructions + output), O(1)
// auxiliary storage; all variable walks share the operation's gs_work Meter.
const TEXT: u8 = 1;
const JSON: u8 = 2;
const VERSION: u32 = 1;
const MAX_U64: u64 = 18446744073709551615;
// Capture once with the prepared plan and retain unchanged until reprepare.
// Pin plan and schema during each call; later calls may use a new catalog View
// at the SAME schema epoch. Captured generation/warnings never get recomputed.
// temporary_bytes_limit is the actual host-authorized quota, not an estimate.
struct ExplainMetadata {
    status: i32 = 0, statistics_generation: u64 = 0,
    options: gs_query_execute::Options = gs_query_execute::Options {},
    temporary_bytes_limit: u64 = 0, statistics_absent: bool = false, statistics_stale: bool = false,
    statement_kind: i32 = 0, object: u64 = 0, target_count: i64 = 0,
    schema_epoch: u64 = 0, function_epoch: u64 = 0, explain_depth: u32 = 0,
    columns: i64 = 0, constraints: i64 = 0, indexes: i64 = 0, allocations: i64 = 0,
    rewrite: bool = false, drop_object: u64 = 0
}
fn capture<C,Poll>(plan: const gs_relational::View&, schema: const gs_catalog::View&,
    statistics_generation: u64, options: gs_query_execute::Options, temporary_bytes_limit: u64,
    meter: gs_work::Meter&, context: C&) -> ExplainMetadata {
    var metadata = ExplainMetadata { statistics_generation: statistics_generation, options: options,
        temporary_bytes_limit: temporary_bytes_limit };
    for node in plan.nodes {
        if !gs_work::spend(meter,context,1,Poll) { metadata.status = meter.status; return metadata; }
        if node.kind != gs_relational::SCAN { continue; }
        if node.spec < 0 || node.spec >= plan.sources.len { metadata.status = gs_catalog::MISUSE; return metadata; }
        let stored = gs_query_catalog::table_statistics(schema,plan.sources[node.spec].object_id,meter,context,Poll);
        if stored.status != 0 { metadata.status = stored.status; return metadata; }
        metadata.statistics_absent = metadata.statistics_absent || stored.summary.absent;
        metadata.statistics_stale = metadata.statistics_stale || (!stored.summary.absent && stored.summary.stale);
    }
    return metadata;
}
fn kind(value: u8) -> const u8[:] {
    if value == gs_relational::UNIT { return "UNIT"; }
    if value == gs_relational::VALUES { return "VALUES"; }
    if value == gs_relational::SCAN { return "SCAN"; }
    if value == gs_relational::PROVIDER { return "PROVIDER"; }
    if value == gs_relational::JOIN { return "JOIN"; }
    if value == gs_relational::FILTER { return "FILTER"; }
    if value == gs_relational::PROJECT { return "PROJECT"; }
    if value == gs_relational::GROUP { return "GROUP"; }
    if value == gs_relational::DISTINCT { return "DISTINCT"; }
    if value == gs_relational::SORT { return "SORT"; }
    if value == gs_relational::LIMIT { return "LIMIT"; }
    if value == gs_relational::SET { return "SET"; }
    if value == gs_relational::WINDOW { return "WINDOW"; }
    if value == gs_relational::CTE_READ { return "CTE_READ"; }
    if value == gs_relational::RECURSIVE_READ { return "RECURSIVE_READ"; }
    if value == gs_relational::INDEX_UNION { return "INDEX_UNION"; }
    if value == gs_relational::JOIN_CHOICE { return "JOIN_CHOICE"; }
    return "INVALID";
}
fn add(a: u64, b: u64) -> u64 { return if a > MAX_U64 - b { MAX_U64 } else { a + b }; }
fn multiply(a: u64, b: u64) -> u64 { return if b != 0 && a > MAX_U64 / b { MAX_U64 } else { a * b }; }
fn minimum(a: u64, b: u64) -> u64 { return if a < b { a } else { b }; }
fn spill_capable(plan: const gs_relational::View&, node: gs_relational::Node) -> bool {
    return node.kind == gs_relational::JOIN || node.kind == gs_relational::GROUP || node.kind == gs_relational::DISTINCT ||
        (node.kind == gs_relational::SORT && !gs_query_execute::ordered_input(plan,node,false)) ||
        node.kind == gs_relational::SET || node.kind == gs_relational::WINDOW ||
        node.kind == gs_relational::CTE_READ || node.kind == gs_relational::RECURSIVE_READ || node.kind == gs_relational::PROVIDER;
}
struct Memory { bytes: u64 = 0, materialization: u64 = 0, spill: u64 = 0 }
fn memory<C,Poll>(plan: const gs_relational::View&, node: gs_relational::Node, metadata: const ExplainMetadata&,
    meter: gs_work::Meter&, context: C&) -> Memory {
    let options = metadata.options; let grant = options.memory_bytes as u64; let hard = options.hard_row_bytes as u64;
    let fields = node.required.count as u64;
    // Executor node cells, scratch and output are separate from operator run caps.
    var result = Memory { bytes: add(multiply(hard,2),add(options.expression_bytes as u64,multiply(fields,128))) };
    if !spill_capable(plan,node) { return result; }
    var data = node.estimated_bytes; var rows = node.estimated_rows;
    if node.left >= 0 {
        data = plan.nodes[node.left].estimated_bytes; rows = plan.nodes[node.left].estimated_rows;
    }
    if node.right >= 0 { data = add(data,plan.nodes[node.right].estimated_bytes); rows = add(rows,plan.nodes[node.right].estimated_rows); }
    result.materialization = add(data,multiply(rows,4));
    let live = minimum(result.materialization,grant);
    // Row-store block payload, framing directory and rounded decoder/schema cells.
    let blocks = live / gs_query_rows::BLOCK_BYTES as u64 + 1;
    let cells = ((fields + 63) / 64) * 64;
    result.bytes = add(result.bytes,add(live,add(gs_query_rows::STORE_CHARGE,
        add(multiply(blocks,gs_query_rows::BLOCK_CHARGE),multiply(cells,gs_query_rows::TYPE_CHARGE + gs_query_rows::VALUE_CHARGE)))));
    if node.kind == gs_relational::JOIN || node.kind == gs_relational::GROUP || node.kind == gs_relational::DISTINCT || node.kind == gs_relational::SET {
        let capacity = grant / 64; var buckets: u64 = 1;
        while buckets < capacity * 2 {
            if !gs_work::spend(meter,context,1,Poll) { return result; }
            buckets *= 2;
        }
        result.bytes = add(result.bytes,add(256,add(multiply(capacity,24),multiply(buckets,8))));
    }
    if node.kind == gs_relational::SORT || node.kind == gs_relational::GROUP || node.kind == gs_relational::DISTINCT ||
        node.kind == gs_relational::SET || node.kind == gs_relational::WINDOW || node.kind == gs_relational::JOIN {
        let directory = multiply(minimum(rows,grant / gs_query_sort::ROW_CHARGE),gs_query_sort::ROW_CHARGE);
        result.bytes = add(result.bytes,add(gs_query_sort::ENTRY_CHARGE,add(grant,add(directory,
            add(multiply(cells,gs_query_sort::TYPE_CHARGE + gs_query_sort::KEY_CHARGE),
                multiply(options.merge_fan_in as u64,hard))))));
    }
    result.spill = if result.materialization > grant { result.materialization - grant } else { 0 };
    return result;
}
fn ids<C,Poll>(writer: gs_administrative_output::Writer&, plan: const gs_relational::View&, span: gs_relational::Span,
    meter: gs_work::Meter&, context: C&) {
    if !gs_relational::contains(span,plan.ids.len) { writer.status = gs_catalog::MISUSE; return; }
    gs_administrative_output::raw(writer,"[",meter,context,Poll);
    for i in span.count {
        if writer.status != 0 { return; }
        if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
        gs_administrative_output::signed(writer,plan.ids[span.start + i],meter,context,Poll);
    }
    gs_administrative_output::raw(writer,"]",meter,context,Poll);
}
fn name<C,Poll>(writer: gs_administrative_output::Writer&, schema: const gs_catalog::View&, object: u64,
    meter: gs_work::Meter&, context: C&) {
    if !gs_work::spend(meter,context,1,Poll) { writer.status = meter.status; return; }
    let bytes = gs_catalog::lookup_id(schema,object);
    if bytes.len == 0 { writer.status = gs_catalog::CORRUPT; return; }
    let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 { writer.status = record.status; return; }
    gs_administrative_output::string(writer,gs_catalog::data(bytes,record,1),meter,context,Poll);
}
fn ordering<C,Poll>(writer: gs_administrative_output::Writer&, plan: const gs_relational::View&, span: gs_relational::Span,
    meter: gs_work::Meter&, context: C&) {
    if !gs_relational::contains(span,plan.order_terms.len) { writer.status = gs_catalog::MISUSE; return; }
    gs_administrative_output::raw(writer,"[",meter,context,Poll);
    for i in span.count {
        if writer.status != 0 { return; }
        let term = plan.order_terms[span.start + i];
        if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{\"expression_id\":",meter,context,Poll);
        gs_administrative_output::signed(writer,term.expression,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"descending\":",meter,context,Poll);
        gs_administrative_output::boolean(writer,term.descending,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"nulls_first\":",meter,context,Poll);
        gs_administrative_output::boolean(writer,term.nulls_first,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
    }
    gs_administrative_output::raw(writer,"]",meter,context,Poll);
}
fn source_path(kind_id: u8, source: const gs_relational::Source&) -> const u8[:] {
    return if kind_id == gs_relational::PROVIDER { "provider" }
        else if kind_id == gs_relational::INDEX_UNION { "row_id_union" }
        else if source.row_identity >= 0 { if source.index_id == 0 { "row_id_lookup" } else { "index_row_ids" } }
        else if source.index_id == 0 { "table_scan" }
        else if !source.covering { if source.bound_count == 0 { "index_scan" } else { "index_interval" } }
        else if source.bound_count == 0 { "covering_index_scan" } else { "covering_index_interval" };
}

fn node<C,Poll>(writer: gs_administrative_output::Writer&, plan: const gs_relational::View&, schema: const gs_catalog::View&,
    id: i64, metadata: const ExplainMetadata&, meter: gs_work::Meter&, context: C&) {
    let item = plan.nodes[id];
    if item.left < -1 || item.left >= plan.nodes.len || item.right < -1 || item.right >= plan.nodes.len || item.required.count < 0 { writer.status = gs_catalog::MISUSE; return; }
    if item.kind == gs_relational::SORT && (item.spec < 0 || item.spec >= plan.sorts.len) { writer.status = gs_catalog::MISUSE; return; }
    gs_administrative_output::raw(writer,"{\"id\":",meter,context,Poll); gs_administrative_output::signed(writer,id,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"operator\":",meter,context,Poll); gs_administrative_output::string(writer,kind(item.kind),meter,context,Poll);
    gs_administrative_output::raw(writer,",\"left\":",meter,context,Poll); gs_administrative_output::signed(writer,item.left,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"right\":",meter,context,Poll); gs_administrative_output::signed(writer,item.right,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"estimated_rows\":",meter,context,Poll); gs_administrative_output::unsigned(writer,item.estimated_rows,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"estimated_output_data_bytes\":",meter,context,Poll); gs_administrative_output::unsigned(writer,item.estimated_bytes,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"projected_fields\":",meter,context,Poll); ids(writer,plan,item.fields,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"required_fields\":",meter,context,Poll); ids(writer,plan,item.required,meter,context,Poll);
    var order = gs_relational::Span {}; var predicate: i64 = -1;
    gs_administrative_output::raw(writer,",\"access_path\":",meter,context,Poll);
    if item.kind == gs_relational::SCAN || item.kind == gs_relational::PROVIDER || item.kind == gs_relational::INDEX_UNION {
        if item.spec < 0 || item.spec >= plan.sources.len { writer.status = gs_catalog::MISUSE; return; }
        let source = plan.sources[item.spec];
        gs_administrative_output::string(writer,source_path(item.kind,source),meter,context,Poll);
        gs_administrative_output::raw(writer,",\"object_id\":",meter,context,Poll); gs_administrative_output::unsigned(writer,source.object_id,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"object_name\":",meter,context,Poll);
        if item.kind != gs_relational::PROVIDER { name(writer,schema,source.object_id,meter,context,Poll); }
        else {
            if !gs_relational::contains(source.name,plan.bytes.len) { writer.status = gs_catalog::MISUSE; return; }
            gs_administrative_output::string(writer,plan.bytes[source.name.start..source.name.start + source.name.count],meter,context,Poll);
        }
        gs_administrative_output::raw(writer,",\"index_id\":",meter,context,Poll); gs_administrative_output::unsigned(writer,source.index_id,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"index_name\":",meter,context,Poll);
        if source.index_id == 0 { gs_administrative_output::raw(writer,"null",meter,context,Poll); } else { name(writer,schema,source.index_id,meter,context,Poll); }
        if source.index_id != 0 {
            gs_administrative_output::raw(writer,",\"index_reverse\":",meter,context,Poll);
            gs_administrative_output::boolean(writer,source.index_reverse,meter,context,Poll);
        }
        gs_administrative_output::raw(writer,",\"argument_expression_ids\":",meter,context,Poll); ids(writer,plan,source.arguments,meter,context,Poll);
        if source.row_identity >= 0 {
            gs_administrative_output::raw(writer,",\"row_identity_field_id\":",meter,context,Poll);
            gs_administrative_output::signed(writer,source.row_identity,meter,context,Poll);
        }
        gs_administrative_output::raw(writer,",\"index_bounds\":[",meter,context,Poll);
        if source.bound_count < 0 || source.bound_count > source.bounds.len { writer.status = gs_catalog::MISUSE; return; }
        for b in source.bound_count {
            if writer.status != 0 { return; } let bound = source.bounds[b];
            if b != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
            gs_administrative_output::raw(writer,"{\"term\":",meter,context,Poll); gs_administrative_output::signed(writer,bound.term,meter,context,Poll);
            gs_administrative_output::raw(writer,",\"argument\":",meter,context,Poll); gs_administrative_output::signed(writer,bound.argument,meter,context,Poll);
            gs_administrative_output::raw(writer,",\"operation\":",meter,context,Poll); gs_administrative_output::unsigned(writer,bound.operation as u64,meter,context,Poll);
            gs_administrative_output::raw(writer,"}",meter,context,Poll);
        }
        gs_administrative_output::raw(writer,"]",meter,context,Poll);
    } else if item.kind == gs_relational::JOIN {
        if item.spec < 0 || item.spec >= plan.joins.len { writer.status = gs_catalog::MISUSE; return; }
        let join = plan.joins[item.spec]; predicate = join.predicate;
        gs_administrative_output::string(writer,if join.access_path == gs_relational::HASH { "hash_join" } else if join.access_path == gs_relational::INDEXED { "indexed_nested_loop" } else { "nested_loop" },meter,context,Poll);
        gs_administrative_output::raw(writer,",\"join_kind\":",meter,context,Poll); gs_administrative_output::unsigned(writer,join.kind as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"left_key_expression_ids\":",meter,context,Poll); ids(writer,plan,join.left_keys,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"right_key_expression_ids\":",meter,context,Poll); ids(writer,plan,join.right_keys,meter,context,Poll);
    } else if item.kind == gs_relational::JOIN_CHOICE {
        gs_administrative_output::string(writer,if item.spec == gs_relational::SUBSET_DP { "connected_subset_dp" } else { "join_beam" },meter,context,Poll);
    } else {
        gs_administrative_output::string(writer,if gs_query_execute::ordered_input(plan,item,false) { "index_order" } else { "operator" },meter,context,Poll);
    }
    if item.kind == gs_relational::FILTER { predicate = item.spec; }
    if item.kind == gs_relational::SORT {
        order = plan.sorts[item.spec].terms;
    }
    if item.kind == gs_relational::WINDOW {
        if item.spec < 0 || item.spec >= plan.windows.len { writer.status = gs_catalog::MISUSE; return; } order = plan.windows[item.spec].order;
    }
    gs_administrative_output::raw(writer,",\"predicate_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,predicate,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"ordering\":",meter,context,Poll); ordering(writer,plan,order,meter,context,Poll);
    if item.kind == gs_relational::PROJECT {
        if item.spec < 0 || item.spec >= plan.projections.len { writer.status = gs_catalog::MISUSE; return; }
        gs_administrative_output::raw(writer,",\"projection_expression_ids\":",meter,context,Poll); ids(writer,plan,plan.projections[item.spec].expressions,meter,context,Poll);
        let stored = plan.projections[item.spec].index_fields;
        if stored.count != 0 {
            gs_administrative_output::raw(writer,",\"index_projection_field_ids\":",meter,context,Poll);
            ids(writer,plan,stored,meter,context,Poll);
        }
    }
    if item.kind == gs_relational::GROUP {
        if item.spec < 0 || item.spec >= plan.groups.len { writer.status = gs_catalog::MISUSE; return; }
        let group = plan.groups[item.spec];
        gs_administrative_output::raw(writer,",\"group_key_expression_ids\":",meter,context,Poll); ids(writer,plan,group.keys,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"aggregate_ids\":",meter,context,Poll); ids(writer,plan,group.aggregates,meter,context,Poll);
    }
    if item.kind == gs_relational::WINDOW {
        let window = plan.windows[item.spec];
        gs_administrative_output::raw(writer,",\"partition_expression_ids\":",meter,context,Poll); ids(writer,plan,window.partition,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"window_call_ids\":",meter,context,Poll); ids(writer,plan,window.calls,meter,context,Poll);
    }
    if item.kind == gs_relational::LIMIT {
        if item.spec < 0 || item.spec >= plan.limits.len { writer.status = gs_catalog::MISUSE; return; }
        gs_administrative_output::raw(writer,",\"limit_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,plan.limits[item.spec].limit,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"offset_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,plan.limits[item.spec].offset,meter,context,Poll);
    }
    if item.kind == gs_relational::SET {
        if item.spec < 0 || item.spec >= plan.sets.len { writer.status = gs_catalog::MISUSE; return; }
        gs_administrative_output::raw(writer,",\"set_kind\":",meter,context,Poll); gs_administrative_output::unsigned(writer,plan.sets[item.spec].kind as u64,meter,context,Poll);
    }
    if item.kind == gs_relational::CTE_READ || item.kind == gs_relational::RECURSIVE_READ {
        if item.spec < 0 || item.spec >= plan.cte_reads.len { writer.status = gs_catalog::MISUSE; return; }
        gs_administrative_output::raw(writer,",\"cte_id\":",meter,context,Poll); gs_administrative_output::signed(writer,plan.cte_reads[item.spec].cte,meter,context,Poll);
    }
    let estimated = memory(plan,item,metadata,meter,context,Poll);
    if meter.status != 0 { writer.status = meter.status; return; }
    gs_administrative_output::raw(writer,",\"memory\":{\"conservative_estimated_operator_bytes\":",meter,context,Poll);
    gs_administrative_output::unsigned(writer,estimated.bytes,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"estimated_materialization_data_bytes\":",meter,context,Poll); gs_administrative_output::unsigned(writer,estimated.materialization,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"configured_run_memory_bytes\":",meter,context,Poll); gs_administrative_output::unsigned(writer,metadata.options.memory_bytes as u64,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"estimated_spill_data_bytes\":",meter,context,Poll); gs_administrative_output::unsigned(writer,estimated.spill,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"spill_capable\":",meter,context,Poll); gs_administrative_output::boolean(writer,spill_capable(plan,item),meter,context,Poll);
    gs_administrative_output::raw(writer,",\"spill_authorized\":",meter,context,Poll);
    gs_administrative_output::boolean(writer,metadata.options.temp_parent != 0 && metadata.temporary_bytes_limit != 0,meter,context,Poll);
    gs_administrative_output::raw(writer,"}}",meter,context,Poll);
}
fn expression<C,Poll>(writer: gs_administrative_output::Writer&, plan: const gs_relational::View&, id: i64,
    meter: gs_work::Meter&, context: C&) {
    let item = plan.expressions[id];
    if !gs_relational::contains(item.instructions,plan.instructions.len) || !gs_relational::contains(item.registers,plan.register_types.len) { writer.status = gs_catalog::MISUSE; return; }
    gs_administrative_output::raw(writer,"{\"id\":",meter,context,Poll); gs_administrative_output::signed(writer,id,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"register_count\":",meter,context,Poll); gs_administrative_output::signed(writer,item.registers.count,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"type_tag\":",meter,context,Poll); gs_administrative_output::unsigned(writer,item.descriptor.tag as u64,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"input_operand_ids\":",meter,context,Poll); ids(writer,plan,item.inputs,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"instructions\":[",meter,context,Poll);
    for i in item.instructions.count {
        if writer.status != 0 { return; } let instruction = plan.instructions[item.instructions.start + i];
        if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{\"pc\":",meter,context,Poll); gs_administrative_output::signed(writer,i,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"opcode\":",meter,context,Poll); gs_administrative_output::unsigned(writer,instruction.opcode as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"destination\":",meter,context,Poll); gs_administrative_output::signed(writer,instruction.destination,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"a\":",meter,context,Poll); gs_administrative_output::signed(writer,instruction.a,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"b\":",meter,context,Poll); gs_administrative_output::signed(writer,instruction.b,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"c\":",meter,context,Poll); gs_administrative_output::signed(writer,instruction.c,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"pool_index\":",meter,context,Poll); gs_administrative_output::signed(writer,instruction.index,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"target\":",meter,context,Poll); gs_administrative_output::signed(writer,instruction.target,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"builtin_id\":",meter,context,Poll); gs_administrative_output::unsigned(writer,instruction.function_id as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
    }
    gs_administrative_output::raw(writer,"]}",meter,context,Poll);
}
fn column_name<C,Poll>(writer: gs_administrative_output::Writer&, schema: const gs_catalog::View&, object: u64, column: u64,
    meter: gs_work::Meter&, context: C&) {
    if object == 0 || column == 0 { gs_administrative_output::raw(writer,"null",meter,context,Poll); return; }
    let bytes = gs_catalog::lookup_id(schema,object);
    if bytes.len == 0 { writer.status = gs_catalog::CORRUPT; return; }
    let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 { writer.status = record.status; return; }
    let data = gs_catalog::data(bytes,record,if record.kind == gs_catalog::TABLE { 103 as u16 } else { 130 as u16 });
    var cursor = gs_catalog::list(data,1024);
    if cursor.status != 0 { writer.status = cursor.status; return; }
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { writer.status = meter.status; return; }
        let span = gs_catalog::next(data,cursor);
        if cursor.status != 0 { writer.status = cursor.status; return; }
        let item = data[span.offset..span.offset + span.length];
        let field = gs_query_catalog::column_view(item,meter,context,Poll);
        if field.status != 0 { writer.status = field.status; return; }
        if field.id == column {
            gs_administrative_output::string(writer,item[field.name.offset..field.name.offset + field.name.length],meter,context,Poll); return;
        }
    }
    // The synthetic row ID is not a stored catalog column.
    gs_administrative_output::raw(writer,"null",meter,context,Poll);
}
fn text_node<C,Poll>(writer: gs_administrative_output::Writer&, plan: const gs_relational::View&, schema: const gs_catalog::View&,
    id: i64, metadata: const ExplainMetadata&, meter: gs_work::Meter&, context: C&) {
    let item = plan.nodes[id];
    if item.left < -1 || item.left >= plan.nodes.len || item.right < -1 || item.right >= plan.nodes.len || item.required.count < 0 { writer.status = gs_catalog::MISUSE; return; }
    if item.kind == gs_relational::SORT && (item.spec < 0 || item.spec >= plan.sorts.len) { writer.status = gs_catalog::MISUSE; return; }
    gs_administrative_output::raw(writer,"Operator #",meter,context,Poll); gs_administrative_output::signed(writer,id,meter,context,Poll);
    gs_administrative_output::raw(writer," ",meter,context,Poll); gs_administrative_output::raw(writer,kind(item.kind),meter,context,Poll);
    gs_administrative_output::raw(writer," left=#",meter,context,Poll); gs_administrative_output::signed(writer,item.left,meter,context,Poll);
    gs_administrative_output::raw(writer," right=#",meter,context,Poll); gs_administrative_output::signed(writer,item.right,meter,context,Poll);
    gs_administrative_output::raw(writer," spec=",meter,context,Poll); gs_administrative_output::signed(writer,item.spec,meter,context,Poll);
    gs_administrative_output::raw(writer,"\n  estimated_rows=",meter,context,Poll); gs_administrative_output::unsigned(writer,item.estimated_rows,meter,context,Poll);
    gs_administrative_output::raw(writer," estimated_output_data_bytes=",meter,context,Poll); gs_administrative_output::unsigned(writer,item.estimated_bytes,meter,context,Poll);
    gs_administrative_output::raw(writer,"\n  projected fields=",meter,context,Poll); ids(writer,plan,item.fields,meter,context,Poll);
    gs_administrative_output::raw(writer," required fields=",meter,context,Poll); ids(writer,plan,item.required,meter,context,Poll);
    var predicate: i64 = -1; var terms = gs_relational::Span {};
    if item.kind == gs_relational::SCAN || item.kind == gs_relational::PROVIDER || item.kind == gs_relational::INDEX_UNION {
        if item.spec < 0 || item.spec >= plan.sources.len { writer.status = gs_catalog::MISUSE; return; }
        let source = plan.sources[item.spec];
        gs_administrative_output::raw(writer,"\n  access path=",meter,context,Poll);
        gs_administrative_output::raw(writer,source_path(item.kind,source),meter,context,Poll);
        gs_administrative_output::raw(writer," object=",meter,context,Poll);
        if item.kind != gs_relational::PROVIDER { name(writer,schema,source.object_id,meter,context,Poll); }
        else {
            if !gs_relational::contains(source.name,plan.bytes.len) { writer.status = gs_catalog::MISUSE; return; }
            gs_administrative_output::string(writer,plan.bytes[source.name.start..source.name.start + source.name.count],meter,context,Poll);
        }
        gs_administrative_output::raw(writer," object ID=",meter,context,Poll); gs_administrative_output::unsigned(writer,source.object_id,meter,context,Poll);
        gs_administrative_output::raw(writer," index=",meter,context,Poll);
        if source.index_id == 0 { gs_administrative_output::raw(writer,"none",meter,context,Poll); } else { name(writer,schema,source.index_id,meter,context,Poll); }
        gs_administrative_output::raw(writer," index ID=",meter,context,Poll); gs_administrative_output::unsigned(writer,source.index_id,meter,context,Poll);
        if source.index_id != 0 { gs_administrative_output::raw(writer,if source.index_reverse { " traversal=backward" } else { " traversal=forward" },meter,context,Poll); }
        gs_administrative_output::raw(writer," argument expressions=",meter,context,Poll); ids(writer,plan,source.arguments,meter,context,Poll);
    }
    if item.kind == gs_relational::JOIN {
        if item.spec < 0 || item.spec >= plan.joins.len { writer.status = gs_catalog::MISUSE; return; }
        let join = plan.joins[item.spec]; predicate = join.predicate;
        gs_administrative_output::raw(writer,"\n  access path=",meter,context,Poll);
        gs_administrative_output::raw(writer,if join.access_path == gs_relational::HASH { "hash_join" } else if join.access_path == gs_relational::INDEXED { "indexed_nested_loop" } else { "nested_loop" },meter,context,Poll);
        gs_administrative_output::raw(writer," join kind=",meter,context,Poll); gs_administrative_output::unsigned(writer,join.kind as u64,meter,context,Poll);
        gs_administrative_output::raw(writer," left key expressions=",meter,context,Poll); ids(writer,plan,join.left_keys,meter,context,Poll);
        gs_administrative_output::raw(writer," right key expressions=",meter,context,Poll); ids(writer,plan,join.right_keys,meter,context,Poll);
    }
    if item.kind == gs_relational::JOIN_CHOICE {
        gs_administrative_output::raw(writer,if item.spec == gs_relational::SUBSET_DP { "\n  access path=connected_subset_dp" } else { "\n  access path=join_beam" },meter,context,Poll);
    }
    if item.kind == gs_relational::FILTER { predicate = item.spec; }
    if item.kind == gs_relational::SORT {
        terms = plan.sorts[item.spec].terms;
        if gs_query_execute::ordered_input(plan,item,false) { gs_administrative_output::raw(writer,"\n  access path=index_order",meter,context,Poll); }
    }
    if item.kind == gs_relational::WINDOW {
        if item.spec < 0 || item.spec >= plan.windows.len { writer.status = gs_catalog::MISUSE; return; } terms = plan.windows[item.spec].order;
    }
    gs_administrative_output::raw(writer,"\n  predicate expression=#",meter,context,Poll); gs_administrative_output::signed(writer,predicate,meter,context,Poll);
    gs_administrative_output::raw(writer," ordering=",meter,context,Poll); ordering(writer,plan,terms,meter,context,Poll);
    let estimate = memory(plan,item,metadata,meter,context,Poll);
    if meter.status != 0 { writer.status = meter.status; return; }
    gs_administrative_output::raw(writer,"\n  conservative estimated memory bytes=",meter,context,Poll); gs_administrative_output::unsigned(writer,estimate.bytes,meter,context,Poll);
    gs_administrative_output::raw(writer," materialization data bytes=",meter,context,Poll); gs_administrative_output::unsigned(writer,estimate.materialization,meter,context,Poll);
    gs_administrative_output::raw(writer," configured run cap=",meter,context,Poll); gs_administrative_output::signed(writer,metadata.options.memory_bytes,meter,context,Poll);
    gs_administrative_output::raw(writer," estimated spill data bytes=",meter,context,Poll); gs_administrative_output::unsigned(writer,estimate.spill,meter,context,Poll);
    gs_administrative_output::raw(writer," spill capable=",meter,context,Poll); gs_administrative_output::boolean(writer,spill_capable(plan,item),meter,context,Poll);
    gs_administrative_output::raw(writer," authorized=",meter,context,Poll); gs_administrative_output::boolean(writer,metadata.options.temp_parent != 0 && metadata.temporary_bytes_limit != 0,meter,context,Poll);
    gs_administrative_output::raw(writer,"\n",meter,context,Poll);
}
fn render<C,Poll>(writer: gs_administrative_output::Writer&, plan: const gs_relational::View&, schema: const gs_catalog::View&,
    metadata: const ExplainMetadata&, format: u8, meter: gs_work::Meter&, context: C&) {
    if !gs_work::spend(meter,context,1,Poll) { writer.status = meter.status; return; }
    if metadata.status != 0 { writer.status = metadata.status; return; }
    // Scalar-only DML has stored VM expressions, but no relational source root.
    let scalar_write = plan.root == -1 && (metadata.statement_kind == gs_parser::INSERT ||
        metadata.statement_kind == gs_parser::UPDATE || metadata.statement_kind == gs_parser::DELETE);
    if (format != TEXT && format != JSON) || (!scalar_write && (plan.root < 0 || plan.root >= plan.nodes.len)) ||
        metadata.options.memory_bytes < 4096 || metadata.options.memory_bytes > gs_memory::MAX_LIMIT as i64 ||
        metadata.options.hard_row_bytes < 4096 || metadata.options.hard_row_bytes > gs_value::MAX_ROW_BYTES ||
        metadata.options.expression_bytes < 0 || metadata.options.expression_bytes > metadata.options.hard_row_bytes ||
        metadata.options.nesting < 1 || metadata.options.recursive_rows > 9223372036854775807 || metadata.options.recursive_iterations == 0 ||
        metadata.options.merge_fan_in < 2 || metadata.options.merge_fan_in > gs_query_order::MAX_FAN_IN { writer.status = gs_catalog::MISUSE; return; }
    if format == TEXT { gs_administrative_output::raw(writer,"EXPLAIN TEXT version 1; estimates, not execution measurements\n",meter,context,Poll); }
    gs_administrative_output::raw(writer,"{\"version\":1,\"statistics_generation\":",meter,context,Poll); gs_administrative_output::unsigned(writer,metadata.statistics_generation,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"schema_epoch\":",meter,context,Poll); gs_administrative_output::unsigned(writer,plan.schema_epoch,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"function_epoch\":",meter,context,Poll); gs_administrative_output::unsigned(writer,plan.function_epoch,meter,context,Poll);
    statement_identity(writer,metadata,meter,context,Poll);
    configuration(writer,metadata,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"root\":",meter,context,Poll);
    if scalar_write { gs_administrative_output::raw(writer,"null",meter,context,Poll); }
    else { gs_administrative_output::signed(writer,plan.root,meter,context,Poll); }
    warnings(writer,metadata,meter,context,Poll);
    if format == JSON { gs_administrative_output::raw(writer,",\"operators\":[",meter,context,Poll); }
    else { gs_administrative_output::raw(writer,"}\n",meter,context,Poll); }
    for i in plan.nodes.len {
        if writer.status != 0 { return; }
        if format == JSON {
            if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); }
            node(writer,plan,schema,i,metadata,meter,context,Poll);
        } else { text_node(writer,plan,schema,i,metadata,meter,context,Poll); }
    }
    if format == JSON { gs_administrative_output::raw(writer,"],\"fields\":[",meter,context,Poll); }
    for i in plan.fields.len {
        if writer.status != 0 { return; } let field = plan.fields[i];
        if format == JSON { if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); } }
        else { gs_administrative_output::raw(writer,"Field ",meter,context,Poll); }
        // Field.name may contain an unaliased expression's SQL/literals. Never
        // expose it; stable field identity and catalog column names are safe.
        gs_administrative_output::raw(writer,"{\"id\":",meter,context,Poll); gs_administrative_output::signed(writer,i,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"object_id\":",meter,context,Poll); gs_administrative_output::unsigned(writer,field.object_id,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"column_id\":",meter,context,Poll); gs_administrative_output::unsigned(writer,field.column_id,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"column_name\":",meter,context,Poll);
        column_name(writer,schema,field.object_id,field.column_id,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"type_tag\":",meter,context,Poll); gs_administrative_output::unsigned(writer,field.descriptor.tag as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"precision\":",meter,context,Poll); gs_administrative_output::unsigned(writer,field.descriptor.precision as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"scale\":",meter,context,Poll); gs_administrative_output::unsigned(writer,field.descriptor.scale as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"nullable\":",meter,context,Poll); gs_administrative_output::boolean(writer,field.nullable,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
        if format == TEXT { gs_administrative_output::raw(writer,"\n",meter,context,Poll); }
    }
    if format == JSON { gs_administrative_output::raw(writer,"],\"expressions\":[",meter,context,Poll); }
    for i in plan.expressions.len {
        if writer.status != 0 { return; }
        if format == JSON { if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); } }
        else { gs_administrative_output::raw(writer,"Expression ",meter,context,Poll); }
        expression(writer,plan,i,meter,context,Poll);
        if format == TEXT { gs_administrative_output::raw(writer,"\n",meter,context,Poll); }
    }
    if format == JSON { gs_administrative_output::raw(writer,"],\"operands\":[",meter,context,Poll); }
    for i in plan.operands.len {
        if writer.status != 0 { return; } let operand = plan.operands[i];
        if format == JSON { if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); } }
        else { gs_administrative_output::raw(writer,"Operand ",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{\"id\":",meter,context,Poll); gs_administrative_output::signed(writer,i,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"kind\":",meter,context,Poll); gs_administrative_output::unsigned(writer,operand.kind as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"source_id\":",meter,context,Poll); gs_administrative_output::signed(writer,operand.source,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
        if format == TEXT { gs_administrative_output::raw(writer,"\n",meter,context,Poll); }
    }
    if format == JSON { gs_administrative_output::raw(writer,"],\"aggregates\":[",meter,context,Poll); }
    for i in plan.aggregates.len {
        if writer.status != 0 { return; } let aggregate = plan.aggregates[i];
        if format == JSON { if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); } }
        else { gs_administrative_output::raw(writer,"Aggregate ",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{\"id\":",meter,context,Poll); gs_administrative_output::signed(writer,i,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"kind\":",meter,context,Poll); gs_administrative_output::unsigned(writer,aggregate.kind as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"argument_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,aggregate.argument,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"filter_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,aggregate.filter,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"output_field_id\":",meter,context,Poll); gs_administrative_output::signed(writer,aggregate.output,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"distinct\":",meter,context,Poll); gs_administrative_output::boolean(writer,aggregate.distinct,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
        if format == TEXT { gs_administrative_output::raw(writer,"\n",meter,context,Poll); }
    }
    if format == JSON { gs_administrative_output::raw(writer,"],\"window_calls\":[",meter,context,Poll); }
    for i in plan.window_calls.len {
        if writer.status != 0 { return; } let call = plan.window_calls[i];
        if format == JSON { if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); } }
        else { gs_administrative_output::raw(writer,"Window call ",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{\"id\":",meter,context,Poll); gs_administrative_output::signed(writer,i,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"kind\":",meter,context,Poll); gs_administrative_output::unsigned(writer,call.kind as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"aggregate_kind\":",meter,context,Poll); gs_administrative_output::unsigned(writer,call.aggregate_kind as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"argument_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,call.argument,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"filter_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,call.filter,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"offset_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,call.offset,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"fallback_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,call.fallback,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"frame_start_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,call.frame_start,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"frame_end_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,call.frame_end,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"output_field_id\":",meter,context,Poll); gs_administrative_output::signed(writer,call.output,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
        if format == TEXT { gs_administrative_output::raw(writer,"\n",meter,context,Poll); }
    }
    if format == JSON { gs_administrative_output::raw(writer,"],\"ctes\":[",meter,context,Poll); }
    for i in plan.ctes.len {
        if writer.status != 0 { return; } let cte = plan.ctes[i];
        if format == JSON { if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); } }
        else { gs_administrative_output::raw(writer,"CTE ",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{\"id\":",meter,context,Poll); gs_administrative_output::signed(writer,i,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"root\":",meter,context,Poll); gs_administrative_output::signed(writer,cte.root,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"recursive_root\":",meter,context,Poll); gs_administrative_output::signed(writer,cte.recursive_root,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"scope_root\":",meter,context,Poll); gs_administrative_output::signed(writer,cte.scope_root,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"recursive\":",meter,context,Poll); gs_administrative_output::boolean(writer,cte.is_recursive,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
        if format == TEXT { gs_administrative_output::raw(writer,"\n",meter,context,Poll); }
    }
    if format == JSON { gs_administrative_output::raw(writer,"],\"subqueries\":[",meter,context,Poll); }
    for i in plan.subqueries.len {
        if writer.status != 0 { return; } let subquery = plan.subqueries[i];
        if format == JSON { if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); } }
        else { gs_administrative_output::raw(writer,"Subquery ",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{\"id\":",meter,context,Poll); gs_administrative_output::signed(writer,i,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"kind\":",meter,context,Poll); gs_administrative_output::unsigned(writer,subquery.kind as u64,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"root\":",meter,context,Poll); gs_administrative_output::signed(writer,subquery.root,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"argument_expression_id\":",meter,context,Poll); gs_administrative_output::signed(writer,subquery.argument,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
        if format == TEXT { gs_administrative_output::raw(writer,"\n",meter,context,Poll); }
    }
    if format == JSON { gs_administrative_output::raw(writer,"],\"host_calls\":[",meter,context,Poll); }
    for i in plan.host_calls.len {
        if writer.status != 0 { return; } let call = plan.host_calls[i];
        if format == JSON { if i != 0 { gs_administrative_output::raw(writer,",",meter,context,Poll); } }
        else { gs_administrative_output::raw(writer,"Host call ",meter,context,Poll); }
        gs_administrative_output::raw(writer,"{\"id\":",meter,context,Poll); gs_administrative_output::signed(writer,i,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"registry_id\":",meter,context,Poll); gs_administrative_output::unsigned(writer,call.registry_id,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"function_id\":",meter,context,Poll); gs_administrative_output::unsigned(writer,call.function_id,meter,context,Poll);
        gs_administrative_output::raw(writer,",\"argument_expression_ids\":",meter,context,Poll); ids(writer,plan,call.arguments,meter,context,Poll);
        gs_administrative_output::raw(writer,"}",meter,context,Poll);
        if format == TEXT { gs_administrative_output::raw(writer,"\n",meter,context,Poll); }
    }
    if format == JSON { gs_administrative_output::raw(writer,"]}",meter,context,Poll); }
}
// Exact byte counts exclude a terminator. A size query does not need an output
// lease. A copy first counts/validates everything: undersized output is untouched.
// Partial output after cancellation is invalid; written=0 and status preserve it.
fn required_size<C,Poll>(plan: const gs_relational::View&, schema: const gs_catalog::View&, metadata: const ExplainMetadata&,
    format: u8, meter: gs_work::Meter&, context: C&) -> gs_administrative_output::Result {
    var empty: u8[0] = []; var writer = gs_administrative_output::Writer { output: empty };
    render(writer,plan,schema,metadata,format,meter,context,Poll); return gs_administrative_output::finish(writer);
}
fn copy<C,Poll>(plan: const gs_relational::View&, schema: const gs_catalog::View&, metadata: const ExplainMetadata&,
    format: u8, broker: const gs_memory::Broker&, lease: gs_host::Lease, output: u8[:],
    meter: gs_work::Meter&, context: C&) -> gs_administrative_output::Result {
    let sized = required_size(plan,schema,metadata,format,meter,context,Poll); if sized.status != 0 { return sized; }
    if output.len < sized.required { return gs_administrative_output::Result { status: gs_catalog::LIMIT, required: sized.required }; }
    if !gs_administrative_output::admitted(broker,lease,output) { return gs_administrative_output::Result { status: gs_catalog::MISUSE, required: sized.required }; }
    let plan_alias = gs_bytes::overlaps_metered(output,plan.bytes,meter,context,Poll);
    let catalog_alias = gs_bytes::overlaps_metered(output,schema.bytes,meter,context,Poll);
    if meter.status != 0 { return gs_administrative_output::Result { status: meter.status, required: sized.required }; }
    if plan_alias || catalog_alias { return gs_administrative_output::Result { status: gs_catalog::MISUSE, required: sized.required }; }
    var writer = gs_administrative_output::Writer { output: output, copying: true };
    render(writer,plan,schema,metadata,format,meter,context,Poll);
    var result = gs_administrative_output::finish(writer); result.required = sized.required; return result;
}

// Non-relational statements have no invented UNIT/executor graph. These fields
// are captured from the semantically prepared immutable DDL/mutation handles.
fn statement_identity<C,Poll>(writer: gs_administrative_output::Writer&, metadata: const ExplainMetadata&,
    meter: gs_work::Meter&, context: C&) {
    gs_administrative_output::raw(writer,",\"statement_kind\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.statement_kind,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"target_object_id\":",meter,context,Poll);
    gs_administrative_output::unsigned(writer,metadata.object,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"target_count\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.target_count,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"explain_depth\":",meter,context,Poll);
    gs_administrative_output::unsigned(writer,metadata.explain_depth as u64,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"executed\":false",meter,context,Poll);
}
fn render_statement<C,Poll>(writer: gs_administrative_output::Writer&, schema: gs_catalog::View,
    planned_name: const u8[:], metadata: const ExplainMetadata&, format: u8, meter: gs_work::Meter&, context: C&) {
    if metadata.status != 0 { writer.status = metadata.status; return; }
    if format != TEXT && format != JSON { writer.status = gs_catalog::MISUSE; return; }
    if format == TEXT {
        gs_administrative_output::raw(writer,"EXPLAIN TEXT version 1; metadata only, statement not executed\n",meter,context,Poll);
    }
    gs_administrative_output::raw(writer,"{\"version\":1,\"statistics_generation\":",meter,context,Poll);
    gs_administrative_output::unsigned(writer,metadata.statistics_generation,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"schema_epoch\":",meter,context,Poll);
    gs_administrative_output::unsigned(writer,metadata.schema_epoch,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"function_epoch\":",meter,context,Poll);
    gs_administrative_output::unsigned(writer,metadata.function_epoch,meter,context,Poll);
    statement_identity(writer,metadata,meter,context,Poll);
    configuration(writer,metadata,meter,context,Poll);
    warnings(writer,metadata,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"target_name\":",meter,context,Poll);
    if metadata.object != 0 && gs_catalog::lookup_id(schema,metadata.object).len != 0 {
        name(writer,schema,metadata.object,meter,context,Poll);
    } else if planned_name.len != 0 { gs_administrative_output::string(writer,planned_name,meter,context,Poll); }
    else { gs_administrative_output::raw(writer,"null",meter,context,Poll); }
    gs_administrative_output::raw(writer,",\"schema_change\":{\"columns\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.columns,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"constraints\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.constraints,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"indexes\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.indexes,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"allocations\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.allocations,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"rewrite\":",meter,context,Poll);
    gs_administrative_output::boolean(writer,metadata.rewrite,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"drop_object_id\":",meter,context,Poll);
    gs_administrative_output::unsigned(writer,metadata.drop_object,meter,context,Poll);
    gs_administrative_output::raw(writer,"},\"operators\":[]}",meter,context,Poll);
    if format == TEXT { gs_administrative_output::raw(writer,"\n",meter,context,Poll); }
}
fn configuration<C,Poll>(writer: gs_administrative_output::Writer&, metadata: const ExplainMetadata&,
    meter: gs_work::Meter&, context: C&) {
    gs_administrative_output::raw(writer,",\"execution_configuration\":{\"run_memory_bytes\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.options.memory_bytes,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"hard_row_bytes\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.options.hard_row_bytes,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"expression_bytes\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.options.expression_bytes,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"merge_fan_in\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.options.merge_fan_in,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"nesting\":",meter,context,Poll);
    gs_administrative_output::signed(writer,metadata.options.nesting,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"recursive_rows\":",meter,context,Poll);
    gs_administrative_output::unsigned(writer,metadata.options.recursive_rows,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"recursive_iterations\":",meter,context,Poll);
    gs_administrative_output::unsigned(writer,metadata.options.recursive_iterations,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"temporary_bytes_limit\":",meter,context,Poll);
    gs_administrative_output::unsigned(writer,metadata.temporary_bytes_limit,meter,context,Poll);
    gs_administrative_output::raw(writer,",\"reference\":",meter,context,Poll);
    gs_administrative_output::boolean(writer,metadata.options.reference,meter,context,Poll);
    gs_administrative_output::raw(writer,"}",meter,context,Poll);
}
fn warnings<C,Poll>(writer: gs_administrative_output::Writer&, metadata: const ExplainMetadata&,
    meter: gs_work::Meter&, context: C&) {
    gs_administrative_output::raw(writer,",\"warnings\":[",meter,context,Poll);
    if metadata.statistics_absent { gs_administrative_output::string(writer,"statistics_absent",meter,context,Poll); }
    if metadata.statistics_stale {
        if metadata.statistics_absent { gs_administrative_output::raw(writer,",",meter,context,Poll); }
        gs_administrative_output::string(writer,"statistics_stale",meter,context,Poll);
    }
    gs_administrative_output::raw(writer,"]",meter,context,Poll);
}
