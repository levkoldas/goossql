import math;
import .query_catalog;
import .query_index;
import .statistics;
import .query_join_search;
namespace gs_query_compile;

// PDF §§9–11,20–22. Name lookup and grouping reference:
// https://www.postgresql.org/docs/current/queries-table-expressions.html
// https://www.postgresql.org/docs/current/sql-select.html
// This dialect deliberately does NOT implement PostgreSQL's FD relaxation.
// Flat lexical lookup costs O(references * visible fields); structural grouping
// costs O(expression edges * grouping keys). All loops share the caller meter.
// Graph storage is O(AST + expanded schema + emitted scalar instructions).
const NAME: i32 = 1003;
const TYPE: i32 = 1004;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
const UNSUPPORTED: i32 = 1002;
const ALLOW_AGGREGATE: u8 = 1;
const ALLOW_WINDOW: u8 = 2;
struct Options {
    scalar: gs_binder::Options = gs_binder::Options {},
    parse: gs_parser::ParseLimits = gs_parser::ParseLimits {},
    schema_epoch: u64 = 0, function_epoch: u64 = 0,
    persisted: bool = false,
    join_search: gs_query_join_search::Options = gs_query_join_search::Options {}
}
struct Scope { parent: i64 = -1, fields: gs_relational::Span = gs_relational::Span {}, block_id: i64 = -1, root: i64 = -1 }
struct CteName {
    scope: i64 = -1, cte: i64 = -1, ast: i64 = -1, state: u8 = 0, recursive_clause: bool = false,
    frontier: i64 = -1, frontier_scope_root: i64 = -1
}
struct Request { scalar: gs_binder::Request, expression: i64 = -1, scope: i64 = -1, grouped: bool = false }
struct Block { scope: i64 = -1, group: i64 = -1, aggregates: gs_relational::Span = gs_relational::Span {}, distinct: bool = false, projection: i64 = -1 }
struct Origin { node: i64 = -1, alternate: i64 = -1 }
struct WindowOrigin { ast: i64 = -1, scope: i64 = -1, block_id: i64 = -1 }
struct ViewUse { object: u64 = 0, root: i64 = -1, active: bool = false }
struct Capacity { elements: i64 = 0 }
struct IndexOrderValue { field: i64 = -1, stored_term: i64 = -1 }
struct JoinOrdering { relation: i64 = -1, index: u64 = 0, reverse: bool = false, terms: i64 = 0, covered: bool = false }
struct IndexChoice {
    source: gs_relational::Source = gs_relational::Source {},
    bounds: i64[32] = [-1;32], cost: f64 = 0.0, table_rows: f64 = 0.0, globally_unique: bool = false
}
const MAX_OR_BRANCHES: i64 = 8;
const MAX_HASH_KEYS: i64 = 32;
struct JoinKeys {
    left: i64[MAX_HASH_KEYS] = [-1;MAX_HASH_KEYS], right: i64[MAX_HASH_KEYS] = [-1;MAX_HASH_KEYS], count: i64 = 0, exact: bool = true
}
const JOIN_RELATIONS: i64 = gs_query_join_search::MAX_RELATIONS;
const JOIN_SHAPES: i64 = JOIN_RELATIONS * 2 - 1;
const JOIN_LINKS: i64 = (JOIN_RELATIONS - 1) * MAX_HASH_KEYS;
struct JoinRegion {
    leaves: i64[JOIN_RELATIONS] = [-1;JOIN_RELATIONS],
    leaf_filters: i64[JOIN_RELATIONS] = [-1;JOIN_RELATIONS],
    relations: i64 = 0,
    shape: gs_query_join_search::Shape[JOIN_SHAPES] = [gs_query_join_search::Shape {};JOIN_SHAPES],
    nodes: i64[JOIN_SHAPES] = [-1;JOIN_SHAPES], count: i64 = 0,
    predicates: i64[JOIN_RELATIONS - 1] = [-1;JOIN_RELATIONS - 1], joins: i64 = 0,
    terms: i64 = 0
}
struct JoinLink { ast: i64 = -1, first: i64 = -1, second: i64 = -1 }
struct NodeCache { ready: bool = false, spelling: gs_relational::Span = gs_relational::Span {}, mapping: i64 = -1 }
struct LiteralCache { ready: bool = false, value: gs_binder::Constant = gs_binder::Constant {} }
struct RelationName { scope: i64 = -1, qualifier: gs_relational::Span = gs_relational::Span {}, fields: gs_relational::Span = gs_relational::Span {} }
struct ItemExpansion { ast: i64 = -1, fields: gs_relational::Span = gs_relational::Span {} }
struct JoinOrigin { ast: i64 = -1, join: i64 = -1 }
struct UsingMerge { derived: i64 = -1, expression: i64 = -1, left: i64 = -1, right: i64 = -1, output: i64 = -1 }
struct HostUse { node: i64 = -1, scope: i64 = -1, operand: i64 = -1, mapping: i64 = -1, resolved: bool = false }
// The metadata graph owns no physical operators. An open field represents an
// unresolved relation namespace, not a guessed union of provider output schemas.
struct MetadataField {
    name: gs_relational::Span = gs_relational::Span {}, qualifier: gs_relational::Span = gs_relational::Span {},
    binding: gs_binder::NodeColumn = gs_binder::NodeColumn { node: -1, index: -1, rule: gs_binder::INPUT_VARIABLE },
    object: u64 = 0, column: u64 = 0, visible: bool = true, open: bool = false, provider: i64 = -1
}
struct MetadataScope { parent: i64 = -1, fields: gs_relational::Span = gs_relational::Span {} }
struct MetadataCte {
    scope: i64 = -1, ast: i64 = -1, name: gs_relational::Span = gs_relational::Span {},
    fields: gs_relational::Span = gs_relational::Span {}, state: u8 = 0, recursive_clause: bool = false
}
struct MetadataNode { mapping: i64 = -1, selected: i64 = -1 }
root struct Workspace {
    source: u8[>..] = [],
    scopes: Scope[>..] = [], ctes: CteName[>..] = [], blocks: Block[>..] = [], origins: Origin[>..] = [],
    mappings: gs_binder::NodeColumn[>..] = [], requests: Request[>..] = [], scalar_requests: gs_binder::Request[>..] = [],
    bindings: gs_query_catalog::Binding[>..] = [], views: ViewUse[>..] = [], windows: WindowOrigin[>..] = [],
    references: gs_query_catalog::Binding[>..] = [], subquery_asts: i64[>..] = [],
    aggregate_ids: i64[>..] = [], window_ids: i64[>..] = [], scratch: i64[>..] = [],
    literal_bytes: u8[>..] = [],
    node_cache: NodeCache[>..] = [], literals: LiteralCache[>..] = [],
    relations: RelationName[>..] = [],
    items: ItemExpansion[>..] = [], item_fields: i64[>..] = [], join_origins: JoinOrigin[>..] = [],
    using_merges: UsingMerge[>..] = [],
    inference_mappings: gs_binder::NodeColumn[>..] = [], inference_requests: gs_binder::Request[>..] = [],
    learned: gs_value::Type[>..] = [],
    discovery_mappings: gs_binder::NodeColumn[>..] = [], discovery_requests: gs_binder::Request[>..] = [],
    host_uses: HostUse[>..] = [],
    metadata_fields: MetadataField[>..] = [], metadata_scopes: MetadataScope[>..] = [],
    metadata_ctes: MetadataCte[>..] = [], metadata_nodes: MetadataNode[>..] = [],
    metadata_requests: gs_binder::Request[>..] = [], metadata_names: gs_relational::Span[>..] = [],
    live_fields: bool[>..] = [], live_expressions: bool[>..] = [], live_operands: bool[>..] = [],
    changed: bool = false,
    capacities: Capacity[81] = [Capacity {};81], charged: u64 = 0,
    diagnostic: gs_binder::Diagnostic = gs_binder::Diagnostic {}, depth: i64 = 0
}
const EMPTY_REQUESTS: gs_binder::Request[0] = [];

fn requested_ast(workspace: const Workspace&, expression_id: i64) -> i64 {
    // Requests and expression slots are appended together and never reordered.
    if expression_id < 0 || expression_id >= workspace.requests.len { return -1; }
    return workspace.requests[expression_id].scalar.node;
}

// Admission is a live broker lease covering BOTH output and retained preparation
// roots. Do not release it while either root or the parser/binder owners survive.
// Workspace, AST and scalar-plan owners are supplied separately, never nested.
fn prepare_bound_metered<C,Poll>(sql: const u8[:], manifest: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    workspace: Workspace&, syntax: gs_parser::Ast&, scalar_plan: gs_binder::Plan&, plan: gs_relational::Plan&, options: Options, broker: gs_memory::Broker&, lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    let result = prepare_owned_metered(sql,manifest,schema,hosts,workspace,syntax,scalar_plan,plan,options,broker,lease,meter,context,
        false,gs_relational::Span {},EMPTY_REQUESTS,0,-1,gs_relational::Span {},false,Poll);
    return result;
}
fn prepare(sql: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    workspace: Workspace&, syntax: gs_parser::Ast&, scalar_plan: gs_binder::Plan&, plan: gs_relational::Plan&, broker: gs_memory::Broker&, lease: gs_host::Lease,
    options: Options = Options {}) -> gs_binder::Diagnostic {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return prepare_metered(sql,schema,hosts,workspace,syntax,scalar_plan,plan,options,broker,lease,meter,context,gs_work::uninterrupted);
}

fn prepare_metered<C,Poll>(sql: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    workspace: Workspace&, syntax: gs_parser::Ast&, scalar_plan: gs_binder::Plan&, plan: gs_relational::Plan&, options: Options, broker: gs_memory::Broker&, lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    if options.scalar.work < 0 { return gs_binder::Diagnostic { status: MISUSE }; }
    let reserve = if meter.remaining > options.scalar.work as u64 { meter.remaining - options.scalar.work as u64 } else { 0 as u64 };
    meter.remaining -= reserve; let initial = meter.remaining;
    var result = prepare_bound_metered(sql,"",schema,hosts,workspace,syntax,scalar_plan,plan,options,broker,lease,meter,context,Poll);
    result.work_used = (initial - meter.remaining) as i64; meter.remaining += reserve;
    if meter.status != 0 { result.status = meter.status; plan.root = -1; } return result;
}

// AST -> typed relational IR is a separate stage, as in
// https://llvm.org/docs/tutorial/MyFirstLanguageFrontend/LangImpl03.html .
// Adopt the caller's admitted parser ledger in the SAME compilation lease;
// neither parsing nor admission of that backing is repeated.
fn prepare_parsed_metered<C,Poll>(sql: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    workspace: Workspace&, syntax: gs_parser::Ast&, scalar_plan: gs_binder::Plan&, plan: gs_relational::Plan&,
    options: Options, broker: gs_memory::Broker&, lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> gs_binder::Diagnostic {
    let result = prepare_owned_metered(sql,"",schema,hosts,workspace,syntax,scalar_plan,plan,options,broker,lease,meter,context,
        false,gs_relational::Span {},EMPTY_REQUESTS,0,-1,gs_relational::Span {},true,Poll);
    return result;
}

fn same_effects(a: gs_binder::Effects, b: gs_binder::Effects) -> bool {
    return a.volatility == b.volatility && a.may_error == b.may_error && a.external_effects == b.external_effects &&
        a.row_dependent == b.row_dependent && a.parameter_dependent == b.parameter_dependent && a.schema_safe == b.schema_safe;
}

// Clear owning roots directly; admission/high-water records deliberately remain
// live for reuse. Release the lease only after all four owners leave scope.
fn reset(workspace: Workspace&, plan: gs_relational::Plan&, ast: gs_parser::Ast&, scalar: gs_binder::Plan&) {
    plan.root = -1; plan.schema_epoch = 0; plan.function_epoch = 0;
    plan.nodes.clear(); plan.fields.clear(); plan.operands.clear(); plan.expressions.clear(); plan.instructions.clear();
    plan.register_types.clear(); plan.constants.clear(); plan.parameters.clear(); plan.sources.clear(); plan.values.clear();
    plan.projections.clear(); plan.joins.clear(); plan.groups.clear(); plan.aggregates.clear(); plan.order_terms.clear(); plan.sorts.clear();
    plan.limits.clear(); plan.sets.clear(); plan.windows.clear(); plan.window_calls.clear(); plan.ctes.clear(); plan.cte_reads.clear();
    plan.subqueries.clear(); plan.host_calls.clear(); plan.ids.clear(); plan.bytes.clear();
    gs_parser::sync_storage(ast); ast.tokens.clear(); ast.query_heads.clear(); ast.nodes.clear(); ast.edges.clear(); ast.statement = -1;
    scalar.bound_ready = false; scalar.bound.clear(); scalar.parameters.clear(); scalar.parameter_types.clear(); scalar.column_types.clear();
    scalar.constants.clear(); scalar.bytes.clear(); scalar.names.clear(); scalar.parameter_control.clear(); scalar.parameter_hashes.clear();
    scalar.parameter_payloads.clear(); scalar.instructions.clear(); scalar.register_types.clear(); scalar.expressions.clear();
    workspace.source.clear(); workspace.scopes.clear(); workspace.ctes.clear(); workspace.blocks.clear(); workspace.origins.clear();
    workspace.mappings.clear(); workspace.requests.clear(); workspace.scalar_requests.clear(); workspace.bindings.clear(); workspace.views.clear();
    workspace.items.clear(); workspace.item_fields.clear(); workspace.join_origins.clear();
    workspace.using_merges.clear(); workspace.host_uses.clear();
    workspace.windows.clear(); workspace.references.clear(); workspace.subquery_asts.clear(); workspace.aggregate_ids.clear(); workspace.window_ids.clear();
    workspace.scratch.clear(); workspace.literal_bytes.clear(); workspace.node_cache.clear(); workspace.literals.clear(); workspace.relations.clear();
    workspace.inference_mappings.clear(); workspace.inference_requests.clear(); workspace.learned.clear();
    workspace.discovery_mappings.clear(); workspace.discovery_requests.clear(); workspace.live_fields.clear(); workspace.live_expressions.clear(); workspace.live_operands.clear();
    workspace.metadata_fields.clear(); workspace.metadata_scopes.clear(); workspace.metadata_ctes.clear();
    workspace.metadata_nodes.clear(); workspace.metadata_requests.clear(); workspace.metadata_names.clear();
    workspace.changed = false; workspace.diagnostic = gs_binder::Diagnostic {}; workspace.depth = 0;
}
// DML/default/assignment callers supply ALL statement requests together, after
// parsing into the separately supplied AST. The input schema and names already belong to Plan;
// no expression is independently prepared and parameter slots remain AST-wide.
// Returns exactly requests.len contiguous Expression slots. Optional source_query
// is a QUERY node in this same AST; its relational root is installed in plan.root.
// source_targets names plan Field IDs (through plan.ids) in insertion order.
// Source output assignment contexts and every scalar request share one inference
// graph, including OLD/NEW lexical inputs supplied in input_fields. The mutation
// caller validates which outer captures are legal and materializes source rows.
// `allowed=0` excludes aggregates/windows inside mutation scalar expressions.
fn prepare_expressions_metered<C,Poll>(source: const u8[:], schema: const gs_catalog::View&, hosts: const gs_query_catalog::Hosts&,
    input_fields: gs_relational::Span, requests: const gs_binder::Request[:], allowed: u8,
    workspace: Workspace&, syntax: gs_parser::Ast&, scalar_plan: gs_binder::Plan&, plan: gs_relational::Plan&, options: Options, broker: gs_memory::Broker&, lease: gs_host::Lease,
    meter: gs_work::Meter&, context: C&, source_query: i64 = -1,
    source_targets: gs_relational::Span = gs_relational::Span {}) -> gs_binder::Diagnostic, gs_relational::Span {
    return prepare_owned_metered(source,"",schema,hosts,workspace,syntax,scalar_plan,plan,options,broker,lease,meter,context,
        true,input_fields,requests,allowed,source_query,source_targets,false,Poll);
}

fn prepare_owned_metered<C,Poll>(sql: const u8[:], manifest: const u8[:], schema: const gs_catalog::View&,
    hosts: const gs_query_catalog::Hosts&, workspace: Workspace&, syntax: gs_parser::Ast&, scalar_plan: gs_binder::Plan&, plan: gs_relational::Plan&,
    options: Options, broker: gs_memory::Broker&, lease: gs_host::Lease, meter: gs_work::Meter&, context: C&,
    scalar_only: bool, input_fields: gs_relational::Span, requests: const gs_binder::Request[:], allowed: u8,
    source_query: i64, source_targets: gs_relational::Span, parsed_query: bool)
    -> gs_binder::Diagnostic, gs_relational::Span {
    // Captured owners keep exact roots across destructive parser/binder stages.
    // No opaque context reference merges these owners with immutable inputs.
    fn fail(status: i32, node: i64) {
        if workspace.diagnostic.status != 0 { return; }
        var result = gs_binder::Diagnostic { status: status, node: node };
        if node >= 0 && node < syntax.nodes.len {
            result.start = syntax.nodes[node].start; result.end = syntax.nodes[node].end;
        }
        workspace.diagnostic = result;
    }

    fn charge<C,Poll>(meter: gs_work::Meter&, context: C&) -> bool {
        if workspace.diagnostic.status != 0 { return false; }
        if !gs_work::spend(meter,context,1,Poll) { fail(meter.status,-1); return false; }
        return true;
    }

    // Retained backing is charged per builder, including alignment/page rounding.
    // AST builders share the parser's ledger; do not charge their elements twice.
    fn append<T>(array: T[>..]&, slot: i64, item: T) -> i64 {
        if workspace.diagnostic.status != 0 { return -1; }
        let id = array.len; let high = workspace.capacities[slot].elements;
        if slot == 15 && id >= options.scalar.nodes { fail(LIMIT,-1); return -1; }
        if slot == 15 || slot == 16 || slot == 19 {
            if !admit_ast(syntax.tokens.len + (if slot == 19 { 1 } else { 0 }),
                syntax.query_heads.len,syntax.nodes.len + (if slot == 15 { 1 } else { 0 }),
                syntax.edges.len + (if slot == 16 { 1 } else { 0 })) { return -1; }
        } else if id >= high {
            let size = gs_parser::array_storage(id + 1,item) - gs_parser::array_storage(high,item);
            if size > gs_memory::MAX_LIMIT - workspace.charged ||
               (size != 0 && !gs_host::lease_valid(broker,lease,workspace.charged + size)) { fail(LIMIT,-1); return -1; }
            workspace.charged += size; workspace.capacities[slot].elements = id + 1;
        }
        array.push(item); return id;
    }

    fn child(node: i64, ordinal: i64) -> i64 {
        if node < 0 || node >= syntax.nodes.len { return -1; }
        var edge = syntax.nodes[node].first;
        for i in ordinal { if edge < 0 { return -1; } edge = syntax.edges[edge].next; }
        return if edge < 0 { -1 } else { syntax.edges[edge].child };
    }

    fn clause(node: i64, kind: i32) -> i64 {
        if node < 0 { return -1; }
        var edge = syntax.nodes[node].first;
        while edge >= 0 {
            let id = syntax.edges[edge].child;
            if syntax.nodes[id].kind == kind { return id; }
            edge = syntax.edges[edge].next;
        }
        return -1;
    }

    fn text(span: gs_relational::Span) -> const u8[:] { return plan.bytes[span.start..span.start + span.count]; }

    fn equal(a: const u8[:], b: const u8[:]) -> bool {
        let matches = gs_catalog::equal_metered(a,b,meter,context,Poll);
        if meter.status != 0 { fail(meter.status,-1); }
        return matches;
    }
    fn same(a: gs_relational::Span, b: gs_relational::Span) -> bool { return equal(text(a),text(b)); }

    fn copy_bytes<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        let start = plan.bytes.len;
        for byte in bytes { if !charge(meter,context,Poll) { break; } append(plan.bytes,0,byte); }
        return gs_relational::Span { start,plan.bytes.len - start };
    }

    fn name<C,Poll>(node: i64, meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        if node < 0 { return gs_relational::Span {}; }
        while workspace.node_cache.len <= node {
            if !charge(meter,context,Poll) { return gs_relational::Span {}; }
            append(workspace.node_cache,53,NodeCache {});
        }
        if workspace.node_cache[node].ready { return workspace.node_cache[node].spelling; }
        let token = syntax.tokens[syntax.nodes[node].token];
        let quoted = token.kind == gs_lexer::QUOTED_IDENTIFIER;
        let start = plan.bytes.len;
        var at = token.start + (if quoted { 1 } else { 0 }); let end = token.end - (if quoted { 1 } else { 0 });
        while at < end {
            if !charge(meter,context,Poll) { break; }
            let byte = workspace.source[at]; append(plan.bytes,0,if quoted { byte } else { gs_parser::lower(byte) });
            at += 1; if quoted && byte == '"' && at < end && workspace.source[at] == '"' { at += 1; }
        }
        let spelling = gs_relational::Span { start,plan.bytes.len - start };
        workspace.node_cache[node].ready = true; workspace.node_cache[node].spelling = spelling; return spelling;
    }

    fn word<C,Poll>(node: i64, value: const u8[:], meter: gs_work::Meter&, context: C&) -> bool {
        if node < 0 { return false; }
        return gs_literal::word_metered(workspace.source,syntax.tokens[syntax.nodes[node].token],value,meter,context,Poll);
    }

    fn ids(start: i64) -> gs_relational::Span { return gs_relational::Span { start,plan.ids.len - start }; }

    fn field(item: gs_relational::Field, origin: Origin = Origin {}) -> i64 {
        let id = append(plan.fields,1,item); append(workspace.origins,2,origin);
        if id < 0 { return -1; }
        let operand = append(plan.operands,3,gs_relational::Operand { kind: gs_relational::COLUMN_INPUT, source: id, descriptor: item.descriptor,
            effects: gs_binder::Effects { row_dependent: true } });
        if operand >= 0 { plan.fields[id].operand = operand; }
        return id;
    }

    fn node(item: gs_relational::Node) -> i64 { return append(plan.nodes,4,item); }

    fn scope(parent: i64, fields: gs_relational::Span = gs_relational::Span {}) -> i64 {
        return append(workspace.scopes,5,Scope { parent: parent, fields: fields });
    }

    fn map(ast: i64, operand: i64, rule: u8 = gs_binder::INPUT_READY, argument: i64 = -1, alternate: i64 = -1) {
        if operand < 0 { return; }
        let item = plan.operands[operand];
        append(workspace.mappings,6,gs_binder::NodeColumn { node: ast, index: operand, descriptor: item.descriptor,
            effects: item.effects, rule: rule, argument: argument, alternate: alternate });
    }

    fn map_field(ast: i64, id: i64) {
        if id < 0 { return; }
        let origin = workspace.origins[id];
        map(ast,plan.fields[id].operand,if origin.node >= 0 { gs_binder::INPUT_SAME } else { gs_binder::INPUT_READY },origin.node,origin.alternate);
    }

    fn resolve<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        let qualified = child(ast,0) >= 0;
        let spelling = name(if qualified { child(ast,1) } else { ast },meter,context,Poll);
        let qualifier = if qualified { name(child(ast,0),meter,context,Poll) } else { gs_relational::Span {} };
        let stable = gs_query_catalog::binding(workspace.bindings,ast,meter,context,Poll);
        if stable.status != 0 { fail(stable.status,ast); return -1; }
        var current = lexical;
        while current >= 0 {
            var found: i64 = -1; var qualifier_present = false; let fields = workspace.scopes[current].fields;
            for i in fields.count {
                if !charge(meter,context,Poll) { return -1; }
                let id = plan.ids[fields.start + i]; let candidate = plan.fields[id];
                if qualified && same(candidate.qualifier,qualifier) { qualifier_present = true; }
                if stable.object_id != 0 {
                    if candidate.object_id != stable.object_id || candidate.column_id != stable.column_id ||
                       (qualified && !same(candidate.qualifier,qualifier)) || (!qualified && !candidate.visible) { continue; }
                } else if !same(candidate.name,spelling) || (qualified && !same(candidate.qualifier,qualifier)) || (!qualified && !candidate.visible) { continue; }
                if found >= 0 { fail(NAME,ast); return -1; } found = id;
            }
            if found >= 0 {
                if stable.object_id != 0 && gs_binder::known(plan.fields[found].descriptor) &&
                   !gs_cast::identical(plan.fields[found].descriptor,stable.descriptor) { fail(TYPE,ast); return -1; }
                let selected = plan.fields[found]; record_reference(ast,selected.object_id,selected.column_id,selected.descriptor,meter,context,Poll);
                map_field(ast,found); return found;
            }
            if qualified && qualifier_present { fail(NAME,ast); return -1; }
            current = workspace.scopes[current].parent;
        }
        fail(NAME,ast); return -1;
    }

    fn request(ast: i64, lexical: i64, descriptor: gs_value::Type = gs_value::Type { tag: 0 }, grouped: bool = false) -> i64 {
        let expression = append(plan.expressions,7,gs_relational::Expression {});
        append(workspace.requests,8,Request { scalar: gs_binder::Request { node: ast, context: descriptor }, expression: expression, scope: lexical, grouped: grouped });
        return expression;
    }

    fn aggregate_kind<C,Poll>(ast: i64, meter: gs_work::Meter&, context: C&) -> u8 {
        if identifier(ast,"count",meter,context,Poll) { return gs_aggregate::COUNT; }
        if identifier(ast,"sum",meter,context,Poll) { return gs_aggregate::SUM; }
        if identifier(ast,"avg",meter,context,Poll) { return gs_aggregate::AVG; }
        if identifier(ast,"min",meter,context,Poll) { return gs_aggregate::MIN; }
        if identifier(ast,"max",meter,context,Poll) { return gs_aggregate::MAX; }
        return 0;
    }

    fn window_kind<C,Poll>(ast: i64, meter: gs_work::Meter&, context: C&) -> u8 {
        if identifier(ast,"row_number",meter,context,Poll) { return gs_window::ROW_NUMBER; }
        if identifier(ast,"rank",meter,context,Poll) { return gs_window::RANK; }
        if identifier(ast,"dense_rank",meter,context,Poll) { return gs_window::DENSE_RANK; }
        if identifier(ast,"lag",meter,context,Poll) { return gs_window::LAG; }
        if identifier(ast,"lead",meter,context,Poll) { return gs_window::LEAD; }
        return 0;
    }

    recursive fn scalar<C,Poll>(ast: i64, lexical: i64, allowed: u8, meter: gs_work::Meter&, context: C&) {
        if ast < 0 || !charge(meter,context,Poll) { return; }
        if workspace.depth >= options.scalar.nesting { fail(LIMIT,ast); return; }
        workspace.depth += 1; scalar_inner(ast,lexical,allowed,meter,context,Poll); workspace.depth -= 1;
    }

    recursive fn expression<C,Poll>(ast: i64, lexical: i64, allowed: u8, expected: gs_value::Type,
        grouped: bool, meter: gs_work::Meter&, context: C&) -> i64 {
        scalar(ast,lexical,allowed,meter,context,Poll); return request(ast,lexical,expected,grouped);
    }

    recursive fn scalar_inner<C,Poll>(ast: i64, lexical: i64, allowed: u8, meter: gs_work::Meter&, context: C&) {
        let item = syntax.nodes[ast];
        if item.kind == gs_parser::NAME {
            if word(ast,"current_timestamp",meter,context,Poll) && child(ast,0) < 0 {
                if persisting() { fail(TYPE,ast); } return;
            }
            resolve(ast,lexical,meter,context,Poll); return;
        }
        if item.kind == gs_parser::PARAMETER && persisting() { fail(TYPE,ast); return; }
        if item.kind == gs_parser::TYPE_NAME || item.kind == gs_parser::LITERAL || item.kind == gs_parser::PARAMETER { return; }
        if item.kind == gs_parser::SUBQUERY || (item.kind == gs_parser::BINARY && word(ast,"in",meter,context,Poll) &&
            child(ast,1) >= 0 && syntax.nodes[child(ast,1)].kind == gs_parser::QUERY) {
            let is_in = item.kind == gs_parser::BINARY;
            let query_ast = child(ast,if is_in { 1 } else { 0 });
            let argument = if is_in { expression(child(ast,0),lexical,allowed,gs_binder::unknown(),false,meter,context,Poll) } else { -1 };
            let root = query(child(ast,if is_in { 1 } else { 0 }),lexical,meter,context,Poll);
            if root < 0 { return; }
            let fields = plan.nodes[root].fields; let exists = !is_in && word(ast,"exists",meter,context,Poll);
            if !exists && fields.count != 1 { fail(TYPE,ast); return; }
            let origin = if exists { -1 } else { workspace.origins[plan.ids[fields.start]].node };
            let descriptor = if exists || is_in { gs_expression::boolean_type() } else { plan.fields[plan.ids[fields.start]].descriptor };
            let index = append(plan.subqueries,9,gs_relational::Subquery { kind: if exists { gs_relational::EXISTS_SUBQUERY } else if is_in { gs_relational::IN_SUBQUERY } else { gs_relational::SCALAR_SUBQUERY },
                root: root, argument: argument, descriptor: descriptor });
            append(workspace.subquery_asts,51,query_ast);
            let operand = append(plan.operands,3,gs_relational::Operand { kind: gs_relational::SUBQUERY_INPUT, source: index, descriptor: descriptor,
                effects: gs_binder::Effects { may_error: true, row_dependent: true, schema_safe: false } });
            if is_in && origin >= 0 {
                let equality_token = token("=",'=',meter,context,Poll);
                let equality = synthetic(gs_parser::BINARY,equality_token,child(ast,0),origin);
                append(workspace.scalar_requests,10,gs_binder::Request { node: equality, context: gs_expression::boolean_type() });
            }
            if is_in && item.flags != 0 {
                let loaded = synthetic(gs_parser::NAME,item.token); map(loaded,operand);
                let not_token = token("not",gs_lexer::IDENTIFIER,meter,context,Poll);
                syntax.nodes[ast].kind = gs_parser::UNARY; syntax.nodes[ast].token = not_token;
                syntax.nodes[ast].first = -1; syntax.nodes[ast].last = -1; syntax.nodes[ast].flags = 0; attach(ast,loaded);
            } else { map(ast,operand,if !exists && !is_in && origin >= 0 { gs_binder::INPUT_SAME } else { gs_binder::INPUT_READY },origin); }
            return;
        }
        if item.kind == gs_parser::CALL {
            let function = child(ast,0); let aggregate = aggregate_kind(function,meter,context,Poll);
            let ranking = window_kind(function,meter,context,Poll); let over = clause(ast,gs_parser::OVER);
            let filter = clause(ast,gs_parser::FILTER);
            if identifier(function,"current_timestamp",meter,context,Poll) && persisting() { fail(TYPE,ast); return; }
            if aggregate != 0 || ranking != 0 || over >= 0 {
                analytic(ast,lexical,allowed,aggregate,ranking,over,filter,meter,context,Poll); return;
            }
            if filter >= 0 || item.flags != 0 { fail(TYPE,ast); return; }
            var edge = syntax.edges[item.first].next;
            if identifier(function,"extract",meter,context,Poll) && edge >= 0 { edge = syntax.edges[edge].next; }
            while edge >= 0 {
                scalar(syntax.edges[edge].child,lexical,allowed,meter,context,Poll); edge = syntax.edges[edge].next;
            }
            if host_named(function,gs_host_native::SCALAR,meter,context,Poll) {
                host_call(ast,lexical,meter,context,Poll);
            }
            return;
        }
        var edge = item.first;
        while edge >= 0 {
            scalar(syntax.edges[edge].child,lexical,allowed,meter,context,Poll); edge = syntax.edges[edge].next;
        }
    }

    recursive fn analytic<C,Poll>(ast: i64, lexical: i64, allowed: u8, aggregate: u8, ranking: u8,
        over: i64, filter: i64, meter: gs_work::Meter&, context: C&) {
        let window = over >= 0;
        if (window && (allowed & ALLOW_WINDOW) == 0) || (!window && (aggregate == 0 || (allowed & ALLOW_AGGREGATE) == 0)) ||
           (window && aggregate == 0 && ranking == 0) || (filter >= 0 && aggregate == 0) {
            fail(TYPE,ast); return;
        }
        if window && syntax.nodes[ast].flags != 0 { fail(UNSUPPORTED,ast); return; }
        var count: i64 = 0; var argument: i64 = -1; var offset: i64 = -1; var fallback: i64 = -1;
        var edge = syntax.edges[syntax.nodes[ast].first].next;
        while edge >= 0 {
            let child_id = syntax.edges[edge].child; let kind = syntax.nodes[child_id].kind;
            if kind != gs_parser::FILTER && kind != gs_parser::OVER {
                if count == 0 { argument = child_id; } else if count == 1 { offset = child_id; } else if count == 2 { fallback = child_id; }
                count += 1;
            }
            edge = syntax.edges[edge].next;
        }
        let star = argument >= 0 && syntax.nodes[argument].kind == gs_parser::STAR;
        if (aggregate != 0 && (count != 1 || (star && aggregate != gs_aggregate::COUNT))) ||
           (ranking > 0 && ranking <= gs_window::DENSE_RANK && count != 0) ||
           (ranking >= gs_window::LAG && (count < 1 || count > 3 || star)) { fail(TYPE,ast); return; }
        let input_allowed: u8 = if window { ALLOW_AGGREGATE } else { 0 };
        let arg_expression = if argument >= 0 && !star { expression(argument,lexical,input_allowed,gs_binder::unknown(),window,meter,context,Poll) } else { -1 };
        let filter_expression = if filter >= 0 { expression(child(filter,0),lexical,0,gs_expression::boolean_type(),false,meter,context,Poll) } else { -1 };
        let rule = if aggregate == gs_aggregate::COUNT || (ranking > 0 && ranking <= gs_window::DENSE_RANK) { gs_binder::INPUT_COUNT }
            else if aggregate == gs_aggregate::SUM { gs_binder::INPUT_SUM } else if aggregate == gs_aggregate::AVG { gs_binder::INPUT_AVG } else { gs_binder::INPUT_SAME };
        let descriptor = if rule == gs_binder::INPUT_COUNT { gs_value::Type {} } else { gs_binder::unknown() };
        let output = field(gs_relational::Field { descriptor: descriptor },Origin { node: ast });
        if output < 0 { return; }
        var call_index: i64 = -1; var operand_kind = gs_relational::AGGREGATE_INPUT;
        if window {
            let offset_expression = if offset >= 0 { fixed_offset(offset,lexical,meter,context,Poll) } else { -1 };
            let fallback_expression = if fallback >= 0 { expression(fallback,lexical,ALLOW_AGGREGATE,gs_binder::unknown(),true,meter,context,Poll) } else { -1 };
            call_index = append(plan.window_calls,11,gs_relational::WindowCall { kind: ranking, aggregate_kind: if star { gs_aggregate::COUNT_STAR } else { aggregate },
                argument: arg_expression, filter: filter_expression, offset: offset_expression, fallback: fallback_expression, output: output, descriptor: descriptor });
            append(workspace.windows,12,WindowOrigin { ast: over, scope: lexical, block_id: workspace.scopes[lexical].block_id });
            operand_kind = gs_relational::WINDOW_INPUT;
        } else {
            call_index = append(plan.aggregates,13,gs_relational::Aggregate { kind: if star { gs_aggregate::COUNT_STAR } else { aggregate },
                argument: arg_expression, filter: filter_expression, distinct: syntax.nodes[ast].flags != 0, descriptor: descriptor, output: output });
            append(workspace.aggregate_ids,14,workspace.scopes[lexical].block_id);
        }
        let operand = plan.fields[output].operand;
        if operand >= 0 {
            plan.operands[operand].kind = operand_kind; plan.operands[operand].source = call_index;
            plan.operands[operand].effects = gs_binder::Effects { row_dependent: true, may_error: true, schema_safe: false };
        }
        map(ast,operand,rule,if star { -1 } else { argument },fallback);
    }

    recursive fn fixed_offset<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        let item = syntax.nodes[ast]; let token = syntax.tokens[item.token];
        if item.kind != gs_parser::PARAMETER && (item.kind != gs_parser::LITERAL || token.kind != gs_lexer::INTEGER) { fail(TYPE,ast); return -1; }
        return expression(ast,lexical,0,gs_value::Type {},false,meter,context,Poll);
    }

    fn synthetic(kind: i32, token: i64, first: i64 = -1, second: i64 = -1) -> i64 {
        if token < 0 || workspace.diagnostic.status != 0 { return -1; }
        // Negative value marks compiler-generated scalar nodes; parser value fields
        // for NAME/CALL/BINARY/CAST/TYPE/LITERAL are otherwise zero.
        let id = append(syntax.nodes,15,gs_parser::Node { kind: kind, token: token,
            start: syntax.tokens[token].start, end: syntax.tokens[token].end, value: -1 });
        if id < 0 { return -1; }
        if first >= 0 { attach(id,first); } if second >= 0 { attach(id,second); }
        return id;
    }

    fn attach(parent: i64, child_id: i64) {
        if parent < 0 || child_id < 0 { return; }
        let edge = append(syntax.edges,16,gs_parser::Edge { child: child_id });
        if edge < 0 { return; }
        let last = syntax.nodes[parent].last;
        if last < 0 { syntax.nodes[parent].first = edge; } else { syntax.edges[last].next = edge; }
        syntax.nodes[parent].last = edge;
    }

    fn input(field_id: i64, token: i64, lexical: i64) -> i64 {
        let ast = synthetic(gs_parser::NAME,token); map_field(ast,field_id); return ast;
    }

    fn copy_fields<C,Poll>(source: gs_relational::Span, qualifier: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        let start = plan.ids.len;
        for i in source.count {
            if !charge(meter,context,Poll) { break; }
            let old = plan.ids[source.start + i]; let original = plan.fields[old]; if !original.visible { continue; }
            var item = original; item.qualifier = qualifier; item.visible = true;
            let id = field(item,workspace.origins[old]); append(plan.ids,17,id);
        }
        return ids(start);
    }

    fn combined<C,Poll>(left: gs_relational::Span, right: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        let start = plan.ids.len;
        for i in left.count { if !charge(meter,context,Poll) { break; } append(plan.ids,17,plan.ids[left.start + i]); }
        for i in right.count { if !charge(meter,context,Poll) { break; } append(plan.ids,17,plan.ids[right.start + i]); }
        return ids(start);
    }

    fn local_named<C,Poll>(fields: gs_relational::Span, spelling: gs_relational::Span, ast: i64,
        meter: gs_work::Meter&, context: C&) -> i64 {
        var found: i64 = -1;
        for i in fields.count {
            if !charge(meter,context,Poll) { return -1; }
            let id = plan.ids[fields.start + i];
            if !plan.fields[id].visible || !same(plan.fields[id].name,spelling) { continue; }
            if found >= 0 { fail(NAME,ast); return -1; } found = id;
        }
        if found < 0 { fail(NAME,ast); } return found;
    }

    // Parsing a view is nonrecursive; the temporary parser dies before relational
    // recursion resumes. Its source/tokens/edges are rebased into owned storage.
    fn expand_view<C,Poll>(object: u64, meter: gs_work::Meter&, context: C&) -> i64 {
        let bytes = gs_catalog::lookup_id(schema,object); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { fail(record.status,-1); return -1; }
        let sql = gs_catalog::data(bytes,record,132);
        var parsed = gs_parser::Ast {};
        if !reserve_scratch(gs_parser::storage_bytes(parsed),65) { return -1; }
        let result = gs_parser::parse_metered(sql,parsed,parser_limits(65),meter,context,Poll);
        if !reserve_scratch(gs_parser::storage_bytes(parsed),65) { return -1; }
        if result.status != 0 { fail(result.status,-1); return -1; }
        let source_base = workspace.source.len; let token_base = syntax.tokens.len;
        let node_base = syntax.nodes.len; let edge_base = syntax.edges.len;
        for byte in sql { if !charge(meter,context,Poll) { return -1; } append(workspace.source,18,byte); }
        for token in parsed.tokens {
            var adjusted = token; adjusted.start += source_base; adjusted.end += source_base; append(syntax.tokens,19,adjusted);
        }
        for item in parsed.nodes {
            var adjusted = item; adjusted.token += token_base; adjusted.start += source_base; adjusted.end += source_base;
            if adjusted.first >= 0 { adjusted.first += edge_base; } if adjusted.last >= 0 { adjusted.last += edge_base; }
            append(syntax.nodes,15,adjusted);
        }
        for edge in parsed.edges {
            append(syntax.edges,16,gs_parser::Edge { child: edge.child + node_base, next: if edge.next < 0 { -1 } else { edge.next + edge_base } });
        }
        if !load_manifest(gs_catalog::data(bytes,record,131),parsed,parsed.statement,node_base,meter,context,Poll) { return -1; }
        return parsed.statement + node_base;
    }

    recursive fn table<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        if ast < 0 || !charge(meter,context,Poll) { return -1; }
        if workspace.depth >= options.scalar.nesting { fail(LIMIT,ast); return -1; }
        workspace.depth += 1; let result = table_inner(ast,lexical,meter,context,Poll); workspace.depth -= 1;
        if result >= 0 && syntax.nodes[ast].kind == gs_parser::TABLE {
            let target = child(ast,0); let kind = syntax.nodes[target].kind;
            if kind == gs_parser::NAME || kind == gs_parser::QUERY {
                let alias = clause(ast,gs_parser::ALIAS); let qualifier = name(if alias >= 0 { child(alias,0) } else { target },meter,context,Poll);
                for relation in workspace.relations {
                    if !charge(meter,context,Poll) { return -1; }
                    if relation.scope == lexical && same(relation.qualifier,qualifier) { fail(NAME,ast); return -1; }
                }
                append(workspace.relations,55,RelationName { scope: lexical, qualifier: qualifier, fields: plan.nodes[result].fields });
            }
        }
        return result;
    }

    recursive fn table_inner<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        if syntax.nodes[ast].kind == gs_parser::JOIN { return join(ast,lexical,meter,context,Poll); }
        let target = child(ast,0); let alias = clause(ast,gs_parser::ALIAS);
        if target < 0 { fail(MISUSE,ast); return -1; }
        let target_kind = syntax.nodes[target].kind;
        let qualifier = name(if alias >= 0 { child(alias,0) } else { target },meter,context,Poll);
        if target_kind == gs_parser::QUERY {
            // No LATERAL: inherit enclosing scopes, never this block's FROM.
            let root = query(target,workspace.scopes[lexical].parent,meter,context,Poll);
            if root < 0 { return -1; }
            let fields = copy_fields(plan.nodes[root].fields,qualifier,meter,context,Poll);
            let expressions_start = plan.ids.len;
            for i in fields.count {
                let original = plan.ids[plan.nodes[root].fields.start + i];
                let ref = input(original,syntax.nodes[ast].token,lexical);
                append(plan.ids,17,request(ref,lexical));
            }
            let projection = append(plan.projections,20,gs_relational::Projection { expressions: ids(expressions_start) });
            return node(gs_relational::Node { kind: gs_relational::PROJECT, left: root, spec: projection, fields: fields });
        }
        if target_kind == gs_parser::TABLE || target_kind == gs_parser::JOIN { return table(target,lexical,meter,context,Poll); }
        let spelling = name(target,meter,context,Poll); let args = clause(ast,gs_parser::LIST);
        if args >= 0 { return provider(ast,target,args,qualifier,lexical,meter,context,Poll); }
        var search = lexical;
        while search >= 0 {
            for i in workspace.ctes.len {
                var entry = workspace.ctes[i];
                if entry.scope != search || !same(plan.ctes[entry.cte].name,spelling) { continue; }
                if entry.state < 2 && !entry.recursive_clause { continue; }
                if entry.state == 0 { compile_cte(i,meter,context,Poll); entry = workspace.ctes[i]; }
                if entry.state == 1 || workspace.diagnostic.status != 0 { fail(TYPE,ast); return -1; }
                let is_recursive = entry.state == 2; let target_cte = if is_recursive { entry.frontier } else { entry.cte };
                let fields = copy_fields(plan.ctes[target_cte].fields,qualifier,meter,context,Poll);
                let read = append(plan.cte_reads,21,gs_relational::CteRead { cte: target_cte, fields: fields });
                return node(gs_relational::Node { kind: if is_recursive { gs_relational::RECURSIVE_READ } else { gs_relational::CTE_READ }, spec: read, fields: fields });
            }
            search = workspace.scopes[search].parent;
        }
        let stable = gs_query_catalog::binding(workspace.bindings,target,meter,context,Poll);
        if stable.status != 0 { fail(stable.status,target); return -1; }
        let resolved = gs_query_catalog::relation(schema,text(spelling),stable.object_id,meter,context,Poll);
        if resolved.status != 0 { fail(resolved.status,target); return -1; }
        record_reference(target,resolved.id,gs_catalog::MAX_ID,gs_value::Type {},meter,context,Poll);
        if resolved.kind == gs_catalog::VIEW {
            for use in workspace.views { if use.object == resolved.id && use.active { fail(TYPE,ast); return -1; } }
            let expanded = expand_view(resolved.id,meter,context,Poll);
            let use = append(workspace.views,22,ViewUse { object: resolved.id, root: expanded, active: true });
            let root = query(expanded,-1,meter,context,Poll);
            if use >= 0 { workspace.views[use].active = false; }
            if root < 0 { return -1; }
            let output = copy_fields(plan.nodes[root].fields,qualifier,meter,context,Poll);
            let bytes = gs_catalog::lookup_id(schema,resolved.id); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
            if record.status != 0 { fail(record.status,ast); return -1; }
            let declared = gs_catalog::data(bytes,record,130); var cursor = gs_catalog::list(declared,1024);
            if cursor.count != output.count { fail(TYPE,ast); return -1; }
            for i in output.count {
                let span = gs_catalog::next(declared,cursor); let column_bytes = declared[span.offset..span.offset + span.length];
                let column = gs_query_catalog::column_view(column_bytes,meter,context,Poll); let id = plan.ids[output.start + i];
                if column.status != 0 { fail(column.status,ast); return -1; }
                plan.fields[id].name = copy_bytes(column_bytes[column.name.offset..column.name.offset + column.name.length],meter,context,Poll);
                plan.fields[id].object_id = resolved.id; plan.fields[id].column_id = column.id;
                append(workspace.scalar_requests,10,gs_binder::Request { node: workspace.origins[id].node, context: column.descriptor });
            }
            let expressions_start = plan.ids.len;
            for i in output.count {
                let ref = input(plan.ids[plan.nodes[root].fields.start + i],syntax.nodes[ast].token,lexical);
                append(plan.ids,17,request(ref,lexical));
            }
            let projection = append(plan.projections,20,gs_relational::Projection { expressions: ids(expressions_start) });
            return node(gs_relational::Node { kind: gs_relational::PROJECT, left: root, spec: projection, fields: output });
        }
        let bytes = gs_catalog::lookup_id(schema,resolved.id); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { fail(record.status,ast); return -1; }
        let columns = gs_catalog::data(bytes,record,103); var cursor = gs_catalog::list(columns,1024); let start = plan.ids.len;
        for i in cursor.count {
            if !charge(meter,context,Poll) { return -1; }
            let span = gs_catalog::next(columns,cursor); let column_bytes = columns[span.offset..span.offset + span.length];
            let column = gs_query_catalog::column_view(column_bytes,meter,context,Poll); if column.status != 0 { fail(column.status,ast); return -1; }
            if column.dropped { continue; }
            let column_name = copy_bytes(column_bytes[column.name.offset..column.name.offset + column.name.length],meter,context,Poll);
            let nullable, nullable_status = gs_query_catalog::nullable(schema,resolved.id,column.id,meter,context,Poll);
            if nullable_status != 0 { fail(nullable_status,ast); return -1; }
            let id = field(gs_relational::Field { descriptor: column.descriptor, nullable: nullable,
                name: column_name, qualifier: qualifier, object_id: resolved.id, column_id: column.id });
            append(plan.ids,17,id);
        }
        let fields = ids(start);
        let source = append(plan.sources,23,gs_relational::Source { object_id: resolved.id, name: spelling, fields: fields });
        return node(gs_relational::Node { kind: gs_relational::SCAN, spec: source, fields: fields });
    }

    recursive fn join<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        let left = table(child(ast,0),lexical,meter,context,Poll);
        let right = table(child(ast,1),lexical,meter,context,Poll);
        if left < 0 || right < 0 { return -1; }
        let left_fields = plan.nodes[left].fields; let right_fields = plan.nodes[right].fields;
        let joined = combined(left_fields,right_fields,meter,context,Poll); let join_scope = scope(workspace.scopes[lexical].parent,joined);
        var kind = gs_relational::INNER;
        if word(ast,"left",meter,context,Poll) { kind = gs_relational::LEFT; }
        else if word(ast,"right",meter,context,Poll) { kind = gs_relational::RIGHT; }
        else if word(ast,"full",meter,context,Poll) { kind = gs_relational::FULL; }
        else if word(ast,"cross",meter,context,Poll) { kind = gs_relational::CROSS; }
        for i in left_fields.count {
            let left_field = plan.fields[plan.ids[left_fields.start + i]];
            if left_field.qualifier.count == 0 { continue; }
            for j in right_fields.count {
                if !charge(meter,context,Poll) { return -1; }
                if same(left_field.qualifier,plan.fields[plan.ids[right_fields.start + j]].qualifier) { fail(NAME,ast); return -1; }
            }
        }
        let on = clause(ast,gs_parser::ON); let using = clause(ast,gs_parser::USING);
        var spec = gs_relational::Join { kind: kind };
        if on >= 0 { spec.predicate = expression(child(on,0),join_scope,0,gs_expression::boolean_type(),false,meter,context,Poll); }
        var output = joined;
        if using >= 0 {
            let names = child(using,0); var edge = syntax.nodes[names].first;
            let keys_start = workspace.scratch.len;
            while edge >= 0 {
                let name_node = syntax.edges[edge].child; let spelling = name(name_node,meter,context,Poll);
                let l = local_named(left_fields,spelling,name_node,meter,context,Poll);
                let r = local_named(right_fields,spelling,name_node,meter,context,Poll);
                if l < 0 || r < 0 { return -1; }
                for i in (workspace.scratch.len - keys_start) / 2 {
                    if workspace.scratch[keys_start + 2 * i] == l { fail(NAME,name_node); return -1; }
                }
                append(workspace.scratch,24,l); append(workspace.scratch,24,r);
                edge = syntax.edges[edge].next;
            }
            let count = (workspace.scratch.len - keys_start) / 2;
            let lk = plan.ids.len;
            for i in count { append(plan.ids,17,workspace.scratch[keys_start + i * 2]); } spec.left_keys = ids(lk);
            let rk = plan.ids.len;
            for i in count { append(plan.ids,17,workspace.scratch[keys_start + i * 2 + 1]); } spec.right_keys = ids(rk);
            let expressions_start = plan.ids.len;
            for i in count {
                let l = workspace.scratch[keys_start + 2 * i]; let r = workspace.scratch[keys_start + 2 * i + 1];
                let lref = input(l,syntax.nodes[using].token,join_scope);
                let rref = input(r,syntax.nodes[using].token,join_scope);
                let selected = if kind == gs_relational::FULL { synthetic(gs_parser::NAME,syntax.nodes[using].token) } else if kind == gs_relational::RIGHT { rref } else { lref };
                let descriptor = if kind == gs_relational::FULL { gs_binder::unknown() } else { plan.fields[if kind == gs_relational::RIGHT { r } else { l }].descriptor };
                let merged = field(gs_relational::Field { descriptor: descriptor,
                    nullable: if kind == gs_relational::FULL { plan.fields[l].nullable || plan.fields[r].nullable } else { plan.fields[if kind == gs_relational::RIGHT { r } else { l }].nullable },
                    name: plan.fields[l].name },Origin { node: selected });
                if merged < 0 { return -1; }
                if kind == gs_relational::FULL { map(selected,plan.fields[merged].operand,gs_binder::INPUT_JOIN_COALESCE,lref,rref); }
                append(workspace.scalar_requests,10,gs_binder::Request { node: lref });
                append(workspace.scalar_requests,10,gs_binder::Request { node: rref });
                let merged_expression = request(selected,join_scope);
                if kind == gs_relational::FULL { append(workspace.using_merges,64,UsingMerge { derived: selected, expression: merged_expression, left: lref, right: rref, output: merged }); }
                append(plan.ids,17,merged_expression);
                append(workspace.scratch,24,merged);
            }
            if workspace.diagnostic.status != 0 { return -1; }
            spec.merged_expressions = ids(expressions_start);
            let output_start = plan.ids.len;
            for i in count { append(plan.ids,17,workspace.scratch[keys_start + 2 * count + i]); }
            spec.merged_fields = gs_relational::Span { output_start,count };
            for i in joined.count {
                let original = plan.ids[joined.start + i]; var matched = false;
                for j in count { if original == workspace.scratch[keys_start + 2 * j] || original == workspace.scratch[keys_start + 2 * j + 1] { matched = true; } }
                if !matched { append(plan.ids,17,original); }
            }
            for i in count {
                for side in 2 {
                    let original = workspace.scratch[keys_start + 2 * i + side];
                    plan.fields[original].visible = false; append(plan.ids,17,original);
                }
            }
            output = ids(output_start);
        }
        for i in joined.count {
            if !charge(meter,context,Poll) { return -1; }
            let field_id = plan.ids[joined.start + i];
            if (i < left_fields.count && (kind == gs_relational::RIGHT || kind == gs_relational::FULL)) ||
               (i >= left_fields.count && (kind == gs_relational::LEFT || kind == gs_relational::FULL)) { plan.fields[field_id].nullable = true; }
        }
        let index = append(plan.joins,25,spec);
        append(workspace.join_origins,63,JoinOrigin { ast: ast, join: index });
        return node(gs_relational::Node { kind: gs_relational::JOIN, left: left, right: right, spec: index, fields: output });
    }

    recursive fn has_aggregate<C,Poll>(ast: i64, meter: gs_work::Meter&, context: C&) -> bool {
        if ast < 0 || !charge(meter,context,Poll) { return false; }
        let item = syntax.nodes[ast];
        if item.kind == gs_parser::QUERY || item.kind == gs_parser::SUBQUERY { return false; }
        if item.kind == gs_parser::CALL && clause(ast,gs_parser::OVER) < 0 &&
           aggregate_kind(child(ast,0),meter,context,Poll) != 0 { return true; }
        var edge = item.first;
        while edge >= 0 {
            if has_aggregate(syntax.edges[edge].child,meter,context,Poll) { return true; }
            edge = syntax.edges[edge].next;
        }
        return false;
    }

    fn output_fields<C,Poll>(pairs: i64, count: i64, meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        let start = plan.ids.len;
        for i in count { if !charge(meter,context,Poll) { break; } append(plan.ids,17,workspace.scratch[pairs + 2 * i]); }
        return ids(start);
    }

    fn output_expressions<C,Poll>(pairs: i64, count: i64, meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        let start = plan.ids.len;
        for i in count { if !charge(meter,context,Poll) { break; } append(plan.ids,17,workspace.scratch[pairs + 2 * i + 1]); }
        return ids(start);
    }

    recursive fn select<C,Poll>(ast: i64, parent: i64, order: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        if ast < 0 || !charge(meter,context,Poll) { return -1; }
        let lexical = scope(parent); let block_id = append(workspace.blocks,26,Block { scope: lexical, distinct: syntax.nodes[ast].flags != 0 });
        if lexical < 0 || block_id < 0 { return -1; }
        workspace.scopes[lexical].block_id = block_id;
        let from = clause(ast,gs_parser::FROM);
        var root = if from >= 0 { table(child(from,0),lexical,meter,context,Poll) } else { node(gs_relational::Node { kind: gs_relational::UNIT }) };
        if root < 0 { return -1; }
        workspace.scopes[lexical].fields = plan.nodes[root].fields;
        let where = clause(ast,gs_parser::WHERE);
        if where >= 0 {
            let predicate = expression(child(where,0),lexical,0,gs_expression::boolean_type(),false,meter,context,Poll);
            root = node(gs_relational::Node { kind: gs_relational::FILTER, left: root, spec: predicate, fields: plan.nodes[root].fields });
        }
        let grouping = clause(ast,gs_parser::GROUP_BY); let having = clause(ast,gs_parser::HAVING);
        let items = child(ast,0);
        let grouped = grouping >= 0 || having >= 0 || has_aggregate(items,meter,context,Poll) || has_aggregate(order,meter,context,Poll);
        var group = gs_relational::Group {};
        let key_count = children(grouping,meter,context,Poll); let key_pairs = allocate(key_count * 2,meter,context,Poll); var key_index: i64 = 0;
        if workspace.diagnostic.status != 0 { return -1; }
        if grouping >= 0 {
            var edge = syntax.nodes[grouping].first;
            while edge >= 0 {
                let key = syntax.edges[edge].child;
                let value = expression(key,lexical,0,gs_binder::unknown(),false,meter,context,Poll);
                let id = field(gs_relational::Field { descriptor: gs_binder::unknown() },Origin { node: key });
                workspace.scratch[key_pairs + 2 * key_index] = id; workspace.scratch[key_pairs + 2 * key_index + 1] = value; key_index += 1;
                edge = syntax.edges[edge].next;
            }
        }
        group.keys = output_expressions(key_pairs,key_count,meter,context,Poll); group.key_fields = output_fields(key_pairs,key_count,meter,context,Poll);
        if grouped {
            let index = append(plan.groups,27,group); workspace.blocks[block_id].group = index;
            root = node(gs_relational::Node { kind: gs_relational::GROUP, left: root, spec: index });
        }
        if having >= 0 {
            let predicate = expression(child(having,0),lexical,ALLOW_AGGREGATE,gs_expression::boolean_type(),true,meter,context,Poll);
            root = node(gs_relational::Node { kind: gs_relational::FILTER, left: root, spec: predicate });
        }
        let output_count = select_count(items,lexical,meter,context,Poll);
        let pairs = allocate(output_count * 2,meter,context,Poll); var output_index: i64 = 0; var edge = syntax.nodes[items].first;
        while edge >= 0 {
            if !charge(meter,context,Poll) { return -1; }
            let item = syntax.edges[edge].child; let selected = child(item,0); let second = child(item,1);
            let first_output = output_index;
            let ordinary_star = syntax.nodes[selected].kind == gs_parser::STAR;
            let qualified_star = second >= 0 && syntax.nodes[second].kind == gs_parser::STAR;
            if ordinary_star || qualified_star {
                let qualifier = if qualified_star { name(selected,meter,context,Poll) } else { gs_relational::Span {} };
                let fields = if qualified_star { star_fields(lexical,qualifier,item,meter,context,Poll) } else { workspace.scopes[lexical].fields }; var expanded: i64 = 0;
                for i in fields.count {
                    if !charge(meter,context,Poll) { return -1; }
                    let id = plan.ids[fields.start + i]; let source = plan.fields[id];
                    if ordinary_star && !source.visible { continue; }
                    let reference = input(id,syntax.nodes[item].token,lexical);
                    let value = request(reference,lexical,gs_binder::unknown(),grouped);
                    let output = field(gs_relational::Field { descriptor: source.descriptor, nullable: source.nullable, name: source.name },Origin { node: reference });
                    workspace.scratch[pairs + 2 * output_index] = output; workspace.scratch[pairs + 2 * output_index + 1] = value;
                    output_index += 1; expanded += 1;
                }
                if expanded == 0 { fail(NAME,item); return -1; }
            } else {
                let alias = clause(item,gs_parser::ALIAS);
                let mappings_start = workspace.mappings.len;
                let value = expression(selected,lexical,ALLOW_AGGREGATE | ALLOW_WINDOW,gs_binder::unknown(),grouped,meter,context,Poll);
                // A direct NAME adds one resolved source mapping. Preserve its
                // declared/null-extended nullability; computed outputs stay nullable.
                var nullable = true;
                if syntax.nodes[selected].kind == gs_parser::NAME && workspace.mappings.len > mappings_start {
                    let mapping = workspace.mappings[workspace.mappings.len - 1];
                    nullable = plan.fields[plan.operands[mapping.index].source].nullable;
                }
                var label = gs_relational::Span {};
                if alias >= 0 { label = name(child(alias,0),meter,context,Poll); }
                else if syntax.nodes[selected].kind == gs_parser::NAME { label = name(if child(selected,1) >= 0 { child(selected,1) } else { selected },meter,context,Poll); }
                else {
                    let source = syntax.nodes[selected]; label = copy_bytes(workspace.source[source.start..source.end],meter,context,Poll);
                }
                let output = field(gs_relational::Field { descriptor: gs_binder::unknown(), name: label, nullable: nullable },Origin { node: selected });
                workspace.scratch[pairs + 2 * output_index] = output; workspace.scratch[pairs + 2 * output_index + 1] = value; output_index += 1;
            }
            let expansion_start = workspace.item_fields.len;
            for i in first_output..output_index {
                if !charge(meter,context,Poll) { return -1; }
                append(workspace.item_fields,57,workspace.scratch[pairs + 2 * i]);
            }
            append(workspace.items,56,ItemExpansion { ast: item, fields: gs_relational::Span { expansion_start,output_index - first_output } });
            edge = syntax.edges[edge].next;
        }
        let count = output_index;
        let fields = output_fields(pairs,count,meter,context,Poll); let expressions = output_expressions(pairs,count,meter,context,Poll);
        let projection = append(plan.projections,20,gs_relational::Projection { expressions: expressions });
        let projected = node(gs_relational::Node { kind: gs_relational::PROJECT, left: root, spec: projection, fields: fields });
        if projected < 0 { return -1; }
        workspace.blocks[block_id].projection = projected;
        // Resolve ORDER against output aliases before input names, but evaluate its
        // input-only expressions before the final projection discards input fields.
        var terms = gs_relational::Span {};
        if order >= 0 { terms = order_terms(order,lexical,fields,false,workspace.blocks[block_id].distinct,grouped,meter,context,Poll); }
        root = finish_stages(block_id,root,meter,context,Poll);
        if workspace.diagnostic.status != 0 || root < 0 { return -1; }
        plan.nodes[projected].left = root;
        if order >= 0 {
            let sorting = append(plan.sorts,28,gs_relational::Sort { terms: terms });
            let hidden_start = workspace.scratch.len;
            for i in terms.count {
                let expression_id = plan.order_terms[terms.start + i].expression;
                let expression_ast = requested_ast(workspace,expression_id);
                var selected_output = false;
                for mapping in workspace.mappings {
                    if mapping.node != expression_ast { continue; }
                    for j in fields.count { if plan.fields[plan.ids[fields.start + j]].operand == mapping.index { selected_output = true; } }
                }
                if selected_output { continue; }
                let hidden = field(gs_relational::Field { descriptor: gs_binder::unknown(), visible: false },Origin { node: expression_ast });
                append(workspace.scratch,24,hidden); append(workspace.scratch,24,expression_id);
                let reference = input(hidden,syntax.nodes[expression_ast].token,lexical);
                plan.order_terms[terms.start + i].expression = request(reference,lexical);
            }
            let hidden_count = (workspace.scratch.len - hidden_start) / 2;
            let hidden_fields = output_fields(hidden_start,hidden_count,meter,context,Poll);
            let all = combined(fields,hidden_fields,meter,context,Poll);
            plan.nodes[projected].fields = all;
            let original_expressions = plan.projections[projection].expressions; let start = plan.ids.len;
            for i in original_expressions.count { append(plan.ids,17,plan.ids[original_expressions.start + i]); }
            for i in hidden_count { append(plan.ids,17,workspace.scratch[hidden_start + 2 * i + 1]); }
            plan.projections[projection].expressions = ids(start);
            root = projected;
            if workspace.blocks[block_id].distinct { root = node(gs_relational::Node { kind: gs_relational::DISTINCT, left: root, fields: fields }); }
            root = node(gs_relational::Node { kind: gs_relational::SORT, left: root, spec: sorting, fields: all });
            let start_final = plan.ids.len;
            for i in fields.count {
                let reference = input(plan.ids[fields.start + i],syntax.nodes[ast].token,lexical);
                append(plan.ids,17,request(reference,lexical));
            }
            let final_projection = append(plan.projections,20,gs_relational::Projection { expressions: ids(start_final) });
            return node(gs_relational::Node { kind: gs_relational::PROJECT, left: root, spec: final_projection, fields: fields });
        }
        root = projected;
        if workspace.blocks[block_id].distinct { root = node(gs_relational::Node { kind: gs_relational::DISTINCT, left: root, fields: fields }); }
        return root;
    }

    fn ordinal<C,Poll>(ast: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        let item = syntax.nodes[ast]; let token = syntax.tokens[item.token];
        if item.kind != gs_parser::LITERAL || token.kind != gs_lexer::INTEGER || item.start != token.start || item.end != token.end { return -1; }
        let parsed = gs_literal::integer_metered(workspace.source[token.start..token.end],false,meter,context,Poll);
        if parsed.status != 0 { fail(parsed.status,ast); return -1; }
        return if parsed.value.integer > 0 { parsed.value.integer } else { -1 };
    }

    recursive fn order_terms<C,Poll>(order: i64, lexical: i64, outputs: gs_relational::Span,
        set: bool, distinct: bool, grouped: bool, meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        let count = children(order,meter,context,Poll); let pairs = allocate(count * 2,meter,context,Poll); var term_index: i64 = 0; var edge = syntax.nodes[order].first;
        if workspace.diagnostic.status != 0 { return gs_relational::Span {}; }
        while edge >= 0 {
            let term = syntax.edges[edge].child; let ast = child(term,0);
            let position = if outputs.count > 0 { ordinal(ast,meter,context,Poll) } else { -1 };
            var selected: i64 = -1;
            if position > 0 {
                if position > outputs.count { fail(NAME,ast); return gs_relational::Span {}; }
                selected = plan.ids[outputs.start + position - 1];
            } else if syntax.nodes[ast].kind == gs_parser::NAME && child(ast,0) < 0 {
                let spelling = name(ast,meter,context,Poll);
                for i in outputs.count {
                    let candidate = plan.ids[outputs.start + i];
                    if !same(plan.fields[candidate].name,spelling) { continue; }
                    if selected >= 0 { fail(NAME,ast); return gs_relational::Span {}; } selected = candidate;
                }
            }
            if selected < 0 && set { fail(NAME,ast); return gs_relational::Span {}; }
            let value = if selected >= 0 { request(input(selected,syntax.nodes[ast].token,lexical),lexical) }
                else { expression(ast,lexical,if outputs.count == 0 { ALLOW_AGGREGATE } else { ALLOW_AGGREGATE | ALLOW_WINDOW },gs_binder::unknown(),grouped,meter,context,Poll) };
            workspace.scratch[pairs + 2 * term_index] = value; workspace.scratch[pairs + 2 * term_index + 1] = term; term_index += 1;
            if distinct && selected < 0 {
                // Post-binding structural identity is checked after shared inference.
                append(workspace.window_ids,29,value); append(workspace.window_ids,29,outputs.start); append(workspace.window_ids,29,outputs.count);
            }
            edge = syntax.edges[edge].next;
        }
        let start = plan.order_terms.len;
        for i in count {
            let flags = syntax.nodes[workspace.scratch[pairs + 2 * i + 1]].flags;
            append(plan.order_terms,30,gs_relational::OrderTerm { expression: workspace.scratch[pairs + 2 * i], descending: (flags & 2) != 0,
                nulls_first: (flags & 4) != 0 || ((flags & 12) == 0 && (flags & 2) != 0) });
        }
        return gs_relational::Span { start,plan.order_terms.len - start };
    }

    recursive fn set_term<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        if ast < 0 || !charge(meter,context,Poll) { return -1; }
        if syntax.nodes[ast].kind == gs_parser::QUERY { return query(ast,lexical,meter,context,Poll); }
        if syntax.nodes[ast].kind == gs_parser::SELECT { return select(ast,lexical,-1,meter,context,Poll); }
        let left = set_term(child(ast,0),lexical,meter,context,Poll); let right = set_term(child(ast,1),lexical,meter,context,Poll);
        if left < 0 || right < 0 { return -1; }
        let lf = plan.nodes[left].fields; let rf = plan.nodes[right].fields;
        if lf.count != rf.count { fail(TYPE,ast); return -1; }
        let start = plan.ids.len;
        for i in lf.count {
            let l = plan.ids[lf.start + i]; let r = plan.ids[rf.start + i];
            let lref = input(l,syntax.nodes[ast].token,lexical); let rref = input(r,syntax.nodes[ast].token,lexical);
            let output = field(gs_relational::Field { descriptor: gs_binder::unknown(),
                nullable: plan.fields[l].nullable || plan.fields[r].nullable, name: plan.fields[l].name },Origin { node: lref, alternate: rref });
            let pair = input(output,syntax.nodes[ast].token,lexical); append(workspace.scalar_requests,10,gs_binder::Request { node: pair });
            append(plan.ids,17,output);
        }
        let fields = ids(start);
        let kind = if word(ast,"intersect",meter,context,Poll) { gs_relational::INTERSECT }
            else if word(ast,"except",meter,context,Poll) { gs_relational::EXCEPT }
            else if syntax.nodes[ast].flags != 0 { gs_relational::UNION_ALL } else { gs_relational::UNION_DISTINCT };
        let operation = append(plan.sets,31,gs_relational::SetOperation { kind: kind });
        return node(gs_relational::Node { kind: gs_relational::SET, left: left, right: right, spec: operation, fields: fields });
    }

    recursive fn query<C,Poll>(ast: i64, parent: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        if ast < 0 || !charge(meter,context,Poll) { return -1; }
        if workspace.depth >= options.scalar.nesting { fail(LIMIT,ast); return -1; }
        workspace.depth += 1; let lexical = scope(parent);
        let with = clause(ast,gs_parser::WITH_CLAUSE);
        if with >= 0 { bind_ctes(with,lexical,meter,context,Poll); }
        var body = child(ast,0); if body == with { body = child(ast,1); }
        let order = clause(ast,gs_parser::ORDER_BY);
        var root = if syntax.nodes[body].kind == gs_parser::SELECT { select(body,lexical,order,meter,context,Poll) }
            else { set_term(body,lexical,meter,context,Poll) };
        if root >= 0 && order >= 0 && syntax.nodes[body].kind != gs_parser::SELECT {
            let fields = plan.nodes[root].fields; let terms = order_terms(order,lexical,fields,true,false,false,meter,context,Poll);
            let sorting = append(plan.sorts,28,gs_relational::Sort { terms: terms });
            root = node(gs_relational::Node { kind: gs_relational::SORT, left: root, spec: sorting, fields: fields });
        }
        let limit = clause(ast,gs_parser::LIMIT_CLAUSE);
        if root >= 0 && limit >= 0 {
            let value = expression(child(limit,0),scope(-1),0,gs_value::Type {},false,meter,context,Poll);
            let offset = clause(limit,gs_parser::OFFSET);
            let skip = if offset >= 0 { expression(child(offset,0),scope(-1),0,gs_value::Type {},false,meter,context,Poll) } else { -1 };
            let specification = append(plan.limits,32,gs_relational::Limit { limit: value, offset: skip });
            root = node(gs_relational::Node { kind: gs_relational::LIMIT, left: root, spec: specification, fields: plan.nodes[root].fields });
        }
        if lexical >= 0 {
            workspace.scopes[lexical].root = root;
            for entry in workspace.ctes {
                if !charge(meter,context,Poll) { return -1; }
                if entry.scope == lexical {
                    plan.ctes[entry.cte].scope_root = root;
                    if entry.frontier >= 0 { plan.ctes[entry.frontier].scope_root = entry.frontier_scope_root; }
                }
            }
        }
        workspace.depth -= 1; return root;
    }

    recursive fn finish_stages<C,Poll>(block_id: i64, input_root: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        if input_root < 0 || workspace.diagnostic.status != 0 { return -1; }
        let group_index = workspace.blocks[block_id].group;
        var root = input_root;
        let window_count = workspace.windows.len;
        for i in window_count {
            let origin = workspace.windows[i]; if origin.block_id != block_id { continue; }
            let over = origin.ast; let partition = clause(over,gs_parser::PARTITION_BY); let ordering = clause(over,gs_parser::ORDER_BY);
            let partition_count = children(partition,meter,context,Poll); let partition_start = allocate(partition_count,meter,context,Poll); var partition_index: i64 = 0;
            if partition >= 0 {
                var edge = syntax.nodes[partition].first;
                while edge >= 0 {
                    let value = expression(syntax.edges[edge].child,origin.scope,ALLOW_AGGREGATE,gs_binder::unknown(),group_index >= 0,meter,context,Poll);
                    workspace.scratch[partition_start + partition_index] = value; partition_index += 1; edge = syntax.edges[edge].next;
                }
            }
            let partition_ids = plan.ids.len;
            for j in partition_count { append(plan.ids,17,workspace.scratch[partition_start + j]); }
            var specification = gs_relational::Window { partition: ids(partition_ids) };
            var call = plan.window_calls[i];
            call.frame = gs_window::Frame { mode: if ordering < 0 { gs_window::WHOLE } else { gs_window::RANGE_PEERS } };
            if ordering >= 0 { specification.order = order_terms(ordering,origin.scope,gs_relational::Span {},false,false,group_index >= 0,meter,context,Poll); }
            let frame = clause(over,gs_parser::FRAME);
            if frame >= 0 {
                let first = child(frame,0); let last = child(frame,1);
                call.frame.mode = if syntax.nodes[frame].flags == 1 { gs_window::ROWS } else { gs_window::RANGE_PEERS };
                call.frame.start.kind = (syntax.nodes[first].value + 1) as u8;
                call.frame.end.kind = if last >= 0 { (syntax.nodes[last].value + 1) as u8 } else { gs_window::CURRENT };
                if child(first,0) >= 0 { call.frame_start = fixed_offset(child(first,0),origin.scope,meter,context,Poll); }
                if last >= 0 && child(last,0) >= 0 { call.frame_end = fixed_offset(child(last,0),origin.scope,meter,context,Poll); }
                let valid = gs_window::validate_frame(call.frame); if valid != 0 { fail(valid,frame); return -1; }
            }
            plan.window_calls[i] = call;
            let calls_start = plan.ids.len; append(plan.ids,17,i); specification.calls = ids(calls_start);
            let window_index = append(plan.windows,33,specification); let output_start = plan.ids.len;
            let before = plan.nodes[root].fields;
            for j in before.count { append(plan.ids,17,plan.ids[before.start + j]); }
            append(plan.ids,17,plan.window_calls[i].output);
            root = node(gs_relational::Node { kind: gs_relational::WINDOW, left: root, spec: window_index, fields: ids(output_start) });
        }
        finish_group(block_id,meter,context,Poll);
        return root;
    }

    recursive fn self_references<C,Poll>(ast: i64, spelling: gs_relational::Span, forbidden: bool,
        meter: gs_work::Meter&, context: C&) -> i64 {
        if ast < 0 || !charge(meter,context,Poll) { return 0; }
        let item = syntax.nodes[ast]; var blocked = forbidden;
        if item.kind == gs_parser::QUERY && clause(ast,gs_parser::WITH_CLAUSE) >= 0 {
            let with = clause(ast,gs_parser::WITH_CLAUSE); var edge = syntax.nodes[with].first;
            var shadowed = false; var count: i64 = 0;
            if syntax.nodes[with].flags != 0 {
                while edge >= 0 {
                    let declaration = syntax.edges[edge].child;
                    if same(name(child(declaration,0),meter,context,Poll),spelling) { shadowed = true; }
                    edge = syntax.edges[edge].next;
                }
                if shadowed { return 0; } edge = syntax.nodes[with].first;
            }
            while edge >= 0 {
                let declaration = syntax.edges[edge].child;
                if !shadowed { count += self_references(clause(declaration,gs_parser::QUERY),spelling,true,meter,context,Poll); }
                if same(name(child(declaration,0),meter,context,Poll),spelling) { shadowed = true; }
                edge = syntax.edges[edge].next;
            }
            if !shadowed {
                edge = item.first;
                while edge >= 0 {
                    let nested = syntax.edges[edge].child;
                    if nested != with { count += self_references(nested,spelling,forbidden,meter,context,Poll); }
                    edge = syntax.edges[edge].next;
                }
            }
            return count;
        }
        if item.kind == gs_parser::SUBQUERY || item.kind == gs_parser::GROUP_BY || item.kind == gs_parser::HAVING ||
           item.kind == gs_parser::OVER || (item.kind == gs_parser::SELECT && item.flags != 0) ||
           (item.kind == gs_parser::WITH_CLAUSE && item.flags != 0) ||
           (item.kind == gs_parser::CALL && aggregate_kind(child(ast,0),meter,context,Poll) != 0) { blocked = true; }
        if item.kind == gs_parser::SELECT && (clause(ast,gs_parser::GROUP_BY) >= 0 ||
           clause(ast,gs_parser::HAVING) >= 0 || has_aggregate(ast,meter,context,Poll) ||
           has_window(ast,meter,context,Poll)) { blocked = true; }
        if item.kind == gs_parser::TABLE {
            let target = child(ast,0);
            if target >= 0 && syntax.nodes[target].kind == gs_parser::NAME &&
               same(name(target,meter,context,Poll),spelling) {
                if blocked { fail(TYPE,ast); } return 1;
            }
            if target >= 0 && syntax.nodes[target].kind == gs_parser::QUERY { blocked = true; }
        }
        var count: i64 = 0; var edge = item.first; var ordinal: i64 = 0;
        while edge >= 0 {
            var nullable_side = false;
            if item.kind == gs_parser::JOIN {
                nullable_side = (ordinal == 0 && (word(ast,"right",meter,context,Poll) || word(ast,"full",meter,context,Poll))) ||
                    (ordinal == 1 && (word(ast,"left",meter,context,Poll) || word(ast,"full",meter,context,Poll)));
            }
            count += self_references(syntax.edges[edge].child,spelling,blocked || nullable_side,meter,context,Poll);
            edge = syntax.edges[edge].next; ordinal += 1;
        }
        return count;
    }

    recursive fn bind_ctes<C,Poll>(with: i64, lexical: i64, meter: gs_work::Meter&, context: C&) {
        let is_recursive = syntax.nodes[with].flags != 0; let start = workspace.ctes.len;
        var edge = syntax.nodes[with].first;
        while edge >= 0 {
            if !charge(meter,context,Poll) { return; }
            let ast = syntax.edges[edge].child; let spelling = name(child(ast,0),meter,context,Poll);
            for entry in workspace.ctes { if entry.scope == lexical && same(plan.ctes[entry.cte].name,spelling) { fail(NAME,ast); return; } }
            let declaration = append(plan.ctes,34,gs_relational::Cte { name: spelling });
            let entry = append(workspace.ctes,35,CteName { scope: lexical, cte: declaration, ast: ast, recursive_clause: is_recursive });
            if declaration < 0 || entry < 0 { return; }
            if !is_recursive { compile_cte(entry,meter,context,Poll); }
            edge = syntax.edges[edge].next;
        }
        let end = workspace.ctes.len;
        if is_recursive { for i in start..end { if workspace.ctes[i].scope == lexical { compile_cte(i,meter,context,Poll); } } }
    }

    recursive fn compile_cte<C,Poll>(entry_index: i64, meter: gs_work::Meter&, context: C&) {
        let entry = workspace.ctes[entry_index];
        if entry.state == 3 || !charge(meter,context,Poll) { return; }
        if entry.state != 0 { fail(TYPE,entry.ast); return; }
        workspace.ctes[entry_index].state = 1;
        let ast = entry.ast; let lexical = entry.scope; let declaration = entry.cte; let spelling = plan.ctes[declaration].name;
        let names = clause(ast,gs_parser::LIST); let query_ast = clause(ast,gs_parser::QUERY);
        let references = if entry.recursive_clause { self_references(query_ast,spelling,false,meter,context,Poll) } else { 0 };
        var root: i64 = -1;
        if references == 0 { root = query(query_ast,lexical,meter,context,Poll); }
        else {
            let set = child(query_ast,0);
            if syntax.nodes[set].kind != gs_parser::SET_QUERY || !word(set,"union",meter,context,Poll) ||
               syntax.nodes[set].flags == 0 || references != 1 || clause(query_ast,gs_parser::WITH_CLAUSE) >= 0 { fail(TYPE,ast); return; }
            let anchor = child(set,0); let recursive_term = child(set,1);
            if self_references(anchor,spelling,false,meter,context,Poll) != 0 ||
               self_references(recursive_term,spelling,false,meter,context,Poll) != 1 { fail(TYPE,ast); return; }
            root = set_term(anchor,lexical,meter,context,Poll); if root < 0 { return; }
            plan.ctes[declaration].fields = plan.nodes[root].fields;
            let original_names = workspace.scratch.len; let anchor_schema = plan.nodes[root].fields;
            for i in anchor_schema.count {
                if !charge(meter,context,Poll) { return; }
                let label = plan.fields[plan.ids[anchor_schema.start + i]].name;
                append(workspace.scratch,24,label.start); append(workspace.scratch,24,label.count);
            }
            rename_cte(names,plan.ctes[declaration].fields,meter,context,Poll);
            let frontier = append(plan.ctes,34,gs_relational::Cte { name: spelling, root: root, fields: plan.nodes[root].fields, is_recursive: true });
            if frontier < 0 { return; }
            workspace.ctes[entry_index].frontier = frontier; workspace.ctes[entry_index].state = 2;
            let recursive_root = set_term(recursive_term,lexical,meter,context,Poll); if recursive_root < 0 { return; }
            let anchor_fields = plan.nodes[root].fields; let recursive_fields = plan.nodes[recursive_root].fields;
            if anchor_fields.count != recursive_fields.count { fail(TYPE,ast); return; }
            for i in anchor_fields.count {
                if !charge(meter,context,Poll) { return; }
                let a = plan.ids[anchor_fields.start + i]; let r = plan.ids[recursive_fields.start + i];
                let ar = input(a,syntax.nodes[ast].token,lexical); let rr = input(r,syntax.nodes[ast].token,lexical);
                let pair_field = field(gs_relational::Field { descriptor: gs_binder::unknown() },Origin { node: ar, alternate: rr });
                append(workspace.scalar_requests,10,gs_binder::Request { node: input(pair_field,syntax.nodes[ast].token,lexical) });
            }
            plan.ctes[frontier].recursive_root = recursive_root;
            let output = copy_fields(anchor_fields,gs_relational::Span {},meter,context,Poll);
            let read = append(plan.cte_reads,21,gs_relational::CteRead { cte: frontier, fields: output });
            root = node(gs_relational::Node { kind: gs_relational::CTE_READ, spec: read, fields: output });
            let ordering = clause(query_ast,gs_parser::ORDER_BY);
            if ordering >= 0 {
                let aliases_start = plan.ids.len;
                for i in output.count {
                    if !charge(meter,context,Poll) { return; }
                    let source = plan.ids[output.start + i]; var alias = plan.fields[source];
                    alias.name = gs_relational::Span { workspace.scratch[original_names + 2 * i],workspace.scratch[original_names + 2 * i + 1] };
                    let id = append(plan.fields,1,alias); append(workspace.origins,2,workspace.origins[source]); append(plan.ids,17,id);
                }
                let terms = order_terms(ordering,lexical,ids(aliases_start),true,false,false,meter,context,Poll);
                let sort = append(plan.sorts,28,gs_relational::Sort { terms: terms });
                root = node(gs_relational::Node { kind: gs_relational::SORT, left: root, spec: sort, fields: output });
            }
            let limiting = clause(query_ast,gs_parser::LIMIT_CLAUSE);
            if limiting >= 0 {
                let limit = expression(child(limiting,0),scope(-1),0,gs_value::Type {},false,meter,context,Poll);
                let offset_clause = clause(limiting,gs_parser::OFFSET);
                let offset = if offset_clause >= 0 { expression(child(offset_clause,0),scope(-1),0,gs_value::Type {},false,meter,context,Poll) } else { -1 };
                let limit_spec = append(plan.limits,32,gs_relational::Limit { limit: limit, offset: offset });
                root = node(gs_relational::Node { kind: gs_relational::LIMIT, left: root, spec: limit_spec, fields: output });
            }
            workspace.ctes[entry_index].frontier_scope_root = root;
        }
        if root < 0 { return; }
        plan.ctes[declaration].root = root; plan.ctes[declaration].fields = plan.nodes[root].fields;
        rename_cte(names,plan.ctes[declaration].fields,meter,context,Poll); workspace.ctes[entry_index].state = 3;
    }

    fn rename_cte<C,Poll>(names: i64, fields: gs_relational::Span, meter: gs_work::Meter&, context: C&) {
        if names < 0 { return; }
        var edge = syntax.nodes[names].first;
        for i in fields.count {
            if edge < 0 { fail(TYPE,names); return; }
            let label = name(syntax.edges[edge].child,meter,context,Poll);
            plan.fields[plan.ids[fields.start + i]].name = label; edge = syntax.edges[edge].next;
        }
        if edge >= 0 { fail(TYPE,names); }
    }

    fn unwrapped(ast: i64) -> i64 {
        var result = ast;
        while result >= 0 && syntax.nodes[result].kind == gs_parser::UNARY &&
              syntax.tokens[syntax.nodes[result].token].kind == '(' { result = child(result,0); }
        return result;
    }

    recursive fn equivalent<C,Poll>(left: i64, right: i64, meter: gs_work::Meter&, context: C&) -> bool {
        let a = unwrapped(left); let b = unwrapped(right); if a == b { return true; }
        if a < 0 || b < 0 || !charge(meter,context,Poll) { return false; }
        let ab = scalar_plan.bound[a]; let bb = scalar_plan.bound[b];
        if !gs_cast::identical(ab.descriptor,bb.descriptor) { return false; }
        if ab.column >= 0 || bb.column >= 0 {
            if ab.column == bb.column { return true; }
            if ab.column < 0 || bb.column < 0 { return false; }
            let ao = plan.operands[ab.column]; let bo = plan.operands[bb.column];
            if ao.kind != bo.kind { return false; }
            if ao.kind == gs_relational::COLUMN_INPUT { return ao.source == bo.source; }
            if ao.kind == gs_relational::AGGREGATE_INPUT {
                let ac = plan.aggregates[ao.source]; let bc = plan.aggregates[bo.source];
                return ac.kind == bc.kind && ac.distinct == bc.distinct &&
                    equivalent(requested_ast(workspace,ac.argument),requested_ast(workspace,bc.argument),meter,context,Poll) &&
                    equivalent(requested_ast(workspace,ac.filter),requested_ast(workspace,bc.filter),meter,context,Poll);
            }
            if ao.kind == gs_relational::HOST_INPUT {
                let ac = plan.host_calls[ao.source]; let bc = plan.host_calls[bo.source];
                if ac.registry_id != bc.registry_id || ac.function_id != bc.function_id || ac.arguments.count != bc.arguments.count { return false; }
                for i in ac.arguments.count {
                    if !equivalent(requested_ast(workspace,plan.ids[ac.arguments.start + i]),requested_ast(workspace,plan.ids[bc.arguments.start + i]),meter,context,Poll) { return false; }
                }
                return true;
            }
            if ao.kind == gs_relational::WINDOW_INPUT {
                let ac = plan.window_calls[ao.source]; let bc = plan.window_calls[bo.source];
                return ac.kind == bc.kind && ac.aggregate_kind == bc.aggregate_kind &&
                    equivalent(requested_ast(workspace,ac.argument),requested_ast(workspace,bc.argument),meter,context,Poll) &&
                    equivalent(requested_ast(workspace,ac.filter),requested_ast(workspace,bc.filter),meter,context,Poll) &&
                    equivalent(requested_ast(workspace,ac.offset),requested_ast(workspace,bc.offset),meter,context,Poll) &&
                    equivalent(requested_ast(workspace,ac.fallback),requested_ast(workspace,bc.fallback),meter,context,Poll) &&
                    equivalent(workspace.windows[ao.source].ast,workspace.windows[bo.source].ast,meter,context,Poll);
            }
            return false;
        }
        let an = syntax.nodes[a]; let bn = syntax.nodes[b];
        if an.kind != bn.kind || an.flags != bn.flags || ab.function_id != bb.function_id || ab.immediate != bb.immediate { return false; }
        if an.kind == gs_parser::PARAMETER { return ab.parameter == bb.parameter; }
        // Structural payload is not necessarily in the token or children.
        // A frame bound stores PRECEDING/FOLLOWING in value, not in its offset.
        if an.value != bn.value { return false; }
        let at = syntax.tokens[an.token]; let bt = syntax.tokens[bn.token];
        if an.kind != gs_parser::CALL && at.kind != bt.kind { return false; }
        if an.kind == gs_parser::CALL && ab.function_id == 0 &&
           !same(name(child(a,0),meter,context,Poll),name(child(b,0),meter,context,Poll)) { return false; }
        if an.kind == gs_parser::LITERAL {
            let aa = literal(a,meter,context,Poll); let ba = literal(b,meter,context,Poll);
            if aa.status != 0 || ba.status != 0 { fail(if aa.status != 0 { aa.status } else { ba.status },if aa.status != 0 { a } else { b }); return false; }
            if aa.value.is_null || ba.value.is_null { return aa.value.is_null && ba.value.is_null; }
            let compared = gs_equivalence::compare(aa.value,ba.value); return compared.status == 0 && compared.order == 0;
        }
        if an.kind != gs_parser::CALL && at.kind == gs_lexer::IDENTIFIER && !token_equal(at,bt,meter,context,Poll) { return false; }
        var ae = an.first; var be = bn.first;
        while ae >= 0 && be >= 0 {
            // Function name children are represented by the resolved function ID.
            let ac = syntax.edges[ae].child; let bc = syntax.edges[be].child;
            if !(an.kind == gs_parser::CALL && ae == an.first) && !equivalent(ac,bc,meter,context,Poll) { return false; }
            ae = syntax.edges[ae].next; be = syntax.edges[be].next;
        }
        return ae == be;
    }

    fn reserve_scratch(required: u64, slot: i64) -> bool {
        let old = workspace.capacities[slot].elements as u64;
        if required <= old { return true; }
        let extra = required - old;
        if extra > gs_memory::MAX_LIMIT - workspace.charged ||
           !gs_host::lease_valid(broker,lease,workspace.charged + extra) { fail(LIMIT,-1); return false; }
        workspace.charged += extra; workspace.capacities[slot].elements = required as i64; return true;
    }

    fn parser_limits(slot: i64) -> gs_parser::ParseLimits {
        var limits = options.parse;
        let available = workspace.capacities[slot].elements as u64 + (if workspace.charged <= lease.capacity { lease.capacity - workspace.charged } else { 0 });
        if limits.metadata_bytes > available { limits.metadata_bytes = available; }
        return limits;
    }

    fn admit_ast(tokens: i64, heads: i64, nodes: i64, edges: i64) -> bool {
        let limits = parser_limits(59);
        let status = gs_parser::admit_storage(syntax,tokens,heads,nodes,edges,limits.metadata_bytes);
        if status != 0 { fail(status,-1); return false; }
        return reserve_scratch(gs_parser::storage_bytes(syntax),59);
    }

    fn load_manifest<C,Poll>(bytes: const u8[:], ast: gs_parser::Ast&, root: i64, base: i64,
        meter: gs_work::Meter&, context: C&) -> bool {
        let list = gs_catalog::list(bytes,4096);
        if list.status != 0 { fail(list.status,-1); return false; }
        if !reserve_scratch(gs_parser::array_storage(workspace.bindings.len + list.count,gs_query_catalog::Binding {}),58) { return false; }
        let status = gs_query_catalog::manifest(bytes,ast,root,base,workspace.bindings,meter,context,Poll);
        if status != 0 { fail(status,-1); return false; } return true;
    }

    fn adopt<T>(array: const T[:], slot: i64) {
        if array.len == 0 || array.len <= workspace.capacities[slot].elements { return; }
        let old = gs_parser::array_storage(workspace.capacities[slot].elements,array[0]);
        let extra = gs_parser::array_storage(array.len,array[0]) - old;
        if extra > gs_memory::MAX_LIMIT - workspace.charged || !gs_host::lease_valid(broker,lease,workspace.charged + extra) { fail(LIMIT,-1); return; }
        workspace.charged += extra; workspace.capacities[slot].elements = array.len;
    }

    fn binder_scratch<C,Poll>(requests: i64, meter: gs_work::Meter&, context: C&) -> bool {
        // Binder has no per-array admission API. Retain independent worst-case
        // dimensions across resets: shrinking one array never releases another.
        var payload: i64 = 0;
        for token in syntax.tokens {
            if !charge(meter,context,Poll) { return false; }
            if token.kind == gs_lexer::STRING || token.kind == gs_lexer::BLOB { payload += token.decoded_bytes as i64; }
            else if token.kind == gs_lexer::NAMED { payload += token.end - token.start; }
        }
        if syntax.nodes.len > workspace.capacities[66].elements { workspace.capacities[66].elements = syntax.nodes.len; }
        if requests > workspace.capacities[67].elements { workspace.capacities[67].elements = requests; }
        if payload > workspace.capacities[68].elements { workspace.capacities[68].elements = payload; }
        let required = workspace.capacities[66].elements as u64 * 512 + workspace.capacities[67].elements as u64 * 128 +
            workspace.capacities[68].elements as u64 + 65536;
        return reserve_scratch(required,60);
    }

    fn host_named<C,Poll>(ast: i64, kind: u32, meter: gs_work::Meter&, context: C&) -> bool {
        let spelling = name(ast,meter,context,Poll);
        for entry in hosts.entries {
            if !charge(meter,context,Poll) { return false; }
            if entry.kind == kind && equal(text(spelling),hosts.bytes[entry.name.start..entry.name.start + entry.name.count]) { return true; }
        }
        return false;
    }

    fn argument_type(ast: i64) -> gs_value::Type {
        return if ast >= 0 && ast < workspace.learned.len { workspace.learned[ast] } else { gs_binder::unknown() };
    }

    fn host_arity<C,Poll>(ast: i64, provider: bool, meter: gs_work::Meter&, context: C&) -> i64 {
        var edge = syntax.nodes[ast].first;
        if !provider && edge >= 0 { edge = syntax.edges[edge].next; }
        var count: i64 = 0;
        while edge >= 0 { if !charge(meter,context,Poll) { return 0; } count += 1; edge = syntax.edges[edge].next; }
        return count;
    }

    fn host_argument(ast: i64, ordinal: i64, provider: bool) -> i64 { return child(ast,ordinal + (if provider { 0 } else { 1 })); }

    fn candidate<C,Poll>(entry: gs_query_catalog::Host, name_node: i64, arguments: i64, provider: bool, arity: i64,
        meter: gs_work::Meter&, context: C&) -> bool {
        if entry.kind != (if provider { gs_host_native::PROVIDER } else { gs_host_native::SCALAR }) ||
           entry.arguments.count != arity { return false; }
        let spelling = name(name_node,meter,context,Poll);
        if !equal(text(spelling),hosts.bytes[entry.name.start..entry.name.start + entry.name.count]) { return false; }
        for i in entry.arguments.count {
            if !charge(meter,context,Poll) { return false; }
            let known = argument_type(host_argument(arguments,i,provider));
            if gs_binder::known(known) && !gs_cast::identical(known,hosts.types[entry.arguments.start + i]) { return false; }
        }
        return true;
    }

    fn choose_host<C,Poll>(name_node: i64, arguments: i64, provider: bool, meter: gs_work::Meter&, context: C&) -> i64 {
        var selected: i64 = -1;
        let arity = host_arity(arguments,provider,meter,context,Poll); if workspace.diagnostic.status != 0 { return -1; }
        for i in hosts.entries.len {
            if !charge(meter,context,Poll) { return -1; }
            if !candidate(hosts.entries[i],name_node,arguments,provider,arity,meter,context,Poll) { continue; }
            if selected >= 0 { fail(TYPE,name_node); return -1; } selected = i;
        }
        if selected < 0 { fail(if host_named(name_node,if provider { gs_host_native::PROVIDER } else { gs_host_native::SCALAR },meter,context,Poll) { TYPE } else { NAME },name_node); } return selected;
    }

    fn host_call<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) {
        if options.persisted { fail(TYPE,ast); return; }
        for use in workspace.views { if use.active { fail(TYPE,ast); return; } }
        let operand = append(plan.operands,3,gs_relational::Operand { kind: gs_relational::HOST_INPUT,
            descriptor: gs_binder::unknown(), source: -1 });
        let mapping = workspace.mappings.len; map(ast,operand,gs_binder::INPUT_VARIABLE);
        append(workspace.host_uses,69,HostUse { node: ast, scope: lexical, operand: operand, mapping: mapping });
    }

    fn select_host<C,Poll>(use_index: i64, selected: i64, meter: gs_work::Meter&, context: C&) {
        let use = workspace.host_uses[use_index]; let metadata = hosts.entries[selected]; let pairs = workspace.scratch.len;
        for i in metadata.arguments.count {
            if !charge(meter,context,Poll) { return; }
            let value = request(host_argument(use.node,i,false),use.scope,hosts.types[metadata.arguments.start + i]);
            append(workspace.scratch,24,value);
        }
        let start = plan.ids.len;
        for i in metadata.arguments.count { append(plan.ids,17,workspace.scratch[pairs + i]); }
        let call = append(plan.host_calls,38,gs_relational::HostCall { registry_id: metadata.registry_id, function_id: metadata.function_id,
            arguments: ids(start), descriptor: metadata.descriptor, effects: metadata.effects });
        plan.operands[use.operand].source = call; plan.operands[use.operand].descriptor = metadata.descriptor;
        plan.operands[use.operand].effects = metadata.effects;
        workspace.mappings[use.mapping].descriptor = metadata.descriptor;
        workspace.mappings[use.mapping].effects = metadata.effects;
        workspace.mappings[use.mapping].rule = gs_binder::INPUT_READY;
        workspace.host_uses[use_index].resolved = true;
    }

    fn host_contexts<C,Poll>(function: i64, arguments: i64, provider: bool, meter: gs_work::Meter&, context: C&) {
        let arity = host_arity(arguments,provider,meter,context,Poll);
        for arg in arity {
            if !charge(meter,context,Poll) { return; }
            var common = gs_binder::unknown(); var found = false; var disagreement = false;
            for entry in hosts.entries {
                if !charge(meter,context,Poll) { return; }
                if !candidate(entry,function,arguments,provider,arity,meter,context,Poll) { continue; }
                let descriptor = hosts.types[entry.arguments.start + arg];
                if !found { common = descriptor; found = true; }
                else if !gs_cast::identical(common,descriptor) { disagreement = true; }
            }
            if !found { continue; }
            let argument = host_argument(arguments,arg,provider);
            let descriptor = if disagreement { gs_binder::unknown() } else { common };
            var present = false;
            for request in workspace.inference_requests {
                if !charge(meter,context,Poll) { return; }
                if request.node == argument && gs_cast::identical(request.context,descriptor) { present = true; break; }
            }
            if !present { append(workspace.inference_requests,41,gs_binder::Request { node: argument, context: descriptor }); }
        }
    }

    fn resolve_hosts<C,Poll>(meter: gs_work::Meter&, context: C&) {
        var defaults = false; var passes: i64 = 0;
        loop {
            if workspace.host_uses.len == 0 { return; }
            refresh(-1,false,defaults,meter,context,Poll);
            if workspace.diagnostic.status != 0 { return; }
            let before = workspace.inference_requests.len; var changed = false; var unresolved: i64 = -1;
            for i in workspace.host_uses.len {
                if !charge(meter,context,Poll) { return; }
                let use = workspace.host_uses[i]; if use.resolved { continue; }
                let function = child(use.node,0); let arity = host_arity(use.node,false,meter,context,Poll);
                var selected: i64 = -1; var count: i64 = 0;
                for j in hosts.entries.len {
                    if !charge(meter,context,Poll) { return; }
                    if candidate(hosts.entries[j],function,use.node,false,arity,meter,context,Poll) { selected = j; count += 1; }
                }
                if count == 0 { fail(TYPE,function); return; }
                if count == 1 { select_host(i,selected,meter,context,Poll); changed = true; }
                else { host_contexts(function,use.node,false,meter,context,Poll); unresolved = use.node; }
            }
            if workspace.diagnostic.status != 0 || unresolved < 0 { return; }
            if !changed && workspace.inference_requests.len == before {
                if defaults { fail(TYPE,unresolved); return; }
                defaults = true;
            }
            passes += 1; if passes > syntax.nodes.len + 1 { fail(LIMIT,unresolved); return; }
        }
    }

    recursive fn provider<C,Poll>(ast: i64, function: i64, arguments: i64, qualifier: gs_relational::Span,
        lexical: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        if options.persisted || workspace.views.len > 0 {
            for use in workspace.views { if use.active { fail(TYPE,ast); return -1; } }
            if options.persisted { fail(TYPE,ast); return -1; }
        }
        let independent = scope(-1);
        for i in host_arity(arguments,true,meter,context,Poll) { scalar(host_argument(arguments,i,true),independent,0,meter,context,Poll); }
        // Metadata binding has already collected every ordinary-column context
        // and settled the exact overload before any provider operator is emitted.
        let selected = workspace.metadata_nodes[ast].selected;
        if selected < 0 { fail(TYPE,function); return -1; }
        let metadata = hosts.entries[selected]; let pairs = workspace.scratch.len;
        for i in metadata.arguments.count { append(workspace.scratch,24,-1); }
        for i in metadata.arguments.count {
            workspace.scratch[pairs + i] = request(host_argument(arguments,i,true),independent,
                hosts.types[metadata.arguments.start + i]);
        }
        let args_start = plan.ids.len;
        for i in metadata.arguments.count { append(plan.ids,17,workspace.scratch[pairs + i]); }
        let argument_ids = ids(args_start); let fields_start = plan.ids.len;
        for i in metadata.fields.count {
            var item = hosts.fields[metadata.fields.start + i];
            item.name = copy_bytes(hosts.bytes[item.name.start..item.name.start + item.name.count],meter,context,Poll);
            item.qualifier = qualifier; let id = field(item); append(plan.ids,17,id);
        }
        let fields = ids(fields_start);
        let source = append(plan.sources,23,gs_relational::Source { name: qualifier, fields: fields, arguments: argument_ids,
            registry_id: metadata.registry_id, function_id: metadata.function_id, estimated_rows: metadata.estimated_rows, estimated_bytes: metadata.estimated_bytes });
        return node(gs_relational::Node { kind: gs_relational::PROVIDER, spec: source, fields: fields,
            effects: metadata.effects, estimated_rows: metadata.estimated_rows, estimated_bytes: metadata.estimated_bytes });
    }

    fn preliminary<C,Poll>(meter: gs_work::Meter&, context: C&) {
        let count = syntax.nodes.len;
        if scalar_only { for request in requests { append(workspace.inference_requests,41,request); } }
        for i in count { if !charge(meter,context,Poll) { return; } append(workspace.learned,39,gs_binder::unknown()); }
        // Relational names are variables in this metadata discovery phase only.
        // The production pass resolves every name and rejects unknown/ambiguous ones.
        for i in count {
            if !charge(meter,context,Poll) { return; }
            let item = syntax.nodes[i];
            if (item.kind == gs_parser::NAME && !word(i,"current_timestamp",meter,context,Poll)) || item.kind == gs_parser::SUBQUERY {
                append(workspace.inference_mappings,40,gs_binder::NodeColumn { node: i, index: i, rule: gs_binder::INPUT_VARIABLE });
            } else if item.kind == gs_parser::CALL {
                let aggregate = aggregate_kind(child(i,0),meter,context,Poll); let ranking = window_kind(child(i,0),meter,context,Poll);
                if aggregate != 0 || ranking != 0 || host_named(child(i,0),gs_host_native::SCALAR,meter,context,Poll) {
                    let argument = child(i,1);
                    let has_argument = argument >= 0 && syntax.nodes[argument].kind != gs_parser::FILTER && syntax.nodes[argument].kind != gs_parser::OVER;
                    let star = has_argument && syntax.nodes[argument].kind == gs_parser::STAR;
                    let derived_rule = if aggregate == gs_aggregate::COUNT || (ranking > 0 && ranking <= gs_window::DENSE_RANK) { gs_binder::INPUT_COUNT }
                        else if aggregate == gs_aggregate::SUM { gs_binder::INPUT_SUM } else if aggregate == gs_aggregate::AVG { gs_binder::INPUT_AVG }
                        else if aggregate != 0 || ranking >= gs_window::LAG { gs_binder::INPUT_SAME } else { gs_binder::INPUT_VARIABLE };
                    // Invalid arities/stars are diagnosed by analytic discovery,
                    // never encoded as malformed binder metadata.
                    let rule = if derived_rule != gs_binder::INPUT_COUNT && (!has_argument || star) { gs_binder::INPUT_VARIABLE } else { derived_rule };
                    let fallback = if ranking >= gs_window::LAG { child(i,3) } else { -1 };
                    let has_fallback = fallback >= 0 && syntax.nodes[fallback].kind != gs_parser::FILTER && syntax.nodes[fallback].kind != gs_parser::OVER;
                    append(workspace.inference_mappings,40,gs_binder::NodeColumn { node: i, index: i, rule: rule,
                        descriptor: if rule == gs_binder::INPUT_COUNT { gs_value::Type {} } else { gs_binder::unknown() },
                        argument: if !has_argument || star || rule == gs_binder::INPUT_VARIABLE { -1 } else { argument },
                        alternate: if rule == gs_binder::INPUT_SAME && has_fallback { fallback } else { -1 } });
                }
                if ranking >= gs_window::LAG {
                    let offset = child(i,2);
                    if offset >= 0 && syntax.nodes[offset].kind != gs_parser::FILTER && syntax.nodes[offset].kind != gs_parser::OVER {
                        append(workspace.inference_requests,41,gs_binder::Request { node: offset, context: gs_value::Type {} });
                    }
                }
            } else if item.kind == gs_parser::BINARY && child(i,1) >= 0 && syntax.nodes[child(i,1)].kind == gs_parser::QUERY {
                append(workspace.inference_mappings,40,gs_binder::NodeColumn { node: i, index: i, rule: gs_binder::INPUT_VARIABLE,
                    descriptor: gs_expression::boolean_type() });
            }
            // Every syntax-known hard context is present before FROM providers
            // choose overloads. Relational column contexts are added separately.
            let predicate = item.kind == gs_parser::WHERE || item.kind == gs_parser::HAVING || item.kind == gs_parser::ON || item.kind == gs_parser::FILTER;
            let integer = item.kind == gs_parser::LIMIT_CLAUSE || item.kind == gs_parser::OFFSET || item.kind == gs_parser::BOUND;
            let argument = child(i,0);
            if argument >= 0 && (predicate || integer) {
                append(workspace.inference_requests,41,gs_binder::Request { node: argument,
                    context: if predicate { gs_expression::boolean_type() } else { gs_value::Type {} } });
            }
            if item.kind == gs_parser::BINARY || item.kind == gs_parser::UNARY || item.kind == gs_parser::CALL ||
               item.kind == gs_parser::CASE_EXPR || item.kind == gs_parser::CAST_EXPR {
                append(workspace.inference_requests,41,gs_binder::Request { node: i });
            }
        }
        var passes: i64 = 0;
        loop {
            let before = workspace.inference_requests.len;
            for ast in count {
                if !charge(meter,context,Poll) { return; }
                let item = syntax.nodes[ast]; let provider_call = item.kind == gs_parser::TABLE && clause(ast,gs_parser::LIST) >= 0;
                if item.kind != gs_parser::CALL && !provider_call { continue; }
                let function = child(ast,0); let arguments = if provider_call { clause(ast,gs_parser::LIST) } else { ast };
                host_contexts(function,arguments,provider_call,meter,context,Poll);
            }
            if !binder_scratch(workspace.inference_requests.len,meter,context,Poll) { return; }
            let columns: gs_binder::ColumnBinding[0] = [];
            let diagnostic = gs_binder::constrain_hard_metered(workspace.source,syntax,workspace.inference_requests,columns,
                workspace.inference_mappings,scalar_plan,options.scalar,meter,context,Poll);
            if diagnostic.status != 0 { workspace.diagnostic = diagnostic; return; }
            var changed = workspace.inference_requests.len != before;
            for i in count {
                let descriptor = scalar_plan.bound[i].descriptor;
                if !gs_cast::identical(descriptor,workspace.learned[i]) { workspace.learned[i] = descriptor; changed = true; }
            }
            if !changed { break; }
            passes += 1; if passes > count + 1 { fail(LIMIT,-1); return; }
        }
    }
    // Metadata binding precedes physical provider emission. Nearest-scope lookup
    // follows the table-expression reference above; unknown parameter slots and
    // post-analysis consistency checks reference PostgreSQL's parse_param.c:
    // https://github.com/postgres/postgres/blob/master/src/backend/parser/parse_param.c
    // Unlike eager coercion, this dialect solves hard contexts before CAST hints.
    // Each pass costs O(AST edges + field/name candidates + label candidates *
    // compared bytes + host candidates * arity + binder propagation). At most
    // 2*AST+2 passes; retained storage is O(AST + expanded metadata).
    // Open namespaces never borrow a competing overload's names or descriptors.
    fn metadata_scope(parent: i64, fields: gs_relational::Span = gs_relational::Span {}) -> i64 {
        return append(workspace.metadata_scopes,73,MetadataScope { parent: parent, fields: fields });
    }

    fn metadata_span(start: i64) -> gs_relational::Span {
        return gs_relational::Span { start,workspace.metadata_fields.len - start };
    }

    fn metadata_bytes<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        // Intern immutable labels once; rebuilding lexical metadata must not
        // retain a new copy of every catalog/provider name on every pass.
        for spelling in workspace.metadata_names {
            if !charge(meter,context,Poll) { return gs_relational::Span {}; }
            if spelling.count == bytes.len && gs_bytes::matches_metered(text(spelling),0,bytes,meter,context,Poll) { return spelling; }
            if meter.status != 0 { fail(meter.status,-1); return gs_relational::Span {}; }
        }
        let spelling = copy_bytes(bytes,meter,context,Poll); append(workspace.metadata_names,77,spelling); return spelling;
    }

    fn metadata_map(ast: i64, binding: gs_binder::NodeColumn) {
        let index = workspace.metadata_nodes[ast].mapping; if index < 0 { return; }
        var mapped = binding; mapped.node = ast; mapped.index = ast;
        let old = workspace.inference_mappings[index];
        if old.rule != mapped.rule || old.argument != mapped.argument || old.alternate != mapped.alternate ||
           !gs_cast::identical(old.descriptor,mapped.descriptor) { workspace.changed = true; }
        workspace.inference_mappings[index] = mapped;
    }

    fn metadata_descriptor(item: MetadataField) -> gs_value::Type {
        if gs_binder::known(item.binding.descriptor) { return item.binding.descriptor; }
        if item.binding.rule == gs_binder::INPUT_SAME {
            let first = argument_type(item.binding.argument);
            let second = argument_type(item.binding.alternate);
            return if gs_binder::known(first) { first } else { second };
        }
        return gs_binder::unknown();
    }

    fn metadata_possible<C,Poll>(provider_ast: i64, spelling: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> bool {
        if provider_ast < 0 { return true; }
        let function = name(child(provider_ast,0),meter,context,Poll);
        let arity = host_arity(clause(provider_ast,gs_parser::LIST),true,meter,context,Poll);
        for entry in hosts.entries {
            if !charge(meter,context,Poll) { return true; }
            if entry.kind != gs_host_native::PROVIDER || entry.arguments.count != arity ||
               !equal(text(function),hosts.bytes[entry.name.start..entry.name.start + entry.name.count]) { continue; }
            for i in entry.fields.count {
                if !charge(meter,context,Poll) { return true; } let field = hosts.fields[entry.fields.start + i];
                if equal(text(spelling),hosts.bytes[field.name.start..field.name.start + field.name.count]) { return true; }
            }
        }
        return false;
    }

    fn metadata_find<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        let qualified = child(ast,0) >= 0;
        let spelling = name(if qualified { child(ast,1) } else { ast },meter,context,Poll);
        let qualifier = if qualified { name(child(ast,0),meter,context,Poll) } else { gs_relational::Span {} };
        let stable = gs_query_catalog::binding(workspace.bindings,ast,meter,context,Poll);
        if stable.status != 0 { fail(stable.status,ast); return -1; }
        var current = lexical;
        while current >= 0 {
            var found: i64 = -1; var pending = false; var qualifier_present = false;
            let fields = workspace.metadata_scopes[current].fields;
            for i in fields.count {
                if !charge(meter,context,Poll) { return -1; }
                let id = fields.start + i; let item = workspace.metadata_fields[id];
                if qualified && same(item.qualifier,qualifier) { qualifier_present = true; }
                if item.open {
                    if (qualified && same(item.qualifier,qualifier)) ||
                       (!qualified && metadata_possible(item.provider,spelling,meter,context,Poll)) { pending = true; }
                    continue;
                }
                if (qualified && !same(item.qualifier,qualifier)) || (!qualified && !item.visible) { continue; }
                if stable.object_id != 0 {
                    if item.object != stable.object_id || item.column != stable.column_id { continue; }
                } else if !same(item.name,spelling) { continue; }
                if found >= 0 { fail(NAME,ast); return -1; } found = id;
            }
            // Unknown local schemas may shadow an outer name or make a local
            // unqualified reference ambiguous. Do not invent a correlation.
            if pending { return -2; }
            if found >= 0 { return found; }
            if qualified && qualifier_present { return -1; }
            current = workspace.metadata_scopes[current].parent;
        }
        return -1;
    }

    fn metadata_star<C,Poll>(lexical: i64, qualifier: gs_relational::Span, ast: i64,
        meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        var current = lexical;
        while current >= 0 {
            let fields = workspace.metadata_scopes[current].fields;
            for i in fields.count {
                if !charge(meter,context,Poll) { return gs_relational::Span {}; }
                if same(workspace.metadata_fields[fields.start + i].qualifier,qualifier) { return fields; }
            }
            current = workspace.metadata_scopes[current].parent;
        }
        fail(NAME,ast); return gs_relational::Span {};
    }

    fn metadata_copy<C,Poll>(fields: gs_relational::Span, qualifier: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        let start = workspace.metadata_fields.len;
        for i in fields.count {
            if !charge(meter,context,Poll) { break; }
            var item = workspace.metadata_fields[fields.start + i]; if !item.visible && !item.open { continue; }
            item.qualifier = qualifier; item.visible = true; append(workspace.metadata_fields,72,item);
        }
        return metadata_span(start);
    }

    fn metadata_signature<C,Poll>(function: i64, arguments: i64, provider_call: bool,
        meter: gs_work::Meter&, context: C&) -> i64 {
        let arity = host_arity(arguments,provider_call,meter,context,Poll);
        var selected: i64 = -1; var count: i64 = 0;
        for i in hosts.entries.len {
            if !charge(meter,context,Poll) { return -1; }
            if candidate(hosts.entries[i],function,arguments,provider_call,arity,meter,context,Poll) { selected = i; count += 1; }
        }
        for arg in arity {
            var descriptor = gs_binder::unknown(); var found = false; var disagreement = false;
            for entry in hosts.entries {
                if !charge(meter,context,Poll) { return -1; }
                if !candidate(entry,function,arguments,provider_call,arity,meter,context,Poll) { continue; }
                let next = hosts.types[entry.arguments.start + arg];
                if !found { descriptor = next; found = true; } else if !gs_cast::identical(descriptor,next) { disagreement = true; }
            }
            append(workspace.metadata_requests,76,gs_binder::Request { node: host_argument(arguments,arg,provider_call),
                context: if found && !disagreement { descriptor } else { gs_binder::unknown() } });
        }
        return if count == 1 { selected } else { -1 };
    }

    recursive fn metadata_scalar<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) {
        if ast < 0 || !charge(meter,context,Poll) { return; }
        if workspace.depth >= options.scalar.nesting { fail(LIMIT,ast); return; }
        workspace.depth += 1; metadata_scalar_inner(ast,lexical,meter,context,Poll); workspace.depth -= 1;
    }

    recursive fn metadata_scalar_inner<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) {
        let item = syntax.nodes[ast];
        if item.kind == gs_parser::NAME {
            if word(ast,"current_timestamp",meter,context,Poll) && child(ast,0) < 0 { return; }
            let selected = metadata_find(ast,lexical,meter,context,Poll);
            if selected >= 0 { metadata_map(ast,workspace.metadata_fields[selected].binding); }
            else if selected == -1 { fail(NAME,ast); }
            else { metadata_map(ast,gs_binder::NodeColumn { node: ast, index: ast, rule: gs_binder::INPUT_VARIABLE }); }
            return;
        }
        if item.kind == gs_parser::TYPE_NAME || item.kind == gs_parser::LITERAL || item.kind == gs_parser::PARAMETER ||
           item.kind == gs_parser::STAR { return; }
        let is_in = item.kind == gs_parser::BINARY && child(ast,1) >= 0 && syntax.nodes[child(ast,1)].kind == gs_parser::QUERY;
        if item.kind == gs_parser::SUBQUERY || is_in {
            let output = metadata_query(child(ast,if is_in { 1 } else { 0 }),lexical,meter,context,Poll);
            if is_in {
                let argument = child(ast,0); metadata_scalar(argument,lexical,meter,context,Poll);
                if output.count == 1 && !workspace.metadata_fields[output.start].open {
                    let field = workspace.metadata_fields[output.start];
                    let input = argument_type(argument); let output_type = metadata_descriptor(field);
                    let exact_context = !gs_binder::known(input) || !gs_binder::known(output_type) || gs_cast::identical(input,output_type);
                    if exact_context {
                        append(workspace.metadata_requests,76,gs_binder::Request { node: argument, context: metadata_descriptor(field) });
                    }
                    if exact_context && field.binding.rule == gs_binder::INPUT_SAME && field.binding.argument >= 0 {
                        append(workspace.metadata_requests,76,gs_binder::Request { node: field.binding.argument, context: argument_type(argument) });
                    }
                }
            } else if word(ast,"exists",meter,context,Poll) {
                metadata_map(ast,gs_binder::NodeColumn { node: ast, index: ast, descriptor: gs_expression::boolean_type() });
            } else if output.count == 1 && !workspace.metadata_fields[output.start].open {
                metadata_map(ast,workspace.metadata_fields[output.start].binding);
            } else {
                metadata_map(ast,gs_binder::NodeColumn { node: ast, index: ast, rule: gs_binder::INPUT_VARIABLE });
            }
            return;
        }
        var edge = item.first;
        if item.kind == gs_parser::CALL && edge >= 0 {
            let function = syntax.edges[edge].child; edge = syntax.edges[edge].next;
            if identifier(function,"extract",meter,context,Poll) && edge >= 0 { edge = syntax.edges[edge].next; }
            if host_named(function,gs_host_native::SCALAR,meter,context,Poll) {
                let selected = metadata_signature(function,ast,false,meter,context,Poll);
                if selected >= 0 {
                    metadata_map(ast,gs_binder::NodeColumn { node: ast, index: ast, descriptor: hosts.entries[selected].descriptor,
                        effects: hosts.entries[selected].effects });
                } else {
                    metadata_map(ast,gs_binder::NodeColumn { node: ast, index: ast, rule: gs_binder::INPUT_VARIABLE });
                }
            }
        }
        while edge >= 0 { metadata_scalar(syntax.edges[edge].child,lexical,meter,context,Poll); edge = syntax.edges[edge].next; }
    }

    recursive fn metadata_cte<C,Poll>(index: i64, meter: gs_work::Meter&, context: C&) {
        let entry = workspace.metadata_ctes[index]; if entry.state != 0 || !charge(meter,context,Poll) { return; }
        workspace.metadata_ctes[index].state = 1;
        let query_ast = clause(entry.ast,gs_parser::QUERY); let body = child(query_ast,0);
        let recursive_set = entry.recursive_clause && syntax.nodes[body].kind == gs_parser::SET_QUERY &&
            self_references(query_ast,entry.name,false,meter,context,Poll) != 0;
        if recursive_set {
            let anchor = metadata_term(child(body,0),entry.scope,-1,meter,context,Poll);
            workspace.metadata_ctes[index].fields = anchor;
            metadata_rename(clause(entry.ast,gs_parser::LIST),anchor,meter,context,Poll);
            workspace.metadata_ctes[index].state = 2;
        }
        let fields = metadata_query(query_ast,entry.scope,meter,context,Poll);
        metadata_rename(clause(entry.ast,gs_parser::LIST),fields,meter,context,Poll);
        workspace.metadata_ctes[index].fields = fields; workspace.metadata_ctes[index].state = 3;
    }

    fn metadata_rename<C,Poll>(names: i64, fields: gs_relational::Span, meter: gs_work::Meter&, context: C&) {
        if names < 0 { return; } var edge = syntax.nodes[names].first;
        for i in fields.count {
            if !charge(meter,context,Poll) || edge < 0 { return; }
            if workspace.metadata_fields[fields.start + i].open { return; }
            workspace.metadata_fields[fields.start + i].name = name(syntax.edges[edge].child,meter,context,Poll);
            edge = syntax.edges[edge].next;
        }
    }

    recursive fn metadata_table<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        if ast < 0 || !charge(meter,context,Poll) { return gs_relational::Span {}; }
        if workspace.depth >= options.scalar.nesting { fail(LIMIT,ast); return gs_relational::Span {}; }
        workspace.depth += 1; let result = metadata_table_inner(ast,lexical,meter,context,Poll); workspace.depth -= 1; return result;
    }

    recursive fn metadata_table_inner<C,Poll>(ast: i64, lexical: i64, meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        if syntax.nodes[ast].kind == gs_parser::JOIN {
            let left = metadata_table(child(ast,0),lexical,meter,context,Poll);
            let right = metadata_table(child(ast,1),lexical,meter,context,Poll); let start = workspace.metadata_fields.len;
            for i in left.count { if !charge(meter,context,Poll) { break; } append(workspace.metadata_fields,72,workspace.metadata_fields[left.start + i]); }
            for i in right.count { if !charge(meter,context,Poll) { break; } append(workspace.metadata_fields,72,workspace.metadata_fields[right.start + i]); }
            let joined = metadata_span(start); let on = clause(ast,gs_parser::ON);
            if on >= 0 { metadata_scalar(child(on,0),metadata_scope(workspace.metadata_scopes[lexical].parent,joined),meter,context,Poll); }
            return metadata_using(ast,left,joined,meter,context,Poll);
        }
        let target = child(ast,0); let alias = clause(ast,gs_parser::ALIAS); if target < 0 { return gs_relational::Span {}; }
        let kind = syntax.nodes[target].kind;
        if kind == gs_parser::TABLE || kind == gs_parser::JOIN { return metadata_table(target,lexical,meter,context,Poll); }
        let qualifier = name(if alias >= 0 { child(alias,0) } else { target },meter,context,Poll);
        if kind == gs_parser::QUERY {
            let fields = metadata_query(target,workspace.metadata_scopes[lexical].parent,meter,context,Poll);
            return metadata_copy(fields,qualifier,meter,context,Poll);
        }
        let args = clause(ast,gs_parser::LIST);
        if args >= 0 {
            let independent = metadata_scope(-1);
            for i in host_arity(args,true,meter,context,Poll) { metadata_scalar(host_argument(args,i,true),independent,meter,context,Poll); }
            let selected = metadata_signature(target,args,true,meter,context,Poll);
            if workspace.metadata_nodes[ast].selected != selected { workspace.changed = true; workspace.metadata_nodes[ast].selected = selected; }
            let start = workspace.metadata_fields.len;
            if selected < 0 {
                append(workspace.metadata_fields,72,MetadataField { qualifier: qualifier, open: true, provider: ast }); return metadata_span(start);
            }
            let entry = hosts.entries[selected];
            for i in entry.fields.count {
                if !charge(meter,context,Poll) { break; } let field = hosts.fields[entry.fields.start + i];
                let spelling = metadata_bytes(hosts.bytes[field.name.start..field.name.start + field.name.count],meter,context,Poll);
                append(workspace.metadata_fields,72,MetadataField { name: spelling, qualifier: qualifier,
                    binding: gs_binder::NodeColumn { node: -1, index: -1, descriptor: field.descriptor } });
            }
            return metadata_span(start);
        }
        let spelling = name(target,meter,context,Poll); var search = lexical;
        while search >= 0 {
            for i in workspace.metadata_ctes.len {
                if !charge(meter,context,Poll) { return gs_relational::Span {}; } let entry = workspace.metadata_ctes[i];
                if entry.scope != search || !same(entry.name,spelling) || (entry.state < 2 && !entry.recursive_clause) { continue; }
                if entry.state == 0 { metadata_cte(i,meter,context,Poll); }
                if workspace.metadata_ctes[i].state == 1 {
                    let start = workspace.metadata_fields.len;
                    append(workspace.metadata_fields,72,MetadataField { qualifier: qualifier, open: true }); return metadata_span(start);
                }
                return metadata_copy(workspace.metadata_ctes[i].fields,qualifier,meter,context,Poll);
            }
            search = workspace.metadata_scopes[search].parent;
        }
        let stable = gs_query_catalog::binding(workspace.bindings,target,meter,context,Poll);
        if stable.status != 0 { fail(stable.status,target); return gs_relational::Span {}; }
        let relation = gs_query_catalog::relation(schema,text(spelling),stable.object_id,meter,context,Poll);
        if relation.status != 0 { fail(relation.status,target); return gs_relational::Span {}; }
        let bytes = gs_catalog::lookup_id(schema,relation.id); let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { fail(record.status,target); return gs_relational::Span {}; }
        let columns = gs_catalog::data(bytes,record,if relation.kind == gs_catalog::TABLE { 103 } else { 130 });
        var cursor = gs_catalog::list(columns,1024); let start = workspace.metadata_fields.len;
        for i in cursor.count {
            if !charge(meter,context,Poll) { break; }
            let span = gs_catalog::next(columns,cursor); let data = columns[span.offset..span.offset + span.length];
            let column = gs_query_catalog::column_view(data,meter,context,Poll);
            if column.status != 0 { fail(column.status,target); break; } if column.dropped { continue; }
            let label = metadata_bytes(data[column.name.offset..column.name.offset + column.name.length],meter,context,Poll);
            append(workspace.metadata_fields,72,MetadataField { name: label, qualifier: qualifier,
                binding: gs_binder::NodeColumn { node: -1, index: -1, descriptor: column.descriptor },
                object: relation.id, column: column.id });
        }
        return metadata_span(start);
    }

    fn metadata_using<C,Poll>(ast: i64, left: gs_relational::Span, joined: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        let using = clause(ast,gs_parser::USING); if using < 0 { return joined; }
        let start = workspace.metadata_fields.len; var edge = syntax.nodes[child(using,0)].first;
        while edge >= 0 {
            if !charge(meter,context,Poll) { return metadata_span(start); }
            let spelling = name(syntax.edges[edge].child,meter,context,Poll); var a: i64 = -1; var b: i64 = -1; var pending = false;
            for i in joined.count {
                if !charge(meter,context,Poll) { return metadata_span(start); }
                let id = joined.start + i; let field = workspace.metadata_fields[id];
                if field.open { pending = true; continue; }
                if !field.visible || !same(field.name,spelling) { continue; }
                if i < left.count { if a >= 0 { fail(NAME,ast); } a = id; }
                else { if b >= 0 { fail(NAME,ast); } b = id; }
            }
            var merged = MetadataField { name: spelling };
            if !pending && a >= 0 && b >= 0 {
                let l = workspace.metadata_fields[a]; let r = workspace.metadata_fields[b];
                let lt = metadata_descriptor(l); let rt = metadata_descriptor(r);
                let exact_context = !gs_binder::known(lt) || !gs_binder::known(rt) || gs_cast::identical(lt,rt);
                if exact_context && l.binding.rule == gs_binder::INPUT_SAME && l.binding.argument >= 0 && gs_binder::known(rt) {
                    append(workspace.metadata_requests,76,gs_binder::Request { node: l.binding.argument, context: rt });
                }
                if exact_context && r.binding.rule == gs_binder::INPUT_SAME && r.binding.argument >= 0 && gs_binder::known(lt) {
                    append(workspace.metadata_requests,76,gs_binder::Request { node: r.binding.argument, context: lt });
                }
                merged = if word(ast,"right",meter,context,Poll) { r } else { l }; merged.qualifier = gs_relational::Span {};
                if word(ast,"full",meter,context,Poll) {
                    merged.binding = gs_binder::NodeColumn { node: -1, index: -1, rule: gs_binder::INPUT_VARIABLE };
                    if l.binding.argument >= 0 && r.binding.argument >= 0 {
                        merged.binding.rule = gs_binder::INPUT_JOIN_COALESCE;
                        merged.binding.argument = l.binding.argument; merged.binding.alternate = r.binding.argument;
                    } else if gs_binder::known(lt) && gs_binder::known(rt) {
                        var common = lt;
                        if lt.tag == gs_value::DECIMAL && rt.tag == gs_value::DECIMAL {
                            let scale = max(lt.scale,rt.scale); let precision = max(lt.precision - lt.scale,rt.precision - rt.scale) as i64 + scale as i64;
                            if precision > 18 { fail(TYPE,ast); return metadata_span(start); }
                            common = gs_value::Type { tag: gs_value::DECIMAL, precision: precision as u8, scale: scale };
                        }
                        merged.binding = gs_binder::NodeColumn { node: -1, index: -1, descriptor: common };
                    }
                }
            }
            append(workspace.metadata_fields,72,merged); edge = syntax.edges[edge].next;
        }
        for i in joined.count {
            if !charge(meter,context,Poll) { break; }
            var field = workspace.metadata_fields[joined.start + i]; var name_edge = syntax.nodes[child(using,0)].first;
            while name_edge >= 0 {
                if !charge(meter,context,Poll) { break; }
                if same(field.name,name(syntax.edges[name_edge].child,meter,context,Poll)) { field.visible = false; }
                name_edge = syntax.edges[name_edge].next;
            }
            append(workspace.metadata_fields,72,field);
        }
        return metadata_span(start);
    }

    recursive fn metadata_term<C,Poll>(ast: i64, parent: i64, order: i64,
        meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        if ast < 0 || !charge(meter,context,Poll) { return gs_relational::Span {}; }
        if workspace.depth >= options.scalar.nesting { fail(LIMIT,ast); return gs_relational::Span {}; }
        workspace.depth += 1; let result = metadata_term_inner(ast,parent,order,meter,context,Poll); workspace.depth -= 1; return result;
    }

    recursive fn metadata_term_inner<C,Poll>(ast: i64, parent: i64, order: i64,
        meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        let item = syntax.nodes[ast];
        if item.kind == gs_parser::QUERY { return metadata_query(ast,parent,meter,context,Poll); }
        if item.kind == gs_parser::SET_QUERY {
            let left = metadata_term(child(ast,0),parent,-1,meter,context,Poll);
            let right = metadata_term(child(ast,1),parent,-1,meter,context,Poll); let start = workspace.metadata_fields.len;
            for i in left.count {
                if !charge(meter,context,Poll) { break; } var field = workspace.metadata_fields[left.start + i];
                if i < right.count {
                    let other = workspace.metadata_fields[right.start + i]; let lt = metadata_descriptor(field); let rt = metadata_descriptor(other);
                    if field.binding.rule == gs_binder::INPUT_SAME && field.binding.argument >= 0 && gs_binder::known(rt) {
                        append(workspace.metadata_requests,76,gs_binder::Request { node: field.binding.argument, context: rt });
                    }
                    if other.binding.rule == gs_binder::INPUT_SAME && other.binding.argument >= 0 && gs_binder::known(lt) {
                        append(workspace.metadata_requests,76,gs_binder::Request { node: other.binding.argument, context: lt });
                    }
                }
                append(workspace.metadata_fields,72,field);
            }
            return metadata_span(start);
        }
        let lexical = metadata_scope(parent); let from = clause(ast,gs_parser::FROM);
        if lexical < 0 { return gs_relational::Span {}; }
        let fields = if from >= 0 { metadata_table(child(from,0),lexical,meter,context,Poll) } else { gs_relational::Span {} };
        if workspace.diagnostic.status != 0 { return gs_relational::Span {}; }
        workspace.metadata_scopes[lexical].fields = fields;
        var edge = item.first; let items = child(ast,0);
        while edge >= 0 {
            let nested = syntax.edges[edge].child;
            if nested != items && nested != from { metadata_scalar(nested,lexical,meter,context,Poll); }
            edge = syntax.edges[edge].next;
        }
        // Scalar subqueries append fields, so visit expressions before allocating
        // the contiguous SELECT output schema.
        edge = syntax.nodes[items].first;
        while edge >= 0 {
            let selected = child(syntax.edges[edge].child,0); let second = child(syntax.edges[edge].child,1);
            if syntax.nodes[selected].kind != gs_parser::STAR && !(second >= 0 && syntax.nodes[second].kind == gs_parser::STAR) {
                metadata_scalar(selected,lexical,meter,context,Poll);
                append(workspace.metadata_requests,76,gs_binder::Request { node: selected });
            }
            edge = syntax.edges[edge].next;
        }
        let start = workspace.metadata_fields.len; edge = syntax.nodes[items].first;
        while edge >= 0 {
            if !charge(meter,context,Poll) { break; }
            let selected_item = syntax.edges[edge].child; let selected = child(selected_item,0); let second = child(selected_item,1);
            let star = syntax.nodes[selected].kind == gs_parser::STAR; let qualified = second >= 0 && syntax.nodes[second].kind == gs_parser::STAR;
            if star || qualified {
                let qualifier = if qualified { name(selected,meter,context,Poll) } else { gs_relational::Span {} };
                let expanded = if qualified { metadata_star(lexical,qualifier,selected_item,meter,context,Poll) } else { fields };
                for i in expanded.count {
                    if !charge(meter,context,Poll) { break; } var field = workspace.metadata_fields[expanded.start + i];
                    if (qualified && !same(field.qualifier,qualifier)) || (!qualified && !field.visible && !field.open) { continue; }
                    field.qualifier = gs_relational::Span {}; field.visible = true; append(workspace.metadata_fields,72,field);
                }
            } else {
                let alias = clause(selected_item,gs_parser::ALIAS); var label = gs_relational::Span {};
                if alias >= 0 { label = name(child(alias,0),meter,context,Poll); }
                else if syntax.nodes[selected].kind == gs_parser::NAME { label = name(if child(selected,1) >= 0 { child(selected,1) } else { selected },meter,context,Poll); }
                else { label = metadata_bytes(workspace.source[syntax.nodes[selected].start..syntax.nodes[selected].end],meter,context,Poll); }
                append(workspace.metadata_fields,72,MetadataField { name: label, binding: gs_binder::NodeColumn { node: -1, index: -1,
                    rule: gs_binder::INPUT_SAME, argument: selected } });
            }
            edge = syntax.edges[edge].next;
        }
        let output = metadata_span(start); if order >= 0 { metadata_order(order,lexical,output,meter,context,Poll); } return output;
    }

    recursive fn metadata_order<C,Poll>(order: i64, lexical: i64, fields: gs_relational::Span, meter: gs_work::Meter&, context: C&) {
        var edge = syntax.nodes[order].first;
        while edge >= 0 {
            if !charge(meter,context,Poll) { return; }
            let ast = child(syntax.edges[edge].child,0); var selected: i64 = -1;
            if syntax.nodes[ast].kind == gs_parser::NAME && child(ast,0) < 0 {
                let spelling = name(ast,meter,context,Poll); var pending = false;
                for i in fields.count {
                    if !charge(meter,context,Poll) { return; } let field = workspace.metadata_fields[fields.start + i];
                    if field.open { pending = true; continue; } if !same(field.name,spelling) { continue; }
                    if selected >= 0 { fail(NAME,ast); return; } selected = fields.start + i;
                }
                if pending { selected = -2; }
            }
            if selected >= 0 { metadata_map(ast,workspace.metadata_fields[selected].binding); }
            else if selected == -2 { metadata_map(ast,gs_binder::NodeColumn { node: ast, index: ast, rule: gs_binder::INPUT_VARIABLE }); }
            else { metadata_scalar(ast,lexical,meter,context,Poll); }
            edge = syntax.edges[edge].next;
        }
    }

    recursive fn metadata_query<C,Poll>(ast: i64, parent: i64, meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        if ast < 0 || !charge(meter,context,Poll) { return gs_relational::Span {}; }
        if workspace.depth >= options.scalar.nesting { fail(LIMIT,ast); return gs_relational::Span {}; }
        workspace.depth += 1; let lexical = metadata_scope(parent); let with = clause(ast,gs_parser::WITH_CLAUSE);
        if lexical < 0 { workspace.depth -= 1; return gs_relational::Span {}; }
        if with >= 0 {
            let recursive_clause = syntax.nodes[with].flags != 0; let first = workspace.metadata_ctes.len; var edge = syntax.nodes[with].first;
            while edge >= 0 {
                if !charge(meter,context,Poll) { break; } let declaration = syntax.edges[edge].child;
                let spelling = name(child(declaration,0),meter,context,Poll);
                for entry in workspace.metadata_ctes {
                    if !charge(meter,context,Poll) { break; }
                    if entry.scope == lexical && same(entry.name,spelling) { fail(NAME,declaration); break; }
                }
                let index = append(workspace.metadata_ctes,74,MetadataCte { scope: lexical, ast: declaration,
                    name: spelling, recursive_clause: recursive_clause });
                if index < 0 { workspace.depth -= 1; return gs_relational::Span {}; }
                if !recursive_clause { metadata_cte(index,meter,context,Poll); } edge = syntax.edges[edge].next;
            }
            let end = workspace.metadata_ctes.len;
            if recursive_clause { for i in first..end { if workspace.metadata_ctes[i].scope == lexical { metadata_cte(i,meter,context,Poll); } } }
        }
        var body = child(ast,0); if body == with { body = child(ast,1); } let order = clause(ast,gs_parser::ORDER_BY);
        let output = metadata_term(body,lexical,if syntax.nodes[body].kind == gs_parser::SELECT { order } else { -1 },meter,context,Poll);
        if order >= 0 && syntax.nodes[body].kind != gs_parser::SELECT { metadata_order(order,metadata_scope(-1),output,meter,context,Poll); }
        let limit = clause(ast,gs_parser::LIMIT_CLAUSE); if limit >= 0 { metadata_scalar(limit,metadata_scope(-1),meter,context,Poll); }
        workspace.depth -= 1; return output;
    }

    fn metadata<C,Poll>(meter: gs_work::Meter&, context: C&) {
        var providers = false;
        for ast in syntax.nodes.len {
            if !charge(meter,context,Poll) { return; }
            if syntax.nodes[ast].kind == gs_parser::TABLE && clause(ast,gs_parser::LIST) >= 0 { providers = true; break; }
        }
        if !providers { return; }
        for ast in syntax.nodes.len {
            if !charge(meter,context,Poll) { return; } append(workspace.metadata_nodes,75,MetadataNode {});
        }
        for i in workspace.inference_mappings.len {
            if !charge(meter,context,Poll) { return; } workspace.metadata_nodes[workspace.inference_mappings[i].node].mapping = i;
        }
        var defaults = false; var passes: i64 = 0;
        loop {
            workspace.changed = false; workspace.metadata_fields.clear(); workspace.metadata_scopes.clear();
            workspace.metadata_ctes.clear(); workspace.metadata_requests.clear();
            if scalar_only {
                let start = workspace.metadata_fields.len;
                for i in input_fields.count {
                    if !charge(meter,context,Poll) { return; } let field = plan.fields[plan.ids[input_fields.start + i]];
                    append(workspace.metadata_fields,72,MetadataField { name: field.name, qualifier: field.qualifier,
                        binding: gs_binder::NodeColumn { node: -1, index: -1, descriptor: field.descriptor },
                        object: field.object_id, column: field.column_id, visible: field.visible });
                }
                let lexical = metadata_scope(-1,metadata_span(start));
                for request in requests { metadata_scalar(request.node,lexical,meter,context,Poll); append(workspace.metadata_requests,76,request); }
                if source_query >= 0 {
                    let output = metadata_query(source_query,lexical,meter,context,Poll); var open = false;
                    for i in output.count { if workspace.metadata_fields[output.start + i].open { open = true; } }
                    if !open && source_targets.count != 0 {
                        if output.count != source_targets.count { fail(TYPE,source_query); return; }
                        for i in output.count {
                            let binding = workspace.metadata_fields[output.start + i].binding;
                            if binding.rule == gs_binder::INPUT_SAME && binding.argument >= 0 {
                                let target = plan.fields[plan.ids[source_targets.start + i]].descriptor;
                                append(workspace.metadata_requests,76,gs_binder::Request { node: binding.argument, context: target, assignment: true });
                            }
                        }
                    }
                }
            } else { metadata_query(syntax.statement,-1,meter,context,Poll); }
            if workspace.diagnostic.status != 0 { return; }
            workspace.discovery_requests.clear();
            for request in workspace.inference_requests { if !charge(meter,context,Poll) { return; } append(workspace.discovery_requests,50,request); }
            for request in workspace.metadata_requests { if !charge(meter,context,Poll) { return; } append(workspace.discovery_requests,50,request); }
            if !binder_scratch(workspace.discovery_requests.len,meter,context,Poll) { return; }
            let columns: gs_binder::ColumnBinding[0] = [];
            let result = if defaults {
                gs_binder::constrain_metered(workspace.source,syntax,workspace.discovery_requests,columns,
                    workspace.inference_mappings,scalar_plan,options.scalar,meter,context,Poll)
            } else {
                gs_binder::constrain_hard_metered(workspace.source,syntax,workspace.discovery_requests,columns,
                    workspace.inference_mappings,scalar_plan,options.scalar,meter,context,Poll)
            };
            if result.status != 0 { workspace.diagnostic = result; return; }
            for i in workspace.learned.len {
                if !charge(meter,context,Poll) { return; } let descriptor = scalar_plan.bound[i].descriptor;
                if !gs_cast::identical(descriptor,workspace.learned[i]) { workspace.changed = true; workspace.learned[i] = descriptor; }
            }
            if !workspace.changed {
                if defaults {
                    for ast in workspace.metadata_nodes.len {
                        if !charge(meter,context,Poll) { return; }
                        if syntax.nodes[ast].kind == gs_parser::TABLE && clause(ast,gs_parser::LIST) >= 0 &&
                           workspace.metadata_nodes[ast].selected < 0 {
                            choose_host(child(ast,0),clause(ast,gs_parser::LIST),true,meter,context,Poll); return;
                        }
                    }
                    return;
                }
                defaults = true;
            }
            passes += 1; if passes > syntax.nodes.len * 2 + 2 { fail(LIMIT,-1); return; }
        }
    }

    fn children<C,Poll>(ast: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        if ast < 0 { return 0; } var count: i64 = 0; var edge = syntax.nodes[ast].first;
        while edge >= 0 { if !charge(meter,context,Poll) { return 0; } count += 1; edge = syntax.edges[edge].next; } return count;
    }

    fn allocate<C,Poll>(count: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        let start = workspace.scratch.len;
        for i in count { if !charge(meter,context,Poll) { return start; } append(workspace.scratch,24,-1); } return start;
    }

    fn select_count<C,Poll>(items: i64, lexical: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        var result: i64 = 0; var edge = syntax.nodes[items].first;
        while edge >= 0 {
            let item = syntax.edges[edge].child; let selected = child(item,0); let second = child(item,1);
            let star = syntax.nodes[selected].kind == gs_parser::STAR;
            let qualified = second >= 0 && syntax.nodes[second].kind == gs_parser::STAR;
            if star || qualified {
                let qualifier = if qualified { name(selected,meter,context,Poll) } else { gs_relational::Span {} };
                let fields = if qualified { star_fields(lexical,qualifier,item,meter,context,Poll) } else { workspace.scopes[lexical].fields };
                for i in fields.count {
                    if !charge(meter,context,Poll) { return 0; }
                    let id = plan.ids[fields.start + i];
                    if qualified || plan.fields[id].visible { result += 1; }
                }
            } else { result += 1; }
            edge = syntax.edges[edge].next;
        }
        return result;
    }

    fn token<C,Poll>(spelling: const u8[:], kind: i32, meter: gs_work::Meter&, context: C&) -> i64 {
        let start = workspace.source.len;
        for byte in spelling { if !charge(meter,context,Poll) { return -1; } append(workspace.source,18,byte); }
        return append(syntax.tokens,19,gs_lexer::Token { kind: kind, decoded_bytes: spelling.len as i32, start: start, end: workspace.source.len });
    }

    fn coalesce<C,Poll>(left: i64, right: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        let principal = token("coalesce",gs_lexer::IDENTIFIER,meter,context,Poll);
        let function = synthetic(gs_parser::NAME,principal); let result = synthetic(gs_parser::CALL,principal,function,left); attach(result,right); return result;
    }

    fn decimal_cast<C,Poll>(argument: i64, descriptor: gs_value::Type, meter: gs_work::Meter&, context: C&) -> i64 {
        let decimal = token("decimal",gs_lexer::IDENTIFIER,meter,context,Poll);
        let type_node = synthetic(gs_parser::TYPE_NAME,decimal);
        let parts: u8[2] = [descriptor.precision,descriptor.scale];
        for part in parts {
            var digits: u8[2] = [0;2]; var count: i64 = 1;
            if part >= 10 { digits[0] = '0' + part / 10; digits[1] = '0' + part % 10; count = 2; } else { digits[0] = '0' + part; }
            let number = token(digits[..count],gs_lexer::INTEGER,meter,context,Poll);
            attach(type_node,synthetic(gs_parser::LITERAL,number));
        }
        let cast_token = token("cast",gs_lexer::IDENTIFIER,meter,context,Poll);
        return synthetic(gs_parser::CAST_EXPR,cast_token,argument,type_node);
    }

    fn materialize_using<C,Poll>(meter: gs_work::Meter&, context: C&) {
        // The shared solver determines the exact common descriptor first. Explicit
        // casts then make the ordinary, strict COALESCE executable without adding a
        // persisted opcode or implementing a second parameter/type inference pass.
        for merge in workspace.using_merges {
            if !charge(meter,context,Poll) { return; }
            let descriptor = scalar_plan.bound[merge.derived].descriptor;
            var left = merge.left; var right = merge.right;
            if !gs_cast::identical(scalar_plan.bound[left].descriptor,descriptor) { left = decimal_cast(left,descriptor,meter,context,Poll); }
            if !gs_cast::identical(scalar_plan.bound[right].descriptor,descriptor) { right = decimal_cast(right,descriptor,meter,context,Poll); }
            let expression_ast = coalesce(left,right,meter,context,Poll);
            if workspace.diagnostic.status != 0 { return; }
            for i in workspace.requests.len {
                if workspace.requests[i].expression == merge.expression {
                    workspace.requests[i].scalar.node = expression_ast;
                    workspace.requests[i].scalar.context = descriptor;
                    append(workspace.scalar_requests,10,workspace.requests[i].scalar); break;
                }
            }
            workspace.origins[merge.output].node = expression_ast;
        }
    }

    fn bind_all<C,Poll>(meter: gs_work::Meter&, context: C&) {
        // Register every allocated operand, including pruned fields, before binding.
        // This also closes holes in the scalar binder's statement-wide input table.
        let fields = plan.fields.len;
        for i in fields {
            if !charge(meter,context,Poll) { return; }
            let reference = input(i,0,-1);
            append(workspace.scalar_requests,10,gs_binder::Request { node: reference });
        }
        let primary_count = workspace.requests.len;
        for request in workspace.requests { append(workspace.scalar_requests,10,request.scalar); }
        if !binder_scratch(workspace.scalar_requests.len,meter,context,Poll) { return; }
        let columns: gs_binder::ColumnBinding[0] = [];
        if workspace.diagnostic.status != 0 { return; }
        let result = gs_binder::bind_metered(workspace.source,syntax,workspace.scalar_requests,columns,
            workspace.mappings,scalar_plan,options.scalar,meter,context,Poll);
        if result.status != 0 { workspace.diagnostic = result; return; }
        if workspace.using_merges.len != 0 {
            materialize_using(meter,context,Poll);
            if workspace.diagnostic.status != 0 || !binder_scratch(workspace.scalar_requests.len,meter,context,Poll) { return; }
            let expanded = gs_binder::bind_metered(workspace.source,syntax,workspace.scalar_requests,columns,
                workspace.mappings,scalar_plan,options.scalar,meter,context,Poll);
            if expanded.status != 0 { workspace.diagnostic = expanded; return; }
        }
        for i in workspace.mappings.len {
            let mapping = workspace.mappings[i]; plan.operands[mapping.index].descriptor = scalar_plan.bound[mapping.node].descriptor;
            plan.operands[mapping.index].effects = scalar_plan.bound[mapping.node].effects;
        }
        for i in plan.fields.len {
            let item = plan.fields[i]; plan.fields[i].descriptor = plan.operands[item.operand].descriptor;
        }
        for i in plan.aggregates.len { plan.aggregates[i].descriptor = plan.fields[plan.aggregates[i].output].descriptor; }
        for i in plan.window_calls.len { plan.window_calls[i].descriptor = plan.fields[plan.window_calls[i].output].descriptor; }
        for i in plan.subqueries.len {
            if plan.subqueries[i].kind == gs_relational::SCALAR_SUBQUERY {
                let root = plan.subqueries[i].root; let field_id = plan.ids[plan.nodes[root].fields.start];
                plan.subqueries[i].descriptor = plan.fields[field_id].descriptor;
            }
        }
        for join in plan.joins {
            for i in join.left_keys.count {
                let left = plan.fields[plan.ids[join.left_keys.start + i]].descriptor;
                let right = plan.fields[plan.ids[join.right_keys.start + i]].descriptor;
                if !gs_binder::comparable(left,right) { fail(TYPE,-1); return; }
            }
        }
        for i in workspace.window_ids.len / 3 {
            let expression_id = workspace.window_ids[3 * i]; let ast = requested_ast(workspace,expression_id);
            let start = workspace.window_ids[3 * i + 1]; let count = workspace.window_ids[3 * i + 2]; var selected: i64 = -1;
            for j in count {
                let id = plan.ids[start + j];
                if equivalent(ast,workspace.origins[id].node,meter,context,Poll) { selected = id; break; }
            }
            if selected < 0 { fail(TYPE,ast); return; }
            // The sort consumes the existing selected value, never re-evaluates an
            // identical volatile output expression under a second spelling.
            for k in plan.order_terms.len {
                let order_ast = requested_ast(workspace,plan.order_terms[k].expression);
                if order_ast < 0 { continue; }
                for mapping in workspace.mappings {
                    if mapping.node != order_ast || plan.operands[mapping.index].kind != gs_relational::COLUMN_INPUT { continue; }
                    let id = plan.operands[mapping.index].source;
                    if workspace.origins[id].node == ast {
                        scalar_plan.bound[order_ast].column = plan.fields[selected].operand;
                        scalar_plan.bound[order_ast].mapping = -1;
                    }
                }
            }
            discard_hidden_order(ast,meter,context,Poll);
        }
        for request in workspace.requests {
            if !request.grouped || request.scope < 0 { continue; }
            let block_id = workspace.scopes[request.scope].block_id;
            if block_id >= 0 && workspace.blocks[block_id].group >= 0 {
                group_expression(request.scalar.node,request.scope,workspace.blocks[block_id].group,meter,context,Poll);
            }
        }
        if primary_count != workspace.requests.len { fail(MISUSE,-1); }
    }

    fn local_field(lexical: i64, operand: i64) -> bool {
        let fields = workspace.scopes[lexical].fields;
        for i in fields.count { if plan.fields[plan.ids[fields.start + i]].operand == operand { return true; } }
        return false;
    }

    recursive fn group_expression<C,Poll>(ast: i64, lexical: i64, group: i64, meter: gs_work::Meter&, context: C&) {
        if ast < 0 || !charge(meter,context,Poll) { return; }
        let keys = plan.groups[group].keys; let fields = plan.groups[group].key_fields;
        for i in keys.count {
            let key_ast = requested_ast(workspace,plan.ids[keys.start + i]);
            if equivalent(ast,key_ast,meter,context,Poll) {
                let field_id = plan.ids[fields.start + i];
                scalar_plan.bound[ast].column = plan.fields[field_id].operand; scalar_plan.bound[ast].mapping = -1; return;
            }
        }
        let binding = scalar_plan.bound[ast];
        if binding.column >= 0 {
            let operand = plan.operands[binding.column];
            if operand.kind == gs_relational::AGGREGATE_INPUT || operand.kind == gs_relational::WINDOW_INPUT { return; }
            if operand.kind == gs_relational::COLUMN_INPUT {
                if local_field(lexical,binding.column) { fail(TYPE,ast); } return;
            }
            if operand.kind == gs_relational::HOST_INPUT {
                let call = plan.host_calls[operand.source];
                for i in call.arguments.count { group_expression(requested_ast(workspace,plan.ids[call.arguments.start + i]),lexical,group,meter,context,Poll); }
                return;
            }
            if operand.kind == gs_relational::SUBQUERY_INPUT {
                // Correlation is a lexical dependency even inside an otherwise
                // unrelated inner SELECT. Validate reached outer references only.
                let subquery = plan.subqueries[operand.source];
                group_expression(requested_ast(workspace,subquery.argument),lexical,group,meter,context,Poll);
                correlated_group(workspace.subquery_asts[operand.source],lexical,group,meter,context,Poll);
                return;
            }
        }
        var edge = syntax.nodes[ast].first;
        while edge >= 0 {
            let child_id = syntax.edges[edge].child;
            if syntax.nodes[child_id].kind != gs_parser::TYPE_NAME &&
               !(syntax.nodes[ast].kind == gs_parser::CALL && edge == syntax.nodes[ast].first) {
                group_expression(child_id,lexical,group,meter,context,Poll);
            }
            edge = syntax.edges[edge].next;
        }
    }

    recursive fn correlated_group<C,Poll>(ast: i64, lexical: i64, group: i64, meter: gs_work::Meter&, context: C&) {
        if ast < 0 || !charge(meter,context,Poll) { return; }
        let keys = plan.groups[group].keys; let fields = plan.groups[group].key_fields;
        for i in keys.count {
            if equivalent(ast,requested_ast(workspace,plan.ids[keys.start + i]),meter,context,Poll) {
                scalar_plan.bound[ast].column = plan.fields[plan.ids[fields.start + i]].operand;
                scalar_plan.bound[ast].mapping = -1; return;
            }
        }
        let binding = scalar_plan.bound[ast];
        if binding.column >= 0 && local_field(lexical,binding.column) { group_expression(ast,lexical,group,meter,context,Poll); return; }
        var edge = syntax.nodes[ast].first;
        while edge >= 0 { correlated_group(syntax.edges[edge].child,lexical,group,meter,context,Poll); edge = syntax.edges[edge].next; }
    }

    fn index_operator<C,Poll>(ast_id: i64, meter: gs_work::Meter&, context: C&) -> u16 {
        let ast = unwrapped(ast_id);
        if ast < 0 { return 0; } let token = syntax.tokens[syntax.nodes[ast].token];
        if token.kind == '=' { return gs_expression::EQUAL; }
        if token.kind == '<' { return gs_expression::LESS; }
        if token.kind == '>' { return gs_expression::GREATER; }
        if token.kind == gs_lexer::LESS_EQUAL { return gs_expression::LESS_EQUAL; }
        if token.kind == gs_lexer::GREATER_EQUAL { return gs_expression::GREATER_EQUAL; }
        if token.kind == gs_lexer::NOT_EQUAL { return gs_expression::NOT_EQUAL; }
        if token.kind == '+' { return gs_expression::ADD; }
        if token.kind == '-' { return if syntax.nodes[ast].kind == gs_parser::UNARY { gs_expression::NEGATE } else { gs_expression::SUBTRACT }; }
        if token.kind == '*' { return gs_expression::MULTIPLY; }
        if token.kind == '/' { return gs_expression::DIVIDE; }
        if token.kind == '%' { return gs_expression::REMAINDER; }
        if word(ast,"and",meter,context,Poll) { return gs_expression::BOOLEAN_AND; }
        if word(ast,"or",meter,context,Poll) { return gs_expression::BOOLEAN_OR; }
        if word(ast,"not",meter,context,Poll) { return gs_expression::BOOLEAN_NOT; }
        if word(ast,"is",meter,context,Poll) && syntax.nodes[ast].flags == 0 &&
           word(child(ast,1),"null",meter,context,Poll) { return gs_expression::IS_NULL; }
        return 0;
    }

    fn index_column(ast: i64, fields: gs_relational::Span, column: u64) -> bool {
        if ast < 0 { return false; } let operand = scalar_plan.bound[ast].column;
        if operand < 0 || plan.operands[operand].kind != gs_relational::COLUMN_INPUT { return false; }
        let id = plan.operands[operand].source;
        for i in fields.count { if plan.ids[fields.start + i] == id { return plan.fields[id].column_id == column; } }
        return false;
    }

    // Structural identity, never algebraic equivalence: an expression index
    // must use exactly the same typed operators, constants and stable columns.
    // https://www.sqlite.org/expridx.html . O(schema nodes * field lookup).
    recursive fn index_match<C,Poll>(ast_id: i64, encoded: const u8[:], nodes: const gs_schema_expression::Node[:],
        edges: const u32[:], schema_node: i64, fields: gs_relational::Span, depth: i64,
        meter: gs_work::Meter&, context: C&) -> bool {
        let ast = unwrapped(ast_id);
        if ast < 0 || depth >= options.scalar.nesting || !charge(meter,context,Poll) { return false; }
        let n = nodes[schema_node]; let bound = scalar_plan.bound[ast]; let item = syntax.nodes[ast];
        if !gs_cast::identical(n.descriptor,bound.descriptor) { return false; }
        let atom = encoded[n.atom..n.atom + n.atom_length];
        if n.opcode == gs_schema_expression::COLUMN {
            return gs_page::read_u16(atom,16) == 0 && index_column(ast,fields,gs_page::read_u64(atom,8)) &&
                plan.fields[plan.operands[bound.column].source].object_id == gs_page::read_u64(atom,0);
        }
        if n.opcode == gs_schema_expression::LITERAL {
            if item.kind != gs_parser::LITERAL && !(item.kind == gs_parser::UNARY && child(ast,0) >= 0 &&
                syntax.nodes[child(ast,0)].kind == gs_parser::LITERAL) { return false; }
            let a = literal(ast,meter,context,Poll); let b = gs_schema_expression::decode_default_metered(atom,meter,context,Poll);
            if a.status != 0 || b.status != 0 { fail(if a.status != 0 { a.status } else { b.status },ast); return false; }
            if a.value.is_null || b.value.is_null { return a.value.is_null && b.value.is_null; }
            let compared = gs_equivalence::compare(a.value,b.value); return compared.status == 0 && compared.order == 0;
        }
        var first: i64 = 0;
        if n.opcode == gs_schema_expression::BINARY || n.opcode == gs_schema_expression::UNARY {
            if gs_page::read_u16(atom,0) != index_operator(ast,meter,context,Poll) { return false; }
        } else if n.opcode == gs_schema_expression::CAST { if item.kind != gs_parser::CAST_EXPR { return false; } }
        else if n.opcode == gs_schema_expression::CALL {
            if item.kind != gs_parser::CALL || bound.function_id != gs_page::read_u16(atom,0) ||
               bound.immediate != gs_page::read_u64(atom,8) as! i64 { return false; }
            // Match the same VM argument shape used by schema lowering.
            // Some SQL arguments live in immediate (e.g. ROUND's scale),
            // while SUBSTRING's optional length is a third VM input.
            let third = child(ast,3);
            let op = gs_expression::Instruction { opcode: gs_expression::CALL, c: if third >= 0 { 0 } else { -1 },
                function_id: bound.function_id, immediate: bound.immediate };
            if gs_expression::arguments(op) != n.child_count { return false; }
            first = if bound.function_id == gs_expression::FN_EXTRACT { 2 } else { 1 };
        } else if n.opcode == gs_schema_expression::COALESCE || n.opcode == gs_schema_expression::NULLIF {
            if item.kind != gs_parser::CALL || !identifier(child(ast,0),
                if n.opcode == gs_schema_expression::COALESCE { "coalesce" } else { "nullif" },meter,context,Poll) { return false; }
            if children(ast,meter,context,Poll) != n.child_count + 1 { return false; } first = 1;
        } else if n.opcode == gs_schema_expression::CASE {
            if item.kind != gs_parser::CASE_EXPR { return false; }
            var edge = item.first; var position: i64 = 0;
            while edge >= 0 {
                let branch = syntax.edges[edge].child;
                if syntax.nodes[branch].kind != gs_parser::WHEN_EXPR { return false; }
                let count = if syntax.nodes[branch].flags == 1 { 1 } else { 2 };
                if count > n.child_count - position { return false; }
                for i in count {
                    if !index_match(child(branch,i),encoded,nodes,edges,edges[n.children + position] as i64,
                        fields,depth + 1,meter,context,Poll) { return false; } position += 1;
                }
                edge = syntax.edges[edge].next;
            }
            return position == n.child_count;
        } else { return false; }
        for i in n.child_count {
            if !index_match(child(ast,i + first),encoded,nodes,edges,edges[n.children + i] as i64,fields,depth + 1,meter,context,Poll) { return false; }
        }
        return true;
    }

    fn index_expression<C,Poll>(ast: i64, encoded: const u8[:], fields: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> bool {
        if !reserve_scratch(524288,78) { return false; }
        var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096];
        var edges: u32[4096] = [0;4096];
        let decoded = gs_schema_expression::decode_metered(encoded,nodes,edges,meter,context,Poll);
        if decoded.status != 0 { fail(decoded.status,ast); return false; }
        return index_match(ast,encoded,nodes[..decoded.nodes],edges[..decoded.edges],decoded.nodes - 1,fields,0,meter,context,Poll);
    }

    fn index_bound_implies(query: u16, target: u16, order: i32) -> bool {
        if target == gs_expression::EQUAL { return query == gs_expression::EQUAL && order == 0; }
        if target == gs_expression::LESS {
            return (query == gs_expression::EQUAL && order < 0) || (query == gs_expression::LESS && order <= 0) ||
                (query == gs_expression::LESS_EQUAL && order < 0);
        }
        if target == gs_expression::LESS_EQUAL {
            return (query == gs_expression::EQUAL || query == gs_expression::LESS || query == gs_expression::LESS_EQUAL) && order <= 0;
        }
        if target == gs_expression::GREATER {
            return (query == gs_expression::EQUAL && order > 0) || (query == gs_expression::GREATER && order >= 0) ||
                (query == gs_expression::GREATER_EQUAL && order > 0);
        }
        if target == gs_expression::GREATER_EQUAL {
            return (query == gs_expression::EQUAL || query == gs_expression::GREATER || query == gs_expression::GREATER_EQUAL) && order >= 0;
        }
        if target == gs_expression::NOT_EQUAL {
            return (query == gs_expression::EQUAL && order != 0) ||
                ((query == gs_expression::GREATER || query == gs_expression::GREATER_EQUAL) && order > 0) ||
                ((query == gs_expression::LESS || query == gs_expression::LESS_EQUAL) && order < 0) ||
                ((query == gs_expression::GREATER || query == gs_expression::LESS) && order == 0);
        }
        return false;
    }

    fn positive_between<C,Poll>(predicate: i64, operation: u16, meter: gs_work::Meter&, context: C&) -> bool {
        return operation == 0 && syntax.nodes[predicate].kind == gs_parser::BINARY &&
            syntax.nodes[predicate].flags == 0 && word(predicate,"between",meter,context,Poll);
    }

    // The two necessary bounds of BETWEEN are planner facts only: keep the
    // original scalar operation and its single evaluation of the left side.
    // https://sqlite.org/optoverview.html#the_between_optimization
    fn comparison_side(predicate: i64, operation: u16, between: bool, side: i64) -> i64, i64, u16 {
        if between {
            return child(predicate,0),child(predicate,side + 1),
                if side == 0 { gs_expression::GREATER_EQUAL } else { gs_expression::LESS_EQUAL };
        }
        return child(predicate,side),child(predicate,1 - side),
            if side == 0 { operation } else { gs_query_index::reverse(operation) };
    }

    // Three-valued proof: only TRUE query rows matter. Exact typed literal
    // endpoints preserve inclusivity. Parameters never prove fixed endpoints;
    // strict comparisons (even with parameters) do prove key IS NOT NULL.
    // Each schema conjunct must be proved; OR, casts and arithmetic are never
    // rewritten. Worst-case O(query conjuncts * filter nodes * matched nodes).
    recursive fn index_prove<C,Poll>(predicate_id: i64, encoded: const u8[:], nodes: const gs_schema_expression::Node[:],
        edges: const u32[:], target: i64, fields: gs_relational::Span, depth: i64,
        meter: gs_work::Meter&, context: C&) -> bool {
        let predicate = unwrapped(predicate_id);
        if predicate < 0 || depth >= options.scalar.nesting || !charge(meter,context,Poll) { return false; }
        if index_match(predicate,encoded,nodes,edges,target,fields,0,meter,context,Poll) { return true; }
        let n = nodes[target]; let atom = encoded[n.atom..n.atom + n.atom_length];
        if n.opcode == gs_schema_expression::BINARY && gs_page::read_u16(atom,0) == gs_expression::BOOLEAN_AND {
            return index_prove(predicate,encoded,nodes,edges,edges[n.children] as i64,fields,depth + 1,meter,context,Poll) &&
                index_prove(predicate,encoded,nodes,edges,edges[n.children + 1] as i64,fields,depth + 1,meter,context,Poll);
        }
        let operation = index_operator(predicate,meter,context,Poll);
        if operation == gs_expression::BOOLEAN_AND {
            return index_prove(child(predicate,0),encoded,nodes,edges,target,fields,depth + 1,meter,context,Poll) ||
                index_prove(child(predicate,1),encoded,nodes,edges,target,fields,depth + 1,meter,context,Poll);
        }
        let between = positive_between(predicate,operation,meter,context,Poll);
        if !between && (operation < gs_expression::EQUAL || operation > gs_expression::GREATER_EQUAL) { return false; }
        var key: i64 = -1; var endpoint: i64 = -1; var target_operation: u16 = 0; var nonnull = false;
        if n.opcode == gs_schema_expression::UNARY && gs_page::read_u16(atom,0) == gs_expression::BOOLEAN_NOT {
            let test = nodes[edges[n.children]];
            if test.opcode != gs_schema_expression::UNARY ||
               gs_page::read_u16(encoded,test.atom) != gs_expression::IS_NULL { return false; }
            key = edges[test.children] as i64; nonnull = true;
        } else if n.opcode == gs_schema_expression::BINARY {
            target_operation = gs_page::read_u16(atom,0);
            if target_operation < gs_expression::EQUAL || target_operation > gs_expression::GREATER_EQUAL { return false; }
            key = edges[n.children] as i64; endpoint = edges[n.children + 1] as i64;
            if nodes[endpoint].opcode != gs_schema_expression::LITERAL {
                if nodes[key].opcode != gs_schema_expression::LITERAL { return false; }
                let swap = key; key = endpoint; endpoint = swap; target_operation = gs_query_index::reverse(target_operation);
            }
        } else { return false; }
        for side in 2 {
            let query_key, argument, op = comparison_side(predicate,operation,between,side);
            let query_endpoint = unwrapped(argument);
            if !index_match(query_key,encoded,nodes,edges,key,fields,0,meter,context,Poll) { continue; }
            if nonnull { return true; }
            if query_endpoint < 0 { continue; } let kind = syntax.nodes[query_endpoint].kind;
            if kind != gs_parser::LITERAL && !(kind == gs_parser::UNARY && child(query_endpoint,0) >= 0 &&
                syntax.nodes[child(query_endpoint,0)].kind == gs_parser::LITERAL) { continue; }
            let expected = nodes[endpoint];
            let a = literal(query_endpoint,meter,context,Poll);
            let b = gs_schema_expression::decode_default_metered(encoded[expected.atom..expected.atom + expected.atom_length],meter,context,Poll);
            if a.status != 0 || b.status != 0 { fail(if a.status != 0 { a.status } else { b.status },predicate); return false; }
            if a.value.is_null || b.value.is_null || !gs_cast::identical(a.value.descriptor,b.value.descriptor) { continue; }
            let comparison = gs_equivalence::compare(a.value,b.value);
            if comparison.status == 0 && index_bound_implies(op,target_operation,comparison.order) { return true; }
        }
        return false;
    }

    fn index_implies<C,Poll>(predicate: i64, encoded: const u8[:], fields: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> bool {
        if !reserve_scratch(524288,78) { return false; }
        var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4096] = [0;4096];
        let decoded = gs_schema_expression::decode_metered(encoded,nodes,edges,meter,context,Poll);
        if decoded.status != 0 { fail(decoded.status,predicate); return false; }
        return index_prove(predicate,encoded,nodes[..decoded.nodes],edges[..decoded.edges],decoded.nodes - 1,fields,0,meter,context,Poll);
    }

    recursive fn index_argument<C,Poll>(ast: i64, outer: gs_relational::Span, depth: i64,
        meter: gs_work::Meter&, context: C&) -> bool {
        if ast < 0 || depth >= options.scalar.nesting || !charge(meter,context,Poll) { return false; }
        let bound = scalar_plan.bound[ast];
        // Never hoist fallible/volatile computations or hidden subqueries.
        if bound.effects.volatility == gs_binder::VOLATILE || bound.effects.external_effects || bound.effects.may_error { return false; }
        if bound.column >= 0 {
            if plan.operands[bound.column].kind != gs_relational::COLUMN_INPUT { return false; }
            let id = plan.operands[bound.column].source;
            for i in outer.count { if plan.ids[outer.start + i] == id { return true; } }
            return false;
        }
        let kind = syntax.nodes[ast].kind;
        if kind == gs_parser::LITERAL || kind == gs_parser::PARAMETER { return true; }
        var edge = syntax.nodes[ast].first;
        while edge >= 0 {
            if !index_argument(syntax.edges[edge].child,outer,depth + 1,meter,context,Poll) { return false; }
            edge = syntax.edges[edge].next;
        }
        return kind == gs_parser::UNARY;
    }

    recursive fn index_constraint<C,Poll>(predicate_id: i64, term: const u8[:], fields: gs_relational::Span,
        outer: gs_relational::Span, equality: bool, lower: bool, meter: gs_work::Meter&, context: C&) -> i64, u16 {
        let predicate = unwrapped(predicate_id);
        if predicate < 0 || !charge(meter,context,Poll) { return -1,0; }
        let operation = index_operator(predicate,meter,context,Poll);
        if operation == gs_expression::BOOLEAN_AND {
            let found, op = index_constraint(child(predicate,0),term,fields,outer,equality,lower,meter,context,Poll);
            if found >= 0 { return found,op; }
            return index_constraint(child(predicate,1),term,fields,outer,equality,lower,meter,context,Poll);
        }
        let between = !equality && positive_between(predicate,operation,meter,context,Poll);
        if !between && operation != gs_expression::EQUAL && operation != gs_expression::IS_NULL &&
           operation != gs_expression::LESS && operation != gs_expression::LESS_EQUAL &&
           operation != gs_expression::GREATER && operation != gs_expression::GREATER_EQUAL { return -1,0; }
        for side in 2 {
            if operation == gs_expression::IS_NULL && side != 0 { continue; }
            let operand, argument, op = comparison_side(predicate,operation,between,side);
            let key = unwrapped(operand);
            if equality != (op == gs_expression::EQUAL || op == gs_expression::IS_NULL) { continue; }
            if !equality && lower != (op == gs_expression::GREATER || op == gs_expression::GREATER_EQUAL) { continue; }
            if term[0] == 0 {
                if !index_column(key,fields,gs_page::read_u64(term,16)) { continue; }
            } else if !index_expression(key,term[16..],fields,meter,context,Poll) { continue; }
            let descriptor, status = gs_value::decode_type(term[4..12]);
            if status != 0 { fail(status,predicate); return -1,0; }
            // Scalar inference intentionally leaves IS NULL's unused RHS
            // untyped. Materializing this physical argument supplies the
            // indexed key's exact contextual NULL type, without rebinding SQL.
            if op == gs_expression::IS_NULL && argument >= 0 {
                scalar_plan.bound[argument].descriptor = descriptor;
                scalar_plan.bound[argument].reached = true;
            }
            if argument < 0 || !gs_cast::identical(descriptor,scalar_plan.bound[argument].descriptor) ||
               !index_argument(argument,outer,0,meter,context,Poll) { continue; }
            return argument,op;
        }
        return -1,0;
    }

    // With no fresh census, monotonic row IDs bound current cardinality.
    // Deletes can make the bound greater than the actual row count.
    fn assigned_rows<C,Poll>(object: u64, meter: gs_work::Meter&, context: C&) -> f64 {
        let bytes = gs_catalog::lookup_id(schema,object);
        let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
        if record.status != 0 { fail(record.status,-1); return 0.0; }
        return (gs_page::read_u64(gs_catalog::data(bytes,record,101),0) - 1) as f64;
    }

    // Concrete access choice only: no rewrite framework. Residual FILTER/ON
    // remains intact, including NULL and expression-error semantics. Partial
    // implication uses typed conjunct identity, exact stronger endpoints and
    // strict-comparison non-null proofs (§24), informed by the rules at
    // https://www.sqlite.org/partialindex.html#queries_using_partial_indexes .
    fn find_index<C,Poll>(source: gs_relational::Source, fields: gs_relational::Span, predicate: i64, outer: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> IndexChoice {
        if predicate < 0 { return IndexChoice {}; }
        let effects = scalar_plan.bound[predicate].effects;
        if effects.volatility == gs_binder::VOLATILE || effects.external_effects { return IndexChoice {}; }
        let object = source.object_id; var best = IndexChoice { cost: 1.0e100 };
        var stored = gs_statistics::Stored {}; var estimated = false;
        var table_rows = 10000.0;
        for entry in schema.entries {
            if !charge(meter,context,Poll) { return IndexChoice {}; } if entry.kind != gs_catalog::INDEX { continue; }
            let bytes = schema.bytes[entry.offset..entry.offset + entry.length];
            let metadata = gs_query_catalog::record_view(bytes,meter,context,Poll);
            if metadata.status != 0 { fail(metadata.status,predicate); return IndexChoice {}; }
            let table = gs_catalog::data(bytes,metadata,110); if gs_page::read_u64(table,0) != object { continue; }
            let partial = gs_catalog::data(bytes,metadata,115);
            if partial.len != 0 && !index_implies(predicate,partial,fields,meter,context,Poll) { continue; }
            var candidate = source; candidate.index_id = entry.id;
            var arguments: i64[32] = [-1;32]; var equalities: i64 = 0;
            var has_null = false; var null_column: u64 = 0;
            let terms = gs_catalog::data(bytes,metadata,112); var cursor = gs_catalog::list(terms,32);
            for t in cursor.count {
                let span = gs_catalog::next(terms,cursor); let term = terms[span.offset..span.offset + span.length];
                let argument, operation = index_constraint(predicate,term,fields,outer,true,false,meter,context,Poll);
                if argument >= 0 {
                    if candidate.bound_count == 32 { break; }
                    let at = candidate.bound_count; arguments[at] = argument;
                    candidate.bounds[at] = gs_relational::IndexBound { t,at,operation }; candidate.bound_count += 1; equalities += 1;
                    if operation == gs_expression::IS_NULL {
                        has_null = true;
                        if t == 0 && term[0] == 0 { null_column = gs_page::read_u64(term,16); }
                    }
                } else {
                    for side in 2 {
                        let arg, op = index_constraint(predicate,term,fields,outer,false,side == 0,meter,context,Poll);
                        if arg >= 0 && candidate.bound_count < 32 {
                            let at = candidate.bound_count; arguments[at] = arg;
                            candidate.bounds[at] = gs_relational::IndexBound { t,at,op }; candidate.bound_count += 1;
                        }
                    }
                    break;
                }
            }
            if candidate.bound_count == 0 { continue; }
            var estimate = 0.0; var measured = false;
            if !estimated {
                stored = gs_query_catalog::table_statistics(schema,object,meter,context,Poll); estimated = true;
                if stored.status != 0 { fail(stored.status,predicate); return IndexChoice {}; }
                if !stored.summary.absent {
                    table_rows = if stored.summary.stale { assigned_rows(object,meter,context,Poll) } else { stored.summary.total_rows as f64 };
                    if workspace.diagnostic.status != 0 { return IndexChoice {}; }
                }
            }
            let unique = gs_catalog::data(bytes,metadata,113);
            // UNIQUE permits duplicate NULL keys. Only strict full-key
            // equality proves at most one successful probe.
            let at_most_one = equalities == cursor.count && !has_null && gs_page::read_u32(unique,0) == 1;
            if at_most_one {
                estimate = min(1.0,table_rows); measured = true;
            } else if !stored.summary.absent && !stored.summary.stale && equalities > 0 {
                if equalities == 1 && null_column != 0 {
                    let column = gs_statistics::stored_column(stored,null_column,meter,context,Poll);
                    if column.status == 0 {
                        estimate = table_rows * column.column.null_fraction; measured = true;
                    } else if column.status != gs_catalog::NOT_FOUND { fail(column.status,predicate); return IndexChoice {}; }
                } else {
                    let prefix = gs_statistics::stored_prefix(stored,entry.id,equalities as u32,meter,context,Poll);
                    if prefix.status == 0 { estimate = prefix.prefix.average_matching_rows; measured = true; }
                    else if prefix.status != gs_catalog::NOT_FOUND { fail(prefix.status,predicate); return IndexChoice {}; }
                }
            }
            if !measured {
                estimate = if stored.summary.absent { 1000.0 } else { table_rows };
                for e in equalities { estimate /= 10.0; }
            }
            if candidate.bound_count > equalities { estimate /= 3.0; }
            // Include random row-ID lookup cost; small/unselective stored
            // estimates can legitimately favor a table scan.
            let cost = 3.0 + estimate * 2.0;
            if cost >= best.cost || cost >= table_rows { continue; }
            candidate.estimated_rows = ceil(estimate) as u64;
            best = IndexChoice { candidate,arguments,cost,table_rows,at_most_one && partial.len == 0 };
        }
        return best;
    }

    fn index_arguments(choice: IndexChoice) -> gs_relational::Source {
        var source = choice.source;
        let start = plan.ids.len;
        for a in source.bound_count {
            let ast = choice.bounds[a];
            append(plan.ids,17,request(ast,-1,scalar_plan.bound[ast].descriptor));
        }
        source.arguments = ids(start); return source;
    }

    fn choose_index<C,Poll>(scan: i64, predicate: i64, outer: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> bool {
        if scan < 0 || plan.nodes[scan].kind != gs_relational::SCAN { return false; }
        let item = plan.nodes[scan]; let choice = find_index(plan.sources[item.spec],item.fields,predicate,outer,meter,context,Poll);
        if choice.source.index_id == 0 { return false; }
        plan.sources[item.spec] = index_arguments(choice);
        plan.nodes[scan].estimated_rows = choice.source.estimated_rows;
        return true;
    }

    // A TRUE OR has at least one TRUE arm. Only enumerate when every arm
    // has a necessary index interval and skipped residuals cannot error or
    // have observable effects. UNION ALL carries only hidden row identities;
    // one ordinary DISTINCT removes overlaps before any table row is fetched.
    // https://sqlite.org/optoverview.html#or_optimizations
    fn choose_index_union<C,Poll>(scan: i64, predicate: i64, meter: gs_work::Meter&, context: C&) {
        let root = unwrapped(predicate);
        if root < 0 || index_operator(root,meter,context,Poll) != gs_expression::BOOLEAN_OR { return; }
        let effects = scalar_plan.bound[predicate].effects;
        if effects.may_error || effects.external_effects || effects.volatility == gs_binder::VOLATILE { return; }
        var arms: i64[MAX_OR_BRANCHES] = [-1;MAX_OR_BRANCHES]; arms[0] = root;
        var count: i64 = 1; var at: i64 = 0;
        while at < count {
            if !charge(meter,context,Poll) { return; }
            let arm = unwrapped(arms[at]);
            if arm >= 0 && index_operator(arm,meter,context,Poll) == gs_expression::BOOLEAN_OR {
                if count == MAX_OR_BRANCHES { return; }
                arms[at] = child(arm,0); arms[count] = child(arm,1); count += 1;
            } else { at += 1; }
        }
        let item = plan.nodes[scan]; let original = plan.sources[item.spec];
        var choices: IndexChoice[MAX_OR_BRANCHES] = [IndexChoice {};MAX_OR_BRANCHES];
        var cost = 0.0; var estimate: u64 = 0;
        for i in count {
            let choice = find_index(original,item.fields,arms[i],gs_relational::Span {},meter,context,Poll);
            if choice.source.index_id == 0 { return; }
            // Candidate cost includes table lookup. Add per-entry presence
            // accounting without assuming overlap can reduce the cost.
            cost += choice.cost + choice.source.estimated_rows as f64;
            if cost >= choice.table_rows { return; }
            estimate += choice.source.estimated_rows; choices[i] = choice;
        }
        if workspace.diagnostic.status != 0 { return; }
        let row_id = field(gs_relational::Field { descriptor: gs_value::Type {}, nullable: false, visible: false });
        let start = plan.ids.len; append(plan.ids,17,row_id); let schema_fields = ids(start);
        for i in count {
            var branch = index_arguments(choices[i]); branch.fields = schema_fields; branch.row_identity = row_id;
            let spec = append(plan.sources,23,branch);
            arms[i] = node(gs_relational::Node { kind: gs_relational::SCAN, spec: spec, fields: schema_fields, estimated_rows: branch.estimated_rows });
        }
        let operation = append(plan.sets,31,gs_relational::SetOperation { kind: gs_relational::UNION_ALL });
        while count > 1 {
            var out: i64 = 0; var i: i64 = 0;
            while i < count {
                let left = arms[i]; var merged = left;
                if i + 1 < count {
                    let right = arms[i + 1];
                    if left < 0 || right < 0 { return; }
                    merged = node(gs_relational::Node { kind: gs_relational::SET, left: left, right: right, spec: operation,
                        fields: schema_fields, estimated_rows: plan.nodes[left].estimated_rows + plan.nodes[right].estimated_rows });
                }
                arms[out] = merged; i += 2; out += 1;
            }
            count = out;
        }
        let unique = node(gs_relational::Node { kind: gs_relational::DISTINCT, left: arms[0], fields: schema_fields, estimated_rows: estimate });
        var lookup = original; lookup.row_identity = row_id; lookup.estimated_rows = 1;
        let spec = append(plan.sources,23,lookup);
        let single = node(gs_relational::Node { kind: gs_relational::SCAN, spec: spec, fields: item.fields, estimated_rows: 1 });
        plan.nodes[scan] = gs_relational::Node { kind: gs_relational::INDEX_UNION, spec: item.spec,
            left: unique, right: single, fields: item.fields, estimated_rows: estimate };
    }

    fn bound_column(ast: i64) -> i64 {
        let id = unwrapped(ast); if id < 0 { return -1; }
        let operand = scalar_plan.bound[id].column;
        return if operand >= 0 && plan.operands[operand].kind == gs_relational::COLUMN_INPUT { plan.operands[operand].source } else { -1 };
    }

    fn join_field<C,Poll>(fields: gs_relational::Span, field: i64, meter: gs_work::Meter&, context: C&) -> bool {
        for i in fields.count {
            if !charge(meter,context,Poll) { return false; }
            if plan.ids[fields.start + i] == field { return true; }
        }
        return false;
    }

    // Each extracted equality is necessary for an ON result of TRUE.
    // Never skip a fallible or observable conjunct, including UNKNOWN AND x.
    // Do not distribute OR or turn casts into raw column comparisons.
    recursive fn equality_keys<C,Poll>(ast: i64, left: gs_relational::Span, right: gs_relational::Span,
        keys: JoinKeys&, meter: gs_work::Meter&, context: C&) {
        let id = unwrapped(ast);
        if id < 0 || keys.count == MAX_HASH_KEYS || !charge(meter,context,Poll) { keys.exact = false; return; }
        let op = index_operator(id,meter,context,Poll);
        if op == gs_expression::BOOLEAN_AND {
            equality_keys(child(id,0),left,right,keys,meter,context,Poll);
            equality_keys(child(id,1),left,right,keys,meter,context,Poll);
        } else if op == gs_expression::EQUAL {
            let a = bound_column(child(id,0)); let b = bound_column(child(id,1));
            if a < 0 || b < 0 || !gs_equivalence::compatible(plan.fields[a].descriptor,plan.fields[b].descriptor) { keys.exact = false; return; }
            var l = a; var r = b;
            if !join_field(left,l,meter,context,Poll) {
                l = b; r = a;
                if !join_field(left,l,meter,context,Poll) { keys.exact = false; return; }
            }
            if !join_field(right,r,meter,context,Poll) { keys.exact = false; return; }
            for i in keys.count { if keys.left[i] == l && keys.right[i] == r { return; } }
            keys.left[keys.count] = l; keys.right[keys.count] = r; keys.count += 1;
        } else {
            keys.exact = false;
        }
    }

    fn join_input_rows<C,Poll>(n: i64, meter: gs_work::Meter&, context: C&) -> f64 {
        let item = plan.nodes[n];
        if item.kind == gs_relational::UNIT { return 1.0; }
        if item.kind == gs_relational::VALUES { return plan.values[item.spec].rows as f64; }
        if item.estimated_rows != 0 { return item.estimated_rows as f64; }
        if item.kind != gs_relational::SCAN { return 10000.0; }
        let object = plan.sources[item.spec].object_id;
        let stored = gs_query_catalog::table_statistics(schema,object,meter,context,Poll);
        if stored.status != 0 { fail(stored.status,-1); return 0.0; }
        if !stored.summary.absent && !stored.summary.stale { return stored.summary.total_rows as f64; }
        return assigned_rows(object,meter,context,Poll);
    }

    fn choose_join_access<C,Poll>(item: gs_relational::Node, meter: gs_work::Meter&, context: C&) {
        var join = plan.joins[item.spec]; if join.kind == gs_relational::CROSS { return; }
        let predicate = requested_ast(workspace,join.predicate);
        let left = plan.nodes[item.left]; let right = plan.nodes[item.right];
        var keys = JoinKeys {}; var indexed = IndexChoice {};
        if predicate >= 0 {
            let effects = scalar_plan.bound[predicate].effects;
            if effects.volatility == gs_binder::VOLATILE || effects.may_error || effects.external_effects { return; }
            equality_keys(predicate,left.fields,right.fields,keys,meter,context,Poll);
            if (join.kind == gs_relational::INNER || join.kind == gs_relational::LEFT) && right.kind == gs_relational::SCAN {
                indexed = find_index(plan.sources[right.spec],right.fields,predicate,left.fields,meter,context,Poll);
            }
        }
        let key_count = if predicate >= 0 { keys.count } else { join.left_keys.count };
        if (key_count == 0 && indexed.source.index_id == 0) || workspace.diagnostic.status != 0 { return; }
        let outer = join_input_rows(item.left,meter,context,Poll);
        let inner = join_input_rows(item.right,meter,context,Poll);
        if workspace.diagnostic.status != 0 { return; }
        // Compare operator work on a common relative scale. Repeated probes
        // pay index startup per outer row; a hash build/probe processes each
        // input once. Bag output work is common to all three alternatives.
        // https://www.postgresql.org/docs/18/using-explain.html
        let nested = inner + outer * inner;
        let hashed = if key_count == 0 { nested } else { 16.0 + (outer + inner) * (3.0 + key_count as f64) };
        if indexed.source.index_id != 0 && outer * indexed.cost < min(nested,hashed) {
            plan.sources[right.spec] = index_arguments(indexed);
            plan.nodes[item.right].estimated_rows = indexed.source.estimated_rows;
            plan.joins[item.spec].access_path = gs_relational::INDEXED;
        } else if hashed < nested {
            if predicate >= 0 {
                let first_left = plan.ids.len;
                for key in keys.left[..keys.count] { append(plan.ids,17,key); }
                join.left_keys = ids(first_left);
                let first_right = plan.ids.len;
                for key in keys.right[..keys.count] { append(plan.ids,17,key); }
                join.right_keys = ids(first_right);
                join.predicate_keys = true;
                join.keys_exact = keys.exact;
            } else {
                join.keys_exact = true;
            }
            join.access_path = gs_relational::HASH;
            plan.joins[item.spec] = join;
        }
    }

    recursive fn collect_conjuncts<C,Poll>(ast: i64, out: i64[:], count: i64&, meter: gs_work::Meter&, context: C&) {
        let id = unwrapped(ast);
        if id < 0 || count >= out.len || !charge(meter,context,Poll) { return; }
        if index_operator(id,meter,context,Poll) == gs_expression::BOOLEAN_AND {
            collect_conjuncts(child(id,0),out,count,meter,context,Poll);
            collect_conjuncts(child(id,1),out,count,meter,context,Poll);
        } else {
            out[count] = id; count += 1;
        }
    }

    recursive fn collect_column_fields<C,Poll>(ast: i64, out: i64[:], count: i64&, ok: bool&, meter: gs_work::Meter&, context: C&) {
        if ast < 0 || !ok || !charge(meter,context,Poll) { return; }
        let operand = scalar_plan.bound[ast].column;
        if operand >= 0 {
            if plan.operands[operand].kind != gs_relational::COLUMN_INPUT { ok = false; return; }
            let src = plan.operands[operand].source;
            for i in count { if out[i] == src { return; } }
            if count >= out.len { ok = false; return; }
            out[count] = src; count += 1;
            return;
        }
        var edge = syntax.nodes[ast].first;
        while edge >= 0 && ok {
            collect_column_fields(syntax.edges[edge].child,out,count,ok,meter,context,Poll);
            edge = syntax.edges[edge].next;
        }
    }

    recursive fn find_push_target<C,Poll>(n: i64, parent: i64, side: i32, referenced: const i64[:],
        target_scan: i64&, target_parent: i64&, target_side: i32&, meter: gs_work::Meter&, context: C&) {
        if n < 0 || target_scan >= 0 || !charge(meter,context,Poll) { return; }
        let item = plan.nodes[n];
        if item.kind == gs_relational::SCAN && plan.sources[item.spec].row_identity < 0 {
            for f in referenced {
                if !join_field(item.fields,f,meter,context,Poll) { return; }
            }
            target_scan = n; target_parent = parent; target_side = side;
            return;
        }
        if item.kind == gs_relational::JOIN {
            let jk = plan.joins[item.spec].kind;
            if jk == gs_relational::INNER || jk == gs_relational::LEFT {
                find_push_target(item.left,n,0,referenced,target_scan,target_parent,target_side,meter,context,Poll);
            }
            if jk == gs_relational::INNER {
                find_push_target(item.right,n,1,referenced,target_scan,target_parent,target_side,meter,context,Poll);
            }
        }
    }

    // Push pure, non-erroring single-relation WHERE conjuncts down across
    // INNER JOIN (and onto the preserved side of LEFT JOIN) so base scans
    // can exploit indexes and join search sees filtered cardinalities.
    fn push_filters<C,Poll>(meter: gs_work::Meter&, context: C&) {
        let count = plan.nodes.len;
        for f in count {
            if !charge(meter,context,Poll) { return; }
            let item = plan.nodes[f];
            if item.kind != gs_relational::FILTER || item.left < 0 || plan.nodes[item.left].kind != gs_relational::JOIN { continue; }
            let predicate = requested_ast(workspace,item.spec);
            if predicate < 0 { continue; }
            let effects = scalar_plan.bound[predicate].effects;
            if effects.volatility != gs_binder::IMMUTABLE || effects.external_effects || effects.may_error { continue; }
            var conjuncts: i64[32] = [-1;32]; var c_count: i64 = 0;
            collect_conjuncts(predicate,conjuncts,c_count,meter,context,Poll);
            if workspace.diagnostic.status != 0 || c_count == 0 { continue; }
            for ci in c_count {
                let c_ast = conjuncts[ci];
                var refs: i64[32] = [-1;32]; var r_count: i64 = 0; var ok = true;
                collect_column_fields(c_ast,refs,r_count,ok,meter,context,Poll);
                if workspace.diagnostic.status != 0 || !ok || r_count == 0 { continue; }
                var target_scan: i64 = -1; var target_parent: i64 = -1; var target_side: i32 = 0;
                find_push_target(item.left,f,0,refs[..r_count],target_scan,target_parent,target_side,meter,context,Poll);
                if workspace.diagnostic.status != 0 || target_scan < 0 || target_parent < 0 { continue; }
                var pushed_expr = item.spec;
                if c_count > 1 {
                    pushed_expr = append(plan.expressions,7,gs_relational::Expression {});
                    if pushed_expr < 0 { return; }
                    append(workspace.requests,8,Request {
                        scalar: gs_binder::Request { node: c_ast, context: gs_expression::boolean_type() },
                        expression: pushed_expr, scope: workspace.requests[item.spec].scope });
                    if workspace.diagnostic.status != 0 { return; }
                }
                let nf = node(gs_relational::Node { kind: gs_relational::FILTER, left: target_scan,
                    spec: pushed_expr, fields: plan.nodes[target_scan].fields });
                if nf < 0 { return; }
                if target_side == 0 { plan.nodes[target_parent].left = nf; }
                else { plan.nodes[target_parent].right = nf; }
            }
        }
    }

    fn access_paths<C,Poll>(meter: gs_work::Meter&, context: C&) {
        let count = plan.nodes.len;
        for n in count {
            if !charge(meter,context,Poll) { return; } let item = plan.nodes[n];
            if item.kind == gs_relational::FILTER && plan.nodes[item.left].kind == gs_relational::SCAN {
                let predicate = requested_ast(workspace,item.spec);
                if !choose_index(item.left,predicate,gs_relational::Span {},meter,context,Poll) {
                    choose_index_union(item.left,predicate,meter,context,Poll);
                }
                if plan.nodes[item.left].estimated_rows != 0 {
                    plan.nodes[n].estimated_rows = plan.nodes[item.left].estimated_rows;
                }
            }
        }
        for n in count {
            if !charge(meter,context,Poll) { return; } let item = plan.nodes[n];
            if item.kind == gs_relational::JOIN {
                choose_join_access(item,meter,context,Poll);
            }
        }
    }

    recursive fn join_atoms<C,Poll>(ast: i64, left: gs_relational::Span, right: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> i64 {
        let id = unwrapped(ast);
        if id < 0 || !charge(meter,context,Poll) { return -1; }
        let op = index_operator(id,meter,context,Poll);
        if op == gs_expression::BOOLEAN_AND {
            let l = join_atoms(child(id,0),left,right,meter,context,Poll);
            let r = join_atoms(child(id,1),left,right,meter,context,Poll);
            return if l < 0 || r < 0 || l + r > JOIN_LINKS { -1 } else { l + r };
        }
        if op != gs_expression::EQUAL { return -1; }
        let a = bound_column(child(id,0)); let b = bound_column(child(id,1));
        if a < 0 || b < 0 || !gs_equivalence::compatible(plan.fields[a].descriptor,plan.fields[b].descriptor) { return -1; }
        if join_field(left,a,meter,context,Poll) && join_field(right,b,meter,context,Poll) { return 1; }
        return if join_field(left,b,meter,context,Poll) && join_field(right,a,meter,context,Poll) { 1 } else { -1 };
    }

    recursive fn gather_region<C,Poll>(n: i64, region: JoinRegion&, meter: gs_work::Meter&, context: C&) -> i64 {
        if !charge(meter,context,Poll) { return -1; }
        let item = plan.nodes[n];
        if item.kind == gs_relational::SCAN && plan.sources[item.spec].row_identity < 0 {
            if region.relations == JOIN_RELATIONS || region.count == JOIN_SHAPES { return -1; }
            let index = region.count; let relation = region.relations;
            region.leaves[relation] = n; region.leaf_filters[relation] = -1; region.relations += 1;
            region.shape[index].relation = relation;
            region.nodes[index] = n; region.count += 1; return index;
        }
        if item.kind == gs_relational::FILTER && item.left >= 0 && plan.nodes[item.left].kind == gs_relational::SCAN &&
           plan.sources[plan.nodes[item.left].spec].row_identity < 0 {
            let fp = requested_ast(workspace,item.spec);
            if fp < 0 { return -1; }
            let fe = scalar_plan.bound[fp].effects;
            if fe.volatility != gs_binder::IMMUTABLE || fe.external_effects || fe.may_error { return -1; }
            if region.relations == JOIN_RELATIONS || region.count == JOIN_SHAPES { return -1; }
            let index = region.count; let relation = region.relations;
            region.leaves[relation] = item.left; region.leaf_filters[relation] = n; region.relations += 1;
            region.shape[index].relation = relation;
            region.nodes[index] = n; region.count += 1; return index;
        }
        if item.kind != gs_relational::JOIN || plan.joins[item.spec].kind != gs_relational::INNER { return -1; }
        let predicate = requested_ast(workspace,plan.joins[item.spec].predicate);
        if predicate < 0 { return -1; }
        let e = scalar_plan.bound[predicate].effects;
        if e.volatility != gs_binder::IMMUTABLE || e.external_effects || e.may_error { return -1; }
        let terms = join_atoms(predicate,plan.nodes[item.left].fields,plan.nodes[item.right].fields,meter,context,Poll);
        if terms < 1 || terms > JOIN_LINKS - region.terms { return -1; }
        region.terms += terms;
        let l = gather_region(item.left,region,meter,context,Poll); if l < 0 { return -1; }
        let r = gather_region(item.right,region,meter,context,Poll); if r < 0 || region.count == JOIN_SHAPES { return -1; }
        let result = region.count;
        region.shape[result] = gs_query_join_search::Shape { left: l, right: r };
        region.nodes[result] = n; region.count += 1;
        region.predicates[region.joins] = predicate; region.joins += 1;
        return result;
    }

    fn relation_for<C,Poll>(id: i64, region: const JoinRegion&, meter: gs_work::Meter&, context: C&) -> i64 {
        for i in region.relations { if join_field(plan.nodes[region.leaves[i]].fields,id,meter,context,Poll) { return i; } }
        return -1;
    }

    fn table_source(n: i64) -> gs_relational::Source {
        let source = plan.sources[plan.nodes[n].spec];
        return gs_relational::Source { object_id: source.object_id, name: source.name, fields: source.fields };
    }

    fn join_ordering<C,Poll>(sort: i64, region: const JoinRegion&, meter: gs_work::Meter&, context: C&) -> JoinOrdering {
        if sort < 0 { return JoinOrdering {}; }
        let item = plan.nodes[sort]; let terms = plan.sorts[item.spec].terms;
        let project = plan.nodes[item.left]; let projection = plan.projections[project.spec];
        if terms.count == 0 || terms.count > 32 { return JoinOrdering {}; }
        // Removing the blocking sort may now stop projection early. Reject
        // every visible or hidden expression that could have observable work.
        for i in projection.expressions.count {
            if !charge(meter,context,Poll) { return JoinOrdering {}; }
            let effects = scalar_plan.bound[requested_ast(workspace,plan.ids[projection.expressions.start + i])].effects;
            if effects.may_error || effects.volatility == gs_binder::VOLATILE || effects.external_effects { return JoinOrdering {}; }
        }
        var keys: IndexOrderValue[32] = [IndexOrderValue {};32];
        var relation: i64 = -1;
        for i in terms.count {
            let output = bound_column(requested_ast(workspace,plan.order_terms[terms.start + i].expression));
            let ordinal = field_ordinal(project.fields,output,meter,context,Poll);
            if ordinal < 0 { return JoinOrdering {}; }
            let field = bound_column(requested_ast(workspace,plan.ids[projection.expressions.start + ordinal]));
            if field < 0 { return JoinOrdering {}; }
            let owner = relation_for(field,region,meter,context,Poll);
            if owner < 0 || (relation >= 0 && owner != relation) { return JoinOrdering {}; }
            relation = owner; keys[i].field = field;
        }
        if region.leaf_filters[relation] >= 0 { return JoinOrdering {}; }
        let scan = region.leaves[relation]; let source = table_source(scan);
        var winner = JoinOrdering {};
        var positions: i64[1024] = [0;1024];
        for entry in schema.entries {
            if !charge(meter,context,Poll) { return JoinOrdering {}; }
            if entry.kind != gs_catalog::INDEX { continue; }
            let bytes = schema.bytes[entry.offset..entry.offset + entry.length];
            let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
            if record.status != 0 { fail(record.status,-1); return JoinOrdering {}; }
            if gs_page::read_u64(gs_catalog::data(bytes,record,110),0) != source.object_id ||
               gs_catalog::data(bytes,record,115).len != 0 { continue; }
            let layout = index_layout(bytes,record,meter,context,Poll);
            if layout.status != 0 { return JoinOrdering {}; }
            let direction = index_direction(layout,source,keys[..terms.count],terms,meter,context,Poll);
            if direction == 0 { continue; }
            let full = covering_positions(layout,gs_catalog::data(bytes,record,116),plan.nodes[scan].fields,positions,meter,context,Poll);
            winner = JoinOrdering { relation,entry.id,direction < 0,terms.count,full };
            if full { break; }
        }
        return winner;
    }

    recursive fn graph_links<C,Poll>(ast: i64, region: const JoinRegion&, scans: const gs_query_join_search::Scan[:],
        stats: const gs_statistics::Stored[:], edges: gs_query_join_search::Edge[:], links: JoinLink[:], count: i64&,
        mcv_work: u64&, meter: gs_work::Meter&, context: C&) {
        if !charge(meter,context,Poll) { return; }
        let id = unwrapped(ast);
        if index_operator(id,meter,context,Poll) == gs_expression::BOOLEAN_AND {
            graph_links(child(id,0),region,scans,stats,edges,links,count,mcv_work,meter,context,Poll);
            graph_links(child(id,1),region,scans,stats,edges,links,count,mcv_work,meter,context,Poll);
            return;
        }
        let first = bound_column(child(id,0)); let second = bound_column(child(id,1));
        let a = relation_for(first,region,meter,context,Poll); let b = relation_for(second,region,meter,context,Poll);
        if workspace.diagnostic.status != 0 { return; }
        if a < 0 || b < 0 || a == b { fail(MISUSE,id); return; }
        // Identical repeated equijoin conjuncts are idempotent. Count their
        // selectivity only once; preserve all other constraints at their LCA.
        for link in links[..count] {
            if !charge(meter,context,Poll) { return; }
            if (link.first == first && link.second == second) || (link.first == second && link.second == first) { return; }
        }
        let an = region.leaves[a]; let bn = region.leaves[b];
        let af = plan.nodes[an].fields; let bf = plan.nodes[bn].fields;
        let toward_a = if region.leaf_filters[a] >= 0 { IndexChoice {} } else { find_index(table_source(an),af,id,bf,meter,context,Poll) };
        let toward_b = if region.leaf_filters[b] >= 0 { IndexChoice {} } else { find_index(table_source(bn),bf,id,af,meter,context,Poll) };
        let cost = options.join_search.cost;
        var distinct_a = max(1.0,sqrt(scans[a].rows)); var distinct_b = max(1.0,sqrt(scans[b].rows));
        var fraction_a = 1.0; var fraction_b = 1.0;
        let ac = if !stats[a].summary.absent && !stats[a].summary.stale {
            gs_statistics::stored_column(stats[a],plan.fields[first].column_id,meter,context,Poll)
        } else { gs_statistics::StoredColumn { status: gs_catalog::NOT_FOUND } };
        let bc = if !stats[b].summary.absent && !stats[b].summary.stale {
            gs_statistics::stored_column(stats[b],plan.fields[second].column_id,meter,context,Poll)
        } else { gs_statistics::StoredColumn { status: gs_catalog::NOT_FOUND } };
        if ac.status != 0 && ac.status != gs_catalog::NOT_FOUND { fail(ac.status,id); return; }
        if bc.status != 0 && bc.status != gs_catalog::NOT_FOUND { fail(bc.status,id); return; }
        if ac.status == 0 { distinct_a = max(1.0,ac.column.estimated_distinct_nonnull); fraction_a -= ac.column.null_fraction; }
        if bc.status == 0 { distinct_b = max(1.0,bc.column.estimated_distinct_nonnull); fraction_b -= bc.column.null_fraction; }
        if toward_a.globally_unique { distinct_a = max(distinct_a,scans[a].rows); }
        if toward_b.globally_unique { distinct_b = max(distinct_b,scans[b].rows); }
        let overlap = gs_statistics::join_overlap(ac,bc,stats[a].summary.sampled_rows,stats[b].summary.sampled_rows,
            distinct_a,distinct_b,mcv_work,meter,context,Poll);
        if overlap.status != 0 { fail(overlap.status,id); return; }
        edges[count] = gs_query_join_search::Edge { first: gs_query_join_search::bit(a), second: gs_query_join_search::bit(b),
            selectivity: if overlap.ready { overlap.selectivity } else { fraction_a * fraction_b / max(distinct_a,distinct_b) },
            key_bytes: min(32.0,min(scans[a].width,scans[b].width)),
            into_first: if toward_a.source.index_id != 0 { toward_a.cost * cost.random_page } else { 0.0 },
            into_second: if toward_b.source.index_id != 0 { toward_b.cost * cost.random_page } else { 0.0 } };
        links[count] = JoinLink { ast: id, first: first, second: second }; count += 1;
    }

    fn plan_number(estimate: f64) -> u64 { return min(1.0e18,ceil(estimate)) as u64; }

    recursive fn lower_region<C,Poll>(at: i64, memo: const gs_query_join_search::Path[:], region: const JoinRegion&,
        edges: const gs_query_join_search::Edge[:], links: const JoinLink[:], order: JoinOrdering, root_fields: gs_relational::Span,
        meter: gs_work::Meter&, context: C&) -> i64 {
        if !charge(meter,context,Poll) { return -1; }
        let path = memo[at];
        if path.relation >= 0 {
            let old = region.leaves[path.relation];
            let filter_node = region.leaf_filters[path.relation];
            if filter_node >= 0 {
                let access = plan.sources[plan.nodes[old].spec];
                let source = append(plan.sources,23,access);
                let scan_node = node(gs_relational::Node { kind: gs_relational::SCAN, spec: source, fields: plan.nodes[old].fields,
                    estimated_rows: plan_number(path.rows), estimated_bytes: plan_number(path.rows * path.width) });
                if scan_node < 0 { return -1; }
                return node(gs_relational::Node { kind: gs_relational::FILTER, left: scan_node, spec: plan.nodes[filter_node].spec,
                    fields: plan.nodes[old].fields,
                    estimated_rows: plan_number(path.rows), estimated_bytes: plan_number(path.rows * path.width) });
            }
            var access = table_source(old);
            if path.ordered { access.index_id = order.index; access.index_reverse = order.reverse; }
            let source = append(plan.sources,23,access);
            return node(gs_relational::Node { kind: gs_relational::SCAN, spec: source, fields: plan.nodes[old].fields,
                estimated_rows: plan_number(path.rows), estimated_bytes: plan_number(path.rows * path.width) });
        }
        let left = lower_region(path.left,memo,region,edges,links,order,gs_relational::Span {},meter,context,Poll);
        let right = lower_region(path.right,memo,region,edges,links,order,gs_relational::Span {},meter,context,Poll);
        if left < 0 || right < 0 { return -1; }
        let af = plan.nodes[left].fields; let bf = plan.nodes[right].fields;
        let fields = if root_fields.count != 0 { root_fields } else { combined(af,bf,meter,context,Poll) };
        var keys: gs_relational::Span[2] = [gs_relational::Span {};2];
        let mask = memo[path.left].mask;
        for side in 2 {
            let start = plan.ids.len;
            for i in edges.len {
                if !charge(meter,context,Poll) { return -1; }
                let edge = edges[i];
                if (edge.first & path.mask) == 0 || (edge.second & path.mask) == 0 ||
                   ((edge.first & mask) != 0) == ((edge.second & mask) != 0) { continue; }
                append(plan.ids,17,if ((edge.first & mask) != 0) == (side == 0) { links[i].first } else { links[i].second });
            }
            keys[side] = ids(start);
        }
        let strategy = if path.algorithm == gs_query_join_search::HASH { gs_relational::HASH }
            else if path.algorithm == gs_query_join_search::INDEXED { gs_relational::INDEXED } else { gs_relational::NESTED };
        if strategy == gs_relational::INDEXED {
            let source = plan.nodes[right].spec;
            let choice = find_index(plan.sources[source],bf,links[path.index_edge].ast,af,meter,context,Poll);
            if choice.source.index_id == 0 { fail(MISUSE,links[path.index_edge].ast); return -1; }
            plan.sources[source] = index_arguments(choice);
        }
        let spec = append(plan.joins,25,gs_relational::Join { access_path: strategy, left_keys: keys[0], right_keys: keys[1] });
        return node(gs_relational::Node { kind: gs_relational::JOIN, left: left, right: right, spec: spec, fields: fields,
            estimated_rows: plan_number(path.rows), estimated_bytes: plan_number(path.rows * path.width) });
    }

    fn choose_join_order<C,Poll>(n: i64, sort: i64, region: const JoinRegion&, options_for_region: gs_query_join_search::Options,
        meter: gs_work::Meter&, context: C&) {
        let before = meter.remaining;
        let order = join_ordering(sort,region,meter,context,Poll);
        if workspace.diagnostic.status != 0 { return; }
        let slots = gs_query_join_search::slots(region.relations,order.index != 0);
        let spent = before - meter.remaining;
        if options_for_region.work <= spent + (slots + region.count + region.terms) as u64 { return; }
        let scratch = gs_parser::array_storage(slots + region.count,gs_query_join_search::Path {}) +
            gs_parser::array_storage(region.terms,gs_query_join_search::Edge { 0,0,0.0,0.0 }) +
            gs_parser::array_storage(region.terms,JoinLink {});
        let accounted = workspace.capacities[79].elements as u64;
        if workspace.charged + (scratch - min(scratch,accounted)) > lease.capacity || !reserve_scratch(scratch,79) { return; }
        var memo: gs_query_join_search::Path[..] = [..slots + region.count];
        var edges: gs_query_join_search::Edge[..] = [..region.terms]; var links: JoinLink[..] = [..region.terms];
        for i in slots + region.count { if !charge(meter,context,Poll) { return; } memo.push(gs_query_join_search::Path {}); }
        for i in region.terms {
            if !charge(meter,context,Poll) { return; }
            edges.push(gs_query_join_search::Edge { 0,0,0.0,0.0 }); links.push(JoinLink {});
        }
        var stats: gs_statistics::Stored[JOIN_RELATIONS] = [gs_statistics::Stored {};JOIN_RELATIONS];
        var objects: u64[JOIN_RELATIONS] = [0;JOIN_RELATIONS];
        var scans: gs_query_join_search::Scan[JOIN_RELATIONS] = [gs_query_join_search::Scan {};JOIN_RELATIONS];
        for i in region.relations {
            let scan = region.leaves[i]; let source = table_source(scan);
            var known: i64 = -1;
            for j in i {
                if !charge(meter,context,Poll) { return; }
                if objects[j] == source.object_id { known = j; break; }
            }
            if known >= 0 {
                stats[i] = stats[known];
            } else {
                stats[i] = gs_query_catalog::table_statistics(schema,source.object_id,meter,context,Poll);
                objects[i] = source.object_id;
                if stats[i].status != 0 { fail(stats[i].status,-1); return; }
            }
            let s = stats[i].summary; let fields = plan.nodes[scan].fields;
            if !s.absent && !s.stale {
                scans[i] = gs_query_join_search::Scan { s.total_rows,s.leaf_pages,s.average_width };
            } else {
                let rows = assigned_rows(source.object_id,meter,context,Poll);
                if workspace.diagnostic.status != 0 { return; }
                let width = 8.0 + 12.0 * fields.count;
                scans[i] = gs_query_join_search::Scan { rows,ceil(rows * width / 4096.0),width };
            }
            if region.leaf_filters[i] >= 0 {
                let scan_source = plan.sources[plan.nodes[scan].spec];
                if scan_source.index_id != 0 && plan.nodes[scan].estimated_rows != 0 {
                    let filtered = max(1.0,plan.nodes[scan].estimated_rows as f64);
                    scans[i].rows = min(scans[i].rows,filtered);
                    scans[i].pages = max(1.0,ceil(scans[i].rows * scans[i].width / 4096.0));
                } else {
                    scans[i].rows = max(1.0,scans[i].rows * 0.25);
                }
            }
        }
        if order.index != 0 {
            let at = order.relation; let stat = stats[at];
            let cost = options_for_region.cost;
            var pages = scans[at].pages;
            if !stat.summary.absent && !stat.summary.stale {
                let measured = gs_statistics::stored_prefix(stat,order.index,1,meter,context,Poll);
                if measured.status == 0 { pages = measured.prefix.leaf_pages; }
                else if measured.status != gs_catalog::NOT_FOUND { fail(measured.status,-1); return; }
            }
            let tuple = cost.decoded_row + scans[at].width * cost.copied_byte + (if order.covered { 0.0 } else { cost.random_page });
            scans[at].ordered_startup = 3.0 * cost.random_page + tuple;
            scans[at].ordered_total = scans[at].ordered_startup + pages * cost.sequential_page + scans[at].rows * tuple;
        }
        var count: i64 = 0;
        let preprocessing = before - meter.remaining;
        var mcv_work = (options_for_region.work - min(options_for_region.work,preprocessing)) / 4;
        for predicate in region.predicates[..region.joins] {
            graph_links(predicate,region,scans,stats,edges,links,count,mcv_work,meter,context,Poll);
        }
        if workspace.diagnostic.status != 0 { return; }
        var opts = options_for_region;
        opts.order_terms = order.terms;
        if sort >= 0 && order.index == 0 { opts.goal_rows = 0; }
        let remaining = opts.work - min(opts.work,before - meter.remaining);
        if remaining == 0 { return; }
        opts.work = remaining / 4;
        let original = gs_query_join_search::original(scans[..region.relations],region.shape[..region.count],edges[..count],opts,memo[slots..],meter,context,Poll);
        if meter.status != 0 { fail(meter.status,-1); return; }
        if original.root < 0 { return; }
        opts.work = options_for_region.work - min(options_for_region.work,before - meter.remaining);
        let selected = gs_query_join_search::search(scans[..region.relations],edges[..count],opts,memo[..slots],meter,context,Poll);
        if meter.status != 0 { fail(meter.status,-1); return; }
        for i in region.count {
            if !charge(meter,context,Poll) { return; }
            if region.shape[i].relation >= 0 { continue; }
            let estimate = memo[slots + i]; let n = region.nodes[i];
            plan.nodes[n].estimated_rows = plan_number(estimate.rows);
            plan.nodes[n].estimated_bytes = plan_number(estimate.rows * estimate.width);
        }
        if selected.root < 0 ||
           gs_query_join_search::root_score(memo[selected.root],opts) >= gs_query_join_search::root_score(memo[slots + original.root],opts) { return; }
        let old = plan.nodes[n];
        let chosen = lower_region(selected.root,memo[..slots],region,edges[..count],links[..count],order,old.fields,meter,context,Poll);
        if chosen < 0 { return; }
        let reference = node(old); if reference < 0 { return; }
        plan.nodes[n] = gs_relational::Node { kind: gs_relational::JOIN_CHOICE, left: chosen, right: reference, fields: old.fields,
            spec: if selected.exact { gs_relational::SUBSET_DP } else { gs_relational::JOIN_BEAM },
            estimated_rows: plan.nodes[chosen].estimated_rows, estimated_bytes: plan.nodes[chosen].estimated_bytes };
        if memo[selected.root].ordered { plan.sorts[plan.nodes[sort].spec].supplied_by_index = true; }
    }

    fn constant_row_count<C,Poll>(expression: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        let ast = unwrapped(requested_ast(workspace,expression));
        if ast < 0 || syntax.nodes[ast].kind != gs_parser::LITERAL { return -1; }
        let token = syntax.tokens[syntax.nodes[ast].token]; if token.kind != gs_lexer::INTEGER { return -1; }
        let count, valid = gs_cast::parse_bigint_metered(workspace.source[token.start..token.end],meter,context,Poll);
        return if valid { count } else { -1 };
    }

    fn reorder_joins<C,Poll>(root: i64, meter: gs_work::Meter&, context: C&) {
        if options.join_search.work == 0 || plan.joins.len < 1 { return; }
        for r in workspace.requests {
            if !charge(meter,context,Poll) { return; }
            let effects = scalar_plan.bound[r.scalar.node].effects;
            if effects.external_effects || effects.volatility == gs_binder::VOLATILE { return; }
        }
        let count = plan.nodes.len;
        var startup_join: i64 = -1; var startup_sort: i64 = -1; var wanted: u64 = 0;
        if root >= 0 && plan.nodes[root].kind == gs_relational::LIMIT {
            let limit = plan.limits[plan.nodes[root].spec];
            let count = constant_row_count(limit.limit,meter,context,Poll);
            if count == 0 { return; }
            let skip = if limit.offset < 0 { 0 } else { constant_row_count(limit.offset,meter,context,Poll) };
            if meter.status != 0 { fail(meter.status,-1); return; }
            if count > 0 && skip >= 0 && count <= 9223372036854775807 - skip {
                // A sort, group, filter or other operator changes how much
                // input a LIMIT can demand. Cross just pure projection.
                var at = plan.nodes[root].left;
                while plan.nodes[at].kind == gs_relational::PROJECT {
                    if !charge(meter,context,Poll) { return; }
                    at = plan.nodes[at].left;
                }
                wanted = (count + skip) as u64;
                if plan.nodes[at].kind == gs_relational::JOIN { startup_join = at; }
                if plan.nodes[at].kind == gs_relational::SORT { startup_sort = at; }
            }
        }
        let ordered_count = if plan.sorts.len == 0 { 0 } else { count };
        let scratch = gs_parser::array_storage(count,false) + gs_parser::array_storage(ordered_count,-1 as i64);
        if scratch + workspace.charged > lease.capacity || !reserve_scratch(scratch,80) { return; }
        var visited: bool[..] = [..count]; var sorted_by: i64[..] = [..ordered_count];
        for i in count { if !charge(meter,context,Poll) { return; } visited.push(false); }
        if ordered_count != 0 {
            for i in count { if !charge(meter,context,Poll) { return; } sorted_by.push(-1); }
            for i in count {
                if !charge(meter,context,Poll) { return; }
                let sort = plan.nodes[i];
                if sort.kind != gs_relational::SORT { continue; }
                let project = plan.nodes[sort.left];
                if project.kind != gs_relational::PROJECT || plan.nodes[project.left].kind != gs_relational::JOIN { continue; }
                if sorted_by[project.left] < 0 || i == startup_sort { sorted_by[project.left] = i; }
            }
        }
        var n = count; var budget = min(options.join_search.work,meter.remaining / 8);
        while n > 0 && budget != 0 {
            n -= 1;
            if !charge(meter,context,Poll) { return; }
            if visited[n] || plan.nodes[n].kind != gs_relational::JOIN { continue; }
            let before = meter.remaining;
            var region = JoinRegion {};
            let gathered = gather_region(n,region,meter,context,Poll);
            if workspace.diagnostic.status != 0 { return; }
            budget -= min(budget,before - meter.remaining);
            if budget == 0 { return; }
            if gathered < 0 || region.relations < 2 { continue; }
            for member in region.nodes[..region.count] { visited[member] = true; }
            var opts = options.join_search; opts.work = budget;
            let sort = if sorted_by.len == 0 { -1 } else { sorted_by[n] };
            if n == startup_join || (sort >= 0 && sort == startup_sort) { opts.goal_rows = wanted; }
            let search_start = meter.remaining;
            choose_join_order(n,sort,region,opts,meter,context,Poll);
            budget -= min(budget,search_start - meter.remaining);
            if workspace.diagnostic.status != 0 { return; }
        }
    }

    fn compile_scalars<C,Poll>(meter: gs_work::Meter&, context: C&) {
        workspace.inference_requests.clear();
        var instruction_bound: u64 = 0; var constant_bound: u64 = 0;
        for request in workspace.requests {
            append(workspace.inference_requests,41,request.scalar);
            let size = scalar_size(request.scalar.node,meter,context,Poll);
            if size > (gs_memory::MAX_LIMIT - instruction_bound) / 32 { fail(LIMIT,request.scalar.node); return; }
            instruction_bound += size * 32 + 4;
            constant_bound += size;
        }
        if instruction_bound > options.scalar.instructions as u64 { instruction_bound = options.scalar.instructions as u64; }
        var bytes_bound: u64 = 0;
        for request in workspace.requests { bytes_bound += scalar_bytes(request.scalar.node,meter,context,Poll); }
        if instruction_bound > workspace.capacities[69].elements as u64 { workspace.capacities[69].elements = instruction_bound as i64; }
        if constant_bound > workspace.capacities[70].elements as u64 { workspace.capacities[70].elements = constant_bound as i64; }
        if bytes_bound > workspace.capacities[71].elements as u64 { workspace.capacities[71].elements = bytes_bound as i64; }
        let required = workspace.capacities[69].elements as u64 * 160 + workspace.capacities[70].elements as u64 * 96 +
            workspace.capacities[71].elements as u64 + 65536;
        if !reserve_scratch(required,61) { return; }
        if workspace.diagnostic.status != 0 { return; }
        let result = gs_binder::compile_metered(workspace.source,syntax,workspace.inference_requests,scalar_plan,options.scalar,meter,context,Poll);
        if result.status != 0 { workspace.diagnostic = result; return; }
        var register_base: i64 = 0; var constant_base: i64 = 0;
        for i in workspace.requests.len {
            if !charge(meter,context,Poll) { return; }
            let bound = scalar_plan.expressions[i]; let destination = workspace.requests[i].expression;
            var register_end = register_base; var constant_end = constant_base;
            for pc in bound.start..bound.end {
                if !charge(meter,context,Poll) { return; }
                let op = scalar_plan.instructions[pc];
                if op.destination >= register_end { register_end = op.destination + 1; }
                if op.opcode == gs_expression::LOAD_CONSTANT && op.index >= constant_end { constant_end = op.index + 1; }
            }
            var item = gs_relational::Expression { descriptor: bound.descriptor, effects: bound.effects,
                source_start: syntax.nodes[bound.node].start, source_end: syntax.nodes[bound.node].end };
            let registers = plan.register_types.len;
            for j in register_base..register_end { if !charge(meter,context,Poll) { return; } append(plan.register_types,42,scalar_plan.register_types[j]); }
            item.registers = gs_relational::Span { registers,register_end - register_base };
            let constants = plan.constants.len;
            for j in constant_base..constant_end {
                let value = scalar_plan.constants[j]; let bytes = copy_bytes(scalar_plan.bytes[value.start..value.end],meter,context,Poll);
                append(plan.constants,43,gs_relational::Constant { descriptor: value.descriptor, is_null: value.is_null,
                    integer: value.integer, real: value.real, bytes: bytes });
            }
            item.constants = gs_relational::Span { constants,constant_end - constant_base };
            let inputs = plan.ids.len;
            for pc in bound.start..bound.end {
                let op = scalar_plan.instructions[pc]; if op.opcode != gs_expression::LOAD_COLUMN { continue; }
                var present = false;
                for j in inputs..plan.ids.len { if plan.ids[j] == op.index { present = true; break; } }
                if !present { append(plan.ids,17,op.index); }
            }
            item.inputs = ids(inputs); let instructions = plan.instructions.len;
            for pc in bound.start..bound.end {
                if !charge(meter,context,Poll) { return; }
                var op = scalar_plan.instructions[pc];
                if op.destination >= 0 { op.destination -= register_base; }
                if op.a >= 0 { op.a -= register_base; } if op.b >= 0 { op.b -= register_base; } if op.c >= 0 { op.c -= register_base; }
                if op.opcode == gs_expression::LOAD_CONSTANT { op.index -= constant_base; }
                else if op.opcode == gs_expression::LOAD_COLUMN {
                    for j in item.inputs.count { if plan.ids[item.inputs.start + j] == op.index { op.index = j; break; } }
                }
                append(plan.instructions,44,op);
            }
            item.instructions = gs_relational::Span { instructions,bound.end - bound.start };
            plan.expressions[destination] = item; register_base = register_end; constant_base = constant_end;
        }
        for parameter in scalar_plan.parameters {
            let spelling = copy_bytes(scalar_plan.names[parameter.name_start..parameter.name_end],meter,context,Poll);
            append(plan.parameters,45,gs_relational::Parameter { descriptor: parameter.descriptor, name: spelling });
        }
    }

    recursive fn scalar_size<C,Poll>(ast: i64, meter: gs_work::Meter&, context: C&) -> u64 {
        if ast < 0 || !charge(meter,context,Poll) { return 0; }
        if scalar_plan.bound[ast].column >= 0 { return 1; }
        var size: u64 = 1; var edge = syntax.nodes[ast].first;
        while edge >= 0 {
            size += scalar_size(syntax.edges[edge].child,meter,context,Poll); edge = syntax.edges[edge].next;
        }
        return size;
    }

    fn mark_field(id: i64) {
        if id >= 0 && !workspace.live_fields[id] { workspace.live_fields[id] = true; workspace.changed = true; }
    }

    fn mark_schema<C,Poll>(fields: gs_relational::Span, meter: gs_work::Meter&, context: C&) {
        for i in fields.count { if !charge(meter,context,Poll) { return; } mark_field(plan.ids[fields.start + i]); }
    }

    recursive fn mark_expression<C,Poll>(expression_id: i64, meter: gs_work::Meter&, context: C&) {
        if expression_id < 0 || workspace.live_expressions[expression_id] || !charge(meter,context,Poll) { return; }
        workspace.live_expressions[expression_id] = true; workspace.changed = true;
        let expression = plan.expressions[expression_id];
        for i in expression.inputs.count { if !charge(meter,context,Poll) { return; } mark_operand(plan.ids[expression.inputs.start + i],meter,context,Poll); }
    }

    recursive fn mark_operand<C,Poll>(id: i64, meter: gs_work::Meter&, context: C&) {
        if id < 0 || workspace.live_operands[id] || !charge(meter,context,Poll) { return; }
        workspace.live_operands[id] = true; let operand = plan.operands[id];
        if operand.kind == gs_relational::COLUMN_INPUT { mark_field(operand.source); }
        else if operand.kind == gs_relational::HOST_INPUT {
            let call = plan.host_calls[operand.source];
            for i in call.arguments.count { mark_expression(plan.ids[call.arguments.start + i],meter,context,Poll); }
        } else if operand.kind == gs_relational::SUBQUERY_INPUT {
            let query = plan.subqueries[operand.source]; mark_schema(plan.nodes[query.root].fields,meter,context,Poll);
            mark_expression(query.argument,meter,context,Poll);
        } else if operand.kind == gs_relational::AGGREGATE_INPUT { mark_field(plan.aggregates[operand.source].output); }
        else if operand.kind == gs_relational::WINDOW_INPUT { mark_field(plan.window_calls[operand.source].output); }
    }

    fn order_dependencies<C,Poll>(terms: gs_relational::Span, meter: gs_work::Meter&, context: C&) {
        for i in terms.count { if !charge(meter,context,Poll) { return; } mark_expression(plan.order_terms[terms.start + i].expression,meter,context,Poll); }
    }

    fn propagate<C,Poll>(id: i64, meter: gs_work::Meter&, context: C&) {
        let item = plan.nodes[id]; if !charge(meter,context,Poll) { return; }
        if item.kind == gs_relational::PROJECT {
            let expressions = plan.projections[item.spec].expressions;
            for i in item.fields.count {
                if !charge(meter,context,Poll) { return; }
                let field_id = plan.ids[item.fields.start + i]; let expression_id = plan.ids[expressions.start + i];
                let effects = plan.expressions[expression_id].effects;
                if workspace.live_fields[field_id] || (plan.fields[field_id].visible &&
                   (effects.volatility == gs_binder::VOLATILE || effects.external_effects || effects.may_error)) {
                    mark_field(field_id); mark_expression(expression_id,meter,context,Poll);
                }
            }
        } else if item.kind == gs_relational::FILTER { mark_expression(item.spec,meter,context,Poll); }
        else if item.kind == gs_relational::JOIN {
            let specification = plan.joins[item.spec]; mark_expression(specification.predicate,meter,context,Poll);
            mark_schema(specification.left_keys,meter,context,Poll); mark_schema(specification.right_keys,meter,context,Poll);
            for i in specification.merged_fields.count {
                let field_id = plan.ids[specification.merged_fields.start + i];
                if workspace.live_fields[field_id] { mark_expression(plan.ids[specification.merged_expressions.start + i],meter,context,Poll); }
            }
        } else if item.kind == gs_relational::GROUP {
            let specification = plan.groups[item.spec];
            for i in specification.keys.count { mark_expression(plan.ids[specification.keys.start + i],meter,context,Poll); }
            for i in specification.aggregates.count {
                let aggregate = plan.aggregates[plan.ids[specification.aggregates.start + i]];
                if !workspace.live_fields[aggregate.output] { continue; }
                mark_expression(aggregate.argument,meter,context,Poll); mark_expression(aggregate.filter,meter,context,Poll);
            }
        } else if item.kind == gs_relational::WINDOW {
            let specification = plan.windows[item.spec];
            var needed = false;
            for i in specification.calls.count {
                if !charge(meter,context,Poll) { return; }
                if workspace.live_fields[plan.window_calls[plan.ids[specification.calls.start + i]].output] { needed = true; }
            }
            if !needed { return; }
            for i in specification.partition.count { mark_expression(plan.ids[specification.partition.start + i],meter,context,Poll); }
            order_dependencies(specification.order,meter,context,Poll);
            for i in specification.calls.count {
                let call = plan.window_calls[plan.ids[specification.calls.start + i]];
                if workspace.live_fields[call.output] {
                    mark_expression(call.frame_start,meter,context,Poll); mark_expression(call.frame_end,meter,context,Poll);
                }
            }
            for i in specification.calls.count {
                let call = plan.window_calls[plan.ids[specification.calls.start + i]];
                if !workspace.live_fields[call.output] { continue; }
                mark_expression(call.argument,meter,context,Poll); mark_expression(call.filter,meter,context,Poll);
                mark_expression(call.offset,meter,context,Poll); mark_expression(call.fallback,meter,context,Poll);
            }
        } else if item.kind == gs_relational::DISTINCT { mark_schema(item.fields,meter,context,Poll); }
        else if item.kind == gs_relational::SORT { order_dependencies(plan.sorts[item.spec].terms,meter,context,Poll); }
        else if item.kind == gs_relational::LIMIT {
            let specification = plan.limits[item.spec]; mark_expression(specification.limit,meter,context,Poll); mark_expression(specification.offset,meter,context,Poll);
        } else if item.kind == gs_relational::SET {
            let distinct = plan.sets[item.spec].kind != gs_relational::UNION_ALL;
            let left = plan.nodes[item.left].fields; let right = plan.nodes[item.right].fields;
            for i in item.fields.count {
                if !charge(meter,context,Poll) { return; }
                if distinct || workspace.live_fields[plan.ids[item.fields.start + i]] {
                    mark_field(plan.ids[left.start + i]); mark_field(plan.ids[right.start + i]);
                }
            }
        } else if item.kind == gs_relational::CTE_READ || item.kind == gs_relational::RECURSIVE_READ {
            let read = plan.cte_reads[item.spec]; let declaration = plan.ctes[read.cte]; let root = plan.nodes[declaration.root].fields;
            for i in item.fields.count {
                if workspace.live_fields[plan.ids[item.fields.start + i]] {
                    mark_field(plan.ids[root.start + i]);
                    if declaration.is_recursive { mark_field(plan.ids[plan.nodes[declaration.recursive_root].fields.start + i]); }
                }
            }
        } else if item.kind == gs_relational::PROVIDER || item.kind == gs_relational::SCAN {
            let arguments = plan.sources[item.spec].arguments;
            for i in arguments.count { mark_expression(plan.ids[arguments.start + i],meter,context,Poll); }
        }
    }

    fn prune<C,Poll>(root: i64, meter: gs_work::Meter&, context: C&, expressions: gs_relational::Span = gs_relational::Span {}) {
        for field in plan.fields { if !charge(meter,context,Poll) { return; } append(workspace.live_fields,46,false); }
        for expression in plan.expressions { if !charge(meter,context,Poll) { return; } append(workspace.live_expressions,47,false); }
        for operand in plan.operands { if !charge(meter,context,Poll) { return; } append(workspace.live_operands,48,false); }
        if root >= 0 { mark_schema(plan.nodes[root].fields,meter,context,Poll); }
        for i in expressions.count { mark_expression(expressions.start + i,meter,context,Poll); }
        loop {
            workspace.changed = false;
            for i in plan.nodes.len { propagate(i,meter,context,Poll); }
            if !workspace.changed || workspace.diagnostic.status != 0 { break; }
        }
        trim_analytics(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return; }
        for i in plan.nodes.len {
            let fields = plan.nodes[i].fields; let start = plan.ids.len;
            for j in fields.count {
                if !charge(meter,context,Poll) { return; }
                if workspace.live_fields[plan.ids[fields.start + j]] { append(plan.ids,17,plan.ids[fields.start + j]); }
            }
            plan.nodes[i].required = ids(start);
        }
    }

    fn index_layout<C,Poll>(bytes: const u8[:], record: gs_catalog::Record,
        meter: gs_work::Meter&, context: C&) -> gs_query_index::Layout {
        let layout = gs_query_index::layout(gs_catalog::data(bytes,record,112),gs_catalog::data(bytes,record,116),meter,context,Poll);
        if layout.status != 0 { fail(layout.status,-1); }
        return layout;
    }

    // Residual predicates and joins are part of the required scan projection.
    // An expression term is not a stored value for any of its input columns.
    fn covering_positions<C,Poll>(layout: const gs_query_index::Layout&, included: const u8[:], required: gs_relational::Span,
        positions: i64[:], meter: gs_work::Meter&, context: C&) -> bool {
        if layout.status != 0 { return false; }
        for output in required.count {
            if !charge(meter,context,Poll) { return false; }
            let field = plan.fields[plan.ids[required.start + output]];
            let position = gs_query_index::column_position(layout,included,field.column_id,meter,context,Poll);
            if meter.status != 0 { fail(meter.status,-1); return false; }
            if position >= 1024 { return false; }
            positions[output] = position;
        }
        return true;
    }

    fn attach_covering<C,Poll>(source: gs_relational::Source&, positions: const i64[:],
        meter: gs_work::Meter&, context: C&) {
        let start = plan.ids.len;
        for position in positions {
            if !charge(meter,context,Poll) { return; }
            append(plan.ids,17,position);
        }
        source.covering = true; source.index_projection = ids(start);
    }

    fn projection_inputs<C,Poll>(expression: i64, fields: gs_relational::Span, needed: bool[:],
        meter: gs_work::Meter&, context: C&) -> bool {
        let inputs = plan.expressions[expression].inputs;
        for i in inputs.count {
            let operand = plan.operands[plan.ids[inputs.start + i]];
            // A host/subquery operand may hide references not visible in this
            // simple scan chain. Do not narrow its physical input schema.
            if operand.kind != gs_relational::COLUMN_INPUT { return false; }
            let position = field_ordinal(fields,operand.source,meter,context,Poll);
            if position < 0 { return false; }
            needed[position] = true;
        }
        return true;
    }

    fn project_index_values<C,Poll>(meter: gs_work::Meter&, context: C&) {
        for project in plan.nodes {
            if !charge(meter,context,Poll) { return; }
            if project.kind != gs_relational::PROJECT { continue; }
            let expressions = plan.projections[project.spec].expressions;
            if expressions.count > 1024 { continue; }
            var scan_id = project.left;
            while plan.nodes[scan_id].kind == gs_relational::FILTER {
                if !charge(meter,context,Poll) { return; }
                scan_id = plan.nodes[scan_id].left;
            }
            let scan = plan.nodes[scan_id]; if scan.kind != gs_relational::SCAN { continue; }
            var source = plan.sources[scan.spec];
            if source.index_id == 0 || source.covering { continue; }
            let bytes = gs_catalog::lookup_id(schema,source.index_id);
            let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
            if record.status != 0 { fail(record.status,-1); return; }
            let terms = gs_catalog::data(bytes,record,112); let included = gs_catalog::data(bytes,record,116);
            let layout = index_layout(bytes,record,meter,context,Poll);
            if layout.status != 0 { return; }
            var encoded: gs_relational::Span[32] = [gs_relational::Span {};32];
            var cursor = gs_catalog::list(terms,32); var expression_count: i64 = 0;
            for term in layout.count {
                if !charge(meter,context,Poll) { return; }
                let cell = gs_catalog::next(terms,cursor);
                if layout.keys[term].column != 0 { continue; }
                encoded[term] = gs_relational::Span { cell.offset + 16,cell.length - 16 };
                expression_count += 1;
            }
            if expression_count == 0 { continue; }

            var needed: bool[1024] = [false;1024]; var covered = true;
            var input = project.left;
            while input != scan_id {
                if !charge(meter,context,Poll) { return; }
                let filter = plan.nodes[input];
                if !projection_inputs(filter.spec,scan.required,needed,meter,context,Poll) { covered = false; break; }
                input = filter.left;
            }
            if !covered { continue; }
            var stored: i64[1024] = [-1;1024];
            var selected: bool[32] = [false;32]; var matched: i64 = 0;
            for output in expressions.count {
                if !charge(meter,context,Poll) { return; }
                if !workspace.live_fields[plan.ids[project.fields.start + output]] { continue; }
                let expression = plan.ids[expressions.start + output];
                let ast = requested_ast(workspace,expression);
                for term in layout.count {
                    if !charge(meter,context,Poll) { return; }
                    let tree = encoded[term];
                    if tree.count == 0 || !gs_cast::identical(plan.expressions[expression].descriptor,layout.keys[term].descriptor) ||
                        !index_expression(ast,terms[tree.start..tree.start + tree.count],scan.fields,meter,context,Poll) { continue; }
                    stored[output] = term;
                    if !selected[term] { selected[term] = true; matched += 1; }
                    break;
                }
                if stored[output] < 0 && !projection_inputs(expression,scan.required,needed,meter,context,Poll) { covered = false; break; }
            }
            if !charge(meter,context,Poll) { return; }
            if !covered || matched == 0 { continue; }

            var positions: i64[1024] = [0;1024]; var count: i64 = 0;
            for i in scan.required.count {
                if !charge(meter,context,Poll) { return; }
                if !needed[i] { continue; }
                let column = plan.fields[plan.ids[scan.required.start + i]].column_id;
                let position = gs_query_index::column_position(layout,included,column,meter,context,Poll);
                if position >= 1024 { covered = false; break; }
                positions[count] = position; count += 1;
            }
            if !charge(meter,context,Poll) { return; }
            if !covered || count + matched > 1024 { continue; }

            // Commit the physical-only schema after proving coverage. One
            // synthetic value per matched term serves all equivalent outputs.
            let start = plan.ids.len; var cached: i64[32] = [-1;32];
            for i in scan.required.count {
                if !charge(meter,context,Poll) { return; }
                if needed[i] { append(plan.ids,17,plan.ids[scan.required.start + i]); }
            }
            for term in layout.count {
                if !charge(meter,context,Poll) { return; }
                if !selected[term] { continue; }
                cached[term] = field(gs_relational::Field { descriptor: layout.keys[term].descriptor, visible: false,
                    object_id: source.object_id });
                append(plan.ids,17,cached[term]); positions[count] = -1 - term; count += 1;
            }
            let required = ids(start); input = project.left;
            loop {
                if !charge(meter,context,Poll) { return; }
                plan.nodes[input].required = required;
                if input == scan_id { break; }
                input = plan.nodes[input].left;
            }
            let outputs = plan.ids.len;
            for term in stored[..expressions.count] {
                if !charge(meter,context,Poll) { return; }
                append(plan.ids,17,if term < 0 { -1 } else { cached[term] });
            }
            plan.projections[project.spec].index_fields = ids(outputs);
            attach_covering(source,positions[..count],meter,context,Poll);
            plan.sources[scan.spec] = source;
        }
    }

    fn cover_index_scans<C,Poll>(meter: gs_work::Meter&, context: C&) {
        for i in plan.nodes.len {
            if !charge(meter,context,Poll) { return; }
            let item = plan.nodes[i]; if item.kind != gs_relational::SCAN { continue; }
            var source = plan.sources[item.spec];
            if source.covering || source.row_identity >= 0 { continue; }
            var positions: i64[1024] = [0;1024];
            if source.index_id != 0 {
                let bytes = gs_catalog::lookup_id(schema,source.index_id);
                let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
                if record.status != 0 { fail(record.status,-1); return; }
                let layout = index_layout(bytes,record,meter,context,Poll);
                if !covering_positions(layout,gs_catalog::data(bytes,record,116),item.required,positions,meter,context,Poll) { continue; }
            } else {
                let stored = gs_query_catalog::table_statistics(schema,source.object_id,meter,context,Poll);
                if stored.status != 0 { fail(stored.status,-1); return; }
                if stored.summary.absent || stored.summary.stale || stored.summary.total_rows == 0 { continue; }
                // Charge both expected leaf traffic and decoding. Use measured
                // statistics when available; never assume every narrow-looking
                // index is cheaper, and never replace a table with a partial tree.
                var cost = 4096.0 * stored.summary.leaf_pages as f64 + stored.summary.logical_bytes as f64;
                var candidate: i64[1024] = [0;1024];
                for entry in schema.entries {
                    if !charge(meter,context,Poll) { return; }
                    if entry.kind != gs_catalog::INDEX { continue; }
                    let bytes = schema.bytes[entry.offset..entry.offset + entry.length];
                    let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
                    if record.status != 0 { fail(record.status,-1); return; }
                    if gs_page::read_u64(gs_catalog::data(bytes,record,110),0) != source.object_id ||
                        gs_catalog::data(bytes,record,115).len != 0 { continue; }
                    let census = gs_statistics::stored_prefix(stored,entry.id,1,meter,context,Poll);
                    if census.status == gs_catalog::NOT_FOUND { continue; }
                    if census.status != 0 { fail(census.status,-1); return; }
                    let measured = 4096.0 * census.prefix.leaf_pages as f64 + census.prefix.logical_bytes as f64;
                    if measured < cost {
                        let layout = index_layout(bytes,record,meter,context,Poll);
                        if covering_positions(layout,gs_catalog::data(bytes,record,116),item.required,candidate,meter,context,Poll) {
                            cost = measured; source.index_id = entry.id;
                            positions[..item.required.count].move_from(candidate[..item.required.count]);
                        }
                    }
                    if workspace.diagnostic.status != 0 { return; }
                }
                if source.index_id == 0 { continue; }
                source.estimated_rows = stored.summary.total_rows;
                plan.nodes[i].estimated_rows = source.estimated_rows;
            }
            attach_covering(source,positions[..item.required.count],meter,context,Poll);
            plan.sources[item.spec] = source;
        }
    }

    fn plain_column(expression: i64) -> i64 {
        let program = plan.expressions[expression];
        if program.inputs.count != 1 || program.instructions.count != 2 { return -1; }
        let load = plan.instructions[program.instructions.start];
        let ret = plan.instructions[program.instructions.start + 1];
        if load.opcode != gs_expression::LOAD_COLUMN || load.index != 0 ||
           ret.opcode != gs_expression::RETURN || ret.a != load.destination { return -1; }
        let operand = plan.operands[plan.ids[program.inputs.start]];
        return if operand.kind == gs_relational::COLUMN_INPUT { operand.source } else { -1 };
    }

    fn field_ordinal<C,Poll>(fields: gs_relational::Span, field: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        if field < 0 { return -1; }
        for i in fields.count {
            if !charge(meter,context,Poll) { return -1; }
            if plan.ids[fields.start + i] == field { return i; }
        }
        return -1;
    }

    // Returns +1 for forward, -1 for backward, and zero when a sort is
    // needed. A leading equality/IS NULL key has one value for the whole
    // interval, so it can be either present in ORDER BY or elided.
    fn index_direction<C,Poll>(layout: const gs_query_index::Layout&, source: gs_relational::Source,
        inputs: const IndexOrderValue[:], terms: gs_relational::Span, meter: gs_work::Meter&, context: C&) -> i32 {
        var equal: i64 = 0;
        for i in source.bound_count {
            if !charge(meter,context,Poll) { return 0; }
            let bound = source.bounds[i];
            if bound.term != equal || (bound.operation != gs_expression::EQUAL && bound.operation != gs_expression::IS_NULL) { break; }
            equal += 1;
        }
        var key = equal; var direction: i32 = 0;
        for i in inputs.len {
            if !charge(meter,context,Poll) { return 0; }
            let input = inputs[i]; let field = plan.fields[input.field]; var constant = false;
            for prefix in equal {
                if !charge(meter,context,Poll) { return 0; }
                if (if input.stored_term >= 0 { input.stored_term == prefix } else { layout.keys[prefix].column == field.column_id }) {
                    constant = true; break;
                }
            }
            if constant { continue; }
            if key >= layout.count || !gs_cast::identical(layout.keys[key].descriptor,field.descriptor) ||
               (if input.stored_term >= 0 { input.stored_term != key } else { layout.keys[key].column != field.column_id }) { return 0; }
            let term = plan.order_terms[terms.start + i];
            if term.descending != term.nulls_first { return 0; }
            let required: i32 = if term.descending == layout.keys[key].descending { 1 } else { -1 };
            if direction != 0 && direction != required { return 0; }
            direction = required; key += 1;
        }
        return if direction == 0 { 1 } else { direction };
    }

    fn ordered_projection_effects<C,Poll>(project: gs_relational::Node, projection: gs_relational::Projection,
        meter: gs_work::Meter&, context: C&) -> gs_binder::Effects {
        if projection.index_fields.count == 0 { return project.effects; }
        // A value certified by an index was evaluated on write, not by this
        // query. Count remaining scalar effects, including below the project.
        var result = plan.nodes[project.left].effects;
        for output in projection.expressions.count {
            if !charge(meter,context,Poll) { return result; }
            if workspace.live_fields[plan.ids[project.fields.start + output]] &&
               plan.ids[projection.index_fields.start + output] < 0 {
                result = expression_effect(result,plan.ids[projection.expressions.start + output]);
            }
        }
        return result;
    }

    fn bounded_sort_limit<C,Poll>(sort_id: i64, meter: gs_work::Meter&, context: C&) -> i64 {
        for item in plan.nodes {
            if !charge(meter,context,Poll) { return -1; }
            if item.kind != gs_relational::LIMIT { continue; }
            var at = item.left;
            while at >= 0 && plan.nodes[at].kind == gs_relational::PROJECT {
                if !charge(meter,context,Poll) { return -1; }
                at = plan.nodes[at].left;
            }
            if at != sort_id { continue; }
            let limit = plan.limits[item.spec];
            let count = constant_row_count(limit.limit,meter,context,Poll);
            if count <= 0 { continue; }
            let skip = if limit.offset < 0 { 0 } else { constant_row_count(limit.offset,meter,context,Poll) };
            if skip < 0 || count > 9223372036854775807 - skip { continue; }
            return count + skip;
        }
        return -1;
    }

    fn order_index_scans<C,Poll>(meter: gs_work::Meter&, context: C&) {
        for n in plan.nodes.len {
            let item = plan.nodes[n];
            if !charge(meter,context,Poll) { return; }
            if item.kind != gs_relational::SORT { continue; }
            let terms = plan.sorts[item.spec].terms;
            if terms.count == 0 || terms.count > 32 { continue; }
            let project = plan.nodes[item.left];
            if project.kind != gs_relational::PROJECT { continue; }
            let projection = plan.projections[project.spec];
            let effects = ordered_projection_effects(project,projection,meter,context,Poll);
            // A former blocking sort can now stop early under LIMIT. Do not
            // change when SQL errors or observable calls in its input occur.
            if effects.may_error || effects.volatility == gs_binder::VOLATILE || effects.external_effects { continue; }
            var scan = plan.nodes[project.left];
            while scan.kind == gs_relational::FILTER {
                if !charge(meter,context,Poll) { return; }
                scan = plan.nodes[scan.left];
            }
            if scan.kind != gs_relational::SCAN { continue; }
            var source = plan.sources[scan.spec];
            var inputs: IndexOrderValue[32] = [IndexOrderValue {};32]; var count: i64 = 0;
            for i in terms.count {
                let output = plain_column(plan.order_terms[terms.start + i].expression);
                let ordinal = field_ordinal(project.fields,output,meter,context,Poll);
                if ordinal < 0 { break; }
                let cached = if projection.index_fields.count == 0 { -1 } else { plan.ids[projection.index_fields.start + ordinal] };
                if cached >= 0 {
                    let physical = field_ordinal(scan.required,cached,meter,context,Poll);
                    if physical < 0 { break; }
                    let term = plan.ids[source.index_projection.start + physical];
                    if term >= 0 { break; }
                    inputs[i] = IndexOrderValue { cached,-1 - term };
                } else {
                    let field = plain_column(plan.ids[projection.expressions.start + ordinal]);
                    if field_ordinal(scan.fields,field,meter,context,Poll) < 0 { break; }
                    inputs[i] = IndexOrderValue { field: field };
                }
                count += 1;
            }
            if workspace.diagnostic.status != 0 { return; }
            if count != terms.count { continue; }
            var direction: i32 = 0;
            if source.bound_count != 0 || projection.index_fields.count != 0 {
                let bytes = gs_catalog::lookup_id(schema,source.index_id);
                let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
                if record.status != 0 { fail(record.status,-1); return; }
                let layout = index_layout(bytes,record,meter,context,Poll);
                if layout.status != 0 { return; }
                direction = index_direction(layout,source,inputs[..count],terms,meter,context,Poll);
            } else {
                // Prefer a complete covering index. Under a small bounded LIMIT
                // with no intermediate filter, a non-covering ordered index avoids
                // scanning and sorting the entire table.
                let wanted = if plan.nodes[project.left].kind == gs_relational::SCAN { bounded_sort_limit(n,meter,context,Poll) } else { -1 };
                let allow_noncovering = wanted > 0 && wanted <= 2000;
                var fallback_id: u64 = 0; var fallback_direction: i32 = 0;
                var positions: i64[1024] = [0;1024];
                for entry in schema.entries {
                    if !charge(meter,context,Poll) { return; }
                    if entry.kind != gs_catalog::INDEX { continue; }
                    let bytes = schema.bytes[entry.offset..entry.offset + entry.length];
                    let record = gs_query_catalog::record_view(bytes,meter,context,Poll);
                    if record.status != 0 { fail(record.status,-1); return; }
                    if gs_page::read_u64(gs_catalog::data(bytes,record,110),0) != source.object_id ||
                       gs_catalog::data(bytes,record,115).len != 0 { continue; }
                    let layout = index_layout(bytes,record,meter,context,Poll);
                    if layout.status != 0 { return; }
                    let matched = index_direction(layout,source,inputs[..count],terms,meter,context,Poll);
                    if matched == 0 { continue; }
                    if !covering_positions(layout,gs_catalog::data(bytes,record,116),scan.required,positions,meter,context,Poll) {
                        if allow_noncovering && fallback_id == 0 { fallback_id = entry.id; fallback_direction = matched; }
                        continue;
                    }
                    if source.index_id != entry.id {
                        attach_covering(source,positions[..scan.required.count],meter,context,Poll);
                        source.index_id = entry.id;
                    }
                    direction = matched; break;
                }
                if direction == 0 && fallback_id != 0 {
                    source.index_id = fallback_id;
                    source.covering = false;
                    direction = fallback_direction;
                }
            }
            if !charge(meter,context,Poll) { return; }
            if direction != 0 {
                source.index_reverse = direction < 0; plan.sources[scan.spec] = source;
                plan.sorts[item.spec].supplied_by_index = true;
            }
        }
    }

    fn token_equal<C,Poll>(a: gs_lexer::Token, b: gs_lexer::Token, meter: gs_work::Meter&, context: C&) -> bool {
        if a.end - a.start != b.end - b.start { return false; }
        for i in a.end - a.start {
            if !charge(meter,context,Poll) { return false; }
            let ac = workspace.source[a.start + i]; let bc = workspace.source[b.start + i];
            if (if a.kind == gs_lexer::IDENTIFIER { gs_parser::lower(ac) } else { ac }) !=
               (if b.kind == gs_lexer::IDENTIFIER { gs_parser::lower(bc) } else { bc }) { return false; }
        }
        return true;
    }

    recursive fn scalar_bytes<C,Poll>(ast: i64, meter: gs_work::Meter&, context: C&) -> u64 {
        if ast < 0 || !charge(meter,context,Poll) || scalar_plan.bound[ast].column >= 0 { return 0; }
        let item = syntax.nodes[ast];
        if item.kind == gs_parser::LITERAL {
            let token = syntax.tokens[item.token];
            return if token.kind == gs_lexer::STRING || token.kind == gs_lexer::BLOB { token.decoded_bytes as u64 } else { 0 };
        }
        var result: u64 = 0; var edge = item.first;
        while edge >= 0 { result += scalar_bytes(syntax.edges[edge].child,meter,context,Poll); edge = syntax.edges[edge].next; }
        return result;
    }

    fn refresh<C,Poll>(arguments: i64, provider: bool, cast_defaults: bool, meter: gs_work::Meter&, context: C&) {
        workspace.discovery_mappings.clear(); workspace.discovery_requests.clear();
        while workspace.learned.len < syntax.nodes.len {
            if !charge(meter,context,Poll) { return; } append(workspace.learned,39,gs_binder::unknown());
        }
        while workspace.node_cache.len < syntax.nodes.len {
            if !charge(meter,context,Poll) { return; } append(workspace.node_cache,53,NodeCache {});
        }
        // AST-indexed replacement avoids rescanning all mappings for every
        // provisional input on each fixed-point pass: O(AST + mappings).
        for i in workspace.mappings.len {
            if !charge(meter,context,Poll) { return; }
            workspace.node_cache[workspace.mappings[i].node].mapping = i;
        }
        for provisional in workspace.inference_mappings {
            if !charge(meter,context,Poll) { return; }
            if workspace.node_cache[provisional.node].mapping < 0 { append(workspace.discovery_mappings,49,provisional); }
        }
        for actual in workspace.mappings {
            if !charge(meter,context,Poll) { return; }
            var mapping = actual; mapping.index = mapping.node; append(workspace.discovery_mappings,49,mapping);
        }
        for request in workspace.inference_requests { append(workspace.discovery_requests,50,request); }
        for request in workspace.scalar_requests { append(workspace.discovery_requests,50,request); }
        for request in workspace.requests { append(workspace.discovery_requests,50,request.scalar); }
        if arguments >= 0 {
            for i in host_arity(arguments,provider,meter,context,Poll) {
                append(workspace.discovery_requests,50,gs_binder::Request { node: host_argument(arguments,i,provider) });
            }
        }
        let columns: gs_binder::ColumnBinding[0] = [];
        if !binder_scratch(workspace.discovery_requests.len,meter,context,Poll) { return; }
        if workspace.diagnostic.status != 0 { return; }
        let result = if cast_defaults {
            gs_binder::constrain_metered(workspace.source,syntax,workspace.discovery_requests,columns,
                workspace.discovery_mappings,scalar_plan,options.scalar,meter,context,Poll)
        } else {
            gs_binder::constrain_hard_metered(workspace.source,syntax,workspace.discovery_requests,columns,
                workspace.discovery_mappings,scalar_plan,options.scalar,meter,context,Poll)
        };
        if result.status != 0 { workspace.diagnostic = result; return; }
        for i in syntax.nodes.len { workspace.learned[i] = scalar_plan.bound[i].descriptor; }
    }

    recursive fn has_window<C,Poll>(ast: i64, meter: gs_work::Meter&, context: C&) -> bool {
        if ast < 0 || !charge(meter,context,Poll) { return false; }
        let item = syntax.nodes[ast];
        if item.kind == gs_parser::SUBQUERY || item.kind == gs_parser::QUERY { return false; }
        if item.kind == gs_parser::CALL && clause(ast,gs_parser::OVER) >= 0 { return true; }
        var edge = item.first;
        while edge >= 0 {
            if has_window(syntax.edges[edge].child,meter,context,Poll) { return true; } edge = syntax.edges[edge].next;
        }
        return false;
    }

    fn derive_effects<C,Poll>(meter: gs_work::Meter&, context: C&) {
        var changed = true;
        while changed {
            changed = false;
            for i in plan.operands.len {
                if !charge(meter,context,Poll) { return; }
                let operand = plan.operands[i];
                if operand.kind == gs_relational::SUBQUERY_INPUT {
                    let effects = gs_binder::combine(operand.effects,plan.nodes[plan.subqueries[operand.source].root].effects);
                    if !same_effects(effects,operand.effects) { plan.operands[i].effects = effects; changed = true; }
                }
            }
            for i in plan.expressions.len {
                let expression = plan.expressions[i]; var effects = expression.effects;
                for j in expression.inputs.count {
                    if !charge(meter,context,Poll) { return; }
                    effects = gs_binder::combine(effects,plan.operands[plan.ids[expression.inputs.start + j]].effects);
                }
                if !same_effects(effects,expression.effects) { plan.expressions[i].effects = effects; changed = true; }
            }
            for i in plan.nodes.len {
                if !charge(meter,context,Poll) { return; }
                let item = plan.nodes[i]; var effects = item.effects;
                if item.left >= 0 { effects = gs_binder::combine(effects,plan.nodes[item.left].effects); }
                if item.right >= 0 { effects = gs_binder::combine(effects,plan.nodes[item.right].effects); }
                if item.kind == gs_relational::FILTER { effects = expression_effect(effects,item.spec); }
                else if item.kind == gs_relational::PROJECT {
                    let expressions = plan.projections[item.spec].expressions;
                    for j in expressions.count {
                        if !charge(meter,context,Poll) { return; } effects = expression_effect(effects,plan.ids[expressions.start + j]);
                    }
                } else if item.kind == gs_relational::JOIN { effects = expression_effect(effects,plan.joins[item.spec].predicate); }
                else if item.kind == gs_relational::GROUP {
                    effects.may_error = true; let group = plan.groups[item.spec];
                    for j in group.keys.count { if !charge(meter,context,Poll) { return; } effects = expression_effect(effects,plan.ids[group.keys.start + j]); }
                    for j in group.aggregates.count {
                        if !charge(meter,context,Poll) { return; } let aggregate = plan.aggregates[plan.ids[group.aggregates.start + j]];
                        effects = expression_effect(expression_effect(effects,aggregate.argument),aggregate.filter);
                    }
                } else if item.kind == gs_relational::WINDOW {
                    effects.may_error = true; let window = plan.windows[item.spec];
                    for j in window.partition.count { if !charge(meter,context,Poll) { return; } effects = expression_effect(effects,plan.ids[window.partition.start + j]); }
                    for j in window.order.count { if !charge(meter,context,Poll) { return; } effects = expression_effect(effects,plan.order_terms[window.order.start + j].expression); }
                    for j in window.calls.count {
                        if !charge(meter,context,Poll) { return; } let call = plan.window_calls[plan.ids[window.calls.start + j]];
                        effects = expression_effect(expression_effect(effects,call.argument),call.filter);
                        effects = expression_effect(expression_effect(effects,call.offset),call.fallback);
                        effects = expression_effect(expression_effect(effects,call.frame_start),call.frame_end);
                    }
                } else if item.kind == gs_relational::SORT {
                    let order = plan.sorts[item.spec].terms;
                    for j in order.count { if !charge(meter,context,Poll) { return; } effects = expression_effect(effects,plan.order_terms[order.start + j].expression); }
                } else if item.kind == gs_relational::LIMIT {
                    let limit = plan.limits[item.spec]; effects = expression_effect(expression_effect(effects,limit.limit),limit.offset);
                } else if item.kind == gs_relational::PROVIDER {
                    let arguments = plan.sources[item.spec].arguments;
                    for j in arguments.count { if !charge(meter,context,Poll) { return; } effects = expression_effect(effects,plan.ids[arguments.start + j]); }
                } else if item.kind == gs_relational::CTE_READ || item.kind == gs_relational::RECURSIVE_READ {
                    let declaration = plan.ctes[plan.cte_reads[item.spec].cte]; effects = gs_binder::combine(effects,plan.nodes[declaration.root].effects);
                    if declaration.is_recursive { effects = gs_binder::combine(effects,plan.nodes[declaration.recursive_root].effects); effects.may_error = true; }
                }
                if !same_effects(effects,item.effects) { plan.nodes[i].effects = effects; changed = true; }
            }
        }
        for i in plan.ctes.len {
            if !charge(meter,context,Poll) { return; }
            let declaration = plan.ctes[i]; plan.ctes[i].effects = plan.nodes[declaration.root].effects;
            if declaration.is_recursive { plan.ctes[i].effects = gs_binder::combine(plan.ctes[i].effects,plan.nodes[declaration.recursive_root].effects); }
        }
    }

    fn expression_effect(effects: gs_binder::Effects, expression: i64) -> gs_binder::Effects {
        return if expression < 0 { effects } else { gs_binder::combine(effects,plan.expressions[expression].effects) };
    }

    fn record_reference<C,Poll>(ast: i64, object: u64, column: u64, descriptor: gs_value::Type, meter: gs_work::Meter&, context: C&) {
        if object == 0 { return; }
        for i in workspace.bindings.len {
            if !charge(meter,context,Poll) { return; }
            let binding = workspace.bindings[i]; if binding.node != ast { continue; }
            if binding.object_id != object || binding.column_id != column { fail(gs_catalog::CORRUPT,ast); return; }
            workspace.bindings[i].used = true;
        }
        append(workspace.references,52,gs_query_catalog::Binding { node: ast, object_id: object, column_id: column, descriptor: descriptor, used: true });
    }

    fn finish_group<C,Poll>(block_id: i64, meter: gs_work::Meter&, context: C&) {
        let group_index = workspace.blocks[block_id].group; if group_index < 0 { return; }
        let aggregate_start = plan.ids.len;
        for i in plan.aggregates.len {
            if !charge(meter,context,Poll) { return; }
            if workspace.aggregate_ids[i] == block_id { append(plan.ids,17,i); }
        }
        plan.groups[group_index].aggregates = ids(aggregate_start);
        let keys = plan.groups[group_index].key_fields; let aggregates = plan.groups[group_index].aggregates; let fields_start = plan.ids.len;
        for i in keys.count { append(plan.ids,17,plan.ids[keys.start + i]); }
        for i in aggregates.count { append(plan.ids,17,plan.aggregates[plan.ids[aggregates.start + i]].output); }
        let fields = ids(fields_start);
        for i in plan.nodes.len {
            if !charge(meter,context,Poll) { return; }
            let item = plan.nodes[i];
            if item.kind == gs_relational::GROUP && item.spec == group_index { plan.nodes[i].fields = fields; }
            else if item.kind == gs_relational::FILTER && item.left >= 0 &&
                plan.nodes[item.left].kind == gs_relational::GROUP && plan.nodes[item.left].spec == group_index { plan.nodes[i].fields = fields; }
            else if item.kind == gs_relational::WINDOW {
                let specification = plan.windows[item.spec]; let call = plan.ids[specification.calls.start];
                if workspace.windows[call].block_id != block_id { continue; }
                let source = plan.nodes[item.left].fields; let start = plan.ids.len;
                for j in source.count { append(plan.ids,17,plan.ids[source.start + j]); }
                for j in specification.calls.count { append(plan.ids,17,plan.window_calls[plan.ids[specification.calls.start + j]].output); }
                plan.nodes[i].fields = ids(start);
            }
        }
    }

    fn literal<C,Poll>(ast: i64, meter: gs_work::Meter&, context: C&) -> gs_value::ValueResult {
        while workspace.literals.len <= ast {
            if !charge(meter,context,Poll) { return gs_value::ValueResult { status: workspace.diagnostic.status }; }
            append(workspace.literals,54,LiteralCache {});
        }
        if !workspace.literals[ast].ready {
            let item = syntax.nodes[ast]; let start = workspace.literal_bytes.len;
            if !reserve_scratch(start as u64 + (item.end - item.start) as u64 + 64,62) { return gs_value::ValueResult { status: LIMIT }; }
            let decoded = gs_literal::decode_metered(workspace.source,syntax,ast,workspace.literal_bytes,scalar_plan.bound[ast].descriptor,false,meter,context,Poll);
            if decoded.status != 0 { return decoded; }
            workspace.literals[ast] = LiteralCache { ready: true, value: gs_binder::Constant { descriptor: decoded.value.descriptor,
                is_null: decoded.value.is_null, integer: decoded.value.integer, real: decoded.value.real, start: start, end: workspace.literal_bytes.len } };
        }
        let item = workspace.literals[ast].value;
        return gs_value::ValueResult { value: gs_value::Value { descriptor: item.descriptor, is_null: item.is_null,
            integer: item.integer, real: item.real, bytes: workspace.literal_bytes[item.start..item.end] } };
    }

    fn star_fields<C,Poll>(lexical: i64, qualifier: gs_relational::Span, ast: i64,
        meter: gs_work::Meter&, context: C&) -> gs_relational::Span {
        var current = lexical;
        while current >= 0 {
            for relation in workspace.relations {
                if !charge(meter,context,Poll) { return gs_relational::Span {}; }
                if relation.scope == current && same(relation.qualifier,qualifier) { return relation.fields; }
            }
            current = workspace.scopes[current].parent;
        }
        fail(NAME,ast); return gs_relational::Span {};
    }

    fn identifier<C,Poll>(ast: i64, spelling: const u8[:], meter: gs_work::Meter&, context: C&) -> bool {
        return ast >= 0 && equal(text(name(ast,meter,context,Poll)),spelling);
    }

    fn same_window<C,Poll>(a: gs_relational::Window, b: gs_relational::Window, meter: gs_work::Meter&, context: C&) -> bool {
        if a.partition.count != b.partition.count || a.order.count != b.order.count { return false; }
        for i in a.partition.count {
            let ae = plan.ids[a.partition.start + i]; let be = plan.ids[b.partition.start + i];
            let effects = gs_binder::combine(plan.expressions[ae].effects,plan.expressions[be].effects);
            if effects.volatility == gs_binder::VOLATILE || effects.external_effects ||
               !equivalent(requested_ast(workspace,ae),requested_ast(workspace,be),meter,context,Poll) { return false; }
        }
        for i in a.order.count {
            let ae = plan.order_terms[a.order.start + i]; let be = plan.order_terms[b.order.start + i];
            let effects = gs_binder::combine(plan.expressions[ae.expression].effects,plan.expressions[be.expression].effects);
            if ae.descending != be.descending || ae.nulls_first != be.nulls_first || effects.volatility == gs_binder::VOLATILE || effects.external_effects ||
               !equivalent(requested_ast(workspace,ae.expression),requested_ast(workspace,be.expression),meter,context,Poll) { return false; }
        }
        return true;
    }

    fn merge_windows<C,Poll>(meter: gs_work::Meter&, context: C&) {
        for i in plan.nodes.len {
            if !charge(meter,context,Poll) { return; }
            while plan.nodes[i].kind == gs_relational::WINDOW && plan.nodes[i].left >= 0 &&
                  plan.nodes[plan.nodes[i].left].kind == gs_relational::WINDOW {
                let left_node = plan.nodes[plan.nodes[i].left]; let right_node = plan.nodes[i];
                let left = plan.windows[left_node.spec]; let right = plan.windows[right_node.spec];
                if !same_window(left,right,meter,context,Poll) { break; }
                let start = plan.ids.len;
                for j in left.calls.count { if !charge(meter,context,Poll) { return; } append(plan.ids,17,plan.ids[left.calls.start + j]); }
                for j in right.calls.count { if !charge(meter,context,Poll) { return; } append(plan.ids,17,plan.ids[right.calls.start + j]); }
                plan.windows[right_node.spec].calls = ids(start); plan.nodes[i].left = left_node.left;
            }
        }
    }

    fn persisting() -> bool {
        if options.persisted { return true; }
        for view in workspace.views { if view.active { return true; } } return false;
    }

    fn discard_hidden_order<C,Poll>(ast: i64, meter: gs_work::Meter&, context: C&) {
        for i in plan.nodes.len {
            if !charge(meter,context,Poll) { return; }
            let item = plan.nodes[i]; var kept: i64 = 0;
            for j in item.fields.count {
                if !charge(meter,context,Poll) { return; }
                let id = plan.ids[item.fields.start + j];
                if plan.fields[id].visible || workspace.origins[id].node != ast { kept += 1; }
            }
            if kept == item.fields.count { continue; }
            let pairs = allocate(2 * kept,meter,context,Poll); if workspace.diagnostic.status != 0 { return; }
            var index: i64 = 0;
            for j in item.fields.count {
                if !charge(meter,context,Poll) { return; }
                let id = plan.ids[item.fields.start + j]; if !plan.fields[id].visible && workspace.origins[id].node == ast { continue; }
                workspace.scratch[pairs + 2 * index] = id;
                if item.kind == gs_relational::PROJECT { workspace.scratch[pairs + 2 * index + 1] = plan.ids[plan.projections[item.spec].expressions.start + j]; }
                index += 1;
            }
            plan.nodes[i].fields = output_fields(pairs,kept,meter,context,Poll);
            if item.kind == gs_relational::PROJECT { plan.projections[item.spec].expressions = output_expressions(pairs,kept,meter,context,Poll); }
        }
    }

    fn trim_analytics<C,Poll>(meter: gs_work::Meter&, context: C&) {
        for i in plan.groups.len {
            let calls = plan.groups[i].aggregates; let start = plan.ids.len;
            for j in calls.count {
                if !charge(meter,context,Poll) { return; }
                let id = plan.ids[calls.start + j]; if workspace.live_fields[plan.aggregates[id].output] { append(plan.ids,17,id); }
            }
            plan.groups[i].aggregates = ids(start);
        }
        for i in plan.nodes.len {
            if !charge(meter,context,Poll) { return; }
            let item = plan.nodes[i];
            if item.kind == gs_relational::WINDOW {
                let calls = plan.windows[item.spec].calls; let start = plan.ids.len;
                for j in calls.count {
                    if !charge(meter,context,Poll) { return; }
                    let id = plan.ids[calls.start + j]; if workspace.live_fields[plan.window_calls[id].output] { append(plan.ids,17,id); }
                }
                let kept = ids(start);
                if kept.count == 0 {
                    // Keep unused metadata IDs stable, but remove this stage from
                    // every executable edge. Its key expressions never run.
                    for k in plan.nodes.len {
                        if !charge(meter,context,Poll) { return; }
                        if plan.nodes[k].left == i { plan.nodes[k].left = item.left; }
                        if plan.nodes[k].right == i { plan.nodes[k].right = item.left; }
                    }
                    for k in plan.subqueries.len { if plan.subqueries[k].root == i { plan.subqueries[k].root = item.left; } }
                    for k in plan.ctes.len {
                        if plan.ctes[k].root == i { plan.ctes[k].root = item.left; }
                        if plan.ctes[k].recursive_root == i { plan.ctes[k].recursive_root = item.left; }
                    }
                } else { plan.windows[item.spec].calls = kept; }
            }
            if item.kind == gs_relational::PROJECT { continue; }
            let start = plan.ids.len;
            for j in item.fields.count {
                if !charge(meter,context,Poll) { return; }
                let id = plan.ids[item.fields.start + j]; let kind = plan.operands[plan.fields[id].operand].kind;
                if (kind != gs_relational::AGGREGATE_INPUT && kind != gs_relational::WINDOW_INPUT) || workspace.live_fields[id] { append(plan.ids,17,id); }
            }
            plan.nodes[i].fields = ids(start);
        }
    }
    if scalar_only {
        if workspace.source.len != 0 || syntax.nodes.len == 0 || plan.root >= 0 || plan.expressions.len != 0 ||
           !gs_relational::contains(input_fields,plan.ids.len) || !gs_relational::contains(source_targets,plan.ids.len) ||
           source_query < -1 || source_query >= syntax.nodes.len ||
           (source_query >= 0 && syntax.nodes[source_query].kind != gs_parser::QUERY) ||
           (source_query < 0 && source_targets.count != 0) || !gs_host::lease_valid(broker,lease,0) {
            return gs_binder::Diagnostic { status: MISUSE },gs_relational::Span {};
        }
        for i in source_targets.count {
            let id = plan.ids[source_targets.start + i];
            if id < 0 || id >= plan.fields.len || !gs_value::valid_type(plan.fields[id].descriptor) {
                return gs_binder::Diagnostic { status: MISUSE },gs_relational::Span {};
            }
        }

        if !reserve_scratch(gs_parser::storage_bytes(syntax),59) { return workspace.diagnostic,gs_relational::Span {}; }
        adopt(plan.bytes,0); adopt(plan.fields,1); adopt(plan.operands,3); adopt(plan.ids,17);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        for byte in sql {
            if !charge(meter,context,Poll) { return workspace.diagnostic,gs_relational::Span {}; } append(workspace.source,18,byte);
        }
        while workspace.origins.len < plan.fields.len {
            if !charge(meter,context,Poll) { return workspace.diagnostic,gs_relational::Span {}; } append(workspace.origins,2,Origin {});
        }
        preliminary(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        metadata(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        let lexical = scope(-1,input_fields);
        let root = if source_query >= 0 { query(source_query,lexical,meter,context,Poll) } else { -1 };
        if source_query >= 0 && (root < 0 || workspace.diagnostic.status != 0) { return workspace.diagnostic,gs_relational::Span {}; }
        if source_targets.count != 0 {
            let outputs = plan.nodes[root].fields;
            if outputs.count != source_targets.count { return gs_binder::Diagnostic { status: TYPE, node: source_query },gs_relational::Span {}; }
            for i in outputs.count {
                let reference = input(plan.ids[outputs.start + i],syntax.nodes[source_query].token,lexical);
                let target = plan.fields[plan.ids[source_targets.start + i]].descriptor;
                append(workspace.scalar_requests,10,gs_binder::Request { node: reference, context: target, assignment: true });
            }
        }
        // Resolve embedded subqueries/calls first; their programs precede the
        // contiguous caller-request span and still join the same solver graph.
        for request in requests { scalar(request.node,lexical,allowed,meter,context,Poll); }
        let start = plan.expressions.len;
        for request in requests {
            let expression_id = append(plan.expressions,7,gs_relational::Expression {});
            append(workspace.requests,8,Request { scalar: request, expression: expression_id, scope: lexical });
        }
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        resolve_hosts(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        bind_all(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        push_filters(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        access_paths(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        reorder_joins(root,meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        compile_scalars(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        let expressions = gs_relational::Span { start,requests.len };
        derive_effects(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        merge_windows(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        prune(root,meter,context,expressions,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        project_index_values(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        cover_index_scans(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        order_index_scans(meter,context,Poll);
        if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
        plan.schema_epoch = options.schema_epoch; plan.function_epoch = options.function_epoch; plan.root = root;
        return workspace.diagnostic,expressions;
    }
    if plan.root >= 0 || plan.nodes.len != 0 || plan.expressions.len != 0 || plan.fields.len != 0 || plan.operands.len != 0 ||
       plan.ids.len != 0 || plan.bytes.len != 0 || workspace.source.len != 0 || (!parsed_query && syntax.nodes.len != 0) ||
       (parsed_query && (syntax.statement < 0 || syntax.statement >= syntax.nodes.len)) ||
       !gs_host::lease_valid(broker,lease,0) { return gs_binder::Diagnostic { status: MISUSE },gs_relational::Span {}; }
    if options.parse.sql_bytes < 0 || options.parse.sql_bytes > 1048576 { return gs_binder::Diagnostic { status: MISUSE },gs_relational::Span {}; }
    if sql.len > options.parse.sql_bytes { return gs_binder::Diagnostic { status: LIMIT },gs_relational::Span {}; }
    var limits = options.parse;
    {

        for byte in sql { if !charge(meter,context,Poll) { return workspace.diagnostic,gs_relational::Span {}; } append(workspace.source,18,byte); }
        if !reserve_scratch(gs_parser::storage_bytes(syntax),59) { return workspace.diagnostic,gs_relational::Span {}; }
        limits = parser_limits(59);
    }
    if !parsed_query {
        let parsed = gs_parser::parse_metered(workspace.source,syntax,limits,meter,context,Poll);
        if !reserve_scratch(gs_parser::storage_bytes(syntax),59) { return workspace.diagnostic,gs_relational::Span {}; }
        if parsed.status != 0 { return gs_binder::Diagnostic { status: parsed.status, start: parsed.start, end: parsed.end, subcode: parsed.subcode },gs_relational::Span {}; }
    }
    let statement = syntax.statement;
    if syntax.nodes[statement].kind != gs_parser::QUERY { return gs_binder::Diagnostic { status: MISUSE },gs_relational::Span {}; }
    if manifest.len != 0 {
        if !load_manifest(manifest,syntax,statement,0,meter,context,Poll) { return workspace.diagnostic,gs_relational::Span {}; }
    }
    preliminary(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    metadata(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    let root = query(statement,-1,meter,context,Poll);
    if root < 0 || workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    resolve_hosts(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    bind_all(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    for binding in workspace.bindings {
        if !binding.used { return gs_binder::Diagnostic { status: gs_catalog::CORRUPT, node: binding.node },gs_relational::Span {}; }
        if binding.column_id != gs_catalog::MAX_ID && !gs_cast::identical(scalar_plan.bound[binding.node].descriptor,binding.descriptor) {
            return gs_binder::Diagnostic { status: TYPE, node: binding.node, start: syntax.nodes[binding.node].start, end: syntax.nodes[binding.node].end },gs_relational::Span {};
        }
    }
    push_filters(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    access_paths(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    reorder_joins(root,meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    compile_scalars(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    derive_effects(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    merge_windows(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    prune(root,meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    project_index_values(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    cover_index_scans(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    order_index_scans(meter,context,Poll);
    if workspace.diagnostic.status != 0 { return workspace.diagnostic,gs_relational::Span {}; }
    plan.schema_epoch = options.schema_epoch; plan.function_epoch = options.function_epoch; plan.root = root;
    return workspace.diagnostic,gs_relational::Span {};
}
