import testfs from "../../validation/model";
import os;
import goossql from "../../src";
import goossql.compaction;
import goossql.budget_io;
import compaction_fixture from "../fixtures";
import compaction_fixture.compaction_fixture;

fn main() {
    let arguments = args(); assert(arguments.len == 2);
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9001,0) == 0);
    var native_owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var receipts = gs_pager::Receipts {}; var accounting = gs_backup::Accounting {}; var workspace = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,4194304,workspace).status == 0);
    {
        var pager = gs_pager::Store {}; let input = gs_compaction_fixture::create(pager,broker,owner,160);
        let state = gs_pager::state(pager,broker,input.db).state;
        var tracker = gs_native_budget::Tracker {}; var error = gs_native::Error {};
        assert(gs_native::init(error) == 0 && gs_native_budget::attach(broker,tracker,native_owner).status == 0);
        var directory: u64 = 0; assert(gs_native_budget::open_directory(broker,tracker,arguments[1],directory).status == 0);
        var adapter = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: gs_compaction_fixture::full_io };
        var input_name: u8[41] = [0;41]; var input_length: i64 = 0; var source_file = adapter.temp_create(directory,input_name,input_length);
        var output_name: u8[41] = [0;41]; var output_length: i64 = 0; var output_file = adapter.temp_create(directory,output_name,output_length);
        assert(source_file.status == 0 && output_file.status == 0 && source_file.handle != output_file.handle);
        assert(gs_native::lock_exclusive(source_file.handle,error) == 0 && gs_native::lock_exclusive(output_file.handle,error) == 0);
        var page: u8[4096] = [0;4096];
        for id in state.page_count { assert(gs_pager::read(pager,broker,input.db,id,page) == 0);
            let written = adapter.write(source_file.handle,page,id * 4096); assert(written.status == 0 && written.bytes == 4096); }
        assert(adapter.sync_file(source_file.handle,error) == 0);
        var source = gs_backup::Source { connection_id: 1, directory: directory, file: source_file.handle, name: input_name[..input_length],
            uuid: [61;16], sequence: state.sequence, bytes: state.page_count * 4096, contract: gs_format::production_contract(), locks_held: true,
            work: gs_work::Meter { remaining: 1000000000 } };
        var pool = gs_backup::Pool {}; assert(gs_backup::init(pool,accounting,broker,owner,9002) == 0);
        var capabilities = gs_native::Capabilities {}; assert(gs_native::capabilities(capabilities,error) == 0);
        var started = gs_compaction::begin(pool,accounting,broker,owner,adapter,source,gs_backup::Destination { directory: directory, name: "compacted" });
        if capabilities.qualified_durable == 0 {
            assert(started.status == 1002 && started.native_status == gs_native::UNSUPPORTED && source.active_job == 0);
        } else {
            assert(started.status == 0 && source.active_job != 0);
            var h = started.handle;
            let cancelled = gs_compaction::cancel(pool,broker,adapter,source,h);
            assert(cancelled.status == 0 && source.active_job == 0);
            assert(adapter.unlink(directory,"compacted.gslock",error) == 0);
        }
        var catalog_page: u8[4096] = [0;4096]; var tree_page: u8[4096] = [0;4096]; var cell: u8[2048] = [0;2048]; var record: u8[16384] = [0;16384];
        var roots: gs_compaction::Root[8] = [gs_compaction::Root {};8]; var output_page: u8[4096] = [0;4096]; var io: u8[4096] = [0;4096];
        var previous: u8[2048] = [0;2048]; var separator: u8[1032] = [0;1032]; var entry: u8[1044] = [0;1044];
        let scratch = gs_compaction::Scratch { catalog_page: catalog_page, tree_page: tree_page, cell: cell, record: record, roots: roots,
            writer: gs_private_image::Scratch { page: output_page, io: io, previous: previous, separator: separator, entry: entry } };
        assert(gs_compaction::requirements(scratch) <= workspace.capacity && gs_compaction::valid_scratch(scratch));
        let built = gs_compaction::construct(adapter,source,output_file.handle,[62;16],16777216,scratch);
        assert(built.status == 0 && built.source_hash == built.image_hash && built.rows == 160 && built.entries == 80 && built.bytes < source.bytes);
        let manifest = gs_backup::Manifest { source_uuid: source.uuid, backup_uuid: [62;16], source_sequence: source.sequence,
            registry: source.contract.digest, file_bytes: built.bytes };
        let calls_before_full = adapter.budget.calls_left;
        var full = gs_compaction_fixture::Full {}; assert(gs_compaction_fixture::native_full(adapter,output_file.handle,manifest,source.work,full) == 0);
        assert(full.rows == 160 && full.entries == 80);
        assert(adapter.budget.calls_left == gs_compaction_fixture::full_io.calls_left &&
            adapter.budget.calls_left < calls_before_full && !adapter.budget.mask_cancellation);
        // A real logical corruption in an otherwise valid source must survive
        // raw compaction and be caught by FULL, never repaired by recomputation.
        let first = gs_btree::edge(pager,broker,input.index,false); assert(first.status == 0);
        assert(gs_pager::read(pager,broker,input.db,first.cursor.leaf,page) == 0);
        let slot = gs_tree_page::slot_at(page,0); gs_page::write_u64(page,slot.offset + 4,9999); assert(gs_page::seal_page(page) == 0);
        let damaged = adapter.write(source_file.handle,page,first.cursor.leaf * 4096); assert(damaged.status == 0 && damaged.bytes == 4096);
        // Rebuilding uses a fresh private fd; failed output is never published.
        var bad_name: u8[41] = [0;41]; var bad_length: i64 = 0; var bad_file = adapter.temp_create(directory,bad_name,bad_length); assert(bad_file.status == 0);
        let bad = gs_compaction::construct(adapter,source,bad_file.handle,[63;16],16777216,scratch); assert(bad.status == 0 && bad.source_hash == bad.image_hash);
        var bad_manifest = manifest; bad_manifest.backup_uuid = [63;16]; bad_manifest.file_bytes = bad.bytes;
        let calls_before_rejected = adapter.budget.calls_left;
        var rejected = gs_compaction_fixture::Full {}; assert(gs_compaction_fixture::native_full(adapter,bad_file.handle,bad_manifest,source.work,rejected) == gs_page::CORRUPT);
        assert(rejected.code == gs_integrity::INDEX);
        assert(adapter.budget.calls_left == gs_compaction_fixture::full_io.calls_left &&
            adapter.budget.calls_left < calls_before_rejected && !adapter.budget.mask_cancellation);
        assert(adapter.close(bad_file.handle,error) == 0 && adapter.unlink(directory,bad_name,error) == 0);
        assert(gs_native::unlock(source_file.handle,error) == 0 && gs_native::unlock(output_file.handle,error) == 0);
        assert(adapter.close(source_file.handle,error) == 0 && adapter.close(output_file.handle,error) == 0);
        assert(adapter.unlink(directory,input_name,error) == 0 && adapter.unlink(directory,output_name,error) == 0 && adapter.sync_directory(directory,error) == 0);
        assert(gs_backup::retire(pool,accounting,broker) == 0 && gs_pager::retire(pager,broker,receipts) == 0);
        gs_compaction_fixture::close_full();
        assert(adapter.close(directory,error) == 0 && gs_native_budget::shutdown(broker,tracker).status == 0);
    }
    assert(gs_host::release(broker,workspace) == 0 && gs_pager::finish_after_scope(receipts,broker) == 0 && gs_backup::finish_after_scope(accounting,broker) == 0);
    assert(gs_memory::runtime_live(broker) == 0 && broker.pending == 0 && gs_memory::close(broker,owner) == 0 && gs_memory::close(broker,native_owner) == 0);
    print("native unpublished compaction: actual overflow/row/layout/index equivalence, FULL rejection, qualification0");
}
