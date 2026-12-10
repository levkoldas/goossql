import .mutation_constraints;
import .mutation_compile;
namespace gs_mutation_apply;

// PDF §13: read/evaluate/materialize first, then call physical changes from the
// caller's pager statement. B+tree writes use Bayer/McCreight path operations:
// https://doi.org/10.1007/BF00288683 . Each row costs O(index VM work + row bytes
// + (indexes+1)*log_B(rows)) page operations. Every nonzero result requires the
// caller to roll back its statement and restore catalog visibility. This module
// NEVER begins/completes/commits a transaction or exposes RETURNING output.
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, subcode: u32 = 0, object: u64 = 0, constraint: u64 = 0,
    row: u64 = 0, affected: u64 = 0, bytes_used: i64 = 0, temporary: gs_temporary::Result = gs_temporary::Result {}
}
struct Version { table: u64 = 0, row: u64 = 0, version: u64 = 0, upsert: bool = false }
struct Versions { entries: Version[:], count: i64 = 0 }
struct Scratch {
    defined: bool[:], arena: u8[:], row_bytes: u8[:], cell: u8[:], index_cell: u8[:]
}
// Sorted-array statement-local mutation versions. Lookup O(log(changed rows)),
// insertion O(changed rows), O(changed rows) admitted storage. No count/epoch is
// silently reset after failure. Discard the complete Versions after outer undo.
fn version<C,Poll>(versions: const Versions&, table: u64, row: u64, meter: gs_work::Meter&, context: C&) -> i64 {
    var low: i64 = 0; var high = versions.count;
    while low < high {
        if !gs_work::spend(meter,context,1,Poll) { return -1; }
        let middle = low + (high - low) / 2; let item = versions.entries[middle];
        if item.table < table || (item.table == table && item.row < row) { low = middle + 1; } else { high = middle; }
    }
    return low;
}
fn current_version<C,Poll>(versions: const Versions&, table: u64, row: u64, meter: gs_work::Meter&, context: C&) -> u64, i32 {
    let at = version(versions,table,row,meter,context,Poll); if at < 0 { return 0,meter.status; }
    return if at < versions.count && versions.entries[at].table == table && versions.entries[at].row == row { versions.entries[at].version } else { 0 as u64 },0;
}
fn touch_metered<C,Poll>(versions: Versions&, table: u64, row: u64, expected: u64, check_expected: bool, upsert: bool,
    meter: gs_work::Meter&, context: C&) -> Result {
    if versions.count < 0 || versions.count > versions.entries.len || !gs_page::valid_object_id(table) || !gs_tree_page::valid_row_id(row) { return Result { status: gs_memory::MISUSE }; }
    let at = version(versions,table,row,meter,context,Poll); if at < 0 { return Result { status: meter.status }; }
    let exists = at < versions.count && versions.entries[at].table == table && versions.entries[at].row == row;
    let observed = if exists { versions.entries[at].version } else { 0 as u64 };
    if check_expected && observed != expected { return Result { status: gs_catalog::CONSTRAINT, subcode: gs_error::MUTATION_CONFLICT, object: table, row: row }; }
    if upsert && exists && versions.entries[at].upsert { return Result { status: gs_catalog::CONSTRAINT, subcode: gs_error::UPSERT_CARDINALITY, object: table, row: row }; }
    if observed == gs_catalog::MAX_ID { return Result { status: gs_memory::LIMIT, object: table, row: row }; }
    if !exists {
        if versions.count == versions.entries.len { return Result { status: gs_memory::LIMIT, object: table, row: row }; }
        var end = versions.count;
        while end > at {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            versions.entries[end] = versions.entries[end - 1]; end -= 1;
        }
        versions.entries[at] = Version { table: table, row: row }; versions.count += 1;
    }
    versions.entries[at].version = observed + 1; if upsert { versions.entries[at].upsert = true; } return Result { row: row };
}
fn publish_root(pager: gs_pager::Store&, broker: gs_memory::Broker&, session: gs_catalog::Session&, cache: gs_catalog::Cache&,
    tree: gs_btree::Tree&, root: u64, meter: gs_work::Meter&) -> i32 {
    if root == tree.root { return 0; }
    let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return entered; }
    let status = gs_catalog::update_physical_root(pager,broker,session,cache,tree.owner,root);
    gs_query_index::leave(pager,tree.db,meter); if status == 0 { tree.root = root; } return status;
}
fn erase(pager: gs_pager::Store&, broker: gs_memory::Broker&, session: gs_catalog::Session&, cache: gs_catalog::Cache&,
    tree: gs_btree::Tree&, cell: const u8[:], meter: gs_work::Meter&) -> i32 {
    let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return entered; }
    let status, root = gs_btree::erase(pager,broker,tree,cell); gs_query_index::leave(pager,tree.db,meter);
    if status != 0 { return if status == gs_btree::NOT_FOUND { gs_catalog::CORRUPT } else { status }; }
    return publish_root(pager,broker,session,cache,tree,root,meter);
}
fn insert(pager: gs_pager::Store&, broker: gs_memory::Broker&, session: gs_catalog::Session&, cache: gs_catalog::Cache&,
    tree: gs_btree::Tree&, cell: const u8[:], meter: gs_work::Meter&) -> i32 {
    let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return entered; }
    let status, root = gs_btree::insert(pager,broker,tree,cell); gs_query_index::leave(pager,tree.db,meter);
    if status != 0 { return status; } return publish_root(pager,broker,session,cache,tree,root,meter);
}
// Pass the borrowed descriptor by value: its byte/default origins, not the
// lifetime of a caller's descriptor copy, must bound the decoded row.
fn read_metered<C,Poll>(view: const gs_catalog::View&, table: gs_table_schema::Descriptor, row_id: u64,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, programs: gs_schema_program::Pool&, s: Scratch,
    row: gs_value::Value[:], registers: gs_value::Value[:], json: gs_json::Budget?, clock: const gs_builtin::StatementClock&,
    meter: gs_work::Meter&, context: C&) -> Result {
    if !table.ready || row.len != table.storage.bindings.len || s.cell.len < 1056 { return Result { status: gs_memory::MISUSE }; }
    let loaded = gs_mutation_constraints::tree(view,table.db,table.object,meter,context,Poll); if loaded.status != 0 { return Result { status: loaded.status }; }
    var probe: u8[32] = [0;32]; gs_catalog::probe(row_id,probe);
    let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
    let current = gs_btree::lookup(pager,broker,loaded.tree,probe,s.cell); gs_query_index::leave(pager,table.db,meter);
    if current.status != 0 { return Result { status: current.status, object: table.object, row: row_id }; }
    let cell_header = gs_btree::probe_header(loaded.tree);
    let cell = gs_tree_page::decode_cell(s.cell[..current.length],cell_header);
    if cell.status != 0 { return Result { status: cell.status, object: table.object, row: row_id }; }
    let ordinal = gs_table_schema::layout(table,cell.layout_version,meter,context,Poll);
    if ordinal < 0 { return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
    let physical = table.storage.layouts[ordinal];
    let layout = gs_row_layout::Layout { physical.version,physical.fields,table.storage.bindings,table.storage.defaults,
        table.storage.ordinals[physical.start..physical.start + table.storage.bindings.len] };
    let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
    let length, status = gs_btree::read_row(pager,broker,loaded.tree,s.cell[..current.length],s.row_bytes); gs_query_index::leave(pager,table.db,meter);
    if status != 0 { return Result { status: status }; }
    let decoded = gs_row_layout::decode_metered(layout,s.row_bytes[..length],row,meter,context,Poll);
    if decoded.status != 0 { return Result { status: decoded.status, subcode: decoded.subcode, object: table.object, row: row_id }; }
    let evaluated = gs_generated_row::evaluate_metered(programs,broker,table.storage.targets,table.storage.order,row,registers,s.defined,s.arena,json,clock,meter,context,Poll);
    return Result { status: evaluated.status, subcode: evaluated.subcode, object: table.object, row: row_id, bytes_used: evaluated.bytes_used };
}
// The encoded physical entry is authoritative: expression/partial keys are
// never recomputed for validation, and INCLUDE payload is not key identity.
fn journal_metered<C,Poll>(prepared: const gs_mutation_schema::Prepared&, index: const gs_mutation_schema::Index&,
    row: u64, added: bool, entry: gs_mutation_schema::Entry, cell: const u8[:], journal: gs_mutation_constraints::Journal,
    pager: gs_pager::Store&, db: i64, broker: gs_memory::Broker&, meter: gs_work::Meter&, context: C&) -> Result {
    let key = cell[16..16 + entry.key_bytes];
    if added && index.unique && !entry.nullable {
        let recorded = gs_mutation_constraints::record_metered(journal,index.object,
            if index.constraint == gs_catalog::MAX_ID { 0 } else { index.constraint },row,gs_mutation_constraints::NEW_UNIQUE,
            key,pager,db,broker,meter,context,Poll);
        if recorded.status != 0 { return Result { status: recorded.status, temporary: recorded }; }
    }
    var at = index.references;
    while at >= 0 {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let reference = prepared.storage.constraints[at]; at = reference.next;
        if reference.parent == added || (reference.parent && entry.nullable) { continue; }
        let recorded = gs_mutation_constraints::record_metered(journal,index.object,reference.object,row,
            if added { gs_mutation_constraints::NEW_CHILD } else { gs_mutation_constraints::OLD_PARENT },key,pager,db,broker,meter,context,Poll);
        if recorded.status != 0 { return Result { status: recorded.status, temporary: recorded }; }
    }
    return Result {};
}
// old/new must borrow caller-pinned rows (not evictable page/cache/row-store
// buffers). candidate_metered has already produced NEW and checked local rules.
// Parent runs RESTRICT before this primitive, then captures RETURNING and drains
// actual generated actions before moving to the next materialized direct row.
fn change_metered<C,Poll>(table: const gs_table_schema::Descriptor&, prepared: const gs_mutation_schema::Prepared&, kind: u16,
    requested_row: u64, old: const gs_value::Value[:], new: const gs_value::Value[:], expected_version: u64, check_version: bool, upsert: bool,
    versions: Versions&, journal: gs_mutation_constraints::Journal, pager: gs_pager::Store&, broker: gs_memory::Broker&, session: gs_catalog::Session&, cache: gs_catalog::Cache&,
    programs: gs_schema_program::Pool&, s: Scratch, physical: gs_value::Value[:], included: gs_value::Value[:], terms: gs_key::Term[:],
    registers: gs_value::Value[:], json: gs_json::Budget?, clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&) -> Result {
    if !table.ready || !prepared.ready || prepared.table != table.object || prepared.epoch != session.schema_epoch ||
       table.db != session.db || !gs_pager::valid(pager,table.db) || !pager.databases[table.db].statement || !cache.valid ||
       kind < gs_mutation_compile::INSERT || kind > gs_mutation_compile::DELETE || s.cell.len < 1056 || s.index_cell.len < 2000 ||
       (kind != gs_mutation_compile::INSERT && old.len != table.storage.bindings.len) ||
       (kind != gs_mutation_compile::DELETE && new.len != table.storage.bindings.len) || physical.len < prepared.fields {
        return Result { status: gs_memory::MISUSE };
    }
    var row_id = requested_row;
    if kind == gs_mutation_compile::INSERT {
        let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
        let allocated = gs_catalog::allocate_row_id(pager,broker,session,cache,table.object); gs_query_index::leave(pager,table.db,meter);
        if allocated.status != 0 { return Result { status: allocated.status, object: table.object }; } row_id = allocated.id;
    }
    let touched = touch_metered(versions,table.object,row_id,expected_version,check_version,upsert,meter,context,Poll); if touched.status != 0 { return touched; }
    let table_view = gs_catalog::view(cache);
    let loaded = gs_mutation_constraints::tree(table_view,table.db,table.object,meter,context,Poll);
    if loaded.status != 0 { return Result { status: loaded.status }; } var tree = loaded.tree;
    if kind != gs_mutation_compile::INSERT {
        var probe: u8[32] = [0;32]; gs_catalog::probe(row_id,probe);
        let erased = erase(pager,broker,session,cache,tree,probe,meter); if erased != 0 { return Result { status: erased, object: table.object, row: row_id }; }
    }
    if kind != gs_mutation_compile::DELETE {
        let ordinal = gs_table_schema::layout(table,prepared.layout,meter,context,Poll);
        if ordinal < 0 { return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
        let mapping = table.storage.layouts[ordinal];
        for i in new.len {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            let at = table.storage.ordinals[mapping.start + i]; if at >= 0 { physical[at] = new[i]; }
        }
        let size = gs_value::row_size_metered(physical[..prepared.fields],meter,context,Poll); if size.status != 0 { return Result { status: size.status }; }
        if size.bytes > s.row_bytes.len { return Result { status: gs_memory::LIMIT }; }
        let encoded = gs_value::encode_row_metered(physical[..prepared.fields],s.row_bytes[..size.bytes],meter,context,Poll); if encoded != 0 { return Result { status: encoded }; }
        let entered = gs_query_index::enter(pager,table.db,meter); if entered != 0 { return Result { status: entered }; }
        let length, status = gs_btree::row_cell(pager,broker,tree,row_id,prepared.layout,s.row_bytes[..size.bytes],s.cell); gs_query_index::leave(pager,table.db,meter);
        if status != 0 { return Result { status: status }; }
        let inserted = insert(pager,broker,session,cache,tree,s.cell[..length],meter); if inserted != 0 { return Result { status: inserted, object: table.object, row: row_id }; }
    }
    for i in prepared.indexes {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let index: const gs_mutation_schema::Index& = prepared.storage.indexes[i];
        let index_view = gs_catalog::view(cache);
        let loaded = gs_mutation_constraints::tree(index_view,table.db,index.object,meter,context,Poll);
        if loaded.status != 0 { return Result { status: loaded.status }; } var index_tree = loaded.tree;
        if kind == gs_mutation_compile::UPDATE {
            var old_cell: u8[2000] = [0;2000];
            let old_entry = gs_mutation_schema::entry_metered(table,index,row_id,old,programs,broker,terms,included,registers,s.defined,s.arena,old_cell,json,clock,meter,context,Poll);
            if old_entry.status != 0 { return Result { status: old_entry.status, subcode: old_entry.subcode, object: index.object, row: row_id }; }
            let new_entry = gs_mutation_schema::entry_metered(table,index,row_id,new,programs,broker,terms,included,registers,s.defined,s.arena,s.index_cell,json,clock,meter,context,Poll);
            if new_entry.status != 0 { return Result { status: new_entry.status, subcode: new_entry.subcode, object: index.object, row: row_id }; }
            if old_entry.present == new_entry.present &&
               (!old_entry.present || (old_entry.bytes == new_entry.bytes && gs_bytes::matches(old_cell[..old_entry.bytes],0,s.index_cell[..new_entry.bytes]))) {
                continue;
            }
            if old_entry.present {
                let erased = erase(pager,broker,session,cache,index_tree,old_cell[..old_entry.bytes],meter);
                if erased != 0 { return Result { status: erased, object: index.object, row: row_id }; }
                let recorded = journal_metered(prepared,index,row_id,false,old_entry,old_cell,journal,pager,table.db,broker,meter,context,Poll);
                if recorded.status != 0 { return recorded; }
            }
            if new_entry.present {
                let inserted = insert(pager,broker,session,cache,index_tree,s.index_cell[..new_entry.bytes],meter);
                if inserted != 0 { return Result { status: inserted, object: index.object, row: row_id }; }
                let recorded = journal_metered(prepared,index,row_id,true,new_entry,s.index_cell,journal,pager,table.db,broker,meter,context,Poll);
                if recorded.status != 0 { return recorded; }
            }
            continue;
        }
        if kind != gs_mutation_compile::INSERT {
            let entry = gs_mutation_schema::entry_metered(table,index,row_id,old,programs,broker,terms,included,registers,s.defined,s.arena,s.index_cell,json,clock,meter,context,Poll);
            if entry.status != 0 { return Result { status: entry.status, subcode: entry.subcode, object: index.object, row: row_id }; }
            if entry.present {
                let erased = erase(pager,broker,session,cache,index_tree,s.index_cell[..entry.bytes],meter);
                if erased != 0 { return Result { status: erased, object: index.object, row: row_id }; }
                let recorded = journal_metered(prepared,index,row_id,false,entry,s.index_cell,journal,pager,table.db,broker,meter,context,Poll);
                if recorded.status != 0 { return recorded; }
            }
        }
        if kind != gs_mutation_compile::DELETE {
            let entry = gs_mutation_schema::entry_metered(table,index,row_id,new,programs,broker,terms,included,registers,s.defined,s.arena,s.index_cell,json,clock,meter,context,Poll);
            if entry.status != 0 { return Result { status: entry.status, subcode: entry.subcode, object: index.object, row: row_id }; }
            if entry.present {
                let inserted = insert(pager,broker,session,cache,index_tree,s.index_cell[..entry.bytes],meter);
                if inserted != 0 { return Result { status: inserted, object: index.object, row: row_id }; }
                let recorded = journal_metered(prepared,index,row_id,true,entry,s.index_cell,journal,pager,table.db,broker,meter,context,Poll);
                if recorded.status != 0 { return recorded; }
            }
        }
    }
    return Result { row: row_id, object: table.object, affected: 1 };
}
// ON CONFLICT is candidate-immediate, unlike statement-final ordinary UNIQUE.
// The caller constructs the UPDATE row with stored/excluded VM bindings, checks
// its WHERE, and touch_metered(upsert=true) detects repeated UPDATE targets.
fn conflict_metered<C,Poll>(view: const gs_catalog::View&, table: const gs_table_schema::Descriptor&,
    prepared: const gs_mutation_schema::Prepared&, index_id: u64, candidate: const gs_value::Value[:],
    pager: gs_pager::Store&, broker: gs_memory::Broker&, programs: gs_schema_program::Pool&, s: Scratch,
    terms: gs_key::Term[:], included: gs_value::Value[:], registers: gs_value::Value[:], json: gs_json::Budget?,
    clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&) -> gs_mutation_constraints::Probe {
    for i in prepared.indexes {
        if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_constraints::Probe { status: meter.status }; }
        let index: const gs_mutation_schema::Index& = prepared.storage.indexes[i]; if index.object != index_id { continue; }
        if !index.unique || index.constraint == gs_catalog::MAX_ID || index.predicate.pool != 0 { return gs_mutation_constraints::Probe { status: gs_memory::MISUSE }; }
        let entry = gs_mutation_schema::entry_metered(table,index,1,candidate,programs,broker,terms,included,registers,s.defined,s.arena,s.index_cell,json,clock,meter,context,Poll);
        if entry.status != 0 { return gs_mutation_constraints::Probe { status: entry.status, subcode: entry.subcode }; }
        if entry.nullable { return gs_mutation_constraints::Probe {}; }
        let loaded = gs_mutation_constraints::tree(view,table.db,index_id,meter,context,Poll);
        if loaded.status != 0 { return gs_mutation_constraints::Probe { status: loaded.status }; }
        return gs_mutation_constraints::prefix_probe(pager,broker,loaded.tree,s.index_cell[16..16 + entry.key_bytes],0,meter,context,Poll);
    }
    return gs_mutation_constraints::Probe { status: gs_memory::MISUSE };
}
