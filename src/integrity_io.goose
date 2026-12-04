import .btree;
namespace gs_integrity_io;

// Transfer the one operation meter, not a second independent work allowance.
// Pager IO retains its own native cancellation generation/deadline and budget;
// Poll also checks the checker caller at each bounded storage operation.
fn start<C,Poll>(pager: gs_pager::Store&, db: i64, meter: gs_work::Meter&, context: C&) -> bool {
    if !gs_work::poll(meter,context,Poll) { return false; }
    pager.databases[db].work = meter; return true;
}
fn read<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, db: i64, id: u64, output: u8[:],
    meter: gs_work::Meter&, context: C&) -> i32 {
    if !start(pager,db,meter,context,Poll) { return meter.status; }
    let result = gs_pager::committed_read(pager,broker,db,id,output,true); meter = pager.databases[db].work; return result;
}
fn node<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, id: u64,
    meter: gs_work::Meter&, context: C&) -> gs_page::DecodedHeader {
    if !start(pager,tree.db,meter,context,Poll) { return gs_page::DecodedHeader { status: meter.status }; }
    let result = gs_btree::node(pager,broker,tree,id); meter = pager.databases[tree.db].work; return result;
}
fn minimum<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, id: u64, output: u8[:],
    meter: gs_work::Meter&, context: C&) -> i64, i32 {
    if !start(pager,tree.db,meter,context,Poll) { return 0,meter.status; }
    let length, status = gs_btree::minimum(pager,broker,tree,id,output); meter = pager.databases[tree.db].work; return length,status;
}
fn edge<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, reverse: bool,
    meter: gs_work::Meter&, context: C&) -> gs_btree::Found {
    if !start(pager,tree.db,meter,context,Poll) { return gs_btree::Found { status: meter.status }; }
    let result = gs_btree::edge(pager,broker,tree,reverse); meter = pager.databases[tree.db].work; return result;
}
fn current<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, cursor: gs_btree::Cursor, output: u8[:],
    meter: gs_work::Meter&, context: C&) -> gs_btree::Found {
    if !start(pager,tree.db,meter,context,Poll) { return gs_btree::Found { status: meter.status }; }
    let result = gs_btree::current(pager,broker,tree,cursor,output); meter = pager.databases[tree.db].work; return result;
}
fn advance<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, cursor: gs_btree::Cursor&, reverse: bool,
    meter: gs_work::Meter&, context: C&) -> i32 {
    if !start(pager,tree.db,meter,context,Poll) { return meter.status; }
    let result = gs_btree::advance(pager,broker,tree,cursor,reverse); meter = pager.databases[tree.db].work; return result;
}
fn read_row<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, cell: const u8[:], output: u8[:],
    meter: gs_work::Meter&, context: C&) -> i64, i32 {
    if !start(pager,tree.db,meter,context,Poll) { return 0,meter.status; }
    let length, status = gs_btree::read_row(pager,broker,tree,cell,output); meter = pager.databases[tree.db].work; return length,status;
}
fn seek<C,Poll>(pager: gs_pager::Store&, broker: gs_memory::Broker&, tree: gs_btree::Tree, cell: const u8[:],
    meter: gs_work::Meter&, context: C&) -> gs_btree::Found {
    if !start(pager,tree.db,meter,context,Poll) { return gs_btree::Found { status: meter.status }; }
    let result = gs_btree::seek(pager,broker,tree,cell); meter = pager.databases[tree.db].work; return result;
}
