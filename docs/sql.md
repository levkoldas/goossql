# SQL reference

This manual covers the implemented typed SQL surface. It is not a claim that native persistence is qualified; see [operations](operations.md). The complete grammar is in design specification §9; semantics are in §§10–12 and 24. Implementation references below point to the parser/compiler and executable fixtures rather than duplicating the specification's tables.

## Text, names, literals and parameters

SQL is strict UTF-8. Unquoted identifiers use ASCII letters/underscore followed by letters/digits/underscore and fold to lowercase; double-quoted names retain spelling and escape `"` by doubling it. Single-quoted strings double `'`; backslashes are not SQL escapes. `--` comments end at LF, `/* ... */` comments do not nest. A final semicolon is optional. NUL in SQL source is invalid; U+0000 inside a bound TEXT value is permitted.

Integer literals are BIGINT, literals with a decimal point and no exponent are DECIMAL with their minimal declared precision/scale, and exponent notation is DOUBLE. Use `TRUE`, `FALSE`, `NULL`, strings and `X'00ff'` BLOB literals. DATE/TIMESTAMP values can be constructed with explicit text CASTs.

Parameters are positional `?` (each occurrence is a distinct parameter) or named `:name` (repeated names share one binding). Types are resolved at preparation from the complete statement, not chosen from the first runtime value. All parameters must be bound before execution. Inspect `gs_parameter_type`; use a cast when an otherwise unconstrained parameter has no unique type:

```sql
SELECT CAST(:value AS TEXT) AS result;
SELECT CAST(NULL AS BIGINT) AS absent;
```

Context-free `SELECT NULL` or an unconstrained `SELECT :value` needs a CAST. Assignment, comparison and other typed contexts can resolve NULL/parameters. A CAST can contribute an inference hint, but is not a guarantee that its argument's binding type equals its target when another context determines the input type; bind the descriptor reported by the API. Conflicting or ambiguous inference is a prepare-time TYPE error, not permission to bind arbitrary dynamic types.

## Eight scalar types

- `BOOLEAN`: TRUE/FALSE, not an interchangeable numeric type.
- `BIGINT`: signed 64-bit, checked arithmetic. Division truncates toward zero; remainder has the dividend's sign. Overflow and division by zero are errors.
- `DOUBLE`: finite IEEE binary64 only; NaN/infinity are rejected. Negative zero is canonicalized at storage/hash boundaries.
- `DECIMAL(p,s)`: `1 <= p <= 18`, `0 <= s <= p`, exact signed integer coefficient scaled by `10^-s`. Precision **and** scale belong to the type.
- `TEXT`: strict UTF-8, no normalization, binary bytewise collation. `BLOB`: arbitrary bytes, bytewise ordering. They are distinct types.
- `DATE`: Gregorian 0001-01-01 through 9999-12-31.
- `TIMESTAMP`: UTC microseconds over that calendar range. Text requires an offset; output uses `Z` and six fractional digits. Leap seconds, missing offsets and excess fractional digits are rejected.

Assignment accepts an identical descriptor, an exact fitting BIGINT→DECIMAL conversion, or typed NULL. There is no general string, boolean or mixed-numeric implicit coercion. In particular, a fitting decimal value with a different precision still needs a CAST:

```sql
CREATE TABLE prices (id BIGINT PRIMARY KEY, amount DECIMAL(18,2));
INSERT INTO prices VALUES (1, CAST(-0.01 AS DECIMAL(18,2)));
```

`-0.01` alone has `DECIMAL(2,2)`, not the column's descriptor. Explicit decimal rescaling rounds half to even and checks target precision. Text numeric CAST consumes the entire string, without surrounding whitespace or locale separators. DECIMAL text disallows exponents; DOUBLE accepts finite decimal scientific notation. Boolean text accepts ASCII true/false, not numeric strings. TEXT↔BLOB explicitly converts/validates UTF-8; DATE/TIMESTAMP text parsing is strict.

Decimal `+`/`-` align scales and grow result precision by a carry digit (capped at 18). Multiplication sums scales and precisions (precision capped at 18); scale above 18 requires explicit operand rescaling. Overflow never silently truncates. Decimal `/` is unsupported: use `DECIMAL_DIV(a,b,literal_scale)`, yielding `DECIMAL(18,scale)` with half-even rounding. BIGINT SUM and DECIMAL SUM use exact wide accumulation with final range checking; decimal SUM/AVG return `DECIMAL(18,s)`, with AVG half-even rounding. Floating aggregate last bits can vary with a valid plan.

Division by zero and BIGINT remainder by zero return `RANGE` with
`GS_SUBCODE_DIVIDE_BY_ZERO`, distinct from numeric overflow. NULL operands
still yield typed NULL rather than raising a zero-divisor error.
Ordinary DECIMAL `/` returns `UNSUPPORTED` at prepare time with a
`DECIMAL_DIV` hint, available from the connection diagnostic and the shell.

## Expressions, comparison and NULL

Precedence, high to low: calls/parentheses; unary signs; `* / %`; `+ -`; `||`; comparisons, BETWEEN, IN, LIKE and IS tests; NOT; AND; OR. Comparisons do not chain. Supported forms include searched/simple CASE, CAST, COALESCE, NULLIF, scalar subqueries, EXISTS, IN lists/subqueries, BETWEEN, case-sensitive LIKE with optional one-scalar ESCAPE, `IS [NOT] NULL`, and `IS [NOT] DISTINCT FROM`.

Comparison requires compatible typed operands; exact decimal comparisons can span different scales without rounding. Cast other unlike types explicitly. Ordinary comparison with NULL yields UNKNOWN. WHERE/HAVING/JOIN ON/FILTER/trigger WHEN retain only TRUE; CHECK accepts TRUE or UNKNOWN. Use IS NULL, not `= NULL`. IS DISTINCT FROM and IS NOT DISTINCT FROM are total boolean predicates. Grouping/DISTINCT/set equivalence groups NULLs together; UNIQUE permits candidates with any NULL key component, while PRIMARY KEY forbids NULL.

IN returns TRUE for a true comparison, otherwise UNKNOWN if a candidate comparison is unknown, otherwise FALSE. An empty subquery yields FALSE even for a NULL left operand; NOT IN negates this result. An empty literal IN list is a syntax error. A scalar subquery requires one column: zero rows yields typed NULL, more than one raises RANGE with scalar-cardinality subcode and fails the statement.

CASE evaluates only the selected result branch; simple CASE evaluates its operand once. COALESCE stops at the first non-NULL. Ordinary AND/OR operand order is **not** a safe error guard. SELECT aliases are visible to ORDER BY only, not WHERE/ON/GROUP BY/HAVING. Ambiguous local columns are errors before correlated outer lookup.

## Queries, joins, grouping and ordering

SELECT supports DISTINCT, `*`/qualified `*`, FROM, WHERE, GROUP BY, HAVING, ORDER BY, LIMIT and OFFSET; FROM may be omitted. Inputs may be tables/views, aliased derived queries, parenthesized joins or registered table functions. INNER, LEFT, RIGHT and FULL JOIN require ON or USING; CROSS JOIN takes neither. USING emits merged names first, then remaining left/right columns; qualified source columns remain accessible. FULL merged values coalesce both sides. Derived tables require aliases and cannot reference sibling FROM inputs.
Each query block accepts up to 64 FROM inputs. Parenthesized joins share the
block's count; a derived query counts as one input in its parent and has its
own limit.

UNION/UNION ALL, INTERSECT and EXCEPT are supported. INTERSECT binds more tightly; UNION/EXCEPT associate left to right. Set branches require compatible fixed output shapes/types. Ordinary nonrecursive WITH and restricted WITH RECURSIVE are supported. Recursive CTEs require anchor `UNION ALL` recursive term, exactly one self-reference and matching resolved column types; no mutual recursion, implicit widening or cycle detection. The self-reference cannot be under a nullable outer-join side, aggregate, window, DISTINCT, subquery or nested recursive CTE. Recursion has independent iteration/row/work limits; an outer LIMIT is not a termination guarantee.

Aggregates are COUNT (`*` or expression), SUM, AVG, MIN and MAX, with single-argument DISTINCT and FILTER where applicable. An aggregate without GROUP BY forms one group even for empty input. Nonaggregate output/HAVING must derive from grouping expressions; functional-dependency shortcuts are not supported. Aggregate nesting at one level and windows inside aggregates are errors; aggregates may feed a later window.

ORDER BY supports expressions, unique result aliases and unparenthesized positive one-based output ordinals, ASC/DESC and NULLS FIRST/LAST. ASC defaults to NULLS LAST; DESC to NULLS FIRST. DISTINCT may order only by output expressions, and set-query ordering uses final output names/ordinals. Without final ORDER BY, row order is unspecified; ties require further keys for a total order. LIMIT/OFFSET are nonnegative, row-independent BIGINT expressions, including parameters.

Window functions are ROW_NUMBER, RANK, DENSE_RANK, LAG, LEAD and the aggregate functions with inline `OVER (...)`. PARTITION BY, ORDER BY, and legal `ROWS` bounds are supported. Offset bounds and LAG/LEAD offsets are fixed nonnegative BIGINT literals/parameters, not row-dependent expressions. Without ORDER BY the default frame is the entire partition; with ORDER BY it includes all preceding peers through the current peer group. Explicit default `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` is accepted. Ranking and LAG/LEAD ignore the frame. FILTER applies only to aggregates. DISTINCT window aggregates and other RANGE frames are unsupported.

For a runnable query pattern used by the inventory report:

```sql
SELECT o.id, p.sku, o.total,
       SUM(o.total) OVER (
         PARTITION BY p.category ORDER BY o.id
         ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
       ) AS running_total
FROM orders o JOIN products p ON p.id = o.product_id
ORDER BY o.id;
```

## Schema, indexes and writes

CREATE TABLE supports named/unnamed NOT NULL, NULL, PRIMARY KEY, UNIQUE, DEFAULT, CHECK, generated columns and foreign keys. CREATE VIEW supports an optional output-name list. CREATE [UNIQUE] INDEX supports expressions with ASC/DESC, INCLUDE columns and a partial WHERE predicate. Partial predicates include only TRUE rows; FALSE and UNKNOWN are excluded. INCLUDE changes covering payload, not ordering/uniqueness. An index is used only when its filter and expression match can be proved; no algebraic-equivalence or plan-shape guarantee is implied.

Building or validating indexes on populated tables can spill sorted entries.
Authorize a temporary directory and sufficient quota for large schema changes;
failure rolls back the statement rather than publishing a partial index.
See [temporary storage](operations.md#resources-and-temporary-storage).

A covering index interval can serve simple key columns, INCLUDE columns,
and exactly matching projected expressions from the stored key without
fetching the base row. The index must also supply any columns still used
by residual filters or joins, not just the SELECT list.
For full scans, statistics may favor a smaller complete covering index;
a partial index is never used as a substitute for the full table.
Matching key order, including NULL placement after any fixed leading
terms, can avoid a separate sort. A B-tree can walk either direction; a
backward walk reverses every key direction and its NULL placement.
An inclusive `BETWEEN` can supply both search bounds.
For a selective `OR` with an index interval for every arm, the engine
can read each interval and fetch each matching base row once. Repeated
matches for the same row are discarded; equal output from distinct rows
is preserved. The original predicate still filters the candidates.

Persisted expressions use schema-safe immutable built-ins, not parameters,
host callbacks, subqueries, aggregates, windows or runtime-clock functions.
Generated columns require `GENERATED ALWAYS AS (...) STORED` or `VIRTUAL`;
dependencies may include other generated columns but must be acyclic.
Omit generated columns from INSERT, or use `DEFAULT` for their positions in
a named `INSERT … VALUES` list. `UPDATE … SET generated_column = DEFAULT`,
including the update arm of an upsert, recomputes the value from the new row.
Other explicit assignments, including NULL or input from `INSERT … SELECT`,
fail during prepare. Generated columns can participate in CHECK, NOT NULL,
UNIQUE and indexes. Primary-key and foreign-key columns must be ordinary
stored columns.

Foreign keys reference a declared full PRIMARY KEY/UNIQUE column key of exactly matching types/collation. Standalone partial/expression unique indexes are not FK parents or upsert conflict targets. Options have this grammar order:

```sql
FOREIGN KEY (parent_id) REFERENCES parents(id)
  ON DELETE CASCADE ON UPDATE RESTRICT
  DEFERRABLE INITIALLY DEFERRED
```

Each action clause is optional, but when both are supplied **ON DELETE precedes ON UPDATE**. Actions are RESTRICT, NO ACTION, CASCADE and SET NULL, not SET DEFAULT. Default behavior is NO ACTION; constraints are immediate unless explicitly deferred. RESTRICT is immediate; deferred NO ACTION can be checked at COMMIT. An immediate statement failure undoes its cascades/triggers/index changes too. A deferred COMMIT failure can leave the transaction open for repair or rollback; inspect API effects/state.

ALTER TABLE supports ADD/DROP [COLUMN], RENAME [COLUMN] old TO new, RENAME TO, ADD table constraint and DROP CONSTRAINT. Existing rows are validated/rebuilt when required, under transaction limits. Stable bound identities survive renames. DROP TABLE/INDEX/VIEW/TRIGGER supports IF EXISTS but does not cascade dependencies. IF NOT EXISTS is supported for CREATE TABLE and suppresses an existing-name error only; it does not compare schemas. Dropped values are not guaranteed securely erased.

Writes are INSERT with VALUES, query or DEFAULT VALUES; UPDATE SET with optional alias/WHERE; DELETE with optional alias/WHERE. DEFAULT can appear in value/assignment positions. Upsert is `ON CONFLICT (columns) DO NOTHING` or `DO UPDATE SET ... [WHERE ...]`, with `excluded` values. One statement cannot update the same conflict target repeatedly without a cardinality error. Input is materialized before local mutation where required to avoid observing its own changes.

INSERT/UPDATE/DELETE accept RETURNING scalar output or `*`, including generated values. DELETE captures OLD, INSERT/UPDATE capture NEW before referential actions/AFTER triggers. Trigger/cascade side effects add no output rows; later trigger edits do not alter already captured values. Subqueries, aggregates, windows and table functions are forbidden in RETURNING. Initial execution completes the whole statement (and autocommit) before exposing output; resetting/finalizing output does not undo that write. Explicit transactions still need a later COMMIT, and a live result cursor must be closed first.

Cancellation or Arrow export failure while consuming `RETURNING` does not
undo the completed write or change its affected count. The diagnostic reports
`COMMITTED` for autocommit or `TRANSACTION_OPEN` inside an explicit transaction.

Triggers are `CREATE TRIGGER name AFTER INSERT|UPDATE|DELETE ON table FOR EACH ROW [WHEN (...)] BEGIN ...; END`, with INSERT/UPDATE/DELETE bodies and OLD/NEW row references as appropriate. No RETURNING in a trigger body. Trigger ordering, cascades, constraints and generated values are engine-controlled; external callback effects are never transactional.

Transactions are BEGIN [TRANSACTION], COMMIT, ROLLBACK, SAVEPOINT name, ROLLBACK TO [SAVEPOINT] name and RELEASE [SAVEPOINT] name. DDL participates in transactions. ANALYZE [name] updates statistics. EXPLAIN accepts optional `(FORMAT TEXT)` or `(FORMAT JSON)` before a statement; it does not execute providers to sample data. Plans and chosen execution order are not stable application APIs.

Scalar-only DML EXPLAIN output has no relational source root (`"root":null`); its stored scalar programs and any actual source/subquery operators are still reported. No relational node is fabricated and no mutation is executed.

## Built-ins

The finite scalar catalog is ABS, SIGN, ROUND, DECIMAL_DIV, LENGTH, OCTET_LENGTH, SUBSTRING, POSITION, LOWER, UPPER, TRIM, REPLACE, CONCAT, HEX, UNHEX, COALESCE, NULLIF, DATE_ADD_DAYS, DATE_DIFF_DAYS, TIMESTAMP_ADD_MICROS, TIMESTAMP_DIFF_MICROS, EXTRACT and CURRENT_TIMESTAMP, plus the JSON functions below. Numeric/argument types are strict. ROUND and DECIMAL_DIV scales are literals. LENGTH counts Unicode scalars for TEXT and bytes for BLOB; OCTET_LENGTH always counts bytes. SUBSTRING is one-based and rejects start below 1/negative count. POSITION is one-based, zero if absent. LOWER/UPPER affect ASCII letters only; TRIM removes U+0020 only. CURRENT_TIMESTAMP is statement-stable and not schema-safe. Built-ins normally propagate required NULLs; COALESCE/NULLIF and aggregate semantics are exceptions described above.

## JSON, providers and Arrow

JSON is validated TEXT, not a ninth SQL type. Functions are JSON_VALID, JSON_EXISTS, JSON_TYPE, JSON_QUERY, JSON_VALUE_TEXT, JSON_VALUE_BIGINT, JSON_VALUE_DECIMAL(document,pointer,literal_precision,literal_scale), JSON_VALUE_DOUBLE and JSON_VALUE_BOOLEAN. Other extractors take document and pointer. Whole-document validation rejects trailing input and duplicate decoded object names. JSON_VALID returns FALSE for invalid JSON but still raises LIMIT on resource exhaustion. Other functions reject malformed JSON; wrong kinds are errors, not coercions from strings.

JSON parse scratch counts against the connection's query and total memory
limits and is released when the function returns, including on failure.

Pointers follow [RFC 6901](https://www.rfc-editor.org/rfc/rfc6901): empty selects root, `/` separates tokens, `~0`/`~1` escape `~`/`/`; no URI-fragment syntax. Object matching is exact decoded Unicode. Missing paths yield SQL NULL except JSON_EXISTS→FALSE; present JSON null yields EXISTS→TRUE, TYPE→`'null'`, QUERY→`'null'`, and typed VALUE→SQL NULL. JSON_QUERY preserves the chosen source fragment rather than reserializing it. BIGINT extraction is exact; DECIMAL rounds half-even to the literal target descriptor; DOUBLE must remain finite. These pure functions can be used in generated expressions and indexes.

Registered host table functions appear as `FROM name(arguments) [AS alias]`. Arguments are row-independent scalar expressions evaluated once per invocation; no LATERAL/correlated arguments. The host fixes the schema without prepare-time callbacks and supplies a stable begin/next/end snapshot. Rescans use copied/spillable rows, not a newly observed provider snapshot. Separate provider occurrences do not imply a shared snapshot with one another or the local database. Providers are allowed in ad hoc queries and INSERT SELECT, but not persisted views, triggers, defaults, generated columns or indexes. SQL cannot choose a filesystem path or load/grant a provider.

Arrow batch export is a host API, not SQL syntax or a persisted file format. It exports the same eight scalar descriptors as row stepping, including completed RETURNING results. Row and batch modes cannot mix before reset. See [ownership and release](api.md#arrow-ownership).

## Explicit exclusions

No comma/NATURAL/LATERAL joins, SELECT INTO, UPDATE FROM, DELETE USING, MERGE, multi-database qualification, INTERSECT ALL/EXCEPT ALL, CREATE TABLE AS, ALTER TYPE, row-value comparison or quantified ANY/ALL. No named WINDOW clauses, GROUPS/EXCLUDE/IGNORE NULLS, nondefault RANGE frames or DISTINCT window aggregates. No regex, locale-sensitive collation/case conversion, named time zones, random/cryptographic SQL functions, arbitrary file/network SQL or load-extension SQL.

Architecture exclusions are full-text and vector indexes/types, live subscriptions/change feeds, WAL concurrent-reader mode, multiwriter MVCC, parallel execution, JIT, compressed/columnar durable side storage, native at-rest encryption, replication and a network server. These are not hidden switches. Host-side access control/encryption/replication does not silently extend engine guarantees.

## Source and acceptance references

- [`src/lexer.goose`](../src/lexer.goose), [`src/parser.goose`](../src/parser.goose), [`src/binder.goose`](../src/binder.goose), [`src/query_compile.goose`](../src/query_compile.goose): lexical grammar, typing and query scope.
- [`tests/unit/query_compile.goose`](../tests/unit/query_compile.goose): parameters, joins, sets, recursive CTEs, windows, providers and rejected forms.
- [`tests/unit/engine_schema_prepare.goose`](../tests/unit/engine_schema_prepare.goose), [`tests/unit/engine_mutation.goose`](../tests/unit/engine_mutation.goose): DDL, generated columns, triggers, upsert and RETURNING.
- [`examples/inventory/inventory.c`](../examples/inventory/inventory.c): combined public-SDK application, including exact constraints and generated JSON/index expressions.
- [Requirements ledger](requirements.md): executed evidence and unresolved integration obligations; source presence is not a passing qualification result.
