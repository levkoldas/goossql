import os;
import goossql from "../../src";
import goossql.integrity_backup;
import goossql.budget_io;
import integrity_fixture from "../fixtures";

fn verify(pager: gs_pager::Store&, broker: gs_memory::Broker&, adapter: gs_budget_io::Adapter&, file: u64,
    manifest: const gs_backup::Manifest&, cache_identity: u64, programs: gs_schema_program::Pool&,
    accounting: gs_schema_program::Accounting&, external: gs_query_sort::Workspace) -> gs_integrity::Result {
    var physical_lease = gs_host::Lease {}; var logical_lease = gs_host::Lease {};
    assert(gs_host::admit(broker,external.owner,gs_memory::METADATA,4194304,physical_lease).status == 0);
    assert(gs_host::admit(broker,external.owner,gs_memory::METADATA,4194304,logical_lease).status == 0);
    var result = gs_integrity::Result {};
    {
        var page: u8[4096] = [0;4096]; var other: u8[4096] = [0;4096]; var previous: u8[2048] = [0;2048];
        var stack: gs_integrity::Frame[64] = [gs_integrity::Frame {};64]; var marks: u8[512] = [0;512];
        var entries: gs_catalog::Entry[8] = [gs_catalog::Entry {};8]; var catalog_bytes: u8[8192] = [0;8192];
        var cache = gs_catalog::Cache { entries: entries, bytes: catalog_bytes };
        var physical = gs_integrity::Scratch { page: page, other: other, previous: previous, stack: stack,
            ownership: gs_integrity_ownership::State { bitmap: marks } };
        var bindings: gs_schema_compile::Binding[8] = [gs_schema_compile::Binding {};8];
        var columns: gs_integrity_logical::Column[8] = [gs_integrity_logical::Column {};8]; var ordinals: i64[8] = [0;8];
        var targets: gs_generated_row::Target[8] = [gs_generated_row::Target {};8]; var mapping: i64[8] = [0;8];
        var nodes: gs_generated_row::Node[8] = [gs_generated_row::Node {};8]; var order: i64[8] = [0;8];
        var defined: bool[64] = [false;64]; var cell: u8[2048] = [0;2048]; var found: u8[2048] = [0;2048];
        var row_bytes: u8[4096] = [0;4096]; var arena: u8[8192] = [0;8192]; var key: u8[1024] = [0;1024];
        var previous_key: u8[1024] = [0;1024]; var key_decode: u8[1024] = [0;1024]; var include_bytes: u8[2000] = [0;2000];
        var scratch = gs_integrity_logical::Scratch { bindings: bindings, columns: columns, ordinals: ordinals, targets: targets,
            mapping: mapping, nodes: nodes, order: order, defined: defined, cell: cell, found: found, row_bytes: row_bytes,
            arena: arena, key: key, previous_key: previous_key, key_decode: key_decode, include_bytes: include_bytes };
        var defaults: gs_value::Value[8] = [gs_value::Value {};8]; var row: gs_value::Value[8] = [gs_value::Value {};8];
        var registers: gs_value::Value[64] = [gs_value::Value {};64]; var terms: gs_key::Term[32] = [gs_key::Term { value: gs_value::Value {} };32];
        var included: gs_value::Value[8] = [gs_value::Value {};8]; let json: gs_json::Budget? = null;
        var comparison = gs_integrity_logical::Comparison {}; var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        var polling = gs_polling::Native {}; var attachment = gs_integrity_backup::Attachment {};
        result = gs_integrity_backup::verify(pager,broker,external.owner,adapter,file,manifest,
            gs_integrity_backup::Options { cache_identity: cache_identity, key0: 13, key1: 31 },attachment,polling,adapter.budget,
            physical_lease,logical_lease,cache,physical,scratch,defaults,row,registers,terms,included,programs,accounting,json,
            external,comparison,meter,context,gs_work::uninterrupted);
        assert(attachment.db < 0 && result.cleanup_status == 0);
        assert(comparison.input.runtime == 0 && comparison.sorted.runtime == 0);
    }
    assert(gs_host::release(broker,logical_lease) == 0 && gs_host::release(broker,physical_lease) == 0);
    return result;
}
fn main() {
    let arguments = args(); assert(arguments.len == 2);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,3801,0) == 0);
    var native_owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var source_receipts = gs_pager::Receipts {}; var checker_receipts = gs_pager::Receipts {};
    var program_accounting = gs_schema_program::Accounting {}; var temporary_accounting = gs_temporary::RunAccounting {};
    var workspace_lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,8192,workspace_lease).status == 0);
    {
        var tracker = gs_native_budget::Tracker {}; var error = gs_native::Error {};
        assert(gs_native::init(error) == 0 && gs_native_budget::attach(broker,tracker,native_owner).status == 0);
        var directory: u64 = 0; assert(gs_native_budget::open_directory(broker,tracker,arguments[1],directory).status == 0);
        var io = gs_native::IOBudget {}; var adapter = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: io };
        var source = gs_pager::Store {}; var checker = gs_pager::Store {};
        var programs = gs_schema_program::Pool {}; assert(gs_schema_program::init(programs,program_accounting,broker,owner,3802) == 0);
        var slab = gs_slab::Pool {}; assert(gs_slab::init(slab,broker,3803) == 0);
        var rows = gs_query_rows::Pool {}; var sorter = gs_query_sort::Cursor {}; var temporary_pool = gs_temporary::RunPool {};
        assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,broker,owner,3804) == 0);
        var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,broker,owner); assert(temporary_lease.status == 0);
        let run: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
        var quota = gs_temporary::Quota {}; assert(gs_temporary::init_quota(broker,owner,quota,3805,0) == 0);
        let external = gs_query_sort::Workspace { slab: slab, tracker: tracker, run: run, quota: quota, rows: rows, sorter: sorter,
            io: io, owner: owner, runtime: 3806, invocation: 1, options: gs_query_sort::Options { memory_bytes: 262144, hard_row_bytes: 4096 } };
        let image = gs_integrity_fixture::create(source,broker,owner,160);
        let state = gs_pager::state(source,broker,image.db); assert(state.status == 0);
        var name: u8[41] = [0;41]; var length: i64 = 0;
        var file = adapter.temp_create(directory,name,length); assert(file.status == 0 && length == 41);
        assert(gs_native::lock_exclusive(file.handle,error) == 0);
        var page: u8[4096] = [0;4096];
        let backup_identity = gs_format::Identity { uuid: [62;16] }; let contract = gs_format::production_contract();
        for id in state.state.page_count {
            assert(gs_pager::read(source,broker,image.db,id,page) == 0);
            if id == 0 { assert(gs_format::encode_identity(page,backup_identity,contract) == 0); }
            let written = adapter.write(file.handle,page,id * 4096); assert(written.status == 0 && written.bytes == 4096);
        }
        assert(adapter.sync_file(file.handle,error) == 0);
        let manifest = gs_backup::Manifest { source_uuid: [61;16], backup_uuid: backup_identity.uuid,
            source_sequence: state.state.sequence, registry: contract.digest, file_bytes: state.state.page_count * 4096 };
        let clean = verify(checker,broker,adapter,file.handle,manifest,3810,programs,program_accounting,external);
        assert(clean.status == 0 && clean.rows_checked == 160 && clean.index_entries == 80);
        var wrong = manifest; wrong.source_sequence += 1;
        assert(verify(checker,broker,adapter,file.handle,wrong,3811,programs,program_accounting,external).status == gs_page::CORRUPT);
        let catalog = gs_catalog::tree(source,broker,image.db); assert(catalog.status == 0);
        let first_catalog = gs_btree::edge(source,broker,catalog.tree,false); assert(first_catalog.status == 0);
        let leaf = first_catalog.cursor.leaf;
        assert(gs_pager::read(source,broker,image.db,leaf,page) == 0);
        let slot = gs_tree_page::slot_at(page,first_catalog.cursor.position);
        assert(slot.status == 0);
        let header = gs_btree::probe_header(catalog.tree);
        let cell = gs_tree_page::decode_cell(page[slot.offset..slot.offset + slot.length],header);
        assert(cell.status == 0 && cell.numeric_key == 16 && cell.logical_length == cell.payload_length);
        let start = slot.offset + cell.payload_offset;
        let record = gs_catalog::decode(page[start..start + cell.payload_length]); assert(record.status == 0);
        let sql = gs_catalog::field(record,4);
        assert(sql.offset >= 0 && page[start + sql.offset] == 'C');
        page[start + sql.offset] = '$'; gs_page::seal_page(page);
        let changed = adapter.write(file.handle,page,leaf * 4096); assert(changed.status == 0 && changed.bytes == 4096);
        let invalid = verify(checker,broker,adapter,file.handle,manifest,3813,programs,program_accounting,external);
        assert(invalid.status == gs_page::CORRUPT && invalid.finding.code == gs_integrity::CATALOG &&
            invalid.finding.object_id == 16 && invalid.rows_checked == 0);
        assert(gs_pager::read(source,broker,image.db,leaf,page) == 0);
        let restored = adapter.write(file.handle,page,leaf * 4096); assert(restored.status == 0 && restored.bytes == 4096);
        let first = gs_btree::edge(source,broker,image.index,false); assert(first.status == 0);
        assert(gs_pager::read(source,broker,image.db,first.cursor.leaf,page) == 0);
        let first_cell = gs_tree_page::slot_at(page,0); gs_page::write_u64(page,first_cell.offset + 4,9999); gs_page::seal_page(page);
        let damaged = adapter.write(file.handle,page,first.cursor.leaf * 4096); assert(damaged.status == 0 && damaged.bytes == 4096);
        let rejected = verify(checker,broker,adapter,file.handle,manifest,3812,programs,program_accounting,external);
        assert(rejected.status == gs_page::CORRUPT && rejected.finding.code == gs_integrity::INDEX);
        var info = gs_native::FileInfo {}; assert(adapter.file_info(file.handle,info,error) == 0 && info.size == manifest.file_bytes);
        assert(gs_native::unlock(file.handle,error) == 0 && adapter.close(file.handle,error) == 0);
        assert(adapter.unlink(directory,name,error) == 0 && adapter.sync_directory(directory,error) == 0);
        assert(!run.active && quota.used == 0 && gs_temporary::release_run(temporary_pool,broker,temporary_lease.handle) == 0);
        assert(gs_temporary::close_quota(broker,owner,quota) == 0 && gs_temporary::retire_pool(temporary_pool,temporary_accounting,broker) == 0);
        assert(gs_schema_program::retire(programs,program_accounting,broker) == 0);
        assert(gs_pager::retire(source,broker,source_receipts) == 0 && gs_pager::retire(checker,broker,checker_receipts) == 0);
        assert(adapter.close(directory,error) == 0 && gs_native_budget::shutdown(broker,tracker).status == 0);
    }
    assert(gs_host::release(broker,workspace_lease) == 0);
    assert(gs_pager::finish_after_scope(source_receipts,broker) == 0 && gs_pager::finish_after_scope(checker_receipts,broker) == 0);
    assert(gs_schema_program::finish_after_scope(program_accounting,broker) == 0 && gs_temporary::finish_pool_after_scope(temporary_accounting,broker) == 0);
    assert(gs_memory::runtime_live(broker) == 0 && broker.pending == 0);
    assert(gs_memory::close(broker,owner) == 0 && gs_memory::close(broker,native_owner) == 0);
    print("backup private-image checker validates real native pages, VM index equivalence and borrowed-fd ownership");
}
