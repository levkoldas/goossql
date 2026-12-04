import .arrow_native;
import .vector_pool;
namespace gs_engine_c_batch_storage;

// One serialized owner-thread workspace; every owning array is a flat global
// typed pool. Cells use numeric spans until payload growth has finished.
struct Cell {
    descriptor: gs_value::Type = gs_value::Type {}, is_null: bool = true,
    integer: i64 = 0, real: f64 = 0.0, start: i64 = 0, count: i64 = 0
}
struct State {
    owner: gs_memory::Handle = gs_memory::Handle {}, busy: bool = false,
    fields: gs_vector_pool::Region = gs_vector_pool::Region {},
    columns: gs_vector_pool::Region = gs_vector_pool::Region {},
    raw: gs_vector_pool::Region = gs_vector_pool::Region {},
    cells: gs_vector_pool::Region = gs_vector_pool::Region {},
    data: gs_vector_pool::Region = gs_vector_pool::Region {},
    values: gs_vector_pool::Region = gs_vector_pool::Region {},
    payload: gs_vector_pool::Region = gs_vector_pool::Region {}
}
var state = State {};
var fields = gs_vector_pool::Pool<gs_arrow::Field> {};
var field_receipts = gs_vector_pool::Receipts {};
var columns = gs_vector_pool::Pool<gs_arrow::Column> {};
var column_receipts = gs_vector_pool::Receipts {};
var raw = gs_vector_pool::Pool<gs_arrow_native::Column> {};
var raw_receipts = gs_vector_pool::Receipts {};
var cells = gs_vector_pool::Pool<Cell> {};
var cell_receipts = gs_vector_pool::Receipts {};
var data = gs_vector_pool::Pool<u8> {};
var data_receipts = gs_vector_pool::Receipts {};
var values = gs_vector_pool::Pool<gs_value::Value> {};
var value_receipts = gs_vector_pool::Receipts {};
var payload = gs_vector_pool::Pool<u8> {};
var payload_receipts = gs_vector_pool::Receipts {};
fn vector<T>(pool: gs_vector_pool::Pool<T>&, owner: gs_memory::Handle, region: gs_vector_pool::Region&) -> gs_vector_pool::Vector<T> {
    return gs_vector_pool::vector(gs_vector_pool::lane(pool.storage,pool.index,pool.registry),owner,region);
}
fn initialize<T>(pool: gs_vector_pool::Pool<T>&, receipts: gs_vector_pool::Receipts&, b: gs_memory::Broker&,
    metadata: gs_memory::Handle, identity: u64, width: u64) -> i32 {
    if pool.registry.identity != 0 { return if pool.registry.closed { gs_memory::MISUSE } else { 0 }; }
    return gs_vector_pool::init(gs_vector_pool::lane(pool.storage,pool.index,pool.registry),receipts,b,metadata,identity,width,gs_memory::QUERY);
}
fn begin(b: gs_memory::Broker&, metadata: gs_memory::Handle, owner: gs_memory::Handle) -> i32 {
    if state.busy || gs_memory::connection_index(b,owner) < 0 { return gs_memory::MISUSE; }
    var status = initialize(fields,field_receipts,b,metadata,200101,64);
    if status == 0 { status = initialize(columns,column_receipts,b,metadata,200102,gs_arrow::COLUMN_BYTES); }
    if status == 0 { status = initialize(raw,raw_receipts,b,metadata,200103,gs_arrow_native::RAW_COLUMN_BYTES); }
    if status == 0 { status = initialize(cells,cell_receipts,b,metadata,200104,64); }
    if status == 0 { status = initialize(data,data_receipts,b,metadata,200105,1); }
    if status == 0 { status = initialize(values,value_receipts,b,metadata,200106,96); }
    if status == 0 { status = initialize(payload,payload_receipts,b,metadata,200107,1); }
    if status != 0 { return status; }
    state.owner = owner; state.busy = true; return 0;
}
fn retain(primary: i32, secondary: i32) -> i32 { return if primary != 0 { primary } else { secondary }; }
fn finish(b: gs_memory::Broker&) -> i32 {
    if !state.busy { return 0; }
    // Drop borrowed views before the arrays to which they point.
    var status = gs_vector_pool::release(vector(raw,state.owner,state.raw),b);
    status = retain(status,gs_vector_pool::release(vector(values,state.owner,state.values),b));
    status = retain(status,gs_vector_pool::release(vector(fields,state.owner,state.fields),b));
    status = retain(status,gs_vector_pool::release(vector(columns,state.owner,state.columns),b));
    status = retain(status,gs_vector_pool::release(vector(cells,state.owner,state.cells),b));
    status = retain(status,gs_vector_pool::release(vector(payload,state.owner,state.payload),b));
    status = retain(status,gs_vector_pool::release(vector(data,state.owner,state.data),b));
    if status == 0 { state.owner = gs_memory::Handle {}; state.busy = false; }
    return status;
}
fn retire_one<T>(pool: gs_vector_pool::Pool<T>&, receipts: gs_vector_pool::Receipts&, b: gs_memory::Broker&) -> i32 {
    if pool.registry.identity == 0 || pool.registry.closed { return 0; }
    return gs_vector_pool::retire(pool.registry,receipts,b);
}
// Logical retirement only. Physical receipts remain until goose_exit destroys
// the global owning roots, just like engine_runtime's other typed caches.
fn retire(b: gs_memory::Broker&) -> i32 {
    let released = finish(b); if released != 0 { return released; }
    var status = retire_one(raw,raw_receipts,b);
    status = retain(status,retire_one(values,value_receipts,b));
    status = retain(status,retire_one(fields,field_receipts,b));
    status = retain(status,retire_one(columns,column_receipts,b));
    status = retain(status,retire_one(cells,cell_receipts,b));
    status = retain(status,retire_one(payload,payload_receipts,b));
    status = retain(status,retire_one(data,data_receipts,b));
    return status;
}
