import goossql from "../../src";
import goossql.plan_store;

struct Script { polls: i64 = 0, stop: i64 = 0 }
fn poll(script: Script&) -> i32 {
    script.polls += 1;
    return if script.stop != 0 && script.polls == script.stop { gs_work::CANCELLED } else { 0 };
}
fn populate(plan: gs_relational::Plan&, base: i64, count: i64) {
    plan.root = 0; plan.schema_epoch = base as u64; plan.function_epoch = base as u64 + 1;
    for i in count { plan.nodes.push(gs_relational::Node { kind: gs_relational::UNIT, spec: i, estimated_rows: base as u64 }); }
    plan.fields.push(gs_relational::Field { name: gs_relational::Span { 2,3 }, object_id: base as u64 });
    plan.operands.push(gs_relational::Operand { kind: gs_relational::COLUMN_INPUT, source: 0 });
    plan.expressions.push(gs_relational::Expression {
        instructions: gs_relational::Span { 0,4 }, registers: gs_relational::Span { 0,3 },
        constants: gs_relational::Span { 0,3 }, inputs: gs_relational::Span { 0,0 }
    });
    plan.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 0, index: 0 });
    plan.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 1, index: 1 });
    plan.instructions.push(gs_expression::Instruction { opcode: gs_expression::ADD, destination: 2, a: 0, b: 1 });
    plan.instructions.push(gs_expression::Instruction { opcode: gs_expression::RETURN, a: 2 });
    for i in 3 { plan.register_types.push(gs_value::Type {}); }
    plan.constants.push(gs_relational::Constant { is_null: false, integer: base });
    plan.constants.push(gs_relational::Constant { is_null: false, integer: base + 1 });
    plan.constants.push(gs_relational::Constant { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 },
        is_null: false, bytes: gs_relational::Span { 2,3 } });
    plan.parameters.push(gs_relational::Parameter { name: gs_relational::Span { 2,3 } });
    plan.sources.push(gs_relational::Source { object_id: base as u64, arguments: gs_relational::Span { 1,2 } });
    plan.values.push(gs_relational::Values { expressions: gs_relational::Span { 0,1 }, rows: count, columns: 1 });
    plan.projections.push(gs_relational::Projection { expressions: gs_relational::Span { 1,2 } });
    plan.joins.push(gs_relational::Join { predicate: 0, left_keys: gs_relational::Span { 1,2 } });
    plan.groups.push(gs_relational::Group { keys: gs_relational::Span { 1,2 } });
    plan.aggregates.push(gs_relational::Aggregate { argument: 0, output: base });
    plan.order_terms.push(gs_relational::OrderTerm { expression: 0, descending: true });
    plan.sorts.push(gs_relational::Sort { terms: gs_relational::Span { 1,2 } });
    plan.limits.push(gs_relational::Limit { limit: 0, offset: base });
    plan.sets.push(gs_relational::SetOperation { kind: gs_relational::EXCEPT });
    plan.windows.push(gs_relational::Window { calls: gs_relational::Span { 1,2 } });
    plan.window_calls.push(gs_relational::WindowCall { output: base });
    plan.ctes.push(gs_relational::Cte { name: gs_relational::Span { 2,3 }, root: 0, recursive_root: base });
    plan.cte_reads.push(gs_relational::CteRead { cte: 0, fields: gs_relational::Span { 1,2 } });
    plan.subqueries.push(gs_relational::Subquery { root: 0, argument: base });
    plan.host_calls.push(gs_relational::HostCall { registry_id: base as u64, function_id: base as u64 + 1 });
    for i in count * 3 { plan.ids.push(base + i); }
    for i in count * 7 { plan.bytes.push(('a' as i64 + (i % 26)) as u8); }
}
// Both compiler owners and their borrowed View leave scope on return.
fn install_local(store: gs_plan_store::Store&, broker: gs_memory::Broker&, owner: gs_memory::Handle,
                 base: i64, count: i64) -> gs_plan_store::Handle {
    var plan = gs_relational::Plan {}; populate(plan,base,count);
    let borrowed = gs_relational::view(plan);
    let installed = gs_plan_store::install(store,broker,owner,borrowed);
    assert(installed.status == 0 && installed.cleanup_status == 0);
    // Mutating the source after installation cannot affect retained payloads.
    plan.constants[0].integer = -999; plan.bytes[2] = 'z'; plan.nodes[0].spec = -999;
    return installed.handle;
}
fn check(store: const gs_plan_store::Store&, broker: const gs_memory::Broker&,
         handle: gs_plan_store::Handle, base: i64, count: i64) {
    var plan = gs_plan_store::empty(store);
    assert(gs_plan_store::view(store,broker,handle,plan) == 0);
    assert(plan.root == 0 && plan.schema_epoch == base as u64 && plan.function_epoch == base as u64 + 1);
    assert(plan.nodes.len == count && plan.nodes[0].spec == 0 && plan.nodes[count - 1].spec == count - 1);
    assert(plan.fields.len == 1 && plan.fields[0].object_id == base as u64);
    assert(plan.fields[0].name.start == 2 && plan.fields[0].name.count == 3);
    assert(plan.operands.len == 1 && plan.operands[0].source == 0);
    assert(plan.expressions.len == 1 && plan.expressions[0].instructions.count == 4 && plan.expressions[0].registers.count == 3);
    assert(plan.instructions.len == 4 && plan.instructions[3].a == 2 && plan.register_types.len == 3);
    assert(plan.constants.len == 3 && plan.constants[0].integer == base && plan.constants[1].integer == base + 1);
    assert(plan.constants[2].bytes.start == 2 && plan.constants[2].bytes.count == 3);
    assert(plan.parameters.len == 1 && plan.parameters[0].name.start == 2);
    assert(plan.sources.len == 1 && plan.sources[0].object_id == base as u64 && plan.sources[0].arguments.start == 1);
    assert(plan.values.len == 1 && plan.values[0].rows == count && plan.values[0].expressions.count == 1);
    assert(plan.projections.len == 1 && plan.projections[0].expressions.start == 1);
    assert(plan.joins.len == 1 && plan.joins[0].left_keys.count == 2);
    assert(plan.groups.len == 1 && plan.groups[0].keys.start == 1);
    assert(plan.aggregates.len == 1 && plan.aggregates[0].output == base);
    assert(plan.order_terms.len == 1 && plan.order_terms[0].descending);
    assert(plan.sorts.len == 1 && plan.sorts[0].terms.start == 1);
    assert(plan.limits.len == 1 && plan.limits[0].offset == base);
    assert(plan.sets.len == 1 && plan.sets[0].kind == gs_relational::EXCEPT);
    assert(plan.windows.len == 1 && plan.windows[0].calls.count == 2);
    assert(plan.window_calls.len == 1 && plan.window_calls[0].output == base);
    assert(plan.ctes.len == 1 && plan.ctes[0].recursive_root == base && plan.ctes[0].name.start == 2);
    assert(plan.cte_reads.len == 1 && plan.cte_reads[0].fields.count == 2);
    assert(plan.subqueries.len == 1 && plan.subqueries[0].argument == base);
    assert(plan.host_calls.len == 1 && plan.host_calls[0].function_id == base as u64 + 1);
    assert(plan.ids.len == count * 3 && plan.ids[0] == base && plan.ids[plan.ids.len - 1] == base + count * 3 - 1);
    assert(plan.bytes.len == count * 7 && plan.bytes[2..5] == "cde");
    for i in plan.bytes.len { assert(plan.bytes[i] == ('a' as i64 + (i % 26)) as u8); }
    // Run the retained typed scalar program after destruction of source roots.
    var constants: gs_value::Value[3] = [gs_value::Value { bytes: plan.bytes[..0] };3];
    for i in constants.len {
        let c = plan.constants[i];
        constants[i] = gs_value::Value { descriptor: c.descriptor, is_null: c.is_null,
            integer: c.integer, real: c.real, bytes: plan.bytes[c.bytes.start..c.bytes.start + c.bytes.count] };
    }
    let program = gs_expression::Program { instructions: plan.instructions, register_types: plan.register_types,
        constants: constants, column_types: plan.register_types[..0], parameter_types: plan.register_types[..0] };
    var registers: gs_value::Value[3] = [gs_value::Value { bytes: plan.bytes[..0] };3];
    var defined: bool[3] = [false;3]; var arena: u8[0] = [];
    var meter = gs_work::Meter { remaining: 10000 }; var context = gs_work::Pure {};
    var workspace = gs_json::JsonWorkspace {}; let clock = gs_builtin::StatementClock {};
    let result = gs_expression::execute_metered(program,constants[..0],constants[..0],registers,defined,arena,
        meter,context,workspace,clock,gs_work::uninterrupted);
    assert(result.status == 0 && !result.value.is_null && result.value.integer == base * 2 + 1);
}
fn missing(store: const gs_plan_store::Store&, broker: const gs_memory::Broker&, handle: gs_plan_store::Handle) {
    var plan = gs_plan_store::empty(store);
    assert(gs_plan_store::view(store,broker,handle,plan) == gs_memory::MISUSE);
    assert(plan.root == -1 && plan.nodes.len == 0 && plan.bytes.len == 0);
}
fn floors(broker: const gs_memory::Broker&) -> u64 {
    var total = gs_memory::ROOT_CHARGE;
    for i in broker.accounts.len { total += broker.accounts[i].metadata_floor; }
    return total;
}
fn ownership_and_reuse() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,7001,262144) == 0);
    var first = gs_memory::open(broker,gs_memory::Limits { metadata: 65536, total: 65536 }).handle;
    var second = gs_memory::open(broker,gs_memory::Limits { metadata: 65536, total: 65536 }).handle;
    var receipts = gs_plan_store::Receipts {}; var other_receipts = gs_plan_store::Receipts {};
    {
    var store = gs_plan_store::Store {}; assert(gs_plan_store::init(store,broker,first,8001).status == 0);
    var other = gs_plan_store::Store {}; assert(gs_plan_store::init(other,broker,second,8002).status == 0);
    var a = install_local(store,broker,first,20,3);
    var stable = gs_plan_store::empty(store); assert(gs_plan_store::view(store,broker,a,stable) == 0);
    var b = install_local(store,broker,second,70,5);
    assert(stable.constants[0].integer == 20 && stable.bytes[2..5] == "cde");
    check(store,broker,a,20,3); check(store,broker,b,70,5);
    assert(gs_plan_store::retire(store,broker,receipts) == gs_memory::BUSY && receipts.identity == 0);
    missing(other,broker,a);
    let stale = a;
    let retained = broker.retained; let regions = store.regions.len; let slots = store.slots.len;
    assert(gs_plan_store::release(store,broker,a) == 0);
    assert(broker.retained == retained && store.regions.len == regions && store.slots.len == slots);
    missing(store,broker,stale); missing(store,broker,a); check(store,broker,b,70,5);
    var duplicate = stale; assert(gs_plan_store::release(store,broker,duplicate) == gs_memory::MISUSE);
    var wrong_owner = b; wrong_owner.owner = first; missing(store,broker,wrong_owner);
    var warm = install_local(store,broker,first,100,64);
    assert(gs_plan_store::release(store,broker,warm) == 0);
    let high_water = broker.retained; let region_high_water = store.regions.len; let slot_high_water = store.slots.len;
    for i in 1000 {
        let n = 1 + (i * 37) % 64;
        var h = install_local(store,broker,first,200 + i,n);
        check(store,broker,h,200 + i,n);
        assert(gs_plan_store::release(store,broker,h) == 0);
        assert(broker.retained == high_water && store.regions.len == region_high_water && store.slots.len == slot_high_water);
    }
    check(store,broker,b,70,5);
    assert(gs_plan_store::release(store,broker,b) == 0);
    // Owner generations may retire while inactive backing remains charged.
    assert(gs_memory::close(broker,first) == 0 && gs_memory::close(broker,second) == 0);
    let before_retire = broker.retained;
    assert(gs_plan_store::retire(store,broker,receipts) == 0 && gs_plan_store::retire(other,broker,other_receipts) == 0);
    assert(gs_plan_store::retire(store,broker,receipts) == 0 && broker.retained == before_retire && broker.retained > floors(broker));
    assert(gs_memory::runtime_live(broker) == 0 && broker.pending == 0);
    missing(store,broker,stale);
    }
    assert(gs_plan_store::finish_after_scope(receipts,broker) == 0 && gs_plan_store::finish_after_scope(other_receipts,broker) == 0);
    assert(gs_plan_store::finish_after_scope(receipts,broker) == 0 && broker.retained == floors(broker));
}
fn rollback_and_denial() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,7002,262144) == 0);
    var owner = gs_memory::open(broker,gs_memory::Limits { metadata: 65536, total: 65536 }).handle;
    var receipts = gs_plan_store::Receipts {};
    {
    var store = gs_plan_store::Store {}; assert(gs_plan_store::init(store,broker,owner,8003).status == 0);
    var held = install_local(store,broker,owner,41,2);
    var source = gs_relational::Plan {}; populate(source,90,17);
    let plan = gs_relational::view(source);
    let before = broker.retained; let live_before = gs_memory::runtime_live(broker);
    assert(gs_memory::set_runtime_limit(broker,before) == 0);
    let denied = gs_plan_store::install(store,broker,owner,plan);
    assert(denied.status == gs_memory::LIMIT && denied.required > denied.available);
    assert(broker.retained == before && broker.pending == 0 && gs_memory::runtime_live(broker) == live_before);
    assert(gs_memory::set_runtime_limit(broker,262144) == 0);
    var small = gs_work::Meter { remaining: 1 }; var pure = gs_work::Pure {};
    let exhausted = gs_plan_store::install_metered(store,broker,owner,plan,small,pure,gs_work::uninterrupted);
    assert(exhausted.status == gs_memory::LIMIT && broker.retained == before);
    var saw_success = false; var saw_cancelled = false;
    // A cancelled install keeps only paid partial tails, never shrinks backing
    // borrowed by another plan, and reuses that bounded cache on every retry.
    let initial_regions = store.regions.len; let initial_slots = store.slots.len;
    let requested = gs_plan_store::lane_lengths(plan);
    var cache_bound = before + gs_plan_store::SLOT_CHARGE + gs_plan_store::COUNT as u64 * gs_plan_store::REGION_CHARGE;
    for lane in gs_plan_store::COUNT {
        var capacity: u64 = 1; while capacity < requested[lane] as u64 { capacity *= 2; }
        cache_bound += capacity * gs_plan_store::UNITS[lane];
    }
    for stop in 1..1800 {
        let retained = broker.retained; let live = gs_memory::runtime_live(broker);
        var meter = gs_work::Meter { remaining: 100000, interval: 1 };
        var script = Script { stop: stop };
        let result = gs_plan_store::install_metered(store,broker,owner,plan,meter,script,poll);
        assert(result.cleanup_status == 0 && broker.pending == 0);
        if result.status == gs_work::CANCELLED {
            saw_cancelled = true;
            assert(script.polls == stop && broker.retained >= retained && gs_memory::runtime_live(broker) == live);
        } else {
            assert(result.status == 0); saw_success = true;
            check(store,broker,result.handle,90,17);
            var handle = result.handle; assert(gs_plan_store::release(store,broker,handle) == 0);
        }
        check(store,broker,held,41,2);
        assert(broker.retained <= cache_bound && store.regions.len <= initial_regions + gs_plan_store::COUNT && store.slots.len <= initial_slots + 1);
    }
    assert(saw_success && saw_cancelled);
    assert(gs_plan_store::release(store,broker,held) == 0);
    let before_retire = broker.retained;
    assert(gs_plan_store::retire(store,broker,receipts) == 0 && broker.retained == before_retire);
    }
    assert(gs_plan_store::finish_after_scope(receipts,broker) == 0 && broker.retained == floors(broker));
    assert(gs_memory::close(broker,owner) == 0);
}
fn transfer_without_runtime_headroom() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,7003,262144) == 0);
    var old_owner = gs_memory::open(broker,gs_memory::Limits { metadata: 65536, total: 65536 }).handle;
    var new_owner = gs_memory::open(broker,gs_memory::Limits { metadata: 65536, total: 65536 }).handle;
    var receipts = gs_plan_store::Receipts {};
    {
    var store = gs_plan_store::Store {}; assert(gs_plan_store::init(store,broker,old_owner,8004).status == 0);
    var h = install_local(store,broker,old_owner,8,17); let stale = h;
    assert(gs_plan_store::release(store,broker,h) == 0);
    assert(gs_memory::close(broker,old_owner) == 0);
    let retained = broker.retained;
    assert(gs_memory::set_runtime_limit(broker,retained) == 0);
    h = install_local(store,broker,new_owner,80,17);
    check(store,broker,h,80,17); missing(store,broker,stale);
    assert(broker.retained == retained);
    assert(gs_plan_store::release(store,broker,h) == 0);
    assert(gs_memory::close(broker,new_owner) == 0);
    let before_retire = broker.retained;
    assert(gs_plan_store::retire(store,broker,receipts) == 0 && broker.retained == before_retire);
    }
    assert(gs_plan_store::finish_after_scope(receipts,broker) == 0 && broker.retained == floors(broker));
    assert(gs_memory::runtime_live(broker) == 0);
}
fn main() {
    ownership_and_reuse(); rollback_and_denial(); transfer_without_runtime_headroom();
    print("typed plan store: ownership, execution, reuse, stale handles, admission and cancellation passed");
}
