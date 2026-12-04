import .private_image;
import .catalog;
namespace gs_compaction_scan;

// Independent read-side walk of the pinned committed fd, not a pager overlay.
// Page buffers are separately rooted caller slices. O(pages + cells * key bytes)
// validation, bounded 2 KiB boundary key and at most 64 descent steps. A file-
// length visit bound and decreasing overflow remainder prevent cyclic hangs.
struct Cursor {
    file: u64, pages: u64, sequence: u64, owner: u64, kind: u32,
    header: gs_page::Header = gs_page::Header {}, position: i64 = 0,
    visits: u64 = 0, ended: bool = false,
    ancestors: u64[64] = [0;64], branches: i64[64] = [0;64], levels: u16[64] = [0;64], depth: i64 = 0,
    previous: u8[2048] = [0;2048], previous_length: i64 = 0
}
fn load<A>(adapter: A&, source: gs_backup::Source&, cursor: Cursor&, page: u8[:], id: u64) -> i32 {
    if cursor.visits >= cursor.pages * 3 + 64 { return gs_backup::CORRUPT; }
    cursor.visits += 1;
    let read = gs_private_image::read(adapter,source,cursor.file,page,id,cursor.pages); if read.status != 0 { return read.status; }
    let checked = gs_tree_page::validate_page(page,id,cursor.sequence,cursor.kind,cursor.owner);
    if checked.status != 0 { return checked.status; } cursor.header = checked.header; return 0;
}
fn start<A>(adapter: A&, source: gs_backup::Source&, cursor: Cursor&, page: u8[:], root: u64) -> i32 {
    var id = root; var expected: i64 = -1;
    for depth in gs_btree::MAX_HEIGHT {
        let status = load(adapter,source,cursor,page,id); if status != 0 { return status; }
        let h = cursor.header; if expected >= 0 && h.level != expected { return gs_backup::CORRUPT; }
        if h.type_id == gs_page::LEAF {
            if h.auxiliary_zero != gs_page::NULL_PAGE { return gs_backup::CORRUPT; }
            cursor.position = 0; cursor.ended = h.item_count == 0;
            if cursor.ended && (depth != 0 || h.auxiliary_one != gs_page::NULL_PAGE) { return gs_backup::CORRUPT; }
            return 0;
        }
        if h.item_count == 0 { return gs_backup::CORRUPT; }
        cursor.ancestors[cursor.depth] = id; cursor.branches[cursor.depth] = 0; cursor.levels[cursor.depth] = h.level; cursor.depth += 1;
        id = h.auxiliary_zero; expected = h.level - 1;
    }
    return gs_backup::CORRUPT;
}
fn cell(cursor: const Cursor&, page: const u8[:]) -> const u8[:] {
    if cursor.ended { return page[..0]; }
    let slot = gs_tree_page::slot_at(page,cursor.position); return page[slot.offset..slot.offset + slot.length];
}
fn advance<A>(adapter: A&, source: gs_backup::Source&, cursor: Cursor&, page: u8[:]) -> i32 {
    if cursor.ended { return gs_backup::MISUSE; }
    let spent = gs_backup::charge(adapter,source,1); if spent != 0 { return spent; }
    cursor.position += 1;
    if cursor.position < cursor.header.item_count { return 0; }
    let next = cursor.header.auxiliary_one;
    let last = gs_tree_page::slot_at(page,cursor.position - 1);
    if last.length > cursor.previous.len { return gs_backup::CORRUPT; }
    cursor.previous[..last.length].move_from(page[last.offset..last.offset + last.length]); cursor.previous_length = last.length;
    let previous_id = cursor.header.page_id; let previous_header = cursor.header;
    // Derive the successor from every real parent child edge, then require its
    // leaf identity to equal the sibling link. Following siblings alone could
    // silently skip a live subtree in a corrupt source and repair data loss.
    var found = false; var separator: u8[1032] = [0;1032]; var separator_length: i64 = 0;
    while cursor.depth > 0 && !found {
        let at = cursor.depth - 1;
        var status = load(adapter,source,cursor,page,cursor.ancestors[at]); if status != 0 { return status; }
        let parent = cursor.header;
        if parent.type_id != gs_page::INTERNAL || parent.level != cursor.levels[at] { return gs_backup::CORRUPT; }
        cursor.branches[at] += 1;
        if cursor.branches[at] > parent.item_count { cursor.depth -= 1; continue; }
        let slot = gs_tree_page::slot_at(page,cursor.branches[at] - 1);
        let pivot = page[slot.offset..slot.offset + slot.length]; let decoded = gs_tree_page::decode_cell(pivot,parent);
        separator_length = gs_tree_page::separator_size(decoded,cursor.kind);
        gs_tree_page::write_separator(separator,pivot,decoded,cursor.kind); var id = decoded.right_child;
        var expected = parent.level - 1;
        loop {
            status = load(adapter,source,cursor,page,id); if status != 0 { return status; }
            let h = cursor.header; if h.level != expected { return gs_backup::CORRUPT; }
            if h.type_id == gs_page::LEAF { found = true; break; }
            if h.item_count == 0 || cursor.depth >= gs_btree::MAX_HEIGHT { return gs_backup::CORRUPT; }
            cursor.ancestors[cursor.depth] = id; cursor.branches[cursor.depth] = 0; cursor.levels[cursor.depth] = h.level; cursor.depth += 1;
            id = h.auxiliary_zero; expected -= 1;
        }
    }
    if !found {
        if next != gs_page::NULL_PAGE { return gs_backup::CORRUPT; }
        cursor.ended = true; return 0;
    }
    if cursor.header.page_id != next || cursor.header.item_count == 0 || cursor.header.auxiliary_zero != previous_id { return gs_backup::CORRUPT; }
    cursor.position = 0;
    let current = cell(cursor,page);
    let minimum = gs_tree_page::decode_cell(current,cursor.header);
    let minimum_length = gs_tree_page::separator_size(minimum,cursor.kind); var actual: u8[1032] = [0;1032];
    gs_tree_page::write_separator(actual,current,minimum,cursor.kind);
    if minimum_length != separator_length || !gs_bytes::matches(actual,0,separator[..separator_length]) { return gs_backup::CORRUPT; }
    let order, compared = gs_tree_page::compare_cells(cursor.previous[..cursor.previous_length],previous_header,current,cursor.header);
    if compared != 0 { return compared; } return if order < 0 { 0 } else { gs_backup::CORRUPT };
}
fn overflow<A>(adapter: A&, source: gs_backup::Source&, cursor: const Cursor&, io: u8[:], id: u64, row: u64, size: i64) -> gs_page::DecodedHeader {
    let read = gs_private_image::read(adapter,source,cursor.file,io,id,cursor.pages);
    if read.status != 0 { return gs_page::DecodedHeader { status: read.status }; }
    let checked = gs_page::validate_common_page(io,id,cursor.sequence); if checked.status != 0 { return checked; }
    let h = checked.header;
    if h.type_id != gs_page::OVERFLOW || h.owner_id != cursor.owner || h.auxiliary_one != row || h.item_count != size ||
       !gs_format::zero(io[64 + size..]) { return gs_page::DecodedHeader { status: gs_backup::CORRUPT }; }
    return checked;
}
fn payload<A>(adapter: A&, source: gs_backup::Source&, cursor: const Cursor&, bytes: const u8[:], output: u8[:], io: u8[:]) -> gs_catalog::Result {
    let decoded = gs_tree_page::decode_cell(bytes,cursor.header); if decoded.status != 0 { return gs_catalog::Result { status: decoded.status }; }
    if cursor.kind == gs_page::TREE_INDEX { return gs_catalog::Result { status: gs_backup::MISUSE }; }
    if output.len < decoded.logical_length { return gs_catalog::Result { status: 1011, bytes: decoded.logical_length }; }
    output[..decoded.payload_length].move_from(bytes[decoded.payload_offset..decoded.payload_offset + decoded.payload_length]);
    var offset = decoded.payload_length; var next = decoded.first_overflow;
    while offset < decoded.logical_length {
        let size = min(4032,decoded.logical_length - offset);
        let checked = overflow(adapter,source,cursor,io,next,decoded.numeric_key,size); if checked.status != 0 { return gs_catalog::Result { status: checked.status }; }
        output[offset..offset + size].move_from(io[64..64 + size]); offset += size; next = checked.header.auxiliary_zero;
    }
    return gs_catalog::Result { status: if next == gs_page::NULL_PAGE { 0 } else { gs_backup::CORRUPT }, id: decoded.numeric_key, bytes: offset };
}
// Repack only overflow ownership/pointers; preserve the row envelope's stable
// RowId/layout and every payload byte, including old-layout tombstones and
// STORED generated fields. No generated-row or candidate evaluator is called.
fn repack<A>(adapter: A&, source: gs_backup::Source&, cursor: const Cursor&, bytes: u8[:], image: gs_private_image::Image&, io: u8[:]) -> i32 {
    let decoded = gs_tree_page::decode_cell(bytes,cursor.header); if decoded.status != 0 { return decoded.status; }
    if cursor.kind == gs_page::TREE_INDEX { return 0; }
    let remaining = decoded.logical_length - decoded.payload_length;
    if remaining == 0 { return 0; }
    let count = (remaining as u64 + 4031) / 4032;
    let allocated = gs_private_image::allocate(image,count); if allocated.status != 0 { return allocated.status; }
    var next = decoded.first_overflow; var offset = decoded.payload_length;
    for i in count {
        let size = min(4032,decoded.logical_length - offset);
        let checked = overflow(adapter,source,cursor,io,next,decoded.numeric_key,size); if checked.status != 0 { return checked.status; }
        next = checked.header.auxiliary_zero;
        let h = gs_page::Header { type_id: gs_page::OVERFLOW, page_id: allocated.page + i, owner_id: cursor.owner,
            sequence: image.sequence, item_count: size as u16, auxiliary_zero: if i + 1 < count { allocated.page + i + 1 } else { gs_page::NULL_PAGE },
            auxiliary_one: decoded.numeric_key };
        let encoded = gs_page::encode_common_header(io,h); if encoded != 0 { return encoded; }
        let written = gs_private_image::write(adapter,source,image,h.page_id,io); if written != 0 { return written; }
        offset += size;
    }
    if next != gs_page::NULL_PAGE { return gs_backup::CORRUPT; }
    gs_page::write_u64(bytes,16,allocated.page); return 0;
}
fn record_cell<A>(adapter: A&, source: gs_backup::Source&, image: gs_private_image::Image&, id: u64, kind: u16,
    payload: const u8[:], output: u8[:], io: u8[:]) -> gs_catalog::Result {
    let inline_bytes = min(1024,payload.len);
    if output.len < 32 + inline_bytes || payload.len > gs_catalog::MAX_RECORD_BYTES { return gs_catalog::Result { status: 1011 }; }
    let count = (payload.len - inline_bytes + 4031) / 4032; var first = gs_page::NULL_PAGE;
    if count != 0 {
        let allocated = gs_private_image::allocate(image,count as u64); if allocated.status != 0 { return gs_catalog::Result { status: allocated.status }; }
        first = allocated.page; var offset = inline_bytes;
        for i in count {
            let size = min(4032,payload.len - offset); gs_tree_page::zero_page(io); io[64..64 + size].move_from(payload[offset..offset + size]);
            let h = gs_page::Header { type_id: gs_page::OVERFLOW, page_id: first + i as u64, owner_id: 1, sequence: image.sequence,
                item_count: size as u16, auxiliary_zero: if i + 1 < count { first + i as u64 + 1 } else { gs_page::NULL_PAGE }, auxiliary_one: id };
            let encoded = gs_page::encode_common_header(io,h); if encoded != 0 { return gs_catalog::Result { status: encoded }; }
            let status = gs_private_image::write(adapter,source,image,h.page_id,io); if status != 0 { return gs_catalog::Result { status: status }; }
            offset += size;
        }
    }
    for &byte in output[..32] { byte = 0; }
    gs_page::write_u64(output,0,id); gs_page::write_u32(output,8,inline_bytes as u32); gs_page::write_u32(output,12,payload.len as u32);
    gs_page::write_u64(output,16,first); gs_page::write_u32(output,24,kind); output[32..32 + inline_bytes].move_from(payload[..inline_bytes]);
    return gs_catalog::Result { id: id, bytes: 32 + inline_bytes };
}
