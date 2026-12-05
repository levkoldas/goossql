import goossql from "../../src";
import goossql.pager;

fn main() {
    var broker = gs_memory::Broker {};
    assert(gs_memory::init(broker,1,1048576) == 0);
    let private_limit: u64 = 327680;
    let dirty_limit: u64 = 589824;
    let owner = gs_memory::open(broker,gs_memory::Limits { total: 1048576, private_db: private_limit, dirty: dirty_limit });
    assert(owner.status == 0);
    var store = gs_pager::Store {};
    let identity = gs_format::Identity { uuid: [1;16] };
    let contract = gs_format::Contract { digest: [1;16] };
    let database = gs_pager::create(store,broker,owner.handle,identity,contract,private_limit,dirty_limit);
    assert(database.status == 0);
    let db = database.index;
    assert(gs_pager::begin(store,broker,db) == 0 && gs_pager::begin_statement(store,broker,db) == 0);
    var bytes: u8[4096] = [0;4096];
    for i in 64 {
        let allocated = gs_pager::allocate(store,broker,db);
        assert(allocated.status == 0 && allocated.page_id == 3 + i as u64);
        bytes[4095] = (i + 1) as u8;
        let header = gs_page::Header { page_id: allocated.page_id, type_id: gs_page::LEAF, owner_id: 20,
            flags: gs_page::TREE_TABLE, lower: 64, upper: 4096 };
        assert(gs_page::encode_common_header(bytes,header) == 0);
        assert(gs_pager::write(store,broker,db,allocated.page_id,bytes) == 0);
    }
    assert(gs_pager::commit_statement(store,broker,db) == 0);
    let status = gs_pager::commit(store,broker,db);
    let usage = gs_pager::stats(store,db);
    print("commit=",status," private_retained=",usage.memory_retained," dirty_retained=",usage.dirty_retained);
    assert(status == 0 && usage.memory_retained <= private_limit && usage.dirty_live == 0);
    let state = gs_pager::state(store,broker,db);
    assert(state.status == 0 && state.state.page_count == 67 && state.state.sequence == 1);
    for i in 64 {
        let id = 3 + i as u64;
        assert(gs_pager::read(store,broker,db,id,bytes) == 0 && bytes[4095] == (i + 1) as u8);
        assert(gs_page::validate_common_page(bytes,id,1).status == 0);
    }
    // Adjacent slots in the native compiler's grow-only frame array must
    // fit the broker's per-frame retained charge, including their metadata.
    let first = gs_bytes::address_raw(store.frames[0].bytes[0]);
    let second = gs_bytes::address_raw(store.frames[1].bytes[0]);
    assert(second >= first + 4096 && second - first <= gs_pager::FRAME_CHARGE);
}
