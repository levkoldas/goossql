import binary;
import goossql from "../../src";
import goossql.statistics;

fn setup(b: gs_memory::Broker&, slab: gs_slab::Pool&, destination: gs_slab::Pool&) -> gs_memory::Handle {
    assert(gs_memory::init(b,701,0) == 0);
    let opened = gs_memory::open(b,gs_memory::Limits {}); assert(opened.status == 0);
    assert(gs_slab::init(slab,b,702) == 0); assert(gs_slab::init(destination,b,703) == 0); return opened.handle;
}
fn admit(b: gs_memory::Broker&, owner: gs_memory::Handle, fields: i64, config: gs_statistics::Config) -> gs_host::Lease {
    var lease = gs_host::Lease {};
    assert(gs_host::admit(b,owner,gs_memory::METADATA,gs_statistics::metadata_bytes(fields,config),lease).status == 0); return lease;
}
fn exact_population() {
    var b = gs_memory::Broker {}; var slab = gs_slab::Pool {}; var destination = gs_slab::Pool {}; let owner = setup(b,slab,destination);
    let config = gs_statistics::Config { sample_rows: 16, mcv_entries: 2, histogram_entries: 4, seed: 29, collection_sequence: 17, prefix_capacity: 8 };
    var lease = admit(b,owner,2,config); var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    {
        var collector = gs_statistics::Collector {};
        let definitions = [gs_statistics::Definition { id: 7 },gs_statistics::Definition { id: 9 }];
        assert(gs_statistics::open(b,collector,owner,definitions,config,lease,meter,context,gs_work::uninterrupted) == 0);
        let first: i64[6] = [3,1,3,2,3,0]; let second: i64[6] = [10,10,20,20,20,0];
        for i in first.len {
            let row = [gs_value::Value { is_null: i == 5, integer: first[i] },gs_value::Value { is_null: i == 5, integer: second[i] }];
            assert(gs_statistics::feed(b,slab,collector,row,meter,context,gs_work::uninterrupted) == 0);
        }
        assert(gs_statistics::add_leaf_pages(b,collector,3,meter,context,gs_work::uninterrupted) == 0);
        let summary = gs_statistics::summary(collector);
        assert(summary.status == 0 && summary.total_rows == 6 && summary.sampled_rows == 6 && summary.logical_bytes == 206 && summary.leaf_pages == 3);
        assert(summary.average_width == 206.0 / 6.0 && !summary.sampled_estimates && !summary.stale);
        let column = gs_statistics::column(b,slab,collector,0,meter,context,gs_work::uninterrupted);
        assert(column.status == 0 && column.sample_nulls == 1 && column.sample_distinct_nonnull == 3 && column.sample_singletons_nonnull == 2);
        assert(column.null_fraction == 1.0 / 6.0 && column.estimated_distinct_nonnull == 3.0 && !column.distinct_is_sampled);
        assert(column.minimum.integer == 1 && column.maximum.integer == 3 && column.mcv_count == 2 && column.histogram_count == 2);
        let mcv0 = gs_statistics::entry(b,slab,collector,0,0,false,meter,context,gs_work::uninterrupted);
        let mcv1 = gs_statistics::entry(b,slab,collector,0,1,false,meter,context,gs_work::uninterrupted);
        assert(mcv0.status == 0 && mcv0.value.integer == 3 && mcv0.sample_occurrences == 3);
        assert(mcv1.status == 0 && mcv1.value.integer == 1 && mcv1.sample_occurrences == 1);
        let h0 = gs_statistics::entry(b,slab,collector,0,0,true,meter,context,gs_work::uninterrupted);
        let h1 = gs_statistics::entry(b,slab,collector,0,1,true,meter,context,gs_work::uninterrupted);
        assert(h0.status == 0 && h0.value.integer == 2 && h1.status == 0 && h1.value.integer == 3);
        let keys = [0 as i64,1]; let other = [1 as i64];
        assert(gs_statistics::collect_index(b,slab,collector,30,keys,meter,context,gs_work::uninterrupted) == 0);
        assert(gs_statistics::collect_index(b,slab,collector,20,other,meter,context,gs_work::uninterrupted) == 0);
        let payload = gs_statistics::payload(b,slab,destination,collector,meter,context,gs_work::uninterrupted); assert(payload.status == 0);
        let view = gs_slab::view(destination,b,payload.handle); assert(view.status == 0);
        let stored = gs_statistics::decode(view.bytes,17,meter,context,gs_work::uninterrupted); assert(stored.status == 0);
        assert(stored.summary.seed == 29 && stored.summary.sample_capacity == 16 && stored.summary.collection_sequence == 17);
        assert(stored.summary.logical_bytes == 206 && stored.summary.leaf_pages == 3 && stored.summary.average_width == summary.average_width);
        let reopened = gs_statistics::stored_column(stored,7,meter,context,gs_work::uninterrupted);
        assert(reopened.status == 0 && reopened.column.sample_singletons_nonnull == 2 && reopened.column.estimated_distinct_nonnull == 3.0);
        assert(reopened.column.minimum.integer == 1 && reopened.column.maximum.integer == 3 && reopened.column.histogram_count == 2);
        var estimate_work: u64 = 4096;
        let overlap = gs_statistics::join_overlap(reopened,reopened,6,6,3.0,3.0,estimate_work,meter,context,gs_work::uninterrupted);
        // Key 3 contributes 9 pairs, key 1 contributes 1, and the tail
        // contains one independent distinct value of weight 1. NULL is out.
        assert(overlap.status == 0 && overlap.ready && overlap.selectivity == 11.0 / 36.0);
        var too_little: u64 = 1; let before = meter.remaining;
        let deferred = gs_statistics::join_overlap(reopened,reopened,6,6,3.0,3.0,too_little,meter,context,gs_work::uninterrupted);
        assert(deferred.status == 0 && !deferred.ready && meter.status == 0 && meter.remaining == before - 1 && too_little == 0);
        var interrupted = Interrupt {}; var yield_now = gs_work::unlimited();
        let stopped = gs_statistics::join_overlap(reopened,reopened,6,6,3.0,3.0,estimate_work,yield_now,interrupted,stop);
        assert(stopped.status == gs_work::CANCELLED && !stopped.ready && yield_now.status == gs_work::CANCELLED && interrupted.calls == 1);
        let prefix1 = gs_statistics::stored_prefix(stored,30,1,meter,context,gs_work::uninterrupted);
        let prefix2 = gs_statistics::stored_prefix(stored,30,2,meter,context,gs_work::uninterrupted);
        assert(prefix1.status == 0 && prefix1.prefix.sample_distinct == 4 && prefix1.prefix.sample_singletons == 3 && prefix1.prefix.sample_null_tuples == 1);
        assert(prefix1.prefix.average_matching_rows == 1.5 && !prefix1.prefix.distinct_is_sampled);
        assert(prefix2.status == 0 && prefix2.prefix.sample_distinct == 5 && prefix2.prefix.sample_singletons == 4 && prefix2.prefix.average_matching_rows == 1.2);
        assert(gs_statistics::stored_prefix(stored,30,3,meter,context,gs_work::uninterrupted).status == gs_catalog::NOT_FOUND);
        corruption(view.bytes,meter,context);
        assert(gs_statistics::account_payload_changes(view.bytes,gs_statistics::MAX_U64 - 2,meter,context,gs_work::uninterrupted) == 0);
        assert(gs_statistics::account_payload_changes(view.bytes,9,meter,context,gs_work::uninterrupted) == 0);
        let stale = gs_statistics::decode(view.bytes,17,meter,context,gs_work::uninterrupted);
        assert(stale.status == 0 && stale.summary.stale && stale.summary.changes_since_analyze == gs_statistics::MAX_U64);
        var handle = payload.handle; assert(gs_slab::release(destination,b,handle) == 0);
        assert(gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,lease) == 0);
}
fn corruption(bytes: const u8[:], meter: gs_work::Meter&, context: gs_work::Pure&) {
    var copy: u8[4096] = [0;4096]; assert(bytes.len <= copy.len);
    let directory = gs_value::validate_directory(bytes); assert(directory.status == 0 && directory.fields == 4);
    let metadata = directory.values + gs_page::read_u32(bytes,20) as i64;
    let columns = directory.values + gs_page::read_u32(bytes,16) as i64;
    copy[..bytes.len].move_from(bytes); copy[metadata] ^= 1;
    assert(gs_statistics::decode(copy[..bytes.len],17,meter,context,gs_work::uninterrupted).status != 0);
    copy[..bytes.len].move_from(bytes); gs_page::write_u32(copy,metadata + 8,2);
    assert(gs_statistics::decode(copy[..bytes.len],17,meter,context,gs_work::uninterrupted).status == gs_catalog::FORMAT_UNSUPPORTED);
    copy[..bytes.len].move_from(bytes); gs_page::write_u64(copy,metadata + 16,1);
    assert(gs_statistics::decode(copy[..bytes.len],17,meter,context,gs_work::uninterrupted).status == gs_catalog::CORRUPT);
    copy[..bytes.len].move_from(bytes); gs_page::write_u64(copy,metadata + 64 + 32,99);
    assert(gs_statistics::decode(copy[..bytes.len],17,meter,context,gs_work::uninterrupted).status == gs_catalog::CORRUPT);
    copy[..bytes.len].move_from(bytes); gs_page::write_u32(copy,metadata + 64 + 8,2);
    assert(gs_statistics::decode(copy[..bytes.len],17,meter,context,gs_work::uninterrupted).status == gs_catalog::CORRUPT);
    copy[..bytes.len].move_from(bytes); gs_page::write_u64(copy,columns + 8 + 32,99);
    assert(gs_statistics::decode(copy[..bytes.len],17,meter,context,gs_work::uninterrupted).status == gs_catalog::CORRUPT);
    assert(gs_statistics::decode(bytes[..bytes.len - 1],17,meter,context,gs_work::uninterrupted).status == gs_catalog::CORRUPT);
}
fn expected_reservoir(seed: u64, population: i64, output: u64[:]) {
    var counter: u64 = 0;
    for i in population {
        let ordinal = (i + 1) as u64;
        if i < output.len { output[i] = ordinal; }
        else {
            let limit = gs_statistics::MAX_U64 - gs_statistics::MAX_U64 % ordinal;
            var candidate: u64 = gs_statistics::MAX_U64;
            while candidate >= limit {
                var word: u8[8] = [0;8]; gs_page::write_u64(word,0,counter); counter += 1;
                candidate = gs_siphash::hash(word,seed,0x4753535441543031);
            }
            let slot = candidate % ordinal; if slot < output.len as u64 { output[slot as i64] = ordinal; }
        }
    }
}
fn reservoir() {
    var b = gs_memory::Broker {}; var slab = gs_slab::Pool {}; var destination = gs_slab::Pool {}; let owner = setup(b,slab,destination);
    let config = gs_statistics::Config { sample_rows: 8, seed: 991, prefix_capacity: 2 };
    var lease = admit(b,owner,1,config); var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    {
        var collector = gs_statistics::Collector {}; let definitions = [gs_statistics::Definition { id: 1 }];
        assert(gs_statistics::open(b,collector,owner,definitions,config,lease,meter,context,gs_work::uninterrupted) == 0);
        var retained: u64 = 0; var slots: i64 = 0; var backing: i64 = 0;
        for i in 10000 {
            let row = [gs_value::Value { is_null: false, integer: i + 1 }];
            assert(gs_statistics::feed(b,slab,collector,row,meter,context,gs_work::uninterrupted) == 0);
            if i == 7 { retained = b.retained; slots = slab.slots.len; backing = slab.bytes.len; }
            if i >= 8 { assert(b.retained == retained && slab.slots.len == slots && slab.bytes.len == backing); }
        }
        var expected: u64[8] = [0;8]; var alternate: u64[8] = [0;8];
        expected_reservoir(config.seed,10000,expected); expected_reservoir(config.seed + 1,10000,alternate); var different = false;
        for i in expected.len {
            let ordinal = gs_statistics::sample_ordinal(b,collector,i); assert(ordinal.status == 0 && ordinal.ordinal == expected[i]);
            let value = gs_statistics::sample_value(b,slab,collector,i,0,meter,context,gs_work::uninterrupted);
            assert(value.status == 0 && value.value.integer as u64 == expected[i]); if expected[i] != alternate[i] { different = true; }
        }
        assert(different);
        let column = gs_statistics::column(b,slab,collector,0,meter,context,gs_work::uninterrupted);
        assert(column.status == 0 && column.distinct_is_sampled && column.sample_distinct_nonnull == 8 && column.sample_singletons_nonnull == 8);
        assert(column.estimated_distinct_nonnull > 9999.999 && column.estimated_distinct_nonnull <= 10000.0);
        let keys = [0 as i64]; assert(gs_statistics::collect_index(b,slab,collector,16,keys,meter,context,gs_work::uninterrupted) == 0);
        let encoded = gs_statistics::payload(b,slab,destination,collector,meter,context,gs_work::uninterrupted); assert(encoded.status == 0);
        let bytes = gs_slab::view(destination,b,encoded.handle); let reopened = gs_statistics::decode(bytes.bytes,0,meter,context,gs_work::uninterrupted);
        assert(reopened.status == 0 && reopened.summary.seed == config.seed && reopened.summary.sampled_rows == 8);
        let prefix = gs_statistics::stored_prefix(reopened,16,1,meter,context,gs_work::uninterrupted);
        assert(prefix.status == 0 && prefix.prefix.distinct_is_sampled && prefix.prefix.average_matching_rows < 1.000001);
        var handle = encoded.handle; assert(gs_slab::release(destination,b,handle) == 0); assert(gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,lease) == 0);
}
fn null_and_empty(population: i64) {
    var b = gs_memory::Broker {}; var slab = gs_slab::Pool {}; var destination = gs_slab::Pool {}; let owner = setup(b,slab,destination);
    let config = gs_statistics::Config { sample_rows: 8, prefix_capacity: 2 }; var lease = admit(b,owner,1,config);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    {
        var collector = gs_statistics::Collector {}; let definitions = [gs_statistics::Definition { id: 1 }];
        assert(gs_statistics::open(b,collector,owner,definitions,config,lease,meter,context,gs_work::uninterrupted) == 0);
        for i in population { let row = [gs_value::Value {}]; assert(gs_statistics::feed(b,slab,collector,row,meter,context,gs_work::uninterrupted) == 0); }
        assert(gs_statistics::add_leaf_pages(b,collector,1,meter,context,gs_work::uninterrupted) == 0);
        let column = gs_statistics::column(b,slab,collector,0,meter,context,gs_work::uninterrupted);
        let sampled: u64 = if population < 8 { population as u64 } else { 8 };
        assert(column.status == 0 && column.sample_nulls == sampled && column.sample_distinct_nonnull == 0 && column.sample_singletons_nonnull == 0);
        assert(column.minimum.is_null && column.maximum.is_null && column.mcv_count == 0 && column.histogram_count == 0 && column.estimated_distinct_nonnull == 0.0);
        assert(column.null_fraction == (if population == 0 { 0.0 } else { 1.0 }));
        let keys = [0 as i64]; assert(gs_statistics::collect_index(b,slab,collector,16,keys,meter,context,gs_work::uninterrupted) == 0);
        let encoded = gs_statistics::payload(b,slab,destination,collector,meter,context,gs_work::uninterrupted); assert(encoded.status == 0);
        let bytes = gs_slab::view(destination,b,encoded.handle); let stored = gs_statistics::decode(bytes.bytes,0,meter,context,gs_work::uninterrupted); assert(stored.status == 0);
        let prefix = gs_statistics::stored_prefix(stored,16,1,meter,context,gs_work::uninterrupted);
        assert(prefix.status == 0 && prefix.prefix.sample_distinct == (if population == 0 { 0 as u64 } else { 1 as u64 }));
        assert(prefix.prefix.sample_null_tuples == sampled && prefix.prefix.estimated_distinct == (if population == 0 { 0.0 } else { 1.0 }));
        var handle = encoded.handle; assert(gs_slab::release(destination,b,handle) == 0); assert(gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,lease) == 0);
}
fn typed_variable_replacement() {
    var b = gs_memory::Broker {}; var slab = gs_slab::Pool {}; var destination = gs_slab::Pool {}; let owner = setup(b,slab,destination);
    let decimal = gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: 2 }; let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let config = gs_statistics::Config { sample_rows: 2, mcv_entries: 2, histogram_entries: 2, prefix_capacity: 0, seed: 10 };
    var lease = admit(b,owner,2,config); var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    {
        var collector = gs_statistics::Collector {}; let definitions = [gs_statistics::Definition { id: 1, descriptor: decimal },gs_statistics::Definition { id: 2, descriptor: text }];
        assert(gs_statistics::open(b,collector,owner,definitions,config,lease,meter,context,gs_work::uninterrupted) == 0);
        let first = [gs_value::Value { descriptor: decimal, is_null: false, integer: -999999999999999999 },gs_value::Value { descriptor: text, is_null: false, bytes: "z" }];
        let second = [gs_value::Value { descriptor: decimal, is_null: false, integer: 999999999999999999 },gs_value::Value { descriptor: text, is_null: false, bytes: "A" }];
        assert(gs_statistics::feed(b,slab,collector,first,meter,context,gs_work::uninterrupted) == 0);
        assert(gs_statistics::feed(b,slab,collector,second,meter,context,gs_work::uninterrupted) == 0);
        let dc = gs_statistics::column(b,slab,collector,0,meter,context,gs_work::uninterrupted);
        let tc = gs_statistics::column(b,slab,collector,1,meter,context,gs_work::uninterrupted);
        assert(dc.status == 0 && dc.minimum.integer == -999999999999999999 && dc.maximum.integer == 999999999999999999);
        assert(gs_schema_expression::same(dc.minimum.descriptor,decimal));
        assert(tc.status == 0 && gs_catalog::equal(tc.minimum.bytes,"A") && gs_catalog::equal(tc.maximum.bytes,"z"));
        let encoded = gs_statistics::payload(b,slab,destination,collector,meter,context,gs_work::uninterrupted); assert(encoded.status == 0);
        let view = gs_slab::view(destination,b,encoded.handle); let stored = gs_statistics::decode(view.bytes,0,meter,context,gs_work::uninterrupted);
        let decoded = gs_statistics::stored_column(stored,1,meter,context,gs_work::uninterrupted);
        assert(decoded.status == 0 && decoded.column.maximum.integer == 999999999999999999 && decoded.column.minimum.descriptor.scale == 2);
        var handle = encoded.handle; assert(gs_slab::release(destination,b,handle) == 0); assert(gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,lease) == 0);
    var replacement_lease = admit(b,owner,2,config);
    {
        var collector = gs_statistics::Collector {}; let definitions = [gs_statistics::Definition { id: 1, descriptor: decimal },gs_statistics::Definition { id: 2, descriptor: text }];
        assert(gs_statistics::open(b,collector,owner,definitions,config,replacement_lease,meter,context,gs_work::uninterrupted) == 0);
        var long: u8[1024] = ['x';1024]; let start = slab.bytes.len; let slots = slab.slots.len;
        for i in 5000 {
            let row = [gs_value::Value { descriptor: decimal, is_null: false, integer: i },
                gs_value::Value { descriptor: text, is_null: false, bytes: if i % 2 == 0 { long[..1] } else { long } }];
            assert(gs_statistics::feed(b,slab,collector,row,meter,context,gs_work::uninterrupted) == 0);
        }
        // Two sample slots, two geometric size classes; replacement never keeps
        // appending dead encoded rows, even when payload widths alternate.
        assert(slab.bytes.len - start <= 8192 && slab.slots.len - slots <= 4);
        let summary = gs_statistics::summary(collector); assert(summary.total_rows == 5000 && summary.sampled_rows == 2);
        assert(gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,replacement_lease) == 0);
}
struct Interrupt { calls: i64 = 0 }
fn stop(context: Interrupt&) -> i32 { context.calls += 1; return gs_work::CANCELLED; }
fn failures() {
    var b = gs_memory::Broker {}; var slab = gs_slab::Pool {}; var destination = gs_slab::Pool {}; let owner = setup(b,slab,destination);
    let config = gs_statistics::Config { sample_rows: 2, prefix_capacity: 0 }; var lease = admit(b,owner,1,config);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    {
        var collector = gs_statistics::Collector {}; let definitions = [gs_statistics::Definition { id: 1 }];
        assert(gs_statistics::open(b,collector,owner,definitions,config,lease,meter,context,gs_work::uninterrupted) == 0);
        let invalid = [gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DOUBLE }, is_null: false, real: 1.0 }];
        assert(gs_statistics::feed(b,slab,collector,invalid,meter,context,gs_work::uninterrupted) == gs_value::TYPE);
        assert(gs_statistics::payload(b,slab,destination,collector,meter,context,gs_work::uninterrupted).status == gs_value::TYPE);
        assert(gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,lease) == 0); var other = admit(b,owner,1,config);
    {
        var collector = gs_statistics::Collector {}; let definitions = [gs_statistics::Definition { id: 1 }];
        assert(gs_statistics::open(b,collector,owner,definitions,config,other,meter,context,gs_work::uninterrupted) == 0);
        let row = [gs_value::Value { is_null: false, integer: 1 }];
        assert(gs_statistics::feed(b,slab,collector,row,meter,context,gs_work::uninterrupted) == 0);
        var cancelled = gs_work::unlimited(); var interrupt = Interrupt {};
        assert(gs_statistics::prepare(b,slab,collector,cancelled,interrupt,stop) == gs_work::CANCELLED && interrupt.calls == 1);
        assert(gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,other) == 0);
    assert(gs_statistics::saturating_changes(gs_statistics::MAX_U64 - 1,4) == gs_statistics::MAX_U64);
    assert(gs_statistics::estimate_distinct(4096,4096,4096,1000000000.0) > 999999999.0);
    assert(gs_statistics::estimate_distinct(10,2,0,1000.0) == 2.0);
}
fn finite_double_and_budget() {
    var b = gs_memory::Broker {}; var slab = gs_slab::Pool {}; var destination = gs_slab::Pool {}; let owner = setup(b,slab,destination);
    let descriptor = gs_value::Type { tag: gs_value::DOUBLE };
    let config = gs_statistics::Config { sample_rows: 3, prefix_capacity: 0 };
    var lease = admit(b,owner,1,config); var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    {
        var collector = gs_statistics::Collector {}; let definitions = [gs_statistics::Definition { id: 1, descriptor: descriptor }];
        assert(gs_statistics::open(b,collector,owner,definitions,config,lease,meter,context,gs_work::uninterrupted) == 0);
        let values: f64[3] = [-0.0,0.0,1.0];
        for real in values {
            let row = [gs_value::Value { descriptor: descriptor, is_null: false, real: real }];
            assert(gs_statistics::feed(b,slab,collector,row,meter,context,gs_work::uninterrupted) == 0);
        }
        let column = gs_statistics::column(b,slab,collector,0,meter,context,gs_work::uninterrupted);
        assert(column.status == 0 && column.sample_distinct_nonnull == 2 && column.sample_singletons_nonnull == 1);
        assert(binary::bits_of_f64(column.minimum.real) == 0 && column.maximum.real == 1.0);
        let common = gs_statistics::entry(b,slab,collector,0,0,false,meter,context,gs_work::uninterrupted);
        assert(common.status == 0 && common.value.real == 0.0 && common.sample_occurrences == 2);
        assert(gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,lease) == 0); var infinity_lease = admit(b,owner,1,config);
    {
        var collector = gs_statistics::Collector {}; let definitions = [gs_statistics::Definition { id: 1, descriptor: descriptor }];
        assert(gs_statistics::open(b,collector,owner,definitions,config,infinity_lease,meter,context,gs_work::uninterrupted) == 0);
        let row = [gs_value::Value { descriptor: descriptor, is_null: false, real: binary::f64_of_bits(0x7ff0000000000000) }];
        assert(gs_statistics::feed(b,slab,collector,row,meter,context,gs_work::uninterrupted) == gs_value::RANGE);
        assert(gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,infinity_lease) == 0);
    var small = gs_statistics::Config { sample_rows: 1, mcv_entries: 0, histogram_entries: 0, prefix_capacity: 0 };
    small.analysis_bytes = gs_statistics::metadata_bytes(1,small) + 287; var budget_lease = admit(b,owner,1,small);
    {
        var collector = gs_statistics::Collector {}; let definitions = [gs_statistics::Definition { id: 1 }];
        assert(gs_statistics::open(b,collector,owner,definitions,small,budget_lease,meter,context,gs_work::uninterrupted) == 0);
        let retained = b.retained; let bytes = slab.bytes.len; let slots = slab.slots.len;
        let row = [gs_value::Value { is_null: false, integer: 1 }];
        assert(gs_statistics::feed(b,slab,collector,row,meter,context,gs_work::uninterrupted) == gs_catalog::LIMIT);
        assert(b.retained == retained && slab.bytes.len == bytes && slab.slots.len == slots);
        assert(gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,budget_lease) == 0);
}
fn independent_index_census() {
    var b = gs_memory::Broker {}; var slab = gs_slab::Pool {}; var destination = gs_slab::Pool {}; let owner = setup(b,slab,destination);
    let config = gs_statistics::Config { sample_rows: 2, prefix_capacity: 4 }; var lease = admit(b,owner,1,config);
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    {
        var collector = gs_statistics::Collector {}; let definitions = [gs_statistics::Definition { id: 1 }];
        assert(gs_statistics::open(b,collector,owner,definitions,config,lease,meter,context,gs_work::uninterrupted) == 0);
        for i in 10 { let row = [gs_value::Value { is_null: false, integer: i }]; assert(gs_statistics::feed(b,slab,collector,row,meter,context,gs_work::uninterrupted) == 0); }
        let census = [gs_statistics::PrefixRecord { index: 40, terms: 1, population: 4, sampled: 4, distinct: 2, singletons: 0, leaf_pages: 1, logical_bytes: 72 },
            gs_statistics::PrefixRecord { index: 40, terms: 2, population: 4, sampled: 4, distinct: 3, nulls: 1, singletons: 2, leaf_pages: 1, logical_bytes: 72 }];
        var invalid = census; invalid[1].population = 10;
        assert(gs_statistics::import_index(b,collector,invalid,meter,context,gs_work::uninterrupted) == gs_catalog::MISUSE && collector.prefix_count == 0);
        assert(gs_statistics::import_index(b,collector,census,meter,context,gs_work::uninterrupted) == 0);
        assert(gs_statistics::import_index(b,collector,census,meter,context,gs_work::uninterrupted) == gs_catalog::MISUSE);
        let payload = gs_statistics::payload(b,slab,destination,collector,meter,context,gs_work::uninterrupted); assert(payload.status == 0);
        let view = gs_slab::view(destination,b,payload.handle); let stored = gs_statistics::decode(view.bytes,17,meter,context,gs_work::uninterrupted);
        assert(stored.status == 0 && stored.summary.format_version == 2 && stored.summary.sampled_estimates);
        let first = gs_statistics::stored_prefix(stored,40,1,meter,context,gs_work::uninterrupted);
        let second = gs_statistics::stored_prefix(stored,40,2,meter,context,gs_work::uninterrupted);
        assert(first.status == 0 && first.prefix.population == 4 && first.prefix.sampled == 4 && !first.prefix.distinct_is_sampled);
        assert(first.prefix.estimated_distinct == 2.0 && first.prefix.average_matching_rows == 2.0 && first.prefix.logical_bytes == 72);
        assert(second.status == 0 && second.prefix.estimated_distinct == 3.0 && second.prefix.sample_null_tuples == 1);
        let directory = gs_value::validate_directory(view.bytes); let metadata = directory.values + gs_page::read_u32(view.bytes,20) as i64;
        var copy: u8[4096] = [0;4096]; copy[..view.bytes.len].move_from(view.bytes);
        gs_page::write_u32(copy,metadata + 64 + 12,0);
        assert(gs_statistics::decode(copy[..view.bytes.len],17,meter,context,gs_work::uninterrupted).status == gs_catalog::CORRUPT);
        copy[..view.bytes.len].move_from(view.bytes); gs_page::write_u64(copy,metadata + 64 + gs_statistics::PREFIX_BYTES + 16,10);
        assert(gs_statistics::decode(copy[..view.bytes.len],17,meter,context,gs_work::uninterrupted).status == gs_catalog::CORRUPT);
        var handle = payload.handle; assert(gs_slab::release(destination,b,handle) == 0 && gs_statistics::close(b,slab,collector) == 0);
    }
    assert(gs_host::release(b,lease) == 0);
}
fn main() {
    exact_population(); reservoir(); null_and_empty(0); null_and_empty(1); null_and_empty(20); typed_variable_replacement(); failures(); finite_double_and_budget(); independent_index_census();
}
