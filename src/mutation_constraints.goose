import .mutation_schema;
import .query_rows;
namespace gs_mutation_constraints;

// Immediate DML validates only actual index edits, recorded in the existing
// admitted, spillable row spool. Obsolete NEW (key,RowId) images are discarded
// by exact lookup; surviving keys and removed parent prefixes use point probes.
// O(relevant changed keys * log_B N + key bytes), bounded spool/scratch memory.
// DDL existing-data and deferred commit validation retain the full-tree oracle.
// https://github.com/postgres/postgres/blob/master/src/backend/utils/adt/ri_triggers.c
const IMMEDIATE: u8 = 0;
const DEFERRED: u8 = 1;
const ALL: u8 = 2;
struct Probe { status: i32 = 0, found: bool = false, row: u64 = 0, subcode: u32 = 0 }
fn tree<C,Poll>(view: const gs_catalog::View&, db: i64, object: u64, meter: gs_work::Meter&, context: C&) -> gs_btree::TreeResult {
    let bytes = gs_catalog::lookup_id(view,object); if bytes.len == 0 { return gs_btree::TreeResult { status: gs_catalog::CORRUPT }; }
    let record = gs_query_catalog::record_view(bytes,meter,context,Poll); if record.status != 0 { return gs_btree::TreeResult { status: record.status }; }
    if record.kind != gs_catalog::TABLE && record.kind != gs_catalog::INDEX { return gs_btree::TreeResult { status: gs_catalog::CORRUPT }; }
    return gs_btree::TreeResult { tree: gs_btree::Tree { db: db,
        root: gs_page::read_u64(gs_catalog::data(bytes,record,if record.kind == gs_catalog::TABLE { 100 } else { 111 }),0), owner: object,
        kind: if record.kind == gs_catalog::TABLE { gs_page::TREE_TABLE } else { gs_page::TREE_INDEX } } };
}
fn prefix_probe<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree,
    prefix: const u8[:], except_row: u64, meter: gs_work::Meter&, context: C&) -> Probe {
    let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return Probe { status: entered }; }
    var found = gs_query_index::seek(pager,broker,tree,prefix,false); gs_query_index::leave(pager,tree.db,meter);
    var cell: u8[2048] = [0;2048];
    let cell_header = gs_btree::probe_header(tree);
    while found.status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return Probe { status: meter.status }; }
        // Keep the shared pager meter current before each storage operation.
        let synchronized = gs_query_index::enter(pager,tree.db,meter); if synchronized != 0 { return Probe { status: synchronized }; }
        let current = gs_btree::current(pager,broker,tree,found.cursor,cell); gs_query_index::leave(pager,tree.db,meter);
        if current.status != 0 { return Probe { status: current.status }; }
        let decoded = gs_tree_page::decode_cell(cell[..current.length],cell_header);
        if decoded.status != 0 { return Probe { status: decoded.status }; }
        let key = cell[decoded.key_offset..decoded.key_offset + decoded.key_length];
        gs_work::count(meter.physical.key_comparisons);
        if key.len < prefix.len || !gs_bytes::matches_metered(key,0,prefix,meter,context,Poll) {
            return Probe { status: meter.status };
        }
        if decoded.row_id != except_row { return Probe { found: true, row: decoded.row_id }; }
        let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return Probe { status: entered }; }
        found.status = gs_btree::advance(pager,broker,tree,found.cursor,false); gs_query_index::leave(pager,tree.db,meter);
    }
    return Probe { status: if found.status == gs_btree::NOT_FOUND { 0 } else { found.status } };
}
const NEW_UNIQUE: i64 = 0;
const NEW_CHILD: i64 = 1;
const OLD_PARENT: i64 = 2;
// A journal belongs to the outer statement, not to a recursive trigger body or
// a transaction. Its owning row-store pool also retains failed cleanup handles.
struct Journal {
    handle: gs_query_rows::Handle, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&,
    quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&, parent: u64
}
fn record_metered<C,Poll>(journal: Journal, index: u64, constraint: u64, row: u64, kind: i64, key: const u8[:],
    pager: gs_pager::Store&, db: i64, broker: gs_memory::Broker&, meter: gs_work::Meter&, context: C&) -> gs_temporary::Result {
    let values = [gs_value::Value { is_null: false, integer: index as i64 },
        gs_value::Value { is_null: false, integer: constraint as i64 },gs_value::Value { is_null: false, integer: row as i64 },
        gs_value::Value { is_null: false, integer: kind },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: key }];
    var io = gs_pager::operation(pager,db).io;
    var result = gs_query_rows::append(broker,journal.slab,journal.tracker,journal.run,journal.quota,journal.rows,
        journal.handle,values,journal.parent,meter,context,io,Poll);
    let state = gs_pager::operation(pager,db);
    let synchronized = gs_pager::set_operation(pager,db,meter,state.polling,io);
    if synchronized != 0 {
        if result.status == 0 { result.status = synchronized; } else if result.secondary == 0 { result.secondary = synchronized; }
    }
    return result;
}
// Unlike a prefix probe, seek's status is exact (logical key, RowId) identity.
// Never walk a duplicate FK prefix merely to discover an obsolete NEW image.
fn exact_probe<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree,
    key: const u8[:], row: u64, meter: gs_work::Meter&, context: C&) -> Probe {
    var cell: u8[1040] = [0;1040];
    if key.len > 1024 { return Probe { status: gs_catalog::CORRUPT }; }
    if !gs_work::spend(meter,context,key.len as u64,Poll) { return Probe { status: meter.status }; }
    let length = gs_query_index::probe(cell,key,row);
    let entered = gs_query_index::enter(pager,tree.db,meter); if entered != 0 { return Probe { status: entered }; }
    let found = gs_btree::seek(pager,broker,tree,cell[..length]); gs_query_index::leave(pager,tree.db,meter);
    return Probe { status: if found.status == gs_btree::NOT_FOUND { 0 } else { found.status }, found: found.status == 0, row: row };
}
struct Prefix { status: i32 = 0, nullable: bool = false, bytes: i64 = 0 }
// Decode using the source's term types/directions, then encode the declared
// destination's types/directions. FK schemas require identical term types;
// assignment validates that invariant rather than reinterpreting raw key bytes.
fn convert_key_metered<C,Poll>(key: const u8[:], source: const u8[:], target: const u8[:], count: i64,
    values: gs_value::Value[:], terms: gs_key::Term[:], decoded: u8[:], output: u8[:],
    meter: gs_work::Meter&, context: C&) -> Prefix {
    if count < 1 || count > 32 || count > values.len || count > terms.len || decoded.len < count * 1024 {
        return Prefix { status: gs_memory::LIMIT };
    }
    var from = gs_catalog::list(source,32); var to = gs_catalog::list(target,32);
    if from.status != 0 || to.status != 0 || from.count < count || to.count < count { return Prefix { status: gs_catalog::CORRUPT }; }
    var offset: i64 = 0; var nullable = false;
    for i in count {
        if !gs_work::spend(meter,context,1,Poll) { return Prefix { status: meter.status }; }
        let a = gs_catalog::next(source,from); let b = gs_catalog::next(target,to);
        if from.status != 0 || to.status != 0 { return Prefix { status: gs_catalog::CORRUPT }; }
        let source_term = source[a.offset..a.offset + a.length]; let target_term = target[b.offset..b.offset + b.length];
        let source_type, source_status = gs_value::decode_type(source_term[4..12]);
        let target_type, target_status = gs_value::decode_type(target_term[4..12]);
        if source_status != 0 || target_status != 0 { return Prefix { status: gs_catalog::CORRUPT }; }
        let value = gs_key::decode_term_metered(key,offset,source_type,source_term[1] == 1,
            decoded[i * 1024..(i + 1) * 1024],meter,context,Poll);
        if value.status != 0 { return Prefix { status: value.status }; }
        let assigned = gs_cast::assign_metered(value.value,target_type,meter,context,Poll);
        if assigned.status != 0 { return Prefix { status: assigned.status }; }
        values[i] = assigned.value; terms[i] = gs_key::Term { value: values[i], descending: target_term[1] == 1 };
        offset = value.next; if value.value.is_null { nullable = true; }
    }
    if offset > key.len || (from.count == count && offset != key.len) { return Prefix { status: gs_catalog::CORRUPT }; }
    if nullable { return Prefix { nullable: true }; }
    let size = gs_key::size(terms[..count]); if size.status != 0 { return Prefix { status: size.status }; }
    if size.bytes > output.len { return Prefix { status: gs_memory::LIMIT }; }
    if !gs_work::spend(meter,context,size.bytes as u64,Poll) { return Prefix { status: meter.status }; }
    return Prefix { status: gs_key::encode(terms[..count],output[..size.bytes]), bytes: size.bytes };
}
fn validate_change_metered<C,Poll>(view: const gs_catalog::View&, db: i64, index: u64, constraint: u64, row: u64, kind: i64,
    key: const u8[:], pager: gs_pager::Store&, broker: gs_memory::Broker&, values: gs_value::Value[:], terms: gs_key::Term[:],
    decoded: u8[:], meter: gs_work::Meter&, context: C&) -> gs_mutation_schema::Result {
    let loaded = tree(view,db,index,meter,context,Poll);
    if loaded.status != 0 { return gs_mutation_schema::Result { status: loaded.status }; }
    if kind != OLD_PARENT {
        let surviving = exact_probe(pager,broker,loaded.tree,key,row,meter,context,Poll);
        if surviving.status != 0 || !surviving.found { return gs_mutation_schema::Result { status: surviving.status }; }
    }
    if kind == NEW_UNIQUE {
        let other = prefix_probe(pager,broker,loaded.tree,key,row,meter,context,Poll);
        return gs_mutation_schema::Result { status: if other.status != 0 { other.status } else if other.found { gs_catalog::CONSTRAINT } else { 0 },
            subcode: if other.status == 0 && other.found { gs_error::UNIQUE } else { 0 },
            object: index, constraint: constraint, row: row };
    }
    let bytes = gs_catalog::lookup_id(view,constraint); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 { return gs_mutation_schema::Result { status: record.status }; }
    let definition = gs_catalog::data(bytes,record,123); let count: i64 = gs_page::read_u32(definition,24);
    let parent_bytes = gs_catalog::lookup_id(view,gs_page::read_u64(definition,8));
    let parent_record = gs_query_catalog::record_view(parent_bytes,meter,context,Poll);
    if parent_record.status != 0 { return gs_mutation_schema::Result { status: parent_record.status }; }
    let parent_id = gs_page::read_u64(gs_catalog::data(parent_bytes,parent_record,123),0); let child_id = gs_page::read_u64(definition,16);
    let parent_metadata = gs_catalog::lookup_id(view,parent_id); let child_metadata = gs_catalog::lookup_id(view,child_id);
    let parent_index = gs_query_catalog::record_view(parent_metadata,meter,context,Poll);
    let child_index = gs_query_catalog::record_view(child_metadata,meter,context,Poll);
    if parent_index.status != 0 || child_index.status != 0 { return gs_mutation_schema::Result {
        status: if parent_index.status != 0 { parent_index.status } else { child_index.status } }; }
    let parent_terms = gs_catalog::data(parent_metadata,parent_index,112); let child_terms = gs_catalog::data(child_metadata,child_index,112);
    var encoded: u8[1024] = [0;1024];
    if kind == OLD_PARENT {
        // Removing one row does not remove a referenced value when another
        // final parent row replaces it (including a statement-final key swap).
        let replacement = prefix_probe(pager,broker,loaded.tree,key,0,meter,context,Poll);
        if replacement.status != 0 || replacement.found { return gs_mutation_schema::Result { status: replacement.status }; }
    }
    let converted = convert_key_metered(key,if kind == NEW_CHILD { child_terms } else { parent_terms },
        if kind == NEW_CHILD { parent_terms } else { child_terms },count,values,terms,decoded,encoded,meter,context,Poll);
    if converted.status != 0 || converted.nullable { return gs_mutation_schema::Result { status: converted.status }; }
    let target = tree(view,db,if kind == NEW_CHILD { parent_id } else { child_id },meter,context,Poll);
    if target.status != 0 { return gs_mutation_schema::Result { status: target.status }; }
    let found = prefix_probe(pager,broker,target.tree,encoded[..converted.bytes],0,meter,context,Poll);
    let violated = found.status == 0 && (if kind == NEW_CHILD { !found.found } else { found.found });
    return gs_mutation_schema::Result { status: if found.status != 0 { found.status } else if violated { gs_catalog::CONSTRAINT } else { 0 },
        subcode: if violated { gs_error::FOREIGN_KEY } else { 0 }, object: gs_page::read_u64(gs_catalog::data(bytes,record,121),0),
        constraint: constraint, row: if kind == NEW_CHILD { row } else { found.row } };
}
fn validate_journal_metered<C,Poll>(view: const gs_catalog::View&, db: i64, journal: gs_query_rows::Handle,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
    run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&,
    values: gs_value::Value[:], terms: gs_key::Term[:], decoded: u8[:],
    meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_mutation_schema::Result {
    let sealed = gs_query_rows::seal(broker,slab,tracker,run,quota,rows,journal,meter,context,io,Poll);
    if sealed.status != 0 { return gs_mutation_schema::Result { status: sealed.status, temporary: sealed }; }
    for i in gs_query_rows::count(rows,journal) {
        let entry = gs_query_rows::read(broker,slab,run,rows,journal,i,meter,context,io,Poll);
        if entry.status != 0 || entry.end { return gs_mutation_schema::Result {
            status: if entry.status != 0 { entry.status } else { gs_catalog::CORRUPT },
            temporary: gs_temporary::Result { status: entry.status, native_status: entry.native_status, error: entry.error } }; }
        let directory = gs_value::validate_directory_metered(entry.bytes,meter,context,Poll);
        if directory.status != 0 || directory.fields != 5 { return gs_mutation_schema::Result { status: if directory.status != 0 { directory.status } else { gs_catalog::CORRUPT } }; }
        var fields: gs_value::Value[5] = [gs_value::Value {};5];
        for j in 5 {
            let field = gs_value::decode_field_metered(entry.bytes,directory,j,
                if j == 4 { gs_value::Type { tag: gs_value::BLOB } } else { gs_value::Type {} },meter,context,Poll);
            if field.status != 0 || field.value.is_null { return gs_mutation_schema::Result { status: if field.status != 0 { field.status } else { gs_catalog::CORRUPT } }; }
            fields[j] = field.value;
        }
        let state = gs_pager::operation(pager,db);
        let entered = gs_pager::set_operation(pager,db,meter,state.polling,io);
        if entered != 0 { return gs_mutation_schema::Result { status: entered }; }
        let result = validate_change_metered(view,db,fields[0].integer as u64,fields[1].integer as u64,fields[2].integer as u64,
            fields[3].integer,fields[4].bytes,pager,broker,values,terms,decoded,meter,context,Poll);
        io = gs_pager::operation(pager,db).io;
        if result.status != 0 { return result; }
    }
    return gs_mutation_schema::Result {};
}
fn unique_metered<C,Poll>(view: const gs_catalog::View&, db: i64, bytes: const u8[:], record: gs_catalog::Record,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, meter: gs_work::Meter&, context: C&) -> gs_mutation_schema::Result {
    if gs_page::read_u32(gs_catalog::data(bytes,record,113),0) == 0 { return gs_mutation_schema::Result {}; }
    let loaded = tree(view,db,record.id,meter,context,Poll); if loaded.status != 0 { return gs_mutation_schema::Result { status: loaded.status, object: record.id }; }
    let index = loaded.tree; let terms = gs_catalog::data(bytes,record,112);
    let constraint = gs_page::read_u64(gs_catalog::data(bytes,record,114),0);
    var cell: u8[2048] = [0;2048]; var previous: u8[1024] = [0;1024]; var scratch: u8[1024] = [0;1024];
    var previous_bytes: i64 = 0; var previous_nonnull = false;
    let entered = gs_query_index::enter(pager,db,meter); if entered != 0 { return gs_mutation_schema::Result { status: entered }; }
    var found = gs_btree::edge(pager,broker,index,false); gs_query_index::leave(pager,db,meter);
    let cell_header = gs_btree::probe_header(index);
    while found.status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_schema::Result { status: meter.status }; }
        let entered = gs_query_index::enter(pager,db,meter); if entered != 0 { return gs_mutation_schema::Result { status: entered }; }
        let current = gs_btree::current(pager,broker,index,found.cursor,cell); gs_query_index::leave(pager,db,meter);
        if current.status != 0 { return gs_mutation_schema::Result { status: current.status, object: record.id }; }
        let decoded = gs_tree_page::decode_cell(cell[..current.length],cell_header);
        if decoded.status != 0 { return gs_mutation_schema::Result { status: decoded.status, object: record.id }; }
        let key = cell[decoded.key_offset..decoded.key_offset + decoded.key_length]; var offset: i64 = 0; var nullable = false;
        var cursor = gs_catalog::list(terms,32);
        for i in cursor.count {
            if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_schema::Result { status: meter.status }; }
            let span = gs_catalog::next(terms,cursor); if cursor.status != 0 { return gs_mutation_schema::Result { status: cursor.status }; }
            let term = terms[span.offset..span.offset + span.length]; let descriptor, status = gs_value::decode_type(term[4..12]);
            if status != 0 { return gs_mutation_schema::Result { status: status }; }
            let value = gs_key::decode_term_metered(key,offset,descriptor,term[1] == 1,scratch,meter,context,Poll);
            if value.status != 0 { return gs_mutation_schema::Result { status: value.status, object: record.id }; }
            if value.value.is_null { nullable = true; } offset = value.next;
        }
        if offset != key.len { return gs_mutation_schema::Result { status: gs_catalog::CORRUPT, object: record.id }; }
        if !nullable && previous_nonnull {
            gs_work::count(meter.physical.key_comparisons);
            if previous_bytes == key.len && gs_bytes::matches_metered(key,0,previous[..previous_bytes],meter,context,Poll) {
                return gs_mutation_schema::Result { status: gs_catalog::CONSTRAINT, subcode: gs_error::UNIQUE, object: record.id,
                    constraint: if constraint == gs_catalog::MAX_ID { 0 } else { constraint }, row: decoded.row_id };
            }
        }
        if meter.status != 0 { return gs_mutation_schema::Result { status: meter.status }; }
        if !gs_work::spend(meter,context,key.len as u64,Poll) { return gs_mutation_schema::Result { status: meter.status }; }
        previous[..key.len].move_from(key); previous_bytes = key.len; previous_nonnull = !nullable;
        let entered = gs_query_index::enter(pager,db,meter); if entered != 0 { return gs_mutation_schema::Result { status: entered }; }
        found.status = gs_btree::advance(pager,broker,index,found.cursor,false); gs_query_index::leave(pager,db,meter);
    }
    return gs_mutation_schema::Result { status: if found.status == gs_btree::NOT_FOUND { 0 } else { found.status } };
}
fn foreign_key_metered<C,Poll>(view: const gs_catalog::View&, db: i64, constraint: u64,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, values: gs_value::Value[:], terms: gs_key::Term[:],
    decoded_bytes: u8[:], meter: gs_work::Meter&, context: C&) -> gs_mutation_schema::Result {
    let bytes = gs_catalog::lookup_id(view,constraint); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
    if record.status != 0 { return gs_mutation_schema::Result { status: record.status, constraint: constraint }; }
    if record.kind != gs_catalog::CONSTRAINT_OBJECT || gs_page::read_u16(gs_catalog::data(bytes,record,120),0) != gs_mutation_schema::FOREIGN_KEY {
        return gs_mutation_schema::Result { status: gs_memory::MISUSE, constraint: constraint };
    }
    let definition = gs_catalog::data(bytes,record,123); let count: i64 = gs_page::read_u32(definition,24);
    if values.len < count || terms.len < count || decoded_bytes.len < count * 1024 { return gs_mutation_schema::Result { status: gs_memory::LIMIT }; }
    let parent_bytes = gs_catalog::lookup_id(view,gs_page::read_u64(definition,8));
    let parent_constraint = gs_query_catalog::record_view(parent_bytes,meter,context,Poll);
    if parent_constraint.status != 0 { return gs_mutation_schema::Result { status: parent_constraint.status }; }
    let parent_id = gs_page::read_u64(gs_catalog::data(parent_bytes,parent_constraint,123),0);
    let child_id = gs_page::read_u64(definition,16);
    let child_loaded = tree(view,db,child_id,meter,context,Poll); let parent_loaded = tree(view,db,parent_id,meter,context,Poll);
    if child_loaded.status != 0 || parent_loaded.status != 0 { return gs_mutation_schema::Result { status: if child_loaded.status != 0 { child_loaded.status } else { parent_loaded.status } }; }
    let child_metadata = gs_catalog::lookup_id(view,child_id); let child_record = gs_query_catalog::record_view(child_metadata,meter,context,Poll);
    let parent_metadata = gs_catalog::lookup_id(view,parent_id); let parent_record = gs_query_catalog::record_view(parent_metadata,meter,context,Poll);
    if child_record.status != 0 || parent_record.status != 0 { return gs_mutation_schema::Result { status: if child_record.status != 0 { child_record.status } else { parent_record.status } }; }
    let child_terms = gs_catalog::data(child_metadata,child_record,112); let parent_terms = gs_catalog::data(parent_metadata,parent_record,112);
    var cell: u8[2048] = [0;2048]; var key: u8[1024] = [0;1024];
    let entered = gs_query_index::enter(pager,db,meter); if entered != 0 { return gs_mutation_schema::Result { status: entered }; }
    var found = gs_btree::edge(pager,broker,child_loaded.tree,false); gs_query_index::leave(pager,db,meter);
    let cell_header = gs_btree::probe_header(child_loaded.tree);
    while found.status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_schema::Result { status: meter.status }; }
        let entered = gs_query_index::enter(pager,db,meter); if entered != 0 { return gs_mutation_schema::Result { status: entered }; }
        let current = gs_btree::current(pager,broker,child_loaded.tree,found.cursor,cell); gs_query_index::leave(pager,db,meter);
        if current.status != 0 { return gs_mutation_schema::Result { status: current.status }; }
        let decoded = gs_tree_page::decode_cell(cell[..current.length],cell_header);
        if decoded.status != 0 { return gs_mutation_schema::Result { status: decoded.status }; }
        let child_key = cell[decoded.key_offset..decoded.key_offset + decoded.key_length];
        let converted = convert_key_metered(child_key,child_terms,parent_terms,count,values,terms,decoded_bytes,key,meter,context,Poll);
        if converted.status != 0 { return gs_mutation_schema::Result { status: converted.status }; }
        if !converted.nullable {
            let parent = prefix_probe(pager,broker,parent_loaded.tree,key[..converted.bytes],0,meter,context,Poll);
            if parent.status != 0 { return gs_mutation_schema::Result { status: parent.status }; }
            if !parent.found { return gs_mutation_schema::Result { status: gs_catalog::CONSTRAINT, subcode: gs_error::FOREIGN_KEY,
                object: gs_page::read_u64(gs_catalog::data(bytes,record,121),0), constraint: constraint, row: decoded.row_id }; }
        }
        let entered = gs_query_index::enter(pager,db,meter); if entered != 0 { return gs_mutation_schema::Result { status: entered }; }
        found.status = gs_btree::advance(pager,broker,child_loaded.tree,found.cursor,false); gs_query_index::leave(pager,db,meter);
    }
    return gs_mutation_schema::Result { status: if found.status == gs_btree::NOT_FOUND { 0 } else { found.status } };
}
// Full-tree validation is for DDL existing data (ALL), deferred commit, and the
// explicit low-level oracle fixtures. Production immediate DML uses the journal.
fn validate_metered<C,Poll>(view: const gs_catalog::View&, db: i64, mode: u8,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, values: gs_value::Value[:], terms: gs_key::Term[:], decoded_bytes: u8[:],
    meter: gs_work::Meter&, context: C&) -> gs_mutation_schema::Result {
    if mode > ALL { return gs_mutation_schema::Result { status: gs_memory::MISUSE }; }
    for entry in view.entries {
        if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_schema::Result { status: meter.status }; }
        if entry.kind != gs_catalog::INDEX && entry.kind != gs_catalog::CONSTRAINT_OBJECT { continue; }
        let bytes = view.bytes[entry.offset..entry.offset + entry.length]; let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { return gs_mutation_schema::Result { status: record.status }; }
        if entry.kind == gs_catalog::INDEX {
            if mode == DEFERRED { continue; }
            let result = unique_metered(view,db,bytes,record,pager,broker,meter,context,Poll); if result.status != 0 { return result; }
        } else if gs_page::read_u16(gs_catalog::data(bytes,record,120),0) == gs_mutation_schema::FOREIGN_KEY {
            let definition = gs_catalog::data(bytes,record,123); let deferral = definition[definition.len - 2];
            if mode != ALL && mode != deferral { continue; }
            let result = foreign_key_metered(view,db,entry.id,pager,broker,values,terms,decoded_bytes,meter,context,Poll); if result.status != 0 { return result; }
        }
    }
    return gs_mutation_schema::Result {};
}
// Scoped DDL validation: validate only the affected index, constraint, or
// table (including FKs where the table is child or referenced parent) instead
// of rescanning unrelated tables in the database.
fn validate_object_metered<C,Poll>(view: const gs_catalog::View&, db: i64, mode: u8,
    target_table: u64, target_id: u64,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, values: gs_value::Value[:], terms: gs_key::Term[:], decoded_bytes: u8[:],
    meter: gs_work::Meter&, context: C&) -> gs_mutation_schema::Result {
    if mode > ALL { return gs_mutation_schema::Result { status: gs_memory::MISUSE }; }
    if target_id != 0 {
        let bytes = gs_catalog::lookup_id(view,target_id);
        if bytes.len == 0 { return gs_mutation_schema::Result { status: gs_catalog::CORRUPT }; }
        let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { return gs_mutation_schema::Result { status: record.status }; }
        if record.kind == gs_catalog::INDEX {
            if mode == DEFERRED { return gs_mutation_schema::Result {}; }
            return unique_metered(view,db,bytes,record,pager,broker,meter,context,Poll);
        }
        if record.kind == gs_catalog::CONSTRAINT_OBJECT {
            let kind = gs_page::read_u16(gs_catalog::data(bytes,record,120),0);
            if kind == gs_mutation_schema::FOREIGN_KEY {
                let definition = gs_catalog::data(bytes,record,123); let deferral = definition[definition.len - 2];
                if mode == ALL || mode == deferral {
                    return foreign_key_metered(view,db,target_id,pager,broker,values,terms,decoded_bytes,meter,context,Poll);
                }
            } else if (kind == gs_mutation_schema::PRIMARY_KEY || kind == gs_mutation_schema::UNIQUE) && mode != DEFERRED {
                let index_id = gs_page::read_u64(gs_catalog::data(bytes,record,123),0);
                let ibytes = gs_catalog::lookup_id(view,index_id);
                if ibytes.len == 0 { return gs_mutation_schema::Result { status: gs_catalog::CORRUPT }; }
                let irecord = gs_query_catalog::record_view(ibytes,meter,context,Poll);
                if irecord.status != 0 { return gs_mutation_schema::Result { status: irecord.status }; }
                return unique_metered(view,db,ibytes,irecord,pager,broker,meter,context,Poll);
            }
        }
        return gs_mutation_schema::Result {};
    }
    for entry in view.entries {
        if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_schema::Result { status: meter.status }; }
        if entry.kind != gs_catalog::INDEX && entry.kind != gs_catalog::CONSTRAINT_OBJECT { continue; }
        let bytes = view.bytes[entry.offset..entry.offset + entry.length]; let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { return gs_mutation_schema::Result { status: record.status }; }
        if entry.kind == gs_catalog::INDEX {
            if mode == DEFERRED { continue; }
            if target_table != 0 && gs_page::read_u64(gs_catalog::data(bytes,record,110),0) != target_table { continue; }
            let result = unique_metered(view,db,bytes,record,pager,broker,meter,context,Poll); if result.status != 0 { return result; }
        } else if gs_page::read_u16(gs_catalog::data(bytes,record,120),0) == gs_mutation_schema::FOREIGN_KEY {
            let definition = gs_catalog::data(bytes,record,123); let deferral = definition[definition.len - 2];
            if mode != ALL && mode != deferral { continue; }
            if target_table != 0 {
                let child_table = gs_page::read_u64(gs_catalog::data(bytes,record,121),0);
                var touches = child_table == target_table;
                if !touches {
                    let parent_bytes = gs_catalog::lookup_id(view,gs_page::read_u64(definition,8));
                    if parent_bytes.len == 0 { return gs_mutation_schema::Result { status: gs_catalog::CORRUPT }; }
                    let parent_record = gs_query_catalog::record_view(parent_bytes,meter,context,Poll);
                    if parent_record.status != 0 { return gs_mutation_schema::Result { status: parent_record.status }; }
                    touches = gs_page::read_u64(gs_catalog::data(parent_bytes,parent_record,121),0) == target_table;
                }
                if !touches { continue; }
            }
            let result = foreign_key_metered(view,db,entry.id,pager,broker,values,terms,decoded_bytes,meter,context,Poll); if result.status != 0 { return result; }
        }
    }
    return gs_mutation_schema::Result {};
}
