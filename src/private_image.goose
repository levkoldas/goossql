import .backup;
import .btree;
namespace gs_private_image;

// Private, unpublished files only. No journal Context and no SQL transactions.
// Sorted bulk loading: https://cs186berkeley.net/sp22/resources/static/notes/n04-B+Trees.pdf
// Leaves are streamed once, then child levels are streamed bottom-up. Internal
// levels occupy consecutive PageIds; leaves use their real sibling links. A
// final singleton group borrows the preceding child before that parent is
// written. O(cells + pages * height) page work, O(1) admitted page workspace;
// no database-sized frontier, retained dirty overlay, or external sort run.
// Source index order is already sorted; the mandatory FULL checker must still
// derive/sort expected entries with its quota-governed external implementation.
struct Image {
    file: u64, sequence: u64, next_page: u64 = 2, byte_limit: u64,
    failure: gs_backup::Result = gs_backup::Result {}
}
struct Allocation { status: i32 = 0, page: u64 = gs_page::NULL_PAGE }
struct Bulk {
    header: gs_page::Header = gs_page::Header {}, first: u64 = gs_page::NULL_PAGE,
    leaves: u64 = 0, previous_length: i64 = 0, root: u64 = gs_page::NULL_PAGE,
    started: bool = false, finished: bool = false
}
struct Scratch { page: u8[:], io: u8[:], previous: u8[:], separator: u8[:], entry: u8[:] }
fn charge<A>(adapter: A&, source: gs_backup::Source&, units: u64) -> i32 {
    var remaining = units;
    while remaining != 0 {
        let step = min(remaining,1024); let status = gs_backup::charge(adapter,source,step);
        if status != 0 { return status; } remaining -= step;
    }
    return 0;
}
fn allocate(image: Image&, count: u64 = 1) -> Allocation {
    if image.failure.status != 0 { return Allocation { status: image.failure.status }; }
    let maximum = min(image.byte_limit / 4096,gs_pager::MAX_PAGES);
    if count == 0 || image.next_page > maximum || count > maximum - image.next_page {
        image.failure = gs_backup::Result { status: gs_backup::CORRUPT, phase: gs_backup::COPY };
        if count != 0 { image.failure.status = 1011; }
        return Allocation { status: image.failure.status };
    }
    let page = image.next_page; image.next_page += count; return Allocation { page: page };
}
fn write<A>(adapter: A&, source: gs_backup::Source&, image: Image&, id: u64, bytes: const u8[:]) -> i32 {
    if image.failure.status != 0 { return image.failure.status; }
    if bytes.len != 4096 || id >= image.next_page { return gs_backup::MISUSE; }
    let spent = charge(adapter,source,8192);
    if spent != 0 { image.failure = gs_backup::Result { status: spent, phase: gs_backup::COPY }; return spent; }
    let transfer = adapter.write(image.file,bytes,id * 4096);
    if transfer.cancelled { image.failure = gs_backup::Result { status: 1010, phase: gs_backup::COPY }; }
    else if transfer.status != 0 { image.failure = gs_backup::native_failure(transfer.status,transfer.error,gs_backup::COPY); }
    else if transfer.bytes != 4096 { image.failure = gs_backup::Result { status: gs_backup::IO, phase: gs_backup::COPY }; }
    return image.failure.status;
}
fn read<A>(adapter: A&, source: gs_backup::Source&, file: u64, bytes: u8[:], id: u64, pages: u64) -> gs_backup::Result {
    if bytes.len != 4096 || id >= pages { return gs_backup::Result { status: gs_backup::CORRUPT, phase: gs_backup::COPY }; }
    let spent = charge(adapter,source,8192);
    if spent != 0 { return gs_backup::Result { status: spent, phase: gs_backup::COPY }; }
    return gs_backup::exact_read(adapter,file,bytes,id * 4096,gs_backup::COPY);
}
fn start_at(image: Image&, bulk: Bulk&, s: Scratch, owner: u64, kind: u32, first_page: u64) -> i32 {
    if bulk.started || s.page.len != 4096 || s.io.len != 4096 || s.previous.len < 2048 || s.separator.len < 1032 || s.entry.len < 1044 ||
       (kind != gs_page::TREE_TABLE && kind != gs_page::TREE_INDEX && kind != gs_page::TREE_CATALOG) ||
       (if kind == gs_page::TREE_CATALOG { owner != gs_page::SYSTEM_OWNER } else { !gs_page::valid_object_id(owner) }) ||
       first_page < 2 || first_page >= image.next_page { return gs_backup::MISUSE; }
    gs_tree_page::zero_page(s.page);
    bulk.header = gs_page::Header { type_id: gs_page::LEAF, page_id: first_page, owner_id: owner,
        sequence: image.sequence, flags: kind, lower: 64, upper: 4096 };
    bulk.first = first_page; bulk.leaves = 1; bulk.started = true; return 0;
}
fn start(image: Image&, bulk: Bulk&, s: Scratch, owner: u64, kind: u32) -> i32 {
    if bulk.started || s.page.len != 4096 || s.io.len != 4096 || s.previous.len < 2048 || s.separator.len < 1032 || s.entry.len < 1044 ||
       (kind != gs_page::TREE_TABLE && kind != gs_page::TREE_INDEX && kind != gs_page::TREE_CATALOG) ||
       (if kind == gs_page::TREE_CATALOG { owner != gs_page::SYSTEM_OWNER } else { !gs_page::valid_object_id(owner) }) { return gs_backup::MISUSE; }
    let allocated = allocate(image); if allocated.status != 0 { return allocated.status; }
    return start_at(image,bulk,s,owner,kind,allocated.page);
}
fn flush<A>(adapter: A&, source: gs_backup::Source&, image: Image&, s: Scratch, header: gs_page::Header) -> i32 {
    let encoded = gs_page::encode_common_header(s.page,header); if encoded != 0 { return encoded; }
    return write(adapter,source,image,header.page_id,s.page);
}
fn append<A>(adapter: A&, source: gs_backup::Source&, image: Image&, bulk: Bulk&, s: Scratch, cell: const u8[:]) -> i32 {
    if !bulk.started || bulk.finished || cell.len > s.previous.len { return gs_backup::MISUSE; }
    let decoded = gs_tree_page::decode_cell(cell,bulk.header); if decoded.status != 0 { return decoded.status; }
    let spent = charge(adapter,source,cell.len as u64 * 2 + 1); if spent != 0 { return spent; }
    if bulk.previous_length != 0 {
        let order, compared = gs_tree_page::compare_cells(s.previous[..bulk.previous_length],bulk.header,cell,bulk.header);
        if compared != 0 { return compared; } if order >= 0 { return gs_backup::CORRUPT; }
    }
    if bulk.header.item_count > 0 && (cell.len + 4 > bulk.header.upper - bulk.header.lower ||
       (4096 - bulk.header.upper + 4 * bulk.header.item_count) >= 3428) {
        let allocated = allocate(image); if allocated.status != 0 { return allocated.status; }
        bulk.header.auxiliary_one = allocated.page;
        let status = flush(adapter,source,image,s,bulk.header); if status != 0 { return status; }
        let previous = bulk.header.page_id;
        bulk.header = gs_tree_page::empty_header(bulk.header); bulk.header.page_id = allocated.page;
        bulk.header.auxiliary_zero = previous; bulk.header.auxiliary_one = gs_page::NULL_PAGE;
        gs_tree_page::zero_page(s.page); bulk.leaves += 1;
    }
    if cell.len + 4 > bulk.header.upper - bulk.header.lower { return 1011; }
    gs_tree_page::append_cell(s.page,bulk.header,cell);
    s.previous[..cell.len].move_from(cell); bulk.previous_length = cell.len; return 0;
}
struct Minimum { status: i32 = 0, length: i64 = 0, next: u64 = gs_page::NULL_PAGE }
fn minimum<A>(adapter: A&, source: gs_backup::Source&, image: Image&, s: Scratch, child: u64, owner: u64, kind: u32, level: u16) -> Minimum {
    var id = child; var expected = level; var next = gs_page::NULL_PAGE;
    for depth in gs_btree::MAX_HEIGHT {
        let read_result = read(adapter,source,image.file,s.io,id,image.next_page);
        if read_result.status != 0 { image.failure = read_result; return Minimum { status: read_result.status }; }
        let checked = gs_tree_page::validate_page(s.io,id,image.sequence,kind,owner);
        if checked.status != 0 { return Minimum { status: checked.status }; }
        let h = checked.header; if h.level != expected { return Minimum { status: gs_backup::CORRUPT }; }
        if depth == 0 { next = if level == 0 { h.auxiliary_one } else { child + 1 }; }
        if expected == 0 {
            if h.item_count == 0 { return Minimum { status: gs_backup::CORRUPT }; }
            let slot = gs_tree_page::slot_at(s.io,0); let cell = s.io[slot.offset..slot.offset + slot.length];
            let decoded = gs_tree_page::decode_cell(cell,h); if decoded.status != 0 { return Minimum { status: decoded.status }; }
            let length = gs_tree_page::separator_size(decoded,kind);
            gs_tree_page::write_separator(s.separator,cell,decoded,kind); return Minimum { length: length, next: next };
        }
        id = h.auxiliary_zero; expected -= 1;
    }
    return Minimum { status: 1011 };
}
fn finish<A>(adapter: A&, source: gs_backup::Source&, image: Image&, bulk: Bulk&, s: Scratch) -> i32 {
    if !bulk.started || bulk.finished { return gs_backup::MISUSE; }
    var status = flush(adapter,source,image,s,bulk.header); if status != 0 { return status; }
    var first = bulk.first; var count = bulk.leaves; var level: u16 = 0;
    let owner = bulk.header.owner_id; let kind = bulk.header.flags;
    while count > 1 {
        if level + 1 >= gs_btree::MAX_HEIGHT { return 1011; }
        var consumed: u64 = 0; var child = first; var parents: u64 = 0; var next_first = gs_page::NULL_PAGE;
        while consumed < count {
            let allocated = allocate(image); if allocated.status != 0 { return allocated.status; }
            if parents == 0 { next_first = allocated.page; } parents += 1;
            gs_tree_page::zero_page(s.page);
            var h = gs_page::Header { type_id: gs_page::INTERNAL, page_id: allocated.page, owner_id: owner,
                sequence: image.sequence, flags: kind, lower: 64, upper: 4096, level: level + 1, auxiliary_zero: child };
            let initial = minimum(adapter,source,image,s,child,owner,kind,level); if initial.status != 0 { return initial.status; }
            child = initial.next; consumed += 1;
            while consumed < count {
                let candidate = minimum(adapter,source,image,s,child,owner,kind,level); if candidate.status != 0 { return candidate.status; }
                let length = gs_btree::internal_cell(s.entry,s.separator[..candidate.length],child);
                if length + 4 > h.upper - h.lower {
                    if count - consumed == 1 && h.item_count > 1 {
                        // Pop the last child into the next group, keeping at
                        // least two children in every nonroot internal page.
                        let slot = gs_tree_page::Slot { offset: gs_page::read_u16(s.page,64 + 4 * (h.item_count - 1)),
                            length: gs_page::read_u16(s.page,66 + 4 * (h.item_count - 1)) };
                        child = gs_page::read_u64(s.page,slot.offset + 4); consumed -= 1;
                        for &byte in s.page[slot.offset..slot.offset + slot.length] { byte = 0; }
                        for &byte in s.page[64 + 4 * (h.item_count - 1)..64 + 4 * h.item_count] { byte = 0; }
                        h.upper = (h.upper + slot.length) as u16; h.lower -= 4; h.item_count -= 1;
                    }
                    break;
                }
                if h.item_count > 0 && (4096 - h.upper + 4 * h.item_count) >= 3428 && count - consumed > 1 { break; }
                gs_tree_page::append_cell(s.page,h,s.entry[..length]); child = candidate.next; consumed += 1;
            }
            if h.item_count == 0 { return gs_backup::CORRUPT; }
            status = flush(adapter,source,image,s,h); if status != 0 { return status; }
        }
        first = next_first; count = parents; level += 1;
    }
    bulk.root = first; bulk.finished = true; return 0;
}
