import .relational;
import .spool;
import .query_rows;
import .query_order;
import .query_join;
import .query_sort;
import .vector_pool;
namespace gs_query_execute;

// All ports are static generic arguments, never retained function pointers.
// Cursor identity is scoped to this runtime/invocation pair; zero is invalid.
struct Identity { runtime: u64 = 0, invocation: u64 = 0 }
struct Diagnostic {
    status: i32 = 0, secondary: i32 = 0, native_status: i32 = 0, subcode: u32 = 0,
    error: gs_native::Error = gs_native::Error {},
    secondary_subcode: u32 = 0, secondary_native_status: i32 = 0,
    secondary_error: gs_native::Error = gs_native::Error {},
    required: u64 = 0, available: u64 = 0
}
// Numeric loan into a source's immutable projection window. The consumer
// drains or discards it before the next source request or close.
struct SourceBatch { cursor: u64 = 0, first: i64 = 0, rows: i64 = 0 }
// Discard is the required prefix of rows that downstream OFFSETs will consume
// without returning. It is included in rows, not additional read-ahead.
struct Demand { rows: u64 = 1, discard: u64 = 0, columnar: bool = false }
struct Opened {
    diagnostic: Diagnostic = Diagnostic {}, cursor: u64 = 0, filtered: bool = false, projected: i64 = -1,
    batch_output: bool = false
}
struct Pulled {
    diagnostic: Diagnostic = Diagnostic {}, done: bool = false,
    bytes: i64 = 0, required: i64 = 0, batch: SourceBatch = SourceBatch {},
    validated: bool = false, empty_count: u64 = 0,
    batch_rows: i64 = 0, batch_cols: i64 = 0, batch_stride: i64 = 0
}
// Open(context,identity,node_id,node,source,args,meter,Poll)->Opened.
// Next(context,identity,cursor,buffer,meter,demand,Poll)->Pulled writes one
// canonical row or returns a negotiated retained projection batch. On a loan
// it checks the reached discard prefix exactly as canonical row sizing would.
// A short row buffer reports required > buffer.len without advancing.
// Close(context,identity,cursor,primary)->Diagnostic is called once after every
// successful Open, including DONE, cancellation and failure; preserve primary
// status and use secondary for cleanup failure. No allocation is permitted.
// Call(context,identity,registry_id,function_id,args,descriptor,arena,meter,Poll)
// ->gs_expression::InputResult copies variable output into the supplied arena.
// Poll(context)->i32 is the common gs_work polling contract.
// Open receives already evaluated typed arguments. Ports own source algorithms
// only (native rows/provider callbacks); relational algorithms remain Goose.
// INDEXED INNER/LEFT probes evaluate right SCAN arguments against the current
// left row and open/close one cursor per outer row. REFERENCE instead opens
// that source as a full scan (index_id=0, no physical bound arguments).
// Algorithm references: PostgreSQL's hybrid hash join detects nonshrinking
// batches (https://github.com/postgres/postgres/blob/master/src/backend/executor/nodeHashjoin.c).
// This executor caps partition depth at four, then uses external sort and a
// bounded equal-group Cartesian walk; hash memory is O(grant), expected
// in-memory work O(build + probe + candidate pairs).
// Balanced bounded-fan-in merge and streaming final merge follow
// https://github.com/postgres/postgres/blob/master/src/backend/utils/sort/tuplesort.c:
// O(N log N) comparisons, O(fan-in * maximum row width) merge heads, Top K
// O(N log K) comparisons when its complete admitted heap fits.
// Shared compatible window ordering and indexed spill-backed partitions follow
// https://github.com/postgres/postgres/blob/master/src/backend/executor/nodeWindowAgg.c.
// Peer/ranking and exact prefix/sliding passes are linear; bounded extrema use
// an admitted monotone deque, otherwise bounded rescan. Floating frames rescan
// rather than subtract rounded partial sums (O(N * frame width) worst case).

const MISUSE: i32 = 1016;
const LIMIT: i32 = 1011;
const RANGE: i32 = 1005;
// include/goossql_types.h: GS_SUBCODE_SCALAR_CARDINALITY under GS_RANGE.
const SCALAR_CARDINALITY: u32 = 1;
// A legal 64-input left-deep join needs 64 frames before counting SELECT
// operators. The configurable execution guard is separate from the FROM cap.
const DEFAULT_NESTING: i64 = 128;
struct Options {
    memory_bytes: i64 = 262144, hard_row_bytes: i64 = gs_value::MAX_ROW_BYTES,
    expression_bytes: i64 = 65536, nesting: i64 = DEFAULT_NESTING,
    recursive_rows: u64 = 1000000, recursive_iterations: u64 = 1000,
    temp_parent: u64 = 0, hash_key0: u64 = 0, hash_key1: u64 = 0,
    reference: bool = false, merge_fan_in: i64 = 16
}
// Cells never retain a borrowed byte origin. Variable results are offsets in
// the node's append-owned scratch slab, rehydrated only immediately before use.
struct Cell {
    descriptor: gs_value::Type = gs_value::Type {}, is_null: bool = true,
    integer: i64 = 0, real: f64 = 0.0, offset: i64 = 0, length: i64 = 0
}
struct Pair {
    left: gs_query_rows::Handle = gs_query_rows::Handle {},
    right: gs_query_rows::Handle = gs_query_rows::Handle {},
    pending_left: gs_query_rows::Handle = gs_query_rows::Handle {},
    pending_right: gs_query_rows::Handle = gs_query_rows::Handle {},
    depth: i64 = 0, parent_rows: u64 = 0
}
struct Presence {
    active: gs_query_rows::Handle = gs_query_rows::Handle {},
    carry: gs_query_rows::Handle = gs_query_rows::Handle {},
    pending: gs_query_rows::Handle = gs_query_rows::Handle {},
    hash: gs_query_join::Handle = gs_query_join::Handle {}, capacity: i64 = 0, tiers: i64 = 0,
    staged_hash: gs_query_join::Handle = gs_query_join::Handle {},
    // Binary tiers are bounded by the signed 64-bit hard row count.
    runs: gs_query_rows::Handle[64] = [gs_query_rows::Handle {};64]
}
struct State {
    phase: u8 = 0, done: bool = false, cursor: u64 = 0,
    closed: bool = false,
    row: u64 = 0, inner: u64 = 0, emitted: u64 = 0,
    matched: bool = false, limit: u64 = 0, offset: u64 = 0,
    output_types_ready: bool = false, mapping_ready: bool = false, forward_row: bool = false,
    source_filtered: bool = false, source_projected: i64 = -1,
    source_batch_output: bool = false,
    bitmap_ready: bool = false, marks_sorted: bool = false, marker_rows: u64 = 0,
    cleanup_epoch: u64 = 0, cleanup_next: i64 = -1, empty_left: bool = false,
    output: gs_slab::Handle = gs_slab::Handle {}, output_bytes: i64 = 0,
    output_directory: gs_value::RowDirectory = gs_value::RowDirectory {},
    scratch: gs_slab::Handle = gs_slab::Handle {}, scratch_used: i64 = 0,
    cells: gs_relational::Span = gs_relational::Span {},
    types: gs_relational::Span = gs_relational::Span {},
    keys: gs_relational::Span = gs_relational::Span {},
    indices: gs_relational::Span = gs_relational::Span {},
    pairs: gs_relational::Span = gs_relational::Span {},
    presences: gs_relational::Span = gs_relational::Span {}, source_outer: i64 = -1,
    window_results: gs_relational::Span = gs_relational::Span {},
    hash: gs_query_join::Handle = gs_query_join::Handle {},
    probe: gs_query_join::Cursor = gs_query_join::Cursor {},
    sort: gs_query_sort::Handle = gs_query_sort::Handle {},
    store: gs_query_rows::Handle = gs_query_rows::Handle {},
    auxiliary: gs_query_rows::Handle = gs_query_rows::Handle {},
    extra: gs_query_rows::Handle = gs_query_rows::Handle {},
    previous: gs_slab::Handle = gs_slab::Handle {}, previous_bytes: i64 = 0,
    extremum_first: gs_slab::Handle = gs_slab::Handle {},
    extremum_second: gs_slab::Handle = gs_slab::Handle {},
    window_first: gs_slab::Handle = gs_slab::Handle {}, window_second: gs_slab::Handle = gs_slab::Handle {},
    agg_base: i64 = 0, agg_groups: i64 = 0, agg_capacity: i64 = 0,
    agg_overflow: bool = false, agg_streaming: bool = false,
    sort_direct: bool = false, sort_identity: bool = false,
    flat_active: bool = false, flat_count: i64 = 0, flat_cap: i64 = 0,
    agg_int1: bool = false, join_int1: bool = false, join_inline_col: i8 = -1,
    join_no_store: bool = false,
    distinct_int: u8 = 0, window_stream: bool = false,
    fast_proj: bool = false, fast_join_map: bool = false, fast_cols: i8[8] = [0;8],
    fast_filter: u8 = 0, ff_col: i16 = 0, ff_cols: i16 = 0, ff_op0: u16 = 0, ff_op1: u16 = 0,
    ff_c0: i64 = 0, ff_c1: i64 = 0,
    batch_pos: i64 = 0, batch_rows: i64 = 0, batch_cols: i64 = 0, batch_stride: i64 = 0, batch_scan: i64 = -1
}
struct EvalFrame {
    registers: gs_relational::Span = gs_relational::Span {},
    inputs: gs_relational::Span = gs_relational::Span {},
    arguments: gs_relational::Span = gs_relational::Span {},
    arena: gs_slab::Handle = gs_slab::Handle {},
    input: gs_slab::Handle = gs_slab::Handle {},
    input_map: gs_relational::Span = gs_relational::Span {}, input_epoch: i64 = 0,
    result_register: i64 = -1
}
struct Invocation {
    states: i64 = 0, ctes: i64 = 0, outer: i64 = -1,
    recursive_cte: i64 = -1, root: i64 = -1, ready: bool = false,
    frontier: gs_query_rows::Handle = gs_query_rows::Handle {}
}
struct CteState {
    phase: u8 = 0, rows: u64 = 0, iterations: u64 = 0,
    owner_state: i64 = -1, body_invocation: i64 = -1,
    result: gs_query_rows::Handle = gs_query_rows::Handle {},
    frontier: gs_query_rows::Handle = gs_query_rows::Handle {},
    next: gs_query_rows::Handle = gs_query_rows::Handle {}
}
struct ExecutionFrame {
    invocation: i64 = 0, node: i64 = 0, demand: Demand = Demand {}, child_demand: Demand = Demand {},
    child_invocation: i64 = -1, child_node: i64 = -1, child_ready: bool = false, child_status: i32 = 0
}
struct WindowResult { store: gs_query_rows::Handle = gs_query_rows::Handle {}, max_bytes: i64 = 0 }
struct WindowAccess { state: i64 = 0, first: i64 = 0, rows: i64 = 0, column: i64 = 0, output: i64 = 0 }
const EXECUTION_LANES: i64 = 23;
const CURSOR_CHARGE: u64 = 8192;
struct Control {
    identity: Identity = Identity {},
    owner: gs_memory::Handle = gs_memory::Handle {},
    options: Options = Options {},
    active: bool = false,
    ended: bool = false,
    started: bool = false,
    diagnostic: Diagnostic = Diagnostic {},
    growth: gs_slab::Handle = gs_slab::Handle {},
    cleanup_epoch: u64 = 0,
    eval_depth: i64 = 0,
    stack_used: i64 = 0,
    executing: i64 = -1,
    request_invocation: i64 = -1,
    request_node: i64 = -1,
    single_pass_provider: i64 = -1,
    source_filter: i64 = -1,
    source_projection: i64 = -1,
}
struct CursorSlot {
    generation: u64 = 0, active: bool = false, next_free: i64 = -1,
    lease_owner: gs_memory::Handle = gs_memory::Handle {},
    charge_owner: gs_memory::RetainedOwner = gs_memory::RetainedOwner {},
    control: Control = Control {},
    regions: gs_vector_pool::Region[23] = [gs_vector_pool::Region {};23]
}
// Persistent borrowed contexts live inside the SAME root as their referents.
// They are not temporary wrappers and are never copied per executor call.
struct Runtime {
    identity: Identity&,
    owner: gs_memory::Handle&,
    options: Options&,
    active: bool&,
    ended: bool&,
    started: bool&,
    diagnostic: Diagnostic&,
    growth: gs_slab::Handle&,
    cleanup_epoch: u64&,
    eval_depth: i64&,
    stack_used: i64&,
    executing: i64&,
    request_invocation: i64&,
    request_node: i64&,
    single_pass_provider: i64&,
    source_filter: i64&,
    source_projection: i64&,
    frames: ExecutionFrame[:],
    frames_vector: gs_vector_pool::Vector<ExecutionFrame>,
    states: State[:],
    states_vector: gs_vector_pool::Vector<State>,
    cells: Cell[:],
    cells_vector: gs_vector_pool::Vector<Cell>,
    values: gs_value::Value[:],
    values_vector: gs_vector_pool::Vector<gs_value::Value>,
    types: gs_value::Type[:],
    types_vector: gs_vector_pool::Vector<gs_value::Type>,
    keys: gs_query_order::Key[:],
    keys_vector: gs_vector_pool::Vector<gs_query_order::Key>,
    indices: i64[:],
    indices_vector: gs_vector_pool::Vector<i64>,
    pairs: Pair[:],
    pairs_vector: gs_vector_pool::Vector<Pair>,
    presences: Presence[:],
    presences_vector: gs_vector_pool::Vector<Presence>,
    window_results: WindowResult[:],
    window_results_vector: gs_vector_pool::Vector<WindowResult>,
    deque: i64[:],
    deque_vector: gs_vector_pool::Vector<i64>,
    evals: EvalFrame[:],
    evals_vector: gs_vector_pool::Vector<EvalFrame>,
    registers: gs_value::Value[:],
    registers_vector: gs_vector_pool::Vector<gs_value::Value>,
    defined: bool[:],
    defined_vector: gs_vector_pool::Vector<bool>,
    constants: gs_value::Value[:],
    constants_vector: gs_vector_pool::Vector<gs_value::Value>,
    input_types: gs_value::Type[:],
    input_types_vector: gs_vector_pool::Vector<gs_value::Type>,
    arguments: gs_value::Value[:],
    arguments_vector: gs_vector_pool::Vector<gs_value::Value>,
    parameter_types: gs_value::Type[:],
    parameter_types_vector: gs_vector_pool::Vector<gs_value::Type>,
    fixed: i64[:],
    fixed_vector: gs_vector_pool::Vector<i64>,
    expression_arena: u8[:],
    expression_arena_vector: gs_vector_pool::Vector<u8>,
    invocations: Invocation[:],
    invocations_vector: gs_vector_pool::Vector<Invocation>,
    ctes: CteState[:],
    ctes_vector: gs_vector_pool::Vector<CteState>,
    agg_states: gs_aggregate::State[:],
    agg_states_vector: gs_vector_pool::Vector<gs_aggregate::State>,
}
struct CursorHandle {
    pool: u64 = 0, index: i64 = -1, generation: u64 = 0,
    owner: gs_memory::Handle = gs_memory::Handle {}
}
struct RuntimeAllocation { status: i32 = 0, handle: CursorHandle = CursorHandle {} }
root struct Pool {
    identity: u64 = 0, broker: u64 = 0, ready: bool = false, closed: bool = false,
    next_generation: u64 = 1, free_runtime: i64 = -1,
    records: CursorSlot[>..] = [], contexts: Runtime[>..] = [],
    frames_storage: gs_vector_pool::Storage<ExecutionFrame> = gs_vector_pool::Storage<ExecutionFrame> {},
    frames_index: gs_vector_pool::Index<ExecutionFrame> = gs_vector_pool::Index<ExecutionFrame> {},
    frames_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    states_storage: gs_vector_pool::Storage<State> = gs_vector_pool::Storage<State> {},
    states_index: gs_vector_pool::Index<State> = gs_vector_pool::Index<State> {},
    states_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    cells_storage: gs_vector_pool::Storage<Cell> = gs_vector_pool::Storage<Cell> {},
    cells_index: gs_vector_pool::Index<Cell> = gs_vector_pool::Index<Cell> {},
    cells_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    values_storage: gs_vector_pool::Storage<gs_value::Value> = gs_vector_pool::Storage<gs_value::Value> {},
    values_index: gs_vector_pool::Index<gs_value::Value> = gs_vector_pool::Index<gs_value::Value> {},
    values_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    types_storage: gs_vector_pool::Storage<gs_value::Type> = gs_vector_pool::Storage<gs_value::Type> {},
    types_index: gs_vector_pool::Index<gs_value::Type> = gs_vector_pool::Index<gs_value::Type> {},
    types_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    keys_storage: gs_vector_pool::Storage<gs_query_order::Key> = gs_vector_pool::Storage<gs_query_order::Key> {},
    keys_index: gs_vector_pool::Index<gs_query_order::Key> = gs_vector_pool::Index<gs_query_order::Key> {},
    keys_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    indices_storage: gs_vector_pool::Storage<i64> = gs_vector_pool::Storage<i64> {},
    indices_index: gs_vector_pool::Index<i64> = gs_vector_pool::Index<i64> {},
    indices_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    pairs_storage: gs_vector_pool::Storage<Pair> = gs_vector_pool::Storage<Pair> {},
    pairs_index: gs_vector_pool::Index<Pair> = gs_vector_pool::Index<Pair> {},
    pairs_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    presences_storage: gs_vector_pool::Storage<Presence> = gs_vector_pool::Storage<Presence> {},
    presences_index: gs_vector_pool::Index<Presence> = gs_vector_pool::Index<Presence> {},
    presences_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    window_results_storage: gs_vector_pool::Storage<WindowResult> = gs_vector_pool::Storage<WindowResult> {},
    window_results_index: gs_vector_pool::Index<WindowResult> = gs_vector_pool::Index<WindowResult> {},
    window_results_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    deque_storage: gs_vector_pool::Storage<i64> = gs_vector_pool::Storage<i64> {},
    deque_index: gs_vector_pool::Index<i64> = gs_vector_pool::Index<i64> {},
    deque_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    evals_storage: gs_vector_pool::Storage<EvalFrame> = gs_vector_pool::Storage<EvalFrame> {},
    evals_index: gs_vector_pool::Index<EvalFrame> = gs_vector_pool::Index<EvalFrame> {},
    evals_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    registers_storage: gs_vector_pool::Storage<gs_value::Value> = gs_vector_pool::Storage<gs_value::Value> {},
    registers_index: gs_vector_pool::Index<gs_value::Value> = gs_vector_pool::Index<gs_value::Value> {},
    registers_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    defined_storage: gs_vector_pool::Storage<bool> = gs_vector_pool::Storage<bool> {},
    defined_index: gs_vector_pool::Index<bool> = gs_vector_pool::Index<bool> {},
    defined_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    constants_storage: gs_vector_pool::Storage<gs_value::Value> = gs_vector_pool::Storage<gs_value::Value> {},
    constants_index: gs_vector_pool::Index<gs_value::Value> = gs_vector_pool::Index<gs_value::Value> {},
    constants_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    input_types_storage: gs_vector_pool::Storage<gs_value::Type> = gs_vector_pool::Storage<gs_value::Type> {},
    input_types_index: gs_vector_pool::Index<gs_value::Type> = gs_vector_pool::Index<gs_value::Type> {},
    input_types_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    arguments_storage: gs_vector_pool::Storage<gs_value::Value> = gs_vector_pool::Storage<gs_value::Value> {},
    arguments_index: gs_vector_pool::Index<gs_value::Value> = gs_vector_pool::Index<gs_value::Value> {},
    arguments_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    parameter_types_storage: gs_vector_pool::Storage<gs_value::Type> = gs_vector_pool::Storage<gs_value::Type> {},
    parameter_types_index: gs_vector_pool::Index<gs_value::Type> = gs_vector_pool::Index<gs_value::Type> {},
    parameter_types_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    fixed_storage: gs_vector_pool::Storage<i64> = gs_vector_pool::Storage<i64> {},
    fixed_index: gs_vector_pool::Index<i64> = gs_vector_pool::Index<i64> {},
    fixed_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    expression_arena_storage: gs_vector_pool::Storage<u8> = gs_vector_pool::Storage<u8> {},
    expression_arena_index: gs_vector_pool::Index<u8> = gs_vector_pool::Index<u8> {},
    expression_arena_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    invocations_storage: gs_vector_pool::Storage<Invocation> = gs_vector_pool::Storage<Invocation> {},
    invocations_index: gs_vector_pool::Index<Invocation> = gs_vector_pool::Index<Invocation> {},
    invocations_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    ctes_storage: gs_vector_pool::Storage<CteState> = gs_vector_pool::Storage<CteState> {},
    ctes_index: gs_vector_pool::Index<CteState> = gs_vector_pool::Index<CteState> {},
    ctes_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
    agg_states_storage: gs_vector_pool::Storage<gs_aggregate::State> = gs_vector_pool::Storage<gs_aggregate::State> {},
    agg_states_index: gs_vector_pool::Index<gs_aggregate::State> = gs_vector_pool::Index<gs_aggregate::State> {},
    agg_states_registry: gs_vector_pool::Registry = gs_vector_pool::Registry {},
}
// Keep accounting outside the backing-owner scope when explicit teardown is
// needed. It never contains references to execution storage.
root struct Accounting {
    identity: u64 = 0, broker: u64 = 0, retired: bool = false,
    cursors: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    frames: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    states: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    cells: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    values: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    types: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    keys: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    indices: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    pairs: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    presences: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    window_results: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    deque: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    evals: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    registers: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    defined: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    constants: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    input_types: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    arguments: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    parameter_types: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    fixed: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    expression_arena: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    invocations: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    ctes: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
    agg_states: gs_vector_pool::Receipts = gs_vector_pool::Receipts {},
}
struct Row {
    diagnostic: Diagnostic = Diagnostic {}, done: bool = false,
    bytes: const u8[:] = "", batch: SourceBatch = SourceBatch {}
}
struct ScalarResult {
    diagnostic: Diagnostic = Diagnostic {}, value: gs_value::Value = gs_value::Value {}, bytes_used: i64 = 0
}
const OP_ROW: u8 = 0;
const OP_SOURCE: u8 = 1;
const OP_EXPRESSION: u8 = 2;
struct OperationRequest {
    kind: u8, expression: i64 = -1, input_bytes: i64 = 0, batch_rows: u64 = 0
}
struct OperationResult {
    row: Row = Row {}, scalar_diagnostic: Diagnostic = Diagnostic {}, value_register: i64 = -1
}
fn operation_failure(diagnostic: Diagnostic) -> OperationResult {
    return OperationResult { row: Row { diagnostic: diagnostic }, scalar_diagnostic: diagnostic };
}
fn memory_error(result: gs_memory::Result) -> Diagnostic {
    return Diagnostic { status: result.status, subcode: result.subcode, required: result.required, available: result.available };
}
fn temporary(result: gs_temporary::Result) -> Diagnostic {
    return Diagnostic { status: result.status, subcode: result.subcode, secondary: result.secondary,
        required: result.required, available: result.available,
        native_status: result.native_status, error: result.error,
        secondary_native_status: result.secondary_native_status, secondary_error: result.secondary_error };
}
fn retain(primary: Diagnostic, cleanup: Diagnostic) -> Diagnostic {
    if primary.status == 0 { return cleanup; }
    var result = primary;
    if result.secondary == 0 {
        if cleanup.status != 0 {
            result.secondary = cleanup.status; result.secondary_subcode = cleanup.subcode;
            result.secondary_native_status = cleanup.native_status; result.secondary_error = cleanup.error;
        } else if cleanup.secondary != 0 {
            result.secondary = cleanup.secondary; result.secondary_subcode = cleanup.secondary_subcode;
            result.secondary_native_status = cleanup.secondary_native_status; result.secondary_error = cleanup.secondary_error;
        }
    }
    return result;
}
fn encode_bigint_row(output: u8[:], vals: const i64[:], present: const u8[:], cols: i64) -> i64 {
    let bitmap = 8 + (cols + 1) * 4;
    let values = bitmap + (cols + 7) / 8;
    gs_page::write_u16(output,0,cols as u16);
    gs_page::write_u16(output,2,0);
    gs_page::write_u32(output,8,0);
    for b_idx in (cols + 7) / 8 { output[bitmap + b_idx] = 0; }
    var off: i64 = 0;
    for c in cols {
        if present[c] != 0 {
            gs_page::write_u64(output,values + off,vals[c] as! u64);
            off += 8;
        } else {
            output[bitmap + c / 8] |= 1 as u8 << (c % 8);
        }
        gs_page::write_u32(output,12 + c * 4,off as u32);
    }
    gs_page::write_u32(output,4,off as u32);
    return values + off;
}
fn decode_bigint_fast(bytes: const u8[:], dir: gs_value::RowDirectory, col: i64) -> i64, bool {
    if bytes[dir.bitmap + col / 8] & (1 as u8 << (col % 8)) != 0 { return 0, false; }
    let start: i64 = gs_page::read_u32(bytes,8 + col * 4);
    return gs_page::read_u64(bytes,dir.values + start) as! i64, true;
}
fn write_bigint_output<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, x: Runtime&, state: i64,
    vals: const i64[:], present: const u8[:], cols: i64, meter: gs_work::Meter&, context: C&) -> i32 {
    let max_bytes = 8 + (cols + 1) * 4 + (cols + 7) / 8 + cols * 8;
    let ready = ensure_metered(b,p,x,x.states[state].output,max_bytes,0,meter,context,Poll);
    if ready != 0 { return ready; }
    let view = gs_slab::view(p,b,x.states[state].output);
    if view.status != 0 { return view.status; }
    let total = encode_bigint_row(view.bytes,vals,present,cols);
    x.states[state].output_bytes = total;
    x.states[state].output_directory = gs_query_order::fast_directory(cols);
    return 0;
}
fn physical_fields(plan: const gs_relational::View&, node: i64, reference: bool) -> gs_relational::Span {
    return if reference { plan.nodes[node].fields } else { plan.nodes[node].required };
}
fn single_pass_source(plan: const gs_relational::View&, options: Options) -> i64, i64, i64 {
    // Only a unary streaming root can push expressions into its source. A
    // provider outside this shape may be revisited and needs statement replay.
    if options.reference || plan.subqueries.len != 0 || plan.ctes.len != 0 ||
       plan.root < 0 || plan.root >= plan.nodes.len { return -1,-1,-1; }
    var id = plan.root; var parent: i64 = -1; var grandparent: i64 = -1;
    for depth in options.nesting {
        if id < 0 || id >= plan.nodes.len { return -1,-1,-1; }
        let node = plan.nodes[id];
        if node.kind == gs_relational::PROVIDER || node.kind == gs_relational::SCAN {
            let provider = node.kind == gs_relational::PROVIDER;
            let source = plan.sources[node.spec];
            // Effectful expressions and restricted source rows retain
            // scalar demand, including admission of rows rejected by WHERE.
            let allowed = plan.host_calls.len == 0 &&
                options.hard_row_bytes == gs_value::MAX_ROW_BYTES &&
                (provider || (source.index_id == 0 && source.row_identity < 0 && options.memory_bytes >= 262144));
            let filtered = allowed && parent >= 0 && plan.nodes[parent].kind == gs_relational::FILTER;
            // Only fuse adjacent operators. In particular a LIMIT must not
            // move an upper expression below its own OFFSET.
            let projection = if filtered { grandparent } else { parent };
            let projected = allowed && projection >= 0 && plan.nodes[projection].kind == gs_relational::PROJECT;
            return if provider { id } else { -1 },if filtered { parent } else { -1 },if projected { projection } else { -1 };
        }
        if node.right >= 0 || (node.kind != gs_relational::FILTER &&
            node.kind != gs_relational::PROJECT && node.kind != gs_relational::LIMIT &&
            node.kind != gs_relational::SORT && node.kind != gs_relational::GROUP &&
            node.kind != gs_relational::DISTINCT && node.kind != gs_relational::WINDOW) { return -1,-1,-1; }
        grandparent = parent; parent = id; id = node.left;
    }
    return -1,-1,-1;
}
fn initialize(b: gs_memory::Broker&, a: Accounting&, x: Runtime&, owner: gs_memory::Handle,
    identity: Identity, options: Options, plan: const gs_relational::View&) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return initialize_metered(b,a,x,owner,identity,options,plan,meter,context,gs_work::uninterrupted);
}
fn initialize_metered<C,Poll>(b: gs_memory::Broker&, a: Accounting&, x: Runtime&, owner: gs_memory::Handle,
    identity: Identity, options: Options, plan: const gs_relational::View&, meter: gs_work::Meter&, context: C&) -> i32 {
    return initialize_operation(b,a,x,owner,identity,options,plan,false,meter,context,Poll);
}
fn initialize_expressions_metered<C,Poll>(b: gs_memory::Broker&, a: Accounting&, x: Runtime&, owner: gs_memory::Handle,
    identity: Identity, options: Options, plan: const gs_relational::View&, meter: gs_work::Meter&, context: C&) -> i32 {
    return initialize_operation(b,a,x,owner,identity,options,plan,true,meter,context,Poll);
}
fn initialize_operation<C,Poll>(b: gs_memory::Broker&, a: Accounting&, x: Runtime&, owner: gs_memory::Handle,
    identity: Identity, options: Options, plan: const gs_relational::View&, expressions: bool, meter: gs_work::Meter&, context: C&) -> i32 {
    if x.active || x.identity.runtime != 0 || identity.runtime == 0 || identity.invocation == 0 || !gs_memory::same(x.owner,owner) ||
       gs_memory::connection_index(b,owner) < 0 || plan.root < (if expressions { -1 } else { 0 }) || plan.root >= plan.nodes.len ||
       options.memory_bytes < 4096 || options.memory_bytes > gs_memory::MAX_LIMIT as i64 || options.hard_row_bytes < 4096 ||
       options.hard_row_bytes > gs_value::MAX_ROW_BYTES || options.expression_bytes < 0 ||
       options.expression_bytes > options.hard_row_bytes || options.nesting < 1 || options.merge_fan_in < 2 || options.merge_fan_in > gs_query_order::MAX_FAN_IN ||
       options.recursive_rows > 9223372036854775807 || options.recursive_iterations == 0 { return MISUSE; }
    x.options = options; var status: i32 = 0;
    for parameter in plan.parameters {
        status = push_value(x.parameter_types_vector,x.parameter_types,a.parameter_types,b,parameter.descriptor,meter,context,Poll);
        if status != 0 { rollback_initial_buffers(x); return status; }
    }
    // Materialize immutable literal carriers once, outside the recursive
    // evaluator. Bytes stay borrowed from the pinned prepared plan; no payload
    // copy or per-expression/per-depth constant directory is necessary.
    for constant in plan.constants {
        if !gs_relational::contains(constant.bytes,plan.bytes.len) { rollback_initial_buffers(x); return MISUSE; }
        let value = gs_value::Value { descriptor: constant.descriptor, is_null: constant.is_null,
            integer: constant.integer, real: constant.real,
            bytes: plan.bytes[constant.bytes.start..constant.bytes.start + constant.bytes.count] };
        status = push_value(x.constants_vector,x.constants,a.constants,b,value,meter,context,Poll);
        if status != 0 { rollback_initial_buffers(x); return status; }
    }
    for i in plan.window_calls.len * 3 {
        status = push_value(x.fixed_vector,x.fixed,a.fixed,b,0 as i64,meter,context,Poll);
        if status != 0 { rollback_initial_buffers(x); return status; }
    }
    for expression in plan.expressions {
        status = push_value(x.expression_arena_vector,x.expression_arena,a.expression_arena,b,0 as u8,meter,context,Poll);
        if status != 0 { rollback_initial_buffers(x); return status; }
    }
    if !expressions { x.single_pass_provider,x.source_filter,x.source_projection = single_pass_source(plan,options); }
    x.identity = identity; x.diagnostic = Diagnostic {}; x.ended = false; x.started = false; x.active = true; return 0;
}
fn row_limit(required: i64, available: i64) -> Diagnostic {
    return Diagnostic { status: LIMIT, subcode: gs_error::ROW_BYTES, required: required as u64, available: available as u64 };
}
fn admit_row(x: Runtime&, bytes: i64) -> i32 {
    if bytes <= x.options.hard_row_bytes { return 0; }
    x.diagnostic = row_limit(bytes,x.options.hard_row_bytes);
    return LIMIT;
}
fn admit_frame(x: Runtime&, depth: i64) -> i32 {
    if depth < x.options.nesting { return 0; }
    x.diagnostic = Diagnostic { status: LIMIT, subcode: gs_error::RECURSION };
    return LIMIT;
}
fn reported(x: const Runtime&, status: i32, subcode: u32 = 0) -> Diagnostic {
    return if x.diagnostic.status == status && (x.diagnostic.subcode != 0 || x.diagnostic.required != 0) { x.diagnostic }
        else { Diagnostic { status: status, subcode: subcode } };
}
fn ensure_metered<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, x: Runtime&, h: gs_slab::Handle&, bytes: i64, preserve: i64,
                         meter: gs_work::Meter&, context: C&) -> i32 {
    if bytes < 0 || bytes > x.options.hard_row_bytes { return LIMIT; }
    if x.growth.pool != 0 || preserve < 0 { return MISUSE; }
    let fresh = h.pool == 0;
    if fresh {
        if preserve != 0 { return MISUSE; }
    } else {
        let old = gs_slab::view(p,b,h); if old.status != 0 { return old.status; }
        if preserve > old.bytes.len { return MISUSE; }
        if bytes <= old.bytes.len { return 0; }
    }
    let capacity = if fresh { max(4096,bytes) } else { bytes };
    let allocation = gs_slab::allocate_checked(p,b,x.owner,gs_memory::QUERY,gs_slab::BYTES,capacity,gs_memory::Handle {},false);
    if allocation.status != 0 {
        x.diagnostic = Diagnostic { status: allocation.status, subcode: allocation.subcode,
            required: allocation.required, available: allocation.available };
        return allocation.status;
    }
    if fresh { h = allocation.handle; return 0; }
    x.growth = allocation.handle;
    if preserve != 0 {
        let old = gs_slab::view(p,b,h); if old.status != 0 { return old.status; }
        let destination = gs_slab::view(p,b,x.growth); if destination.status != 0 { return destination.status; }
        for i in preserve {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            destination.bytes[i] = old.bytes[i];
        }
    }
    let released = gs_slab::release(p,b,h); if released != 0 { return released; }
    h = x.growth; x.growth = gs_slab::Handle {}; return 0;
}
fn ordered_input(plan: const gs_relational::View&, node: gs_relational::Node, reference: bool) -> bool {
    return !reference && node.kind == gs_relational::SORT && plan.sorts[node.spec].supplied_by_index;
}
fn cell_count(plan: const gs_relational::View&, node: gs_relational::Node, reference: bool) -> i64 {
    let output = if reference { node.fields.count } else { node.required.count };
    var count = output + 1;
    if node.kind == gs_relational::GROUP {
        let group = plan.groups[node.spec]; let raw = group.keys.count + group.aggregates.count * 2;
        if raw > count { count = raw; }
    } else if (node.kind == gs_relational::SORT && !ordered_input(plan,node,reference)) || node.kind == gs_relational::WINDOW {
        let input = plan.nodes[node.left]; let width = if reference { input.fields.count } else { input.required.count };
        var raw = width + 1;
        if node.kind == gs_relational::SORT { raw += plan.sorts[node.spec].terms.count; }
        else { let window = plan.windows[node.spec]; raw += window.partition.count + window.order.count + window.calls.count * 3; }
        if raw > count { count = raw; }
    } else if node.kind == gs_relational::JOIN {
        let left = plan.nodes[node.left]; let right = plan.nodes[node.right];
        let lc = if reference { left.fields.count } else { left.required.count };
        let rc = if reference { right.fields.count } else { right.required.count };
        if lc + 1 > count { count = lc + 1; }
        if rc + 1 > count { count = rc + 1; }
        let keys = plan.joins[node.spec].left_keys.count;
        if !reference && keys > count { count = keys; }
    }
    if node.kind == gs_relational::JOIN && count < 2 { count = 2; }
    if node.kind == gs_relational::SCAN || node.kind == gs_relational::PROVIDER {
        let arguments = plan.sources[node.spec].arguments.count; if count < arguments { count = arguments; }
    }
    if node.kind == gs_relational::WINDOW && count < 5 { count = 5; }
    return count;
}
fn invocation<C,Poll>(b: gs_memory::Broker&, a: Accounting&, x: Runtime&, plan: const gs_relational::View&, depth: i64, outer: i64, root: i64,
                      meter: gs_work::Meter&, context: C&) -> i32 {
    let admitted = admit_frame(x,depth); if admitted != 0 { return admitted; }
    if depth == x.invocations.len {
        let status = push_value(x.invocations_vector,x.invocations,a.invocations,b,Invocation { states: x.states.len, ctes: x.ctes.len, outer: outer, root: root },meter,context,Poll);
        if status != 0 { return status; }
    }
    x.invocations[depth].outer = outer; x.invocations[depth].root = root;
    if x.invocations[depth].ready { return 0; }
    let base = x.invocations[depth].states;
    loop {
        let built = x.states.len - base;
        if built != 0 {
            let last = x.states[x.states.len - 1];
            if x.cells.len < last.cells.start + last.cells.count {
                let status = append_cell(b,a,x,meter,context,Poll); if status != 0 { return status; }
                continue;
            }
        }
        if built == plan.nodes.len { break; }
        let count = cell_count(plan,plan.nodes[built],x.options.reference);
        let status = push_value(x.states_vector,x.states,a.states,b,State { cells: gs_relational::Span { x.cells.len,count },
            types: gs_relational::Span { x.types.len,count * 3 }, keys: gs_relational::Span { x.keys.len,count },
            indices: gs_relational::Span { x.indices.len,count } },meter,context,Poll);
        if status != 0 { return status; }
    }
    while x.ctes.len < x.invocations[depth].ctes + plan.ctes.len {
        let status = push_value(x.ctes_vector,x.ctes,a.ctes,b,CteState {},meter,context,Poll); if status != 0 { return status; }
    }
    x.invocations[depth].ready = true; return 0;
}
fn eval_frame<C,Poll>(b: gs_memory::Broker&, a: Accounting&, x: Runtime&, plan: const gs_relational::View&, depth: i64,
                      meter: gs_work::Meter&, context: C&) -> i32 {
    let admitted = admit_frame(x,depth); if admitted != 0 { return admitted; }
    if depth == x.evals.len {
        var registers: i64 = 0; var inputs: i64 = 0; var arguments: i64 = 0;
        for expression in plan.expressions {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if expression.registers.count > registers { registers = expression.registers.count; }
            if expression.inputs.count > inputs { inputs = expression.inputs.count; }
        }
        for call in plan.host_calls {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if call.arguments.count > arguments { arguments = call.arguments.count; }
        }
        for source in plan.sources {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if source.arguments.count > arguments { arguments = source.arguments.count; }
        }
        let status = push_value(x.evals_vector,x.evals,a.evals,b,EvalFrame { registers: gs_relational::Span { x.registers.len,registers },
            inputs: gs_relational::Span { x.input_types.len,inputs },
            arguments: gs_relational::Span { x.arguments.len,arguments } },meter,context,Poll);
        if status != 0 { return status; }
    }
    let frame = x.evals[depth];
    while x.registers.len < frame.registers.start + frame.registers.count {
        let status = append_register(b,a,x,meter,context,Poll); if status != 0 { return status; }
    }
    while x.input_types.len < frame.inputs.start + frame.inputs.count {
        let status = push_value(x.input_types_vector,x.input_types,a.input_types,b,gs_value::Type {},meter,context,Poll); if status != 0 { return status; }
    }
    while x.arguments.len < frame.arguments.start + frame.arguments.count {
        let status = push_value(x.arguments_vector,x.arguments,a.arguments,b,gs_value::Value {},meter,context,Poll); if status != 0 { return status; }
    }
    return 0;
}

fn clear_cells(x: Runtime&, state: i64) { x.states[state].scratch_used = 0; }
fn put<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, x: Runtime&, state: i64, column: i64,
               value: gs_value::Value, meter: gs_work::Meter&, context: C&) -> i32 {
    if column < 0 || column >= x.states[state].cells.count { return MISUSE; }
    x.states[state].closed = false;
    let variable = !value.is_null && (value.descriptor.tag == gs_value::TEXT || value.descriptor.tag == gs_value::BLOB);
    let length = if variable { value.bytes.len } else { 0 };
    let offset = x.states[state].scratch_used;
    let admitted = admit_row(x,offset + length); if admitted != 0 { return admitted; }
    if length != 0 {
        let status = ensure_metered(b,p,x,x.states[state].scratch,offset + length,offset,meter,context,Poll);
        if status != 0 { return status; }
        let destination = gs_slab::view(p,b,x.states[state].scratch); if destination.status != 0 { return destination.status; }
        for i in length {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            destination.bytes[offset + i] = value.bytes[i];
        }
    }
    x.cells[x.states[state].cells.start + column] = Cell { descriptor: value.descriptor,
        is_null: value.is_null, integer: value.integer, real: value.real, offset: offset, length: length };
    x.states[state].scratch_used += length; return 0;
}
fn values<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, x: Runtime&, state: i64, count: i64,
                  meter: gs_work::Meter&, context: C&) -> i32 {
    if count < 0 || count > x.states[state].cells.count { return MISUSE; }
    let arena: u8[:] = if x.states[state].scratch_used != 0 {
        let view = gs_slab::view(p,b,x.states[state].scratch);
        if view.status != 0 { return view.status; }
        view.bytes
    } else { p.bytes[..0] };
    let start = x.states[state].cells.start;
    for i in count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let cell = x.cells[start + i];
        x.values[start + i] = gs_value::Value { descriptor: cell.descriptor, is_null: cell.is_null,
            integer: cell.integer, real: cell.real, bytes: arena[cell.offset..cell.offset + cell.length] };
    }
    return 0;
}
fn encode<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, x: Runtime&, state: i64, count: i64,
                  meter: gs_work::Meter&, context: C&) -> i32 {
    var status = values(b,p,x,state,count,meter,context,Poll);
    if status != 0 { return status; }
    let start = x.states[state].cells.start;
    let size = gs_value::row_size_metered(x.values[start..start + count],meter,context,Poll);
    if size.status != 0 { return size.status; }
    status = admit_row(x,size.bytes); if status != 0 { return status; }
    status = ensure_metered(b,p,x,x.states[state].output,size.bytes,0,meter,context,Poll);
    if status != 0 { return status; }
    let destination = gs_slab::view(p,b,x.states[state].output);
    if destination.status != 0 { return destination.status; }
    status = gs_value::encode_validated_row_metered(x.values[start..start + count],destination.bytes[..size.bytes],meter,context,Poll);
    if status == 0 {
        let prefix = gs_value::row_prefix_size(count);
        publish_output(x,state,size.bytes,gs_value::RowDirectory { fields: count,
            bitmap: prefix - (count + 7) / 8, values: prefix });
    }
    return status;
}
fn publish_output(x: Runtime&, state: i64, length: i64, directory: gs_value::RowDirectory = gs_value::RowDirectory {}) {
    x.states[state].output_bytes = length;
    x.states[state].output_directory = directory;
}
fn copy_row<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, x: Runtime&, state: i64, row: const u8[:],
                    meter: gs_work::Meter&, context: C&) -> i32 {
    x.states[state].closed = false;
    let admitted = admit_row(x,row.len); if admitted != 0 { return admitted; }
    let status = ensure_metered(b,p,x,x.states[state].output,row.len,0,meter,context,Poll);
    if status != 0 { return status; }
    let destination = gs_slab::view(p,b,x.states[state].output);
    if destination.status != 0 { return destination.status; }
    let copied = gs_page::copy_bytes_metered(destination.bytes[..row.len],row,meter,context,Poll);
    if copied != 0 { return copied; }
    let directory = if !x.options.reference && row.len >= 12 {
        gs_query_order::fast_directory(gs_page::read_u16(row,0) as i64)
    } else { gs_value::RowDirectory {} };
    publish_output(x,state,row.len,directory); return 0;
}
// The child has yielded this row and will not read it again. Return the
// parent's old allocation to the child as scratch for its next output.
fn take_output(x: Runtime&, parent: i64, child: i64) {
    let previous = x.states[parent].output;
    x.states[parent].output = x.states[child].output;
    publish_output(x,parent,x.states[child].output_bytes,x.states[child].output_directory);
    x.states[child].output = previous;
    publish_output(x,child,0);
}
fn bytes(b: gs_memory::Broker&, p: gs_slab::Pool&, x: Runtime&, state: i64) -> gs_spool::Row {
    let view = gs_slab::view(p,b,x.states[state].output);
    if view.status != 0 { return gs_spool::Row { status: view.status }; }
    return gs_spool::Row { bytes: view.bytes[..x.states[state].output_bytes] };
}
fn field<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, x: Runtime&, plan: const gs_relational::View&,
                 state: i64, field_id: i64, meter: gs_work::Meter&, context: C&) -> gs_value::ValueResult {
    if field_id < 0 || field_id >= plan.fields.len { return gs_value::ValueResult { status: MISUSE }; }
    var current = state;
    while current >= 0 {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
        let node_id = current % plan.nodes.len;
        let schema = physical_fields(plan,node_id,x.options.reference);
        for i in schema.count {
            if !gs_work::spend(meter,context,1,Poll) { return gs_value::ValueResult { status: meter.status }; }
            if plan.ids[schema.start + i] == field_id || plan.fields[plan.ids[schema.start + i]].operand == plan.fields[field_id].operand {
                let row = bytes(b,p,x,current);
                if row.status != 0 { return gs_value::ValueResult { status: row.status }; }
                var directory = x.states[current].output_directory;
                if x.options.reference || directory.values == 0 {
                    directory = gs_value::validate_directory_metered(row.bytes,meter,context,Poll);
                    if directory.status != 0 { return gs_value::ValueResult { status: directory.status }; }
                    if !x.options.reference { x.states[current].output_directory = directory; }
                }
                return gs_value::decode_field_metered(row.bytes,directory,i,plan.fields[field_id].descriptor,meter,context,Poll);
            }
        }
        current = x.invocations[current / plan.nodes.len].outer;
    }
    return gs_value::ValueResult { status: MISUSE };
}
fn state_released(x: const Runtime&, index: i64) -> bool {
    let state = x.states[index];
    if state.cursor != 0 || state.hash.runtime != 0 || state.sort.runtime != 0 ||
       state.store.runtime != 0 || state.auxiliary.runtime != 0 || state.extra.runtime != 0 ||
       state.output.pool != 0 || state.scratch.pool != 0 || state.previous.pool != 0 ||
       state.extremum_first.pool != 0 || state.extremum_second.pool != 0 ||
       state.window_first.pool != 0 || state.window_second.pool != 0 { return false; }
    for i in state.window_results.count { if x.window_results[state.window_results.start + i].store.runtime != 0 { return false; } }
    for i in state.presences.count {
        let presence = state.presences.start + i;
        if x.presences[presence].active.runtime != 0 || x.presences[presence].carry.runtime != 0 ||
           x.presences[presence].pending.runtime != 0 || x.presences[presence].hash.runtime != 0 ||
           x.presences[presence].staged_hash.runtime != 0 { return false; }
        for j in 64 { if x.presences[presence].runs[j].runtime != 0 { return false; } }
    }
    for i in state.pairs.count {
        let pair = x.pairs[state.pairs.start + i];
        if pair.left.runtime != 0 || pair.right.runtime != 0 || pair.pending_left.runtime != 0 || pair.pending_right.runtime != 0 { return false; }
    }
    return true;
}
fn close_presence<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
        run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&,
        hashes: gs_query_join::HashIndex&, x: Runtime&, index: i64, primary: Diagnostic,
        context: C&, meter: gs_work::Meter&, io: gs_native::IOBudget&) -> Diagnostic {
    var result = primary;
    if x.presences[index].hash.runtime != 0 { result = retain(result,Diagnostic { status: gs_query_join::close(b,hashes,x.presences[index].hash) }); }
    if x.presences[index].staged_hash.runtime != 0 {
        result = retain(result,Diagnostic { status: gs_query_join::close(b,hashes,x.presences[index].staged_hash) });
    }
    if x.presences[index].active.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.presences[index].active,meter,context,io,Poll))); }
    if x.presences[index].carry.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.presences[index].carry,meter,context,io,Poll))); }
    if x.presences[index].pending.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.presences[index].pending,meter,context,io,Poll))); }
    for i in 64 {
        if x.presences[index].runs[i].runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.presences[index].runs[i],meter,context,io,Poll))); }
    }
    x.presences[index].tiers = 0; x.presences[index].capacity = 0;
    return result;
}
fn close_state<C,Close,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
        run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&,
        hashes: gs_query_join::HashIndex&, sorts: gs_query_sort::Cursor&, x: Runtime&, i: i64,
        primary: Diagnostic, context: C&, meter: gs_work::Meter&, io: gs_native::IOBudget&) -> Diagnostic {
    var result = primary; x.states[i].done = true;
    if x.states[i].cursor != 0 {
        let cursor = x.states[i].cursor; x.states[i].cursor = 0; result = Close(context,x.identity,cursor,result);
    }
    if x.states[i].hash.runtime != 0 { result = retain(result,Diagnostic { status: gs_query_join::close(b,hashes,x.states[i].hash) }); }
    if x.states[i].sort.runtime != 0 { result = retain(result,temporary(gs_query_sort::close(b,p,tracker,run,quota,rows,sorts,x.states[i].sort,meter,context,io,Poll))); }
    if x.states[i].store.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.states[i].store,meter,context,io,Poll))); }
    if x.states[i].auxiliary.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.states[i].auxiliary,meter,context,io,Poll))); }
    if x.states[i].extra.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.states[i].extra,meter,context,io,Poll))); }
    for j in x.states[i].presences.count {
        result = close_presence(b,p,tracker,run,quota,rows,hashes,x,x.states[i].presences.start + j,result,context,meter,io,Poll);
    }
    let windows = x.states[i].window_results;
    for j in windows.count {
        if x.window_results[windows.start + j].store.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.window_results[windows.start + j].store,meter,context,io,Poll))); }
    }
    let pairs = x.states[i].pairs;
    for j in pairs.count {
        let pair = pairs.start + j;
        if x.pairs[pair].left.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.pairs[pair].left,meter,context,io,Poll))); }
        if x.pairs[pair].right.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.pairs[pair].right,meter,context,io,Poll))); }
        if x.pairs[pair].pending_left.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.pairs[pair].pending_left,meter,context,io,Poll))); }
        if x.pairs[pair].pending_right.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.pairs[pair].pending_right,meter,context,io,Poll))); }
    }
    if x.states[i].output.pool != 0 { result = retain(result,Diagnostic { status: gs_slab::release(p,b,x.states[i].output) }); }
    if x.states[i].scratch.pool != 0 { result = retain(result,Diagnostic { status: gs_slab::release(p,b,x.states[i].scratch) }); }
    if x.states[i].previous.pool != 0 { result = retain(result,Diagnostic { status: gs_slab::release(p,b,x.states[i].previous) }); }
    if x.states[i].extremum_first.pool != 0 { result = retain(result,Diagnostic { status: gs_slab::release(p,b,x.states[i].extremum_first) }); }
    if x.states[i].extremum_second.pool != 0 { result = retain(result,Diagnostic { status: gs_slab::release(p,b,x.states[i].extremum_second) }); }
    if x.states[i].window_first.pool != 0 { result = retain(result,Diagnostic { status: gs_slab::release(p,b,x.states[i].window_first) }); }
    if x.states[i].window_second.pool != 0 { result = retain(result,Diagnostic { status: gs_slab::release(p,b,x.states[i].window_second) }); }
    x.states[i].closed = state_released(x,i);
    return result;
}
fn close<C,Close,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, tracker: gs_native_budget::Tracker&,
                      run: gs_temporary::Run&, quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&,
                      hashes: gs_query_join::HashIndex&, sorts: gs_query_sort::Cursor&,
                      x: Runtime&, context: C&, meter: gs_work::Meter&, io: gs_native::IOBudget&) -> Diagnostic {
    var result = x.diagnostic;
    for i in x.states.len { result = close_state(b,p,tracker,run,quota,rows,hashes,sorts,x,i,result,context,meter,io,Close,Poll); }
    for i in x.ctes.len {
        if x.ctes[i].result.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.ctes[i].result,meter,context,io,Poll))); }
        if x.ctes[i].frontier.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.ctes[i].frontier,meter,context,io,Poll))); }
        if x.ctes[i].next.runtime != 0 { result = retain(result,temporary(gs_query_rows::close(b,p,tracker,run,quota,rows,x.ctes[i].next,meter,context,io,Poll))); }
    }
    if x.growth.pool != 0 { result = retain(result,Diagnostic { status: gs_slab::release(p,b,x.growth) }); }
    for i in x.evals.len {
        if x.evals[i].arena.pool != 0 { result = retain(result,Diagnostic { status: gs_slab::release(p,b,x.evals[i].arena) }); }
        if x.evals[i].input.pool != 0 { result = retain(result,Diagnostic { status: gs_slab::release(p,b,x.evals[i].input) }); }
    }
    let released_agg = gs_vector_pool::release(x.agg_states_vector,b);
    if released_agg != 0 { result = retain(result,Diagnostic { status: released_agg }); }
    x.agg_states = gs_vector_pool::items(x.agg_states_vector);
    x.active = false; x.ended = true; x.diagnostic = result; return result;
}

// Reuse a closed execution's admitted high-water metadata for the SAME plan.
// A new invocation identity invalidates every external source/row-store token.
fn released(x: const Runtime&) -> bool {
    if x.growth.pool != 0 { return false; }
    for i in x.states.len { if !state_released(x,i) { return false; } }
    for cte in x.ctes { if cte.result.runtime != 0 || cte.frontier.runtime != 0 || cte.next.runtime != 0 { return false; } }
    for frame in x.evals { if frame.arena.pool != 0 || frame.input.pool != 0 { return false; } }
    return true;
}
fn reset(b: gs_memory::Broker&, x: Runtime&, identity: Identity) -> i32 {
    if x.active || !x.ended || !released(x) || identity.runtime != x.identity.runtime ||
       identity.invocation <= x.identity.invocation || gs_memory::connection_index(b,x.owner) < 0 { return MISUSE; }
    for i in x.states.len {
        let old = x.states[i];
        x.states[i] = State { cells: old.cells, types: old.types, keys: old.keys, indices: old.indices,
            pairs: old.pairs, presences: old.presences, window_results: old.window_results };
    }
    for i in x.ctes.len { x.ctes[i] = CteState {}; }
    for i in x.window_results.len { x.window_results[i] = WindowResult {}; }
    for i in x.invocations.len {
        x.invocations[i].outer = -1; x.invocations[i].recursive_cte = -1; x.invocations[i].frontier = gs_query_rows::Handle {};
    }
    x.identity = identity; x.active = true; x.ended = false; x.started = false;
    x.eval_depth = 0; x.stack_used = 0; x.executing = -1; x.diagnostic = Diagnostic {}; return 0;
}

// A batch-of-one reference interpreter. Every suspension point lives in the
// flat State array; no source cursor or borrowed provider row lives on stack.
// General joins use bounded spooled block loops (Graefe, ACM CSUR 1993,
// https://doi.org/10.1145/152610.152611): O(L*R + output), bounded workspace.
// Mutation scalars use the same evaluator, subquery machinery and provider
// occurrence cache as row execution, not a second expression interpreter.
// Direct addressing: https://ocw.mit.edu/courses/6-006-introduction-to-algorithms-spring-2020/ce9e94705b914598ce78a00a70a1f734_MIT6_006S20_lec4.pdf
// O(plan fields) one-time map space/setup, O(input fields + bytes) per binding,
// O(1) LOAD_COLUMN lookup. Epoch stamps avoid clearing the map on every row.
// Caller output may alias its supplied values; it must not alias executor
// internals. Variable results are copied before returning to caller scratch.
fn expression<C,Open,Next,Close,Call,Poll>(b: gs_memory::Broker&, accounting: Accounting&, p: gs_slab::Pool&,
        tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&, quota: gs_temporary::Quota&,
        rows: gs_query_rows::Pool&, hashes: gs_query_join::HashIndex&, sorts: gs_query_sort::Cursor&,
        x: Runtime&, plan: const gs_relational::View&, expression_id: i64,
        supplied_fields: const i64[:], supplied_values: const gs_value::Value[:], parameters: const gs_value::Value[:],
        output: u8[:], json: gs_json::Budget?, clock: const gs_builtin::StatementClock&,
        meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> ScalarResult {
    if !x.active || x.ended || expression_id < 0 || expression_id >= plan.expressions.len ||
       supplied_fields.len != supplied_values.len || parameters.len != plan.parameters.len {
        return ScalarResult { diagnostic: Diagnostic { status: MISUSE } };
    }
    let bound = bind_input(b,accounting,p,x,plan,supplied_fields,supplied_values,meter,context,Poll);
    if bound.status != 0 { return ScalarResult { diagnostic: reported(x,bound.status) }; }
    var status: i32 = 0;
    let request = OperationRequest { kind: OP_EXPRESSION, expression: expression_id, input_bytes: bound.bytes };
    let evaluated = execute_operation(b,accounting,p,tracker,run,quota,rows,hashes,sorts,x,plan,parameters,json,clock,meter,context,io,request,Open,Next,Close,Call,Poll);
    if evaluated.scalar_diagnostic.status != 0 { return ScalarResult { diagnostic: evaluated.scalar_diagnostic }; }
    let value = x.registers[evaluated.value_register];
    let variable = !value.is_null && (value.descriptor.tag == gs_value::TEXT || value.descriptor.tag == gs_value::BLOB);
    let count = if variable { value.bytes.len } else { 0 };
    if count > output.len { status = LIMIT; }
    else { for i in count {
        if !gs_work::spend(meter,context,1,Poll) { status = meter.status; break; }
        output[i] = value.bytes[i];
    } }
    if status != 0 {
        x.diagnostic.status = status;
        return ScalarResult { diagnostic: close(b,p,tracker,run,quota,rows,hashes,sorts,x,context,meter,io,Close,Poll) };
    }
    return ScalarResult { value: gs_value::Value { descriptor: value.descriptor, is_null: value.is_null,
        integer: value.integer, real: value.real, bytes: output[..count] }, bytes_used: count };
}
// Both standalone mutation scalars and correlated INSERT sources bind the same
// indexed lexical input directory; relational columns still use field().
fn bind_input<C,Poll>(b: gs_memory::Broker&, accounting: Accounting&, p: gs_slab::Pool&, x: Runtime&,
    plan: const gs_relational::View&, supplied_fields: const i64[:], supplied_values: const gs_value::Value[:],
    meter: gs_work::Meter&, context: C&) -> gs_value::SizeResult {
    if !x.active || x.ended || supplied_fields.len != supplied_values.len { return gs_value::SizeResult { status: MISUSE }; }
    var status = eval_frame(b,accounting,x,plan,0,meter,context,Poll);
    if status != 0 { return gs_value::SizeResult { status: status }; }
    if x.evals[0].input_epoch == 9223372036854775807 { return gs_value::SizeResult { status: LIMIT }; }
    if x.evals[0].input_map.count == 0 { x.evals[0].input_map.start = x.indices.len; }
    while x.evals[0].input_map.count < plan.fields.len * 2 {
        status = push_value(x.indices_vector,x.indices,accounting.indices,b,0 as i64,meter,context,Poll);
        if status != 0 { return gs_value::SizeResult { status: status }; }
        x.evals[0].input_map.count += 1;
    }
    x.evals[0].input_epoch += 1;
    for i in supplied_fields.len {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::SizeResult { status: meter.status }; }
        let field_id = supplied_fields[i];
        if field_id < 0 || field_id >= plan.fields.len || !gs_cast::identical(plan.fields[field_id].descriptor,supplied_values[i].descriptor) {
            return gs_value::SizeResult { status: MISUSE };
        }
        let position = x.evals[0].input_map.start + field_id * 2;
        if x.indices[position] == x.evals[0].input_epoch { return gs_value::SizeResult { status: MISUSE }; }
        x.indices[position] = x.evals[0].input_epoch; x.indices[position + 1] = i;
    }
    let size = gs_value::row_size_metered(supplied_values,meter,context,Poll);
    if size.status != 0 { return size; }
    status = admit_row(x,size.bytes);
    if status != 0 { return gs_value::SizeResult { status: status }; }
    status = ensure_metered(b,p,x,x.evals[0].input,size.bytes,0,meter,context,Poll);
    if status != 0 { return gs_value::SizeResult { status: status }; }
    let input = gs_slab::view(p,b,x.evals[0].input);
    if input.status != 0 { return gs_value::SizeResult { status: input.status }; }
    status = gs_value::encode_validated_row_metered(supplied_values,input.bytes[..size.bytes],meter,context,Poll);
    return gs_value::SizeResult { status: status, bytes: size.bytes };
}
fn step_source_bound<C,Open,Next,Close,Call,Poll>(b: gs_memory::Broker&, accounting: Accounting&, p: gs_slab::Pool&,
        tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&, quota: gs_temporary::Quota&,
        rows: gs_query_rows::Pool&, hashes: gs_query_join::HashIndex&, sorts: gs_query_sort::Cursor&,
        x: Runtime&, plan: const gs_relational::View&, supplied_fields: const i64[:], supplied_values: const gs_value::Value[:],
        parameters: const gs_value::Value[:], json: gs_json::Budget?, clock: const gs_builtin::StatementClock&,
        meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Row {
    let bound = bind_input(b,accounting,p,x,plan,supplied_fields,supplied_values,meter,context,Poll);
    if bound.status != 0 { return Row { diagnostic: reported(x,bound.status) }; }
    let request = OperationRequest { kind: OP_SOURCE, input_bytes: bound.bytes };
    return execute_operation(b,accounting,p,tracker,run,quota,rows,hashes,sorts,x,plan,parameters,json,clock,meter,context,io,request,Open,Next,Close,Call,Poll).row;
}
fn step_source<C,Open,Next,Close,Call,Poll>(b: gs_memory::Broker&, accounting: Accounting&, p: gs_slab::Pool&,
        tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&, quota: gs_temporary::Quota&,
        rows: gs_query_rows::Pool&, hashes: gs_query_join::HashIndex&, sorts: gs_query_sort::Cursor&,
        x: Runtime&, plan: const gs_relational::View&, parameters: const gs_value::Value[:], json: gs_json::Budget?,
        clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Row {
    let request = OperationRequest { kind: OP_SOURCE };
    return execute_operation(b,accounting,p,tracker,run,quota,rows,hashes,sorts,x,plan,parameters,json,clock,meter,context,io,request,Open,Next,Close,Call,Poll).row;
}
fn step<C,Open,Next,Close,Call,Poll>(b: gs_memory::Broker&, accounting: Accounting&, p: gs_slab::Pool&,
        tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&, quota: gs_temporary::Quota&,
        rows: gs_query_rows::Pool&, hashes: gs_query_join::HashIndex&, sorts: gs_query_sort::Cursor&,
        x: Runtime&, plan: const gs_relational::View&,
        parameters: const gs_value::Value[:], json: gs_json::Budget?,
        clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&, batch_rows: u64 = 0) -> Row {
    let request = OperationRequest { kind: OP_ROW, batch_rows: batch_rows };
    return execute_operation(b,accounting,p,tracker,run,quota,rows,hashes,sorts,x,plan,parameters,json,clock,meter,context,io,request,Open,Next,Close,Call,Poll).row;
}
fn execute_operation<C,Open,Next,Close,Call,Poll>(b: gs_memory::Broker&, accounting: Accounting&, p: gs_slab::Pool&,
        tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&, quota: gs_temporary::Quota&,
        rows: gs_query_rows::Pool&, hashes: gs_query_join::HashIndex&, sorts: gs_query_sort::Cursor&,
        x: Runtime&, plan: const gs_relational::View&,
        parameters: const gs_value::Value[:], json: gs_json::Budget?,
        clock: const gs_builtin::StatementClock&, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&,
        request: OperationRequest) -> OperationResult {
    if x.ended {
        if request.kind == OP_EXPRESSION { return operation_failure(if x.diagnostic.status == 0 { Diagnostic { status: MISUSE } } else { x.diagnostic }); }
        return OperationResult { row: Row { diagnostic: x.diagnostic, done: x.diagnostic.status == 0 } };
    }
    if !x.active || parameters.len != plan.parameters.len ||
       (request.kind != OP_EXPRESSION && (plan.root < 0 || plan.root >= plan.nodes.len)) {
        return operation_failure(Diagnostic { status: MISUSE });
    }
    var binding_directory = gs_value::RowDirectory {};
    if request.input_bytes != 0 {
        let input = gs_slab::view(p,b,x.evals[0].input);
        if input.status != 0 { return operation_failure(Diagnostic { status: input.status }); }
        binding_directory = gs_value::validate_directory_metered(input.bytes[..request.input_bytes],meter,context,Poll);
        if binding_directory.status != 0 { return operation_failure(Diagnostic { status: binding_directory.status }); }
    }
    var status = invocation(b,accounting,x,plan,0,-1,plan.root,meter,context,Poll);
    if status != 0 { x.diagnostic.status = status; return operation_failure(close(b,p,tracker,run,quota,rows,hashes,sorts,x,context,meter,io,Close,Poll)); }
    var failure = Diagnostic {};
    var terminal_batch = SourceBatch {};
    fn fail(code: i32, subcode: u32 = 0) -> i32 {
        if failure.status == 0 { failure = reported(x,code,subcode); }
        return code;
    }
    fn hash_failure(result: gs_query_join::Result) -> i32 {
        failure = retain(failure,Diagnostic { status: result.status, subcode: result.subcode, secondary: result.cleanup_status });
        return result.status;
    }
    fn hash_fallback(result: gs_query_join::Result) -> bool {
        // Only physical capacity can select another operator. A work refusal
        // or cancellation in construction belongs to the statement.
        return result.status == LIMIT && result.cleanup_status == 0 && meter.status == 0 &&
            (result.subcode == 0 || result.subcode == gs_error::QUERY_MEMORY);
    }
    fn disk(result: gs_temporary::Result) -> i32 {
        if result.status != 0 { failure = retain(failure,temporary(result)); }
        return result.status;
    }
    fn store() -> gs_query_rows::Handle {
        let opened = gs_query_rows::open(b,rows,x.owner,x.identity.runtime,x.identity.invocation,x.options.memory_bytes,x.options.hard_row_bytes);
        if opened.status != 0 { fail(opened.status); }
        return opened.handle;
    }
    fn append(handle: gs_query_rows::Handle, state: i64, count: i64) -> i32 {
        let ready = values(b,p,x,state,count,meter,context,Poll);
        if ready != 0 { return fail(ready); }
        let start = x.states[state].cells.start;
        return disk(gs_query_rows::append(b,p,tracker,run,quota,rows,handle,x.values[start..start + count],
            x.options.temp_parent,meter,context,io,Poll));
    }
    fn read(handle: gs_query_rows::Handle, index: u64) -> gs_spool::Row {
        let row = gs_query_rows::read(b,p,run,rows,handle,index,meter,context,io,Poll);
        if row.status != 0 { failure = retain(failure,Diagnostic { status: row.status, native_status: row.native_status, error: row.error }); }
        return row;
    }
    fn drop(handle: gs_query_rows::Handle&) -> i32 {
        if handle.runtime == 0 { return 0; }
        return disk(gs_query_rows::close(b,p,tracker,run,quota,rows,handle,meter,context,io,Poll));
    }
    fn decode(state: i64, row: const u8[:], types: const gs_value::Type[:], destination: i64) -> i32 {
        let directory = gs_value::validate_directory_metered(row,meter,context,Poll);
        if directory.status != 0 { return fail(directory.status); }
        if directory.fields != types.len { return fail(MISUSE); }
        for column in types.len {
            let value = gs_value::decode_field_metered(row,directory,column,types[column],meter,context,Poll);
            if value.status != 0 { return fail(value.status); }
            let copied = put(b,p,x,state,destination + column,value.value,meter,context,Poll);
            if copied != 0 { return fail(copied); }
        }
        return 0;
    }
    fn schema_types(state: i64, offset: i64, node_id: i64) -> i64 {
        let fields = physical_fields(plan,node_id,x.options.reference);
        let start = x.states[state].types.start + offset;
        for i in fields.count { x.types[start + i] = plan.fields[plan.ids[fields.start + i]].descriptor; }
        return fields.count;
    }
    fn ordinary_types(state: i64, node_id: i64) -> i64 { return schema_types(state,0,node_id); }
    fn collect_row(destination: i64, source: i64) -> i32 {
        clear_cells(x,destination);
        let row = bytes(b,p,x,source);
        if row.status != 0 { return fail(row.status); }
        let fields = physical_fields(plan,source % plan.nodes.len,x.options.reference);
        let directory = if x.options.reference { gs_value::validate_directory_metered(row.bytes,meter,context,Poll) }
            else { gs_query_order::fast_directory(fields.count) };
        if directory.status != 0 { return fail(directory.status); }
        for i in fields.count {
            let decoded = gs_value::decode_field_metered(row.bytes,directory,i,plan.fields[plan.ids[fields.start + i]].descriptor,meter,context,Poll);
            if decoded.status != 0 { return fail(decoded.status); }
            let copied = put(b,p,x,destination,i,decoded.value,meter,context,Poll); if copied != 0 { return fail(copied); }
        }
        return 0;
    }
    fn reset_invocation(depth: i64) -> i32 {
        if depth >= x.invocations.len { return 0; }
        let base = x.invocations[depth].states;
        for i in plan.nodes.len {
            let s = base + i;
            if x.states[s].phase == 0 && !x.states[s].done && x.states[s].cursor == 0 &&
               x.states[s].row == 0 && x.states[s].emitted == 0 && x.states[s].output_bytes == 0 &&
               !x.states[s].mapping_ready && !x.states[s].output_types_ready && x.states[s].fast_filter == 0 &&
               x.states[s].store.runtime == 0 && x.states[s].auxiliary.runtime == 0 && x.states[s].extra.runtime == 0 &&
               x.states[s].hash.runtime == 0 && x.states[s].sort.runtime == 0 &&
               x.states[s].presences.count == 0 && x.states[s].window_results.count == 0 {
                continue;
            }
            if x.states[s].cursor != 0 {
                let cursor = x.states[s].cursor; x.states[s].cursor = 0;
                let ended = Close(context,x.identity,cursor,failure);
                failure = ended; if ended.status != 0 { return ended.status; }
            }
            var result = drop(x.states[s].store);
            if result == 0 { result = drop(x.states[s].auxiliary); }
            if result == 0 { result = drop(x.states[s].extra); }
            if result != 0 { return result; }
            if x.states[s].hash.runtime != 0 { let closed = gs_query_join::close(b,hashes,x.states[s].hash); if closed != 0 { return fail(closed); } }
            if x.states[s].sort.runtime != 0 { let closed = disk(gs_query_sort::close(b,p,tracker,run,quota,rows,sorts,x.states[s].sort,meter,context,io,Poll)); if closed != 0 { return closed; } }
            for i in x.states[s].presences.count {
                failure = close_presence(b,p,tracker,run,quota,rows,hashes,x,x.states[s].presences.start + i,failure,context,meter,io,Poll);
                if failure.status != 0 { return failure.status; }
            }
            let windows = x.states[s].window_results;
            for i in windows.count {
                let removed = drop(x.window_results[windows.start + i].store); if removed != 0 { return removed; }
                x.window_results[windows.start + i] = WindowResult {};
            }
            let old = x.states[s];
            x.states[s] = State { output: old.output, scratch: old.scratch,
                cells: old.cells, types: old.types, keys: old.keys, indices: old.indices, pairs: old.pairs,
                presences: old.presences, window_results: old.window_results, previous: old.previous,
                extremum_first: old.extremum_first, extremum_second: old.extremum_second,
                window_first: old.window_first, window_second: old.window_second };
        }
        let cte_base = x.invocations[depth].ctes;
        for i in plan.ctes.len {
            var result = drop(x.ctes[cte_base + i].result);
            if result == 0 { result = drop(x.ctes[cte_base + i].frontier); }
            if result == 0 { result = drop(x.ctes[cte_base + i].next); }
            if result != 0 { return result; }
            x.ctes[cte_base + i] = CteState {};
        }
        x.invocations[depth].recursive_cte = -1; x.invocations[depth].frontier = gs_query_rows::Handle {};
        return 0;
    }
    fn expression_workspace(expression_id: i64, frame: EvalFrame) -> i32 {
        let cached = x.expression_arena[expression_id];
        if cached != 0 && !x.options.reference { return cached as i32 - 1; }
        let expression = plan.expressions[expression_id];
        for i in expression.inputs.count {
            if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
            let operand = plan.operands[plan.ids[expression.inputs.start + i]];
            x.input_types[frame.inputs.start + i] = operand.descriptor;
        }
        if cached != 0 { return cached as i32 - 1; }
        // The prepared plan is pinned for the cursor lifetime. Literals borrow
        // its byte region; writable registers and arena have separate owners.
        let instructions = plan.instructions[expression.instructions.start..expression.instructions.start + expression.instructions.count];
        let register_types = plan.register_types[expression.registers.start..expression.registers.start + expression.registers.count];
        let constants = x.constants[expression.constants.start..expression.constants.start + expression.constants.count];
        let column_types = x.input_types[frame.inputs.start..frame.inputs.start + expression.inputs.count];
        var status = gs_expression::validate_program(gs_expression::Program { instructions: instructions,
            register_types: register_types, constants: constants, column_types: column_types,
            parameter_types: x.parameter_types },meter,context,Poll);
        if status == 0 && !x.options.reference {
            status = gs_expression::validate_inputs(constants,p.bytes[..0],meter,context,Poll);
        }
        if status != 0 { return fail(status); }
        var needed = false;
        for op in instructions {
            if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
            if op.opcode == gs_expression::CAST && op.descriptor.tag == gs_value::TEXT {
                let source_type = plan.register_types[expression.registers.start + op.a];
                if !gs_expression::bytes_type(source_type.tag) { needed = true; }
            } else if op.opcode == gs_expression::CALL {
                let id = op.function_id;
                if id == gs_expression::FN_LOWER || id == gs_expression::FN_UPPER || id == gs_expression::FN_REPLACE ||
                   id == gs_expression::FN_CONCAT || id == gs_expression::FN_HEX || id == gs_expression::FN_UNHEX ||
                   id == gs_expression::FN_JSON_VALUE_TEXT || id == gs_expression::FN_LIKE { needed = true; }
            } else if op.opcode == gs_expression::LOAD_COLUMN {
                let operand = plan.operands[plan.ids[expression.inputs.start + op.index]];
                if operand.kind == gs_relational::HOST_INPUT {
                    let call = plan.host_calls[operand.source];
                    if gs_expression::bytes_type(call.descriptor.tag) { needed = true; }
                    for argument in call.arguments.count {
                        if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
                        if gs_expression::bytes_type(plan.expressions[plan.ids[call.arguments.start + argument]].descriptor.tag) { needed = true; }
                    }
                } else if operand.kind == gs_relational::SUBQUERY_INPUT {
                    let query = plan.subqueries[operand.source];
                    if query.kind == gs_relational::SCALAR_SUBQUERY && gs_expression::bytes_type(query.descriptor.tag) { needed = true; }
                    if query.kind == gs_relational::IN_SUBQUERY && gs_expression::bytes_type(plan.expressions[query.argument].descriptor.tag) { needed = true; }
                }
            }
        }
        x.expression_arena[expression_id] = if needed { 2 } else { 1 }; return if needed { 1 } else { 0 };
    }
    recursive fn evaluate(expression_id: i64, environment: i64) -> gs_value::ValueResult {
        if expression_id < 0 || expression_id >= plan.expressions.len { return gs_value::ValueResult { status: fail(MISUSE) }; }
        let depth = x.eval_depth;
        var ready = eval_frame(b,accounting,x,plan,depth,meter,context,Poll);
        if ready != 0 { return gs_value::ValueResult { status: fail(ready) }; }
        let needed = expression_workspace(expression_id,x.evals[depth]);
        if needed > 1 { return gs_value::ValueResult { status: needed }; }
        if needed == 1 && x.options.expression_bytes != 0 {
            ready = ensure_metered(b,p,x,x.evals[depth].arena,x.options.expression_bytes,0,meter,context,Poll);
            if ready != 0 { return gs_value::ValueResult { status: fail(ready) }; }
        }
        x.eval_depth += 1;
        let expression = plan.expressions[expression_id];
        let frame = x.evals[depth];
        var source = gs_work::Pure {};
        fn resolve<ReadPoll>(source: gs_work::Pure&, ignored: const gs_value::Value[:], index: i64,
                   arena: u8[:], inner_meter: gs_work::Meter&, inner_context: C&) -> gs_expression::InputResult {
            let operand = plan.operands[plan.ids[expression.inputs.start + index]];
            if operand.kind == gs_relational::COLUMN_INPUT {
                if request.input_bytes != 0 {
                    let position = x.evals[0].input_map.start + operand.source * 2;
                    if operand.source >= 0 && operand.source < plan.fields.len && x.indices[position] == x.evals[0].input_epoch {
                        let input = gs_slab::view(p,b,x.evals[0].input);
                        if input.status != 0 { return gs_expression::InputResult { status: input.status }; }
                        let result = gs_value::decode_field_metered(input.bytes[..request.input_bytes],binding_directory,x.indices[position + 1],operand.descriptor,inner_meter,inner_context,Poll);
                        return gs_expression::InputResult { status: result.status, value: result.value };
                    }
                }
                let result = field(b,p,x,plan,environment,operand.source,inner_meter,inner_context,Poll);
                return gs_expression::InputResult { status: result.status, value: result.value };
            }
            if operand.kind == gs_relational::AGGREGATE_INPUT || operand.kind == gs_relational::WINDOW_INPUT {
                let output = if operand.kind == gs_relational::AGGREGATE_INPUT { plan.aggregates[operand.source].output }
                    else { plan.window_calls[operand.source].output };
                let result = field(b,p,x,plan,environment,output,inner_meter,inner_context,Poll);
                return gs_expression::InputResult { status: result.status, value: result.value };
            }
            fn owned(value: gs_value::Value, offset: i64) -> gs_expression::InputResult {
                let variable = !value.is_null && (value.descriptor.tag == gs_value::TEXT || value.descriptor.tag == gs_value::BLOB);
                let length = if variable { value.bytes.len } else { 0 };
                if offset < 0 || offset > arena.len || length > arena.len - offset { return gs_expression::InputResult { status: fail(LIMIT) }; }
                var copied = gs_value::Value { descriptor: value.descriptor, is_null: value.is_null,
                    integer: value.integer, real: value.real };
                if length != 0 {
                    // Rehydrate from the caller-owned pool, not a slice parameter
                    // local to the recursive VM/operand-reader cycle (§7.8).
                    let view = gs_slab::view(p,b,frame.arena);
                    if view.status != 0 { return gs_expression::InputResult { status: fail(view.status) }; }
                    let start = x.options.expression_bytes - arena.len + offset;
                    if !(value.bytes[0] .== view.bytes[start]) {
                        for i in length {
                            if !gs_work::spend(inner_meter,inner_context,1,Poll) { return gs_expression::InputResult { status: fail(inner_meter.status) }; }
                            view.bytes[start + i] = value.bytes[i];
                        }
                    }
                    copied.bytes = view.bytes[start..start + length];
                }
                return gs_expression::InputResult { value: copied, bytes_used: length };
            }
            if operand.kind == gs_relational::HOST_INPUT {
                let call = plan.host_calls[operand.source];
                var used: i64 = 0;
                for i in call.arguments.count {
                    let argument = evaluate(plan.ids[call.arguments.start + i],environment);
                    if argument.status != 0 { return gs_expression::InputResult { status: argument.status }; }
                    let copied = owned(argument.value,used);
                    if copied.status != 0 { return copied; }
                    used += copied.bytes_used;
                    x.arguments[frame.arguments.start + i] = gs_value::Value { descriptor: copied.value.descriptor,
                        is_null: copied.value.is_null, integer: copied.value.integer, real: copied.value.real, bytes: copied.value.bytes };
                }
                let result = Call(inner_context,x.identity,call.registry_id,call.function_id,
                    x.arguments[frame.arguments.start..frame.arguments.start + call.arguments.count],
                    call.descriptor,arena[used..],inner_meter,Poll);
                if result.status != 0 { return gs_expression::InputResult { status: result.status }; }
                if result.bytes_used < 0 || result.bytes_used > arena.len - used { return gs_expression::InputResult { status: fail(MISUSE) }; }
                let copied = owned(result.value,used);
                if copied.status != 0 { return copied; }
                return gs_expression::InputResult { value: copied.value, bytes_used: used + max(result.bytes_used,copied.bytes_used) };
            }
            if operand.kind != gs_relational::SUBQUERY_INPUT { return gs_expression::InputResult { status: fail(MISUSE) }; }
            let subquery = plan.subqueries[operand.source];
            var needle = gs_expression::InputResult {};
            if subquery.kind == gs_relational::IN_SUBQUERY {
                let argument = evaluate(subquery.argument,environment);
                if argument.status != 0 { return gs_expression::InputResult { status: argument.status }; }
                needle = owned(argument.value,0);
                if needle.status != 0 { return needle; }
            }
            let invocation_depth = environment / plan.nodes.len + 1;
            var ready = invocation(b,accounting,x,plan,invocation_depth,environment,subquery.root,inner_meter,inner_context,Poll);
            if ready != 0 { return gs_expression::InputResult { status: fail(ready) }; }
            let substate = x.invocations[invocation_depth].states + subquery.root;
            var result_column: i64 = -1; var result_type = gs_value::Type {};
            if subquery.kind != gs_relational::EXISTS_SUBQUERY {
                if plan.nodes[subquery.root].fields.count == 0 { return gs_expression::InputResult { status: fail(MISUSE) }; }
                let id = plan.ids[plan.nodes[subquery.root].fields.start]; result_type = plan.fields[id].descriptor;
                let selected = physical_fields(plan,subquery.root,x.options.reference);
                for i in selected.count {
                    if !gs_work::spend(inner_meter,inner_context,1,Poll) { return gs_expression::InputResult { status: fail(inner_meter.status) }; }
                    if plan.ids[selected.start + i] == id { result_column = i; break; }
                }
                if result_column < 0 { return gs_expression::InputResult { status: fail(MISUSE) }; }
            }
            var count: u64 = 0; var unknown = false; var found = false;
            var scalar = gs_expression::InputResult { value: gs_value::Value { descriptor: subquery.descriptor } };
            loop {
                let produced = if x.options.reference { advance(invocation_depth,subquery.root,0) } else { drive(invocation_depth,subquery.root) };
                if produced != 0 { ready = if produced == 1 { 0 } else { produced }; break; }
                count += 1;
                if subquery.kind == gs_relational::EXISTS_SUBQUERY { found = true; break; }
                if subquery.kind == gs_relational::IN_SUBQUERY && needle.value.is_null { unknown = true; break; }
                if subquery.kind == gs_relational::SCALAR_SUBQUERY && count > 1 {
                    if failure.status == 0 { failure.status = RANGE; failure.subcode = SCALAR_CARDINALITY; }
                    ready = RANGE; break;
                }
                let row = bytes(b,p,x,substate);
                if row.status != 0 { ready = fail(row.status); break; }
                let directory = gs_value::validate_directory_metered(row.bytes,inner_meter,inner_context,Poll);
                let value = gs_value::decode_field_metered(row.bytes,directory,result_column,result_type,inner_meter,inner_context,Poll);
                if value.status != 0 { ready = fail(value.status); break; }
                if subquery.kind == gs_relational::SCALAR_SUBQUERY {
                    scalar = owned(value.value,0);
                    if scalar.status != 0 { ready = scalar.status; break; }
                } else {
                    if value.value.is_null { unknown = true; }
                    else {
                        let compared = gs_equivalence::compare_metered(needle.value,value.value,inner_meter,inner_context,Poll);
                        if compared.status != 0 { ready = fail(compared.status); break; }
                        if compared.order == 0 { found = true; break; }
                    }
                }
            }
            let cleaned = reset_invocation(invocation_depth);
            if ready == 0 { ready = cleaned; }
            if ready != 0 { return gs_expression::InputResult { status: ready }; }
            if subquery.kind == gs_relational::SCALAR_SUBQUERY { return scalar; }
            return gs_expression::InputResult { value: gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BOOLEAN },
                is_null: subquery.kind == gs_relational::IN_SUBQUERY && !found && unknown,
                integer: if found { 1 } else { 0 } }, bytes_used: needle.bytes_used };
        }
        let arena: u8[:] = if needed == 1 && x.options.expression_bytes != 0 {
            let view = gs_slab::view(p,b,frame.arena);
            if view.status != 0 { x.eval_depth -= 1; return gs_value::ValueResult { status: fail(view.status) }; }
            view.bytes[..x.options.expression_bytes]
        } else { p.bytes[..0] };
        fn refresh(source: gs_work::Pure&, previous: gs_value::Value[:], previous_defined: bool[:]) -> gs_value::Value[:], bool[:] {
            return x.registers[frame.registers.start..frame.registers.start + expression.registers.count],
                x.defined[frame.registers.start..frame.registers.start + expression.registers.count];
        }
        let executed = gs_expression::execute_resolved_into_metered(
            plan.instructions[expression.instructions.start..expression.instructions.start + expression.instructions.count],
            plan.register_types[expression.registers.start..expression.registers.start + expression.registers.count],
            x.constants[expression.constants.start..expression.constants.start + expression.constants.count],
            x.input_types[frame.inputs.start..frame.inputs.start + expression.inputs.count],
            x.parameter_types,parameters,
            x.registers[frame.registers.start..frame.registers.start + expression.registers.count],
            x.defined[frame.registers.start..frame.registers.start + expression.registers.count],
            arena,meter,context,source,json,clock,x.options.reference,Poll,resolve,refresh);
        x.eval_depth -= 1;
        if executed.status != 0 { return gs_value::ValueResult { status: fail(executed.status,executed.subcode), subcode: executed.subcode }; }
        x.evals[depth].result_register = frame.registers.start + executed.value_register;
        return gs_value::ValueResult { value: x.registers[frame.registers.start + executed.value_register] };
    }
    fn eval_value(expression_id: i64, environment: i64) -> gs_value::ValueResult {
        if !x.options.reference && request.input_bytes == 0 &&
           expression_id >= 0 && expression_id < plan.expressions.len && x.expression_arena[expression_id] != 0 {
            let expr = plan.expressions[expression_id];
            if expr.instructions.count == 2 {
                let op0 = plan.instructions[expr.instructions.start];
                let op1 = plan.instructions[expr.instructions.start + 1];
                if op0.opcode == gs_expression::LOAD_COLUMN && op1.opcode == gs_expression::RETURN && op1.a == op0.destination {
                    let operand = plan.operands[plan.ids[expr.inputs.start + op0.index]];
                    if operand.kind == gs_relational::COLUMN_INPUT {
                        let direct = field(b,p,x,plan,environment,operand.source,meter,context,Poll);
                        if direct.status != 0 { fail(direct.status); }
                        return direct;
                    }
                }
            }
        }
        return evaluate(expression_id,environment);
    }
    fn expression_cell(state: i64, column: i64, expression_id: i64, environment: i64) -> i32 {
        let value = eval_value(expression_id,environment);
        if value.status != 0 { return value.status; }
        return fail(put(b,p,x,state,column,value.value,meter,context,Poll));
    }
    fn append_output(handle: gs_query_rows::Handle, state: i64, node_id: i64) -> i32 {
        let fields = physical_fields(plan,node_id,x.options.reference);
        let start = x.states[state].types.start + x.states[state].cells.count * 2;
        if !x.states[state].output_types_ready {
            for i in fields.count {
                if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
                x.types[start + i] = plan.fields[plan.ids[fields.start + i]].descriptor;
            }
            x.states[state].output_types_ready = true;
        }
        let encoded = bytes(b,p,x,state); if encoded.status != 0 { return fail(encoded.status); }
        if !x.options.reference {
            return disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,handle,encoded.bytes,
                x.types[start..start + fields.count],x.options.temp_parent,meter,context,io,Poll));
        }
        let scratch = x.states[state].cells.start;
        return disk(gs_query_join::append_encoded(b,p,tracker,run,quota,rows,handle,encoded.bytes,x.types[start..start + fields.count],
            x.values[scratch..scratch + fields.count],x.options.temp_parent,meter,context,io,Poll));
    }
    fn is_bigint_only(fields: gs_relational::Span) -> bool {
        if fields.count < 1 || fields.count > 8 { return false; }
        for i in fields.count {
            if plan.fields[plan.ids[fields.start + i]].descriptor.tag != gs_value::BIGINT { return false; }
        }
        return true;
    }
    fn is_identity_project(node_id: i64) -> bool {
        let node = plan.nodes[node_id];
        if node.kind != gs_relational::PROJECT || node.left < 0 { return false; }
        let projection = plan.projections[node.spec];
        if projection.index_fields.count != 0 { return false; }
        let projected = node.required;
        let child_req = plan.nodes[node.left].required;
        if child_req.count != projected.count { return false; }
        for i in projected.count {
            let field_id = plan.ids[projected.start + i];
            var logical: i64 = -1;
            for j in node.fields.count { if plan.ids[node.fields.start + j] == field_id { logical = j; break; } }
            if logical < 0 { return false; }
            let expr_id = plan.ids[projection.expressions.start + logical];
            if expr_id < 0 || expr_id >= plan.expressions.len { return false; }
            let expr = plan.expressions[expr_id];
            if expr.instructions.count != 2 || expr.inputs.count != 1 { return false; }
            let op0 = plan.instructions[expr.instructions.start];
            let op1 = plan.instructions[expr.instructions.start + 1];
            if op0.opcode != gs_expression::LOAD_COLUMN || op0.index != 0 ||
               op1.opcode != gs_expression::RETURN || op1.a != op0.destination { return false; }
            let operand = plan.operands[plan.ids[expr.inputs.start]];
            let expected = plan.ids[child_req.start + i];
            if operand.kind != gs_relational::COLUMN_INPUT ||
               (operand.source != expected && plan.fields[expected].operand != plan.fields[operand.source].operand) ||
               !gs_cast::identical(expr.descriptor,plan.fields[expected].descriptor) { return false; }
        }
        return true;
    }
    fn unwrap_direct_scan(inv: i64, node_id: i64) -> i64 {
        if x.options.reference || inv != 0 || node_id < 0 { return -1; }
        var cur = node_id;
        if plan.nodes[cur].kind == gs_relational::PROJECT {
            if !is_identity_project(cur) { return -1; }
            cur = plan.nodes[cur].left;
            if cur < 0 { return -1; }
        }
        let node = plan.nodes[cur];
        if node.kind != gs_relational::SCAN { return -1; }
        let source = plan.sources[node.spec];
        if source.row_identity >= 0 || source.arguments.count != 0 { return -1; }
        if source.index_id != 0 && (!source.covering || source.index_reverse) { return -1; }
        if cur == x.source_filter { return -1; }
        let st = x.invocations[inv].states + cur;
        if x.states[st].source_filtered || x.states[st].source_projected >= 0 || x.states[st].source_batch_output { return -1; }
        return cur;
    }
    fn unwrap_direct_join(inv: i64, node_id: i64, col_map: i64[:]) -> i64 {
        if x.options.reference || inv != 0 || node_id < 0 { return -1; }
        let out_fields = physical_fields(plan,node_id,false);
        if out_fields.count <= 0 || out_fields.count > 8 || out_fields.count > col_map.len { return -1; }
        var cur = node_id;
        var has_proj = false; var proj_map: i64[8] = [0;8];
        if plan.nodes[cur].kind == gs_relational::PROJECT {
            let pnode = plan.nodes[cur];
            let p_in = physical_fields(plan,pnode.left,false);
            let spec = plan.projections[pnode.spec];
            if spec.index_fields.count != 0 { return -1; }
            for i in out_fields.count {
                let fid = plan.ids[out_fields.start + i];
                var logical: i64 = -1;
                for j in pnode.fields.count { if plan.ids[pnode.fields.start + j] == fid { logical = j; break; } }
                if logical < 0 || logical >= spec.expressions.count { return -1; }
                let expr_id = plan.ids[spec.expressions.start + logical];
                let dc = direct_column_index(expr_id,p_in);
                if dc < 0 { return -1; }
                let f_in = plan.fields[plan.ids[p_in.start + dc]];
                let f_out = plan.fields[fid];
                if !gs_cast::identical(f_in.descriptor,f_out.descriptor) { return -1; }
                proj_map[i] = dc;
            }
            has_proj = true;
            cur = pnode.left;
            if cur < 0 { return -1; }
        }
        if plan.nodes[cur].kind == gs_relational::JOIN_CHOICE {
            cur = plan.nodes[cur].left;
            if cur < 0 { return -1; }
        }
        if plan.nodes[cur].kind != gs_relational::JOIN { return -1; }
        let jnode = plan.nodes[cur];
        let join = plan.joins[jnode.spec];
        if join.access_path != gs_relational::HASH || join.kind != gs_relational::INNER ||
           (join.predicate >= 0 && !join.keys_exact) || join.merged_fields.count != 0 ||
           join.left_keys.count != 1 || join.right_keys.count != 1 { return -1; }
        let jl = physical_fields(plan,jnode.left,false);
        let jr = physical_fields(plan,jnode.right,false);
        let jo = physical_fields(plan,cur,false);
        if !is_bigint_only(jl) || !is_bigint_only(jr) || !is_bigint_only(jo) || jo.count > 8 { return -1; }
        var j_map: i64[8] = [0;8];
        for column in jo.count {
            let id = plan.ids[jo.start + column];
            let canonical = plan.operands[plan.fields[id].operand].source;
            let op_id = plan.fields[id].operand;
            var mapped: i64 = 1000000;
            for i in jl.count {
                let child_id = plan.ids[jl.start + i];
                if child_id == canonical || plan.fields[child_id].operand == op_id { mapped = i; break; }
            }
            if mapped == 1000000 {
                for i in jr.count {
                    let child_id = plan.ids[jr.start + i];
                    if child_id == canonical || plan.fields[child_id].operand == op_id { mapped = -1 - i; break; }
                }
            }
            if mapped == 1000000 { return -1; }
            j_map[column] = mapped;
        }
        for i in out_fields.count {
            let ji = if has_proj { proj_map[i] } else { i };
            if ji < 0 || ji >= jo.count { return -1; }
            col_map[i] = j_map[ji];
        }
        return cur;
    }
    fn unwrap_direct_window(inv: i64, node_id: i64, col_map: i64[:]) -> i64 {
        if x.options.reference || inv != 0 || node_id < 0 { return -1; }
        let out_fields = physical_fields(plan,node_id,false);
        if out_fields.count <= 0 || out_fields.count > 8 || out_fields.count > col_map.len { return -1; }
        var cur = node_id;
        var has_proj = false; var proj_map: i64[8] = [0;8];
        if plan.nodes[cur].kind == gs_relational::PROJECT {
            let pnode = plan.nodes[cur];
            let p_in = physical_fields(plan,pnode.left,false);
            let spec = plan.projections[pnode.spec];
            if spec.index_fields.count != 0 { return -1; }
            for i in out_fields.count {
                let fid = plan.ids[out_fields.start + i];
                var logical: i64 = -1;
                for j in pnode.fields.count { if plan.ids[pnode.fields.start + j] == fid { logical = j; break; } }
                if logical < 0 || logical >= spec.expressions.count { return -1; }
                let expr_id = plan.ids[spec.expressions.start + logical];
                let dc = direct_column_index(expr_id,p_in);
                if dc < 0 { return -1; }
                let f_in = plan.fields[plan.ids[p_in.start + dc]];
                let f_out = plan.fields[fid];
                if !gs_cast::identical(f_in.descriptor,f_out.descriptor) { return -1; }
                proj_map[i] = dc;
            }
            has_proj = true;
            cur = pnode.left;
            if cur < 0 { return -1; }
        }
        if plan.nodes[cur].kind != gs_relational::WINDOW { return -1; }
        for i in out_fields.count { col_map[i] = if has_proj { proj_map[i] } else { i }; }
        return cur;
    }
    fn unwrap_direct_group(inv: i64, node_id: i64, col_map: i64[:]) -> i64 {
        if x.options.reference || inv != 0 || node_id < 0 { return -1; }
        let out_fields = physical_fields(plan,node_id,false);
        if out_fields.count <= 0 || out_fields.count > 8 || out_fields.count > col_map.len || !is_bigint_only(out_fields) { return -1; }
        var cur = node_id;
        var has_proj = false; var proj_map: i64[8] = [0;8];
        if plan.nodes[cur].kind == gs_relational::PROJECT {
            let pnode = plan.nodes[cur];
            let p_in = physical_fields(plan,pnode.left,false);
            let spec = plan.projections[pnode.spec];
            if spec.index_fields.count != 0 { return -1; }
            for i in out_fields.count {
                let fid = plan.ids[out_fields.start + i];
                var logical: i64 = -1;
                for j in pnode.fields.count { if plan.ids[pnode.fields.start + j] == fid { logical = j; break; } }
                if logical < 0 || logical >= spec.expressions.count { return -1; }
                let expr_id = plan.ids[spec.expressions.start + logical];
                let dc = direct_column_index(expr_id,p_in);
                if dc < 0 { return -1; }
                let f_in = plan.fields[plan.ids[p_in.start + dc]];
                let f_out = plan.fields[fid];
                if !gs_cast::identical(f_in.descriptor,f_out.descriptor) { return -1; }
                proj_map[i] = dc;
            }
            has_proj = true;
            cur = pnode.left;
            if cur < 0 { return -1; }
        }
        if plan.nodes[cur].kind != gs_relational::GROUP { return -1; }
        let gnode = plan.nodes[cur];
        let gspec = plan.groups[gnode.spec];
        if gspec.keys.count != 1 || gspec.aggregates.count > 8 { return -1; }
        let g_out = physical_fields(plan,cur,false);
        if !is_bigint_only(g_out) { return -1; }
        for i in out_fields.count {
            let gi = if has_proj { proj_map[i] } else { i };
            if gi < 0 || gi >= g_out.count { return -1; }
            let id = plan.ids[g_out.start + gi];
            var mapped: i64 = -1;
            if gspec.key_fields.count == 1 && plan.ids[gspec.key_fields.start] == id { mapped = 0; }
            else {
                for a in gspec.aggregates.count {
                    if plan.aggregates[plan.ids[gspec.aggregates.start + a]].output == id { mapped = 1 + a; break; }
                }
            }
            if mapped < 0 { return -1; }
            col_map[i] = mapped;
        }
        return cur;
    }
    fn pull_scan_batch(inv: i64, scan_id: i64, demand: Demand) -> Pulled {
        let base = x.invocations[inv].states; let st = base + scan_id;
        let node = plan.nodes[scan_id];
        if x.states[st].done { return Pulled { done: true }; }
        if x.states[st].phase == 0 {
            var source = plan.sources[node.spec];
            source.reuse_leaf = true;
            source.batch_predicate = -1; source.batch_projection = -1; source.batch_output = false;
            let opened = Open(context,x.identity,scan_id,node,source,x.values[..0],meter,Poll);
            if opened.diagnostic.status != 0 { failure = retain(failure,opened.diagnostic); return Pulled { diagnostic: opened.diagnostic }; }
            if opened.cursor == 0 { let _ = fail(MISUSE); return Pulled { diagnostic: failure }; }
            x.states[st].cursor = opened.cursor; x.states[st].phase = 1;
            x.states[st].source_filtered = opened.filtered;
            x.states[st].source_projected = opened.projected;
            x.states[st].source_batch_output = opened.batch_output;
        }
        var ready = ensure_metered(b,p,x,x.states[st].output,4096,0,meter,context,Poll);
        if ready != 0 { let _ = fail(ready); return Pulled { diagnostic: failure }; }
        loop {
            let view = gs_slab::view(p,b,x.states[st].output);
            if view.status != 0 { let _ = fail(view.status); return Pulled { diagnostic: failure }; }
            let pulled = Next(context,x.identity,x.states[st].cursor,view.bytes,meter,demand,Poll);
            if pulled.diagnostic.status != 0 { failure = retain(failure,pulled.diagnostic); return pulled; }
            if pulled.done {
                let cursor = x.states[st].cursor; x.states[st].cursor = 0;
                let ended = Close(context,x.identity,cursor,Diagnostic {});
                if ended.status != 0 { failure = retain(failure,ended); return Pulled { diagnostic: ended }; }
                x.states[st].done = true; return Pulled { done: true };
            }
            if pulled.empty_count != 0 || pulled.batch_rows != 0 { return pulled; }
            if pulled.required > view.bytes.len {
                let admitted = admit_row(x,pulled.required);
                if admitted != 0 { let _ = fail(admitted); return Pulled { diagnostic: failure }; }
                ready = ensure_metered(b,p,x,x.states[st].output,pulled.required,0,meter,context,Poll);
                if ready != 0 { let _ = fail(ready); return Pulled { diagnostic: failure }; }
                continue;
            }
            if pulled.bytes <= 0 || pulled.bytes > view.bytes.len || pulled.required != pulled.bytes {
                let _ = fail(MISUSE); return Pulled { diagnostic: failure };
            }
            let req = node.required;
            if !pulled.validated {
                let dir = gs_value::validate_directory_metered(view.bytes[..pulled.bytes],meter,context,Poll);
                if dir.status != 0 || dir.fields != req.count {
                    let _ = fail(if dir.status != 0 { dir.status } else { gs_value::CORRUPT });
                    return Pulled { diagnostic: failure };
                }
                x.states[st].output_directory = dir;
            } else {
                x.states[st].output_directory = gs_query_order::fast_directory(req.count);
            }
            x.states[st].output_bytes = pulled.bytes;
            return pulled;
        }
    }
    fn materialize(inv: i64, child: i64, handle: gs_query_rows::Handle) -> i32 {
        let scan_id = unwrap_direct_scan(inv,child);
        if scan_id >= 0 && is_bigint_only(plan.nodes[scan_id].required) {
            let base = x.invocations[inv].states; let st = base + scan_id;
            let cols = plan.nodes[scan_id].required.count;
            var types: gs_value::Type[8] = [gs_value::Type {};8];
            var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8]; var row_buf: u8[128] = [0;128];
            loop {
                let pulled = pull_scan_batch(inv,scan_id,Demand { rows: 128, columnar: true });
                if pulled.diagnostic.status != 0 { return pulled.diagnostic.status; }
                if pulled.done { return 0; }
                if pulled.batch_rows > 0 {
                    let view = gs_slab::view(p,b,x.states[st].output);
                    if view.status != 0 { return fail(view.status); }
                    let buf = view.bytes; let stride = pulled.batch_stride; let nbase = cols * stride * 8;
                    for r in pulled.batch_rows {
                        for c in cols {
                            pres[c] = buf[nbase + c * stride + r];
                            vals[c] = gs_page::read_u64(buf,(c * stride + r) * 8) as! i64;
                        }
                        let len = encode_bigint_row(row_buf,vals,pres,cols);
                        let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,handle,
                            row_buf[..len],types[..cols],x.options.temp_parent,meter,context,io,Poll));
                        if saved != 0 { return saved; }
                    }
                } else {
                    let row = bytes(b,p,x,st); if row.status != 0 { return fail(row.status); }
                    let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,handle,
                        row.bytes,types[..cols],x.options.temp_parent,meter,context,io,Poll));
                    if saved != 0 { return saved; }
                }
            }
        }
        loop {
            let produced = advance(inv,child,0);
            if produced != 0 { return if produced == 1 { 0 } else { produced }; }
            let appended = append_output(handle,x.invocations[inv].states + child,child);
            if appended != 0 { return appended; }
        }
    }
    // Streaming exact presence: normalized hash directory for the active
    // admitted buffer, binary search in immutable sorted binary-tier runs.
    // Each row participates in O(log N) linear tier merges; lookup is expected
    // O(1) before spill and O(log² N) afterward, with bounded row heads.
    fn presence_lookup(state: i64, presence: i64, columns: i64) -> i32 {
        let candidate = bytes(b,p,x,state); if candidate.status != 0 { return fail(candidate.status); }
        let ts = x.states[state].types.start; let ks = x.states[state].keys.start;
        let is = x.states[state].indices.start; let scratch = x.states[state].cells.start;
        if x.presences[presence].hash.runtime != 0 {
            var cursor = gs_query_join::begin(hashes,x.presences[presence].hash,candidate.bytes,x.types[ts..ts + columns + 1],
                x.indices[is..is + columns],x.values[scratch..scratch + columns],meter,context,Poll);
            if cursor.status != 0 { return fail(cursor.status); }
            let found = gs_query_join::next(b,p,run,rows,hashes,x.presences[presence].hash,x.presences[presence].active,cursor,
                candidate.bytes,x.types[ts..ts + columns + 1],x.types[ts..ts + columns + 1],x.indices[is..is + columns],
                x.indices[is..is + columns],meter,context,io,Poll);
            if found.status != 0 { failure = retain(failure,Diagnostic { status: found.status, native_status: found.native_status, error: found.error }); return found.status; }
            if !found.end { return 1; }
        }
        for tier in x.presences[presence].tiers {
            let handle = x.presences[presence].runs[tier]; if handle.runtime == 0 { continue; }
            var low: u64 = 0; var high = gs_query_rows::count(rows,handle);
            while low < high {
                if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
                let middle = low + (high - low) / 2; let row = read(handle,middle); if row.status != 0 { return row.status; }
                let compared = gs_query_order::compare(candidate.bytes,row.bytes,x.types[ts..ts + columns + 1],x.keys[ks..ks + columns],0,0,meter,context,Poll);
                if compared.status != 0 { return fail(compared.status); }
                if compared.order == 0 { return 1; } if compared.order < 0 { high = middle; } else { low = middle + 1; }
            }
        }
        return 0;
    }
    fn presence_flush(state: i64, presence: i64, columns: i64) -> i32 {
        let ts = x.states[state].types.start; let ks = x.states[state].keys.start; let scratch = x.states[state].cells.start;
        var options = gs_query_sort::Options { memory_bytes: x.options.memory_bytes, hard_row_bytes: x.options.hard_row_bytes,
            temp_parent: x.options.temp_parent, max_fan_in: x.options.merge_fan_in };
        let maximum = gs_query_rows::max_row_bytes(rows,x.presences[presence].active); if maximum >= 12 { options.hard_row_bytes = maximum; }
        let ordered = gs_query_sort::sort(b,p,tracker,run,quota,rows,sorts,x.presences[presence].active,
            x.types[ts..ts + columns + 1],x.keys[ks..ks + columns],columns,x.owner,x.identity.runtime,x.identity.invocation,options,meter,context,io,Poll);
        x.states[state].sort = ordered.handle; if disk(ordered.diagnostic) != 0 { return failure.status; }
        x.presences[presence].carry = store(); if failure.status != 0 { return failure.status; }
        loop {
            let row = gs_query_sort::next(b,p,run,rows,sorts,x.states[state].sort,x.types[ts..ts + columns + 1],x.keys[ks..ks + columns],meter,context,io,Poll);
            if row.status != 0 { failure = retain(failure,Diagnostic { status: row.status, native_status: row.native_status, error: row.error }); return row.status; }
            if row.end { break; }
            let saved = disk(gs_query_join::append_encoded(b,p,tracker,run,quota,rows,x.presences[presence].carry,row.bytes,
                x.types[ts..ts + columns + 1],x.values[scratch..scratch + columns + 1],x.options.temp_parent,meter,context,io,Poll));
            if saved != 0 { return saved; }
        }
        let closed = disk(gs_query_sort::close(b,p,tracker,run,quota,rows,sorts,x.states[state].sort,meter,context,io,Poll)); if closed != 0 { return closed; }
        let unindexed = gs_query_join::close(b,hashes,x.presences[presence].hash); if unindexed != 0 { return fail(unindexed); }
        let removed = drop(x.presences[presence].active); if removed != 0 { return removed; }
        for tier in 64 {
            if x.presences[presence].runs[tier].runtime == 0 {
                x.presences[presence].runs[tier] = x.presences[presence].carry; x.presences[presence].carry = gs_query_rows::Handle {};
                if tier + 1 > x.presences[presence].tiers { x.presences[presence].tiers = tier + 1; } return 0;
            }
            x.presences[presence].pending = store(); if failure.status != 0 { return failure.status; }
            let left = x.presences[presence].runs[tier]; let right = x.presences[presence].carry;
            let lc = gs_query_rows::count(rows,left); let rc = gs_query_rows::count(rows,right); var l: u64 = 0; var r: u64 = 0;
            while l < lc || r < rc {
                if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
                let a = if l < lc { read(left,l) } else { gs_spool::Row {} }; if a.status != 0 { return a.status; }
                let z = if r < rc { read(right,r) } else { gs_spool::Row {} }; if z.status != 0 { return z.status; }
                var choose_left = r == rc;
                if l < lc && r < rc {
                    let compared = gs_query_order::compare(a.bytes,z.bytes,x.types[ts..ts + columns + 1],x.keys[ks..ks + columns],0,0,meter,context,Poll);
                    if compared.status != 0 { return fail(compared.status); } choose_left = compared.order <= 0;
                }
                let selected = if choose_left { a.bytes } else { z.bytes };
                let saved = disk(gs_query_join::append_encoded(b,p,tracker,run,quota,rows,x.presences[presence].pending,selected,
                    x.types[ts..ts + columns + 1],x.values[scratch..scratch + columns + 1],x.options.temp_parent,meter,context,io,Poll));
                if saved != 0 { return saved; } if choose_left { l += 1; } else { r += 1; }
            }
            var removed = drop(x.presences[presence].runs[tier]); if removed == 0 { removed = drop(x.presences[presence].carry); }
            if removed != 0 { return removed; }
            x.presences[presence].carry = x.presences[presence].pending; x.presences[presence].pending = gs_query_rows::Handle {};
        }
        return fail(LIMIT);
    }
    fn presence_candidate(state: i64, presence: i64, columns: i64) -> i32 {
        let ordinal = if x.presences[presence].active.runtime == 0 { 0 } else { gs_query_rows::count(rows,x.presences[presence].active) };
        let ready = put(b,p,x,state,columns,gs_value::Value { is_null: false, integer: ordinal as i64 },meter,context,Poll);
        return if ready != 0 { fail(ready) } else { fail(encode(b,p,x,state,columns + 1,meter,context,Poll)) };
    }
    fn presence_directory(presence: i64, capacity: i64) -> i32 {
        var buckets: i64 = 1;
        while buckets < capacity * 2 { buckets *= 2; }
        let index = gs_query_join::open(b,hashes,x.owner,x.identity.runtime,x.identity.invocation,capacity,buckets,
            x.options.hash_key0,x.options.hash_key1,gs_equivalence::GROUPING,meter,context,Poll);
        if index.status != 0 { return hash_failure(index); }
        x.presences[presence].staged_hash = index.handle;
        if x.presences[presence].hash.runtime != 0 {
            let copied = gs_query_join::rehash(hashes,x.presences[presence].hash,index.handle,meter,context,Poll);
            if copied != 0 { return fail(copied); }
            let closed = gs_query_join::close(b,hashes,x.presences[presence].hash); if closed != 0 { return fail(closed); }
        }
        x.presences[presence].hash = x.presences[presence].staged_hash;
        x.presences[presence].staged_hash = gs_query_join::Handle {};
        x.presences[presence].capacity = capacity;
        return 0;
    }
    fn presence_add(state: i64, presence: i64, columns: i64) -> i32 {
        let found = presence_lookup(state,presence,columns); if found != 0 { return found; }
        let maximum = x.options.memory_bytes / 64;
        let capacity = x.presences[presence].capacity;
        if x.presences[presence].active.runtime != 0 && gs_query_rows::count(rows,x.presences[presence].active) == capacity as u64 {
            let grown = if capacity < maximum { presence_directory(presence,min(capacity * 2,maximum)) }
                else { presence_flush(state,presence,columns) };
            if grown != 0 { return grown; }
        }
        if x.presences[presence].hash.runtime == 0 {
            // Fixed startup for short runs; O(actual distinct rows) until the
            // configured spill threshold. Within this run, reuse full tiers.
            let ready = presence_directory(presence,if capacity == 0 { 16 } else { capacity });
            if ready != 0 { return ready; }
            x.presences[presence].active = store(); if failure.status != 0 { return failure.status; }
        }
        let ordinal = gs_query_rows::count(rows,x.presences[presence].active);
        var ready: i32 = 0;
        if x.cells[x.states[state].cells.start + columns].integer != ordinal as i64 {
            ready = presence_candidate(state,presence,columns); if ready != 0 { return ready; }
        }
        let scratch = x.states[state].cells.start; let ts = x.states[state].types.start; let is = x.states[state].indices.start;
        ready = append(x.presences[presence].active,state,columns + 1); if ready != 0 { return ready; }
        let candidate = bytes(b,p,x,state); if candidate.status != 0 { return fail(candidate.status); }
        return fail(gs_query_join::insert(hashes,x.presences[presence].hash,candidate.bytes,ordinal,x.types[ts..ts + columns + 1],
            x.indices[is..is + columns],x.values[scratch..scratch + columns],meter,context,Poll));
    }
    fn member(handle: gs_query_rows::Handle, state: i64, count: i64) -> i32 {
        let encoded = encode(b,p,x,state,count,meter,context,Poll);
        if encoded != 0 { return fail(encoded); }
        let candidate = bytes(b,p,x,state);
        if candidate.status != 0 { return fail(candidate.status); }
        let type_start = x.states[state].types.start;
        for i in gs_query_rows::count(rows,handle) {
            let row = read(handle,i);
            if row.status != 0 { return row.status; }
            let equal = gs_query_order::equal_all(candidate.bytes,row.bytes,x.types[type_start..type_start + count],meter,context,Poll);
            if equal.status != 0 { return fail(equal.status); }
            if equal.truth == gs_equivalence::TRUE { return 1; }
        }
        return 0;
    }
    fn close_subtree(inv: i64, node_id: i64) -> i32 {
        if x.cleanup_epoch == gs_memory::MAX_GENERATION {
            for i in x.states.len { x.states[i].cleanup_epoch = 0; }
            x.cleanup_epoch = 0;
        }
        x.cleanup_epoch += 1; let epoch = x.cleanup_epoch; let base = x.invocations[inv].states;
        var head = node_id; x.states[base + node_id].cleanup_next = -1; x.states[base + node_id].cleanup_epoch = epoch;
        var result = failure;
        while head >= 0 {
            let node = plan.nodes[head]; let state = base + head; head = x.states[state].cleanup_next;
            if x.states[state].closed { continue; }
            // The root invocation owns a provider occurrence's replay cache.
            // Subtree exhaustion must not destroy statement-wide snapshots.
            if inv != 0 || node.kind != gs_relational::PROVIDER || state - base == x.single_pass_provider {
                result = close_state(b,p,tracker,run,quota,rows,hashes,sorts,x,state,result,context,meter,io,Close,Poll);
            }
            for side in 2 {
                let child = if side == 0 { node.left } else { node.right };
                if child >= 0 && x.states[base + child].cleanup_epoch != epoch {
                    x.states[base + child].cleanup_epoch = epoch; x.states[base + child].cleanup_next = head; head = child;
                }
            }
        }
        failure = result; return result.status;
    }
    recursive fn advance(inv: i64, node_id: i64, depth: i64, demand: Demand = Demand {}) -> i32 {
        if x.options.reference {
            let result = produce(inv,node_id,depth,demand);
            if result == 1 { let ended = close_subtree(inv,node_id); if ended != 0 { return ended; } }
            return result;
        }
        if x.executing < 0 { return fail(MISUSE); }
        let frame = x.executing;
        if x.frames[frame].child_ready {
            if x.frames[frame].child_invocation != inv || x.frames[frame].child_node != node_id { return fail(MISUSE); }
            x.frames[frame].child_ready = false; return x.frames[frame].child_status;
        }
        x.frames[frame].child_demand = demand;
        x.request_invocation = inv; x.request_node = node_id; return 2;
    }
    recursive fn drive(inv: i64, node_id: i64, demand: Demand = Demand {}) -> i32 {
        let base = x.stack_used; let saved_executing = x.executing;
        fn push(invocation: i64, node: i64, requested: Demand) -> i32 {
            if x.stack_used >= x.options.nesting { return fail(LIMIT,gs_error::RECURSION); }
            if x.stack_used == x.frames.len {
                let admitted = push_value(x.frames_vector,x.frames,accounting.frames,b,ExecutionFrame {},meter,context,Poll);
                if admitted != 0 { return fail(admitted); }
            }
            x.frames[x.stack_used] = ExecutionFrame { invocation: invocation, node: node, demand: requested }; x.stack_used += 1; return 0;
        }
        var result = push(inv,node_id,demand); if result != 0 { return result; }
        loop {
            let frame = x.stack_used - 1; x.executing = frame;
            result = produce(x.frames[frame].invocation,x.frames[frame].node,x.stack_used - base - 1,x.frames[frame].demand);
            if result == 2 {
                result = push(x.request_invocation,x.request_node,x.frames[frame].child_demand);
                if result == 0 { continue; }
            }
            if result > 1 { x.stack_used = base; x.executing = saved_executing; return result; }
            if result == 1 {
                let ended = close_subtree(x.frames[frame].invocation,x.frames[frame].node);
                if ended != 0 { x.stack_used = base; x.executing = saved_executing; return ended; }
            }
            let completed = x.frames[frame]; x.stack_used -= 1;
            if x.stack_used == base { x.executing = saved_executing; return result; }
            x.frames[x.stack_used - 1].child_invocation = completed.invocation;
            x.frames[x.stack_used - 1].child_node = completed.node;
            x.frames[x.stack_used - 1].child_status = result; x.frames[x.stack_used - 1].child_ready = true;
        }
    }
    fn logical_positions(state: i64, node_id: i64) -> i32 {
        if x.states[state].mapping_ready { return 0; }
        let node = plan.nodes[node_id]; let selected = physical_fields(plan,node_id,x.options.reference); let start = x.states[state].indices.start;
        for i in selected.count {
            var logical: i64 = 0;
            while logical < node.fields.count && plan.ids[node.fields.start + logical] != plan.ids[selected.start + i] {
                if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); } logical += 1;
            }
            if logical == node.fields.count { return fail(MISUSE); } x.indices[start + i] = logical;
        }
        x.states[state].mapping_ready = true; return 0;
    }
    fn same_output(input: gs_relational::Span, output: gs_relational::Span) -> bool {
        if input.count != output.count { return false; }
        if input.start == output.start { return true; }
        for i in input.count {
            if !gs_work::spend(meter,context,1,Poll) || plan.ids[input.start + i] != plan.ids[output.start + i] { return false; }
        }
        return true;
    }
    recursive fn produce(inv: i64, node_id: i64, depth: i64, demand: Demand) -> i32 {
        if depth >= x.options.nesting || inv >= x.options.nesting { return fail(LIMIT,gs_error::RECURSION); }
        if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
        let base = x.invocations[inv].states;
        let state = base + node_id; let node = plan.nodes[node_id];
        if x.states[state].done { return 1; }
        let left = base + node.left; let right = base + node.right;
        if node.kind == gs_relational::UNIT {
            if x.states[state].phase != 0 { x.states[state].done = true; return 1; }
            x.states[state].phase = 1; clear_cells(x,state);
            return fail(encode(b,p,x,state,0,meter,context,Poll));
        }
        if node.kind == gs_relational::VALUES {
            let specification = plan.values[node.spec];
            if x.states[state].row >= specification.rows as u64 { x.states[state].done = true; return 1; }
            let mapped = logical_positions(state,node_id); if mapped != 0 { return mapped; }
            clear_cells(x,state);
            let projected = physical_fields(plan,node_id,x.options.reference);
            for column in projected.count {
                let logical = x.indices[x.states[state].indices.start + column];
                let expression = plan.ids[specification.expressions.start + x.states[state].row as i64 * specification.columns + logical];
                let result = expression_cell(state,column,expression,state);
                if result != 0 { return result; }
            }
            x.states[state].row += 1;
            return fail(encode(b,p,x,state,projected.count,meter,context,Poll));
        }
        if node.kind == gs_relational::JOIN_CHOICE {
            let child = if x.options.reference { node.right } else { node.left };
            if x.states[base + child].output.pool == 0 && x.states[state].output.pool != 0 {
                x.states[base + child].output = x.states[state].output;
                x.states[state].output = gs_slab::Handle {};
                publish_output(x,state,0);
            }
            let produced = advance(inv,child,depth + 1);
            if produced != 0 { if produced == 1 { x.states[state].done = true; } return produced; }
            // Both roots have the same field IDs in the same logical and
            // physical order. Move ownership of the encoded row.
            take_output(x,state,base + child);
            return 0;
        }
        if node.kind == gs_relational::INDEX_UNION && !x.options.reference { return indexed_join(inv,node_id,depth); }
        if node.kind == gs_relational::SCAN || node.kind == gs_relational::PROVIDER || node.kind == gs_relational::INDEX_UNION {
            // A provider occurrence owns one lazy, replayable statement-wide
            // snapshot, not one snapshot per correlated/recursive invocation.
            // PostgreSQL nodeMaterial.c uses the same prefix-store/underlying-EOF
            // split: O(source rows + visited replay rows), bounded spill storage.
            let replay = node.kind == gs_relational::PROVIDER && (inv != 0 || node_id != x.single_pass_provider);
            let source_state = if replay { x.invocations[0].states + node_id } else { state };
            if replay && x.states[source_state].phase != 0 {
                if x.states[source_state].store.runtime == 0 { return fail(MISUSE); }
                if x.states[state].row < gs_query_rows::count(rows,x.states[source_state].store) {
                    let saved = read(x.states[source_state].store,x.states[state].row);
                    if saved.status != 0 { return saved.status; }
                    let copied = copy_row(b,p,x,state,saved.bytes,meter,context,Poll);
                    if copied != 0 { return fail(copied); }
                    x.states[state].row += 1; return 0;
                }
                if x.states[source_state].phase == 2 { x.states[state].done = true; return 1; }
            }
            var source = plan.sources[node.spec];
            let row_probe = source.row_identity >= 0 && source.index_id == 0;
            let argument_count = if row_probe { 1 } else if x.options.reference && source.index_id != 0 { 0 } else { source.arguments.count };
            if x.options.reference { source.index_id = 0; source.covering = false; source.index_reverse = false; }
            if x.states[source_state].phase == 0 {
                clear_cells(x,source_state);
                for i in argument_count {
                    let environment = if x.states[source_state].source_outer >= 0 { x.states[source_state].source_outer } else { source_state };
                    var result: i32 = 0;
                    if row_probe {
                        let value = field(b,p,x,plan,environment,source.row_identity,meter,context,Poll);
                        if value.status != 0 { return fail(value.status); }
                        result = fail(put(b,p,x,source_state,i,value.value,meter,context,Poll));
                    } else { result = expression_cell(source_state,i,plan.ids[source.arguments.start + i],environment); }
                    if result != 0 { return result; }
                }
                let ready = values(b,p,x,source_state,argument_count,meter,context,Poll);
                if ready != 0 { return fail(ready); }
                let start = x.states[source_state].cells.start;
                var selected_node = node; selected_node.required = physical_fields(plan,node_id,x.options.reference);
                if node.kind == gs_relational::INDEX_UNION { selected_node.kind = gs_relational::SCAN; }
                source.reuse_leaf = !x.options.reference && node.kind == gs_relational::SCAN &&
                    source.index_id == 0 && source.row_identity < 0;
                if inv == 0 && x.source_filter >= 0 && plan.nodes[x.source_filter].left == node_id {
                    source.batch_predicate = plan.nodes[x.source_filter].spec;
                }
                if inv == 0 && x.source_projection >= 0 {
                    let input = plan.nodes[x.source_projection].left;
                    if input == node_id || (input == x.source_filter && plan.nodes[input].left == node_id) {
                        source.batch_projection = x.source_projection;
                    }
                }
                // Above the fused projection only exact, schema-preserving
                // LIMIT/OFFSET nodes can forward a loan without reading rows.
                if request.batch_rows != 0 && source.batch_projection >= 0 {
                    var output = plan.root;
                    while output != source.batch_projection {
                        let outer = plan.nodes[output];
                        if outer.kind != gs_relational::LIMIT || !same_output(plan.nodes[outer.left].required,outer.required) { break; }
                        output = outer.left;
                    }
                    if meter.status != 0 { return fail(meter.status); }
                    source.batch_output = output == source.batch_projection;
                }
                let opened = Open(context,x.identity,node_id,selected_node,source,x.values[start..start + argument_count],meter,Poll);
                if opened.diagnostic.status != 0 { failure = retain(failure,opened.diagnostic); return opened.diagnostic.status; }
                if opened.cursor == 0 { return fail(MISUSE); }
                x.states[source_state].cursor = opened.cursor; x.states[source_state].phase = 1;
                x.states[source_state].source_filtered = opened.filtered;
                x.states[source_state].source_projected = opened.projected;
                x.states[source_state].source_batch_output = opened.batch_output;
                if opened.batch_output && !source.batch_output { return fail(MISUSE); }
                if opened.projected >= 0 && (replay || opened.projected != source.batch_projection ||
                    (source.batch_predicate >= 0 && !opened.filtered)) { return fail(MISUSE); }
                if replay {
                    x.states[source_state].store = store(); if failure.status != 0 { return failure.status; }
                }
            }
            let typed = x.states[source_state].source_batch_output;
            var ready: i32 = 0;
            if !typed {
                ready = ensure_metered(b,p,x,x.states[source_state].output,4096,0,meter,context,Poll);
                if ready != 0 { return fail(ready); }
            }
            loop {
                let output: u8[:] = if typed { p.bytes[..0] } else {
                    let view = gs_slab::view(p,b,x.states[source_state].output);
                    if view.status != 0 { return fail(view.status); }
                    view.bytes
                };
                let pulled = Next(context,x.identity,x.states[source_state].cursor,output,meter,demand,Poll);
                if pulled.diagnostic.status != 0 { failure = retain(failure,pulled.diagnostic); return pulled.diagnostic.status; }
                if pulled.done {
                    if pulled.bytes != 0 || pulled.required != 0 || pulled.batch.rows != 0 { return fail(MISUSE); }
                    let cursor = x.states[source_state].cursor; x.states[source_state].cursor = 0;
                    let ended = Close(context,x.identity,cursor,Diagnostic {});
                    if ended.status != 0 { failure = retain(failure,ended); return ended.status; }
                    if replay { x.states[source_state].phase = 2; }
                    x.states[state].done = true; return 1;
                }
                if typed {
                    if pulled.bytes != 0 || pulled.required != 0 || pulled.batch.cursor != x.states[source_state].cursor ||
                        pulled.batch.first < 0 || pulled.batch.rows < 1 || pulled.batch.rows as u64 > demand.rows { return fail(MISUSE); }
                    terminal_batch = pulled.batch; return 0;
                }
                if pulled.batch.rows != 0 { return fail(MISUSE); }
                if pulled.required > output.len {
                    if pulled.bytes != 0 { return fail(MISUSE); }
                    let admitted = admit_row(x,pulled.required); if admitted != 0 { return fail(admitted); }
                    ready = ensure_metered(b,p,x,x.states[source_state].output,pulled.required,0,meter,context,Poll);
                    if ready != 0 { return fail(ready); }
                    continue;
                }
                if pulled.bytes <= 0 || pulled.bytes > output.len || pulled.required != pulled.bytes { return fail(MISUSE); }
                let projected = x.states[source_state].source_projected;
                let source_fields = physical_fields(plan,if projected < 0 { node_id } else { projected },x.options.reference);
                var directory = gs_value::RowDirectory {};
                if pulled.validated && !x.options.reference && node.kind == gs_relational::SCAN {
                    directory = gs_query_order::fast_directory(source_fields.count);
                } else {
                    directory = gs_value::validate_directory_metered(output[..pulled.bytes],meter,context,Poll);
                    if directory.status != 0 { return fail(directory.status); }
                    if directory.fields != source_fields.count { return fail(MISUSE); }
                    for i in directory.fields {
                        let decoded = gs_value::decode_field_metered(output[..pulled.bytes],directory,i,
                            plan.fields[plan.ids[source_fields.start + i]].descriptor,meter,context,Poll);
                        if decoded.status != 0 { return fail(decoded.status); }
                    }
                }
                publish_output(x,source_state,pulled.bytes,directory);
                if replay {
                    ready = append_output(x.states[source_state].store,source_state,node_id); if ready != 0 { return ready; }
                    if state != source_state {
                        let saved = bytes(b,p,x,source_state); if saved.status != 0 { return fail(saved.status); }
                        ready = copy_row(b,p,x,state,saved.bytes,meter,context,Poll); if ready != 0 { return fail(ready); }
                    }
                    x.states[state].row += 1;
                }
                return 0;
            }
        }
        if node.kind == gs_relational::FILTER || node.kind == gs_relational::PROJECT || node.kind == gs_relational::LIMIT ||
            ordered_input(plan,node,x.options.reference) {
            if node.kind == gs_relational::LIMIT && x.states[state].phase == 0 {
                let limit = plan.limits[node.spec]; x.states[state].limit = 9223372036854775807;
                if limit.limit >= 0 {
                    let value = evaluate(limit.limit,state);
                    if value.status != 0 { return value.status; }
                    if value.value.is_null || value.value.integer < 0 { return fail(RANGE); }
                    x.states[state].limit = value.value.integer as u64;
                }
                if limit.offset >= 0 {
                    let value = evaluate(limit.offset,state);
                    if value.status != 0 { return value.status; }
                    if value.value.is_null || value.value.integer < 0 { return fail(RANGE); }
                    x.states[state].offset = value.value.integer as u64;
                }
                if x.states[state].offset > 9223372036854775807 - x.states[state].limit { return fail(RANGE); }
                x.states[state].phase = 1;
            }
            loop {
                var requested = demand;
                var discard: u64 = 0;
                if node.kind == gs_relational::LIMIT {
                    let bound .= x.states[state];
                    if bound.emitted == bound.limit { bound.done = true; return 1; }
                    let remaining = bound.limit - bound.emitted;
                    discard = bound.offset - bound.row;
                    requested = Demand { rows: min(demand.rows,remaining) + discard,
                        discard: min(demand.discard,remaining) + discard };
                }
                if x.states[state].forward_row && x.states[left].output.pool == 0 && x.states[state].output.pool != 0 {
                    x.states[left].output = x.states[state].output;
                    x.states[state].output = gs_slab::Handle {};
                    publish_output(x,state,0);
                }
                let produced = advance(inv,node.left,depth + 1,requested);
                if produced != 0 { if produced == 1 { x.states[state].done = true; } return produced; }
                if node.kind == gs_relational::LIMIT {
                    if terminal_batch.rows != 0 {
                        let skipped = min(discard,terminal_batch.rows as u64);
                        x.states[state].row += skipped;
                        terminal_batch.first += skipped as i64;
                        terminal_batch.rows -= skipped as i64;
                        if terminal_batch.rows == 0 { continue; }
                        x.states[state].emitted += terminal_batch.rows as u64;
                        return 0;
                    }
                    if discard != 0 { x.states[state].row += 1; continue; }
                }
        if node.kind == gs_relational::FILTER && !(node_id == x.source_filter && x.states[left].source_filtered) {
            if !x.options.reference && x.states[state].fast_filter == 0 {
                var ff: u8 = 1;
                let expr = plan.expressions[node.spec];
                let lf = physical_fields(plan,node.left,false);
                let ic = expr.instructions.count;
                let ist = expr.instructions.start;
                if expr.descriptor.tag == gs_value::BOOLEAN && lf.count > 0 && lf.count <= 32767 &&
                   (ic == 4 || ic == 8) {
                    let o0 = plan.instructions[ist]; let o1 = plan.instructions[ist + 1];
                    let o2 = plan.instructions[ist + 2]; let o3 = plan.instructions[ist + 3];
                    if o0.opcode == gs_expression::LOAD_COLUMN && o1.opcode == gs_expression::LOAD_CONSTANT &&
                       o2.opcode >= gs_expression::EQUAL && o2.opcode <= gs_expression::GREATER_EQUAL &&
                       o2.a == o0.destination && o2.b == o1.destination {
                        let opnd = plan.operands[plan.ids[expr.inputs.start + o0.index]];
                        let c0 = plan.constants[expr.constants.start + o1.index];
                        if opnd.kind == gs_relational::COLUMN_INPUT && !c0.is_null && c0.descriptor.tag == gs_value::BIGINT {
                            var col: i64 = -1;
                            for j in lf.count {
                                let fid = plan.ids[lf.start + j];
                                if fid == opnd.source || plan.fields[fid].operand == plan.fields[opnd.source].operand {
                                    if plan.fields[fid].descriptor.tag == gs_value::BIGINT { col = j; }
                                    break;
                                }
                            }
                            if col >= 0 && ic == 4 && o3.opcode == gs_expression::RETURN && o3.a == o2.destination {
                                ff = 2; x.states[state].ff_col = col as i16; x.states[state].ff_cols = lf.count as i16;
                                x.states[state].ff_op0 = o2.opcode; x.states[state].ff_c0 = c0.integer;
                            } else if col >= 0 && ic == 8 {
                                let o4 = plan.instructions[ist + 4]; let o5 = plan.instructions[ist + 5];
                                let o6 = plan.instructions[ist + 6]; let o7 = plan.instructions[ist + 7];
                                if o3.opcode == gs_expression::LOAD_COLUMN && o4.opcode == gs_expression::LOAD_CONSTANT &&
                                   o5.opcode >= gs_expression::EQUAL && o5.opcode <= gs_expression::GREATER_EQUAL &&
                                   o5.a == o3.destination && o5.b == o4.destination &&
                                   o6.opcode == gs_expression::BOOLEAN_AND && o6.a == o2.destination && o6.b == o5.destination &&
                                   o7.opcode == gs_expression::RETURN && o7.a == o6.destination &&
                                   plan.operands[plan.ids[expr.inputs.start + o3.index]].source == opnd.source {
                                    let c1 = plan.constants[expr.constants.start + o4.index];
                                    if !c1.is_null && c1.descriptor.tag == gs_value::BIGINT {
                                        ff = 3; x.states[state].ff_col = col as i16; x.states[state].ff_cols = lf.count as i16;
                                        x.states[state].ff_op0 = o2.opcode; x.states[state].ff_c0 = c0.integer;
                                        x.states[state].ff_op1 = o5.opcode; x.states[state].ff_c1 = c1.integer;
                                    }
                                }
                            }
                        }
                    }
                }
                x.states[state].fast_filter = ff;
            }
            if x.states[state].fast_filter >= 2 {
                let st_f = x.states[state];
                if !gs_work::spend(meter,context,if st_f.fast_filter == 2 { 4 as u64 } else { 8 as u64 },Poll) { return fail(meter.status); }
                let row = bytes(b,p,x,left); if row.status != 0 { return fail(row.status); }
                let dir = gs_query_order::fast_directory(st_f.ff_cols as i64);
                let v, ok = decode_bigint_fast(row.bytes,dir,st_f.ff_col as i64);
                if !ok { continue; }
                let op0 = st_f.ff_op0; let c0 = st_f.ff_c0;
                let pass0 = if op0 == gs_expression::EQUAL { v == c0 }
                    else if op0 == gs_expression::NOT_EQUAL { v != c0 }
                    else if op0 == gs_expression::LESS { v < c0 }
                    else if op0 == gs_expression::LESS_EQUAL { v <= c0 }
                    else if op0 == gs_expression::GREATER { v > c0 }
                    else { v >= c0 };
                if !pass0 { continue; }
                if st_f.fast_filter == 3 {
                    let op1 = st_f.ff_op1; let c1 = st_f.ff_c1;
                    let pass1 = if op1 == gs_expression::EQUAL { v == c1 }
                        else if op1 == gs_expression::NOT_EQUAL { v != c1 }
                        else if op1 == gs_expression::LESS { v < c1 }
                        else if op1 == gs_expression::LESS_EQUAL { v <= c1 }
                        else if op1 == gs_expression::GREATER { v > c1 }
                        else { v >= c1 };
                    if !pass1 { continue; }
                }
            } else {
                let predicate = evaluate(node.spec,left);
                if predicate.status != 0 { return predicate.status; }
                if predicate.value.is_null || predicate.value.integer != 1 { continue; }
            }
        }
                let pushed = x.states[left].source_projected;
                if pushed >= 0 && (node.kind == gs_relational::FILTER || node_id == pushed) {
                    if terminal_batch.rows == 0 { take_output(x,state,left); }
                    x.states[state].emitted += if terminal_batch.rows == 0 { 1 } else { terminal_batch.rows as u64 };
                    if node.kind == gs_relational::FILTER { x.states[state].source_projected = pushed; }
                    return 0;
                }
                if node.kind == gs_relational::PROJECT {
                    let projection = plan.projections[node.spec];
                    let projected = physical_fields(plan,node_id,x.options.reference);
                    if !x.states[state].mapping_ready {
                        let mapped = logical_positions(state,node_id); if mapped != 0 { return mapped; }
                        if !x.options.reference && projection.index_fields.count == 0 {
                            let child_req = plan.nodes[node.left].required;
                            var identity = child_req.count == projected.count;
                            if identity {
                                for i in projected.count {
                                    let logical = x.indices[x.states[state].indices.start + i];
                                    let expr_id = plan.ids[projection.expressions.start + logical];
                                    if expr_id < 0 || expr_id >= plan.expressions.len { identity = false; break; }
                                    let expr = plan.expressions[expr_id];
                                    if expr.instructions.count != 2 { identity = false; break; }
                                    let op0 = plan.instructions[expr.instructions.start];
                                    let op1 = plan.instructions[expr.instructions.start + 1];
                                    if op0.opcode != gs_expression::LOAD_COLUMN || op1.opcode != gs_expression::RETURN || op1.a != op0.destination {
                                        identity = false; break;
                                    }
                                    if op0.index < 0 || op0.index >= expr.inputs.count { identity = false; break; }
                                    let operand = plan.operands[plan.ids[expr.inputs.start + op0.index]];
                                    let expected_field = plan.ids[child_req.start + i];
                                    if operand.kind != gs_relational::COLUMN_INPUT ||
                                       (operand.source != expected_field && plan.fields[expected_field].operand != plan.fields[operand.source].operand) ||
                                       !gs_cast::identical(expr.descriptor,plan.fields[expected_field].descriptor) {
                                        identity = false; break;
                                    }
                                }
                            }
                            if identity {
                                // Validate each expression program once so invalid bytecode still fails.
                                for i in projected.count {
                                    let logical = x.indices[x.states[state].indices.start + i];
                                    let expr_id = plan.ids[projection.expressions.start + logical];
                                    let frame_ready = eval_frame(b,accounting,x,plan,x.eval_depth,meter,context,Poll);
                                    if frame_ready != 0 { return fail(frame_ready); }
                                    let checked = expression_workspace(expr_id,x.evals[x.eval_depth]);
                                    if checked > 1 { return checked; }
                                }
                                x.states[state].forward_row = true;
                            } else if is_bigint_only(projected) {
                                var all_direct = true;
                                var fcols: i8[8] = [0;8];
                                for i in projected.count {
                                    let logical = x.indices[x.states[state].indices.start + i];
                                    let expr_id = plan.ids[projection.expressions.start + logical];
                                    if expr_id < 0 || expr_id >= plan.expressions.len { all_direct = false; break; }
                                    let col = direct_column_index(expr_id,child_req);
                                    if col < 0 || col > 120 || plan.fields[plan.ids[child_req.start + col]].descriptor.tag != gs_value::BIGINT {
                                        all_direct = false; break;
                                    }
                                    fcols[i] = col as i8;
                                }
                                if all_direct {
                                    for i in projected.count {
                                        let logical = x.indices[x.states[state].indices.start + i];
                                        let expr_id = plan.ids[projection.expressions.start + logical];
                                        let frame_ready = eval_frame(b,accounting,x,plan,x.eval_depth,meter,context,Poll);
                                        if frame_ready != 0 { return fail(frame_ready); }
                                        let checked = expression_workspace(expr_id,x.evals[x.eval_depth]);
                                        if checked > 1 { return checked; }
                                    }
                                    x.states[state].fast_cols = fcols;
                                    x.states[state].fast_proj = true;
                                }
                            }
                        }
                    }
                    if x.states[state].forward_row {
                        take_output(x,state,left); return 0;
                    }
                    if x.states[state].fast_proj {
                        let lb = bytes(b,p,x,left); if lb.status != 0 { return fail(lb.status); }
                        var ld = x.states[left].output_directory;
                        if ld.values == 0 {
                            ld = gs_query_order::fast_directory(plan.nodes[node.left].required.count);
                            x.states[left].output_directory = ld;
                        }
                        var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8];
                        for i in projected.count {
                            let v, ok = decode_bigint_fast(lb.bytes,ld,x.states[state].fast_cols[i] as i64);
                            vals[i] = v; pres[i] = if ok { 1 } else { 0 };
                        }
                        if !gs_work::spend(meter,context,projected.count as u64,Poll) { return fail(meter.status); }
                        return fail(write_bigint_output(b,p,x,state,vals,pres,projected.count,meter,context,Poll));
                    }
                    clear_cells(x,state);
                    for i in projected.count {
                        let logical = x.indices[x.states[state].indices.start + i];
                        let cached = if x.options.reference || projection.index_fields.count == 0 { -1 }
                            else { plan.ids[projection.index_fields.start + logical] };
                        if cached >= 0 {
                            let value = field(b,p,x,plan,left,cached,meter,context,Poll);
                            if value.status != 0 { return fail(value.status); }
                            let saved = put(b,p,x,state,i,value.value,meter,context,Poll);
                            if saved != 0 { return fail(saved); }
                            continue;
                        }
                        let result = expression_cell(state,i,plan.ids[projection.expressions.start + logical],left);
                        if result != 0 { return result; }
                    }
                    return fail(encode(b,p,x,state,projected.count,meter,context,Poll));
                }
                let projected = physical_fields(plan,node_id,x.options.reference);
                if !x.options.reference {
                    if !x.states[state].mapping_ready {
                        let forward = same_output(plan.nodes[node.left].required,projected);
                        if meter.status != 0 { return fail(meter.status); }
                        x.states[state].forward_row = forward; x.states[state].mapping_ready = true;
                    }
                    if x.states[state].forward_row {
                        take_output(x,state,left); x.states[state].emitted += 1; return 0;
                    }
                }
                clear_cells(x,state);
                for i in projected.count {
                    let value = field(b,p,x,plan,left,plan.ids[projected.start + i],meter,context,Poll);
                    if value.status != 0 { return fail(value.status); }
                    let copied = put(b,p,x,state,i,value.value,meter,context,Poll);
                    if copied != 0 { return fail(copied); }
                }
                x.states[state].emitted += 1;
                return fail(encode(b,p,x,state,projected.count,meter,context,Poll));
            }
        }
        return blocking(inv,node_id,depth);
    }
    fn save_previous(state: i64, row: const u8[:]) -> i32 {
        let ready = ensure_metered(b,p,x,x.states[state].previous,row.len,0,meter,context,Poll);
        if ready != 0 { return fail(ready); }
        let view = gs_slab::view(p,b,x.states[state].previous);
        if view.status != 0 { return fail(view.status); }
        let copied = gs_page::copy_bytes_metered(view.bytes[..row.len],row,meter,context,Poll);
        if copied != 0 { return fail(copied); }
        x.states[state].previous_bytes = row.len; return 0;
    }
    fn compare_rows(state: i64, a: const u8[:], z: const u8[:], columns: i64, keys: i64) -> gs_query_order::Compared {
        let ts = x.states[state].types.start; let ks = x.states[state].keys.start;
        if !x.options.reference {
            return gs_query_order::compare_validated(gs_query_order::Row { bytes: a },gs_query_order::Row { bytes: z },
                x.types[ts..ts + columns],x.keys[ks..ks + keys],gs_query_order::fast_directory(columns),meter,context,Poll);
        }
        return gs_query_order::compare(a,z,x.types[ts..ts + columns],x.keys[ks..ks + keys],0,0,meter,context,Poll);
    }
    // Production makes admitted runs and a bounded-fan-in final merge, retaining
    // a seekable result only for indexed consumers. Reference uses bottom-up
    // two-way external merge, O(N log N) work/I/O and two bounded row heads.
    fn sort_store(state: i64, columns: i64, key_count: i64, sequence: bool) -> i32 {
        let count = gs_query_rows::count(rows,x.states[state].store);
        let first_key = x.states[state].keys.start;
        if count < 2 || key_count == 0 || (sequence && key_count == 1 && x.keys[first_key].column == columns - 1 && !x.keys[first_key].descending) { return 0; }
        if !x.options.reference {
            let ts = x.states[state].types.start; let ks = x.states[state].keys.start;
            var options = gs_query_sort::Options { memory_bytes: x.options.memory_bytes, hard_row_bytes: x.options.hard_row_bytes,
                temp_parent: x.options.temp_parent, max_fan_in: x.options.merge_fan_in };
            let maximum = gs_query_rows::max_row_bytes(rows,x.states[state].store); if maximum >= 12 { options.hard_row_bytes = maximum; }
            let ordered = gs_query_sort::sort(b,p,tracker,run,quota,rows,sorts,x.states[state].store,
                x.types[ts..ts + columns],x.keys[ks..ks + key_count],columns - 1,x.owner,x.identity.runtime,x.identity.invocation,options,meter,context,io,Poll);
            x.states[state].sort = ordered.handle; if disk(ordered.diagnostic) != 0 { return failure.status; }
            let removed = drop(x.states[state].store); if removed != 0 { return removed; }
            x.states[state].auxiliary = store(); if failure.status != 0 { return failure.status; }
            let scratch = x.states[state].cells.start;
            loop {
                let row = gs_query_sort::next(b,p,run,rows,sorts,x.states[state].sort,x.types[ts..ts + columns],x.keys[ks..ks + key_count],meter,context,io,Poll);
                if row.status != 0 { failure = retain(failure,Diagnostic { status: row.status, native_status: row.native_status, error: row.error }); return row.status; }
                if row.end { break; }
                let saved = disk(gs_query_join::append_encoded(b,p,tracker,run,quota,rows,x.states[state].auxiliary,row.bytes,
                    x.types[ts..ts + columns],x.values[scratch..scratch + columns],x.options.temp_parent,meter,context,io,Poll));
                if saved != 0 { return saved; }
            }
            let closed = disk(gs_query_sort::close(b,p,tracker,run,quota,rows,sorts,x.states[state].sort,meter,context,io,Poll));
            if closed != 0 { return closed; }
            x.states[state].store = x.states[state].auxiliary; x.states[state].auxiliary = gs_query_rows::Handle {}; return 0;
        }
        var width: u64 = 1;
        while width < count {
            let output = store(); if failure.status != 0 { return failure.status; }
            x.states[state].auxiliary = output;
            var first: u64 = 0;
            while first < count {
                let middle = if width < count - first { first + width } else { count };
                let end = if width < count - middle { middle + width } else { count };
                var a = first; var z = middle;
                while a < middle || z < end {
                    if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
                    var choose_left = z == end;
                    if a < middle && z < end {
                        let left_row = read(x.states[state].store,a);
                        if left_row.status != 0 { return left_row.status; }
                        let saved = save_previous(state,left_row.bytes); if saved != 0 { return saved; }
                        let right_row = read(x.states[state].store,z);
                        if right_row.status != 0 { return right_row.status; }
                        let previous = gs_slab::view(p,b,x.states[state].previous);
                        if previous.status != 0 { return fail(previous.status); }
                        let compared = compare_rows(state,previous.bytes[..x.states[state].previous_bytes],right_row.bytes,columns,key_count);
                        if compared.status != 0 { return fail(compared.status); }
                        choose_left = compared.order <= 0;
                    }
                    let selected = read(x.states[state].store,if choose_left { a } else { z });
                    if selected.status != 0 { return selected.status; }
                    clear_cells(x,state); let ts = x.states[state].types.start;
                    var result = decode(state,selected.bytes,x.types[ts..ts + columns],0);
                    if result == 0 { result = append(output,state,columns); }
                    if result != 0 { return result; }
                    if choose_left { a += 1; } else { z += 1; }
                }
                first = end;
            }
            let removed = drop(x.states[state].store); if removed != 0 { return removed; }
            x.states[state].store = output; x.states[state].auxiliary = gs_query_rows::Handle {};
            width = if width > count / 2 { count } else { width * 2 };
        }
        return 0;
    }
    fn direct_column_index(expression_id: i64, fields: gs_relational::Span) -> i64 {
        let expr = plan.expressions[expression_id];
        if expr.instructions.count != 2 || expr.inputs.count != 1 { return -1; }
        let i0 = plan.instructions[expr.instructions.start];
        let i1 = plan.instructions[expr.instructions.start + 1];
        if i0.opcode != gs_expression::LOAD_COLUMN || i0.index != 0 ||
           i1.opcode != gs_expression::RETURN || i1.a != i0.destination { return -1; }
        let op_id = plan.ids[expr.inputs.start];
        let op = plan.operands[op_id];
        var target_fid: i64 = -1;
        if op.kind == gs_relational::COLUMN_INPUT { target_fid = op.source; }
        else if op.kind == gs_relational::AGGREGATE_INPUT { target_fid = plan.aggregates[op.source].output; }
        else if op.kind == gs_relational::WINDOW_INPUT { target_fid = plan.window_calls[op.source].output; }
        else { return -1; }
        for col in fields.count {
            let fid = plan.ids[fields.start + col];
            if fid == target_fid || plan.fields[fid].operand == op_id { return col; }
        }
        return -1;
    }
    fn mul_columns_index(expression_id: i64, fields: gs_relational::Span) -> i64, i64 {
        let expr = plan.expressions[expression_id];
        if expr.descriptor.tag != gs_value::BIGINT || expr.instructions.count != 4 { return -1,-1; }
        let i0 = plan.instructions[expr.instructions.start];
        let i1 = plan.instructions[expr.instructions.start + 1];
        let i2 = plan.instructions[expr.instructions.start + 2];
        let i3 = plan.instructions[expr.instructions.start + 3];
        if i0.opcode != gs_expression::LOAD_COLUMN || i1.opcode != gs_expression::LOAD_COLUMN ||
           i2.opcode != gs_expression::MULTIPLY || i3.opcode != gs_expression::RETURN ||
           i3.a != i2.destination || i2.a != i0.destination || i2.b != i1.destination { return -1,-1; }
        if i0.index < 0 || i0.index >= expr.inputs.count || i1.index < 0 || i1.index >= expr.inputs.count { return -1,-1; }
        let op0 = plan.operands[plan.ids[expr.inputs.start + i0.index]];
        let op1 = plan.operands[plan.ids[expr.inputs.start + i1.index]];
        if op0.kind != gs_relational::COLUMN_INPUT || op1.kind != gs_relational::COLUMN_INPUT { return -1,-1; }
        var c0: i64 = -1; var c1: i64 = -1;
        for col in fields.count {
            let fid = plan.ids[fields.start + col];
            if fid == op0.source || plan.fields[fid].operand == plan.ids[expr.inputs.start + i0.index] { c0 = col; }
            if fid == op1.source || plan.fields[fid].operand == plan.ids[expr.inputs.start + i1.index] { c1 = col; }
        }
        return c0,c1;
    }
    fn mod_const_index(expression_id: i64, fields: gs_relational::Span) -> i64, i64, bool {
        let expr = plan.expressions[expression_id];
        if expr.descriptor.tag != gs_value::BIGINT || expr.instructions.count != 4 || expr.inputs.count != 1 { return -1,0,false; }
        let i0 = plan.instructions[expr.instructions.start];
        let i1 = plan.instructions[expr.instructions.start + 1];
        let i2 = plan.instructions[expr.instructions.start + 2];
        let i3 = plan.instructions[expr.instructions.start + 3];
        if i0.opcode != gs_expression::LOAD_COLUMN || i0.index != 0 ||
           i1.opcode != gs_expression::LOAD_CONSTANT ||
           i2.opcode != gs_expression::REMAINDER || i2.a != i0.destination || i2.b != i1.destination ||
           i3.opcode != gs_expression::RETURN || i3.a != i2.destination { return -1,0,false; }
        if i1.index < 0 || i1.index >= plan.constants.len { return -1,0,false; }
        let cv = plan.constants[i1.index];
        if cv.descriptor.tag != gs_value::BIGINT || cv.is_null || cv.integer == 0 { return -1,0,false; }
        let op_id = plan.ids[expr.inputs.start];
        let op = plan.operands[op_id];
        if op.kind != gs_relational::COLUMN_INPUT { return -1,0,false; }
        for col in fields.count {
            let fid = plan.ids[fields.start + col];
            if fid == op.source || plan.fields[fid].operand == op_id { return col,cv.integer,true; }
        }
        return -1,0,false;
    }
    fn join_row(inv: i64, node_id: i64, null_left: bool, null_right: bool) -> i32 {
        let base = x.invocations[inv].states; let state = base + node_id; let node = plan.nodes[node_id];
        let join = plan.joins[node.spec]; let projected = physical_fields(plan,node_id,x.options.reference);
        let lf = physical_fields(plan,node.left,x.options.reference);
        let rf = physical_fields(plan,node.right,x.options.reference);
        let lb = if !null_left { bytes(b,p,x,base + node.left) } else { gs_spool::Row {} };
        if !null_left && lb.status != 0 { return fail(lb.status); }
        let rb = if !null_right { bytes(b,p,x,base + node.right) } else { gs_spool::Row {} };
        if !null_right && rb.status != 0 { return fail(rb.status); }
        var ld = x.states[base + node.left].output_directory;
        if !null_left && (x.options.reference || ld.values == 0) {
            ld = gs_value::validate_directory_metered(lb.bytes,meter,context,Poll);
            if ld.status != 0 { return fail(ld.status); }
            if !x.options.reference { x.states[base + node.left].output_directory = ld; }
        }
        var rd = x.states[base + node.right].output_directory;
        if !null_right && (x.options.reference || rd.values == 0) {
            rd = gs_value::validate_directory_metered(rb.bytes,meter,context,Poll);
            if rd.status != 0 { return fail(rd.status); }
            if !x.options.reference { x.states[base + node.right].output_directory = rd; }
        }
        if !x.options.reference && join.merged_fields.count == 0 && is_bigint_only(projected) {
            if !x.states[state].fast_join_map {
                var fcols: i8[8] = [0;8]; var all_ok = true;
                for column in projected.count {
                    let id = plan.ids[projected.start + column];
                    let canonical = plan.operands[plan.fields[id].operand].source;
                    let op_id = plan.fields[id].operand;
                    var found = false;
                    for i in lf.count {
                        let child_id = plan.ids[lf.start + i];
                        if child_id == canonical || plan.fields[child_id].operand == op_id {
                            if i > 120 || plan.fields[child_id].descriptor.tag != gs_value::BIGINT { all_ok = false; break; }
                            fcols[column] = i as i8; found = true; break;
                        }
                    }
                    if !all_ok { break; }
                    if !found {
                        for i in rf.count {
                            let child_id = plan.ids[rf.start + i];
                            if child_id == canonical || plan.fields[child_id].operand == op_id {
                                if i > 120 || plan.fields[child_id].descriptor.tag != gs_value::BIGINT { all_ok = false; break; }
                                fcols[column] = (-1 - i) as i8; found = true; break;
                            }
                        }
                    }
                    if !all_ok || !found { all_ok = false; break; }
                }
                if all_ok {
                    x.states[state].fast_cols = fcols;
                    x.states[state].fast_join_map = true;
                }
            }
            if x.states[state].fast_join_map {
                var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8];
                for column in projected.count {
                    let code = x.states[state].fast_cols[column] as i64;
                    if code >= 0 {
                        if !null_left {
                            let v, ok = decode_bigint_fast(lb.bytes,ld,code);
                            vals[column] = v; pres[column] = if ok { 1 } else { 0 };
                        }
                    } else {
                        if !null_right {
                            let v, ok = decode_bigint_fast(rb.bytes,rd,-1 - code);
                            vals[column] = v; pres[column] = if ok { 1 } else { 0 };
                        }
                    }
                }
                if !gs_work::spend(meter,context,projected.count as u64,Poll) { return fail(meter.status); }
                return fail(write_bigint_output(b,p,x,state,vals,pres,projected.count,meter,context,Poll));
            }
        }
        clear_cells(x,state);
        for column in projected.count {
            let id = plan.ids[projected.start + column];
            let canonical = plan.operands[plan.fields[id].operand].source;
            let op_id = plan.fields[id].operand;
            var found = false; var value = gs_value::Value { descriptor: plan.fields[id].descriptor };
            for i in lf.count {
                let child_id = plan.ids[lf.start + i];
                if child_id == canonical || plan.fields[child_id].operand == op_id {
                    found = true;
                    if !null_left {
                        let decoded = gs_value::decode_field_metered(lb.bytes,ld,i,plan.fields[child_id].descriptor,meter,context,Poll);
                        if decoded.status != 0 { return fail(decoded.status); }
                        value = decoded.value;
                    }
                    break;
                }
            }
            if !found {
                for i in rf.count {
                    let child_id = plan.ids[rf.start + i];
                    if child_id == canonical || plan.fields[child_id].operand == op_id {
                        found = true;
                        if !null_right {
                            let decoded = gs_value::decode_field_metered(rb.bytes,rd,i,plan.fields[child_id].descriptor,meter,context,Poll);
                            if decoded.status != 0 { return fail(decoded.status); }
                            value = decoded.value;
                        }
                        break;
                    }
                }
            }
            if !found {
                for i in join.merged_fields.count { if plan.ids[join.merged_fields.start + i] == id { found = true; } }
                if !found { return fail(MISUSE); }
            }
            let copied = put(b,p,x,state,column,value,meter,context,Poll); if copied != 0 { return fail(copied); }
        }
        var ready = encode(b,p,x,state,projected.count,meter,context,Poll);
        if ready != 0 { return fail(ready); }
        if join.merged_fields.count == 0 { return 0; }
        for i in join.merged_fields.count {
            for column in projected.count {
                if plan.ids[projected.start + column] == plan.ids[join.merged_fields.start + i] {
                    ready = expression_cell(state,column,plan.ids[join.merged_expressions.start + i],state);
                    if ready != 0 { return ready; }
                }
            }
        }
        return fail(encode(b,p,x,state,projected.count,meter,context,Poll));
    }
    fn accept_pair(inv: i64, node_id: i64, check_keys: bool) -> gs_equivalence::Equality {
        let base = x.invocations[inv].states; let node = plan.nodes[node_id]; let state = base + node_id;
        let join = plan.joins[node.spec];
        if check_keys && !join.predicate_keys {
            for i in join.left_keys.count {
                let a = field(b,p,x,plan,base + node.left,plan.ids[join.left_keys.start + i],meter,context,Poll);
                let z = field(b,p,x,plan,base + node.right,plan.ids[join.right_keys.start + i],meter,context,Poll);
                if a.status != 0 || z.status != 0 { return gs_equivalence::Equality { status: fail(if a.status != 0 { a.status } else { z.status }) }; }
                let compared = gs_equivalence::equal_metered(a.value,z.value,
                    if join.null_safe { gs_equivalence::GROUPING } else { gs_equivalence::PREDICATE },meter,context,Poll);
                if compared.status != 0 { fail(compared.status); return compared; }
                if compared.truth != gs_equivalence::TRUE { return compared; }
            }
        }
        let ready = join_row(inv,node_id,false,false); if ready != 0 { return gs_equivalence::Equality { status: ready }; }
        if join.predicate < 0 || (!x.options.reference && !check_keys && join.keys_exact) {
            return gs_equivalence::Equality { truth: gs_equivalence::TRUE };
        }
        let predicate = evaluate(join.predicate,state);
        return gs_equivalence::Equality { status: predicate.status, truth: if predicate.value.is_null { gs_equivalence::UNKNOWN }
            else if predicate.value.integer == 1 { gs_equivalence::TRUE } else { gs_equivalence::FALSE } };
    }
    fn ensure_pairs(state: i64) -> i32 {
        if x.states[state].pairs.count != 0 { return 0; }
        let count = gs_query_join::MAX_DEPTH + 1;
        let ready = reserve_values(x.pairs_vector,x.pairs,accounting.pairs,b,x.pairs.len + count,meter,context,Poll);
        if ready != 0 { return fail(ready); }
        if !gs_work::spend(meter,context,count as u64,Poll) { return fail(meter.status); }
        let start = x.pairs.len;
        for i in count { commit_value(x.pairs_vector,x.pairs,Pair {}); }
        x.states[state].pairs = gs_relational::Span { start,count }; return 0;
    }
    fn prepare_bitmap(state: i64, count: u64) -> i32 {
        x.states[state].marker_rows = count;
        let needed = ((count + 7) / 8) as i64;
        if needed > x.options.memory_bytes / 4 { return 0; }
        var capacity: i64 = 0;
        if x.states[state].extremum_first.pool != 0 {
            let old = gs_slab::view(p,b,x.states[state].extremum_first); if old.status != 0 { return fail(old.status); } capacity = old.bytes.len;
        }
        if capacity < needed {
            let allocation = gs_slab::allocate_checked(p,b,x.owner,gs_memory::QUERY,gs_slab::BYTES,needed,gs_memory::Handle {},false);
            // This is optional bitmap admission, not a failed SQL operation:
            // external sorted identity sets remain the bounded physical path.
            if allocation.status == LIMIT { return 0; }
            if allocation.status != 0 { return fail(allocation.status); }
            x.growth = allocation.handle;
            if x.states[state].extremum_first.pool != 0 {
                let released = gs_slab::release(p,b,x.states[state].extremum_first); if released != 0 { return fail(released); }
            }
            x.states[state].extremum_first = x.growth; x.growth = gs_slab::Handle {};
        }
        if needed != 0 {
            let bits = gs_slab::view(p,b,x.states[state].extremum_first); if bits.status != 0 { return fail(bits.status); }
            for i in needed {
                if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); } bits.bytes[i] = 0;
            }
            for i in gs_query_rows::count(rows,x.states[state].auxiliary) {
                let row = read(x.states[state].auxiliary,i); if row.status != 0 { return row.status; }
                let directory = if x.options.reference { gs_value::validate_directory_metered(row.bytes,meter,context,Poll) }
                    else { gs_query_order::fast_directory(2) };
                let value = gs_value::decode_field_metered(row.bytes,directory,1,gs_value::Type {},meter,context,Poll);
                if value.status != 0 { return fail(value.status); }
                if value.value.is_null || value.value.integer < 0 || value.value.integer as u64 >= count { return fail(MISUSE); }
                let ordinal = value.value.integer as u64; bits.bytes[(ordinal / 8) as i64] |= 1 as u8 << (ordinal % 8);
            }
        }
        x.states[state].bitmap_ready = true; return drop(x.states[state].auxiliary);
    }
    fn sort_markers(state: i64) -> i32 {
        if x.states[state].marks_sorted { return 0; }
        let count = gs_query_rows::count(rows,x.states[state].auxiliary);
        if count < 2 { x.states[state].marks_sorted = true; return 0; }
        let ready = ensure_pairs(state); if ready != 0 { return ready; }
        let pair = x.states[state].pairs.start; let scratch = x.states[state].cells.start;
        let types: gs_value::Type[2] = [gs_value::Type {};2]; let columns: i64[2] = [0,1];
        let options = gs_query_join::Options { owner: x.owner, runtime: x.identity.runtime, invocation: x.identity.invocation,
            memory_bytes: x.options.memory_bytes, hard_row_bytes: x.options.hard_row_bytes, parent: x.options.temp_parent };
        let sorted = gs_query_join::external_sort(b,p,tracker,run,quota,rows,x.states[state].auxiliary,options,types,columns,
            x.values[scratch..scratch + 2],x.states[state].previous,meter,context,io,Poll);
        x.pairs[pair].pending_left = if sorted.owned { sorted.store } else { gs_query_rows::Handle {} };
        x.pairs[pair].pending_right = sorted.pending; if disk(sorted.diagnostic) != 0 { return failure.status; }
        x.pairs[pair].pending_right = store(); if failure.status != 0 { return failure.status; }
        var previous_side: i64 = -1; var previous_ordinal: i64 = -1;
        for i in count {
            let row = read(sorted.store,i); if row.status != 0 { return row.status; }
            let directory = if x.options.reference { gs_value::validate_directory_metered(row.bytes,meter,context,Poll) }
                else { gs_query_order::fast_directory(2) };
            let side = gs_value::decode_field_metered(row.bytes,directory,0,gs_value::Type {},meter,context,Poll);
            let ordinal = gs_value::decode_field_metered(row.bytes,directory,1,gs_value::Type {},meter,context,Poll);
            if side.status != 0 || ordinal.status != 0 { return fail(if side.status != 0 { side.status } else { ordinal.status }); }
            if side.value.integer == previous_side && ordinal.value.integer == previous_ordinal { continue; }
            let tag: gs_value::Value[2] = [gs_value::Value { is_null: false, integer: side.value.integer },gs_value::Value { is_null: false, integer: ordinal.value.integer }];
            let saved = disk(gs_query_rows::append(b,p,tracker,run,quota,rows,x.pairs[pair].pending_right,tag,x.options.temp_parent,meter,context,io,Poll));
            if saved != 0 { return saved; } previous_side = side.value.integer; previous_ordinal = ordinal.value.integer;
        }
        var removed = drop(x.states[state].auxiliary); if removed != 0 { return removed; }
        if sorted.owned { removed = drop(x.pairs[pair].pending_left); if removed != 0 { return removed; } }
        x.states[state].auxiliary = x.pairs[pair].pending_right; x.pairs[pair].pending_right = gs_query_rows::Handle {};
        x.states[state].marks_sorted = true; return 0;
    }
    fn marked(state: i64, side: i64, ordinal: u64) -> i32 {
        if side == 1 && x.states[state].bitmap_ready {
            if ordinal >= x.states[state].marker_rows { return fail(MISUSE); }
            let bits = gs_slab::view(p,b,x.states[state].extremum_first); if bits.status != 0 { return fail(bits.status); }
            return if bits.bytes[(ordinal / 8) as i64] & (1 as u8 << (ordinal % 8)) != 0 { 1 } else { 0 };
        }
        var low: u64 = 0; var high = gs_query_rows::count(rows,x.states[state].auxiliary);
        while low < high {
            let middle = low + (high - low) / 2; let row = read(x.states[state].auxiliary,middle); if row.status != 0 { return row.status; }
            let directory = if x.options.reference { gs_value::validate_directory_metered(row.bytes,meter,context,Poll) }
                else { gs_query_order::fast_directory(2) };
            let which = gs_value::decode_field_metered(row.bytes,directory,0,gs_value::Type {},meter,context,Poll);
            let value = gs_value::decode_field_metered(row.bytes,directory,1,gs_value::Type {},meter,context,Poll);
            if which.status != 0 || value.status != 0 { return fail(if which.status != 0 { which.status } else { value.status }); }
            if which.value.integer == side && value.value.integer as u64 == ordinal { return 1; }
            if which.value.integer < side || (which.value.integer == side && value.value.integer as u64 < ordinal) { low = middle + 1; } else { high = middle; }
        }
        return 0;
    }
    fn mark_right(state: i64, ordinal: u64) -> i32 {
        if x.states[state].bitmap_ready {
            if ordinal >= x.states[state].marker_rows { return fail(MISUSE); }
            let bits = gs_slab::view(p,b,x.states[state].extremum_first); if bits.status != 0 { return fail(bits.status); }
            bits.bytes[(ordinal / 8) as i64] |= 1 as u8 << (ordinal % 8); return 0;
        }
        if x.states[state].auxiliary.runtime == 0 { x.states[state].auxiliary = store(); if failure.status != 0 { return failure.status; } }
        x.states[state].marks_sorted = false;
        let tag: gs_value::Value[2] = [gs_value::Value { is_null: false, integer: 1 },gs_value::Value { is_null: false, integer: ordinal as i64 }];
        return disk(gs_query_rows::append(b,p,tracker,run,quota,rows,x.states[state].auxiliary,tag,x.options.temp_parent,meter,context,io,Poll));
    }
    // Tag accepted non-NULL contributions with their original sequence. Sort
    // by normalized argument, retain its first representative, then restore
    // contribution order before floating/exact accumulation. O(N log N) work,
    // bounded runs/heads; spilled rows contain values, never callback recipes.
    fn distinct_arguments(state: i64, first: u64, end: u64, argument: i64, filter: i64, input: gs_value::Type) -> i32 {
        if x.states[state].extra.runtime != 0 || x.states[state].auxiliary.runtime != 0 { return fail(MISUSE); }
        x.states[state].extra = store(); if failure.status != 0 { return failure.status; }
        let types: gs_value::Type[2] = [input,gs_value::Type {}];
        for index in first..end {
            if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
            let encoded = read(x.states[state].store,index); if encoded.status != 0 { return encoded.status; }
            let directory = gs_value::validate_directory_metered(encoded.bytes,meter,context,Poll);
            if directory.status != 0 { return fail(directory.status); }
            if filter >= 0 {
                let selected = gs_value::decode_field_metered(encoded.bytes,directory,filter,gs_expression::boolean_type(),meter,context,Poll);
                if selected.status != 0 { return fail(selected.status); }
                if selected.value.is_null || selected.value.integer != 1 { continue; }
            }
            let value = gs_value::decode_field_metered(encoded.bytes,directory,argument,input,meter,context,Poll);
            if value.status != 0 { return fail(value.status); } if value.value.is_null { continue; }
            let item: gs_value::Value[2] = [gs_value::Value { descriptor: input, is_null: false,
                integer: value.value.integer, real: value.value.real, bytes: value.value.bytes },gs_value::Value { is_null: false, integer: index as i64 }];
            let saved = disk(gs_query_rows::append(b,p,tracker,run,quota,rows,x.states[state].extra,item,x.options.temp_parent,meter,context,io,Poll));
            if saved != 0 { return saved; }
        }
        if gs_query_rows::count(rows,x.states[state].extra) < 2 { return 0; }
        fn ordered(unique: bool) -> i32 {
            let keys: gs_query_order::Key[1] = [gs_query_order::Key { column: if unique { 0 } else { 1 }, nulls_first: true }];
            var options = gs_query_sort::Options { memory_bytes: x.options.memory_bytes,
                hard_row_bytes: x.options.hard_row_bytes, temp_parent: x.options.temp_parent, max_fan_in: x.options.merge_fan_in };
            let maximum = gs_query_rows::max_row_bytes(rows,x.states[state].extra); if maximum >= 12 { options.hard_row_bytes = maximum; }
            let sorted = gs_query_sort::sort(b,p,tracker,run,quota,rows,sorts,x.states[state].extra,types,keys,1,
                x.owner,x.identity.runtime,x.identity.invocation,options,meter,context,io,Poll);
            x.states[state].sort = sorted.handle; if disk(sorted.diagnostic) != 0 { return failure.status; }
            let removed = drop(x.states[state].extra); if removed != 0 { return removed; }
            x.states[state].auxiliary = store(); if failure.status != 0 { return failure.status; }
            var previous_bytes: i64 = 0;
            loop {
                let row = gs_query_sort::next(b,p,run,rows,sorts,x.states[state].sort,types,keys,meter,context,io,Poll);
                if row.status != 0 { failure = retain(failure,Diagnostic { status: row.status, native_status: row.native_status, error: row.error }); return row.status; }
                if row.end { break; }
                if unique {
                    let directory = if x.options.reference { gs_value::validate_directory_metered(row.bytes,meter,context,Poll) }
                        else { gs_query_order::fast_directory(2) };
                    let value = gs_value::decode_field_metered(row.bytes,directory,0,input,meter,context,Poll);
                    if value.status != 0 { return fail(value.status); }
                    if previous_bytes != 0 {
                        let previous = gs_slab::view(p,b,x.states[state].extremum_first); if previous.status != 0 { return fail(previous.status); }
                        let pd = gs_value::validate_directory_metered(previous.bytes[..previous_bytes],meter,context,Poll);
                        let prior = gs_value::decode_field_metered(previous.bytes[..previous_bytes],pd,0,input,meter,context,Poll);
                        if prior.status != 0 { return fail(prior.status); }
                        let equal = gs_equivalence::equal_metered(value.value,prior.value,gs_equivalence::GROUPING,meter,context,Poll);
                        if equal.status != 0 { return fail(equal.status); } if equal.truth == gs_equivalence::TRUE { continue; }
                    }
                    let admitted = ensure_metered(b,p,x,x.states[state].extremum_first,row.bytes.len,0,meter,context,Poll);
                    if admitted != 0 { return fail(admitted); }
                    let previous = gs_slab::view(p,b,x.states[state].extremum_first); if previous.status != 0 { return fail(previous.status); }
                    for i in row.bytes.len {
                        if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
                        previous.bytes[i] = row.bytes[i];
                    }
                    previous_bytes = row.bytes.len;
                }
                let start = x.states[state].cells.start;
                let saved = disk(gs_query_join::append_encoded(b,p,tracker,run,quota,rows,x.states[state].auxiliary,row.bytes,
                    types,x.values[start..start + 2],x.options.temp_parent,meter,context,io,Poll));
                if saved != 0 { return saved; }
            }
            let closed = disk(gs_query_sort::close(b,p,tracker,run,quota,rows,sorts,x.states[state].sort,meter,context,io,Poll)); if closed != 0 { return closed; }
            x.states[state].extra = x.states[state].auxiliary; x.states[state].auxiliary = gs_query_rows::Handle {}; return 0;
        }
        let unique = ordered(true); if unique != 0 { return unique; }
        return if gs_query_rows::count(rows,x.states[state].extra) < 2 { 0 } else { ordered(false) };
    }
    fn aggregate_range(state: i64, first: u64, end: u64, argument: i64, filter: i64,
                       kind: u8, input: gs_value::Type, distinct: bool, destination: i64) -> i32 {
        if distinct && kind == gs_aggregate::COUNT_STAR { return fail(MISUSE); }
        let initialized = gs_aggregate::initialize(kind,input);
        if initialized.status != 0 { return fail(initialized.status); }
        var aggregate = initialized.state;
        var source = x.states[state].store; var begin = first; var stop = end; var value_column = argument; var filter_column = filter;
        if distinct && !x.options.reference {
            let prepared = distinct_arguments(state,first,end,argument,filter,input); if prepared != 0 { return prepared; }
            source = x.states[state].extra; begin = 0; stop = gs_query_rows::count(rows,source); value_column = 0; filter_column = -1;
        } else if distinct { x.states[state].extra = store(); if failure.status != 0 { return failure.status; } }
        for index in begin..stop {
            if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
            let row = read(source,index); if row.status != 0 { return row.status; }
            let directory = if x.options.reference { gs_value::validate_directory_metered(row.bytes,meter,context,Poll) }
                else { gs_query_order::fast_directory(if distinct { 2 } else { gs_page::read_u16(row.bytes,0) as i64 }) };
            if directory.status != 0 { return fail(directory.status); }
            if filter_column >= 0 {
                let selected = gs_value::decode_field_metered(row.bytes,directory,filter_column,gs_expression::boolean_type(),meter,context,Poll);
                if selected.status != 0 { return fail(selected.status); }
                if selected.value.is_null || selected.value.integer != 1 { continue; }
            }
            var value = gs_value::Value { descriptor: input };
            if kind != gs_aggregate::COUNT_STAR {
                let decoded = gs_value::decode_field_metered(row.bytes,directory,value_column,input,meter,context,Poll);
                if decoded.status != 0 { return fail(decoded.status); }
                value = decoded.value;
                if value.is_null { continue; }
            }
            if distinct && x.options.reference {
                var seen = false;
                for i in gs_query_rows::count(rows,x.states[state].extra) {
                    let prior = read(x.states[state].extra,i); if prior.status != 0 { return prior.status; }
                    let pd = gs_value::validate_directory_metered(prior.bytes,meter,context,Poll);
                    let other = gs_value::decode_field_metered(prior.bytes,pd,0,input,meter,context,Poll);
                    if other.status != 0 { return fail(other.status); }
                    let compared = gs_equivalence::equal_metered(value,other.value,gs_equivalence::GROUPING,meter,context,Poll);
                    if compared.status != 0 { return fail(compared.status); }
                    if compared.truth == gs_equivalence::TRUE { seen = true; break; }
                }
                if seen { continue; }
                let item: gs_value::Value[1] = [value];
                let appended = disk(gs_query_rows::append(b,p,tracker,run,quota,rows,x.states[state].extra,item,x.options.temp_parent,meter,context,io,Poll));
                if appended != 0 { return appended; }
            }
            var storage = gs_aggregate::Storage {};
            if x.states[state].extremum_first.pool != 0 {
                let view = gs_slab::view(p,b,x.states[state].extremum_first); if view.status != 0 { return fail(view.status); }
                storage.first = view.bytes;
            }
            if x.states[state].extremum_second.pool != 0 {
                let view = gs_slab::view(p,b,x.states[state].extremum_second); if view.status != 0 { return fail(view.status); }
                storage.second = view.bytes;
            }
            let admission = gs_aggregate::inspect_metered(aggregate,value,gs_equivalence::TRUE,storage,meter,context,Poll);
            if admission.status != 0 { return fail(admission.status); }
            if admission.required != 0 {
                let ready = if admission.slot == 0 { ensure_metered(b,p,x,x.states[state].extremum_first,admission.required,0,meter,context,Poll) }
                    else { ensure_metered(b,p,x,x.states[state].extremum_second,admission.required,0,meter,context,Poll) };
                if ready != 0 { return fail(ready); }
                let view = gs_slab::view(p,b,if admission.slot == 0 { x.states[state].extremum_first } else { x.states[state].extremum_second });
                if view.status != 0 { return fail(view.status); }
                if admission.slot == 0 { storage.first = view.bytes; } else { storage.second = view.bytes; }
            }
            let added = gs_aggregate::add_metered(aggregate,value,gs_equivalence::TRUE,storage,meter,context,Poll);
            if added != 0 { return fail(added); }
        }
        var storage = gs_aggregate::Storage {};
        if x.states[state].extremum_first.pool != 0 { storage.first = gs_slab::view(p,b,x.states[state].extremum_first).bytes; }
        if x.states[state].extremum_second.pool != 0 { storage.second = gs_slab::view(p,b,x.states[state].extremum_second).bytes; }
        let result = gs_aggregate::finish_metered(aggregate,storage,meter,context,Poll);
        if result.status != 0 { return fail(result.status); }
        let copied = put(b,p,x,state,destination,result.value,meter,context,Poll);
        if copied != 0 { return fail(copied); }
        return if distinct { drop(x.states[state].extra) } else { 0 };
    }
    fn sorted(inv: i64, node_id: i64, depth: i64) -> i32 {
        let base = x.invocations[inv].states; let state = base + node_id; let node = plan.nodes[node_id];
        let child_fields = physical_fields(plan,node.left,x.options.reference);
        let output_fields = physical_fields(plan,node_id,x.options.reference);
        let specification = plan.sorts[node.spec]; let columns = child_fields.count + specification.terms.count + 1;
        let ts = x.states[state].types.start; let ks = x.states[state].keys.start; let is = x.states[state].indices.start;
        if x.states[state].phase == 0 {
            x.states[state].store = store(); if failure.status != 0 { return failure.status; }
            ordinary_types(state,node.left);
            var direct = !x.options.reference && child_fields.count > 0;
            for i in specification.terms.count {
                let term = plan.order_terms[specification.terms.start + i];
                let col = if direct { direct_column_index(term.expression,child_fields) } else { -1 };
                if col < 0 { direct = false; }
                if direct {
                    x.keys[ks + i] = gs_query_order::Key { column: col,
                        descending: term.descending, nulls_first: term.nulls_first };
                } else {
                    x.types[ts + child_fields.count + i] = plan.expressions[term.expression].descriptor;
                    x.keys[ks + i] = gs_query_order::Key { column: child_fields.count + i,
                        descending: term.descending, nulls_first: term.nulls_first };
                }
            }
            if !direct {
                for i in specification.terms.count {
                    let term = plan.order_terms[specification.terms.start + i];
                    x.types[ts + child_fields.count + i] = plan.expressions[term.expression].descriptor;
                    x.keys[ks + i] = gs_query_order::Key { column: child_fields.count + i,
                        descending: term.descending, nulls_first: term.nulls_first };
                }
                x.types[ts + columns - 1] = gs_value::Type {};
                x.keys[ks + specification.terms.count] = gs_query_order::Key { column: columns - 1 };
            } else {
                var ident = output_fields.count == child_fields.count;
                for i in output_fields.count {
                    let id = plan.ids[output_fields.start + i]; var col: i64 = 0;
                    while col < child_fields.count && plan.ids[child_fields.start + col] != id { col += 1; }
                    if col == child_fields.count { return fail(MISUSE); }
                    x.indices[is + i] = col;
                    if col != i { ident = false; }
                }
                x.states[state].sort_direct = true;
                x.states[state].sort_identity = ident;
                var top_k_init = false;
                for parent in plan.nodes.len {
                    let consumer = plan.nodes[parent];
                    if consumer.kind == gs_relational::LIMIT && consumer.left == node_id && x.states[base + parent].phase != 0 {
                        top_k_init = true;
                    }
                }
                let fs_init = (child_fields.count + 1) * 8;
                let fm_init = if !top_k_init && is_bigint_only(child_fields) &&
                    specification.terms.count >= 1 && specification.terms.count <= 3 && x.states[state].scratch.pool == 0 {
                    let per_row = fs_init as u64 + gs_query_sort::ROW_CHARGE;
                    let by_opt = x.options.memory_bytes as u64 / per_row;
                    let max_slab = (x.options.memory_bytes as u64 / 2) / fs_init as u64;
                    let m = min(by_opt, max_slab);
                    if m >= 64 { m as i64 } else { 0 }
                } else { 0 };
                x.states[state].flat_active = fm_init >= 64;
                x.states[state].flat_count = 0; x.states[state].flat_cap = 0;
            }
            x.states[state].phase = 10;
        }
        if x.states[state].phase == 10 {
            if x.states[state].sort_direct {
                let cols = child_fields.count;
                var top_k_parent = false;
                var top_k_limit: u64 = gs_query_rows::MAX_ROWS;
                for parent in plan.nodes.len {
                    let consumer = plan.nodes[parent];
                    if consumer.kind == gs_relational::LIMIT && consumer.left == node_id && x.states[base + parent].phase != 0 {
                        top_k_parent = true;
                        top_k_limit = x.states[base + parent].limit + x.states[base + parent].offset;
                    }
                }
                let flat_stride = (cols + 1) * 8;
                let flat_max_rows = if x.states[state].flat_active {
                    let per_row = flat_stride as u64 + gs_query_sort::ROW_CHARGE;
                    let by_opt = x.options.memory_bytes as u64 / per_row;
                    let max_slab = (x.options.memory_bytes as u64 / 2) / flat_stride as u64;
                    let m = min(by_opt, max_slab);
                    if m >= 64 { m as i64 } else { 0 }
                } else { 0 };
                fn drain_flat() -> i32 {
                    if x.states[state].scratch.pool != 0 && x.states[state].flat_count > 0 {
                        var dv: i64[8] = [0;8]; var dp: u8[8] = [0;8]; var drb: u8[128] = [0;128];
                        for r in x.states[state].flat_count {
                            let fv = gs_slab::view(p,b,x.states[state].scratch);
                            if fv.status != 0 { return fail(fv.status); }
                            let rbase = r * flat_stride;
                            let pm = gs_page::read_u64(fv.bytes,rbase + cols * 8);
                            for c in cols {
                                let pr = (pm & (1 as u64 << c)) != 0;
                                dp[c] = if pr { 1 } else { 0 };
                                dv[c] = if pr { gs_page::read_u64(fv.bytes,rbase + c * 8) as! i64 } else { 0 };
                            }
                            let len = encode_bigint_row(drb,dv,dp,cols);
                            let sv = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                drb[..len],x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                            if sv != 0 { return sv; }
                        }
                    }
                    if x.states[state].scratch.pool != 0 {
                        let rel = gs_slab::release(p,b,x.states[state].scratch);
                        if rel != 0 { return fail(rel); }
                    }
                    x.states[state].flat_active = false; x.states[state].flat_count = 0; x.states[state].flat_cap = 0;
                    return 0;
                }
                fn ensure_flat_room(need: i64) -> i32 {
                    if !x.states[state].flat_active || x.states[state].flat_count + need <= x.states[state].flat_cap { return 0; }
                    if x.states[state].flat_count + need > flat_max_rows { return drain_flat(); }
                    var next_cap = if x.states[state].flat_cap == 0 { 256 as i64 } else { x.states[state].flat_cap * 2 };
                    while next_cap < x.states[state].flat_count + need { next_cap *= 2; }
                    if next_cap > flat_max_rows { next_cap = flat_max_rows; }
                    let alloc = gs_slab::allocate_checked(p,b,x.owner,gs_memory::QUERY,gs_slab::BYTES,next_cap * flat_stride,gs_memory::Handle {},false);
                    if alloc.status != 0 {
                        if alloc.status == LIMIT { return drain_flat(); }
                        return fail(alloc.status);
                    }
                    if x.states[state].scratch.pool == 0 {
                        x.states[state].scratch = alloc.handle;
                    } else {
                        x.growth = alloc.handle;
                        if x.states[state].flat_count > 0 {
                            let old_v = gs_slab::view(p,b,x.states[state].scratch);
                            if old_v.status != 0 { return fail(old_v.status); }
                            let dst_v = gs_slab::view(p,b,x.growth);
                            if dst_v.status != 0 { return fail(dst_v.status); }
                            let words = x.states[state].flat_count * (cols + 1);
                            var wrem = x.states[state].flat_count as u64;
                            while wrem > 0 {
                                let wc = if wrem > 1024 { 1024 as u64 } else { wrem };
                                if !gs_work::spend(meter,context,wc,Poll) { return fail(meter.status); }
                                wrem -= wc;
                            }
                            for w in words {
                                gs_page::write_u64(dst_v.bytes,w * 8,gs_page::read_u64(old_v.bytes,w * 8));
                            }
                        }
                        let rel = gs_slab::release(p,b,x.states[state].scratch);
                        if rel != 0 { return fail(rel); }
                        x.states[state].scratch = x.growth; x.growth = gs_slab::Handle {};
                    }
                    x.states[state].flat_cap = next_cap;
                    return 0;
                }
                fn append_flat(vals: const i64[:], pres: const u8[:], row_buf: u8[:]) -> i32 {
                    if x.states[state].flat_active {
                        if x.states[state].flat_count == x.states[state].flat_cap {
                            let gr = ensure_flat_room(1);
                            if gr != 0 { return gr; }
                        }
                        if x.states[state].flat_active {
                            if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
                            let fv = gs_slab::view(p,b,x.states[state].scratch);
                            if fv.status != 0 { return fail(fv.status); }
                            let rbase = x.states[state].flat_count * flat_stride;
                            var pm: u64 = 0;
                            for c in cols {
                                if pres[c] != 0 {
                                    pm |= 1 as u64 << c;
                                    gs_page::write_u64(fv.bytes,rbase + c * 8,vals[c] as! u64);
                                } else {
                                    gs_page::write_u64(fv.bytes,rbase + c * 8,0);
                                }
                            }
                            gs_page::write_u64(fv.bytes,rbase + cols * 8,pm);
                            x.states[state].flat_count += 1;
                            return 0;
                        }
                    }
                    let len = encode_bigint_row(row_buf,vals,pres,cols);
                    return disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                        row_buf[..len],x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                }
                let scan_id = unwrap_direct_scan(inv,node.left);
                if scan_id >= 0 && is_bigint_only(child_fields) && plan.nodes[scan_id].required.count == cols {
                    let scan_st = base + scan_id;
                    var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8]; var row_buf: u8[128] = [0;128];
                    loop {
                        let pulled = pull_scan_batch(inv,scan_id,Demand { rows: 128, columnar: true });
                        if pulled.diagnostic.status != 0 { return pulled.diagnostic.status; }
                        if pulled.done { break; }
                        if pulled.batch_rows > 0 {
                            if x.states[state].flat_active {
                                let gr = ensure_flat_room(pulled.batch_rows);
                                if gr != 0 { return gr; }
                            }
                            if x.states[state].flat_active {
                                if !gs_work::spend(meter,context,pulled.batch_rows as u64,Poll) { return fail(meter.status); }
                                let view = gs_slab::view(p,b,x.states[scan_st].output);
                                if view.status != 0 { return fail(view.status); }
                                let fv = gs_slab::view(p,b,x.states[state].scratch);
                                if fv.status != 0 { return fail(fv.status); }
                                let buf = view.bytes; let fbuf = fv.bytes;
                                let stride = pulled.batch_stride; let nbase = cols * stride * 8;
                                let fc0 = x.states[state].flat_count;
                                for r in pulled.batch_rows {
                                    let rbase = (fc0 + r) * flat_stride;
                                    var pm: u64 = 0;
                                    for c in cols {
                                        if buf[nbase + c * stride + r] != 0 {
                                            pm |= 1 as u64 << c;
                                            gs_page::write_u64(fbuf,rbase + c * 8,gs_page::read_u64(buf,(c * stride + r) * 8));
                                        } else {
                                            gs_page::write_u64(fbuf,rbase + c * 8,0);
                                        }
                                    }
                                    gs_page::write_u64(fbuf,rbase + cols * 8,pm);
                                }
                                x.states[state].flat_count = fc0 + pulled.batch_rows;
                            } else {
                                let view = gs_slab::view(p,b,x.states[scan_st].output);
                                if view.status != 0 { return fail(view.status); }
                                let buf = view.bytes; let stride = pulled.batch_stride; let nbase = cols * stride * 8;
                                for r in pulled.batch_rows {
                                    for c in cols {
                                        pres[c] = buf[nbase + c * stride + r];
                                        vals[c] = gs_page::read_u64(buf,(c * stride + r) * 8) as! i64;
                                    }
                                    let len = encode_bigint_row(row_buf,vals,pres,cols);
                                    let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                        row_buf[..len],x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                                    if saved != 0 { return saved; }
                                }
                            }
                        } else {
                            let child_row = bytes(b,p,x,scan_st); if child_row.status != 0 { return fail(child_row.status); }
                            if x.states[state].flat_active {
                                let cdir = gs_query_order::fast_directory(cols);
                                for c in cols {
                                    let cv, cok = decode_bigint_fast(child_row.bytes,cdir,c);
                                    vals[c] = cv; pres[c] = if cok { 1 } else { 0 };
                                }
                                let sv = append_flat(vals,pres,row_buf);
                                if sv != 0 { return sv; }
                            } else {
                                let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                    child_row.bytes,x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                                if saved != 0 { return saved; }
                            }
                        }
                    }
                } else {
                    var j_map: i64[8] = [0;8];
                    let j_id = if is_bigint_only(child_fields) && cols <= 8 {
                        unwrap_direct_join(inv,node.left,j_map)
                    } else { -1 };
                    var w_map: i64[8] = [0;8];
                    let w_id = if j_id < 0 && is_bigint_only(child_fields) && cols <= 8 {
                        unwrap_direct_window(inv,node.left,w_map)
                    } else { -1 };
                    var gr_map: i64[8] = [0;8];
                    let gr_id = if j_id < 0 && w_id < 0 && is_bigint_only(child_fields) && cols <= 8 {
                        unwrap_direct_group(inv,node.left,gr_map)
                    } else { -1 };
                    var g_vals: i64[8] = [0;8]; var g_pres: u8[8] = [0;8]; var g_rbuf: u8[128] = [0;128];
                    let cdir = gs_query_order::fast_directory(cols);
                    loop {
                        let produced = advance(inv,node.left,depth + 1);
                        if produced > 1 { return produced; }
                        if produced == 1 { break; }
                        let child_row = bytes(b,p,x,base + node.left); if child_row.status != 0 { return fail(child_row.status); }
                        if x.states[state].flat_active {
                            for c in cols {
                                let cv, cok = decode_bigint_fast(child_row.bytes,cdir,c);
                                g_vals[c] = cv; g_pres[c] = if cok { 1 } else { 0 };
                            }
                            let sv = append_flat(g_vals,g_pres,g_rbuf);
                            if sv != 0 { return sv; }
                        } else {
                            let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                child_row.bytes,x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                            if saved != 0 { return saved; }
                        }
                        if j_id >= 0 {
                            let j_st = base + j_id;
                            if x.states[j_st].phase == 2 && x.states[j_st].hash.runtime != 0 &&
                               x.states[j_st].join_int1 && x.states[j_st].batch_scan >= 0 && x.states[j_st].batch_rows > 0 {
                                let ps = x.states[j_st].batch_scan; let p_st = base + ps;
                                let j_is = x.states[j_st].indices.start; let lcol = x.indices[j_is];
                                let rcol = x.indices[j_is + x.states[j_st].indices.count];
                                let icol = x.states[j_st].join_inline_col as i64;
                                let rdir = gs_query_order::fast_directory(physical_fields(plan,plan.nodes[j_id].right,false).count);
                                var need_read = false;
                                for c in cols {
                                    let m = j_map[c];
                                    if m < 0 { let rc = -1 - m; if rc != rcol && rc != icol { need_read = true; } }
                                }
                                var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8]; var row_buf: u8[128] = [0;128];
                                var lvals: i64[8] = [0;8]; var lpres: u8[8] = [0;8];
                                // 1) Drain remaining matches for current probe row + rest of current probe batch in previous.
                                {
                                    let stride = x.states[j_st].batch_stride;
                                    let bcols = x.states[j_st].batch_cols; let nbase = bcols * stride * 8;
                                    let r_cur = x.states[j_st].batch_pos - 1;
                                    {
                                        let pview = gs_slab::view(p,b,x.states[j_st].previous);
                                        if pview.status != 0 { return fail(pview.status); }
                                        for c in bcols {
                                            lpres[c] = pview.bytes[nbase + c * stride + r_cur];
                                            lvals[c] = gs_page::read_u64(pview.bytes,(c * stride + r_cur) * 8) as! i64;
                                        }
                                    }
                                    loop {
                                        let cand = gs_query_join::next_int1(hashes,x.states[j_st].hash,x.states[j_st].probe,meter,context,Poll);
                                        if cand.status != 0 { return fail(cand.status); }
                                        if cand.end { break; }
                                        if !need_read {
                                            for c in cols {
                                                let m = j_map[c];
                                                if m >= 0 { pres[c] = lpres[m]; vals[c] = lvals[m]; }
                                                else {
                                                    let rc = -1 - m;
                                                    if rc == rcol { vals[c] = lvals[lcol]; pres[c] = lpres[lcol]; }
                                                    else { vals[c] = cand.val; pres[c] = if cand.val_null { 0 } else { 1 }; }
                                                }
                                            }
                                        } else {
                                            let inner = read(x.states[j_st].store,cand.ordinal); if inner.status != 0 { return inner.status; }
                                            for c in cols {
                                                let m = j_map[c];
                                                if m >= 0 { pres[c] = lpres[m]; vals[c] = lvals[m]; }
                                                else {
                                                    let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - m);
                                                    vals[c] = rv; pres[c] = if rok { 1 } else { 0 };
                                                }
                                            }
                                        }
                                        let sv = append_flat(vals,pres,row_buf);
                                        if sv != 0 { return sv; }
                                    }
                                    let vb = lcol * stride * 8; let nb = nbase + lcol * stride;
                                    for r in x.states[j_st].batch_pos..x.states[j_st].batch_rows {
                                        let pview = gs_slab::view(p,b,x.states[j_st].previous);
                                        if pview.status != 0 { return fail(pview.status); }
                                        let kp = pview.bytes[nb + r] != 0;
                                        let kv = if kp { gs_page::read_u64(pview.bytes,vb + r * 8) as! i64 } else { 0 };
                                        var pr = gs_query_join::begin_int1(hashes,x.states[j_st].hash,kv,!kp,meter,context,Poll);
                                        if pr.status != 0 { return fail(pr.status); }
                                        if pr.next >= 0 {
                                            for c in bcols {
                                                lpres[c] = pview.bytes[nbase + c * stride + r];
                                                lvals[c] = gs_page::read_u64(pview.bytes,(c * stride + r) * 8) as! i64;
                                            }
                                            while pr.next >= 0 {
                                                let cand = gs_query_join::next_int1(hashes,x.states[j_st].hash,pr,meter,context,Poll);
                                                if cand.status != 0 { return fail(cand.status); }
                                                if cand.end { break; }
                                                if !need_read {
                                                    for c in cols {
                                                        let m = j_map[c];
                                                        if m >= 0 { pres[c] = lpres[m]; vals[c] = lvals[m]; }
                                                        else {
                                                            let rc = -1 - m;
                                                            if rc == rcol { vals[c] = kv; pres[c] = if kp { 1 } else { 0 }; }
                                                            else { vals[c] = cand.val; pres[c] = if cand.val_null { 0 } else { 1 }; }
                                                        }
                                                    }
                                                } else {
                                                    let inner = read(x.states[j_st].store,cand.ordinal); if inner.status != 0 { return inner.status; }
                                                    for c in cols {
                                                        let m = j_map[c];
                                                        if m >= 0 { pres[c] = lpres[m]; vals[c] = lvals[m]; }
                                                        else {
                                                            let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - m);
                                                            vals[c] = rv; pres[c] = if rok { 1 } else { 0 };
                                                        }
                                                    }
                                                }
                                                let sv = append_flat(vals,pres,row_buf);
                                                if sv != 0 { return sv; }
                                            }
                                        }
                                    }
                                }
                                // 2) Stream all remaining 128-row columnar probe batches directly into flat/sort store.
                                let ldir = gs_query_order::fast_directory(physical_fields(plan,plan.nodes[j_id].left,false).count);
                                loop {
                                    let pulled = pull_scan_batch(inv,ps,Demand { rows: 128, columnar: true });
                                    if pulled.diagnostic.status != 0 { return pulled.diagnostic.status; }
                                    if pulled.done { break; }
                                    if pulled.batch_rows > 0 {
                                        let stride = pulled.batch_stride; let bcols = pulled.batch_cols;
                                        let nbase = bcols * stride * 8;
                                        let vb = lcol * stride * 8; let nb = nbase + lcol * stride;
                                        if x.states[state].flat_active {
                                            let gr = ensure_flat_room(pulled.batch_rows);
                                            if gr != 0 { return gr; }
                                        }
                                        for r in pulled.batch_rows {
                                            let view = gs_slab::view(p,b,x.states[p_st].output);
                                            if view.status != 0 { return fail(view.status); }
                                            let kp = view.bytes[nb + r] != 0;
                                            let kv = if kp { gs_page::read_u64(view.bytes,vb + r * 8) as! i64 } else { 0 };
                                            var pr = gs_query_join::begin_int1(hashes,x.states[j_st].hash,kv,!kp,meter,context,Poll);
                                            if pr.status != 0 { return fail(pr.status); }
                                            if pr.next >= 0 {
                                                for c in bcols {
                                                    lpres[c] = view.bytes[nbase + c * stride + r];
                                                    lvals[c] = gs_page::read_u64(view.bytes,(c * stride + r) * 8) as! i64;
                                                }
                                                while pr.next >= 0 {
                                                    let cand = gs_query_join::next_int1(hashes,x.states[j_st].hash,pr,meter,context,Poll);
                                                    if cand.status != 0 { return fail(cand.status); }
                                                    if cand.end { break; }
                                                    if !need_read {
                                                        for c in cols {
                                                            let m = j_map[c];
                                                            if m >= 0 { pres[c] = lpres[m]; vals[c] = lvals[m]; }
                                                            else {
                                                                let rc = -1 - m;
                                                                if rc == rcol { vals[c] = kv; pres[c] = if kp { 1 } else { 0 }; }
                                                                else { vals[c] = cand.val; pres[c] = if cand.val_null { 0 } else { 1 }; }
                                                            }
                                                        }
                                                    } else {
                                                        let inner = read(x.states[j_st].store,cand.ordinal); if inner.status != 0 { return inner.status; }
                                                        for c in cols {
                                                            let m = j_map[c];
                                                            if m >= 0 { pres[c] = lpres[m]; vals[c] = lvals[m]; }
                                                            else {
                                                                let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - m);
                                                                vals[c] = rv; pres[c] = if rok { 1 } else { 0 };
                                                            }
                                                        }
                                                    }
                                                    let sv = append_flat(vals,pres,row_buf);
                                                    if sv != 0 { return sv; }
                                                }
                                            }
                                        }
                                    } else {
                                        let prow = bytes(b,p,x,p_st); if prow.status != 0 { return fail(prow.status); }
                                        let kv, kok = decode_bigint_fast(prow.bytes,ldir,lcol);
                                        let lcols = physical_fields(plan,plan.nodes[j_id].left,false).count;
                                        for c in lcols {
                                            let lv, lok = decode_bigint_fast(prow.bytes,ldir,c);
                                            lvals[c] = lv; lpres[c] = if lok { 1 } else { 0 };
                                        }
                                        var pr = gs_query_join::begin_int1(hashes,x.states[j_st].hash,kv,!kok,meter,context,Poll);
                                        if pr.status != 0 { return fail(pr.status); }
                                        while pr.next >= 0 {
                                            let cand = gs_query_join::next_int1(hashes,x.states[j_st].hash,pr,meter,context,Poll);
                                            if cand.status != 0 { return fail(cand.status); }
                                            if cand.end { break; }
                                            if !need_read {
                                                for c in cols {
                                                    let m = j_map[c];
                                                    if m >= 0 { vals[c] = lvals[m]; pres[c] = lpres[m]; }
                                                    else {
                                                        let rc = -1 - m;
                                                        if rc == rcol { vals[c] = kv; pres[c] = if kok { 1 } else { 0 }; }
                                                        else { vals[c] = cand.val; pres[c] = if cand.val_null { 0 } else { 1 }; }
                                                    }
                                                }
                                            } else {
                                                let inner = read(x.states[j_st].store,cand.ordinal); if inner.status != 0 { return inner.status; }
                                                for c in cols {
                                                    let m = j_map[c];
                                                    if m >= 0 { vals[c] = lvals[m]; pres[c] = lpres[m]; }
                                                    else {
                                                        let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - m);
                                                        vals[c] = rv; pres[c] = if rok { 1 } else { 0 };
                                                    }
                                                }
                                            }
                                            let sv = append_flat(vals,pres,row_buf);
                                            if sv != 0 { return sv; }
                                        }
                                    }
                                }
                                x.states[j_st].phase = 3; x.states[j_st].done = true;
                                break;
                            }
                        } else if w_id >= 0 {
                            let w_st = base + w_id;
                            let w_node = plan.nodes[w_id];
                            let w_spec = plan.windows[w_node.spec];
                            let w_in = physical_fields(plan,w_node.left,false);
                            if x.states[w_st].window_stream && x.states[w_st].phase == 1 &&
                               gs_query_sort::is_in_memory(b,sorts,x.states[w_st].sort) &&
                               is_bigint_only(w_in) && w_spec.partition.count <= 1 && w_spec.calls.count <= 4 {
                                let w_is = x.states[w_st].indices.start;
                                let w_ts = x.states[w_st].types.start;
                                let w_ks = x.states[w_st].keys.start;
                                let w_calls = w_spec.calls.count;
                                var calls_ok = true;
                                var acols: i64[4] = [-1;4];
                                for j in w_calls {
                                    let ac = x.indices[w_is + j]; acols[j] = ac;
                                    if ac >= 0 && x.types[w_ts + ac].tag != gs_value::BIGINT { calls_ok = false; break; }
                                }
                                if calls_ok {
                                    let wdir = gs_query_order::fast_directory(w_in.count);
                                    let has_part = w_spec.partition.count == 1;
                                    let pcol = if has_part { x.keys[w_ks].column } else { 0 };
                                    var prev_pk: i64 = 0; var prev_pok = false;
                                    if has_part {
                                        let pv = gs_slab::view(p,b,x.states[w_st].previous);
                                        if pv.status != 0 { return fail(pv.status); }
                                        let v0, ok0 = decode_bigint_fast(pv.bytes[..x.states[w_st].previous_bytes],wdir,pcol);
                                        prev_pk = v0; prev_pok = ok0;
                                    }
                                    let w_map_base = w_is + w_calls;
                                    var out_map: i64[8] = [0;8];
                                    for c in cols { out_map[c] = x.indices[w_map_base + w_map[c]]; }
                                    let slot_base = x.states[w_st].agg_base;
                                    var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8]; var row_buf: u8[128] = [0;128];
                                    loop {
                                        let span = gs_query_sort::pop_in_memory(b,sorts,x.states[w_st].sort,256,meter,context,Poll);
                                        if span.status != 0 { return fail(span.status); }
                                        if span.count == 0 { break; }
                                        var wrem = (span.count * (cols + w_calls * 2)) as u64;
                                        while wrem > 0 {
                                            let wc = if wrem > 1024 { 1024 as u64 } else { wrem };
                                            if !gs_work::spend(meter,context,wc,Poll) { return fail(meter.status); }
                                            wrem -= wc;
                                        }
                                        if x.states[state].flat_active {
                                            let gr = ensure_flat_room(span.count);
                                            if gr != 0 { return gr; }
                                        }
                                        let srows = sorts.rows[span.start..span.start + span.count];
                                        if span.flat {
                                            let wfv = gs_slab::view(p,b,gs_query_sort::flat_payload(b,sorts,x.states[w_st].sort));
                                            if wfv.status != 0 { return fail(wfv.status); }
                                            let wbuf = wfv.bytes; let wstride = (span.fields + 1) * 8;
                                            let pbit = 1 as u64 << pcol;
                                            if x.states[state].flat_active {
                                                let dfv = gs_slab::view(p,b,x.states[state].scratch);
                                                if dfv.status != 0 { return fail(dfv.status); }
                                                let dbuf = dfv.bytes;
                                                let fc0 = x.states[state].flat_count;
                                                for r in span.count {
                                                    let wbase = (srows[r].sequence as i64) * wstride;
                                                    let wpm = gs_page::read_u64(wbuf,wbase + span.fields * 8);
                                                    if has_part {
                                                        let cok = (wpm & pbit) != 0;
                                                        let cv = if cok { gs_page::read_u64(wbuf,wbase + pcol * 8) as! i64 } else { 0 };
                                                        if cok != prev_pok || (cok && cv != prev_pk) {
                                                            for j in w_calls {
                                                                let call = plan.window_calls[plan.ids[w_spec.calls.start + j]];
                                                                let in_t = if call.argument < 0 { gs_value::Type {} } else { plan.expressions[call.argument].descriptor };
                                                                let init = gs_aggregate::initialize(call.aggregate_kind,in_t);
                                                                if init.status != 0 { return fail(init.status); }
                                                                x.agg_states[slot_base + j] = init.state;
                                                            }
                                                            prev_pk = cv; prev_pok = cok;
                                                        }
                                                    }
                                                    for j in w_calls {
                                                        let ac = acols[j];
                                                        if ac < 0 {
                                                            let added = gs_aggregate::add_count_batch(x.agg_states[slot_base + j],1);
                                                            if added != 0 { return fail(added); }
                                                        } else if (wpm & (1 as u64 << ac)) != 0 {
                                                            let av = gs_page::read_u64(wbuf,wbase + ac * 8) as! i64;
                                                            let added = gs_aggregate::add_bigint_fast(x.agg_states[slot_base + j],av);
                                                            if added != 0 { return fail(added); }
                                                        }
                                                    }
                                                    let dbase = (fc0 + r) * flat_stride;
                                                    var dpm: u64 = 0;
                                                    for c in cols {
                                                        let m = out_map[c];
                                                        if m >= 0 {
                                                            if (wpm & (1 as u64 << m)) != 0 {
                                                                dpm |= 1 as u64 << c;
                                                                gs_page::write_u64(dbuf,dbase + c * 8,gs_page::read_u64(wbuf,wbase + m * 8));
                                                            } else { gs_page::write_u64(dbuf,dbase + c * 8,0); }
                                                        } else {
                                                            let fin = gs_aggregate::finish_fast(x.agg_states[slot_base + (-1 - m)]);
                                                            if fin.status != 0 { return fail(fin.status); }
                                                            if !fin.value.is_null {
                                                                dpm |= 1 as u64 << c;
                                                                gs_page::write_u64(dbuf,dbase + c * 8,fin.value.integer as! u64);
                                                            } else { gs_page::write_u64(dbuf,dbase + c * 8,0); }
                                                        }
                                                    }
                                                    gs_page::write_u64(dbuf,dbase + cols * 8,dpm);
                                                }
                                                x.states[state].flat_count = fc0 + span.count;
                                            } else {
                                                for r in span.count {
                                                    let wbase = (srows[r].sequence as i64) * wstride;
                                                    let wpm = gs_page::read_u64(wbuf,wbase + span.fields * 8);
                                                    if has_part {
                                                        let cok = (wpm & pbit) != 0;
                                                        let cv = if cok { gs_page::read_u64(wbuf,wbase + pcol * 8) as! i64 } else { 0 };
                                                        if cok != prev_pok || (cok && cv != prev_pk) {
                                                            for j in w_calls {
                                                                let call = plan.window_calls[plan.ids[w_spec.calls.start + j]];
                                                                let in_t = if call.argument < 0 { gs_value::Type {} } else { plan.expressions[call.argument].descriptor };
                                                                let init = gs_aggregate::initialize(call.aggregate_kind,in_t);
                                                                if init.status != 0 { return fail(init.status); }
                                                                x.agg_states[slot_base + j] = init.state;
                                                            }
                                                            prev_pk = cv; prev_pok = cok;
                                                        }
                                                    }
                                                    for j in w_calls {
                                                        let ac = acols[j];
                                                        if ac < 0 {
                                                            let added = gs_aggregate::add_count_batch(x.agg_states[slot_base + j],1);
                                                            if added != 0 { return fail(added); }
                                                        } else if (wpm & (1 as u64 << ac)) != 0 {
                                                            let av = gs_page::read_u64(wbuf,wbase + ac * 8) as! i64;
                                                            let added = gs_aggregate::add_bigint_fast(x.agg_states[slot_base + j],av);
                                                            if added != 0 { return fail(added); }
                                                        }
                                                    }
                                                    for c in cols {
                                                        let m = out_map[c];
                                                        if m >= 0 {
                                                            let ok = (wpm & (1 as u64 << m)) != 0;
                                                            pres[c] = if ok { 1 } else { 0 };
                                                            vals[c] = if ok { gs_page::read_u64(wbuf,wbase + m * 8) as! i64 } else { 0 };
                                                        } else {
                                                            let fin = gs_aggregate::finish_fast(x.agg_states[slot_base + (-1 - m)]);
                                                            if fin.status != 0 { return fail(fin.status); }
                                                            vals[c] = fin.value.integer; pres[c] = if fin.value.is_null { 0 } else { 1 };
                                                        }
                                                    }
                                                    let len = encode_bigint_row(row_buf,vals,pres,cols);
                                                    let sv = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                                        row_buf[..len],x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                                                    if sv != 0 { return sv; }
                                                }
                                            }
                                        } else {
                                            for r in span.count {
                                                let rb = srows[r].bytes;
                                                if has_part {
                                                    let cv, cok = decode_bigint_fast(rb,wdir,pcol);
                                                    if cok != prev_pok || (cok && cv != prev_pk) {
                                                        for j in w_calls {
                                                            let call = plan.window_calls[plan.ids[w_spec.calls.start + j]];
                                                            let in_t = if call.argument < 0 { gs_value::Type {} } else { plan.expressions[call.argument].descriptor };
                                                            let init = gs_aggregate::initialize(call.aggregate_kind,in_t);
                                                            if init.status != 0 { return fail(init.status); }
                                                            x.agg_states[slot_base + j] = init.state;
                                                        }
                                                        prev_pk = cv; prev_pok = cok;
                                                    }
                                                }
                                                for j in w_calls {
                                                    let ac = acols[j];
                                                    if ac < 0 {
                                                        let added = gs_aggregate::add_count_batch(x.agg_states[slot_base + j],1);
                                                        if added != 0 { return fail(added); }
                                                    } else {
                                                        let av, aok = decode_bigint_fast(rb,wdir,ac);
                                                        if aok {
                                                            let added = gs_aggregate::add_bigint_fast(x.agg_states[slot_base + j],av);
                                                            if added != 0 { return fail(added); }
                                                        }
                                                    }
                                                }
                                                for c in cols {
                                                    let m = out_map[c];
                                                    if m >= 0 {
                                                        let v, ok = decode_bigint_fast(rb,wdir,m);
                                                        vals[c] = v; pres[c] = if ok { 1 } else { 0 };
                                                    } else {
                                                        let fin = gs_aggregate::finish_fast(x.agg_states[slot_base + (-1 - m)]);
                                                        if fin.status != 0 { return fail(fin.status); }
                                                        vals[c] = fin.value.integer; pres[c] = if fin.value.is_null { 0 } else { 1 };
                                                    }
                                                }
                                                let sv = append_flat(vals,pres,row_buf);
                                                if sv != 0 { return sv; }
                                            }
                                        }
                                        x.states[w_st].row += span.count as u64;
                                        if span.done { break; }
                                    }
                                    x.states[w_st].done = true;
                                    break;
                                }
                            }
                        } else if gr_id >= 0 {
                            let gr_st = base + gr_id;
                            let gr_spec = plan.groups[plan.nodes[gr_id].spec];
                            let gr_nagg = gr_spec.aggregates.count;
                            if x.states[gr_st].phase == 71 && !x.states[gr_st].agg_overflow && x.states[gr_st].agg_int1 &&
                               x.states[gr_st].auxiliary.runtime == 0 && x.states[gr_st].row < x.states[gr_st].agg_groups as u64 {
                                let g_total = x.states[gr_st].agg_groups;
                                let g_start = x.states[gr_st].row as i64;
                                let g_rem = g_total - g_start;
                                if x.states[state].flat_active {
                                    let gr_ok = ensure_flat_room(g_rem);
                                    if gr_ok != 0 { return gr_ok; }
                                }
                                let g_kdir = gs_query_order::fast_directory(1);
                                let g_abase = x.states[gr_st].agg_base;
                                var wrem = (g_rem * (cols + gr_nagg * 2)) as u64;
                                while wrem > 0 {
                                    let wc = if wrem > 1024 { 1024 as u64 } else { wrem };
                                    if !gs_work::spend(meter,context,wc,Poll) { return fail(meter.status); }
                                    wrem -= wc;
                                }
                                if x.states[state].flat_active {
                                    let fc0 = x.states[state].flat_count;
                                    for gi_off in g_rem {
                                        let gi = g_start + gi_off;
                                        let krow = read(x.states[gr_st].store,gi as u64);
                                        if krow.status != 0 { return krow.status; }
                                        let kv, kok = decode_bigint_fast(krow.bytes,g_kdir,0);
                                        let dfv = gs_slab::view(p,b,x.states[state].scratch);
                                        if dfv.status != 0 { return fail(dfv.status); }
                                        let dbase = (fc0 + gi_off) * flat_stride;
                                        let slot_base = g_abase + gi * gr_nagg;
                                        var dpm: u64 = 0;
                                        for c in cols {
                                            let m = gr_map[c];
                                            if m == 0 {
                                                if kok {
                                                    dpm |= 1 as u64 << c;
                                                    gs_page::write_u64(dfv.bytes,dbase + c * 8,kv as! u64);
                                                } else { gs_page::write_u64(dfv.bytes,dbase + c * 8,0); }
                                            } else {
                                                let fin = gs_aggregate::finish_fast(x.agg_states[slot_base + (m - 1)]);
                                                if fin.status != 0 { return fail(fin.status); }
                                                if !fin.value.is_null {
                                                    dpm |= 1 as u64 << c;
                                                    gs_page::write_u64(dfv.bytes,dbase + c * 8,fin.value.integer as! u64);
                                                } else { gs_page::write_u64(dfv.bytes,dbase + c * 8,0); }
                                            }
                                        }
                                        gs_page::write_u64(dfv.bytes,dbase + cols * 8,dpm);
                                    }
                                    x.states[state].flat_count = fc0 + g_rem;
                                } else {
                                    for gi_off in g_rem {
                                        let gi = g_start + gi_off;
                                        let krow = read(x.states[gr_st].store,gi as u64);
                                        if krow.status != 0 { return krow.status; }
                                        let kv, kok = decode_bigint_fast(krow.bytes,g_kdir,0);
                                        let slot_base = g_abase + gi * gr_nagg;
                                        for c in cols {
                                            let m = gr_map[c];
                                            if m == 0 {
                                                g_vals[c] = kv; g_pres[c] = if kok { 1 } else { 0 };
                                            } else {
                                                let fin = gs_aggregate::finish_fast(x.agg_states[slot_base + (m - 1)]);
                                                if fin.status != 0 { return fail(fin.status); }
                                                g_vals[c] = fin.value.integer; g_pres[c] = if fin.value.is_null { 0 } else { 1 };
                                            }
                                        }
                                        let len = encode_bigint_row(g_rbuf,g_vals,g_pres,cols);
                                        let sv = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                            g_rbuf[..len],x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                                        if sv != 0 { return sv; }
                                    }
                                }
                                x.states[gr_st].row = g_total as u64;
                                x.states[gr_st].emitted = g_total as u64;
                                x.states[gr_st].done = true;
                                let drop_gs = drop(x.states[gr_st].store); if drop_gs != 0 { return drop_gs; }
                                break;
                            }
                        }
                    }
                }
                var options = gs_query_sort::Options { memory_bytes: x.options.memory_bytes,
                    hard_row_bytes: x.options.hard_row_bytes, temp_parent: x.options.temp_parent, max_fan_in: x.options.merge_fan_in };
                if top_k_parent { options.top_k = true; options.limit = top_k_limit; }
                if x.states[state].flat_active {
                    let ordered = gs_query_sort::sort_flat(b,p,sorts,x.states[state].scratch,x.states[state].flat_count,cols,
                        x.types[ts..ts + cols],x.keys[ks..ks + specification.terms.count],
                        x.owner,x.identity.runtime,x.identity.invocation,options,meter,context,Poll);
                    if ordered.diagnostic.status == 0 {
                        x.states[state].sort = ordered.handle;
                        x.states[state].flat_active = false; x.states[state].flat_count = 0; x.states[state].flat_cap = 0;
                        let removed = drop(x.states[state].store); if removed != 0 { return removed; }
                        x.states[state].phase = 1;
                    } else if ordered.diagnostic.status == LIMIT && meter.status == 0 {
                        let dr = drain_flat(); if dr != 0 { return dr; }
                    } else {
                        if disk(ordered.diagnostic) != 0 { return failure.status; }
                    }
                }
                if x.states[state].phase != 1 {
                    let maximum = gs_query_rows::max_row_bytes(rows,x.states[state].store);
                    if maximum >= 12 { options.hard_row_bytes = maximum; }
                    let ordered = gs_query_sort::sort(b,p,tracker,run,quota,rows,sorts,x.states[state].store,
                        x.types[ts..ts + cols],x.keys[ks..ks + specification.terms.count],-1,
                        x.owner,x.identity.runtime,x.identity.invocation,options,meter,context,io,Poll);
                    x.states[state].sort = ordered.handle;
                    if disk(ordered.diagnostic) != 0 { return failure.status; }
                    let removed = drop(x.states[state].store); if removed != 0 { return removed; }
                    x.states[state].phase = 1;
                }
            } else {
                loop {
                    let produced = advance(inv,node.left,depth + 1);
                    if produced > 1 { return produced; }
                    if produced == 1 { break; }
                    var ready = collect_row(state,base + node.left); if ready != 0 { return ready; }
                    for i in specification.terms.count {
                        ready = expression_cell(state,child_fields.count + i,plan.order_terms[specification.terms.start + i].expression,base + node.left);
                        if ready != 0 { return ready; }
                    }
                    let sequence = gs_query_rows::count(rows,x.states[state].store);
                    ready = put(b,p,x,state,columns - 1,gs_value::Value { is_null: false, integer: sequence as i64 },meter,context,Poll);
                    if ready == 0 { ready = append(x.states[state].store,state,columns); }
                    if ready != 0 { return fail(ready); }
                }
                if x.options.reference {
                    let ordered = sort_store(state,columns,specification.terms.count + 1,true); if ordered != 0 { return ordered; }
                } else {
                    var options = gs_query_sort::Options { memory_bytes: x.options.memory_bytes,
                        hard_row_bytes: x.options.hard_row_bytes, temp_parent: x.options.temp_parent, max_fan_in: x.options.merge_fan_in };
                    let maximum = gs_query_rows::max_row_bytes(rows,x.states[state].store);
                    if maximum >= 12 { options.hard_row_bytes = maximum; }
                    for parent in plan.nodes.len {
                        let consumer = plan.nodes[parent];
                        if consumer.kind == gs_relational::LIMIT && consumer.left == node_id && x.states[base + parent].phase != 0 {
                            options.top_k = true; options.limit = x.states[base + parent].limit + x.states[base + parent].offset;
                        }
                    }
                    let ordered = gs_query_sort::sort(b,p,tracker,run,quota,rows,sorts,x.states[state].store,
                        x.types[ts..ts + columns],x.keys[ks..ks + specification.terms.count + 1],columns - 1,
                        x.owner,x.identity.runtime,x.identity.invocation,options,meter,context,io,Poll);
                    x.states[state].sort = ordered.handle;
                    if disk(ordered.diagnostic) != 0 { return failure.status; }
                    let removed = drop(x.states[state].store); if removed != 0 { return removed; }
                }
                x.states[state].phase = 1;
            }
        }
        if !x.options.reference && x.states[state].sort_direct && gs_query_sort::is_flat(b,sorts,x.states[state].sort) {
            var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8];
            let popped = gs_query_sort::pop_flat_row(b,p,sorts,x.states[state].sort,vals,pres,meter,context,Poll);
            if popped == 1 { x.states[state].done = true; return 1; }
            if popped != 0 { return fail(popped); }
            if x.states[state].sort_identity {
                let written = write_bigint_output(b,p,x,state,vals,pres,child_fields.count,meter,context,Poll);
                if written != 0 { return fail(written); }
            } else {
                var ovals: i64[8] = [0;8]; var opres: u8[8] = [0;8];
                for i in output_fields.count {
                    let col = x.indices[is + i];
                    ovals[i] = vals[col]; opres[i] = pres[col];
                }
                let written = write_bigint_output(b,p,x,state,ovals,opres,output_fields.count,meter,context,Poll);
                if written != 0 { return fail(written); }
            }
            x.states[state].row += 1;
            return 0;
        }
        var row = gs_spool::Row {};
        if x.options.reference {
            if x.states[state].row >= gs_query_rows::count(rows,x.states[state].store) { x.states[state].done = true; return 1; }
            row = read(x.states[state].store,x.states[state].row);
        } else if x.states[state].sort_direct {
            row = gs_query_sort::next(b,p,run,rows,sorts,x.states[state].sort,
                x.types[ts..ts + child_fields.count],x.keys[ks..ks + specification.terms.count],meter,context,io,Poll);
            if row.status != 0 { failure = retain(failure,Diagnostic { status: row.status, native_status: row.native_status, error: row.error }); }
            if row.end { x.states[state].done = true; return 1; }
        } else {
            row = gs_query_sort::next(b,p,run,rows,sorts,x.states[state].sort,
                x.types[ts..ts + columns],x.keys[ks..ks + specification.terms.count + 1],meter,context,io,Poll);
            if row.status != 0 { failure = retain(failure,Diagnostic { status: row.status, native_status: row.native_status, error: row.error }); }
            if row.end { x.states[state].done = true; return 1; }
        }
        if row.status != 0 { return row.status; }
        if x.states[state].sort_direct && x.states[state].sort_identity {
            let copied = copy_row(b,p,x,state,row.bytes,meter,context,Poll);
            if copied != 0 { return fail(copied); }
            x.states[state].row += 1;
            return 0;
        }
        let dir_cols = if x.states[state].sort_direct { child_fields.count } else { columns };
        let directory = if x.options.reference { gs_value::validate_directory_metered(row.bytes,meter,context,Poll) }
            else { gs_query_order::fast_directory(dir_cols) };
        clear_cells(x,state);
        for i in output_fields.count {
            var column: i64 = 0;
            if x.states[state].sort_direct {
                column = x.indices[is + i];
            } else {
                let id = plan.ids[output_fields.start + i];
                while column < child_fields.count && plan.ids[child_fields.start + column] != id { column += 1; }
                if column == child_fields.count { return fail(MISUSE); }
            }
            let value = gs_value::decode_field_metered(row.bytes,directory,column,x.types[ts + column],meter,context,Poll);
            if value.status != 0 { return fail(value.status); }
            let copied = put(b,p,x,state,i,value.value,meter,context,Poll); if copied != 0 { return fail(copied); }
        }
        x.states[state].row += 1;
        return fail(encode(b,p,x,state,output_fields.count,meter,context,Poll));
    }
    fn group_contributions(state: i64, columns: i64, keys: i64) -> i32 {
        if keys == 0 { return 0; }
        let ts = x.states[state].types.start; let is = x.states[state].indices.start; let scratch = x.states[state].cells.start;
        for i in keys { x.indices[is + i] = i; }
        let paired = ensure_pairs(state); if paired != 0 { return paired; }
        let first = x.states[state].pairs.start;
        x.pairs[first].left = x.states[state].store; x.states[state].store = gs_query_rows::Handle {};
        x.states[state].auxiliary = store(); if failure.status != 0 { return failure.status; }
        let options = gs_query_join::Options { owner: x.owner, runtime: x.identity.runtime, invocation: x.identity.invocation,
            memory_bytes: x.options.memory_bytes, hard_row_bytes: x.options.hard_row_bytes, parent: x.options.temp_parent,
            key0: x.options.hash_key0, key1: x.options.hash_key1 };
        let capacity = x.options.memory_bytes as u64 / 64; var pending: i64 = 1;
        while pending != 0 {
            let slot = first + pending - 1; let task = x.pairs[slot]; let count = gs_query_rows::count(rows,task.left);
            let strategy = gs_query_join::plan(count,task.parent_rows,capacity,task.depth);
            if strategy == gs_query_join::SPLIT {
                let partition = gs_query_join::partition(b,p,tracker,run,quota,rows,task.left,options,task.depth + 1,
                    x.types[ts..ts + columns],x.indices[is..is + keys],x.values[scratch..scratch + columns],
                    x.values[scratch..scratch + keys],meter,context,io,Poll);
                x.pairs[slot].pending_left = partition.children[0]; x.pairs[slot].pending_right = partition.children[1];
                if disk(partition.diagnostic) != 0 { return failure.status; }
                let removed = drop(x.pairs[slot].left); if removed != 0 { return removed; }
                x.pairs[slot] = Pair { left: partition.children[0], depth: task.depth + 1, parent_rows: count };
                x.pairs[first + pending] = Pair { left: partition.children[1], depth: task.depth + 1, parent_rows: count };
                pending += 1; continue;
            }
            var hashed = strategy == gs_query_join::HASH;
            if hashed {
                var buckets: i64 = 1; while buckets < count as i64 * 2 { buckets *= 2; }
                let index = gs_query_join::open(b,hashes,x.owner,x.identity.runtime,x.identity.invocation,count as i64,buckets,
                    x.options.hash_key0,x.options.hash_key1,gs_equivalence::GROUPING,meter,context,Poll);
                if index.status != 0 && !hash_fallback(index) { return hash_failure(index); }
                hashed = index.status == 0; x.states[state].hash = index.handle;
                if hashed {
                    let ready = ensure_metered(b,p,x,x.states[state].extremum_first,((count + 7) / 8) as i64,0,meter,context,Poll);
                    if ready != 0 { return fail(ready); }
                    let seen = gs_slab::view(p,b,x.states[state].extremum_first); if seen.status != 0 { return fail(seen.status); }
                    for i in ((count + 7) / 8) as i64 {
                        if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); } seen.bytes[i] = 0;
                    }
                    var reverse = count;
                    while reverse != 0 {
                        reverse -= 1; let row = read(task.left,reverse); if row.status != 0 { return row.status; }
                        let added = gs_query_join::insert(hashes,index.handle,row.bytes,reverse,x.types[ts..ts + columns],
                            x.indices[is..is + keys],x.values[scratch..scratch + keys],meter,context,Poll);
                        if added != 0 { return fail(added); }
                    }
                    for i in count {
                        if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
                        if seen.bytes[(i / 8) as i64] & (1 as u8 << (i % 8)) != 0 { continue; }
                        let row = read(task.left,i); if row.status != 0 { return row.status; }
                        let saved = copy_row(b,p,x,state,row.bytes,meter,context,Poll); if saved != 0 { return fail(saved); }
                        let probe = bytes(b,p,x,state); if probe.status != 0 { return fail(probe.status); }
                        var cursor = gs_query_join::begin(hashes,index.handle,probe.bytes,x.types[ts..ts + columns],x.indices[is..is + keys],
                            x.values[scratch..scratch + keys],meter,context,Poll);
                        if cursor.status != 0 { return fail(cursor.status); }
                        loop {
                            let candidate = gs_query_join::next(b,p,run,rows,hashes,index.handle,task.left,cursor,probe.bytes,
                                x.types[ts..ts + columns],x.types[ts..ts + columns],x.indices[is..is + keys],x.indices[is..is + keys],meter,context,io,Poll);
                            if candidate.status != 0 { failure = retain(failure,Diagnostic { status: candidate.status, native_status: candidate.native_status, error: candidate.error }); return candidate.status; }
                            if candidate.end { break; }
                            seen.bytes[(candidate.ordinal / 8) as i64] |= 1 as u8 << (candidate.ordinal % 8);
                            let value = read(task.left,candidate.ordinal); if value.status != 0 { return value.status; }
                            let appended = disk(gs_query_join::append_encoded(b,p,tracker,run,quota,rows,x.states[state].auxiliary,value.bytes,
                                x.types[ts..ts + columns],x.values[scratch..scratch + columns],x.options.temp_parent,meter,context,io,Poll));
                            if appended != 0 { return appended; }
                        }
                    }
                    let closed = gs_query_join::close(b,hashes,x.states[state].hash); if closed != 0 { return fail(closed); }
                }
            }
            if !hashed {
                let ordered = gs_query_join::external_sort(b,p,tracker,run,quota,rows,task.left,options,x.types[ts..ts + columns],
                    x.indices[is..is + keys],x.values[scratch..scratch + columns],x.states[state].previous,meter,context,io,Poll);
                x.pairs[slot].pending_left = if ordered.owned { ordered.store } else { gs_query_rows::Handle {} };
                x.pairs[slot].pending_right = ordered.pending;
                if disk(ordered.diagnostic) != 0 { return failure.status; }
                if ordered.owned { let removed = drop(x.pairs[slot].left); if removed != 0 { return removed; } x.pairs[slot].left = ordered.store; }
                x.pairs[slot].pending_left = gs_query_rows::Handle {}; x.pairs[slot].pending_right = gs_query_rows::Handle {};
                for i in count {
                    let row = read(x.pairs[slot].left,i); if row.status != 0 { return row.status; }
                    let appended = disk(gs_query_join::append_encoded(b,p,tracker,run,quota,rows,x.states[state].auxiliary,row.bytes,
                        x.types[ts..ts + columns],x.values[scratch..scratch + columns],x.options.temp_parent,meter,context,io,Poll));
                    if appended != 0 { return appended; }
                }
            }
            let removed = drop(x.pairs[slot].left); if removed != 0 { return removed; } x.pairs[slot] = Pair {}; pending -= 1;
        }
        x.states[state].store = x.states[state].auxiliary; x.states[state].auxiliary = gs_query_rows::Handle {}; return 0;
    }
    fn can_stream_group(group: gs_relational::Group) -> bool {
        if x.options.reference { return false; }
        for i in group.aggregates.count {
            let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]];
            if aggregate.distinct { return false; }
            if aggregate.kind == gs_aggregate::MIN || aggregate.kind == gs_aggregate::MAX {
                let tag = plan.expressions[aggregate.argument].descriptor.tag;
                if tag == gs_value::TEXT || tag == gs_value::BLOB { return false; }
            }
        }
        return true;
    }
    fn accumulate_streaming(state: i64, group: gs_relational::Group, group_id: i64, child_state: i64) -> i32 {
        let n_agg = group.aggregates.count;
        let slot_base = x.states[state].agg_base + group_id * n_agg;
        let storage = gs_aggregate::Storage {};
        for i in n_agg {
            let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]];
            if aggregate.filter >= 0 {
                let filter = eval_value(aggregate.filter,child_state);
                if filter.status != 0 { return filter.status; }
                if filter.value.is_null || filter.value.integer != 1 { continue; }
            }
            if aggregate.kind == gs_aggregate::COUNT_STAR {
                let added = gs_aggregate::add_metered(x.agg_states[slot_base + i],gs_value::Value {},gs_equivalence::TRUE,storage,meter,context,Poll);
                if added != 0 { return fail(added); }
            } else {
                let val = eval_value(aggregate.argument,child_state);
                if val.status != 0 { return val.status; }
                if !val.value.is_null {
                    let added = gs_aggregate::add_metered(x.agg_states[slot_base + i],val.value,gs_equivalence::TRUE,storage,meter,context,Poll);
                    if added != 0 { return fail(added); }
                }
            }
        }
        return 0;
    }
    fn grouped(inv: i64, node_id: i64, depth: i64) -> i32 {
        let base = x.invocations[inv].states; let state = base + node_id; let node = plan.nodes[node_id];
        let group = plan.groups[node.spec]; let output_fields = physical_fields(plan,node_id,x.options.reference);
        let n_keys = group.keys.count; let n_agg = group.aggregates.count;
        let columns = n_keys + n_agg * 2;
        let ts = x.states[state].types.start; let ks = x.states[state].keys.start; let is = x.states[state].indices.start;
        if x.states[state].phase == 0 {
            for i in n_keys {
                x.types[ts + i] = plan.expressions[plan.ids[group.keys.start + i]].descriptor;
                x.keys[ks + i] = gs_query_order::Key { column: i, nulls_first: true };
                x.indices[is + i] = i;
            }
            for i in n_agg {
                let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]];
                x.types[ts + n_keys + i * 2] = gs_expression::boolean_type();
                x.types[ts + n_keys + i * 2 + 1] = if aggregate.argument < 0 { gs_value::Type {} } else { plan.expressions[aggregate.argument].descriptor };
            }
            if inv == 0 && can_stream_group(group) {
                if n_keys == 0 {
                    x.states[state].agg_streaming = true;
                    x.states[state].agg_base = x.agg_states.len;
                    for i in n_agg {
                        let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]];
                        let initialized = gs_aggregate::initialize(aggregate.kind,x.types[ts + i * 2 + 1]);
                        if initialized.status != 0 { return fail(initialized.status); }
                        let pushed = push_value(x.agg_states_vector,x.agg_states,accounting.agg_states,b,initialized.state,meter,context,Poll);
                        if pushed != 0 { return fail(pushed); }
                    }
                    x.states[state].phase = 60;
                } else {
                    let group_bytes = 64 + n_agg * 128;
                    let max_groups = x.options.memory_bytes / group_bytes;
                    if max_groups >= 16 {
                        x.states[state].store = store(); if failure.status != 0 { return failure.status; }
                        x.states[state].agg_streaming = true;
                        x.states[state].agg_int1 = n_keys == 1 && gs_query_order::fast_key_tag(x.types[ts].tag);
                        x.states[state].agg_base = x.agg_states.len;
                        x.states[state].agg_groups = 0; x.states[state].agg_capacity = 0; x.states[state].agg_overflow = false;
                        x.states[state].phase = 70;
                    } else {
                        x.states[state].store = store(); if failure.status != 0 { return failure.status; }
                        x.states[state].phase = 10;
                    }
                }
            } else {
                x.states[state].store = store(); if failure.status != 0 { return failure.status; }
                x.states[state].phase = 10;
            }
        }
        if x.states[state].phase == 60 {
            let scan_id = unwrap_direct_scan(inv,node.left);
            var handled = false;
            if scan_id >= 0 && n_agg > 0 && n_agg <= 8 {
                var all_count_star = plan.nodes[scan_id].required.count == 0;
                for i in n_agg {
                    let agg = plan.aggregates[plan.ids[group.aggregates.start + i]];
                    if agg.kind != gs_aggregate::COUNT_STAR || agg.filter >= 0 { all_count_star = false; break; }
                }
                if all_count_star {
                    handled = true;
                    let slot_base = x.states[state].agg_base;
                    loop {
                        let pulled = pull_scan_batch(inv,scan_id,Demand { rows: 65536 });
                        if pulled.diagnostic.status != 0 { return pulled.diagnostic.status; }
                        if pulled.done { break; }
                        let add_n: u64 = if pulled.empty_count != 0 { pulled.empty_count } else { 1 };
                        for i in n_agg {
                            let added = gs_aggregate::add_count_batch(x.agg_states[slot_base + i],add_n);
                            if added != 0 { return fail(added); }
                        }
                    }
                } else if is_bigint_only(plan.nodes[scan_id].required) {
                    let scan_req = plan.nodes[scan_id].required;
                    var a_mode: u8[8] = [0;8]; var a_c0: i64[8] = [0;8]; var a_c1: i64[8] = [0;8];
                    var fast_ok = true;
                    for i in n_agg {
                        let agg = plan.aggregates[plan.ids[group.aggregates.start + i]];
                        if agg.filter >= 0 { fast_ok = false; break; }
                        if agg.kind == gs_aggregate::COUNT_STAR { a_mode[i] = 0; }
                        else {
                            if plan.expressions[agg.argument].descriptor.tag != gs_value::BIGINT { fast_ok = false; break; }
                            let dc = direct_column_index(agg.argument,scan_req);
                            if dc >= 0 { a_mode[i] = 1; a_c0[i] = dc; }
                            else {
                                let m0, m1 = mul_columns_index(agg.argument,scan_req);
                                if m0 >= 0 && m1 >= 0 { a_mode[i] = 2; a_c0[i] = m0; a_c1[i] = m1; }
                                else { fast_ok = false; break; }
                            }
                        }
                    }
                    if fast_ok {
                        handled = true;
                        let scan_st = base + scan_id; let slot_base = x.states[state].agg_base;
                        loop {
                            let pulled = pull_scan_batch(inv,scan_id,Demand { rows: 128, columnar: true });
                            if pulled.diagnostic.status != 0 { return pulled.diagnostic.status; }
                            if pulled.done { break; }
                            if pulled.batch_rows > 0 {
                                let view = gs_slab::view(p,b,x.states[scan_st].output);
                                if view.status != 0 { return fail(view.status); }
                                let buf = view.bytes; let stride = pulled.batch_stride;
                                let nbase = pulled.batch_cols * stride * 8; let n = pulled.batch_rows;
                                if !gs_work::spend(meter,context,(n * n_agg) as u64,Poll) { return fail(meter.status); }
                                for i in n_agg {
                                    let st .= x.agg_states[slot_base + i];
                                    if a_mode[i] == 0 {
                                        let added = gs_aggregate::add_count_batch(st,n as u64);
                                        if added != 0 { return fail(added); }
                                    } else if a_mode[i] == 1 {
                                        let c0 = a_c0[i]; let vb = c0 * stride * 8; let nb = nbase + c0 * stride;
                                        for r in n {
                                            if buf[nb + r] != 0 {
                                                let added = gs_aggregate::add_bigint_fast(st,gs_page::read_u64(buf,vb + r * 8) as! i64);
                                                if added != 0 { return fail(added); }
                                            }
                                        }
                                    } else {
                                        let c0 = a_c0[i]; let c1 = a_c1[i];
                                        let vb0 = c0 * stride * 8; let nb0 = nbase + c0 * stride;
                                        let vb1 = c1 * stride * 8; let nb1 = nbase + c1 * stride;
                                        for r in n {
                                            if buf[nb0 + r] != 0 && buf[nb1 + r] != 0 {
                                                let prod = goossql::bigint_mul(
                                                    gs_page::read_u64(buf,vb0 + r * 8) as! i64,
                                                    gs_page::read_u64(buf,vb1 + r * 8) as! i64);
                                                if prod.status != 0 { return fail(prod.status); }
                                                let added = gs_aggregate::add_bigint_fast(st,prod.value);
                                                if added != 0 { return fail(added); }
                                            }
                                        }
                                    }
                                }
                            } else {
                                let acc = accumulate_streaming(state,group,0,scan_st);
                                if acc != 0 { return acc; }
                            }
                        }
                    }
                }
            }
            if !handled {
                loop {
                    let produced = advance(inv,node.left,depth + 1);
                    if produced > 1 { return produced; } if produced == 1 { break; }
                    let acc = accumulate_streaming(state,group,0,base + node.left);
                    if acc != 0 { return acc; }
                }
            }
            x.states[state].phase = 61;
        }
        if x.states[state].phase == 61 {
            if x.states[state].emitted != 0 { x.states[state].done = true; return 1; }
            clear_cells(x,state);
            let slot_base = x.states[state].agg_base;
            let storage = gs_aggregate::Storage {};
            for i in output_fields.count {
                let id = plan.ids[output_fields.start + i];
                for index in n_agg {
                    let aggregate = plan.aggregates[plan.ids[group.aggregates.start + index]];
                    if aggregate.output == id {
                        let finished = gs_aggregate::finish_metered(x.agg_states[slot_base + index],storage,meter,context,Poll);
                        if finished.status != 0 { return fail(finished.status); }
                        let copied = put(b,p,x,state,i,finished.value,meter,context,Poll); if copied != 0 { return fail(copied); }
                    }
                }
            }
            x.states[state].emitted += 1;
            return fail(encode(b,p,x,state,output_fields.count,meter,context,Poll));
        }
        if x.states[state].phase == 70 {
            let group_bytes = 64 + n_agg * 128;
            let max_groups = x.options.memory_bytes / group_bytes;
            let scratch = x.states[state].cells.start;
            let int1 = x.states[state].agg_int1;
            let scan_id = if int1 && n_agg <= 8 && x.types[ts].tag == gs_value::BIGINT { unwrap_direct_scan(inv,node.left) } else { -1 };
            var col_fast = false;
            var key_col: i64 = -1; var key_mod: i64 = 0; var key_is_mod = false;
            var a_mode: u8[8] = [0;8]; var a_col: i64[8] = [0;8];
            if scan_id >= 0 && is_bigint_only(plan.nodes[scan_id].required) {
                let scan_req = plan.nodes[scan_id].required;
                let kexpr = plan.ids[group.keys.start];
                key_col = direct_column_index(kexpr,scan_req);
                if key_col < 0 {
                    let mc, mv, mok = mod_const_index(kexpr,scan_req);
                    if mok { key_col = mc; key_mod = mv; key_is_mod = true; }
                }
                if key_col >= 0 {
                    col_fast = true;
                    for i in n_agg {
                        let agg = plan.aggregates[plan.ids[group.aggregates.start + i]];
                        if agg.filter >= 0 { col_fast = false; break; }
                        if agg.kind == gs_aggregate::COUNT_STAR { a_mode[i] = 0; }
                        else {
                            if plan.expressions[agg.argument].descriptor.tag != gs_value::BIGINT { col_fast = false; break; }
                            let dc = direct_column_index(agg.argument,scan_req);
                            if dc < 0 { col_fast = false; break; }
                            a_mode[i] = 1; a_col[i] = dc;
                        }
                    }
                }
            }
            if col_fast {
                let scan_st = base + scan_id;
                var kbuf: u8[32] = [0;32]; var kvals: i64[1] = [0]; var kpres: u8[1] = [0];
                loop {
                    let pulled = pull_scan_batch(inv,scan_id,Demand { rows: 128, columnar: true });
                    if pulled.diagnostic.status != 0 { return pulled.diagnostic.status; }
                    if pulled.done { break; }
                    if pulled.batch_rows > 0 {
                        let view = gs_slab::view(p,b,x.states[scan_st].output);
                        if view.status != 0 { return fail(view.status); }
                        let buf = view.bytes; let stride = pulled.batch_stride;
                        let nbase = pulled.batch_cols * stride * 8; let n = pulled.batch_rows;
                        let kvb = key_col * stride * 8; let knb = nbase + key_col * stride;
                        var wrem = (n * (1 + n_agg)) as u64;
                        while wrem > 0 {
                            let wc = if wrem > 1024 { 1024 as u64 } else { wrem };
                            if !gs_work::spend(meter,context,wc,Poll) { return fail(meter.status); }
                            wrem -= wc;
                        }
                        for r in n {
                            let k_present = buf[knb + r] != 0;
                            var kv: i64 = 0;
                            if k_present {
                                let raw_k = gs_page::read_u64(buf,kvb + r * 8) as! i64;
                                if key_is_mod {
                                    let rem = goossql::bigint_rem(raw_k,key_mod);
                                    if rem.status != 0 { return fail(rem.status); }
                                    kv = rem.value;
                                } else { kv = raw_k; }
                            }
                            var group_id: i64 = -1;
                            if x.states[state].hash.runtime != 0 {
                                let found = gs_query_join::find_int1(hashes,x.states[state].hash,kv,!k_present,meter,context,Poll);
                                if found.status != 0 { return fail(found.status); }
                                if !found.end { group_id = found.ordinal as i64; }
                            }
                            if group_id < 0 && !x.states[state].agg_overflow {
                                let groups = x.states[state].agg_groups;
                                if groups >= max_groups {
                                    x.states[state].agg_overflow = true;
                                } else {
                                    if groups == x.states[state].agg_capacity {
                                        let next_cap = if x.states[state].agg_capacity == 0 { min(16 as i64,max_groups) } else { min(x.states[state].agg_capacity * 2,max_groups) };
                                        var buckets: i64 = 1; while buckets < next_cap * 2 { buckets *= 2; }
                                        let fresh = gs_query_join::open(b,hashes,x.owner,x.identity.runtime,x.identity.invocation,next_cap,buckets,
                                            x.options.hash_key0,x.options.hash_key1,gs_equivalence::GROUPING,meter,context,Poll);
                                        if fresh.status != 0 {
                                            if hash_fallback(fresh) { x.states[state].agg_overflow = true; }
                                            else { return hash_failure(fresh); }
                                        } else {
                                            if x.states[state].hash.runtime != 0 {
                                                let copied = gs_query_join::rehash(hashes,x.states[state].hash,fresh.handle,meter,context,Poll);
                                                if copied != 0 { let _ = gs_query_join::close(b,hashes,fresh.handle); return fail(copied); }
                                                let closed = gs_query_join::close(b,hashes,x.states[state].hash);
                                                if closed != 0 { let _ = gs_query_join::close(b,hashes,fresh.handle); return fail(closed); }
                                            }
                                            x.states[state].hash = fresh.handle;
                                            x.states[state].agg_capacity = next_cap;
                                        }
                                    }
                                    if !x.states[state].agg_overflow && n_agg != 0 {
                                        let needed_states = x.agg_states.len + n_agg;
                                        if needed_states > gs_vector_pool::capacity(x.agg_states_vector) {
                                            let batch_target = max(needed_states, x.states[state].agg_base + x.states[state].agg_capacity * n_agg);
                                            let batch_charge = ((batch_target - x.agg_states.len) as u64 + 64) * 128;
                                            let want = if gs_memory::available(b,x.owner,gs_memory::QUERY) >= batch_charge { batch_target } else { needed_states };
                                            let state_charge = (n_agg as u64 + 64) * 128;
                                            if gs_memory::available(b,x.owner,gs_memory::QUERY) < state_charge {
                                                x.states[state].agg_overflow = true;
                                            } else {
                                                let reserved = reserve_values(x.agg_states_vector,x.agg_states,accounting.agg_states,b,want,meter,context,Poll);
                                                if reserved != 0 {
                                                    if reserved == LIMIT && meter.status == 0 { x.states[state].agg_overflow = true; }
                                                    else { return fail(reserved); }
                                                }
                                            }
                                        }
                                        if !x.states[state].agg_overflow {
                                            for i in n_agg {
                                                let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]];
                                                let initialized = gs_aggregate::initialize(aggregate.kind,x.types[ts + n_keys + i * 2 + 1]);
                                                if initialized.status != 0 { return fail(initialized.status); }
                                                commit_value(x.agg_states_vector,x.agg_states,initialized.state);
                                            }
                                        }
                                    }
                                    if !x.states[state].agg_overflow {
                                        kvals[0] = kv; kpres[0] = if k_present { 1 } else { 0 };
                                        let klen = encode_bigint_row(kbuf,kvals,kpres,1);
                                        let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                            kbuf[..klen],x.types[ts..ts + 1],x.options.temp_parent,meter,context,io,Poll));
                                        if saved != 0 { return saved; }
                                        let inserted = gs_query_join::insert_int1(hashes,x.states[state].hash,kv,!k_present,groups as u64,meter,context,Poll);
                                        if inserted != 0 { return fail(inserted); }
                                        group_id = groups;
                                        x.states[state].agg_groups = groups + 1;
                                    }
                                }
                            }
                            if group_id >= 0 {
                                let slot_base = x.states[state].agg_base + group_id * n_agg;
                                for i in n_agg {
                                    if a_mode[i] == 0 {
                                        let added = gs_aggregate::add_count_batch(x.agg_states[slot_base + i],1);
                                        if added != 0 { return fail(added); }
                                    } else {
                                        let ac = a_col[i];
                                        if buf[nbase + ac * stride + r] != 0 {
                                            let av = gs_page::read_u64(buf,(ac * stride + r) * 8) as! i64;
                                            let added = gs_aggregate::add_bigint_fast(x.agg_states[slot_base + i],av);
                                            if added != 0 { return fail(added); }
                                        }
                                    }
                                }
                            } else {
                                if x.states[state].auxiliary.runtime == 0 {
                                    x.states[state].auxiliary = store(); if failure.status != 0 { return failure.status; }
                                }
                                clear_cells(x,state);
                                var ready = put(b,p,x,state,0,gs_value::Value { descriptor: x.types[ts], is_null: !k_present, integer: kv },meter,context,Poll);
                                if ready != 0 { return fail(ready); }
                                for i in n_agg {
                                    let column = 1 + i * 2;
                                    ready = put(b,p,x,state,column,gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false, integer: 1 },meter,context,Poll);
                                    if ready != 0 { return fail(ready); }
                                    if a_mode[i] == 0 {
                                        ready = put(b,p,x,state,column + 1,gs_value::Value { descriptor: x.types[ts + column + 1] },meter,context,Poll);
                                    } else {
                                        let ac = a_col[i]; let ap = buf[nbase + ac * stride + r] != 0;
                                        let av = if ap { gs_page::read_u64(buf,(ac * stride + r) * 8) as! i64 } else { 0 };
                                        ready = put(b,p,x,state,column + 1,gs_value::Value { descriptor: x.types[ts + column + 1], is_null: !ap, integer: av },meter,context,Poll);
                                    }
                                    if ready != 0 { return fail(ready); }
                                }
                                let saved = append(x.states[state].auxiliary,state,columns); if saved != 0 { return saved; }
                            }
                        }
                    } else {
                        let evaluated = eval_value(plan.ids[group.keys.start],scan_st);
                        if evaluated.status != 0 { return evaluated.status; }
                        let key_val = evaluated.value;
                        var group_id: i64 = -1;
                        if x.states[state].hash.runtime != 0 {
                            let found = gs_query_join::find_int1(hashes,x.states[state].hash,key_val.integer,key_val.is_null,meter,context,Poll);
                            if found.status != 0 { return fail(found.status); }
                            if !found.end { group_id = found.ordinal as i64; }
                        }
                        if group_id < 0 && !x.states[state].agg_overflow {
                            let groups = x.states[state].agg_groups;
                            if groups >= max_groups { x.states[state].agg_overflow = true; }
                            else {
                                if groups == x.states[state].agg_capacity {
                                    let next_cap = if x.states[state].agg_capacity == 0 { min(16 as i64,max_groups) } else { min(x.states[state].agg_capacity * 2,max_groups) };
                                    var buckets: i64 = 1; while buckets < next_cap * 2 { buckets *= 2; }
                                    let fresh = gs_query_join::open(b,hashes,x.owner,x.identity.runtime,x.identity.invocation,next_cap,buckets,
                                        x.options.hash_key0,x.options.hash_key1,gs_equivalence::GROUPING,meter,context,Poll);
                                    if fresh.status != 0 {
                                        if hash_fallback(fresh) { x.states[state].agg_overflow = true; } else { return hash_failure(fresh); }
                                    } else {
                                        if x.states[state].hash.runtime != 0 {
                                            let copied = gs_query_join::rehash(hashes,x.states[state].hash,fresh.handle,meter,context,Poll);
                                            if copied != 0 { let _ = gs_query_join::close(b,hashes,fresh.handle); return fail(copied); }
                                            let closed = gs_query_join::close(b,hashes,x.states[state].hash);
                                            if closed != 0 { let _ = gs_query_join::close(b,hashes,fresh.handle); return fail(closed); }
                                        }
                                        x.states[state].hash = fresh.handle; x.states[state].agg_capacity = next_cap;
                                    }
                                }
                                if !x.states[state].agg_overflow && n_agg != 0 {
                                    let needed_states = x.agg_states.len + n_agg;
                                    if gs_memory::available(b,x.owner,gs_memory::QUERY) < (n_agg as u64 + 64) * 128 { x.states[state].agg_overflow = true; }
                                    else {
                                        let reserved = reserve_values(x.agg_states_vector,x.agg_states,accounting.agg_states,b,needed_states,meter,context,Poll);
                                        if reserved != 0 {
                                            if reserved == LIMIT && meter.status == 0 { x.states[state].agg_overflow = true; } else { return fail(reserved); }
                                        } else {
                                            for i in n_agg {
                                                let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]];
                                                let initialized = gs_aggregate::initialize(aggregate.kind,x.types[ts + n_keys + i * 2 + 1]);
                                                if initialized.status != 0 { return fail(initialized.status); }
                                                commit_value(x.agg_states_vector,x.agg_states,initialized.state);
                                            }
                                        }
                                    }
                                }
                                if !x.states[state].agg_overflow {
                                    kvals[0] = key_val.integer; kpres[0] = if key_val.is_null { 0 } else { 1 };
                                    let klen = encode_bigint_row(kbuf,kvals,kpres,1);
                                    let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                        kbuf[..klen],x.types[ts..ts + 1],x.options.temp_parent,meter,context,io,Poll));
                                    if saved != 0 { return saved; }
                                    let inserted = gs_query_join::insert_int1(hashes,x.states[state].hash,key_val.integer,key_val.is_null,groups as u64,meter,context,Poll);
                                    if inserted != 0 { return fail(inserted); }
                                    group_id = groups; x.states[state].agg_groups = groups + 1;
                                }
                            }
                        }
                        if group_id >= 0 {
                            let acc = accumulate_streaming(state,group,group_id,scan_st);
                            if acc != 0 { return acc; }
                        } else {
                            clear_cells(x,state);
                            let put_k = put(b,p,x,state,0,key_val,meter,context,Poll);
                            if put_k != 0 { return fail(put_k); }
                            if x.states[state].auxiliary.runtime == 0 { x.states[state].auxiliary = store(); if failure.status != 0 { return failure.status; } }
                            for i in n_agg {
                                let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]]; let column = n_keys + i * 2;
                                var ready = put(b,p,x,state,column,gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false, integer: 1 },meter,context,Poll);
                                if ready != 0 { return fail(ready); }
                                if aggregate.argument >= 0 { ready = expression_cell(state,column + 1,aggregate.argument,scan_st); }
                                else { ready = put(b,p,x,state,column + 1,gs_value::Value { descriptor: x.types[ts + column + 1] },meter,context,Poll); }
                                if ready != 0 { return fail(ready); }
                            }
                            let saved = append(x.states[state].auxiliary,state,columns); if saved != 0 { return saved; }
                        }
                    }
                }
            } else {
            var row_fast = false; var rk_col: i64 = -1;
            var ra_mode: u8[8] = [0;8]; var ra_col: i64[8] = [0;8];
            let c_req = physical_fields(plan,node.left,x.options.reference);
            if int1 && !x.options.reference && n_agg <= 8 && x.types[ts].tag == gs_value::BIGINT {
                rk_col = direct_column_index(plan.ids[group.keys.start],c_req);
                if rk_col >= 0 && plan.fields[plan.ids[c_req.start + rk_col]].descriptor.tag == gs_value::BIGINT {
                    row_fast = true;
                    for i in n_agg {
                        let agg = plan.aggregates[plan.ids[group.aggregates.start + i]];
                        if agg.filter >= 0 { row_fast = false; break; }
                        if agg.kind == gs_aggregate::COUNT_STAR { ra_mode[i] = 0; }
                        else {
                            if plan.expressions[agg.argument].descriptor.tag != gs_value::BIGINT { row_fast = false; break; }
                            let dc = direct_column_index(agg.argument,c_req);
                            if dc < 0 || plan.fields[plan.ids[c_req.start + dc]].descriptor.tag != gs_value::BIGINT { row_fast = false; break; }
                            ra_mode[i] = 1; ra_col[i] = dc;
                        }
                    }
                }
            }
            let r_dir = gs_query_order::fast_directory(c_req.count);
            var j_map: i64[8] = [0;8];
            let j_id = if row_fast { unwrap_direct_join(inv,node.left,j_map) } else { -1 };
            loop {
                let produced = advance(inv,node.left,depth + 1);
                if produced > 1 { return produced; } if produced == 1 { break; }
                var group_id: i64 = -1;
                var key_val = gs_value::Value {};
                if row_fast {
                    let crow = bytes(b,p,x,base + node.left); if crow.status != 0 { return fail(crow.status); }
                    let kv, kok = decode_bigint_fast(crow.bytes,r_dir,rk_col);
                    key_val = gs_value::Value { descriptor: x.types[ts], is_null: !kok, integer: kv };
                    if x.states[state].hash.runtime != 0 {
                        let found = gs_query_join::find_int1(hashes,x.states[state].hash,kv,!kok,meter,context,Poll);
                        if found.status != 0 { return fail(found.status); }
                        if !found.end { group_id = found.ordinal as i64; }
                    }
                } else if int1 {
                    let evaluated = eval_value(plan.ids[group.keys.start],base + node.left);
                    if evaluated.status != 0 { return evaluated.status; }
                    key_val = evaluated.value;
                    if x.states[state].hash.runtime != 0 {
                        let found = gs_query_join::find_int1(hashes,x.states[state].hash,key_val.integer,key_val.is_null,meter,context,Poll);
                        if found.status != 0 { return fail(found.status); }
                        if !found.end { group_id = found.ordinal as i64; }
                    }
                } else {
                    clear_cells(x,state);
                    for i in n_keys {
                        let ready = expression_cell(state,i,plan.ids[group.keys.start + i],base + node.left);
                        if ready != 0 { return ready; }
                    }
                    let encoded = encode(b,p,x,state,n_keys,meter,context,Poll);
                    if encoded != 0 { return fail(encoded); }
                    if x.states[state].hash.runtime != 0 {
                        let key_row = bytes(b,p,x,state); if key_row.status != 0 { return fail(key_row.status); }
                        var cursor = gs_query_join::begin(hashes,x.states[state].hash,key_row.bytes,x.types[ts..ts + n_keys],
                            x.indices[is..is + n_keys],x.values[scratch..scratch + n_keys],meter,context,Poll);
                        if cursor.status != 0 { return fail(cursor.status); }
                        let found = gs_query_join::next(b,p,run,rows,hashes,x.states[state].hash,x.states[state].store,cursor,
                            key_row.bytes,x.types[ts..ts + n_keys],x.types[ts..ts + n_keys],x.indices[is..is + n_keys],
                            x.indices[is..is + n_keys],meter,context,io,Poll);
                        if found.status != 0 {
                            failure = retain(failure,Diagnostic { status: found.status, native_status: found.native_status, error: found.error });
                            return found.status;
                        }
                        if !found.end { group_id = found.ordinal as i64; }
                    }
                }
                if group_id < 0 && !x.states[state].agg_overflow {
                    let groups = x.states[state].agg_groups;
                    if groups >= max_groups {
                        x.states[state].agg_overflow = true;
                    } else {
                        if groups == x.states[state].agg_capacity {
                            let next_cap = if x.states[state].agg_capacity == 0 { min(16 as i64,max_groups) } else { min(x.states[state].agg_capacity * 2,max_groups) };
                            var buckets: i64 = 1; while buckets < next_cap * 2 { buckets *= 2; }
                            let fresh = gs_query_join::open(b,hashes,x.owner,x.identity.runtime,x.identity.invocation,next_cap,buckets,
                                x.options.hash_key0,x.options.hash_key1,gs_equivalence::GROUPING,meter,context,Poll);
                            if fresh.status != 0 {
                                if hash_fallback(fresh) { x.states[state].agg_overflow = true; }
                                else { return hash_failure(fresh); }
                            } else {
                                if x.states[state].hash.runtime != 0 {
                                    let copied = gs_query_join::rehash(hashes,x.states[state].hash,fresh.handle,meter,context,Poll);
                                    if copied != 0 {
                                        let _ = gs_query_join::close(b,hashes,fresh.handle);
                                        return fail(copied);
                                    }
                                    let closed = gs_query_join::close(b,hashes,x.states[state].hash);
                                    if closed != 0 {
                                        let _ = gs_query_join::close(b,hashes,fresh.handle);
                                        return fail(closed);
                                    }
                                }
                                x.states[state].hash = fresh.handle;
                                x.states[state].agg_capacity = next_cap;
                            }
                        }
                        if !x.states[state].agg_overflow && n_agg != 0 {
                            let needed_states = x.agg_states.len + n_agg;
                            if needed_states > gs_vector_pool::capacity(x.agg_states_vector) {
                                let batch_target = max(needed_states, x.states[state].agg_base + x.states[state].agg_capacity * n_agg);
                                let batch_charge = ((batch_target - x.agg_states.len) as u64 + 64) * 128;
                                let want = if gs_memory::available(b,x.owner,gs_memory::QUERY) >= batch_charge { batch_target } else { needed_states };
                                let state_charge = (n_agg as u64 + 64) * 128;
                                if gs_memory::available(b,x.owner,gs_memory::QUERY) < state_charge {
                                    x.states[state].agg_overflow = true;
                                } else {
                                    let reserved = reserve_values(x.agg_states_vector,x.agg_states,accounting.agg_states,b,want,meter,context,Poll);
                                    if reserved != 0 {
                                        if reserved == LIMIT && meter.status == 0 { x.states[state].agg_overflow = true; }
                                        else { return fail(reserved); }
                                    }
                                }
                            }
                            if !x.states[state].agg_overflow {
                                for i in n_agg {
                                    let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]];
                                    let initialized = gs_aggregate::initialize(aggregate.kind,x.types[ts + n_keys + i * 2 + 1]);
                                    if initialized.status != 0 { return fail(initialized.status); }
                                    commit_value(x.agg_states_vector,x.agg_states,initialized.state);
                                }
                            }
                        }
                        if !x.states[state].agg_overflow {
                            if int1 {
                                clear_cells(x,state);
                                let put_k = put(b,p,x,state,0,key_val,meter,context,Poll);
                                if put_k != 0 { return fail(put_k); }
                                let enc_k = encode(b,p,x,state,1,meter,context,Poll);
                                if enc_k != 0 { return fail(enc_k); }
                                let key_row = bytes(b,p,x,state); if key_row.status != 0 { return fail(key_row.status); }
                                let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,key_row.bytes,
                                    x.types[ts..ts + 1],x.options.temp_parent,meter,context,io,Poll));
                                if saved != 0 { return saved; }
                                let inserted = gs_query_join::insert_int1(hashes,x.states[state].hash,key_val.integer,key_val.is_null,groups as u64,meter,context,Poll);
                                if inserted != 0 { return fail(inserted); }
                            } else {
                                let key_row = bytes(b,p,x,state); if key_row.status != 0 { return fail(key_row.status); }
                                let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,key_row.bytes,
                                    x.types[ts..ts + n_keys],x.options.temp_parent,meter,context,io,Poll));
                                if saved != 0 { return saved; }
                                let inserted = gs_query_join::insert(hashes,x.states[state].hash,key_row.bytes,groups as u64,
                                    x.types[ts..ts + n_keys],x.indices[is..is + n_keys],x.values[scratch..scratch + n_keys],meter,context,Poll);
                                if inserted != 0 { return fail(inserted); }
                            }
                            group_id = groups;
                            x.states[state].agg_groups = groups + 1;
                        }
                    }
                }
                if group_id >= 0 {
                    if row_fast {
                        let crow = bytes(b,p,x,base + node.left); if crow.status != 0 { return fail(crow.status); }
                        let slot_base = x.states[state].agg_base + group_id * n_agg;
                        for i in n_agg {
                            if ra_mode[i] == 0 {
                                let added = gs_aggregate::add_count_batch(x.agg_states[slot_base + i],1);
                                if added != 0 { return fail(added); }
                            } else {
                                let av, aok = decode_bigint_fast(crow.bytes,r_dir,ra_col[i]);
                                if aok {
                                    let added = gs_aggregate::add_bigint_fast(x.agg_states[slot_base + i],av);
                                    if added != 0 { return fail(added); }
                                }
                            }
                        }
                        if !gs_work::spend(meter,context,(1 + n_agg) as u64,Poll) { return fail(meter.status); }
                    } else {
                        let acc = accumulate_streaming(state,group,group_id,base + node.left);
                        if acc != 0 { return acc; }
                    }
                } else {
                    if int1 {
                        clear_cells(x,state);
                        let put_k = put(b,p,x,state,0,key_val,meter,context,Poll);
                        if put_k != 0 { return fail(put_k); }
                    }
                    if x.states[state].auxiliary.runtime == 0 {
                        x.states[state].auxiliary = store(); if failure.status != 0 { return failure.status; }
                    }
                    for i in n_agg {
                        let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]]; let column = n_keys + i * 2;
                        var contributes = true;
                        if aggregate.filter >= 0 {
                            let filter = eval_value(aggregate.filter,base + node.left); if filter.status != 0 { return filter.status; }
                            contributes = !filter.value.is_null && filter.value.integer == 1;
                        }
                        var ready = put(b,p,x,state,column,gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false,
                            integer: if contributes { 1 } else { 0 } },meter,context,Poll);
                        if ready != 0 { return fail(ready); }
                        if contributes && aggregate.argument >= 0 { ready = expression_cell(state,column + 1,aggregate.argument,base + node.left); }
                        else { ready = put(b,p,x,state,column + 1,gs_value::Value { descriptor: x.types[ts + column + 1] },meter,context,Poll); }
                        if ready != 0 { return fail(ready); }
                    }
                    let saved = append(x.states[state].auxiliary,state,columns); if saved != 0 { return saved; }
                }
                if j_id >= 0 && row_fast {
                    let j_st = base + j_id;
                    if x.states[j_st].phase == 2 && x.states[j_st].hash.runtime != 0 &&
                       x.states[j_st].join_int1 && x.states[j_st].batch_scan >= 0 && x.states[j_st].batch_rows > 0 {
                        let ps = x.states[j_st].batch_scan; let p_st = base + ps;
                        let j_is = x.states[j_st].indices.start; let lcol = x.indices[j_is];
                        let rdir = gs_query_order::fast_directory(physical_fields(plan,plan.nodes[j_id].right,false).count);
                        let ldir = gs_query_order::fast_directory(physical_fields(plan,plan.nodes[j_id].left,false).count);
                        let km = j_map[rk_col];
                        var kbuf: u8[32] = [0;32]; var kvals: i64[1] = [0]; var kpres: u8[1] = [0];
                        var avals: i64[8] = [0;8]; var apres: u8[8] = [0;8];
                        fn ingest_join_agg(kv: i64, k_present: bool) -> i32 {
                            var gid: i64 = -1;
                            if x.states[state].hash.runtime != 0 {
                                let found = gs_query_join::find_int1(hashes,x.states[state].hash,kv,!k_present,meter,context,Poll);
                                if found.status != 0 { return fail(found.status); }
                                if !found.end { gid = found.ordinal as i64; }
                            }
                            if gid < 0 && !x.states[state].agg_overflow {
                                let groups = x.states[state].agg_groups;
                                if groups >= max_groups { x.states[state].agg_overflow = true; }
                                else {
                                    if groups == x.states[state].agg_capacity {
                                        let next_cap = if x.states[state].agg_capacity == 0 { min(16 as i64,max_groups) } else { min(x.states[state].agg_capacity * 2,max_groups) };
                                        var buckets: i64 = 1; while buckets < next_cap * 2 { buckets *= 2; }
                                        let fresh = gs_query_join::open(b,hashes,x.owner,x.identity.runtime,x.identity.invocation,next_cap,buckets,
                                            x.options.hash_key0,x.options.hash_key1,gs_equivalence::GROUPING,meter,context,Poll);
                                        if fresh.status != 0 {
                                            if hash_fallback(fresh) { x.states[state].agg_overflow = true; } else { return hash_failure(fresh); }
                                        } else {
                                            if x.states[state].hash.runtime != 0 {
                                                let copied = gs_query_join::rehash(hashes,x.states[state].hash,fresh.handle,meter,context,Poll);
                                                if copied != 0 { let _ = gs_query_join::close(b,hashes,fresh.handle); return fail(copied); }
                                                let closed = gs_query_join::close(b,hashes,x.states[state].hash);
                                                if closed != 0 { let _ = gs_query_join::close(b,hashes,fresh.handle); return fail(closed); }
                                            }
                                            x.states[state].hash = fresh.handle; x.states[state].agg_capacity = next_cap;
                                        }
                                    }
                                    if !x.states[state].agg_overflow && n_agg != 0 {
                                        let needed_states = x.agg_states.len + n_agg;
                                        if needed_states > gs_vector_pool::capacity(x.agg_states_vector) {
                                            let batch_target = max(needed_states, x.states[state].agg_base + x.states[state].agg_capacity * n_agg);
                                            let batch_charge = ((batch_target - x.agg_states.len) as u64 + 64) * 128;
                                            let want = if gs_memory::available(b,x.owner,gs_memory::QUERY) >= batch_charge { batch_target } else { needed_states };
                                            if gs_memory::available(b,x.owner,gs_memory::QUERY) < (n_agg as u64 + 64) * 128 { x.states[state].agg_overflow = true; }
                                            else {
                                                let reserved = reserve_values(x.agg_states_vector,x.agg_states,accounting.agg_states,b,want,meter,context,Poll);
                                                if reserved != 0 {
                                                    if reserved == LIMIT && meter.status == 0 { x.states[state].agg_overflow = true; } else { return fail(reserved); }
                                                }
                                            }
                                        }
                                        if !x.states[state].agg_overflow {
                                            for i in n_agg {
                                                let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]];
                                                let initialized = gs_aggregate::initialize(aggregate.kind,x.types[ts + n_keys + i * 2 + 1]);
                                                if initialized.status != 0 { return fail(initialized.status); }
                                                commit_value(x.agg_states_vector,x.agg_states,initialized.state);
                                            }
                                        }
                                    }
                                    if !x.states[state].agg_overflow {
                                        kvals[0] = kv; kpres[0] = if k_present { 1 } else { 0 };
                                        let klen = encode_bigint_row(kbuf,kvals,kpres,1);
                                        let sv = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                            kbuf[..klen],x.types[ts..ts + 1],x.options.temp_parent,meter,context,io,Poll));
                                        if sv != 0 { return sv; }
                                        let inserted = gs_query_join::insert_int1(hashes,x.states[state].hash,kv,!k_present,groups as u64,meter,context,Poll);
                                        if inserted != 0 { return fail(inserted); }
                                        gid = groups; x.states[state].agg_groups = groups + 1;
                                    }
                                }
                            }
                            if gid >= 0 {
                                let slot_base = x.states[state].agg_base + gid * n_agg;
                                for i in n_agg {
                                    if ra_mode[i] == 0 {
                                        let added = gs_aggregate::add_count_batch(x.agg_states[slot_base + i],1);
                                        if added != 0 { return fail(added); }
                                    } else if apres[i] != 0 {
                                        let added = gs_aggregate::add_bigint_fast(x.agg_states[slot_base + i],avals[i]);
                                        if added != 0 { return fail(added); }
                                    }
                                }
                                return 0;
                            }
                            if x.states[state].auxiliary.runtime == 0 {
                                x.states[state].auxiliary = store(); if failure.status != 0 { return failure.status; }
                            }
                            clear_cells(x,state);
                            var ready = put(b,p,x,state,0,gs_value::Value { descriptor: x.types[ts], is_null: !k_present, integer: kv },meter,context,Poll);
                            if ready != 0 { return fail(ready); }
                            for i in n_agg {
                                let column = 1 + i * 2;
                                ready = put(b,p,x,state,column,gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false, integer: 1 },meter,context,Poll);
                                if ready != 0 { return fail(ready); }
                                if ra_mode[i] == 0 {
                                    ready = put(b,p,x,state,column + 1,gs_value::Value { descriptor: x.types[ts + column + 1] },meter,context,Poll);
                                } else {
                                    ready = put(b,p,x,state,column + 1,gs_value::Value { descriptor: x.types[ts + column + 1], is_null: apres[i] == 0, integer: avals[i] },meter,context,Poll);
                                }
                                if ready != 0 { return fail(ready); }
                            }
                            return append(x.states[state].auxiliary,state,columns);
                        }
                        let jrcol = x.indices[j_is + x.states[j_st].indices.count];
                        let jicol = x.states[j_st].join_inline_col as i64;
                        var jneed_read = false;
                        if km < 0 { let rc = -1 - km; if rc != jrcol && rc != jicol { jneed_read = true; } }
                        for i in n_agg {
                            if ra_mode[i] != 0 {
                                let am = j_map[ra_col[i]];
                                if am < 0 { let rc = -1 - am; if rc != jrcol && rc != jicol { jneed_read = true; } }
                            }
                        }
                        // 1) Drain current probe row + remaining rows of previous batch.
                        {
                            let pview = gs_slab::view(p,b,x.states[j_st].previous);
                            if pview.status != 0 { return fail(pview.status); }
                            let pbuf = pview.bytes; let stride = x.states[j_st].batch_stride;
                            let bcols = x.states[j_st].batch_cols; let nbase = bcols * stride * 8;
                            let r_cur = x.states[j_st].batch_pos - 1;
                            let pkp0 = pbuf[nbase + lcol * stride + r_cur] != 0;
                            let pkv0 = if pkp0 { gs_page::read_u64(pbuf,(lcol * stride + r_cur) * 8) as! i64 } else { 0 };
                            loop {
                                let cand = gs_query_join::next_int1(hashes,x.states[j_st].hash,x.states[j_st].probe,meter,context,Poll);
                                if cand.status != 0 { return fail(cand.status); }
                                if cand.end { break; }
                                var kv: i64 = 0; var kok = false;
                                if !jneed_read {
                                    if km >= 0 {
                                        kok = pbuf[nbase + km * stride + r_cur] != 0;
                                        kv = if kok { gs_page::read_u64(pbuf,(km * stride + r_cur) * 8) as! i64 } else { 0 };
                                    } else {
                                        let rc = -1 - km;
                                        if rc == jrcol { kv = pkv0; kok = pkp0; }
                                        else { kv = cand.val; kok = !cand.val_null; }
                                    }
                                    for i in n_agg {
                                        if ra_mode[i] != 0 {
                                            let am = j_map[ra_col[i]];
                                            if am >= 0 {
                                                apres[i] = pbuf[nbase + am * stride + r_cur];
                                                avals[i] = if apres[i] != 0 { gs_page::read_u64(pbuf,(am * stride + r_cur) * 8) as! i64 } else { 0 };
                                            } else {
                                                let rc = -1 - am;
                                                if rc == jrcol { avals[i] = pkv0; apres[i] = if pkp0 { 1 } else { 0 }; }
                                                else { avals[i] = cand.val; apres[i] = if cand.val_null { 0 } else { 1 }; }
                                            }
                                        }
                                    }
                                } else {
                                    let inner = read(x.states[j_st].store,cand.ordinal); if inner.status != 0 { return inner.status; }
                                    if km >= 0 {
                                        kok = pbuf[nbase + km * stride + r_cur] != 0;
                                        kv = if kok { gs_page::read_u64(pbuf,(km * stride + r_cur) * 8) as! i64 } else { 0 };
                                    } else { let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - km); kv = rv; kok = rok; }
                                    for i in n_agg {
                                        if ra_mode[i] != 0 {
                                            let am = j_map[ra_col[i]];
                                            if am >= 0 {
                                                apres[i] = pbuf[nbase + am * stride + r_cur];
                                                avals[i] = if apres[i] != 0 { gs_page::read_u64(pbuf,(am * stride + r_cur) * 8) as! i64 } else { 0 };
                                            } else {
                                                let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - am);
                                                avals[i] = rv; apres[i] = if rok { 1 } else { 0 };
                                            }
                                        }
                                    }
                                }
                                let st_add = ingest_join_agg(kv,kok); if st_add != 0 { return st_add; }
                            }
                            let vb = lcol * stride * 8; let nb = nbase + lcol * stride;
                            for r in x.states[j_st].batch_pos..x.states[j_st].batch_rows {
                                let kp = pbuf[nb + r] != 0;
                                let pkv = if kp { gs_page::read_u64(pbuf,vb + r * 8) as! i64 } else { 0 };
                                var pr = gs_query_join::begin_int1(hashes,x.states[j_st].hash,pkv,!kp,meter,context,Poll);
                                if pr.status != 0 { return fail(pr.status); }
                                while pr.next >= 0 {
                                    let cand = gs_query_join::next_int1(hashes,x.states[j_st].hash,pr,meter,context,Poll);
                                    if cand.status != 0 { return fail(cand.status); }
                                    if cand.end { break; }
                                    var kv: i64 = 0; var kok = false;
                                    if !jneed_read {
                                        if km >= 0 {
                                            kok = pbuf[nbase + km * stride + r] != 0;
                                            kv = if kok { gs_page::read_u64(pbuf,(km * stride + r) * 8) as! i64 } else { 0 };
                                        } else {
                                            let rc = -1 - km;
                                            if rc == jrcol { kv = pkv; kok = kp; }
                                            else { kv = cand.val; kok = !cand.val_null; }
                                        }
                                        for i in n_agg {
                                            if ra_mode[i] != 0 {
                                                let am = j_map[ra_col[i]];
                                                if am >= 0 {
                                                    apres[i] = pbuf[nbase + am * stride + r];
                                                    avals[i] = if apres[i] != 0 { gs_page::read_u64(pbuf,(am * stride + r) * 8) as! i64 } else { 0 };
                                                } else {
                                                    let rc = -1 - am;
                                                    if rc == jrcol { avals[i] = pkv; apres[i] = if kp { 1 } else { 0 }; }
                                                    else { avals[i] = cand.val; apres[i] = if cand.val_null { 0 } else { 1 }; }
                                                }
                                            }
                                        }
                                    } else {
                                        let inner = read(x.states[j_st].store,cand.ordinal); if inner.status != 0 { return inner.status; }
                                        if km >= 0 {
                                            kok = pbuf[nbase + km * stride + r] != 0;
                                            kv = if kok { gs_page::read_u64(pbuf,(km * stride + r) * 8) as! i64 } else { 0 };
                                        } else { let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - km); kv = rv; kok = rok; }
                                        for i in n_agg {
                                            if ra_mode[i] != 0 {
                                                let am = j_map[ra_col[i]];
                                                if am >= 0 {
                                                    apres[i] = pbuf[nbase + am * stride + r];
                                                    avals[i] = if apres[i] != 0 { gs_page::read_u64(pbuf,(am * stride + r) * 8) as! i64 } else { 0 };
                                                } else {
                                                    let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - am);
                                                    avals[i] = rv; apres[i] = if rok { 1 } else { 0 };
                                                }
                                            }
                                        }
                                    }
                                    let st_add = ingest_join_agg(kv,kok); if st_add != 0 { return st_add; }
                                }
                            }
                        }
                        // 2) Stream all remaining 128-row columnar probe batches straight into hash agg.
                        loop {
                            let pulled = pull_scan_batch(inv,ps,Demand { rows: 128, columnar: true });
                            if pulled.diagnostic.status != 0 { return pulled.diagnostic.status; }
                            if pulled.done { break; }
                            if pulled.batch_rows > 0 {
                                let view = gs_slab::view(p,b,x.states[p_st].output);
                                if view.status != 0 { return fail(view.status); }
                                let pbuf = view.bytes; let stride = pulled.batch_stride;
                                let nbase = pulled.batch_cols * stride * 8;
                                let vb = lcol * stride * 8; let nb = nbase + lcol * stride;
                                for r in pulled.batch_rows {
                                    let kp = pbuf[nb + r] != 0;
                                    let pkv = if kp { gs_page::read_u64(pbuf,vb + r * 8) as! i64 } else { 0 };
                                    var pr = gs_query_join::begin_int1(hashes,x.states[j_st].hash,pkv,!kp,meter,context,Poll);
                                    if pr.status != 0 { return fail(pr.status); }
                                    while pr.next >= 0 {
                                        let cand = gs_query_join::next_int1(hashes,x.states[j_st].hash,pr,meter,context,Poll);
                                        if cand.status != 0 { return fail(cand.status); }
                                        if cand.end { break; }
                                        var kv: i64 = 0; var kok = false;
                                        if !jneed_read {
                                            if km >= 0 {
                                                kok = pbuf[nbase + km * stride + r] != 0;
                                                kv = if kok { gs_page::read_u64(pbuf,(km * stride + r) * 8) as! i64 } else { 0 };
                                            } else {
                                                let rc = -1 - km;
                                                if rc == jrcol { kv = pkv; kok = kp; }
                                                else { kv = cand.val; kok = !cand.val_null; }
                                            }
                                            for i in n_agg {
                                                if ra_mode[i] != 0 {
                                                    let am = j_map[ra_col[i]];
                                                    if am >= 0 {
                                                        apres[i] = pbuf[nbase + am * stride + r];
                                                        avals[i] = if apres[i] != 0 { gs_page::read_u64(pbuf,(am * stride + r) * 8) as! i64 } else { 0 };
                                                    } else {
                                                        let rc = -1 - am;
                                                        if rc == jrcol { avals[i] = pkv; apres[i] = if kp { 1 } else { 0 }; }
                                                        else { avals[i] = cand.val; apres[i] = if cand.val_null { 0 } else { 1 }; }
                                                    }
                                                }
                                            }
                                        } else {
                                            let inner = read(x.states[j_st].store,cand.ordinal); if inner.status != 0 { return inner.status; }
                                            if km >= 0 {
                                                kok = pbuf[nbase + km * stride + r] != 0;
                                                kv = if kok { gs_page::read_u64(pbuf,(km * stride + r) * 8) as! i64 } else { 0 };
                                            } else { let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - km); kv = rv; kok = rok; }
                                            for i in n_agg {
                                                if ra_mode[i] != 0 {
                                                    let am = j_map[ra_col[i]];
                                                    if am >= 0 {
                                                        apres[i] = pbuf[nbase + am * stride + r];
                                                        avals[i] = if apres[i] != 0 { gs_page::read_u64(pbuf,(am * stride + r) * 8) as! i64 } else { 0 };
                                                    } else {
                                                        let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - am);
                                                        avals[i] = rv; apres[i] = if rok { 1 } else { 0 };
                                                    }
                                                }
                                            }
                                        }
                                        let st_add = ingest_join_agg(kv,kok); if st_add != 0 { return st_add; }
                                    }
                                }
                            } else {
                                let prow = bytes(b,p,x,p_st); if prow.status != 0 { return fail(prow.status); }
                                let pkv, pkok = decode_bigint_fast(prow.bytes,ldir,lcol);
                                var pr = gs_query_join::begin_int1(hashes,x.states[j_st].hash,pkv,!pkok,meter,context,Poll);
                                if pr.status != 0 { return fail(pr.status); }
                                while pr.next >= 0 {
                                    let cand = gs_query_join::next_int1(hashes,x.states[j_st].hash,pr,meter,context,Poll);
                                    if cand.status != 0 { return fail(cand.status); }
                                    if cand.end { break; }
                                    var kv: i64 = 0; var kok = false;
                                    if !jneed_read {
                                        if km >= 0 { let lv, lok = decode_bigint_fast(prow.bytes,ldir,km); kv = lv; kok = lok; }
                                        else {
                                            let rc = -1 - km;
                                            if rc == jrcol { kv = pkv; kok = pkok; }
                                            else { kv = cand.val; kok = !cand.val_null; }
                                        }
                                        for i in n_agg {
                                            if ra_mode[i] != 0 {
                                                let am = j_map[ra_col[i]];
                                                if am >= 0 {
                                                    let lv, lok = decode_bigint_fast(prow.bytes,ldir,am);
                                                    avals[i] = lv; apres[i] = if lok { 1 } else { 0 };
                                                } else {
                                                    let rc = -1 - am;
                                                    if rc == jrcol { avals[i] = pkv; apres[i] = if pkok { 1 } else { 0 }; }
                                                    else { avals[i] = cand.val; apres[i] = if cand.val_null { 0 } else { 1 }; }
                                                }
                                            }
                                        }
                                    } else {
                                        let inner = read(x.states[j_st].store,cand.ordinal); if inner.status != 0 { return inner.status; }
                                        if km >= 0 { let lv, lok = decode_bigint_fast(prow.bytes,ldir,km); kv = lv; kok = lok; }
                                        else { let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - km); kv = rv; kok = rok; }
                                        for i in n_agg {
                                            if ra_mode[i] != 0 {
                                                let am = j_map[ra_col[i]];
                                                if am >= 0 {
                                                    let lv, lok = decode_bigint_fast(prow.bytes,ldir,am);
                                                    avals[i] = lv; apres[i] = if lok { 1 } else { 0 };
                                                } else {
                                                    let rv, rok = decode_bigint_fast(inner.bytes,rdir,-1 - am);
                                                    avals[i] = rv; apres[i] = if rok { 1 } else { 0 };
                                                }
                                            }
                                        }
                                    }
                                    let st_add = ingest_join_agg(kv,kok); if st_add != 0 { return st_add; }
                                }
                            }
                        }
                        x.states[j_st].phase = 3; x.states[j_st].done = true;
                        break;
                    }
                }
            }
            }
            if x.states[state].hash.runtime != 0 {
                let closed = gs_query_join::close(b,hashes,x.states[state].hash);
                if closed != 0 { return fail(closed); }
            }
            x.states[state].row = 0;
            x.states[state].phase = 71;
        }
        if x.states[state].phase == 71 {
            if x.states[state].row < x.states[state].agg_groups as u64 {
                let gid = x.states[state].row as i64;
                let key_row = read(x.states[state].store,x.states[state].row); if key_row.status != 0 { return key_row.status; }
                let slot_base = x.states[state].agg_base + gid * n_agg;
                if !x.options.reference && is_bigint_only(output_fields) {
                    let directory = gs_query_order::fast_directory(n_keys);
                    var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8];
                    for i in output_fields.count {
                        let id = plan.ids[output_fields.start + i];
                        for key in group.key_fields.count {
                            if plan.ids[group.key_fields.start + key] == id {
                                let v, ok = decode_bigint_fast(key_row.bytes,directory,key);
                                vals[i] = v; pres[i] = if ok { 1 } else { 0 };
                            }
                        }
                        for index in n_agg {
                            let aggregate = plan.aggregates[plan.ids[group.aggregates.start + index]];
                            if aggregate.output == id {
                                let finished = gs_aggregate::finish_fast(x.agg_states[slot_base + index]);
                                if finished.status != 0 { return fail(finished.status); }
                                vals[i] = finished.value.integer; pres[i] = if finished.value.is_null { 0 } else { 1 };
                            }
                        }
                    }
                    if !gs_work::spend(meter,context,(output_fields.count + n_agg * 4) as u64,Poll) { return fail(meter.status); }
                    x.states[state].row += 1; x.states[state].emitted += 1;
                    return fail(write_bigint_output(b,p,x,state,vals,pres,output_fields.count,meter,context,Poll));
                }
                let directory = gs_value::validate_directory_metered(key_row.bytes,meter,context,Poll);
                if directory.status != 0 { return fail(directory.status); }
                clear_cells(x,state);
                let storage = gs_aggregate::Storage {};
                for i in output_fields.count {
                    let id = plan.ids[output_fields.start + i];
                    for key in group.key_fields.count {
                        if plan.ids[group.key_fields.start + key] == id {
                            let value = gs_value::decode_field_metered(key_row.bytes,directory,key,x.types[ts + key],meter,context,Poll);
                            if value.status != 0 { return fail(value.status); }
                            let copied = put(b,p,x,state,i,value.value,meter,context,Poll); if copied != 0 { return fail(copied); }
                        }
                    }
                    for index in n_agg {
                        let aggregate = plan.aggregates[plan.ids[group.aggregates.start + index]];
                        if aggregate.output == id {
                            let finished = gs_aggregate::finish_metered(x.agg_states[slot_base + index],storage,meter,context,Poll);
                            if finished.status != 0 { return fail(finished.status); }
                            let copied = put(b,p,x,state,i,finished.value,meter,context,Poll); if copied != 0 { return fail(copied); }
                        }
                    }
                }
                x.states[state].row += 1; x.states[state].emitted += 1;
                return fail(encode(b,p,x,state,output_fields.count,meter,context,Poll));
            }
            let removed = drop(x.states[state].store); if removed != 0 { return removed; }
            if x.states[state].auxiliary.runtime != 0 && gs_query_rows::count(rows,x.states[state].auxiliary) > 0 {
                x.states[state].store = x.states[state].auxiliary;
                x.states[state].auxiliary = gs_query_rows::Handle {};
                let ordered = group_contributions(state,columns,n_keys);
                if ordered != 0 { return ordered; }
                x.states[state].row = 0; x.states[state].phase = 1;
            } else {
                let drop_aux = drop(x.states[state].auxiliary); if drop_aux != 0 { return drop_aux; }
                x.states[state].done = true; return 1;
            }
        }
        if x.states[state].phase == 10 {
            loop {
                let produced = advance(inv,node.left,depth + 1);
                if produced > 1 { return produced; } if produced == 1 { break; }
                clear_cells(x,state);
                for i in group.keys.count {
                    let ready = expression_cell(state,i,plan.ids[group.keys.start + i],base + node.left); if ready != 0 { return ready; }
                }
                for i in group.aggregates.count {
                    let aggregate = plan.aggregates[plan.ids[group.aggregates.start + i]]; let column = group.keys.count + i * 2;
                    var contributes = true;
                    if aggregate.filter >= 0 {
                        let filter = evaluate(aggregate.filter,base + node.left); if filter.status != 0 { return filter.status; }
                        contributes = !filter.value.is_null && filter.value.integer == 1;
                    }
                    var ready = put(b,p,x,state,column,gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false,
                        integer: if contributes { 1 } else { 0 } },meter,context,Poll);
                    if ready != 0 { return fail(ready); }
                    if contributes && aggregate.argument >= 0 { ready = expression_cell(state,column + 1,aggregate.argument,base + node.left); }
                    else { ready = put(b,p,x,state,column + 1,gs_value::Value { descriptor: x.types[ts + column + 1] },meter,context,Poll); }
                    if ready != 0 { return fail(ready); }
                }
                let saved = append(x.states[state].store,state,columns); if saved != 0 { return saved; }
            }
            let ordered = if x.options.reference { sort_store(state,columns,group.keys.count,false) } else { group_contributions(state,columns,group.keys.count) };
            if ordered != 0 { return ordered; }
            x.states[state].phase = 1;
        }
        let count = gs_query_rows::count(rows,x.states[state].store);
        if x.states[state].row == count && (count != 0 || group.keys.count != 0 || x.states[state].emitted != 0) { x.states[state].done = true; return 1; }
        let first = x.states[state].row; var end = first;
        clear_cells(x,state);
        if first < count {
            let row = read(x.states[state].store,first); if row.status != 0 { return row.status; }
            let saved = save_previous(state,row.bytes); if saved != 0 { return saved; }
            let previous = gs_slab::view(p,b,x.states[state].previous);
            let directory = gs_value::validate_directory_metered(previous.bytes[..x.states[state].previous_bytes],meter,context,Poll);
            for i in output_fields.count {
                let id = plan.ids[output_fields.start + i];
                for key in group.key_fields.count {
                    if plan.ids[group.key_fields.start + key] == id {
                        let value = gs_value::decode_field_metered(previous.bytes[..x.states[state].previous_bytes],directory,key,x.types[ts + key],meter,context,Poll);
                        if value.status != 0 { return fail(value.status); }
                        let copied = put(b,p,x,state,i,value.value,meter,context,Poll); if copied != 0 { return fail(copied); }
                    }
                }
            }
            end += 1;
            while end < count {
                let other = read(x.states[state].store,end); if other.status != 0 { return other.status; }
                let compared = compare_rows(state,previous.bytes[..x.states[state].previous_bytes],other.bytes,columns,group.keys.count);
                if compared.status != 0 { return fail(compared.status); } if compared.order != 0 { break; }
                end += 1;
            }
        }
        for i in output_fields.count {
            let id = plan.ids[output_fields.start + i];
            for index in group.aggregates.count {
                let aggregate = plan.aggregates[plan.ids[group.aggregates.start + index]];
                if aggregate.output == id {
                    let column = group.keys.count + index * 2;
                    let ready = aggregate_range(state,first,end,column + 1,column,aggregate.kind,x.types[ts + column + 1],aggregate.distinct,i);
                    if ready != 0 { return ready; }
                }
            }
        }
        x.states[state].row = end; x.states[state].emitted += 1;
        return fail(encode(b,p,x,state,output_fields.count,meter,context,Poll));
    }
    fn prepare_window_results(state: i64, window_id: i64, prefix: i64) -> i32 {
        let window = plan.windows[window_id]; let count = gs_query_rows::count(rows,x.states[state].store);
        let ts = x.states[state].types.start;
        fn contribution<F>(access: WindowAccess&, row: i64, slot: i64, m: gs_work::Meter&, ctx: C&) -> gs_window::Contribution {
            let encoded = read(x.states[access.state].store,(access.first + row) as u64);
            if encoded.status != 0 { return gs_window::Contribution { status: encoded.status }; }
            let directory = if x.options.reference { gs_value::validate_directory_metered(encoded.bytes,m,ctx,F) }
                else { gs_query_order::fast_directory(gs_page::read_u16(encoded.bytes,0) as i64) };
            let filter = gs_value::decode_field_metered(encoded.bytes,directory,access.column + 1,gs_expression::boolean_type(),m,ctx,F);
            if filter.status != 0 { return gs_window::Contribution { status: fail(filter.status) }; }
            let descriptor = x.types[x.states[access.state].types.start + access.column];
            if filter.value.is_null || filter.value.integer != 1 {
                return gs_window::Contribution { value: gs_value::Value { descriptor: descriptor }, filter: gs_equivalence::FALSE };
            }
            let decoded = gs_value::decode_field_metered(encoded.bytes,directory,access.column,descriptor,m,ctx,F);
            if decoded.status != 0 { return gs_window::Contribution { status: fail(decoded.status) }; }
            var result = gs_window::Contribution { value: gs_value::Value { descriptor: descriptor, is_null: decoded.value.is_null,
                integer: decoded.value.integer, real: decoded.value.real } };
            if !decoded.value.is_null && decoded.value.bytes.len != 0 {
                let length = decoded.value.bytes.len;
                let ready = if slot == 0 { ensure_metered(b,p,x,x.states[access.state].window_first,length,0,m,ctx,F) }
                    else { ensure_metered(b,p,x,x.states[access.state].window_second,length,0,m,ctx,F) };
                if ready != 0 { return gs_window::Contribution { status: fail(ready) }; }
                let destination = gs_slab::view(p,b,if slot == 0 { x.states[access.state].window_first } else { x.states[access.state].window_second });
                if destination.status != 0 { return gs_window::Contribution { status: fail(destination.status) }; }
                for i in length {
                    if !gs_work::spend(m,ctx,1,F) { return gs_window::Contribution { status: fail(m.status) }; }
                    destination.bytes[i] = decoded.value.bytes[i];
                }
                result.value.bytes = destination.bytes[..length];
            }
            return result;
        }
        fn peer<F>(access: WindowAccess&, row: i64, m: gs_work::Meter&, ctx: C&) -> gs_window::Peer {
            let encoded = read(x.states[access.state].extra,(access.first + row) as u64);
            if encoded.status != 0 { return gs_window::Peer { status: encoded.status }; }
            let directory = if x.options.reference { gs_value::validate_directory_metered(encoded.bytes,m,ctx,F) }
                else { gs_query_order::fast_directory(5) };
            let first = gs_value::decode_field_metered(encoded.bytes,directory,2,gs_value::Type {},m,ctx,F);
            let end = gs_value::decode_field_metered(encoded.bytes,directory,3,gs_value::Type {},m,ctx,F);
            let dense = gs_value::decode_field_metered(encoded.bytes,directory,4,gs_value::Type {},m,ctx,F);
            if first.status != 0 || end.status != 0 || dense.status != 0 { return gs_window::Peer { status: fail(if first.status != 0 { first.status } else if end.status != 0 { end.status } else { dense.status }) }; }
            return gs_window::Peer { start: first.value.integer - access.first, end: end.value.integer - access.first, dense: dense.value.integer };
        }
        fn emit<F>(access: WindowAccess&, row: i64, value: gs_value::Value, m: gs_work::Meter&, ctx: C&) -> i32 {
            let handle = x.window_results[access.output].store;
            if gs_query_rows::count(rows,handle) != (access.first + row) as u64 { return fail(MISUSE); }
            let item: gs_value::Value[1] = [gs_value::Value { descriptor: value.descriptor, is_null: value.is_null,
                integer: value.integer, real: value.real, bytes: value.bytes }];
            return disk(gs_query_rows::append(b,p,tracker,run,quota,rows,handle,item,x.options.temp_parent,m,ctx,io,F));
        }
        for j in window.calls.count {
            let call_id = plan.ids[window.calls.start + j]; let call = plan.window_calls[call_id];
            let output = x.states[state].window_results.start + j;
            let maximum = x.window_results[output].max_bytes;
            if maximum != 0 && (call.aggregate_kind == gs_aggregate::MIN || call.aggregate_kind == gs_aggregate::MAX) {
                var ready = ensure_metered(b,p,x,x.states[state].extremum_first,maximum,0,meter,context,Poll);
                if ready == 0 { ready = ensure_metered(b,p,x,x.states[state].extremum_second,maximum,0,meter,context,Poll); }
                if ready != 0 { return fail(ready); }
            }
            x.window_results[output].store = store(); if failure.status != 0 { return failure.status; }
            var first: i64 = 0;
            while first < count as i64 {
                let metadata = read(x.states[state].extra,first as u64); if metadata.status != 0 { return metadata.status; }
                let directory = gs_value::validate_directory_metered(metadata.bytes,meter,context,Poll);
                let last = gs_value::decode_field_metered(metadata.bytes,directory,1,gs_value::Type {},meter,context,Poll);
                if last.status != 0 { return fail(last.status); }
                let end = last.value.integer;
                var access = WindowAccess { state: state, first: first, rows: end - first, column: prefix + j * 3, output: output };
                var ready: i32 = 0;
                if call.kind >= gs_window::ROW_NUMBER && call.kind <= gs_window::DENSE_RANK {
                    ready = gs_window::ranking_metered(access,access,access.rows,call.kind,gs_window::Limits {},meter,context,peer,emit,Poll);
                } else if call.kind == gs_window::LAG || call.kind == gs_window::LEAD {
                    let offset = x.fixed[call_id * 3];
                    for row in access.rows {
                        let outside = if call.kind == gs_window::LAG { offset > row } else { offset >= access.rows - row };
                        var value = gs_value::ValueResult {};
                        if outside {
                            let encoded = read(x.states[state].store,(first + row) as u64); if encoded.status != 0 { return encoded.status; }
                            let rd = gs_value::validate_directory_metered(encoded.bytes,meter,context,Poll);
                            value = gs_value::decode_field_metered(encoded.bytes,rd,access.column + 2,call.descriptor,meter,context,Poll);
                        } else {
                            let target = if call.kind == gs_window::LAG { row - offset } else { row + offset };
                            let selected = contribution(access,target,0,meter,context,Poll);
                            value = gs_value::ValueResult { status: selected.status, value: selected.value };
                        }
                        if value.status != 0 { return fail(value.status); }
                        ready = emit(access,row,value.value,meter,context,Poll); if ready != 0 { return ready; }
                    }
                } else {
                    var frame = call.frame;
                    frame.start.offset = x.fixed[call_id * 3 + 1]; frame.end.offset = x.fixed[call_id * 3 + 2];
                    var storage = gs_aggregate::Storage {};
                    if x.states[state].extremum_first.pool != 0 { storage.first = gs_slab::view(p,b,x.states[state].extremum_first).bytes; }
                    if x.states[state].extremum_second.pool != 0 { storage.second = gs_slab::view(p,b,x.states[state].extremum_second).bytes; }
                    let bounded_extrema = (call.aggregate_kind == gs_aggregate::MIN || call.aggregate_kind == gs_aggregate::MAX) && frame.mode == gs_window::ROWS &&
                        frame.start.kind != gs_window::UNBOUNDED_PRECEDING;
                    if bounded_extrema && access.rows > x.options.memory_bytes / 16 {
                        ready = gs_window::rescan_metered(access,access,access.rows,call.aggregate_kind,x.types[ts + access.column],
                            frame,storage,gs_window::Limits {},meter,context,contribution,emit,Poll);
                    } else {
                        let needed = if bounded_extrema { access.rows } else { 0 };
                        while x.deque.len < needed {
                            let extra = if needed - x.deque.len > 1024 { 1024 } else { needed - x.deque.len };
                            for i in extra {
                                ready = push_value(x.deque_vector,x.deque,accounting.deque,b,0 as i64,meter,context,Poll);
                                if ready != 0 { return fail(ready); }
                            }
                        }
                        ready = gs_window::aggregate_metered(access,access,access.rows,call.aggregate_kind,x.types[ts + access.column],
                            frame,storage,x.deque[..needed],gs_window::Limits {},meter,context,contribution,peer,emit,Poll);
                    }
                }
                if ready != 0 { return fail(ready); } first = end;
            }
        }
        return 0;
    }
    fn windowed(inv: i64, node_id: i64, depth: i64) -> i32 {
        let base = x.invocations[inv].states; let state = base + node_id; let node = plan.nodes[node_id];
        let window = plan.windows[node.spec]; let child_fields = physical_fields(plan,node.left,x.options.reference);
        let output_fields = physical_fields(plan,node_id,x.options.reference);
        let partition_keys = window.partition.count; let order_keys = window.order.count;
        let prefix = child_fields.count + partition_keys + order_keys;
        let columns = prefix + window.calls.count * 3 + 1;
        let ts = x.states[state].types.start; let ks = x.states[state].keys.start; let is = x.states[state].indices.start;
        if x.states[state].phase == 0 {
            x.states[state].store = store(); if failure.status != 0 { return failure.status; }
            ordinary_types(state,node.left);
            var stream_ok = !x.options.reference && inv == 0 && window.calls.count > 0 && child_fields.count > 0;
            for i in window.calls.count {
                if !stream_ok { break; }
                let call = plan.window_calls[plan.ids[window.calls.start + i]];
                if call.kind != 0 || call.filter >= 0 || call.frame_start >= 0 || call.frame_end >= 0 ||
                   call.frame.mode != gs_window::ROWS || call.frame.start.kind != gs_window::UNBOUNDED_PRECEDING ||
                   call.frame.end.kind != gs_window::CURRENT {
                    stream_ok = false; break;
                }
                if call.aggregate_kind == gs_aggregate::MIN || call.aggregate_kind == gs_aggregate::MAX {
                    let atag = plan.expressions[call.argument].descriptor.tag;
                    if atag == gs_value::TEXT || atag == gs_value::BLOB { stream_ok = false; break; }
                }
                if call.argument >= 0 {
                    let acol = direct_column_index(call.argument,child_fields);
                    if acol < 0 { stream_ok = false; break; }
                    x.indices[is + i] = acol;
                } else {
                    x.indices[is + i] = -1;
                }
            }
            for i in partition_keys {
                if !stream_ok { break; }
                let pcol = direct_column_index(plan.ids[window.partition.start + i],child_fields);
                if pcol < 0 { stream_ok = false; break; }
                x.keys[ks + i] = gs_query_order::Key { column: pcol, nulls_first: true };
            }
            for i in order_keys {
                if !stream_ok { break; }
                let term = plan.order_terms[window.order.start + i];
                let ocol = direct_column_index(term.expression,child_fields);
                if ocol < 0 { stream_ok = false; break; }
                x.keys[ks + partition_keys + i] = gs_query_order::Key { column: ocol,
                    descending: term.descending, nulls_first: term.nulls_first };
            }
            if stream_ok {
                let map_base = is + window.calls.count;
                for i in output_fields.count {
                    let id = plan.ids[output_fields.start + i]; var mapped: i64 = -1000000;
                    for j in child_fields.count {
                        if plan.ids[child_fields.start + j] == id { mapped = j; break; }
                    }
                    if mapped == -1000000 {
                        for j in window.calls.count {
                            if plan.window_calls[plan.ids[window.calls.start + j]].output == id { mapped = -1 - j; break; }
                        }
                    }
                    if mapped == -1000000 { return fail(MISUSE); }
                    x.indices[map_base + i] = mapped;
                }
                x.states[state].agg_base = x.agg_states.len;
                for i in window.calls.count {
                    let call = plan.window_calls[plan.ids[window.calls.start + i]];
                    let in_type = if call.argument < 0 { gs_value::Type {} } else { plan.expressions[call.argument].descriptor };
                    let init = gs_aggregate::initialize(call.aggregate_kind,in_type);
                    if init.status != 0 { return fail(init.status); }
                    let pushed = push_value(x.agg_states_vector,x.agg_states,accounting.agg_states,b,init.state,meter,context,Poll);
                    if pushed != 0 { return fail(pushed); }
                }
                x.states[state].window_stream = true;
                let nw_init = partition_keys + order_keys;
                let wfs_init = (child_fields.count + 1) * 8;
                let wfm_init = if is_bigint_only(child_fields) && nw_init >= 1 && nw_init <= 3 && x.states[state].scratch.pool == 0 {
                    let per_row = wfs_init as u64 + gs_query_sort::ROW_CHARGE;
                    let by_opt = x.options.memory_bytes as u64 / per_row;
                    let max_slab = (x.options.memory_bytes as u64 / 2) / wfs_init as u64;
                    let m = min(by_opt, max_slab);
                    if m >= 64 { m as i64 } else { 0 }
                } else { 0 };
                x.states[state].flat_active = wfm_init >= 64;
                x.states[state].flat_count = 0; x.states[state].flat_cap = 0;
                x.states[state].phase = 10;
            } else {
                if x.states[state].window_results.count == 0 {
                    let start = x.window_results.len;
                    for i in window.calls.count {
                        let ready = push_value(x.window_results_vector,x.window_results,accounting.window_results,b,WindowResult {},meter,context,Poll);
                        if ready != 0 {
                            gs_vector_pool::truncate(x.window_results_vector,start);
                            x.window_results = gs_vector_pool::items(x.window_results_vector); return fail(ready);
                        }
                    }
                    x.states[state].window_results = gs_relational::Span { start,window.calls.count };
                }
                for i in partition_keys {
                    x.types[ts + child_fields.count + i] = plan.expressions[plan.ids[window.partition.start + i]].descriptor;
                    x.keys[ks + i] = gs_query_order::Key { column: child_fields.count + i, nulls_first: true };
                }
                for i in order_keys {
                    let term = plan.order_terms[window.order.start + i];
                    x.types[ts + child_fields.count + partition_keys + i] = plan.expressions[term.expression].descriptor;
                    x.keys[ks + partition_keys + i] = gs_query_order::Key { column: child_fields.count + partition_keys + i,
                        descending: term.descending, nulls_first: term.nulls_first };
                }
                for i in window.calls.count {
                    let call = plan.window_calls[plan.ids[window.calls.start + i]]; let column = prefix + i * 3;
                    x.types[ts + column] = if call.argument < 0 { gs_value::Type {} } else { plan.expressions[call.argument].descriptor };
                    x.types[ts + column + 1] = gs_expression::boolean_type();
                    x.types[ts + column + 2] = call.descriptor;
                }
                x.types[ts + columns - 1] = gs_value::Type {};
                x.keys[ks + partition_keys + order_keys] = gs_query_order::Key { column: columns - 1 };
                x.states[state].phase = 10;
            }
        }
        if x.states[state].window_stream {
            let nkeys_w = partition_keys + order_keys;
            if x.states[state].phase == 10 {
                let cols = child_fields.count;
                let flat_stride = (cols + 1) * 8;
                let flat_max_rows = if x.states[state].flat_active {
                    let per_row = flat_stride as u64 + gs_query_sort::ROW_CHARGE;
                    let by_opt = x.options.memory_bytes as u64 / per_row;
                    let max_slab = (x.options.memory_bytes as u64 / 2) / flat_stride as u64;
                    let m = min(by_opt, max_slab);
                    if m >= 64 { m as i64 } else { 0 }
                } else { 0 };
                fn w_drain_flat() -> i32 {
                    if x.states[state].scratch.pool != 0 && x.states[state].flat_count > 0 {
                        var dv: i64[8] = [0;8]; var dp: u8[8] = [0;8]; var drb: u8[128] = [0;128];
                        for r in x.states[state].flat_count {
                            let fv = gs_slab::view(p,b,x.states[state].scratch);
                            if fv.status != 0 { return fail(fv.status); }
                            let rbase = r * flat_stride;
                            let pm = gs_page::read_u64(fv.bytes,rbase + cols * 8);
                            for c in cols {
                                let pr = (pm & (1 as u64 << c)) != 0;
                                dp[c] = if pr { 1 } else { 0 };
                                dv[c] = if pr { gs_page::read_u64(fv.bytes,rbase + c * 8) as! i64 } else { 0 };
                            }
                            let len = encode_bigint_row(drb,dv,dp,cols);
                            let sv = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                drb[..len],x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                            if sv != 0 { return sv; }
                        }
                    }
                    if x.states[state].scratch.pool != 0 {
                        let rel = gs_slab::release(p,b,x.states[state].scratch);
                        if rel != 0 { return fail(rel); }
                    }
                    x.states[state].flat_active = false; x.states[state].flat_count = 0; x.states[state].flat_cap = 0;
                    return 0;
                }
                fn w_ensure_flat_room(need: i64) -> i32 {
                    if !x.states[state].flat_active || x.states[state].flat_count + need <= x.states[state].flat_cap { return 0; }
                    if x.states[state].flat_count + need > flat_max_rows { return w_drain_flat(); }
                    var next_cap = if x.states[state].flat_cap == 0 { 256 as i64 } else { x.states[state].flat_cap * 2 };
                    while next_cap < x.states[state].flat_count + need { next_cap *= 2; }
                    if next_cap > flat_max_rows { next_cap = flat_max_rows; }
                    let alloc = gs_slab::allocate_checked(p,b,x.owner,gs_memory::QUERY,gs_slab::BYTES,next_cap * flat_stride,gs_memory::Handle {},false);
                    if alloc.status != 0 {
                        if alloc.status == LIMIT { return w_drain_flat(); }
                        return fail(alloc.status);
                    }
                    if x.states[state].scratch.pool == 0 {
                        x.states[state].scratch = alloc.handle;
                    } else {
                        x.growth = alloc.handle;
                        if x.states[state].flat_count > 0 {
                            let old_v = gs_slab::view(p,b,x.states[state].scratch);
                            if old_v.status != 0 { return fail(old_v.status); }
                            let dst_v = gs_slab::view(p,b,x.growth);
                            if dst_v.status != 0 { return fail(dst_v.status); }
                            let words = x.states[state].flat_count * (cols + 1);
                            var wrem = x.states[state].flat_count as u64;
                            while wrem > 0 {
                                let wc = if wrem > 1024 { 1024 as u64 } else { wrem };
                                if !gs_work::spend(meter,context,wc,Poll) { return fail(meter.status); }
                                wrem -= wc;
                            }
                            for w in words { gs_page::write_u64(dst_v.bytes,w * 8,gs_page::read_u64(old_v.bytes,w * 8)); }
                        }
                        let rel = gs_slab::release(p,b,x.states[state].scratch);
                        if rel != 0 { return fail(rel); }
                        x.states[state].scratch = x.growth; x.growth = gs_slab::Handle {};
                    }
                    x.states[state].flat_cap = next_cap;
                    return 0;
                }
                let scan_id = unwrap_direct_scan(inv,node.left);
                if scan_id >= 0 && is_bigint_only(child_fields) && plan.nodes[scan_id].required.count == cols {
                    let scan_st = base + scan_id;
                    var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8]; var row_buf: u8[128] = [0;128];
                    loop {
                        let pulled = pull_scan_batch(inv,scan_id,Demand { rows: 128, columnar: true });
                        if pulled.diagnostic.status != 0 { return pulled.diagnostic.status; }
                        if pulled.done { break; }
                        if pulled.batch_rows > 0 {
                            if x.states[state].flat_active {
                                let gr = w_ensure_flat_room(pulled.batch_rows);
                                if gr != 0 { return gr; }
                            }
                            if x.states[state].flat_active {
                                if !gs_work::spend(meter,context,pulled.batch_rows as u64,Poll) { return fail(meter.status); }
                                let view = gs_slab::view(p,b,x.states[scan_st].output);
                                if view.status != 0 { return fail(view.status); }
                                let fv = gs_slab::view(p,b,x.states[state].scratch);
                                if fv.status != 0 { return fail(fv.status); }
                                let buf = view.bytes; let fbuf = fv.bytes;
                                let stride = pulled.batch_stride; let nbase = cols * stride * 8;
                                let fc0 = x.states[state].flat_count;
                                for r in pulled.batch_rows {
                                    let rbase = (fc0 + r) * flat_stride;
                                    var pm: u64 = 0;
                                    for c in cols {
                                        if buf[nbase + c * stride + r] != 0 {
                                            pm |= 1 as u64 << c;
                                            gs_page::write_u64(fbuf,rbase + c * 8,gs_page::read_u64(buf,(c * stride + r) * 8));
                                        } else { gs_page::write_u64(fbuf,rbase + c * 8,0); }
                                    }
                                    gs_page::write_u64(fbuf,rbase + cols * 8,pm);
                                }
                                x.states[state].flat_count = fc0 + pulled.batch_rows;
                            } else {
                                let view = gs_slab::view(p,b,x.states[scan_st].output);
                                if view.status != 0 { return fail(view.status); }
                                let buf = view.bytes; let stride = pulled.batch_stride; let nbase = cols * stride * 8;
                                for r in pulled.batch_rows {
                                    for c in cols {
                                        pres[c] = buf[nbase + c * stride + r];
                                        vals[c] = gs_page::read_u64(buf,(c * stride + r) * 8) as! i64;
                                    }
                                    let len = encode_bigint_row(row_buf,vals,pres,cols);
                                    let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                        row_buf[..len],x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                                    if saved != 0 { return saved; }
                                }
                            }
                        } else {
                            let child_row = bytes(b,p,x,scan_st); if child_row.status != 0 { return fail(child_row.status); }
                            if x.states[state].flat_active {
                                let gr = w_ensure_flat_room(1); if gr != 0 { return gr; }
                            }
                            if x.states[state].flat_active {
                                let cdir = gs_query_order::fast_directory(cols);
                                let fv = gs_slab::view(p,b,x.states[state].scratch);
                                if fv.status != 0 { return fail(fv.status); }
                                let rbase = x.states[state].flat_count * flat_stride; var pm: u64 = 0;
                                for c in cols {
                                    let cv, cok = decode_bigint_fast(child_row.bytes,cdir,c);
                                    if cok { pm |= 1 as u64 << c; gs_page::write_u64(fv.bytes,rbase + c * 8,cv as! u64); }
                                    else { gs_page::write_u64(fv.bytes,rbase + c * 8,0); }
                                }
                                gs_page::write_u64(fv.bytes,rbase + cols * 8,pm);
                                x.states[state].flat_count += 1;
                            } else {
                                let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                    child_row.bytes,x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                                if saved != 0 { return saved; }
                            }
                        }
                    }
                } else {
                    let cdir = gs_query_order::fast_directory(cols);
                    loop {
                        let produced = advance(inv,node.left,depth + 1);
                        if produced > 1 { return produced; } if produced == 1 { break; }
                        let child_row = bytes(b,p,x,base + node.left); if child_row.status != 0 { return fail(child_row.status); }
                        if x.states[state].flat_active {
                            let gr = w_ensure_flat_room(1); if gr != 0 { return gr; }
                        }
                        if x.states[state].flat_active {
                            let fv = gs_slab::view(p,b,x.states[state].scratch);
                            if fv.status != 0 { return fail(fv.status); }
                            let rbase = x.states[state].flat_count * flat_stride; var pm: u64 = 0;
                            for c in cols {
                                let cv, cok = decode_bigint_fast(child_row.bytes,cdir,c);
                                if cok { pm |= 1 as u64 << c; gs_page::write_u64(fv.bytes,rbase + c * 8,cv as! u64); }
                                else { gs_page::write_u64(fv.bytes,rbase + c * 8,0); }
                            }
                            gs_page::write_u64(fv.bytes,rbase + cols * 8,pm);
                            x.states[state].flat_count += 1;
                        } else {
                            let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                child_row.bytes,x.types[ts..ts + cols],x.options.temp_parent,meter,context,io,Poll));
                            if saved != 0 { return saved; }
                        }
                    }
                }
                var options = gs_query_sort::Options { memory_bytes: x.options.memory_bytes,
                    hard_row_bytes: x.options.hard_row_bytes, temp_parent: x.options.temp_parent, max_fan_in: x.options.merge_fan_in };
                if x.states[state].flat_active {
                    let ordered = gs_query_sort::sort_flat(b,p,sorts,x.states[state].scratch,x.states[state].flat_count,cols,
                        x.types[ts..ts + cols],x.keys[ks..ks + nkeys_w],
                        x.owner,x.identity.runtime,x.identity.invocation,options,meter,context,Poll);
                    if ordered.diagnostic.status == 0 {
                        x.states[state].sort = ordered.handle;
                        x.states[state].flat_active = false; x.states[state].flat_count = 0; x.states[state].flat_cap = 0;
                        let removed = drop(x.states[state].store); if removed != 0 { return removed; }
                        x.states[state].phase = 1;
                    } else if ordered.diagnostic.status == LIMIT && meter.status == 0 {
                        let dr = w_drain_flat(); if dr != 0 { return dr; }
                    } else {
                        if disk(ordered.diagnostic) != 0 { return failure.status; }
                    }
                }
                if x.states[state].phase != 1 {
                    let maximum = gs_query_rows::max_row_bytes(rows,x.states[state].store);
                    if maximum >= 12 { options.hard_row_bytes = maximum; }
                    let ordered = gs_query_sort::sort(b,p,tracker,run,quota,rows,sorts,x.states[state].store,
                        x.types[ts..ts + cols],x.keys[ks..ks + nkeys_w],-1,
                        x.owner,x.identity.runtime,x.identity.invocation,options,meter,context,io,Poll);
                    x.states[state].sort = ordered.handle;
                    if disk(ordered.diagnostic) != 0 { return failure.status; }
                    let removed = drop(x.states[state].store); if removed != 0 { return removed; }
                    x.states[state].phase = 1;
                }
            }
            if gs_query_sort::is_flat(b,sorts,x.states[state].sort) {
                var ivals: i64[8] = [0;8]; var ipres: u8[8] = [0;8];
                let popped = gs_query_sort::pop_flat_row(b,p,sorts,x.states[state].sort,ivals,ipres,meter,context,Poll);
                if popped == 1 { x.states[state].done = true; return 1; }
                if popped != 0 { return fail(popped); }
                let dir = gs_query_order::fast_directory(child_fields.count);
                if partition_keys > 0 {
                    var same_part = false;
                    if x.states[state].row > 0 {
                        let prev = gs_slab::view(p,b,x.states[state].previous);
                        if prev.status != 0 { return fail(prev.status); }
                        same_part = true;
                        for pk in partition_keys {
                            let pcol = x.keys[ks + pk].column;
                            let pv, pok = decode_bigint_fast(prev.bytes[..x.states[state].previous_bytes],dir,pcol);
                            let cok = ipres[pcol] != 0;
                            if pok != cok || (pok && pv != ivals[pcol]) { same_part = false; break; }
                        }
                    }
                    if !same_part {
                        let slot_base = x.states[state].agg_base;
                        for j in window.calls.count {
                            let call = plan.window_calls[plan.ids[window.calls.start + j]];
                            let in_type = if call.argument < 0 { gs_value::Type {} } else { plan.expressions[call.argument].descriptor };
                            let init = gs_aggregate::initialize(call.aggregate_kind,in_type);
                            if init.status != 0 { return fail(init.status); }
                            x.agg_states[slot_base + j] = init.state;
                        }
                        var pbuf: u8[128] = [0;128];
                        let plen = encode_bigint_row(pbuf,ivals,ipres,child_fields.count);
                        let saved = save_previous(state,pbuf[..plen]); if saved != 0 { return saved; }
                    }
                }
                let slot_base = x.states[state].agg_base;
                for j in window.calls.count {
                    let acol = x.indices[is + j];
                    if acol < 0 {
                        let added = gs_aggregate::add_count_batch(x.agg_states[slot_base + j],1);
                        if added != 0 { return fail(added); }
                    } else if ipres[acol] != 0 {
                        let added = gs_aggregate::add_bigint_fast(x.agg_states[slot_base + j],ivals[acol]);
                        if added != 0 { return fail(added); }
                    }
                }
                let map_base = is + window.calls.count;
                if is_bigint_only(output_fields) {
                    var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8];
                    for i in output_fields.count {
                        let mapped = x.indices[map_base + i];
                        if mapped >= 0 { vals[i] = ivals[mapped]; pres[i] = ipres[mapped]; }
                        else {
                            let j = -1 - mapped;
                            let finished = gs_aggregate::finish_fast(x.agg_states[slot_base + j]);
                            if finished.status != 0 { return fail(finished.status); }
                            vals[i] = finished.value.integer; pres[i] = if finished.value.is_null { 0 } else { 1 };
                        }
                    }
                    if !gs_work::spend(meter,context,(output_fields.count + window.calls.count * 4) as u64,Poll) { return fail(meter.status); }
                    x.states[state].row += 1;
                    return fail(write_bigint_output(b,p,x,state,vals,pres,output_fields.count,meter,context,Poll));
                }
                clear_cells(x,state);
                let storage = gs_aggregate::Storage {};
                for i in output_fields.count {
                    let mapped = x.indices[map_base + i];
                    if mapped >= 0 {
                        let copied = put(b,p,x,state,i,gs_value::Value { descriptor: x.types[ts + mapped], is_null: ipres[mapped] == 0, integer: ivals[mapped] },meter,context,Poll);
                        if copied != 0 { return fail(copied); }
                    } else {
                        let j = -1 - mapped;
                        let finished = gs_aggregate::finish_metered(x.agg_states[slot_base + j],storage,meter,context,Poll);
                        if finished.status != 0 { return fail(finished.status); }
                        let copied = put(b,p,x,state,i,finished.value,meter,context,Poll); if copied != 0 { return fail(copied); }
                    }
                }
                x.states[state].row += 1;
                return fail(encode(b,p,x,state,output_fields.count,meter,context,Poll));
            }
            let row = gs_query_sort::next(b,p,run,rows,sorts,x.states[state].sort,
                x.types[ts..ts + child_fields.count],x.keys[ks..ks + partition_keys + order_keys],meter,context,io,Poll);
            if row.status != 0 { failure = retain(failure,Diagnostic { status: row.status, native_status: row.native_status, error: row.error }); return row.status; }
            if row.end { x.states[state].done = true; return 1; }
            let dir = gs_query_order::fast_directory(child_fields.count);
            if partition_keys > 0 {
                var same_part = false;
                if x.states[state].row > 0 {
                    let prev = gs_slab::view(p,b,x.states[state].previous);
                    if prev.status != 0 { return fail(prev.status); }
                    if partition_keys == 1 && x.types[ts + x.keys[ks].column].tag == gs_value::BIGINT {
                        let pcol = x.keys[ks].column;
                        let pv, pok = decode_bigint_fast(prev.bytes[..x.states[state].previous_bytes],dir,pcol);
                        let cv, cok = decode_bigint_fast(row.bytes,dir,pcol);
                        same_part = (pok == cok) && (!pok || pv == cv);
                    } else {
                        let cmp = gs_query_order::compare_validated(
                            gs_query_order::Row { bytes: prev.bytes[..x.states[state].previous_bytes] },
                            gs_query_order::Row { bytes: row.bytes },
                            x.types[ts..ts + child_fields.count],x.keys[ks..ks + partition_keys],dir,meter,context,Poll);
                        if cmp.status != 0 { return fail(cmp.status); }
                        same_part = cmp.order == 0;
                    }
                }
                if !same_part {
                    let slot_base = x.states[state].agg_base;
                    for j in window.calls.count {
                        let call = plan.window_calls[plan.ids[window.calls.start + j]];
                        let in_type = if call.argument < 0 { gs_value::Type {} } else { plan.expressions[call.argument].descriptor };
                        let init = gs_aggregate::initialize(call.aggregate_kind,in_type);
                        if init.status != 0 { return fail(init.status); }
                        x.agg_states[slot_base + j] = init.state;
                    }
                    let saved = save_previous(state,row.bytes); if saved != 0 { return saved; }
                }
            }
            let slot_base = x.states[state].agg_base;
            let storage = gs_aggregate::Storage {};
            for j in window.calls.count {
                let call = plan.window_calls[plan.ids[window.calls.start + j]];
                let acol = x.indices[is + j];
                if acol < 0 {
                    let added = gs_aggregate::add_count_batch(x.agg_states[slot_base + j],1);
                    if added != 0 { return fail(added); }
                } else if x.types[ts + acol].tag == gs_value::BIGINT {
                    let av, aok = decode_bigint_fast(row.bytes,dir,acol);
                    if aok {
                        let added = gs_aggregate::add_bigint_fast(x.agg_states[slot_base + j],av);
                        if added != 0 { return fail(added); }
                    }
                } else {
                    let decoded = gs_value::decode_field_metered(row.bytes,dir,acol,x.types[ts + acol],meter,context,Poll);
                    if decoded.status != 0 { return fail(decoded.status); }
                    let added = gs_aggregate::add_metered(x.agg_states[slot_base + j],decoded.value,gs_equivalence::TRUE,storage,meter,context,Poll);
                    if added != 0 { return fail(added); }
                }
            }
            let map_base = is + window.calls.count;
            if is_bigint_only(output_fields) {
                var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8];
                for i in output_fields.count {
                    let mapped = x.indices[map_base + i];
                    if mapped >= 0 {
                        let v, ok = decode_bigint_fast(row.bytes,dir,mapped);
                        vals[i] = v; pres[i] = if ok { 1 } else { 0 };
                    } else {
                        let j = -1 - mapped;
                        let finished = gs_aggregate::finish_fast(x.agg_states[slot_base + j]);
                        if finished.status != 0 { return fail(finished.status); }
                        vals[i] = finished.value.integer; pres[i] = if finished.value.is_null { 0 } else { 1 };
                    }
                }
                if !gs_work::spend(meter,context,(output_fields.count + window.calls.count * 4) as u64,Poll) { return fail(meter.status); }
                x.states[state].row += 1;
                return fail(write_bigint_output(b,p,x,state,vals,pres,output_fields.count,meter,context,Poll));
            }
            clear_cells(x,state);
            for i in output_fields.count {
                let mapped = x.indices[map_base + i];
                if mapped >= 0 {
                    let decoded = gs_value::decode_field_metered(row.bytes,dir,mapped,x.types[ts + mapped],meter,context,Poll);
                    if decoded.status != 0 { return fail(decoded.status); }
                    let copied = put(b,p,x,state,i,decoded.value,meter,context,Poll); if copied != 0 { return fail(copied); }
                } else {
                    let j = -1 - mapped;
                    let finished = gs_aggregate::finish_metered(x.agg_states[slot_base + j],storage,meter,context,Poll);
                    if finished.status != 0 { return fail(finished.status); }
                    let copied = put(b,p,x,state,i,finished.value,meter,context,Poll); if copied != 0 { return fail(copied); }
                }
            }
            x.states[state].row += 1;
            return fail(encode(b,p,x,state,output_fields.count,meter,context,Poll));
        }
        if x.states[state].phase == 10 {
            loop {
                let produced = advance(inv,node.left,depth + 1);
                if produced > 1 { return produced; } if produced == 1 { break; }
                var ready = collect_row(state,base + node.left); if ready != 0 { return ready; }
                for i in partition_keys {
                    ready = expression_cell(state,child_fields.count + i,plan.ids[window.partition.start + i],base + node.left);
                    if ready != 0 { return ready; }
                }
                for i in order_keys {
                    ready = expression_cell(state,child_fields.count + partition_keys + i,plan.order_terms[window.order.start + i].expression,base + node.left);
                    if ready != 0 { return ready; }
                }
                for i in window.calls.count {
                    let call = plan.window_calls[plan.ids[window.calls.start + i]]; let column = prefix + i * 3;
                    var contributes = true;
                    if call.filter >= 0 {
                        let selected = evaluate(call.filter,base + node.left); if selected.status != 0 { return selected.status; }
                        contributes = !selected.value.is_null && selected.value.integer == 1;
                    }
                    if contributes && call.argument >= 0 { ready = expression_cell(state,column,call.argument,base + node.left); }
                    else { ready = put(b,p,x,state,column,gs_value::Value { descriptor: x.types[ts + column] },meter,context,Poll); }
                    if ready != 0 { return fail(ready); }
                    let length = x.cells[x.states[state].cells.start + column].length;
                    let result = x.states[state].window_results.start + i;
                    if length > x.window_results[result].max_bytes { x.window_results[result].max_bytes = length; }
                    ready = put(b,p,x,state,column + 1,gs_value::Value { descriptor: gs_expression::boolean_type(), is_null: false,
                        integer: if contributes { 1 } else { 0 } },meter,context,Poll); if ready != 0 { return fail(ready); }
                    if call.fallback >= 0 { ready = expression_cell(state,column + 2,call.fallback,base + node.left); }
                    else { ready = put(b,p,x,state,column + 2,gs_value::Value { descriptor: call.descriptor },meter,context,Poll); }
                    if ready != 0 { return fail(ready); }
                }
                let sequence = gs_query_rows::count(rows,x.states[state].store);
                ready = put(b,p,x,state,columns - 1,gs_value::Value { is_null: false, integer: sequence as i64 },meter,context,Poll);
                if ready == 0 { ready = append(x.states[state].store,state,columns); }
                if ready != 0 { return fail(ready); }
            }
            let sorted = sort_store(state,columns,partition_keys + order_keys + 1,true); if sorted != 0 { return sorted; }
            x.states[state].extra = store(); if failure.status != 0 { return failure.status; }
            let count = gs_query_rows::count(rows,x.states[state].store); var first: u64 = 0;
            while first < count {
                let start_row = read(x.states[state].store,first); if start_row.status != 0 { return start_row.status; }
                var ready = save_previous(state,start_row.bytes); if ready != 0 { return ready; }
                let previous = gs_slab::view(p,b,x.states[state].previous);
                var end = first + 1;
                while end < count {
                    let row = read(x.states[state].store,end); if row.status != 0 { return row.status; }
                    let compared = compare_rows(state,previous.bytes[..x.states[state].previous_bytes],row.bytes,columns,partition_keys);
                    if compared.status != 0 { return fail(compared.status); } if compared.order != 0 { break; } end += 1;
                }
                var peer = first; var dense: i64 = 1;
                while peer < end {
                    let start_peer = read(x.states[state].store,peer); if start_peer.status != 0 { return start_peer.status; }
                    ready = save_previous(state,start_peer.bytes); if ready != 0 { return ready; }
                    let peer_bytes = gs_slab::view(p,b,x.states[state].previous);
                    var peer_end = peer + 1;
                    while peer_end < end {
                        let row = read(x.states[state].store,peer_end); if row.status != 0 { return row.status; }
                        let compared = compare_rows(state,peer_bytes.bytes[..x.states[state].previous_bytes],row.bytes,columns,partition_keys + order_keys);
                        if compared.status != 0 { return fail(compared.status); } if compared.order != 0 { break; } peer_end += 1;
                    }
                    let metadata: gs_value::Value[5] = [
                        gs_value::Value { is_null: false, integer: first as i64 }, gs_value::Value { is_null: false, integer: end as i64 },
                        gs_value::Value { is_null: false, integer: peer as i64 }, gs_value::Value { is_null: false, integer: peer_end as i64 },
                        gs_value::Value { is_null: false, integer: dense }];
                    for i in peer..peer_end {
                        ready = disk(gs_query_rows::append(b,p,tracker,run,quota,rows,x.states[state].extra,metadata,x.options.temp_parent,meter,context,io,Poll));
                        if ready != 0 { return ready; }
                    }
                    peer = peer_end; dense += 1;
                }
                first = end;
            }
            let prepared = prepare_window_results(state,node.spec,prefix); if prepared != 0 { return prepared; }
            x.states[state].phase = 1;
        }
        let index = x.states[state].row;
        if index >= gs_query_rows::count(rows,x.states[state].store) { x.states[state].done = true; return 1; }
        let source = read(x.states[state].store,index); if source.status != 0 { return source.status; }
        let saved = save_previous(state,source.bytes); if saved != 0 { return saved; }
        let row = gs_slab::view(p,b,x.states[state].previous);
        let directory = if x.options.reference { gs_value::validate_directory_metered(row.bytes[..x.states[state].previous_bytes],meter,context,Poll) }
            else { gs_query_order::fast_directory(columns) };
        clear_cells(x,state);
        for i in output_fields.count {
            let id = plan.ids[output_fields.start + i]; var found = false;
            for j in child_fields.count {
                if plan.ids[child_fields.start + j] == id {
                    let value = gs_value::decode_field_metered(row.bytes[..x.states[state].previous_bytes],directory,j,x.types[ts + j],meter,context,Poll);
                    if value.status != 0 { return fail(value.status); }
                    let copied = put(b,p,x,state,i,value.value,meter,context,Poll); if copied != 0 { return fail(copied); } found = true;
                }
            }
            if found { continue; }
            for j in window.calls.count {
                let call = plan.window_calls[plan.ids[window.calls.start + j]]; if call.output != id { continue; }
                let result = read(x.window_results[x.states[state].window_results.start + j].store,index);
                if result.status != 0 { return result.status; }
                let rd = if x.options.reference { gs_value::validate_directory_metered(result.bytes,meter,context,Poll) }
                    else { gs_query_order::fast_directory(1) };
                let value = gs_value::decode_field_metered(result.bytes,rd,0,call.descriptor,meter,context,Poll);
                if value.status != 0 { return fail(value.status); }
                let copied = put(b,p,x,state,i,value.value,meter,context,Poll); if copied != 0 { return fail(copied); }
                found = true;
            }
            if !found { return fail(MISUSE); }
        }
        x.states[state].row += 1; return fail(encode(b,p,x,state,output_fields.count,meter,context,Poll));
    }
    fn cte_read(inv: i64, node_id: i64, depth: i64) -> i32 {
        let state = x.invocations[inv].states + node_id; let node = plan.nodes[node_id];
        let specification = plan.cte_reads[node.spec]; let cte = plan.ctes[specification.cte];
        let output_fields = physical_fields(plan,node_id,x.options.reference);
        if cte.scope_root < 0 || cte.scope_root >= plan.nodes.len { return fail(MISUSE); }
        var defining = inv;
        while defining >= 0 && x.invocations[defining].root != cte.scope_root {
            if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); } defining -= 1;
        }
        if defining < 0 { return fail(MISUSE); }
        let cte_state = x.invocations[defining].ctes + specification.cte;
        var handle = gs_query_rows::Handle {};
        if node.kind == gs_relational::RECURSIVE_READ {
            var owner = inv;
            while owner >= 0 {
                if x.invocations[owner].recursive_cte == specification.cte { handle = x.invocations[owner].frontier; break; }
                owner -= 1;
            }
            if handle.runtime == 0 { return fail(MISUSE); }
        } else {
            if x.ctes[cte_state].phase != 0 && x.ctes[cte_state].phase != 2 && x.ctes[cte_state].owner_state != state { return fail(MISUSE); }
            if x.ctes[cte_state].phase == 0 {
                x.ctes[cte_state].phase = 10; x.ctes[cte_state].owner_state = state; x.ctes[cte_state].result = store();
                if cte.is_recursive { x.ctes[cte_state].frontier = store(); }
                if failure.status != 0 { return failure.status; }
                let body = inv + 1;
                let ready = invocation(b,accounting,x,plan,body,x.invocations[defining].outer,cte.root,meter,context,Poll); if ready != 0 { return fail(ready); }
                x.ctes[cte_state].body_invocation = body;
            }
            if x.ctes[cte_state].phase == 10 {
                let body = x.ctes[cte_state].body_invocation; let source = x.invocations[body].states + cte.root;
                loop {
                    let produced = advance(body,cte.root,depth + 1);
                    if produced > 1 { return produced; } if produced == 1 { break; }
                    if x.ctes[cte_state].rows == x.options.recursive_rows && cte.is_recursive { return fail(LIMIT,gs_error::RECURSION); }
                    var saved = append_output(x.ctes[cte_state].result,source,cte.root); if saved != 0 { return saved; }
                    if cte.is_recursive { saved = append_output(x.ctes[cte_state].frontier,source,cte.root); if saved != 0 { return saved; } }
                    x.ctes[cte_state].rows += 1;
                }
                let ready = reset_invocation(body); if ready != 0 { return ready; }
                x.ctes[cte_state].phase = if cte.is_recursive { 20 } else { 2 };
            }
            while x.ctes[cte_state].phase == 20 || x.ctes[cte_state].phase == 21 {
                let child_inv = x.ctes[cte_state].body_invocation;
                if x.ctes[cte_state].phase == 20 {
                    if gs_query_rows::count(rows,x.ctes[cte_state].frontier) == 0 {
                        let removed = drop(x.ctes[cte_state].frontier); if removed != 0 { return removed; }
                        x.ctes[cte_state].phase = 2; break;
                    }
                    if x.ctes[cte_state].iterations == x.options.recursive_iterations { return fail(LIMIT,gs_error::RECURSION); }
                    x.ctes[cte_state].iterations += 1;
                    let ready = invocation(b,accounting,x,plan,child_inv,x.invocations[defining].outer,cte.recursive_root,meter,context,Poll); if ready != 0 { return fail(ready); }
                    x.ctes[cte_state].next = store(); if failure.status != 0 { return failure.status; }
                    x.invocations[child_inv].recursive_cte = specification.cte; x.invocations[child_inv].frontier = x.ctes[cte_state].frontier;
                    x.ctes[cte_state].phase = 21;
                }
                let recursive_state = x.invocations[child_inv].states + cte.recursive_root;
                loop {
                    let produced = advance(child_inv,cte.recursive_root,depth + 1);
                    if produced > 1 { return produced; } if produced == 1 { break; }
                    if x.ctes[cte_state].rows == x.options.recursive_rows { return fail(LIMIT,gs_error::RECURSION); }
                    var ready = append_output(x.ctes[cte_state].result,recursive_state,cte.recursive_root); if ready != 0 { return ready; }
                    ready = append_output(x.ctes[cte_state].next,recursive_state,cte.recursive_root); if ready != 0 { return ready; }
                    x.ctes[cte_state].rows += 1;
                }
                var ready = reset_invocation(child_inv); if ready != 0 { return ready; }
                ready = drop(x.ctes[cte_state].frontier); if ready != 0 { return ready; }
                x.ctes[cte_state].frontier = x.ctes[cte_state].next; x.ctes[cte_state].next = gs_query_rows::Handle {};
                x.ctes[cte_state].phase = 20;
            }
            handle = x.ctes[cte_state].result;
        }
        if x.states[state].row >= gs_query_rows::count(rows,handle) { x.states[state].done = true; return 1; }
        let row = read(handle,x.states[state].row); if row.status != 0 { return row.status; }
        let root_fields = physical_fields(plan,cte.root,x.options.reference);
        let directory = if x.options.reference { gs_value::validate_directory_metered(row.bytes,meter,context,Poll) }
            else { gs_query_order::fast_directory(root_fields.count) };
        if !x.states[state].mapping_ready {
            let mapped = logical_positions(state,node_id); if mapped != 0 { return mapped; }
            for i in output_fields.count {
                let index = x.states[state].indices.start + i; let logical = x.indices[index];
                if logical >= cte.fields.count { return fail(MISUSE); }
                let origin = plan.ids[cte.fields.start + logical]; var column: i64 = 0;
                while column < root_fields.count && plan.ids[root_fields.start + column] != origin {
                    if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); } column += 1;
                }
                if column == root_fields.count { return fail(MISUSE); } x.indices[index] = column;
            }
        }
        clear_cells(x,state);
        for i in output_fields.count {
            let id = plan.ids[output_fields.start + i]; let column = x.indices[x.states[state].indices.start + i];
            let value = gs_value::decode_field_metered(row.bytes,directory,column,plan.fields[id].descriptor,meter,context,Poll);
            if value.status != 0 { return fail(value.status); }
            let ready = put(b,p,x,state,i,value.value,meter,context,Poll); if ready != 0 { return fail(ready); }
        }
        x.states[state].row += 1;
        return fail(encode(b,p,x,state,output_fields.count,meter,context,Poll));
    }
    fn partition_output(state: i64) -> i32 {
        if x.states[state].row >= gs_query_rows::count(rows,x.states[state].extra) { x.states[state].done = true; return 1; }
        let row = read(x.states[state].extra,x.states[state].row); if row.status != 0 { return row.status; }
        x.states[state].row += 1; return fail(copy_row(b,p,x,state,row.bytes,meter,context,Poll));
    }
    fn partitioned_join(inv: i64, node_id: i64, depth: i64) -> i32 {
        let base = x.invocations[inv].states; let state = base + node_id; let node = plan.nodes[node_id];
        let left = base + node.left; let right = base + node.right; let join = plan.joins[node.spec];
        let lc = schema_types(state,0,node.left); let rc = schema_types(state,lc + 1,node.right); let keys = join.left_keys.count;
        let lt = x.states[state].types.start; let rt = lt + lc + 1;
        x.types[lt + lc] = gs_value::Type {}; x.types[rt + rc] = gs_value::Type {};
        let is = x.states[state].indices.start; let split = is + x.states[state].indices.count;
        let lf = physical_fields(plan,node.left,false); let rf = physical_fields(plan,node.right,false);
        for i in keys {
            let lid = plan.ids[join.left_keys.start + i]; let rid = plan.ids[join.right_keys.start + i]; var l: i64 = 0; var r: i64 = 0;
            while l < lc && plan.fields[plan.ids[lf.start + l]].operand != plan.fields[lid].operand { l += 1; }
            while r < rc && plan.fields[plan.ids[rf.start + r]].operand != plan.fields[rid].operand { r += 1; }
            if l == lc || r == rc { return fail(MISUSE); } x.indices[is + i] = l; x.indices[split + i] = r;
        }
        let paired = ensure_pairs(state); if paired != 0 { return paired; }
        let first = x.states[state].pairs.start;
        var ready: i32 = 0;
        if x.states[state].phase == 10 {
            x.pairs[first].left = store(); x.pairs[first].right = store(); x.states[state].extra = store();
            if failure.status != 0 { return failure.status; }
            for i in gs_query_rows::count(rows,x.states[state].store) {
                let row = read(x.states[state].store,i); if row.status != 0 { return row.status; }
                clear_cells(x,right); ready = decode(right,row.bytes,x.types[rt..rt + rc],0);
                if ready == 0 { ready = put(b,p,x,right,rc,gs_value::Value { is_null: false, integer: i as i64 },meter,context,Poll); }
                if ready == 0 { ready = append(x.pairs[first].right,right,rc + 1); } if ready != 0 { return fail(ready); }
            }
            ready = drop(x.states[state].store); if ready != 0 { return ready; }
            x.states[state].phase = 31;
        }
        loop {
            let produced = advance(inv,node.left,depth + 1);
            if produced > 1 { return produced; } if produced == 1 { break; }
            let ordinal = gs_query_rows::count(rows,x.pairs[first].left);
            ready = collect_row(left,left); if ready != 0 { return ready; }
            ready = put(b,p,x,left,lc,gs_value::Value { is_null: false, integer: ordinal as i64 },meter,context,Poll);
            if ready == 0 { ready = append(x.pairs[first].left,left,lc + 1); } if ready != 0 { return fail(ready); }
        }
        let options = gs_query_join::Options { owner: x.owner, runtime: x.identity.runtime, invocation: x.identity.invocation,
            memory_bytes: x.options.memory_bytes, hard_row_bytes: x.options.hard_row_bytes,
            parent: x.options.temp_parent, key0: x.options.hash_key0, key1: x.options.hash_key1 };
        let capacity = x.options.memory_bytes as u64 / 64; let scratch = x.states[state].cells.start;
        fn residual<F>(ctx: C&, a: const u8[:], z: const u8[:], m: gs_work::Meter&) -> gs_equivalence::Equality {
            var ready = copy_row(b,p,x,left,a,m,ctx,F);
            if ready == 0 { ready = copy_row(b,p,x,right,z,m,ctx,F); }
            if ready == 0 { ready = join_row(inv,node_id,false,false); }
            if ready != 0 { return gs_equivalence::Equality { status: fail(ready) }; }
            if join.predicate < 0 { return gs_equivalence::Equality { truth: gs_equivalence::TRUE }; }
            let predicate = evaluate(join.predicate,state);
            return gs_equivalence::Equality { status: predicate.status,
                truth: if predicate.value.is_null { gs_equivalence::UNKNOWN } else if predicate.value.integer == 1 { gs_equivalence::TRUE } else { gs_equivalence::FALSE } };
        }
        fn emit<F>(ctx: C&, a: const u8[:], z: const u8[:], m: gs_work::Meter&) -> i32 {
            let output = append_output(x.states[state].extra,state,node_id); if output != 0 { return output; }
            if join.kind == gs_relational::INNER { return 0; }
            for side in 2 {
                if (side == 0 && join.kind == gs_relational::RIGHT) || (side == 1 && join.kind == gs_relational::LEFT) { continue; }
                let encoded = if side == 0 { a } else { z }; let column = if side == 0 { lc } else { rc };
                let directory = gs_value::validate_directory_metered(encoded,m,ctx,F);
                let identity = gs_value::decode_field_metered(encoded,directory,column,gs_value::Type {},m,ctx,F);
                if identity.status != 0 { return fail(identity.status); }
                if side == 1 {
                    let saved = mark_right(state,identity.value.integer as u64); if saved != 0 { return saved; }
                } else {
                    if x.states[state].auxiliary.runtime == 0 { x.states[state].auxiliary = store(); if failure.status != 0 { return failure.status; } }
                    x.states[state].marks_sorted = false;
                    let tag: gs_value::Value[2] = [gs_value::Value { is_null: false, integer: 0 },gs_value::Value { is_null: false, integer: identity.value.integer }];
                    let saved = disk(gs_query_rows::append(b,p,tracker,run,quota,rows,x.states[state].auxiliary,tag,x.options.temp_parent,m,ctx,io,F));
                    if saved != 0 { return saved; }
                }
            }
            return 0;
        }
        var pending: i64 = 1;
        while pending != 0 {
            let slot = first + pending - 1; let task = x.pairs[slot]; let count = gs_query_rows::count(rows,task.right);
            let strategy = gs_query_join::plan(count,task.parent_rows,capacity,task.depth);
            if strategy == gs_query_join::SPLIT {
                let a = gs_query_join::partition(b,p,tracker,run,quota,rows,task.left,options,task.depth + 1,
                    x.types[lt..lt + lc + 1],x.indices[is..is + keys],x.values[x.states[left].cells.start..x.states[left].cells.start + lc + 1],
                    x.values[scratch..scratch + keys],meter,context,io,Poll);
                x.pairs[slot].pending_left = a.children[0]; x.pairs[slot].pending_right = a.children[1];
                if disk(a.diagnostic) != 0 { return failure.status; }
                let z = gs_query_join::partition(b,p,tracker,run,quota,rows,task.right,options,task.depth + 1,
                    x.types[rt..rt + rc + 1],x.indices[split..split + keys],x.values[x.states[right].cells.start..x.states[right].cells.start + rc + 1],
                    x.values[scratch..scratch + keys],meter,context,io,Poll);
                let sibling = first + pending;
                x.pairs[sibling] = Pair { left: z.children[0], right: z.children[1] };
                if disk(z.diagnostic) != 0 { return failure.status; }
                ready = drop(x.pairs[slot].left); if ready == 0 { ready = drop(x.pairs[slot].right); } if ready != 0 { return ready; }
                x.pairs[slot] = Pair { left: a.children[0], right: z.children[0], depth: task.depth + 1, parent_rows: count };
                x.pairs[sibling] = Pair { left: a.children[1], right: z.children[1], depth: task.depth + 1, parent_rows: count };
                pending += 1; continue;
            }
            var use_hash = strategy == gs_query_join::HASH;
            if use_hash {
                var buckets: i64 = 1; while buckets < count as i64 * 2 { buckets *= 2; }
                let index = gs_query_join::open(b,hashes,x.owner,x.identity.runtime,x.identity.invocation,count as i64,buckets,
                    x.options.hash_key0,x.options.hash_key1,if join.null_safe { gs_equivalence::GROUPING } else { gs_equivalence::PREDICATE },
                    meter,context,Poll);
                if index.status != 0 && !hash_fallback(index) { return hash_failure(index); } use_hash = index.status == 0;
                x.states[state].hash = index.handle;
                if use_hash {
                    for i in count {
                        let row = read(task.right,i); if row.status != 0 { return row.status; }
                        ready = gs_query_join::insert(hashes,index.handle,row.bytes,i,x.types[rt..rt + rc + 1],
                            x.indices[split..split + keys],x.values[scratch..scratch + keys],meter,context,Poll);
                        if ready != 0 { return fail(ready); }
                    }
                    for i in gs_query_rows::count(rows,task.left) {
                        let row = read(task.left,i); if row.status != 0 { return row.status; }
                        var cursor = gs_query_join::begin(hashes,index.handle,row.bytes,x.types[lt..lt + lc + 1],x.indices[is..is + keys],
                            x.values[scratch..scratch + keys],meter,context,Poll);
                        if cursor.status != 0 { return fail(cursor.status); }
                        loop {
                            let candidate = gs_query_join::next(b,p,run,rows,hashes,index.handle,task.right,cursor,row.bytes,
                                x.types[lt..lt + lc + 1],x.types[rt..rt + rc + 1],x.indices[is..is + keys],x.indices[split..split + keys],meter,context,io,Poll);
                            if candidate.status != 0 { failure = retain(failure,Diagnostic { status: candidate.status, native_status: candidate.native_status, error: candidate.error }); return candidate.status; }
                            if candidate.end { break; }
                            let other = read(task.right,candidate.ordinal); if other.status != 0 { return other.status; }
                            let matched = residual(context,row.bytes,other.bytes,meter,Poll); if matched.status != 0 { return matched.status; }
                            if matched.truth == gs_equivalence::TRUE { ready = emit(context,row.bytes,other.bytes,meter,Poll); if ready != 0 { return ready; } }
                        }
                    }
                    ready = gs_query_join::close(b,hashes,x.states[state].hash); if ready != 0 { return fail(ready); }
                }
            }
            if !use_hash {
                let a = gs_query_join::external_sort(b,p,tracker,run,quota,rows,task.left,options,x.types[lt..lt + lc + 1],
                    x.indices[is..is + keys],x.values[x.states[left].cells.start..x.states[left].cells.start + lc + 1],x.states[state].previous,meter,context,io,Poll);
                x.pairs[slot].pending_left = if a.owned { a.store } else { gs_query_rows::Handle {} }; x.pairs[slot].pending_right = a.pending;
                if disk(a.diagnostic) != 0 { return failure.status; }
                if a.owned { ready = drop(x.pairs[slot].left); if ready != 0 { return ready; } x.pairs[slot].left = a.store; }
                x.pairs[slot].pending_left = gs_query_rows::Handle {}; x.pairs[slot].pending_right = gs_query_rows::Handle {};
                let z = gs_query_join::external_sort(b,p,tracker,run,quota,rows,task.right,options,x.types[rt..rt + rc + 1],
                    x.indices[split..split + keys],x.values[x.states[right].cells.start..x.states[right].cells.start + rc + 1],x.states[state].previous,meter,context,io,Poll);
                x.pairs[slot].pending_left = if z.owned { z.store } else { gs_query_rows::Handle {} }; x.pairs[slot].pending_right = z.pending;
                if disk(z.diagnostic) != 0 { return failure.status; }
                if z.owned { ready = drop(x.pairs[slot].right); if ready != 0 { return ready; } x.pairs[slot].right = z.store; }
                x.pairs[slot].pending_left = gs_query_rows::Handle {}; x.pairs[slot].pending_right = gs_query_rows::Handle {};
                ready = gs_query_join::merge_candidates(b,p,run,rows,x.pairs[slot].left,x.pairs[slot].right,options,
                    x.types[lt..lt + lc + 1],x.types[rt..rt + rc + 1],x.indices[is..is + keys],x.indices[split..split + keys],
                    if join.null_safe { gs_equivalence::GROUPING } else { gs_equivalence::PREDICATE },x.states[state].previous,meter,context,io,residual,emit,Poll);
                if ready != 0 { return fail(ready); }
            }
            if join.kind != gs_relational::INNER {
                ready = sort_markers(state); if ready != 0 { return ready; }
                for side in 2 {
                    if (side == 0 && join.kind == gs_relational::RIGHT) || (side == 1 && join.kind == gs_relational::LEFT) { continue; }
                    let handle = if side == 0 { x.pairs[slot].left } else { x.pairs[slot].right }; let child = if side == 0 { left } else { right };
                    for i in gs_query_rows::count(rows,handle) {
                        let row = read(handle,i); if row.status != 0 { return row.status; }
                        let directory = if x.options.reference { gs_value::validate_directory_metered(row.bytes,meter,context,Poll) }
                            else { gs_query_order::fast_directory(if side == 0 { lc + 1 } else { rc + 1 }) };
                        let identity = gs_value::decode_field_metered(row.bytes,directory,if side == 0 { lc } else { rc },gs_value::Type {},meter,context,Poll);
                        if identity.status != 0 { return fail(identity.status); }
                        let matched = marked(state,side,identity.value.integer as u64); if matched > 1 { return matched; }
                        if matched == 1 { continue; }
                        ready = copy_row(b,p,x,child,row.bytes,meter,context,Poll);
                        if ready == 0 { ready = join_row(inv,node_id,side == 1,side == 0); }
                        if ready == 0 { ready = append_output(x.states[state].extra,state,node_id); }
                        if ready != 0 { return fail(ready); }
                    }
                }
            }
            if x.states[state].bitmap_ready || join.kind == gs_relational::LEFT {
                ready = drop(x.states[state].auxiliary); if ready != 0 { return ready; } x.states[state].marks_sorted = false;
            }
            ready = drop(x.pairs[slot].left); if ready == 0 { ready = drop(x.pairs[slot].right); } if ready != 0 { return ready; }
            x.pairs[slot] = Pair {}; pending -= 1;
        }
        x.states[state].phase = 4; x.states[state].row = 0; return 0;
    }
    fn indexed_join(inv: i64, node_id: i64, depth: i64) -> i32 {
        let node = plan.nodes[node_id]; let union = node.kind == gs_relational::INDEX_UNION;
        let join = if union { gs_relational::Join {} } else { plan.joins[node.spec] };
        let base = x.invocations[inv].states;
        let state = base + node_id; let left = base + node.left; let right = base + node.right;
        if (join.kind != gs_relational::INNER && join.kind != gs_relational::LEFT) ||
           plan.nodes[node.right].kind != gs_relational::SCAN { return fail(MISUSE); }
        let inner = plan.sources[plan.nodes[node.right].spec];
        if (!union && inner.index_id == 0) || (union && (inner.index_id != 0 || inner.row_identity < 0)) { return fail(MISUSE); }
        loop {
            if x.states[state].phase == 0 || x.states[state].phase == 50 {
                let produced = advance(inv,node.left,depth + 1); if produced > 1 { return produced; }
                if produced == 1 { x.states[state].done = true; return 1; }
                let closed = close_subtree(inv,node.right); if closed != 0 { return closed; }
                let old = x.states[right];
                x.states[right] = State { cells: old.cells, types: old.types, keys: old.keys, indices: old.indices,
                    pairs: old.pairs, window_results: old.window_results, presences: old.presences, source_outer: left };
                x.states[state].matched = false; x.states[state].phase = 51;
            }
            let produced = advance(inv,node.right,depth + 1); if produced > 1 { return produced; }
            if produced == 1 {
                x.states[state].phase = 50;
                if !x.states[state].matched && join.kind == gs_relational::LEFT { return join_row(inv,node_id,false,true); }
                continue;
            }
            if union {
                // The lookup has one row and its schema is already exactly
                // what the union needs. Transfer the output slab, not its bytes.
                take_output(x,state,right);
                x.states[state].phase = 50;
                return 0;
            }
            let accepted = accept_pair(inv,node_id,true); if accepted.status != 0 { return accepted.status; }
            if accepted.truth != gs_equivalence::TRUE { continue; } x.states[state].matched = true; return 0;
        }
    }
    fn set_mapping(state: i64, node_id: i64, child: i64) -> i32 {
        let node = plan.nodes[node_id]; let selected = physical_fields(plan,node_id,x.options.reference);
        let input = plan.nodes[child]; let available = physical_fields(plan,child,x.options.reference);
        let start = x.states[state].indices.start + x.states[state].indices.count;
        for i in selected.count {
            let id = plan.ids[selected.start + i]; var logical: i64 = 0;
            while logical < node.fields.count && plan.ids[node.fields.start + logical] != id {
                if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); } logical += 1;
            }
            if logical == node.fields.count || logical >= input.fields.count { return fail(MISUSE); }
            let origin = plan.ids[input.fields.start + logical]; var physical: i64 = 0;
            while physical < available.count && plan.ids[available.start + physical] != origin {
                if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); } physical += 1;
            }
            if physical == available.count { return fail(MISUSE); } x.indices[start + i] = physical;
        }
        return 0;
    }
    fn set_collect(state: i64, source: i64, columns: i64) -> i32 {
        clear_cells(x,state); let input = bytes(b,p,x,source); if input.status != 0 { return fail(input.status); }
        var directory = x.states[source].output_directory;
        if x.options.reference || directory.values == 0 {
            directory = gs_value::validate_directory_metered(input.bytes,meter,context,Poll);
            if directory.status != 0 { return fail(directory.status); }
        }
        let ts = x.states[state].types.start; let is = x.states[state].indices.start + x.states[state].indices.count;
        for i in columns {
            let value = gs_value::decode_field_metered(input.bytes,directory,x.indices[is + i],x.types[ts + i],meter,context,Poll);
            if value.status != 0 { return fail(value.status); }
            let copied = put(b,p,x,state,i,value.value,meter,context,Poll); if copied != 0 { return fail(copied); }
        }
        return 0;
    }
    fn set_execute(inv: i64, node_id: i64, depth: i64) -> i32 {
        let node = plan.nodes[node_id]; let base = x.invocations[inv].states; let state = base + node_id;
        let operation = if node.kind == gs_relational::DISTINCT { gs_relational::UNION_DISTINCT } else { plan.sets[node.spec].kind };
        let columns = physical_fields(plan,node_id,x.options.reference).count;
        let membership = operation == gs_relational::INTERSECT || operation == gs_relational::EXCEPT;
        if x.states[state].phase == 0 {
            ordinary_types(state,node_id); let ts = x.states[state].types.start; let ks = x.states[state].keys.start; let is = x.states[state].indices.start;
            x.types[ts + columns] = gs_value::Type {};
            for i in columns {
                if !gs_work::spend(meter,context,1,Poll) { return fail(meter.status); }
                x.indices[is + i] = i; x.keys[ks + i] = gs_query_order::Key { column: i, nulls_first: true };
            }
            if operation != gs_relational::UNION_ALL {
                if x.options.reference {
                    x.states[state].store = store(); if membership { x.states[state].auxiliary = store(); }
                    if failure.status != 0 { return failure.status; }
                } else if x.states[state].presences.count == 0 {
                    let count = if membership { 2 } else { 1 };
                    let admitted = reserve_values(x.presences_vector,x.presences,accounting.presences,b,x.presences.len + count,meter,context,Poll);
                    if admitted != 0 { return fail(admitted); }
                    if !gs_work::spend(meter,context,count as u64 * 64,Poll) { return fail(meter.status); }
                    let start = x.presences.len;
                    for i in count { commit_value(x.presences_vector,x.presences,Presence {}); }
                    x.states[state].presences = gs_relational::Span { start,count };
                }
            }
            let mapped = set_mapping(state,node_id,if membership { node.right } else { node.left }); if mapped != 0 { return mapped; }
            if !x.options.reference && node.kind == gs_relational::DISTINCT && (columns == 1 || columns == 2) {
                var all_fast = true; var all_bigint = true;
                for i in columns {
                    if !gs_query_order::fast_key_tag(x.types[ts + i].tag) { all_fast = false; }
                    if x.types[ts + i].tag != gs_value::BIGINT { all_bigint = false; }
                }
                if all_fast {
                    x.states[state].distinct_int = columns as u8;
                    if all_bigint {
                        let sid = unwrap_direct_scan(inv,node.left);
                        if sid >= 0 && is_bigint_only(plan.nodes[sid].required) {
                            x.states[state].batch_scan = sid;
                        }
                    }
                }
            }
            x.states[state].phase = if membership { 10 } else { 1 };
        }
        if x.states[state].phase == 10 {
            loop {
                let produced = advance(inv,node.right,depth + 1); if produced > 1 { return produced; } if produced == 1 { break; }
                var ready = set_collect(state,base + node.right,columns); if ready != 0 { return ready; }
                if x.options.reference { ready = append(x.states[state].auxiliary,state,columns); }
                else {
                    ready = presence_candidate(state,x.states[state].presences.start + 1,columns);
                    if ready == 0 { ready = presence_add(state,x.states[state].presences.start + 1,columns); }
                    if ready == 1 { ready = 0; }
                }
                if ready != 0 { return ready; }
            }
            let mapped = set_mapping(state,node_id,node.left); if mapped != 0 { return mapped; } x.states[state].phase = 1;
        }
        if x.states[state].batch_scan >= 0 {
            let sid = x.states[state].batch_scan; let scan_st = base + sid;
            let pr = x.states[state].presences.start;
            let ts = x.states[state].types.start; let im = x.states[state].indices.start + x.states[state].indices.count;
            let c0 = x.indices[im]; let c1 = if columns == 2 { x.indices[im + 1] } else { 0 };
            var vals: i64[3] = [0;3]; var pres: u8[3] = [0;3]; var rbuf: u8[64] = [0;64];
            loop {
                if x.states[state].batch_pos >= x.states[state].batch_rows {
                    let pulled = pull_scan_batch(inv,sid,Demand { rows: 128, columnar: true });
                    if pulled.diagnostic.status != 0 { return pulled.diagnostic.status; }
                    if pulled.done { x.states[state].done = true; return 1; }
                    if pulled.batch_rows > 0 {
                        x.states[state].batch_pos = 0; x.states[state].batch_rows = pulled.batch_rows;
                        x.states[state].batch_cols = pulled.batch_cols; x.states[state].batch_stride = pulled.batch_stride;
                    } else {
                        let input = bytes(b,p,x,scan_st); if input.status != 0 { return fail(input.status); }
                        let dir = x.states[scan_st].output_directory;
                        let k0, p0 = decode_bigint_fast(input.bytes,dir,c0);
                        var k1: i64 = 0; var p1 = true;
                        if columns == 2 { k1, p1 = decode_bigint_fast(input.bytes,dir,c1); }
                        if x.states[state].distinct_int != 0 {
                            if x.presences[pr].hash.runtime != 0 {
                                let found = if columns == 1 {
                                    gs_query_join::find_int1(hashes,x.presences[pr].hash,k0,!p0,meter,context,Poll)
                                } else {
                                    gs_query_join::find_int2(hashes,x.presences[pr].hash,k0,!p0,k1,!p1,meter,context,Poll)
                                };
                                if found.status != 0 { return fail(found.status); }
                                if !found.end { continue; }
                            }
                            vals[0] = k0; pres[0] = if p0 { 1 } else { 0 };
                            vals[1] = k1; pres[1] = if p1 { 1 } else { 0 };
                            let maximum = x.options.memory_bytes / 64; let capacity = x.presences[pr].capacity;
                            let cur_count = if x.presences[pr].active.runtime == 0 { 0 } else { gs_query_rows::count(rows,x.presences[pr].active) };
                            if x.presences[pr].active.runtime != 0 && cur_count == capacity as u64 {
                                if capacity < maximum {
                                    let grown = presence_directory(pr,min(capacity * 2,maximum));
                                    if grown != 0 { return grown; }
                                } else {
                                    let flushed = presence_flush(state,pr,columns);
                                    if flushed != 0 { return flushed; }
                                    x.states[state].distinct_int = 0;
                                }
                            }
                            if x.states[state].distinct_int != 0 {
                                if x.presences[pr].hash.runtime == 0 {
                                    let ready = presence_directory(pr,if capacity == 0 { 16 } else { capacity });
                                    if ready != 0 { return ready; }
                                    x.presences[pr].active = store(); if failure.status != 0 { return failure.status; }
                                }
                                let ordinal = gs_query_rows::count(rows,x.presences[pr].active);
                                vals[columns] = ordinal as i64; pres[columns] = 1;
                                let alen = encode_bigint_row(rbuf,vals,pres,columns + 1);
                                let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.presences[pr].active,
                                    rbuf[..alen],x.types[ts..ts + columns + 1],x.options.temp_parent,meter,context,io,Poll));
                                if saved != 0 { return saved; }
                                let inserted = if columns == 1 {
                                    gs_query_join::insert_int1(hashes,x.presences[pr].hash,k0,!p0,ordinal,meter,context,Poll)
                                } else {
                                    gs_query_join::insert_int2(hashes,x.presences[pr].hash,k0,!p0,k1,!p1,ordinal,meter,context,Poll)
                                };
                                if inserted != 0 { return fail(inserted); }
                                return fail(write_bigint_output(b,p,x,state,vals,pres,columns,meter,context,Poll));
                            }
                        }
                        clear_cells(x,state);
                        var r0 = put(b,p,x,state,0,gs_value::Value { descriptor: x.types[ts], is_null: !p0, integer: k0 },meter,context,Poll);
                        if r0 == 0 && columns == 2 { r0 = put(b,p,x,state,1,gs_value::Value { descriptor: x.types[ts + 1], is_null: !p1, integer: k1 },meter,context,Poll); }
                        if r0 != 0 { return fail(r0); }
                        var ready = presence_candidate(state,pr,columns); if ready != 0 { return ready; }
                        let seen = presence_add(state,pr,columns); if seen > 1 { return seen; }
                        if seen == 0 { return fail(encode(b,p,x,state,columns,meter,context,Poll)); }
                        continue;
                    }
                }
                let view = gs_slab::view(p,b,x.states[scan_st].output);
                if view.status != 0 { return fail(view.status); }
                let buf = view.bytes; let stride = x.states[state].batch_stride;
                let nbase = x.states[state].batch_cols * stride * 8;
                let b_rows = x.states[state].batch_rows;
                let vb0 = c0 * stride * 8; let nb0 = nbase + c0 * stride;
                let vb1 = c1 * stride * 8; let nb1 = nbase + c1 * stride;
                var pos = x.states[state].batch_pos;
                while pos < b_rows {
                    let r = pos; pos += 1;
                    let p0 = buf[nb0 + r] != 0;
                    let k0 = if p0 { gs_page::read_u64(buf,vb0 + r * 8) as! i64 } else { 0 };
                    var k1: i64 = 0; var p1 = true;
                    if columns == 2 {
                        p1 = buf[nb1 + r] != 0;
                        k1 = if p1 { gs_page::read_u64(buf,vb1 + r * 8) as! i64 } else { 0 };
                    }
                    if x.states[state].distinct_int != 0 {
                        if x.presences[pr].hash.runtime != 0 {
                            let found = if columns == 1 {
                                gs_query_join::find_int1(hashes,x.presences[pr].hash,k0,!p0,meter,context,Poll)
                            } else {
                                gs_query_join::find_int2(hashes,x.presences[pr].hash,k0,!p0,k1,!p1,meter,context,Poll)
                            };
                            if found.status != 0 { x.states[state].batch_pos = pos; return fail(found.status); }
                            if !found.end { continue; }
                        }
                        x.states[state].batch_pos = pos;
                        vals[0] = k0; pres[0] = if p0 { 1 } else { 0 };
                        vals[1] = k1; pres[1] = if p1 { 1 } else { 0 };
                        let maximum = x.options.memory_bytes / 64; let capacity = x.presences[pr].capacity;
                        let cur_count = if x.presences[pr].active.runtime == 0 { 0 } else { gs_query_rows::count(rows,x.presences[pr].active) };
                        if x.presences[pr].active.runtime != 0 && cur_count == capacity as u64 {
                            if capacity < maximum {
                                let grown = presence_directory(pr,min(capacity * 2,maximum));
                                if grown != 0 { return grown; }
                            } else {
                                let flushed = presence_flush(state,pr,columns);
                                if flushed != 0 { return flushed; }
                                x.states[state].distinct_int = 0;
                            }
                        }
                        if x.states[state].distinct_int != 0 {
                            if x.presences[pr].hash.runtime == 0 {
                                let ready = presence_directory(pr,if capacity == 0 { 16 } else { capacity });
                                if ready != 0 { return ready; }
                                x.presences[pr].active = store(); if failure.status != 0 { return failure.status; }
                            }
                            let ordinal = gs_query_rows::count(rows,x.presences[pr].active);
                            vals[columns] = ordinal as i64; pres[columns] = 1;
                            let alen = encode_bigint_row(rbuf,vals,pres,columns + 1);
                            let saved = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.presences[pr].active,
                                rbuf[..alen],x.types[ts..ts + columns + 1],x.options.temp_parent,meter,context,io,Poll));
                            if saved != 0 { return saved; }
                            let inserted = if columns == 1 {
                                gs_query_join::insert_int1(hashes,x.presences[pr].hash,k0,!p0,ordinal,meter,context,Poll)
                            } else {
                                gs_query_join::insert_int2(hashes,x.presences[pr].hash,k0,!p0,k1,!p1,ordinal,meter,context,Poll)
                            };
                            if inserted != 0 { return fail(inserted); }
                            return fail(write_bigint_output(b,p,x,state,vals,pres,columns,meter,context,Poll));
                        }
                    }
                    x.states[state].batch_pos = pos;
                    clear_cells(x,state);
                    var r0 = put(b,p,x,state,0,gs_value::Value { descriptor: x.types[ts], is_null: !p0, integer: k0 },meter,context,Poll);
                    if r0 == 0 && columns == 2 { r0 = put(b,p,x,state,1,gs_value::Value { descriptor: x.types[ts + 1], is_null: !p1, integer: k1 },meter,context,Poll); }
                    if r0 != 0 { return fail(r0); }
                    var ready = presence_candidate(state,pr,columns); if ready != 0 { return ready; }
                    let seen = presence_add(state,pr,columns); if seen > 1 { return seen; }
                    if seen == 0 { return fail(encode(b,p,x,state,columns,meter,context,Poll)); }
                }
                x.states[state].batch_pos = pos;
            }
        }
        loop {
            let child = if x.states[state].phase == 1 { node.left } else { node.right };
            let produced = advance(inv,child,depth + 1); if produced > 1 { return produced; }
            if produced == 1 {
                if node.kind == gs_relational::SET && x.states[state].phase == 1 &&
                   (operation == gs_relational::UNION_ALL || operation == gs_relational::UNION_DISTINCT) {
                    let mapped = set_mapping(state,node_id,node.right); if mapped != 0 { return mapped; } x.states[state].phase = 2; continue;
                }
                x.states[state].done = true; return 1;
            }
            if x.states[state].distinct_int != 0 {
                let pr = x.states[state].presences.start;
                let src = base + child;
                let input = bytes(b,p,x,src); if input.status != 0 { return fail(input.status); }
                var dir = x.states[src].output_directory;
                if dir.values == 0 { dir = gs_query_order::fast_directory(gs_page::read_u16(input.bytes,0) as i64); }
                let ts = x.states[state].types.start; let im = x.states[state].indices.start + x.states[state].indices.count;
                let v0 = gs_value::decode_field_metered(input.bytes,dir,x.indices[im],x.types[ts],meter,context,Poll);
                if v0.status != 0 { return fail(v0.status); }
                var v1 = gs_value::ValueResult {};
                if columns == 2 {
                    v1 = gs_value::decode_field_metered(input.bytes,dir,x.indices[im + 1],x.types[ts + 1],meter,context,Poll);
                    if v1.status != 0 { return fail(v1.status); }
                }
                if x.presences[pr].hash.runtime != 0 {
                    let found = if columns == 1 {
                        gs_query_join::find_int1(hashes,x.presences[pr].hash,v0.value.integer,v0.value.is_null,meter,context,Poll)
                    } else {
                        gs_query_join::find_int2(hashes,x.presences[pr].hash,v0.value.integer,v0.value.is_null,v1.value.integer,v1.value.is_null,meter,context,Poll)
                    };
                    if found.status != 0 { return fail(found.status); }
                    if !found.end { continue; }
                }
                let maximum = x.options.memory_bytes / 64;
                let capacity = x.presences[pr].capacity;
                let cur_count = if x.presences[pr].active.runtime == 0 { 0 } else { gs_query_rows::count(rows,x.presences[pr].active) };
                if x.presences[pr].active.runtime != 0 && cur_count == capacity as u64 {
                    if capacity < maximum {
                        let grown = presence_directory(pr,min(capacity * 2,maximum));
                        if grown != 0 { return grown; }
                    } else {
                        let flushed = presence_flush(state,pr,columns);
                        if flushed != 0 { return flushed; }
                        x.states[state].distinct_int = 0;
                    }
                }
                if x.states[state].distinct_int != 0 {
                    if x.presences[pr].hash.runtime == 0 {
                        let ready = presence_directory(pr,if capacity == 0 { 16 } else { capacity });
                        if ready != 0 { return ready; }
                        x.presences[pr].active = store(); if failure.status != 0 { return failure.status; }
                    }
                    let ordinal = gs_query_rows::count(rows,x.presences[pr].active);
                    clear_cells(x,state);
                    var r0 = put(b,p,x,state,0,v0.value,meter,context,Poll);
                    if r0 == 0 && columns == 2 { r0 = put(b,p,x,state,1,v1.value,meter,context,Poll); }
                    if r0 == 0 { r0 = put(b,p,x,state,columns,gs_value::Value { is_null: false, integer: ordinal as i64 },meter,context,Poll); }
                    if r0 != 0 { return fail(r0); }
                    let appended = append(x.presences[pr].active,state,columns + 1);
                    if appended != 0 { return appended; }
                    let inserted = if columns == 1 {
                        gs_query_join::insert_int1(hashes,x.presences[pr].hash,v0.value.integer,v0.value.is_null,ordinal,meter,context,Poll)
                    } else {
                        gs_query_join::insert_int2(hashes,x.presences[pr].hash,v0.value.integer,v0.value.is_null,v1.value.integer,v1.value.is_null,ordinal,meter,context,Poll)
                    };
                    if inserted != 0 { return fail(inserted); }
                    return fail(encode(b,p,x,state,columns,meter,context,Poll));
                }
            }
            var ready = set_collect(state,base + child,columns); if ready != 0 { return ready; }
            if operation != gs_relational::UNION_ALL {
                if !x.options.reference {
                    ready = presence_candidate(state,x.states[state].presences.start,columns); if ready != 0 { return ready; }
                }
                if membership {
                    let found = if x.options.reference { member(x.states[state].auxiliary,state,columns) }
                        else { presence_lookup(state,x.states[state].presences.start + 1,columns) };
                    if found > 1 { return found; } if (operation == gs_relational::INTERSECT) != (found == 1) { continue; }
                }
                let seen = if x.options.reference { member(x.states[state].store,state,columns) }
                    else { presence_add(state,x.states[state].presences.start,columns) };
                if seen > 1 { return seen; } if seen == 1 { continue; }
                if x.options.reference { ready = append(x.states[state].store,state,columns); if ready != 0 { return ready; } }
            }
            return fail(encode(b,p,x,state,columns,meter,context,Poll));
        }
    }
    recursive fn blocking(inv: i64, node_id: i64, depth: i64) -> i32 {
        let base = x.invocations[inv].states; let state = base + node_id; let node = plan.nodes[node_id];
        let left = base + node.left; let right = base + node.right;
        let projected = physical_fields(plan,node_id,x.options.reference);
        if node.kind == gs_relational::JOIN {
            let join = plan.joins[node.spec];
            if !x.options.reference && join.access_path == gs_relational::INDEXED { return indexed_join(inv,node_id,depth); }
            if x.states[state].phase == 4 { return partition_output(state); }
            if x.states[state].phase == 31 {
                let ready = partitioned_join(inv,node_id,depth); if ready != 0 { return ready; } return partition_output(state);
            }
            if x.states[state].phase == 0 {
                x.states[state].store = store(); x.states[state].auxiliary = store();
                if failure.status != 0 { return failure.status; }
                let can_stream_build = !x.options.reference && join.access_path == gs_relational::HASH &&
                    join.kind == gs_relational::INNER && join.left_keys.count == 1 && !join.null_safe &&
                    unwrap_direct_scan(inv,node.right) >= 0 &&
                    is_bigint_only(physical_fields(plan,node.left,false)) &&
                    is_bigint_only(physical_fields(plan,node.right,false)) &&
                    physical_fields(plan,node.right,false).count <= 2;
                x.states[state].phase = if can_stream_build { 10 } else { 40 };
            }
            if x.states[state].phase == 40 {
                let produced = advance(inv,node.left,depth + 1); if produced > 1 { return produced; }
                x.states[state].empty_left = produced == 1;
                if produced == 1 && join.kind != gs_relational::RIGHT && join.kind != gs_relational::FULL { x.states[state].done = true; return 1; }
                x.states[state].matched = false; x.states[state].phase = 41;
            }
            if x.states[state].phase == 41 {
                loop {
                    let produced = advance(inv,node.right,depth + 1); if produced > 1 { return produced; }
                    if produced == 1 {
                        if x.states[state].empty_left { x.states[state].done = true; return 1; }
                        x.states[state].phase = 10;
                        if !x.states[state].matched && (join.kind == gs_relational::LEFT || join.kind == gs_relational::FULL) { return join_row(inv,node_id,false,true); }
                        break;
                    }
                    if x.states[state].empty_left { return join_row(inv,node_id,true,false); }
                    let ordinal = gs_query_rows::count(rows,x.states[state].store);
                    let saved = append_output(x.states[state].store,right,node.right); if saved != 0 { return saved; }
                    let accepted = accept_pair(inv,node_id,true); if accepted.status != 0 { return accepted.status; }
                    if accepted.truth != gs_equivalence::TRUE { continue; } x.states[state].matched = true;
                    if join.kind == gs_relational::RIGHT || join.kind == gs_relational::FULL {
                        let marked = mark_right(state,ordinal); if marked != 0 { return marked; }
                    }
                    return 0;
                }
            }
            if x.states[state].phase == 10 {
                let key_count = join.left_keys.count;
                var stream_built = false;
                if !x.options.reference && join.access_path == gs_relational::HASH &&
                   join.kind == gs_relational::INNER && key_count == 1 && !join.null_safe &&
                   gs_query_rows::count(rows,x.states[state].store) == 0 {
                    let bscan = unwrap_direct_scan(inv,node.right);
                    let left_fields = physical_fields(plan,node.left,false);
                    let right_fields = physical_fields(plan,node.right,false);
                    if bscan >= 0 && is_bigint_only(left_fields) && is_bigint_only(right_fields) &&
                       right_fields.count <= 2 && plan.nodes[bscan].required.count == right_fields.count {
                        let start = x.states[state].indices.start; let split = start + x.states[state].indices.count;
                        let left_id = plan.ids[join.left_keys.start]; let right_id = plan.ids[join.right_keys.start];
                        var l: i64 = 0; var r: i64 = 0;
                        while l < left_fields.count && plan.fields[plan.ids[left_fields.start + l]].operand != plan.fields[left_id].operand { l += 1; }
                        while r < right_fields.count && plan.fields[plan.ids[right_fields.start + r]].operand != plan.fields[right_id].operand { r += 1; }
                        if l < left_fields.count && r < right_fields.count {
                            x.indices[start] = l; x.indices[split] = r;
                            let left_count = schema_types(state,0,node.left); let rcount = schema_types(state,left_count,node.right);
                            let lt0 = x.states[state].types.start; let ts = lt0 + left_count;
                            let lk_type = x.types[lt0 + l]; let rk_type = x.types[ts + r];
                            let max_build = x.options.memory_bytes as i64 / 64;
                            if lk_type.tag == gs_value::BIGINT && rk_type.tag == gs_value::BIGINT && max_build >= 64 {
                                let est = plan.nodes[node.right].estimated_rows;
                                var want: i64 = 1024;
                                if est > 64 && est < 1048576 { want = est as i64; }
                                var b_cap: i64 = 64;
                                while b_cap < want && b_cap < max_build { b_cap *= 2; }
                                if b_cap > max_build { b_cap = max_build; }
                                var buckets: i64 = 1; while buckets < b_cap * 2 { buckets *= 2; }
                                let opened_h = gs_query_join::open(b,hashes,x.owner,x.identity.runtime,x.identity.invocation,
                                    b_cap,buckets,x.options.hash_key0,x.options.hash_key1,gs_equivalence::PREDICATE,meter,context,Poll);
                                if opened_h.status != 0 && !hash_fallback(opened_h) { return hash_failure(opened_h); }
                                if opened_h.status == 0 {
                                    var b_hash = opened_h.handle;
                                    var b_used: i64 = 0;
                                    var overflowed = false;
                                    let bscan_st = base + bscan;
                                    let rcol = r;
                                    let inline_other: i64 = if rcount == 2 { 1 - rcol } else { -1 };
                                    var bvals: i64[8] = [0;8]; var bpres: u8[8] = [0;8]; var brbuf: u8[128] = [0;128];
                                    fn spill_stream_build() -> i32 {
                                        let n_ent = gs_query_join::entry_count(hashes,b_hash);
                                        for ei in n_ent {
                                            let ent = gs_query_join::entry_at(hashes,b_hash,ei);
                                            bvals[rcol] = ent.key1; bpres[rcol] = if (ent.key_flags & 2) != 0 { 0 } else { 1 };
                                            if inline_other >= 0 {
                                                bvals[inline_other] = ent.key2;
                                                bpres[inline_other] = if (ent.key_flags & 8) != 0 { 0 } else { 1 };
                                            }
                                            let blen = encode_bigint_row(brbuf,bvals,bpres,rcount);
                                            let sv = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                                brbuf[..blen],x.types[ts..ts + rcount],x.options.temp_parent,meter,context,io,Poll));
                                            if sv != 0 { let _ = gs_query_join::close(b,hashes,b_hash); return sv; }
                                        }
                                        let cl = gs_query_join::close(b,hashes,b_hash);
                                        if cl != 0 { return fail(cl); }
                                        return 0;
                                    }
                                    fn ensure_build_cap(need: i64) -> i32 {
                                        if b_used + need <= b_cap { return 0; }
                                        if b_used + need > max_build { overflowed = true; return spill_stream_build(); }
                                        var next_cap = b_cap * 2;
                                        while next_cap < b_used + need && next_cap < max_build { next_cap *= 2; }
                                        if next_cap > max_build { next_cap = max_build; }
                                        var nbuck: i64 = 1; while nbuck < next_cap * 2 { nbuck *= 2; }
                                        let fr = gs_query_join::open(b,hashes,x.owner,x.identity.runtime,x.identity.invocation,
                                            next_cap,nbuck,x.options.hash_key0,x.options.hash_key1,gs_equivalence::PREDICATE,meter,context,Poll);
                                        if fr.status != 0 {
                                            if hash_fallback(fr) { overflowed = true; return spill_stream_build(); }
                                            let _ = gs_query_join::close(b,hashes,b_hash);
                                            return hash_failure(fr);
                                        }
                                        let cp = gs_query_join::rehash(hashes,b_hash,fr.handle,meter,context,Poll);
                                        if cp != 0 {
                                            let _ = gs_query_join::close(b,hashes,fr.handle);
                                            let _ = gs_query_join::close(b,hashes,b_hash);
                                            return fail(cp);
                                        }
                                        let cl = gs_query_join::close(b,hashes,b_hash);
                                        if cl != 0 { let _ = gs_query_join::close(b,hashes,fr.handle); return fail(cl); }
                                        b_hash = fr.handle; b_cap = next_cap;
                                        return 0;
                                    }
                                    loop {
                                        let pulled = pull_scan_batch(inv,bscan,Demand { rows: 128, columnar: true });
                                        if pulled.diagnostic.status != 0 { let _ = gs_query_join::close(b,hashes,b_hash); return pulled.diagnostic.status; }
                                        if pulled.done { break; }
                                        if pulled.batch_rows > 0 {
                                            let gr = ensure_build_cap(pulled.batch_rows);
                                            if gr != 0 { return gr; }
                                            let bv = gs_slab::view(p,b,x.states[bscan_st].output);
                                            if bv.status != 0 {
                                                if !overflowed { let _ = gs_query_join::close(b,hashes,b_hash); }
                                                return fail(bv.status);
                                            }
                                            let bbuf = bv.bytes; let stride = pulled.batch_stride;
                                            let nbase = rcount * stride * 8;
                                            if overflowed {
                                                for ri in pulled.batch_rows {
                                                    for c in rcount {
                                                        bpres[c] = bbuf[nbase + c * stride + ri];
                                                        bvals[c] = gs_page::read_u64(bbuf,(c * stride + ri) * 8) as! i64;
                                                    }
                                                    let blen = encode_bigint_row(brbuf,bvals,bpres,rcount);
                                                    let sv = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                                        brbuf[..blen],x.types[ts..ts + rcount],x.options.temp_parent,meter,context,io,Poll));
                                                    if sv != 0 { return sv; }
                                                }
                                                break;
                                            }
                                            for ri in pulled.batch_rows {
                                                let kp = bbuf[nbase + rcol * stride + ri] != 0;
                                                if !kp { continue; }
                                                let kv = gs_page::read_u64(bbuf,(rcol * stride + ri) * 8) as! i64;
                                                var added: i32 = 0;
                                                if inline_other >= 0 {
                                                    let op = bbuf[nbase + inline_other * stride + ri] != 0;
                                                    let ov = if op { gs_page::read_u64(bbuf,(inline_other * stride + ri) * 8) as! i64 } else { 0 };
                                                    added = gs_query_join::insert_int1_val(hashes,b_hash,kv,false,ov,!op,b_used as u64,meter,context,Poll);
                                                } else {
                                                    added = gs_query_join::insert_int1(hashes,b_hash,kv,false,b_used as u64,meter,context,Poll);
                                                }
                                                if added != 0 { let _ = gs_query_join::close(b,hashes,b_hash); return fail(added); }
                                                b_used += 1;
                                            }
                                        } else {
                                            let gr = ensure_build_cap(1);
                                            if gr != 0 { return gr; }
                                            let row = bytes(b,p,x,bscan_st);
                                            if row.status != 0 {
                                                if !overflowed { let _ = gs_query_join::close(b,hashes,b_hash); }
                                                return fail(row.status);
                                            }
                                            if overflowed {
                                                let sv = disk(gs_query_rows::append_raw(b,p,tracker,run,quota,rows,x.states[state].store,
                                                    row.bytes,x.types[ts..ts + rcount],x.options.temp_parent,meter,context,io,Poll));
                                                if sv != 0 { return sv; }
                                                break;
                                            }
                                            let rdir = gs_query_order::fast_directory(rcount);
                                            let kv, kok = decode_bigint_fast(row.bytes,rdir,rcol);
                                            if kok {
                                                var added: i32 = 0;
                                                if inline_other >= 0 {
                                                    let ov, ook = decode_bigint_fast(row.bytes,rdir,inline_other);
                                                    added = gs_query_join::insert_int1_val(hashes,b_hash,kv,false,ov,!ook,b_used as u64,meter,context,Poll);
                                                } else {
                                                    added = gs_query_join::insert_int1(hashes,b_hash,kv,false,b_used as u64,meter,context,Poll);
                                                }
                                                if added != 0 { let _ = gs_query_join::close(b,hashes,b_hash); return fail(added); }
                                                b_used += 1;
                                            }
                                        }
                                    }
                                    if !overflowed {
                                        x.states[bscan_st].done = true;
                                        if bscan_st != right { x.states[right].done = true; }
                                        x.states[state].hash = b_hash;
                                        x.states[state].join_int1 = true;
                                        x.states[state].join_inline_col = inline_other as i8;
                                        x.states[state].join_no_store = true;
                                        let ps = unwrap_direct_scan(inv,node.left);
                                        if ps >= 0 && plan.nodes[ps].required.count == left_fields.count {
                                            x.states[state].batch_scan = ps;
                                        }
                                        stream_built = true;
                                    }
                                }
                            }
                        }
                    }
                }
                if !stream_built {
                let ready = materialize(inv,node.right,x.states[state].store);
                if ready != 0 { return ready; }
                let build_count = gs_query_rows::count(rows,x.states[state].store);
                if join.kind == gs_relational::RIGHT || join.kind == gs_relational::FULL {
                    let ready = prepare_bitmap(state,build_count); if ready != 0 { return ready; }
                }
                if !x.options.reference && join.access_path == gs_relational::HASH && key_count > 0 && build_count > x.options.memory_bytes as u64 / 64 {
                    let ready = partitioned_join(inv,node_id,depth); if ready != 0 { return ready; } return partition_output(state);
                }
                if !x.options.reference && join.access_path == gs_relational::HASH && key_count > 0 && build_count <= x.options.memory_bytes as u64 / 64 {
                    let left_fields = physical_fields(plan,node.left,false); let right_fields = physical_fields(plan,node.right,false);
                    let start = x.states[state].indices.start; let split = start + x.states[state].indices.count;
                    for i in key_count {
                        let left_id = plan.ids[join.left_keys.start + i]; let right_id = plan.ids[join.right_keys.start + i];
                        var l: i64 = 0; var r: i64 = 0;
                        while l < left_fields.count && plan.fields[plan.ids[left_fields.start + l]].operand != plan.fields[left_id].operand { l += 1; }
                        while r < right_fields.count && plan.fields[plan.ids[right_fields.start + r]].operand != plan.fields[right_id].operand { r += 1; }
                        if l == left_fields.count || r == right_fields.count { return fail(MISUSE); }
                        x.indices[start + i] = l; x.indices[split + i] = r;
                    }
                    var buckets: i64 = 1; while buckets < build_count as i64 * 2 { buckets *= 2; }
                    let index = gs_query_join::open(b,hashes,x.owner,x.identity.runtime,x.identity.invocation,
                        build_count as i64,buckets,x.options.hash_key0,x.options.hash_key1,
                        if join.null_safe { gs_equivalence::GROUPING } else { gs_equivalence::PREDICATE },meter,context,Poll);
                    if index.status != 0 && !hash_fallback(index) { return hash_failure(index); }
                    x.states[state].hash = index.handle;
                    if index.status == 0 {
                        let left_count = schema_types(state,0,node.left); let count = schema_types(state,left_count,node.right);
                        let lt0 = x.states[state].types.start; let ts = lt0 + left_count; let scratch = x.states[state].cells.start;
                        let lk_type = x.types[lt0 + x.indices[start]]; let rk_type = x.types[ts + x.indices[split]];
                        let fast_int = key_count == 1 && lk_type.tag == rk_type.tag &&
                            gs_query_order::fast_key_tag(lk_type.tag) &&
                            (lk_type.tag != gs_value::DECIMAL || lk_type.scale == rk_type.scale);
                        x.states[state].join_int1 = fast_int;
                        if fast_int {
                            let rdir = gs_query_order::fast_directory(count);
                            let rcol = x.indices[split];
                            let inline_other = if rk_type.tag == gs_value::BIGINT && count == 2 && is_bigint_only(right_fields) { 1 - rcol } else { -1 };
                            x.states[state].join_inline_col = inline_other as i8;
                            for i in build_count {
                                let row = read(x.states[state].store,i); if row.status != 0 { return row.status; }
                                if rk_type.tag == gs_value::BIGINT {
                                    let kv, kok = decode_bigint_fast(row.bytes,rdir,rcol);
                                    if inline_other >= 0 {
                                        let ov, ook = decode_bigint_fast(row.bytes,rdir,inline_other);
                                        let added = gs_query_join::insert_int1_val(hashes,index.handle,kv,!kok,ov,!ook,i,meter,context,Poll);
                                        if added != 0 { return fail(added); }
                                    } else {
                                        let added = gs_query_join::insert_int1(hashes,index.handle,kv,!kok,i,meter,context,Poll);
                                        if added != 0 { return fail(added); }
                                    }
                                } else {
                                    let kv = gs_value::decode_field_metered(row.bytes,rdir,rcol,rk_type,meter,context,Poll);
                                    if kv.status != 0 { return fail(kv.status); }
                                    let added = gs_query_join::insert_int1(hashes,index.handle,kv.value.integer,kv.value.is_null,i,meter,context,Poll);
                                    if added != 0 { return fail(added); }
                                }
                            }
                            if lk_type.tag == gs_value::BIGINT && is_bigint_only(left_fields) {
                                let ps = unwrap_direct_scan(inv,node.left);
                                if ps >= 0 && plan.nodes[ps].required.count == left_fields.count {
                                    x.states[state].batch_scan = ps;
                                }
                            }
                        } else {
                            for i in build_count {
                                let row = read(x.states[state].store,i); if row.status != 0 { return row.status; }
                                let added = gs_query_join::insert(hashes,index.handle,row.bytes,i,x.types[ts..ts + count],
                                    x.indices[split..split + key_count],x.values[scratch..scratch + key_count],meter,context,Poll);
                                if added != 0 { return fail(added); }
                            }
                        }
                    }
                }
                }
                x.states[state].phase = 1;
            }
            loop {
                if x.states[state].phase == 1 {
                    if x.states[state].batch_scan >= 0 && x.states[state].hash.runtime != 0 && x.states[state].join_int1 {
                        let ps = x.states[state].batch_scan; let p_st = base + ps;
                        let is = x.states[state].indices.start; let lcol = x.indices[is];
                        let outer_left = join.kind == gs_relational::LEFT || join.kind == gs_relational::FULL;
                        var matched_probe = false;
                        while !matched_probe {
                            if x.states[state].batch_pos >= x.states[state].batch_rows {
                                let pulled = pull_scan_batch(inv,ps,Demand { rows: 128, columnar: true });
                                if pulled.diagnostic.status != 0 { return pulled.diagnostic.status; }
                                if pulled.done { x.states[state].phase = 3; x.states[state].inner = 0; break; }
                                if pulled.batch_rows > 0 {
                                    let view = gs_slab::view(p,b,x.states[p_st].output);
                                    if view.status != 0 { return fail(view.status); }
                                    let total_b = pulled.batch_cols * pulled.batch_stride * 9;
                                    let saved = save_previous(state,view.bytes[..total_b]);
                                    if saved != 0 { return saved; }
                                    x.states[state].batch_pos = 0; x.states[state].batch_rows = pulled.batch_rows;
                                    x.states[state].batch_cols = pulled.batch_cols; x.states[state].batch_stride = pulled.batch_stride;
                                } else {
                                    // Fallback single row in p_st
                                    if p_st != left { take_output(x,left,p_st); }
                                    let row = bytes(b,p,x,left); if row.status != 0 { return fail(row.status); }
                                    let ldir = gs_query_order::fast_directory(physical_fields(plan,node.left,false).count);
                                    let kv, kok = decode_bigint_fast(row.bytes,ldir,lcol);
                                    x.states[state].probe = gs_query_join::begin_int1(hashes,x.states[state].hash,kv,!kok,meter,context,Poll);
                                    if x.states[state].probe.status != 0 { return fail(x.states[state].probe.status); }
                                    x.states[state].matched = false; x.states[state].inner = 0; x.states[state].phase = 2;
                                    matched_probe = true; break;
                                }
                            }
                            let pview = gs_slab::view(p,b,x.states[state].previous);
                            if pview.status != 0 { return fail(pview.status); }
                            let pbuf = pview.bytes; let stride = x.states[state].batch_stride;
                            let bcols = x.states[state].batch_cols; let nbase = bcols * stride * 8;
                            let vb = lcol * stride * 8; let nb = nbase + lcol * stride;
                            let b_rows = x.states[state].batch_rows;
                            var pos = x.states[state].batch_pos;
                            while pos < b_rows {
                                let r = pos; pos += 1;
                                let kp = pbuf[nb + r] != 0;
                                let kv = if kp { gs_page::read_u64(pbuf,vb + r * 8) as! i64 } else { 0 };
                                let pr = gs_query_join::begin_int1(hashes,x.states[state].hash,kv,!kp,meter,context,Poll);
                                if pr.status != 0 { x.states[state].batch_pos = pos; return fail(pr.status); }
                                if pr.next >= 0 || outer_left {
                                    x.states[state].batch_pos = pos;
                                    x.states[state].probe = pr;
                                    var vals: i64[8] = [0;8]; var pres: u8[8] = [0;8];
                                    for c in bcols {
                                        pres[c] = pbuf[nbase + c * stride + r];
                                        vals[c] = gs_page::read_u64(pbuf,(c * stride + r) * 8) as! i64;
                                    }
                                    let written = write_bigint_output(b,p,x,left,vals,pres,bcols,meter,context,Poll);
                                    if written != 0 { return fail(written); }
                                    x.states[state].matched = false; x.states[state].inner = 0; x.states[state].phase = 2;
                                    matched_probe = true; break;
                                }
                            }
                            if !matched_probe { x.states[state].batch_pos = pos; }
                        }
                        if x.states[state].phase == 3 { continue; }
                    } else {
                        let produced = advance(inv,node.left,depth + 1);
                        if produced > 1 { return produced; }
                        if produced == 1 { x.states[state].phase = 3; x.states[state].inner = 0; continue; }
                        x.states[state].matched = false; x.states[state].inner = 0; x.states[state].phase = 2;
                        if x.states[state].hash.runtime != 0 {
                            let row = bytes(b,p,x,left); if row.status != 0 { return fail(row.status); }
                            let ts = x.states[state].types.start; let is = x.states[state].indices.start; let scratch = x.states[state].cells.start;
                            if x.states[state].join_int1 {
                                let ldir = gs_query_order::fast_directory(physical_fields(plan,node.left,false).count);
                                let lcol = x.indices[is];
                                let kv = gs_value::decode_field_metered(row.bytes,ldir,lcol,x.types[ts + lcol],meter,context,Poll);
                                if kv.status != 0 { return fail(kv.status); }
                                x.states[state].probe = gs_query_join::begin_int1(hashes,x.states[state].hash,kv.value.integer,kv.value.is_null,meter,context,Poll);
                            } else {
                                x.states[state].probe = gs_query_join::begin(hashes,x.states[state].hash,row.bytes,
                                    x.types[ts..ts + physical_fields(plan,node.left,false).count],x.indices[is..is + join.left_keys.count],
                                    x.values[scratch..scratch + join.left_keys.count],meter,context,Poll);
                            }
                            if x.states[state].probe.status != 0 { return fail(x.states[state].probe.status); }
                        }
                    }
                }
                if x.states[state].phase == 2 {
                    if x.states[state].join_no_store {
                        let rcount = physical_fields(plan,node.right,false).count;
                        let rcol = x.indices[x.states[state].indices.start + x.states[state].indices.count];
                        let icol = x.states[state].join_inline_col as i64;
                        var rvals: i64[8] = [0;8]; var rpres: u8[8] = [0;8];
                        while x.states[state].probe.next >= 0 {
                            let candidate = gs_query_join::next_int1(hashes,x.states[state].hash,x.states[state].probe,meter,context,Poll);
                            if candidate.status != 0 {
                                failure = retain(failure,Diagnostic { status: candidate.status, native_status: candidate.native_status, error: candidate.error }); return candidate.status;
                            }
                            if candidate.end { break; }
                            rvals[rcol] = x.states[state].probe.key1; rpres[rcol] = 1;
                            if icol >= 0 {
                                rvals[icol] = candidate.val; rpres[icol] = if candidate.val_null { 0 } else { 1 };
                            }
                            let ready = write_bigint_output(b,p,x,right,rvals,rpres,rcount,meter,context,Poll);
                            if ready != 0 { return fail(ready); }
                            let accepted = accept_pair(inv,node_id,false);
                            if accepted.status != 0 { return accepted.status; }
                            if accepted.truth != gs_equivalence::TRUE { continue; }
                            x.states[state].matched = true;
                            return 0;
                        }
                        x.states[state].phase = 1;
                        continue;
                    }
                    while x.states[state].inner < gs_query_rows::count(rows,x.states[state].store) {
                        var ordinal = x.states[state].inner;
                        if x.states[state].hash.runtime != 0 {
                            var candidate = gs_query_join::Candidate {};
                            if x.states[state].join_int1 {
                                candidate = gs_query_join::next_int1(hashes,x.states[state].hash,x.states[state].probe,meter,context,Poll);
                            } else {
                                let probe = bytes(b,p,x,left); if probe.status != 0 { return fail(probe.status); }
                                let lt = x.states[state].types.start; let rt = lt + physical_fields(plan,node.left,false).count;
                                let is = x.states[state].indices.start; let split = is + x.states[state].indices.count;
                                candidate = gs_query_join::next(b,p,run,rows,hashes,x.states[state].hash,x.states[state].store,x.states[state].probe,
                                    probe.bytes,x.types[lt..lt + physical_fields(plan,node.left,false).count],x.types[rt..rt + physical_fields(plan,node.right,false).count],
                                    x.indices[is..is + join.left_keys.count],x.indices[split..split + join.right_keys.count],meter,context,io,Poll);
                            }
                            if candidate.status != 0 {
                                failure = retain(failure,Diagnostic { status: candidate.status, native_status: candidate.native_status, error: candidate.error }); return candidate.status;
                            }
                            if candidate.end { x.states[state].inner = gs_query_rows::count(rows,x.states[state].store); break; }
                            ordinal = candidate.ordinal;
                        }
                        x.states[state].inner += 1;
                        let inner = read(x.states[state].store,ordinal); if inner.status != 0 { return inner.status; }
                        let ready = copy_row(b,p,x,right,inner.bytes,meter,context,Poll); if ready != 0 { return fail(ready); }
                        let accepted = accept_pair(inv,node_id,x.states[state].hash.runtime == 0);
                        if accepted.status != 0 { return accepted.status; }
                        if accepted.truth != gs_equivalence::TRUE { continue; }
                        x.states[state].matched = true;
                        if join.kind == gs_relational::RIGHT || join.kind == gs_relational::FULL {
                            let marked = mark_right(state,ordinal); if marked != 0 { return marked; }
                        }
                        return 0;
                    }
                    x.states[state].phase = 1;
                    if !x.states[state].matched && (join.kind == gs_relational::LEFT || join.kind == gs_relational::FULL) {
                        return join_row(inv,node_id,false,true);
                    }
                    continue;
                }
                if join.kind != gs_relational::RIGHT && join.kind != gs_relational::FULL { x.states[state].done = true; return 1; }
                if !x.states[state].bitmap_ready { let ready = sort_markers(state); if ready != 0 { return ready; } }
                while x.states[state].inner < gs_query_rows::count(rows,x.states[state].store) {
                    let ordinal = x.states[state].inner; x.states[state].inner += 1;
                    let matched = marked(state,1,ordinal); if matched > 1 { return matched; } if matched == 1 { continue; }
                    let row = read(x.states[state].store,ordinal); if row.status != 0 { return row.status; }
                    let copied = copy_row(b,p,x,right,row.bytes,meter,context,Poll); if copied != 0 { return fail(copied); }
                    return join_row(inv,node_id,true,false);
                }
                x.states[state].done = true; return 1;
            }
        }
        if node.kind == gs_relational::DISTINCT || node.kind == gs_relational::SET { return set_execute(inv,node_id,depth); }
        if node.kind == gs_relational::SORT { return sorted(inv,node_id,depth); }
        if node.kind == gs_relational::GROUP { return grouped(inv,node_id,depth); }
        if node.kind == gs_relational::WINDOW { return windowed(inv,node_id,depth); }
        if node.kind == gs_relational::CTE_READ || node.kind == gs_relational::RECURSIVE_READ { return cte_read(inv,node_id,depth); }
        return fail(MISUSE);
    }
    if !x.started {
        x.started = true;
        for window in plan.windows {
            for position in window.calls.count {
                let i = plan.ids[window.calls.start + position]; let call = plan.window_calls[i]; x.fixed[i * 3] = 1;
                if call.offset >= 0 {
                    let value = evaluate(call.offset,plan.root);
                    if value.status != 0 { status = value.status; break; }
                    if value.value.is_null || value.value.descriptor.tag != gs_value::BIGINT || value.value.integer < 0 { status = fail(RANGE); break; }
                    x.fixed[i * 3] = value.value.integer;
                }
                var frame = call.frame;
                for side in 2 {
                    let expression = if side == 0 { call.frame_start } else { call.frame_end };
                    var offset = if side == 0 { frame.start.offset } else { frame.end.offset };
                    if expression >= 0 {
                        let value = evaluate(expression,plan.root);
                        if value.status != 0 { status = value.status; break; }
                        if value.value.is_null || value.value.descriptor.tag != gs_value::BIGINT || value.value.integer < 0 { status = fail(RANGE); break; }
                        offset = value.value.integer;
                    }
                    x.fixed[i * 3 + side + 1] = offset;
                    if side == 0 { frame.start.offset = offset; } else { frame.end.offset = offset; }
                }
                if status != 0 { break; }
                let valid = gs_window::validate_frame(frame); if valid != 0 { status = fail(valid); break; }
            }
            if status != 0 { break; }
        }
    }
    if status == 0 && request.kind == OP_EXPRESSION {
        let value = evaluate(request.expression,plan.root);
        if value.status == 0 { return OperationResult { value_register: x.evals[0].result_register }; }
        status = fail(value.status);
    }
    if status == 0 {
        let rows_requested = if request.batch_rows == 0 { gs_query_rows::MAX_ROWS } else { request.batch_rows };
        status = if x.options.reference { advance(0,plan.root,0) } else { drive(0,plan.root,Demand { rows: rows_requested }) };
    }
    if status == 0 {
        if terminal_batch.rows != 0 { return OperationResult { row: Row { batch: terminal_batch } }; }
        let row = bytes(b,p,x,plan.root);
        if row.status == 0 { return OperationResult { row: Row { bytes: row.bytes } }; }
        fail(row.status);
    }
    if status == 1 && failure.status == 0 && request.kind == OP_SOURCE { return OperationResult { row: Row { done: true } }; }
    x.diagnostic = failure;
    let ended = close(b,p,tracker,run,quota,rows,hashes,sorts,x,context,meter,io,Close,Poll);
    return OperationResult { row: Row { diagnostic: ended, done: status == 1 && ended.status == 0 },
        scalar_diagnostic: ended };
}

fn make_cursor_slot(owner: gs_memory::Handle, physical: gs_memory::RetainedOwner, generation: u64) -> CursorSlot {
    return CursorSlot { generation: generation, active: true, lease_owner: owner, charge_owner: physical, control: Control { owner: owner } };
}
fn reserve_values<T,C,Poll>(vector: gs_vector_pool::Vector<T>, target: T[:]& , receipts: gs_vector_pool::Receipts&,
    b: gs_memory::Broker&, count: i64, meter: gs_work::Meter&, context: C&) -> i32 {
    let status = gs_vector_pool::reserve_metered(vector,receipts,b,count,meter,context,Poll);
    if status == 0 { target = gs_vector_pool::items(vector); } return status;
}
fn commit_value<T>(vector: gs_vector_pool::Vector<T>, target: T[:]& , value: T) {
    gs_vector_pool::push_reserved(vector,value); target = gs_vector_pool::items(vector);
}
fn rollback_initial_buffers(x: Runtime&) {
    gs_vector_pool::truncate(x.parameter_types_vector,0); x.parameter_types = gs_vector_pool::items(x.parameter_types_vector);
    gs_vector_pool::truncate(x.constants_vector,0); x.constants = gs_vector_pool::items(x.constants_vector);
    gs_vector_pool::truncate(x.fixed_vector,0); x.fixed = gs_vector_pool::items(x.fixed_vector);
    gs_vector_pool::truncate(x.expression_arena_vector,0); x.expression_arena = gs_vector_pool::items(x.expression_arena_vector);
}
fn append_cell<C,Poll>(b: gs_memory::Broker&, a: Accounting&, x: Runtime&, meter: gs_work::Meter&, context: C&) -> i32 {
    var status: i32 = 0;
    status = reserve_values(x.cells_vector,x.cells,a.cells,b,x.cells.len + 1,meter,context,Poll); if status != 0 { return status; }
    status = reserve_values(x.values_vector,x.values,a.values,b,x.values.len + 1,meter,context,Poll); if status != 0 { return status; }
    status = reserve_values(x.types_vector,x.types,a.types,b,x.types.len + 3,meter,context,Poll); if status != 0 { return status; }
    status = reserve_values(x.keys_vector,x.keys,a.keys,b,x.keys.len + 1,meter,context,Poll); if status != 0 { return status; }
    status = reserve_values(x.indices_vector,x.indices,a.indices,b,x.indices.len + 2,meter,context,Poll); if status != 0 { return status; }
    if !gs_work::spend(meter,context,8,Poll) { return meter.status; }
    commit_value(x.cells_vector,x.cells,Cell {});
    commit_value(x.values_vector,x.values,gs_value::Value {});
    commit_value(x.types_vector,x.types,gs_value::Type {});
    commit_value(x.types_vector,x.types,gs_value::Type {});
    commit_value(x.types_vector,x.types,gs_value::Type {});
    commit_value(x.keys_vector,x.keys,gs_query_order::Key {});
    commit_value(x.indices_vector,x.indices,0 as i64);
    commit_value(x.indices_vector,x.indices,0 as i64);
    return 0;
}
fn append_register<C,Poll>(b: gs_memory::Broker&, a: Accounting&, x: Runtime&, meter: gs_work::Meter&, context: C&) -> i32 {
    var status = reserve_values(x.registers_vector,x.registers,a.registers,b,x.registers.len + 1,meter,context,Poll); if status != 0 { return status; }
    status = reserve_values(x.defined_vector,x.defined,a.defined,b,x.defined.len + 1,meter,context,Poll); if status != 0 { return status; }
    if !gs_work::spend(meter,context,2,Poll) { return meter.status; }
    commit_value(x.registers_vector,x.registers,gs_value::Value {}); commit_value(x.defined_vector,x.defined,false); return 0;
}

fn push_value<T,C,Poll>(vector: gs_vector_pool::Vector<T>, target: T[:]& , receipts: gs_vector_pool::Receipts&,
    b: gs_memory::Broker&, value: T, meter: gs_work::Meter&, context: C&) -> i32 {
    let status = gs_vector_pool::push_metered(vector,receipts,b,value,meter,context,Poll);
    if status == 0 { target = gs_vector_pool::items(vector); }
    return status;
}

fn bind_runtime(p: Pool&, owner: gs_memory::Handle, slot: i64) -> Runtime {
    let record .= p.records[slot];
    return Runtime {
        identity: record.control.identity,
        owner: record.control.owner,
        options: record.control.options,
        active: record.control.active,
        ended: record.control.ended,
        started: record.control.started,
        diagnostic: record.control.diagnostic,
        growth: record.control.growth,
        cleanup_epoch: record.control.cleanup_epoch,
        eval_depth: record.control.eval_depth,
        stack_used: record.control.stack_used,
        executing: record.control.executing,
        request_invocation: record.control.request_invocation,
        request_node: record.control.request_node,
        single_pass_provider: record.control.single_pass_provider,
        source_filter: record.control.source_filter,
        source_projection: record.control.source_projection,
        frames: p.frames_index.entries[0].values[..],
        frames_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.frames_storage,p.frames_index,p.frames_registry),owner,record.regions[0]),
        states: p.states_index.entries[0].values[..],
        states_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.states_storage,p.states_index,p.states_registry),owner,record.regions[1]),
        cells: p.cells_index.entries[0].values[..],
        cells_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.cells_storage,p.cells_index,p.cells_registry),owner,record.regions[2]),
        values: p.values_index.entries[0].values[..],
        values_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.values_storage,p.values_index,p.values_registry),owner,record.regions[3]),
        types: p.types_index.entries[0].values[..],
        types_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.types_storage,p.types_index,p.types_registry),owner,record.regions[4]),
        keys: p.keys_index.entries[0].values[..],
        keys_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.keys_storage,p.keys_index,p.keys_registry),owner,record.regions[5]),
        indices: p.indices_index.entries[0].values[..],
        indices_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.indices_storage,p.indices_index,p.indices_registry),owner,record.regions[6]),
        pairs: p.pairs_index.entries[0].values[..],
        pairs_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.pairs_storage,p.pairs_index,p.pairs_registry),owner,record.regions[7]),
        presences: p.presences_index.entries[0].values[..],
        presences_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.presences_storage,p.presences_index,p.presences_registry),owner,record.regions[8]),
        window_results: p.window_results_index.entries[0].values[..],
        window_results_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.window_results_storage,p.window_results_index,p.window_results_registry),owner,record.regions[9]),
        deque: p.deque_index.entries[0].values[..],
        deque_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.deque_storage,p.deque_index,p.deque_registry),owner,record.regions[10]),
        evals: p.evals_index.entries[0].values[..],
        evals_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.evals_storage,p.evals_index,p.evals_registry),owner,record.regions[11]),
        registers: p.registers_index.entries[0].values[..],
        registers_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.registers_storage,p.registers_index,p.registers_registry),owner,record.regions[12]),
        defined: p.defined_index.entries[0].values[..],
        defined_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.defined_storage,p.defined_index,p.defined_registry),owner,record.regions[13]),
        constants: p.constants_index.entries[0].values[..],
        constants_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.constants_storage,p.constants_index,p.constants_registry),owner,record.regions[14]),
        input_types: p.input_types_index.entries[0].values[..],
        input_types_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.input_types_storage,p.input_types_index,p.input_types_registry),owner,record.regions[15]),
        arguments: p.arguments_index.entries[0].values[..],
        arguments_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.arguments_storage,p.arguments_index,p.arguments_registry),owner,record.regions[16]),
        parameter_types: p.parameter_types_index.entries[0].values[..],
        parameter_types_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.parameter_types_storage,p.parameter_types_index,p.parameter_types_registry),owner,record.regions[17]),
        fixed: p.fixed_index.entries[0].values[..],
        fixed_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.fixed_storage,p.fixed_index,p.fixed_registry),owner,record.regions[18]),
        expression_arena: p.expression_arena_index.entries[0].values[..],
        expression_arena_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.expression_arena_storage,p.expression_arena_index,p.expression_arena_registry),owner,record.regions[19]),
        invocations: p.invocations_index.entries[0].values[..],
        invocations_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.invocations_storage,p.invocations_index,p.invocations_registry),owner,record.regions[20]),
        ctes: p.ctes_index.entries[0].values[..],
        ctes_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.ctes_storage,p.ctes_index,p.ctes_registry),owner,record.regions[21]),
        agg_states: p.agg_states_index.entries[0].values[..],
        agg_states_vector: gs_vector_pool::vector(gs_vector_pool::lane(p.agg_states_storage,p.agg_states_index,p.agg_states_registry),owner,record.regions[22]),
    };
}
fn init_pool(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle, identity: u64) -> i32 {
    if p.identity != 0 || a.identity != 0 || identity == 0 || gs_memory::connection_index(b,owner) < 0 { return MISUSE; }
    if identity > 576460752303423487 { return LIMIT; }
    var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,gs_vector_pool::ROOT_CHARGE,0);
    if admission.status != 0 { return admission.status; }
    var status = gs_memory::commit(b,admission.handle); if status != 0 { return status; }
    p.identity = identity; p.broker = b.identity; a.identity = identity; a.broker = b.identity;
    a.cursors.identity = identity; a.cursors.broker = b.identity; a.cursors.owner = gs_memory::retained_owner(b,owner);
    status = gs_vector_pool::init(gs_vector_pool::lane(p.frames_storage,p.frames_index,p.frames_registry),a.frames,b,owner,identity * 32 + 1,128,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.states_storage,p.states_index,p.states_registry),a.states,b,owner,identity * 32 + 2,1024,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.cells_storage,p.cells_index,p.cells_registry),a.cells,b,owner,identity * 32 + 3,64,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.values_storage,p.values_index,p.values_registry),a.values,b,owner,identity * 32 + 4,64,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.types_storage,p.types_index,p.types_registry),a.types,b,owner,identity * 32 + 5,8,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.keys_storage,p.keys_index,p.keys_registry),a.keys,b,owner,identity * 32 + 6,64,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.indices_storage,p.indices_index,p.indices_registry),a.indices,b,owner,identity * 32 + 7,8,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.pairs_storage,p.pairs_index,p.pairs_registry),a.pairs,b,owner,identity * 32 + 8,256,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.presences_storage,p.presences_index,p.presences_registry),a.presences,b,owner,identity * 32 + 9,8192,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.window_results_storage,p.window_results_index,p.window_results_registry),a.window_results,b,owner,identity * 32 + 10,128,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.deque_storage,p.deque_index,p.deque_registry),a.deque,b,owner,identity * 32 + 11,8,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.evals_storage,p.evals_index,p.evals_registry),a.evals,b,owner,identity * 32 + 12,256,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.registers_storage,p.registers_index,p.registers_registry),a.registers,b,owner,identity * 32 + 13,128,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.defined_storage,p.defined_index,p.defined_registry),a.defined,b,owner,identity * 32 + 14,1,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.constants_storage,p.constants_index,p.constants_registry),a.constants,b,owner,identity * 32 + 15,128,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.input_types_storage,p.input_types_index,p.input_types_registry),a.input_types,b,owner,identity * 32 + 16,8,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.arguments_storage,p.arguments_index,p.arguments_registry),a.arguments,b,owner,identity * 32 + 17,128,gs_memory::QUERY);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.parameter_types_storage,p.parameter_types_index,p.parameter_types_registry),a.parameter_types,b,owner,identity * 32 + 18,8,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.fixed_storage,p.fixed_index,p.fixed_registry),a.fixed,b,owner,identity * 32 + 19,8,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.expression_arena_storage,p.expression_arena_index,p.expression_arena_registry),a.expression_arena,b,owner,identity * 32 + 20,1,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.invocations_storage,p.invocations_index,p.invocations_registry),a.invocations,b,owner,identity * 32 + 21,128,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.ctes_storage,p.ctes_index,p.ctes_registry),a.ctes,b,owner,identity * 32 + 22,512,gs_memory::METADATA);
    if status != 0 { return status; }
    status = gs_vector_pool::init(gs_vector_pool::lane(p.agg_states_storage,p.agg_states_index,p.agg_states_registry),a.agg_states,b,owner,identity * 32 + 23,128,gs_memory::QUERY);
    if status != 0 { return status; }
    p.ready = true; return 0;
}
fn runtime_index(p: const Pool&, b: const gs_memory::Broker&, handle: CursorHandle) -> i64 {
    if !p.ready || p.closed || p.broker != b.identity || handle.pool != p.identity || handle.index < 0 || handle.index >= p.records.len ||
       gs_memory::connection_index(b,handle.owner) < 0 { return -1; }
    let record .= p.records[handle.index];
    return if record.active && record.generation == handle.generation && gs_memory::same(record.lease_owner,handle.owner) { handle.index } else { -1 };
}
fn allocate_runtime(p: Pool&, a: Accounting&, b: gs_memory::Broker&, owner: gs_memory::Handle) -> RuntimeAllocation {
    if !p.ready || p.closed || p.broker != b.identity || a.identity != p.identity || a.retired || gs_memory::connection_index(b,owner) < 0 {
        return RuntimeAllocation { status: MISUSE };
    }
    if p.next_generation == gs_temporary::EXTERNAL_INVOCATION_BASE { return RuntimeAllocation { status: LIMIT }; }
    var slot = p.free_runtime;
    let physical = gs_memory::retained_owner(b,owner);
    let generation = p.next_generation;
    if slot >= 0 {
        let status = gs_memory::transfer_retained(b,p.records[slot].charge_owner,gs_memory::METADATA,owner,gs_memory::METADATA,CURSOR_CHARGE);
        if status != 0 { return RuntimeAllocation { status: status }; }
        p.free_runtime = p.records[slot].next_free;
        p.records[slot] = make_cursor_slot(owner,physical,generation);
    } else {
        var admission = gs_memory::reserve(b,owner,gs_memory::METADATA,CURSOR_CHARGE,0);
        if admission.status != 0 { return RuntimeAllocation { status: admission.status }; }
        let status = gs_memory::commit(b,admission.handle); if status != 0 { return RuntimeAllocation { status: status }; }
        slot = p.records.len; p.records.push(make_cursor_slot(owner,physical,generation));
        a.cursors.entries.push(gs_vector_pool::Receipt { owner: physical, bytes: CURSOR_CHARGE });
    }
    p.next_generation += 1;
    a.cursors.entries[slot].owner = physical;
    if slot == p.contexts.len { p.contexts.push(bind_runtime(p,owner,slot)); } else { p.contexts[slot] = bind_runtime(p,owner,slot); }
    return RuntimeAllocation { handle: CursorHandle { pool: p.identity, index: slot, generation: generation, owner: owner } };
}
fn release_runtime(p: Pool&, b: gs_memory::Broker&, handle: CursorHandle&) -> i32 {
    let slot = runtime_index(p,b,handle); if slot < 0 { return MISUSE; }
    let x .= p.contexts[slot];
    if x.active || !released(x) { return gs_memory::BUSY; }
    var status: i32 = 0;
    status = gs_vector_pool::release(x.frames_vector,b); if status != 0 { return status; }
    x.frames = gs_vector_pool::items(x.frames_vector);
    status = gs_vector_pool::release(x.states_vector,b); if status != 0 { return status; }
    x.states = gs_vector_pool::items(x.states_vector);
    status = gs_vector_pool::release(x.cells_vector,b); if status != 0 { return status; }
    x.cells = gs_vector_pool::items(x.cells_vector);
    status = gs_vector_pool::release(x.values_vector,b); if status != 0 { return status; }
    x.values = gs_vector_pool::items(x.values_vector);
    status = gs_vector_pool::release(x.types_vector,b); if status != 0 { return status; }
    x.types = gs_vector_pool::items(x.types_vector);
    status = gs_vector_pool::release(x.keys_vector,b); if status != 0 { return status; }
    x.keys = gs_vector_pool::items(x.keys_vector);
    status = gs_vector_pool::release(x.indices_vector,b); if status != 0 { return status; }
    x.indices = gs_vector_pool::items(x.indices_vector);
    status = gs_vector_pool::release(x.pairs_vector,b); if status != 0 { return status; }
    x.pairs = gs_vector_pool::items(x.pairs_vector);
    status = gs_vector_pool::release(x.presences_vector,b); if status != 0 { return status; }
    x.presences = gs_vector_pool::items(x.presences_vector);
    status = gs_vector_pool::release(x.window_results_vector,b); if status != 0 { return status; }
    x.window_results = gs_vector_pool::items(x.window_results_vector);
    status = gs_vector_pool::release(x.deque_vector,b); if status != 0 { return status; }
    x.deque = gs_vector_pool::items(x.deque_vector);
    status = gs_vector_pool::release(x.evals_vector,b); if status != 0 { return status; }
    x.evals = gs_vector_pool::items(x.evals_vector);
    status = gs_vector_pool::release(x.registers_vector,b); if status != 0 { return status; }
    x.registers = gs_vector_pool::items(x.registers_vector);
    status = gs_vector_pool::release(x.defined_vector,b); if status != 0 { return status; }
    x.defined = gs_vector_pool::items(x.defined_vector);
    status = gs_vector_pool::release(x.constants_vector,b); if status != 0 { return status; }
    x.constants = gs_vector_pool::items(x.constants_vector);
    status = gs_vector_pool::release(x.input_types_vector,b); if status != 0 { return status; }
    x.input_types = gs_vector_pool::items(x.input_types_vector);
    status = gs_vector_pool::release(x.arguments_vector,b); if status != 0 { return status; }
    x.arguments = gs_vector_pool::items(x.arguments_vector);
    status = gs_vector_pool::release(x.parameter_types_vector,b); if status != 0 { return status; }
    x.parameter_types = gs_vector_pool::items(x.parameter_types_vector);
    status = gs_vector_pool::release(x.fixed_vector,b); if status != 0 { return status; }
    x.fixed = gs_vector_pool::items(x.fixed_vector);
    status = gs_vector_pool::release(x.expression_arena_vector,b); if status != 0 { return status; }
    x.expression_arena = gs_vector_pool::items(x.expression_arena_vector);
    status = gs_vector_pool::release(x.invocations_vector,b); if status != 0 { return status; }
    x.invocations = gs_vector_pool::items(x.invocations_vector);
    status = gs_vector_pool::release(x.ctes_vector,b); if status != 0 { return status; }
    x.ctes = gs_vector_pool::items(x.ctes_vector);
    status = gs_vector_pool::release(x.agg_states_vector,b); if status != 0 { return status; }
    x.agg_states = gs_vector_pool::items(x.agg_states_vector);
    p.records[slot].active = false; p.records[slot].next_free = p.free_runtime; p.free_runtime = slot;
    handle = CursorHandle {}; return 0;
}
fn retire_pool(p: Pool&, a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if p.identity == 0 || p.closed || p.broker != b.identity || a.identity != p.identity || a.retired { return MISUSE; }
    for &record in p.records { if record.active { return gs_memory::BUSY; } }
    var status: i32 = 0;
    if p.frames_registry.identity != 0 {
        status = gs_vector_pool::retire(p.frames_registry,a.frames,b); if status != 0 { return status; }
    }
    if p.states_registry.identity != 0 {
        status = gs_vector_pool::retire(p.states_registry,a.states,b); if status != 0 { return status; }
    }
    if p.cells_registry.identity != 0 {
        status = gs_vector_pool::retire(p.cells_registry,a.cells,b); if status != 0 { return status; }
    }
    if p.values_registry.identity != 0 {
        status = gs_vector_pool::retire(p.values_registry,a.values,b); if status != 0 { return status; }
    }
    if p.types_registry.identity != 0 {
        status = gs_vector_pool::retire(p.types_registry,a.types,b); if status != 0 { return status; }
    }
    if p.keys_registry.identity != 0 {
        status = gs_vector_pool::retire(p.keys_registry,a.keys,b); if status != 0 { return status; }
    }
    if p.indices_registry.identity != 0 {
        status = gs_vector_pool::retire(p.indices_registry,a.indices,b); if status != 0 { return status; }
    }
    if p.pairs_registry.identity != 0 {
        status = gs_vector_pool::retire(p.pairs_registry,a.pairs,b); if status != 0 { return status; }
    }
    if p.presences_registry.identity != 0 {
        status = gs_vector_pool::retire(p.presences_registry,a.presences,b); if status != 0 { return status; }
    }
    if p.window_results_registry.identity != 0 {
        status = gs_vector_pool::retire(p.window_results_registry,a.window_results,b); if status != 0 { return status; }
    }
    if p.deque_registry.identity != 0 {
        status = gs_vector_pool::retire(p.deque_registry,a.deque,b); if status != 0 { return status; }
    }
    if p.evals_registry.identity != 0 {
        status = gs_vector_pool::retire(p.evals_registry,a.evals,b); if status != 0 { return status; }
    }
    if p.registers_registry.identity != 0 {
        status = gs_vector_pool::retire(p.registers_registry,a.registers,b); if status != 0 { return status; }
    }
    if p.defined_registry.identity != 0 {
        status = gs_vector_pool::retire(p.defined_registry,a.defined,b); if status != 0 { return status; }
    }
    if p.constants_registry.identity != 0 {
        status = gs_vector_pool::retire(p.constants_registry,a.constants,b); if status != 0 { return status; }
    }
    if p.input_types_registry.identity != 0 {
        status = gs_vector_pool::retire(p.input_types_registry,a.input_types,b); if status != 0 { return status; }
    }
    if p.arguments_registry.identity != 0 {
        status = gs_vector_pool::retire(p.arguments_registry,a.arguments,b); if status != 0 { return status; }
    }
    if p.parameter_types_registry.identity != 0 {
        status = gs_vector_pool::retire(p.parameter_types_registry,a.parameter_types,b); if status != 0 { return status; }
    }
    if p.fixed_registry.identity != 0 {
        status = gs_vector_pool::retire(p.fixed_registry,a.fixed,b); if status != 0 { return status; }
    }
    if p.expression_arena_registry.identity != 0 {
        status = gs_vector_pool::retire(p.expression_arena_registry,a.expression_arena,b); if status != 0 { return status; }
    }
    if p.invocations_registry.identity != 0 {
        status = gs_vector_pool::retire(p.invocations_registry,a.invocations,b); if status != 0 { return status; }
    }
    if p.ctes_registry.identity != 0 {
        status = gs_vector_pool::retire(p.ctes_registry,a.ctes,b); if status != 0 { return status; }
    }
    if p.agg_states_registry.identity != 0 {
        status = gs_vector_pool::retire(p.agg_states_registry,a.agg_states,b); if status != 0 { return status; }
    }
    p.closed = true; a.retired = true; a.cursors.retired = true; return 0;
}
fn finish_pool_after_scope(a: Accounting&, b: gs_memory::Broker&) -> i32 {
    if a.identity == 0 || a.broker != b.identity || !a.retired { return MISUSE; }
    var status: i32 = 0;
    if a.frames.identity != 0 && !a.frames.closed {
        status = gs_vector_pool::finish_after_scope(a.frames,b); if status != 0 { return status; }
    }
    if a.states.identity != 0 && !a.states.closed {
        status = gs_vector_pool::finish_after_scope(a.states,b); if status != 0 { return status; }
    }
    if a.cells.identity != 0 && !a.cells.closed {
        status = gs_vector_pool::finish_after_scope(a.cells,b); if status != 0 { return status; }
    }
    if a.values.identity != 0 && !a.values.closed {
        status = gs_vector_pool::finish_after_scope(a.values,b); if status != 0 { return status; }
    }
    if a.types.identity != 0 && !a.types.closed {
        status = gs_vector_pool::finish_after_scope(a.types,b); if status != 0 { return status; }
    }
    if a.keys.identity != 0 && !a.keys.closed {
        status = gs_vector_pool::finish_after_scope(a.keys,b); if status != 0 { return status; }
    }
    if a.indices.identity != 0 && !a.indices.closed {
        status = gs_vector_pool::finish_after_scope(a.indices,b); if status != 0 { return status; }
    }
    if a.pairs.identity != 0 && !a.pairs.closed {
        status = gs_vector_pool::finish_after_scope(a.pairs,b); if status != 0 { return status; }
    }
    if a.presences.identity != 0 && !a.presences.closed {
        status = gs_vector_pool::finish_after_scope(a.presences,b); if status != 0 { return status; }
    }
    if a.window_results.identity != 0 && !a.window_results.closed {
        status = gs_vector_pool::finish_after_scope(a.window_results,b); if status != 0 { return status; }
    }
    if a.deque.identity != 0 && !a.deque.closed {
        status = gs_vector_pool::finish_after_scope(a.deque,b); if status != 0 { return status; }
    }
    if a.evals.identity != 0 && !a.evals.closed {
        status = gs_vector_pool::finish_after_scope(a.evals,b); if status != 0 { return status; }
    }
    if a.registers.identity != 0 && !a.registers.closed {
        status = gs_vector_pool::finish_after_scope(a.registers,b); if status != 0 { return status; }
    }
    if a.defined.identity != 0 && !a.defined.closed {
        status = gs_vector_pool::finish_after_scope(a.defined,b); if status != 0 { return status; }
    }
    if a.constants.identity != 0 && !a.constants.closed {
        status = gs_vector_pool::finish_after_scope(a.constants,b); if status != 0 { return status; }
    }
    if a.input_types.identity != 0 && !a.input_types.closed {
        status = gs_vector_pool::finish_after_scope(a.input_types,b); if status != 0 { return status; }
    }
    if a.arguments.identity != 0 && !a.arguments.closed {
        status = gs_vector_pool::finish_after_scope(a.arguments,b); if status != 0 { return status; }
    }
    if a.parameter_types.identity != 0 && !a.parameter_types.closed {
        status = gs_vector_pool::finish_after_scope(a.parameter_types,b); if status != 0 { return status; }
    }
    if a.fixed.identity != 0 && !a.fixed.closed {
        status = gs_vector_pool::finish_after_scope(a.fixed,b); if status != 0 { return status; }
    }
    if a.expression_arena.identity != 0 && !a.expression_arena.closed {
        status = gs_vector_pool::finish_after_scope(a.expression_arena,b); if status != 0 { return status; }
    }
    if a.invocations.identity != 0 && !a.invocations.closed {
        status = gs_vector_pool::finish_after_scope(a.invocations,b); if status != 0 { return status; }
    }
    if a.ctes.identity != 0 && !a.ctes.closed {
        status = gs_vector_pool::finish_after_scope(a.ctes,b); if status != 0 { return status; }
    }
    if a.agg_states.identity != 0 && !a.agg_states.closed {
        status = gs_vector_pool::finish_after_scope(a.agg_states,b); if status != 0 { return status; }
    }
    return gs_vector_pool::finish_after_scope(a.cursors,b);
}
