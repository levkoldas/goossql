import goossql from "../../src";
import goossql.query_compile;
import goossql.query_canonical;
import goossql.host_pool;

extern fn host_definition(which: u32, out: gs_host_native::Definition&) = "gs_query_fixture_definition";
extern fn callback_count() -> u64 = "gs_query_fixture_callbacks";
struct Outcome {
    status: i32 = 0, start: i64 = 0, end: i64 = 0, columns: i64 = 0, parameters: i64 = 0,
    types: gs_value::Type[8] = [gs_value::Type {};8], parameter_types: gs_value::Type[8] = [gs_value::Type {};8],
    names: u8[256] = [0;256], name_end: i64[8] = [0;8], scans: i64 = 0, required_scan_fields: i64 = 0,
    joins: i64 = 0, groups: i64 = 0, windows: i64 = 0, window_stages: i64 = 0, is_recursive: bool = false
}
struct Check { broker: gs_memory::Broker&, owner: gs_memory::Handle, hosts: gs_query_catalog::Hosts& }
fn compile(schema: const gs_catalog::View&, hosts: gs_query_catalog::Hosts&, broker: gs_memory::Broker&, owner: gs_memory::Handle,
    sql: const u8[:], manifest: const u8[:] = "", options: gs_query_compile::Options = gs_query_compile::Options {}) -> Outcome {
    var lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,16777216,lease).status == 0);
    var outcome = Outcome {};
    {
        var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {};
        var workspace = gs_query_compile::Workspace {}; var plan = gs_relational::Plan {};
        var meter = gs_work::Meter { remaining: 16777216 }; var context = gs_work::Pure {};
        let result = gs_query_compile::prepare_bound_metered(sql,manifest,schema,hosts,workspace,ast,scalar,plan,options,broker,lease,meter,context,gs_work::uninterrupted);
        outcome.status = result.status; outcome.start = result.start; outcome.end = result.end;
        if result.status == 0 {
            assert(plan.root >= 0); let fields = plan.nodes[plan.root].fields; outcome.columns = fields.count;
            assert(fields.count <= 8 && plan.parameters.len <= 8); var name_length: i64 = 0;
            for i in fields.count {
                let field = plan.fields[plan.ids[fields.start + i]]; outcome.types[i] = field.descriptor;
                let spelling = plan.bytes[field.name.start..field.name.start + field.name.count]; assert(spelling.len <= 256 - name_length);
                outcome.names[name_length..name_length + spelling.len].move_from(spelling); name_length += spelling.len; outcome.name_end[i] = name_length;
            }
            outcome.parameters = plan.parameters.len;
            for i in plan.parameters.len { outcome.parameter_types[i] = plan.parameters[i].descriptor; }
            for node in plan.nodes {
                assert(gs_relational::contains(node.required,plan.ids.len));
                if node.kind == gs_relational::SCAN { outcome.scans += 1; outcome.required_scan_fields += node.required.count; }
            }
            outcome.joins = plan.joins.len; outcome.groups = plan.groups.len; outcome.windows = plan.windows.len;
            for cte in plan.ctes {
                assert(cte.scope_root >= 0 && cte.scope_root < plan.nodes.len);
                if cte.is_recursive { outcome.is_recursive = true; }
            }
            var stage = plan.root;
            while stage >= 0 {
                if plan.nodes[stage].kind == gs_relational::WINDOW { outcome.window_stages += 1; }
                stage = plan.nodes[stage].left;
            }
            // Every emitted scalar uses only its local ranges; parameter indices
            // alone intentionally retain the complete statement numbering.
            for expression in plan.expressions {
                for i in expression.instructions.count {
                    let op = plan.instructions[expression.instructions.start + i];
                    if op.destination >= 0 { assert(op.destination < expression.registers.count); }
                    if op.a >= 0 { assert(op.a < expression.registers.count); }
                    if op.b >= 0 { assert(op.b < expression.registers.count); }
                    if op.c >= 0 { assert(op.c < expression.registers.count); }
                    if op.opcode == gs_expression::LOAD_COLUMN { assert(op.index >= 0 && op.index < expression.inputs.count); }
                    if op.opcode == gs_expression::LOAD_CONSTANT { assert(op.index >= 0 && op.index < expression.constants.count); }
                }
            }
        } else { assert(plan.root == -1); }
    }
    assert(gs_host::release(broker,lease) == 0); return outcome;
}
fn checked(cache: gs_catalog::Cache&, check: Check&, sql: const u8[:], status: i32 = 0) -> Outcome {
    let schema = gs_catalog::view(cache); let outcome = compile(schema,check.hosts,check.broker,check.owner,sql);
    if outcome.status != status { print(sql," status=",outcome.status," expected=",status," at=",outcome.start); }
    assert(outcome.status == status); return outcome;
}
fn engine_check(check: Check&, store: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, schema: const gs_catalog::View&,
    old: const u8[:], bytes: const u8[:], phases: u32) -> i32 {
    let data = if bytes.len == 0 { old } else { bytes }; let record = gs_catalog::decode(data); if record.status != 0 { return record.status; }
    if record.kind == gs_catalog::TABLE {
        let root = gs_page::read_u64(gs_catalog::data(data,record,100),0);
        let tree = gs_btree::Tree { db: db, root: root, owner: record.id, kind: gs_page::TREE_TABLE };
        let node = gs_btree::node(store,broker,tree,root); if node.status != 0 { return node.status; }
        if node.header.type_id != gs_page::LEAF || node.header.item_count != 0 { return gs_catalog::CONSTRAINT; }
        return 0;
    }
    if record.kind == gs_catalog::VIEW {
        let outcome = compile(schema,check.hosts,check.broker,check.owner,gs_catalog::data(data,record,132),gs_catalog::data(data,record,131),gs_query_compile::Options { persisted: true });
        if outcome.status != 0 {
            print("persisted view binding status=",outcome.status," at=",outcome.start," sql=",gs_catalog::data(data,record,132));
            return outcome.status;
        }
        let columns = gs_catalog::data(data,record,130); var cursor = gs_catalog::list(columns,1024);
        if cursor.count != outcome.columns { return gs_catalog::CONSTRAINT; }
        for i in cursor.count {
            let span = gs_catalog::next(columns,cursor); let column = gs_catalog::decode_column(columns[span.offset..span.offset + span.length]);
            if !gs_cast::identical(column.descriptor,outcome.types[i]) { return gs_catalog::CONSTRAINT; }
        }
        return 0;
    }
    return gs_catalog::FORMAT_UNSUPPORTED;
}
// This fixture covers query binding, not canonical DDL verification.
fn engine_verify(check: Check&, store: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, schema: const gs_catalog::View&, bytes: const u8[:]) -> i32 {
    let record = gs_catalog::decode(bytes); if record.status != 0 { return record.status; }
    if record.kind == gs_catalog::VIEW {
        let outcome = compile(schema,check.hosts,check.broker,check.owner,gs_catalog::data(bytes,record,132),gs_catalog::data(bytes,record,131),gs_query_compile::Options { persisted: true });
        if outcome.status != 0 { return outcome.status; }
        let columns = gs_catalog::data(bytes,record,130); var cursor = gs_catalog::list(columns,1024);
        if cursor.count != outcome.columns { return gs_catalog::CONSTRAINT; }
        for i in cursor.count {
            let span = gs_catalog::next(columns,cursor); let column = gs_catalog::decode_column(columns[span.offset..span.offset + span.length]);
            if column.status != 0 { return column.status; }
            if !gs_cast::identical(column.descriptor,outcome.types[i]) { return gs_catalog::CONSTRAINT; }
        }
        return outcome.status;
    }
    if record.kind != gs_catalog::TABLE { return gs_catalog::FORMAT_UNSUPPORTED; }
    var ast = gs_parser::Ast {}; return gs_parser::parse(gs_catalog::data(bytes,record,4),ast).status;
}
fn put(fields: gs_catalog::Field[:], index: i64, pool: u8[:], used: i64&, tag: u16, bytes: const u8[:]) {
    fields[index] = gs_catalog::Field { tag,used,bytes.len }; pool[used..used + bytes.len].move_from(bytes); used += bytes.len;
}
fn number(fields: gs_catalog::Field[:], index: i64, pool: u8[:], used: i64&, tag: u16, value: u64, width: i64 = 8) {
    var bytes: u8[8] = [0;8]; assert(gs_page::write_uint_le(bytes,0,width,value) == 0); put(fields,index,pool,used,tag,bytes[..width]);
}
fn column(bytes: u8[:], id: u64, name: const u8[:], descriptor: gs_value::Type) -> i64 {
    gs_page::write_u64(bytes,0,id); gs_page::write_u32(bytes,8,0); assert(gs_value::encode_type(descriptor,bytes[12..20]) == 0);
    gs_page::write_u32(bytes,20,name.len as u32); bytes[24..24 + name.len].move_from(name);
    for i in 24 + name.len..36 + name.len { bytes[i] = 0; } return 36 + name.len;
}
fn table_record(output: u8[:], id: u64, root: u64, name: const u8[:], first: const u8[:], second: const u8[:], second_type: gs_value::Type) -> i64 {
    var fields: gs_catalog::Field[11] = [gs_catalog::Field {};11]; var pool: u8[4096] = [0;4096]; var used: i64 = 0;
    put(fields,0,pool,used,1,name); number(fields,1,pool,used,2,id - 15); number(fields,2,pool,used,3,1,4);
    var sql: u8[512] = [0;512]; var sql_length: i64 = 0;
    let pieces: const u8[:][9] = ["CREATE TABLE ",name," (",first," BIGINT,",second,if second_type.tag == gs_value::TEXT { " TEXT" } else { " BIGINT" },")",""];
    for piece in pieces { sql[sql_length..sql_length + piece.len].move_from(piece); sql_length += piece.len; }
    put(fields,3,pool,used,4,sql[..sql_length]); let empty: u8[4] = [0;4]; put(fields,4,pool,used,5,empty);
    number(fields,5,pool,used,100,root); number(fields,6,pool,used,101,1); number(fields,7,pool,used,102,1,4);
    var columns: u8[512] = [0;512]; gs_page::write_u32(columns,0,2); let a = column(columns[8..],1,first,gs_value::Type {});
    gs_page::write_u32(columns,4,a as u32); let b = column(columns[12 + a..],2,second,second_type); gs_page::write_u32(columns,8 + a,b as u32);
    put(fields,8,pool,used,103,columns[..12 + a + b]); var layouts: u8[32] = [0;32]; gs_page::write_u32(layouts,0,1);
    gs_page::write_u32(layouts,4,24); gs_page::write_u32(layouts,8,1); gs_page::write_u16(layouts,12,2); gs_page::write_u64(layouts,16,1); gs_page::write_u64(layouts,24,2);
    put(fields,9,pool,used,104,layouts); put(fields,10,pool,used,105,empty);
    let result = gs_catalog::encode(gs_catalog::TABLE,id,fields,pool[..used],output); assert(result.status == 0); return result.bytes;
}
fn view_record(output: u8[:], query: const u8[:], manifest: const u8[:]) -> i64 {
    var fields: gs_catalog::Field[8] = [gs_catalog::Field {};8]; var pool: u8[4096] = [0;4096]; var used: i64 = 0;
    put(fields,0,pool,used,1,"v"); number(fields,1,pool,used,2,3); number(fields,2,pool,used,3,1,4);
    var sql: u8[1024] = [0;1024]; let prefix = "CREATE VIEW v AS "; sql[..prefix.len].move_from(prefix); sql[prefix.len..prefix.len + query.len].move_from(query);
    put(fields,3,pool,used,4,sql[..prefix.len + query.len]); var dependencies: u8[172] = [0;172]; gs_page::write_u32(dependencies,0,6);
    for i in 6 {
        let at = 4 + i * 28; gs_page::write_u32(dependencies,at,24); gs_page::write_u64(dependencies,at + 4,if i < 3 { 16 as u64 } else { 17 as u64 });
        gs_page::write_u64(dependencies,at + 12,if i % 3 == 2 { gs_catalog::MAX_ID } else { (1 + i % 3) as u64 });
        gs_page::write_u32(dependencies,at + 20,gs_catalog::READ | gs_catalog::STRUCTURAL);
    }
    put(fields,4,pool,used,5,dependencies); var columns: u8[256] = [0;256]; gs_page::write_u32(columns,0,3); var offset: i64 = 4;
    let names: const u8[:][3] = ["a","b","c"];
    for i in 3 {
        let length = column(columns[offset + 4..],(i + 1) as u64,names[i],if i == 1 { gs_builtin::descriptor(gs_value::TEXT) } else { gs_value::Type {} });
        gs_page::write_u32(columns,offset,length as u32); offset += 4 + length;
    }
    put(fields,5,pool,used,130,columns[..offset]);
    put(fields,6,pool,used,131,manifest); put(fields,7,pool,used,132,query);
    let result = gs_catalog::encode(gs_catalog::VIEW,18,fields,pool[..used],output); assert(result.status == 0); return result.bytes;
}
fn cases(cache: gs_catalog::Cache&, check: Check&) {
    assert(checked(cache,check,"SELECT a FROM t").types[0].tag == gs_value::BIGINT);
    assert(checked(cache,check,"SELECT a FROM t").required_scan_fields == 1);
    assert(checked(cache,check,"SELECT 1 FROM t").required_scan_fields == 0);
    let missing = checked(cache,check,"SELECT missing FROM t",1003); assert(missing.start == 7 && missing.end == 14);
    checked(cache,check,"SELECT a FROM t JOIN u ON t.a=u.a",1003);
    checked(cache,check,"SELECT a AS x FROM t WHERE x=1",1003);
    checked(cache,check,"SELECT a AS x FROM t GROUP BY x",1003);
    checked(cache,check,"SELECT a AS x FROM t HAVING x=1",1003);
    checked(cache,check,"SELECT a AS x,x FROM t",1003);
    checked(cache,check,"SELECT t.a FROM t AS q",1003);
    checked(cache,check,"SELECT q.x FROM(SELECT 1 x,2 x) q",1003);
    checked(cache,check,"SELECT a AS x,b AS x FROM t ORDER BY x",1003);
    assert(checked(cache,check,"SELECT a AS x FROM t ORDER BY x").columns == 1);
    checked(cache,check,"SELECT a FROM t ORDER BY 2",1003);
    assert(checked(cache,check,"SELECT a FROM t ORDER BY (2)").columns == 1);
    assert(checked(cache,check,"SELECT a FROM t ORDER BY +2").columns == 1);
    checked(cache,check,"SELECT DISTINCT a FROM t ORDER BY b",1004);
    assert(checked(cache,check,"SELECT DISTINCT a+1 AS x FROM t ORDER BY a+1").columns == 1);
    assert(checked(cache,check,"SELECT DISTINCT SUM(a) FROM t ORDER BY SUM(a)").columns == 1);
    assert(checked(cache,check,"SELECT * FROM t FULL JOIN u USING(a)").columns == 3);
    let qualified = checked(cache,check,"SELECT t.* FROM t FULL JOIN u USING(a)");
    assert(qualified.columns == 2 && qualified.types[0].tag == gs_value::BIGINT && qualified.types[1].tag == gs_value::TEXT);
    assert(qualified.names[..qualified.name_end[0]] == "a");
    assert(checked(cache,check,"SELECT t.a,u.a,a FROM t FULL JOIN u USING(a)").columns == 3);
    let common_decimal = checked(cache,check,"SELECT * FROM(SELECT CAST(1 AS DECIMAL(4,1)) a) l FULL JOIN(SELECT CAST(1 AS DECIMAL(4,2)) a) r USING(a)");
    assert(common_decimal.types[0].tag == gs_value::DECIMAL && common_decimal.types[0].precision == 5 && common_decimal.types[0].scale == 2);
    let left_decimal = checked(cache,check,"SELECT * FROM(SELECT CAST(1 AS DECIMAL(4,1)) a) l LEFT JOIN(SELECT CAST(1 AS DECIMAL(4,2)) a) r USING(a)");
    assert(left_decimal.types[0].precision == 4 && left_decimal.types[0].scale == 1);
    let right_decimal = checked(cache,check,"SELECT * FROM(SELECT CAST(1 AS DECIMAL(4,1)) a) l RIGHT JOIN(SELECT CAST(1 AS DECIMAL(4,2)) a) r USING(a)");
    assert(right_decimal.types[0].precision == 4 && right_decimal.types[0].scale == 2);
    let shared_decimal = checked(cache,check,"SELECT a,CAST(:x AS DECIMAL(4,2)) FROM(SELECT CAST(1 AS DECIMAL(4,1)) a) l FULL JOIN(SELECT :x a) r USING(a)");
    assert(shared_decimal.types[0].precision == 5 && shared_decimal.types[0].scale == 2 && shared_decimal.parameter_types[0].precision == 4 && shared_decimal.parameter_types[0].scale == 2);
    checked(cache,check,"SELECT * FROM(SELECT CAST(1 AS DECIMAL(18,0)) a) l FULL JOIN(SELECT CAST(1 AS DECIMAL(18,18)) a) r USING(a)",1004);
    checked(cache,check,"SELECT * FROM t JOIN u USING(a,a)",1003);
    checked(cache,check,"SELECT * FROM t JOIN u USING(b)",1003);
    checked(cache,check,"SELECT * FROM t AS q JOIN u AS q ON TRUE",1003);
    assert(checked(cache,check,"SELECT a+1 FROM t GROUP BY a").groups == 1);
    assert(checked(cache,check,"SELECT a+1 FROM t GROUP BY (a+1)").groups == 1);
    checked(cache,check,"SELECT a FROM t GROUP BY a+1",1004);
    checked(cache,check,"SELECT b,COUNT(*) FROM t",1004);
    checked(cache,check,"SELECT SUM(COUNT(a)) FROM t",1004);
    checked(cache,check,"SELECT SUM(ROW_NUMBER() OVER()) FROM t",1004);
    checked(cache,check,"SELECT COUNT(a) FROM t WHERE COUNT(*)>0",1004);
    assert(checked(cache,check,"SELECT COUNT(DISTINCT a) FILTER(WHERE a>0) FROM t").types[0].tag == gs_value::BIGINT);
    assert(checked(cache,check,"SELECT SUM(SUM(a)) OVER() FROM t").types[0].tag == gs_value::BIGINT);
    assert(checked(cache,check,"SELECT ROW_NUMBER() OVER(ORDER BY 1) FROM t").types[0].tag == gs_value::BIGINT);
    checked(cache,check,"SELECT ROW_NUMBER() FROM t",1004);
    checked(cache,check,"SELECT SUM(DISTINCT a) OVER() FROM t",1002);
    assert(checked(cache,check,"SELECT SUM(a) OVER(ORDER BY a ROWS BETWEEN :n PRECEDING AND 2 FOLLOWING) FROM t").parameter_types[0].tag == gs_value::BIGINT);
    assert(checked(cache,check,"SELECT LAG(a,:n,0) OVER(ORDER BY a) FROM t").parameter_types[0].tag == gs_value::BIGINT);
    checked(cache,check,"SELECT LAG(a,a) OVER() FROM t",1004);
    let frames = checked(cache,check,"SELECT SUM(a) OVER(ORDER BY a ROWS 1 PRECEDING),SUM(a) OVER(ORDER BY a ROWS 2 PRECEDING) FROM t");
    assert(frames.columns == 2 && frames.window_stages == 1);
    assert(checked(cache,check,"SELECT (SELECT a) FROM t").types[0].tag == gs_value::BIGINT);
    assert(checked(cache,check,"SELECT (SELECT a FROM u) FROM t").columns == 1);
    assert(checked(cache,check,"SELECT (SELECT b FROM u) FROM t").types[0].tag == gs_value::TEXT);
    checked(cache,check,"SELECT (SELECT t.b FROM u AS t) FROM t",1003);
    assert(checked(cache,check,"SELECT (SELECT (SELECT q.x)),CAST(:p AS TEXT) FROM(SELECT :p AS x) q").types[0].tag == gs_value::TEXT);
    checked(cache,check,"SELECT (SELECT a FROM t JOIN u ON t.a=u.a) FROM t",1003);
    checked(cache,check,"SELECT q.a FROM t JOIN (SELECT t.a) q ON TRUE",1003);
    assert(checked(cache,check,"SELECT a NOT IN(SELECT a FROM u),EXISTS(SELECT a FROM u WHERE u.a=t.a) FROM t").types[0].tag == gs_value::BOOLEAN);
    checked(cache,check,"SELECT (SELECT a,b FROM t)",1004);
    let shared = checked(cache,check,"SELECT :x,(SELECT :x),MIN(:x)+1 FROM t");
    assert(shared.parameters == 1 && shared.parameter_types[0].tag == gs_value::BIGINT);
    let positional = checked(cache,check,"SELECT ?+1,(SELECT CAST(? AS TEXT)) LIMIT ? OFFSET ?");
    assert(positional.parameters == 4 && positional.parameter_types[0].tag == gs_value::BIGINT && positional.parameter_types[1].tag == gs_value::TEXT &&
        positional.parameter_types[2].tag == gs_value::BIGINT && positional.parameter_types[3].tag == gs_value::BIGINT);
    checked(cache,check,"SELECT CAST(:x AS BIGINT),CAST(:x AS TEXT)",1004);
    assert(checked(cache,check,"SELECT :x UNION ALL SELECT 1").parameter_types[0].tag == gs_value::BIGINT);
    assert(checked(cache,check,"SELECT 1 AS x UNION SELECT 2 INTERSECT SELECT 3 ORDER BY x").columns == 1);
    checked(cache,check,"SELECT 1 AS x UNION SELECT 2 ORDER BY (1)",1003);
    checked(cache,check,"SELECT 1 UNION SELECT 1,2",1004);
    assert(checked(cache,check,"WITH q AS(SELECT a FROM t) SELECT a FROM q").columns == 1);
    assert(checked(cache,check,"WITH RECURSIVE q AS(SELECT a FROM r),r AS(SELECT 1 AS a) SELECT a FROM q").columns == 1);
    assert(checked(cache,check,"WITH RECURSIVE q(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM q WHERE n<3) SELECT n FROM q").is_recursive);
    assert(checked(cache,check,"WITH RECURSIVE q(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM q WHERE n<3 ORDER BY 1 DESC LIMIT 2 OFFSET 1) SELECT n FROM q").is_recursive);
    checked(cache,check,"WITH RECURSIVE q(n) AS(SELECT 1 UNION SELECT n+1 FROM q) SELECT n FROM q",1004);
    checked(cache,check,"WITH RECURSIVE q(n) AS(SELECT 1 UNION ALL SELECT CAST(n AS TEXT) FROM q) SELECT n FROM q",1004);
    checked(cache,check,"WITH RECURSIVE q(n) AS(SELECT 1 UNION ALL SELECT COUNT(*) FROM q) SELECT n FROM q",1004);
    checked(cache,check,"WITH RECURSIVE q(n) AS(SELECT 1 UNION ALL SELECT ROW_NUMBER() OVER() FROM q) SELECT n FROM q",1004);
    checked(cache,check,"WITH RECURSIVE q AS(SELECT a FROM r),r AS(SELECT a FROM q) SELECT a FROM q",1004);
    checked(cache,check,"SELECT a FROM t LIMIT a",1003);
    checked(cache,check,"SELECT 1 LIMIT 'x'",1004);
    assert(checked(cache,check,"SELECT CASE WHEN FALSE THEN 1/0 ELSE 1 END").columns == 1);
    assert(checked(cache,check,"SELECT f(a) FROM t").types[0].tag == gs_value::TEXT);
    let overloaded = checked(cache,check,"SELECT f(:x),CAST(:x AS BIGINT)");
    assert(overloaded.types[0].tag == gs_value::TEXT && overloaded.parameter_types[0].tag == gs_value::BIGINT);
    let contextual_overloads: const u8[:][5] = [
        "SELECT f(:x),CAST(:x AS BIGINT),:x=t.b FROM t",
        "SELECT f(:x),:x=t.b,CAST(:x AS BIGINT) FROM t",
        "SELECT f(:x),CAST(:x AS BIGINT) FROM t ORDER BY :x=t.b",
        "SELECT f(:x),CAST(:x AS BIGINT),(SELECT :x=t.b) FROM t",
        "SELECT f(:x),CAST(:x AS BIGINT),CAST(:x AS TEXT),:x=t.b FROM t"
    ];
    for sql in contextual_overloads {
        let contextual = checked(cache,check,sql);
        assert(contextual.parameters == 1 && contextual.parameter_types[0].tag == gs_value::TEXT &&
            contextual.types[0].tag == gs_value::BIGINT);
    }
    let nested_host = checked(cache,check,"SELECT f(f(:x)),CAST(:x AS BIGINT)");
    assert(nested_host.parameter_types[0].tag == gs_value::BIGINT && nested_host.types[0].tag == gs_value::BIGINT);
    let nested_context = checked(cache,check,"SELECT f(f(:x)),CAST(:x AS BIGINT),(SELECT :x=t.b) FROM t");
    assert(nested_context.parameter_types[0].tag == gs_value::TEXT && nested_context.types[0].tag == gs_value::TEXT);
    let independent_hosts = checked(cache,check,"SELECT f(:x),f(:y),CAST(:x AS BIGINT),:y=t.b FROM t");
    assert(independent_hosts.parameter_types[0].tag == gs_value::BIGINT && independent_hosts.parameter_types[1].tag == gs_value::TEXT &&
        independent_hosts.types[0].tag == gs_value::TEXT && independent_hosts.types[1].tag == gs_value::BIGINT);
    checked(cache,check,"SELECT f(:x)+1",1004);
    let provider = checked(cache,check,"SELECT p.x,CAST(:x AS BIGINT) FROM p(:x) p");
    assert(provider.types[0].tag == gs_value::BIGINT && provider.parameters == 1);
    let provider_contexts: const u8[:][5] = [
        "SELECT p.x,CAST(:x AS TEXT) FROM p(:x) p LIMIT :x",
        "SELECT p.x,CAST(:x AS TEXT) FROM p(:x) p LIMIT 1 OFFSET :x",
        "SELECT p.x,CAST(:x AS TEXT),LAG(1,:x) OVER(ORDER BY p.x) FROM p(:x) p",
        "SELECT p.x,CAST(:x AS TEXT),LAG(1,1,:x) OVER(ORDER BY p.x) FROM p(:x) p",
        "SELECT p.x,CAST(:x AS TEXT),SUM(1) OVER(ORDER BY p.x ROWS BETWEEN :x PRECEDING AND CURRENT ROW) FROM p(:x) p"
    ];
    for sql in provider_contexts {
        let contextual = checked(cache,check,sql);
        assert(contextual.parameters == 1 && contextual.parameter_types[0].tag == gs_value::BIGINT &&
            contextual.types[0].tag == gs_value::BIGINT);
    }
    // Overloads intentionally differ in names, column count, AND descriptors.
    // The public preparation result must reflect TEXT, never the source CAST's
    // fallback BIGINT, regardless of select-list, FROM, CTE or set-term order.
    let provider_columns = [
        "SELECT p.x,CAST(:x AS BIGINT),:x=t.b FROM p(:x) p JOIN t ON TRUE",
        "SELECT p.x,:x=t.b,CAST(:x AS BIGINT) FROM p(:x) p JOIN t ON TRUE",
        "SELECT p.x,CAST(:x AS BIGINT),:x=t.b FROM t JOIN p(:x) p ON TRUE",
        "SELECT p.x,:x=b,CAST(:x AS BIGINT) FROM p(:x) p JOIN t ON TRUE",
        "SELECT p.text_only,CAST(:x AS BIGINT) FROM p(:x) p JOIN t ON :x=t.b",
        "SELECT p.text_only,CAST(:x AS BIGINT) FROM p(:x) p JOIN t ON TRUE WHERE :x=t.b",
        "SELECT p.x,CAST(:x AS BIGINT) FROM p(:x) p JOIN t ON TRUE ORDER BY :x=t.b",
        "SELECT p.x,CAST(:x AS BIGINT),(SELECT :x=t.b) FROM p(:x) p JOIN t ON TRUE",
        "SELECT p.x,CAST(:x AS BIGINT),CAST(:x AS TEXT),:x=t.b FROM p(:x) p JOIN t ON TRUE",
        "SELECT p.x,CAST(:x AS TEXT),CAST(:x AS BIGINT),:x=t.b FROM p(:x) p JOIN t ON TRUE",
        "SELECT p.text_only,CAST(:x AS BIGINT),:x=q.b FROM p(:x) p JOIN(SELECT b FROM t) q ON TRUE",
        "SELECT p.text_only,CAST(:x AS BIGINT),:x=q.b FROM(SELECT b FROM t) q JOIN p(:x) p ON TRUE",
        "WITH q AS(SELECT b FROM t),r AS(SELECT p.* FROM p(:x) p) SELECT r.text_only,CAST(:x AS BIGINT),:x=q.b FROM r JOIN q ON TRUE",
        "WITH r AS(SELECT p.* FROM p(:x) p),q AS(SELECT b FROM t) SELECT r.text_only,:x=q.b,CAST(:x AS BIGINT) FROM q JOIN r ON TRUE",
        "WITH q(renamed) AS(SELECT b FROM t) SELECT p.text_only,CAST(:x AS BIGINT),:x=q.renamed FROM p(:x) p JOIN q ON TRUE",
        "WITH t AS(SELECT '7' b) SELECT p.text_only,CAST(:x AS BIGINT),(SELECT :x=t.b FROM t) FROM p(:x) p",
        "SELECT p.text_only,CAST(:x AS BIGINT) FROM p(:x) p UNION ALL SELECT t.b,CAST(:x AS BIGINT) FROM t WHERE :x=t.b",
        "SELECT t.b,CAST(:x AS BIGINT) FROM t WHERE :x=t.b UNION ALL SELECT p.text_only,CAST(:x AS BIGINT) FROM p(:x) p"
    ];
    for sql in provider_columns {
        let inferred = checked(cache,check,sql);
        assert(inferred.parameters == 1 && inferred.parameter_types[0].tag == gs_value::TEXT &&
            inferred.types[0].tag == gs_value::TEXT);
    }
    let expanded_provider = checked(cache,check,"SELECT p.* FROM p(:x) p JOIN t ON :x=t.b");
    assert(expanded_provider.columns == 2 && expanded_provider.types[0].tag == gs_value::TEXT &&
        expanded_provider.types[1].tag == gs_value::TEXT && expanded_provider.names[expanded_provider.name_end[0]..expanded_provider.name_end[1]] == "text_only");
    let shadowed = checked(cache,check,"WITH t AS(SELECT a AS b FROM u) SELECT p.x,CAST(:x AS TEXT),:x=t.b FROM p(:x) p JOIN t ON TRUE");
    assert(shadowed.types[0].tag == gs_value::BIGINT && shadowed.parameter_types[0].tag == gs_value::BIGINT);
    let nested_provider = checked(cache,check,"SELECT p.x,CAST(:x AS BIGINT),:x=t.b FROM p(f(:x)) p JOIN t ON TRUE");
    assert(nested_provider.types[0].tag == gs_value::BIGINT && nested_provider.parameter_types[0].tag == gs_value::TEXT);
    let chained_provider = checked(cache,check,"SELECT p.text_only,:x=t.b,CAST(:x AS BIGINT) FROM t JOIN p(f(f(:x))) p ON TRUE");
    assert(chained_provider.types[0].tag == gs_value::TEXT && chained_provider.parameter_types[0].tag == gs_value::TEXT);
    let independent_providers = checked(cache,check,"SELECT l.x,r.text_only,CAST(:x AS TEXT),CAST(:y AS BIGINT),:x=t.a,:y=t.b FROM p(:x) l JOIN p(:y) r ON TRUE JOIN t ON TRUE");
    assert(independent_providers.parameters == 2 && independent_providers.parameter_types[0].tag == gs_value::BIGINT &&
        independent_providers.parameter_types[1].tag == gs_value::TEXT && independent_providers.types[0].tag == gs_value::BIGINT &&
        independent_providers.types[1].tag == gs_value::TEXT);
    checked(cache,check,"SELECT p.x,CAST(:x AS BIGINT),CAST(:x AS TEXT) FROM p(:x) p",1004);
    checked(cache,check,"SELECT p.x,CAST(:x AS TEXT),CAST(:x AS BIGINT) FROM p(:x) p",1004);
    checked(cache,check,"SELECT p.x,:x=t.a,:x=t.b FROM p(:x) p JOIN t ON TRUE",1004);
    checked(cache,check,"SELECT p.x,:x=t.b,:x=t.a FROM t JOIN p(:x) p ON TRUE",1004);
    checked(cache,check,"SELECT p.x,CAST(:x AS BIGINT),(SELECT :x=t.b FROM u t) FROM p(:x) p JOIN t ON TRUE",1003);
    checked(cache,check,"SELECT p.x,CAST(:x AS BIGINT),:x=t.b FROM p(:x) p JOIN t q ON TRUE",1003);
    checked(cache,check,"SELECT SUM(*) FROM t",1004);
    checked(cache,check,"SELECT LAG() OVER() FROM t",1004);
    checked(cache,check,"SELECT LEAD(*) OVER() FROM t",1004);
    checked(cache,check,"SELECT p.x FROM t JOIN p(t.a) p ON TRUE",1003);
    assert(callback_count() == 0);
}
fn regenerate(cache: gs_catalog::Cache&, check: Check&, query: const u8[:], bindings: const u8[:],
    output: gs_query_canonical::Canonical&, destination: gs_host::Lease, expected: i32 = 0) {
    var plan_lease = gs_host::Lease {}; var scratch_lease = gs_host::Lease {};
    assert(gs_host::admit(check.broker,check.owner,gs_memory::METADATA,1048576,plan_lease).status == 0);
    assert(gs_host::admit(check.broker,check.owner,gs_memory::METADATA,4194304,scratch_lease).status == 0);
    {
        let schema = gs_catalog::view(cache); var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {};
        var workspace = gs_query_compile::Workspace {}; var plan = gs_relational::Plan {};
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        let prepared = gs_query_compile::prepare_bound_metered(query,bindings,schema,check.hosts,workspace,ast,scalar,plan,gs_query_compile::Options {},check.broker,plan_lease,meter,context,gs_work::uninterrupted);
        assert(prepared.status == 0);
        let result = gs_query_canonical::regenerate_metered(schema,check.hosts,workspace,ast,scalar,plan,output,gs_query_compile::Options {},
            check.broker,destination,scratch_lease,meter,context,gs_work::uninterrupted);
        if result.status != expected { print(query," regeneration status=",result.status," expected=",expected); }
        assert(result.status == expected);
        if result.status == 0 {
            assert(output.ready && output.manifest.len >= 4);
            let rebound = compile(schema,check.hosts,check.broker,check.owner,output.sql,output.manifest,gs_query_compile::Options { persisted: true });
            let plain = compile(schema,check.hosts,check.broker,check.owner,output.sql,"",gs_query_compile::Options { persisted: true });
            let fields = plan.nodes[plan.root].fields; assert(rebound.status == 0 && plain.status == 0 && rebound.columns == fields.count && plain.columns == fields.count);
            var name_start: i64 = 0;
            for i in fields.count {
                let field = plan.fields[plan.ids[fields.start + i]];
                assert(gs_cast::identical(rebound.types[i],field.descriptor) && gs_cast::identical(plain.types[i],field.descriptor));
                assert(rebound.names[name_start..rebound.name_end[i]] == plan.bytes[field.name.start..field.name.start + field.name.count]);
                assert(plain.names[name_start..plain.name_end[i]] == rebound.names[name_start..rebound.name_end[i]]); name_start = rebound.name_end[i];
            }
        } else { assert(!output.ready && output.sql.len == 0 && output.manifest.len == 0); }
        assert(callback_count() == 0);
    }
    assert(gs_host::release(check.broker,scratch_lease) == 0 && gs_host::release(check.broker,plan_lease) == 0);
}
fn syntax_child(ast: const gs_parser::Ast&, node: i64, ordinal: i64) -> i64 {
    var edge = ast.nodes[node].first;
    for i in ordinal { if edge < 0 { return -1; } edge = ast.edges[edge].next; }
    return if edge < 0 { -1 } else { ast.edges[edge].child };
}
fn mutation_source(cache: gs_catalog::Cache&, check: Check&, sql: const u8[:], expected: i32 = 0,
    parameter: u16 = gs_value::BIGINT, target: gs_value::Type = gs_value::Type {}) -> Outcome {
    var lease = gs_host::Lease {}; assert(gs_host::admit(check.broker,check.owner,gs_memory::METADATA,16777216,lease).status == 0);
    var outcome = Outcome {};
    {
        var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {};
        var workspace = gs_query_compile::Workspace {}; var plan = gs_relational::Plan {};
        let parsed = gs_parser::parse(sql,ast); assert(parsed.status == 0 && ast.nodes[parsed.statement].kind == gs_parser::INSERT);
        var source: i64 = -1; var returning: i64 = -1; var edge = ast.nodes[parsed.statement].first;
        while edge >= 0 {
            let node = ast.edges[edge].child;
            if ast.nodes[node].kind == gs_parser::QUERY { source = node; }
            if ast.nodes[node].kind == gs_parser::RETURNING { returning = node; }
            edge = ast.edges[edge].next;
        }
        assert(source >= 0);
        // Same input owner as mutation compilation: unqualified target a and
        // qualified-only OLD.a. Source and RETURNING share this lexical scope.
        for byte in "aold" { plan.bytes.push(byte); }
        for i in 2 {
            plan.fields.push(gs_relational::Field { descriptor: target, object_id: 16, column_id: 1, operand: i,
                name: gs_relational::Span { 0,1 }, qualifier: if i == 0 { gs_relational::Span {} } else { gs_relational::Span { 1,3 } },
                visible: i == 0 });
            plan.operands.push(gs_relational::Operand { kind: gs_relational::COLUMN_INPUT, descriptor: target, source: i,
                effects: gs_binder::Effects { row_dependent: true } }); plan.ids.push(i);
        }
        var requests: gs_binder::Request[..] = [..8];
        if returning >= 0 {
            edge = ast.nodes[returning].first;
            while edge >= 0 { requests.push(gs_binder::Request { node: syntax_child(ast,ast.edges[edge].child,0) }); edge = ast.edges[edge].next; }
        }
        let schema = gs_catalog::view(cache); var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        let result, expressions = gs_query_compile::prepare_expressions_metered(sql,schema,check.hosts,
            gs_relational::Span { 0,2 },requests,0,workspace,ast,scalar,plan,
            gs_query_compile::Options { schema_epoch: 5, function_epoch: 7 },check.broker,lease,meter,context,
            source,gs_relational::Span { 0,1 },gs_work::uninterrupted);
        if result.status != expected { print(sql," mutation compile=",result.status," expected=",expected); }
        assert(result.status == expected); outcome.status = result.status;
        if result.status == 0 {
            assert(plan.root >= 0 && plan.schema_epoch == 5 && plan.function_epoch == 7);
            assert(expressions.count == requests.len && expressions.start >= 1);
            let output = plan.nodes[plan.root].fields; assert(output.count == 1);
            outcome.types[0] = plan.fields[plan.ids[output.start]].descriptor; outcome.columns = expressions.count;
            for i in expressions.count { outcome.types[i + 1] = plan.expressions[expressions.start + i].descriptor; }
            outcome.parameters = plan.parameters.len;
            if parameter == 0 { assert(plan.parameters.len == 0); }
            else { assert(plan.parameters.len == 1 && plan.parameters[0].descriptor.tag == parameter); outcome.parameter_types[0] = plan.parameters[0].descriptor; }
            for expression in plan.expressions {
                for pc in expression.instructions.count {
                    let instruction = plan.instructions[expression.instructions.start + pc];
                    if instruction.opcode == gs_expression::LOAD_PARAMETER { assert(instruction.index == 0); }
                }
            }
        } else { assert(plan.root == -1); }
        assert(callback_count() == 0);
    }
    assert(gs_host::release(check.broker,lease) == 0); return outcome;
}
fn mutation_sources(cache: gs_catalog::Cache&, check: Check&) {
    let shared = mutation_source(cache,check,"INSERT INTO t(a) SELECT :x RETURNING :x+1");
    assert(shared.columns == 1 && shared.types[0].tag == gs_value::BIGINT && shared.types[1].tag == gs_value::BIGINT);
    let cast = mutation_source(cache,check,"INSERT INTO t(a) SELECT CAST(:x AS BIGINT) RETURNING :x || 's'",0,gs_value::TEXT);
    assert(cast.types[0].tag == gs_value::BIGINT && cast.types[1].tag == gs_value::TEXT);
    mutation_source(cache,check,"INSERT INTO t(a) SELECT :x+1 RETURNING :x || 's'",gs_query_compile::TYPE);
    mutation_source(cache,check,"INSERT INTO t(a) SELECT :x RETURNING :x || 's'",gs_query_compile::TYPE);
    let decimal = gs_value::Type { tag: gs_value::DECIMAL, precision: 8, scale: 2 };
    let contextual_null = mutation_source(cache,check,"INSERT INTO t(a) SELECT NULL RETURNING 1",0,0,decimal);
    assert(gs_cast::identical(contextual_null.types[0],decimal));
    mutation_source(cache,check,"INSERT INTO t(a) SELECT :x");
    mutation_source(cache,check,"INSERT INTO t(a) SELECT 1,2 RETURNING 1",gs_query_compile::TYPE);
    mutation_source(cache,check,"INSERT INTO t(a) SELECT old.a RETURNING :x+1");
    let subquery = mutation_source(cache,check,"INSERT INTO t(a) SELECT :x RETURNING (SELECT :x+1),:x");
    assert(subquery.columns == 2 && subquery.types[1].tag == gs_value::BIGINT && subquery.types[2].tag == gs_value::BIGINT);
    mutation_source(cache,check,"INSERT INTO t(a) SELECT CAST(:x AS BIGINT) FROM p(:x) RETURNING :x || 's'",0,gs_value::TEXT);
}
fn run(registry: gs_host::Registry&, broker: gs_memory::Broker&, tracker: gs_native_budget::Tracker&, owner: gs_memory::Handle,
    metadata_lease: gs_host::Lease, scratch_lease: gs_host::Lease, receipts: gs_pager::Receipts&) {
    var hosts = gs_query_catalog::Hosts {}; var scratch_backing: u8[8192] = [0;8192]; let scratch = gs_host::align_buffer(scratch_backing);
    var ids: gs_host::Id[4] = [gs_host::Id {};4]; var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    for i in 4 {
        var definition = gs_host_native::Definition {}; host_definition(i as u32,definition);
        let registered = gs_host::register(registry,broker,tracker,definition,gs_host::Activity {}); assert(registered.status == 0); ids[i] = registered.id;
        assert(gs_query_catalog::append_host(registry,broker,ids[i],scratch,scratch_lease,metadata_lease,hosts,meter,context,gs_work::uninterrupted) == 0);
    }
    var check = Check { broker: broker, owner: owner, hosts: hosts };
    var store = gs_pager::Store {}; let identity = gs_format::Identity {}; let contract = gs_format::Contract { digest: [29;16] };
    let made = gs_pager::create(store,broker,owner,identity,contract,gs_pager::MEMORY_DEFAULT,gs_pager::DIRTY_DEFAULT); assert(made.status == 0);
    let db = made.index; var entries: gs_catalog::Entry[16] = [gs_catalog::Entry {};16]; var bytes: u8[32768] = [0;32768];
    var cache = gs_catalog::Cache { entries: entries, bytes: bytes }; var session = gs_catalog::Session {};
    assert(gs_catalog::open(store,broker,db,session,cache,check,engine_verify) == 0); assert(gs_pager::begin(store,broker,db) == 0);
    var record: u8[8192] = [0;8192]; var roots: u64[2] = [0;2];
    for i in 2 {
        assert(gs_pager::begin_statement(store,broker,db) == 0); let tree = gs_btree::create(store,broker,db,(16 + i) as u64,gs_page::TREE_TABLE); assert(tree.status == 0); roots[i] = tree.tree.root;
        let length = table_record(record,(16 + i) as u64,roots[i],if i == 0 { "t" } else { "u" },"a",if i == 0 { "b" } else { "c" },if i == 0 { gs_builtin::descriptor(gs_value::TEXT) } else { gs_value::Type {} });
        assert(gs_catalog::create(store,broker,session,cache,record[..length],gs_catalog::Name { bytes: if i == 0 { "t" } else { "u" } },check,engine_check,engine_verify) == 0); assert(gs_pager::commit_statement(store,broker,db) == 0);
    }
    cases(cache,check);
    mutation_sources(cache,check);
    resources(cache,check);
    large_literal(cache,check);
    var canonical_lease = gs_host::Lease {}; var renamed_lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,1048576,canonical_lease).status == 0);
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,1048576,renamed_lease).status == 0);
    {
    var saved = gs_query_canonical::Canonical {}; var renamed = gs_query_canonical::Canonical {};
    regenerate(cache,check,"SELECT * FROM t FULL JOIN u USING(a)","",saved,canonical_lease);
    let regeneration_cases: const u8[:][5] = [
        "SELECT t.* FROM t FULL JOIN u USING(a)",
        "SELECT a NOT IN(SELECT a FROM u) AS absent FROM t",
        "WITH q AS(SELECT * FROM t) SELECT * FROM q",
        "SELECT * FROM(SELECT CAST(1 AS DECIMAL(4,1)) a) l FULL JOIN(SELECT CAST(1 AS DECIMAL(4,2)) a) r USING(a)",
        "SELECT CASE WHEN FALSE THEN 1/0 ELSE 1 END AS x"
    ];
    for sql in regeneration_cases { regenerate(cache,check,sql,"",renamed,renamed_lease); gs_query_canonical::clear(renamed); }
    regenerate(cache,check,"SELECT f(a) FROM t","",renamed,renamed_lease,1004);
    assert(gs_pager::begin_statement(store,broker,db) == 0); let length = view_record(record,saved.sql,saved.manifest);
    assert(gs_catalog::create(store,broker,session,cache,record[..length],gs_catalog::Name { bytes: "v" },check,engine_check,engine_verify) == 0); assert(gs_pager::commit_statement(store,broker,db) == 0);
    assert(checked(cache,check,"SELECT a FROM v").types[0].tag == gs_value::BIGINT);
    assert(checked(cache,check,"SELECT * FROM v").columns == 3);
    assert(gs_pager::begin_statement(store,broker,db) == 0); var batch: u8[16384] = [0;16384];
    let table_length = table_record(batch,16,roots[0],"z","a_new","b",gs_builtin::descriptor(gs_value::TEXT));
    // Attribute-only rewrite reuses the manifest, so preserve its AST paths,
    // including the canonical ON expression's two parenthesis nodes.
    let view_length = view_record(batch[table_length..],"SELECT COALESCE(t.a_new,u.a) AS a,t.b AS b,u.c AS c FROM z AS t FULL JOIN u AS u ON ((t.a_new=u.a))",saved.manifest);
    let offsets = [0 as i64,table_length,table_length + view_length];
    let rename_status = gs_catalog::rename(store,broker,session,cache,batch[..table_length + view_length],offsets,16,gs_catalog::Name { bytes: "z" },check,engine_check,engine_verify);
    if rename_status != 0 { print("rename status=",rename_status," prior SQL=",saved.sql); }
    assert(rename_status == 0);
    assert(gs_pager::commit_statement(store,broker,db) == 0); assert(checked(cache,check,"SELECT a FROM v").types[0].tag == gs_value::BIGINT);
    checked(cache,check,"SELECT a_new FROM v",1003);
    regenerate(cache,check,saved.sql,saved.manifest,renamed,renamed_lease);
    let schema = gs_catalog::view(cache); let preserved = compile(schema,hosts,broker,owner,saved.sql,saved.manifest);
    assert(preserved.status == 0 && preserved.columns == 3 && preserved.names[..preserved.name_end[0]] == "a");
    assert(gs_pager::commit(store,broker,db) == 0); assert(callback_count() == 0);
    }
    assert(gs_host::release(broker,renamed_lease) == 0 && gs_host::release(broker,canonical_lease) == 0);
    for id in ids { assert(gs_host::unregister(registry,broker,tracker,id,gs_host::Activity {}).status == 0); }
    assert(gs_pager::retire(store,broker,receipts) == 0);
}
struct Interrupted { polls: i64 = 0 }
fn interrupt(context: Interrupted&) -> i32 { context.polls += 1; return gs_work::CANCELLED; }
struct DelayedInterruption { polls: i64 = 0, after: i64 = 1 }
fn interrupt_later(context: DelayedInterruption&) -> i32 {
    context.polls += 1; return if context.polls >= context.after { gs_work::CANCELLED } else { 0 };
}
fn resources(cache: gs_catalog::Cache&, check: Check&) {
    let schema = gs_catalog::view(cache);
    let capacities: u64[6] = [4096,16384,32768,65536,262144,1048576];
    for i in capacities.len {
        var lease = gs_host::Lease {}; assert(gs_host::admit(check.broker,check.owner,gs_memory::METADATA,capacities[i],lease).status == 0);
        {
            var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {}; var workspace = gs_query_compile::Workspace {}; var plan = gs_relational::Plan {};
            let result = gs_query_compile::prepare("SELECT a+1 AS x FROM t",schema,check.hosts,workspace,ast,scalar,plan,check.broker,lease);
            assert(result.status == 0 || result.status == gs_query_compile::LIMIT);
            if i == 0 { assert(result.status == gs_query_compile::LIMIT && plan.root == -1); }
            if i == capacities.len - 1 {
                assert(result.status == 0); let retained = workspace.charged;
                gs_query_compile::reset(workspace,plan,ast,scalar);
                assert(gs_query_compile::prepare("SELECT a+1 AS x FROM t",schema,check.hosts,workspace,ast,scalar,plan,check.broker,lease).status == 0);
                assert(workspace.charged == retained);
                gs_query_compile::reset(workspace,plan,ast,scalar);
                var meter = gs_work::unlimited(); var context = Interrupted {};
                let cancelled = gs_query_compile::prepare_metered("SELECT 1",schema,check.hosts,workspace,ast,scalar,plan,gs_query_compile::Options {},check.broker,lease,meter,context,interrupt);
                assert(cancelled.status == gs_work::CANCELLED && context.polls == 1 && plan.root == -1);
            }
            gs_query_compile::reset(workspace,plan,ast,scalar);
            let sql = "WITH r AS(SELECT p.* FROM p(:x) p),q AS(SELECT b FROM t) SELECT r.text_only,CAST(:x AS BIGINT),:x=q.b FROM r JOIN q ON TRUE";
            let inferred = gs_query_compile::prepare(sql,schema,check.hosts,workspace,ast,scalar,plan,check.broker,lease);
            assert(inferred.status == 0 || inferred.status == gs_query_compile::LIMIT);
            if inferred.status != 0 { assert(plan.root == -1); }
            if i == capacities.len - 1 {
                assert(inferred.status == 0 && plan.parameters[0].descriptor.tag == gs_value::TEXT);
                let retained = workspace.charged;
                gs_query_compile::reset(workspace,plan,ast,scalar);
                var counted_meter = gs_work::Meter { remaining: 16777216, interval: 1 };
                var counted_context = DelayedInterruption { after: 9223372036854775807 };
                let warm = gs_query_compile::prepare_metered(sql,schema,check.hosts,workspace,ast,scalar,plan,
                    gs_query_compile::Options {},check.broker,lease,counted_meter,counted_context,interrupt_later);
                assert(warm.status == 0);
                assert(workspace.charged == retained);
                // Work units and poll invocations differ; measure the warmed
                // operation with the same interval used by cancellation trials.
                let boundaries = [1 as i64,counted_context.polls / 2,counted_context.polls - 1];
                for after in boundaries {
                    gs_query_compile::reset(workspace,plan,ast,scalar);
                    var meter = gs_work::Meter { remaining: 16777216, interval: 1 };
                    var context = DelayedInterruption { after: after };
                    let cancelled = gs_query_compile::prepare_metered(sql,schema,check.hosts,workspace,ast,scalar,plan,
                        gs_query_compile::Options {},check.broker,lease,meter,context,interrupt_later);
                    if cancelled.status != gs_work::CANCELLED || context.polls != after || plan.root != -1 {
                        print("provider cancellation: status=",cancelled.status," polls=",context.polls,
                            " expected_polls=",after," root=",plan.root," diagnostic_work=",cancelled.work_used);
                    }
                    assert(cancelled.status == gs_work::CANCELLED && context.polls == after && plan.root == -1);
                }
                gs_query_compile::reset(workspace,plan,ast,scalar);
                let limited = gs_query_compile::prepare(sql,schema,check.hosts,workspace,ast,scalar,plan,check.broker,lease,
                    gs_query_compile::Options { scalar: gs_binder::Options { work: warm.work_used / 2 } });
                assert(limited.status == gs_work::LIMIT && plan.root == -1 && callback_count() == 0);
            }
        }
        assert(gs_host::release(check.broker,lease) == 0);
    }
}
fn large_literal(cache: gs_catalog::Cache&, check: Check&) {
    var lease = gs_host::Lease {}; assert(gs_host::admit(check.broker,check.owner,gs_memory::METADATA,8388608,lease).status == 0);
    {
        var sql: u8[1048576] = ['x';1048576]; let prefix = "SELECT '"; let suffix = "' AS payload";
        sql[..prefix.len].move_from(prefix); sql[sql.len - suffix.len..].move_from(suffix);
        let schema = gs_catalog::view(cache); var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {};
        var workspace = gs_query_compile::Workspace {}; var plan = gs_relational::Plan {};
        let result = gs_query_compile::prepare(sql,schema,check.hosts,workspace,ast,scalar,plan,check.broker,lease,
            gs_query_compile::Options { scalar: gs_binder::Options { work: 67108864 } });
        assert(result.status == 0 && plan.root >= 0 && gs_parser::storage_bytes(ast) <= 24576);
        let fields = plan.nodes[plan.root].fields; assert(fields.count == 1 && plan.fields[plan.ids[fields.start]].descriptor.tag == gs_value::TEXT);
        assert(workspace.charged <= lease.capacity);
    }
    assert(gs_host::release(check.broker,lease) == 0);
}
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9101,0) == 0);
    var native_owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var tracker = gs_native_budget::Tracker {}; var error = gs_native::Error {};
    assert(gs_native::init(error) == 0); assert(gs_native_budget::attach(broker,tracker,native_owner).status == 0);
    var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var accounting = gs_host_pool::Accounting {};
    var receipts = gs_pager::Receipts {};
    {
        var pool = gs_host_pool::Pool {}; assert(gs_host_pool::init(pool,accounting,broker,owner,9102) == 0);
        let created = gs_host_pool::create_registry(pool,accounting,broker,owner,9103);
        assert(created.status == 0); var handle = created.handle;
        let registry .= pool.contexts[gs_host_pool::registry_index(pool,broker,handle)];
        var metadata = gs_host::Lease {}; var scratch = gs_host::Lease {};
        assert(gs_host::admit(broker,owner,gs_memory::METADATA,1048576,metadata).status == 0); assert(gs_host::admit(broker,owner,gs_memory::QUERY,1048576,scratch).status == 0);
        run(registry,broker,tracker,owner,metadata,scratch,receipts);
        assert(gs_host::release(broker,scratch) == 0 && gs_host::release(broker,metadata) == 0);
        assert(gs_host::close(registry,broker,gs_host::Activity {}) == 0);
        assert(gs_host_pool::release_registry(pool,broker,handle) == 0);
        assert(gs_host_pool::retire(pool,accounting,broker) == 0);
    }
    assert(gs_pager::finish_after_scope(receipts,broker) == 0);
    assert(gs_host_pool::finish_after_scope(accounting,broker) == 0);
    assert(gs_memory::close(broker,owner) == 0); assert(gs_native_budget::shutdown(broker,tracker).status == 0); assert(gs_memory::close(broker,native_owner) == 0);
    print("query compiler semantic catalog, scopes, stages, parameters and prepare safety passed");
}
