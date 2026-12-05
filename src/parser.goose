import std;
import .lexer;
namespace gs_parser;

// Statement recursive descent and Pratt binding powers, following Pratt (1973),
// https://tdop.github.io/ and the hybrid-parser discussion at
// https://eli.thegreenplace.net/2009/03/20/a-recursive-descent-parser-with-an-infix-expression-evaluator
// No backtracking: O(source bytes + tokens + nodes + edges), O(tokens + AST)
// storage and O(nesting) call stack. Keyword vocabulary has fixed bounded size.
const SYNTAX: i32 = 1001;
const UNSUPPORTED: i32 = 1002;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const MAX_JOIN_INPUTS: i64 = 64;
const NAME: i32 = 1;
const LITERAL: i32 = 2;
const PARAMETER: i32 = 3;
const UNARY: i32 = 4;
const BINARY: i32 = 5;
const CALL: i32 = 6;
const LIST: i32 = 7;
const SUBQUERY: i32 = 8;
const CASE_EXPR: i32 = 9;
const WHEN_EXPR: i32 = 10;
const CAST_EXPR: i32 = 11;
const TYPE_NAME: i32 = 12;
const STAR: i32 = 13;
const QUERY: i32 = 20;
const WITH_CLAUSE: i32 = 21;
const CTE: i32 = 22;
const SELECT: i32 = 23;
const ITEM: i32 = 24;
const FROM: i32 = 25;
const TABLE: i32 = 26;
const JOIN: i32 = 27;
const ON: i32 = 28;
const USING: i32 = 29;
const WHERE: i32 = 30;
const GROUP_BY: i32 = 31;
const HAVING: i32 = 32;
const ORDER_BY: i32 = 33;
const ORDER_TERM: i32 = 34;
const LIMIT_CLAUSE: i32 = 35;
const OFFSET: i32 = 36;
const SET_QUERY: i32 = 37;
const FILTER: i32 = 38;
const OVER: i32 = 39;
const PARTITION_BY: i32 = 40;
const FRAME: i32 = 41;
const BOUND: i32 = 42;
const INSERT: i32 = 50;
const UPDATE: i32 = 51;
const DELETE: i32 = 52;
const VALUES: i32 = 53;
const ROW: i32 = 54;
const DEFAULT_VALUE: i32 = 55;
const UPSERT: i32 = 56;
const ASSIGNMENT: i32 = 57;
const RETURNING: i32 = 58;
const CREATE_TABLE: i32 = 60;
const COLUMN: i32 = 61;
const CONSTRAINT: i32 = 62;
const REFERENCES: i32 = 63;
const FK_OPTION: i32 = 64;
const CREATE_INDEX: i32 = 65;
const INCLUDE: i32 = 66;
const CREATE_VIEW: i32 = 67;
const CREATE_TRIGGER: i32 = 68;
const TRIGGER_BODY: i32 = 69;
const ALTER: i32 = 70;
const DROP: i32 = 71;
const TRANSACTION: i32 = 72;
const ANALYZE: i32 = 73;
const EXPLAIN: i32 = 74;
const ALIAS: i32 = 75;

struct ParseLimits {
    sql_bytes: i64 = 1048576,
    identifier_bytes: i64 = 128,
    tokens: i64 = 262144,
    nodes: i64 = 262144,
    edges: i64 = 262144,
    // Caller-admitted AST backing, excluding immutable SQL and decoded values.
    metadata_bytes: u64 = 33554432,
    nesting: i64 = 256
}
// Nodes and edges are stable indices, never borrowed element references. Children
// follow first -> edges[e].next, in grammar/source order. token identifies the
// principal keyword/operator/name in Ast.tokens; spans include full constructs.
// flags: DISTINCT/UNIQUE/RECURSIVE/ALL/IF [NOT] EXISTS/negated predicate = 1;
// IS predicates: NOT=1 and DISTINCT FROM=2 (flags=3 means NOT DISTINCT FROM).
// ORDER_TERM direction: ASC=1 DESC=2, NULLS FIRST=4 LAST=8.
// FRAME flags: ROWS=1 RANGE=2. BOUND value orders unbounded preceding=0,
// n preceding=1, current row=2, n following=3, unbounded following=4.
// PARAMETER value is lexical positional ordinal; named parameters retain token
// spelling (case sensitive), for the binder to intern on first occurrence.
struct Node {
    kind: i32 = 0,
    token: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    first: i64 = -1,
    last: i64 = -1,
    flags: i32 = 0,
    value: i64 = 0
}
struct Edge { child: i64, next: i64 = -1 }
root struct Ast {
    tokens: gs_lexer::Token[>..] = [],
    query_heads: bool[>..] = [],
    nodes: Node[>..] = [],
    edges: Edge[>..] = [],
    statement: i64 = -1,
    token_high: i64 = 0, head_high: i64 = 0, node_high: i64 = 0, edge_high: i64 = 0
}
// Goose builders grow in place. Physical backing survives clear; account each
// array's high-water independently, with alignment and 4KiB page rounding.
// O(1) admission before every append; the caller owns the admitted byte credit.
const STORAGE_LIMIT: u64 = 9223372036854775807;
const INVALID_STORAGE: u64 = 18446744073709551615;
fn array_storage_bytes(count: i64, width: u64) -> u64 {
    if count < 0 { return INVALID_STORAGE; }
    if count == 0 || width == 0 { return 0; }
    if count as u64 > (STORAGE_LIMIT - 4111) / width { return INVALID_STORAGE; }
    return ((count as u64 * width + 4111) / 4096) * 4096;
}
fn array_storage<T>(count: i64, element: T) -> u64 {
    if count <= 0 { return if count == 0 { 0 } else { INVALID_STORAGE }; }
    let sample = [element]; return array_storage_bytes(count,bytes_of(sample).len as u64);
}
fn storage_total(tokens: i64, heads: i64, nodes: i64, edges: i64) -> u64 {
    let token = gs_lexer::Token { 0,0,0,0 };
    let charges = [array_storage(tokens,token),array_storage(heads,false),
        array_storage(nodes,Node {}),array_storage(edges,Edge { child: 0 })];
    var total: u64 = 4096;
    for charge in charges {
        if charge > STORAGE_LIMIT - total { return INVALID_STORAGE; }
        total += charge;
    }
    return total;
}
fn storage_bytes(ast: const Ast&) -> u64 {
    return storage_total(max(ast.token_high,ast.tokens.len),max(ast.head_high,ast.query_heads.len),
        max(ast.node_high,ast.nodes.len),max(ast.edge_high,ast.edges.len));
}
fn sync_storage(ast: Ast&) {
    ast.token_high = max(ast.token_high,ast.tokens.len); ast.head_high = max(ast.head_high,ast.query_heads.len);
    ast.node_high = max(ast.node_high,ast.nodes.len); ast.edge_high = max(ast.edge_high,ast.edges.len);
}
fn admit_storage(ast: Ast&, tokens: i64, heads: i64, nodes: i64, edges: i64, byte_limit: u64) -> i32 {
    if tokens < 0 || heads < 0 || nodes < 0 || edges < 0 || byte_limit > STORAGE_LIMIT { return MISUSE; }
    let token_high = max(ast.token_high,max(tokens,ast.tokens.len));
    let head_high = max(ast.head_high,max(heads,ast.query_heads.len));
    let node_high = max(ast.node_high,max(nodes,ast.nodes.len));
    let edge_high = max(ast.edge_high,max(edges,ast.edges.len));
    if storage_total(token_high,head_high,node_high,edge_high) > byte_limit { return LIMIT; }
    ast.token_high = token_high; ast.head_high = head_high; ast.node_high = node_high; ast.edge_high = edge_high;
    return 0;
}
fn affordable_tokens(ast: const Ast&, byte_limit: u64) -> i64 {
    let other = storage_total(0,ast.head_high,ast.node_high,ast.edge_high);
    if other > byte_limit || storage_bytes(ast) > byte_limit { return 0; }
    let available = ((byte_limit - other) / 4096) * 4096;
    if available < 16 { return 0; }
    let token = [gs_lexer::Token { 0,0,0,0 }];
    return min(262144 as u64,(available - 16) / bytes_of(token).len as u64) as i64;
}
struct ParseResult { status: i32 = 0, start: i64 = 0, end: i64 = 0, statement: i64 = -1, subcode: u32 = 0 }
struct Cursor {
    source: const u8[:],
    ast: Ast&,
    limits: ParseLimits,
    position: i64 = 0,
    depth: i64 = 0,
    status: i32 = 0,
    error_start: i64 = 0,
    error_end: i64 = 0,
    parameter_style: i32 = 0,
    parameter_count: i64 = 0
}
fn lower(c: u8) -> u8 { return if c >= 'A' && c <= 'Z' { c + 32 } else { c }; }
fn word_at<C,Poll>(p: Cursor&, index: i64, text: const u8[:], meter: gs_work::Meter&, context: C&) -> bool {
    if index >= p.ast.tokens.len { return false; }
    let t = p.ast.tokens[index];
    if t.kind != gs_lexer::IDENTIFIER || t.end - t.start != text.len { return false; }
    for i in text.len {
        if !charge(p,meter,context,Poll) { return false; }
        if lower(p.source[t.start + i]) != lower(text[i]) { return false; }
    }
    return true;
}
fn word<C,Poll>(p: Cursor&, text: const u8[:], meter: gs_work::Meter&, context: C&) -> bool { return word_at(p, p.position, text,meter,context,Poll); }
fn kind<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i32 { return p.ast.tokens[p.position].kind; }
fn fail<C,Poll>(p: Cursor&, status: i32, meter: gs_work::Meter&, context: C&) {
    if p.status == 0 {
        p.status = status;
        p.error_start = p.ast.tokens[p.position].start;
        p.error_end = p.ast.tokens[p.position].end;
    }
}
fn charge<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> bool {
    if p.status != 0 { return false; }
    if gs_work::spend(meter,context,1,Poll) { return true; }
    fail(p,meter.status,meter,context,Poll);
    return false;
}
fn advance<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) { if p.status == 0 && kind(p,meter,context,Poll) != 0 && charge(p,meter,context,Poll) { p.position += 1; } }
fn take<C,Poll>(p: Cursor&, text: const u8[:], meter: gs_work::Meter&, context: C&) -> bool {
    if p.status == 0 && word(p, text,meter,context,Poll) { advance(p,meter,context,Poll); return true; }
    return false;
}
fn symbol<C,Poll>(p: Cursor&, k: i32, meter: gs_work::Meter&, context: C&) -> bool {
    if p.status == 0 && kind(p,meter,context,Poll) == k { advance(p,meter,context,Poll); return true; }
    return false;
}
fn expect<C,Poll>(p: Cursor&, text: const u8[:], meter: gs_work::Meter&, context: C&) { if !take(p, text,meter,context,Poll) { fail(p, SYNTAX,meter,context,Poll); } }
fn punctuation<C,Poll>(p: Cursor&, k: i32, meter: gs_work::Meter&, context: C&) { if !symbol(p, k,meter,context,Poll) { fail(p, SYNTAX,meter,context,Poll); } }
fn enter<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> bool {
    if !charge(p,meter,context,Poll) { return false; }
    if p.depth >= p.limits.nesting { fail(p, LIMIT,meter,context,Poll); return false; }
    p.depth += 1;
    return true;
}
fn make<C,Poll>(p: Cursor&, k: i32, token: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    if !charge(p,meter,context,Poll) { return -1; }
    if p.ast.nodes.len >= p.limits.nodes { fail(p, LIMIT,meter,context,Poll); return -1; }
    let id = p.ast.nodes.len;
    let t = p.ast.tokens[token];
    let admitted = admit_storage(p.ast,p.ast.tokens.len,p.ast.query_heads.len,id + 1,p.ast.edges.len,p.limits.metadata_bytes);
    if admitted != 0 { fail(p,admitted,meter,context,Poll); return -1; }
    p.ast.nodes.push(Node { kind: k, token: token, start: t.start, end: t.end });
    return id;
}
fn begin_node<C,Poll>(p: Cursor&, k: i32, meter: gs_work::Meter&, context: C&) -> i64 { return make(p, k, p.position,meter,context,Poll); }
fn finish<C,Poll>(p: Cursor&, id: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    if id >= 0 && p.position > 0 { p.ast.nodes[id].end = p.ast.tokens[p.position - 1].end; }
    return id;
}
fn attach<C,Poll>(p: Cursor&, parent: i64, child: i64, meter: gs_work::Meter&, context: C&) {
    if p.status != 0 || parent < 0 || child < 0 { return; }
    if !charge(p,meter,context,Poll) { return; }
    if p.ast.edges.len >= p.limits.edges { fail(p, LIMIT,meter,context,Poll); return; }
    let edge = p.ast.edges.len;
    let last = p.ast.nodes[parent].last;
    let admitted = admit_storage(p.ast,p.ast.tokens.len,p.ast.query_heads.len,p.ast.nodes.len,edge + 1,p.limits.metadata_bytes);
    if admitted != 0 { fail(p,admitted,meter,context,Poll); return; }
    p.ast.edges.push(Edge { child: child });
    if last < 0 { p.ast.nodes[parent].first = edge; }
    else { p.ast.edges[last].next = edge; }
    p.ast.nodes[parent].last = edge;
}
fn flag<C,Poll>(p: Cursor&, id: i64, value: i32, meter: gs_work::Meter&, context: C&) { if id >= 0 { p.ast.nodes[id].flags = value; } }
fn reserved<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> bool {
    let words = "select from where group by having order limit offset union all except intersect as distinct with recursive join inner left right full outer cross on using natural lateral into set values default returning conflict do nothing update insert delete create table index unique view trigger after before instead of for each row when begin end alter add column drop rename to constraint primary key not null check generated always stored virtual references foreign deferrable initially deferred restrict no action cascade include if exists transaction commit rollback savepoint release analyze explain format text json and or between in like is true false case then else cast over filter partition rows range groups exclude unbounded preceding following current window ignore any some collate escape asc desc nulls first last";
    var start: i64 = 0;
    while start < words.len {
        var end = start;
        while end < words.len && words[end] != ' ' {
            if !charge(p,meter,context,Poll) { return false; }
            end += 1;
        }
        if word(p, words[start..end],meter,context,Poll) { return true; }
        start = end + 1;
    }
    return false;
}
fn name<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    if p.status != 0 { return -1; }
    if kind(p,meter,context,Poll) != gs_lexer::QUOTED_IDENTIFIER && (kind(p,meter,context,Poll) != gs_lexer::IDENTIFIER || reserved(p,meter,context,Poll)) {
        fail(p, SYNTAX,meter,context,Poll); return -1;
    }
    let id = begin_node(p, NAME,meter,context,Poll);
    advance(p,meter,context,Poll);
    return id;
}
fn object_name<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = name(p,meter,context,Poll);
    if kind(p,meter,context,Poll) == '.' { fail(p, UNSUPPORTED,meter,context,Poll); }
    return id;
}
fn names<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = begin_node(p, LIST,meter,context,Poll);
    punctuation(p, '(',meter,context,Poll);
    attach(p, id, name(p,meter,context,Poll),meter,context,Poll);
    while symbol(p, ',',meter,context,Poll) { attach(p, id, name(p,meter,context,Poll),meter,context,Poll); }
    punctuation(p, ')',meter,context,Poll);
    return finish(p, id,meter,context,Poll);
}
fn alias<C,Poll>(p: Cursor&, parent: i64, required: bool, meter: gs_work::Meter&, context: C&) {
    let explicit = take(p, "as",meter,context,Poll);
    if explicit || required || kind(p,meter,context,Poll) == gs_lexer::QUOTED_IDENTIFIER ||
       (kind(p,meter,context,Poll) == gs_lexer::IDENTIFIER && !reserved(p,meter,context,Poll)) {
        let id = begin_node(p, ALIAS,meter,context,Poll);
        attach(p, id, name(p,meter,context,Poll),meter,context,Poll);
        attach(p, parent, finish(p, id,meter,context,Poll),meter,context,Poll);
    }
}
fn type_name<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = begin_node(p, TYPE_NAME,meter,context,Poll);
    if take(p, "decimal",meter,context,Poll) {
        punctuation(p, '(',meter,context,Poll);
        if kind(p,meter,context,Poll) != gs_lexer::INTEGER { fail(p, SYNTAX,meter,context,Poll); }
        attach(p, id, begin_node(p, LITERAL,meter,context,Poll),meter,context,Poll); advance(p,meter,context,Poll);
        punctuation(p, ',',meter,context,Poll);
        if kind(p,meter,context,Poll) != gs_lexer::INTEGER { fail(p, SYNTAX,meter,context,Poll); }
        attach(p, id, begin_node(p, LITERAL,meter,context,Poll),meter,context,Poll); advance(p,meter,context,Poll);
        punctuation(p, ')',meter,context,Poll);
    } else if take(p, "boolean",meter,context,Poll) || take(p, "bigint",meter,context,Poll) || take(p, "double",meter,context,Poll) ||
              take(p, "text",meter,context,Poll) || take(p, "blob",meter,context,Poll) || take(p, "date",meter,context,Poll) || take(p, "timestamp",meter,context,Poll) {
    } else { fail(p, SYNTAX,meter,context,Poll); }
    return finish(p, id,meter,context,Poll);
}
// Decode a lexer-validated identifier or string into caller-owned bytes. The
// helper appends; unquoted identifiers fold ASCII, quoted values only undouble.
fn decode_metered<C,Poll>(source: const u8[:], token: gs_lexer::Token, output: u8[>..]&, meter: gs_work::Meter&, context: C&) -> i32 {
    if meter.status != 0 { return meter.status; }
    if token.start < 0 || token.end > source.len || token.end <= token.start { return MISUSE; }
    if token.kind != gs_lexer::IDENTIFIER && token.kind != gs_lexer::QUOTED_IDENTIFIER &&
       token.kind != gs_lexer::STRING { return MISUSE; }
    let quoted = token.kind != gs_lexer::IDENTIFIER;
    let quote = source[token.start];
    var i = token.start + (if quoted { 1 } else { 0 });
    let end = token.end - (if quoted { 1 } else { 0 });
    while i < end {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let c = source[i];
        output.push(if quoted { c } else { lower(c) });
        i += 1;
        if quoted && c == quote && i < end && source[i] == quote { i += 1; }
    }
    return 0;
}

fn query_start<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> bool { return word(p, "select",meter,context,Poll) || word(p, "with",meter,context,Poll); }
fn query_ahead<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> bool { return p.ast.query_heads[p.position]; }
// Reverse delimiter pass classifies parenthesized query heads without rescans
// or speculative AST allocations. A query term's closing parenthesis can only
// be followed by a set operator, query tail or enclosing closing parenthesis.
fn classify_queries<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) {
    for i in p.ast.tokens.len {
        if !charge(p,meter,context,Poll) { return; }
        let admitted = admit_storage(p.ast,p.ast.tokens.len,i + 1,p.ast.nodes.len,p.ast.edges.len,p.limits.metadata_bytes);
        if admitted != 0 { fail(p,admitted,meter,context,Poll); return; }
        p.ast.query_heads.push(false);
    }
    var stack: i64[256] = [0;256];
    var depth: i64 = 0;
    var i = p.ast.tokens.len;
    while i > 0 && p.status == 0 {
        if !charge(p,meter,context,Poll) { return; }
        i -= 1;
        let t = p.ast.tokens[i];
        if t.kind == ')' {
            if depth >= p.limits.nesting {
                p.position = i; fail(p,LIMIT,meter,context,Poll); return;
            }
            stack[depth] = i; depth += 1;
        } else if t.kind == '(' {
            if depth == 0 { p.position = i; fail(p,SYNTAX,meter,context,Poll); return; }
            depth -= 1;
            let after = stack[depth] + 1;
            let suffix = p.ast.tokens[after].kind;
            p.ast.query_heads[i] = p.ast.query_heads[i+1] &&
                (suffix == ')' || suffix == 0 || suffix == ';' ||
                 word_at(p,after,"union",meter,context,Poll) || word_at(p,after,"intersect",meter,context,Poll) ||
                 word_at(p,after,"except",meter,context,Poll) || word_at(p,after,"order",meter,context,Poll) || word_at(p,after,"limit",meter,context,Poll));
        } else {
            p.ast.query_heads[i] = word_at(p,i,"select",meter,context,Poll) || word_at(p,i,"with",meter,context,Poll);
        }
    }
    if p.status != 0 { return; }
    if depth != 0 { p.position = stack[depth-1]; fail(p,SYNTAX,meter,context,Poll); return; }
    p.position = 0;
}
fn precedence<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i32 {
    if word(p, "or",meter,context,Poll) { return 1; }
    if word(p, "and",meter,context,Poll) { return 2; }
    if word(p, "between",meter,context,Poll) || word(p, "in",meter,context,Poll) || word(p, "like",meter,context,Poll) || word(p, "is",meter,context,Poll) ||
       kind(p,meter,context,Poll) == '=' || kind(p,meter,context,Poll) == '<' || kind(p,meter,context,Poll) == '>' ||
       kind(p,meter,context,Poll) == gs_lexer::LESS_EQUAL || kind(p,meter,context,Poll) == gs_lexer::GREATER_EQUAL ||
       kind(p,meter,context,Poll) == gs_lexer::NOT_EQUAL { return 4; }
    if word(p, "not",meter,context,Poll) && (word_at(p,p.position+1,"in",meter,context,Poll) ||
       word_at(p,p.position+1,"between",meter,context,Poll) || word_at(p,p.position+1,"like",meter,context,Poll)) { return 4; }
    if kind(p,meter,context,Poll) == gs_lexer::CONCAT { return 5; }
    if kind(p,meter,context,Poll) == '+' || kind(p,meter,context,Poll) == '-' { return 6; }
    if kind(p,meter,context,Poll) == '*' || kind(p,meter,context,Poll) == '/' || kind(p,meter,context,Poll) == '%' { return 7; }
    return 0;
}
recursive fn expression<C,Poll>(p: Cursor&, minimum: i32, meter: gs_work::Meter&, context: C&) -> i64 {
    if !enter(p,meter,context,Poll) { return -1; }
    var left = atom(p,meter,context,Poll);
    var compared = false;
    while p.status == 0 {
        let power = precedence(p,meter,context,Poll);
        if power < minimum || power == 0 { break; }
        if power == 4 && compared { fail(p, SYNTAX,meter,context,Poll); break; }
        let token = p.position;
        let negated = take(p, "not",meter,context,Poll);
        let id = make(p, BINARY, p.position,meter,context,Poll);
        if id >= 0 && left >= 0 { p.ast.nodes[id].start = p.ast.nodes[left].start; }
        flag(p, id, if negated { 1 } else { 0 },meter,context,Poll);
        attach(p, id, left,meter,context,Poll);
        if take(p, "between",meter,context,Poll) {
            attach(p, id, expression(p, 5,meter,context,Poll),meter,context,Poll);
            expect(p, "and",meter,context,Poll);
            attach(p, id, expression(p, 5,meter,context,Poll),meter,context,Poll);
        } else if take(p, "in",meter,context,Poll) {
            punctuation(p, '(',meter,context,Poll);
            if query_ahead(p,meter,context,Poll) { attach(p, id, query(p,meter,context,Poll),meter,context,Poll); }
            else {
                let list = begin_node(p, LIST,meter,context,Poll);
                attach(p, list, expression(p,1,meter,context,Poll),meter,context,Poll);
                while symbol(p, ',',meter,context,Poll) { attach(p, list, expression(p,1,meter,context,Poll),meter,context,Poll); }
                attach(p, id, finish(p, list,meter,context,Poll),meter,context,Poll);
            }
            punctuation(p, ')',meter,context,Poll);
        } else if take(p, "like",meter,context,Poll) {
            attach(p, id, expression(p, 5,meter,context,Poll),meter,context,Poll);
            if take(p, "escape",meter,context,Poll) { attach(p, id, expression(p, 5,meter,context,Poll),meter,context,Poll); }
        } else if take(p, "is",meter,context,Poll) {
            let inverted = take(p, "not",meter,context,Poll);
            flag(p, id, if inverted { 1 } else { 0 },meter,context,Poll);
            if take(p, "distinct",meter,context,Poll) {
                flag(p, id, if inverted { 3 } else { 2 },meter,context,Poll);
                expect(p, "from",meter,context,Poll);
                attach(p, id, expression(p, 5,meter,context,Poll),meter,context,Poll);
            } else if word(p, "null",meter,context,Poll) || word(p, "true",meter,context,Poll) || word(p, "false",meter,context,Poll) {
                attach(p, id, begin_node(p, LITERAL,meter,context,Poll),meter,context,Poll); advance(p,meter,context,Poll);
            } else { fail(p, SYNTAX,meter,context,Poll); }
        } else {
            advance(p,meter,context,Poll);
            if word(p, "any",meter,context,Poll) || word(p, "all",meter,context,Poll) || word(p, "some",meter,context,Poll) { fail(p, UNSUPPORTED,meter,context,Poll); }
            attach(p, id, expression(p, power + 1,meter,context,Poll),meter,context,Poll);
        }
        if negated && p.position == token + 1 { fail(p, SYNTAX,meter,context,Poll); }
        left = finish(p, id,meter,context,Poll);
        if power == 4 { compared = true; }
    }
    if word(p, "collate",meter,context,Poll) { fail(p, UNSUPPORTED,meter,context,Poll); }
    p.depth -= 1;
    return left;
}
recursive fn atom<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    if p.status != 0 { return -1; }
    let token = p.position;
    if kind(p,meter,context,Poll) == '+' || kind(p,meter,context,Poll) == '-' || word(p, "not",meter,context,Poll) {
        let power: i32 = if word(p, "not",meter,context,Poll) { 3 } else { 8 };
        let id = begin_node(p, UNARY,meter,context,Poll); advance(p,meter,context,Poll);
        attach(p, id, expression(p, power,meter,context,Poll),meter,context,Poll);
        return finish(p, id,meter,context,Poll);
    }
    if symbol(p, '(',meter,context,Poll) {
        let id = make(p, if query_ahead(p,meter,context,Poll) { SUBQUERY } else { UNARY }, token,meter,context,Poll);
        if query_ahead(p,meter,context,Poll) { attach(p, id, query(p,meter,context,Poll),meter,context,Poll); }
        else {
            attach(p, id, expression(p,1,meter,context,Poll),meter,context,Poll);
            if kind(p,meter,context,Poll) == ',' { fail(p, UNSUPPORTED,meter,context,Poll); }
        }
        punctuation(p, ')',meter,context,Poll);
        return finish(p, id,meter,context,Poll);
    }
    if take(p, "exists",meter,context,Poll) {
        let id = make(p, SUBQUERY, token,meter,context,Poll);
        punctuation(p, '(',meter,context,Poll); attach(p, id, query(p,meter,context,Poll),meter,context,Poll); punctuation(p, ')',meter,context,Poll);
        return finish(p, id,meter,context,Poll);
    }
    if take(p, "case",meter,context,Poll) {
        let id = make(p, CASE_EXPR, token,meter,context,Poll);
        if !word(p, "when",meter,context,Poll) { attach(p, id, expression(p,1,meter,context,Poll),meter,context,Poll); }
        var count: i64 = 0;
        while take(p, "when",meter,context,Poll) {
            let branch = make(p, WHEN_EXPR, p.position - 1,meter,context,Poll);
            attach(p, branch, expression(p,1,meter,context,Poll),meter,context,Poll); expect(p, "then",meter,context,Poll);
            attach(p, branch, expression(p,1,meter,context,Poll),meter,context,Poll); attach(p, id, finish(p, branch,meter,context,Poll),meter,context,Poll);
            count += 1;
        }
        if count == 0 { fail(p, SYNTAX,meter,context,Poll); }
        if take(p, "else",meter,context,Poll) {
            let branch = make(p, WHEN_EXPR, p.position - 1,meter,context,Poll);
            flag(p, branch, 1,meter,context,Poll);
            attach(p, branch, expression(p,1,meter,context,Poll),meter,context,Poll); attach(p, id, finish(p, branch,meter,context,Poll),meter,context,Poll);
        }
        expect(p, "end",meter,context,Poll);
        return finish(p, id,meter,context,Poll);
    }
    if take(p, "cast",meter,context,Poll) {
        let id = make(p, CAST_EXPR, token,meter,context,Poll);
        punctuation(p, '(',meter,context,Poll); attach(p, id, expression(p,1,meter,context,Poll),meter,context,Poll); expect(p, "as",meter,context,Poll);
        attach(p, id, type_name(p,meter,context,Poll),meter,context,Poll); punctuation(p, ')',meter,context,Poll);
        return finish(p, id,meter,context,Poll);
    }
    if kind(p,meter,context,Poll) == gs_lexer::POSITIONAL || kind(p,meter,context,Poll) == gs_lexer::NAMED {
        let style: i32 = if kind(p,meter,context,Poll) == gs_lexer::POSITIONAL { 1 } else { 2 };
        if p.parameter_style != 0 && p.parameter_style != style { fail(p, SYNTAX,meter,context,Poll); return -1; }
        p.parameter_style = style;
        let id = begin_node(p, PARAMETER,meter,context,Poll);
        p.parameter_count += 1;
        if id >= 0 && style == 1 { p.ast.nodes[id].value = p.parameter_count; }
        advance(p,meter,context,Poll); return id;
    }
    if kind(p,meter,context,Poll) == gs_lexer::INTEGER || kind(p,meter,context,Poll) == gs_lexer::DECIMAL ||
       kind(p,meter,context,Poll) == gs_lexer::DOUBLE || kind(p,meter,context,Poll) == gs_lexer::STRING ||
       kind(p,meter,context,Poll) == gs_lexer::BLOB || word(p,"true",meter,context,Poll) || word(p,"false",meter,context,Poll) || word(p,"null",meter,context,Poll) {
        let id = begin_node(p, LITERAL,meter,context,Poll); advance(p,meter,context,Poll); return id;
    }
    if (word(p,"date",meter,context,Poll) || word(p,"timestamp",meter,context,Poll)) &&
       p.ast.tokens[p.position + 1].kind == gs_lexer::STRING {
        let id = begin_node(p, LITERAL,meter,context,Poll); advance(p,meter,context,Poll); advance(p,meter,context,Poll); return finish(p,id,meter,context,Poll);
    }
    if take(p,"extract",meter,context,Poll) {
        let call = make(p,CALL,token,meter,context,Poll);
        attach(p,call,make(p,NAME,token,meter,context,Poll),meter,context,Poll);
        punctuation(p,'(',meter,context,Poll);
        let component = begin_node(p,NAME,meter,context,Poll);
        if !(take(p,"year",meter,context,Poll) || take(p,"month",meter,context,Poll) || take(p,"day",meter,context,Poll) || take(p,"hour",meter,context,Poll) ||
             take(p,"minute",meter,context,Poll) || take(p,"second",meter,context,Poll) || take(p,"microsecond",meter,context,Poll)) { fail(p,SYNTAX,meter,context,Poll); }
        attach(p,call,component,meter,context,Poll);
        expect(p,"from",meter,context,Poll); attach(p,call,expression(p,1,meter,context,Poll),meter,context,Poll); punctuation(p,')',meter,context,Poll);
        return finish(p,call,meter,context,Poll);
    }
    let id = name(p,meter,context,Poll);
    if symbol(p, '.',meter,context,Poll) {
        let qualified = make(p, NAME, token,meter,context,Poll);
        attach(p, qualified, id,meter,context,Poll); attach(p, qualified, name(p,meter,context,Poll),meter,context,Poll);
        if kind(p,meter,context,Poll) == '.' { fail(p, UNSUPPORTED,meter,context,Poll); }
        return finish(p, qualified,meter,context,Poll);
    }
    if symbol(p, '(',meter,context,Poll) {
        let call = make(p, CALL, token,meter,context,Poll);
        attach(p, call, id,meter,context,Poll);
        if take(p, "distinct",meter,context,Poll) { flag(p, call, 1,meter,context,Poll); }
        if symbol(p, '*',meter,context,Poll) {
            if call >= 0 && p.ast.nodes[call].flags != 0 { fail(p,SYNTAX,meter,context,Poll); }
            attach(p, call, make(p, STAR, p.position - 1,meter,context,Poll),meter,context,Poll);
        }
        else if kind(p,meter,context,Poll) != ')' {
            attach(p, call, expression(p,1,meter,context,Poll),meter,context,Poll);
            while symbol(p, ',',meter,context,Poll) { attach(p, call, expression(p,1,meter,context,Poll),meter,context,Poll); }
        } else if call >= 0 && p.ast.nodes[call].flags != 0 { fail(p, SYNTAX,meter,context,Poll); }
        punctuation(p, ')',meter,context,Poll);
        if take(p,"filter",meter,context,Poll) {
            let filter = make(p,FILTER,p.position-1,meter,context,Poll);
            punctuation(p,'(',meter,context,Poll); expect(p,"where",meter,context,Poll); attach(p,filter,expression(p,1,meter,context,Poll),meter,context,Poll);
            punctuation(p,')',meter,context,Poll); attach(p,call,finish(p,filter,meter,context,Poll),meter,context,Poll);
        }
        if take(p,"over",meter,context,Poll) { attach(p,call,window(p,meter,context,Poll),meter,context,Poll); }
        if word(p,"ignore",meter,context,Poll) || word(p,"respect",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
        return finish(p,call,meter,context,Poll);
    }
    return id;
}
recursive fn expression_list<C,Poll>(p: Cursor&, k: i32, token: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = make(p,k,if token >= 0 { token } else { p.position },meter,context,Poll);
    attach(p,id,expression(p,1,meter,context,Poll),meter,context,Poll);
    while symbol(p,',',meter,context,Poll) { attach(p,id,expression(p,1,meter,context,Poll),meter,context,Poll); }
    return finish(p,id,meter,context,Poll);
}
recursive fn order_terms<C,Poll>(p: Cursor&, k: i32, nulls: bool, token: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = make(p,k,if token >= 0 { token } else { p.position },meter,context,Poll);
    loop {
        let term = begin_node(p,ORDER_TERM,meter,context,Poll);
        attach(p,term,expression(p,1,meter,context,Poll),meter,context,Poll);
        var flags: i32 = 0;
        if take(p,"asc",meter,context,Poll) { flags = 1; } else if take(p,"desc",meter,context,Poll) { flags = 2; }
        if nulls && take(p,"nulls",meter,context,Poll) {
            if take(p,"first",meter,context,Poll) { flags += 4; }
            else if take(p,"last",meter,context,Poll) { flags += 8; } else { fail(p,SYNTAX,meter,context,Poll); }
        }
        flag(p,term,flags,meter,context,Poll); attach(p,id,finish(p,term,meter,context,Poll),meter,context,Poll);
        if !symbol(p,',',meter,context,Poll) { break; }
    }
    return finish(p,id,meter,context,Poll);
}
recursive fn frame_bound<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = begin_node(p,BOUND,meter,context,Poll);
    var rank: i64 = 2;
    if take(p,"unbounded",meter,context,Poll) {
        if take(p,"preceding",meter,context,Poll) { rank = 0; }
        else if take(p,"following",meter,context,Poll) { rank = 4; } else { fail(p,SYNTAX,meter,context,Poll); }
    } else if take(p,"current",meter,context,Poll) { expect(p,"row",meter,context,Poll); }
    else {
        if kind(p,meter,context,Poll) == gs_lexer::POSITIONAL || kind(p,meter,context,Poll) == gs_lexer::NAMED {
            attach(p,id,atom(p,meter,context,Poll),meter,context,Poll);
        } else {
            if kind(p,meter,context,Poll) != gs_lexer::INTEGER { fail(p,SYNTAX,meter,context,Poll); }
            attach(p,id,begin_node(p,LITERAL,meter,context,Poll),meter,context,Poll); advance(p,meter,context,Poll);
        }
        if take(p,"preceding",meter,context,Poll) { rank = 1; }
        else if take(p,"following",meter,context,Poll) { rank = 3; } else { fail(p,SYNTAX,meter,context,Poll); }
    }
    if id >= 0 { p.ast.nodes[id].value = rank; }
    return finish(p,id,meter,context,Poll);
}
recursive fn window<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = make(p,OVER,p.position-1,meter,context,Poll);
    if kind(p,meter,context,Poll) != '(' { fail(p,UNSUPPORTED,meter,context,Poll); return id; }
    punctuation(p,'(',meter,context,Poll);
    if take(p,"partition",meter,context,Poll) {
        let token = p.position - 1; expect(p,"by",meter,context,Poll);
        let clause = expression_list(p,PARTITION_BY,token,meter,context,Poll);
        attach(p,id,clause,meter,context,Poll);
    }
    if take(p,"order",meter,context,Poll) {
        let token = p.position-1; expect(p,"by",meter,context,Poll);
        attach(p,id,order_terms(p,ORDER_BY,true,token,meter,context,Poll),meter,context,Poll);
    }
    if word(p,"rows",meter,context,Poll) || word(p,"range",meter,context,Poll) {
        let frame = begin_node(p,FRAME,meter,context,Poll);
        let range = take(p,"range",meter,context,Poll);
        if !range { expect(p,"rows",meter,context,Poll); }
        flag(p,frame,if range { 2 } else { 1 },meter,context,Poll);
        let between = take(p,"between",meter,context,Poll);
        let first = frame_bound(p,meter,context,Poll); attach(p,frame,first,meter,context,Poll);
        var last: i64 = -1;
        if between { expect(p,"and",meter,context,Poll); last = frame_bound(p,meter,context,Poll); attach(p,frame,last,meter,context,Poll); }
        if p.status == 0 && first >= 0 {
            let a = p.ast.nodes[first].value;
            let b = if last >= 0 { p.ast.nodes[last].value } else { 2 };
            if a == 4 || b == 0 || a > b { fail(p,SYNTAX,meter,context,Poll); }
            if range && (!between || a != 0 || b != 2) { fail(p,UNSUPPORTED,meter,context,Poll); }
        }
        attach(p,id,finish(p,frame,meter,context,Poll),meter,context,Poll);
    }
    if word(p,"groups",meter,context,Poll) || word(p,"exclude",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
    punctuation(p,')',meter,context,Poll);
    return finish(p,id,meter,context,Poll);
}

recursive fn select_items<C,Poll>(p: Cursor&, k: i32, token: i64, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = make(p,k,if token >= 0 { token } else { p.position },meter,context,Poll);
    loop {
        let item = begin_node(p,ITEM,meter,context,Poll);
        if symbol(p,'*',meter,context,Poll) { attach(p,item,make(p,STAR,p.position-1,meter,context,Poll),meter,context,Poll); }
        else if (kind(p,meter,context,Poll) == gs_lexer::IDENTIFIER || kind(p,meter,context,Poll) == gs_lexer::QUOTED_IDENTIFIER) &&
                p.position + 2 < p.ast.tokens.len &&
                p.ast.tokens[p.position+1].kind == '.' && p.ast.tokens[p.position+2].kind == '*' {
            attach(p,item,name(p,meter,context,Poll),meter,context,Poll); punctuation(p,'.',meter,context,Poll);
            attach(p,item,begin_node(p,STAR,meter,context,Poll),meter,context,Poll); punctuation(p,'*',meter,context,Poll);
        } else { attach(p,item,expression(p,1,meter,context,Poll),meter,context,Poll); alias(p,item,false,meter,context,Poll); }
        attach(p,id,finish(p,item,meter,context,Poll),meter,context,Poll);
        if !symbol(p,',',meter,context,Poll) { break; }
    }
    return finish(p,id,meter,context,Poll);
}
fn take_join_input<C,Poll>(p: Cursor&, inputs: i64&, meter: gs_work::Meter&, context: C&) -> bool {
    if inputs == MAX_JOIN_INPUTS { fail(p,LIMIT,meter,context,Poll); return false; }
    inputs += 1; return true;
}
recursive fn table_atom<C,Poll>(p: Cursor&, inputs: i64&, meter: gs_work::Meter&, context: C&) -> i64 {
    if !enter(p,meter,context,Poll) { return -1; }
    let id = begin_node(p,TABLE,meter,context,Poll);
    if word(p,"lateral",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
    if symbol(p,'(',meter,context,Poll) {
        let subquery = query_ahead(p,meter,context,Poll);
        if subquery {
            if take_join_input(p,inputs,meter,context,Poll) { attach(p,id,query(p,meter,context,Poll),meter,context,Poll); }
        } else { attach(p,id,table_expr(p,inputs,meter,context,Poll),meter,context,Poll); }
        punctuation(p,')',meter,context,Poll);
        if subquery { alias(p,id,true,meter,context,Poll); }
    } else {
        if !take_join_input(p,inputs,meter,context,Poll) { p.depth -= 1; return id; }
        attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll);
        if symbol(p,'(',meter,context,Poll) {
            let args = begin_node(p,LIST,meter,context,Poll);
            if kind(p,meter,context,Poll) != ')' {
                attach(p,args,expression(p,1,meter,context,Poll),meter,context,Poll);
                while symbol(p,',',meter,context,Poll) { attach(p,args,expression(p,1,meter,context,Poll),meter,context,Poll); }
            }
            punctuation(p,')',meter,context,Poll); attach(p,id,finish(p,args,meter,context,Poll),meter,context,Poll);
        }
        alias(p,id,false,meter,context,Poll);
    }
    p.depth -= 1;
    return finish(p,id,meter,context,Poll);
}
recursive fn table_expr<C,Poll>(p: Cursor&, inputs: i64&, meter: gs_work::Meter&, context: C&) -> i64 {
    var left = table_atom(p,inputs,meter,context,Poll);
    while p.status == 0 {
        if word(p,"natural",meter,context,Poll) || word(p,"lateral",meter,context,Poll) || kind(p,meter,context,Poll) == ',' { fail(p,UNSUPPORTED,meter,context,Poll); break; }
        if !(word(p,"join",meter,context,Poll) || word(p,"inner",meter,context,Poll) || word(p,"left",meter,context,Poll) ||
             word(p,"right",meter,context,Poll) || word(p,"full",meter,context,Poll) || word(p,"cross",meter,context,Poll)) { break; }
        let join = begin_node(p,JOIN,meter,context,Poll);
        if join >= 0 && left >= 0 { p.ast.nodes[join].start = p.ast.nodes[left].start; }
        attach(p,join,left,meter,context,Poll);
        let cross = take(p,"cross",meter,context,Poll);
        if !cross {
            if take(p,"left",meter,context,Poll) || take(p,"right",meter,context,Poll) || take(p,"full",meter,context,Poll) { take(p,"outer",meter,context,Poll); }
            else { take(p,"inner",meter,context,Poll); }
        }
        expect(p,"join",meter,context,Poll); attach(p,join,table_atom(p,inputs,meter,context,Poll),meter,context,Poll);
        if cross {
            if word(p,"on",meter,context,Poll) || word(p,"using",meter,context,Poll) { fail(p,SYNTAX,meter,context,Poll); }
        } else if take(p,"on",meter,context,Poll) {
            let clause = make(p,ON,p.position-1,meter,context,Poll);
            attach(p,clause,expression(p,1,meter,context,Poll),meter,context,Poll); attach(p,join,finish(p,clause,meter,context,Poll),meter,context,Poll);
        } else if take(p,"using",meter,context,Poll) {
            let clause = make(p,USING,p.position-1,meter,context,Poll);
            attach(p,clause,names(p,meter,context,Poll),meter,context,Poll); attach(p,join,finish(p,clause,meter,context,Poll),meter,context,Poll);
        } else { fail(p,SYNTAX,meter,context,Poll); }
        left = finish(p,join,meter,context,Poll);
    }
    return left;
}
recursive fn select_core<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = begin_node(p,SELECT,meter,context,Poll);
    expect(p,"select",meter,context,Poll);
    if take(p,"distinct",meter,context,Poll) { flag(p,id,1,meter,context,Poll); }
    attach(p,id,select_items(p,LIST,-1,meter,context,Poll),meter,context,Poll);
    if word(p,"into",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
    if take(p,"from",meter,context,Poll) {
        let clause = make(p,FROM,p.position-1,meter,context,Poll);
        var inputs: i64 = 0;
        attach(p,clause,table_expr(p,inputs,meter,context,Poll),meter,context,Poll); attach(p,id,finish(p,clause,meter,context,Poll),meter,context,Poll);
    }
    if take(p,"where",meter,context,Poll) {
        let clause = make(p,WHERE,p.position-1,meter,context,Poll);
        attach(p,clause,expression(p,1,meter,context,Poll),meter,context,Poll); attach(p,id,finish(p,clause,meter,context,Poll),meter,context,Poll);
    }
    if take(p,"group",meter,context,Poll) {
        let token = p.position-1; expect(p,"by",meter,context,Poll); attach(p,id,expression_list(p,GROUP_BY,token,meter,context,Poll),meter,context,Poll);
    }
    if take(p,"having",meter,context,Poll) {
        let clause = make(p,HAVING,p.position-1,meter,context,Poll);
        attach(p,clause,expression(p,1,meter,context,Poll),meter,context,Poll); attach(p,id,finish(p,clause,meter,context,Poll),meter,context,Poll);
    }
    if word(p,"window",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
    return finish(p,id,meter,context,Poll);
}
recursive fn select_term<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    if symbol(p,'(',meter,context,Poll) {
        let id = query(p,meter,context,Poll); punctuation(p,')',meter,context,Poll); return id;
    }
    return select_core(p,meter,context,Poll);
}
recursive fn intersect_query<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    var left = select_term(p,meter,context,Poll);
    while take(p,"intersect",meter,context,Poll) {
        let id = make(p,SET_QUERY,p.position-1,meter,context,Poll);
        if id >= 0 && left >= 0 { p.ast.nodes[id].start = p.ast.nodes[left].start; }
        if word(p,"all",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
        attach(p,id,left,meter,context,Poll); attach(p,id,select_term(p,meter,context,Poll),meter,context,Poll); left = finish(p,id,meter,context,Poll);
    }
    return left;
}
recursive fn query<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    if !enter(p,meter,context,Poll) { return -1; }
    let id = begin_node(p,QUERY,meter,context,Poll);
    if take(p,"with",meter,context,Poll) {
        let clause = make(p,WITH_CLAUSE,p.position-1,meter,context,Poll);
        if take(p,"recursive",meter,context,Poll) { flag(p,clause,1,meter,context,Poll); }
        loop {
            let cte = begin_node(p,CTE,meter,context,Poll);
            attach(p,cte,name(p,meter,context,Poll),meter,context,Poll);
            if kind(p,meter,context,Poll) == '(' { attach(p,cte,names(p,meter,context,Poll),meter,context,Poll); }
            expect(p,"as",meter,context,Poll); punctuation(p,'(',meter,context,Poll); attach(p,cte,query(p,meter,context,Poll),meter,context,Poll); punctuation(p,')',meter,context,Poll);
            attach(p,clause,finish(p,cte,meter,context,Poll),meter,context,Poll);
            if !symbol(p,',',meter,context,Poll) { break; }
        }
        attach(p,id,finish(p,clause,meter,context,Poll),meter,context,Poll);
    }
    var left = intersect_query(p,meter,context,Poll);
    while p.status == 0 && (word(p,"union",meter,context,Poll) || word(p,"except",meter,context,Poll)) {
        let except = word(p,"except",meter,context,Poll);
        let set = begin_node(p,SET_QUERY,meter,context,Poll); advance(p,meter,context,Poll);
        if set >= 0 && left >= 0 { p.ast.nodes[set].start = p.ast.nodes[left].start; }
        if take(p,"all",meter,context,Poll) {
            if except { fail(p,UNSUPPORTED,meter,context,Poll); } else { flag(p,set,1,meter,context,Poll); }
        }
        attach(p,set,left,meter,context,Poll); attach(p,set,intersect_query(p,meter,context,Poll),meter,context,Poll); left = finish(p,set,meter,context,Poll);
    }
    attach(p,id,left,meter,context,Poll);
    if take(p,"order",meter,context,Poll) {
        let token = p.position-1; expect(p,"by",meter,context,Poll); attach(p,id,order_terms(p,ORDER_BY,true,token,meter,context,Poll),meter,context,Poll);
    }
    if take(p,"limit",meter,context,Poll) {
        let clause = make(p,LIMIT_CLAUSE,p.position-1,meter,context,Poll);
        attach(p,clause,expression(p,1,meter,context,Poll),meter,context,Poll);
        if take(p,"offset",meter,context,Poll) {
            let offset = make(p,OFFSET,p.position-1,meter,context,Poll);
            attach(p,offset,expression(p,1,meter,context,Poll),meter,context,Poll); attach(p,clause,finish(p,offset,meter,context,Poll),meter,context,Poll);
        }
        attach(p,id,finish(p,clause,meter,context,Poll),meter,context,Poll);
    }
    p.depth -= 1;
    return finish(p,id,meter,context,Poll);
}
recursive fn value_or_default<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    if take(p,"default",meter,context,Poll) { return make(p,DEFAULT_VALUE,p.position-1,meter,context,Poll); }
    return expression(p,1,meter,context,Poll);
}
recursive fn assignments<C,Poll>(p: Cursor&, parent: i64, meter: gs_work::Meter&, context: C&) {
    loop {
        let id = begin_node(p,ASSIGNMENT,meter,context,Poll);
        attach(p,id,name(p,meter,context,Poll),meter,context,Poll); punctuation(p,'=',meter,context,Poll); attach(p,id,value_or_default(p,meter,context,Poll),meter,context,Poll);
        attach(p,parent,finish(p,id,meter,context,Poll),meter,context,Poll);
        if !symbol(p,',',meter,context,Poll) { break; }
    }
}
recursive fn write_statement<C,Poll>(p: Cursor&, trigger: bool, meter: gs_work::Meter&, context: C&) -> i64 {
    let token = p.position;
    var id: i64 = -1;
    if take(p,"insert",meter,context,Poll) {
        id = make(p,INSERT,token,meter,context,Poll);
        expect(p,"into",meter,context,Poll); attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll);
        if kind(p,meter,context,Poll) == '(' && !query_ahead(p,meter,context,Poll) { attach(p,id,names(p,meter,context,Poll),meter,context,Poll); }
        if take(p,"values",meter,context,Poll) {
            let values = make(p,VALUES,p.position-1,meter,context,Poll);
            loop {
                let row = begin_node(p,ROW,meter,context,Poll);
                punctuation(p,'(',meter,context,Poll); attach(p,row,value_or_default(p,meter,context,Poll),meter,context,Poll);
                while symbol(p,',',meter,context,Poll) { attach(p,row,value_or_default(p,meter,context,Poll),meter,context,Poll); }
                punctuation(p,')',meter,context,Poll); attach(p,values,finish(p,row,meter,context,Poll),meter,context,Poll);
                if !symbol(p,',',meter,context,Poll) { break; }
            }
            attach(p,id,finish(p,values,meter,context,Poll),meter,context,Poll);
        } else if take(p,"default",meter,context,Poll) {
            let value = make(p,DEFAULT_VALUE,p.position-1,meter,context,Poll);
            expect(p,"values",meter,context,Poll); attach(p,id,finish(p,value,meter,context,Poll),meter,context,Poll);
        } else { attach(p,id,query(p,meter,context,Poll),meter,context,Poll); }
        if take(p,"on",meter,context,Poll) {
            let upsert = make(p,UPSERT,p.position-1,meter,context,Poll);
            expect(p,"conflict",meter,context,Poll); attach(p,upsert,names(p,meter,context,Poll),meter,context,Poll); expect(p,"do",meter,context,Poll);
            if take(p,"nothing",meter,context,Poll) { flag(p,upsert,1,meter,context,Poll); }
            else {
                expect(p,"update",meter,context,Poll); expect(p,"set",meter,context,Poll); assignments(p,upsert,meter,context,Poll);
                if take(p,"where",meter,context,Poll) {
                    let clause = make(p,WHERE,p.position-1,meter,context,Poll);
                    attach(p,clause,expression(p,1,meter,context,Poll),meter,context,Poll); attach(p,upsert,finish(p,clause,meter,context,Poll),meter,context,Poll);
                }
            }
            attach(p,id,finish(p,upsert,meter,context,Poll),meter,context,Poll);
        }
    } else if take(p,"update",meter,context,Poll) {
        id = make(p,UPDATE,token,meter,context,Poll);
        attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll); alias(p,id,false,meter,context,Poll); expect(p,"set",meter,context,Poll); assignments(p,id,meter,context,Poll);
        if word(p,"from",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
    } else if take(p,"delete",meter,context,Poll) {
        id = make(p,DELETE,token,meter,context,Poll);
        expect(p,"from",meter,context,Poll); attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll); alias(p,id,false,meter,context,Poll);
        if word(p,"using",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
    } else { fail(p,SYNTAX,meter,context,Poll); }
    if id >= 0 && p.ast.nodes[id].kind != INSERT && take(p,"where",meter,context,Poll) {
        let clause = make(p,WHERE,p.position-1,meter,context,Poll);
        attach(p,clause,expression(p,1,meter,context,Poll),meter,context,Poll); attach(p,id,finish(p,clause,meter,context,Poll),meter,context,Poll);
    }
    if take(p,"returning",meter,context,Poll) {
        if trigger { fail(p,UNSUPPORTED,meter,context,Poll); }
        attach(p,id,select_items(p,RETURNING,p.position-1,meter,context,Poll),meter,context,Poll);
    }
    return finish(p,id,meter,context,Poll);
}

fn table_constraint_start<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> bool {
    return word(p,"constraint",meter,context,Poll) || word(p,"primary",meter,context,Poll) || word(p,"unique",meter,context,Poll) ||
           word(p,"check",meter,context,Poll) || word(p,"foreign",meter,context,Poll);
}
fn fk_action<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) {
    if take(p,"restrict",meter,context,Poll) || take(p,"cascade",meter,context,Poll) { return; }
    if take(p,"no",meter,context,Poll) { expect(p,"action",meter,context,Poll); return; }
    if take(p,"set",meter,context,Poll) {
        if word(p,"default",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); } else { expect(p,"null",meter,context,Poll); }
        return;
    }
    fail(p,SYNTAX,meter,context,Poll);
}
fn foreign_options<C,Poll>(p: Cursor&, parent: i64, meter: gs_work::Meter&, context: C&) {
    if take(p,"on",meter,context,Poll) {
        let clause = make(p,FK_OPTION,p.position-1,meter,context,Poll);
        if take(p,"delete",meter,context,Poll) {
            flag(p,clause,1,meter,context,Poll); fk_action(p,meter,context,Poll); attach(p,parent,finish(p,clause,meter,context,Poll),meter,context,Poll);
            if take(p,"on",meter,context,Poll) {
                let update = make(p,FK_OPTION,p.position-1,meter,context,Poll);
                expect(p,"update",meter,context,Poll); flag(p,update,2,meter,context,Poll); fk_action(p,meter,context,Poll);
                attach(p,parent,finish(p,update,meter,context,Poll),meter,context,Poll);
            }
        } else {
            expect(p,"update",meter,context,Poll); flag(p,clause,2,meter,context,Poll); fk_action(p,meter,context,Poll);
            attach(p,parent,finish(p,clause,meter,context,Poll),meter,context,Poll);
        }
    }
    if word(p,"not",meter,context,Poll) && word_at(p,p.position+1,"deferrable",meter,context,Poll) {
        let clause = begin_node(p,FK_OPTION,meter,context,Poll); advance(p,meter,context,Poll); expect(p,"deferrable",meter,context,Poll);
        flag(p,clause,3,meter,context,Poll); attach(p,parent,finish(p,clause,meter,context,Poll),meter,context,Poll);
    } else if take(p,"deferrable",meter,context,Poll) {
        let clause = make(p,FK_OPTION,p.position-1,meter,context,Poll); flag(p,clause,4,meter,context,Poll);
        expect(p,"initially",meter,context,Poll);
        if word(p,"immediate",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); } else { expect(p,"deferred",meter,context,Poll); }
        attach(p,parent,finish(p,clause,meter,context,Poll),meter,context,Poll);
    }
}
fn reference<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = begin_node(p,REFERENCES,meter,context,Poll); expect(p,"references",meter,context,Poll);
    attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll); attach(p,id,names(p,meter,context,Poll),meter,context,Poll); foreign_options(p,id,meter,context,Poll);
    return finish(p,id,meter,context,Poll);
}
recursive fn constraint<C,Poll>(p: Cursor&, table_level: bool, meter: gs_work::Meter&, context: C&) -> i64 {
    let start = p.position;
    var label: i64 = -1;
    if take(p,"constraint",meter,context,Poll) { label = name(p,meter,context,Poll); }
    let id = begin_node(p,CONSTRAINT,meter,context,Poll);
    if id >= 0 { p.ast.nodes[id].start = p.ast.tokens[start].start; }
    attach(p,id,label,meter,context,Poll);
    if take(p,"primary",meter,context,Poll) {
        expect(p,"key",meter,context,Poll); if table_level { attach(p,id,names(p,meter,context,Poll),meter,context,Poll); }
    } else if take(p,"unique",meter,context,Poll) {
        if table_level { attach(p,id,names(p,meter,context,Poll),meter,context,Poll); }
    } else if take(p,"check",meter,context,Poll) {
        punctuation(p,'(',meter,context,Poll); attach(p,id,expression(p,1,meter,context,Poll),meter,context,Poll); punctuation(p,')',meter,context,Poll);
    } else if table_level {
        expect(p,"foreign",meter,context,Poll); expect(p,"key",meter,context,Poll); attach(p,id,names(p,meter,context,Poll),meter,context,Poll);
        attach(p,id,reference(p,meter,context,Poll),meter,context,Poll);
    } else if take(p,"not",meter,context,Poll) { expect(p,"null",meter,context,Poll); }
    else if take(p,"null",meter,context,Poll) {}
    else if take(p,"default",meter,context,Poll) { attach(p,id,expression(p,1,meter,context,Poll),meter,context,Poll); }
    else if take(p,"generated",meter,context,Poll) {
        expect(p,"always",meter,context,Poll); expect(p,"as",meter,context,Poll); punctuation(p,'(',meter,context,Poll);
        attach(p,id,expression(p,1,meter,context,Poll),meter,context,Poll); punctuation(p,')',meter,context,Poll);
        if take(p,"stored",meter,context,Poll) { flag(p,id,1,meter,context,Poll); }
        else if take(p,"virtual",meter,context,Poll) { flag(p,id,2,meter,context,Poll); } else { fail(p,SYNTAX,meter,context,Poll); }
    } else if word(p,"references",meter,context,Poll) { attach(p,id,reference(p,meter,context,Poll),meter,context,Poll); }
    else { fail(p,SYNTAX,meter,context,Poll); }
    return finish(p,id,meter,context,Poll);
}
recursive fn column_definition<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = begin_node(p,COLUMN,meter,context,Poll);
    attach(p,id,name(p,meter,context,Poll),meter,context,Poll); attach(p,id,type_name(p,meter,context,Poll),meter,context,Poll);
    while p.status == 0 && (table_constraint_start(p,meter,context,Poll) || word(p,"not",meter,context,Poll) ||
          word(p,"null",meter,context,Poll) || word(p,"default",meter,context,Poll) || word(p,"generated",meter,context,Poll) || word(p,"references",meter,context,Poll)) {
        attach(p,id,constraint(p,false,meter,context,Poll),meter,context,Poll);
    }
    return finish(p,id,meter,context,Poll);
}
fn if_not_exists<C,Poll>(p: Cursor&, id: i64, meter: gs_work::Meter&, context: C&) {
    if take(p,"if",meter,context,Poll) { expect(p,"not",meter,context,Poll); expect(p,"exists",meter,context,Poll); flag(p,id,1,meter,context,Poll); }
}
recursive fn create_statement<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let start = p.position; expect(p,"create",meter,context,Poll);
    let unique = take(p,"unique",meter,context,Poll);
    var id: i64 = -1;
    if take(p,"table",meter,context,Poll) && !unique {
        id = make(p,CREATE_TABLE,p.position-1,meter,context,Poll); if_not_exists(p,id,meter,context,Poll);
        attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll);
        if word(p,"as",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
        punctuation(p,'(',meter,context,Poll);
        loop {
            if table_constraint_start(p,meter,context,Poll) { attach(p,id,constraint(p,true,meter,context,Poll),meter,context,Poll); }
            else { attach(p,id,column_definition(p,meter,context,Poll),meter,context,Poll); }
            if !symbol(p,',',meter,context,Poll) { break; }
        }
        punctuation(p,')',meter,context,Poll);
        if word(p,"as",meter,context,Poll) || word(p,"without",meter,context,Poll) || word(p,"strict",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
    } else if take(p,"index",meter,context,Poll) {
        id = make(p,CREATE_INDEX,p.position-1,meter,context,Poll); flag(p,id,if unique { 1 } else { 0 },meter,context,Poll);
        attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll); expect(p,"on",meter,context,Poll); attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll);
        punctuation(p,'(',meter,context,Poll); attach(p,id,order_terms(p,LIST,false,-1,meter,context,Poll),meter,context,Poll); punctuation(p,')',meter,context,Poll);
        if take(p,"include",meter,context,Poll) {
            let clause = make(p,INCLUDE,p.position-1,meter,context,Poll);
            attach(p,clause,names(p,meter,context,Poll),meter,context,Poll); attach(p,id,finish(p,clause,meter,context,Poll),meter,context,Poll);
        }
        if take(p,"where",meter,context,Poll) {
            let clause = make(p,WHERE,p.position-1,meter,context,Poll);
            attach(p,clause,expression(p,1,meter,context,Poll),meter,context,Poll); attach(p,id,finish(p,clause,meter,context,Poll),meter,context,Poll);
        }
    } else if !unique && take(p,"view",meter,context,Poll) {
        id = make(p,CREATE_VIEW,p.position-1,meter,context,Poll);
        attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll);
        if kind(p,meter,context,Poll) == '(' { attach(p,id,names(p,meter,context,Poll),meter,context,Poll); }
        expect(p,"as",meter,context,Poll); attach(p,id,query(p,meter,context,Poll),meter,context,Poll);
    } else if !unique && take(p,"trigger",meter,context,Poll) {
        id = make(p,CREATE_TRIGGER,p.position-1,meter,context,Poll);
        attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll);
        if word(p,"before",meter,context,Poll) || word(p,"instead",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
        expect(p,"after",meter,context,Poll);
        let event = begin_node(p,NAME,meter,context,Poll);
        if !(take(p,"insert",meter,context,Poll) || take(p,"update",meter,context,Poll) || take(p,"delete",meter,context,Poll)) { fail(p,SYNTAX,meter,context,Poll); }
        attach(p,id,event,meter,context,Poll);
        if word(p,"of",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
        expect(p,"on",meter,context,Poll); attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll);
        expect(p,"for",meter,context,Poll); expect(p,"each",meter,context,Poll); expect(p,"row",meter,context,Poll);
        if take(p,"when",meter,context,Poll) {
            let clause = make(p,WHEN_EXPR,p.position-1,meter,context,Poll);
            punctuation(p,'(',meter,context,Poll); attach(p,clause,expression(p,1,meter,context,Poll),meter,context,Poll); punctuation(p,')',meter,context,Poll);
            attach(p,id,finish(p,clause,meter,context,Poll),meter,context,Poll);
        }
        expect(p,"begin",meter,context,Poll);
        let body = make(p,TRIGGER_BODY,p.position-1,meter,context,Poll);
        attach(p,body,write_statement(p,true,meter,context,Poll),meter,context,Poll); punctuation(p,';',meter,context,Poll);
        while p.status == 0 && !word(p,"end",meter,context,Poll) {
            attach(p,body,write_statement(p,true,meter,context,Poll),meter,context,Poll); punctuation(p,';',meter,context,Poll);
        }
        expect(p,"end",meter,context,Poll); attach(p,id,finish(p,body,meter,context,Poll),meter,context,Poll);
    } else {
        if word(p,"temp",meter,context,Poll) || word(p,"temporary",meter,context,Poll) || word(p,"virtual",meter,context,Poll) ||
           word(p,"schema",meter,context,Poll) || word(p,"database",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
        else { fail(p,SYNTAX,meter,context,Poll); }
    }
    if id >= 0 { p.ast.nodes[id].start = p.ast.tokens[start].start; }
    return finish(p,id,meter,context,Poll);
}
recursive fn alter_statement<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = begin_node(p,ALTER,meter,context,Poll); expect(p,"alter",meter,context,Poll); expect(p,"table",meter,context,Poll);
    attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll);
    let action = begin_node(p,ALTER,meter,context,Poll);
    if take(p,"add",meter,context,Poll) {
        if table_constraint_start(p,meter,context,Poll) { attach(p,action,constraint(p,true,meter,context,Poll),meter,context,Poll); }
        else { take(p,"column",meter,context,Poll); attach(p,action,column_definition(p,meter,context,Poll),meter,context,Poll); }
    } else if take(p,"drop",meter,context,Poll) {
        if take(p,"constraint",meter,context,Poll) { flag(p,action,1,meter,context,Poll); }
        else { take(p,"column",meter,context,Poll); }
        attach(p,action,name(p,meter,context,Poll),meter,context,Poll);
    } else if take(p,"rename",meter,context,Poll) {
        if take(p,"to",meter,context,Poll) { flag(p,action,1,meter,context,Poll); attach(p,action,name(p,meter,context,Poll),meter,context,Poll); }
        else { take(p,"column",meter,context,Poll); attach(p,action,name(p,meter,context,Poll),meter,context,Poll); expect(p,"to",meter,context,Poll); attach(p,action,name(p,meter,context,Poll),meter,context,Poll); }
    } else if word(p,"alter",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
    else { fail(p,SYNTAX,meter,context,Poll); }
    attach(p,id,finish(p,action,meter,context,Poll),meter,context,Poll); return finish(p,id,meter,context,Poll);
}
fn drop_statement<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = begin_node(p,DROP,meter,context,Poll); expect(p,"drop",meter,context,Poll);
    let target = begin_node(p,NAME,meter,context,Poll);
    if !(take(p,"table",meter,context,Poll) || take(p,"index",meter,context,Poll) || take(p,"view",meter,context,Poll) || take(p,"trigger",meter,context,Poll)) {
        if word(p,"schema",meter,context,Poll) || word(p,"database",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
        else { fail(p,SYNTAX,meter,context,Poll); }
    }
    attach(p,id,target,meter,context,Poll);
    if take(p,"if",meter,context,Poll) { expect(p,"exists",meter,context,Poll); flag(p,id,1,meter,context,Poll); }
    attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll);
    if word(p,"cascade",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
    return finish(p,id,meter,context,Poll);
}
fn transaction_statement<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    let id = begin_node(p,TRANSACTION,meter,context,Poll);
    if take(p,"begin",meter,context,Poll) {
        if word(p,"immediate",meter,context,Poll) || word(p,"exclusive",meter,context,Poll) || word(p,"deferred",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
        take(p,"transaction",meter,context,Poll);
    } else if take(p,"commit",meter,context,Poll) {}
    else if take(p,"rollback",meter,context,Poll) {
        if take(p,"to",meter,context,Poll) { take(p,"savepoint",meter,context,Poll); attach(p,id,name(p,meter,context,Poll),meter,context,Poll); flag(p,id,1,meter,context,Poll); }
    } else if take(p,"savepoint",meter,context,Poll) { attach(p,id,name(p,meter,context,Poll),meter,context,Poll); }
    else if take(p,"release",meter,context,Poll) { take(p,"savepoint",meter,context,Poll); attach(p,id,name(p,meter,context,Poll),meter,context,Poll); }
    else { fail(p,SYNTAX,meter,context,Poll); }
    return finish(p,id,meter,context,Poll);
}
recursive fn statement<C,Poll>(p: Cursor&, meter: gs_work::Meter&, context: C&) -> i64 {
    if !enter(p,meter,context,Poll) { return -1; }
    var id: i64 = -1;
    if query_start(p,meter,context,Poll) || kind(p,meter,context,Poll) == '(' { id = query(p,meter,context,Poll); }
    else if word(p,"insert",meter,context,Poll) || word(p,"update",meter,context,Poll) || word(p,"delete",meter,context,Poll) { id = write_statement(p,false,meter,context,Poll); }
    else if word(p,"create",meter,context,Poll) { id = create_statement(p,meter,context,Poll); }
    else if word(p,"alter",meter,context,Poll) { id = alter_statement(p,meter,context,Poll); }
    else if word(p,"drop",meter,context,Poll) { id = drop_statement(p,meter,context,Poll); }
    else if word(p,"begin",meter,context,Poll) || word(p,"commit",meter,context,Poll) || word(p,"rollback",meter,context,Poll) ||
            word(p,"savepoint",meter,context,Poll) || word(p,"release",meter,context,Poll) { id = transaction_statement(p,meter,context,Poll); }
    else if take(p,"analyze",meter,context,Poll) {
        id = make(p,ANALYZE,p.position-1,meter,context,Poll);
        if kind(p,meter,context,Poll) == gs_lexer::IDENTIFIER || kind(p,meter,context,Poll) == gs_lexer::QUOTED_IDENTIFIER {
            attach(p,id,object_name(p,meter,context,Poll),meter,context,Poll);
        }
        finish(p,id,meter,context,Poll);
    } else if take(p,"explain",meter,context,Poll) {
        id = make(p,EXPLAIN,p.position-1,meter,context,Poll);
        if symbol(p,'(',meter,context,Poll) {
            expect(p,"format",meter,context,Poll);
            if take(p,"json",meter,context,Poll) { flag(p,id,1,meter,context,Poll); }
            else { expect(p,"text",meter,context,Poll); }
            punctuation(p,')',meter,context,Poll);
        }
        if word(p,"query",meter,context,Poll) { fail(p,UNSUPPORTED,meter,context,Poll); }
        attach(p,id,statement(p,meter,context,Poll),meter,context,Poll); finish(p,id,meter,context,Poll);
    } else if word(p,"merge",meter,context,Poll) || word(p,"attach",meter,context,Poll) || word(p,"detach",meter,context,Poll) ||
              word(p,"pragma",meter,context,Poll) || word(p,"vacuum",meter,context,Poll) || word(p,"replace",meter,context,Poll) ||
              word(p,"grant",meter,context,Poll) || word(p,"revoke",meter,context,Poll) || word(p,"truncate",meter,context,Poll) {
        fail(p,UNSUPPORTED,meter,context,Poll);
    } else { fail(p,SYNTAX,meter,context,Poll); }
    p.depth -= 1;
    return id;
}
// Ast is reset even on failure. Only status==0 publishes ast.statement; partial
// nodes on failure are diagnostic scratch, not a bindable statement. The caller
// keeps source immutable for the entire lifetime of the AST and decoded spans.
fn parse_metered<C,Poll>(source: const u8[:], ast: Ast&, limits: ParseLimits, meter: gs_work::Meter&, context: C&) -> ParseResult {
    sync_storage(ast);
    ast.tokens.clear(); ast.query_heads.clear(); ast.nodes.clear(); ast.edges.clear(); ast.statement = -1;
    if meter.status != 0 { return ParseResult { status: meter.status }; }
    if limits.sql_bytes < 0 || limits.sql_bytes > 1048576 || limits.identifier_bytes < 1 ||
       limits.identifier_bytes > 1024 || limits.tokens < 1 || limits.tokens > 262144 ||
       limits.nodes < 1 || limits.nodes > 262144 || limits.edges < 0 || limits.edges > 524288 ||
       limits.nesting < 1 || limits.nesting > 256 || limits.metadata_bytes > STORAGE_LIMIT { return ParseResult { status: MISUSE }; }
    let token_limit = min(limits.tokens,affordable_tokens(ast,limits.metadata_bytes));
    if token_limit < 1 { return ParseResult { status: LIMIT }; }
    let lexical = gs_lexer::lex_metered(source,ast.tokens,gs_lexer::LexLimits {
        sql_bytes: limits.sql_bytes, identifier_bytes: limits.identifier_bytes, tokens: token_limit
    },meter,context,Poll);
    sync_storage(ast);
    if lexical.status != 0 { return ParseResult { status: lexical.status, start: lexical.start, end: lexical.end, subcode: lexical.subcode }; }
    var p = Cursor { source: source, ast: ast, limits: limits };
    classify_queries(p,meter,context,Poll);
    if p.status != 0 { return ParseResult { status: p.status, start: p.error_start, end: p.error_end }; }
    let id = statement(p,meter,context,Poll);
    symbol(p,';',meter,context,Poll);
    if p.status == 0 && kind(p,meter,context,Poll) != 0 { fail(p,SYNTAX,meter,context,Poll); }
    if p.status != 0 { return ParseResult { status: p.status, start: p.error_start, end: p.error_end }; }
    ast.statement = id;
    return ParseResult { statement: id };
}

// Pure entry points specialize the same scanning and Pratt algorithms.
fn parse(source: const u8[:], ast: Ast&, limits: ParseLimits = ParseLimits {}) -> ParseResult {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return parse_metered(source,ast,limits,meter,context,gs_work::uninterrupted);
}
fn decode(source: const u8[:], token: gs_lexer::Token, output: u8[>..]&) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return decode_metered(source,token,output,meter,context,gs_work::uninterrupted);
}
