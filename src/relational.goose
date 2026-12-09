import .binder;
import .window;
namespace gs_relational;

// PDF §§5,20–22: concrete relational operator graph, not an extensible rule
// framework. All persistent edges, strings and lists are indices into flat
// owning arrays. Scalar programs use expression-local register/input indices;
// parameter indices remain statement-wide. No record owns a borrowed row.
// Graph traversal is O(nodes+edges); scalar program storage is O(instructions).
struct Span { start: i64 = 0, count: i64 = 0 }
fn contains(span: Span, length: i64) -> bool {
    return span.start >= 0 && span.count >= 0 && span.start <= length && span.count <= length - span.start;
}
const INVALID: u8 = 0;
const UNIT: u8 = 1;
const VALUES: u8 = 2;
const SCAN: u8 = 3;
const PROVIDER: u8 = 4;
const JOIN: u8 = 5;
const FILTER: u8 = 6;
const PROJECT: u8 = 7;
const GROUP: u8 = 8;
const DISTINCT: u8 = 9;
const SORT: u8 = 10;
const LIMIT: u8 = 11;
const SET: u8 = 12;
const WINDOW: u8 = 13;
const CTE_READ: u8 = 14;
const RECURSIVE_READ: u8 = 15;
const INDEX_UNION: u8 = 16;
const JOIN_CHOICE: u8 = 17;
const SUBSET_DP: i64 = 1;
const JOIN_BEAM: i64 = 2;
const INNER: u8 = 1;
const LEFT: u8 = 2;
const RIGHT: u8 = 3;
const FULL: u8 = 4;
const CROSS: u8 = 5;
const NESTED: u8 = 1;
const HASH: u8 = 2;
const INDEXED: u8 = 3;
const UNION_ALL: u8 = 1;
const UNION_DISTINCT: u8 = 2;
const INTERSECT: u8 = 3;
const EXCEPT: u8 = 4;
const COLUMN_INPUT: u8 = 1;
const AGGREGATE_INPUT: u8 = 2;
const WINDOW_INPUT: u8 = 3;
const SUBQUERY_INPUT: u8 = 4;
const HOST_INPUT: u8 = 5;
const SCALAR_SUBQUERY: u8 = 1;
const EXISTS_SUBQUERY: u8 = 2;
const IN_SUBQUERY: u8 = 3;

struct Field {
    descriptor: gs_value::Type = gs_value::Type {}, nullable: bool = true,
    name: Span = Span {}, qualifier: Span = Span {}, visible: bool = true,
    operand: i64 = -1, object_id: u64 = 0, column_id: u64 = 0
}
struct Operand {
    kind: u8 = INVALID, descriptor: gs_value::Type = gs_value::Type {},
    // COLUMN: field index; other kinds: corresponding call/spec index.
    source: i64 = -1, effects: gs_binder::Effects = gs_binder::Effects {}
}
struct Parameter { descriptor: gs_value::Type = gs_value::Type {}, name: Span = Span {} }
struct Constant {
    descriptor: gs_value::Type = gs_value::Type {}, is_null: bool = true,
    integer: i64 = 0, real: f64 = 0.0, bytes: Span = Span {}
}
struct Expression {
    instructions: Span = Span {}, registers: Span = Span {}, constants: Span = Span {},
    // ids[inputs] contains Operand indices in LOAD_COLUMN local-index order.
    inputs: Span = Span {}, descriptor: gs_value::Type = gs_value::Type {},
    effects: gs_binder::Effects = gs_binder::Effects {}, source_start: i64 = 0, source_end: i64 = 0
}
struct Node {
    kind: u8 = INVALID, left: i64 = -1, right: i64 = -1, spec: i64 = -1,
    // ids[fields] is the logical schema, including qualified-only USING inputs.
    // ids[required] is the materialized schema after backward column pruning.
    fields: Span = Span {}, required: Span = Span {},
    effects: gs_binder::Effects = gs_binder::Effects {},
    estimated_rows: u64 = 0, estimated_bytes: u64 = 0
}
// Argument ordinal, not an expression ID: executor evaluates arguments once
// per open (or per outer row for INDEXED joins). IS_NULL permits typed NULL;
// ordinary comparisons with NULL produce an empty interval.
struct IndexBound { term: i64 = 0, argument: i64 = 0, operation: u16 = 0 }
struct Source {
    object_id: u64 = 0, name: Span = Span {}, fields: Span = Span {},
    arguments: Span = Span {}, registry_id: u64 = 0, function_id: u64 = 0,
    index_id: u64 = 0, bound_count: i64 = 0, bounds: IndexBound[32] = [IndexBound {};32],
    // In required-field order: INCLUDE ordinals are nonnegative, key
    // ordinals are -1 minus the position. A covered COUNT(*) needs no fields.
    covering: bool = false, index_reverse: bool = false, index_projection: Span = Span {},
    // Private physical field ID: an index interval emits only this row ID;
    // a table source takes it from the outer invocation to fetch one row.
    row_identity: i64 = -1,
    // Physical hints on the runtime's source copy, never stored in logical IR.
    reuse_leaf: bool = false,
    batch_predicate: i64 = -1,
    batch_projection: i64 = -1,
    batch_output: bool = false,
    estimated_rows: u64 = 0, estimated_bytes: u64 = 0
}
struct Values { expressions: Span = Span {}, rows: i64 = 0, columns: i64 = 0 }
struct Projection {
    expressions: Span = Span {},
    // Optional physical field IDs in output ordinal order (-1: evaluate
    // the original expression). Logical schemas and reference plans are unchanged.
    index_fields: Span = Span {}
}
struct Join {
    kind: u8 = INNER, predicate: i64 = -1, access_path: u8 = NESTED,
    // Matched USING fields retain both qualified originals. Merged output
    // expressions implement LEFT/RIGHT/FULL coalescing, never a name rewrite.
    merged_expressions: Span = Span {}, merged_fields: Span = Span {},
    left_keys: Span = Span {}, right_keys: Span = Span {}, null_safe: bool = false,
    // Physical extraction from ON: the unchanged predicate is authoritative
    // for scan/reference execution. USING has no such residual expression.
    predicate_keys: bool = false,
    // True when every conjunct of predicate was extracted into left_keys/right_keys
    // with no residual filter, so hash-join probe matches need not re-evaluate predicate.
    keys_exact: bool = false
}
struct Aggregate {
    kind: u8 = 0, argument: i64 = -1, filter: i64 = -1, distinct: bool = false,
    descriptor: gs_value::Type = gs_value::Type {}, output: i64 = -1
}
struct Group { keys: Span = Span {}, key_fields: Span = Span {}, aggregates: Span = Span {} }
struct OrderTerm { expression: i64 = -1, descending: bool = false, nulls_first: bool = false }
struct Sort { terms: Span = Span {}, supplied_by_index: bool = false }
struct Limit { limit: i64 = -1, offset: i64 = -1 }
struct SetOperation { kind: u8 = UNION_DISTINCT }
struct WindowCall {
    // Ranking/offset IDs are gs_window constants; aggregate calls use kind=0
    // and an explicit nonzero gs_aggregate kind.
    kind: u8 = 0, aggregate_kind: u8 = 0, argument: i64 = -1, filter: i64 = -1,
    offset: i64 = -1, fallback: i64 = -1, output: i64 = -1,
    descriptor: gs_value::Type = gs_value::Type {},
    frame: gs_window::Frame = gs_window::Frame {},
    // Literal/parameter offsets are evaluated once before any output (§11).
    // -1 uses the corresponding literal offset already held by frame.
    frame_start: i64 = -1, frame_end: i64 = -1
}
struct Window {
    partition: Span = Span {}, order: Span = Span {}, calls: Span = Span {}
}
struct Cte {
    name: Span = Span {}, root: i64 = -1, fields: Span = Span {},
    is_recursive: bool = false, recursive_root: i64 = -1, scope_root: i64 = -1,
    effects: gs_binder::Effects = gs_binder::Effects {}
}
struct CteRead { cte: i64 = -1, fields: Span = Span {} }
struct Subquery {
    kind: u8 = SCALAR_SUBQUERY, root: i64 = -1, argument: i64 = -1,
    descriptor: gs_value::Type = gs_value::Type {}
}
struct HostCall {
    registry_id: u64 = 0, function_id: u64 = 0, arguments: Span = Span {},
    descriptor: gs_value::Type = gs_value::Type {}, effects: gs_binder::Effects = gs_binder::Effects {}
}
root struct Plan {
    root: i64 = -1, schema_epoch: u64 = 0, function_epoch: u64 = 0,
    nodes: Node[>..] = [], fields: Field[>..] = [], operands: Operand[>..] = [],
    expressions: Expression[>..] = [], instructions: gs_expression::Instruction[>..] = [],
    register_types: gs_value::Type[>..] = [], constants: Constant[>..] = [], parameters: Parameter[>..] = [],
    sources: Source[>..] = [], values: Values[>..] = [], projections: Projection[>..] = [],
    joins: Join[>..] = [], groups: Group[>..] = [], aggregates: Aggregate[>..] = [],
    order_terms: OrderTerm[>..] = [], sorts: Sort[>..] = [], limits: Limit[>..] = [], sets: SetOperation[>..] = [],
    windows: Window[>..] = [], window_calls: WindowCall[>..] = [], ctes: Cte[>..] = [], cte_reads: CteRead[>..] = [],
    subqueries: Subquery[>..] = [], host_calls: HostCall[>..] = [], ids: i64[>..] = [], bytes: u8[>..] = []
}

// Borrowed immutable payload, following the slice-view model of
// https://doc.rust-lang.org/book/ch04-03-slices.html. Construction is O(1)
// time/space: only slice descriptors are copied, never plan elements.
// The owner must outlive every use, and its arrays must not mutate or relocate
// while borrowed. Every index/span stays local to its corresponding slice.
struct View {
    root: i64 = -1, schema_epoch: u64 = 0, function_epoch: u64 = 0,
    nodes: const Node[:], fields: const Field[:], operands: const Operand[:],
    expressions: const Expression[:], instructions: const gs_expression::Instruction[:],
    register_types: const gs_value::Type[:], constants: const Constant[:], parameters: const Parameter[:],
    sources: const Source[:], values: const Values[:], projections: const Projection[:],
    joins: const Join[:], groups: const Group[:], aggregates: const Aggregate[:],
    order_terms: const OrderTerm[:], sorts: const Sort[:], limits: const Limit[:], sets: const SetOperation[:],
    windows: const Window[:], window_calls: const WindowCall[:], ctes: const Cte[:], cte_reads: const CteRead[:],
    subqueries: const Subquery[:], host_calls: const HostCall[:], ids: const i64[:], bytes: const u8[:]
}
fn view(plan: const Plan&) -> View {
    return View {
        root: plan.root, schema_epoch: plan.schema_epoch, function_epoch: plan.function_epoch,
        nodes: plan.nodes[..], fields: plan.fields[..], operands: plan.operands[..],
        expressions: plan.expressions[..], instructions: plan.instructions[..],
        register_types: plan.register_types[..], constants: plan.constants[..], parameters: plan.parameters[..],
        sources: plan.sources[..], values: plan.values[..], projections: plan.projections[..],
        joins: plan.joins[..], groups: plan.groups[..], aggregates: plan.aggregates[..],
        order_terms: plan.order_terms[..], sorts: plan.sorts[..], limits: plan.limits[..], sets: plan.sets[..],
        windows: plan.windows[..], window_calls: plan.window_calls[..], ctes: plan.ctes[..], cte_reads: plan.cte_reads[..],
        subqueries: plan.subqueries[..], host_calls: plan.host_calls[..], ids: plan.ids[..], bytes: plan.bytes[..]
    };
}
