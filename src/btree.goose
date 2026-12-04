import .pager;
import .tree_page;
namespace gs_btree;

const OK: i32 = 0;
const NOT_FOUND: i32 = 1;
const CONSTRAINT: i32 = 1006;
const LIMIT: i32 = 1011;
const CORRUPT: i32 = 1013;
const MISUSE: i32 = 1016;
const MAX_HEIGHT = 64;
struct Tree { db: i64 = -1, root: u64 = gs_page::NULL_PAGE, owner: u64 = 16, kind: u32 = gs_page::TREE_TABLE }
struct TreeResult { status: i32 = OK, tree: Tree = Tree {} }
struct Cursor { leaf: u64 = gs_page::NULL_PAGE, position: i64 = 0, epoch: u64 = 0 }
struct Found { status: i32 = OK, cursor: Cursor = Cursor {}, length: i64 = 0 }
struct Change { status: i32 = OK, right: u64 = gs_page::NULL_PAGE, separator: u8[1032] = [0;1032], length: i64 = 0 }
// Bayer/McCreight, https://doi.org/10.1007/BF00288683; specification §§15–17.
// O(height) page visits for seek; sequential traversal O(output pages). Page
// validation/repacking costs O(P+n*K) in tree_page. Height is capped at 64.
// Mutations belong to the caller's statement: on ANY nonzero status the caller
// must rollback_statement, including allocation/free-list and overflow changes.
// Root changes are returned for transactional catalog publication. Callers must
// reload roots from restored metadata after any statement/savepoint rollback.
struct HeaderRead { decoded: gs_page::DecodedHeader = gs_page::DecodedHeader {} }
fn inspect_header(read: HeaderRead&, bytes: const u8[:], h: gs_page::Header) -> i32 {
    read.decoded = gs_page::DecodedHeader { header: h }; return OK;
}
fn node(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, id: u64, scan: bool = false) -> gs_page::DecodedHeader {
    var read = HeaderRead {};
    let status = gs_pager::with_tree_page(s,b,t.db,id,scan,read,t.kind,t.owner,inspect_header);
    return gs_page::DecodedHeader { status: status, header: read.decoded.header };
}
struct LoadRead { output: u8[:], header: gs_page::Header = gs_page::Header {} }
fn inspect_load(read: LoadRead&, bytes: const u8[:], h: gs_page::Header) -> i32 {
    read.header = h; read.output.move_from(bytes); return OK;
}
fn load(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, id: u64, bytes: u8[:]) -> gs_page::DecodedHeader {
    if bytes.len != 4096 { return gs_page::DecodedHeader { status: MISUSE }; }
    var read = LoadRead { output: bytes };
    let status = gs_pager::with_tree_page(s,b,t.db,id,false,read,t.kind,t.owner,inspect_load);
    return gs_page::DecodedHeader { status: status, header: read.header };
}
struct SearchRead {
    kind: u32, probe: const u8[:],
    work: gs_work::Meter&, polling: gs_pager::Loader,
    header: gs_page::Header = gs_page::Header {}, search: gs_tree_page::Search = gs_tree_page::Search {}
}
fn inspect_search(read: SearchRead&, bytes: const u8[:], h: gs_page::Header) -> i32 {
    read.header = h;
    let probe = gs_page::Header { type_id: gs_page::LEAF, flags: read.kind };
    read.search = gs_tree_page::lower_bound_validated_metered(bytes,h,read.probe,probe,read.work,read.polling,gs_pager::poll_loader);
    return read.search.status;
}
// load() supplied this exact validated copy; child recursion never mutates its
// caller's local page. Reuse its header until a local mutation begins.
fn search_loaded(s: gs_pager::Store&, db: i64, page: const u8[:], h: const gs_page::Header&,
    probe: const u8[:], probe_header: const gs_page::Header&) -> gs_tree_page::Search {
    let d .= s.databases[db];
    var loader = gs_pager::Loader { file: d.file, budget: d.budget, polling: d.polling,
        native_status: d.native_status, native_error: d.native_error };
    return gs_tree_page::lower_bound_validated_metered(page,h,probe,probe_header,d.work,loader,gs_pager::poll_loader);
}
struct CurrentRead { position: i64, output: u8[:], length: i64 = 0 }
fn inspect_current(read: CurrentRead&, bytes: const u8[:], h: gs_page::Header) -> i32 {
    if h.type_id != gs_page::LEAF { return CORRUPT; }
    if read.position < 0 || read.position >= h.item_count { return NOT_FOUND; }
    let slot = gs_tree_page::slot_at(bytes,read.position); read.length = slot.length;
    if read.output.len < slot.length { return LIMIT; }
    read.output[..slot.length].move_from(bytes[slot.offset..slot.offset + slot.length]); return OK;
}
struct EdgeRead {
    reverse: bool, header: gs_page::Header = gs_page::Header {},
    child: u64 = gs_page::NULL_PAGE
}
fn inspect_edge(read: EdgeRead&, bytes: const u8[:], h: gs_page::Header) -> i32 {
    read.header = h; read.child = h.auxiliary_zero;
    if h.type_id == gs_page::INTERNAL && read.reverse && h.item_count > 0 {
        let slot = gs_tree_page::slot_at(bytes,h.item_count - 1);
        read.child = gs_tree_page::decode_cell(bytes[slot.offset..slot.offset + slot.length],h).right_child;
    }
    return OK;
}
struct MinimumRead {
    kind: u32, output: u8[:], length: i64 = 0, header: gs_page::Header = gs_page::Header {}
}
fn inspect_minimum(read: MinimumRead&, bytes: const u8[:], h: gs_page::Header) -> i32 {
    read.header = h;
    if h.type_id == gs_page::INTERNAL { return OK; }
    if h.item_count == 0 { return CORRUPT; }
    let slot = gs_tree_page::slot_at(bytes,0);
    let item = bytes[slot.offset..slot.offset + slot.length]; let cell = gs_tree_page::decode_cell(item,h);
    read.length = gs_tree_page::separator_size(cell,read.kind);
    if read.output.len < read.length { return LIMIT; }
    gs_tree_page::write_separator(read.output,item,cell,read.kind); return OK;
}
fn create(s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, owner: u64, kind: u32) -> TreeResult {
    if (kind != gs_page::TREE_TABLE && kind != gs_page::TREE_INDEX && kind != gs_page::TREE_CATALOG) ||
        (kind == gs_page::TREE_CATALOG && owner != 1) || (kind != gs_page::TREE_CATALOG && (owner < 16 || owner == gs_page::NULL_PAGE)) {
        return TreeResult { status: MISUSE };
    }
    let allocated = gs_pager::allocate(s,b,db); if allocated.status != OK { return TreeResult { status: allocated.status }; }
    var bytes: u8[4096] = [0;4096];
    let st = gs_pager::state(s,b,db);
    let h = gs_page::Header { type_id: gs_page::LEAF, page_id: allocated.page_id, owner_id: owner,
        sequence: st.state.sequence, flags: kind, lower: 64, upper: 4096 };
    let status = gs_page::encode_common_header(bytes, h); if status != OK { return TreeResult { status: status }; }
    let written = gs_pager::write(s,b,db, allocated.page_id, bytes);
    return TreeResult { status: written, tree: Tree { db, allocated.page_id, owner, kind } };
}
fn probe_header(t: const Tree&) -> gs_page::Header {
    return gs_page::Header { type_id: gs_page::LEAF, flags: t.kind };
}
fn seek(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, probe: const u8[:]) -> Found {
    if !gs_pager::valid(s,t.db) { return Found { status: MISUSE }; }
    if s.databases[t.db].view_generation == gs_pager::MAX_U64 { return Found { status: LIMIT }; }
    if t.kind == gs_page::TREE_INDEX { gs_work::count(s.databases[t.db].work.physical.index_probes); }
    var id = t.root; var expected: i64 = -1;
    for depth in MAX_HEIGHT {
        let d .= s.databases[t.db];
        var read = SearchRead { kind: t.kind, probe: probe, work: d.work,
            polling: gs_pager::Loader { file: d.file, budget: d.budget, polling: d.polling,
                native_status: d.native_status, native_error: d.native_error } };
        let status = gs_pager::with_tree_page(s,b,t.db,id,false,read,t.kind,t.owner,inspect_search);
        gs_work::count(s.databases[t.db].work.physical.key_comparisons,read.search.comparisons);
        if status != OK { return Found { status: status }; }
        let h = read.header; let search = read.search;
        if expected >= 0 && h.level != expected { return Found { status: CORRUPT }; }
        if h.type_id == gs_page::LEAF {
            return Found { status: if search.equal { OK } else { NOT_FOUND },
                cursor: Cursor { id, search.position, s.databases[t.db].view_generation } };
        }
        id = search.child; expected = h.level - 1;
    }
    return Found { status: CORRUPT };
}
fn current(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, c: const Cursor&, output: u8[:]) -> Found {
    if !gs_pager::valid(s, t.db) || c.epoch == gs_pager::MAX_U64 || c.epoch != s.databases[t.db].view_generation { return Found { status: MISUSE }; }
    var read = CurrentRead { position: c.position, output: output };
    let status = gs_pager::with_tree_page(s,b,t.db,c.leaf,true,read,t.kind,t.owner,inspect_current);
    if status == OK && t.kind == gs_page::TREE_TABLE { gs_work::count(s.databases[t.db].work.physical.rows_scanned); }
    return Found { status: status, cursor: c, length: read.length };
}
fn lookup(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, probe: const u8[:], output: u8[:]) -> Found {
    let found = seek(s,b,t, probe); if found.status != OK { return found; } return current(s,b,t, found.cursor, output);
}
fn edge(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, reverse: bool) -> Found {
    if !gs_pager::valid(s,t.db) { return Found { status: MISUSE }; }
    if s.databases[t.db].view_generation == gs_pager::MAX_U64 { return Found { status: LIMIT }; }
    if t.kind == gs_page::TREE_INDEX { gs_work::count(s.databases[t.db].work.physical.index_probes); }
    var id = t.root; var expected: i64 = -1;
    for depth in MAX_HEIGHT {
        var read = EdgeRead { reverse: reverse };
        let status = gs_pager::with_tree_page(s,b,t.db,id,false,read,t.kind,t.owner,inspect_edge);
        if status != OK { return Found { status: status }; }
        let h = read.header;
        if expected >= 0 && h.level != expected { return Found { status: CORRUPT }; }
        if h.type_id == gs_page::LEAF {
            return Found { status: if h.item_count == 0 { NOT_FOUND } else { OK },
                cursor: Cursor { id, if reverse { h.item_count as i64 - 1 } else { 0 }, s.databases[t.db].view_generation } };
        }
        expected = h.level - 1; id = read.child;
    }
    return Found { status: CORRUPT };
}
fn advance(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, c: Cursor&, reverse: bool) -> i32 {
    if !gs_pager::valid(s, t.db) || c.epoch == gs_pager::MAX_U64 || c.epoch != s.databases[t.db].view_generation { return MISUSE; }
    let decoded = node(s,b,t,c.leaf,true);
    if decoded.status != OK { return decoded.status; }
    let h = decoded.header; if h.type_id != gs_page::LEAF { return CORRUPT; }
    let position = c.position + (if reverse { -1 } else { 1 });
    if position >= 0 && position < h.item_count { c.position = position; return OK; }
    let next = if reverse { h.auxiliary_zero } else { h.auxiliary_one };
    if next == gs_page::NULL_PAGE { return NOT_FOUND; }
    let neighbor = node(s,b,t,next,true); if neighbor.status != OK { return neighbor.status; }
    if neighbor.header.type_id != gs_page::LEAF || neighbor.header.item_count == 0 ||
        (if reverse { neighbor.header.auxiliary_one } else { neighbor.header.auxiliary_zero }) != c.leaf { return CORRUPT; }
    c.leaf = next; c.position = if reverse { neighbor.header.item_count as i64 - 1 } else { 0 }; return OK;
}
fn neighbor_previous(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, id: u64, previous: u64) -> i32 {
    if id == gs_page::NULL_PAGE { return OK; }
    var bytes: u8[4096] = [0;4096]; let decoded = load(s,b,t, id, bytes);
    if decoded.status != OK { return decoded.status; }
    var h = decoded.header; if h.type_id != gs_page::LEAF { return CORRUPT; }
    h.auxiliary_zero = previous; gs_page::encode_common_header(bytes, h);
    return gs_pager::write(s,b,t.db, id, bytes);
}
fn internal_cell(output: u8[:], separator: const u8[:], child: u64) -> i64 {
    gs_page::write_u16(output, 0, separator.len as u16); gs_page::write_u16(output, 2, 0);
    gs_page::write_u64(output, 4, child); output[12..12 + separator.len].move_from(separator); return 12 + separator.len;
}
recursive fn insert_node(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, id: u64, incoming: const u8[:], depth: i64, expected: i64) -> Change {
    if depth >= MAX_HEIGHT { return Change { status: LIMIT }; }
    var page: u8[4096] = [0;4096]; var scratch: u8[4096] = [0;4096];
    let decoded = load(s,b,t, id, page); if decoded.status != OK { return Change { status: decoded.status }; }
    let h = decoded.header;
    if expected >= 0 && h.level != expected { return Change { status: CORRUPT }; }
    let probe_kind = probe_header(t);
    let search = search_loaded(s,t.db,page,h,incoming,probe_kind);
    gs_work::count(s.databases[t.db].work.physical.key_comparisons,search.comparisons);
    if search.status != OK { return Change { status: search.status }; }
    var entry: u8[2048] = [0;2048]; var length: i64 = 0; var position = search.position;
    if h.type_id == gs_page::LEAF {
        if search.equal { return Change { status: CONSTRAINT }; }
        if incoming.len > entry.len { return Change { status: LIMIT }; }
        length = incoming.len; entry[..length].move_from(incoming);
    } else {
        let change = insert_node(s,b,t, search.child, incoming, depth + 1, h.level - 1);
        if change.status != OK || change.right == gs_page::NULL_PAGE { return change; }
        length = internal_cell(entry, change.separator[..change.length], change.right);
        // Incoming separator is the split child's new right minimum.
        let probe = search_loaded(s,t.db,page,h,entry[..length],h);
        gs_work::count(s.databases[t.db].work.physical.key_comparisons,probe.comparisons);
        if probe.status != OK { return Change { status: probe.status }; }
        position = probe.position;
    }
    let inserted = gs_tree_page::insert(page, scratch, entry[..length], position);
    if inserted == OK { return Change { status: gs_pager::write(s,b,t.db, id, page) }; }
    if inserted != LIMIT { return Change { status: inserted }; }
    let allocated = gs_pager::allocate(s,b,t.db); if allocated.status != OK { return Change { status: allocated.status }; }
    var right: u8[4096] = [0;4096]; var result = Change { right: allocated.page_id };
    let split = gs_tree_page::split(page, right, scratch, entry[..length], position, allocated.page_id, result.separator);
    if split.status != OK { return Change { status: split.status }; }
    result.length = split.separator_length;
    let left_status = gs_pager::write(s,b,t.db, id, page); if left_status != OK { return Change { status: left_status }; }
    let right_status = gs_pager::write(s,b,t.db, allocated.page_id, right); if right_status != OK { return Change { status: right_status }; }
    result.status = neighbor_previous(s,b,t, split.neighbor_page, split.neighbor_previous); return result;
}
fn publish_catalog_root(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, root: u64) -> i32 {
    if t.kind != gs_page::TREE_CATALOG { return OK; }
    let decoded = gs_pager::state(s,b,t.db);
    if decoded.status != OK { return decoded.status; }
    // A separately built, unpublished catalog does not replace the active one.
    if decoded.state.catalog_root != t.root { return OK; }
    var st = decoded.state; st.catalog_root = root;
    return gs_pager::put_state(s,b,t.db,st);
}
fn grow_root(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, change: const Change&) -> i32, u64 {
    let decoded = node(s,b,t,t.root);
    if decoded.status != OK { return decoded.status,t.root; }
    if decoded.header.level >= (MAX_HEIGHT - 1) { return LIMIT,t.root; }
    let allocated = gs_pager::allocate(s,b,t.db);
    if allocated.status != OK { return allocated.status,t.root; }
    var root: u8[4096] = [0;4096]; var h = gs_tree_page::empty_header(decoded.header);
    h.page_id = allocated.page_id; h.type_id = gs_page::INTERNAL;
    h.level += 1; h.auxiliary_zero = t.root; h.auxiliary_one = gs_page::NULL_PAGE;
    var cell: u8[1044] = [0;1044]; let length = internal_cell(cell,change.separator[..change.length],change.right);
    gs_tree_page::append_cell(root,h,cell[..length]);
    let encoded = gs_page::encode_common_header(root,h);
    if encoded != OK { return encoded,t.root; }
    let written = gs_pager::write(s,b,t.db,allocated.page_id,root);
    if written != OK { return written,t.root; }
    let published = publish_catalog_root(s,b,t,allocated.page_id);
    return published,if published == OK { allocated.page_id } else { t.root };
}
fn insert(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, cell: const u8[:]) -> i32, u64 {
    let change = insert_node(s,b,t, t.root, cell, 0, -1);
    if change.status != OK || change.right == gs_page::NULL_PAGE { return change.status,t.root; }
    return grow_root(s,b,t, change);
}
fn child_at(page: const u8[:], h: const gs_page::Header&, position: i64) -> u64 {
    if position == 0 { return h.auxiliary_zero; }
    let slot = gs_tree_page::slot_at(page, position - 1);
    return gs_tree_page::decode_cell(page[slot.offset..slot.offset + slot.length], h).right_child;
}
fn minimum(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, id: u64, output: u8[:]) -> i64, i32 {
    var current_id = id;
    for depth in MAX_HEIGHT {
        var read = MinimumRead { kind: t.kind, output: output };
        let status = gs_pager::with_tree_page(s,b,t.db,current_id,false,read,t.kind,t.owner,inspect_minimum);
        if status != OK { return 0,status; }
        if read.header.type_id == gs_page::INTERNAL { current_id = read.header.auxiliary_zero; continue; }
        return read.length,OK;
    }
    return 0, CORRUPT;
}
// Merge or byte-redistribute adjacent siblings using their parent's bridge.
// The combined stream is bounded by two pages plus one inline separator.
fn rebalance(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, parent: u8[:], ph: gs_page::Header&, left_position: i64) -> i32 {
    let left_id = child_at(parent, ph, left_position); let right_id = child_at(parent, ph, left_position + 1);
    var left: u8[4096] = [0;4096]; var right: u8[4096] = [0;4096];
    let ld = load(s,b,t, left_id, left); if ld.status != OK { return ld.status; }
    let rd = load(s,b,t, right_id, right); if rd.status != OK { return rd.status; }
    let lh = ld.header; let rh = rd.header;
    if lh.type_id != rh.type_id || lh.level != rh.level { return CORRUPT; }
    var stream: u8[12288] = [0;12288]; var offsets: i64[1024] = [0;1024]; var lengths: i64[1024] = [0;1024];
    var count: i64 = 0; var used: i64 = 0;
    for i in lh.item_count {
        let slot = gs_tree_page::slot_at(left, i); offsets[count] = used; lengths[count] = slot.length;
        stream[used..used + slot.length].move_from(left[slot.offset..slot.offset + slot.length]); used += slot.length; count += 1;
    }
    if lh.type_id == gs_page::INTERNAL {
        var separator: u8[1032] = [0;1032];
        let length, status = minimum(s,b,t, right_id, separator);
        if status != OK { return status; }
        offsets[count] = used;
        lengths[count] = internal_cell(stream[used..], separator[..length], rh.auxiliary_zero);
        used += lengths[count]; count += 1;
    }
    for i in rh.item_count {
        let slot = gs_tree_page::slot_at(right, i); offsets[count] = used; lengths[count] = slot.length;
        stream[used..used + slot.length].move_from(right[slot.offset..slot.offset + slot.length]); used += slot.length; count += 1;
    }
    var left_out: u8[4096] = [0;4096]; var right_out: u8[4096] = [0;4096];
    var a = gs_tree_page::empty_header(lh); var right_header = gs_tree_page::empty_header(rh);
    let merge = used + 4 * count <= 4032;
    var boundary = count; var best: i64 = 9223372036854775807; var prefix: i64 = 0;
    if !merge {
        for i in count {
            let skip = if lh.type_id == gs_page::INTERNAL { lengths[i] + 4 } else { 0 };
            let tail = used + 4 * count - prefix - skip;
            if i > 0 && i < (count - 1) && prefix <= 4032 && tail <= 4032 {
                let difference = if prefix > tail { prefix - tail } else { tail - prefix };
                if difference < best { best = difference; boundary = i; }
            }
            prefix += lengths[i] + 4;
        }
        if best == 9223372036854775807 { return CORRUPT; }
    }
    if merge && lh.type_id == gs_page::LEAF { a.auxiliary_one = rh.auxiliary_one; }
    if !merge && lh.type_id == gs_page::INTERNAL {
        let pivot = stream[offsets[boundary]..offsets[boundary] + lengths[boundary]];
        right_header.auxiliary_zero = gs_tree_page::decode_cell(pivot, lh).right_child;
    }
    for i in count {
        let bytes = stream[offsets[i]..offsets[i] + lengths[i]];
        if merge || i < boundary { gs_tree_page::append_cell(left_out, a, bytes); }
        else if i != boundary || lh.type_id == gs_page::LEAF { gs_tree_page::append_cell(right_out, right_header, bytes); }
    }
    gs_page::encode_common_header(left_out, a);
    let written = gs_pager::write(s,b,t.db, left_id, left_out); if written != OK { return written; }
    var scratch: u8[4096] = [0;4096];
    if merge {
        let removed = gs_tree_page::remove(parent, scratch, left_position); if removed != OK { return removed; }
        ph = gs_tree_page::checked_page(parent).header;
        if lh.type_id == gs_page::LEAF {
            let status = neighbor_previous(s,b,t, rh.auxiliary_one, left_id); if status != OK { return status; }
        }
        return gs_pager::free_page(s,b,t.db, right_id);
    }
    gs_page::encode_common_header(right_out, right_header);
    let status = gs_pager::write(s,b,t.db, right_id, right_out); if status != OK { return status; }
    // The caller rebuilds exact separators, including a longer new minimum.
    return OK;
}
fn free_overflow(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, cell: const gs_tree_page::Cell&) -> i32 {
    var next = cell.first_overflow; var remaining: i64 = cell.logical_length - cell.payload_length;
    while remaining > 0 {
        if next == gs_page::NULL_PAGE { return CORRUPT; }
        let decoded = gs_pager::page_header(s,b,t.db,next,true);
        if decoded.status != OK { return decoded.status; }
        let h = decoded.header; let expected = if remaining > 4032 { 4032 } else { remaining };
        if h.type_id != gs_page::OVERFLOW || h.owner_id != t.owner || h.auxiliary_one != cell.numeric_key || h.item_count != expected { return CORRUPT; }
        let id = next; next = h.auxiliary_zero; remaining -= expected;
        let freed = gs_pager::free_page(s,b,t.db, id); if freed != OK { return freed; }
    }
    return if next == gs_page::NULL_PAGE { OK } else { CORRUPT };
}
fn rebuild_internal(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, id: u64, original: gs_page::Header, children: const u64[:]) -> Change {
    var stream: u8[12288] = [0;12288]; var offsets: i64[1024] = [0;1024]; var lengths: i64[1024] = [0;1024];
    var used: i64 = 0; let count = children.len - 1;
    var separator: u8[1032] = [0;1032];
    for i in count {
        let length, status = minimum(s,b,t, children[i + 1], separator);
        if status != OK { return Change { status: status }; }
        offsets[i] = used; lengths[i] = internal_cell(stream[used..], separator[..length], children[i + 1]);
        used += lengths[i];
    }
    var page: u8[4096] = [0;4096]; var h = gs_tree_page::empty_header(original);
    h.auxiliary_zero = children[0];
    if used + 4 * count <= 4032 {
        for i in count { gs_tree_page::append_cell(page, h, stream[offsets[i]..offsets[i] + lengths[i]]); }
        gs_page::encode_common_header(page, h);
        return Change { status: gs_pager::write(s,b,t.db, id, page) };
    }
    // Deleting a variable-length minimum can grow its parent's separator.
    // Propagate this byte-balanced internal split just like insertion.
    var prefix: i64 = 0; var boundary: i64 = -1; var best: i64 = 9223372036854775807;
    for i in count {
        let tail = used + 4 * count - prefix - lengths[i] - 4;
        if i > 0 && i < (count - 1) && prefix <= 4032 && tail <= 4032 {
            let difference = if prefix > tail { prefix - tail } else { tail - prefix };
            if difference < best { best = difference; boundary = i; }
        }
        prefix += lengths[i] + 4;
    }
    if boundary < 0 { return Change { status: CORRUPT }; }
    let allocated = gs_pager::allocate(s,b,t.db); if allocated.status != OK { return Change { status: allocated.status }; }
    var right: u8[4096] = [0;4096]; var rh = h; rh.page_id = allocated.page_id; rh.auxiliary_zero = children[boundary + 1];
    var result = Change { right: allocated.page_id };
    let pivot = stream[offsets[boundary]..offsets[boundary] + lengths[boundary]];
    let cell = gs_tree_page::decode_cell(pivot, h);
    result.length = gs_tree_page::separator_size(cell, t.kind);
    gs_tree_page::write_separator(result.separator, pivot, cell, t.kind);
    for i in count {
        let bytes = stream[offsets[i]..offsets[i] + lengths[i]];
        if i < boundary { gs_tree_page::append_cell(page, h, bytes); }
        else if i > boundary { gs_tree_page::append_cell(right, rh, bytes); }
    }
    gs_page::encode_common_header(page, h); gs_page::encode_common_header(right, rh);
    let written = gs_pager::write(s,b,t.db, id, page); if written != OK { return Change { status: written }; }
    result.status = gs_pager::write(s,b,t.db, allocated.page_id, right); return result;
}
recursive fn delete_node(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, id: u64, probe: const u8[:], depth: i64, expected: i64) -> Change {
    if depth >= MAX_HEIGHT { return Change { status: CORRUPT }; }
    var page: u8[4096] = [0;4096]; var scratch: u8[4096] = [0;4096];
    let decoded = load(s,b,t, id, page); if decoded.status != OK { return Change { status: decoded.status }; }
    var h = decoded.header; if expected >= 0 && h.level != expected { return Change { status: CORRUPT }; }
    let probe_kind = probe_header(t);
    let search = search_loaded(s,t.db,page,h,probe,probe_kind);
    gs_work::count(s.databases[t.db].work.physical.key_comparisons,search.comparisons);
    if search.status != OK { return Change { status: search.status }; }
    if h.type_id == gs_page::LEAF {
        if !search.equal { return Change { status: NOT_FOUND }; }
        let slot = gs_tree_page::slot_at(page, search.position);
        let cell = gs_tree_page::decode_cell(page[slot.offset..slot.offset + slot.length], h);
        if t.kind != gs_page::TREE_INDEX {
            let status = free_overflow(s,b,t, cell); if status != OK { return Change { status: status }; }
        }
        let removed = gs_tree_page::remove(page, scratch, search.position); if removed != OK { return Change { status: removed }; }
        return Change { status: gs_pager::write(s,b,t.db, id, page) };
    }
    let change = delete_node(s,b,t, search.child, probe, depth + 1, h.level - 1);
    if change.status != OK { return change; }
    let child_position = if search.equal { search.position + 1 } else { search.position };
    if change.right == gs_page::NULL_PAGE && h.item_count > 0 {
        let left_position = if child_position > 0 { child_position - 1 } else { 0 };
        let balanced = rebalance(s,b,t, page, h, left_position); if balanced != OK { return Change { status: balanced }; }
    }
    var children: u64[1024] = [0;1024]; var count: i64 = 0;
    for i in (h.item_count as i64 + 1) {
        children[count] = child_at(page, h, i); count += 1;
        if change.right != gs_page::NULL_PAGE && i == child_position { children[count] = change.right; count += 1; }
    }
    return rebuild_internal(s,b,t, id, h, children[..count]);
}
fn erase(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, probe: const u8[:]) -> i32, u64 {
    let change = delete_node(s,b,t,t.root,probe,0,-1);
    if change.status != OK { return change.status,t.root; }
    if change.right != gs_page::NULL_PAGE { return grow_root(s,b,t,change); }
    let decoded = node(s,b,t,t.root);
    if decoded.status != OK { return decoded.status,t.root; }
    let h = decoded.header;
    if h.type_id != gs_page::INTERNAL || h.item_count != 0 { return OK,t.root; }
    let child = h.auxiliary_zero; let replacement = node(s,b,t,child);
    if replacement.status != OK { return replacement.status,t.root; }
    if replacement.header.level + 1 != h.level ||
       (replacement.header.type_id == gs_page::INTERNAL && replacement.header.item_count == 0) {
        return CORRUPT,t.root;
    }
    if replacement.header.type_id == gs_page::LEAF &&
       (replacement.header.auxiliary_zero != gs_page::NULL_PAGE || replacement.header.auxiliary_one != gs_page::NULL_PAGE) {
        return CORRUPT,t.root;
    }
    let published = publish_catalog_root(s,b,t,child);
    if published != OK { return published,t.root; }
    let freed = gs_pager::free_page(s,b,t.db,t.root);
    return freed,if freed == OK { child } else { t.root };
}
// Numeric table/catalog row builder. The caller supplies the output cell and
// complete logical row bytes; overflow pages are owned by this statement.
fn row_cell(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, key: u64, layout: u32, payload: const u8[:], output: u8[:]) -> i64, i32 {
    if t.kind == gs_page::TREE_INDEX || !gs_tree_page::valid_numeric_key(t.kind, key) || layout == 0 ||
        (t.kind == gs_page::TREE_CATALOG && layout > 6) || payload.len > 33554432 { return 0, MISUSE; }
    let inline_bytes = if payload.len > 1024 { 1024 } else { payload.len };
    if output.len < (32 + inline_bytes) { return 0, LIMIT; }
    var first = gs_page::NULL_PAGE; var previous = gs_page::NULL_PAGE; var position = inline_bytes;
    var bytes: u8[4096] = [0;4096]; var previous_bytes: u8[4096] = [0;4096];
    while position < payload.len {
        let allocated = gs_pager::allocate(s,b,t.db); if allocated.status != OK { return 0, allocated.status; }
        let size = if payload.len - position > 4032 { 4032 } else { payload.len - position };
        for &byte in bytes { byte = 0; } bytes[64..64 + size].move_from(payload[position..position + size]);
        let h = gs_page::Header { type_id: gs_page::OVERFLOW, page_id: allocated.page_id, owner_id: t.owner,
            sequence: gs_pager::state(s,b,t.db).state.sequence, item_count: size as u16, auxiliary_one: key };
        gs_page::encode_common_header(bytes, h);
        let written = gs_pager::write(s,b,t.db, allocated.page_id, bytes); if written != OK { return 0, written; }
        if previous == gs_page::NULL_PAGE { first = allocated.page_id; }
        else {
            let read = gs_pager::read(s,b,t.db, previous, previous_bytes); if read != OK { return 0, read; }
            gs_page::write_u64(previous_bytes, 48, allocated.page_id); gs_page::seal_page(previous_bytes);
            let status = gs_pager::write(s,b,t.db, previous, previous_bytes); if status != OK { return 0, status; }
        }
        previous = allocated.page_id; position += size;
    }
    for i in 32 { output[i] = 0; }
    gs_page::write_u64(output, 0, key); gs_page::write_u32(output, 8, inline_bytes as u32);
    gs_page::write_u32(output, 12, payload.len as u32); gs_page::write_u64(output, 16, first);
    gs_page::write_u32(output, 24, layout); output[32..32 + inline_bytes].move_from(payload[..inline_bytes]);
    return 32 + inline_bytes, OK;
}
struct OverflowRead {
    owner: u64, row: u64, size: i64, output: u8[:],
    work: gs_work::Meter&, polling: gs_polling::Native&, next: u64 = gs_page::NULL_PAGE
}
fn inspect_overflow(read: OverflowRead&, bytes: const u8[:], h: gs_page::Header) -> i32 {
    if h.type_id != gs_page::OVERFLOW || h.owner_id != read.owner ||
        h.auxiliary_one != read.row || h.item_count != read.size { return CORRUPT; }
    var at: i64 = 0;
    while at < read.size {
        let count = min(1024,read.size - at);
        if !gs_work::spend(read.work,read.polling,count as u64,gs_polling::poll) { return read.work.status; }
        read.output[at..at + count].move_from(bytes[64 + at..64 + at + count]); at += count;
    }
    read.next = h.auxiliary_zero; return OK;
}
fn read_row(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, bytes: const u8[:], output: u8[:]) -> i64, i32 {
    if t.kind == gs_page::TREE_INDEX || !gs_pager::valid(s,t.db) { return 0, MISUSE; }
    let probe_kind = probe_header(t);
    let cell = gs_tree_page::decode_cell(bytes, probe_kind); if cell.status != OK { return 0, cell.status; }
    if output.len < cell.logical_length { return cell.logical_length, LIMIT; }
    var inline_at: i64 = 0;
    while inline_at < cell.payload_length {
        let count = min(1024,cell.payload_length - inline_at);
        if !gs_pager::spend(s,t.db,count as u64) { return 0,s.databases[t.db].work.status; }
        output[inline_at..inline_at + count].move_from(bytes[cell.payload_offset + inline_at..cell.payload_offset + inline_at + count]); inline_at += count;
    }
    var position = cell.payload_length; var next = cell.first_overflow;
    while position < cell.logical_length {
        let size = if cell.logical_length - position > 4032 { 4032 } else { cell.logical_length - position };
        var read = OverflowRead { owner: t.owner, row: cell.numeric_key, size: size, output: output[position..position + size],
            work: s.databases[t.db].work, polling: s.databases[t.db].polling };
        let status = gs_pager::with_page(s,b,t.db,next,true,read,inspect_overflow);
        if status != OK { return 0,status; }
        position += size; next = read.next;
    }
    return cell.logical_length, if next == gs_page::NULL_PAGE { OK } else { CORRUPT };
}
// Sorted packed leaf cells and terminal offsets are supplied by the executor's
// sorter. Builds a fresh tree bottom-up at ~85% occupancy in O(cells + pages).
fn bulk_build(s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, owner: u64, kind: u32, cells: const u8[:], offsets: const i64[:]) -> TreeResult {
    if offsets.len == 0 || offsets[0] != 0 || offsets[offsets.len - 1] != cells.len { return TreeResult { status: MISUSE }; }
    if !gs_pager::valid(s, db) { return TreeResult { status: MISUSE }; }
    let budget = s.databases[db].dirty_limit - s.databases[db].dirty_retained;
    if offsets.len as u64 > (budget / 16) { return TreeResult { status: LIMIT }; }
    let workspace = offsets.len as u64 * 16;
    s.databases[db].dirty_retained += workspace;
    defer s.databases[db].dirty_retained -= workspace;
    var frontier: u64[>..] = [];
    frontier.resize(offsets.len, 0);
    let created = create(s,b,db, owner, kind); if created.status != OK { return created; }
    let t = created.tree; var page: u8[4096] = [0;4096]; var previous: u8[2048] = [0;2048]; var previous_length: i64 = 0;
    let decoded = load(s,b,t, t.root, page); if decoded.status != OK { return TreeResult { status: decoded.status }; }
    // Preflight canonical envelopes, boundaries and strict full-key ordering.
    for i in offsets.len - 1 {
        if offsets[i] < 0 || offsets[i + 1] <= offsets[i] || offsets[i + 1] > cells.len { return TreeResult { status: MISUSE }; }
        let bytes = cells[offsets[i]..offsets[i + 1]];
        let cell = gs_tree_page::decode_cell(bytes, decoded.header); if cell.status != OK { return TreeResult { status: cell.status }; }
        if bytes.len > previous.len { return TreeResult { status: LIMIT }; }
        if i > 0 {
            gs_work::count(s.databases[db].work.physical.key_comparisons);
            if gs_tree_page::compare_cells(previous[..previous_length], decoded.header, bytes, decoded.header) >= 0 { return TreeResult { status: CONSTRAINT }; }
        }
        previous[..bytes.len].move_from(bytes); previous_length = bytes.len;
    }
    // A statement-local frontier is budgeted before allocation and cannot
    // escape the function. Upper levels overwrite already consumed IDs.
    var frontier_count: i64 = 1; frontier[0] = t.root;
    var h = decoded.header; var id = t.root;
    for i in offsets.len - 1 {
        let bytes = cells[offsets[i]..offsets[i + 1]];
        if h.item_count > 0 && (bytes.len + 4 > (h.upper - h.lower) || (4096 - h.upper + 4 * h.item_count) >= 3428) {
            let allocated = gs_pager::allocate(s,b,db); if allocated.status != OK { return TreeResult { status: allocated.status }; }
            h.auxiliary_one = allocated.page_id; gs_page::encode_common_header(page, h);
            let written = gs_pager::write(s,b,db, id, page); if written != OK { return TreeResult { status: written }; }
            h = gs_tree_page::empty_header(h); h.page_id = allocated.page_id; h.auxiliary_zero = id; h.auxiliary_one = gs_page::NULL_PAGE;
            id = allocated.page_id; for &byte in page { byte = 0; }
            frontier[frontier_count] = id; frontier_count += 1;
        }
        gs_tree_page::append_cell(page, h, bytes);
    }
    gs_page::encode_common_header(page, h); let written = gs_pager::write(s,b,db, id, page); if written != OK { return TreeResult { status: written }; }
    var separator: u8[1032] = [0;1032]; var entry: u8[1044] = [0;1044]; var level: u16 = 1;
    while frontier_count > 1 {
        var next_count: i64 = 0; var position: i64 = 0;
        while position < frontier_count {
            let allocated = gs_pager::allocate(s,b,db); if allocated.status != OK { return TreeResult { status: allocated.status }; }
            for &byte in page { byte = 0; }
            h = gs_page::Header { type_id: gs_page::INTERNAL, page_id: allocated.page_id, owner_id: owner,
                sequence: gs_pager::state(s,b,db).state.sequence, flags: kind, lower: 64, upper: 4096, level: level, auxiliary_zero: frontier[position] };
            position += 1;
            while position < frontier_count {
                let length, status = minimum(s,b,t, frontier[position], separator); if status != OK { return TreeResult { status: status }; }
                let size = internal_cell(entry, separator[..length], frontier[position]);
                if h.item_count > 0 && (4096 - h.upper + 4 * h.item_count) >= 3428 && (frontier_count - position) > 1 { break; }
                if size + 4 > (h.upper - h.lower) {
                    // Leave at least two children for the final parent.
                    if (frontier_count - position) == 1 && h.item_count > 1 {
                        var scratch: u8[4096] = [0;4096];
                        gs_page::encode_common_header(page, h);
                        let status = gs_tree_page::remove(page, scratch, h.item_count - 1);
                        if status != OK { return TreeResult { status: status }; }
                        h = gs_tree_page::checked_page(page).header; position -= 1;
                    }
                    break;
                }
                gs_tree_page::append_cell(page, h, entry[..size]); position += 1;
            }
            // Never leave a zero-cell nonroot internal page at the level tail.
            if h.item_count == 0 { return TreeResult { status: LIMIT }; }
            gs_page::encode_common_header(page, h); let status = gs_pager::write(s,b,db, allocated.page_id, page); if status != OK { return TreeResult { status: status }; }
            frontier[next_count] = allocated.page_id; next_count += 1;
        }
        frontier_count = next_count; level += 1;
        if level >= MAX_HEIGHT { return TreeResult { status: LIMIT }; }
    }
    return TreeResult { tree: Tree { db, frontier[0], owner, kind } };
}
