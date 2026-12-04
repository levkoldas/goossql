import .page;
import .bytes;
import .value;
namespace gs_tree_page;

const OK: i32 = 0;
const LIMIT: i32 = 1011;
const CORRUPT: i32 = 1013;
const FORMAT_UNSUPPORTED: i32 = 1014;
const MISUSE: i32 = 1016;
const MAX_KEY_BYTES = 1024;
const MAX_SEPARATOR_BYTES = 1032;
const MAX_INDEX_CELL_BYTES = 2000;
const MAX_INLINE_BYTES = 1024;

// Format: specification §§15,16,30. Slotted-page reference:
// https://www.sqlite.org/fileformat.html#b_tree_pages
// B+ tree search/split reference: Bayer/McCreight, Organization and Maintenance
// of Large Ordered Indexes, https://doi.org/10.1007/BF00288683
// This is a page kernel, not a tree/transaction manager. The caller atomically
// applies the returned neighboring-leaf change and parent separator. Encoded
// logical keys must already be canonical for the catalog's index term types;
// this layer compares the complete encoded bytes, never INCLUDE bytes.
// Validation: O(P+n), since disjoint cell/key bytes participate in at most two
// adjacent comparisons. Repacking/insertion/removal/split: O(P+n*K) time,
// O(1) local space (P=4096, K<=1024); caller owns scratch. Validated binary
// search: O(K log n). Split boundary selection: O(n), O(1) auxiliary space.

struct Cell {
    status: i32 = OK,
    numeric_key: u64 = 0,
    row_id: u64 = 0,
    right_child: u64 = gs_page::NULL_PAGE,
    first_overflow: u64 = gs_page::NULL_PAGE,
    key_offset: i64 = 0,
    key_length: i64 = 0,
    payload_offset: i64 = 0,
    payload_length: i64 = 0,
    logical_length: u32 = 0,
    layout_version: u32 = 0
}
struct Slot { status: i32 = OK, offset: i64 = 0, length: i64 = 0 }
struct Search { status: i32 = OK, position: i64 = 0, equal: bool = false, child: u64 = gs_page::NULL_PAGE, comparisons: u64 = 0 }
struct SplitPlan {
    status: i32 = OK,
    boundary: i64 = 0,
    left_count: i64 = 0,
    right_count: i64 = 0,
    left_bytes: i64 = 0,
    right_bytes: i64 = 0
}
struct SplitResult {
    status: i32 = OK,
    separator_length: i64 = 0,
    // A leaf split requires old_next.previous_leaf = right_page_id. NULL means
    // no neighbor exists; internal splits always return NULL here.
    neighbor_page: u64 = gs_page::NULL_PAGE,
    neighbor_previous: u64 = gs_page::NULL_PAGE
}

fn valid_row_id(id: u64) -> bool { return id >= 1 && id <= 9223372036854775807; }
fn valid_numeric_key(kind: u32, id: u64) -> bool {
    if kind == gs_page::TREE_CATALOG { return id >= 16 && id != gs_page::NULL_PAGE; }
    return valid_row_id(id);
}
fn read_be_u64(bytes: const u8[:], offset: i64) -> u64 {
    var value: u64 = 0;
    for i in 8 { value = (value << 8) | bytes[offset + i]; }
    return value;
}

fn decode_cell(cell: const u8[:], h: const gs_page::Header&) -> Cell {
    if h.flags != gs_page::TREE_TABLE && h.flags != gs_page::TREE_INDEX && h.flags != gs_page::TREE_CATALOG {
        return Cell { status: FORMAT_UNSUPPORTED };
    }
    if h.type_id == gs_page::INTERNAL {
        if cell.len < 12 { return Cell { status: CORRUPT }; }
        let length: i64 = gs_page::read_u16(cell, 0);
        if gs_page::read_u16(cell, 2) != 0 { return Cell { status: FORMAT_UNSUPPORTED }; }
        let child: u64 = gs_page::read_u64(cell, 4);
        if child == gs_page::NULL_PAGE || !gs_page::data_pointer(child, h.page_id) || cell.len != 12 + length {
            return Cell { status: CORRUPT };
        }
        if h.flags == gs_page::TREE_INDEX {
            if length < 9 || length > MAX_SEPARATOR_BYTES { return Cell { status: CORRUPT }; }
            let row_id = read_be_u64(cell, cell.len - 8);
            if !valid_row_id(row_id) { return Cell { status: CORRUPT }; }
            return Cell { right_child: child, row_id: row_id, key_offset: 12, key_length: length - 8 };
        }
        if length != 8 { return Cell { status: CORRUPT }; }
        let key: u64 = gs_page::read_u64(cell, 12);
        if !valid_numeric_key(h.flags, key) { return Cell { status: CORRUPT }; }
        return Cell { numeric_key: key, right_child: child, key_offset: 12, key_length: 8 };
    }
    if h.type_id != gs_page::LEAF { return Cell { status: CORRUPT }; }
    if h.flags == gs_page::TREE_INDEX {
        if cell.len < 16 || cell.len > MAX_INDEX_CELL_BYTES { return Cell { status: CORRUPT }; }
        let length: i64 = gs_page::read_u16(cell, 0);
        if gs_page::read_u16(cell, 2) != 0 { return Cell { status: FORMAT_UNSUPPORTED }; }
        let row_id: u64 = gs_page::read_u64(cell, 4);
        let included: i64 = gs_page::read_u32(cell, 12);
        if length < 1 || length > MAX_KEY_BYTES || !valid_row_id(row_id) || cell.len != 16 + length + included {
            return Cell { status: CORRUPT };
        }
        return Cell { row_id: row_id, key_offset: 16, key_length: length, payload_offset: 16 + length, payload_length: included };
    }
    if cell.len < 32 { return Cell { status: CORRUPT }; }
    let key: u64 = gs_page::read_u64(cell, 0);
    let inline_bytes: i64 = gs_page::read_u32(cell, 8);
    let logical: u32 = gs_page::read_u32(cell, 12);
    let overflow: u64 = gs_page::read_u64(cell, 16);
    let layout: u32 = gs_page::read_u32(cell, 24);
    if gs_page::read_u32(cell, 28) != 0 { return Cell { status: FORMAT_UNSUPPORTED }; }
    if !valid_numeric_key(h.flags, key) || logical > gs_value::MAX_ROW_BYTES || inline_bytes > MAX_INLINE_BYTES || inline_bytes > logical || cell.len != 32 + inline_bytes {
        return Cell { status: CORRUPT };
    }
    if inline_bytes == logical {
        if overflow != gs_page::NULL_PAGE { return Cell { status: CORRUPT }; }
    } else if overflow == gs_page::NULL_PAGE || !gs_page::data_pointer(overflow, h.page_id) {
        return Cell { status: CORRUPT };
    }
    if layout == 0 || (h.flags == gs_page::TREE_CATALOG && layout > 6) { return Cell { status: CORRUPT }; }
    return Cell { numeric_key: key, row_id: key, first_overflow: overflow, key_length: 8,
        payload_offset: 32, payload_length: inline_bytes, logical_length: logical, layout_version: layout };
}

// Bounds checked independently of checksum/header authentication, so malformed
// external slot indices and directory values never reach a trapping subscript.
fn slot_at(page: const u8[:], index: i64) -> Slot {
    if page.len != gs_page::PAGE_BYTES { return Slot { status: CORRUPT }; }
    let count: i64 = gs_page::read_u16(page, 44);
    if count > (gs_page::PAGE_BYTES - gs_page::HEADER_BYTES) / 4 || index < 0 || index >= count {
        return Slot { status: CORRUPT };
    }
    let offset: i64 = gs_page::read_u16(page, 64 + index * 4);
    let length: i64 = gs_page::read_u16(page, 66 + index * 4);
    if offset < 64 + count * 4 || length == 0 || !gs_page::contains(page, offset, length) {
        return Slot { status: CORRUPT };
    }
    return Slot { offset: offset, length: length };
}
fn compare_cells(a: const u8[:], ah: const gs_page::Header&, b: const u8[:], bh: const gs_page::Header&) -> i32, i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return compare_cells_metered(a,ah,b,bh,meter,context,gs_work::uninterrupted);
}
fn compare_cells_metered<C,Poll>(a: const u8[:], ah: const gs_page::Header&, b: const u8[:],
    bh: const gs_page::Header&, meter: gs_work::Meter&, context: C&) -> i32, i32 {
    if !gs_work::spend(meter,context,1,Poll) { return 0, meter.status; }
    if ah.flags != bh.flags { return 0, MISUSE; }
    let av = decode_cell(a, ah);
    if av.status != OK { return 0, av.status; }
    let bv = decode_cell(b, bh);
    if bv.status != OK { return 0, bv.status; }
    if ah.flags != gs_page::TREE_INDEX {
        return if av.numeric_key < bv.numeric_key { -1 } else if av.numeric_key > bv.numeric_key { 1 } else { 0 }, OK;
    }
    let common = if av.key_length < bv.key_length { av.key_length } else { bv.key_length };
    for i in common {
        if !gs_work::spend(meter,context,1,Poll) { return 0, meter.status; }
        let x = a[av.key_offset + i]; let y = b[bv.key_offset + i];
        if x < y { return -1, OK; }
        if x > y { return 1, OK; }
    }
    if av.key_length < bv.key_length { return -1, OK; }
    if av.key_length > bv.key_length { return 1, OK; }
    return if av.row_id < bv.row_id { -1 } else if av.row_id > bv.row_id { 1 } else { 0 }, OK;
}
fn validate_page(page: const u8[:], page_id: u64, sequence: u64, kind: u32, owner: u64) -> gs_page::DecodedHeader {
    let decoded = gs_page::validate_common_page(page, page_id, sequence);
    if decoded.status != OK { return decoded; }
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return validate_authenticated_metered(page,decoded.header,kind,owner,meter,context,gs_work::uninterrupted);
}
// Internal pager/cache contract: h was authenticated against this exact scoped
// immutable image by common-page validation. Never pass a caller-supplied header.
// Unlike validate_page/checked_page this deliberately does not repeat its CRC.
// O(P+n) time, O(1) scratch: intervals are disjoint and each key participates
// in at most two adjacent comparisons. Each cell/key step is admitted separately.
fn validate_authenticated_metered<C,Poll>(page: const u8[:], h: const gs_page::Header&, kind: u32, owner: u64,
    meter: gs_work::Meter&, context: C&) -> gs_page::DecodedHeader {
    if page.len != gs_page::PAGE_BYTES { return gs_page::DecodedHeader { status: CORRUPT }; }
    if (h.type_id != gs_page::LEAF && h.type_id != gs_page::INTERNAL) || h.flags != kind || h.owner_id != owner {
        return gs_page::DecodedHeader { status: CORRUPT };
    }
    let intervals = gs_page::validate_slotted_intervals_metered(page,meter,context,Poll);
    if intervals != OK { return gs_page::DecodedHeader { status: intervals }; }
    for i in h.item_count {
        if !gs_work::spend(meter,context,1,Poll) { return gs_page::DecodedHeader { status: meter.status }; }
        let s = slot_at(page, i);
        let current = page[s.offset..s.offset + s.length];
        let cell = decode_cell(current, h);
        if cell.status != OK { return gs_page::DecodedHeader { status: cell.status }; }
        if i > 0 {
            let previous = slot_at(page, i - 1);
            let order, status = compare_cells_metered(page[previous.offset..previous.offset + previous.length], h, current, h,meter,context,Poll);
            if status != OK { return gs_page::DecodedHeader { status: status }; }
            if order >= 0 { return gs_page::DecodedHeader { status: CORRUPT }; }
        }
    }
    return gs_page::DecodedHeader { header: h };
}
fn checked_page(page: const u8[:]) -> gs_page::DecodedHeader {
    if page.len != gs_page::PAGE_BYTES { return gs_page::DecodedHeader { status: CORRUPT }; }
    return validate_page(page, gs_page::read_u64(page, 8), gs_page::read_u64(page, 24), gs_page::read_u32(page, 36), gs_page::read_u64(page, 16));
}

// The probe is a complete valid leaf or internal cell of this same tree kind.
// Internal equality routes RIGHT (upper_bound); leaves use lower_bound.
fn lower_bound(page: const u8[:], probe: const u8[:], probe_header: const gs_page::Header&) -> Search {
    let decoded = checked_page(page);
    if decoded.status != OK { return Search { status: decoded.status }; }
    return lower_bound_validated(page,decoded.header,probe,probe_header);
}
// Internal search kernel: the exact immutable page/header pair has passed full
// tree validation in this call or is held by the native cache's validated pin.
// Public raw-page lower_bound above always authenticates and validates first.
fn lower_bound_validated(page: const u8[:], h: const gs_page::Header&, probe: const u8[:],
    probe_header: const gs_page::Header&) -> Search {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return lower_bound_validated_metered(page,h,probe,probe_header,meter,context,gs_work::uninterrupted);
}
fn lower_bound_validated_metered<C,Poll>(page: const u8[:], h: const gs_page::Header&, probe: const u8[:],
    probe_header: const gs_page::Header&, meter: gs_work::Meter&, context: C&) -> Search {
    let pv = decode_cell(probe, probe_header);
    if pv.status != OK { return Search { status: pv.status }; }
    if h.flags != probe_header.flags { return Search { status: MISUSE }; }
    var low: i64 = 0; var high: i64 = h.item_count; var comparisons: u64 = 0;
    while low < high {
        let middle = low + (high - low) / 2;
        let s = slot_at(page, middle);
        let order, status = compare_cells_metered(page[s.offset..s.offset + s.length], h, probe, probe_header,meter,context,Poll);
        if status != OK { return Search { status: status, comparisons: comparisons }; }
        comparisons += 1;
        if order < 0 { low = middle + 1; } else { high = middle; }
    }
    var equal = false;
    if low < h.item_count {
        let s = slot_at(page, low);
        let order, status = compare_cells_metered(page[s.offset..s.offset + s.length], h, probe, probe_header,meter,context,Poll);
        if status != OK { return Search { status: status, comparisons: comparisons }; }
        equal = order == 0;
        comparisons += 1;
    }
    var child = gs_page::NULL_PAGE;
    if h.type_id == gs_page::INTERNAL {
        let child_position = if equal { low } else { low - 1 };
        child = h.auxiliary_zero;
        if child_position >= 0 {
            let s = slot_at(page, child_position);
            child = decode_cell(page[s.offset..s.offset + s.length], h).right_child;
        }
    }
    return Search { position: low, equal: equal, child: child, comparisons: comparisons };
}

fn insertion_status(page: const u8[:], h: const gs_page::Header&, cell: const u8[:], position: i64) -> i32 {
    if position < 0 || position > h.item_count { return MISUSE; }
    if h.flags == gs_page::TREE_INDEX {
        if (h.type_id == gs_page::LEAF && cell.len > MAX_INDEX_CELL_BYTES) ||
            (cell.len >= 2 && gs_page::read_u16(cell, 0) > (if h.type_id == gs_page::INTERNAL { MAX_SEPARATOR_BYTES } else { MAX_KEY_BYTES })) { return LIMIT; }
    } else if h.type_id == gs_page::LEAF && cell.len >= 12 && gs_page::read_u32(cell, 8) > MAX_INLINE_BYTES { return LIMIT; }
    let decoded = decode_cell(cell, h);
    if decoded.status != OK { return decoded.status; }
    if position > 0 {
        let s = slot_at(page, position - 1);
        if compare_cells(page[s.offset..s.offset + s.length], h, cell, h) >= 0 { return CORRUPT; }
    }
    if position < h.item_count {
        let s = slot_at(page, position);
        if compare_cells(cell, h, page[s.offset..s.offset + s.length], h) >= 0 { return CORRUPT; }
    }
    return OK;
}
fn zero_page(page: u8[:]) { for i in page.len { page[i] = 0; } }
// Private construction primitive: only called after public preflight proves the
// lengths, destination capacity and cell envelopes. No checked operation fails.
fn append_cell(page: u8[:], h: gs_page::Header&, cell: const u8[:]) {
    h.upper = (h.upper - cell.len) as u16;
    page[h.upper..h.upper + cell.len].move_from(cell);
    gs_page::write_u16(page, 64 + 4 * h.item_count, h.upper);
    gs_page::write_u16(page, 66 + 4 * h.item_count, cell.len as u16);
    h.item_count += 1;
    h.lower += 4;
}
fn empty_header(h: gs_page::Header) -> gs_page::Header {
    var result = h; result.lower = 64; result.upper = 4096; result.item_count = 0; return result;
}
fn edit_page(page: u8[:], scratch: u8[:], cell: const u8[:], position: i64, remove: bool) -> i32 {
    let decoded = checked_page(page);
    if decoded.status != OK { return decoded.status; }
    let h = decoded.header;
    if scratch.len != 4096 || gs_bytes::overlaps(page, scratch) || gs_bytes::overlaps(cell, scratch) { return MISUSE; }
    if remove {
        if position < 0 || position >= h.item_count { return MISUSE; }
    } else if position >= 0 {
        let status = insertion_status(page, h, cell, position);
        if status != OK { return status; }
        if cell.len + 4 > h.upper - h.lower { return LIMIT; }
    }
    zero_page(scratch);
    var output = empty_header(h);
    for i in h.item_count {
        if !remove && position == i { append_cell(scratch, output, cell); }
        if !remove || position != i {
            let s = slot_at(page, i);
            append_cell(scratch, output, page[s.offset..s.offset + s.length]);
        }
    }
    if !remove && position == h.item_count { append_cell(scratch, output, cell); }
    gs_page::encode_common_header(scratch, output);
    page.move_from(scratch);
    return OK;
}
fn insert(page: u8[:], scratch: u8[:], cell: const u8[:], position: i64) -> i32 {
    if position < 0 { return MISUSE; }
    return edit_page(page, scratch, cell, position, false);
}
fn remove(page: u8[:], scratch: u8[:], position: i64) -> i32 {
    return edit_page(page, scratch, "", position, true);
}
fn repack(page: u8[:], scratch: u8[:]) -> i32 {
    return edit_page(page, scratch, "", -1, false);
}

fn virtual_slot(page: const u8[:], incoming: const u8[:], position: i64, index: i64) -> Slot {
    if index == position { return Slot { length: incoming.len }; }
    return slot_at(page, if index < position { index } else { index - 1 });
}
fn choose_split(page: const u8[:], incoming: const u8[:], position: i64) -> SplitPlan {
    let decoded = checked_page(page);
    if decoded.status != OK { return SplitPlan { status: decoded.status }; }
    return choose_split_validated(page, decoded.header, incoming, position);
}
// PDF §16 permits denser right-edge leaves for increasing keys. The fillfactor
// rationale is PostgreSQL nbtsplitloc.c (algorithm reference, no imported code):
// https://doxygen.postgresql.org/nbtsplitloc_8c_source.html . Only a true append
// to the rightmost leaf targets 90% left occupancy; other splits balance bytes.
// Every candidate still includes the incoming cell and must fit both pages.
fn choose_split_validated(page: const u8[:], h: const gs_page::Header&, incoming: const u8[:], position: i64) -> SplitPlan {
    let status = insertion_status(page, h, incoming, position);
    if status != OK { return SplitPlan { status: status }; }
    let count: i64 = h.item_count + 1;
    let total: i64 = 4096 - h.upper + 4 * h.item_count + incoming.len + 4;
    let right_append = h.type_id == gs_page::LEAF && h.auxiliary_one == gs_page::NULL_PAGE && position == h.item_count;
    var prefix: i64 = 0;
    var best_difference: i64 = 9223372036854775807;
    var result = SplitPlan { status: LIMIT };
    for boundary in count {
        let size = virtual_slot(page, incoming, position, boundary).length + 4;
        let right_count = count - boundary - (if h.type_id == gs_page::INTERNAL { 1 } else { 0 });
        let left_bytes = prefix;
        let right_bytes = total - prefix - (if h.type_id == gs_page::INTERNAL { size } else { 0 });
        if boundary > 0 && right_count > 0 && left_bytes <= 4032 && right_bytes <= 4032 {
            let target = if right_append { 4032 * 9 / 10 } else { right_bytes };
            let difference = if left_bytes > target { left_bytes - target } else { target - left_bytes };
            if difference < best_difference {
                best_difference = difference;
                result = SplitPlan { boundary: boundary, left_count: boundary, right_count: right_count, left_bytes: left_bytes, right_bytes: right_bytes };
            }
        }
        prefix += size;
    }
    return result;
}
fn separator_size(cell: const Cell&, kind: u32) -> i64 {
    return if kind == gs_page::TREE_INDEX { cell.key_length + 8 } else { 8 };
}
fn write_separator(output: u8[:], bytes: const u8[:], cell: const Cell&, kind: u32) {
    if kind != gs_page::TREE_INDEX { gs_page::write_u64(output, 0, cell.numeric_key); return; }
    output[..cell.key_length].move_from(bytes[cell.key_offset..cell.key_offset + cell.key_length]);
    for i in 8 { output[cell.key_length + i] = (cell.row_id >> (8 * (7 - i))) as! u8; }
}

// Internal split promotes the boundary separator: its right child becomes the
// right page's leftmost child. Leaf split copies (does not remove) right minimum.
// All buffers including separator are checked before even scratch is changed.
fn split(page: u8[:], right: u8[:], scratch: u8[:], incoming: const u8[:], position: i64, right_page_id: u64, separator: u8[:]) -> SplitResult {
    let decoded = checked_page(page);
    if decoded.status != OK { return SplitResult { status: decoded.status }; }
    let h = decoded.header;
    let plan = choose_split_validated(page, h, incoming, position);
    if plan.status != OK { return SplitResult { status: plan.status }; }
    if right.len != 4096 || scratch.len != 4096 || gs_bytes::overlaps(page, right) || gs_bytes::overlaps(page, scratch) || gs_bytes::overlaps(right, scratch) ||
        gs_bytes::overlaps(incoming, page) || gs_bytes::overlaps(incoming, right) || gs_bytes::overlaps(incoming, scratch) ||
        gs_bytes::overlaps(separator, page) || gs_bytes::overlaps(separator, right) || gs_bytes::overlaps(separator, scratch) || gs_bytes::overlaps(separator, incoming) {
        return SplitResult { status: MISUSE };
    }
    if right_page_id < 2 || right_page_id == gs_page::NULL_PAGE || right_page_id == h.page_id ||
        right_page_id == h.auxiliary_zero || right_page_id == h.auxiliary_one { return SplitResult { status: MISUSE }; }
    let pivot_slot = virtual_slot(page, incoming, position, plan.boundary);
    // Slices remain valid here; incoming is required disjoint from every output.
    let pivot_bytes = if plan.boundary == position { incoming } else { page[pivot_slot.offset..pivot_slot.offset + pivot_slot.length] };
    let pivot = decode_cell(pivot_bytes, h);
    let required = separator_size(pivot, h.flags);
    if separator.len < required { return SplitResult { status: MISUSE }; }
    var left_header = empty_header(h);
    var right_header = empty_header(h);
    right_header.page_id = right_page_id;
    if h.type_id == gs_page::LEAF {
        left_header.auxiliary_one = right_page_id;
        right_header.auxiliary_zero = h.page_id;
    } else {
        right_header.auxiliary_zero = pivot.right_child;
        for i in h.item_count {
            let s = slot_at(page, i);
            if decode_cell(page[s.offset..s.offset + s.length], h).right_child == right_page_id { return SplitResult { status: MISUSE }; }
        }
        if decode_cell(incoming, h).right_child == right_page_id { return SplitResult { status: MISUSE }; }
    }
    // Validate new self-references/headers before mutation.
    let left_status = gs_page::validate_header_fields(left_header, left_header.page_id, left_header.sequence);
    let right_status = gs_page::validate_header_fields(right_header, right_header.page_id, right_header.sequence);
    if left_status != OK { return SplitResult { status: left_status }; }
    if right_status != OK { return SplitResult { status: right_status }; }
    for i in plan.boundary..h.item_count + 1 {
        if h.type_id == gs_page::INTERNAL && i == plan.boundary { continue; }
        let s = virtual_slot(page, incoming, position, i);
        let bytes = if i == position { incoming } else { page[s.offset..s.offset + s.length] };
        let status = decode_cell(bytes, right_header).status;
        if status != OK { return SplitResult { status: status }; }
    }
    write_separator(separator, pivot_bytes, pivot, h.flags);
    scratch.move_from(page);
    zero_page(page); zero_page(right);
    for i in h.item_count + 1 {
        if h.type_id == gs_page::INTERNAL && i == plan.boundary { continue; }
        let s = virtual_slot(scratch, incoming, position, i);
        let bytes = if i == position { incoming } else { scratch[s.offset..s.offset + s.length] };
        if i < plan.boundary { append_cell(page, left_header, bytes); }
        else { append_cell(right, right_header, bytes); }
    }
    gs_page::encode_common_header(page, left_header);
    gs_page::encode_common_header(right, right_header);
    return SplitResult { separator_length: required,
        neighbor_page: if h.type_id == gs_page::LEAF { h.auxiliary_one } else { gs_page::NULL_PAGE },
        neighbor_previous: if h.type_id == gs_page::LEAF && h.auxiliary_one != gs_page::NULL_PAGE { right_page_id } else { gs_page::NULL_PAGE } };
}
