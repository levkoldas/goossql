import goossql from "../../src";
import goossql.parser;
import goossql.lexer;

fn accepts(sql: const u8[:]) {
    var ast = gs_parser::Ast {};
    let result = gs_parser::parse(sql,ast);
    if result.status != 0 { print(sql, " status=", result.status, " at ", result.start); }
    assert(result.status == 0);
    assert(result.statement == ast.statement && ast.statement >= 0);
    for i in ast.nodes.len {
        let node = ast.nodes[i];
        assert(node.start >= 0 && node.end >= node.start && node.end <= sql.len);
        assert(node.token >= 0 && node.token < ast.tokens.len);
        var edge = node.first;
        var count: i64 = 0;
        while edge >= 0 {
            assert(edge < ast.edges.len);
            assert(ast.edges[edge].child >= 0 && ast.edges[edge].child < ast.nodes.len);
            count += 1; assert(count <= ast.edges.len);
            if ast.edges[edge].next < 0 { assert(edge == node.last); }
            edge = ast.edges[edge].next;
        }
    }
}
fn rejects(sql: const u8[:], status: i32) {
    var ast = gs_parser::Ast {};
    let result = gs_parser::parse(sql,ast);
    if result.status != status { print(sql, " status=", result.status, " expected=", status); }
    assert(result.status == status);
    assert(ast.statement == -1 && result.statement == -1);
    assert(result.start >= 0 && result.end >= result.start && result.end <= sql.len);
}
fn child(ast: gs_parser::Ast&, parent: i64, ordinal: i64) -> i64 {
    var edge = ast.nodes[parent].first;
    for i in ordinal { assert(edge >= 0); edge = ast.edges[edge].next; }
    assert(edge >= 0); return ast.edges[edge].child;
}
fn selected(ast: gs_parser::Ast&) -> i64 {
    let select = child(ast,ast.statement,0);
    let items = child(ast,select,0);
    return child(ast,child(ast,items,0),0);
}
fn tree_shapes() {
    var ast = gs_parser::Ast {};
    assert(gs_parser::parse("SELECT 1+2*3||4",ast).status == 0);
    let concat = selected(ast);
    assert(ast.tokens[ast.nodes[concat].token].kind == gs_lexer::CONCAT);
    let add = child(ast,concat,0);
    assert(ast.tokens[ast.nodes[add].token].kind == '+');
    let multiply = child(ast,add,1);
    assert(ast.tokens[ast.nodes[multiply].token].kind == '*');
    assert(gs_parser::parse("SELECT NOT a = b AND c OR d",ast).status == 0);
    let disjunction = selected(ast);
    let conjunction = child(ast,disjunction,0);
    let negate = child(ast,conjunction,0);
    assert(ast.nodes[negate].kind == gs_parser::UNARY);
    assert(ast.nodes[child(ast,negate,0)].kind == gs_parser::BINARY);
    assert(gs_parser::parse("SELECT 1 UNION SELECT 2 INTERSECT SELECT 3 EXCEPT SELECT 4",ast).status == 0);
    let except = child(ast,ast.statement,0);
    let union = child(ast,except,0);
    let intersect = child(ast,union,1);
    assert(ast.nodes[except].kind == gs_parser::SET_QUERY);
    assert(ast.nodes[union].kind == gs_parser::SET_QUERY);
    assert(ast.nodes[intersect].kind == gs_parser::SET_QUERY);
    assert(gs_parser::parse("SELECT :x, :x",ast).status == 0);
    assert(gs_parser::parse("SELECT ?, ?",ast).status == 0);
    var parameters: i64 = 0;
    for i in ast.nodes.len {
        if ast.nodes[i].kind == gs_parser::PARAMETER {
            parameters += 1; assert(ast.nodes[i].value == parameters);
        }
    }
    assert(parameters == 2);
    assert(gs_parser::parse(" /*a*/ SELECT 1; --done",ast).status == 0);
    assert(ast.nodes[ast.statement].start == 7 && ast.nodes[ast.statement].end == 15);
    let failure = gs_parser::parse("SELECT 1 +",ast);
    assert(failure.status == 1001 && failure.start == 10 && failure.end == 10);
}
fn decoding() {
    var ast = gs_parser::Ast {};
    let sql = "AbC \"a\"\"B''c\" 'it''s\"\"ok'";
    assert(gs_lexer::lex(sql,ast.tokens,gs_lexer::LexLimits {}).status == 0);
    var bytes: u8[>..] = [];
    assert(gs_parser::decode(sql,ast.tokens[0],bytes) == 0);
    assert(bytes == "abc"); bytes.clear();
    assert(gs_parser::decode(sql,ast.tokens[1],bytes) == 0);
    assert(bytes == "a\"B''c"); bytes.clear();
    assert(gs_parser::decode(sql,ast.tokens[2],bytes) == 0);
    assert(bytes == "it's\"\"ok");
    assert(gs_parser::decode(sql,ast.tokens[3],bytes) == 1016);
}
fn budgets() {
    var ast = gs_parser::Ast {};
    assert(gs_parser::parse("SELECT 1",ast,gs_parser::ParseLimits { nodes: 1 }).status == 1011);
    assert(gs_parser::parse("SELECT 1",ast,gs_parser::ParseLimits { edges: 0 }).status == 1011);
    assert(gs_parser::parse("SELECT 1",ast,gs_parser::ParseLimits { tokens: 2 }).status == 1011);
    assert(gs_parser::parse("SELECT 1",ast,gs_parser::ParseLimits { sql_bytes: 7 }).status == 1011);
    assert(gs_parser::parse("SELECT abc",ast,gs_parser::ParseLimits { identifier_bytes: 2 }).status == 1011);
    assert(gs_parser::parse("SELECT (((1)))",ast,gs_parser::ParseLimits { nesting: 4 }).status == 1011);
    assert(gs_parser::parse("EXPLAIN EXPLAIN SELECT 1",ast,gs_parser::ParseLimits { nesting: 2 }).status == 1011);
    assert(gs_parser::parse("SELECT 1",ast,gs_parser::ParseLimits { nesting: 257 }).status == 1016);
    assert(gs_parser::parse("SELECT 1",ast).status == 0);
}
fn storage_admission() {
    var ast = gs_parser::Ast {};
    assert(gs_parser::parse("SELECT 1",ast).status == 0);
    let needed = gs_parser::storage_bytes(ast);
    assert(needed > 4096 && needed <= 32768);
    assert(gs_parser::parse("SELECT 1",ast,gs_parser::ParseLimits { metadata_bytes: needed - 1 }).status == gs_parser::LIMIT);
    assert(ast.statement == -1 && gs_parser::storage_bytes(ast) == needed);
    assert(gs_parser::parse("SELECT 1",ast,gs_parser::ParseLimits { metadata_bytes: needed }).status == 0);
    var source: u8[>..] = []; source.append("SELECT '");
    for i in 1048567 { source.push('a'); } source.push('\'');
    assert(source.len == 1048576);
    // A maximal-sized literal occupies three source-backed tokens, not memory
    // proportional to its payload. No separate measurement/relex pass occurs.
    assert(gs_parser::parse(source,ast,gs_parser::ParseLimits { metadata_bytes: needed }).status == 0);
    assert(gs_parser::storage_bytes(ast) == needed);
    var lexical_only: u8[>..] = []; lexical_only.append("SELECT ");
    for i in 4096 { lexical_only.append("1,"); } lexical_only.push('!');
    var retained = gs_parser::Ast {};
    assert(gs_parser::parse(lexical_only,retained).status == gs_parser::SYNTAX);
    assert(retained.tokens.len > 4096 && retained.nodes.len == 0);
    let previous = gs_parser::storage_bytes(retained);
    assert(gs_parser::parse("SELECT 1",retained,gs_parser::ParseLimits { metadata_bytes: previous }).status == gs_parser::LIMIT);
    assert(gs_parser::storage_bytes(retained) == previous && retained.statement == -1);
    assert(gs_parser::parse("SELECT 1",retained,gs_parser::ParseLimits { metadata_bytes: previous + 12288 }).status == 0);
    assert(gs_parser::storage_bytes(retained) == previous + 12288);
}

fn join_input_bound() {
    var sql: u8[>..] = [];
    for byte in "SELECT 1 FROM (t" { sql.push(byte); }
    for i in 63 { for byte in " CROSS JOIN t" { sql.push(byte); } }
    sql.push(')'); accepts(sql);
    for byte in " CROSS JOIN t" { sql.push(byte); }
    rejects(sql,gs_parser::LIMIT);
    sql.clear();
    // Each derived SELECT owns its own FROM input count. Its parent counts
    // the derived relation only once, regardless of how many it joins.
    for byte in "SELECT 1 FROM (SELECT 1 FROM t" { sql.push(byte); }
    for i in 63 { for byte in " CROSS JOIN t" { sql.push(byte); } }
    for byte in ") q CROSS JOIN t" { sql.push(byte); }
    accepts(sql);
}

fn main() {
    accepts("SELECT *, t.*, a AS x, b y FROM t WHERE a BETWEEN 1 AND 3 AND b NOT IN (2,4) GROUP BY a,b HAVING count(*) > 1 ORDER BY a DESC NULLS LAST,b ASC LIMIT 20 OFFSET 2;");
    accepts("SELECT NULL,TRUE,FALSE,1,1.5,2e3,'a',X'00',DATE '2026-01-01',TIMESTAMP '2026-01-01T00:00:00Z'");
    accepts("SELECT -9223372036854775808, +1, 2%1, 3/2, 4-2, a<=b, a>=b, a<>b, a!=b, a LIKE 'x', a NOT LIKE 'y', a IS NOT NULL");
    accepts("SELECT a IS DISTINCT FROM b, a IS NOT DISTINCT FROM b, a LIKE :pattern ESCAPE :escape");
    accepts("SELECT EXTRACT(YEAR FROM DATE '2026-01-01'), EXTRACT(MICROSECOND FROM ts) FROM t");
    accepts("SELECT sum(a) OVER (ROWS BETWEEN :before PRECEDING AND :after FOLLOWING) FROM t");
    accepts("SELECT CASE a WHEN 1 THEN 2 WHEN 3 THEN 4 ELSE 5 END, CASE WHEN a IS TRUE THEN CAST(1 AS DECIMAL(18,2)) END, coalesce(a,b), nullif(a,b) FROM t");
    accepts("SELECT (SELECT a FROM t), EXISTS(SELECT 1), a IN (SELECT b FROM t), a NOT BETWEEN 2 AND 4");
    accepts("SELECT a FROM a INNER JOIN b ON a.id=b.id LEFT OUTER JOIN c USING(id) RIGHT JOIN d USING(id) FULL OUTER JOIN e ON e.id=a.id CROSS JOIN f");
    accepts("SELECT t.a FROM (SELECT a FROM t) AS t JOIN (a JOIN b USING(id)) ON t.a=a.id");
    accepts("SELECT * FROM provider(1,'x') p CROSS JOIN empty_provider()");
    accepts("WITH x(a) AS (SELECT 1), y AS (SELECT a FROM x) SELECT * FROM y");
    accepts("WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM x WHERE n<10) SELECT * FROM x");
    accepts("(SELECT 1 UNION SELECT 2) INTERSECT SELECT 3 ORDER BY 1 LIMIT 2");
    accepts("SELECT ((SELECT 1) UNION SELECT 2), ((SELECT 1)+2), a IN ((SELECT b FROM t) UNION SELECT c FROM u)");
    accepts("SELECT * FROM ((SELECT 1) UNION SELECT 2) q");
    accepts("SELECT sum(a) FILTER (WHERE a>0), row_number() OVER (), sum(a) OVER (PARTITION BY b ORDER BY c ASC NULLS FIRST ROWS BETWEEN 3 PRECEDING AND 1 FOLLOWING) FROM t");
    accepts("SELECT sum(a) OVER (ORDER BY a RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW), sum(a) OVER (ROWS 2 PRECEDING) FROM t");
    accepts("SELECT sum(a) OVER (ROWS BETWEEN 10 PRECEDING AND 2 PRECEDING), sum(a) OVER (ROWS BETWEEN 2 FOLLOWING AND 10 FOLLOWING) FROM t");
    accepts("INSERT INTO t(a,b) VALUES (1,DEFAULT),(2,3) ON CONFLICT(a) DO UPDATE SET b=4,a=DEFAULT WHERE b>0 RETURNING *,a AS x");
    accepts("INSERT INTO t SELECT a FROM s ON CONFLICT(a) DO NOTHING RETURNING a");
    accepts("INSERT INTO t (SELECT 1 UNION SELECT 2)");
    accepts("INSERT INTO t DEFAULT VALUES");
    accepts("UPDATE t AS x SET a=1,b=DEFAULT WHERE x.a>0 RETURNING a");
    accepts("DELETE FROM t x WHERE x.a IN (1,2) RETURNING x.*");
    accepts("CREATE TABLE IF NOT EXISTS t (id BIGINT CONSTRAINT pk PRIMARY KEY, n TEXT NOT NULL UNIQUE DEFAULT 'x', b BOOLEAN NULL, f DOUBLE, d DATE, ts TIMESTAMP, raw BLOB, amount DECIMAL(18,2) CHECK(amount>=0), g BIGINT GENERATED ALWAYS AS (id+1) STORED, v BIGINT GENERATED ALWAYS AS (id+2) VIRTUAL, parent BIGINT REFERENCES p(id) ON DELETE CASCADE ON UPDATE SET NULL DEFERRABLE INITIALLY DEFERRED, CONSTRAINT u UNIQUE(id,n), PRIMARY KEY(id), CHECK(id>0), FOREIGN KEY(parent) REFERENCES p(id) NOT DEFERRABLE)");
    accepts("CREATE UNIQUE INDEX ix ON t (a+1 DESC,b ASC) INCLUDE (c,d) WHERE a IS NOT NULL");
    accepts("CREATE VIEW v(a) AS WITH x AS (SELECT 1) SELECT * FROM x");
    accepts("CREATE TRIGGER tr AFTER UPDATE ON t FOR EACH ROW WHEN (new.a>old.a) BEGIN INSERT INTO log VALUES(new.a); UPDATE counts SET n=n+1; DELETE FROM stale WHERE a=old.a; END; --done");
    accepts("ALTER TABLE t ADD COLUMN a TEXT DEFAULT 'x'");
    accepts("ALTER TABLE t ADD CONSTRAINT uq UNIQUE(a)");
    accepts("ALTER TABLE t DROP COLUMN a"); accepts("ALTER TABLE t DROP CONSTRAINT uq");
    accepts("ALTER TABLE t RENAME COLUMN a TO b"); accepts("ALTER TABLE t RENAME TO u");
    accepts("DROP TABLE IF EXISTS t"); accepts("DROP INDEX ix"); accepts("DROP VIEW v"); accepts("DROP TRIGGER tr");
    accepts("BEGIN TRANSACTION"); accepts("BEGIN"); accepts("COMMIT"); accepts("ROLLBACK");
    accepts("SAVEPOINT s"); accepts("ROLLBACK TO SAVEPOINT s"); accepts("ROLLBACK TO s"); accepts("RELEASE SAVEPOINT s"); accepts("RELEASE s");
    accepts("ANALYZE"); accepts("ANALYZE t"); accepts("EXPLAIN (FORMAT JSON) SELECT 1"); accepts("EXPLAIN (FORMAT TEXT) DELETE FROM t");
    rejects("",1001); rejects("-- empty",1001); rejects("SELECT",1001);
    rejects("SELECT 1; SELECT 2",1001); rejects("SELECT 1;;",1001);
    rejects("SELECT a=b=c",1001); rejects("SELECT a BETWEEN 1 AND 2 IN (3)",1001);
    rejects("SELECT a IN ()",1001); rejects("SELECT ?, :x",1001); rejects("SELECT :x, ?",1001);
    rejects("SELECT * FROM a JOIN b",1001); rejects("SELECT * FROM a CROSS JOIN b ON TRUE",1001);
    rejects("SELECT * FROM (SELECT 1)",1001); rejects("SELECT 1 AS",1001);
    rejects("INSERT INTO t VALUES ()",1001); rejects("INSERT INTO t VALUES (1,)",1001);
    rejects("INSERT INTO t VALUES (1) ON CONFLICT() DO NOTHING",1001);
    rejects("CREATE TABLE t ()",1001); rejects("CREATE TABLE t (a)",1001);
    rejects("CREATE TRIGGER tr AFTER INSERT ON t FOR EACH ROW BEGIN END",1001);
    rejects("CREATE TRIGGER tr AFTER INSERT ON t FOR EACH ROW BEGIN DELETE FROM t END",1001);
    rejects("SELECT count(DISTINCT *)",1001); rejects("SELECT count(DISTINCT)",1001);
    rejects("SELECT sum(a) OVER (ROWS UNBOUNDED FOLLOWING)",1001);
    rejects("SELECT sum(a) OVER (ROWS BETWEEN CURRENT ROW AND 1 PRECEDING)",1001);
    // Same-category offsets may produce an empty frame, not a syntax error.
    accepts("SELECT sum(a) OVER (ROWS BETWEEN 1 PRECEDING AND 2 PRECEDING)");
    accepts("SELECT sum(a) OVER (ROWS BETWEEN 2 FOLLOWING AND 1 FOLLOWING)");
    rejects("SELECT * FROM a,b",1002); rejects("SELECT * FROM a NATURAL JOIN b",1002);
    rejects("SELECT * FROM LATERAL f()",1002); rejects("SELECT a INTO t",1002);
    rejects("UPDATE t SET a=1 FROM s",1002); rejects("DELETE FROM t USING s",1002);
    rejects("MERGE INTO t",1002); rejects("SELECT * FROM db.t",1002);
    rejects("SELECT a.b.c",1002); rejects("SELECT 1 INTERSECT ALL SELECT 2",1002);
    rejects("SELECT 1 EXCEPT ALL SELECT 2",1002); rejects("SELECT (1,2)=(3,4)",1002);
    rejects("SELECT a=ANY(SELECT b FROM t)",1002);
    rejects("SELECT sum(a) OVER w",1002); rejects("SELECT sum(a) OVER (GROUPS CURRENT ROW)",1002);
    rejects("SELECT sum(a) OVER (RANGE 1 PRECEDING)",1002);
    rejects("SELECT sum(a) OVER (ROWS CURRENT ROW EXCLUDE CURRENT ROW)",1002);
    rejects("SELECT first_value(a) IGNORE NULLS OVER ()",1002);
    rejects("SELECT 1 WINDOW w AS ()",1002); rejects("CREATE TABLE t AS SELECT 1",1002);
    rejects("ALTER TABLE t ALTER COLUMN a TYPE TEXT",1002);
    rejects("CREATE TRIGGER tr BEFORE INSERT ON t FOR EACH ROW BEGIN DELETE FROM t; END",1002);
    rejects("CREATE TRIGGER tr AFTER INSERT ON t FOR EACH ROW BEGIN DELETE FROM t RETURNING a; END",1002);
    tree_shapes(); decoding(); budgets(); storage_admission(); join_input_bound();
    print("SQL syntax scenarios passed");
}
