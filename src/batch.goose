import .value;
import .cast;
import .unicode;
import .work;
namespace gs_batch;

// PDF §§20,22 (the batch contract adjoining §21). Encoding reference:
// https://duckdb.org/docs/1.4/internals/vector
// 1024 rows is a tuning default, not a format constant: §20 also requires
// measuring 2048-row batches. Views borrow every array and byte block; the
// producer must remain alive and immutable until consumption ends.
// There are no owners, allocations, hidden capacity, or per-row scratch here.
// The producer reserves ALL backing capacity (including selections and memo)
// with gs_memory before constructing views; Fill never grants memory itself.
const DEFAULT_ROWS: i64 = 1024;
const MAX_ROWS: i64 = 2147483647;
const MAX_COLUMNS: i64 = 1024;
const DENSE: u8 = 0;
const CONSTANT: u8 = 1;
const DICTIONARY: u8 = 2;
const TYPE: i32 = 1004;
const LIMIT: i32 = 1011;
const MISUSE: i32 = 1016;
// Empty borrowed defaults need permanent owners, not temporary [] literals.
// These fixed zero-length arrays have no elements and cannot be mutated/grown.
const empty_integers: i64[0] = [];
const empty_reals: f64[0] = [];
struct Span { offset: i64 = 0, length: i64 = 0 }
const empty_spans: Span[0] = [];
// identity is producer-issued, nonzero and never reused in the runtime. Bump
// generation BEFORE changing spans, validity, or bytes; retire instead of wrapping.
// Keep this one-element caller array alive even after marking it inactive.
struct Lifetime { identity: u64 = 0, generation: u64 = 1, active: bool = true }
const empty_lifetimes: Lifetime[0] = [];
struct Selection {
    active: bool = false,
    indices: const i64[:] = empty_integers
}
struct Vector {
    descriptor: gs_value::Type = gs_value::Type {},
    rows: i64 = 0,
    encoding: u8 = DENSE,
    // Empty bitmap means all valid; otherwise exact ceil(rows/8), zero tail.
    validity: const u8[:] = "",
    integers: const i64[:] = empty_integers,
    reals: const f64[:] = empty_reals,
    spans: const Span[:] = empty_spans,
    bytes: const u8[:] = "",
    constant: gs_value::Value = gs_value::Value {},
    codes: const i64[:] = empty_integers,
    dictionary_validity: const u8[:] = "",
    lifetime: const Lifetime[:] = empty_lifetimes,
    identity: u64 = 0,
    generation: u64 = 0
}
struct Batch {
    rows: i64 = 0,
    columns: const Vector[:],
    selection: Selection = Selection {}
}
struct Index { status: i32 = 0, row: i64 = 0 }
struct Count { status: i32 = 0, rows: i64 = 0 }
// Caller storage, module-managed contents: do not mutate either array or the
// key fields between calls. invalidate() drops the binding without scanning;
// the next binding clears readiness with the same cancellation/work meter.
struct LengthMemo {
    lengths: i64[:],
    ready: u8[:],
    identity: u64 = 0,
    generation: u64 = 0,
    entries: i64 = 0
}
struct Targets {
    rows: i64 = DEFAULT_ROWS,
    bytes: i64 = 262144,
    hard_rows: i64 = MAX_ROWS,
    // Already admitted capacity available to this batch, NOT logical bytes.
    capacity: u64 = 33554432
}
struct Fill { rows: i64 = 0, bytes: i64 = 0, capacity: u64 = 0 }
struct Admission { status: i32 = 0, accepted: bool = false, full: bool = false }

fn bitmap_shape(bitmap: const u8[:], rows: i64) -> bool {
    if rows < 0 || rows > MAX_ROWS { return false; }
    if bitmap.len == 0 { return true; }
    if bitmap.len != (rows + 7) / 8 { return false; }
    return rows % 8 == 0 || bitmap[bitmap.len - 1] >> (rows % 8) == 0;
}
fn present(bitmap: const u8[:], row: i64) -> bool {
    return bitmap.len == 0 || bitmap[row / 8] & (1 as u8 << (row % 8)) != 0;
}
fn live(v: const Vector&) -> bool {
    return v.lifetime.len == 1 && v.lifetime[0].active && v.identity != 0 && v.identity == v.lifetime[0].identity &&
        v.generation != 0 && v.generation == v.lifetime[0].generation;
}
// O(1) structural checks, including inactive/irrelevant array rejection. Scalar
// domains, span bounds, codes and selection contents are checked separately.
fn shape(v: const Vector&) -> i32 {
    if !gs_value::valid_type(v.descriptor) { return TYPE; }
    if v.rows < 0 || v.rows > MAX_ROWS || v.encoding > DICTIONARY { return MISUSE; }
    let variable = v.descriptor.tag == gs_value::TEXT || v.descriptor.tag == gs_value::BLOB;
    if v.encoding == CONSTANT {
        if !gs_cast::identical(v.descriptor,v.constant.descriptor) { return TYPE; }
        if v.validity.len != 0 || v.integers.len != 0 || v.reals.len != 0 || v.spans.len != 0 || v.bytes.len != 0 ||
            v.codes.len != 0 || v.dictionary_validity.len != 0 || v.lifetime.len != 0 || v.identity != 0 || v.generation != 0 { return MISUSE; }
        return 0;
    }
    if !bitmap_shape(v.validity,v.rows) { return MISUSE; }
    if v.encoding == DICTIONARY {
        if !variable { return TYPE; }
        if !live(v) || v.codes.len != v.rows || v.spans.len > MAX_ROWS ||
            !bitmap_shape(v.dictionary_validity,v.spans.len) || v.integers.len != 0 || v.reals.len != 0 { return MISUSE; }
    } else {
        if v.codes.len != 0 || v.dictionary_validity.len != 0 || v.lifetime.len != 0 || v.identity != 0 || v.generation != 0 { return MISUSE; }
        if variable {
            if v.spans.len != v.rows || v.integers.len != 0 || v.reals.len != 0 { return MISUSE; }
        } else if v.descriptor.tag == gs_value::DOUBLE {
            if v.reals.len != v.rows || v.integers.len != 0 || v.spans.len != 0 || v.bytes.len != 0 { return MISUSE; }
        } else if v.integers.len != v.rows || v.reals.len != 0 || v.spans.len != 0 || v.bytes.len != 0 { return MISUSE; }
    }
    return 0;
}
fn selection_shape(rows: i64, selection: Selection) -> bool {
    return rows >= 0 && rows <= MAX_ROWS && selection.indices.len <= MAX_ROWS &&
        (selection.active || selection.indices.len == 0);
}
fn count(rows: i64, selection: Selection) -> i64 { return if selection.active { selection.indices.len } else { rows }; }
fn physical_row(rows: i64, selection: Selection, row: i64) -> Index {
    if !selection_shape(rows,selection) || row < 0 || row >= count(rows,selection) { return Index { status: MISUSE }; }
    let physical = if selection.active { selection.indices[row] } else { row };
    if physical < 0 || physical >= rows { return Index { status: MISUSE }; }
    return Index { row: physical };
}
fn entry(v: const Vector&, index: i64, bitmap: const u8[:]) -> gs_value::ValueResult {
    var value = gs_value::Value { descriptor: v.descriptor };
    if !present(bitmap,index) { return gs_value::ValueResult { value: value }; }
    let span = v.spans[index];
    if span.offset < 0 || span.length < 0 || span.offset > v.bytes.len || span.length > v.bytes.len - span.offset {
        return gs_value::ValueResult { status: MISUSE };
    }
    value.is_null = false;
    value.bytes = v.bytes[span.offset..span.offset + span.length];
    return gs_value::ValueResult { value: value };
}
// Safe O(1) physical access even before validation: never follows a NULL code
// or NULL entry's span. Domain validation is explicit, not hidden UTF-8 work.
fn at(v: const Vector&, row: i64) -> gs_value::ValueResult {
    let status = shape(v);
    if status != 0 { return gs_value::ValueResult { status: status }; }
    if row < 0 || row >= v.rows { return gs_value::ValueResult { status: MISUSE }; }
    if v.encoding == CONSTANT { return gs_value::ValueResult { value: v.constant }; }
    var value = gs_value::Value { descriptor: v.descriptor };
    if !present(v.validity,row) { return gs_value::ValueResult { value: value }; }
    if v.encoding == DICTIONARY {
        let code = v.codes[row];
        if code < 0 || code >= v.spans.len { return gs_value::ValueResult { status: MISUSE }; }
        return entry(v,code,v.dictionary_validity);
    }
    if v.descriptor.tag == gs_value::TEXT || v.descriptor.tag == gs_value::BLOB { return entry(v,row,v.validity); }
    value.is_null = false;
    if v.descriptor.tag == gs_value::DOUBLE { value.real = v.reals[row]; }
    else { value.integer = v.integers[row]; }
    return gs_value::ValueResult { value: value };
}
fn value_at(batch: const Batch&, column: i64, row: i64) -> gs_value::ValueResult {
    if column < 0 || column >= batch.columns.len || batch.columns.len > MAX_COLUMNS || batch.columns[column].rows != batch.rows {
        return gs_value::ValueResult { status: MISUSE };
    }
    let physical = physical_row(batch.rows,batch.selection,row);
    if physical.status != 0 { return gs_value::ValueResult { status: physical.status }; }
    return at(batch.columns[column],physical.row);
}
fn validate_vector_metered<C,Poll>(v: const Vector&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let status = shape(v);
    if status != 0 { return status; }
    if v.encoding == CONSTANT { return gs_value::validate_metered(v.constant,meter,context,Poll); }
    if v.encoding == DICTIONARY {
        for i in v.spans.len {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let result = entry(v,i,v.dictionary_validity);
            if result.status != 0 { return result.status; }
            let valid = gs_value::validate_metered(result.value,meter,context,Poll);
            if valid != 0 { return valid; }
        }
        for row in v.rows {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if present(v.validity,row) && (v.codes[row] < 0 || v.codes[row] >= v.spans.len) { return MISUSE; }
        }
    } else {
        for row in v.rows {
            let result = at(v,row);
            if result.status != 0 { return result.status; }
            let valid = gs_value::validate_metered(result.value,meter,context,Poll);
            if valid != 0 { return valid; }
        }
    }
    return 0;
}
// O(columns*physical rows + dictionary entries + TEXT bytes), O(1) scratch.
// Validate even unselected physical lanes; kernels instead touch active lanes
// only, so conditional evaluation need not evaluate excluded expressions.
fn validate_metered<C,Poll>(batch: const Batch&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::poll(meter,context,Poll) { return meter.status; }
    if !selection_shape(batch.rows,batch.selection) || batch.columns.len > MAX_COLUMNS { return MISUSE; }
    for index in batch.columns.len {
        let column .= batch.columns[index];
        if column.rows != batch.rows { return MISUSE; }
        let status = validate_vector_metered(column,meter,context,Poll);
        if status != 0 { return status; }
    }
    for i in count(batch.rows,batch.selection) {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if physical_row(batch.rows,batch.selection,i).status != 0 { return MISUSE; }
    }
    for row in batch.rows {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        var bytes = gs_value::row_prefix_size(batch.columns.len);
        for index in batch.columns.len {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let result = at(batch.columns[index],row);
            if result.status != 0 { return result.status; }
            let payload = gs_value::payload_size(result.value);
            if payload > gs_value::MAX_ROW_BYTES - bytes { return LIMIT; }
            bytes += payload;
        }
    }
    return 0;
}
fn validate(batch: const Batch&) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return validate_metered(batch,meter,context,gs_work::uninterrupted);
}
// 1 is GS_ROW; 0 means no batch to publish, NOT end-of-stream. The producer
// continues pulling after a completely filtered batch instead of emitting ROW.
fn publication_metered<C,Poll>(batch: const Batch&, meter: gs_work::Meter&, context: C&) -> i32 {
    let status = validate_metered(batch,meter,context,Poll);
    if status != 0 { return status; }
    return if count(batch.rows,batch.selection) == 0 { 0 } else { 1 };
}
// Stable physical-index compaction. Predicate rows are logical lanes, BOOLEAN
// NULL means not kept. Output must be disjoint from predicate storage and may
// alias selection storage ONLY at the same starting address (forward in-place).
// On error/cancellation, the partial output is unpublished; result.rows is zero.
fn filter_metered<C,Poll>(rows: i64, selection: Selection, predicate: const Vector&, output: i64[:],
    meter: gs_work::Meter&, context: C&) -> Count {
    if !gs_work::poll(meter,context,Poll) { return Count { status: meter.status }; }
    if !selection_shape(rows,selection) || predicate.rows != count(rows,selection) || output.len < predicate.rows { return Count { status: MISUSE }; }
    if predicate.descriptor.tag != gs_value::BOOLEAN { return Count { status: TYPE }; }
    let status = shape(predicate);
    if status != 0 { return Count { status: status }; }
    var written: i64 = 0;
    for i in predicate.rows {
        if !gs_work::spend(meter,context,1,Poll) { return Count { status: meter.status }; }
        let physical = physical_row(rows,selection,i);
        if physical.status != 0 { return Count { status: physical.status }; }
        let result = at(predicate,i);
        if result.status != 0 { return Count { status: result.status }; }
        if !result.value.is_null {
            if result.value.integer < 0 || result.value.integer > 1 { return Count { status: gs_value::RANGE }; }
            if result.value.integer == 1 { output[written] = physical.row; written += 1; }
        }
    }
    return Count { rows: written };
}
fn filter(rows: i64, selection: Selection, predicate: const Vector&, output: i64[:]) -> Count {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return filter_metered(rows,selection,predicate,output,meter,context,gs_work::uninterrupted);
}
fn invalidate(memo: LengthMemo&) {
    memo.identity = 0; memo.generation = 0; memo.entries = 0;
}
fn bind_memo_metered<C,Poll>(v: const Vector&, memo: LengthMemo&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !live(v) || memo.lengths.len < v.spans.len || memo.ready.len != memo.lengths.len || memo.lengths.len > MAX_ROWS { return MISUSE; }
    let lifetime .= v.lifetime[0];
    if memo.identity == lifetime.identity && memo.generation == v.generation && memo.entries == v.spans.len { return 0; }
    invalidate(memo);
    for i in v.spans.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        memo.ready[i] = 0;
    }
    memo.identity = lifetime.identity; memo.generation = v.generation; memo.entries = v.spans.len;
    return 0;
}
// Actual LENGTH kernel: Unicode scalar counts for TEXT, byte counts for BLOB.
// Output is logical-order dense BIGINT; buffers are caller-owned and disjoint
// from input/memo. Only publish them on success. NULL output payloads are zero,
// bitmap tails zero. Dictionary TEXT is decoded once per used non-NULL entry
// per lifetime, including across calls; NULL codes/entries never touch memo.
// O(active rows + newly encountered TEXT bytes + memo reset), O(1) scratch.
fn length_metered<C,Poll>(v: const Vector&, selection: Selection, memo: LengthMemo&, integers: i64[:], validity: u8[:],
    meter: gs_work::Meter&, context: C&) -> Count {
    if !gs_work::poll(meter,context,Poll) { return Count { status: meter.status }; }
    let status = shape(v);
    if status != 0 { return Count { status: status }; }
    if v.descriptor.tag != gs_value::TEXT && v.descriptor.tag != gs_value::BLOB { return Count { status: TYPE }; }
    if !selection_shape(v.rows,selection) { return Count { status: MISUSE }; }
    let rows = count(v.rows,selection);
    if integers.len != rows || validity.len != (rows + 7) / 8 { return Count { status: MISUSE }; }
    if v.encoding == DICTIONARY && v.descriptor.tag == gs_value::TEXT {
        let bound = bind_memo_metered(v,memo,meter,context,Poll);
        if bound != 0 { return Count { status: bound }; }
    }
    for i in validity.len {
        if !gs_work::spend(meter,context,1,Poll) { return Count { status: meter.status }; }
        validity[i] = 0;
    }
    var constant_ready = false;
    var constant_length: i64 = 0;
    for i in rows {
        if !gs_work::spend(meter,context,1,Poll) { return Count { status: meter.status }; }
        let physical = physical_row(v.rows,selection,i);
        if physical.status != 0 { return Count { status: physical.status }; }
        let result = at(v,physical.row);
        if result.status != 0 { return Count { status: result.status }; }
        integers[i] = 0;
        if result.value.is_null { continue; }
        if result.value.bytes.len > gs_value::MAX_VALUE_BYTES { return Count { status: LIMIT }; }
        var length = result.value.bytes.len;
        if v.descriptor.tag == gs_value::TEXT {
            let code = if v.encoding == DICTIONARY { v.codes[physical.row] } else { 0 };
            if v.encoding == DICTIONARY && memo.ready[code] == 1 { length = memo.lengths[code]; }
            else if v.encoding == CONSTANT && constant_ready { length = constant_length; }
            else {
                let scanned = goossql::utf8_validate_metered(result.value.bytes,meter,context,Poll);
                if scanned.status != 0 { return Count { status: scanned.status }; }
                length = scanned.count;
                if v.encoding == DICTIONARY { memo.lengths[code] = length; memo.ready[code] = 1; }
                if v.encoding == CONSTANT { constant_length = length; constant_ready = true; }
            }
        }
        integers[i] = length;
        validity[i / 8] |= 1 as u8 << (i % 8);
    }
    return Count { rows: rows };
}
fn length(v: const Vector&, selection: Selection, memo: LengthMemo&, integers: i64[:], validity: u8[:]) -> Count {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return length_metered(v,selection,memo,integers,validity,meter,context,gs_work::uninterrupted);
}
// Soft targets never bypass hard rows, the scalar-row limit, or the caller's
// pre-admitted resource capacity. One oversize logical row may start a batch;
// the next row cannot join it. A full nonempty batch can be flushed/retried;
// an unfit first row is LIMIT. Rejection leaves Fill unchanged. O(1), no I/O.
// row_bytes counts each logical row, including repeated dictionary payloads;
// added_capacity counts newly used backing capacity once, not decoded bytes.
fn admit(fill: Fill&, targets: Targets, row_bytes: i64, added_capacity: u64) -> Admission {
    if targets.rows < 1 || targets.rows > MAX_ROWS || targets.hard_rows < targets.rows || targets.hard_rows > MAX_ROWS ||
        targets.bytes < 1 ||
        fill.rows < 0 || fill.rows > targets.hard_rows || fill.bytes < 0 || fill.capacity > targets.capacity ||
        (fill.rows == 0 && (fill.bytes != 0 || fill.capacity != 0)) ||
        fill.bytes > fill.rows * gs_value::MAX_ROW_BYTES { return Admission { status: MISUSE }; }
    if row_bytes < 0 { return Admission { status: MISUSE }; }
    if row_bytes > gs_value::MAX_ROW_BYTES { return Admission { status: LIMIT }; }
    if fill.rows == targets.hard_rows || added_capacity > targets.capacity - fill.capacity {
        return if fill.rows == 0 { Admission { status: LIMIT } } else { Admission { full: true } };
    }
    if fill.rows > 0 && (fill.rows >= targets.rows || fill.bytes >= targets.bytes || row_bytes > targets.bytes - fill.bytes) {
        return Admission { full: true };
    }
    fill.rows += 1; fill.bytes += row_bytes; fill.capacity += added_capacity;
    return Admission { accepted: true };
}
