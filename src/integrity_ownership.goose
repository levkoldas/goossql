import .query_sort;
import .pager;
namespace gs_integrity_ownership;

// Page-reference bitmap baseline: SQLite checkRef/checkList/checkTreePage:
// https://sqlite.org/src/doc/trunk/src/btree.c
// External balanced merge baseline:
// https://github.com/postgres/postgres/blob/master/src/backend/utils/sort/tuplesort.c
// Bitmap path O(P) time/O(P/8) bytes. If the admitted bitmap is too small,
// stream references through the existing quota-governed external sorter:
// O(P log P) comparisons, O(M) RAM, O(P) temporary bytes. No hash collisions,
// probabilistic summaries, page-count-sized allocation, or recursive stack.
struct External {
    slab: gs_slab::Pool&, tracker: gs_native_budget::Tracker&, run: gs_temporary::Run&,
    quota: gs_temporary::Quota&, rows: gs_query_rows::Pool&, sorter: gs_query_sort::Cursor&,
    io: gs_native::IOBudget&, owner: gs_memory::Handle, runtime: u64, invocation: u64,
    options: gs_query_sort::Options = gs_query_sort::Options {}
}
struct State {
    bitmap: u8[:], pages: u64 = 0, visits: u64 = 0, external: bool = false,
    input: gs_query_rows::Handle = gs_query_rows::Handle {},
    sorted: gs_query_sort::Handle = gs_query_sort::Handle {},
    diagnostic: gs_temporary::Result = gs_temporary::Result {}, bad_page: u64 = gs_page::NULL_PAGE
}
fn begin(b: gs_memory::Broker&, e: External, s: State&, pages: u64) -> i32 {
    if s.input.runtime != 0 || s.sorted.runtime != 0 || pages < 3 || pages > gs_pager::MAX_PAGES {
        return gs_memory::MISUSE;
    }
    s.pages = pages; s.visits = 0; s.bad_page = gs_page::NULL_PAGE;
    s.external = (pages + 7) / 8 > s.bitmap.len as u64;
    if !s.external { return 0; }
    let opened = gs_query_rows::open(b,e.rows,e.owner,e.runtime,e.invocation,e.options.memory_bytes,128);
    s.input = opened.handle; return opened.status;
}
fn clear<C,Poll>(s: State&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !s.external { for i in ((s.pages + 7) / 8) as i64 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; } s.bitmap[i] = 0;
    } } return 0;
}
fn visit<C,Poll>(b: gs_memory::Broker&, e: External, s: State&, page: u64,
    meter: gs_work::Meter&, context: C&) -> i32 {
    s.bad_page = page;
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    if page >= s.pages || s.visits >= s.pages { return gs_page::CORRUPT; }
    if !s.external {
        let index = (page / 8) as i64; let mask = (1 as u8) << (page % 8);
        if s.bitmap[index] & mask != 0 { return gs_page::CORRUPT; }
        s.bitmap[index] |= mask;
    } else {
        var values = [gs_value::Value { is_null: false, integer: page as i64 },
            gs_value::Value { is_null: false, integer: s.visits as i64 }];
        s.diagnostic = gs_query_rows::append(b,e.slab,e.tracker,e.run,e.quota,e.rows,s.input,values,
            e.options.temp_parent,meter,context,e.io,Poll);
        if s.diagnostic.status != 0 { return s.diagnostic.status; }
    }
    s.visits += 1; return 0;
}
fn finish<C,Poll>(b: gs_memory::Broker&, e: External, s: State&, meter: gs_work::Meter&, context: C&) -> i32 {
    if !s.external {
        for id in s.pages as i64 {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if s.bitmap[id / 8] & ((1 as u8) << (id % 8)) == 0 { s.bad_page = id as u64; return gs_page::CORRUPT; }
        } return 0;
    }
    s.diagnostic = gs_query_rows::seal(b,e.slab,e.tracker,e.run,e.quota,e.rows,s.input,meter,context,e.io,Poll);
    if s.diagnostic.status != 0 { return s.diagnostic.status; }
    let types = [gs_value::Type {},gs_value::Type {}]; let keys = [gs_query_order::Key { column: 0 }];
    let sorted = gs_query_sort::sort(b,e.slab,e.tracker,e.run,e.quota,e.rows,e.sorter,s.input,types,keys,1,
        e.owner,e.runtime,e.invocation,e.options,meter,context,e.io,Poll);
    s.sorted = sorted.handle; s.diagnostic = sorted.diagnostic;
    if s.diagnostic.status != 0 { return s.diagnostic.status; }
    for id in s.pages as i64 {
        let row = gs_query_sort::next(b,e.slab,e.run,e.rows,e.sorter,s.sorted,types,keys,meter,context,e.io,Poll);
        if row.status != 0 { s.diagnostic = gs_temporary::Result { status: row.status, native_status: row.native_status, error: row.error }; return row.status; }
        s.bad_page = id as u64;
        if row.end { return gs_page::CORRUPT; }
        let directory = gs_value::validate_directory_metered(row.bytes,meter,context,Poll);
        if directory.status != 0 { return directory.status; }
        let value = gs_value::decode_field_metered(row.bytes,directory,0,types[0],meter,context,Poll);
        if value.status != 0 { return value.status; }
        if value.value.is_null || value.value.integer != id { return gs_page::CORRUPT; }
    }
    return 0;
}
// Failure never hides a live cleanup handle. Retry close with the same State.
fn close(b: gs_memory::Broker&, e: External, s: State&) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let masked = e.io.mask_cancellation; e.io.mask_cancellation = true;
    defer e.io.mask_cancellation = masked;
    if s.sorted.runtime != 0 {
        s.diagnostic = gs_query_sort::close(b,e.slab,e.tracker,e.run,e.quota,e.rows,e.sorter,s.sorted,meter,context,e.io,gs_work::uninterrupted);
        if s.diagnostic.status != 0 { return s.diagnostic.status; }
    }
    if s.input.runtime != 0 {
        s.diagnostic = gs_query_rows::close(b,e.slab,e.tracker,e.run,e.quota,e.rows,s.input,meter,context,e.io,gs_work::uninterrupted);
        if s.diagnostic.status != 0 { return s.diagnostic.status; }
    }
    return 0;
}
