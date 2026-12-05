import goossql from "../../src";
import goossql.mutation_actions;
import mutation_fixture from "../fixtures";

fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn compile_cases(view: const gs_catalog::View&, broker: gs_memory::Broker&, owner: gs_memory::Handle) {
    let statements: const u8[:][6] = [
        "INSERT INTO t(a,p) VALUES(:a,:p) ON CONFLICT(a) DO UPDATE SET p=excluded.p RETURNING *",
        "UPDATE t SET a=:x,p=a WHERE a=:old RETURNING a,g",
        "DELETE FROM t WHERE a=:x RETURNING *",
        "INSERT INTO t(a) SELECT :x RETURNING a",
        "INSERT INTO t(g) VALUES(1)",
        "INSERT INTO t DEFAULT VALUES RETURNING (SELECT 1)"
    ];
    for test in statements.len {
        var lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,8388608,lease).status == 0);
        {
            var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {};
            var workspace = gs_query_compile::Workspace {}; var hosts = gs_query_catalog::Hosts {};
            var columns: gs_mutation_compile::Column[16] = [gs_mutation_compile::Column {};16];
            var requests: gs_binder::Request[64] = [gs_binder::Request { node: -1 };64];
            var assignments: gs_mutation_compile::Assignment[16] = [gs_mutation_compile::Assignment {};16];
            var inputs: gs_mutation_compile::Input[64] = [gs_mutation_compile::Input {};64];
            var outputs: gs_mutation_compile::Output[16] = [gs_mutation_compile::Output {};16];
            var insert_columns: i64[16] = [0;16]; var conflict_columns: i64[16] = [0;16];
            var references: gs_query_catalog::Binding[64] = [gs_query_catalog::Binding {};64]; var traversal: i64[256] = [0;256];
            let storage = gs_mutation_compile::View { columns: columns, requests: requests, assignments: assignments, values: inputs,
                outputs: outputs, insert_columns: insert_columns, conflict_columns: conflict_columns, references: references, traversal: traversal };
            var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
            let parsed = gs_parser::parse_metered(statements[test],ast,gs_parser::ParseLimits {},meter,pure,gs_work::uninterrupted); assert(parsed.status == 0);
            var prepared = gs_mutation_compile::collect_metered(statements[test],ast,parsed.statement,view,gs_relational::Span {},storage,plan,broker,lease,false,meter,pure,gs_work::uninterrupted);
            if test == 4 { assert(prepared.diagnostic.status == gs_catalog::CONSTRAINT && prepared.diagnostic.subcode == gs_error::GENERATED_COLUMN); }
            else if test == 5 { assert(prepared.diagnostic.status == gs_parser::UNSUPPORTED); }
            else {
                assert(prepared.diagnostic.status == 0 && prepared.table == 16);
                let lowered = gs_mutation_compile::lower_metered(statements[test],view,hosts,inputs,assignments,requests,prepared,workspace,ast,scalar,plan,
                    gs_query_compile::Options { schema_epoch: 1, function_epoch: 1 },broker,lease,meter,pure,gs_work::uninterrupted);
                if lowered.status != 0 || !prepared.ready || prepared.expressions.count != prepared.requests {
                    print("mutation lower sql=",statements[test]," status=",lowered.status," node=",lowered.node," inputs=",prepared.inputs.start,",",prepared.inputs.count," ids=",plan.ids.len," source_query=",prepared.source_query," source_targets=",prepared.source_targets.start,",",prepared.source_targets.count," workspace_source=",workspace.source.len," plan_root=",plan.root," expressions=",plan.expressions.len," workspace_status=",workspace.diagnostic.status);
                }
                assert(lowered.status == 0 && prepared.ready && prepared.expressions.count == prepared.requests);
                for parameter in plan.parameters { assert(parameter.descriptor.tag == gs_value::BIGINT); }
                assert(plan.parameters.len == (if test == 0 || test == 1 { 2 } else { 1 }));
                if test == 0 { assert(prepared.conflict_index == 21 && prepared.assignments == 1 && prepared.outputs == 7); }
                if test == 1 { assert(prepared.assignments == 2 && prepared.predicate >= 0 && prepared.outputs == 2); }
                if test == 2 { assert(prepared.kind == gs_mutation_compile::DELETE && prepared.outputs == 7); }
                if test == 3 { assert(plan.root >= 0 && prepared.source_query >= 0); }
            }
        }
        assert(gs_host::release(broker,lease) == 0);
    }
}
// The fixture's compiled-body executor uses the same SQL mutation frontend and
// ordinary scalar VM as public execution, then applies a real table/index edit.
// Its body has no host/subquery operands, so no test-only interpreter is needed.
fn trigger_body(parent_new: const gs_value::Value[:], table: const gs_table_schema::Descriptor&, schema: const gs_mutation_schema::Prepared&,
    pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle, session: gs_catalog::Session&, cache: gs_catalog::Cache&,
    programs: gs_schema_program::Pool&, scratch: gs_mutation_apply::Scratch,
    json: gs_json::Budget?, clock: const gs_builtin::StatementClock&,
    versions: gs_mutation_apply::Versions&, journal: gs_mutation_constraints::Journal, meter: gs_work::Meter&, pure: gs_work::Pure&) -> gs_mutation_apply::Result {
    var lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,8388608,lease).status == 0);
    var result = gs_mutation_apply::Result {};
    {
        let sql = "INSERT INTO t(a) VALUES(NEW.a+100)";
        var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {};
        var workspace = gs_query_compile::Workspace {}; var hosts = gs_query_catalog::Hosts {};
        for byte in "anew" { plan.bytes.push(byte); }
        plan.fields.push(gs_relational::Field { name: gs_relational::Span { 0,1 }, qualifier: gs_relational::Span { 1,3 },
            visible: false, operand: 0, object_id: 16, column_id: 1 });
        plan.operands.push(gs_relational::Operand { kind: gs_relational::COLUMN_INPUT, source: 0,
            effects: gs_binder::Effects { row_dependent: true } }); plan.ids.push(0);
        var columns: gs_mutation_compile::Column[7] = [gs_mutation_compile::Column {};7];
        var requests: gs_binder::Request[16] = [gs_binder::Request { node: -1 };16];
        var assignments: gs_mutation_compile::Assignment[7] = [gs_mutation_compile::Assignment {};7];
        var inputs: gs_mutation_compile::Input[16] = [gs_mutation_compile::Input {};16];
        var outputs: gs_mutation_compile::Output[7] = [gs_mutation_compile::Output {};7];
        var insert_columns: i64[7] = [0;7]; var conflict_columns: i64[7] = [0;7];
        var references: gs_query_catalog::Binding[32] = [gs_query_catalog::Binding {};32]; var traversal: i64[64] = [0;64];
        let storage = gs_mutation_compile::View { columns: columns, requests: requests, assignments: assignments, values: inputs,
            outputs: outputs, insert_columns: insert_columns, conflict_columns: conflict_columns, references: references, traversal: traversal };
        let parsed = gs_parser::parse_metered(sql,ast,gs_parser::ParseLimits {},meter,pure,gs_work::uninterrupted); assert(parsed.status == 0);
        let catalog_view = gs_catalog::view(cache);
        var compiled = gs_mutation_compile::collect_metered(sql,ast,parsed.statement,catalog_view,gs_relational::Span { 0,1 },
            storage,plan,broker,lease,true,meter,pure,gs_work::uninterrupted); assert(compiled.diagnostic.status == 0);
        assert(gs_mutation_compile::lower_metered(sql,catalog_view,hosts,inputs,assignments,requests,compiled,workspace,ast,scalar,plan,
            gs_query_compile::Options { schema_epoch: session.schema_epoch, function_epoch: 1 },broker,lease,meter,pure,gs_work::uninterrupted).status == 0);
        assert(compiled.requests == 1 && scalar.constants.len <= 16 && scalar.column_types.len <= 32);
        var constants: gs_value::Value[16] = [gs_value::Value {};16]; var vm_registers: gs_value::Value[64] = [gs_value::Value {};64];
        var vm_defined: bool[64] = [false;64]; var arena: u8[4096] = [0;4096]; var candidate: gs_value::Value[7] = [gs_value::Value {};7];
        // Nested invocation values and their VM/key carriers share this scope;
        // no reference to body-local expression bytes escapes into its parent.
        var registers: gs_value::Value[128] = [gs_value::Value {};128]; var physical: gs_value::Value[7] = [gs_value::Value {};7];
        var included: gs_value::Value[32] = [gs_value::Value {};32]; var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32];
        let program, status = gs_binder::materialize(scalar,0,constants[..scalar.constants.len]); assert(status == 0);
        var row: gs_value::Value[32] = [gs_value::Value {};32];
        for i in scalar.column_types.len { row[i].descriptor = scalar.column_types[i]; }
        row[0] = parent_new[0];
        let evaluated = gs_expression::execute_metered(program,row[..scalar.column_types.len],row[..0],vm_registers[..program.register_types.len],
            vm_defined[..program.register_types.len],arena,meter,pure,json,clock,gs_work::uninterrupted); assert(evaluated.status == 0);
        let values = [evaluated.value];
        assert(gs_mutation_evaluate::construct_metered(compiled,gs_mutation_compile::execution_view(storage),table,0,false,row[..0],row[..0],values,candidate,meter,pure,gs_work::uninterrupted).status == 0);
        assert(gs_mutation_schema::candidate_metered(table,schema,programs,broker,candidate,registers,scratch.defined,scratch.arena,json,clock,meter,pure,gs_work::uninterrupted).status == 0);
        result = gs_mutation_apply::change_metered(table,schema,gs_mutation_compile::INSERT,0,candidate[..0],candidate,0,false,false,versions,journal,
            pager,broker,session,cache,programs,scratch,physical,included,terms,registers,json,clock,meter,pure,gs_work::uninterrupted);
    }
    assert(gs_host::release(broker,lease) == 0); return result;
}
fn physical(pager: gs_pager::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle, db: i64,
    programs: gs_schema_program::Pool&, accounting: gs_schema_program::Accounting&,
    slab: gs_slab::Pool&, rows: gs_query_rows::Pool&, tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&, quota: gs_temporary::Quota&) {
    var lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,4194304,lease).status == 0);
    {
        var entries: gs_catalog::Entry[16] = [gs_catalog::Entry {};16]; var bytes: u8[32768] = [0;32768];
        var cache = gs_catalog::Cache { entries: entries, bytes: bytes }; var session = gs_catalog::Session {}; var pure = gs_work::Pure {};
        assert(gs_catalog::open(pager,broker,db,session,cache,pure,gs_mutation_fixture::verify) == 0);
        let schema = gs_catalog::view(cache); compile_cases(schema,broker,owner);
        var bindings: gs_schema_compile::Binding[7] = [gs_schema_compile::Binding {};7]; var defaults: gs_value::Value[7] = [gs_value::Value {};7];
        var columns: gs_table_schema::Column[7] = [gs_table_schema::Column {};7]; var layouts: gs_table_schema::Physical[1] = [gs_table_schema::Physical {};1];
        var ordinals: i64[7] = [0;7]; var targets: gs_generated_row::Target[1] = [gs_generated_row::Target {};1]; var order: i64[1] = [0;1];
        var descriptor = gs_table_schema::Descriptor { object: 16, db: db, epoch: session.schema_epoch, owner: owner, tree: gs_btree::Tree {},
            storage: gs_table_schema::Storage { bindings: bindings, defaults: defaults, columns: columns, layouts: layouts, ordinals: ordinals, targets: targets[..0], order: order[..0] }, catalog: schema };
        var meter = gs_work::unlimited();
        assert(gs_table_schema::populate_metered(schema,descriptor,defaults,columns,pager,broker,lease,programs,accounting,meter,pure,gs_work::uninterrupted).status == 0);
        var generated: gs_generated_row::Target[1] = [gs_generated_row::Target {};1]; var generated_order: i64[1] = [0;1];
        var indexes: gs_mutation_schema::Index[3] = [gs_mutation_schema::Index {};3]; var constraints: gs_mutation_schema::Constraint[4] = [gs_mutation_schema::Constraint {};4];
        var triggers: gs_mutation_schema::Trigger[1] = [gs_mutation_schema::Trigger {};1]; var transition_bindings: gs_schema_compile::Binding[14] = [gs_schema_compile::Binding {};14];
        var prepared = gs_mutation_schema::Prepared { storage: gs_mutation_schema::Storage { generated: generated, order: generated_order,
            indexes: indexes, constraints: constraints, triggers: triggers[..0] } };
        assert(gs_mutation_schema::prepare_metered(schema,descriptor,prepared,transition_bindings,programs,accounting,broker,lease,meter,pure,gs_work::uninterrupted).status == 0);
        var defined: bool[128] = [false;128]; var arena: u8[8192] = [0;8192]; var row_bytes: u8[8192] = [0;8192];
        var cell: u8[2048] = [0;2048]; var index_cell: u8[2048] = [0;2048];
        let scratch = gs_mutation_apply::Scratch { defined: defined, arena: arena, row_bytes: row_bytes, cell: cell, index_cell: index_cell };
        var registers: gs_value::Value[128] = [gs_value::Value {};128]; var stored: gs_value::Value[7] = [gs_value::Value {};7];
        var included: gs_value::Value[32] = [gs_value::Value {};32]; var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32];
        var row: gs_value::Value[7] = [gs_value::Value {};7]; var old: gs_value::Value[7] = [gs_value::Value {};7];
        var new: gs_value::Value[7] = [gs_value::Value {};7]; let json: gs_json::Budget? = null; let clock = gs_builtin::StatementClock {};
        var version_entries: gs_mutation_apply::Version[32] = [gs_mutation_apply::Version {};32]; var versions = gs_mutation_apply::Versions { entries: version_entries };
        var decoded: u8[32768] = [0;32768]; var io = gs_native::IOBudget {};
        let journal_opened = gs_query_rows::open(broker,rows,owner,4106,1,65536,8192); assert(journal_opened.status == 0);
        var journal = gs_mutation_constraints::Journal { handle: journal_opened.handle, slab: slab, tracker: tracker,
            run: run, quota: quota, rows: rows, parent: 0 };
        for i in row.len { row[i] = defaults[i]; }
        let candidate = gs_mutation_schema::candidate_metered(descriptor,prepared,programs,broker,row,registers,defined,arena,json,clock,meter,pure,gs_work::uninterrupted);
        assert(candidate.status == 0 && row[0].integer == 7 && row[5].integer == -7 && row[3].integer == 1);
        assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
        var snapshot = gs_mutation_rows::Snapshot {};
        assert(gs_mutation_rows::open(broker,rows,owner,4106,1,gs_mutation_compile::INSERT,16,65536,8192,true,snapshot) == 0);
        assert(gs_mutation_rows::append_metered(snapshot,0,0,row[..0],row,broker,slab,tracker,run,quota,rows,0,meter,pure,io,gs_work::uninterrupted).status == 0);
        assert(gs_mutation_rows::seal_metered(snapshot,broker,slab,tracker,run,quota,rows,meter,pure,io,gs_work::uninterrupted).status == 0);
        var old_bytes: u8[8192] = [0;8192]; var new_bytes: u8[8192] = [0;8192];
        let selected = gs_mutation_rows::read_metered(snapshot,bindings,old,new,old_bytes,new_bytes,broker,slab,run,rows,meter,pure,io,gs_work::uninterrupted);
        assert(selected.status == 0 && !selected.end && new[5].integer == -7);
        let inserted = gs_mutation_apply::change_metered(descriptor,prepared,gs_mutation_compile::INSERT,0,old[..0],new,0,false,false,versions,journal,
            pager,broker,session,cache,programs,scratch,stored,included,terms,registers,json,clock,meter,pure,gs_work::uninterrupted);
        assert(inserted.status == 0 && inserted.row == 1 && inserted.affected == 1);
        let returned = [new[0],new[5]];
        assert(gs_mutation_rows::capture_metered(snapshot,returned,broker,slab,tracker,run,quota,rows,0,meter,pure,io,gs_work::uninterrupted).status == 0);
        assert(gs_mutation_rows::advance(snapshot,true) == 0);
        let catalog_at_153 = gs_catalog::view(cache);
        assert(gs_mutation_constraints::validate_metered(catalog_at_153,db,gs_mutation_constraints::ALL,pager,broker,included,terms,decoded,meter,pure,gs_work::uninterrupted).status == 0);
        assert(gs_mutation_rows::finish_metered(snapshot,broker,slab,tracker,run,quota,rows,meter,pure,io,gs_work::uninterrupted).status == 0 && snapshot.affected == 1);
        assert(gs_pager::commit_statement(pager,broker,db) == 0);
        let output = gs_query_rows::read(broker,slab,run,rows,snapshot.returning,0,meter,pure,io,gs_work::uninterrupted); assert(output.status == 0 && !output.end);
        let directory = gs_value::validate_directory(output.bytes); assert(directory.status == 0 && directory.fields == 2);
        assert(gs_value::decode_field(output.bytes,directory,0,gs_value::Type {}).value.integer == 7);
        assert(gs_value::decode_field(output.bytes,directory,1,gs_value::Type {}).value.integer == -7);
        assert(gs_mutation_rows::close_metered(snapshot,broker,slab,tracker,run,quota,rows,meter,pure,io,gs_work::uninterrupted).status == 0);
        // Real expression/partial/INCLUDE entry plus declared unique key.
        let catalog_at_162 = gs_catalog::view(cache);
        let conflict = gs_mutation_apply::conflict_metered(catalog_at_162,descriptor,prepared,21,new,pager,broker,programs,scratch,terms,included,registers,json,clock,meter,pure,gs_work::uninterrupted);
        assert(conflict.status == 0 && conflict.found && conflict.row == 1);
        let catalog_at_164 = gs_catalog::view(cache);
        let ix = gs_mutation_constraints::tree(catalog_at_164,db,17,meter,pure,gs_work::uninterrupted); assert(ix.status == 0);
        let edge = gs_btree::edge(pager,broker,ix.tree,false); assert(edge.status == 0);
        let entry = gs_btree::current(pager,broker,ix.tree,edge.cursor,index_cell); assert(entry.status == 0);
        let index_header = gs_btree::probe_header(ix.tree);
        let decoded_cell = gs_tree_page::decode_cell(index_cell[..entry.length],index_header); assert(decoded_cell.row_id == 1 && decoded_cell.payload_length > 0);
        let key = gs_key::decode_term(index_cell[decoded_cell.key_offset..decoded_cell.key_offset + decoded_cell.key_length],0,gs_value::Type {},false,decoded);
        assert(key.status == 0 && key.value.integer == -7);
        // Local CHECK/NOT NULL fail on actual candidates before physical changes.
        row[0] = integer(-1);
        let checked = gs_mutation_schema::candidate_metered(descriptor,prepared,programs,broker,row,registers,defined,arena,json,clock,meter,pure,gs_work::uninterrupted);
        assert(checked.status == gs_catalog::CONSTRAINT && checked.subcode == gs_error::CHECK && checked.object == 16 && checked.constraint == 19);
        row[0] = gs_value::Value {};
        let not_null = gs_mutation_schema::candidate_metered(descriptor,prepared,programs,broker,row,registers,defined,arena,json,clock,meter,pure,gs_work::uninterrupted);
        assert(not_null.status == gs_catalog::CONSTRAINT && not_null.subcode == gs_error::NOT_NULL && not_null.object == 16 && not_null.constraint == 18);
        // Deferred FK failure sees actual transaction rows/indexes and is repairable.
        assert(gs_pager::begin_statement(pager,broker,db) == 0); for i in row.len { row[i] = defaults[i]; } row[0] = integer(8); row[6] = integer(999);
        assert(gs_mutation_schema::candidate_metered(descriptor,prepared,programs,broker,row,registers,defined,arena,json,clock,meter,pure,gs_work::uninterrupted).status == 0);
        let dangling = gs_mutation_apply::change_metered(descriptor,prepared,gs_mutation_compile::INSERT,0,row[..0],row,0,false,false,versions,journal,
            pager,broker,session,cache,programs,scratch,stored,included,terms,registers,json,clock,meter,pure,gs_work::uninterrupted); assert(dangling.status == 0 && dangling.row == 2);
        let catalog_at_179 = gs_catalog::view(cache);
        assert(gs_mutation_constraints::validate_metered(catalog_at_179,db,gs_mutation_constraints::IMMEDIATE,pager,broker,included,terms,decoded,meter,pure,gs_work::uninterrupted).status == 0);
        assert(gs_pager::commit_statement(pager,broker,db) == 0);
        let catalog_at_181 = gs_catalog::view(cache);
        let deferred = gs_mutation_constraints::validate_metered(catalog_at_181,db,gs_mutation_constraints::DEFERRED,pager,broker,included,terms,decoded,meter,pure,gs_work::uninterrupted);
        assert(deferred.status == gs_catalog::CONSTRAINT && deferred.subcode == gs_error::FOREIGN_KEY && deferred.object == 16 && deferred.constraint == 22 && deferred.row == 2);
        assert(gs_pager::begin_statement(pager,broker,db) == 0);
        let catalog_at_184 = gs_catalog::view(cache);
        let before_repair = gs_mutation_apply::read_metered(catalog_at_184,descriptor,2,pager,broker,programs,scratch,old,registers,json,clock,meter,pure,gs_work::uninterrupted);
        if before_repair.status != 0 { print("read before deferred repair status=",before_repair.status," row=",before_repair.row," object=",before_repair.object," work=",meter.status); }
        assert(before_repair.status == 0);
        for i in new.len { new[i] = old[i]; } new[6] = integer(7);
        let repaired = gs_mutation_apply::change_metered(descriptor,prepared,gs_mutation_compile::UPDATE,2,old,new,0,false,false,versions,journal,
            pager,broker,session,cache,programs,scratch,stored,included,terms,registers,json,clock,meter,pure,gs_work::uninterrupted); assert(repaired.status == 0);
        assert(gs_pager::commit_statement(pager,broker,db) == 0);
        let catalog_at_189 = gs_catalog::view(cache);
        assert(gs_mutation_constraints::validate_metered(catalog_at_189,db,gs_mutation_constraints::DEFERRED,pager,broker,included,terms,decoded,meter,pure,gs_work::uninterrupted).status == 0);
        // Intervening mutation and repeated UPSERT targets have distinct portable subcodes.
        let mismatch = gs_mutation_apply::touch_metered(versions,16,2,0,true,false,meter,pure,gs_work::uninterrupted);
        assert(mismatch.status == gs_catalog::CONSTRAINT && mismatch.subcode == gs_error::MUTATION_CONFLICT);
        assert(gs_mutation_apply::touch_metered(versions,16,1,0,false,true,meter,pure,gs_work::uninterrupted).status == 0);
        let repeated = gs_mutation_apply::touch_metered(versions,16,1,0,false,true,meter,pure,gs_work::uninterrupted);
        assert(repeated.status == gs_catalog::CONSTRAINT && repeated.subcode == gs_error::UPSERT_CARDINALITY);
        // Halloween protection and statement-final uniqueness: snapshot both
        // targets, swap unique indexed values, then mutate in RowId order.
        versions.count = 0;
        assert(gs_pager::begin_statement(pager,broker,db) == 0);
        var update = gs_mutation_rows::Snapshot {};
        assert(gs_mutation_rows::open(broker,rows,owner,4106,2,gs_mutation_compile::UPDATE,16,65536,8192,true,update) == 0);
        for id in 1..3 {
            let catalog_at_203 = gs_catalog::view(cache);
            assert(gs_mutation_apply::read_metered(catalog_at_203,descriptor,id as u64,pager,broker,programs,scratch,old,registers,json,clock,meter,pure,gs_work::uninterrupted).status == 0);
            for i in new.len { new[i] = old[i]; } new[0] = integer(if id == 1 { 8 } else { 7 }); new[6] = gs_value::Value {};
            assert(gs_mutation_schema::candidate_metered(descriptor,prepared,programs,broker,new,registers,defined,arena,json,clock,meter,pure,gs_work::uninterrupted).status == 0);
            assert(gs_mutation_rows::append_metered(update,id as u64,0,old,new,broker,slab,tracker,run,quota,rows,0,meter,pure,io,gs_work::uninterrupted).status == 0);
        }
        assert(gs_mutation_rows::seal_metered(update,broker,slab,tracker,run,quota,rows,meter,pure,io,gs_work::uninterrupted).status == 0);
        var when_bytes: u8[512] = [0;512]; let when_length = gs_mutation_fixture::when_expression(when_bytes);
        var when_program = gs_table_schema::install_metered(when_bytes[..when_length],transition_bindings,programs,accounting,broker,owner,meter,pure,gs_work::uninterrupted);
        assert(when_program.status == 0);
        let trigger = gs_mutation_schema::Trigger { object: 24, event: gs_mutation_compile::UPDATE,
            body: "INSERT INTO t(a) VALUES(NEW.a+100)", when: when_program.handle };
        var transition: gs_value::Value[14] = [gs_value::Value {};14];
        var frames: gs_mutation_actions::Frame[32] = [gs_mutation_actions::Frame {};32];
        var stack = gs_mutation_actions::Stack { frames: frames, action_limit: 128 }; var fired: i64 = 0;
        for id in 1..3 {
            let selected = gs_mutation_rows::read_metered(update,bindings,old,new,old_bytes,new_bytes,broker,slab,run,rows,meter,pure,io,gs_work::uninterrupted);
            assert(selected.status == 0 && selected.row == id as u64);
            let changed = gs_mutation_apply::change_metered(descriptor,prepared,gs_mutation_compile::UPDATE,selected.row,old,new,selected.version,true,false,versions,journal,
                pager,broker,session,cache,programs,scratch,stored,included,terms,registers,json,clock,meter,pure,gs_work::uninterrupted);
            assert(changed.status == 0);
            let returned = [new[0],new[5]];
            assert(gs_mutation_rows::capture_metered(update,returned,broker,slab,tracker,run,quota,rows,0,meter,pure,io,gs_work::uninterrupted).status == 0);
            let parent_frame = gs_mutation_actions::Frame { table: 16, row: selected.row, kind: gs_mutation_compile::UPDATE,
                stage: gs_mutation_actions::TRIGGERS, proposed: new_bytes, direct: true };
            assert(gs_mutation_actions::push_metered(stack,parent_frame,meter,pure,gs_work::uninterrupted).status == 0);
            let predicate = gs_mutation_actions::when_metered(trigger,descriptor,gs_mutation_compile::UPDATE,old,new,transition,
                programs,broker,registers,defined,arena,json,clock,meter,pure,gs_work::uninterrupted);
            assert(predicate.status == 0 && predicate.value.integer == (if id == 1 { 1 } else { 0 }));
            if predicate.value.integer != 0 {
                assert(transition[0].integer == 7 && transition[7].integer == 8);
                let body = trigger_body(new,descriptor,prepared,pager,broker,owner,session,cache,programs,scratch,json,clock,versions,journal,meter,pure);
                assert(body.status == 0 && body.row == 3); fired += 1;
                assert(gs_mutation_actions::push_metered(stack,gs_mutation_actions::Frame { table: 16, row: body.row, kind: gs_mutation_compile::INSERT,
                    stage: gs_mutation_actions::FINISHED },meter,pure,gs_work::uninterrupted).status == 0);
                assert(gs_mutation_actions::pop(stack) == 0);
            }
            stack.frames[stack.depth - 1].stage = gs_mutation_actions::FINISHED; assert(gs_mutation_actions::pop(stack) == 0);
            assert(gs_mutation_rows::advance(update,true) == 0);
        }
        assert(update.affected == 2 && update.next == 2);
        assert(fired == 1 && stack.depth == 0 && stack.generated == 1);
        assert(gs_schema_program::release(programs,broker,when_program.handle) == 0);
        let catalog_at_245 = gs_catalog::view(cache);
        assert(gs_mutation_constraints::validate_metered(catalog_at_245,db,gs_mutation_constraints::ALL,pager,broker,included,terms,decoded,meter,pure,gs_work::uninterrupted).status == 0);
        assert(gs_mutation_rows::finish_metered(update,broker,slab,tracker,run,quota,rows,meter,pure,io,gs_work::uninterrupted).status == 0);
        assert(gs_pager::commit_statement(pager,broker,db) == 0);
        for id in 1..3 {
            let catalog_at_249 = gs_catalog::view(cache);
            assert(gs_mutation_apply::read_metered(catalog_at_249,descriptor,id as u64,pager,broker,programs,scratch,row,registers,json,clock,meter,pure,gs_work::uninterrupted).status == 0);
            assert(row[0].integer == (if id == 1 { 8 } else { 7 }) && row[5].integer == -row[0].integer);
        }
        assert(gs_mutation_rows::close_metered(update,broker,slab,tracker,run,quota,rows,meter,pure,io,gs_work::uninterrupted).status == 0);
        let catalog_at_253 = gs_catalog::view(cache);
        assert(gs_mutation_apply::read_metered(catalog_at_253,descriptor,3,pager,broker,programs,scratch,row,registers,json,clock,meter,pure,gs_work::uninterrupted).status == 0);
        assert(row[0].integer == 108 && row[5].integer == -108);
        // Actual UPSERT conflict UPDATE and DELETE maintain the same physical
        // trees; a matched no-op key update still counts as one affected row.
        versions.count = 0;
        assert(gs_pager::begin_statement(pager,broker,db) == 0);
        for i in row.len { row[i] = defaults[i]; } row[0] = integer(8); row[6] = integer(8);
        assert(gs_mutation_schema::candidate_metered(descriptor,prepared,programs,broker,row,registers,defined,arena,json,clock,meter,pure,gs_work::uninterrupted).status == 0);
        let catalog_at_261 = gs_catalog::view(cache);
        let target = gs_mutation_apply::conflict_metered(catalog_at_261,descriptor,prepared,21,row,pager,broker,programs,scratch,terms,included,registers,json,clock,meter,pure,gs_work::uninterrupted);
        assert(target.status == 0 && target.found && target.row == 1);
        let catalog_at_263 = gs_catalog::view(cache);
        assert(gs_mutation_apply::read_metered(catalog_at_263,descriptor,target.row,pager,broker,programs,scratch,old,registers,json,clock,meter,pure,gs_work::uninterrupted).status == 0);
        for i in new.len { new[i] = old[i]; } new[6] = row[6];
        let upserted = gs_mutation_apply::change_metered(descriptor,prepared,gs_mutation_compile::UPDATE,target.row,old,new,0,false,true,versions,journal,
            pager,broker,session,cache,programs,scratch,stored,included,terms,registers,json,clock,meter,pure,gs_work::uninterrupted);
        assert(upserted.status == 0 && upserted.affected == 1);
        let repeated_target = gs_mutation_apply::touch_metered(versions,16,target.row,0,false,true,meter,pure,gs_work::uninterrupted);
        assert(repeated_target.status == gs_catalog::CONSTRAINT && repeated_target.subcode == gs_error::UPSERT_CARDINALITY);
        let catalog_at_270 = gs_catalog::view(cache);
        assert(gs_mutation_apply::read_metered(catalog_at_270,descriptor,2,pager,broker,programs,scratch,old,registers,json,clock,meter,pure,gs_work::uninterrupted).status == 0);
        let deleted = gs_mutation_apply::change_metered(descriptor,prepared,gs_mutation_compile::DELETE,2,old,new[..0],0,false,false,versions,journal,
            pager,broker,session,cache,programs,scratch,stored,included,terms,registers,json,clock,meter,pure,gs_work::uninterrupted);
        assert(deleted.status == 0 && deleted.affected == 1);
        let catalog_at_274 = gs_catalog::view(cache);
        assert(gs_mutation_constraints::validate_metered(catalog_at_274,db,gs_mutation_constraints::ALL,pager,broker,included,terms,decoded,meter,pure,gs_work::uninterrupted).status == 0);
        // Earlier NEW images have moved or disappeared; final validation must
        // discard them by exact identity, not reject the completed unique swap.
        assert(gs_mutation_constraints::validate_journal_metered(catalog_at_274,db,journal.handle,pager,broker,slab,tracker,
            run,quota,rows,included,terms,decoded,meter,pure,io,gs_work::uninterrupted).status == 0);
        assert(gs_query_rows::close(broker,slab,tracker,run,quota,rows,journal.handle,meter,pure,io,gs_work::uninterrupted).status == 0);
        assert(gs_pager::commit_statement(pager,broker,db) == 0);
        let catalog_at_276 = gs_catalog::view(cache);
        let removed = gs_mutation_apply::read_metered(catalog_at_276,descriptor,2,pager,broker,programs,scratch,old,registers,json,clock,meter,pure,gs_work::uninterrupted);
        assert(removed.status == gs_btree::NOT_FOUND);
        assert(gs_pager::commit(pager,broker,db) == 0);
        assert(gs_mutation_schema::release(prepared,programs,broker) == 0 && gs_table_schema::release(descriptor,programs,broker) == 0);
    }
    assert(gs_host::release(broker,lease) == 0);
}
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,4101,0) == 0); let owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var pager_receipts = gs_pager::Receipts {}; var accounting = gs_schema_program::Accounting {}; var temporary_accounting = gs_temporary::RunAccounting {};
    {
        var pager = gs_pager::Store {}; var programs = gs_schema_program::Pool {}; assert(gs_schema_program::init(programs,accounting,broker,owner,4102) == 0);
        var slab = gs_slab::Pool {}; assert(gs_slab::init(slab,broker,4103) == 0); var rows = gs_query_rows::Pool {};
        var temporary = gs_temporary::RunPool {}; assert(gs_temporary::init_pool(temporary,temporary_accounting,broker,owner,4104) == 0);
        var handle = gs_temporary::allocate_run(temporary,temporary_accounting,broker,owner); assert(handle.status == 0); let run: gs_temporary::Run& = temporary.runs[handle.handle.index];
        var quota = gs_temporary::Quota {}; assert(gs_temporary::init_quota(broker,owner,quota,4105,0) == 0); var tracker = gs_native_budget::Tracker {};
        let db = gs_mutation_fixture::create(pager,broker,owner); physical(pager,broker,owner,db,programs,accounting,slab,rows,tracker,run,quota);
        assert(gs_pager::close(pager,broker,db) == 0); assert(gs_temporary::release_run(temporary,broker,handle.handle) == 0);
        assert(gs_temporary::close_quota(broker,owner,quota) == 0 && gs_temporary::retire_pool(temporary,temporary_accounting,broker) == 0);
        assert(gs_schema_program::retire(programs,accounting,broker) == 0 && gs_pager::retire(pager,broker,pager_receipts) == 0);
    }
    assert(gs_schema_program::finish_after_scope(accounting,broker) == 0 && gs_pager::finish_after_scope(pager_receipts,broker) == 0);
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,broker) == 0); assert(gs_memory::close(broker,owner) == 0);
    print("typed mutation preparation, physical index/default/generated constraints, RETURNING and deferred repair scenarios passed");
}
