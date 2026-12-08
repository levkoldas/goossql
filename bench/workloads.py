"""Seeded PDF §26 corpus. SQL is data; native-only actions use explicit directives.

Every result-producing query has a deterministic order. Fixture creation and
removal are outside timing. Requested unsupported actions remain failing cases.
"""
from dataclasses import asdict, dataclass
import random


@dataclass(frozen=True)
class Case:
    name: str
    family: str
    setup: str
    measured: str
    teardown: str = ""
    portable: bool = True
    native_required: bool = False
    adaptation: str = "BIGINT/TEXT/BLOB common subset; DECIMAL/DATE outputs excluded"
    peer_scan_join: bool = False
    sqlite_comparable: bool = True
    expected_error: str | None = None

    def record(self):
        return asdict(self)


def corpus(manifest, seed):
    rng = random.Random(seed)
    counts = {name: table["rows"] for name, table in manifest["tables"].items()}
    key = rng.randrange(1, counts["orders"] + 1)
    customer = rng.randrange(1, counts["customers"] + 1)
    cases = []

    def add(name, family, sql, setup="", teardown="", **kwargs):
        cases.append(Case(name, family, setup, sql, teardown, **kwargs))

    for state, ident in (("existing", key), ("missing", counts["orders"] + 1)):
        add(f"point.unique.{state}", "point", f"SELECT id,customer_id FROM orders WHERE id={ident}")
        add(f"point.composite.{state}", "point", f"SELECT order_id,line_no,quantity FROM order_lines WHERE order_id={ident} AND line_no=1")
        add(f"point.unique.{state}.engine_cold", "point", f"@enginecold:SELECT id,customer_id FROM orders WHERE id={ident}", portable=False, native_required=True, adaptation="fresh native connection/page cache before query; OS cache uncontrolled/warm, memory mode must fail prerequisite")
        add(f"point.composite.{state}.engine_cold", "point", f"@enginecold:SELECT order_id,line_no,quantity FROM order_lines WHERE order_id={ident} AND line_no=1", portable=False, native_required=True, adaptation="fresh native connection/page cache before query; OS cache uncontrolled/warm, memory mode must fail prerequisite")
    add("point.empty", "point", "SELECT id,payload FROM empty_rows WHERE id=1")
    movement = 1 + key % counts["stock_movements"]
    other_movement = 1 + movement % counts["stock_movements"]
    disjunction = f"id={movement} OR id={other_movement}"
    for arm, predicate in (("indexed", disjunction), ("forced_scan", f"CASE WHEN {disjunction} THEN TRUE ELSE FALSE END")):
        add(f"range.or.{arm}", "range",
            f"SELECT id,quantity,note FROM stock_movements WHERE {predicate} ORDER BY id",
            adaptation="same typed rows and ordering; CASE hides the disjunction from the access-path recognizer")
    for size in (1, 10, 1000, 100000):
        # stock_movements exceeds 100000 rows in the canonical million-row data.
        upper = counts["stock_movements"]
        start = rng.randrange(1, max(2, upper - size + 2))
        for covering, projection in (("covering", "id"), ("noncovering", "id,quantity,note")):
            add(f"range.{covering}.{size}", "range", f"SELECT {projection} FROM stock_movements WHERE id>={start} AND id<{start + size} ORDER BY id")
        for covering, projection in (("covering", "order_id,line_no"), ("noncovering", "order_id,line_no,quantity,unit_price")):
            add(f"range.composite.{covering}.{size}", "range", f"SELECT {projection} FROM order_lines WHERE order_id>=1 ORDER BY order_id,line_no LIMIT {size}", portable=covering == "covering", adaptation="composite-key range; noncovering includes native DECIMAL, SQLite coefficient representation only")
    fixture = "CREATE TABLE bench_mut(id BIGINT PRIMARY KEY,k BIGINT NOT NULL,v BIGINT NOT NULL,payload TEXT);CREATE INDEX bench_mut_k ON bench_mut(k);"
    fixture += "INSERT INTO bench_mut(id,k,v,payload) SELECT id,id%64,id,'mutation' FROM orders WHERE id<=1000;"
    for size in (1, 10, 100, 1000):
        inserts = ";".join(f"INSERT INTO bench_mut VALUES({1001 + i},{i % 64},{i},'insert é')" for i in range(size))
        add(f"insert.commit.{size}", "insert", f"BEGIN;{inserts};COMMIT;SELECT COUNT(*),SUM(v) FROM bench_mut", fixture, "DROP TABLE bench_mut")
    for verb in ("update", "delete"):
        for index, predicate in (("indexed", "k=7"), ("unindexed", "v%64=7")):
            statement = f"UPDATE bench_mut SET v=v+1 WHERE {predicate}" if verb == "update" else f"DELETE FROM bench_mut WHERE {predicate}"
            add(f"{verb}.{index}", "mutation", f"BEGIN;{statement};COMMIT;SELECT COUNT(*),SUM(v) FROM bench_mut", fixture, "DROP TABLE bench_mut")
            add(f"{verb}.{index}.rollback", "mutation", f"BEGIN;{statement};ROLLBACK;SELECT COUNT(*),SUM(v) FROM bench_mut", fixture, "DROP TABLE bench_mut")
    cascade = "CREATE TABLE bench_parent(id BIGINT PRIMARY KEY);CREATE TABLE bench_child(id BIGINT PRIMARY KEY,parent BIGINT REFERENCES bench_parent(id) ON DELETE CASCADE ON UPDATE CASCADE);CREATE TABLE bench_leaf(id BIGINT PRIMARY KEY,parent BIGINT REFERENCES bench_child(id) ON DELETE CASCADE ON UPDATE CASCADE);INSERT INTO bench_parent VALUES(1);"
    cascade += ";".join(f"INSERT INTO bench_child VALUES({i},1)" for i in range(1, 17)) + ";"
    cascade += ";".join(f"INSERT INTO bench_leaf VALUES({i},{(i - 1) // 16 + 1})" for i in range(1, 257)) + ";"
    cleanup = "DROP TABLE bench_leaf;DROP TABLE bench_child;DROP TABLE bench_parent"
    for outcome in ("COMMIT", "ROLLBACK"):
        add(f"delete.cascade.depth3.breadth16.{outcome.lower()}", "mutation", f"BEGIN;DELETE FROM bench_parent WHERE id=1;{outcome};SELECT (SELECT COUNT(*) FROM bench_parent),(SELECT COUNT(*) FROM bench_child),(SELECT COUNT(*) FROM bench_leaf)", cascade, cleanup)
        add(f"update.cascade.depth3.breadth16.{outcome.lower()}", "mutation", f"BEGIN;UPDATE bench_parent SET id=2 WHERE id=1;UPDATE bench_child SET id=id+1000;{outcome};SELECT (SELECT SUM(id) FROM bench_parent),(SELECT SUM(parent) FROM bench_child),(SELECT SUM(parent) FROM bench_leaf)", cascade, cleanup)
    for name, sql in (
        ("selective", f"SELECT o.id,c.id FROM orders o JOIN customers c ON o.customer_id=c.id WHERE c.id={customer} ORDER BY o.id"),
        ("large", "SELECT o.id,l.line_no,l.quantity FROM orders o JOIN order_lines l ON o.id=l.order_id ORDER BY o.id,l.line_no"),
        ("skew", "SELECT o.customer_id,COUNT(*) FROM orders o JOIN order_lines l ON o.id=l.order_id GROUP BY o.customer_id ORDER BY o.customer_id"),
        ("duplicates", "SELECT p.category,COUNT(*) FROM products p JOIN products q ON p.category=q.category GROUP BY p.category ORDER BY p.category"),
        ("outer", "SELECT c.id,COUNT(o.id) FROM customers c LEFT JOIN orders o ON c.id=o.customer_id GROUP BY c.id ORDER BY c.id"),
    ):
        add(f"join.{name}", "join", sql, peer_scan_join=True)
    # These forced quadratic cases test equivalence/plan search, not
    # full-scale join throughput. Keep both arms on the same seeded slice;
    # the large, skewed and outer joins above still see the whole dataset.
    sample_rows = min(256, counts["stock_movements"])
    sample_start = min(max(1, movement - sample_rows // 2), counts["stock_movements"] - sample_rows + 1)
    interval = f"id>={sample_start} AND id<{sample_start + sample_rows}"
    sampled = f"(SELECT id,order_id,quantity FROM stock_movements WHERE {interval})"
    join_keys = "a.order_id=b.order_id AND a.quantity=b.quantity"
    for arm, predicate in (("equi", join_keys), ("forced_nested", f"CASE WHEN {join_keys} THEN TRUE ELSE FALSE END")):
        add(f"join.equivalence.{arm}", "join",
            f"SELECT COUNT(*),SUM(a.id+b.id) FROM {sampled} a JOIN {sampled} b ON {predicate}",
            peer_scan_join=True,
            adaptation=f"same {sample_rows}-row seeded slice; CASE prevents extracting physical equality keys")
    anchor = "CREATE TABLE bench_join_rows(id BIGINT PRIMARY KEY,quantity BIGINT NOT NULL);"
    anchor += f"INSERT INTO bench_join_rows SELECT id,quantity FROM stock_movements WHERE {interval};"
    anchor += "CREATE TABLE bench_join_anchor(id BIGINT);"
    anchor += f"INSERT INTO bench_join_anchor VALUES({movement}),(NULL);ANALYZE bench_join_rows;"
    lookup = "b.id=c.id"
    for arm, predicate in (("connected", lookup), ("original_tree", f"CASE WHEN {lookup} THEN TRUE ELSE FALSE END")):
        add(f"join.enumeration.{arm}", "join",
            "SELECT COUNT(*),SUM(a.id) FROM bench_join_rows a JOIN bench_join_rows b ON a.quantity=b.quantity "
            f"JOIN bench_join_anchor c ON {predicate}", anchor, "DROP TABLE bench_join_anchor;DROP TABLE bench_join_rows",
            peer_scan_join=True, adaptation=f"same {sample_rows}-row seeded slice; CASE fences the last equality from join enumeration")
    ordering_setup = "ANALYZE customers;ANALYZE orders;ANALYZE order_lines"
    for arm, order in (("indexed", "l.order_id,l.line_no"),
                       ("forced_sort", "CASE WHEN l.order_id IS NOT NULL THEN l.order_id ELSE NULL END,l.line_no")):
        add(f"join.ordering.{arm}", "join",
            "SELECT l.order_id,l.line_no,c.id FROM customers c JOIN orders o ON c.id=o.customer_id "
            f"JOIN order_lines l ON l.order_id=o.id ORDER BY {order} LIMIT 8 OFFSET 2", ordering_setup,
            peer_scan_join=True, adaptation="identical total key; CASE prevents borrowing the join's index order")
    for name, sql in (
        ("few", "SELECT product_id%8,COUNT(*),SUM(quantity) FROM stock_movements GROUP BY product_id%8 ORDER BY product_id%8"),
        ("many", "SELECT order_id,COUNT(*),SUM(quantity) FROM order_lines GROUP BY order_id ORDER BY order_id"),
        ("distinct", "SELECT DISTINCT product_id,quantity FROM order_lines ORDER BY product_id,quantity"),
        ("count", 'SELECT COUNT(*) AS "Count" FROM order_lines'),
        ("exact_integer", "SELECT SUM(quantity),SUM(quantity*quantity),COUNT(*) FROM order_lines"),
        ("float", "SELECT product_id,SUM(CAST(quantity AS DOUBLE)) FROM order_lines GROUP BY product_id ORDER BY product_id"),
    ):
        add(f"aggregate.{name}", "aggregate", sql, peer_scan_join=True, adaptation="floating sums of small integers stay exactly representable below 2^53; not proof of general floating aggregation equivalence" if name == "float" else "exact bounded BIGINT aggregate")
    add("aggregate.exact_decimal", "aggregate", "SELECT SUM(total),COUNT(*) FROM orders", portable=False, sqlite_comparable=False, adaptation="SQLite has no exact DECIMAL; run only exact-decimal engines, never SQLite floating proof", peer_scan_join=True)
    add("point.date_decimal", "point", f"SELECT id,created,total FROM orders WHERE id={key}", portable=False, sqlite_comparable=False, adaptation="native DECIMAL and DATE semantics; SQLite storage adaptation is not semantic proof")
    add("scan.integer", "scan", "SELECT id,product_id,quantity FROM stock_movements ORDER BY id", peer_scan_join=True)
    for ordering, expression in (("ordered", "id"), ("reverse", "id DESC"), ("random", f"(id*{rng.randrange(1001, 10000, 2)})%1000003,id")):
        for size in (1, 10, 1000, 100000):
            add(f"sort.{ordering}.top{size}", "sort", f"SELECT id,quantity FROM stock_movements ORDER BY {expression} LIMIT {size}")
        add(f"sort.{ordering}.wide", "sort", f"SELECT id,name,note FROM customers ORDER BY {expression}")
    for name, frame in (("prefix", "ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW"), ("whole", "ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING"), ("bounded", "ROWS BETWEEN 3 PRECEDING AND 2 FOLLOWING"), ("peers", "RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW")):
        ordering = "quantity" if name == "peers" else "order_id,line_no"
        add(f"window.{name}", "window", f"SELECT order_id,line_no,SUM(quantity) OVER(PARTITION BY product_id ORDER BY {ordering} {frame}) FROM order_lines ORDER BY order_id,line_no")
    add("recursive.chain", "recursive", "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<1000) SELECT n FROM r ORDER BY n")
    add("recursive.tree", "recursive", "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT r.n*2+b.n FROM r CROSS JOIN (SELECT 0 AS n UNION ALL SELECT 1) b WHERE r.n<512) SELECT n FROM r ORDER BY n")
    add("recursive.duplicates", "recursive", "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<100) SELECT n FROM r ORDER BY n")
    add("recursive.cycle", "recursive", "@worklimit:WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT (n%16)+1 FROM r) SELECT n FROM r ORDER BY n", portable=False, expected_error="work_limit", adaptation="UNION ALL preserves cycles; explicit shared work limit, never implicit duplicate suppression")
    add("recursive.cycle.work_limit", "recursive", "@worklimit:WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM r) SELECT n FROM r", portable=False, expected_error="work_limit", adaptation="Goose public work limit; termination failure is a failing case")
    verification = "SELECT id FROM customers ORDER BY id"
    for action, operation in (("backup", "backup"), ("restore", "restore"), ("integrity_full", "integrity"), ("compact", "compact"), ("open_small_catalog", "open"), ("open_large_catalog", "open"), ("recover_prepared", "recover_prepared"), ("recover_committed", "recover_committed")):
        setup = teardown = ""
        if action == "open_large_catalog":
            setup = "BEGIN;" + ";".join(f"CREATE TABLE bench_catalog_{i}(id BIGINT PRIMARY KEY)" for i in range(256)) + ";COMMIT"
            teardown = "BEGIN;" + ";".join(f"DROP TABLE bench_catalog_{i}" for i in range(256)) + ";COMMIT"
        add(f"operations.{action}", "operations", f"@operation:{operation} {verification}", setup, teardown, portable=False, native_required=True, sqlite_comparable=not operation.startswith("recover_"), adaptation="requires actually qualified native storage for Goose; unsupported/unqualified is FAIL")
    add("embedding.prepare", "embedding", ";".join(f"SELECT id FROM customers WHERE id={customer}" for _ in range(1000)), adaptation="1000 short statements, each prepared/finalized through native API")
    for action, operation, sql in (("bind_reuse", "bind", "SELECT id FROM customers WHERE id=?"), ("callback", "callback", "SELECT bench_identity(id) FROM customers ORDER BY id"), ("row_copy", "rowcopy", "SELECT name,note FROM customers ORDER BY id")):
        add(f"embedding.{action}", "embedding", f"@embedding:{operation} {sql}", adaptation="native embedding API path, not language-wrapper performance")
    return cases


def write_tsv(path, cases):
    with path.open("x", encoding="utf-8", newline="") as stream:
        for case in cases:
            fields = (case.name, case.setup, case.measured, case.teardown)
            if any("\t" in value or "\n" in value or "\r" in value for value in fields):
                raise ValueError(f"workload TSV delimiter in {case.name}")
            stream.write("\t".join(fields) + "\n")
