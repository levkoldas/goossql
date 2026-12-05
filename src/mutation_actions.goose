import .mutation_evaluate;
import .query_sort;
namespace gs_mutation_actions;

// PDF §13 uses depth-first explicit frames: finish each generated row's own
// actions/triggers before continuing its parent. Catalog ObjectId order IS
// creation order. Each FK action first materializes/sorts child RowIds so neither
// index movement nor a trigger can alter its visitation set. Prefix range scan:
// O(log_B N + matching entries); external RowId sort O(M log M), bounded RAM.
// https://www.postgresql.org/docs/current/queries-with.html#QUERIES-WITH-CYCLE
// https://github.com/postgres/postgres/blob/master/src/backend/utils/sort/tuplesort.c
const NO_ACTION: u8 = 0;
const RESTRICT: u8 = 1;
const CASCADE: u8 = 2;
const SET_NULL: u8 = 3;
const EDIT: u8 = 0;
const REFERENTIAL: u8 = 1;
const TRIGGERS: u8 = 2;
const FINISHED: u8 = 3;
struct Frame {
    table: u64 = 0, row: u64 = 0, kind: u16 = 0, stage: u8 = EDIT, source_statement: i64 = -1,
    next_constraint: i64 = 0, next_trigger: i64 = 0, proposed: const u8[:] = "",
    snapshot: i64 = -1, input: u64 = 0, direct: bool = false
}
struct Stack { frames: Frame[:], depth: i64 = 0, generated: u64 = 0, action_limit: u64, depth_limit: i64 = 32 }
struct Pushed { status: i32 = 0, identical: bool = false }
fn push_metered<C,Poll>(stack: Stack&, frame: Frame, meter: gs_work::Meter&, context: C&) -> Pushed {
    if stack.depth < 0 || stack.depth > stack.frames.len || stack.depth_limit < 1 || stack.depth_limit > stack.frames.len ||
       !gs_page::valid_object_id(frame.table) || !gs_tree_page::valid_row_id(frame.row) || frame.kind < 1 || frame.kind > 3 { return Pushed { status: gs_memory::MISUSE }; }
    for i in stack.depth {
        if !gs_work::spend(meter,context,1,Poll) { return Pushed { status: meter.status }; }
        let active = stack.frames[i];
        if active.table != frame.table || active.row != frame.row || active.kind != frame.kind { continue; }
        if frame.kind == gs_mutation_compile::DELETE || gs_catalog::equal_metered(active.proposed,frame.proposed,meter,context,Poll) { return Pushed { identical: true }; }
        return Pushed { status: if meter.status != 0 { meter.status } else { gs_catalog::CONSTRAINT } };
    }
    if stack.depth >= stack.depth_limit || (!frame.direct && stack.generated >= stack.action_limit) { return Pushed { status: gs_memory::LIMIT }; }
    stack.frames[stack.depth] = frame; stack.depth += 1; if !frame.direct { stack.generated += 1; } return Pushed {};
}
fn pop(stack: Stack&) -> i32 {
    if stack.depth < 1 || stack.frames[stack.depth - 1].stage != FINISHED { return gs_memory::MISUSE; }
    stack.depth -= 1; stack.frames[stack.depth] = Frame {}; return 0;
}
struct Action {
    status: i32 = 0, present: bool = false, constraint: u64 = 0, child_table: u64 = 0, child_index: u64 = 0,
    action: u8 = NO_ACTION, count: i64 = 0, child_columns: const u8[:] = "", parent_columns: const u8[:] = "",
    prefix_bytes: i64 = 0
}
// cursor traverses the complete validated View in stable creation order. Update
// actions whose referenced key does not change do not visit children at all.
fn next_metered<C,Poll>(view: const gs_catalog::View&, table: const gs_table_schema::Descriptor&, kind: u16,
    old: const gs_value::Value[:], new: const gs_value::Value[:], cursor: i64&, terms: gs_key::Term[:], prefix: u8[:],
    meter: gs_work::Meter&, context: C&) -> Action {
    if kind != gs_mutation_compile::UPDATE && kind != gs_mutation_compile::DELETE { return Action {}; }
    if old.len != table.storage.bindings.len || (kind == gs_mutation_compile::UPDATE && new.len != old.len) { return Action { status: gs_memory::MISUSE }; }
    while cursor < view.entries.len {
        if !gs_work::spend(meter,context,1,Poll) { return Action { status: meter.status }; }
        let entry = view.entries[cursor]; cursor += 1; if entry.kind != gs_catalog::CONSTRAINT_OBJECT { continue; }
        let bytes = view.bytes[entry.offset..entry.offset + entry.length]; let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { return Action { status: record.status }; }
        if gs_page::read_u16(gs_catalog::data(bytes,record,120),0) != gs_mutation_schema::FOREIGN_KEY { continue; }
        let definition = gs_catalog::data(bytes,record,123); if gs_page::read_u64(definition,0) != table.object { continue; }
        let count: i64 = gs_page::read_u32(definition,24);
        if count > terms.len { return Action { status: gs_memory::LIMIT }; }
        let index_id = gs_page::read_u64(definition,16); let index_bytes = gs_catalog::lookup_id(view,index_id);
        let index_record = gs_query_catalog::record_view(index_bytes,meter,context,Poll); if index_record.status != 0 { return Action { status: index_record.status }; }
        let encoded_terms = gs_catalog::data(index_bytes,index_record,112); var index_terms = gs_catalog::list(encoded_terms,32);
        var changed = kind == gs_mutation_compile::DELETE; var nullable = false;
        for i in count {
            let at = gs_mutation_schema::column(table,gs_page::read_u64(definition,28 + i * 8),meter,context,Poll);
            if at < 0 { return Action { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
            let span = gs_catalog::next(encoded_terms,index_terms); if index_terms.status != 0 { return Action { status: index_terms.status }; }
            let metadata = encoded_terms[span.offset..span.offset + span.length];
            terms[i] = gs_key::Term { value: old[at], descending: metadata[1] == 1 }; if old[at].is_null { nullable = true; }
            if kind == gs_mutation_compile::UPDATE {
                let equal = gs_equivalence::equal_metered(old[at],new[at],gs_equivalence::GROUPING,meter,context,Poll);
                if equal.status != 0 { return Action { status: equal.status }; } if equal.truth != gs_equivalence::TRUE { changed = true; }
            }
        }
        if !changed || nullable { continue; }
        let size = gs_key::size(terms[..count]); if size.status != 0 { return Action { status: size.status }; }
        if size.bytes > prefix.len { return Action { status: gs_memory::LIMIT }; }
        if !gs_work::spend(meter,context,size.bytes as u64,Poll) { return Action { status: meter.status }; }
        let encoded = gs_key::encode(terms[..count],prefix[..size.bytes]); if encoded != 0 { return Action { status: encoded }; }
        let action_offset = definition.len - 4;
        return Action { present: true, constraint: entry.id, child_table: gs_page::read_u64(gs_catalog::data(bytes,record,121),0),
            child_index: index_id, action: definition[action_offset + (if kind == gs_mutation_compile::DELETE { 0 } else { 1 })], count: count,
            child_columns: gs_catalog::data(bytes,record,122), parent_columns: definition[24..definition.len - 4], prefix_bytes: size.bytes };
    }
    return Action {};
}
fn restrict_metered<C,Poll>(view: const gs_catalog::View&, db: i64, action: Action, prefix: const u8[:],
    pager: gs_pager::Store&, broker: gs_memory::Broker&, meter: gs_work::Meter&, context: C&) -> gs_mutation_schema::Result {
    if !action.present || action.action != RESTRICT || prefix.len != action.prefix_bytes { return gs_mutation_schema::Result { status: gs_memory::MISUSE }; }
    let loaded = gs_mutation_constraints::tree(view,db,action.child_index,meter,context,Poll);
    if loaded.status != 0 { return gs_mutation_schema::Result { status: loaded.status }; }
    let child = gs_mutation_constraints::prefix_probe(pager,broker,loaded.tree,prefix,0,meter,context,Poll);
    return gs_mutation_schema::Result { status: if child.status != 0 { child.status } else if child.found { gs_catalog::CONSTRAINT } else { 0 },
        subcode: if child.status == 0 && child.found { gs_error::FOREIGN_KEY } else { 0 },
        object: action.child_table, constraint: action.constraint, row: child.row };
}
struct Children { input: gs_query_rows::Handle = gs_query_rows::Handle {}, sorted: gs_query_sort::Handle = gs_query_sort::Handle {} }
fn children_metered<C,Poll>(view: const gs_catalog::View&, db: i64, action: Action, prefix: const u8[:], children: Children&,
    versions: const gs_mutation_apply::Versions&,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
    run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&, sorter: gs_query_sort::Cursor&,
    owner: gs_memory::Handle, runtime: u64, invocation: u64, options: gs_query_sort::Options,
    meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if !action.present || (action.action != CASCADE && action.action != SET_NULL) || prefix.len != action.prefix_bytes ||
       children.input.runtime != 0 || children.sorted.runtime != 0 { return gs_temporary::Result { status: gs_memory::MISUSE }; }
    let opened = gs_query_rows::open(broker,rows,owner,runtime,invocation,options.memory_bytes,64); children.input = opened.handle;
    if opened.status != 0 { return gs_temporary::Result { status: opened.status }; }
    let loaded = gs_mutation_constraints::tree(view,db,action.child_index,meter,context,Poll);
    if loaded.status != 0 { return gs_temporary::Result { status: loaded.status }; }
    // Pager and spill operations alternate here; hand off the same consumed IO
    // budget in both directions rather than restoring its pre-spill copy.
    fn enter_storage() -> i32 {
        let state = gs_pager::operation(pager,db); if state.status != 0 { return state.status; }
        return gs_pager::set_operation(pager,db,meter,state.polling,io);
    }
    fn leave_storage() { gs_query_index::leave(pager,db,meter); io = gs_pager::operation(pager,db).io; }
    let entered = enter_storage(); if entered != 0 { return gs_temporary::Result { status: entered }; }
    var found = gs_query_index::seek(pager,broker,loaded.tree,prefix,false); leave_storage(); var cell: u8[2048] = [0;2048];
    while found.status == 0 {
        if !gs_work::spend(meter,context,1,Poll) { return gs_temporary::Result { status: meter.status }; }
        let entered = enter_storage(); if entered != 0 { return gs_temporary::Result { status: entered }; }
        let current = gs_btree::current(pager,broker,loaded.tree,found.cursor,cell); leave_storage();
        if current.status != 0 { return gs_temporary::Result { status: current.status }; }
        let header = gs_btree::probe_header(loaded.tree);
        let decoded = gs_tree_page::decode_cell(cell[..current.length],header); if decoded.status != 0 { return gs_temporary::Result { status: decoded.status }; }
        let key = cell[decoded.key_offset..decoded.key_offset + decoded.key_length];
        if key.len < prefix.len || !gs_bytes::matches_metered(key,0,prefix,meter,context,Poll) { if meter.status != 0 { return gs_temporary::Result { status: meter.status }; } break; }
        let observed, observed_status = gs_mutation_apply::current_version(versions,action.child_table,decoded.row_id,meter,context,Poll);
        if observed_status != 0 || observed > gs_catalog::MAX_ROW_ID { return gs_temporary::Result { status: if observed_status != 0 { observed_status } else { gs_memory::LIMIT } }; }
        let value = [gs_value::Value { is_null: false, integer: decoded.row_id as i64 },gs_value::Value { is_null: false, integer: observed as i64 }];
        let appended = gs_query_rows::append(broker,slab,tracker,run,quota,rows,children.input,value,options.temp_parent,meter,context,io,Poll);
        if appended.status != 0 { return appended; }
        let entered = enter_storage(); if entered != 0 { return gs_temporary::Result { status: entered }; }
        found.status = gs_btree::advance(pager,broker,loaded.tree,found.cursor,false); leave_storage();
    }
    if found.status != 0 && found.status != gs_btree::NOT_FOUND { return gs_temporary::Result { status: found.status }; }
    let sealed = gs_query_rows::seal(broker,slab,tracker,run,quota,rows,children.input,meter,context,io,Poll); if sealed.status != 0 { return sealed; }
    let types = [gs_value::Type {},gs_value::Type {}]; let keys = [gs_query_order::Key { column: 0 }];
    let sorted = gs_query_sort::sort(broker,slab,tracker,run,quota,rows,sorter,children.input,types,keys,0,owner,runtime,invocation,options,meter,context,io,Poll);
    children.sorted = sorted.handle; return sorted.diagnostic;
}
fn cascade_metered<C,Poll>(action: Action, parent_kind: u16, parent: const gs_table_schema::Descriptor&,
    parent_new: const gs_value::Value[:], child: const gs_table_schema::Descriptor&, old: const gs_value::Value[:], new: gs_value::Value[:],
    meter: gs_work::Meter&, context: C&) -> gs_mutation_schema::Result {
    if !action.present || (action.action != CASCADE && action.action != SET_NULL) || action.child_table != child.object || old.len != new.len ||
       new.len != child.storage.bindings.len || (action.action == CASCADE && parent_kind == gs_mutation_compile::DELETE) ||
       (parent_kind == gs_mutation_compile::UPDATE && parent_new.len != parent.storage.bindings.len) { return gs_mutation_schema::Result { status: gs_memory::MISUSE }; }
    for i in new.len { if !gs_work::spend(meter,context,1,Poll) { return gs_mutation_schema::Result { status: meter.status }; } new[i] = old[i]; }
    for i in action.count {
        let child_at = gs_mutation_schema::column(child,gs_page::read_u64(action.child_columns,4 + i * 8),meter,context,Poll);
        if child_at < 0 { return gs_mutation_schema::Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
        if action.action == SET_NULL { new[child_at] = gs_value::Value { descriptor: child.storage.bindings[child_at].descriptor }; }
        else {
            let parent_at = gs_mutation_schema::column(parent,gs_page::read_u64(action.parent_columns,4 + i * 8),meter,context,Poll);
            if parent_at < 0 { return gs_mutation_schema::Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; } new[child_at] = parent_new[parent_at];
        }
    }
    return gs_mutation_schema::Result {};
}
// OLD/NEW occupies two stable-ID-ordered halves exactly matching the persisted
// schema WHEN bindings. The event-invalid half is typed NULL, never stale data.
fn when_metered<C,Poll>(trigger: const gs_mutation_schema::Trigger&, table: const gs_table_schema::Descriptor&, kind: u16,
    old: const gs_value::Value[:], new: const gs_value::Value[:], transition: gs_value::Value[:],
    programs: gs_schema_program::Pool&, broker: gs_memory::Broker&, registers: gs_value::Value[:], defined: bool[:], arena: u8[:],
    json: gs_json::Budget?, clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&) -> gs_expression::Result {
    if trigger.event != kind { return gs_expression::Result { value: gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false, integer: 0 } }; }
    let columns = table.storage.bindings.len;
    if transition.len != columns * 2 || (kind != gs_mutation_compile::INSERT && old.len != columns) ||
       (kind != gs_mutation_compile::DELETE && new.len != columns) { return gs_expression::Result { status: gs_memory::MISUSE }; }
    for i in columns {
        if !gs_work::spend(meter,context,1,Poll) { return gs_expression::Result { status: meter.status }; }
        transition[i] = if kind == gs_mutation_compile::INSERT { gs_value::Value { descriptor: table.storage.bindings[i].descriptor } } else { old[i] };
        transition[columns + i] = if kind == gs_mutation_compile::DELETE { gs_value::Value { descriptor: table.storage.bindings[i].descriptor } } else { new[i] };
    }
    if trigger.when.pool == 0 { return gs_expression::Result { value: gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false, integer: 1 } }; }
    return gs_mutation_schema::execute_metered(programs,broker,trigger.when,transition,registers,defined,arena,json,clock,meter,context,Poll);
}
struct Triggered { status: i32 = 0, index: i64 = -1, subcode: u32 = 0 }
// A successful index is an execution request, NOT successful firing: keep the
// parent frame suspended until the real compiled body executor completes all
// body statements and their nested frames. On resumption, cursor preserves
// creation order, and OLD/NEW is the original transition row, not a reread.
fn next_trigger_metered<C,Poll>(prepared: const gs_mutation_schema::Prepared&, table: const gs_table_schema::Descriptor&, kind: u16,
    old: const gs_value::Value[:], new: const gs_value::Value[:], transition: gs_value::Value[:], cursor: i64&,
    programs: gs_schema_program::Pool&, broker: gs_memory::Broker&, registers: gs_value::Value[:], defined: bool[:], arena: u8[:],
    json: gs_json::Budget?, clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&) -> Triggered {
    if !prepared.ready || prepared.table != table.object || cursor < 0 || cursor > prepared.triggers { return Triggered { status: gs_memory::MISUSE }; }
    while cursor < prepared.triggers {
        if !gs_work::spend(meter,context,1,Poll) { return Triggered { status: meter.status }; }
        let at = cursor; cursor += 1;
        let trigger: const gs_mutation_schema::Trigger& = prepared.storage.triggers[at]; if trigger.event != kind { continue; }
        let predicate = when_metered(trigger,table,kind,old,new,transition,programs,broker,registers,defined,arena,json,clock,meter,context,Poll);
        if predicate.status != 0 { return Triggered { status: predicate.status, subcode: predicate.subcode }; }
        if !predicate.value.is_null && predicate.value.integer != 0 { return Triggered { index: at }; }
    }
    return Triggered {};
}
// Children rows are (RowId,materialization_version); feed the second field to
// change_metered(check_version=true). Preserve both handles until close succeeds.
fn close_children_metered<C,Poll>(children: Children&, broker: gs_memory::Broker&, slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
    run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&, sorter: gs_query_sort::Cursor&,
    meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if children.sorted.runtime != 0 {
        let closed = gs_query_sort::close(broker,slab,tracker,run,quota,rows,sorter,children.sorted,meter,context,io,Poll);
        if closed.status != 0 { return closed; }
    }
    if children.input.runtime != 0 {
        let closed = gs_query_rows::close(broker,slab,tracker,run,quota,rows,children.input,meter,context,io,Poll);
        if closed.status != 0 { return closed; }
    }
    return gs_temporary::Result {};
}
