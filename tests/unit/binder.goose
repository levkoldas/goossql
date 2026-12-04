import goossql from "../../src";
import goossql.binder;

const NO_COLUMNS: gs_binder::ColumnBinding[0] = [];
const NO_MAPPINGS: gs_binder::NodeColumn[0] = [];
const NO_VALUES: gs_value::Value[0] = [];
fn integer(value: i64) -> gs_value::Value { return gs_value::Value { is_null: false, integer: value }; }
fn boolean(value: i64) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: value < 0, integer: if value < 0 { 0 } else { value } };
}
fn text(value: const u8[:]) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::TEXT), is_null: false, bytes: value };
}
fn fixed(value: i64, precision: u8, scale: u8) -> gs_value::Value {
    return gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DECIMAL, precision: precision, scale: scale }, is_null: false, integer: value };
}
fn child(ast: gs_parser::Ast&, id: i64, ordinal: i64) -> i64 {
    var edge = ast.nodes[id].first;
    for i in ordinal { assert(edge >= 0); edge = ast.edges[edge].next; }
    assert(edge >= 0); return ast.edges[edge].child;
}
fn selected(ast: gs_parser::Ast&, ordinal: i64 = 0) -> i64 {
    let select = child(ast,ast.statement,0);
    let items = child(ast,select,0);
    return child(ast,child(ast,items,ordinal),0);
}
fn expect(value: gs_value::Value, expected: gs_value::Value) {
    assert(gs_cast::identical(value.descriptor,expected.descriptor));
    assert(value.is_null == expected.is_null);
    if value.is_null { return; }
    if value.descriptor.tag == gs_value::TEXT || value.descriptor.tag == gs_value::BLOB { assert(value.bytes == expected.bytes); }
    else if value.descriptor.tag == gs_value::DOUBLE { assert(value.real == expected.real); }
    else { assert(value.integer == expected.integer); }
}
fn check(sql: const u8[:], expected: gs_value::Value, status: i32 = 0,
         context: gs_value::Type = gs_value::Type { tag: 0 }, assignment: bool = false,
         bindings: const gs_binder::ColumnBinding[:] = NO_COLUMNS,
         columns: const gs_value::Value[:] = NO_VALUES, parameters: const gs_value::Value[:] = NO_VALUES,
         options: gs_binder::Options = gs_binder::Options {}) {
    var ast = gs_parser::Ast {};
    assert(gs_parser::parse(sql,ast).status == 0);
    var plan = gs_binder::Plan {};
    let requests = [gs_binder::Request { node: selected(ast), context: context, assignment: assignment }];
    let prepared = gs_binder::prepare(sql,ast,requests,bindings,NO_MAPPINGS,plan,options);
    if prepared.status != 0 { print(sql," prepare=",prepared.status," at=",prepared.start); }
    assert(prepared.status == 0);
    var constants: gs_value::Value[>..] = [];
    for item in plan.constants { constants.push(gs_value::Value {}); }
    var registers: gs_value::Value[>..] = [];
    var defined: bool[>..] = [];
    for descriptor in plan.register_types { registers.push(gs_value::Value {}); defined.push(false); }
    let program, materialized = gs_binder::materialize(plan,0,constants);
    assert(materialized == 0);
    var arena: u8[1024] = [0;1024];
    var workspace = gs_json::JsonWorkspace {};
    var execution = gs_expression::Execution { remaining: 100000000 };
    let cancellation = gs_expression::Cancellation {};
    let clock = gs_builtin::StatementClock { initialized: true, utc_micros: 1234567 };
    let result = gs_expression::execute(program,columns,parameters,registers,defined,arena,execution,cancellation,workspace,clock);
    if result.status != status { print(sql," runtime=",result.status," expected=",status," pc=",result.pc); }
    assert(result.status == status);
    if status == 0 { expect(result.value,expected); }
}
fn reject(sql: const u8[:], status: i32, bindings: const gs_binder::ColumnBinding[:] = NO_COLUMNS,
          options: gs_binder::Options = gs_binder::Options {}) {
    var ast = gs_parser::Ast {};
    assert(gs_parser::parse(sql,ast).status == 0);
    var plan = gs_binder::Plan {};
    let requests = [gs_binder::Request { node: selected(ast) }];
    let result = gs_binder::prepare(sql,ast,requests,bindings,NO_MAPPINGS,plan,options);
    if result.status != status { print(sql," prepare=",result.status," expected=",status); }
    assert(result.status == status);
}
fn literals_and_types() {
    check("SELECT -9223372036854775808",integer(-9223372036854775808));
    check("SELECT +9223372036854775807",integer(9223372036854775807));
    check("SELECT 1.20 + 2.3",fixed(350,4,2));
    check("SELECT 1.20 * 2.3",fixed(2760,5,3));
    check("SELECT 1.0 = 1.00",boolean(1));
    check("SELECT 1e0 + 2e0",gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::DOUBLE), is_null: false, real: 3.0 });
    check("SELECT CAST(NULL AS TEXT)",gs_value::Value { descriptor: text("").descriptor });
    check("SELECT NULL",gs_value::Value {},0,gs_value::Type {});
    check("SELECT CAST('12' AS BIGINT)",integer(12));
    check("SELECT CAST('1.245' AS DECIMAL(4,2))",fixed(124,4,2));
    check("SELECT 12",fixed(1200,4,2),0,fixed(0,4,2).descriptor,true);
    check("SELECT CAST('bad' AS BIGINT)",integer(0),1005);
    reject("SELECT 9223372036854775808",1005);
    reject("SELECT NULL",1004);
    reject("SELECT :x",1004);
    reject("SELECT 1 + 1.0",1004);
    reject("SELECT '1' = 1",1004);
    check("SELECT CAST(X'01' AS BIGINT)",integer(0),1004);
    check("SELECT CAST(1 AS DATE)",gs_value::Value {},1004);
    check("SELECT CAST(CAST(NULL AS BLOB) AS BIGINT)",gs_value::Value {});
    check("SELECT CASE WHEN FALSE THEN CAST(X'01' AS BIGINT) ELSE 7 END",integer(7));
    reject("SELECT 1.0 / 2.0",1002);
    reject("SELECT 0.000000000000000001 * 0.1",1004);
    let params = [integer(7)];
    check("SELECT CAST(:x AS BIGINT) + :x",integer(14),0,gs_binder::unknown(),false,NO_COLUMNS,NO_VALUES,params);
    check("SELECT :x + 1",integer(8),0,gs_binder::unknown(),false,NO_COLUMNS,NO_VALUES,params);
    let nil = [gs_value::Value {}];
    check("SELECT :x + 1",gs_value::Value {},0,gs_binder::unknown(),false,NO_COLUMNS,NO_VALUES,nil);
    reject("SELECT CAST(:x AS BIGINT) + CAST(:x AS TEXT)",1004);
}
fn lazy_and_predicates() {
    check("SELECT CASE WHEN TRUE THEN 42 ELSE 1/0 END",integer(42));
    check("SELECT CASE WHEN NULL THEN 1/0 ELSE 42 END",integer(42));
    check("SELECT CASE 2 WHEN 1 THEN 1/0 WHEN 2 THEN 9 ELSE 1/0 END",integer(9));
    check("SELECT CASE NULL WHEN 1 THEN 1/0 ELSE 9 END",integer(9));
    check("SELECT CASE WHEN FALSE THEN 42 END",gs_value::Value {});
    check("SELECT COALESCE(NULL,42,1/0)",integer(42));
    check("SELECT COALESCE(NULL,1/0)",integer(0),1005);
    check("SELECT CASE WHEN TRUE THEN 1 ELSE CAST('bad' AS BIGINT) END",integer(1));
    check("SELECT COALESCE('ok',CAST(1/0 AS TEXT))",text("ok"));
    check("SELECT NULLIF(1,1)",gs_value::Value {});
    check("SELECT NULLIF(1,2)",integer(1));
    check("SELECT NULLIF(1,NULL)",integer(1));
    check("SELECT 1 BETWEEN 0 AND 2",boolean(1));
    check("SELECT 1 NOT BETWEEN 0 AND 2",boolean(0));
    check("SELECT NULL BETWEEN 0 AND 2",boolean(-1));
    check("SELECT 1 IN (NULL,2,1)",boolean(1));
    check("SELECT 1 IN (NULL,2)",boolean(-1));
    check("SELECT 1 NOT IN (2,3)",boolean(1));
    check("SELECT NULL IN (1,2)",boolean(-1));
    check("SELECT 1 IS DISTINCT FROM NULL",boolean(1));
    check("SELECT NULL IS NOT DISTINCT FROM CAST(NULL AS BIGINT)",boolean(1));
    check("SELECT NULL IS TRUE",boolean(0));
    check("SELECT NULL IS NOT FALSE",boolean(1));
    check("SELECT 1 IS NOT NULL",boolean(1));
    check("SELECT FALSE AND NULL",boolean(0));
    check("SELECT TRUE OR NULL",boolean(1));
    check("SELECT NOT NULL",boolean(-1));
    check("SELECT 'a%' LIKE 'a!%' ESCAPE '!'",boolean(1));
    check("SELECT '\xc3\xa9' LIKE '_'",boolean(1));
    check("SELECT 'ab' NOT LIKE 'a_'",boolean(0));
    check("SELECT 'a' LIKE 'a' ESCAPE 'xx'",boolean(0),1005);
    check("SELECT 'ab' || 'cd'",text("abcd"));
    reject("SELECT COALESCE(1,'x')",1004);
    reject("SELECT CASE WHEN 1 THEN 1 ELSE 2 END",1004);
    reject("SELECT CASE WHEN TRUE THEN 1 ELSE 'x' END",1004);
    reject("SELECT ABS()",1004);
    reject("SELECT SUBSTRING('a')",1004);
    reject("SELECT JSON_VALUE_DECIMAL('{}','',18)",1004);
}
fn scalar_families() {
    check("SELECT ABS(-9)",integer(9));
    check("SELECT SIGN(-1.0)",integer(-1));
    check("SELECT ROUND(1.355,2)",fixed(136,18,2));
    check("SELECT DECIMAL_DIV(1.0,8.0,2)",fixed(12,18,2));
    check("SELECT LENGTH('\xc3\xa9')",integer(1));
    check("SELECT OCTET_LENGTH('\xc3\xa9')",integer(2));
    check("SELECT LENGTH(X'0001')",integer(2));
    check("SELECT SUBSTRING('abcd',2,2)",text("bc"));
    check("SELECT SUBSTRING('abcd',3)",text("cd"));
    check("SELECT POSITION('bc','abcd')",integer(2));
    check("SELECT LOWER('AbC')",text("abc"));
    check("SELECT UPPER('AbC')",text("ABC"));
    check("SELECT TRIM(' a ')",text("a"));
    check("SELECT REPLACE('abab','ab','x')",text("xx"));
    check("SELECT CONCAT('ab','cd')",text("abcd"));
    check("SELECT HEX(X'00ff')",text("00ff"));
    check("SELECT UNHEX('00ff')",gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::BLOB), is_null: false, bytes: "\0\xff" });
    let date = gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::DATE), is_null: false, integer: 719163 };
    check("SELECT DATE_ADD_DAYS(DATE '1970-01-01',1)",date);
    check("SELECT DATE_DIFF_DAYS(DATE '1970-01-02',DATE '1970-01-01')",integer(1));
    let timestamp = gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::TIMESTAMP), is_null: false, integer: 2 };
    check("SELECT TIMESTAMP_ADD_MICROS(TIMESTAMP '1970-01-01T00:00:00Z',2)",timestamp);
    check("SELECT TIMESTAMP_DIFF_MICROS(TIMESTAMP '1970-01-01T00:00:00.000002Z',TIMESTAMP '1970-01-01T00:00:00Z')",integer(2));
    check("SELECT EXTRACT(YEAR FROM DATE '1970-01-01')",integer(1970));
    check("SELECT EXTRACT(MICROSECOND FROM TIMESTAMP '1970-01-01T00:00:00.000002Z')",integer(2));
    check("SELECT CURRENT_TIMESTAMP()",gs_value::Value { descriptor: timestamp.descriptor, is_null: false, integer: 1234567 });
    check("SELECT CURRENT_TIMESTAMP",gs_value::Value { descriptor: timestamp.descriptor, is_null: false, integer: 1234567 });
    reject("SELECT ROUND(1.0,:scale)",1004);
    reject("SELECT EXTRACT(HOUR FROM DATE '1970-01-01')",1004);
    reject("SELECT unknown_function(1)",1003);
}
fn json_families() {
    check("SELECT JSON_VALID('{\"a\":1}')",boolean(1));
    check("SELECT JSON_VALID('{\"a\":1,\"a\":2}')",boolean(0));
    check("SELECT JSON_VALID(NULL)",boolean(-1));
    check("SELECT JSON_EXISTS('{\"a\":null}','/a')",boolean(1));
    check("SELECT JSON_EXISTS('{}','/a')",boolean(0));
    check("SELECT JSON_TYPE('{\"a\":null}','/a')",text("null"));
    check("SELECT JSON_QUERY('{\"a\":[1, 2]}','/a')",text("[1, 2]"));
    check("SELECT JSON_VALUE_TEXT('{\"a\":\"a\\nb\"}','/a')",text("a\nb"));
    check("SELECT JSON_VALUE_BIGINT('1e2','')",integer(100));
    check("SELECT JSON_VALUE_BIGINT('-9223372036854775808','')",integer(-9223372036854775808));
    check("SELECT JSON_VALUE_DECIMAL('1.245','',4,2)",fixed(124,4,2));
    check("SELECT JSON_VALUE_DOUBLE('1.25','')",gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::DOUBLE), is_null: false, real: 1.25 });
    check("SELECT JSON_VALUE_BOOLEAN('true','')",boolean(1));
    check("SELECT JSON_VALUE_TEXT('{}','/a')",gs_value::Value { descriptor: text("").descriptor });
    check("SELECT JSON_VALUE_BIGINT('null','')",gs_value::Value {});
    check("SELECT JSON_VALUE_BIGINT('1.5','')",integer(0),1005);
    check("SELECT JSON_VALUE_BIGINT('\"1\"','')",integer(0),1004);
    check("SELECT JSON_QUERY('bad','')",text(""),1004);
    check("SELECT JSON_QUERY('{}','/~2')",text(""),1004);
    check("SELECT JSON_VALUE_TEXT('\"first\"','') || JSON_VALUE_TEXT('\"second\"','')",text("firstsecond"));
    check("SELECT CASE WHEN TRUE THEN 'ok' ELSE JSON_QUERY('bad','') END",text("ok"));
    reject("SELECT JSON_VALUE_DECIMAL('1','',19,2)",1004);
}
fn scope_and_metadata() {
    let bindings = [
        gs_binder::ColumnBinding { name: "x", qualifier: "outer", depth: 1, index: 0 },
        gs_binder::ColumnBinding { name: "x", qualifier: "local", depth: 0, index: 1 },
        gs_binder::ColumnBinding { name: "Mixed", qualifier: "T", depth: 0, index: 2 }
    ];
    let columns = [integer(10),integer(20),integer(30)];
    check("SELECT x",integer(20),0,gs_binder::unknown(),false,bindings,columns);
    check("SELECT \"outer\".x",integer(10),0,gs_binder::unknown(),false,bindings,columns);
    check("SELECT \"T\".\"Mixed\"",integer(30),0,gs_binder::unknown(),false,bindings,columns);
    reject("SELECT mixed",1003,bindings);
    let ambiguous = [
        gs_binder::ColumnBinding { name: "x", qualifier: "a", depth: 0, index: 0 },
        gs_binder::ColumnBinding { name: "x", qualifier: "b", depth: 0, index: 1 },
        gs_binder::ColumnBinding { name: "x", qualifier: "c", depth: 1, index: 2 }
    ];
    reject("SELECT x",1003,ambiguous);
    reject("SELECT CURRENT_TIMESTAMP()",1004,NO_COLUMNS,gs_binder::Options { mode: gs_binder::SCHEMA });
    reject("SELECT x",1004,bindings,gs_binder::Options { mode: gs_binder::DEFAULT });
    reject("SELECT CAST(:x AS BIGINT)",1004,NO_COLUMNS,gs_binder::Options { mode: gs_binder::SCHEMA });
    reject("SELECT 1+2",1011,NO_COLUMNS,gs_binder::Options { work: 1 });
    reject("SELECT 1+2",1011,NO_COLUMNS,gs_binder::Options { instructions: 1 });
    reject("SELECT 'abcd'",1011,NO_COLUMNS,gs_binder::Options { constant_bytes: 3 });
    check("SELECT 'a''b'",text("a'b"),0,gs_binder::unknown(),false,NO_COLUMNS,NO_VALUES,NO_VALUES,gs_binder::Options { constant_bytes: 3 });
    reject("SELECT 'a''b'",1011,NO_COLUMNS,gs_binder::Options { constant_bytes: 2 });
    let blob_bytes: u8[3] = [0,255,1];
    let blob = gs_value::Value { descriptor: gs_builtin::descriptor(gs_value::BLOB), is_null: false, bytes: blob_bytes };
    check("SELECT X'00ff01'",blob,0,gs_binder::unknown(),false,NO_COLUMNS,NO_VALUES,NO_VALUES,gs_binder::Options { constant_bytes: 3 });
    reject("SELECT X'00ff01'",1011,NO_COLUMNS,gs_binder::Options { constant_bytes: 2 });
    check("SELECT ''",text(""),0,gs_binder::unknown(),false,NO_COLUMNS,NO_VALUES,NO_VALUES,gs_binder::Options { constant_bytes: 0 });
    var ast = gs_parser::Ast {};
    let sql = "SELECT CASE WHEN TRUE THEN 1 ELSE 1/0 END, CURRENT_TIMESTAMP()";
    assert(gs_parser::parse(sql,ast).status == 0);
    let requests = [gs_binder::Request { node: selected(ast,0) },gs_binder::Request { node: selected(ast,1) }];
    var plan = gs_binder::Plan {};
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan).status == 0);
    assert(plan.expressions[0].effects.volatility == gs_binder::IMMUTABLE && plan.expressions[0].effects.may_error);
    assert(plan.expressions[0].effects.schema_safe && !plan.expressions[0].effects.row_dependent);
    assert(plan.expressions[1].effects.volatility == gs_binder::STABLE && !plan.expressions[1].effects.schema_safe);
}
fn shared_preparation_and_mappings() {
    var ast = gs_parser::Ast {};
    let sql = "SELECT :x, :x+1, CAST(:y AS TEXT)";
    assert(gs_parser::parse(sql,ast).status == 0);
    let requests = [gs_binder::Request { node: selected(ast,0) },gs_binder::Request { node: selected(ast,1) },gs_binder::Request { node: selected(ast,2) }];
    var plan = gs_binder::Plan {};
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan).status == 0);
    assert(plan.parameters.len == 2 && plan.parameter_types[0].tag == gs_value::BIGINT && plan.parameter_types[1].tag == gs_value::TEXT);
    assert(plan.names[plan.parameters[0].name_start..plan.parameters[0].name_end] == "x");
    var constants: gs_value::Value[>..] = [];
    for item in plan.constants { constants.push(gs_value::Value {}); }
    var registers: gs_value::Value[>..] = [];
    var defined: bool[>..] = [];
    for descriptor in plan.register_types { registers.push(gs_value::Value {}); defined.push(false); }
    var arena: u8[16] = [0;16];
    var workspace = gs_json::JsonWorkspace {};
    let cancellation = gs_expression::Cancellation {};
    let clock = gs_builtin::StatementClock {};
    let parameters = [integer(9),text("ok")];
    for i in 3 {
        let program, status = gs_binder::materialize(plan,i,constants);
        assert(status == 0);
        var execution = gs_expression::Execution { remaining: 1000000 };
        let result = gs_expression::execute(program,NO_VALUES,parameters,registers,defined,arena,execution,cancellation,workspace,clock);
        assert(result.status == 0);
        expect(result.value,if i == 0 { integer(9) } else if i == 1 { integer(10) } else { text("ok") });
    }
}
fn precomputed_mappings() {
    var ast = gs_parser::Ast {};
    var plan = gs_binder::Plan {};
    let mapped_sql = "SELECT (SELECT 1)+SUM(x)";
    assert(gs_parser::parse(mapped_sql,ast).status == 0);
    let root = selected(ast);
    let mappings = [gs_binder::NodeColumn { node: child(ast,root,0), index: 0, descriptor: gs_value::Type {} },
        gs_binder::NodeColumn { node: child(ast,root,1), index: 1, descriptor: gs_value::Type {} }];
    let mapped_requests = [gs_binder::Request { node: root }];
    assert(gs_binder::prepare(mapped_sql,ast,mapped_requests,NO_COLUMNS,mappings,plan).status == 0);
    assert(plan.expressions[0].effects.row_dependent && !plan.expressions[0].effects.schema_safe);
    var constants: gs_value::Value[0] = [];
    let program, status = gs_binder::materialize(plan,0,constants);
    assert(status == 0);
    var registers: gs_value::Value[3] = [gs_value::Value {};3];
    var defined: bool[3] = [false;3];
    var arena: u8[0] = [];
    var workspace = gs_json::JsonWorkspace {};
    var execution = gs_expression::Execution { remaining: 100000 };
    let cancellation = gs_expression::Cancellation {};
    let clock = gs_builtin::StatementClock {};
    let values = [integer(3),integer(4)];
    let result = gs_expression::execute(program,values,NO_VALUES,registers,defined,arena,execution,cancellation,workspace,clock);
    assert(result.status == 0);
    expect(result.value,integer(7));
}
fn parameter_limit() {
    var sql: u8[>..] = [];
    for byte in "SELECT " { sql.push(byte); }
    for i in 4096 {
        if i != 0 { sql.push(','); }
        for byte in "CAST(? AS BIGINT)" { sql.push(byte); }
    }
    var ast = gs_parser::Ast {};
    assert(gs_parser::parse(sql,ast).status == 0);
    var requests: gs_binder::Request[>..] = [];
    for i in 4096 { requests.push(gs_binder::Request { node: selected(ast,i) }); }
    var plan = gs_binder::Plan {};
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan).status == 0);
    for byte in ",CAST(? AS BIGINT)" { sql.push(byte); }
    assert(gs_parser::parse(sql,ast).status == 0);
    requests.clear();
    for i in 4097 { requests.push(gs_binder::Request { node: selected(ast,i) }); }
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan).status == 1011);
}
fn preparation_work_boundaries() {
    let queries: const u8[:][8] = [
        "SELECT 1+2", "SELECT CASE WHEN TRUE THEN 1 END",
        "SELECT CASE 2 WHEN 1 THEN 4 WHEN 2 THEN 7 ELSE 9 END",
        "SELECT COALESCE(CAST(NULL AS BIGINT),7,1/0)",
        "SELECT 7 IN (1,CAST(NULL AS BIGINT),7)",
        "SELECT 'abc' LIKE 'a%' ESCAPE '!'",
        "SELECT JSON_VALUE_TEXT('{\"x\":\"v\"}','/x')",
        "SELECT DECIMAL_DIV(1.2,2.0,2)"
    ];
    for sql in queries {
        var ast = gs_parser::Ast {}; assert(gs_parser::parse(sql,ast).status == 0);
        let requests = [gs_binder::Request { node: selected(ast) }];
        var plan = gs_binder::Plan {};
        let baseline = gs_binder::prepare(sql,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan);
        assert(baseline.status == 0 && baseline.work_used > 0);
        for budget in baseline.work_used {
            let limited = gs_binder::prepare(sql,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan,gs_binder::Options { work: budget });
            assert(limited.status == 1011 && limited.work_used <= budget);
        }
        let exact = gs_binder::prepare(sql,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan,gs_binder::Options { work: baseline.work_used });
        assert(exact.status == 0 && exact.work_used == baseline.work_used);
    }
    var sql: u8[>..] = []; sql.append("SELECT ");
    for i in 100000 { sql.push('0'); } sql.push('1');
    reject(sql,1011,NO_COLUMNS,gs_binder::Options { work: 256 });
    check(sql,integer(1),0,gs_binder::unknown(),false,NO_COLUMNS,NO_VALUES,NO_VALUES,gs_binder::Options { work: 1000000 });
    var negative: u8[>..] = []; negative.append("SELECT -");
    for i in 100000 { negative.push('0'); } negative.push('1');
    reject(negative,1011,NO_COLUMNS,gs_binder::Options { work: 256 });
    check(negative,integer(-1),0,gs_binder::unknown(),false,NO_COLUMNS,NO_VALUES,NO_VALUES,gs_binder::Options { work: 1000000 });
}
fn null_cast_domain() {
    let descriptor = gs_builtin::descriptor(gs_value::BLOB);
    let bindings = [gs_binder::ColumnBinding { name: "x", descriptor: descriptor }];
    let absent = [gs_value::Value { descriptor: descriptor }];
    check("SELECT CAST(x AS BIGINT)",gs_value::Value {},0,gs_binder::unknown(),false,bindings,absent);
    let present = [gs_value::Value { descriptor: descriptor, is_null: false, bytes: "x" }];
    check("SELECT CAST(x AS BIGINT)",integer(0),1004,gs_binder::unknown(),false,bindings,present);
}
fn relational_type_links() {
    let queries: const u8[:][7] = [
        "SELECT MIN(:x)+1", "SELECT SUM(:x)+1", "SELECT (SELECT :x)+1",
        "SELECT MAX(:x)+1.25", "SELECT AVG(CAST(:x AS BIGINT))+1e0",
        "SELECT AVG(:x)+1e0", "SELECT SUM(TRUE)+1"
    ];
    for i in queries.len {
        var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
        assert(gs_parser::parse(queries[i],ast).status == 0);
        let root = selected(ast); let operand = child(ast,root,0);
        var argument: i64 = -1;
        if i == 2 {
            for id in ast.nodes.len { if ast.nodes[id].kind == gs_parser::PARAMETER { argument = id; break; } }
        } else { argument = child(ast,operand,1); }
        let rule = if i == 1 || i == 6 { gs_binder::INPUT_SUM } else if i == 4 || i == 5 {
            gs_binder::INPUT_AVG } else { gs_binder::INPUT_SAME };
        let mappings = [gs_binder::NodeColumn { node: operand, index: 0, rule: rule, argument: argument }];
        let requests = [gs_binder::Request { node: root }];
        let prepared = gs_binder::prepare(queries[i],ast,requests,NO_COLUMNS,mappings,plan);
        if i >= 5 { assert(prepared.status == gs_binder::TYPE && plan.expressions.len == 0); }
        else {
            assert(prepared.status == 0 && plan.parameter_types.len == 1);
            let parameter = plan.parameter_types[0];
            if i == 3 { assert(parameter.tag == gs_value::DECIMAL && parameter.precision == 3 && parameter.scale == 2); }
            else { assert(parameter.tag == gs_value::BIGINT); }
            assert(plan.column_types[0].tag == (if i == 4 { gs_value::DOUBLE } else { parameter.tag }));
            assert(plan.expressions[0].effects.parameter_dependent);
        }
    }
    // The first expression cannot be prepared in isolation: a later request
    // supplies its parameter constraint through the existing shared solver.
    let sql = "SELECT AVG(:x), CAST(:x AS BIGINT)";
    var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
    assert(gs_parser::parse(sql,ast).status == 0);
    let average = selected(ast);
    let mappings = [gs_binder::NodeColumn { node: average, index: 0,
        rule: gs_binder::INPUT_AVG, argument: child(ast,average,1) }];
    let requests = [gs_binder::Request { node: average },gs_binder::Request { node: selected(ast,1) }];
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,mappings,plan).status == 0);
    assert(plan.parameter_types[0].tag == gs_value::BIGINT && plan.expressions[0].descriptor.tag == gs_value::DOUBLE);
}
fn count_and_fixed_result_effects() {
    var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
    let sql = "SELECT COUNT(NULL), COUNT(*)";
    assert(gs_parser::parse(sql,ast).status == 0);
    let count_null = selected(ast); let count_star = selected(ast,1);
    let mappings = [
        gs_binder::NodeColumn { node: count_null, index: 0, rule: gs_binder::INPUT_COUNT, argument: child(ast,count_null,1) },
        gs_binder::NodeColumn { node: count_star, index: 1, rule: gs_binder::INPUT_COUNT }
    ];
    let requests = [gs_binder::Request { node: count_null },gs_binder::Request { node: count_star }];
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,mappings,plan).status == 0);
    for expression in plan.expressions { assert(expression.descriptor.tag == gs_value::BIGINT); }
    let host_sql = "SELECT host(CURRENT_TIMESTAMP)";
    assert(gs_parser::parse(host_sql,ast).status == 0);
    let call = selected(ast); let argument = child(ast,call,1);
    let fixed = [gs_binder::NodeColumn { node: call, index: 0, descriptor: gs_value::Type {},
        effects: gs_binder::Effects {} }];
    let contextual = [gs_binder::Request { node: call },gs_binder::Request {
        node: argument, context: gs_value::Type { tag: gs_value::TIMESTAMP } }];
    assert(gs_binder::prepare(host_sql,ast,contextual,NO_COLUMNS,fixed,plan).status == 0);
    assert(plan.expressions[0].effects.volatility == gs_binder::STABLE && !plan.expressions[0].effects.schema_safe);
}
fn staged_external_constraints() {
    let sql = "SELECT pending(:x),CAST(:x AS BIGINT)";
    var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
    assert(gs_parser::parse(sql,ast).status == 0);
    let call = selected(ast); let argument = child(ast,call,1);
    let requests = [gs_binder::Request { node: call },gs_binder::Request { node: argument },
        gs_binder::Request { node: selected(ast,1) }];
    var mappings = [gs_binder::NodeColumn { node: call, index: 0, rule: gs_binder::INPUT_VARIABLE }];
    assert(gs_binder::constrain(sql,ast,requests,NO_COLUMNS,mappings,plan).status == 0);
    assert(plan.parameters.len == 1 && plan.parameters[0].descriptor.tag == gs_value::BIGINT);
    assert(!plan.bound_ready && plan.expressions.len == 0 && plan.parameter_types.len == 0);
    assert(gs_binder::compile(sql,ast,requests,plan).status == gs_binder::MISUSE);
    // A common result descriptor does not resolve an external signature or
    // allow accidentally publishing the partial plan.
    mappings[0].descriptor = gs_value::Type {};
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,mappings,plan).status == gs_binder::TYPE);
    assert(!plan.bound_ready && plan.expressions.len == 0);
    mappings[0].rule = gs_binder::INPUT_READY;
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,mappings,plan).status == 0);
    assert(plan.bound_ready && plan.parameter_types[0].tag == gs_value::BIGINT);
    let ambiguous = "SELECT pending(:x)+1";
    assert(gs_parser::parse(ambiguous,ast).status == 0);
    let root = selected(ast); let opaque = child(ast,root,0);
    let pending = [gs_binder::NodeColumn { node: opaque, index: 0,
        descriptor: gs_value::Type {}, rule: gs_binder::INPUT_VARIABLE }];
    let queries = [gs_binder::Request { node: root },gs_binder::Request { node: child(ast,opaque,1) }];
    assert(gs_binder::constrain(ambiguous,ast,queries,NO_COLUMNS,pending,plan).status == 0);
    assert(plan.parameters[0].descriptor.tag == 0 && plan.bound[root].descriptor.tag == gs_value::BIGINT);
    assert(!plan.bound_ready && plan.expressions.len == 0);
}
fn full_join_merged_types() {
    let queries: const u8[:][5] = [
        "SELECT COALESCE(CAST(1 AS DECIMAL(4,1)),CAST(2 AS DECIMAL(4,2)))",
        "SELECT COALESCE(CAST(1 AS DECIMAL(18,0)),CAST(2 AS DECIMAL(18,18)))",
        "SELECT COALESCE(CAST(1 AS DECIMAL(4,1)),:x),CAST(:x AS DECIMAL(4,2))",
        "SELECT COALESCE(1,NULL)",
        "SELECT COALESCE(1,TRUE)"
    ];
    for i in queries.len {
        var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
        assert(gs_parser::parse(queries[i],ast).status == 0);
        let merged = selected(ast);
        let mappings = [gs_binder::NodeColumn { node: merged, index: 0,
            rule: gs_binder::INPUT_JOIN_COALESCE, argument: child(ast,merged,1),
            alternate: child(ast,merged,2) }];
        var requests: gs_binder::Request[>..] = [];
        requests.push(gs_binder::Request { node: merged });
        if i == 2 { requests.push(gs_binder::Request { node: selected(ast,1) }); }
        let result = gs_binder::prepare(queries[i],ast,requests,NO_COLUMNS,mappings,plan);
        if i == 1 || i == 4 { assert(result.status == gs_binder::TYPE); }
        else {
            assert(result.status == 0);
            let descriptor = plan.expressions[0].descriptor;
            if i == 3 { assert(descriptor.tag == gs_value::BIGINT); }
            else { assert(descriptor.tag == gs_value::DECIMAL && descriptor.precision == 5 && descriptor.scale == 2); }
            if i == 2 { assert(plan.parameter_types[0].precision == 4 && plan.parameter_types[0].scale == 2); }
        }
    }
}
fn cast_fallback_inference() {
    let queries = [
        "SELECT CAST(:x AS TEXT),:x+1",
        "SELECT :x+1,CAST(:x AS TEXT)",
        "SELECT LOWER(:x),CAST(:x AS BIGINT)",
        "SELECT CAST(:x AS BIGINT),LOWER(:x)",
        "SELECT CAST(:x AS BIGINT),CAST(:x AS TEXT)",
        "SELECT CAST(:x AS TEXT),CAST(:x AS BIGINT)"
    ];
    for i in queries.len {
        var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
        assert(gs_parser::parse(queries[i],ast).status == 0);
        let requests = [gs_binder::Request { node: selected(ast) },gs_binder::Request { node: selected(ast,1) }];
        let prepared = gs_binder::prepare(queries[i],ast,requests,NO_COLUMNS,NO_MAPPINGS,plan);
        if i >= 4 {
            assert(prepared.status == gs_binder::TYPE && !plan.bound_ready && plan.expressions.len == 0);
            continue;
        }
        if prepared.status != 0 { print(queries[i]," prepare=",prepared.status," at=",prepared.start); }
        assert(prepared.status == 0 && plan.parameter_types.len == 1);
        let input_text = i == 2 || i == 3;
        assert(plan.parameter_types[0].tag == (if input_text { gs_value::TEXT } else { gs_value::BIGINT }));
        let parameters = [if input_text { text("7") } else { integer(7) }];
        var constants: gs_value::Value[>..] = [];
        for item in plan.constants { constants.push(gs_value::Value {}); }
        var registers: gs_value::Value[>..] = []; var defined: bool[>..] = [];
        for descriptor in plan.register_types { registers.push(gs_value::Value {}); defined.push(false); }
        var arena: u8[128] = [0;128]; var json = gs_json::JsonWorkspace {};
        let cancellation = gs_expression::Cancellation {}; let clock = gs_builtin::StatementClock {};
        for column in 2 {
            let program, materialized = gs_binder::materialize(plan,column,constants); assert(materialized == 0);
            var execution = gs_expression::Execution { remaining: 1000000 };
            let result = gs_expression::execute(program,NO_VALUES,parameters,registers,defined,arena,execution,cancellation,json,clock);
            assert(result.status == 0);
            let output_text = (i == 0 && column == 0) || (i == 1 && column == 1) ||
                (i == 2 && column == 0) || (i == 3 && column == 1);
            expect(result.value,if output_text { text("7") } else { integer(if i < 2 { 8 } else { 7 }) });
        }
    }
    let parameters = [integer(7)];
    check("SELECT CAST(+:x AS BIGINT)",integer(7),0,gs_binder::unknown(),false,NO_COLUMNS,NO_VALUES,parameters);
    check("SELECT CAST(:x+1 AS TEXT)",text("8"),0,gs_binder::unknown(),false,NO_COLUMNS,NO_VALUES,parameters);
}
fn cast_fallback_late_context() {
    let sql = "SELECT CAST(:x AS BIGINT),CAST(:x AS TEXT),:x=external";
    var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
    assert(gs_parser::parse(sql,ast).status == 0);
    let requests = [gs_binder::Request { node: selected(ast) },gs_binder::Request { node: selected(ast,1) },
        gs_binder::Request { node: selected(ast,2) }];
    var mappings = [gs_binder::NodeColumn { node: child(ast,selected(ast,2),1), index: 0, rule: gs_binder::INPUT_VARIABLE }];
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    assert(gs_binder::constrain_metered(sql,ast,requests,NO_COLUMNS,mappings,plan,gs_binder::Options {},meter,context,gs_work::uninterrupted).status == 0);
    assert(!plan.bound_ready && !gs_binder::known(plan.parameters[0].descriptor));
    mappings[0].descriptor = gs_builtin::descriptor(gs_value::TEXT); mappings[0].rule = gs_binder::INPUT_READY;
    assert(gs_binder::prepare(sql,ast,requests,NO_COLUMNS,mappings,plan).status == 0);
    assert(plan.parameter_types.len == 1 && plan.parameter_types[0].tag == gs_value::TEXT);
    var constants: gs_value::Value[>..] = [];
    for item in plan.constants { constants.push(gs_value::Value {}); }
    var registers: gs_value::Value[>..] = []; var defined: bool[>..] = [];
    for descriptor in plan.register_types { registers.push(gs_value::Value {}); defined.push(false); }
    var arena: u8[128] = [0;128]; var json = gs_json::JsonWorkspace {};
    let values = [text("7")]; let cancellation = gs_expression::Cancellation {}; let clock = gs_builtin::StatementClock {};
    for column in 3 {
        let program, materialized = gs_binder::materialize(plan,column,constants); assert(materialized == 0);
        var execution = gs_expression::Execution { remaining: 1000000 };
        let result = gs_expression::execute(program,values,values,registers,defined,arena,execution,cancellation,json,clock);
        assert(result.status == 0);
        expect(result.value,if column == 0 { integer(7) } else if column == 1 { text("7") } else { boolean(1) });
    }
}
fn generated_casts_do_not_hint() {
    let queries = [
        "SELECT CAST(:x AS TEXT)",
        "SELECT CAST(:x AS TEXT),CAST(:x AS BIGINT)",
        "SELECT CAST(:x AS BIGINT),CAST(:x AS TEXT)"
    ];
    for i in queries.len {
        var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
        assert(gs_parser::parse(queries[i],ast).status == 0);
        // The relational compiler marks synthesized scalar nodes with value=-1.
        ast.nodes[selected(ast)].value = -1;
        var requests: gs_binder::Request[>..] = [];
        requests.push(gs_binder::Request { node: selected(ast) });
        if i > 0 { requests.push(gs_binder::Request { node: selected(ast,1) }); }
        let result = gs_binder::prepare(queries[i],ast,requests,NO_COLUMNS,NO_MAPPINGS,plan);
        if i == 0 { assert(result.status == gs_binder::TYPE && !plan.bound_ready); }
        else {
            assert(result.status == 0 && plan.parameter_types.len == 1);
            assert(plan.parameter_types[0].tag == (if i == 1 { gs_value::BIGINT } else { gs_value::TEXT }));
        }
    }
}
fn hard_contexts_precede_cast_defaults() {
    let queries = [
        "SELECT CAST(:x AS BIGINT),CAST(:x AS TEXT),:x=external",
        "SELECT :x=external,CAST(:x AS TEXT),CAST(:x AS BIGINT)"
    ];
    for i in queries.len {
        var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
        assert(gs_parser::parse(queries[i],ast).status == 0);
        let requests = [gs_binder::Request { node: selected(ast) },gs_binder::Request { node: selected(ast,1) },
            gs_binder::Request { node: selected(ast,2) }];
        let comparison = selected(ast,if i == 0 { 2 } else { 0 });
        var mappings = [gs_binder::NodeColumn { node: child(ast,comparison,1), index: 0, rule: gs_binder::INPUT_VARIABLE }];
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        assert(gs_binder::constrain_hard_metered(queries[i],ast,requests,NO_COLUMNS,mappings,plan,
            gs_binder::Options {},meter,context,gs_work::uninterrupted).status == 0);
        assert(!gs_binder::known(plan.parameters[0].descriptor) && !gs_binder::known(plan.parameters[0].fallback));
        mappings[0].rule = gs_binder::INPUT_READY; mappings[0].descriptor = gs_builtin::descriptor(gs_value::TEXT);
        assert(gs_binder::prepare(queries[i],ast,requests,NO_COLUMNS,mappings,plan).status == 0);
        assert(plan.parameter_types.len == 1 && plan.parameter_types[0].tag == gs_value::TEXT && !plan.parameters[0].fallback_conflict);
    }
}
fn main() {
    literals_and_types(); lazy_and_predicates(); scalar_families(); json_families();
    scope_and_metadata(); shared_preparation_and_mappings(); parameter_limit();
    precomputed_mappings();
    preparation_work_boundaries(); null_cast_domain();
    relational_type_links(); count_and_fixed_result_effects();
    staged_external_constraints();
    full_join_merged_types();
    cast_fallback_inference();
    cast_fallback_late_context();
    generated_casts_do_not_hint();
    hard_contexts_precede_cast_defaults();
    print("typed scalar AST binding and bytecode consumer scenarios passed");
}
