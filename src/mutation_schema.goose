import .table_schema;
import .query_index;
import .temporary;
namespace gs_mutation_schema;

// PDF §13 and §24: schema programs are lowered by the ordinary scalar binder.
// Kahn/DFS dependency ordering is implemented by gs_generated_row. Preparing a
// table costs O(catalog bytes + expression compilation + columns²), with bounded
// caller-owned arrays; evaluating a row costs O(generated VM instructions).
// https://doi.org/10.1145/368996.369025
const NOT_NULL: u16 = 1;
const PRIMARY_KEY: u16 = 2;
const UNIQUE: u16 = 3;
const CHECK: u16 = 4;
const FOREIGN_KEY: u16 = 5;
struct Result {
    status: i32 = 0, cleanup_status: i32 = 0, subcode: u32 = 0, object: u64 = 0, constraint: u64 = 0,
    row: u64 = 0, bytes_used: i64 = 0, temporary: gs_temporary::Result = gs_temporary::Result {}
}
struct Term {
    column: i64 = -1, descriptor: gs_value::Type = gs_value::Type {}, descending: bool = false,
    program: gs_schema_program::Handle = gs_schema_program::Handle {}
}
struct Index {
    object: u64 = 0, unique: bool = false, constraint: u64 = gs_catalog::MAX_ID,
    count: i64 = 0, includes: i64 = 0, terms: Term[32] = [Term {};32],
    included: const u8[:] = "", predicate: gs_schema_program::Handle = gs_schema_program::Handle {}, references: i64 = -1
}
struct Constraint {
    object: u64 = 0, kind: u16 = 0, columns: const u8[:] = "", definition: const u8[:] = "",
    program: gs_schema_program::Handle = gs_schema_program::Handle {}, parent: bool = false, next: i64 = -1
}
struct Trigger {
    object: u64 = 0, event: u16 = 0, sql: const u8[:] = "", body: const u8[:] = "", manifest: const u8[:] = "",
    when: gs_schema_program::Handle = gs_schema_program::Handle {}
}
struct Storage {
    generated: gs_generated_row::Target[:], order: i64[:], indexes: Index[:], constraints: Constraint[:], triggers: Trigger[:]
}
struct Prepared {
    table: u64 = 0, epoch: u64 = 0, layout: u32 = 0, fields: i64 = 0,
    storage: Storage, generated: i64 = 0, indexes: i64 = 0, constraints: i64 = 0, triggers: i64 = 0,
    ready: bool = false
}
struct Requirements { status: i32 = 0, generated: i64 = 0, indexes: i64 = 0, constraints: i64 = 0, triggers: i64 = 0, bytes: u64 = 0 }
fn requirements<C,Poll>(view: const gs_catalog::View&, table: const gs_table_schema::Descriptor&,
    meter: gs_work::Meter&, context: C&) -> Requirements {
    if !table.ready { return Requirements { status: gs_memory::MISUSE }; }
    var result = Requirements {};
    for column in table.storage.columns {
        if !gs_work::spend(meter,context,1,Poll) { return Requirements { status: meter.status }; }
        if !column.dropped && column.generated != 0 { result.generated += 1; }
    }
    for entry in view.entries {
        if !gs_work::spend(meter,context,1,Poll) { return Requirements { status: meter.status }; }
        if entry.kind != gs_catalog::INDEX && entry.kind != gs_catalog::CONSTRAINT_OBJECT && entry.kind != gs_catalog::TRIGGER { continue; }
        let bytes = view.bytes[entry.offset..entry.offset + entry.length];
        let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { return Requirements { status: record.status }; }
        let owner = gs_catalog::data(bytes,record,if entry.kind == gs_catalog::INDEX { 110 } else { if entry.kind == gs_catalog::TRIGGER { 140 } else { 121 } });
        if owner.len != 8 { return Requirements { status: gs_catalog::CORRUPT }; }
        if entry.kind == gs_catalog::CONSTRAINT_OBJECT &&
           gs_page::read_u16(gs_catalog::data(bytes,record,120),0) == FOREIGN_KEY {
            let definition = gs_catalog::data(bytes,record,123);
            if definition[definition.len - 2] == 0 && gs_page::read_u64(definition,0) == table.object { result.constraints += 1; }
        }
        if gs_page::read_u64(owner,0) != table.object { continue; }
        if entry.kind == gs_catalog::INDEX { result.indexes += 1; }
        else if entry.kind == gs_catalog::TRIGGER { result.triggers += 1; }
        else { result.constraints += 1; }
    }
    result.bytes = 131072 + result.generated as u64 * 128 + result.indexes as u64 * 4096 +
        result.constraints as u64 * 192 + result.triggers as u64 * 256 + table.storage.bindings.len as u64 * 128;
    return result;
}
fn column<C,Poll>(table: const gs_table_schema::Descriptor&, id: u64, meter: gs_work::Meter&, context: C&) -> i64 {
    return gs_schema_compile::find_binding_metered(table.storage.bindings,0,table.object,id,meter,context,Poll);
}
// All partially installed handles remain in Prepared on failure. release() is
// retryable and only removes handles whose actual pool release succeeded.
fn release(prepared: Prepared&, programs: gs_schema_program::Pool&, broker: gs_memory::Broker&) -> i32 {
    prepared.ready = false; var status: i32 = 0;
    for i in prepared.generated {
        if prepared.storage.generated[i].program.pool == 0 { continue; }
        let closed = gs_schema_program::release(programs,broker,prepared.storage.generated[i].program);
        if status == 0 { status = closed; }
    }
    for i in prepared.indexes {
        let index .= prepared.storage.indexes[i];
        if index.predicate.pool != 0 { let closed = gs_schema_program::release(programs,broker,index.predicate); if status == 0 { status = closed; } }
        for j in index.count {
            if index.terms[j].program.pool == 0 { continue; }
            let closed = gs_schema_program::release(programs,broker,index.terms[j].program); if status == 0 { status = closed; }
        }
    }
    for i in prepared.constraints {
        if prepared.storage.constraints[i].program.pool == 0 { continue; }
        let closed = gs_schema_program::release(programs,broker,prepared.storage.constraints[i].program); if status == 0 { status = closed; }
    }
    for i in prepared.triggers {
        if prepared.storage.triggers[i].when.pool == 0 { continue; }
        let closed = gs_schema_program::release(programs,broker,prepared.storage.triggers[i].when); if status == 0 { status = closed; }
    }
    if status == 0 {
        prepared.generated = 0; prepared.indexes = 0; prepared.constraints = 0; prepared.triggers = 0;
        prepared.table = 0; prepared.epoch = 0; prepared.layout = 0; prepared.fields = 0;
    }
    return status;
}
fn prepare_metered<C,Poll>(view: const gs_catalog::View&, table: const gs_table_schema::Descriptor&, prepared: Prepared&,
    trigger_bindings: gs_schema_compile::Binding[:], programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&,
    broker: gs_memory::Broker&, lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> Result {
    if prepared.ready || prepared.generated != 0 || prepared.indexes != 0 || prepared.constraints != 0 || prepared.triggers != 0 {
        return Result { status: gs_memory::MISUSE };
    }
    let need = requirements(view,table,meter,context,Poll); if need.status != 0 { return Result { status: need.status }; }
    let s = prepared.storage;
    if !gs_memory::same(lease.owner,table.owner) || lease.category != gs_memory::METADATA || !gs_host::lease_valid(broker,lease,need.bytes) ||
       s.generated.len < need.generated || s.order.len < need.generated || s.indexes.len < need.indexes ||
       s.constraints.len < need.constraints || s.triggers.len < need.triggers || trigger_bindings.len < table.storage.bindings.len * 2 {
        return Result { status: gs_memory::LIMIT };
    }
    prepared.table = table.object; prepared.epoch = table.epoch;
    let table_bytes = gs_catalog::lookup_id(view,table.object); let table_record = gs_query_catalog::record_view(table_bytes,meter,context,Poll);
    if table_record.status != 0 { return Result { status: table_record.status }; }
    prepared.layout = gs_page::read_u32(gs_catalog::data(table_bytes,table_record,102),0);
    let layout = gs_table_schema::layout(table,prepared.layout,meter,context,Poll);
    if layout < 0 { return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; }
    prepared.fields = table.storage.layouts[layout].fields;
    for i in table.storage.columns.len {
        if table.storage.columns[i].dropped || table.storage.columns[i].generated == 0 { continue; }
        let installed = gs_table_schema::install_metered(table.storage.columns[i].expression,table.storage.bindings,programs,accounting,broker,table.owner,meter,context,Poll);
        s.generated[prepared.generated] = gs_generated_row::Target { column: i, program: installed.handle }; prepared.generated += 1;
        if installed.status != 0 { return Result { status: installed.status, cleanup_status: installed.cleanup_status, object: table.object }; }
    }
    var mapping: i64[1024] = [-1;1024]; var nodes: gs_generated_row::Node[1024] = [gs_generated_row::Node {};1024];
    let ordered = gs_generated_row::order_metered(programs,broker,s.generated[..prepared.generated],table.storage.bindings.len,
        mapping[..table.storage.bindings.len],nodes[..prepared.generated],s.order[..prepared.generated],meter,context,Poll);
    if ordered.status != 0 { return Result { status: ordered.status, subcode: ordered.subcode, object: table.object }; }
    let columns = table.storage.bindings.len;
    for i in columns {
        trigger_bindings[i] = table.storage.bindings[i]; trigger_bindings[i].scope = 1;
        trigger_bindings[columns + i] = table.storage.bindings[i]; trigger_bindings[columns + i].scope = 2;
    }
    for entry in view.entries {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if entry.kind != gs_catalog::INDEX && entry.kind != gs_catalog::CONSTRAINT_OBJECT && entry.kind != gs_catalog::TRIGGER { continue; }
        let bytes = view.bytes[entry.offset..entry.offset + entry.length]; let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { return Result { status: record.status, object: entry.id }; }
        let owner = gs_catalog::data(bytes,record,if entry.kind == gs_catalog::INDEX { 110 } else { if entry.kind == gs_catalog::TRIGGER { 140 } else { 121 } });
        if gs_page::read_u64(owner,0) != table.object { continue; }
        if entry.kind == gs_catalog::INDEX {
            let at = prepared.indexes; prepared.indexes += 1; s.indexes[at] = Index { object: entry.id,
                unique: gs_page::read_u32(gs_catalog::data(bytes,record,113),0) == 1,
                constraint: gs_page::read_u64(gs_catalog::data(bytes,record,114),0), included: gs_catalog::data(bytes,record,116) };
            let index .= s.indexes[at]; index.includes = gs_page::read_u32(index.included,0) as i64;
            let terms = gs_catalog::data(bytes,record,112); var cursor = gs_catalog::list(terms,32);
            for i in cursor.count {
                let span = gs_catalog::next(terms,cursor); if cursor.status != 0 { return Result { status: cursor.status, object: entry.id }; }
                let term = terms[span.offset..span.offset + span.length]; let descriptor, status = gs_value::decode_type(term[4..12]);
                if status != 0 { return Result { status: status, object: entry.id }; }
                index.terms[i] = Term { descriptor: descriptor, descending: term[1] == 1 }; index.count += 1;
                if term[0] == 0 {
                    index.terms[i].column = column(table,gs_page::read_u64(term,16),meter,context,Poll);
                    if index.terms[i].column < 0 { return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT }, object: entry.id }; }
                } else {
                    let installed = gs_table_schema::install_metered(term[16..],table.storage.bindings,programs,accounting,broker,table.owner,meter,context,Poll);
                    index.terms[i].program = installed.handle;
                    if installed.status != 0 { return Result { status: installed.status, cleanup_status: installed.cleanup_status, object: entry.id }; }
                }
            }
            let predicate = gs_catalog::data(bytes,record,115);
            if predicate.len != 0 {
                let installed = gs_table_schema::install_metered(predicate,table.storage.bindings,programs,accounting,broker,table.owner,meter,context,Poll);
                index.predicate = installed.handle;
                if installed.status != 0 { return Result { status: installed.status, cleanup_status: installed.cleanup_status, object: entry.id }; }
            }
        } else if entry.kind == gs_catalog::CONSTRAINT_OBJECT {
            let at = prepared.constraints; prepared.constraints += 1;
            s.constraints[at] = Constraint { object: entry.id, kind: gs_page::read_u16(gs_catalog::data(bytes,record,120),0),
                columns: gs_catalog::data(bytes,record,122), definition: gs_catalog::data(bytes,record,123) };
            if s.constraints[at].kind == CHECK {
                let installed = gs_table_schema::install_metered(s.constraints[at].definition,table.storage.bindings,programs,accounting,broker,table.owner,meter,context,Poll);
                s.constraints[at].program = installed.handle;
                if installed.status != 0 { return Result { status: installed.status, cleanup_status: installed.cleanup_status, constraint: entry.id }; }
            }
        } else {
            let at = prepared.triggers; prepared.triggers += 1;
            s.triggers[at] = Trigger { object: entry.id, event: gs_page::read_u16(gs_catalog::data(bytes,record,141),0),
                sql: gs_catalog::data(bytes,record,4), body: gs_catalog::data(bytes,record,143), manifest: gs_catalog::data(bytes,record,144) };
            let predicate = gs_catalog::data(bytes,record,142);
            if predicate.len != 0 {
                let installed = gs_table_schema::install_metered(predicate,trigger_bindings[..columns * 2],programs,accounting,broker,table.owner,meter,context,Poll);
                s.triggers[at].when = installed.handle;
                if installed.status != 0 { return Result { status: installed.status, cleanup_status: installed.cleanup_status, object: entry.id }; }
            }
        }
    }
    // Reuse the admitted constraint directory for inbound immediate references.
    // Each index owns a linked list, so physical edits visit only its FK edges.
    for entry in view.entries {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if entry.kind != gs_catalog::CONSTRAINT_OBJECT { continue; }
        let bytes = view.bytes[entry.offset..entry.offset + entry.length];
        let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { return Result { status: record.status }; }
        if gs_page::read_u16(gs_catalog::data(bytes,record,120),0) != FOREIGN_KEY { continue; }
        let definition = gs_catalog::data(bytes,record,123);
        if definition[definition.len - 2] != 0 || gs_page::read_u64(definition,0) != table.object { continue; }
        let at = prepared.constraints; prepared.constraints += 1;
        s.constraints[at] = Constraint { object: entry.id, kind: FOREIGN_KEY,
            columns: gs_catalog::data(bytes,record,122), definition: definition, parent: true };
    }
    for i in prepared.constraints {
        let constraint .= s.constraints[i];
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if constraint.kind != FOREIGN_KEY || constraint.definition[constraint.definition.len - 2] != 0 { continue; }
        var index_id = gs_page::read_u64(constraint.definition,16);
        if constraint.parent {
            let bytes = gs_catalog::lookup_id(view,gs_page::read_u64(constraint.definition,8));
            let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
            if record.status != 0 { return Result { status: record.status }; }
            index_id = gs_page::read_u64(gs_catalog::data(bytes,record,123),0);
        }
        var found = false;
        for j in prepared.indexes {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            if s.indexes[j].object != index_id { continue; }
            constraint.next = s.indexes[j].references; s.indexes[j].references = i; found = true; break;
        }
        if !found { return Result { status: gs_catalog::CORRUPT, constraint: constraint.object }; }
    }
    prepared.ready = true; return Result {};
}
fn execute_metered<C,Poll>(programs: gs_schema_program::Pool&, broker: gs_memory::Broker&, handle: gs_schema_program::Handle,
    row: const gs_value::Value[:], registers: gs_value::Value[:], defined: bool[:], arena: u8[:], json: gs_json::Budget?,
    clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&) -> gs_expression::Result {
    let at = gs_schema_program::index(programs,broker,handle); if at < 0 { return gs_expression::Result { status: gs_memory::MISUSE }; }
    let program: const gs_expression::Program& = programs.contexts[at].program;
    if program.register_types.len > registers.len || program.register_types.len > defined.len { return gs_expression::Result { status: gs_memory::LIMIT }; }
    return gs_expression::execute_metered(program,row,row[..0],registers[..program.register_types.len],defined[..program.register_types.len],arena,meter,context,json,clock,Poll);
}
fn candidate_metered<C,Poll>(table: const gs_table_schema::Descriptor&, prepared: const Prepared&, programs: gs_schema_program::Pool&,
    broker: gs_memory::Broker&, row: gs_value::Value[:], registers: gs_value::Value[:], defined: bool[:], arena: u8[:],
    json: gs_json::Budget?, clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&) -> Result {
    if !prepared.ready || prepared.table != table.object || prepared.epoch != table.epoch || row.len != table.storage.bindings.len {
        return Result { status: gs_memory::MISUSE };
    }
    for i in row.len {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if !gs_cast::identical(row[i].descriptor,table.storage.bindings[i].descriptor) { return Result { status: gs_binder::TYPE, object: table.object }; }
        let valid = gs_value::validate_metered(row[i],meter,context,Poll); if valid != 0 { return Result { status: valid, object: table.object }; }
    }
    let generated = gs_generated_row::evaluate_metered(programs,broker,prepared.storage.generated[..prepared.generated],prepared.storage.order[..prepared.generated],
        row,registers,defined,arena,json,clock,meter,context,Poll);
    if generated.status != 0 { return Result { status: generated.status, subcode: generated.subcode, object: table.object }; }
    var used = generated.bytes_used;
    for i in prepared.constraints {
        let constraint = prepared.storage.constraints[i];
        if constraint.kind == NOT_NULL || constraint.kind == PRIMARY_KEY {
            let count: i64 = gs_page::read_u32(constraint.columns,0);
            for j in count {
                let at = column(table,gs_page::read_u64(constraint.columns,4 + j * 8),meter,context,Poll);
                if at < 0 { return Result { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT }, constraint: constraint.object }; }
                if row[at].is_null { return Result { status: gs_catalog::CONSTRAINT, subcode: gs_error::NOT_NULL, object: table.object, constraint: constraint.object }; }
            }
        } else if constraint.kind == CHECK {
            let checked = execute_metered(programs,broker,constraint.program,row,registers,defined,arena[used..],json,clock,meter,context,Poll);
            if checked.status != 0 { return Result { status: checked.status, subcode: checked.subcode, object: table.object, constraint: constraint.object }; }
            used += checked.bytes_used;
            if !checked.value.is_null && checked.value.integer == 0 { return Result { status: gs_catalog::CONSTRAINT, subcode: gs_error::CHECK, object: table.object, constraint: constraint.object }; }
        }
    }
    return Result { bytes_used: used };
}
struct Entry {
    status: i32 = 0, present: bool = true, nullable: bool = false, bytes: i64 = 0, key_bytes: i64 = 0, subcode: u32 = 0
}
// Canonical logical key plus RowId suffix permits statement-final UNIQUE checks,
// including swaps. INCLUDE fields are payload, never part of logical identity.
fn entry_metered<C,Poll>(table: const gs_table_schema::Descriptor&, index: const Index&, row_id: u64,
    row: const gs_value::Value[:], programs: gs_schema_program::Pool&, broker: gs_memory::Broker&,
    terms: gs_key::Term[:], included: gs_value::Value[:], registers: gs_value::Value[:], defined: bool[:], arena: u8[:], output: u8[:],
    json: gs_json::Budget?, clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&) -> Entry {
    if !gs_tree_page::valid_row_id(row_id) || row.len != table.storage.bindings.len || terms.len < index.count || included.len < index.includes || output.len < 16 {
        return Entry { status: gs_memory::MISUSE };
    }
    var used: i64 = 0; var result = Entry {};
    if index.predicate.pool != 0 {
        let predicate = execute_metered(programs,broker,index.predicate,row,registers,defined,arena,json,clock,meter,context,Poll);
        if predicate.status != 0 { return Entry { status: predicate.status, subcode: predicate.subcode }; }
        if predicate.value.is_null || predicate.value.integer == 0 { return Entry { present: false }; } used += predicate.bytes_used;
    }
    for i in index.count {
        if !gs_work::spend(meter,context,1,Poll) { return Entry { status: meter.status }; }
        let term = index.terms[i];
        if term.column >= 0 { terms[i] = gs_key::Term { value: row[term.column], descending: term.descending }; }
        else {
            let value = execute_metered(programs,broker,term.program,row,registers,defined,arena[used..],json,clock,meter,context,Poll);
            if value.status != 0 { return Entry { status: value.status, subcode: value.subcode }; }
            terms[i] = gs_key::Term { value: value.value, descending: term.descending }; used += value.bytes_used;
        }
        if !gs_cast::identical(terms[i].value.descriptor,term.descriptor) { return Entry { status: gs_binder::TYPE }; }
        if terms[i].value.is_null { result.nullable = true; }
    }
    let size = gs_key::size(terms[..index.count]);
    if size.status != 0 { return Entry { status: size.status, subcode: if size.status == gs_memory::LIMIT { gs_error::INDEX_KEY } else { 0 } }; }
    var payload: i64 = 0;
    for i in index.includes {
        let at = column(table,gs_page::read_u64(index.included,4 + i * 8),meter,context,Poll);
        if at < 0 { return Entry { status: if meter.status != 0 { meter.status } else { gs_catalog::CORRUPT } }; } included[i] = row[at];
    }
    if index.includes > 0 {
        let included_size = gs_value::row_size_metered(included[..index.includes],meter,context,Poll);
        if included_size.status != 0 {
            return Entry { status: included_size.status,
                subcode: if included_size.status == gs_memory::LIMIT && meter.status == 0 { gs_error::INDEX_CELL } else { 0 } };
        }
        payload = included_size.bytes;
    }
    let length = 16 + size.bytes + payload;
    if length > gs_tree_page::MAX_INDEX_CELL_BYTES { return Entry { status: gs_memory::LIMIT, subcode: gs_error::INDEX_CELL }; }
    if length > output.len { return Entry { status: gs_memory::LIMIT }; }
    if !gs_work::spend(meter,context,size.bytes as u64,Poll) { return Entry { status: meter.status }; }
    let encoded = gs_key::encode(terms[..index.count],output[16..16 + size.bytes]); if encoded != 0 { return Entry { status: encoded }; }
    if index.includes > 0 {
        let status = gs_value::encode_validated_row_metered(included[..index.includes],output[16 + size.bytes..length],meter,context,Poll);
        if status != 0 { return Entry { status: status }; }
    }
    gs_page::write_u16(output,0,size.bytes as u16); gs_page::write_u16(output,2,0); gs_page::write_u64(output,4,row_id);
    gs_page::write_u32(output,12,payload as u32); result.bytes = length; result.key_bytes = size.bytes; return result;
}
