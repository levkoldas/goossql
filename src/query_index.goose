import .query_catalog;
import .relational;
import .key;
namespace gs_query_index;

// Leading equalities followed by at most one range term, as in
// https://www.sqlite.org/optoverview.html#where_clause_analysis . Encode an
// interval [lo,hi) using the lexicographic successor of a complete prefix.
// O(terms + key bytes), fixed 4 KiB scratch, no allocation. B+tree seek costs
// O(log_B N), traversal O(visited pages), row lookup O(log_B table rows).
// https://doi.org/10.1007/BF00288683 . INCLUDE is deliberately not covering:
// every accepted entry is resolved through the table's row-ID tree.
struct Interval {
    status: i32 = 0, empty: bool = false, lower_bytes: i64 = 0, upper_bytes: i64 = 0,
    lower: u8[1024] = [0;1024], upper: u8[1024] = [0;1024]
}
fn successor(bytes: u8[:], length: i64) -> i64 {
    var at = length;
    while at > 0 { at -= 1; if bytes[at] != 255 { bytes[at] += 1; return at + 1; } }
    return 0;
}
fn reverse(operation: u16) -> u16 {
    if operation == gs_expression::LESS { return gs_expression::GREATER; }
    if operation == gs_expression::LESS_EQUAL { return gs_expression::GREATER_EQUAL; }
    if operation == gs_expression::GREATER { return gs_expression::LESS; }
    if operation == gs_expression::GREATER_EQUAL { return gs_expression::LESS_EQUAL; }
    return operation;
}
fn interval<C,Poll>(terms: const u8[:], source: gs_relational::Source, arguments: const gs_value::Value[:],
    meter: gs_work::Meter&, context: C&) -> Interval {
    var result = Interval {}; var cursor = gs_catalog::list(terms,32);
    if cursor.status != 0 || source.bound_count < 1 || source.bound_count > 32 || arguments.len != source.bound_count {
        return Interval { status: gs_catalog::MISUSE };
    }
    var prefix: u8[1024] = [0;1024]; var prefix_bytes: i64 = 0; var bound: i64 = 0;
    for term in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return Interval { status: meter.status }; }
        let span = gs_catalog::next(terms,cursor); if cursor.status != 0 { return Interval { status: cursor.status }; }
        let metadata = terms[span.offset..span.offset + span.length];
        if bound == source.bound_count { break; }
        if source.bounds[bound].term != term { return Interval { status: gs_catalog::MISUSE }; }
        let descriptor, decoded = gs_value::decode_type(metadata[4..12]); if decoded != 0 { return Interval { status: decoded }; }
        var equality = false;
        while bound < source.bound_count && source.bounds[bound].term == term {
            let constraint = source.bounds[bound];
            if constraint.argument < 0 || constraint.argument >= arguments.len { return Interval { status: gs_catalog::MISUSE }; }
            let value = arguments[constraint.argument];
            if !gs_cast::identical(value.descriptor,descriptor) { return Interval { status: gs_catalog::MISUSE }; }
            if value.is_null && constraint.operation != gs_expression::IS_NULL { result.empty = true; return result; }
            let key_term = [gs_key::Term { value: value, descending: metadata[1] != 0 }];
            let size = gs_key::size(key_term); if size.status != 0 { return Interval { status: size.status }; }
            if size.bytes > 1024 - prefix_bytes { return Interval { status: gs_catalog::LIMIT }; }
            var encoded: u8[1024] = [0;1024]; encoded[..prefix_bytes].move_from(prefix[..prefix_bytes]);
            if !gs_work::spend(meter,context,(size.bytes + prefix_bytes) as u64,Poll) { return Interval { status: meter.status }; }
            let status = gs_key::encode(key_term,encoded[prefix_bytes..prefix_bytes + size.bytes]);
            if status != 0 { return Interval { status: status }; }
            let length = prefix_bytes + size.bytes;
            var operation = constraint.operation; if metadata[1] != 0 { operation = reverse(operation); }
            if operation == gs_expression::EQUAL || operation == gs_expression::IS_NULL {
                if equality { return Interval { status: gs_catalog::MISUSE }; }
                prefix[..length].move_from(encoded[..length]); prefix_bytes = length; equality = true;
                result.lower[..length].move_from(encoded[..length]); result.lower_bytes = length;
                result.upper[..length].move_from(encoded[..length]); result.upper_bytes = successor(result.upper,length);
            } else if operation == gs_expression::GREATER || operation == gs_expression::GREATER_EQUAL {
                result.lower[..length].move_from(encoded[..length]);
                result.lower_bytes = if operation == gs_expression::GREATER { successor(result.lower,length) } else { length };
                if result.lower_bytes == 0 { result.empty = true; }
            } else if operation == gs_expression::LESS || operation == gs_expression::LESS_EQUAL {
                result.upper[..length].move_from(encoded[..length]);
                result.upper_bytes = if operation == gs_expression::LESS_EQUAL { successor(result.upper,length) } else { length };
            } else { return Interval { status: gs_catalog::MISUSE }; }
            bound += 1;
        }
        if !equality { break; }
    }
    if bound != source.bound_count { return Interval { status: gs_catalog::MISUSE }; }
    if result.upper_bytes != 0 && result.lower_bytes != 0 &&
       gs_key::compare_metered(result.lower[..result.lower_bytes],result.upper[..result.upper_bytes],meter) >= 0 { result.empty = true; }
    return result;
}
// Btree probes are real leaf cells. Prefix keys deliberately precede every
// extension; row-ID 1 is the minimum legal tie-breaker, including duplicates.
fn probe(output: u8[:], key: const u8[:], row: u64) -> i64 {
    gs_page::write_u16(output,0,key.len as u16); gs_page::write_u16(output,2,0);
    gs_page::write_u64(output,4,row); gs_page::write_u32(output,12,0);
    output[16..16 + key.len].move_from(key); return 16 + key.len;
}
fn enter(pager: gs_pager::Store&, db: i64, meter: const gs_work::Meter&) -> i32 {
    let state = gs_pager::operation(pager,db); if state.status != 0 { return state.status; }
    return gs_pager::set_operation(pager,db,meter,state.polling,state.io);
}
fn leave(pager: gs_pager::Store&, db: i64, meter: gs_work::Meter&) {
    let state = gs_pager::operation(pager,db); meter = state.work;
    if meter.status == 0 && state.status != 0 { meter.status = state.status; }
}
fn seek(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, key: const u8[:]) -> gs_btree::Found {
    if key.len == 0 { return gs_btree::edge(pager,broker,tree,false); }
    var cell: u8[1040] = [0;1040]; let length = probe(cell,key,1);
    var found = gs_btree::seek(pager,broker,tree,cell[..length]);
    if found.status != 0 && found.status != gs_btree::NOT_FOUND { return found; }
    // A lower-bound insertion point may lie beyond its leaf. Advance from
    // its predecessor to normalize across the sibling link without skipping.
    var bytes: u8[2048] = [0;2048]; let current = gs_btree::current(pager,broker,tree,found.cursor,bytes);
    if current.status == gs_btree::NOT_FOUND {
        found.cursor.position -= 1; found.status = gs_btree::advance(pager,broker,tree,found.cursor,false); return found;
    }
    found.status = current.status; return found;
}
