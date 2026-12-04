import goossql from "../../src";
import goossql.mutation_store;
import goossql.mutation_evaluate;
import goossql.plan_store;
import mutation_fixture from "../fixtures";

struct Script { polls: i64 = 0, stop: i64 = 0 }
fn poll(script: Script&) -> i32 {
    script.polls += 1;
    return if script.stop != 0 && script.polls == script.stop { gs_work::CANCELLED } else { 0 };
}
struct Installed { mutation: gs_mutation_store::Handle, plan: gs_plan_store::Handle }
// Every compiler/parser root dies before the returned handles are consumed.
fn compile_local(p: gs_mutation_store::Pool&, a: gs_mutation_store::Accounting&, plans: gs_plan_store::Store&,
    b: gs_memory::Broker&, owner: gs_memory::Handle, sql: const u8[:]) -> Installed {
    var lease = gs_host::Lease {}; assert(gs_host::admit(b,owner,gs_memory::METADATA,8388608,lease).status == 0);
    var result = Installed { mutation: gs_mutation_store::Handle {}, plan: gs_plan_store::Handle {} };
    {
        var catalog_bytes: u8[16384] = [0;16384]; let size = gs_mutation_fixture::table_record(catalog_bytes,3);
        let entries = [gs_catalog::Entry { id: 16, kind: gs_catalog::TABLE, length: size }];
        let catalog = gs_catalog::View { entries: entries, bytes: catalog_bytes[..size] };
        var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {}; var plan = gs_relational::Plan {};
        var workspace = gs_query_compile::Workspace {}; var hosts = gs_query_catalog::Hosts {};
        var storage = gs_mutation_compile::Storage {
            columns: [gs_mutation_compile::Column {};16], requests: [gs_binder::Request { node: -1 };64],
            assignments: [gs_mutation_compile::Assignment {};16], values: [gs_mutation_compile::Input {};64],
            outputs: [gs_mutation_compile::Output {};16], insert_columns: [0;16], conflict_columns: [0;16],
            references: [gs_query_catalog::Binding {};64], traversal: [0;256] };
        var prepared = gs_mutation_compile::Prepared {}; var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
        assert(gs_mutation_compile::prepare_metered(sql,catalog,hosts,gs_relational::Span {},storage,prepared,workspace,ast,scalar,plan,
            gs_query_compile::Options { schema_epoch: 1, function_epoch: 1 },b,lease,meter,pure,gs_work::uninterrupted).status == 0);
        let installed = gs_mutation_store::install_metered(p,a,b,owner,prepared,gs_mutation_compile::execution_view(gs_mutation_compile::view(storage)),meter,pure,gs_work::uninterrupted);
        assert(installed.status == 0 && installed.cleanup_status == 0); result.mutation = installed.handle;
        let compiled = gs_relational::view(plan);
        let generic = gs_plan_store::install(plans,b,owner,compiled); assert(generic.status == 0); result.plan = generic.handle;
        storage.columns[0].id = 999; storage.outputs[0].column = -1;
    }
    assert(gs_host::release(b,lease) == 0); return result;
}
fn main() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,7001,67108864) == 0);
    var owner = gs_memory::open(b,gs_memory::Limits { metadata: 33554432, total: 33554432 }).handle;
    var a = gs_mutation_store::Accounting {}; var plan_receipts = gs_plan_store::Receipts {};
    {
        var p = gs_mutation_store::Pool {}; assert(gs_mutation_store::init(p,a,b,owner,8001) == 0);
        var plans = gs_plan_store::Store {}; assert(gs_plan_store::init(plans,b,owner,8002).status == 0);
        let sqls: const u8[:][3] = ["INSERT INTO t(a) VALUES(11) RETURNING *","UPDATE t SET a=12 RETURNING *","DELETE FROM t WHERE a=13 RETURNING *"];
        var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
        for test in sqls.len {
            var installed = compile_local(p,a,plans,b,owner,sqls[test]);
            var prepared = gs_mutation_compile::Prepared {}; var view = gs_mutation_store::empty(p);
            assert(gs_mutation_store::view(p,b,installed.mutation,prepared,view) == 0);
            assert(prepared.kind == (test + 1) as u16 && prepared.columns == 7 && prepared.outputs == 7);
            assert(view.columns.len == 7 && view.columns[0].id == 1 && view.outputs[0].column == 0 && view.outputs[0].node == -1);
            assert(view.assignments.len == prepared.assignments && view.values.len == prepared.values);
            for item in view.assignments { assert(item.node == -1); }
            for item in view.values { assert(item.node == -1); }
            var plan = gs_plan_store::empty(plans); assert(gs_plan_store::view(plans,b,installed.plan,plan) == 0);
            assert(prepared.expressions.count == prepared.requests && prepared.expressions.start + prepared.expressions.count <= plan.expressions.len);
            var row: gs_value::Value[7] = [gs_value::Value {};7]; var evaluated: gs_value::Value[64] = [gs_value::Value {};64];
            var output: gs_value::Value[7] = [gs_value::Value {};7];
            for i in row.len { row[i] = gs_value::Value { is_null: false, integer: 40 + i }; }
            assert(gs_mutation_evaluate::returning_metered(prepared,view,row,evaluated[..prepared.requests],output,meter,pure,gs_work::uninterrupted) == 0);
            for i in output.len { assert(output[i].integer == 40 + i); }
            if test < 2 {
                var bindings: gs_schema_compile::Binding[7] = [gs_schema_compile::Binding {};7];
                var defaults: gs_value::Value[7] = [gs_value::Value {};7];
                var column_metadata: gs_table_schema::Column[0] = [];
                var layouts: gs_table_schema::Physical[0] = []; var ordinals: i64[0] = [];
                var targets: gs_generated_row::Target[0] = []; var order: i64[0] = [];
                for i in bindings.len {
                    bindings[i] = gs_schema_compile::Binding { object_id: 16, column_id: view.columns[i].id, descriptor: view.columns[i].descriptor };
                    defaults[i].descriptor = view.columns[i].descriptor;
                }
                var entries: gs_catalog::Entry[0] = []; var bytes: u8[0] = [];
                let schema = gs_catalog::View { entries: entries, bytes: bytes };
                let table = gs_table_schema::Descriptor { object: 16, db: 0, epoch: 1, owner: owner,
                    tree: gs_btree::Tree {}, storage: gs_table_schema::Storage { bindings: bindings, defaults: defaults, columns: column_metadata,
                        layouts: layouts, ordinals: ordinals, targets: targets, order: order }, ready: true, catalog: schema };
                evaluated[0] = gs_value::Value { is_null: false, integer: if test == 0 { 11 } else { 12 } };
                var candidate: gs_value::Value[7] = [gs_value::Value {};7];
                assert(gs_mutation_evaluate::construct_metered(prepared,view,table,0,false,row,row[..0],
                    evaluated[..prepared.requests],candidate,meter,pure,gs_work::uninterrupted).status == 0);
                assert(candidate[0].integer == (if test == 0 { 11 } else { 12 }));
                assert(candidate[6].is_null == (test == 0));
            }
            var wrong_owner = installed.mutation; wrong_owner.owner.generation += 1;
            assert(gs_mutation_store::view(p,b,wrong_owner,prepared,view) == gs_memory::MISUSE);
            var wrong_pool = installed.mutation; wrong_pool.pool += 1;
            assert(gs_mutation_store::view(p,b,wrong_pool,prepared,view) == gs_memory::MISUSE);
            let stale = installed.mutation; let retained = b.retained;
            assert(gs_mutation_store::retire(p,a,b) == gs_memory::BUSY);
            assert(gs_mutation_store::release(p,b,installed.mutation) == 0 && b.retained == retained);
            assert(gs_mutation_store::view(p,b,stale,prepared,view) == gs_memory::MISUSE);
            assert(gs_plan_store::release(plans,b,installed.plan) == 0);
        }
        var prepared = gs_mutation_compile::Prepared { kind: gs_mutation_compile::DELETE, columns: 32, ready: true };
        var columns: gs_mutation_compile::Column[32] = [gs_mutation_compile::Column {};32];
        var source = gs_mutation_store::empty(p); source.columns = columns;
        let empty = gs_mutation_store::empty(p);
        // Force fresh capacity past the warm seven-column cache.
        assert(gs_memory::set_runtime_limit(b,b.retained + b.pending + b.grants) == 0);
        let denied = gs_mutation_store::install_metered(p,a,b,owner,prepared,source,meter,pure,gs_work::uninterrupted);
        assert(denied.status == gs_memory::LIMIT && denied.cleanup_status == 0 && denied.handle.index == -1);
        assert(gs_memory::set_runtime_limit(b,67108864) == 0);
        var tiny = gs_work::Meter { remaining: 0 };
        let exhausted = gs_mutation_store::install_metered(p,a,b,owner,prepared,source,tiny,pure,gs_work::uninterrupted);
        assert(exhausted.status == gs_work::LIMIT && exhausted.cleanup_status == 0);
        var script = Script { stop: 3 }; var cancelled = gs_work::Meter { remaining: 1000, interval: 1 };
        let interrupted = gs_mutation_store::install_metered(p,a,b,owner,prepared,source,cancelled,script,poll);
        assert(interrupted.status == gs_work::CANCELLED && interrupted.cleanup_status == 0 && interrupted.handle.index == -1);
        prepared.columns = 0;
        let retained = b.retained; let slots = p.slots.len;
        for i in 100 {
            var installed = gs_mutation_store::install_metered(p,a,b,owner,prepared,empty,meter,pure,gs_work::uninterrupted);
            assert(installed.status == 0); assert(gs_mutation_store::release(p,b,installed.handle) == 0);
        }
        assert(p.slots.len == slots && b.retained == retained);
        assert(gs_mutation_store::retire(p,a,b) == 0);
        assert(gs_plan_store::retire(plans,b,plan_receipts) == 0);
    }
    assert(gs_mutation_store::finish_after_scope(a,b) == 0);
    assert(gs_plan_store::finish_after_scope(plan_receipts,b) == 0);
    assert(gs_memory::close(b,owner) == 0);
}
