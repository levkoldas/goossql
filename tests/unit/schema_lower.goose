import goossql from "../../src";
import goossql.schema_lower;

const NO_COLUMNS: gs_binder::ColumnBinding[0] = [];
const NO_BINDINGS: gs_schema_compile::Binding[0] = [];
const NO_MAPPINGS: gs_binder::NodeColumn[0] = [];
fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn child(ast: const gs_parser::Ast&, node: i64, ordinal: i64) -> i64 {
    var edge = ast.nodes[node].first;
    for i in ordinal { assert(edge >= 0); edge = ast.edges[edge].next; }
    assert(edge >= 0); return ast.edges[edge].child;
}
fn selected(ast: const gs_parser::Ast&) -> i64 {
    let select = child(ast,ast.statement,0); let items = child(ast,select,0);
    return child(ast,child(ast,items,0),0);
}
fn execute(plan: gs_binder::Plan&, inputs: const gs_value::Value[:], constants: gs_value::Value[:],
        registers: gs_value::Value[:], defined: bool[:], arena: u8[:]) -> gs_expression::Result {
    let program, status = gs_binder::materialize(plan,0,constants[..plan.constants.len]); assert(status == 0);
    var execution = gs_expression::Execution { remaining: 10000000 }; let cancellation = gs_expression::Cancellation {};
    var json = gs_json::JsonWorkspace {}; let clock = gs_builtin::StatementClock { initialized: true };
    return gs_expression::execute(program,inputs,constants[..0],registers[..program.register_types.len],defined[..program.register_types.len],arena,execution,cancellation,json,clock);
}
fn equal(a: gs_expression::Result, b: gs_expression::Result) {
    assert(a.status == b.status);
    if a.status != 0 { return; }
    assert(gs_cast::identical(a.value.descriptor,b.value.descriptor) && a.value.is_null == b.value.is_null);
    if a.value.is_null { return; }
    if a.value.descriptor.tag == gs_value::DOUBLE { assert(a.value.real == b.value.real); }
    else if gs_expression::bytes_type(a.value.descriptor.tag) { assert(a.value.bytes == b.value.bytes); }
    else { assert(a.value.integer == b.value.integer); }
}
fn roundtrip(sql: const u8[:]) {
    var empty: gs_value::Value[1] = [gs_value::Value {}];
    roundtrip_rows(sql,empty[..0],empty[..0]);
}
fn roundtrip_rows(sql: const u8[:], inputs: const gs_value::Value[:], reopened_inputs: const gs_value::Value[:],
        columns: const gs_binder::ColumnBinding[:] = NO_COLUMNS,
        bindings: const gs_schema_compile::Binding[:] = NO_BINDINGS,
        target: gs_value::Type = gs_binder::unknown(), reopened: const gs_schema_compile::Binding[:] = NO_BINDINGS,
        runtime_status: i32 = 0) {
    var ast = gs_parser::Ast {}; let parsed = gs_parser::parse(sql,ast);
    if parsed.status != 0 { print(sql," parse=",parsed.status," at=",parsed.start); }
    assert(parsed.status == 0);
    var plan = gs_binder::Plan {}; let root = selected(ast);
    let requests = [gs_binder::Request { node: root, context: target, assignment: target.tag != 0 }];
    let prepared = gs_binder::prepare(sql,ast,requests,columns,NO_MAPPINGS,plan,gs_binder::Options { mode: gs_binder::SCHEMA });
    if prepared.status != 0 { print(sql," bind=",prepared.status," at=",prepared.start); }
    assert(prepared.status == 0);
    var nodes: gs_schema_expression::Node[512] = [gs_schema_expression::Node {};512];
    var edges: u32[511] = [0;511]; var children: u32[512] = [0;512];
    var atoms: u8[16384] = [0xcc;16384]; var payload: u8[4096] = [0;4096]; var wire: u8[32768] = [0;32768];
    var scratch = gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: payload };
    var meter = gs_work::Meter { remaining: 10000000 }; var context = gs_work::Pure {};
    let lowered = gs_schema_lower::lower_assignment_metered(sql,ast,plan,root,bindings,target,scratch,wire,meter,context,gs_work::uninterrupted);
    if lowered.status != 0 { print(sql," lower=",lowered.status," at=",lowered.start); }
    assert(lowered.status == 0 && lowered.bytes > 8);
    var decoded_nodes: gs_schema_expression::Node[512] = [gs_schema_expression::Node {};512]; var decoded_edges: u32[511] = [0;511];
    let decoded = gs_schema_expression::decode(wire[..lowered.bytes],decoded_nodes,decoded_edges);
    assert(decoded.status == 0 && decoded.nodes == lowered.nodes && decoded.edges == lowered.edges);
    for node in decoded_nodes[..decoded.nodes] {
        if node.opcode == gs_schema_expression::COLUMN {
            let object = gs_page::read_u64(wire,node.atom); let column = gs_page::read_u64(wire,node.atom + 8); let scope = gs_page::read_u16(wire,node.atom + 16);
            var found = false;
            for binding in bindings {
                if binding.object_id == object && binding.column_id == column && binding.scope == scope { found = true; }
            }
            assert(found);
        }
    }
    if target.tag != 0 && !gs_cast::identical(plan.bound[root].descriptor,target) {
        assert(decoded_nodes[decoded.nodes - 1].opcode == gs_schema_expression::CAST);
    }
    let canonical_bindings = if reopened.len == 0 { bindings } else { reopened };
    let canonical_inputs = if reopened.len == 0 { inputs } else { reopened_inputs };
    let need = gs_schema_compile::requirements(wire[..lowered.bytes],canonical_bindings.len); assert(need.status == 0);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9510,0) == 0);
    let owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,need.bytes,lease).status == 0);
    {
        var workspace = gs_schema_compile::Workspace {}; var restored_ast = gs_parser::Ast {}; var restored = gs_binder::Plan {};
        let compiled = gs_schema_compile::prepare(wire[..lowered.bytes],canonical_bindings,workspace,restored_ast,restored,broker,lease);
        if compiled.status != 0 { print(sql," recompile=",compiled.status," node=",compiled.node); }
        assert(compiled.status == 0);
        // Both compilers retain exact typed constants, not views into wire.
        for &byte in wire[..lowered.bytes] { byte = 0; }
        for &byte in atoms[..lowered.atoms] { byte = 0; }
        var original_constants: gs_value::Value[512] = [gs_value::Value {};512];
        var restored_constants: gs_value::Value[512] = [gs_value::Value {};512];
        var original_registers: gs_value::Value[2048] = [gs_value::Value {};2048];
        var restored_registers: gs_value::Value[2048] = [gs_value::Value {};2048];
        var original_defined: bool[2048] = [false;2048]; var restored_defined: bool[2048] = [false;2048];
        var original_arena: u8[16384] = [0;16384]; var restored_arena: u8[16384] = [0;16384];
        let original = execute(plan,inputs,original_constants,original_registers,original_defined,original_arena);
        let result = execute(restored,canonical_inputs,restored_constants,restored_registers,restored_defined,restored_arena);
        assert(original.status == runtime_status); equal(original,result);
    }
    assert(gs_host::release(broker,lease) == 0 && gs_memory::close(broker,owner) == 0);
}
fn literals_and_assignment() {
    var empty: gs_value::Value[1] = [gs_value::Value {}];
    roundtrip("SELECT -9223372036854775808"); roundtrip("SELECT +9223372036854775807");
    roundtrip("SELECT 123456789012.345678"); roundtrip("SELECT 0.000000000000000001");
    roundtrip("SELECT -1.23456789012345678"); roundtrip("SELECT 1.2345678901234567e-230");
    roundtrip("SELECT -0e0"); roundtrip("SELECT 'exact ''quoted'' é'"); roundtrip("SELECT X'00ff0127'");
    roundtrip("SELECT DATE '0001-01-01'"); roundtrip("SELECT TIMESTAMP '9999-12-31T23:59:59.999999Z'");
    roundtrip("SELECT TRUE"); roundtrip("SELECT FALSE");
    roundtrip_rows("SELECT NULL",empty[..0],empty[..0],NO_COLUMNS,NO_BINDINGS,gs_builtin::descriptor(gs_value::TEXT));
    roundtrip_rows("SELECT 12",empty[..0],empty[..0],NO_COLUMNS,NO_BINDINGS,gs_value::Type { tag: gs_value::DECIMAL, precision: 4, scale: 2 });
    roundtrip("SELECT CAST('1.245' AS DECIMAL(4,2))");
}
fn control_flow_and_operators() {
    var empty: gs_value::Value[1] = [gs_value::Value {}];
    roundtrip("SELECT CASE WHEN TRUE THEN 42 ELSE 1/0 END");
    roundtrip("SELECT CASE WHEN NULL THEN 1/0 ELSE 42 END");
    roundtrip("SELECT CASE 2 WHEN 1 THEN 1/0 WHEN 2 THEN 9 ELSE 1/0 END");
    roundtrip("SELECT CASE NULL WHEN 1 THEN 1/0 ELSE 9 END"); roundtrip("SELECT CASE WHEN FALSE THEN 42 END");
    roundtrip("SELECT COALESCE(NULL,42,1/0)"); roundtrip("SELECT \"coalesce\"(NULL,42)");
    roundtrip("SELECT NULLIF(1,1)"); roundtrip("SELECT NULLIF(1,2)"); roundtrip("SELECT NULLIF(1,NULL)");
    roundtrip("SELECT NULLIF(1.0,1.00)"); roundtrip("SELECT NULLIF(1.0,1.01)");
    roundtrip_rows("SELECT CASE WHEN FALSE THEN 1 ELSE CAST('bad' AS BIGINT) END",empty[..0],empty[..0],NO_COLUMNS,NO_BINDINGS,gs_binder::unknown(),NO_BINDINGS,gs_expression::RANGE);
    roundtrip_rows("SELECT COALESCE(NULL,1/0)",empty[..0],empty[..0],NO_COLUMNS,NO_BINDINGS,gs_binder::unknown(),NO_BINDINGS,gs_expression::RANGE);
    roundtrip("SELECT (1 + 3) * 2 - 10 / 2 + 7 % 3"); roundtrip("SELECT 1.20 + 2.3"); roundtrip("SELECT 1.20 * 2.3");
    roundtrip("SELECT 1 = 2 OR 1 != 2 AND 2 < 3 AND 2 <= 2 AND 3 > 2 AND 3 >= 3");
    roundtrip("SELECT 1 BETWEEN 0 AND 2"); roundtrip("SELECT 1 NOT BETWEEN 0 AND 2"); roundtrip("SELECT NULL BETWEEN 0 AND 2");
    roundtrip("SELECT 1 IN (NULL,2,1)"); roundtrip("SELECT 1 IN (NULL,2)"); roundtrip("SELECT 1 NOT IN (2,3)");
    roundtrip("SELECT NULL IN (1,2)"); roundtrip("SELECT 1 IS DISTINCT FROM NULL");
    roundtrip("SELECT NULL IS NOT DISTINCT FROM CAST(NULL AS BIGINT)"); roundtrip("SELECT NULL IS TRUE");
    roundtrip("SELECT NULL IS NOT FALSE"); roundtrip("SELECT 1 IS NOT NULL"); roundtrip("SELECT FALSE AND NULL");
    roundtrip("SELECT TRUE OR NULL"); roundtrip("SELECT NOT NULL"); roundtrip("SELECT 'ab' || 'cd'");
    roundtrip("SELECT 'a%' LIKE 'a!%' ESCAPE '!'"); roundtrip("SELECT 'é' LIKE '_'"); roundtrip("SELECT 'ab' NOT LIKE 'a_'");
}
fn builtin_families() {
    roundtrip("SELECT ABS(-9)"); roundtrip("SELECT SIGN(-1.0)"); roundtrip("SELECT ROUND(1.355,2)");
    roundtrip("SELECT DECIMAL_DIV(1.0,8.0,2)"); roundtrip("SELECT LENGTH('é')"); roundtrip("SELECT OCTET_LENGTH('é')");
    roundtrip("SELECT SUBSTRING('abcd',2,2)"); roundtrip("SELECT SUBSTRING('abcd',3)"); roundtrip("SELECT POSITION('bc','abcd')");
    roundtrip("SELECT LOWER('AbC')"); roundtrip("SELECT UPPER('AbC')"); roundtrip("SELECT TRIM(' a ')");
    roundtrip("SELECT REPLACE('abab','ab','x')"); roundtrip("SELECT CONCAT('ab','cd')"); roundtrip("SELECT HEX(X'00ff')"); roundtrip("SELECT UNHEX('00ff')");
    roundtrip("SELECT DATE_ADD_DAYS(DATE '1970-01-01',1)"); roundtrip("SELECT DATE_DIFF_DAYS(DATE '1970-01-02',DATE '1970-01-01')");
    roundtrip("SELECT TIMESTAMP_ADD_MICROS(TIMESTAMP '1970-01-01T00:00:00Z',2)");
    roundtrip("SELECT TIMESTAMP_DIFF_MICROS(TIMESTAMP '1970-01-01T00:00:00.000002Z',TIMESTAMP '1970-01-01T00:00:00Z')");
    roundtrip("SELECT EXTRACT(YEAR FROM DATE '1970-01-01')"); roundtrip("SELECT EXTRACT(MICROSECOND FROM TIMESTAMP '1970-01-01T00:00:00.000002Z')");
    roundtrip("SELECT \"like\"('abc','a%')"); roundtrip("SELECT \"like\"('a%','a!%','!')");
    roundtrip("SELECT JSON_VALID('{\"a\":1}')"); roundtrip("SELECT JSON_EXISTS('{\"a\":null}','/a')");
    roundtrip("SELECT JSON_TYPE('{\"a\":null}','/a')"); roundtrip("SELECT JSON_QUERY('{\"a\":[1, 2]}','/a')");
    roundtrip("SELECT JSON_VALUE_TEXT('{\"a\":\"a\\nb\"}','/a')"); roundtrip("SELECT JSON_VALUE_BIGINT('1e2','')");
    roundtrip("SELECT JSON_VALUE_DECIMAL('1.245','',4,2)"); roundtrip("SELECT JSON_VALUE_DOUBLE('1.25','')");
    roundtrip("SELECT JSON_VALUE_BOOLEAN('true','')");
}
fn stable_identities() {
    let columns = [gs_binder::ColumnBinding { name: "x", index: 0 },gs_binder::ColumnBinding { name: "y", index: 1 }];
    let bindings = [gs_schema_compile::Binding { object_id: 90, column_id: 700 },gs_schema_compile::Binding { object_id: 16, column_id: 9 }];
    let reopened = [bindings[1],bindings[0]];
    var inputs = [integer(2),integer(3)]; var reopened_inputs = [integer(3),integer(2)];
    roundtrip_rows("SELECT x * 10 + y",inputs,reopened_inputs,columns,bindings,gs_binder::unknown(),reopened);
    let trigger_columns = [gs_binder::ColumnBinding { name: "x", qualifier: "old", index: 0 },gs_binder::ColumnBinding { name: "x", qualifier: "new", index: 1 }];
    let trigger_bindings = [gs_schema_compile::Binding { object_id: 42, column_id: 7, scope: 1 },gs_schema_compile::Binding { object_id: 42, column_id: 7, scope: 2 }];
    roundtrip_rows("SELECT old.x IS DISTINCT FROM new.x",inputs,inputs,trigger_columns,trigger_bindings);
    let decimal = gs_value::Type { tag: gs_value::DECIMAL, precision: 6, scale: 2 };
    let typed_columns = [gs_binder::ColumnBinding { name: "x", descriptor: decimal }];
    let typed_bindings = [gs_schema_compile::Binding { object_id: 19, column_id: 1001, descriptor: decimal }];
    var typed_inputs = [gs_value::Value { descriptor: decimal, is_null: false, integer: 12345 }];
    roundtrip_rows("SELECT x + 1.00",typed_inputs,typed_inputs,typed_columns,typed_bindings);
}
struct Interrupt { calls: i64 = 0 }
fn interrupt(context: Interrupt&) -> i32 { context.calls += 1; return if context.calls >= 30 { gs_work::CANCELLED } else { 0 }; }
fn bounded_and_forbidden() {
    let sql = "SELECT 'a moderately long ''quoted'' literal' || 'tail'";
    var ast = gs_parser::Ast {}; assert(gs_parser::parse(sql,ast).status == 0);
    var plan = gs_binder::Plan {}; let root = selected(ast); let requests = [gs_binder::Request { node: root }];
    assert(gs_binder::bind(sql,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan,gs_binder::Options { mode: gs_binder::SCHEMA }).status == 0);
    assert(plan.instructions.len == 0);
    var nodes: gs_schema_expression::Node[64] = [gs_schema_expression::Node {};64]; var edges: u32[63] = [0;63]; var children: u32[64] = [0;64];
    var atoms: u8[4096] = [0;4096]; var payload: u8[4096] = [0;4096]; var wire: u8[4096] = [0;4096];
    for mode in 8 {
        var scratch = gs_schema_lower::Scratch { nodes: if mode == 0 { nodes[..0] } else { nodes },
            edges: if mode == 1 { edges[..0] } else { edges }, atoms: if mode == 2 { atoms[..0] } else { atoms },
            children: if mode == 3 { children[..0] } else { children }, literal: if mode == 4 { payload[..0] } else { payload } };
        var meter = gs_work::Meter { remaining: if mode == 6 { 1 } else { 1000000 } }; var context = gs_work::Pure {};
        let result = gs_schema_lower::lower_metered(sql,ast,plan,root,NO_BINDINGS,scratch,if mode == 5 { wire[..0] } else { wire },meter,context,gs_work::uninterrupted);
        assert(result.status == (if mode == 7 { 0 } else { gs_binder::LIMIT }));
        if mode == 5 { assert(result.bytes > 8); }
    }
    var scratch = gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: payload };
    var meter = gs_work::Meter { remaining: 1000000, interval: 1 }; var context = Interrupt {};
    let cancelled = gs_schema_lower::lower_metered(sql,ast,plan,root,NO_BINDINGS,scratch,wire,meter,context,interrupt);
    assert(cancelled.status == gs_work::CANCELLED && meter.status == gs_work::CANCELLED);
    var pure = gs_work::Pure {}; meter = gs_work::unlimited();
    let bad_target = gs_schema_lower::lower_assignment_metered(sql,ast,plan,root,NO_BINDINGS,gs_value::Type {},scratch,wire,meter,pure,gs_work::uninterrupted);
    assert(bad_target.status == gs_binder::TYPE && bad_target.start == ast.nodes[root].start && bad_target.end == ast.nodes[root].end);
    var aliased = gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: atoms };
    meter = gs_work::unlimited();
    assert(gs_schema_lower::lower_metered(sql,ast,plan,root,NO_BINDINGS,aliased,wire,meter,pure,gs_work::uninterrupted).status == gs_binder::MISUSE);
    reject_lower("SELECT CAST(:x AS BIGINT)"); reject_lower("SELECT CURRENT_TIMESTAMP"); reject_lower("SELECT CURRENT_TIMESTAMP()");
    reject_bind("SELECT (SELECT 1)"); reject_bind("SELECT EXISTS(SELECT 1)"); reject_bind("SELECT 1 IN (SELECT 1)");
    reject_bind("SELECT SUM(1)"); reject_bind("SELECT SUM(1) OVER ()");
}
fn reject_lower(sql: const u8[:]) {
    var ast = gs_parser::Ast {}; assert(gs_parser::parse(sql,ast).status == 0);
    var plan = gs_binder::Plan {}; let root = selected(ast); let requests = [gs_binder::Request { node: root }];
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan).status == 0);
    var nodes: gs_schema_expression::Node[16] = [gs_schema_expression::Node {};16]; var edges: u32[15] = [0;15]; var children: u32[16] = [0;16];
    var atoms: u8[1024] = [0;1024]; var payload: u8[1024] = [0;1024]; var wire: u8[1024] = [0;1024];
    var scratch = gs_schema_lower::Scratch { nodes: nodes, edges: edges, atoms: atoms, children: children, literal: payload };
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let result = gs_schema_lower::lower_metered(sql,ast,plan,root,NO_BINDINGS,scratch,wire,meter,context,gs_work::uninterrupted);
    assert(result.status == gs_binder::TYPE && result.node == root && result.start == ast.nodes[root].start && result.end == ast.nodes[root].end);
}
fn reject_bind(sql: const u8[:]) {
    var ast = gs_parser::Ast {}; assert(gs_parser::parse(sql,ast).status == 0);
    var plan = gs_binder::Plan {}; let requests = [gs_binder::Request { node: selected(ast) }];
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan,gs_binder::Options { mode: gs_binder::SCHEMA }).status != 0);
}
fn large_payload() {
    var sql: u8[2057] = ['x';2057];
    let prefix = "SELECT '";
    for i in prefix.len { sql[i] = prefix[i]; }
    sql[2056] = '\'';
    roundtrip(sql);
}
fn main() {
    literals_and_assignment(); large_payload(); control_flow_and_operators(); builtin_families(); stable_identities(); bounded_and_forbidden();
    print("SQL bound scalars persist as canonical schema trees with stable identities");
}
