import .mutation_constraints;
import .query_rows;
namespace gs_schema_migrate;

// Real bounded CREATE INDEX / ALTER scans, shared schema VM and key codec.
// Heapsort follows Williams, CACM 7(6), 1964, DOI:10.1145/512274.512284.
// Backfill costs O(rows * VM work + entries log(entries) * key comparison),
// O(encoded cells + entries) admitted scratch. The existing bulk builder writes
// O(entries + pages) pages. Quota exhaustion fails the SAME caller statement;
// no internal batching, commits, permissive validator, or retained attestation.
// Row, VM and key carriers are operation-local owners: they may borrow catalog
// defaults, program literals and reusable row/arena bytes only until the scan
// returns. Caller scratch retains encoded bytes, never those borrowed Values.
struct Scratch {
    cell: u8[..], row_bytes: u8[..], encoded: u8[..], entry: u8[..], arena: u8[..], defined: bool[..],
    cells: u8[..], offsets: i64[..], order: i64[..], nonnull: bool[..],
    sorted: u8[..], sorted_offsets: i64[..]
}
struct Result {
    status: i32 = 0, subcode: u32 = 0, object: u64 = 0, constraint: u64 = 0, row: u64 = 0,
    root: u64 = gs_page::NULL_PAGE, rows: i64 = 0, entries: i64 = 0, bytes: i64 = 0, replaced: bool = false
}
fn requirements(s: const Scratch&, columns: i64, fields: i64, terms: i64, includes: i64) -> u64 {
    let charges = [gs_parser::array_storage(s.cell.len,0 as u8),gs_parser::array_storage(s.row_bytes.len,0 as u8),
        gs_parser::array_storage(s.encoded.len,0 as u8),gs_parser::array_storage(s.entry.len,0 as u8),gs_parser::array_storage(s.arena.len,0 as u8),
        gs_parser::array_storage(s.defined.len,false),gs_parser::array_storage(s.cells.len,0 as u8),
        gs_parser::array_storage(s.offsets.len,0 as i64),gs_parser::array_storage(s.order.len,0 as i64),
        gs_parser::array_storage(s.nonnull.len,false),gs_parser::array_storage(s.sorted.len,0 as u8),
        gs_parser::array_storage(s.sorted_offsets.len,0 as i64),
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
    row: gs_value::Value[:], registers: gs_value::Value[:], json: gs_json::JsonWorkspace&, clock: const gs_builtin::StatementClock&,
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
    if decoded != 0 { return Result { status: decoded, row: cell.row_id }; }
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
        if stored.status != 0 { return Result { status: stored.status, object: table.object, row: cell.row_id }; }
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
fn compare<C,Poll>(s: const Scratch&, a: i64, b: i64, meter: gs_work::Meter&, context: C&) -> i32 {
    let x = s.order[a]; let y = s.order[b]; let left = s.cells[s.offsets[x]..s.offsets[x + 1]]; let right = s.cells[s.offsets[y]..s.offsets[y + 1]];
    if !gs_work::spend(meter,context,min(gs_page::read_u16(left,0),gs_page::read_u16(right,0)) as u64,Poll) { return 0; }
    let header = gs_page::Header { type_id: gs_page::LEAF, flags: gs_page::TREE_INDEX };
    let order,status = gs_tree_page::compare_cells(left,header,right,header);
    if status != 0 { meter.status = status; } return order;
}
fn sift<C,Poll>(s: Scratch&, root: i64, count: i64, meter: gs_work::Meter&, context: C&) {
    var at = root;
    while at < count / 2 && meter.status == 0 {
        var next = 2 * at + 1;
        if next + 1 < count && compare(s,next,next + 1,meter,context,Poll) < 0 { next += 1; }
        if compare(s,at,next,meter,context,Poll) >= 0 { return; }
        let value = s.order[at]; s.order[at] = s.order[next]; s.order[next] = value; at = next;
    }
}
fn sort_metered<C,Poll>(s: Scratch&, count: i64, unique: bool, meter: gs_work::Meter&, context: C&) -> Result {
    var at = count / 2;
    while at > 0 && meter.status == 0 { at -= 1; sift(s,at,count,meter,context,Poll); }
    var end = count;
    while end > 1 && meter.status == 0 {
        end -= 1; let value = s.order[0]; s.order[0] = s.order[end]; s.order[end] = value; sift(s,0,end,meter,context,Poll);
    }
    if meter.status != 0 { return Result { status: meter.status }; }
    var used: i64 = 0; s.sorted_offsets[0] = 0;
    for i in count {
        let ordinal = s.order[i]; let item = s.cells[s.offsets[ordinal]..s.offsets[ordinal + 1]];
        if item.len > s.sorted.len - used { return Result { status: gs_catalog::LIMIT }; }
        if unique && i > 0 && s.nonnull[ordinal] && s.nonnull[s.order[i - 1]] {
            let previous = s.order[i - 1]; let left = s.cells[s.offsets[previous]..s.offsets[previous + 1]];
            let left_length: i64 = gs_page::read_u16(left,0); let right_length: i64 = gs_page::read_u16(item,0);
            if left_length == right_length && gs_bytes::matches_metered(left,16,item[16..16 + right_length],meter,context,Poll) {
                return Result { status: gs_catalog::CONSTRAINT, subcode: gs_error::UNIQUE, row: gs_page::read_u64(item,4) };
            }
        }
        let copied = gs_catalog::copy_metered(s.sorted[used..used + item.len],item,meter,context,Poll);
        if copied != 0 { return Result { status: copied }; }
        used += item.len; s.sorted_offsets[i + 1] = used;
    }
    return Result { bytes: used, entries: count };
}
// build=true returns the actual unpublished root. Empty materialized trees are
// populated in place; nonempty replacements use the existing bulk builder.
// build=false proves every recomputed entry equals the actual published tree,
// including missing/extra entries, expression keys, predicate and INCLUDE bytes.
fn index_metered<C,Poll>(table: const gs_table_schema::Descriptor&, prepared: const gs_mutation_schema::Prepared&, index: const gs_mutation_schema::Index&,
    tree: gs_btree::Tree, build: bool, pager: gs_pager::Store&, broker: gs_memory::Broker&, programs: gs_schema_program::Pool&,
    s: Scratch&, json: gs_json::JsonWorkspace&, clock: const gs_builtin::StatementClock&, lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> Result {
    let columns = table.storage.bindings.len;
    if !table.ready || !prepared.ready || prepared.table != table.object || tree.owner != index.object || tree.db != table.db || tree.kind != gs_page::TREE_INDEX ||
       lease.category != gs_memory::METADATA || !gs_host::lease_valid(broker,lease,requirements(s,columns,0,index.count,index.includes)) ||
       s.offsets.len == 0 || s.sorted_offsets.len == 0 { return Result { status: gs_catalog::MISUSE, object: index.object }; }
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
    let first = edge(pager,broker,table.tree,meter); var cursor = first.cursor; var status = first.status;
    var count: i64 = 0; var used: i64 = 0; var rows: i64 = 0; s.offsets[0] = 0;
    while status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let decoded = decode_metered(table,cursor,prepared,pager,broker,programs,s,row,registers,json,clock,meter,context,Poll);
        if decoded.status != 0 { return decoded; } rows += 1;
        let entry = gs_mutation_schema::entry_metered(table,index,decoded.row,row,programs,broker,terms,included,registers,s.defined,s.arena[decoded.bytes..],s.entry,json,clock,meter,context,Poll);
        if entry.status != 0 { return Result { status: entry.status, object: index.object, row: decoded.row }; }
        if entry.present {
            if count >= s.order.len || count >= s.nonnull.len || count + 1 >= s.offsets.len || count + 1 >= s.sorted_offsets.len || entry.bytes > s.cells.len - used { return Result { status: gs_catalog::LIMIT, object: index.object }; }
            let copied = gs_catalog::copy_metered(s.cells[used..used + entry.bytes],s.entry[..entry.bytes],meter,context,Poll);
            if copied != 0 { return Result { status: copied }; }
            used += entry.bytes;
            s.order[count] = count; s.nonnull[count] = !entry.nullable; count += 1; s.offsets[count] = used;
        }
        status = advance(pager,broker,table.tree,cursor,meter);
    }
    if status != gs_btree::NOT_FOUND { return Result { status: status, object: index.object }; }
    var sorted = sort_metered(s,count,index.unique,meter,context,Poll); sorted.object = index.object;
    sorted.constraint = if index.constraint == gs_catalog::MAX_ID { 0 } else { index.constraint }; sorted.rows = rows;
    if sorted.status != 0 { return sorted; }
    if build {
        let initial = edge(pager,broker,tree,meter);
        if initial.status == gs_btree::NOT_FOUND {
            var target = tree;
            for i in count {
                if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
                let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
                let inserted, root = gs_btree::insert(pager,broker,target,s.sorted[s.sorted_offsets[i]..s.sorted_offsets[i + 1]]);
                gs_query_index::leave(pager,table.db,meter);
                if inserted != 0 { return Result { status: inserted, object: index.object }; }
                target.root = root;
            }
            sorted.root = target.root; return sorted;
        }
        if initial.status != 0 { return Result { status: initial.status, object: index.object }; }
        let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
        let built = gs_btree::bulk_build(pager,broker,table.db,index.object,gs_page::TREE_INDEX,s.sorted[..sorted.bytes],s.sorted_offsets[..count + 1]);
        gs_query_index::leave(pager,table.db,meter); sorted.status = built.status; sorted.root = built.tree.root; sorted.replaced = built.status == 0; return sorted;
    }
    let stored = edge(pager,broker,tree,meter); var actual = stored.cursor; status = stored.status;
    for i in count {
        if status != 0 { return Result { status: if status == gs_btree::NOT_FOUND { gs_catalog::CORRUPT } else { status }, object: index.object }; }
        let found = current(pager,broker,tree,actual,s.entry,meter); if found.status != 0 { return Result { status: found.status }; }
        let expected = s.sorted[s.sorted_offsets[i]..s.sorted_offsets[i + 1]];
        if expected.len != found.length || !gs_bytes::matches_metered(expected,0,s.entry[..found.length],meter,context,Poll) { return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT }, object: index.object }; }
        status = advance(pager,broker,tree,actual,meter);
    }
    if status != gs_btree::NOT_FOUND { return Result { status: if status == 0 { gs_catalog::CORRUPT } else { status }, object: index.object }; }
    sorted.root = tree.root; return sorted;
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
// columns' evaluated defaults before generated/constraint evaluation. rewrite
// constructs a separate unpublished tree in RowId order. Overflow allocation
// invalidates cursors, so resume by stable RowId against the unchanged old tree.
// O(rows * (VM work + log_B(rows)) + output bytes), bounded caller scratch.
fn table_metered<C,Poll>(table: const gs_table_schema::Descriptor&, prepared: const gs_mutation_schema::Prepared&, rewrite: bool,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, programs: gs_schema_program::Pool&, s: Scratch&,
    json: gs_json::JsonWorkspace&, clock: const gs_builtin::StatementClock&, lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> Result {
    if !table.ready || !prepared.ready || table.object != prepared.table ||
       lease.category != gs_memory::METADATA || s.offsets.len == 0 {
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
    var found = edge(pager,broker,table.tree,meter); var count: i64 = 0; var used: i64 = 0; s.offsets[0] = 0;
    while found.status == 0 {
        let decoded = decode_metered(table,found.cursor,prepared,pager,broker,programs,s,row,registers,json,clock,meter,context,Poll);
        if decoded.status != 0 { return decoded; }
        if rewrite {
            for i in columns {
                if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
                if ordinals[i] >= 0 { physical[ordinals[i]] = row[i]; }
            }
            let size = gs_value::row_size_metered(physical[..layout.fields],meter,context,Poll);
            if size.status != 0 { return Result { status: size.status, object: table.object, row: decoded.row }; }
            if size.bytes > s.encoded.len || count + 1 >= s.offsets.len { return Result { status: gs_catalog::LIMIT }; }
            let encoded = gs_value::encode_row_metered(physical[..layout.fields],s.encoded[..size.bytes],meter,context,Poll);
            if encoded != 0 { return Result { status: encoded }; }
            let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
            let length, built = gs_btree::row_cell(pager,broker,table.tree,decoded.row,prepared.layout,s.encoded[..size.bytes],s.entry);
            gs_query_index::leave(pager,table.db,meter); if built != 0 { return Result { status: built }; }
            if length > s.cells.len - used { return Result { status: gs_catalog::LIMIT }; }
            let copied = gs_catalog::copy_metered(s.cells[used..used + length],s.entry[..length],meter,context,Poll);
            if copied != 0 { return Result { status: copied }; }
            used += length; s.offsets[count + 1] = used;
            var probe: u8[32] = [0;32]; gs_catalog::probe(decoded.row,probe);
            let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
            found = gs_btree::seek(pager,broker,table.tree,probe); gs_query_index::leave(pager,table.db,meter);
            if found.status != 0 { return Result { status: if found.status == gs_btree::NOT_FOUND { gs_catalog::CORRUPT } else { found.status } }; }
        }
        count += 1; found.status = advance(pager,broker,table.tree,found.cursor,meter);
    }
    if found.status != gs_btree::NOT_FOUND { return Result { status: found.status }; }
    var result = Result { object: table.object, root: table.tree.root, rows: count, entries: count, bytes: used };
    if rewrite && count != 0 {
        let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
        let built = gs_btree::bulk_build(pager,broker,table.db,table.object,gs_page::TREE_TABLE,s.cells[..used],s.offsets[..count + 1]);
        gs_query_index::leave(pager,table.db,meter); result.status = built.status; result.root = built.tree.root; result.replaced = built.status == 0;
    }
    return result;
}
