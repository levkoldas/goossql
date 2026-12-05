import os;
import goossql from "../../src";
import goossql.query_execute;
import goossql.plan_store;
namespace gs_query_execute_fixture;

const NO_VALUES: gs_value::Value[0] = [];
// Match the embedded program lifetime: prepared bytecode, execution storage,
// and borrowed value arenas share program-lifetime roots, not compiler scratch.
var engine_broker = gs_memory::Broker {};
var engine_slab = gs_slab::Pool {};
var engine_rows = gs_query_rows::Pool {};
var engine_hashes = gs_query_join::HashIndex {};
var engine_sorts = gs_query_sort::Cursor {};
var engine_executions = gs_query_execute::Pool {};
var engine_accounting = gs_query_execute::Accounting {};
var engine_runs = gs_temporary::RunPool {};
var engine_run_accounting = gs_temporary::RunAccounting {};
var engine_plans = gs_plan_store::Store {};
var engine_json: gs_json::Budget? = null;
var engine_metadata = gs_memory::Handle {};
var engine_native_owner = gs_memory::Handle {};
var engine_parameters: gs_value::Value[1] = [gs_value::Value {};1];
var engine_views: gs_relational::View[>..] = [];
var engine_invocation: u64 = 0;
fn ensure_engine() {
    if engine_broker.identity != 0 { return; }
    assert(gs_memory::init(engine_broker,7301,0) == 0);
    engine_metadata = gs_memory::open(engine_broker,gs_memory::Limits {}).handle;
    engine_native_owner = gs_memory::open(engine_broker,gs_memory::Limits {}).handle;
    assert(engine_metadata.broker != 0 && engine_native_owner.broker != 0);
    assert(gs_slab::init(engine_slab,engine_broker,7302) == 0);
    assert(gs_plan_store::init(engine_plans,engine_broker,engine_metadata,7306).status == 0);
    assert(gs_query_execute::init_pool(engine_executions,engine_accounting,engine_broker,engine_metadata,7305) == 0);
    assert(gs_temporary::init_pool(engine_runs,engine_run_accounting,engine_broker,engine_metadata,7307) == 0);
}
fn next_identity() -> gs_query_execute::Identity {
    engine_invocation += 1; return gs_query_execute::Identity { 7304,engine_invocation };
}
struct Table {
    start: i64 = 0, count: i64 = 0, columns: i64 = 0,
    descriptors: gs_value::Type[16] = [gs_value::Type {};16]
}
struct Cursor {
    active: bool = false, identity: gs_query_execute::Identity = gs_query_execute::Identity {},
    table: i64 = 0, row: i64 = 0, columns: i64 = 0, selected: i64[16] = [0;16],
    bounded: bool = false, key_null: bool = false, key: i64 = 0
}
root struct Sources {
    tables: Table[>..] = [], offsets: i64[>..] = [], lengths: i64[>..] = [], bytes: u8[>..] = [],
    ids: i64[>..] = [], parameter_integer: i64 = 0, parameter_null: bool = false,
    cursors: Cursor[16] = [Cursor {};16], next: i64 = 0,
    opens: i64 = 0, closes: i64 = 0, advanced: i64 = 0, calls: i64 = 0, retries: i64 = 0,
    fail_after: i64 = -1, close_status: i32 = 0, cancelled: bool = false, cancel_after: i64 = -1
}
fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn missing() -> gs_value::Value { return gs_value::Value {}; }
fn table(s: Sources&, values: const gs_value::Value[:], columns: i64) -> u64 {
    assert(columns > 0 && columns <= 16 && values.len % columns == 0);
    let start = s.offsets.len; var buffer: u8[65536] = [0;65536];
    for row in values.len / columns {
        let input = values[row * columns..(row + 1) * columns]; let size = gs_value::row_size(input);
        assert(size.status == 0 && size.bytes <= buffer.len && gs_value::encode_row(input,buffer[..size.bytes]) == 0);
        s.offsets.push(s.bytes.len); s.lengths.push(size.bytes);
        for byte in buffer[..size.bytes] { s.bytes.push(byte); }
    }
    var entry = Table { start: start, count: values.len / columns, columns: columns };
    if values.len != 0 { for i in columns { entry.descriptors[i] = values[i].descriptor; } }
    s.tables.push(entry); return s.tables.len as u64;
}
fn poll(s: Sources&) -> i32 {
    return if s.cancelled || (s.cancel_after >= 0 && s.advanced >= s.cancel_after) { gs_work::CANCELLED } else { 0 };
}
fn open<F>(s: Sources&, identity: gs_query_execute::Identity, node_id: i64, node: gs_relational::Node,
           source: gs_relational::Source, arguments: const gs_value::Value[:], meter: gs_work::Meter&) -> gs_query_execute::Opened {
    if !gs_work::poll(meter,s,F) { return gs_query_execute::Opened { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
    assert(source.object_id > 0 && source.object_id <= s.tables.len as u64 && s.next < s.cursors.len);
    assert(arguments.len == (if source.index_id == 0 { 0 } else { 1 }));
    let slot = s.next; s.next += 1; s.opens += 1;
    s.cursors[slot] = Cursor { active: true, identity: identity, table: source.object_id as i64 - 1, columns: node.required.count };
    if source.index_id != 0 {
        assert(arguments[0].descriptor.tag == gs_value::BIGINT);
        s.cursors[slot].bounded = true; s.cursors[slot].key_null = arguments[0].is_null; s.cursors[slot].key = arguments[0].integer;
    }
    for i in node.required.count {
        var column: i64 = 0;
        while column < source.fields.count && s.ids[source.fields.start + column] != s.ids[node.required.start + i] { column += 1; }
        assert(column < source.fields.count); s.cursors[slot].selected[i] = column;
    }
    return gs_query_execute::Opened { cursor: (slot + 1) as u64 };
}
fn next<F>(s: Sources&, identity: gs_query_execute::Identity, cursor: u64, output: u8[:], meter: gs_work::Meter&,
    demand: gs_query_execute::Demand) -> gs_query_execute::Pulled {
    assert(demand.rows != 0 && demand.discard <= demand.rows);
    let slot = cursor as i64 - 1; assert(slot >= 0 && slot < s.next && s.cursors[slot].active);
    assert(s.cursors[slot].identity.runtime == identity.runtime && s.cursors[slot].identity.invocation == identity.invocation);
    if !gs_work::poll(meter,s,F) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
    if s.fail_after >= 0 && s.advanced == s.fail_after { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: 1012 } }; }
    let table = s.tables[s.cursors[slot].table]; var position = s.cursors[slot].row;
    while position < table.count {
        if !gs_work::spend(meter,s,1,F) { return gs_query_execute::Pulled { diagnostic: gs_query_execute::Diagnostic { status: meter.status } }; }
        let row = table.start + position; let bytes = s.bytes[s.offsets[row]..s.offsets[row] + s.lengths[row]];
        let directory = gs_value::validate_directory(bytes); assert(directory.status == 0);
        if s.cursors[slot].bounded {
            let key = gs_value::decode_field(bytes,directory,0,table.descriptors[0]); assert(key.status == 0);
            if key.value.is_null != s.cursors[slot].key_null || (!key.value.is_null && key.value.integer != s.cursors[slot].key) {
                position += 1; s.cursors[slot].row = position; continue;
            }
        }
        var values: gs_value::Value[16] = [gs_value::Value {};16];
        for i in s.cursors[slot].columns {
            let value = gs_value::decode_field(bytes,directory,s.cursors[slot].selected[i],table.descriptors[s.cursors[slot].selected[i]]); assert(value.status == 0);
            values[i] = gs_value::Value { descriptor: value.value.descriptor, is_null: value.value.is_null, integer: value.value.integer,
                real: value.value.real, bytes: value.value.bytes };
        }
        let selected = values[..s.cursors[slot].columns]; let size = gs_value::row_size(selected); assert(size.status == 0);
        if size.bytes > output.len { s.retries += 1; return gs_query_execute::Pulled { required: size.bytes }; }
        assert(gs_value::encode_row_metered(selected,output[..size.bytes],meter,s,F) == 0);
        s.cursors[slot].row = position + 1; s.advanced += 1;
        return gs_query_execute::Pulled { bytes: size.bytes, required: size.bytes };
    }
    return gs_query_execute::Pulled { done: true };
}
fn close(s: Sources&, identity: gs_query_execute::Identity, cursor: u64, primary: gs_query_execute::Diagnostic) -> gs_query_execute::Diagnostic {
    let slot = cursor as i64 - 1; assert(s.cursors[slot].active);
    assert(s.cursors[slot].identity.runtime == identity.runtime && s.cursors[slot].identity.invocation == identity.invocation);
    s.cursors[slot].active = false; s.closes += 1;
    return gs_query_execute::retain(primary,gs_query_execute::Diagnostic { status: s.close_status });
}
fn call<F>(s: Sources&, identity: gs_query_execute::Identity, registry: u64, function: u64,
           arguments: const gs_value::Value[:], descriptor: gs_value::Type, arena: u8[:], meter: gs_work::Meter&) -> gs_expression::InputResult {
    if !gs_work::poll(meter,s,F) { return gs_expression::InputResult { status: meter.status }; }
    assert(registry == 1 && function == 1 && arguments.len == 1 && descriptor.tag == gs_value::BIGINT);
    s.calls += 1; return gs_expression::InputResult { value: arguments[0] };
}
fn field(p: gs_relational::Plan&, descriptor: gs_value::Type = gs_value::Type {}) -> i64 {
    let id = p.fields.len; let operand = p.operands.len;
    p.fields.push(gs_relational::Field { descriptor: descriptor, operand: operand });
    p.operands.push(gs_relational::Operand { kind: gs_relational::COLUMN_INPUT, source: id, descriptor: descriptor }); return id;
}
fn fields(p: gs_relational::Plan&, ids: const i64[:]) -> gs_relational::Span {
    let start = p.ids.len; for id in ids { p.ids.push(id); } return gs_relational::Span { start, ids.len };
}
fn constant(p: gs_relational::Plan&, value: gs_value::Value) -> i64 {
    let id = p.expressions.len; let instructions = p.instructions.len; let registers = p.register_types.len; let constants = p.constants.len;
    p.constants.push(gs_relational::Constant { descriptor: value.descriptor, is_null: value.is_null, integer: value.integer, real: value.real });
    p.register_types.push(value.descriptor);
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: value.descriptor, destination: 0, index: 0 });
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: value.descriptor, a: 0 });
    p.expressions.push(gs_relational::Expression { instructions: gs_relational::Span { instructions,2 }, registers: gs_relational::Span { registers,1 },
        constants: gs_relational::Span { constants,1 }, descriptor: value.descriptor }); return id;
}
fn input(p: gs_relational::Plan&, id: i64) -> i64 {
    let expression = p.expressions.len; let instructions = p.instructions.len; let registers = p.register_types.len;
    let operands = fields(p,[p.fields[id].operand]); p.register_types.push(p.fields[id].descriptor);
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, descriptor: p.fields[id].descriptor, destination: 0, index: 0 });
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: p.fields[id].descriptor, a: 0 });
    p.expressions.push(gs_relational::Expression { instructions: gs_relational::Span { instructions,2 }, registers: gs_relational::Span { registers,1 },
        inputs: operands, descriptor: p.fields[id].descriptor }); return expression;
}
fn comparison(p: gs_relational::Plan&, a: i64, z: i64, opcode: u16, negate: bool = false) -> i64 {
    let expression = p.expressions.len; let instructions = p.instructions.len; let registers = p.register_types.len;
    let operands = fields(p,[p.fields[a].operand,p.fields[z].operand]);
    p.register_types.push(p.fields[a].descriptor); p.register_types.push(p.fields[z].descriptor); p.register_types.push(gs_expression::boolean_type());
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, descriptor: p.fields[a].descriptor, destination: 0, index: 0 });
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, descriptor: p.fields[z].descriptor, destination: 1, index: 1 });
    p.instructions.push(gs_expression::Instruction { opcode: opcode, descriptor: gs_expression::boolean_type(), destination: 2, a: 0, b: 1 });
    if negate { p.instructions.push(gs_expression::Instruction { opcode: gs_expression::BOOLEAN_NOT, descriptor: gs_expression::boolean_type(), destination: 2, a: 2 }); }
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: gs_expression::boolean_type(), a: 2 });
    p.expressions.push(gs_relational::Expression { instructions: gs_relational::Span { instructions,if negate { 5 } else { 4 } }, registers: gs_relational::Span { registers,3 },
        inputs: operands, descriptor: gs_expression::boolean_type() }); return expression;
}
fn scan(p: gs_relational::Plan&, object: u64, ids: const i64[:]) -> i64 {
    let columns = fields(p,ids); let source = p.sources.len; let node = p.nodes.len;
    p.sources.push(gs_relational::Source { object_id: object, fields: columns });
    p.nodes.push(gs_relational::Node { kind: gs_relational::SCAN, spec: source, fields: columns, required: columns }); return node;
}
fn execute(p: gs_relational::Plan&, sources: Sources&, expected: const gs_value::Value[:], columns: i64, error: i32 = 0,
           reference: bool = false, expected_rows: i64 = -1, repeat: bool = false, expected_subcode: u32 = 0,
           options: gs_query_execute::Options = gs_query_execute::Options {}) {
    ensure_engine(); let b .= engine_broker;
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle; assert(owner.broker != 0);
    let slab .= engine_slab; let rows .= engine_rows; let accounting .= engine_accounting;
    let hashes .= engine_hashes; let sorts .= engine_sorts; let executions .= engine_executions;
    var tracker = gs_native_budget::Tracker {}; var quota = gs_temporary::Quota {};
    var run_lease = gs_temporary::allocate_run(engine_runs,engine_run_accounting,b,owner); assert(run_lease.status == 0);
    let run: gs_temporary::Run& = engine_runs.runs[run_lease.handle.index];
    assert(gs_temporary::init_quota(b,owner,quota,7303,0) == 0);
    let json .= engine_json; let clock = gs_builtin::StatementClock {};
    var meter = gs_work::unlimited(); var io = gs_native::IOBudget {}; let calls = io.calls_left;
    let compiled = gs_relational::view(p);
    var installed = gs_plan_store::install(engine_plans,b,owner,compiled); assert(installed.status == 0);
    sources.ids.clear(); for id in p.ids { sources.ids.push(id); }
    var leased = gs_query_execute::allocate_runtime(executions,accounting,b,owner); assert(leased.status == 0);
    while engine_views.len <= leased.handle.index { engine_views.push(gs_plan_store::empty(engine_plans)); }
    assert(gs_plan_store::view(engine_plans,b,installed.handle,engine_views[leased.handle.index]) == 0);
    let plan: const gs_relational::View& = engine_views[leased.handle.index];
    let runtime: gs_query_execute::Runtime& = executions.contexts[leased.handle.index];
    var configured = options; configured.reference = reference;
    assert(gs_query_execute::initialize(b,accounting,runtime,owner,next_identity(),configured,plan) == 0);
    var position: i64 = 0; var returned: i64 = 0;
    assert(p.parameters.len <= 1);
    engine_parameters[0] = gs_value::Value { is_null: sources.parameter_null, integer: sources.parameter_integer };
    let parameters: const gs_value::Value[:] = engine_parameters[..p.parameters.len];
    for iteration in (if repeat { 2 } else { 1 }) {
        if iteration != 0 {
            assert(gs_query_execute::reset(b,runtime,next_identity()) == 0);
            meter = gs_work::unlimited(); position = 0; returned = 0;
        }
    loop {
        let row = gs_query_execute::step(b,accounting,slab,tracker,run,quota,rows,hashes,sorts,runtime,plan,parameters[..p.parameters.len],json,clock,meter,sources,io,open,next,close,call,poll);
        if row.diagnostic.status != 0 {
            if row.diagnostic.status != error || row.diagnostic.subcode != expected_subcode || position != expected.len {
                print("executor diagnostic: actual=",row.diagnostic.status," expected=",error,
                    " subcode=",row.diagnostic.subcode," expected_subcode=",expected_subcode,
                    " position=",position," expected_values=",expected.len," root_kind=",p.nodes[p.root].kind);
            }
            assert(row.diagnostic.status == error && row.diagnostic.subcode == expected_subcode && position == expected.len);
            if sources.close_status != 0 && error != sources.close_status { assert(row.diagnostic.secondary == sources.close_status); }
            if sources.close_status == 0 { assert(row.diagnostic.secondary == 0); }
            break;
        }
        assert(row.diagnostic.subcode == 0 && row.diagnostic.secondary == 0);
        if row.done { assert(error == 0 && position == expected.len && (expected_rows < 0 || expected_rows == returned)); break; }
        returned += 1;
        let directory = gs_value::validate_directory(row.bytes); assert(directory.status == 0 && directory.fields == columns);
        for column in columns {
            assert(position < expected.len); let want = expected[position]; position += 1;
            let value = gs_value::decode_field(row.bytes,directory,column,want.descriptor);
            if value.status != 0 {
                print("executor field decode: status=",value.status," root_kind=",p.nodes[p.root].kind,
                    " row=",returned," column=",column," position=",position," tag=",want.descriptor.tag);
            }
            assert(value.status == 0 && value.value.is_null == want.is_null);
            if !want.is_null {
                if value.value.integer != want.integer || value.value.real != want.real || value.value.bytes != want.bytes {
                    print("executor field mismatch: root_kind=",p.nodes[p.root].kind," row=",returned," column=",column,
                        " position=",position," actual_integer=",value.value.integer," expected_integer=",want.integer,
                        " actual_real=",value.value.real," expected_real=",want.real,
                        " actual_bytes=",value.value.bytes," expected_bytes=",want.bytes);
                }
                assert(value.value.integer == want.integer && value.value.real == want.real && value.value.bytes == want.bytes);
            }
        }
    }
    }
    assert(sources.opens == sources.closes && !run.active && quota.used == 0 && io.calls_left == calls);
    assert(gs_query_execute::release_runtime(executions,b,leased.handle) == 0);
    assert(gs_plan_store::release(engine_plans,b,installed.handle) == 0);
    assert(gs_temporary::release_run(engine_runs,b,run_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,quota) == 0);
    assert(gs_memory::live_total(b.accounts[owner.index]) == 0 && gs_memory::close(b,owner) == 0);
}
fn joins() {
    for kind in gs_relational::INNER..gs_relational::CROSS + 1 {
        var sources = Sources {}; let a = table(sources,[integer(1),integer(1),integer(3),missing()],1);
        let z = table(sources,[integer(1),integer(1),integer(2),missing()],1);
        var p = gs_relational::Plan {}; let af = field(p); let zf = field(p); let l = scan(p,a,[af]); let r = scan(p,z,[zf]);
        let predicate = comparison(p,af,zf,gs_expression::EQUAL); let output = fields(p,[af,zf]);
        p.joins.push(gs_relational::Join { kind: kind as u8, predicate: if kind == gs_relational::CROSS { -1 } else { predicate },
            access_path: gs_relational::HASH, left_keys: fields(p,[af]), right_keys: fields(p,[zf]) });
        if kind == gs_relational::CROSS { p.joins[0].left_keys = gs_relational::Span {}; p.joins[0].right_keys = gs_relational::Span {}; }
        p.nodes.push(gs_relational::Node { kind: gs_relational::JOIN, left: l, right: r, spec: 0, fields: output, required: output }); p.root = 2;
        var expected: gs_value::Value[>..] = [];
        if kind == gs_relational::CROSS {
            let av = [integer(1),integer(1),integer(3),missing()]; let zv = [integer(1),integer(1),integer(2),missing()];
            for left in av { for right in zv { expected.push(left); expected.push(right); } }
        } else {
            for i in 4 { expected.push(integer(1)); expected.push(integer(1)); }
            if kind == gs_relational::LEFT || kind == gs_relational::FULL { expected.push(integer(3)); expected.push(missing()); expected.push(missing()); expected.push(missing()); }
            if kind == gs_relational::RIGHT || kind == gs_relational::FULL { expected.push(missing()); expected.push(integer(2)); expected.push(missing()); expected.push(missing()); }
        }
        execute(p,sources,expected,2);
    }
}
fn sets() {
    for kind in gs_relational::UNION_ALL..gs_relational::EXCEPT + 1 {
        var sources = Sources {}; let a = table(sources,[missing(),missing(),integer(1),integer(1),integer(2)],1);
        let z = table(sources,[missing(),integer(1),integer(3),integer(3)],1);
        var p = gs_relational::Plan {}; let af = field(p); let zf = field(p); let out = field(p);
        let l = scan(p,a,[af]); let r = scan(p,z,[zf]); let output = fields(p,[out]);
        p.sets.push(gs_relational::SetOperation { kind: kind as u8 });
        p.nodes.push(gs_relational::Node { kind: gs_relational::SET, left: l, right: r, spec: 0, fields: output, required: output }); p.root = 2;
        if kind == gs_relational::UNION_ALL { execute(p,sources,[missing(),missing(),integer(1),integer(1),integer(2),missing(),integer(1),integer(3),integer(3)],1); }
        else if kind == gs_relational::UNION_DISTINCT { execute(p,sources,[missing(),integer(1),integer(2),integer(3)],1); }
        else if kind == gs_relational::INTERSECT { execute(p,sources,[missing(),integer(1)],1); }
        else { execute(p,sources,[integer(2)],1); }
    }
}
fn groups() {
    for empty in 2 {
        var sources = Sources {}; let all = [integer(9223372036854775807),integer(1),integer(-1)];
        let object = table(sources,if empty == 0 { all[..] } else { all[..0] },1);
        var p = gs_relational::Plan {}; let source = field(p); let count = field(p); let sum = field(p); let l = scan(p,object,[source]);
        let argument = input(p,source); let output = fields(p,[count,sum]);
        p.aggregates.push(gs_relational::Aggregate { kind: gs_aggregate::COUNT, argument: argument, output: count });
        p.aggregates.push(gs_relational::Aggregate { kind: gs_aggregate::SUM, argument: argument, output: sum });
        p.groups.push(gs_relational::Group { aggregates: fields(p,[0,1]) });
        p.nodes.push(gs_relational::Node { kind: gs_relational::GROUP, left: l, spec: 0, fields: output, required: output }); p.root = 1;
        if empty == 0 { execute(p,sources,[integer(3),integer(9223372036854775807)],2); }
        else { execute(p,sources,[integer(0),missing()],2); }
    }
}
fn distinct_aggregates() {
    for reference in 2 {
        let descriptor = gs_value::Type { tag: gs_value::DOUBLE };
        var sources = Sources {}; let object = table(sources,[
            gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0e16 },
            gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0 },
            gs_value::Value { descriptor: descriptor, is_null: false, real: -1.0e16 },
            gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0 },
            gs_value::Value { descriptor: descriptor, is_null: false, real: 2.0 },
            gs_value::Value { descriptor: descriptor }],1);
        var p = gs_relational::Plan {}; let source = field(p,descriptor); let child = scan(p,object,[source]); let argument = input(p,source);
        let count = field(p); let sum = field(p,descriptor); let average = field(p,descriptor); let minimum = field(p,descriptor); let maximum = field(p,descriptor);
        p.aggregates.push(gs_relational::Aggregate { kind: gs_aggregate::COUNT, argument: argument, distinct: true, output: count });
        p.aggregates.push(gs_relational::Aggregate { kind: gs_aggregate::SUM, argument: argument, distinct: true, descriptor: descriptor, output: sum });
        p.aggregates.push(gs_relational::Aggregate { kind: gs_aggregate::AVG, argument: argument, distinct: true, descriptor: descriptor, output: average });
        p.aggregates.push(gs_relational::Aggregate { kind: gs_aggregate::MIN, argument: argument, distinct: true, descriptor: descriptor, output: minimum });
        p.aggregates.push(gs_relational::Aggregate { kind: gs_aggregate::MAX, argument: argument, distinct: true, descriptor: descriptor, output: maximum });
        p.groups.push(gs_relational::Group { aggregates: fields(p,[0,1,2,3,4]) }); let output = fields(p,[count,sum,average,minimum,maximum]);
        p.nodes.push(gs_relational::Node { kind: gs_relational::GROUP, left: child, spec: 0, fields: output, required: output }); p.root = 1;
        execute(p,sources,[integer(4),gs_value::Value { descriptor: descriptor, is_null: false, real: 3.0 },
            gs_value::Value { descriptor: descriptor, is_null: false, real: 0.75 },
            gs_value::Value { descriptor: descriptor, is_null: false, real: -1.0e16 },
            gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0e16 }],5,0,reference != 0);
    }
}
fn sorted_limit() {
    var sources = Sources {}; let object = table(sources,[integer(4),integer(1),integer(3),integer(2)],1);
    var p = gs_relational::Plan {}; let id = field(p); let l = scan(p,object,[id]); let key = input(p,id); let output = p.nodes[l].fields;
    p.order_terms.push(gs_relational::OrderTerm { expression: key }); p.sorts.push(gs_relational::Sort { terms: gs_relational::Span { 0,1 } });
    p.nodes.push(gs_relational::Node { kind: gs_relational::SORT, left: l, spec: 0, fields: output, required: output });
    let count = constant(p,integer(2)); let offset = constant(p,integer(1)); p.limits.push(gs_relational::Limit { limit: count, offset: offset });
    p.nodes.push(gs_relational::Node { kind: gs_relational::LIMIT, left: 1, spec: 0, fields: output, required: output }); p.root = 2;
    execute(p,sources,[integer(2),integer(3)],1);
}
fn streaming_limit() {
    var sources = Sources {}; let object = table(sources,[integer(1),integer(2),integer(3)],1);
    var p = gs_relational::Plan {}; let id = field(p); let l = scan(p,object,[id]); let output = p.nodes[l].fields;
    let count = constant(p,integer(1)); p.limits.push(gs_relational::Limit { limit: count });
    p.nodes.push(gs_relational::Node { kind: gs_relational::LIMIT, left: l, spec: 0, fields: output, required: output }); p.root = 1;
    execute(p,sources,[integer(1)],1); assert(sources.advanced == 1 && sources.opens == 1 && sources.closes == 1);
}
fn unary_row_shape() {
    let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let empty = gs_value::Value { descriptor: text, is_null: false };
    let word = gs_value::Value { descriptor: text, is_null: false, bytes: "café" };
    let absent = gs_value::Value { descriptor: text };
    let no_values: gs_value::Value[0] = [];
    for reference in 2 { for shape in 4 {
        var sources = Sources {};
        let object = table(sources,[integer(1),word,integer(2),empty,integer(3),absent,integer(4),word],2);
        var p = gs_relational::Plan {}; let id = field(p); let label = field(p,text);
        let source = scan(p,object,[id,label]);
        let source_fields = p.nodes[source].fields;
        // Same length is insufficient: a parent can reorder, drop, or need
        // no columns. Use a separate span for the equivalent layout as well.
        let output = if shape == 0 { fields(p,[id,label]) } else if shape == 1 { fields(p,[label,id]) }
            else if shape == 2 { fields(p,[label]) } else { fields(p,[]) };
        let truth = constant(p,gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false, integer: 1 });
        p.nodes.push(gs_relational::Node { kind: gs_relational::FILTER, left: source, spec: truth,
            fields: source_fields, required: source_fields });
        let count = constant(p,integer(2)); let offset = constant(p,integer(1));
        p.limits.push(gs_relational::Limit { limit: count, offset: offset });
        p.nodes.push(gs_relational::Node { kind: gs_relational::LIMIT, left: 1, spec: 0, fields: output, required: output });
        p.root = 2;
        if shape == 0 { execute(p,sources,[integer(2),empty,integer(3),absent],2,0,reference != 0,2,true); }
        else if shape == 1 { execute(p,sources,[empty,integer(2),absent,integer(3)],2,0,reference != 0,2,true); }
        else if shape == 2 { execute(p,sources,[empty,absent],1,0,reference != 0,2,true); }
        else { execute(p,sources,no_values,0,0,reference != 0,2,true); }
        assert(sources.advanced == 6 && sources.opens == 2 && sources.closes == 2);
    } }
}
fn streaming_join_limit() {
    for reference in 2 { for kind in gs_relational::INNER..gs_relational::CROSS + 1 {
        var sources = Sources {}; let a = table(sources,[integer(1),integer(2)],1);
        let z = table(sources,[integer(1),integer(2),integer(3)],1); sources.fail_after = 2;
        var p = gs_relational::Plan {}; let af = field(p); let zf = field(p); let l = scan(p,a,[af]); let r = scan(p,z,[zf]);
        let predicate = comparison(p,af,zf,gs_expression::EQUAL); let output = fields(p,[af,zf]);
        p.joins.push(gs_relational::Join { kind: kind as u8, predicate: if kind == gs_relational::CROSS { -1 } else { predicate } });
        if kind != gs_relational::CROSS { p.joins[0].left_keys = fields(p,[af]); p.joins[0].right_keys = fields(p,[zf]); }
        p.nodes.push(gs_relational::Node { kind: gs_relational::JOIN, left: l, right: r, spec: 0, fields: output, required: output });
        let count = constant(p,integer(1)); p.limits.push(gs_relational::Limit { limit: count });
        p.nodes.push(gs_relational::Node { kind: gs_relational::LIMIT, left: 2, spec: 0, fields: output, required: output }); p.root = 3;
        execute(p,sources,[integer(1),integer(1)],2,0,reference != 0);
        assert(sources.advanced == 2 && sources.opens == 2 && sources.closes == 2);
    } }
}
fn normalized_join_keys() {
    for reference in 2 {
        var sources = Sources {}; let a = table(sources,[missing(),integer(1),integer(1)],1);
        let z = table(sources,[missing(),missing(),integer(1)],1);
        var p = gs_relational::Plan {}; let af = field(p); let zf = field(p); let l = scan(p,a,[af]); let r = scan(p,z,[zf]);
        let predicate = comparison(p,af,zf,gs_expression::IS_DISTINCT,true); let output = fields(p,[af,zf]);
        p.joins.push(gs_relational::Join { predicate: predicate, access_path: gs_relational::HASH, left_keys: fields(p,[af]), right_keys: fields(p,[zf]), null_safe: true });
        p.nodes.push(gs_relational::Node { kind: gs_relational::JOIN, left: l, right: r, spec: 0, fields: output, required: output }); p.root = 2;
        execute(p,sources,[missing(),missing(),missing(),missing(),integer(1),integer(1),integer(1),integer(1)],2,0,reference != 0);
    }
    let descriptor = gs_value::Type { tag: gs_value::DOUBLE };
    let one = gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0 };
    var sources = Sources {}; let a = table(sources,[integer(0),integer(1),integer(9007199254740993),integer(9223372036854775807)],1);
    let z = table(sources,[one,gs_value::Value { descriptor: descriptor, is_null: false, real: 9007199254740992.0 },
        gs_value::Value { descriptor: descriptor, is_null: false, real: 9223372036854775808.0 }],1);
    var p = gs_relational::Plan {}; let af = field(p); let zf = field(p,descriptor); let l = scan(p,a,[af]); let r = scan(p,z,[zf]);
    let predicate = comparison(p,af,zf,gs_expression::EQUAL); let output = fields(p,[af,zf]);
    p.joins.push(gs_relational::Join { predicate: predicate, access_path: gs_relational::HASH, left_keys: fields(p,[af]), right_keys: fields(p,[zf]) });
    p.nodes.push(gs_relational::Node { kind: gs_relational::JOIN, left: l, right: r, spec: 0, fields: output, required: output }); p.root = 2;
    // Numeric families require explicit casts; this hand-built mixed-family
    // predicate must fail rather than compare BIGINT through lossy DOUBLE.
    execute(p,sources,NO_VALUES,2,gs_value::TYPE);
}
fn failures() {
    var sources = Sources {}; let object = table(sources,[integer(1),integer(2)],1); sources.fail_after = 1; sources.close_status = 1013;
    var p = gs_relational::Plan {}; let id = field(p); p.root = scan(p,object,[id]); execute(p,sources,[integer(1)],1,1012);
    assert(sources.opens == 1 && sources.closes == 1);
}
fn projection(p: gs_relational::Plan&, child: i64, expressions: const i64[:], outputs: const i64[:]) -> i64 {
    let spec = p.projections.len; let items = fields(p,expressions); let columns = fields(p,outputs); let node = p.nodes.len;
    p.projections.push(gs_relational::Projection { expressions: items });
    p.nodes.push(gs_relational::Node { kind: gs_relational::PROJECT, left: child, spec: spec, fields: columns, required: columns }); return node;
}
fn unary_constant(p: gs_relational::Plan&, source: i64, number: i64, opcode: u16, descriptor: gs_value::Type) -> i64 {
    let id = p.expressions.len; let instructions = p.instructions.len; let registers = p.register_types.len; let constants = p.constants.len;
    let operands = fields(p,[p.fields[source].operand]);
    p.constants.push(gs_relational::Constant { is_null: false, integer: number });
    p.register_types.push(gs_value::Type {}); p.register_types.push(gs_value::Type {}); p.register_types.push(descriptor);
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, destination: 0, index: 0 });
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 1, index: 0 });
    p.instructions.push(gs_expression::Instruction { opcode: opcode, descriptor: descriptor, destination: 2, a: 0, b: 1 });
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: descriptor, a: 2 });
    p.expressions.push(gs_relational::Expression { instructions: gs_relational::Span { instructions,4 }, registers: gs_relational::Span { registers,3 },
        constants: gs_relational::Span { constants,1 }, inputs: operands, descriptor: descriptor }); return id;
}
fn deferred(p: gs_relational::Plan&, kind: u8, source: i64, descriptor: gs_value::Type) -> i64 {
    let operand = p.operands.len; p.operands.push(gs_relational::Operand { kind: kind, source: source, descriptor: descriptor });
    let id = p.expressions.len; let instructions = p.instructions.len; let registers = p.register_types.len;
    let operands = fields(p,[operand]); p.register_types.push(descriptor);
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, descriptor: descriptor, destination: 0, index: 0 });
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::RETURN, descriptor: descriptor, a: 0 });
    p.expressions.push(gs_relational::Expression { instructions: gs_relational::Span { instructions,2 }, registers: gs_relational::Span { registers,1 },
        inputs: operands, descriptor: descriptor }); return id;
}
fn residual_outer() {
    for kind in gs_relational::LEFT..gs_relational::FULL + 1 {
        var sources = Sources {}; let a = table(sources,[integer(1),integer(1)],1); let z = table(sources,[integer(1),integer(1)],1);
        var p = gs_relational::Plan {}; let af = field(p); let zf = field(p); let l = scan(p,a,[af]); let r = scan(p,z,[zf]);
        let predicate = comparison(p,af,zf,gs_expression::LESS); let output = fields(p,[af,zf]);
        p.joins.push(gs_relational::Join { kind: kind as u8, predicate: predicate, access_path: gs_relational::HASH, left_keys: fields(p,[af]), right_keys: fields(p,[zf]) });
        p.nodes.push(gs_relational::Node { kind: gs_relational::JOIN, left: l, right: r, spec: 0, fields: output, required: output }); p.root = 2;
        if kind == gs_relational::LEFT { execute(p,sources,[integer(1),missing(),integer(1),missing()],2); }
        else if kind == gs_relational::RIGHT { execute(p,sources,[missing(),integer(1),missing(),integer(1)],2); }
        else { execute(p,sources,[integer(1),missing(),integer(1),missing(),missing(),integer(1),missing(),integer(1)],2); }
    }
}
fn null_groups() {
    var sources = Sources {}; let object = table(sources,[missing(),missing(),missing(),integer(3),integer(1),integer(4),integer(1),integer(4),integer(2),missing()],2);
    var p = gs_relational::Plan {}; let k = field(p); let v = field(p); let output_key = field(p); let count = field(p); let sum = field(p);
    let child = scan(p,object,[k,v]); let key = input(p,k); let value = input(p,v); let output = fields(p,[output_key,count,sum]);
    p.aggregates.push(gs_relational::Aggregate { kind: gs_aggregate::COUNT, argument: value, distinct: true, output: count });
    p.aggregates.push(gs_relational::Aggregate { kind: gs_aggregate::SUM, argument: value, distinct: true, output: sum });
    p.groups.push(gs_relational::Group { keys: fields(p,[key]), key_fields: fields(p,[output_key]), aggregates: fields(p,[0,1]) });
    p.nodes.push(gs_relational::Node { kind: gs_relational::GROUP, left: child, spec: 0, fields: output, required: output }); p.root = 1;
    execute(p,sources,[missing(),integer(1),integer(3),integer(1),integer(1),integer(4),integer(2),integer(0),missing()],3);
}
fn windows() {
    var sources = Sources {}; let object = table(sources,[integer(3),integer(1),integer(1)],1);
    var p = gs_relational::Plan {}; let value = field(p); let rownumber = field(p); let rank = field(p); let dense = field(p); let sum = field(p); let lag = field(p);
    let child = scan(p,object,[value]); let argument = input(p,value); let output = fields(p,[value,rownumber,rank,dense,sum,lag]);
    p.order_terms.push(gs_relational::OrderTerm { expression: argument });
    p.window_calls.push(gs_relational::WindowCall { kind: gs_window::ROW_NUMBER, output: rownumber });
    p.window_calls.push(gs_relational::WindowCall { kind: gs_window::RANK, output: rank });
    p.window_calls.push(gs_relational::WindowCall { kind: gs_window::DENSE_RANK, output: dense });
    p.window_calls.push(gs_relational::WindowCall { aggregate_kind: gs_aggregate::SUM, argument: argument, output: sum });
    p.window_calls.push(gs_relational::WindowCall { kind: gs_window::LAG, argument: argument, output: lag });
    p.windows.push(gs_relational::Window { order: gs_relational::Span { 0,1 }, calls: fields(p,[0,1,2,3,4]) });
    p.nodes.push(gs_relational::Node { kind: gs_relational::WINDOW, left: child, spec: 0, fields: output, required: output }); p.root = 1;
    execute(p,sources,[integer(1),integer(1),integer(1),integer(1),integer(2),missing(),
        integer(1),integer(2),integer(1),integer(1),integer(2),integer(1),
        integer(3),integer(3),integer(3),integer(2),integer(5),integer(1)],6);
}
fn reusable_cte() {
    var sources = Sources {}; let object = table(sources,[integer(1),integer(2)],1);
    var p = gs_relational::Plan {}; let original = field(p); let a = field(p); let z = field(p); let root = scan(p,object,[original]);
    p.nodes[root].kind = gs_relational::PROVIDER;
    p.ctes.push(gs_relational::Cte { root: root, fields: p.nodes[root].fields, scope_root: 3 });
    let af = fields(p,[a]); let zf = fields(p,[z]);
    p.cte_reads.push(gs_relational::CteRead { cte: 0, fields: af }); p.cte_reads.push(gs_relational::CteRead { cte: 0, fields: zf });
    p.nodes.push(gs_relational::Node { kind: gs_relational::CTE_READ, spec: 0, fields: af, required: af });
    p.nodes.push(gs_relational::Node { kind: gs_relational::CTE_READ, spec: 1, fields: zf, required: zf });
    let output = fields(p,[a,z]); p.joins.push(gs_relational::Join { kind: gs_relational::CROSS });
    p.nodes.push(gs_relational::Node { kind: gs_relational::JOIN, left: 1, right: 2, spec: 0, fields: output, required: output }); p.root = 3;
    execute(p,sources,[integer(1),integer(1),integer(1),integer(2),integer(2),integer(1),integer(2),integer(2)],2);
    assert(sources.opens == 1 && sources.advanced == 2);
}
fn recursive_cte() {
    var sources = Sources {}; let object = table(sources,[integer(1)],1);
    var p = gs_relational::Plan {}; let anchor = field(p); let recursive_field = field(p); let incremented = field(p); let out = field(p);
    let anchor_node = scan(p,object,[anchor]); let self_fields = fields(p,[recursive_field]); let out_fields = fields(p,[out]);
    p.cte_reads.push(gs_relational::CteRead { cte: 0, fields: self_fields });
    p.nodes.push(gs_relational::Node { kind: gs_relational::RECURSIVE_READ, spec: 0, fields: self_fields, required: self_fields });
    let predicate = unary_constant(p,recursive_field,3,gs_expression::LESS,gs_expression::boolean_type());
    p.nodes.push(gs_relational::Node { kind: gs_relational::FILTER, left: 1, spec: predicate, fields: self_fields, required: self_fields });
    let increment = unary_constant(p,recursive_field,1,gs_expression::ADD,gs_value::Type {}); let recursive_node = projection(p,2,[increment],[incremented]);
    p.ctes.push(gs_relational::Cte { root: anchor_node, fields: p.nodes[anchor_node].fields, is_recursive: true, recursive_root: recursive_node, scope_root: 4 });
    p.cte_reads.push(gs_relational::CteRead { cte: 0, fields: out_fields });
    p.nodes.push(gs_relational::Node { kind: gs_relational::CTE_READ, spec: 1, fields: out_fields, required: out_fields }); p.root = 4;
    let exact = gs_query_execute::Options { recursive_rows: 3, recursive_iterations: 3 };
    for reference in [false,true] {
        execute(p,sources,[integer(1),integer(2),integer(3)],1,0,reference,3,false,0,exact);
        let refused = [gs_query_execute::Options { recursive_rows: 0 },gs_query_execute::Options { recursive_rows: 2 },
            gs_query_execute::Options { recursive_iterations: 2 },gs_query_execute::Options { nesting: 1 }];
        for options in refused {
            execute(p,sources,NO_VALUES,1,gs_value::LIMIT,reference,-1,true,gs_error::RECURSION,options);
        }
    }
}
fn subqueries() {
    for count in 3 {
        var sources = Sources {}; let outside = table(sources,[integer(1),integer(2)],1);
        let values = [integer(1),integer(1)]; let inside = table(sources,values[..count],1);
        var p = gs_relational::Plan {}; let outer = field(p); let inner = field(p); let out = field(p);
        let l = scan(p,outside,[outer]); let r = scan(p,inside,[inner]);
        let predicate = comparison(p,outer,inner,gs_expression::EQUAL); let inner_fields = p.nodes[r].fields;
        p.nodes.push(gs_relational::Node { kind: gs_relational::FILTER, left: r, spec: predicate, fields: inner_fields, required: inner_fields });
        p.subqueries.push(gs_relational::Subquery { root: 2 }); let expression = deferred(p,gs_relational::SUBQUERY_INPUT,0,gs_value::Type {});
        p.root = projection(p,l,[expression],[out]);
        if count == 0 { execute(p,sources,[missing(),missing()],1); }
        else if count == 1 { execute(p,sources,[integer(1),missing()],1); }
        else { execute(p,sources,NO_VALUES,1,gs_value::RANGE,false,-1,false,gs_query_execute::SCALAR_CARDINALITY); }
    }
    for empty in 2 {
        var sources = Sources {}; let a = table(sources,[missing(),integer(7),integer(1)],1);
        let values = [integer(1),missing()]; let z = table(sources,if empty == 0 { values[..] } else { values[..0] },1);
        var p = gs_relational::Plan {}; let af = field(p); let zf = field(p); let out = field(p,gs_expression::boolean_type());
        let l = scan(p,a,[af]); let r = scan(p,z,[zf]); let needle = input(p,af);
        p.subqueries.push(gs_relational::Subquery { kind: gs_relational::IN_SUBQUERY, root: r, argument: needle, descriptor: gs_expression::boolean_type() });
        let expression = deferred(p,gs_relational::SUBQUERY_INPUT,0,gs_expression::boolean_type()); p.root = projection(p,l,[expression],[out]);
        let unknown = gs_value::Value { descriptor: gs_expression::boolean_type() };
        let yes = gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false, integer: 1 };
        let no = gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false, integer: 0 };
        if empty == 0 { execute(p,sources,[unknown,unknown,yes],1); } else { execute(p,sources,[no,no,no],1); }
    }
}
fn filesystem(path: const u8[:]) {
    for kind in 4 {
        var sources = Sources {}; var values: gs_value::Value[500] = [gs_value::Value {};500];
        for i in values.len { values[i] = integer(if kind == 0 { 500 - i } else if kind == 1 { 1 } else { i % 200 }); }
        let object = table(sources,values,1); var p = gs_relational::Plan {}; let id = field(p); let child = scan(p,object,[id]);
        if kind == 0 {
            let key = input(p,id); let columns = p.nodes[child].fields;
            p.order_terms.push(gs_relational::OrderTerm { expression: key }); p.sorts.push(gs_relational::Sort { terms: gs_relational::Span { 0,1 } });
            p.nodes.push(gs_relational::Node { kind: gs_relational::SORT, left: child, spec: 0, fields: columns, required: columns });
            let count = constant(p,integer(5)); p.limits.push(gs_relational::Limit { limit: count });
            p.nodes.push(gs_relational::Node { kind: gs_relational::LIMIT, left: 1, spec: 0, fields: columns, required: columns }); p.root = 2;
        } else if kind == 1 {
            let outer_object = table(sources,[integer(1),integer(1)],1); let outer_id = field(p); let left = scan(p,outer_object,[outer_id]);
            let predicate = comparison(p,outer_id,id,gs_expression::EQUAL); let columns = fields(p,[outer_id,id]);
            p.joins.push(gs_relational::Join { kind: gs_relational::INNER, predicate: predicate,
                access_path: gs_relational::HASH, left_keys: fields(p,[outer_id]), right_keys: fields(p,[id]) });
            p.nodes.push(gs_relational::Node { kind: gs_relational::JOIN, left: left, right: child, spec: 0, fields: columns, required: columns }); p.root = 2;
        } else if kind == 2 {
            let columns = p.nodes[child].fields;
            p.nodes.push(gs_relational::Node { kind: gs_relational::DISTINCT, left: child, fields: columns, required: columns }); p.root = 1;
        } else {
            var candidates: gs_value::Value[200] = [gs_value::Value {};200]; for i in candidates.len { candidates[i] = integer(i + 100); }
            let object = table(sources,candidates,1); let right = field(p); let input = scan(p,object,[right]); let output = field(p); let columns = fields(p,[output]);
            p.sets.push(gs_relational::SetOperation { kind: gs_relational::INTERSECT });
            p.nodes.push(gs_relational::Node { kind: gs_relational::SET, left: child, right: input, spec: 0, fields: columns, required: columns }); p.root = 2;
        }
        sources.ids.clear(); for number in p.ids { sources.ids.push(number); }
        ensure_engine(); let b .= engine_broker;
        let native_owner = engine_native_owner; var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
        var tracker = gs_native_budget::Tracker {}; var native_error = gs_native::Error {}; assert(gs_native::init(native_error) == 0);
        assert(gs_native_budget::attach(b,tracker,native_owner).status == 0);
        var parent: u64 = 0; assert(gs_native_budget::open_directory(b,tracker,path,parent).status == 0);
        let slab .= engine_slab; let rows .= engine_rows; let hashes .= engine_hashes; let sorts .= engine_sorts;
        var quota = gs_temporary::Quota {};
        var run_lease = gs_temporary::allocate_run(engine_runs,engine_run_accounting,b,owner); assert(run_lease.status == 0);
        let run: gs_temporary::Run& = engine_runs.runs[run_lease.handle.index];
        let accounting .= engine_accounting; let executions .= engine_executions;
        assert(gs_temporary::init_quota(b,owner,quota,7403,16777216) == 0);
        let compiled = gs_relational::view(p);
        var installed = gs_plan_store::install(engine_plans,b,owner,compiled); assert(installed.status == 0);
        var leased = gs_query_execute::allocate_runtime(executions,accounting,b,owner); assert(leased.status == 0);
        while engine_views.len <= leased.handle.index { engine_views.push(gs_plan_store::empty(engine_plans)); }
        assert(gs_plan_store::view(engine_plans,b,installed.handle,engine_views[leased.handle.index]) == 0);
        let plan: const gs_relational::View& = engine_views[leased.handle.index];
        let runtime: gs_query_execute::Runtime& = executions.contexts[leased.handle.index];
        assert(gs_query_execute::initialize(b,accounting,runtime,owner,next_identity(),
            gs_query_execute::Options { memory_bytes: 4096, temp_parent: parent },plan) == 0);
        let parameters: const gs_value::Value[:] = engine_parameters[..0]; let clock = gs_builtin::StatementClock {};
        let json .= engine_json; var meter = gs_work::unlimited(); var io = gs_native::IOBudget {}; var count: i64 = 0;
        loop {
            let row = gs_query_execute::step(b,accounting,slab,tracker,run,quota,rows,hashes,sorts,runtime,plan,parameters,json,clock,meter,sources,io,open,next,close,call,poll);
            assert(row.diagnostic.status == 0); if row.done { break; }
            let directory = gs_value::validate_directory(row.bytes); assert(directory.status == 0 && directory.fields == (if kind == 1 { 2 } else { 1 }));
            for column in directory.fields {
                let value = gs_value::decode_field(row.bytes,directory,column,gs_value::Type {});
                assert(value.status == 0 && !value.value.is_null && value.value.integer ==
                    (if kind == 0 { count + 1 } else if kind == 1 { 1 } else if kind == 2 { count } else { count + 100 }));
            }
            count += 1;
        }
        assert(count == (if kind == 0 { 5 } else if kind == 1 { 1000 } else if kind == 2 { 200 } else { 100 }) && run.active && sources.opens == sources.closes);
        assert(gs_query_execute::release_runtime(executions,b,leased.handle) == 0);
        assert(gs_plan_store::release(engine_plans,b,installed.handle) == 0);
        assert(gs_temporary::cleanup(b,tracker,run,quota).status == 0 && quota.used == 0);
        assert(gs_temporary::release_run(engine_runs,b,run_lease.handle) == 0);
        assert(gs_temporary::close_quota(b,owner,quota) == 0);
        assert(gs_native_budget::close(b,tracker,parent).status == 0 && gs_native_budget::shutdown(b,tracker).status == 0);
        assert(gs_memory::live_total(b.accounts[owner.index]) == 0);
        assert(gs_memory::close(b,owner) == 0);
    }
}
fn lifecycle_and_pruning() {
    {
        var sources = Sources {}; let object = table(sources,[integer(1),integer(2),integer(3)],1);
        var p = gs_relational::Plan {}; let id = field(p); p.root = scan(p,object,[id]); p.nodes[p.root].required = gs_relational::Span {};
        execute(p,sources,NO_VALUES,0,0,false,3,true); assert(sources.opens == 2 && sources.closes == 2 && sources.advanced == 6);
    }
    {
        var sources = Sources {}; let object = table(sources,[integer(1),integer(2)],1);
        var p = gs_relational::Plan {}; let id = field(p); p.root = scan(p,object,[id]); p.nodes[p.root].required = gs_relational::Span {};
        execute(p,sources,[integer(1),integer(2)],1,0,true,2);
    }
    {
        var sources = Sources {}; let object = table(sources,[integer(1),integer(2)],1); sources.cancel_after = 1;
        var p = gs_relational::Plan {}; let id = field(p); p.root = scan(p,object,[id]);
        execute(p,sources,[integer(1)],1,gs_work::CANCELLED); assert(sources.opens == 1 && sources.closes == 1);
    }
}
fn lazy_host() {
    for branch in 2 {
        var sources = Sources {}; var p = gs_relational::Plan {}; let output = field(p);
        p.nodes.push(gs_relational::Node { kind: gs_relational::UNIT });
        let argument = constant(p,integer(99)); p.host_calls.push(gs_relational::HostCall { registry_id: 1, function_id: 1, arguments: fields(p,[argument]) });
        let operand = p.operands.len; p.operands.push(gs_relational::Operand { kind: gs_relational::HOST_INPUT, source: 0 });
        let expression = p.expressions.len; let instructions = p.instructions.len; let registers = p.register_types.len; let constants = p.constants.len;
        p.constants.push(gs_relational::Constant { descriptor: gs_expression::boolean_type(), is_null: false, integer: branch });
        p.constants.push(gs_relational::Constant { is_null: false, integer: 7 });
        p.register_types.push(gs_expression::boolean_type()); p.register_types.push(gs_value::Type {});
        let inputs = fields(p,[operand]);
        p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, descriptor: gs_expression::boolean_type(), destination: 0, index: 0 });
        p.instructions.push(gs_expression::Instruction { opcode: gs_expression::BRANCH_TRUE, a: 0, target: 4 });
        p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_COLUMN, destination: 1, index: 0 });
        p.instructions.push(gs_expression::Instruction { opcode: gs_expression::JUMP, target: 5 });
        p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_CONSTANT, destination: 1, index: 1 });
        p.instructions.push(gs_expression::Instruction { opcode: gs_expression::RETURN, a: 1 });
        p.expressions.push(gs_relational::Expression { instructions: gs_relational::Span { instructions,6 },
            registers: gs_relational::Span { registers,2 }, constants: gs_relational::Span { constants,2 }, inputs: inputs });
        p.root = projection(p,0,[expression],[output]); execute(p,sources,[integer(if branch == 0 { 99 } else { 7 })],1);
        assert(sources.calls == (if branch == 0 { 1 } else { 0 }));
    }
}
fn window_frames() {
    for kind in 7 {
        var sources = Sources {}; let values = [integer(4),integer(1),integer(1),integer(3)];
        let object = table(sources,[integer(1),values[0],integer(2),values[1],integer(3),values[2],integer(4),values[3]],2);
        var p = gs_relational::Plan {}; let index = field(p); let value = field(p); let sum = field(p); let minimum = field(p); let maximum = field(p); let count = field(p);
        let child = scan(p,object,[index,value]); let argument = input(p,value); let ordering = input(p,index);
        let output = fields(p,[index,value,sum,minimum,maximum,count]);
        p.order_terms.push(gs_relational::OrderTerm { expression: ordering });
        p.window_calls.push(gs_relational::WindowCall { aggregate_kind: gs_aggregate::SUM, argument: argument, output: sum });
        p.window_calls.push(gs_relational::WindowCall { aggregate_kind: gs_aggregate::MIN, argument: argument, output: minimum });
        p.window_calls.push(gs_relational::WindowCall { aggregate_kind: gs_aggregate::MAX, argument: argument, output: maximum });
        p.window_calls.push(gs_relational::WindowCall { aggregate_kind: gs_aggregate::COUNT, argument: argument, output: count });
        var frame = gs_window::Frame { mode: gs_window::ROWS };
        var starts: i64[4] = [0;4]; var ends: i64[4] = [1,2,3,4];
        if kind == 1 {
            frame.start = gs_window::Bound { kind: gs_window::PRECEDING, offset: 1 }; frame.end = gs_window::Bound { kind: gs_window::FOLLOWING, offset: 1 };
            starts = [0,0,1,2]; ends = [2,3,4,4];
        } else if kind == 2 {
            frame.start = gs_window::Bound { kind: gs_window::FOLLOWING, offset: 1 }; frame.end = gs_window::Bound { kind: gs_window::FOLLOWING, offset: 2 };
            starts = [1,2,3,4]; ends = [3,4,4,4];
        } else if kind == 3 {
            frame.start = gs_window::Bound { kind: gs_window::PRECEDING, offset: 9223372036854775807 };
            frame.end = gs_window::Bound { kind: gs_window::PRECEDING, offset: 9223372036854775807 }; ends = [0;4];
        } else if kind == 4 { frame.start = gs_window::Bound {}; starts = [0,1,2,3]; }
        else if kind == 5 { frame.end = gs_window::Bound { kind: gs_window::UNBOUNDED_FOLLOWING }; ends = [4;4]; }
        else if kind == 6 {
            frame.start = gs_window::Bound { kind: gs_window::FOLLOWING, offset: 9223372036854775807 };
            frame.end = gs_window::Bound { kind: gs_window::UNBOUNDED_FOLLOWING }; starts = [4;4]; ends = [4;4];
        }
        for i in p.window_calls.len { p.window_calls[i].frame = frame; }
        p.windows.push(gs_relational::Window { order: gs_relational::Span { 0,1 }, calls: fields(p,[0,1,2,3]) });
        p.nodes.push(gs_relational::Node { kind: gs_relational::WINDOW, left: child, spec: 0, fields: output, required: output }); p.root = 1;
        var expected: gs_value::Value[>..] = [];
        for row in 4 {
            expected.push(integer(row + 1)); expected.push(values[row]);
            if starts[row] == ends[row] { expected.push(missing()); expected.push(missing()); expected.push(missing()); expected.push(integer(0)); }
            else {
                var total: i64 = 0; var low: i64 = 9223372036854775807; var high: i64 = -9223372036854775808;
                for i in starts[row]..ends[row] { total += values[i].integer; if values[i].integer < low { low = values[i].integer; } if values[i].integer > high { high = values[i].integer; } }
                expected.push(integer(total)); expected.push(integer(low)); expected.push(integer(high)); expected.push(integer(ends[row] - starts[row]));
            }
        }
        execute(p,sources,expected,6);
    }
    var sources = Sources {}; let descriptor = gs_value::Type { tag: gs_value::DOUBLE };
    let object = table(sources,[gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0e16 },
        gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0 },
        gs_value::Value { descriptor: descriptor, is_null: false, real: -1.0e16 },
        gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0 }],1);
    var p = gs_relational::Plan {}; let value = field(p,descriptor); let output = field(p,descriptor); let child = scan(p,object,[value]); let argument = input(p,value);
    p.window_calls.push(gs_relational::WindowCall { aggregate_kind: gs_aggregate::SUM, argument: argument, output: output, descriptor: descriptor, frame: gs_window::Frame { mode: gs_window::ROWS } });
    p.windows.push(gs_relational::Window { calls: fields(p,[0]) });
    let columns = fields(p,[output]); p.nodes.push(gs_relational::Node { kind: gs_relational::WINDOW, left: child, spec: 0, fields: columns, required: columns }); p.root = 1;
    execute(p,sources,[gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0e16 },
        gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0e16 },
        gs_value::Value { descriptor: descriptor, is_null: false, real: 1.0 },
        gs_value::Value { descriptor: descriptor, is_null: false, real: 2.0 }],1);
}
fn large_source_row() {
    var content: u8[5000] = [97;5000]; content[2500] = 0;
    let descriptor = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let value = gs_value::Value { descriptor: descriptor, is_null: false, bytes: content };
    var sources = Sources {}; let object = table(sources,[value,value],1);
    var p = gs_relational::Plan {}; let id = field(p,descriptor); p.root = scan(p,object,[id]);
    execute(p,sources,[value,value],1); assert(sources.retries == 1 && sources.advanced == 2 && sources.closes == 1);
}
fn parameter(p: gs_relational::Plan&) -> i64 {
    let index = p.parameters.len; p.parameters.push(gs_relational::Parameter {});
    let expression = p.expressions.len; let instructions = p.instructions.len; let registers = p.register_types.len; p.register_types.push(gs_value::Type {});
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::LOAD_PARAMETER, destination: 0, index: index });
    p.instructions.push(gs_expression::Instruction { opcode: gs_expression::RETURN, a: 0 });
    p.expressions.push(gs_relational::Expression { instructions: gs_relational::Span { instructions,2 },
        registers: gs_relational::Span { registers,1 } }); return expression;
}
fn indexed_loops() {
    for reference in 2 {
        var sources = Sources {}; let a = table(sources,[integer(1),integer(1),integer(2),missing()],1);
        let z = table(sources,[integer(1),integer(1),integer(3),missing()],1);
        var p = gs_relational::Plan {}; let af = field(p); let zf = field(p); let l = scan(p,a,[af]); let r = scan(p,z,[zf]); let key = input(p,af);
        p.sources[p.nodes[r].spec].index_id = 1; p.sources[p.nodes[r].spec].arguments = fields(p,[key]);
        let predicate = comparison(p,af,zf,gs_expression::EQUAL); let columns = fields(p,[af,zf]);
        p.joins.push(gs_relational::Join { kind: gs_relational::LEFT, access_path: gs_relational::INDEXED, predicate: predicate,
            left_keys: fields(p,[af]), right_keys: fields(p,[zf]) });
        p.nodes.push(gs_relational::Node { kind: gs_relational::JOIN, left: l, right: r, spec: 0, fields: columns, required: columns }); p.root = 2;
        execute(p,sources,[integer(1),integer(1),integer(1),integer(1),integer(1),integer(1),integer(1),integer(1),integer(2),missing(),missing(),missing()],2,0,reference != 0);
        assert(sources.opens == (if reference == 0 { 5 } else { 2 }));
    }
}
fn lexical_ctes() {
    {
        var sources = Sources {}; let object = table(sources,[integer(42)],1); let outer = table(sources,[integer(1),integer(2)],1);
        var p = gs_relational::Plan {}; let original = field(p); let outside = field(p); let alias = field(p); let output = field(p);
        let body = scan(p,object,[original]); p.nodes[body].kind = gs_relational::PROVIDER; let child = scan(p,outer,[outside]); let columns = fields(p,[alias]);
        p.ctes.push(gs_relational::Cte { root: body, fields: p.nodes[body].fields, scope_root: 3 }); p.cte_reads.push(gs_relational::CteRead { cte: 0, fields: columns });
        p.nodes.push(gs_relational::Node { kind: gs_relational::CTE_READ, spec: 0, fields: columns, required: columns });
        p.subqueries.push(gs_relational::Subquery { root: 2 }); let value = deferred(p,gs_relational::SUBQUERY_INPUT,0,gs_value::Type {});
        p.root = projection(p,child,[value],[output]); execute(p,sources,[integer(42),integer(42)],1);
        assert(sources.opens == 2 && sources.advanced == 3);
    }
    {
        var sources = Sources {}; let object = table(sources,[integer(1),integer(2)],1);
        var p = gs_relational::Plan {}; let outside = field(p); let original = field(p); let alias = field(p); let output = field(p); let child = scan(p,object,[outside]);
        p.nodes.push(gs_relational::Node { kind: gs_relational::UNIT }); let argument = input(p,outside);
        p.host_calls.push(gs_relational::HostCall { registry_id: 1, function_id: 1, arguments: fields(p,[argument]) });
        let effect = deferred(p,gs_relational::HOST_INPUT,0,gs_value::Type {}); let body = projection(p,1,[effect],[original]); let columns = fields(p,[alias]);
        p.ctes.push(gs_relational::Cte { root: body, fields: p.nodes[body].fields, scope_root: 3 }); p.cte_reads.push(gs_relational::CteRead { cte: 0, fields: columns });
        p.nodes.push(gs_relational::Node { kind: gs_relational::CTE_READ, spec: 0, fields: columns, required: columns });
        p.subqueries.push(gs_relational::Subquery { root: 3 }); let value = deferred(p,gs_relational::SUBQUERY_INPUT,0,gs_value::Type {});
        p.root = projection(p,child,[value],[output]); execute(p,sources,[integer(1),integer(2)],1); assert(sources.opens == 1 && sources.calls == 2);
    }
}
fn shared_window_frames() {
    for negative in 3 {
        var sources = Sources {}; let object = table(sources,[integer(1),integer(2),integer(3)],1);
        sources.parameter_integer = if negative == 0 { 1 } else { -1 }; sources.parameter_null = negative == 2;
        var p = gs_relational::Plan {}; let value = field(p); let rolling = field(p); let whole = field(p); let lag = field(p); let child = scan(p,object,[value]);
        let argument = input(p,value); let offset = parameter(p); let fallback = constant(p,integer(99)); p.order_terms.push(gs_relational::OrderTerm { expression: argument });
        p.window_calls.push(gs_relational::WindowCall { aggregate_kind: gs_aggregate::SUM, argument: argument, output: rolling, frame_start: offset,
            frame: gs_window::Frame { mode: gs_window::ROWS, start: gs_window::Bound { kind: gs_window::PRECEDING } } });
        p.window_calls.push(gs_relational::WindowCall { aggregate_kind: gs_aggregate::SUM, argument: argument, output: whole,
            frame: gs_window::Frame { mode: gs_window::ROWS, end: gs_window::Bound { kind: gs_window::UNBOUNDED_FOLLOWING } } });
        p.window_calls.push(gs_relational::WindowCall { kind: gs_window::LAG, argument: argument, offset: offset, fallback: fallback, output: lag });
        p.windows.push(gs_relational::Window { order: gs_relational::Span { 0,1 }, calls: fields(p,[0,1,2]) }); let columns = fields(p,[rolling,whole,lag]);
        p.nodes.push(gs_relational::Node { kind: gs_relational::WINDOW, left: child, spec: 0, fields: columns, required: columns }); p.root = 1;
        if negative == 0 { execute(p,sources,[integer(1),integer(6),integer(99),integer(3),integer(6),integer(1),integer(5),integer(6),integer(2)],3); }
        else { execute(p,sources,NO_VALUES,3,gs_value::RANGE); assert(sources.opens == 0 && sources.advanced == 0); }
    }
}
fn streaming_distinct_limit() {
    var sources = Sources {}; let object = table(sources,[integer(7),integer(7),integer(8)],1); sources.fail_after = 1;
    var p = gs_relational::Plan {}; let id = field(p); let child = scan(p,object,[id]); let columns = p.nodes[child].fields;
    p.nodes.push(gs_relational::Node { kind: gs_relational::DISTINCT, left: child, fields: columns, required: columns });
    let count = constant(p,integer(1)); p.limits.push(gs_relational::Limit { limit: count });
    p.nodes.push(gs_relational::Node { kind: gs_relational::LIMIT, left: 1, spec: 0, fields: columns, required: columns }); p.root = 2;
    execute(p,sources,[integer(7)],1); assert(sources.advanced == 1 && sources.closes == 1);
}
fn wide_materialized_rows() {
    var p = gs_relational::Plan {}; var columns: i64[>..] = []; var expressions: i64[>..] = [];
    var expected: gs_value::Value[>..] = [];
    for i in 1024 { columns.push(field(p)); }
    for row in 2 { for column in 1024 {
        let value = integer(column + row); expressions.push(constant(p,value)); expected.push(value);
    } }
    let schema = fields(p,columns); p.values.push(gs_relational::Values { expressions: fields(p,expressions), rows: 2, columns: 1024 });
    p.nodes.push(gs_relational::Node { kind: gs_relational::VALUES, spec: 0, fields: schema, required: schema });
    for column in columns { let key = input(p,column); p.order_terms.push(gs_relational::OrderTerm { expression: key }); }
    p.sorts.push(gs_relational::Sort { terms: gs_relational::Span { 0,1024 } });
    p.nodes.push(gs_relational::Node { kind: gs_relational::SORT, left: 0, spec: 0, fields: schema, required: schema }); p.root = 1;
    var sources = Sources {}; execute(p,sources,expected,1024);
}
fn subquery_early_stop() {
    for reference in 2 { for exists in 2 {
        var sources = Sources {}; let outside = table(sources,[missing()],1); let inside = table(sources,[integer(7),integer(8)],1); sources.fail_after = 2;
        var p = gs_relational::Plan {}; let outer = field(p); let inner = field(p); let output = field(p,gs_expression::boolean_type());
        let left = scan(p,outside,[outer]); let right = scan(p,inside,[inner]); let needle = input(p,outer);
        if exists != 0 { p.nodes[right].required = gs_relational::Span {}; }
        p.subqueries.push(gs_relational::Subquery { kind: if exists == 0 { gs_relational::IN_SUBQUERY } else { gs_relational::EXISTS_SUBQUERY },
            root: right, argument: needle, descriptor: gs_expression::boolean_type() });
        let value = deferred(p,gs_relational::SUBQUERY_INPUT,0,gs_expression::boolean_type()); let selected = projection(p,left,[value],[output]);
        let count = constant(p,integer(1)); p.limits.push(gs_relational::Limit { limit: count }); let columns = p.nodes[selected].fields;
        p.nodes.push(gs_relational::Node { kind: gs_relational::LIMIT, left: selected, spec: 0, fields: columns, required: columns }); p.root = 3;
        execute(p,sources,[gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: exists == 0, integer: if exists == 0 { 0 } else { 1 } }],1,0,reference != 0);
        assert(sources.advanced == 2 && sources.opens == 2 && sources.closes == 2);
    } }
}
fn run() {
    joins(); residual_outer(); sets(); groups(); null_groups(); windows();
    reusable_cte(); recursive_cte(); subqueries(); sorted_limit(); streaming_limit(); unary_row_shape(); failures();
    lifecycle_and_pruning(); lazy_host();
    window_frames(); large_source_row(); streaming_join_limit(); normalized_join_keys(); distinct_aggregates();
    indexed_loops(); lexical_ctes(); shared_window_frames(); streaming_distinct_limit(); wide_materialized_rows();
    subquery_early_stop();
    let arguments = args(); assert(arguments.len <= 2); if arguments.len == 2 { filesystem(arguments[1]); }
}
