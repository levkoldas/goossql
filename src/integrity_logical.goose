import .integrity;
import .table_schema;
import .key;
import .schema_verify;
namespace gs_integrity_logical;

// Derive complete entries with the shared schema VM and canonical key codec,
// externally sort by (logical key,RowId), then merge-compare every stored entry.
// https://github.com/postgres/postgres/blob/master/src/backend/utils/sort/tuplesort.c
// O(R log R + I) comparisons, O(M + C + VM arena) RAM, O(R) spill bytes;
// quota, descriptor, cancellation and IO errors are never converted to findings.
struct Column { dropped: bool = false, generated: u8 = 0, expression: gs_catalog::Span = gs_catalog::Span {} }
struct Scratch {
    bindings: gs_schema_compile::Binding[:], columns: Column[:], ordinals: i64[:],
    targets: gs_generated_row::Target[:], mapping: i64[:], nodes: gs_generated_row::Node[:], order: i64[:],
    defined: bool[:], cell: u8[:], found: u8[:], row_bytes: u8[:], arena: u8[:],
    key: u8[:], previous_key: u8[:], key_decode: u8[:], include_bytes: u8[:]
}
struct Table { tree: gs_btree::Tree, count: i64 = 0, generated: i64 = 0, version: u32 = 0, fields: i64 = 0 }
struct Term {
    column: i64 = -1, program: gs_schema_program::Handle = gs_schema_program::Handle {},
    descriptor: gs_value::Type = gs_value::Type {}, descending: bool = false
}
struct Index {
    tree: gs_btree::Tree, unique: bool = false, count: i64 = 0,
    predicate: gs_schema_program::Handle = gs_schema_program::Handle {}, terms: Term[32] = [Term {};32]
}
struct Comparison {
    input: gs_query_rows::Handle = gs_query_rows::Handle {},
    sorted: gs_query_sort::Handle = gs_query_sort::Handle {}
}
fn release_table(pool: gs_schema_program::Pool&, broker: gs_memory::Broker&, s: Scratch&, table: Table&) -> i32 {
    var status: i32 = 0;
    for i in table.generated {
        if s.targets[i].program.pool == 0 { continue; }
        let closed = gs_schema_program::release(pool,broker,s.targets[i].program); if status == 0 { status = closed; }
    } return status;
}
fn release_index(pool: gs_schema_program::Pool&, broker: gs_memory::Broker&, index: Index&) -> i32 {
    var status: i32 = 0;
    if index.predicate.pool != 0 { status = gs_schema_program::release(pool,broker,index.predicate); }
    for i in index.count { if index.terms[i].program.pool != 0 {
        let closed = gs_schema_program::release(pool,broker,index.terms[i].program); if status == 0 { status = closed; }
    } } return status;
}
fn column<C,Poll>(s: Scratch&, table: Table, id: u64, meter: gs_work::Meter&, context: C&) -> i64 {
    return gs_schema_compile::find_binding_metered(s.bindings[..table.count],0,table.tree.owner,id,meter,context,Poll);
}
fn prepare_table<C,Poll>(bytes: const u8[:], record: gs_catalog::Record, db: i64, s: Scratch&, defaults: gs_value::Value[:], table: Table&,
    pool: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    meter: gs_work::Meter&, context: C&) -> i32 {
    let cols = gs_catalog::data(bytes,record,103); var cursor = gs_catalog::list(cols,1024);
    table = Table { tree: gs_btree::Tree { db: db, root: gs_page::read_u64(gs_catalog::data(bytes,record,100),0), owner: record.id }, count: cursor.count };
    if table.count > s.bindings.len || table.count > defaults.len || table.count > s.columns.len || table.count > s.ordinals.len ||
       table.count > s.targets.len || table.count > s.mapping.len || table.count > s.nodes.len || table.count > s.order.len { return gs_memory::LIMIT; }
    for i in table.count {
        let span = gs_catalog::next(cols,cursor); if cursor.status != 0 { return cursor.status; }
        let encoded = cols[span.offset..span.offset + span.length]; let c = gs_catalog::decode_column_metered(encoded,meter,context,Poll);
        if c.status != 0 { return c.status; }
        s.bindings[i] = gs_schema_compile::Binding { object_id: record.id, column_id: c.id, descriptor: c.descriptor };
        defaults[i] = gs_value::Value { descriptor: c.descriptor };
        if c.default_value.length != 0 {
            let decoded = gs_schema_expression::decode_default_metered(encoded[c.default_value.offset..c.default_value.offset + c.default_value.length],meter,context,Poll);
            if decoded.status != 0 { return decoded.status; } defaults[i] = decoded.value;
        }
        s.columns[i] = Column { dropped: c.dropped, generated: c.generated,
            expression: gs_catalog::Span { offset: gs_catalog::field(record,103).offset + span.offset + c.expression.offset, length: c.expression.length } };
        var at = i;
        while at > 0 && s.bindings[at - 1].column_id > s.bindings[at].column_id {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let binding = s.bindings[at - 1]; s.bindings[at - 1] = s.bindings[at]; s.bindings[at] = binding;
            let value = defaults[at - 1]; defaults[at - 1] = defaults[at]; defaults[at] = value;
            let old = s.columns[at - 1]; s.columns[at - 1] = s.columns[at]; s.columns[at] = old; at -= 1;
        }
    }
    for i in table.count {
        if s.columns[i].generated == 0 || s.columns[i].dropped { continue; }
        let expression = s.columns[i].expression;
        let installed = gs_table_schema::install_metered(bytes[expression.offset..expression.offset + expression.length],
            s.bindings[..table.count],pool,accounting,broker,owner,meter,context,Poll);
        s.targets[table.generated] = gs_generated_row::Target { column: i, program: installed.handle }; table.generated += 1;
        if installed.status != 0 { return installed.status; }
    }
    let ordered = gs_generated_row::order_metered(pool,broker,s.targets[..table.generated],table.count,s.mapping[..table.count],s.nodes[..table.generated],s.order[..table.generated],meter,context,Poll);
    return if ordered.status == gs_generated_row::CONSTRAINT { gs_page::CORRUPT } else { ordered.status };
}
fn execute<C,Poll>(pool: gs_schema_program::Pool&, broker: gs_memory::Broker&, handle: gs_schema_program::Handle,
    row: const gs_value::Value[:], registers: gs_value::Value[:], defined: bool[:], arena: u8[:], json: gs_json::Budget?,
    meter: gs_work::Meter&, context: C&) -> gs_expression::Result {
    let index = gs_schema_program::index(pool,broker,handle); if index < 0 { return gs_expression::Result { status: gs_memory::MISUSE }; }
    let code: const gs_expression::Program& = pool.contexts[index].program;
    if code.register_types.len > registers.len || code.register_types.len > defined.len { return gs_expression::Result { status: gs_memory::LIMIT }; }
    let clock = gs_builtin::StatementClock {};
    return gs_expression::execute_metered(code,row,row[..0],registers[..code.register_types.len],defined[..code.register_types.len],arena,meter,context,json,clock,Poll);
}
fn decode<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, bytes: const u8[:], record: gs_catalog::Record,
    table: Table&, cursor: gs_btree::Cursor, s: Scratch&, defaults: const gs_value::Value[:], row: gs_value::Value[:],
    registers: gs_value::Value[:], pool: gs_schema_program::Pool&, json: gs_json::Budget?, result: gs_integrity::Result&,
    meter: gs_work::Meter&, context: C&) -> i64, i32 {
    if !gs_work::spend(meter,context,1,Poll) { return 0,meter.status; }
    let found = gs_integrity_io::current(pager,broker,table.tree,cursor,s.cell,meter,context,Poll); if found.status != 0 { return 0,found.status; }
    let cell_header = gs_btree::probe_header(table.tree);
    let cell = gs_tree_page::decode_cell(s.cell[..found.length],cell_header);
    let length, status = gs_integrity_io::read_row(pager,broker,table.tree,s.cell[..found.length],s.row_bytes,meter,context,Poll); if status != 0 { return 0,status; }
    if table.version != cell.layout_version {
        let layouts = gs_catalog::data(bytes,record,104); var cursor = gs_catalog::list(layouts,4096); var present = false;
        for i in cursor.count {
            if !gs_work::spend(meter,context,1,Poll) { return 0,meter.status; }
            let span = gs_catalog::next(layouts,cursor); if cursor.status != 0 { return 0,cursor.status; }
            let encoded = layouts[span.offset..span.offset + span.length]; if gs_page::read_u32(encoded,0) != cell.layout_version { continue; }
            let prepared = gs_row_layout::prepare_metered(encoded,cell.layout_version,0,table.tree.owner,s.bindings[..table.count],defaults[..table.count],s.ordinals[..table.count],meter,context,Poll);
            if prepared.status != 0 { return 0,prepared.status; }
            table.version = prepared.version; table.fields = prepared.stored_fields; present = true; break;
        }
        if !present { return 0,gs_page::CORRUPT; }
    }
    let layout = gs_row_layout::Layout { table.version,table.fields,s.bindings[..table.count],defaults[..table.count],s.ordinals[..table.count] };
    let decoded = gs_row_layout::decode_metered(layout,s.row_bytes[..length],row[..table.count],meter,context,Poll);
    if decoded.status != 0 {
        if decoded.subcode == gs_error::CORRUPT_INVALID_UTF8 {
            gs_integrity::fail(result,decoded.status,gs_integrity::ROW,cursor.leaf,table.tree.owner,cell.row_id,
                "invalid UTF-8 in stored TEXT",decoded.subcode);
        }
        return 0,decoded.status;
    }
    var used: i64 = 0;
    for i in table.generated {
        let target = s.targets[s.order[i]];
        let value = execute(pool,broker,target.program,row[..table.count],registers,s.defined,s.arena[used..],json,meter,context,Poll);
        if value.status != 0 { return 0,value.status; }
        if s.columns[target.column].generated == 1 && s.ordinals[target.column] >= 0 {
            let equal = gs_equivalence::equal_metered(row[target.column],value.value,gs_equivalence::GROUPING,meter,context,Poll);
            if equal.status != 0 { return 0,equal.status; }
            if equal.truth != gs_equivalence::TRUE { return 0,gs_page::CORRUPT; }
        }
        row[target.column] = value.value; used += value.bytes_used;
    }
    return used,0;
}
fn prepare_index<C,Poll>(bytes: const u8[:], record: gs_catalog::Record, table: Table, s: Scratch&, index: Index&,
    pool: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    meter: gs_work::Meter&, context: C&) -> i32 {
    index = Index { tree: gs_btree::Tree { db: table.tree.db, root: gs_page::read_u64(gs_catalog::data(bytes,record,111),0), owner: record.id, kind: gs_page::TREE_INDEX },
        unique: gs_page::read_u32(gs_catalog::data(bytes,record,113),0) == 1 };
    let terms = gs_catalog::data(bytes,record,112); var cursor = gs_catalog::list(terms,32); index.count = cursor.count;
    for i in cursor.count {
        let span = gs_catalog::next(terms,cursor); if cursor.status != 0 { return cursor.status; }
        let item = terms[span.offset..span.offset + span.length]; let descriptor, ignored = gs_value::decode_type(item[4..12]);
        index.terms[i] = Term { descriptor: descriptor, descending: item[1] == 1 };
        if item[0] == 0 {
            index.terms[i].column = column(s,table,gs_page::read_u64(item,16),meter,context,Poll);
            if meter.status != 0 { return meter.status; } if index.terms[i].column < 0 { return gs_page::CORRUPT; }
        } else {
            let installed = gs_table_schema::install_metered(item[16..],s.bindings[..table.count],pool,accounting,broker,owner,meter,context,Poll);
            index.terms[i].program = installed.handle; if installed.status != 0 { return installed.status; }
        }
    }
    let predicate = gs_catalog::data(bytes,record,115);
    if predicate.len != 0 {
        let installed = gs_table_schema::install_metered(predicate,s.bindings[..table.count],pool,accounting,broker,owner,meter,context,Poll);
        index.predicate = installed.handle; if installed.status != 0 { return installed.status; }
    } return 0;
}
fn stored_index<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, index: Index, s: Scratch&,
    result: gs_integrity::Result&, meter: gs_work::Meter&, context: C&) -> u64, i32 {
    let first = gs_integrity_io::edge(pager,broker,index.tree,false,meter,context,Poll); var cursor = first.cursor; var status = first.status;
    var count: u64 = 0; var previous: i64 = 0;
    let cell_header = gs_btree::probe_header(index.tree);
    while status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return 0,meter.status; }
        let found = gs_integrity_io::current(pager,broker,index.tree,cursor,s.found,meter,context,Poll); if found.status != 0 { return 0,found.status; }
        let cell = gs_tree_page::decode_cell(s.found[..found.length],cell_header);
        let key = s.found[cell.key_offset..cell.key_offset + cell.key_length]; var offset: i64 = 0; var nullable = false;
        for i in index.count {
            let decoded = gs_key::decode_term_metered(key,offset,index.terms[i].descriptor,index.terms[i].descending,s.key_decode,meter,context,Poll);
            if decoded.status != 0 {
                if decoded.subcode == gs_error::CORRUPT_INVALID_UTF8 {
                    gs_integrity::fail(result,decoded.status,gs_integrity::INDEX,cursor.leaf,index.tree.owner,cell.row_id,
                        "invalid UTF-8 in index key",decoded.subcode);
                }
                return 0,decoded.status;
            }
            let term = [gs_key::Term { value: decoded.value, descending: index.terms[i].descending }];
            let size = key_size_metered(term,meter,context,Poll); if size.status != 0 { return 0,size.status; }
            let encoded = gs_key::encode(term,s.key[..size.bytes]); if encoded != 0 { return 0,encoded; }
            if size.bytes != decoded.next - offset { return 0,gs_page::CORRUPT; }
            let equal = gs_bytes::matches_metered(s.key[..size.bytes],0,key[offset..decoded.next],meter,context,Poll);
            if meter.status != 0 { return 0,meter.status; } if !equal { return 0,gs_page::CORRUPT; }
            nullable = nullable || decoded.value.is_null; offset = decoded.next;
        }
        if offset != key.len { return 0,gs_page::CORRUPT; }
        if index.unique && !nullable && previous == key.len && gs_bytes::matches(s.previous_key[..previous],0,key) {
            gs_integrity::fail(result,gs_page::CORRUPT,gs_integrity::INDEX,cursor.leaf,index.tree.owner,cell.row_id,"unique index contains duplicate nonnull key"); return 0,gs_page::CORRUPT;
        }
        s.previous_key[..key.len].move_from(key); previous = key.len; count += 1;
        status = gs_integrity_io::advance(pager,broker,index.tree,cursor,false,meter,context,Poll);
    }
    return count,if status == gs_btree::NOT_FOUND { 0 } else { status };
}
fn compare_index<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, table_bytes: const u8[:], table_record: gs_catalog::Record,
    index_bytes: const u8[:], index_record: gs_catalog::Record, table: Table&, index: Index, s: Scratch&,
    defaults: const gs_value::Value[:], row: gs_value::Value[:], registers: gs_value::Value[:], terms: gs_key::Term[:], included: gs_value::Value[:],
    pool: gs_schema_program::Pool&, json: gs_json::Budget?, result: gs_integrity::Result&,
    external: gs_query_sort::Workspace, comparison: Comparison&,
    meter: gs_work::Meter&, context: C&) -> i32 {
    let count, stored = stored_index(pager,broker,index,s,result,meter,context,Poll); if stored != 0 { return stored; }
    let opened = gs_query_rows::open(broker,external.rows,external.owner,external.runtime,external.invocation,external.options.memory_bytes,4096);
    comparison.input = opened.handle; if opened.status != 0 { return opened.status; }
    let includes = gs_catalog::data(index_bytes,index_record,116); let included_count: i64 = gs_page::read_u32(includes,0);
    if terms.len < index.count || included.len < included_count { return gs_memory::LIMIT; }
    let first = gs_integrity_io::edge(pager,broker,table.tree,false,meter,context,Poll); var cursor = first.cursor; var status = first.status; var expected: u64 = 0;
    while status == 0 {
        let generated_bytes, decoded = decode(pager,broker,table_bytes,table_record,table,cursor,s,defaults,row,registers,pool,json,result,meter,context,Poll);
        if decoded != 0 { return decoded; } var used = generated_bytes; var include = true;
        let row_id = gs_page::read_u64(s.cell,0);
        if index.predicate.pool != 0 {
            let predicate = execute(pool,broker,index.predicate,row[..table.count],registers,s.defined,s.arena[used..],json,meter,context,Poll);
            if predicate.status != 0 { return predicate.status; }
            include = !predicate.value.is_null && predicate.value.integer != 0; used += predicate.bytes_used;
        }
        if include {
            for i in index.count {
                let term = index.terms[i];
                if term.column >= 0 { terms[i] = gs_key::Term { value: row[term.column], descending: term.descending }; }
                else {
                    let value = execute(pool,broker,term.program,row[..table.count],registers,s.defined,s.arena[used..],json,meter,context,Poll);
                    if value.status != 0 { return value.status; }
                    terms[i] = gs_key::Term { value: value.value, descending: term.descending }; used += value.bytes_used;
                }
            }
            let key_size = key_size_metered(terms[..index.count],meter,context,Poll); if key_size.status != 0 { return key_size.status; }
            var encoded = gs_key::encode(terms[..index.count],s.key[..key_size.bytes]); if encoded != 0 { return encoded; }
            for i in included_count {
                let at = column(s,table,gs_page::read_u64(includes,4 + 8 * i),meter,context,Poll);
                if meter.status != 0 { return meter.status; } if at < 0 { return gs_page::CORRUPT; } included[i] = row[at];
            }
            var include_size: i64 = 0;
            if included_count > 0 {
                let size = gs_value::row_size_metered(included[..included_count],meter,context,Poll); if size.status != 0 { return size.status; }
                include_size = size.bytes; if include_size > s.include_bytes.len { return gs_memory::LIMIT; }
                encoded = gs_value::encode_row_metered(included[..included_count],s.include_bytes[..include_size],meter,context,Poll); if encoded != 0 { return encoded; }
            }
            if 16 + key_size.bytes + include_size > gs_tree_page::MAX_INDEX_CELL_BYTES { return gs_page::CORRUPT; }
            for i in 16 { s.found[i] = 0; }
            gs_page::write_u16(s.found,0,key_size.bytes as u16); gs_page::write_u64(s.found,4,row_id);
            gs_page::write_u32(s.found,12,include_size as u32); s.found[16..16 + key_size.bytes].move_from(s.key[..key_size.bytes]);
            s.found[16 + key_size.bytes..16 + key_size.bytes + include_size].move_from(s.include_bytes[..include_size]);
            let length = 16 + key_size.bytes + include_size;
            let values = [gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: s.key[..key_size.bytes] },
                gs_value::Value { is_null: false, integer: row_id as i64 },
                gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: s.found[..length] },
                gs_value::Value { is_null: false, integer: expected as i64 }];
            let appended = gs_query_rows::append(broker,external.slab,external.tracker,external.run,external.quota,external.rows,comparison.input,values,
                external.options.temp_parent,meter,context,external.io,Poll);
            if appended.status != 0 { result.native_status = appended.native_status; result.native_error = appended.error; return appended.status; }
            expected += 1;
        }
        status = gs_integrity_io::advance(pager,broker,table.tree,cursor,false,meter,context,Poll);
    }
    if status != gs_btree::NOT_FOUND { return status; }
    if expected != count { return gs_integrity::fail(result,gs_page::CORRUPT,gs_integrity::INDEX,index.tree.root,index.tree.owner,0,"missing or extra index entries, or partial-predicate disagreement"); }
    if expected == 0 { return 0; }
    let sealed = gs_query_rows::seal(broker,external.slab,external.tracker,external.run,external.quota,external.rows,comparison.input,meter,context,external.io,Poll);
    if sealed.status != 0 { result.native_status = sealed.native_status; result.native_error = sealed.error; return sealed.status; }
    let types = [gs_value::Type { tag: gs_value::BLOB },gs_value::Type {},gs_value::Type { tag: gs_value::BLOB },gs_value::Type {}];
    let keys = [gs_query_order::Key { column: 0 },gs_query_order::Key { column: 1 }];
    var options = external.options; options.hard_row_bytes = 4096;
    let sorted = gs_query_sort::sort(broker,external.slab,external.tracker,external.run,external.quota,external.rows,external.sorter,comparison.input,
        types,keys,3,external.owner,external.runtime,external.invocation,options,meter,context,external.io,Poll);
    comparison.sorted = sorted.handle;
    if sorted.diagnostic.status != 0 { result.native_status = sorted.diagnostic.native_status; result.native_error = sorted.diagnostic.error; return sorted.diagnostic.status; }
    let stored_first = gs_integrity_io::edge(pager,broker,index.tree,false,meter,context,Poll); cursor = stored_first.cursor; status = stored_first.status;
    while status == 0 {
        let next = gs_query_sort::next(broker,external.slab,external.run,external.rows,external.sorter,comparison.sorted,types,keys,meter,context,external.io,Poll);
        if next.status != 0 { result.native_status = next.native_status; result.native_error = next.error; return next.status; }
        if next.end { return gs_page::CORRUPT; }
        let directory = gs_value::validate_directory_metered(next.bytes,meter,context,Poll); if directory.status != 0 { return directory.status; }
        let complete = gs_value::decode_field_metered(next.bytes,directory,2,types[2],meter,context,Poll); if complete.status != 0 { return complete.status; }
        let found = gs_integrity_io::current(pager,broker,index.tree,cursor,s.cell,meter,context,Poll); if found.status != 0 { return found.status; }
        if found.length != complete.value.bytes.len || !gs_bytes::matches_metered(s.cell[..found.length],0,complete.value.bytes,meter,context,Poll) {
            if meter.status != 0 { return meter.status; }
            if included_count != 0 {
                let header = gs_btree::probe_header(index.tree);
                let actual = gs_tree_page::decode_cell(s.cell[..found.length],header);
                if actual.status != 0 { return actual.status; }
                let payload = s.cell[actual.payload_offset..actual.payload_offset + actual.payload_length];
                let layout = gs_value::validate_directory_metered(payload,meter,context,Poll);
                if meter.status != 0 { return meter.status; }
                if layout.status == 0 && layout.fields == included_count {
                    // Descriptors are invariant across candidate rows. Decode
                    // only a discrepant payload; equal bytes were canonically
                    // encoded from the independently read table.
                    for i in included_count {
                        let decoded = gs_value::decode_field_metered(payload,layout,i,included[i].descriptor,meter,context,Poll);
                        if meter.status != 0 { return meter.status; }
                        if decoded.subcode == gs_error::CORRUPT_INVALID_UTF8 {
                            return gs_integrity::fail(result,decoded.status,gs_integrity::INDEX,cursor.leaf,index.tree.owner,actual.row_id,
                                "invalid UTF-8 in index INCLUDE payload",decoded.subcode);
                        }
                    }
                }
            }
            return gs_integrity::fail(result,gs_page::CORRUPT,gs_integrity::INDEX,cursor.leaf,index.tree.owner,gs_page::read_u64(s.cell,4),"key, RowId, expression, predicate or INCLUDE disagreement");
        }
        result.index_entries += 1; status = gs_integrity_io::advance(pager,broker,index.tree,cursor,false,meter,context,Poll);
    }
    if status != gs_btree::NOT_FOUND { return status; }
    let end = gs_query_sort::next(broker,external.slab,external.run,external.rows,external.sorter,comparison.sorted,types,keys,meter,context,external.io,Poll);
    if end.status != 0 { result.native_status = end.native_status; result.native_error = end.error; return end.status; }
    return if end.end { 0 } else { gs_page::CORRUPT };
}

fn close_comparison(broker: gs_memory::Broker&, external: gs_query_sort::Workspace, comparison: Comparison&) -> i32 {
    let closed = gs_query_sort::close_pair(broker,external,comparison.input,comparison.sorted);
    return if closed.status != 0 { closed.status } else { closed.secondary };
}
fn foreign_key<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, schema: gs_catalog::View,
    definition: const u8[:], ids: const u8[:], table: Table, s: Scratch&, row: const gs_value::Value[:],
    terms: gs_key::Term[:], meter: gs_work::Meter&, context: C&) -> i32 {
    let parent_constraint = gs_catalog::lookup_id(schema,gs_page::read_u64(definition,8));
    let constraint_record = gs_catalog::decode_metered(parent_constraint,meter,context,Poll); if constraint_record.status != 0 { return constraint_record.status; }
    let backing = gs_page::read_u64(gs_catalog::data(parent_constraint,constraint_record,123),0);
    let index_bytes = gs_catalog::lookup_id(schema,backing); let record = gs_catalog::decode_metered(index_bytes,meter,context,Poll);
    if record.status != 0 { return record.status; }
    let encoded_terms = gs_catalog::data(index_bytes,record,112); var cursor = gs_catalog::list(encoded_terms,32);
    if cursor.count > terms.len || cursor.count != gs_page::read_u32(ids,0) { return gs_page::CORRUPT; }
    for i in cursor.count {
        let at = column(s,table,gs_page::read_u64(ids,4 + 8 * i),meter,context,Poll);
        if meter.status != 0 { return meter.status; } if at < 0 { return gs_page::CORRUPT; }
        if row[at].is_null { return 0; }
        let span = gs_catalog::next(encoded_terms,cursor); if cursor.status != 0 { return cursor.status; }
        let term = encoded_terms[span.offset..span.offset + span.length];
        terms[i] = gs_key::Term { value: row[at], descending: term[1] == 1 };
    }
    let size = key_size_metered(terms[..cursor.count],meter,context,Poll); if size.status != 0 { return size.status; }
    let encoded = gs_key::encode(terms[..cursor.count],s.key[..size.bytes]); if encoded != 0 { return encoded; }
    for i in 16 { s.found[i] = 0; }
    gs_page::write_u16(s.found,0,size.bytes as u16); gs_page::write_u64(s.found,4,1);
    s.found[16..16 + size.bytes].move_from(s.key[..size.bytes]);
    let tree = gs_btree::Tree { db: table.tree.db, root: gs_page::read_u64(gs_catalog::data(index_bytes,record,111),0), owner: backing, kind: gs_page::TREE_INDEX };
    let seek = gs_integrity_io::seek(pager,broker,tree,s.found[..16 + size.bytes],meter,context,Poll); if seek.status != 0 && seek.status != gs_btree::NOT_FOUND { return seek.status; }
    var position = seek.cursor; var found = gs_integrity_io::current(pager,broker,tree,position,s.cell,meter,context,Poll);
    if found.status == gs_btree::NOT_FOUND {
        let moved = gs_integrity_io::advance(pager,broker,tree,position,false,meter,context,Poll);
        if moved == gs_btree::NOT_FOUND { return gs_page::CORRUPT; } if moved != 0 { return moved; }
        found = gs_integrity_io::current(pager,broker,tree,position,s.cell,meter,context,Poll);
    }
    if found.status == gs_btree::NOT_FOUND { return gs_page::CORRUPT; } if found.status != 0 { return found.status; }
    let cell_header = gs_btree::probe_header(tree);
    let cell = gs_tree_page::decode_cell(s.cell[..found.length],cell_header);
    if cell.key_length != size.bytes { return gs_page::CORRUPT; }
    let equal = gs_bytes::matches_metered(s.cell[cell.key_offset..cell.key_offset + cell.key_length],0,s.key[..size.bytes],meter,context,Poll);
    if meter.status != 0 { return meter.status; }
    return if equal { 0 } else { gs_page::CORRUPT };
}
fn rows<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, schema: gs_catalog::View,
    bytes: const u8[:], record: gs_catalog::Record, table: Table&, s: Scratch&, defaults: const gs_value::Value[:],
    row: gs_value::Value[:], registers: gs_value::Value[:], terms: gs_key::Term[:], pool: gs_schema_program::Pool&,
    accounting: gs_schema_program::Accounting&, owner: gs_memory::Handle, json: gs_json::Budget?,
    result: gs_integrity::Result&, meter: gs_work::Meter&, context: C&) -> i32 {
    let next_row = gs_page::read_u64(gs_catalog::data(bytes,record,101),0);
    let first = gs_integrity_io::edge(pager,broker,table.tree,false,meter,context,Poll); var position = first.cursor; var status = first.status; var previous: u64 = 0;
    while status == 0 {
        let used, decoded = decode(pager,broker,bytes,record,table,position,s,defaults,row,registers,pool,json,result,meter,context,Poll);
        if decoded != 0 { return decoded; }
        let id = gs_page::read_u64(s.cell,0);
        if id <= previous || id >= next_row { return gs_integrity::fail(result,gs_page::CORRUPT,gs_integrity::ROW,position.leaf,table.tree.owner,id,"row ID is not below monotonic next-row-ID"); }
        previous = id; result.rows_checked += 1;
        status = gs_integrity_io::advance(pager,broker,table.tree,position,false,meter,context,Poll);
    }
    if status != gs_btree::NOT_FOUND { return status; }
    // Compile each CHECK once, scan its table, then release. This bounds program
    // retention independently of the number of constraints and avoids callbacks
    // that could incorrectly attest to rows without executing the shared VM.
    for entry in schema.entries {
        if entry.kind != gs_catalog::CONSTRAINT_OBJECT { continue; }
        let constraint_bytes = schema.bytes[entry.offset..entry.offset + entry.length];
        let constraint_record = gs_catalog::decode_metered(constraint_bytes,meter,context,Poll); if constraint_record.status != 0 { return constraint_record.status; }
        if gs_page::read_u64(gs_catalog::data(constraint_bytes,constraint_record,121),0) != table.tree.owner { continue; }
        let kind = gs_page::read_u16(gs_catalog::data(constraint_bytes,constraint_record,120),0);
        if kind == 3 { continue; }
        let ids = gs_catalog::data(constraint_bytes,constraint_record,122);
        let definition = gs_catalog::data(constraint_bytes,constraint_record,123);
        var program = gs_schema_program::Handle {};
        if kind == 4 {
            let installed = gs_table_schema::install_metered(definition,s.bindings[..table.count],pool,accounting,broker,owner,meter,context,Poll);
            program = installed.handle; status = installed.status;
        } else { status = 0; }
        if status == 0 {
            let first = gs_integrity_io::edge(pager,broker,table.tree,false,meter,context,Poll); position = first.cursor; status = first.status;
            while status == 0 {
                let used, decoded = decode(pager,broker,bytes,record,table,position,s,defaults,row,registers,pool,json,result,meter,context,Poll);
                status = decoded; if status != 0 { break; }
                let row_id = gs_page::read_u64(s.cell,0);
                if kind == 1 || kind == 2 {
                    for i in gs_page::read_u32(ids,0) as i64 {
                        let at = column(s,table,gs_page::read_u64(ids,4 + 8 * i),meter,context,Poll);
                        if meter.status != 0 { status = meter.status; break; }
                        if at < 0 || row[at].is_null { status = gs_page::CORRUPT; break; }
                    }
                } else if kind == 4 {
                    let checked = execute(pool,broker,program,row[..table.count],registers,s.defined,s.arena[used..],json,meter,context,Poll);
                    status = checked.status;
                    if status == 0 && !checked.value.is_null && checked.value.integer == 0 { status = gs_page::CORRUPT; }
                } else if kind == 5 { status = foreign_key(pager,broker,schema,definition,ids,table,s,row[..table.count],terms,meter,context,Poll); }
                if status != 0 {
                    gs_integrity::fail(result,status,gs_integrity::CONSTRAINT,position.leaf,entry.id,row_id,"NOT NULL, PRIMARY KEY, CHECK or foreign-key disagreement"); break;
                }
                status = gs_integrity_io::advance(pager,broker,table.tree,position,false,meter,context,Poll);
            }
            if status == gs_btree::NOT_FOUND { status = 0; }
        }
        if program.pool != 0 {
            let closed = gs_schema_program::release(pool,broker,program);
            if closed != 0 { if result.cleanup_status == 0 { result.cleanup_status = closed; } if status == 0 { status = closed; } }
        }
        if status != 0 { return status; }
    } return 0;
}
fn required(s: Scratch, defaults: i64, row: i64, registers: i64, terms: i64, included: i64) -> u64 {
    return gs_integrity::SCRATCH_BASE + s.bindings.len as u64 * 40 + s.columns.len as u64 * 64 +
        (s.ordinals.len as u64 + s.mapping.len as u64 + s.order.len as u64) * 8 +
        s.targets.len as u64 * 64 + s.nodes.len as u64 * 32 + s.defined.len as u64 +
        s.cell.len as u64 + s.found.len as u64 + s.row_bytes.len as u64 + s.arena.len as u64 +
        s.key.len as u64 + s.previous_key.len as u64 + s.key_decode.len as u64 + s.include_bytes.len as u64 +
        (defaults as u64 + row as u64 + registers as u64 + included as u64) * 96 + terms as u64 * 112;
}
// Invoke only after physical(FULL) succeeds, using its immutable loaded Cache
// under the same source/schema pins. The caller owns all backing, compiled
// program roots and spill roots. On cleanup failure Comparison handles stay live
// for close_comparison retry; don't destroy those roots until cleanup completes.
fn check<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, cache: const gs_catalog::Cache&,
    lease: gs_host::Lease, s: Scratch&, defaults: gs_value::Value[:], row: gs_value::Value[:], registers: gs_value::Value[:],
    terms: gs_key::Term[:], included: gs_value::Value[:], programs: gs_schema_program::Pool&,
    accounting: gs_schema_program::Accounting&, json: gs_json::Budget?, external: gs_query_sort::Workspace,
    comparison: Comparison&, meter: gs_work::Meter&, context: C&) -> gs_integrity::Result {
    var result = gs_integrity::Result {};
    if !gs_pager::valid(pager,db) || !cache.valid || pager.databases[db].active || pager.databases[db].statement ||
       pager.databases[db].frozen || cache.generation != pager.databases[db].committed_state.catalog_generation ||
       !gs_memory::same(lease.owner,pager.databases[db].owner) || !gs_memory::same(external.owner,lease.owner) ||
       comparison.input.runtime != 0 || comparison.sorted.runtime != 0 {
        result.status = gs_memory::MISUSE; return result;
    }
    if !gs_host::lease_valid(broker,lease,required(s,defaults.len,row.len,registers.len,terms.len,included.len)) ||
       s.cell.len < 2048 || s.found.len < 2048 || s.key.len < 1024 || s.previous_key.len < 1024 ||
       s.key_decode.len < 1024 || s.include_bytes.len < 2000 { result.status = gs_memory::LIMIT; return result; }
    let schema = gs_catalog::view(cache);
    for entry in schema.entries {
        if entry.kind != gs_catalog::TABLE { continue; }
        let bytes = schema.bytes[entry.offset..entry.offset + entry.length]; let record = gs_catalog::decode_metered(bytes,meter,context,Poll);
        if record.status != 0 { result.status = record.status; break; }
        var table = Table { tree: gs_btree::Tree { db: db } };
        var status = prepare_table(bytes,record,db,s,defaults,table,programs,accounting,broker,lease.owner,meter,context,Poll);
        if status == 0 && row.len < table.count { status = gs_memory::LIMIT; }
        if status == 0 { status = rows(pager,broker,schema,bytes,record,table,s,defaults,row,registers,terms,programs,accounting,lease.owner,json,result,meter,context,Poll); }
        if status == 0 { for index_entry in schema.entries {
            if index_entry.kind != gs_catalog::INDEX { continue; }
            let index_bytes = schema.bytes[index_entry.offset..index_entry.offset + index_entry.length];
            let index_record = gs_catalog::decode_metered(index_bytes,meter,context,Poll);
            if index_record.status != 0 { status = index_record.status; break; }
            if gs_page::read_u64(gs_catalog::data(index_bytes,index_record,110),0) != table.tree.owner { continue; }
            var index = Index { tree: gs_btree::Tree { db: db, owner: index_record.id, kind: gs_page::TREE_INDEX } };
            status = prepare_index(index_bytes,index_record,table,s,index,programs,accounting,broker,lease.owner,meter,context,Poll);
            if status == 0 { status = compare_index(pager,broker,bytes,record,index_bytes,index_record,table,index,s,defaults,row,registers,terms,included,programs,json,result,external,comparison,meter,context,Poll); }
            let comparison_closed = close_comparison(broker,external,comparison);
            let index_closed = release_index(programs,broker,index);
            if comparison_closed != 0 && result.cleanup_status == 0 { result.cleanup_status = comparison_closed; }
            if index_closed != 0 && result.cleanup_status == 0 { result.cleanup_status = index_closed; }
            if status == 0 { status = result.cleanup_status; }
            if status != 0 { break; }
        } }
        let closed = release_table(programs,broker,s,table);
        if closed != 0 && result.cleanup_status == 0 { result.cleanup_status = closed; }
        if status == 0 { status = result.cleanup_status; }
        if status != 0 {
            if result.status == 0 { gs_integrity::fail(result,status,gs_integrity::ROW,table.tree.root,entry.id,0,"layout, type, generated row or logical validation"); }
            break;
        }
    } return result;
}

fn key_size_metered<C,Poll>(terms: const gs_key::Term[:], meter: gs_work::Meter&, context: C&) -> gs_value::SizeResult {
    for term in terms {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::SizeResult { status: meter.status }; }
        // Any such nonnull term alone exceeds the durable 1024-byte key limit.
        // Bound the existing codec's validation traversal before invoking it.
        if !term.value.is_null && term.value.bytes.len > gs_key::MAX_KEY_BYTES { return gs_value::SizeResult { status: gs_memory::LIMIT }; }
        let checked = gs_value::validate_metered(term.value,meter,context,Poll);
        if checked != 0 { return gs_value::SizeResult { status: checked }; }
    }
    return gs_key::size(terms);
}

// FULL integrity and unpublished-image verification use the same rebind
// after physical ownership is known, before logical row/index comparison.
fn verify_catalog<C,Poll>(broker: gs_memory::Broker&, owner: gs_memory::Handle,
    schema: const gs_catalog::View&, config: gs_schema_verify::Config, result: gs_integrity::Result&,
    meter: gs_work::Meter&, context: C&) {
    for entry in schema.entries {
        if !gs_work::spend(meter,context,1,Poll) { result.status = meter.status; return; }
        if entry.kind == gs_catalog::STATISTICS { continue; }
        let checked = gs_schema_verify::verify_persisted_metered(schema.bytes[entry.offset..entry.offset + entry.length],
            schema,config,broker,owner,meter,context,Poll);
        if checked.status != 0 {
            if checked.status == gs_catalog::CORRUPT || checked.status == gs_catalog::FORMAT_UNSUPPORTED {
                gs_integrity::fail(result,checked.status,gs_integrity::CATALOG,gs_page::NULL_PAGE,entry.id,0,
                    "canonical catalog definition validation",checked.subcode);
            } else { result.status = checked.status; result.subcode = checked.subcode; }
            return;
        }
    }
}

fn full<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, contract: gs_format::Contract,
    physical_lease: gs_host::Lease, logical_lease: gs_host::Lease, cache: gs_catalog::Cache&, physical_scratch: gs_integrity::Scratch&,
    s: Scratch&, defaults: gs_value::Value[:], row: gs_value::Value[:], registers: gs_value::Value[:],
    terms: gs_key::Term[:], included: gs_value::Value[:], programs: gs_schema_program::Pool&,
    accounting: gs_schema_program::Accounting&, json: gs_json::Budget?, external: gs_query_sort::Workspace,
    comparison: Comparison&, meter: gs_work::Meter&, context: C&) -> gs_integrity::Result {
    var physical = gs_integrity::physical(pager,broker,db,gs_integrity::FULL,contract,physical_lease,cache,physical_scratch,external,meter,context,Poll);
    if physical.status != 0 { return physical; }
    let schema = gs_catalog::view(cache);
    verify_catalog(broker,physical_lease.owner,schema,gs_schema_verify::Config {},physical,meter,context,Poll);
    if physical.status != 0 { return physical; }
    var result = check(pager,broker,db,cache,logical_lease,s,defaults,row,registers,terms,included,programs,accounting,json,external,comparison,meter,context,Poll);
    result.pages_read += physical.pages_read; return result;
}
