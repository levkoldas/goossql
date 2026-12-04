import .value;
import .equivalence;
import .work;
namespace gs_query_order;

// Materialized canonical gs_value rows only; schema and payloads remain immutable
// throughout each call. No allocation, retained callbacks, row-store or disk API.
// All slices (including Row/Head metadata and hash scratch) are caller-admitted
// query storage. The owner keeps payloads alive while their views are retained.
// Physical schemas may include hidden keys/sequence fields up to the canonical
// codec's MAX_ROW_FIELDS; SQL's visible-column limit does not apply here.
// Private sequence numbers are globally unique within a sort, survive spill,
// never wrap, and never become visible SQL columns. Equality/hash ignore them.
//
// In-place heapsort is Williams, CACM 7(6), Algorithm 232 (1964):
// https://doi.org/10.1145/512274.512284
// O(n log n) comparisons, O(1) auxiliary storage, no quadratic adversary.
// Sequence ordering supplies stable SQL ties despite heap permutations.
// Bounded k-way merging uses a binary selection heap (external merge baseline):
// https://github.com/postgres/postgres/blob/master/src/backend/utils/sort/tuplesort.c
// O(N log k) comparisons, O(k) caller storage; executor groups at most MAX_FAN_IN
// runs per pass, with disk reads/writes exclusively through its gs_spool ports.
// A comparison costs O(schema fields + visited key bytes), O(1) scratch.
// Equality/hash cost O(schema fields + selected value bytes), with hash scratch
// O(selected columns) supplied by the caller to reuse shared hash framing.
const MISUSE: i32 = 1016;
const MAX_FAN_IN: i64 = 64;
struct Key { column: i64 = 0, descending: bool = false, nulls_first: bool = false }
struct Compared { status: i32 = 0, order: i32 = 0 }
struct Row { bytes: const u8[:] = "", sequence: u64 = 0 }
struct Head { run: i64 = 0, row: Row = Row {} }
struct Next { status: i32 = 0, end: bool = false, row: Row = Row {} }

fn directory<C,Poll>(row: const u8[:], types: const gs_value::Type[:],
                     meter: gs_work::Meter&, context: C&) -> gs_value::RowDirectory {
    var result = gs_value::validate_directory_metered(row,meter,context,Poll);
    if result.status == 0 && result.fields != types.len { result.status = MISUSE; }
    return result;
}
fn validate_keys<C,Poll>(types: const gs_value::Type[:], keys: const Key[:],
                         meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    if types.len > gs_value::MAX_ROW_FIELDS || keys.len > gs_value::MAX_ROW_FIELDS { return MISUSE; }
    for key in keys {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if key.column < 0 || key.column >= types.len { return MISUSE; }
        if !gs_value::valid_type(types[key.column]) { return gs_equivalence::TYPE; }
    }
    return 0;
}
// Null placement is independent of descending: delegate both to the typed
// equivalence policy, rather than negating a nullable comparison afterwards.
fn compare<C,Poll>(left: const u8[:], right: const u8[:], types: const gs_value::Type[:], keys: const Key[:],
                   left_sequence: u64, right_sequence: u64, meter: gs_work::Meter&, context: C&) -> Compared {
    let valid = validate_keys(types,keys,meter,context,Poll);
    if valid != 0 { return Compared { status: valid }; }
    let ld = directory(left,types,meter,context,Poll);
    if ld.status != 0 { return Compared { status: ld.status }; }
    let rd = directory(right,types,meter,context,Poll);
    if rd.status != 0 { return Compared { status: rd.status }; }
    gs_work::count(meter.physical.key_comparisons);
    for key in keys {
        let a = gs_value::decode_field_metered(left,ld,key.column,types[key.column],meter,context,Poll);
        if a.status != 0 { return Compared { status: a.status }; }
        let b = gs_value::decode_field_metered(right,rd,key.column,types[key.column],meter,context,Poll);
        if b.status != 0 { return Compared { status: b.status }; }
        let result = gs_equivalence::order_metered(a.value,b.value,
            gs_equivalence::SortOrder { descending: key.descending, nulls_first: key.nulls_first },meter,context,Poll);
        if result.status != 0 || result.order != 0 { return Compared { result.status,result.order }; }
    }
    return Compared { order: if left_sequence < right_sequence { -1 } else if left_sequence > right_sequence { 1 } else { 0 } };
}
// All-column GROUPING equality: NULL equals NULL, no sequence tie-break.
// Used by DISTINCT, grouping and set operations; does not deduplicate its input.
fn equal_all<C,Poll>(left: const u8[:], right: const u8[:], types: const gs_value::Type[:],
                     meter: gs_work::Meter&, context: C&) -> gs_equivalence::Equality {
    let ld = directory(left,types,meter,context,Poll);
    if ld.status != 0 { return gs_equivalence::Equality { status: ld.status }; }
    let rd = directory(right,types,meter,context,Poll);
    if rd.status != 0 { return gs_equivalence::Equality { status: rd.status }; }
    gs_work::count(meter.physical.key_comparisons);
    for column in types.len {
        let a = gs_value::decode_field_metered(left,ld,column,types[column],meter,context,Poll);
        if a.status != 0 { return gs_equivalence::Equality { status: a.status }; }
        let b = gs_value::decode_field_metered(right,rd,column,types[column],meter,context,Poll);
        if b.status != 0 { return gs_equivalence::Equality { status: b.status }; }
        let result = gs_equivalence::equal_metered(a.value,b.value,gs_equivalence::GROUPING,meter,context,Poll);
        if result.status != 0 || result.truth != gs_equivalence::TRUE { return result; }
    }
    return gs_equivalence::Equality { truth: gs_equivalence::TRUE };
}
// Typed equijoin key matching supports distinct left/right projections/schemas,
// including equivalence-compatible decimal scales. PREDICATE is ordinary SQL
// equality, GROUPING is null-safe equality, UNIQUE makes any null unequal.
// UNKNOWN is preserved for the caller; only TRUE is a join match. This tests
// ONE pair; the owning join enumerates every duplicate pair, never a set.
fn match_keys<C,Poll>(left: const u8[:], right: const u8[:], left_types: const gs_value::Type[:], right_types: const gs_value::Type[:],
                      left_columns: const i64[:], right_columns: const i64[:], mode: i32,
                      meter: gs_work::Meter&, context: C&) -> gs_equivalence::Equality {
    if !gs_work::spend(meter,context,1,Poll) { return gs_equivalence::Equality { status: meter.status }; }
    if left_columns.len != right_columns.len || left_columns.len > gs_value::MAX_ROW_FIELDS ||
       mode < gs_equivalence::PREDICATE || mode > gs_equivalence::UNIQUE {
        return gs_equivalence::Equality { status: MISUSE };
    }
    let ld = directory(left,left_types,meter,context,Poll);
    if ld.status != 0 { return gs_equivalence::Equality { status: ld.status }; }
    let rd = directory(right,right_types,meter,context,Poll);
    if rd.status != 0 { return gs_equivalence::Equality { status: rd.status }; }
    gs_work::count(meter.physical.key_comparisons);
    var unknown = false;
    for i in left_columns.len {
        let lc = left_columns[i]; let rc = right_columns[i];
        if lc < 0 || lc >= left_types.len || rc < 0 || rc >= right_types.len {
            return gs_equivalence::Equality { status: MISUSE };
        }
        let a = gs_value::decode_field_metered(left,ld,lc,left_types[lc],meter,context,Poll);
        if a.status != 0 { return gs_equivalence::Equality { status: a.status }; }
        let b = gs_value::decode_field_metered(right,rd,rc,right_types[rc],meter,context,Poll);
        if b.status != 0 { return gs_equivalence::Equality { status: b.status }; }
        let result = gs_equivalence::equal_metered(a.value,b.value,mode,meter,context,Poll);
        if result.status != 0 || result.truth == gs_equivalence::FALSE { return result; }
        if result.truth == gs_equivalence::UNKNOWN { unknown = true; }
    }
    return gs_equivalence::Equality { truth: if unknown { gs_equivalence::UNKNOWN } else { gs_equivalence::TRUE } };
}
// Runtime-secret SipHash keys, shared gs_equivalence framing/normalization.
// Scratch is overwritten with borrowed values and must not outlive row bytes.
// Columns may repeat; an empty projection hashes the empty tuple. Equal keys
// under GROUPING produce equal hashes, including normalized decimals/-0.0.
// has_null lets ordinary joins reject candidates; hash collisions ALWAYS need
// typed match_keys/equal_all, never byte equality or hash-only duplicate removal.
fn hash<C,Poll>(row: const u8[:], types: const gs_value::Type[:], columns: const i64[:], scratch: gs_value::Value[:],
                key0: u64, key1: u64, meter: gs_work::Meter&, context: C&) -> gs_equivalence::HashResult {
    if !gs_work::spend(meter,context,1,Poll) { return gs_equivalence::HashResult { status: meter.status }; }
    if columns.len > gs_value::MAX_ROW_FIELDS || scratch.len < columns.len { return gs_equivalence::HashResult { status: MISUSE }; }
    let checked = directory(row,types,meter,context,Poll);
    if checked.status != 0 { return gs_equivalence::HashResult { status: checked.status }; }
    for i in columns.len {
        let column = columns[i];
        if column < 0 || column >= types.len { return gs_equivalence::HashResult { status: MISUSE }; }
        let value = gs_value::decode_field_metered(row,checked,column,types[column],meter,context,Poll);
        if value.status != 0 { return gs_equivalence::HashResult { status: value.status }; }
        scratch[i] = value.value;
    }
    return gs_equivalence::hash_row_metered(scratch[..columns.len],key0,key1,meter,context,Poll);
}
fn compare_rows<C,Poll>(left: Row, right: Row, types: const gs_value::Type[:], keys: const Key[:],
                        meter: gs_work::Meter&, context: C&) -> Compared {
    return compare(left.bytes,right.bytes,types,keys,left.sequence,right.sequence,meter,context,Poll);
}
fn sift<C,Poll>(rows: Row[:], root: i64, end: i64, types: const gs_value::Type[:], keys: const Key[:],
                meter: gs_work::Meter&, context: C&) -> i32 {
    var parent = root;
    while parent < end / 2 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        var child = parent * 2 + 1;
        if child + 1 < end {
            let siblings = compare_rows(rows[child],rows[child + 1],types,keys,meter,context,Poll);
            if siblings.status != 0 { return siblings.status; }
            if siblings.order < 0 { child += 1; }
        }
        let compared = compare_rows(rows[parent],rows[child],types,keys,meter,context,Poll);
        if compared.status != 0 { return compared.status; }
        if compared.order >= 0 { return 0; }
        let saved = rows[parent]; rows[parent] = rows[child]; rows[child] = saved;
        parent = child;
    }
    return 0;
}
// Sort admitted row views in place. Payloads never move or copy. On nonzero
// status metadata may be partially permuted and must not be emitted as sorted.
fn sort<C,Poll>(rows: Row[:], types: const gs_value::Type[:], keys: const Key[:],
                meter: gs_work::Meter&, context: C&) -> i32 {
    let valid = validate_keys(types,keys,meter,context,Poll);
    if valid != 0 { return valid; }
    for row in rows {
        let checked = directory(row.bytes,types,meter,context,Poll);
        if checked.status != 0 { return checked.status; }
    }
    var parent = rows.len / 2;
    while parent > 0 {
        parent -= 1;
        let status = sift(rows,parent,rows.len,types,keys,meter,context,Poll);
        if status != 0 { return status; }
    }
    var end = rows.len;
    while end > 1 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        end -= 1;
        let saved = rows[0]; rows[0] = rows[end]; rows[end] = saved;
        let status = sift(rows,0,end,types,keys,meter,context,Poll);
        if status != 0 { return status; }
    }
    return 0;
}
fn head_compare<C,Poll>(left: Head, right: Head, types: const gs_value::Type[:], keys: const Key[:],
                        meter: gs_work::Meter&, context: C&) -> Compared {
    var compared = compare_rows(left.row,right.row,types,keys,meter,context,Poll);
    if compared.status == 0 && compared.order == 0 {
        compared.order = if left.run < right.run { -1 } else if left.run > right.run { 1 } else { 0 };
    }
    return compared;
}
fn sift_heads<C,Poll>(heap: Head[:], count: i64, types: const gs_value::Type[:], keys: const Key[:],
                      meter: gs_work::Meter&, context: C&) -> i32 {
    var parent: i64 = 0;
    while parent < count / 2 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        var child = parent * 2 + 1;
        if child + 1 < count {
            let siblings = head_compare(heap[child],heap[child + 1],types,keys,meter,context,Poll);
            if siblings.status != 0 { return siblings.status; }
            if siblings.order > 0 { child += 1; }
        }
        let compared = head_compare(heap[parent],heap[child],types,keys,meter,context,Poll);
        if compared.status != 0 { return compared.status; }
        if compared.order <= 0 { return 0; }
        let saved = heap[parent]; heap[parent] = heap[child]; heap[child] = saved;
        parent = child;
    }
    return 0;
}
// Read(accessor,run,meter,context,Poll)->Next supplies sorted canonical rows.
// Every run has an independent admitted head buffer; its view survives reads
// of OTHER runs and remains valid until the next read of the SAME run.
// Emit(output,row,meter,context,Poll)->i32 consumes/copies BEFORE returning.
// Ports admit retained bytes and meter copying/I/O; disk ports use gs_spool.
// The executor owns resources and cleanup, including partial output on error.
// heap.len>=runs, 0<=runs<=MAX_FAN_IN; contents are scratch, not retained state.
// Emits every duplicate, including equal keys from different runs.
fn merge<A,O,C,Read,Emit,Poll>(accessor: A&, output: O&, runs: i64, heap: Head[:],
                              types: const gs_value::Type[:], keys: const Key[:],
                              meter: gs_work::Meter&, context: C&) -> i32 {
    let valid = validate_keys(types,keys,meter,context,Poll);
    if valid != 0 { return valid; }
    if runs < 0 || runs > MAX_FAN_IN || heap.len < runs { return MISUSE; }
    var count: i64 = 0;
    for run in runs {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let next = Read(accessor,run,meter,context,Poll);
        if next.status != 0 { return next.status; }
        if next.end { continue; }
        let checked = directory(next.row.bytes,types,meter,context,Poll);
        if checked.status != 0 { return checked.status; }
        var child = count; heap[child] = Head { run: run, row: next.row }; count += 1;
        while child > 0 {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let parent = (child - 1) / 2;
            let compared = head_compare(heap[parent],heap[child],types,keys,meter,context,Poll);
            if compared.status != 0 { return compared.status; }
            if compared.order <= 0 { break; }
            let saved = heap[parent]; heap[parent] = heap[child]; heap[child] = saved;
            child = parent;
        }
    }
    while count > 0 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let status = Emit(output,heap[0].row,meter,context,Poll);
        if status != 0 { return status; }
        let run = heap[0].run;
        let next = Read(accessor,run,meter,context,Poll);
        if next.status != 0 { return next.status; }
        if next.end { count -= 1; if count > 0 { heap[0] = heap[count]; } }
        else {
            let checked = directory(next.row.bytes,types,meter,context,Poll);
            if checked.status != 0 { return checked.status; }
            heap[0] = Head { run: run, row: next.row };
        }
        let sifted = sift_heads(heap,count,types,keys,meter,context,Poll);
        if sifted != 0 { return sifted; }
    }
    return 0;
}
