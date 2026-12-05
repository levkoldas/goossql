import .mutation_constraints;
import .query_rows;
import .query_sort;
namespace gs_schema_migrate;

// CREATE INDEX and prospective validation regenerate canonical entries from
// table rows. Only the shared quota-governed row store and sorter own multiple
// entries; the scan and streaming writer need one physical cell at a time.
const INDEX_ROW_BYTES: i64 = gs_tree_page::MAX_INDEX_CELL_BYTES + 32;
struct Scratch {
    cell: u8[..], row_bytes: u8[..], encoded: u8[..], entry: u8[..], arena: u8[..], defined: bool[..]
}
struct IndexSpill {
    run: gs_temporary::RunHandle = gs_temporary::RunHandle {},
    input: gs_query_rows::Handle = gs_query_rows::Handle {},
    sorted: gs_query_sort::Handle = gs_query_sort::Handle {}
}
struct Result {
    status: i32 = 0, subcode: u32 = 0, object: u64 = 0, constraint: u64 = 0, row: u64 = 0,
    cleanup_status: i32 = 0, spill: gs_temporary::Result = gs_temporary::Result {},
    root: u64 = gs_page::NULL_PAGE, rows: i64 = 0, entries: i64 = 0, bytes: i64 = 0, replaced: bool = false
}
fn requirements(s: const Scratch&, columns: i64, fields: i64, terms: i64, includes: i64) -> u64 {
    let charges = [gs_parser::array_storage(s.cell.len,0 as u8),gs_parser::array_storage(s.row_bytes.len,0 as u8),
        gs_parser::array_storage(s.encoded.len,0 as u8),gs_parser::array_storage(s.entry.len,0 as u8),gs_parser::array_storage(s.arena.len,0 as u8),
        gs_parser::array_storage(s.defined.len,false),
        gs_parser::array_storage_bytes(columns,gs_query_rows::VALUE_CHARGE),
        gs_parser::array_storage_bytes(fields,gs_query_rows::VALUE_CHARGE),
        gs_parser::array_storage_bytes(s.defined.len,gs_query_rows::VALUE_CHARGE),
        gs_parser::array_storage_bytes(terms,gs_query_rows::VALUE_CHARGE + 16),
        gs_parser::array_storage_bytes(includes,gs_query_rows::VALUE_CHARGE)];
    var total: u64 = 16384;
    for charge in charges {
        if charge > gs_parser::STORAGE_LIMIT - total { return gs_parser::INVALID_STORAGE; }
        total += charge;
    }
    return total;
}
fn edge(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, meter: gs_work::Meter&) -> gs_btree::Found {
    let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return gs_btree::Found { status: entered }; }
    let found = gs_btree::edge(pager,broker,tree,false); gs_query_index::leave(pager,tree.db,meter); return found;
}
fn current(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, cursor: gs_btree::Cursor,
    output: u8[:], meter: gs_work::Meter&) -> gs_btree::Found {
    let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return gs_btree::Found { status: entered }; }
    let found = gs_btree::current(pager,broker,tree,cursor,output); gs_query_index::leave(pager,tree.db,meter); return found;
}
fn advance(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, cursor: gs_btree::Cursor&, meter: gs_work::Meter&) -> i32 {
    let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return entered; }
    let status = gs_btree::advance(pager,broker,tree,cursor,false); gs_query_index::leave(pager,tree.db,meter); return status;
}
fn decode_metered<C,Poll>(table: const gs_table_schema::Descriptor&, cursor: gs_btree::Cursor, prepared: const gs_mutation_schema::Prepared&,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, programs: gs_schema_program::Pool&, s: Scratch&,
    row: gs_value::Value[:], registers: gs_value::Value[:], json: gs_json::Budget?, clock: const gs_builtin::StatementClock&,
    meter: gs_work::Meter&, context: C&) -> Result {
    let found = current(pager,broker,table.tree,cursor,s.cell,meter); if found.status != 0 { return Result { status: found.status }; }
    let cell_header = gs_btree::probe_header(table.tree);
    let cell = gs_tree_page::decode_cell(s.cell[..found.length],cell_header);
    if cell.status != 0 { return Result { status: cell.status }; }
    let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
    let length, read = gs_btree::read_row(pager,broker,table.tree,s.cell[..found.length],s.row_bytes); gs_query_index::leave(pager,table.db,meter);
    if read != 0 { return Result { status: read, row: cell.row_id }; }
    let layout = gs_table_schema::layout(table,cell.layout_version,meter,context,Poll);
    if layout < 0 { return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT }, row: cell.row_id }; }
    let physical = table.storage.layouts[layout]; let columns = table.storage.bindings.len;
    let input = gs_row_layout::Layout { physical.version,physical.fields,table.storage.bindings,table.storage.defaults,table.storage.ordinals[physical.start..physical.start + columns] };
    let decoded = gs_row_layout::decode_metered(input,s.row_bytes[..length],row,meter,context,Poll);
    if decoded.status != 0 { return Result { status: decoded.status, subcode: decoded.subcode, object: table.object, row: cell.row_id }; }
    let checked = gs_mutation_schema::candidate_metered(table,prepared,programs,broker,row,registers,s.defined,s.arena,json,clock,meter,context,Poll);
    if checked.status != 0 { return Result { status: checked.status, subcode: checked.subcode, object: checked.object, constraint: checked.constraint, row: cell.row_id }; }
    // Stored generated fields must agree with independent VM recomputation.
    // Newly added fields absent from an old layout are backfilled, not compared.
    let directory = gs_value::validate_directory_metered(s.row_bytes[..length],meter,context,Poll);
    if directory.status != 0 { return Result { status: directory.status, object: table.object, row: cell.row_id }; }
    for i in columns {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let ordinal = input.ordinals[i];
        if table.storage.columns[i].dropped || table.storage.columns[i].generated != 1 || ordinal < 0 { continue; }
        let stored = gs_value::decode_field_metered(s.row_bytes[..length],directory,ordinal,table.storage.bindings[i].descriptor,meter,context,Poll);
        if stored.status != 0 { return Result { status: stored.status, subcode: stored.subcode, object: table.object, row: cell.row_id }; }
        let expected = row[i]; let actual = stored.value;
        var equal = expected.is_null == actual.is_null;
        if equal && !expected.is_null {
            if expected.descriptor.tag == gs_value::TEXT || expected.descriptor.tag == gs_value::BLOB {
                equal = expected.bytes.len == actual.bytes.len && gs_bytes::matches_metered(expected.bytes,0,actual.bytes,meter,context,Poll);
            } else if expected.descriptor.tag == gs_value::DOUBLE { equal = expected.real == actual.real; }
            else { equal = expected.integer == actual.integer; }
        }
        if !equal { return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT }, object: table.object, row: cell.row_id }; }
    }
    return Result { status: checked.status, subcode: checked.subcode, object: table.object, constraint: checked.constraint, row: cell.row_id, bytes: checked.bytes_used };
}
struct IndexStream {
    output: u8[:], count: i64, previous_nonnull_key: i64 = 0, result: Result = Result {}
}
fn spill_failure(result: Result&, failure: gs_temporary::Result) {
    result.status = failure.status; result.subcode = failure.subcode;
    result.cleanup_status = failure.secondary; result.spill = failure;
}
fn record_close(result: Result&, closed: gs_temporary::Result) {
    let status = if closed.status != 0 { closed.status } else { closed.secondary };
    if status == 0 { return; }
    if result.status == 0 {
        spill_failure(result,closed); result.status = status;
    } else {
        if result.cleanup_status == 0 { result.cleanup_status = status; }
        if result.spill.secondary == 0 {
            result.spill.secondary = status;
            result.spill.secondary_native_status = if closed.status != 0 { closed.native_status } else { closed.secondary_native_status };
            result.spill.secondary_error = if closed.status != 0 { closed.error } else { closed.secondary_error };
            result.spill.cleanup = if closed.cleanup.status != 0 { closed.cleanup } else {
                gs_native_budget::Result { status: closed.status, native_status: closed.native_status, error: closed.error,
                    secondary_status: closed.secondary, secondary_native_status: closed.secondary_native_status,
                    secondary_error: closed.secondary_error, required: closed.required, available: closed.available }
            };
        }
    }
}
// The B-tree writer and its callback consume the same meter and I/O budget in
// actual operation order. Pure callers can supply separate state; production
// already aliases the pager's references.
fn index_metered<C,Poll>(table: const gs_table_schema::Descriptor&, prepared: const gs_mutation_schema::Prepared&, index: const gs_mutation_schema::Index&,
    tree: gs_btree::Tree, build: bool, pager: gs_pager::Store&, broker: gs_memory::Broker&, programs: gs_schema_program::Pool&,
    s: Scratch&, json: gs_json::Budget?, clock: const gs_builtin::StatementClock&, lease: gs_host::Lease,
    external: gs_query_sort::Workspace, spill: IndexSpill&, meter: gs_work::Meter&, context: C&) -> Result {
    let columns = table.storage.bindings.len;
    if !table.ready || !prepared.ready || prepared.table != table.object || tree.owner != index.object || tree.db != table.db ||
       tree.kind != gs_page::TREE_INDEX || !gs_pager::valid(pager,tree.db) || spill.input.runtime != 0 || spill.sorted.runtime != 0 ||
       lease.category != gs_memory::METADATA || !gs_host::lease_valid(broker,lease,requirements(s,columns,0,index.count,index.includes)) {
        return Result { status: gs_catalog::MISUSE, object: index.object };
    }
    let d .= pager.databases[tree.db];
    let installed = gs_pager::set_operation(pager,tree.db,meter,d.polling,external.io);
    if installed != 0 { return Result { status: installed, object: index.object }; }
    var keep_input = false;
    var result = index_stream_metered(table,prepared,index,tree,build,pager,broker,programs,s,json,clock,external,spill,d.work,context,d.budget,keep_input,Poll);
    external.io = d.budget;
    var none = gs_query_rows::Handle {};
    let closed = if keep_input { gs_query_sort::close_pair(broker,external,none,spill.sorted) }
        else { gs_query_sort::close_pair(broker,external,spill.input,spill.sorted) };
    record_close(result,closed);
    d.budget = external.io; meter = d.work;
    return result;
}
fn index_stream_metered<C,Poll>(table: const gs_table_schema::Descriptor&, prepared: const gs_mutation_schema::Prepared&, index: const gs_mutation_schema::Index&,
    tree: gs_btree::Tree, build: bool, pager: gs_pager::Store&, broker: gs_memory::Broker&, programs: gs_schema_program::Pool&,
    s: Scratch&, json: gs_json::Budget?, clock: const gs_builtin::StatementClock&,
    external: gs_query_sort::Workspace, spill: IndexSpill&, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&,
    keep_input: bool&) -> Result {
    let columns = table.storage.bindings.len;
    var row: gs_value::Value[..] = [..columns]; var registers: gs_value::Value[..] = [..s.defined.len];
    var terms: gs_key::Term[..] = [..index.count]; var included: gs_value::Value[..] = [..index.includes];
    for i in columns {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        row.push(gs_value::Value {});
    }
    for i in s.defined.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        registers.push(gs_value::Value {});
    }
    for i in index.count {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        terms.push(gs_key::Term { value: gs_value::Value {} });
    }
    for i in index.includes {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        included.push(gs_value::Value {});
    }
    // The key already has canonical direction, collation and null ordering.
    // Sort the BLOB lexicographically, breaking ties on the exact BIGINT RowId.
    let types = [gs_value::Type { tag: gs_value::BLOB },gs_value::Type { tag: gs_value::BIGINT },
        gs_value::Type { tag: gs_value::BLOB },gs_value::Type { tag: gs_value::BOOLEAN }];
    let keys = [gs_query_order::Key { column: 0 }];
    let options = gs_query_sort::Options { memory_bytes: external.options.memory_bytes, hard_row_bytes: INDEX_ROW_BYTES,
        temp_parent: external.options.temp_parent, max_fan_in: external.options.max_fan_in };
    var result = Result { object: index.object, constraint: if index.constraint == gs_catalog::MAX_ID { 0 } else { index.constraint } };
    let first = edge(pager,broker,table.tree,meter); var cursor = first.cursor; var status = first.status;
    var count: i64 = 0;
    while status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let decoded = decode_metered(table,cursor,prepared,pager,broker,programs,s,row,registers,json,clock,meter,context,Poll);
        if decoded.status != 0 { return decoded; } result.rows += 1;
        let entry = gs_mutation_schema::entry_metered(table,index,decoded.row,row,programs,broker,terms,included,registers,s.defined,s.arena[decoded.bytes..],s.entry,json,clock,meter,context,Poll);
        if entry.status != 0 { return Result { status: entry.status, subcode: entry.subcode, object: index.object, row: decoded.row }; }
        if entry.present {
            if spill.input.runtime == 0 {
                let opened = gs_query_rows::open(broker,external.rows,external.owner,external.runtime,external.invocation,options.memory_bytes,options.hard_row_bytes);
                if opened.status != 0 { spill_failure(result,gs_temporary::Result { status: opened.status }); return result; }
                spill.input = opened.handle;
            }
            let split = 16 + entry.key_bytes;
            let values = [gs_value::Value { descriptor: types[0], is_null: false, bytes: s.entry[16..split] },
                gs_value::Value { descriptor: types[1], is_null: false, integer: decoded.row as i64 },
                gs_value::Value { descriptor: types[2], is_null: false, bytes: s.entry[split..entry.bytes] },
                gs_value::Value { descriptor: types[3], is_null: false, integer: if entry.nullable { 1 } else { 0 } }];
            let appended = gs_query_rows::append(broker,external.slab,external.tracker,external.run,external.quota,external.rows,spill.input,
                values,options.temp_parent,meter,context,io,Poll);
            if appended.status != 0 { spill_failure(result,appended); return result; }
            count += 1;
        }
        status = advance(pager,broker,table.tree,cursor,meter);
    }
    if status != gs_btree::NOT_FOUND { return Result { status: status, object: index.object }; }
    if spill.input.runtime != 0 {
        let sealed = gs_query_rows::seal(broker,external.slab,external.tracker,external.run,external.quota,external.rows,spill.input,meter,context,io,Poll);
        if sealed.status != 0 { spill_failure(result,sealed); return result; }
        let sorted = gs_query_sort::sort(broker,external.slab,external.tracker,external.run,external.quota,external.rows,external.sorter,
            spill.input,types,keys,1,external.owner,external.runtime,external.invocation,options,meter,context,io,Poll);
        spill.sorted = sorted.handle;
        if sorted.diagnostic.status != 0 { spill_failure(result,sorted.diagnostic); return result; }
        // A ready sorter owns its rows. Release the scan input (and its quota)
        // before writing or validating leaves. Do not retry a failed input
        // close here; the owner still has the handle and the exact failure.
        var none = gs_query_sort::Handle {};
        external.io = io;
        let closed = gs_query_sort::close_pair(broker,external,spill.input,none);
        io = external.io;
        if closed.status != 0 || closed.secondary != 0 {
            keep_input = true; record_close(result,closed); return result;
        }
    }
    var input = IndexStream { output: s.entry, count: count, result: result };
    fn next(stream: IndexStream&) -> gs_btree::BulkItem {
        if spill.sorted.runtime == 0 { return gs_btree::BulkItem { end: true }; }
        let item = gs_query_sort::next(broker,external.slab,external.run,external.rows,external.sorter,spill.sorted,types,keys,meter,context,io,Poll);
        if item.status != 0 {
            spill_failure(stream.result,gs_temporary::Result { status: item.status, native_status: item.native_status, error: item.error });
            return gs_btree::BulkItem { status: item.status };
        }
        if item.end || stream.result.entries == stream.count {
            if item.end && stream.result.entries == stream.count { return gs_btree::BulkItem { end: true }; }
            return gs_btree::BulkItem { status: gs_catalog::CORRUPT };
        }
        let directory = gs_value::validate_directory_metered(item.bytes,meter,context,Poll);
        if directory.status != 0 { return gs_btree::BulkItem { status: directory.status }; }
        if directory.fields != types.len { return gs_btree::BulkItem { status: gs_catalog::CORRUPT }; }
        var values: gs_value::Value[4] = [gs_value::Value {};4];
        for i in types.len {
            let value = gs_value::decode_field_metered(item.bytes,directory,i,types[i],meter,context,Poll);
            if value.status != 0 { return gs_btree::BulkItem { status: value.status }; }
            if value.value.is_null { return gs_btree::BulkItem { status: gs_catalog::CORRUPT }; }
            values[i] = value.value;
        }
        let key = values[0].bytes; let row_id = values[1].integer as! u64;
        let payload = values[2].bytes; let nullable = values[3].integer != 0;
        let split = 16 + key.len; let length = split + payload.len;
        if key.len < 1 || key.len > gs_tree_page::MAX_KEY_BYTES || !gs_tree_page::valid_row_id(row_id) ||
           length > gs_tree_page::MAX_INDEX_CELL_BYTES || length > stream.output.len ||
           (payload.len == 0) != (index.includes == 0) {
            return gs_btree::BulkItem { status: gs_catalog::CORRUPT };
        }
        // Previous bytes are still in the output buffer until Next overwrites
        // them. No second retained copy of the key is needed for UNIQUE.
        if index.unique && !nullable && stream.previous_nonnull_key == key.len {
            gs_work::count(meter.physical.key_comparisons);
            if gs_bytes::matches_metered(stream.output,16,key,meter,context,Poll) {
                stream.result.subcode = gs_error::UNIQUE; stream.result.row = row_id;
                return gs_btree::BulkItem { status: gs_catalog::CONSTRAINT };
            }
            if meter.status != 0 { return gs_btree::BulkItem { status: meter.status }; }
        }
        if !gs_work::spend(meter,context,16,Poll) { return gs_btree::BulkItem { status: meter.status }; }
        gs_page::write_u16(stream.output,0,key.len as u16); gs_page::write_u16(stream.output,2,0);
        gs_page::write_u64(stream.output,4,row_id); gs_page::write_u32(stream.output,12,payload.len as u32);
        let copied_key = gs_catalog::copy_metered(stream.output[16..split],key,meter,context,Poll);
        if copied_key != 0 { return gs_btree::BulkItem { status: copied_key }; }
        let copied_payload = gs_catalog::copy_metered(stream.output[split..length],payload,meter,context,Poll);
        if copied_payload != 0 { return gs_btree::BulkItem { status: copied_payload }; }
        stream.previous_nonnull_key = if nullable { 0 } else { key.len };
        stream.result.entries += 1; stream.result.bytes += length;
        return gs_btree::BulkItem { bytes: stream.output[..length] };
    }
    let stored = edge(pager,broker,tree,meter); var actual = stored.cursor; status = stored.status;
    if status != 0 && status != gs_btree::NOT_FOUND { return Result { status: status, object: index.object }; }
    if build {
        let empty = status == gs_btree::NOT_FOUND;
        var seed = tree; if !empty { seed.root = gs_page::NULL_PAGE; }
        let built = gs_btree::bulk_build_stream(pager,broker,seed,input,next);
        input.result.status = built.status; input.result.root = built.tree.root;
        if input.result.cleanup_status == 0 { input.result.cleanup_status = built.cleanup_status; }
        input.result.replaced = built.status == 0 && !empty; return input.result;
    }
    // Regenerate from the table, then compare physical bytes against every
    // actual cell, including RowId and INCLUDE, with neither side trusted.
    loop {
        let expected = next(input);
        if expected.status != 0 { input.result.status = expected.status; return input.result; }
        if expected.end {
            input.result.status = if status == gs_btree::NOT_FOUND { 0 } else { gs_catalog::CORRUPT };
            input.result.root = tree.root; return input.result;
        }
        if status == gs_btree::NOT_FOUND { return Result { status: gs_catalog::CORRUPT, object: index.object }; }
        let found = current(pager,broker,tree,actual,s.cell,meter); if found.status != 0 { return Result { status: found.status }; }
        if expected.bytes.len != found.length || !gs_bytes::matches_metered(expected.bytes,0,s.cell[..found.length],meter,context,Poll) {
            return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT }, object: index.object };
        }
        status = advance(pager,broker,tree,actual,meter);
        if status != 0 && status != gs_btree::NOT_FOUND { return Result { status: status, object: index.object }; }
    }
}
// Real physical retirement, including row overflow and internal pages, through
// the existing delete/rebalance path. O(entries log_B(entries)), O(page) stack;
// rollback restores every freed page. Never dispose the new replacement root.
fn retire_metered<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree,
    cell: u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    var current_tree = tree;
    loop {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let first = edge(pager,broker,current_tree,meter);
        if first.status == gs_btree::NOT_FOUND {
            let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return entered; }
            let status = gs_pager::free_page(pager,broker,tree.db,current_tree.root); gs_query_index::leave(pager,tree.db,meter); return status;
        }
        if first.status != 0 { return first.status; }
        let found = current(pager,broker,current_tree,first.cursor,cell,meter); if found.status != 0 { return found.status; }
        let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return entered; }
        let status, root = gs_btree::erase(pager,broker,current_tree,cell[..found.length]); gs_query_index::leave(pager,tree.db,meter);
        if status != 0 { return status; } current_tree.root = root;
    }
}

// Prospective descriptor retains every old layout, so decoding overlays added
// columns' evaluated defaults before generated/constraint evaluation.
// A rewrite forms the new tree in RowId order. Its own leaf and overflow
// writes can invalidate cursors; reseek the last RowId only when necessary.
struct TableRewrite {
    output: u8[:], cursor: gs_btree::Cursor, previous: u64 = 0, result: Result = Result {}
}
fn table_metered<C,Poll>(table: const gs_table_schema::Descriptor&, prepared: const gs_mutation_schema::Prepared&, rewrite: bool,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, programs: gs_schema_program::Pool&, s: Scratch&,
    json: gs_json::Budget?, clock: const gs_builtin::StatementClock&, lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> Result {
    if !table.ready || !prepared.ready || table.object != prepared.table || lease.category != gs_memory::METADATA {
        return Result { status: gs_catalog::MISUSE, object: table.object };
    }
    let current_layout = gs_table_schema::layout(table,prepared.layout,meter,context,Poll);
    if current_layout < 0 { return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
    let layout = table.storage.layouts[current_layout]; let columns = table.storage.bindings.len;
    let ordinals = table.storage.ordinals[layout.start..layout.start + columns];
    let fields = if rewrite { layout.fields } else { 0 };
    if !gs_host::lease_valid(broker,lease,requirements(s,columns,fields,0,0)) { return Result { status: gs_catalog::MISUSE, object: table.object }; }
    var row: gs_value::Value[..] = [..columns]; var physical: gs_value::Value[..] = [..fields];
    var registers: gs_value::Value[..] = [..s.defined.len];
    for i in columns {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        row.push(gs_value::Value {});
    }
    for i in fields {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        physical.push(gs_value::Value {});
    }
    for i in s.defined.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        registers.push(gs_value::Value {});
    }
    let first = edge(pager,broker,table.tree,meter);
    if first.status != 0 {
        return Result { status: if first.status == gs_btree::NOT_FOUND { 0 } else { first.status }, object: table.object, root: table.tree.root };
    }
    if !rewrite {
        var cursor = first.cursor; var count: i64 = 0; var status = first.status;
        while status == 0 {
            let decoded = decode_metered(table,cursor,prepared,pager,broker,programs,s,row,registers,json,clock,meter,context,Poll);
            if decoded.status != 0 { return decoded; }
            count += 1; status = advance(pager,broker,table.tree,cursor,meter);
        }
        return Result { status: if status == gs_btree::NOT_FOUND { 0 } else { status },
            object: table.object, root: table.tree.root, rows: count, entries: count };
    }
    let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
    let operation .= pager.databases[table.db];
    var stream = TableRewrite { output: s.entry, cursor: first.cursor, result: Result { object: table.object } };
    fn next(input: TableRewrite&) -> gs_btree::BulkItem {
        if input.cursor.epoch != operation.view_generation {
            var found = gs_btree::Found {};
            if input.previous == 0 { found = gs_btree::edge(pager,broker,table.tree,false); }
            else {
                var probe: u8[32] = [0;32]; gs_catalog::probe(input.previous,probe);
                found = gs_btree::seek(pager,broker,table.tree,probe);
            }
            if found.status != 0 {
                return gs_btree::BulkItem { status: if found.status == gs_btree::NOT_FOUND { gs_catalog::CORRUPT } else { found.status } };
            }
            input.cursor = found.cursor;
        }
        if input.previous != 0 {
            let status = gs_btree::advance(pager,broker,table.tree,input.cursor,false);
            if status == gs_btree::NOT_FOUND { return gs_btree::BulkItem { end: true }; }
            if status != 0 { return gs_btree::BulkItem { status: status }; }
        }
        let decoded = decode_metered(table,input.cursor,prepared,pager,broker,programs,s,row,registers,json,clock,operation.work,context,Poll);
        if decoded.status != 0 { input.result = decoded; return gs_btree::BulkItem { status: decoded.status }; }
        for i in columns {
            if !gs_work::spend(operation.work,context,1,Poll) { return gs_btree::BulkItem { status: operation.work.status }; }
            if ordinals[i] >= 0 { physical[ordinals[i]] = row[i]; }
        }
        let size = gs_value::row_size_metered(physical,operation.work,context,Poll);
        if size.status != 0 || size.bytes > s.encoded.len {
            input.result.row = decoded.row;
            return gs_btree::BulkItem { status: if size.status != 0 { size.status } else { gs_catalog::LIMIT } };
        }
        let encoded = gs_value::encode_validated_row_metered(physical,s.encoded[..size.bytes],operation.work,context,Poll);
        if encoded != 0 { return gs_btree::BulkItem { status: encoded }; }
        let length, built = gs_btree::row_cell(pager,broker,table.tree,decoded.row,prepared.layout,s.encoded[..size.bytes],input.output);
        if built != 0 { return gs_btree::BulkItem { status: built }; }
        input.previous = decoded.row; input.result.rows += 1; input.result.bytes += length;
        return gs_btree::BulkItem { bytes: input.output[..length] };
    }
    let seed = gs_btree::Tree { db: table.db, owner: table.object, kind: gs_page::TREE_TABLE };
    let built = gs_btree::bulk_build_stream(pager,broker,seed,stream,next);
    gs_query_index::leave(pager,table.db,meter);
    stream.result.status = built.status; stream.result.root = built.tree.root;
    stream.result.replaced = built.status == 0; stream.result.cleanup_status = built.cleanup_status;
    stream.result.entries = stream.result.rows;
    return stream.result;
}
