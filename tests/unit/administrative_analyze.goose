import goossql from "../../src";
import goossql.analyze;
import analyze_fixture from "../fixtures";

struct Interrupted { calls: i64 = 0 }
fn stop(context: Interrupted&) -> i32 { context.calls += 1; return gs_work::CANCELLED; }
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9941,0) == 0);
    let opened = gs_memory::open(broker,gs_memory::Limits { metadata: 16777216 }); assert(opened.status == 0); let owner = opened.handle;
    var metadata_lease = gs_host::Lease {}; var query_lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,4194304,metadata_lease).status == 0);
    assert(gs_host::admit(broker,owner,gs_memory::QUERY,2097152,query_lease).status == 0);
    var pager_receipts = gs_pager::Receipts {}; var program_accounting = gs_schema_program::Accounting {};
    {
        var pager = gs_pager::Store {}; var programs = gs_schema_program::Pool {};
        assert(gs_schema_program::init(programs,program_accounting,broker,owner,9942) == 0);
        var sample = gs_slab::Pool {}; var destination = gs_slab::Pool {};
        assert(gs_slab::init(sample,broker,9943) == 0 && gs_slab::init(destination,broker,9944) == 0);
        let db = gs_analyze_fixture::create(pager,broker,owner,80);
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        var entries: gs_catalog::Entry[16] = [gs_catalog::Entry {};16]; var bytes: u8[131072] = [0;131072];
        var cache = gs_catalog::Cache { entries: entries, bytes: bytes }; var session = gs_catalog::Session {};
        assert(gs_catalog::open(pager,broker,db,session,cache,context,gs_analyze_fixture::verify_schema) == 0);
        let epoch = session.schema_epoch; let schema = gs_catalog::view(cache);
        var targets: u64[4] = [0;4]; let names = gs_catalog::Name { bytes: "t" };
        let sized_targets = gs_analyze::targets(schema,names,false,targets[..0],meter,context,gs_work::uninterrupted);
        assert(sized_targets.status == gs_catalog::LIMIT && sized_targets.required == 1);
        assert(gs_analyze::targets(schema,names,true,targets,meter,context,gs_work::uninterrupted).object == 16 && targets[0] == 16);
        var cancelled_meter = gs_work::unlimited(); var interrupted = Interrupted {};
        assert(gs_analyze::targets(schema,names,false,targets,cancelled_meter,interrupted,stop).status == gs_work::CANCELLED && interrupted.calls == 1);
        var exhausted = gs_work::Meter { remaining: 0 };
        assert(gs_analyze::targets(schema,names,false,targets,exhausted,context,gs_work::uninterrupted).status == gs_work::LIMIT);
        var bindings: gs_schema_compile::Binding[7] = [gs_schema_compile::Binding {};7]; var defaults: gs_value::Value[7] = [gs_value::Value {};7];
        var columns: gs_table_schema::Column[7] = [gs_table_schema::Column {};7]; var layouts: gs_table_schema::Physical[2] = [gs_table_schema::Physical {};2];
        var ordinals: i64[14] = [0;14]; var virtuals: gs_generated_row::Target[1] = [gs_generated_row::Target {};1]; var order: i64[1] = [0;1];
        var table = gs_table_schema::Descriptor { object: 16, db: db, epoch: epoch, owner: owner,
            tree: gs_btree::Tree {}, storage: gs_table_schema::Storage { bindings: bindings, defaults: defaults, columns: columns,
                layouts: layouts, ordinals: ordinals, targets: virtuals, order: order }, catalog: schema };
        assert(gs_table_schema::populate_metered(schema,table,defaults,columns,pager,broker,metadata_lease,programs,program_accounting,meter,context,gs_work::uninterrupted).status == 0);
        var definitions: gs_statistics::Definition[7] = [gs_statistics::Definition {};7];
        assert(gs_analyze::definitions(table,definitions,meter,context,gs_work::uninterrupted).required == 7);
        let config = gs_statistics::Config { sample_rows: 8, mcv_entries: 2, histogram_entries: 4, seed: 1999, collection_sequence: 27, prefix_capacity: 8 };
        var collector_lease = gs_host::Lease {};
        assert(gs_host::admit(broker,owner,gs_memory::METADATA,gs_statistics::metadata_bytes(7,config),collector_lease).status == 0);
        {
            var collector = gs_statistics::Collector {};
            assert(gs_statistics::open(broker,collector,owner,definitions,config,collector_lease,meter,context,gs_work::uninterrupted) == 0);
            var cell: u8[2048] = [0;2048]; var row_bytes: u8[8192] = [0;8192]; var arena: u8[8192] = [0;8192]; var defined: bool[64] = [false;64];
            var values: gs_value::Value[7] = [gs_value::Value {};7]; var selected: gs_value::Value[7] = [gs_value::Value {};7]; var registers: gs_value::Value[64] = [gs_value::Value {};64];
            var json = gs_json::JsonWorkspace {}; let scratch = gs_analyze::Scratch { cell: cell, row: row_bytes, arena: arena, defined: defined };
            let policy = gs_analyze::Guard { schema_epoch: epoch };
            assert(gs_analyze::validate_operation(pager,db,policy,true) == gs_catalog::MISUSE);
            assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
            assert(gs_analyze::validate_operation(pager,db,gs_analyze::Guard { readonly: true, schema_epoch: epoch },true) == gs_analyze::READONLY);
            assert(gs_analyze::validate_operation(pager,db,gs_analyze::Guard { active_cursors: 1, schema_epoch: epoch },true) == gs_pager::BUSY);
            let scanned = gs_analyze::scan(pager,broker,sample,programs,table,collector,policy,scratch,values,selected,registers,json,query_lease,meter,context,gs_work::uninterrupted);
            assert(scanned.status == 0 && scanned.summary.total_rows == 80 && scanned.summary.sampled_rows == 8 && scanned.summary.sampled_estimates);
            assert(scanned.summary.logical_bytes == 80 * gs_value::row_size(selected).bytes as u64 && scanned.summary.leaf_pages > 1);
            assert(values[5].integer == -80 && values[6].integer == 7 && !values[5].is_null && !values[6].is_null);
            let indexed = gs_analyze::scan_indexes(pager,broker,db,schema,16,collector,policy,query_lease,meter,context,gs_work::uninterrupted);
            assert(indexed.status == 0 && collector.prefix_count == 3);
            var body: u8[65536] = [0;65536]; var record: u8[65536] = [0;65536];
            let persisted = gs_analyze::persist(pager,broker,session,cache,sample,destination,collector,16,policy,body,record,query_lease,meter,context,gs_work::uninterrupted,gs_analyze_fixture::verify,gs_analyze_fixture::verify_schema);
            assert(persisted.status == 0 && persisted.cleanup_status == 0 && persisted.object == 19 && persisted.statistics_generation == 1);
            assert(session.schema_epoch == epoch && session.generation == 0 && session.next_object == 20);
            assert(gs_pager::commit_statement(pager,broker,db) == 0 && gs_pager::commit(pager,broker,db) == 0);
            let persisted_view = gs_catalog::view(cache);
            let stored_bytes = gs_catalog::lookup_id(persisted_view,19); let stored_record = gs_catalog::decode(stored_bytes); assert(stored_record.status == 0);
            let payload = gs_catalog::data(stored_bytes,stored_record,153); let stored = gs_statistics::decode(payload,27,meter,context,gs_work::uninterrupted);
            assert(stored.status == 0 && stored.summary.format_version == 2 && stored.summary.seed == 1999 && !stored.summary.stale);
            let added = gs_statistics::stored_column(stored,7,meter,context,gs_work::uninterrupted);
            assert(added.status == 0 && added.column.minimum.integer == 7 && added.column.maximum.integer == 7 && added.column.estimated_distinct_nonnull == 1.0);
            let virtual_column = gs_statistics::stored_column(stored,6,meter,context,gs_work::uninterrupted);
            assert(virtual_column.status == 0 && virtual_column.column.maximum.integer < 0 && virtual_column.column.distinct_is_sampled);
            let partial = gs_statistics::stored_prefix(stored,17,1,meter,context,gs_work::uninterrupted);
            let leading = gs_statistics::stored_prefix(stored,18,1,meter,context,gs_work::uninterrupted);
            let composite = gs_statistics::stored_prefix(stored,18,2,meter,context,gs_work::uninterrupted);
            assert(partial.status == 0 && partial.prefix.population == 40 && partial.prefix.sampled == 40 && partial.prefix.estimated_distinct == 40.0 && !partial.prefix.distinct_is_sampled);
            assert(leading.status == 0 && leading.prefix.population == 80 && leading.prefix.estimated_distinct == 2.0 && leading.prefix.average_matching_rows == 40.0);
            assert(composite.status == 0 && composite.prefix.estimated_distinct == 80.0 && composite.prefix.average_matching_rows == 1.0);
            var hex: u8[131072] = [0;131072]; let encoded_hex = gs_builtin::hex(gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: payload },hex);
            assert(encoded_hex.status == 0); print("STATISTICS_HEX=",encoded_hex.value.bytes);
            let stored_length = stored_bytes.len; let payload_length = payload.len;
            var original_payload: u8[65536] = [0;65536]; original_payload[..payload_length].move_from(payload);
            var changed: u8[65536] = [0;65536]; var short: u8[8] = [91;8];
            let required = gs_analyze::change_record(stored_bytes,1,short,meter,context,gs_work::uninterrupted);
            assert(required.status == gs_catalog::LIMIT && required.required == stored_bytes.len); for byte in short { assert(byte == 91); }
            assert(gs_analyze::change_record(stored_bytes,gs_statistics::MAX_U64,changed,meter,context,gs_work::uninterrupted).status == 0);
            let changed_record = gs_catalog::decode(changed[..stored_length]); let changed_span = gs_catalog::field(changed_record,153);
            assert(gs_statistics::account_payload_changes(changed[changed_span.offset..changed_span.offset + changed_span.length],9,meter,context,gs_work::uninterrupted) == 0);
            assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
            pager.databases[db].work = meter;
            assert(gs_catalog::replace(pager,broker,session,cache,changed[..stored_length],context,gs_analyze_fixture::verify,gs_analyze_fixture::verify_schema) == 0); meter = pager.databases[db].work;
            assert(gs_pager::commit_statement(pager,broker,db) == 0 && gs_pager::commit(pager,broker,db) == 0);
            let current_view = gs_catalog::view(cache);
            let current = gs_catalog::lookup_id(current_view,19); let current_record = gs_catalog::decode(current);
            let stale = gs_statistics::decode(gs_catalog::data(current,current_record,153),27,meter,context,gs_work::uninterrupted);
            assert(stale.status == 0 && stale.summary.stale && stale.summary.changes_since_analyze == gs_statistics::MAX_U64 && session.schema_epoch == epoch);
            let before = gs_pager::state(pager,broker,db).state.statistics_generation; assert(before == 2);
            assert(gs_pager::begin(pager,broker,db) == 0 && gs_pager::begin_statement(pager,broker,db) == 0);
            let restored_length = gs_analyze::record(19,16,27,original_payload[..payload_length],body,record,meter,context,gs_work::uninterrupted);
            assert(restored_length.status == 0); pager.databases[db].work = meter;
            assert(gs_catalog::replace(pager,broker,session,cache,record[..restored_length.required],context,gs_analyze_fixture::verify,gs_analyze_fixture::verify_schema) == 0); meter = pager.databases[db].work;
            assert(gs_pager::state(pager,broker,db).state.statistics_generation == 3);
            assert(gs_pager::rollback_statement(pager,broker,db) == 0);
            assert(gs_catalog::restore_visibility(pager,broker,session,cache,context,gs_analyze_fixture::verify_schema) == 0);
            assert(gs_pager::state(pager,broker,db).state.statistics_generation == before && session.schema_epoch == epoch);
            assert(gs_pager::rollback(pager,broker,db) == 0);
            assert(gs_statistics::close(broker,sample,collector) == 0);
        }
        assert(gs_host::release(broker,collector_lease) == 0);
        assert(gs_table_schema::release(table,programs,broker) == 0);
        assert(gs_schema_program::retire(programs,program_accounting,broker) == 0);
        assert(gs_pager::close(pager,broker,db) == 0 && gs_pager::retire(pager,broker,pager_receipts) == 0);
    }
    assert(gs_pager::finish_after_scope(pager_receipts,broker) == 0 && gs_schema_program::finish_after_scope(program_accounting,broker) == 0);
    assert(gs_host::release(broker,query_lease) == 0 && gs_host::release(broker,metadata_lease) == 0);
    print("administrative analyze: real overflow rows, layout defaults, virtual VM, partial/composite census, transactional persistence and rollback");
}
