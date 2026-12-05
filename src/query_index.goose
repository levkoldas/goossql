import .query_catalog;
import .relational;
import .key;
namespace gs_query_index;

// Leading equalities followed by at most one range term, as in
// https://www.sqlite.org/optoverview.html#where_clause_analysis . Encode an
// interval [lo,hi) using the lexicographic successor of a complete prefix.
// O(terms + key bytes), fixed 4 KiB scratch, no allocation. B+tree seek costs
// O(log_B N), traversal O(visited pages), row lookup O(log_B table rows).
// https://doi.org/10.1007/BF00288683 . A covering scan decodes only the
// projected key prefix and INCLUDE fields instead of seeking the table:
// https://sqlite.org/queryplanner.html#covidx .
struct Interval {
    status: i32 = 0, empty: bool = false, lower_bytes: i64 = 0, upper_bytes: i64 = 0,
    lower: u8[1024] = [0;1024], upper: u8[1024] = [0;1024]
}
struct KeyField {
    descriptor: gs_value::Type = gs_value::Type {}, descending: bool = false, column: u64 = 0
}
struct Layout {
    status: i32 = 0, count: i64 = 0, included: i64 = 0,
    keys: KeyField[32] = [KeyField {};32]
}
fn layout<C,Poll>(terms: const u8[:], included: const u8[:],
    meter: gs_work::Meter&, context: C&) -> Layout {
    var cursor = gs_catalog::list(terms,32);
    if cursor.status != 0 || cursor.count == 0 || included.len < 4 { return Layout { status: gs_catalog::CORRUPT }; }
    let included_count: i64 = gs_page::read_u32(included,0);
    if included_count > 1024 || included.len != 4 + 8 * included_count { return Layout { status: gs_catalog::CORRUPT }; }
    var result = Layout { count: cursor.count, included: included_count };
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return Layout { status: meter.status }; }
        let span = gs_catalog::next(terms,cursor); if cursor.status != 0 { return Layout { status: cursor.status }; }
        if span.length < 16 { return Layout { status: gs_catalog::CORRUPT }; }
        let term = terms[span.offset..span.offset + span.length];
        if term[0] > 1 || term[1] > 1 || (term[0] == 0 && term.len != 24) { return Layout { status: gs_catalog::CORRUPT }; }
        let descriptor, status = gs_value::decode_type(term[4..12]);
        if status != 0 { return Layout { status: status }; }
        let column: u64 = if term[0] == 0 { gs_page::read_u64(term,16) } else { 0 };
        if term[0] == 0 && !gs_catalog::column_id(column) { return Layout { status: gs_catalog::CORRUPT }; }
        result.keys[i] = KeyField { descriptor,term[1] != 0,column };
    }
    if cursor.offset != terms.len { return Layout { status: gs_catalog::CORRUPT }; }
    return result;
}
// Called on authenticated catalog fields. A column ID of zero is reserved,
// so expression terms cannot accidentally cover the expression's inputs.
fn column_position<C,Poll>(layout: const Layout&, included: const u8[:], column: u64,
    meter: gs_work::Meter&, context: C&) -> i64 {
    for i in layout.count {
        if !gs_work::spend(meter,context,1,Poll) { return 1024; }
        if column != 0 && layout.keys[i].column == column { return -1 - i; }
    }
    for i in layout.included {
        if !gs_work::spend(meter,context,1,Poll) { return 1024; }
        if gs_page::read_u64(included,4 + 8 * i) == column { return i; }
    }
    return 1024;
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
    if cursor.status != 0 || source.bound_count < 0 || source.bound_count > 32 || arguments.len != source.bound_count {
        return Interval { status: gs_catalog::MISUSE };
    }
    if source.bound_count == 0 { return Interval { status: if source.covering { 0 } else { gs_catalog::MISUSE } }; }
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
            if !gs_work::spend(meter,context,prefix_bytes as u64,Poll) { return Interval { status: meter.status }; }
            var encoded: u8[1024] = [0;1024]; encoded[..prefix_bytes].move_from(prefix[..prefix_bytes]);
            let space = gs_key::MAX_KEY_BYTES - prefix_bytes;
            let available = min(space as u64,meter.remaining) as i64;
            let key_term = gs_key::Term { value: value, descending: metadata[1] != 0 };
            let bytes, complete = gs_key::encode_term_prefix(key_term,encoded[prefix_bytes..prefix_bytes + available]);
            if !gs_work::spend(meter,context,bytes as u64,Poll) { return Interval { status: meter.status }; }
            if !complete && available < space { meter.status = gs_work::LIMIT; return Interval { status: meter.status }; }
            let length = prefix_bytes + bytes;
            // A search value need not fit a stored key. No legal key can equal
            // a longer endpoint. Relative to its first 1024 bytes P, `L < K`
            // is `L <= P`, while `L > K` is `L > P`. Both cuts use successor(P).
            var operation = constraint.operation; if metadata[1] != 0 { operation = reverse(operation); }
            if operation == gs_expression::EQUAL || operation == gs_expression::IS_NULL {
                if equality { return Interval { status: gs_catalog::MISUSE }; }
                if !complete { result.empty = true; return result; }
                prefix[..length].move_from(encoded[..length]); prefix_bytes = length; equality = true;
                result.lower[..length].move_from(encoded[..length]); result.lower_bytes = length;
                result.upper[..length].move_from(encoded[..length]); result.upper_bytes = successor(result.upper,length);
            } else if operation == gs_expression::GREATER || operation == gs_expression::GREATER_EQUAL {
                result.lower[..length].move_from(encoded[..length]);
                result.lower_bytes = if !complete || operation == gs_expression::GREATER { successor(result.lower,length) } else { length };
                if result.lower_bytes == 0 { result.empty = true; }
            } else if operation == gs_expression::LESS || operation == gs_expression::LESS_EQUAL {
                result.upper[..length].move_from(encoded[..length]);
                result.upper_bytes = if !complete || operation == gs_expression::LESS_EQUAL { successor(result.upper,length) } else { length };
            } else { return Interval { status: gs_catalog::MISUSE }; }
            bound += 1;
        }
        if !equality { break; }
    }
    if bound != source.bound_count { return Interval { status: gs_catalog::MISUSE }; }
    if result.upper_bytes != 0 && result.lower_bytes != 0 &&
       gs_key::compare_metered(result.lower[..result.lower_bytes],result.upper[..result.upper_bytes],meter) >= 0 { result.empty = true; }
    result.status = meter.status;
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
fn seek(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, key: const u8[:], backward: bool) -> gs_btree::Found {
    if key.len == 0 { return gs_btree::edge(pager,broker,tree,backward); }
    var cell: u8[1040] = [0;1040]; let length = probe(cell,key,1);
    var found = gs_btree::seek(pager,broker,tree,cell[..length]);
    if found.status != 0 && found.status != gs_btree::NOT_FOUND { return found; }
    // Seek returns the first position at or above the bound, possibly one
    // past the leaf. Normalize without fetching/copying the first cell:
    // forward includes that position, backward starts at its predecessor.
    if !backward { found.cursor.position -= 1; }
    found.status = gs_btree::advance(pager,broker,tree,found.cursor,backward); return found;
}
