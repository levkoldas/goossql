import .pager;
import .tree_page;
import .host;
namespace gs_btree;

const OK: i32 = 0;
const NOT_FOUND: i32 = 1;
const CONSTRAINT: i32 = 1006;
const LIMIT: i32 = 1011;
const CORRUPT: i32 = 1013;
const MISUSE: i32 = 1016;
const MAX_HEIGHT = 64;
struct Tree { db: i64 = -1, root: u64 = gs_page::NULL_PAGE, owner: u64 = 16, kind: u32 = gs_page::TREE_TABLE }
struct TreeResult { status: i32 = OK, tree: Tree = Tree {}, cleanup_status: i32 = OK }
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
fn copy_cell(bytes: const u8[:], position: i64, output: u8[:]) -> i64, i32 {
    let slot = gs_tree_page::slot_at(bytes,position);
    if output.len < slot.length { return slot.length,LIMIT; }
    output[..slot.length].move_from(bytes[slot.offset..slot.offset + slot.length]);
    return slot.length,OK;
}
struct SearchRead {
    kind: u32, probe: const u8[:], expected_level: i64,
    work: gs_work::Meter&, polling: gs_pager::Loader,
    output: u8[:], copy_match: bool,
    header: gs_page::Header = gs_page::Header {}, search: gs_tree_page::Search = gs_tree_page::Search {}, length: i64 = 0
}
fn inspect_search(read: SearchRead&, bytes: const u8[:], h: gs_page::Header) -> i32 {
    read.header = h;
    if read.expected_level >= 0 && h.level != read.expected_level { return CORRUPT; }
    let probe = gs_page::Header { type_id: gs_page::LEAF, flags: read.kind };
    read.search = gs_tree_page::lower_bound_validated_metered(bytes,h,read.probe,probe,read.work,read.polling,gs_pager::poll_loader);
    if read.search.status != OK { return read.search.status; }
    if read.copy_match && h.type_id == gs_page::LEAF && read.search.equal {
        let length,status = copy_cell(bytes,read.search.position,read.output);
        read.length = length; return status;
    }
    return OK;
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
struct CursorPosition {
    position: i64, delta: i64, prior: u64 = gs_page::NULL_PAGE, neighbor: u64 = gs_page::NULL_PAGE
}
fn position_on_leaf(read: CursorPosition&, h: gs_page::Header) -> i32 {
    if h.type_id != gs_page::LEAF { return CORRUPT; }
    if read.prior != gs_page::NULL_PAGE {
        if h.item_count == 0 || (if read.delta < 0 { h.auxiliary_one } else { h.auxiliary_zero }) != read.prior {
            return CORRUPT;
        }
        read.position = if read.delta < 0 { h.item_count as i64 - 1 } else { 0 };
    } else {
        read.position += read.delta;
        if read.position < 0 || read.position >= h.item_count {
            if read.delta != 0 { read.neighbor = if read.delta < 0 { h.auxiliary_zero } else { h.auxiliary_one }; }
            return NOT_FOUND;
        }
    }
    return OK;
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
        (if kind == gs_page::TREE_CATALOG { owner != gs_page::SYSTEM_OWNER } else { !gs_page::valid_object_id(owner) }) {
        return TreeResult { status: MISUSE };
    }
    let allocated = gs_pager::allocate(s,b,db); if allocated.status != OK { return TreeResult { status: allocated.status }; }
    var bytes: u8[4096] = [0;4096];
    let st = gs_pager::state(s,b,db);
    let h = gs_page::Header { type_id: gs_page::LEAF, page_id: allocated.page_id, owner_id: owner,
        sequence: st.state.sequence, flags: kind, lower: 64, upper: 4096 };
    let status = gs_page::encode_common_header(bytes, h); if status != OK { return TreeResult { status: status }; }
    let written = gs_pager::write_tree(s,b,db, allocated.page_id, bytes);
    return TreeResult { status: written, tree: Tree { db, allocated.page_id, owner, kind } };
}
fn probe_header(t: const Tree&) -> gs_page::Header {
    return gs_page::Header { type_id: gs_page::LEAF, flags: t.kind };
}
fn point(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, probe: const u8[:],
    output: u8[:], copy_match: bool) -> Found {
    if !gs_pager::valid(s,t.db) { return Found { status: MISUSE }; }
    if s.databases[t.db].view_generation == gs_pager::MAX_U64 { return Found { status: LIMIT }; }
    if t.kind == gs_page::TREE_INDEX { gs_work::count(s.databases[t.db].work.physical.index_probes); }
    var id = t.root; var expected: i64 = -1;
    for depth in MAX_HEIGHT {
        let d .= s.databases[t.db];
        var read = SearchRead { kind: t.kind, probe: probe, expected_level: expected, work: d.work,
            polling: gs_pager::Loader { file: d.file, budget: d.budget, polling: d.polling,
                native_status: d.native_status, native_error: d.native_error },
            output: output, copy_match: copy_match };
        let status = gs_pager::with_tree_page(s,b,t.db,id,false,read,t.kind,t.owner,inspect_search);
        gs_work::count(s.databases[t.db].work.physical.key_comparisons,read.search.comparisons);
        let h = read.header; let search = read.search;
        if read.length != 0 || (status == OK && h.type_id == gs_page::LEAF) {
            if status == OK && copy_match && search.equal && t.kind == gs_page::TREE_TABLE {
                gs_work::count(d.work.physical.rows_scanned);
            }
            return Found { status: if status == OK && !search.equal { NOT_FOUND } else { status },
                cursor: Cursor { id, search.position, d.view_generation }, length: read.length };
        }
        if status != OK { return Found { status: status }; }
        id = search.child; expected = h.level - 1;
    }
    return Found { status: CORRUPT };
}
fn seek(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, probe: const u8[:]) -> Found {
    var absent: u8[0] = [];
    return point(s,b,t,probe,absent,false);
}
// Visit an authenticated leaf at the exact cursor position (or its adjacent
// cell). Only a request past the leaf may read the sibling. A visitor can
// consume a bounded suffix of this leaf, but cannot retain its borrowed bytes.
fn cursor_visit<C,Visit>(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, c: const Cursor&,
    delta: i64, view: gs_pager::LeafView&, context: C&) -> Found {
    if !gs_pager::valid(s,t.db) || c.epoch == gs_pager::MAX_U64 || c.epoch != s.databases[t.db].view_generation {
        return Found { status: MISUSE };
    }
    var leaf = c.leaf; var read = CursorPosition { position: c.position, delta: delta };
    fn inspect(position: CursorPosition&, bytes: const u8[:], h: gs_page::Header) -> i32 {
        let status = position_on_leaf(position,h);
        return if status != OK { status } else { Visit(context,bytes,h,position.position) };
    }
    var status = gs_pager::with_tree_page_view(s,b,t.db,leaf,true,read,t.kind,t.owner,view,inspect);
    if status == NOT_FOUND && read.neighbor != gs_page::NULL_PAGE {
        read.prior = leaf; leaf = read.neighbor;
        status = gs_pager::with_tree_page_view(s,b,t.db,leaf,true,read,t.kind,t.owner,view,inspect);
    }
    return Found { status: status, cursor: if status == OK { Cursor { leaf,read.position,c.epoch } } else { c } };
}
struct CursorCopy { output: u8[:], copy: bool, length: i64 = 0 }
fn inspect_copy(read: CursorCopy&, bytes: const u8[:], header: gs_page::Header, position: i64) -> i32 {
    if !read.copy { return OK; }
    let length,status = copy_cell(bytes,position,read.output);
    read.length = length; return status;
}
fn cursor_read(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, c: const Cursor&,
    output: u8[:], delta: i64, copy_cell: bool, view: gs_pager::LeafView&) -> Found {
    var read = CursorCopy { output: output, copy: copy_cell };
    var found = cursor_visit(s,b,t,c,delta,view,read,inspect_copy);
    if found.status == OK && copy_cell && t.kind == gs_page::TREE_TABLE { gs_work::count(s.databases[t.db].work.physical.rows_scanned); }
    found.length = read.length; return found;
}
fn current(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, c: const Cursor&, output: u8[:]) -> Found {
    var view = gs_pager::LeafView {};
    return cursor_read(s,b,t,c,output,0,true,view);
}
fn advance_current(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, c: const Cursor&, reverse: bool, output: u8[:]) -> Found {
    var view = gs_pager::LeafView {};
    return cursor_read(s,b,t,c,output,if reverse { -1 } else { 1 },true,view);
}
fn lookup(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, probe: const u8[:], output: u8[:]) -> Found {
    return point(s,b,t,probe,output,true);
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
    var none: u8[0] = []; var view = gs_pager::LeafView {};
    let next = cursor_read(s,b,t,c,none,if reverse { -1 } else { 1 },false,view);
    if next.status == OK { c = next.cursor; }
    return next.status;
}
fn neighbor_previous(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, id: u64, previous: u64) -> i32 {
    if id == gs_page::NULL_PAGE { return OK; }
    var bytes: u8[4096] = [0;4096]; let decoded = load(s,b,t, id, bytes);
    if decoded.status != OK { return decoded.status; }
    var h = decoded.header; if h.type_id != gs_page::LEAF { return CORRUPT; }
    h.auxiliary_zero = previous; gs_page::encode_common_header(bytes, h);
    return gs_pager::write_tree(s,b,t.db, id, bytes);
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
    if inserted == OK { return Change { status: gs_pager::write_tree(s,b,t.db, id, page) }; }
    if inserted != LIMIT { return Change { status: inserted }; }
    let allocated = gs_pager::allocate(s,b,t.db); if allocated.status != OK { return Change { status: allocated.status }; }
    var right: u8[4096] = [0;4096]; var result = Change { right: allocated.page_id };
    let split = gs_tree_page::split(page, right, scratch, entry[..length], position, allocated.page_id, result.separator);
    if split.status != OK { return Change { status: split.status }; }
    result.length = split.separator_length;
    let left_status = gs_pager::write_tree(s,b,t.db, id, page); if left_status != OK { return Change { status: left_status }; }
    let right_status = gs_pager::write_tree(s,b,t.db, allocated.page_id, right); if right_status != OK { return Change { status: right_status }; }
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
    let written = gs_pager::write_tree(s,b,t.db,allocated.page_id,root);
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
    let written = gs_pager::write_tree(s,b,t.db, left_id, left_out); if written != OK { return written; }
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
    let status = gs_pager::write_tree(s,b,t.db, right_id, right_out); if status != OK { return status; }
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
        return Change { status: gs_pager::write_tree(s,b,t.db, id, page) };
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
    let written = gs_pager::write_tree(s,b,t.db, id, page); if written != OK { return Change { status: written }; }
    result.status = gs_pager::write_tree(s,b,t.db, allocated.page_id, right); return result;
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
        return Change { status: gs_pager::write_tree(s,b,t.db, id, page) };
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

struct OverflowPatchPage {
    owner: u64, row: u64, size: i64, output: u8[:], next: u64 = gs_page::NULL_PAGE
}
fn inspect_patch_page(read: OverflowPatchPage&, bytes: const u8[:], h: gs_page::Header) -> i32 {
    if h.type_id != gs_page::OVERFLOW || h.owner_id != read.owner ||
        h.auxiliary_one != read.row || h.item_count != read.size { return CORRUPT; }
    if read.output.len != 0 { read.output.move_from(bytes); }
    read.next = h.auxiliary_zero; return OK;
}
fn patch_fragment(s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, id: u64, page: u8[:],
    offset: i64, previous: const u8[:], replacement: const u8[:], tree_page: bool) -> i32 {
    let lane = page[offset..offset + previous.len];
    for i in previous.len {
        if !gs_pager::spend(s,db,1) { return s.databases[db].work.status; }
        if lane[i] != previous[i] { return CORRUPT; }
    }
    lane.move_from(replacement);
    let sealed = gs_page::seal_page(page);
    return if sealed != OK { sealed } else if tree_page { gs_pager::write_tree(s,b,db,id,page) } else { gs_pager::write(s,b,db,id,page) };
}
// The key, row header, length, links and packing do not move. Like SQLite's
// fixed-size btree payload overwrite, use the same pager undo as any write:
// https://sqlite.org/src/doc/trunk/src/btree.c
// O(tree height + overflow pages up to the field), one page of scratch.
// The caller must undo the statement on error, including a split field whose
// first page was already changed. Only a validated catalog may supply offsets.
fn patch_catalog_u64(s: gs_pager::Store&, b: gs_memory::Broker&, t: const Tree&, probe: const u8[:],
    object: u64, kind: u16, length: i64, offset: i64, previous: u64, replacement: u64) -> i32 {
    if t.kind != gs_page::TREE_CATALOG || offset < 0 || length < 8 || offset > length - 8 { return MISUSE; }
    let found = seek(s,b,t,probe);
    if found.status != OK { return if found.status == NOT_FOUND { CORRUPT } else { found.status }; }
    var page: u8[4096] = [0;4096];
    let loaded = load(s,b,t,found.cursor.leaf,page);
    if loaded.status != OK { return loaded.status; }
    let slot = gs_tree_page::slot_at(page,found.cursor.position);
    let cell = gs_tree_page::decode_cell(page[slot.offset..slot.offset + slot.length],loaded.header);
    if cell.status != OK || cell.numeric_key != object || cell.layout_version != kind || cell.logical_length != length { return CORRUPT; }
    var old: u8[8] = [0;8]; var new: u8[8] = [0;8];
    gs_page::write_u64(old,0,previous); gs_page::write_u64(new,0,replacement);
    var copied: i64 = 0;
    if offset < cell.payload_length {
        copied = min(8,cell.payload_length - offset);
        let patched = patch_fragment(s,b,t.db,found.cursor.leaf,page,slot.offset + cell.payload_offset + offset,old[..copied],new[..copied],true);
        if patched != OK { return patched; }
    }
    var position = cell.payload_length; var next = cell.first_overflow;
    while copied < 8 {
        if next == gs_page::NULL_PAGE || position >= length { return CORRUPT; }
        let size = min(4032,length - position);
        let at = max(0,offset - position);
        var read = OverflowPatchPage { owner: t.owner, row: object, size: size, output: if at < size { page } else { page[..0] } };
        let status = gs_pager::with_page(s,b,t.db,next,true,read,inspect_patch_page);
        if status != OK { return status; }
        if at < size {
            let count = min(8 - copied,size - at);
            let patched = patch_fragment(s,b,t.db,next,page,64 + at,old[copied..copied + count],new[copied..copied + count],false);
            if patched != OK { return patched; }
            copied += count;
        }
        position += size; next = read.next;
    }
    return OK;
}
fn bulk_leaf_full(used: i64, bytes: i64) -> bool {
    return used != 0 && (used >= 3428 || bytes + 4 > 4032 - used);
}
struct BulkItem { status: i32 = OK, end: bool = false, bytes: const u8[:] = "" }
// Sequential sorted loading (~85% leaf fill); the child minima form parent
// levels. Next lends one cell until called again. It may form that cell's
// overflow chain in the same statement but must not touch the destination
// tree or the transaction lifecycle. No pager frame is borrowed across Next.
// A supplied empty root is reused as the first leaf. All failures require
// the caller to roll back the statement, including failures from Next.
fn bulk_build_stream<C,Next>(s: gs_pager::Store&, b: gs_memory::Broker&, seed: Tree, input: C&) -> TreeResult {
    let db = seed.db;
    if !gs_pager::valid(s,db) { return TreeResult { status: MISUSE }; }
    var t = seed;
    if t.root == gs_page::NULL_PAGE {
        let created = create(s,b,db,seed.owner,seed.kind); if created.status != OK { return created; }
        t = created.tree;
    }
    var page: u8[4096] = [0;4096];
    let decoded = load(s,b,t,t.root,page); if decoded.status != OK { return TreeResult { status: decoded.status }; }
    if decoded.header.type_id != gs_page::LEAF || decoded.header.item_count != 0 ||
       decoded.header.auxiliary_zero != gs_page::NULL_PAGE || decoded.header.auxiliary_one != gs_page::NULL_PAGE {
        return TreeResult { status: MISUSE };
    }
    var h = decoded.header; var id = t.root; var leaves: i64 = 1; var previous: i64 = 0;
    let d .= s.databases[db];
    var loader = gs_pager::Loader { file: d.file, budget: d.budget, polling: d.polling,
        native_status: d.native_status, native_error: d.native_error };
    loop {
        let item = Next(input);
        if item.status != OK { return TreeResult { status: item.status }; }
        if item.end { break; }
        let bytes = item.bytes;
        if !gs_work::spend(d.work,loader,1,gs_pager::poll_loader) { return TreeResult { status: d.work.status }; }
        let cell = gs_tree_page::decode_cell(bytes,h); if cell.status != OK { return TreeResult { status: cell.status }; }
        if previous != 0 {
            gs_work::count(d.work.physical.key_comparisons);
            let order,status = gs_tree_page::compare_cells_metered(page[h.upper..h.upper + previous],h,bytes,h,
                d.work,loader,gs_pager::poll_loader);
            if status != OK || order >= 0 { return TreeResult { status: if status != OK { status } else { CONSTRAINT } }; }
        }
        if !gs_work::spend(d.work,loader,min(1024,bytes.len) as u64,gs_pager::poll_loader) ||
           (bytes.len > 1024 && !gs_work::spend(d.work,loader,(bytes.len - 1024) as u64,gs_pager::poll_loader)) {
            return TreeResult { status: d.work.status };
        }
        if bulk_leaf_full(h.lower - 64 + 4096 - h.upper,bytes.len) {
            let allocated = gs_pager::allocate(s,b,db); if allocated.status != OK { return TreeResult { status: allocated.status }; }
            h.auxiliary_one = allocated.page_id; gs_page::encode_common_header(page, h);
            let written = gs_pager::write_tree(s,b,db, id, page); if written != OK { return TreeResult { status: written }; }
            h = gs_tree_page::empty_header(h); h.page_id = allocated.page_id; h.auxiliary_zero = id; h.auxiliary_one = gs_page::NULL_PAGE;
            id = allocated.page_id; for &byte in page { byte = 0; }
            leaves += 1;
        }
        gs_tree_page::append_cell(page, h, bytes);
        previous = bytes.len;
    }
    if previous == 0 { return TreeResult { tree: t }; }
    gs_page::encode_common_header(page, h); let written = gs_pager::write_tree(s,b,db, id, page); if written != OK { return TreeResult { status: written }; }
    if leaves == 1 { return TreeResult { tree: t }; }
    // Dirty pages are still retained by the transaction. Charge the exact
    // leaf frontier separately as transient query workspace.
    var lease = gs_host::Lease {};
    let admitted = gs_host::admit(b,d.owner,gs_memory::QUERY,leaves as u64 * 16,lease);
    if admitted.status != OK {
        if admitted.status == LIMIT {
            d.admission = gs_pager::AdmissionFailure { subcode: gs_error::QUERY_MEMORY,
                required: admitted.required_bytes, available: admitted.available };
        }
        return TreeResult { status: admitted.status, cleanup_status: admitted.cleanup_status };
    }
    var result = TreeResult {};
    {
        var frontier: u64[>..] = [];
        frontier.resize(leaves,0);
        result = bulk_parents(s,b,t,page,frontier);
    }
    let released = gs_host::release(b,lease);
    if result.status == OK { result.status = released; } else { result.cleanup_status = released; }
    return result;
}

fn bulk_parents(s: gs_pager::Store&, b: gs_memory::Broker&, t: Tree, page: u8[:], frontier: u64[:]) -> TreeResult {
    let db = t.db; let owner = t.owner; let kind = t.kind;
    var id = t.root; var previous = gs_page::NULL_PAGE;
    for i in frontier.len {
        let visited = gs_pager::page_header(s,b,db,id,true);
        if visited.status != OK { return TreeResult { status: visited.status }; }
        let h = visited.header;
        if h.type_id != gs_page::LEAF || h.flags != kind || h.owner_id != owner ||
           h.item_count == 0 || h.auxiliary_zero != previous { return TreeResult { status: CORRUPT }; }
        frontier[i] = id; previous = id; id = h.auxiliary_one;
    }
    if id != gs_page::NULL_PAGE { return TreeResult { status: CORRUPT }; }
    let state = gs_pager::state(s,b,db); if state.status != OK { return TreeResult { status: state.status }; }
    var frontier_count = frontier.len;
    var separator: u8[1032] = [0;1032]; var entry: u8[1044] = [0;1044]; var level: u16 = 1;
    while frontier_count > 1 {
        var next_count: i64 = 0; var position: i64 = 0;
        while position < frontier_count {
            let allocated = gs_pager::allocate(s,b,db); if allocated.status != OK { return TreeResult { status: allocated.status }; }
            for &byte in page { byte = 0; }
            var h = gs_page::Header { type_id: gs_page::INTERNAL, page_id: allocated.page_id, owner_id: owner,
                sequence: state.state.sequence, flags: kind, lower: 64, upper: 4096, level: level, auxiliary_zero: frontier[position] };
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
            gs_page::encode_common_header(page, h); let status = gs_pager::write_tree(s,b,db, allocated.page_id, page); if status != OK { return TreeResult { status: status }; }
            frontier[next_count] = allocated.page_id; next_count += 1;
        }
        frontier_count = next_count; level += 1;
        if level >= MAX_HEIGHT { return TreeResult { status: LIMIT }; }
    }
    return TreeResult { tree: Tree { db, frontier[0], owner, kind } };
}
