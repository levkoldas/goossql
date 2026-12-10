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
// In-place introsort (Musser 1997: median-of-3 quicksort with 3-way partition,
// insertion sort for small runs, and Williams Algorithm 232 heapsort fallback
// after 2*log2(n) depth): O(n log n) worst-case comparisons, O(1) auxiliary
// stack, no quadratic adversary.
// Sequence ordering supplies stable SQL ties despite permutations.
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
// fast_state/fast_state2: 0 = not cached, 1 = NULL, 2 = non-null scalar in fast_key/fast_key2.
struct Row { bytes: const u8[:] = "", sequence: u64 = 0, fast_key: i64 = 0, fast_key2: i64 = 0, fast_state: u8 = 0, fast_state2: u8 = 0 }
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
fn fast_directory(fields: i64) -> gs_value::RowDirectory {
    let bitmap = 8 + (fields + 1) * 4;
    return gs_value::RowDirectory { 0, fields, bitmap, bitmap + (fields + 7) / 8 };
}
fn fast_key_tag(tag: u16) -> bool {
    return tag == gs_value::BIGINT || tag == gs_value::DATE || tag == gs_value::TIMESTAMP ||
        tag == gs_value::BOOLEAN || tag == gs_value::DECIMAL;
}
// Internal comparator for sort()/merge() after validate_keys() and directory()
// already authenticated every row. decode_field_metered still checks field bounds.
fn compare_validated<C,Poll>(left: Row, right: Row, types: const gs_value::Type[:], keys: const Key[:],
                             dir: gs_value::RowDirectory, meter: gs_work::Meter&, context: C&) -> Compared {
    gs_work::count(meter.physical.key_comparisons);
    var start: i64 = 0;
    if keys.len > 0 && left.fast_state != 0 && right.fast_state != 0 {
        if !gs_work::spend(meter,context,1,Poll) { return Compared { status: meter.status }; }
        let k0 = keys[0];
        if left.fast_state != right.fast_state {
            let order: i32 = if left.fast_state == 1 { if k0.nulls_first { -1 } else { 1 } }
                else { if k0.nulls_first { 1 } else { -1 } };
            return Compared { order: order };
        }
        if left.fast_state == 2 && left.fast_key != right.fast_key {
            let raw: i32 = if left.fast_key < right.fast_key { -1 } else { 1 };
            return Compared { order: if k0.descending { -raw } else { raw } };
        }
        start = 1;
        if keys.len > 1 && left.fast_state2 != 0 && right.fast_state2 != 0 {
            let k1 = keys[1];
            if left.fast_state2 != right.fast_state2 {
                let order: i32 = if left.fast_state2 == 1 { if k1.nulls_first { -1 } else { 1 } }
                    else { if k1.nulls_first { 1 } else { -1 } };
                return Compared { order: order };
            }
            if left.fast_state2 == 2 && left.fast_key2 != right.fast_key2 {
                let raw: i32 = if left.fast_key2 < right.fast_key2 { -1 } else { 1 };
                return Compared { order: if k1.descending { -raw } else { raw } };
            }
            start = 2;
        }
    }
    for i in start..keys.len {
        let key = keys[i];
        let a = gs_value::decode_field_metered(left.bytes,dir,key.column,types[key.column],meter,context,Poll);
        if a.status != 0 { return Compared { status: a.status }; }
        let b = gs_value::decode_field_metered(right.bytes,dir,key.column,types[key.column],meter,context,Poll);
        if b.status != 0 { return Compared { status: b.status }; }
        let result = gs_equivalence::order_metered(a.value,b.value,
            gs_equivalence::SortOrder { descending: key.descending, nulls_first: key.nulls_first },meter,context,Poll);
        if result.status != 0 || result.order != 0 { return Compared { result.status,result.order }; }
    }
    return Compared { order: if left.sequence < right.sequence { -1 } else if left.sequence > right.sequence { 1 } else { 0 } };
}
fn sift<C,Poll>(rows: Row[:], root: i64, end: i64, types: const gs_value::Type[:], keys: const Key[:],
                dir: gs_value::RowDirectory, meter: gs_work::Meter&, context: C&) -> i32 {
    var parent = root;
    while parent < end / 2 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        var child = parent * 2 + 1;
        if child + 1 < end {
            let siblings = compare_validated(rows[child],rows[child + 1],types,keys,dir,meter,context,Poll);
            if siblings.status != 0 { return siblings.status; }
            if siblings.order < 0 { child += 1; }
        }
        let compared = compare_validated(rows[parent],rows[child],types,keys,dir,meter,context,Poll);
        if compared.status != 0 { return compared.status; }
        if compared.order >= 0 { return 0; }
        let saved = rows[parent]; rows[parent] = rows[child]; rows[child] = saved;
        parent = child;
    }
    return 0;
}
fn heapsort_range<C,Poll>(rows: Row[:], types: const gs_value::Type[:], keys: const Key[:],
                          dir: gs_value::RowDirectory, meter: gs_work::Meter&, context: C&) -> i32 {
    var parent = rows.len / 2;
    while parent > 0 {
        parent -= 1;
        let status = sift(rows,parent,rows.len,types,keys,dir,meter,context,Poll);
        if status != 0 { return status; }
    }
    var end = rows.len;
    while end > 1 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        end -= 1;
        let saved = rows[0]; rows[0] = rows[end]; rows[end] = saved;
        let status = sift(rows,0,end,types,keys,dir,meter,context,Poll);
        if status != 0 { return status; }
    }
    return 0;
}
fn insertion_sort_range<C,Poll>(rows: Row[:], types: const gs_value::Type[:], keys: const Key[:],
                                dir: gs_value::RowDirectory, meter: gs_work::Meter&, context: C&) -> i32 {
    for i in 1..rows.len {
        let item = rows[i];
        var j = i;
        while j > 0 {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let cmp = compare_validated(rows[j - 1],item,types,keys,dir,meter,context,Poll);
            if cmp.status != 0 { return cmp.status; }
            if cmp.order <= 0 { break; }
            rows[j] = rows[j - 1];
            j -= 1;
        }
        rows[j] = item;
    }
    return 0;
}
fn sort3<C,Poll>(rows: Row[:], a: i64, b: i64, c: i64, types: const gs_value::Type[:], keys: const Key[:],
                 dir: gs_value::RowDirectory, meter: gs_work::Meter&, context: C&) -> i32 {
    let c1 = compare_validated(rows[a],rows[b],types,keys,dir,meter,context,Poll);
    if c1.status != 0 { return c1.status; }
    if c1.order > 0 { let t = rows[a]; rows[a] = rows[b]; rows[b] = t; }
    let c2 = compare_validated(rows[b],rows[c],types,keys,dir,meter,context,Poll);
    if c2.status != 0 { return c2.status; }
    if c2.order > 0 {
        let t = rows[b]; rows[b] = rows[c]; rows[c] = t;
        let c3 = compare_validated(rows[a],rows[b],types,keys,dir,meter,context,Poll);
        if c3.status != 0 { return c3.status; }
        if c3.order > 0 { let t2 = rows[a]; rows[a] = rows[b]; rows[b] = t2; }
    }
    return 0;
}
fn compare_fast_inline(a: const Row&, b: const Row&, k0: Key, k1: Key, k2: Key, nkeys: i64, dir: gs_value::RowDirectory,
    flat_buf: const u8[:] = "", flat_stride: i64 = 0, flat_cols: i64 = 0) -> i32 {
    if a.fast_state != b.fast_state {
        return if a.fast_state == 1 { if k0.nulls_first { -1 } else { 1 } }
            else { if k0.nulls_first { 1 } else { -1 } };
    }
    if a.fast_state == 2 && a.fast_key != b.fast_key {
        let raw: i32 = if a.fast_key < b.fast_key { -1 } else { 1 };
        return if k0.descending { -raw } else { raw };
    }
    if nkeys >= 2 {
        if a.fast_state2 != b.fast_state2 {
            return if a.fast_state2 == 1 { if k1.nulls_first { -1 } else { 1 } }
                else { if k1.nulls_first { 1 } else { -1 } };
        }
        if a.fast_state2 == 2 && a.fast_key2 != b.fast_key2 {
            let raw: i32 = if a.fast_key2 < b.fast_key2 { -1 } else { 1 };
            return if k1.descending { -raw } else { raw };
        }
        if nkeys == 3 {
            let col = k2.column;
            if flat_stride > 0 {
                let abase = (a.sequence as i64) * flat_stride;
                let bbase = (b.sequence as i64) * flat_stride;
                let bit = 1 as u64 << col;
                let an = (gs_page::read_u64(flat_buf,abase + flat_cols * 8) & bit) == 0;
                let bn = (gs_page::read_u64(flat_buf,bbase + flat_cols * 8) & bit) == 0;
                if an != bn {
                    return if an { if k2.nulls_first { -1 } else { 1 } } else { if k2.nulls_first { 1 } else { -1 } };
                }
                if !an {
                    let av = gs_page::read_u64(flat_buf,abase + col * 8) as! i64;
                    let bv = gs_page::read_u64(flat_buf,bbase + col * 8) as! i64;
                    if av != bv {
                        let raw: i32 = if av < bv { -1 } else { 1 };
                        return if k2.descending { -raw } else { raw };
                    }
                }
            } else {
                let an = a.bytes[dir.bitmap + col / 8] & (1 as u8 << (col % 8)) != 0;
                let bn = b.bytes[dir.bitmap + col / 8] & (1 as u8 << (col % 8)) != 0;
                if an != bn {
                    return if an { if k2.nulls_first { -1 } else { 1 } } else { if k2.nulls_first { 1 } else { -1 } };
                }
                if !an {
                    let av = gs_page::read_u64(a.bytes,dir.values + gs_page::read_u32(a.bytes,8 + col * 4)) as! i64;
                    let bv = gs_page::read_u64(b.bytes,dir.values + gs_page::read_u32(b.bytes,8 + col * 4)) as! i64;
                    if av != bv {
                        let raw: i32 = if av < bv { -1 } else { 1 };
                        return if k2.descending { -raw } else { raw };
                    }
                }
            }
        }
    }
    return if a.sequence < b.sequence { -1 } else if a.sequence > b.sequence { 1 } else { 0 };
}
fn sort3_fast(rows: Row[:], a: i64, b: i64, c: i64, k0: Key, k1: Key, k2: Key, nkeys: i64, dir: gs_value::RowDirectory,
    flat_buf: const u8[:] = "", flat_stride: i64 = 0, flat_cols: i64 = 0) {
    if compare_fast_inline(rows[a],rows[b],k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) > 0 { let t = rows[a]; rows[a] = rows[b]; rows[b] = t; }
    if compare_fast_inline(rows[b],rows[c],k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) > 0 {
        let t = rows[b]; rows[b] = rows[c]; rows[c] = t;
        if compare_fast_inline(rows[a],rows[b],k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) > 0 { let t2 = rows[a]; rows[a] = rows[b]; rows[b] = t2; }
    }
}
fn spend_many<C,Poll>(meter: gs_work::Meter&, context: C&, total: u64) -> bool {
    var rem = total;
    while rem > 0 {
        let chunk = if rem > 1024 { 1024 as u64 } else { rem };
        if !gs_work::spend(meter,context,chunk,Poll) { return false; }
        rem -= chunk;
    }
    return true;
}
fn sort_fast_rows<C,Poll>(rows: Row[:], k0: Key, k1: Key, k2: Key, nkeys: i64, dir: gs_value::RowDirectory,
    all_nonnull: bool, meter: gs_work::Meter&, context: C&,
    flat_buf: const u8[:] = "", flat_stride: i64 = 0, flat_cols: i64 = 0) -> i32 {
    let asc_fast = all_nonnull && !k0.descending && (nkeys < 2 || !k1.descending);
    var sorted = true;
    var cmps: u64 = 0;
    var pending_work: u64 = 0;
    if asc_fast && nkeys == 1 {
        for i in 1..rows.len {
            cmps += 1; pending_work += 1;
            if pending_work == 1024 {
                if !gs_work::spend(meter,context,1024,Poll) { gs_work::count(meter.physical.key_comparisons,cmps); return meter.status; }
                pending_work = 0;
            }
            let a = rows[i - 1].fast_key; let b = rows[i].fast_key;
            if a > b || (a == b && rows[i - 1].sequence > rows[i].sequence) { sorted = false; break; }
        }
    } else if asc_fast && nkeys == 2 {
        for i in 1..rows.len {
            cmps += 1; pending_work += 1;
            if pending_work == 1024 {
                if !gs_work::spend(meter,context,1024,Poll) { gs_work::count(meter.physical.key_comparisons,cmps); return meter.status; }
                pending_work = 0;
            }
            let a0 = rows[i - 1].fast_key; let b0 = rows[i].fast_key;
            if a0 > b0 || (a0 == b0 && (rows[i - 1].fast_key2 > rows[i].fast_key2 ||
               (rows[i - 1].fast_key2 == rows[i].fast_key2 && rows[i - 1].sequence > rows[i].sequence))) { sorted = false; break; }
        }
    } else {
        for i in 1..rows.len {
            cmps += 1; pending_work += 1;
            if pending_work == 1024 {
                if !gs_work::spend(meter,context,1024,Poll) { gs_work::count(meter.physical.key_comparisons,cmps); return meter.status; }
                pending_work = 0;
            }
            if compare_fast_inline(rows[i - 1],rows[i],k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) > 0 { sorted = false; break; }
        }
    }
    gs_work::count(meter.physical.key_comparisons,cmps);
    if pending_work > 0 && !gs_work::spend(meter,context,pending_work,Poll) { return meter.status; }
    if sorted { return 0; }
    var max_depth: i64 = 0; var n = rows.len;
    while n > 1 { n /= 2; max_depth += 2; }
    var lo_stack: i64[64] = [0;64]; var hi_stack: i64[64] = [0;64]; var depth_stack: i64[64] = [0;64];
    var sp: i64 = 1; lo_stack[0] = 0; hi_stack[0] = rows.len; depth_stack[0] = max_depth;
    while sp > 0 {
        sp -= 1;
        let lo = lo_stack[sp]; let hi = hi_stack[sp]; let depth = depth_stack[sp];
        let len = hi - lo;
        if len <= 24 {
            if !gs_work::spend(meter,context,len as u64,Poll) { return meter.status; }
            var ic: u64 = 0;
            if asc_fast && nkeys == 1 {
                for i in lo + 1..hi {
                    let item = rows[i]; let ik0 = item.fast_key; let iseq = item.sequence; var j = i;
                    while j > lo {
                        ic += 1;
                        let pk = rows[j - 1].fast_key;
                        if pk < ik0 || (pk == ik0 && rows[j - 1].sequence <= iseq) { break; }
                        rows[j] = rows[j - 1]; j -= 1;
                    }
                    rows[j] = item;
                }
            } else if asc_fast && nkeys == 2 {
                for i in lo + 1..hi {
                    let item = rows[i]; let ik0 = item.fast_key; let ik1 = item.fast_key2; let iseq = item.sequence; var j = i;
                    while j > lo {
                        ic += 1;
                        let pk0 = rows[j - 1].fast_key;
                        if pk0 < ik0 || (pk0 == ik0 && (rows[j - 1].fast_key2 < ik1 ||
                           (rows[j - 1].fast_key2 == ik1 && rows[j - 1].sequence <= iseq))) { break; }
                        rows[j] = rows[j - 1]; j -= 1;
                    }
                    rows[j] = item;
                }
            } else if asc_fast && nkeys == 3 {
                for i in lo + 1..hi {
                    let item = rows[i]; let ik0 = item.fast_key; let ik1 = item.fast_key2; var j = i;
                    while j > lo {
                        ic += 1;
                        let pk0 = rows[j - 1].fast_key;
                        if pk0 < ik0 || (pk0 == ik0 && (rows[j - 1].fast_key2 < ik1 ||
                           (rows[j - 1].fast_key2 == ik1 && compare_fast_inline(rows[j - 1],item,k0,k1,k2,3,dir,flat_buf,flat_stride,flat_cols) <= 0))) { break; }
                        rows[j] = rows[j - 1]; j -= 1;
                    }
                    rows[j] = item;
                }
            } else {
                for i in lo + 1..hi {
                    let item = rows[i]; var j = i;
                    while j > lo {
                        ic += 1;
                        if compare_fast_inline(rows[j - 1],item,k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) <= 0 { break; }
                        rows[j] = rows[j - 1]; j -= 1;
                    }
                    rows[j] = item;
                }
            }
            gs_work::count(meter.physical.key_comparisons,ic);
            continue;
        }
        if depth <= 0 {
            var hc: u64 = 0;
            var p = len / 2;
            while p > 0 {
                p -= 1;
                var par = p;
                while par < len / 2 {
                    var ch = par * 2 + 1;
                    if ch + 1 < len {
                        hc += 1;
                        if compare_fast_inline(rows[lo + ch],rows[lo + ch + 1],k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) < 0 { ch += 1; }
                    }
                    hc += 1;
                    if compare_fast_inline(rows[lo + par],rows[lo + ch],k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) >= 0 { break; }
                    let sv = rows[lo + par]; rows[lo + par] = rows[lo + ch]; rows[lo + ch] = sv;
                    par = ch;
                }
            }
            var end = len;
            while end > 1 {
                end -= 1;
                let sv = rows[lo]; rows[lo] = rows[lo + end]; rows[lo + end] = sv;
                var par: i64 = 0;
                while par < end / 2 {
                    var ch = par * 2 + 1;
                    if ch + 1 < end {
                        hc += 1;
                        if compare_fast_inline(rows[lo + ch],rows[lo + ch + 1],k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) < 0 { ch += 1; }
                    }
                    hc += 1;
                    if compare_fast_inline(rows[lo + par],rows[lo + ch],k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) >= 0 { break; }
                    let sv2 = rows[lo + par]; rows[lo + par] = rows[lo + ch]; rows[lo + ch] = sv2;
                    par = ch;
                }
            }
            gs_work::count(meter.physical.key_comparisons,hc);
            if !spend_many(meter,context,hc,Poll) { return meter.status; }
            continue;
        }
        let mid = lo + len / 2; let last = hi - 1;
        if len >= 128 {
            sort3_fast(rows,lo,lo + 1,lo + 2,k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols);
            sort3_fast(rows,mid - 1,mid,mid + 1,k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols);
            sort3_fast(rows,last - 2,last - 1,last,k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols);
            sort3_fast(rows,lo + 1,mid,last - 1,k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols);
        } else {
            sort3_fast(rows,lo,mid,last,k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols);
        }
        let pivot = rows[mid];
        var i = lo; var j = last; var pc: u64 = 0; var pw: u64 = 0;
        if asc_fast && nkeys == 1 {
            let pk0 = pivot.fast_key; let pseq = pivot.sequence;
            while i <= j {
                while rows[i].fast_key < pk0 || (rows[i].fast_key == pk0 && rows[i].sequence < pseq) { i += 1; pc += 1; pw += 1; }
                pc += 1; pw += 1;
                while rows[j].fast_key > pk0 || (rows[j].fast_key == pk0 && rows[j].sequence > pseq) { j -= 1; pc += 1; pw += 1; }
                pc += 1; pw += 1;
                if pw >= 1024 {
                    if !spend_many(meter,context,pw,Poll) { gs_work::count(meter.physical.key_comparisons,pc); return meter.status; }
                    pw = 0;
                }
                if i <= j {
                    if i < j { let t = rows[i]; rows[i] = rows[j]; rows[j] = t; }
                    i += 1; j -= 1;
                }
            }
        } else if asc_fast && nkeys == 2 {
            let pk0 = pivot.fast_key; let pk1 = pivot.fast_key2; let pseq = pivot.sequence;
            while i <= j {
                while rows[i].fast_key < pk0 || (rows[i].fast_key == pk0 && (rows[i].fast_key2 < pk1 ||
                      (rows[i].fast_key2 == pk1 && rows[i].sequence < pseq))) { i += 1; pc += 1; pw += 1; }
                pc += 1; pw += 1;
                while rows[j].fast_key > pk0 || (rows[j].fast_key == pk0 && (rows[j].fast_key2 > pk1 ||
                      (rows[j].fast_key2 == pk1 && rows[j].sequence > pseq))) { j -= 1; pc += 1; pw += 1; }
                pc += 1; pw += 1;
                if pw >= 1024 {
                    if !spend_many(meter,context,pw,Poll) { gs_work::count(meter.physical.key_comparisons,pc); return meter.status; }
                    pw = 0;
                }
                if i <= j {
                    if i < j { let t = rows[i]; rows[i] = rows[j]; rows[j] = t; }
                    i += 1; j -= 1;
                }
            }
        } else if asc_fast && nkeys == 3 {
            let pk0 = pivot.fast_key; let pk1 = pivot.fast_key2;
            while i <= j {
                while rows[i].fast_key < pk0 || (rows[i].fast_key == pk0 && (rows[i].fast_key2 < pk1 ||
                      (rows[i].fast_key2 == pk1 && compare_fast_inline(rows[i],pivot,k0,k1,k2,3,dir,flat_buf,flat_stride,flat_cols) < 0))) { i += 1; pc += 1; pw += 1; }
                pc += 1; pw += 1;
                while rows[j].fast_key > pk0 || (rows[j].fast_key == pk0 && (rows[j].fast_key2 > pk1 ||
                      (rows[j].fast_key2 == pk1 && compare_fast_inline(rows[j],pivot,k0,k1,k2,3,dir,flat_buf,flat_stride,flat_cols) > 0))) { j -= 1; pc += 1; pw += 1; }
                pc += 1; pw += 1;
                if pw >= 1024 {
                    if !spend_many(meter,context,pw,Poll) { gs_work::count(meter.physical.key_comparisons,pc); return meter.status; }
                    pw = 0;
                }
                if i <= j {
                    if i < j { let t = rows[i]; rows[i] = rows[j]; rows[j] = t; }
                    i += 1; j -= 1;
                }
            }
        } else {
            while i <= j {
                while compare_fast_inline(rows[i],pivot,k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) < 0 { i += 1; pc += 1; pw += 1; }
                pc += 1; pw += 1;
                while compare_fast_inline(rows[j],pivot,k0,k1,k2,nkeys,dir,flat_buf,flat_stride,flat_cols) > 0 { j -= 1; pc += 1; pw += 1; }
                pc += 1; pw += 1;
                if pw >= 1024 {
                    if !spend_many(meter,context,pw,Poll) { gs_work::count(meter.physical.key_comparisons,pc); return meter.status; }
                    pw = 0;
                }
                if i <= j {
                    if i < j { let t = rows[i]; rows[i] = rows[j]; rows[j] = t; }
                    i += 1; j -= 1;
                }
            }
        }
        gs_work::count(meter.physical.key_comparisons,pc);
        if pw > 0 && !spend_many(meter,context,pw,Poll) { return meter.status; }
        let left_end = j + 1; let left_len = left_end - lo; let right_len = hi - i;
        if left_len > right_len {
            if left_len > 1 { lo_stack[sp] = lo; hi_stack[sp] = left_end; depth_stack[sp] = depth - 1; sp += 1; }
            if right_len > 1 { lo_stack[sp] = i; hi_stack[sp] = hi; depth_stack[sp] = depth - 1; sp += 1; }
        } else {
            if right_len > 1 { lo_stack[sp] = i; hi_stack[sp] = hi; depth_stack[sp] = depth - 1; sp += 1; }
            if left_len > 1 { lo_stack[sp] = lo; hi_stack[sp] = left_end; depth_stack[sp] = depth - 1; sp += 1; }
        }
    }
    return 0;
}
fn sort_flat_rows<C,Poll>(rows: Row[:], k0: Key, k1: Key, k2: Key, nkeys: i64, all_nonnull: bool,
    flat_buf: const u8[:], flat_stride: i64, flat_cols: i64,
    meter: gs_work::Meter&, context: C&) -> i32 {
    if rows.len <= 1 { return 0; }
    return sort_fast_rows(rows,k0,k1,k2,nkeys,gs_value::RowDirectory {},all_nonnull,meter,context,flat_buf,flat_stride,flat_cols,Poll);
}
// Sort admitted row views in place. Payloads never move or copy. On nonzero
// status metadata may be partially permuted and must not be emitted as sorted.
fn sort<C,Poll>(rows: Row[:], types: const gs_value::Type[:], keys: const Key[:],
                meter: gs_work::Meter&, context: C&) -> i32 {
    return sort_impl(rows,types,keys,false,meter,context,Poll);
}
fn sort_trusted<C,Poll>(rows: Row[:], types: const gs_value::Type[:], keys: const Key[:],
                        meter: gs_work::Meter&, context: C&) -> i32 {
    return sort_impl(rows,types,keys,true,meter,context,Poll);
}
fn sort_impl<C,Poll>(rows: Row[:], types: const gs_value::Type[:], keys: const Key[:], trusted: bool,
                     meter: gs_work::Meter&, context: C&) -> i32 {
    let valid = validate_keys(types,keys,meter,context,Poll);
    if valid != 0 { return valid; }
    let use_fast = keys.len > 0 && fast_key_tag(types[keys[0].column].tag);
    let use_fast2 = use_fast && keys.len > 1 && fast_key_tag(types[keys[1].column].tag);
    let use_fast3 = use_fast2 && keys.len == 3 && types[keys[2].column].tag == gs_value::BIGINT;
    let dir = fast_directory(types.len);
    var all_nonnull = use_fast;
    if trusted && use_fast && types[keys[0].column].tag == gs_value::BIGINT &&
       (!use_fast2 || types[keys[1].column].tag == gs_value::BIGINT) {
        let col0 = keys[0].column;
        let b0 = dir.bitmap + col0 / 8; let m0 = 1 as u8 << (col0 % 8); let o0 = 8 + col0 * 4;
        let col1 = if use_fast2 { keys[1].column } else { 0 };
        let b1 = dir.bitmap + col1 / 8; let m1 = 1 as u8 << (col1 % 8); let o1 = 8 + col1 * 4;
        var pw: u64 = 0;
        for i in rows.len {
            pw += 1;
            if pw == 1024 {
                if !gs_work::spend(meter,context,1024,Poll) { return meter.status; }
                pw = 0;
            }
            let rb = rows[i].bytes;
            if rb[b0] & m0 != 0 {
                rows[i].fast_state = 1; rows[i].fast_key = 0; all_nonnull = false;
            } else {
                rows[i].fast_state = 2;
                rows[i].fast_key = gs_page::read_u64(rb,dir.values + gs_page::read_u32(rb,o0)) as! i64;
            }
            if use_fast2 {
                if rb[b1] & m1 != 0 {
                    rows[i].fast_state2 = 1; rows[i].fast_key2 = 0; all_nonnull = false;
                } else {
                    rows[i].fast_state2 = 2;
                    rows[i].fast_key2 = gs_page::read_u64(rb,dir.values + gs_page::read_u32(rb,o1)) as! i64;
                }
            } else { rows[i].fast_state2 = 0; }
        }
        if pw > 0 && !gs_work::spend(meter,context,pw,Poll) { return meter.status; }
    } else {
        for i in rows.len {
            let checked = directory(rows[i].bytes,types,meter,context,Poll);
            if checked.status != 0 { return checked.status; }
            if use_fast {
                let col = keys[0].column;
                let decoded = gs_value::decode_field_metered(rows[i].bytes,checked,col,types[col],meter,context,Poll);
                if decoded.status != 0 { return decoded.status; }
                rows[i].fast_state = if decoded.value.is_null { 1 } else { 2 };
                rows[i].fast_key = decoded.value.integer;
                if decoded.value.is_null { all_nonnull = false; }
                if use_fast2 {
                    let col2 = keys[1].column;
                    let d2 = gs_value::decode_field_metered(rows[i].bytes,checked,col2,types[col2],meter,context,Poll);
                    if d2.status != 0 { return d2.status; }
                    rows[i].fast_state2 = if d2.value.is_null { 1 } else { 2 };
                    rows[i].fast_key2 = d2.value.integer;
                    if d2.value.is_null { all_nonnull = false; }
                } else {
                    rows[i].fast_state2 = 0;
                }
            } else {
                rows[i].fast_state = 0;
                rows[i].fast_state2 = 0;
            }
        }
    }
    if rows.len <= 1 { return 0; }
    if (keys.len == 1 && use_fast) || (keys.len == 2 && use_fast2) || use_fast3 {
        let k1 = if keys.len >= 2 { keys[1] } else { Key {} };
        let k2 = if keys.len == 3 { keys[2] } else { Key {} };
        return sort_fast_rows(rows,keys[0],k1,k2,keys.len,dir,all_nonnull,meter,context,Poll);
    }
    // O(N) natural-run check: already-sorted input completes in N-1 comparisons.
    var sorted = true;
    for i in 1..rows.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let cmp = compare_validated(rows[i - 1],rows[i],types,keys,dir,meter,context,Poll);
        if cmp.status != 0 { return cmp.status; }
        if cmp.order > 0 { sorted = false; break; }
    }
    if sorted { return 0; }
    var max_depth: i64 = 0;
    var n = rows.len;
    while n > 1 { n /= 2; max_depth += 2; }
    var lo_stack: i64[64] = [0;64];
    var hi_stack: i64[64] = [0;64];
    var depth_stack: i64[64] = [0;64];
    var sp: i64 = 1;
    lo_stack[0] = 0; hi_stack[0] = rows.len; depth_stack[0] = max_depth;
    while sp > 0 {
        sp -= 1;
        let lo = lo_stack[sp]; let hi = hi_stack[sp]; let depth = depth_stack[sp];
        let len = hi - lo;
        if len <= 24 {
            let status = insertion_sort_range(rows[lo..hi],types,keys,dir,meter,context,Poll);
            if status != 0 { return status; }
            continue;
        }
        if depth <= 0 {
            let status = heapsort_range(rows[lo..hi],types,keys,dir,meter,context,Poll);
            if status != 0 { return status; }
            continue;
        }
        let mid = lo + len / 2;
        let last = hi - 1;
        // Tukey's Ninther for len >= 128, median-of-3 otherwise.
        if len >= 128 {
            let s1 = sort3(rows,lo,lo + 1,lo + 2,types,keys,dir,meter,context,Poll); if s1 != 0 { return s1; }
            let s2 = sort3(rows,mid - 1,mid,mid + 1,types,keys,dir,meter,context,Poll); if s2 != 0 { return s2; }
            let s3 = sort3(rows,last - 2,last - 1,last,types,keys,dir,meter,context,Poll); if s3 != 0 { return s3; }
            let s4 = sort3(rows,lo + 1,mid,last - 1,types,keys,dir,meter,context,Poll); if s4 != 0 { return s4; }
        } else {
            let s0 = sort3(rows,lo,mid,last,types,keys,dir,meter,context,Poll); if s0 != 0 { return s0; }
        }
        let pivot = rows[mid];
        // Hoare 2-way partition balances equal-key runs and never rotates sorted tails.
        var i = lo; var j = last;
        while i <= j {
            loop {
                if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                let cmp = compare_validated(rows[i],pivot,types,keys,dir,meter,context,Poll);
                if cmp.status != 0 { return cmp.status; }
                if cmp.order >= 0 { break; }
                i += 1;
            }
            loop {
                if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                let cmp = compare_validated(rows[j],pivot,types,keys,dir,meter,context,Poll);
                if cmp.status != 0 { return cmp.status; }
                if cmp.order <= 0 { break; }
                j -= 1;
            }
            if i <= j {
                if i < j { let t = rows[i]; rows[i] = rows[j]; rows[j] = t; }
                i += 1; j -= 1;
            }
        }
        let left_end = j + 1;
        let left_len = left_end - lo;
        let right_len = hi - i;
        // Push larger partition first so stack depth stays <= log2(N) < 64.
        if left_len > right_len {
            if left_len > 1 { lo_stack[sp] = lo; hi_stack[sp] = left_end; depth_stack[sp] = depth - 1; sp += 1; }
            if right_len > 1 { lo_stack[sp] = i; hi_stack[sp] = hi; depth_stack[sp] = depth - 1; sp += 1; }
        } else {
            if right_len > 1 { lo_stack[sp] = i; hi_stack[sp] = hi; depth_stack[sp] = depth - 1; sp += 1; }
            if left_len > 1 { lo_stack[sp] = lo; hi_stack[sp] = left_end; depth_stack[sp] = depth - 1; sp += 1; }
        }
    }
    return 0;
}
fn head_compare<C,Poll>(left: Head, right: Head, types: const gs_value::Type[:], keys: const Key[:],
                        meter: gs_work::Meter&, context: C&) -> Compared {
    var compared = compare_validated(left.row,right.row,types,keys,fast_directory(types.len),meter,context,Poll);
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
