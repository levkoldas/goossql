import goossql from "../../src";
import goossql.page;
import goossql.tree_page;

fn same(a: const u8[:], b: const u8[:]) {
    assert(a.len == b.len);
    for i in a.len { assert(a[i] == b[i]); }
}
fn header(kind: u32, internal: bool) -> gs_page::Header {
    return gs_page::Header { type_id: if internal { gs_page::INTERNAL } else { gs_page::LEAF },
        page_id: 20, owner_id: if kind == gs_page::TREE_CATALOG { 1 } else { 16 },
        sequence: 7, flags: kind, lower: 64, upper: 4096,
        level: if internal { 2 } else { 0 }, auxiliary_zero: 10,
        auxiliary_one: if internal { gs_page::NULL_PAGE } else { 30 } };
}
fn numeric(kind: u32, value: u64) -> u64 { return value + (if kind == gs_page::TREE_CATALOG { 16 } else { 0 }); }
// Independently lay out envelopes and directories rather than use the kernel's
// construction primitives. Index logical keys are identical canonical NULL or
// BLOB terms; their unsigned row IDs determine the final ordering.
fn make_cell(out: u8[:], h: const gs_page::Header&, value: u64, payload: i64, logical_key_bytes: i64) -> i64 {
    for i in out.len { out[i] = 0; }
    let key = numeric(h.flags, value);
    if h.type_id == gs_page::INTERNAL {
        let length = if h.flags == gs_page::TREE_INDEX { logical_key_bytes + 8 } else { 8 };
        assert(gs_page::write_u16(out, 0, length as u16) == 0);
        assert(gs_page::write_u64(out, 4, value + 1000) == 0);
        if h.flags != gs_page::TREE_INDEX { assert(gs_page::write_u64(out, 12, key) == 0); return 20; }
        if logical_key_bytes == 1 { out[12] = 2; }
        else {
            out[12] = 1;
            for i in 1..logical_key_bytes - 2 { out[12 + i] = 0x61; }
        }
        for i in 8 { out[12 + logical_key_bytes + i] = (value >> (8 * (7 - i))) as! u8; }
        return 12 + length;
    }
    if h.flags == gs_page::TREE_INDEX {
        assert(gs_page::write_u16(out, 0, logical_key_bytes as u16) == 0);
        assert(gs_page::write_u64(out, 4, value) == 0);
        assert(gs_page::write_u32(out, 12, payload as u32) == 0);
        if logical_key_bytes == 1 { out[16] = 2; }
        else {
            out[16] = 1;
            for i in 1..logical_key_bytes - 2 { out[16 + i] = 0x61; }
        }
        for i in payload { out[16 + logical_key_bytes + i] = (i % 251) as u8; }
        return 16 + logical_key_bytes + payload;
    }
    assert(gs_page::write_u64(out, 0, key) == 0);
    assert(gs_page::write_u32(out, 8, payload as u32) == 0);
    assert(gs_page::write_u32(out, 12, payload as u32) == 0);
    assert(gs_page::write_u64(out, 16, gs_page::NULL_PAGE) == 0);
    assert(gs_page::write_u32(out, 24, 1) == 0);
    for i in payload { out[32 + i] = (i % 251) as u8; }
    return 32 + payload;
}
fn fixture(page: u8[:], initial: gs_page::Header, count: i64, payload: i64, key_bytes: i64) {
    for i in page.len { page[i] = 0; }
    var h = initial;
    var cell: u8[2100] = [0; 2100];
    var upper: i64 = 4096;
    for i in count {
        let length = make_cell(cell, h, (2 * i + 2) as u64, payload, key_bytes);
        upper -= length;
        page[upper..upper + length].move_from(cell[..length]);
        assert(gs_page::write_u16(page, 64 + 4 * i, upper as u16) == 0);
        assert(gs_page::write_u16(page, 66 + 4 * i, length as u16) == 0);
    }
    h.upper = upper as u16; h.lower = (64 + 4 * count) as u16; h.item_count = count as u16;
    assert(gs_page::encode_common_header(page, h) == 0);
}
fn checked(page: const u8[:], h: const gs_page::Header&, id: u64) -> gs_page::Header {
    let decoded = gs_tree_page::validate_page(page, id, 7, h.flags, h.owner_id);
    assert(decoded.status == 0);
    return decoded.header;
}
fn value_at(page: const u8[:], h: const gs_page::Header&, position: i64) -> u64 {
    let s = gs_tree_page::slot_at(page, position);
    assert(s.status == 0);
    let c = gs_tree_page::decode_cell(page[s.offset..s.offset + s.length], h);
    assert(c.status == 0);
    return if h.flags == gs_page::TREE_INDEX { c.row_id } else { c.numeric_key - (if h.flags == gs_page::TREE_CATALOG { 16 } else { 0 }) };
}
fn virtual_value(index: i64, position: i64) -> u64 {
    return (if index == position { 2 * position + 1 } else if index < position { 2 * index + 2 } else { 2 * index }) as u64;
}
fn insertion_positions(h: gs_page::Header) {
    var page: u8[4096] = [0; 4096]; var scratch: u8[4096] = [0; 4096];
    var original: u8[4096] = [0; 4096]; var cell: u8[2100] = [0; 2100];
    let length = make_cell(cell, h, 1, 0, 1);
    let maximum = 4032 / (length + 4);
    fixture(original, h, maximum - 1, 0, 1);
    for position in maximum {
        page[..].move_from(original[..]);
        let used = make_cell(cell, h, (2 * position + 1) as u64, 0, 1);
        assert(gs_tree_page::insert(page, scratch, cell[..used], position) == 0);
        let result = checked(page, h, 20);
        assert(result.item_count == maximum && result.sequence == h.sequence && result.level == h.level);
        for i in maximum { assert(value_at(page, result, i) == virtual_value(i, position)); }
        let search = gs_tree_page::lower_bound(page, cell[..used], h);
        assert(search.status == 0 && search.equal && search.position == position);
        if h.type_id == gs_page::INTERNAL { assert(search.child == (2 * position + 1001) as u64); }
        assert(gs_tree_page::remove(page, scratch, position) == 0);
        same(page, original);
        assert(gs_tree_page::repack(page, scratch) == 0);
        same(page, original);
    }
}
fn split_positions(h: gs_page::Header, count: i64, payload: i64, key_bytes: i64) {
    var original: u8[4096] = [0; 4096]; var page: u8[4096] = [0; 4096];
    var right: u8[4096] = [0; 4096]; var scratch: u8[4096] = [0; 4096];
    var cell: u8[2100] = [0; 2100]; var separator: u8[1032] = [0; 1032];
    fixture(original, h, count, payload, key_bytes);
    for position in count + 1 {
        page[..].move_from(original[..]);
        let length = make_cell(cell, h, (2 * position + 1) as u64, payload, key_bytes);
        let plan = gs_tree_page::choose_split(page, cell[..length], position);
        assert(plan.status == 0 && plan.left_count > 0 && plan.right_count > 0);
        let split = gs_tree_page::split(page, right, scratch, cell[..length], position, 40, separator);
        assert(split.status == 0);
        let left_h = checked(page, h, 20); let right_h = checked(right, h, 40);
        assert(left_h.item_count == plan.left_count && right_h.item_count == plan.right_count);
        assert(4096 - left_h.upper + 4 * left_h.item_count == plan.left_bytes);
        assert(4096 - right_h.upper + 4 * right_h.item_count == plan.right_bytes);
        assert(left_h.flags == h.flags && right_h.flags == h.flags && right_h.level == h.level && right_h.sequence == 7);
        for i in plan.left_count { assert(value_at(page, left_h, i) == virtual_value(i, position)); }
        let first_right = plan.boundary + (if h.type_id == gs_page::INTERNAL { 1 } else { 0 });
        for i in plan.right_count { assert(value_at(right, right_h, i) == virtual_value(first_right + i, position)); }
        let minimum = virtual_value(plan.boundary, position);
        if h.flags == gs_page::TREE_INDEX {
            assert(split.separator_length == key_bytes + 8);
            assert(gs_tree_page::read_be_u64(separator, key_bytes) == minimum);
        } else { assert(split.separator_length == 8 && gs_page::read_u64(separator, 0) == numeric(h.flags, minimum)); }
        if h.type_id == gs_page::LEAF {
            assert(left_h.auxiliary_zero == 10 && left_h.auxiliary_one == 40);
            assert(right_h.auxiliary_zero == 20 && right_h.auxiliary_one == h.auxiliary_one);
            assert(split.neighbor_page == h.auxiliary_one && split.neighbor_previous ==
                (if h.auxiliary_one == gs_page::NULL_PAGE { gs_page::NULL_PAGE } else { 40 as u64 }));
            if h.auxiliary_one == gs_page::NULL_PAGE && payload == 0 && key_bytes == 1 {
                if position == count { assert(plan.left_bytes > plan.right_bytes); }
                else {
                    let difference = if plan.left_bytes > plan.right_bytes { plan.left_bytes - plan.right_bytes } else { plan.right_bytes - plan.left_bytes };
                    assert(difference <= length + 4);
                }
            }
        } else {
            assert(left_h.auxiliary_zero == 10 && right_h.auxiliary_zero == minimum + 1000);
            assert(left_h.auxiliary_one == gs_page::NULL_PAGE && right_h.auxiliary_one == gs_page::NULL_PAGE);
            assert(split.neighbor_page == gs_page::NULL_PAGE);
        }
    }
}
fn all_positions() {
    let kinds: u32[3] = [gs_page::TREE_TABLE, gs_page::TREE_INDEX, gs_page::TREE_CATALOG];
    var cell: u8[2100] = [0; 2100];
    for kind in kinds {
        for internal in 2 {
            let h = header(kind, internal == 1);
            insertion_positions(h);
            let length = make_cell(cell, h, 1, 0, 1);
            split_positions(h, 4032 / (length + 4), 0, 1);
            if kind == gs_page::TREE_INDEX {
                split_positions(h, if internal == 1 { 3 } else { 2 }, if internal == 1 { 0 } else { 960 }, 1024);
            } else if internal == 0 { split_positions(h, 3, 1024, 1); }
            if internal == 0 {
                var right_edge = h; right_edge.auxiliary_one = gs_page::NULL_PAGE;
                split_positions(right_edge,4032 / (length + 4),0,1);
                if kind == gs_page::TREE_INDEX { split_positions(right_edge,2,960,1024); }
                else { split_positions(right_edge,3,1024,1); }
            }
        }
    }
}
fn envelope_and_comparator_checks() {
    var a: u8[2100] = [0; 2100]; var b: u8[2100] = [0; 2100];
    let table = header(gs_page::TREE_TABLE, false);
    var length = make_cell(a, table, 255, 1024, 1);
    assert(gs_tree_page::decode_cell(a[..length], table).status == 0);
    assert(gs_tree_page::decode_cell(a[..length - 1], table).status == gs_page::CORRUPT);
    assert(gs_tree_page::decode_cell(a[..31], table).status == gs_page::CORRUPT);
    let blen = make_cell(b, table, 256, 0, 1);
    assert(gs_tree_page::compare_cells(a[..length], table, b[..blen], table) < 0);
    gs_page::write_u32(a, 12, 1025);
    assert(gs_tree_page::decode_cell(a[..length], table).status == gs_page::CORRUPT);
    gs_page::write_u64(a, 16, 22);
    assert(gs_tree_page::decode_cell(a[..length], table).status == 0);
    gs_page::write_u32(a, 12, 33554432);
    assert(gs_tree_page::decode_cell(a[..length], table).status == 0);
    gs_page::write_u32(a, 12, 33554433);
    assert(gs_tree_page::decode_cell(a[..length], table).status == gs_page::CORRUPT);
    gs_page::write_u32(a, 12, 1025);
    gs_page::write_u64(a, 16, 20);
    assert(gs_tree_page::decode_cell(a[..length], table).status == gs_page::CORRUPT);
    let index = header(gs_page::TREE_INDEX, false);
    length = make_cell(a, index, 255, 960, 1024);
    assert(length == 2000 && gs_tree_page::decode_cell(a[..length], index).status == 0);
    assert(gs_tree_page::decode_cell(a[..2001], index).status == gs_page::CORRUPT);
    let other = make_cell(b, index, 256, 959, 1024);
    assert(gs_tree_page::compare_cells(a[..length], index, b[..other], index) < 0);
    // Changing INCLUDE bytes never changes ordering/equality.
    gs_page::write_u64(b, 4, 255); b[other - 1] ^= 0xff;
    assert(gs_tree_page::compare_cells(a[..length], index, b[..other], index) == 0);
    // The complete logical key is compared before the row-ID suffix.
    b[500] += 1;
    assert(gs_tree_page::compare_cells(a[..length], index, b[..other], index) < 0);
    let internal = header(gs_page::TREE_INDEX, true);
    let internal_len = make_cell(b, internal, 255, 0, 1024);
    assert(internal_len == 1044 && gs_tree_page::decode_cell(b[..internal_len], internal).status == 0);
    assert(gs_tree_page::compare_cells(a[..length], index, b[..internal_len], internal) == 0);
    gs_page::write_u16(b, 0, 1033);
    assert(gs_tree_page::decode_cell(b[..1045], internal).status == gs_page::CORRUPT);
    gs_page::write_u16(b, 2, 1);
    assert(gs_tree_page::decode_cell(b[..internal_len], internal).status == gs_page::FORMAT_UNSUPPORTED);
}
fn errors_leave_buffers_unchanged() {
    let h = header(gs_page::TREE_INDEX, false);
    var backing: u8[8192] = [0; 8192];
    var scratch: u8[4096] = [0xa5; 4096]; var right: u8[4096] = [0x5a; 4096];
    var separator: u8[1032] = [0x3c; 1032]; var cell: u8[2100] = [0; 2100];
    var original: u8[8192] = [0; 8192];
    fixture(backing[..4096], h, 2, 960, 1024);
    original[..].move_from(backing[..]);
    let length = make_cell(cell, h, 3, 960, 1024);
    assert(gs_tree_page::insert(backing[..4096], scratch, cell[..length], 1) == gs_tree_page::LIMIT);
    assert(gs_tree_page::insert(backing[..4096], scratch, cell[..length], -1) == gs_tree_page::MISUSE);
    assert(gs_tree_page::insert(backing[..4096], scratch, cell[..length], 3) == gs_tree_page::MISUSE);
    assert(gs_tree_page::insert(backing[..4096], scratch, cell[..length], 0) == gs_tree_page::CORRUPT);
    assert(gs_tree_page::remove(backing[..4096], scratch, 2) == gs_tree_page::MISUSE);
    assert(gs_tree_page::repack(backing[..4096], backing[2048..6144]) == gs_tree_page::MISUSE);
    assert(gs_tree_page::repack(backing[..4096], scratch[..4095]) == gs_tree_page::MISUSE);
    assert(gs_tree_page::split(backing[..4096], right, scratch, cell[..length], 1, 40, separator[..1031]).status == gs_tree_page::MISUSE);
    assert(gs_tree_page::split(backing[..4096], backing[2048..6144], scratch, cell[..length], 1, 40, separator).status == gs_tree_page::MISUSE);
    assert(gs_tree_page::split(backing[..4096], right, scratch, cell[..length], 1, 20, separator).status == gs_tree_page::MISUSE);
    assert(gs_tree_page::split(backing[..4096], right, scratch, cell[..length], 1, 30, separator).status == gs_tree_page::MISUSE);
    assert(gs_tree_page::split(backing[..4096], right, scratch, cell[..length], 1, 40, scratch[..1032]).status == gs_tree_page::MISUSE);
    assert(gs_tree_page::insert(backing[..4096], scratch, cell[..2001], 1) == gs_tree_page::LIMIT);
    same(backing, original);
    for byte in scratch { assert(byte == 0xa5); }
    for byte in right { assert(byte == 0x5a); }
    for byte in separator { assert(byte == 0x3c); }
    // Corrupt slot overlap and key order are rejected before scratch mutation.
    gs_page::write_u16(backing, 68, gs_page::read_u16(backing, 64));
    gs_page::seal_page(backing[..4096]);
    assert(gs_tree_page::repack(backing[..4096], scratch) == gs_tree_page::CORRUPT);
    for byte in scratch { assert(byte == 0xa5); }
    backing[..].move_from(original[..]);
    let first = gs_tree_page::slot_at(backing[..4096], 0);
    gs_page::write_u64(backing, first.offset + 4, 6);
    gs_page::seal_page(backing[..4096]);
    assert(gs_tree_page::checked_page(backing[..4096]).status == gs_tree_page::CORRUPT);
    assert(gs_tree_page::slot_at(backing[..4096], -1).status == gs_tree_page::CORRUPT);
    assert(gs_tree_page::slot_at(backing[..4095], 0).status == gs_tree_page::CORRUPT);
}
fn empty_and_routing_checks() {
    var page: u8[4096] = [0; 4096]; var scratch: u8[4096] = [0; 4096]; var cell: u8[2100] = [0; 2100];
    let h = header(gs_page::TREE_TABLE, false);
    fixture(page, h, 0, 0, 1);
    let length = make_cell(cell, h, 1, 0, 1);
    assert(gs_tree_page::lower_bound(page, cell[..length], h).position == 0);
    assert(gs_tree_page::choose_split(page, cell[..length], 0).status == gs_tree_page::LIMIT);
    assert(gs_tree_page::insert(page, scratch, cell[..length], 0) == 0);
    assert(gs_tree_page::remove(page, scratch, 0) == 0);
    assert(checked(page, h, 20).item_count == 0);
    let ih = header(gs_page::TREE_TABLE, true);
    fixture(page, ih, 3, 0, 1);
    for value in 8 {
        let used = make_cell(cell, h, (value + 1) as u64, 0, 1);
        let result = gs_tree_page::lower_bound(page, cell[..used], h);
        assert(result.status == 0);
        let expected: u64 = if value + 1 < 2 { 10 } else if value + 1 < 4 { 1002 } else if value + 1 < 6 { 1004 } else { 1006 };
        assert(result.child == expected);
    }
    assert(gs_tree_page::validate_page(page, 20, 7, gs_page::TREE_INDEX, 16).status == gs_tree_page::CORRUPT);
    assert(gs_tree_page::validate_page(page, 20, 7, gs_page::TREE_TABLE, 17).status == gs_tree_page::CORRUPT);
}
fn variable_occupancy_checks() {
    let h = header(gs_page::TREE_INDEX, false);
    var page: u8[4096] = [0; 4096]; var scratch: u8[4096] = [0; 4096];
    var right: u8[4096] = [0; 4096]; var cell: u8[2100] = [0; 2100];
    var separator: u8[1032] = [0; 1032];
    // Ten tiny entries followed by a large INCLUDE entry. A slot-count split
    // would badly imbalance bytes; enumerate all feasible cuts independently.
    for position in 12 {
        fixture(page, h, 10, 0, 1);
        let large = make_cell(cell, h, 22, 1900, 1);
        assert(gs_tree_page::insert(page, scratch, cell[..large], 10) == 0);
        let incoming = make_cell(cell, h, (2 * position + 1) as u64, 1400, 1);
        let plan = gs_tree_page::choose_split(page, cell[..incoming], position);
        assert(plan.status == 0);
        var total: i64 = 0;
        var sizes: i64[12] = [0; 12];
        for i in 12 {
            sizes[i] = if i == position { incoming + 4 } else {
                let old = if i < position { i } else { i - 1 };
                let s = gs_tree_page::slot_at(page, old);
                s.length + 4
            };
            total += sizes[i];
        }
        var prefix: i64 = 0;
        var optimum: i64 = 9223372036854775807;
        for cut in 1..12 {
            prefix += sizes[cut - 1];
            let tail = total - prefix;
            if prefix <= 4032 && tail <= 4032 {
                let difference = if prefix > tail { prefix - tail } else { tail - prefix };
                if difference < optimum { optimum = difference; }
            }
        }
        let chosen = if plan.left_bytes > plan.right_bytes { plan.left_bytes - plan.right_bytes } else { plan.right_bytes - plan.left_bytes };
        assert(chosen == optimum);
        assert(gs_tree_page::split(page, right, scratch, cell[..incoming], position, 40, separator).status == 0);
        checked(page, h, 20); checked(right, h, 40);
    }
}
fn physical_repack_checks() {
    let h = header(gs_page::TREE_TABLE, false);
    var page: u8[4096] = [0; 4096]; var original: u8[4096] = [0; 4096];
    var scratch: u8[4096] = [0; 4096]; var temporary: u8[32] = [0; 32];
    fixture(original, h, 2, 0, 1);
    page[..].move_from(original[..]);
    temporary[..].move_from(page[4032..4064]);
    page[4032..4064].move_from(page[4064..4096]);
    page[4064..4096].move_from(temporary[..]);
    gs_page::write_u16(page, 64, 4032);
    gs_page::write_u16(page, 68, 4064);
    gs_page::seal_page(page);
    checked(page, h, 20);
    assert(gs_tree_page::repack(page, scratch) == 0);
    same(page, original);
}
fn validated_search_checks() {
    let h = header(gs_page::TREE_TABLE,false);
    var page: u8[4096] = [0;4096]; var cell: u8[2100] = [0;2100];
    fixture(page,h,3,0,1);
    let length = make_cell(cell,h,4,0,1);
    let decoded = gs_tree_page::validate_page(page,20,7,h.flags,h.owner_id); assert(decoded.status == 0);
    var context = gs_work::Pure {}; var meter = gs_work::Meter { remaining: 3 };
    let result = gs_tree_page::lower_bound_validated_metered(page,decoded.header,cell[..length],h,meter,context,gs_work::uninterrupted);
    assert(result.status == 0 && result.equal && result.position == 1 && result.comparisons == 3 && meter.remaining == 0);
    meter = gs_work::Meter { remaining: 1 };
    let limited = gs_tree_page::lower_bound_validated_metered(page,decoded.header,cell[..length],h,meter,context,gs_work::uninterrupted);
    assert(limited.status == gs_work::LIMIT && limited.comparisons == 1);
    // A previous successful raw search never authenticates a later byte image.
    assert(gs_tree_page::lower_bound(page,cell[..length],h).status == 0);
    page[100] ^= 1;
    assert(gs_tree_page::lower_bound(page,cell[..length],h).status == gs_page::CORRUPT);
    fixture(page,h,3,0,1);
    let slot = gs_tree_page::slot_at(page,1);
    assert(gs_page::write_u64(page,slot.offset,2) == 0 && gs_page::seal_page(page) == 0);
    assert(gs_tree_page::lower_bound(page,cell[..length],h).status == gs_page::CORRUPT);
}
fn catalog_key_boundary() {
    var page: u8[4096] = [0;4096];
    for phase in 2 {
        let h = header(gs_page::TREE_CATALOG,phase == 1);
        fixture(page,h,1,if phase == 0 { 1 } else { 0 },1);
        let slot = gs_tree_page::slot_at(page,0);
        let at = slot.offset + (if phase == 1 { 12 } else { 0 });
        assert(gs_page::write_u64(page,at,gs_page::OBJECT_ID_EXHAUSTED - 1) == 0 && gs_page::seal_page(page) == 0);
        assert(gs_tree_page::validate_page(page,h.page_id,h.sequence,h.flags,h.owner_id).status == 0);
        assert(gs_page::write_u64(page,at,gs_page::OBJECT_ID_EXHAUSTED) == 0 && gs_page::seal_page(page) == 0);
        assert(gs_tree_page::validate_page(page,h.page_id,h.sequence,h.flags,h.owner_id).status == gs_page::CORRUPT);
    }
}
fn main() {
    all_positions();
    envelope_and_comparator_checks();
    errors_leave_buffers_unchanged();
    empty_and_routing_checks();
    variable_occupancy_checks();
    physical_repack_checks();
    validated_search_checks();
    catalog_key_boundary();
    print("typed slotted-page envelope, order, mutation, routing and split checks passed");
}
