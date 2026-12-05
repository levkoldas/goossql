import goossql from "../../src";
import goossql.page_cache;
import goossql.page;
import goossql.memory;
import goossql.work;

struct Source {
    calls: u64 = 0, polls: u64 = 0, cancel_at: u64 = 0,
    mode: i32 = 0, sequence: u64 = 7
}
fn poll(source: Source&) -> i32 {
    source.polls += 1;
    return if source.cancel_at != 0 && source.polls >= source.cancel_at { 1010 } else { 0 };
}
fn load<Poll>(source: Source&, page_id: u64, output: u8[:], meter: gs_work::Meter&) -> gs_page_cache::LoadResult {
    source.calls += 1;
    if !gs_work::spend(meter,source,1,Poll) { return gs_page_cache::LoadResult { status: meter.status }; }
    if source.mode == 1 { return gs_page_cache::LoadResult { status: 1012, bytes: 19 }; }
    for &byte in output { byte = 0; }
    output[4095] = 0xa5;
    let header = if source.mode == 6 || source.mode == 7 {
        gs_page::Header { type_id: gs_page::LEAF, page_id: page_id, sequence: source.sequence,
            owner_id: 16, flags: gs_page::TREE_TABLE, lower: if source.mode == 7 { 68 } else { 64 },
            upper: if source.mode == 7 { 4064 } else { 4096 }, item_count: if source.mode == 7 { 1 } else { 0 } }
    } else if source.mode == 8 {
        gs_page::Header { type_id: gs_page::OVERFLOW, page_id: page_id, sequence: source.sequence,
            owner_id: 16, item_count: 4031, auxiliary_one: 1 }
    } else { gs_page::Header { page_id: if source.mode == 4 { page_id + 1 } else { page_id }, sequence: source.sequence } };
    assert(gs_page::encode_common_header(output,header) == 0);
    if source.mode == 2 { output[4095] ^= 1; }
    if source.mode == 5 {
        assert(gs_page::write_u16(output,6,65) == 0);
        assert(gs_page::seal_page(output) == 0);
    }
    return gs_page_cache::LoadResult { bytes: if source.mode == 3 { 4095 } else { 4096 } };
}
fn fetch(c: gs_page_cache::Cache&, b: const gs_memory::Broker&, source: Source&, page_id: u64, scan: bool) -> gs_page_cache::Result {
    var meter = gs_work::unlimited();
    return gs_page_cache::acquire_metered(gs_page_cache::cache_view(c),b,page_id,7,scan,meter,source,load,poll);
}
struct Reader { page_id: u64 = 0, visits: u64 = 0 }
fn inspect(reader: Reader&, bytes: const u8[:], header: gs_page::Header) -> i32 {
    assert(bytes.len == 4096 && bytes[4095] == 0xa5);
    assert(header.page_id == reader.page_id && header.sequence == 7);
    assert(gs_page::validate_common_page(bytes,reader.page_id,7).status == 0);
    reader.visits += 1;
    return 0;
}
fn inspect_failure(reader: Reader&, bytes: const u8[:], header: gs_page::Header) -> i32 { return 1012; }
fn open(b: gs_memory::Broker&, identity: u64) -> gs_memory::Handle {
    assert(gs_memory::init(b,identity,0) == 0);
    let opened = gs_memory::open(b,gs_memory::Limits {});
    assert(opened.status == 0);
    return opened.handle;
}
fn sparse_and_pin_lifetimes() {
    var b = gs_memory::Broker {}; var owner = open(b,501);
    var c = gs_page_cache::Cache {};
    assert(gs_page_cache::init(c,b,owner,601,2,4,11,22).status == 0);
    var source = Source {};
    let high: u64 = 18446744073709550000;
    var first = fetch(c,b,source,high,false);
    assert(first.status == 0 && !first.hit && source.calls == 1);
    let stale = first.handle;
    var reader = Reader { page_id: high };
    assert(gs_page_cache::with_page(gs_page_cache::cache_view(c),b,first.handle,reader,inspect) == 0 && reader.visits == 1);
    assert(gs_page_cache::with_page(gs_page_cache::cache_view(c),b,first.handle,reader,inspect_failure) == 1012);
    var second = fetch(c,b,source,high,false);
    assert(second.status == 0 && second.hit && source.calls == 1);
    assert(gs_page_cache::close_cache(c,b) == 1007);
    assert(gs_page_cache::invalidate(gs_page_cache::cache_view(c),b,high) == 1007);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,first.handle) == 0);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,first.handle) == 0);
    var duplicate = stale;
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,duplicate) == 1016);
    assert(gs_page_cache::with_page(gs_page_cache::cache_view(c),b,stale,reader,inspect) == 1016);
    assert(gs_page_cache::with_page(gs_page_cache::cache_view(c),b,second.handle,reader,inspect) == 0);
    var other = fetch(c,b,source,2,false);
    assert(other.status == 0);
    let before = source.calls;
    assert(fetch(c,b,source,500000000000,false).status == 1011);
    assert(source.calls == before);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,other.handle) == 0);
    var replacement = fetch(c,b,source,500000000000,false);
    assert(replacement.status == 0 && !replacement.hit);
    // The high page stayed pinned while the other frame was recycled.
    assert(gs_page_cache::with_page(gs_page_cache::cache_view(c),b,second.handle,reader,inspect) == 0);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,replacement.handle) == 0);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,second.handle) == 0);
    assert(gs_page_cache::invalidate(gs_page_cache::cache_view(c),b,high) == 0);
    var reloaded = fetch(c,b,source,high,false);
    assert(reloaded.status == 0 && !reloaded.hit);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,reloaded.handle) == 0);
    assert(c.bytes.len == 8192 && c.frames.len == 2 && c.slots.len == 4 && c.pins.len == 4);
    assert(gs_page_cache::close_cache(c,b) == 0);
    assert(gs_page_cache::close_cache(c,b) == 0);
    assert(gs_page_cache::with_page(gs_page_cache::cache_view(c),b,stale,reader,inspect) == 1016);
    assert(gs_memory::close(b,owner) == 0);
}
fn scan_admission() {
    var b = gs_memory::Broker {}; var owner = open(b,502);
    var c = gs_page_cache::Cache {};
    assert(gs_page_cache::init(c,b,owner,602,4,5,33,44).status == 0);
    var source = Source {};
    for page in 2..5 {
        var result = fetch(c,b,source,page as u64,false);
        assert(result.status == 0);
        assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,result.handle) == 0);
    }
    // Three hot pages survive a scan much larger than the four-frame cache.
    for page in 100..300 {
        var scan = fetch(c,b,source,page as u64,true);
        assert(scan.status == 0 && !scan.hit);
        assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,scan.handle) == 0);
        for hot in 2..5 {
            let before = source.calls;
            var result = fetch(c,b,source,hot as u64,false);
            assert(result.status == 0 && result.hit && source.calls == before);
            assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,result.handle) == 0);
        }
    }
    // A normal hit promotes the scan resident; it is no longer scan fodder.
    var promoted = fetch(c,b,source,299,false);
    assert(promoted.status == 0 && promoted.hit);
    var scan = fetch(c,b,source,400,true);
    assert(scan.status == 0);
    var repeated = fetch(c,b,source,299,true);
    assert(repeated.status == 0 && repeated.hit);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,repeated.handle) == 0);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,promoted.handle) == 0);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,scan.handle) == 0);
    assert(gs_page_cache::close_cache(c,b) == 0);
    assert(gs_memory::close(b,owner) == 0);
}
fn bad_fills_and_limits() {
    var b = gs_memory::Broker {}; var owner = open(b,503);
    var c = gs_page_cache::Cache {};
    assert(gs_page_cache::init(c,b,owner,603,1,2,55,66).status == 0);
    var source = Source {};
    for mode in 1..6 {
        source.mode = mode as i32;
        let before = source.calls;
        let first = fetch(c,b,source,20,false);
        let expected: i32 = if mode == 1 { 1012 } else if mode == 5 { 1014 } else { 1013 };
        assert(first.status == expected && c.control.count == 0 && c.control.pin_count == 0);
        assert(fetch(c,b,source,20,false).status == expected && source.calls == before + 2);
    }
    source.mode = 8; // A valid CRC covers the nonzero final padding byte.
    let before = source.calls;
    assert(fetch(c,b,source,20,false).status == 1013 && c.control.count == 0 && c.control.pin_count == 0);
    assert(fetch(c,b,source,20,false).status == 1013 && source.calls == before + 2);
    source.mode = 0; source.sequence = 8;
    assert(fetch(c,b,source,20,false).status == 1013 && c.control.count == 0);
    source.sequence = 7;
    // Work exhaustion during checksum validation cannot publish the page.
    var meter = gs_work::Meter { remaining: 100 };
    assert(gs_page_cache::acquire_metered(gs_page_cache::cache_view(c),b,20,7,false,meter,source,load,poll).status == 1011);
    assert(c.control.count == 0 && c.control.pin_count == 0);
    source.cancel_at = source.polls + 3;
    meter = gs_work::unlimited();
    assert(gs_page_cache::acquire_metered(gs_page_cache::cache_view(c),b,20,7,false,meter,source,load,poll).status == 1010);
    assert(c.control.count == 0 && c.control.pin_count == 0);
    source.cancel_at = 0;
    var good = fetch(c,b,source,20,false);
    assert(good.status == 0 && !good.hit);
    let calls = source.calls;
    meter = gs_work::unlimited();
    assert(gs_page_cache::acquire_metered(gs_page_cache::cache_view(c),b,20,6,false,meter,source,load,poll).status == 1013);
    assert(source.calls == calls);
    var second = fetch(c,b,source,20,false);
    assert(second.status == 0 && second.hit);
    // Pin-table capacity is a bounded error even when the frame is a hit.
    assert(fetch(c,b,source,20,false).status == 1011);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,second.handle) == 0);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,good.handle) == 0);
    var different = fetch(c,b,source,21,false);
    assert(different.status == 0 && !different.hit);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,different.handle) == 0);
    assert(gs_page_cache::close_cache(c,b) == 0);
    assert(gs_memory::close(b,owner) == 0);
}
fn accounting() {
    var b = gs_memory::Broker {}; var owner = open(b,504);
    let shape = gs_page_cache::capacity(3,6);
    assert(shape.status == 0 && shape.slots == 8 && shape.bytes > 3 * 4096);
    assert(gs_page_cache::capacity(0,1).status == 1016);
    assert(gs_page_cache::capacity(1,0).status == 1016);
    assert(gs_page_cache::capacity(9223372036854775807,1).status == 1011);
    assert(gs_page_cache::capacity(1,9223372036854775807).status == 1011);
    var limits = gs_memory::Limits { clean: shape.bytes - 1 };
    assert(gs_memory::set_limits(b,owner,limits) == 0);
    var denied = gs_page_cache::Cache {};
    let retained = b.retained;
    assert(gs_page_cache::init(denied,b,owner,604,3,6,0,0).status == 1011);
    assert(denied.bytes.len == 0 && denied.frames.len == 0 && denied.slots.len == 0 && denied.pins.len == 0);
    assert(b.retained == retained && b.pending == 0);
    limits.clean = shape.bytes;
    assert(gs_memory::set_limits(b,owner,limits) == 0);
    var c = gs_page_cache::Cache {};
    assert(gs_page_cache::init(c,b,owner,605,3,6,0,0).status == 0);
    assert(b.accounts[owner.index].counters[gs_memory::CLEAN].retained == shape.bytes);
    assert(b.accounts[owner.index].counters[gs_memory::CLEAN].live == shape.bytes);
    var source = Source {};
    let allocated = b.retained;
    for page in 2..400 {
        var result = fetch(c,b,source,page as u64,false);
        assert(result.status == 0);
        assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,result.handle) == 0);
        assert(b.retained == allocated && b.pending == 0);
    }
    assert(gs_page_cache::close_cache(c,b) == 0);
    assert(c.bytes.len == 0 && c.frames.len == 0 && c.slots.len == 0 && c.pins.len == 0);
    assert(b.accounts[owner.index].counters[gs_memory::CLEAN].retained == 0);
    assert(b.accounts[owner.index].counters[gs_memory::CLEAN].live == 0);
    assert(gs_page_cache::close_cache(c,b) == 0);
    // Partial initialization cleans up all admitted capacity on cancellation.
    var cancelled = gs_page_cache::Cache {};
    source.cancel_at = source.polls + 3;
    var meter = gs_work::Meter { remaining: gs_page_cache::MAX, interval: 512 };
    let result = gs_page_cache::init_metered(cancelled,b,owner,606,3,6,0,0,meter,source,poll);
    assert(result.status == 1010 && result.cleanup_status == 0 && meter.remaining == gs_page_cache::MAX - 512);
    assert(b.accounts[owner.index].counters[gs_memory::CLEAN].retained == 0);
    assert(gs_page_cache::close_cache(cancelled,b) == 0);
    assert(gs_memory::close(b,owner) == 0);
}
fn probe_chain_deletion() {
    var b = gs_memory::Broker {}; var owner = open(b,505);
    var c = gs_page_cache::Cache {};
    assert(gs_page_cache::init(c,b,owner,607,4,4,77,88).status == 0);
    // Deliberately create a wrapped collision chain at the final bucket.
    var ids: u64[4] = [0;4]; var count: i64 = 0; var id: u64 = 2;
    while count < 4 {
        if gs_page_cache::home(gs_page_cache::cache_view(c),id) == 7 { ids[count] = id; count += 1; }
        id += 1;
    }
    var source = Source {};
    for page in ids {
        var result = fetch(c,b,source,page,false);
        assert(result.status == 0);
        assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,result.handle) == 0);
    }
    // Interrupt inside deletion, not merely the lookup. Mandatory backshift
    // cleanup still repairs the chain before reporting the original error.
    for interruption in 2 {
        // Reinsertion changes chain order. Use its current head so lookup
        // consumes one unit and the injected failure still occurs in erase.
        let target = c.slots[7].page_id;
        var meter = gs_work::Meter { remaining: if interruption == 0 { 1 } else { gs_page_cache::MAX }, interval: 1 };
        source.cancel_at = if interruption == 1 { source.polls + 2 } else { 0 };
        let status = gs_page_cache::invalidate_metered(gs_page_cache::cache_view(c),b,target,meter,source,poll);
        assert(status == (if interruption == 0 { 1011 } else { 1010 }));
        assert(c.control.count == 3);
        source.cancel_at = 0;
        for live in ids {
            if live == target { continue; }
            var result = fetch(c,b,source,live,false);
            assert(result.status == 0 && result.hit);
            assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,result.handle) == 0);
        }
        var restored = fetch(c,b,source,target,false);
        assert(restored.status == 0 && !restored.hit);
        assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,restored.handle) == 0);
    }
    // Remove each position and verify all surviving probe chains remain live.
    for removed in 4 {
        assert(gs_page_cache::invalidate(gs_page_cache::cache_view(c),b,ids[removed]) == 0);
        for live in removed + 1..4 {
            let calls = source.calls;
            var result = fetch(c,b,source,ids[live],false);
            assert(result.status == 0 && result.hit && source.calls == calls);
            assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,result.handle) == 0);
        }
    }
    assert(c.control.count == 0);
    assert(gs_page_cache::close_cache(c,b) == 0);
    assert(gs_memory::close(b,owner) == 0);
}
fn exhaustion_boundaries() {
    var b = gs_memory::Broker {}; var owner = open(b,506);
    var c = gs_page_cache::Cache {};
    assert(gs_page_cache::init(c,b,owner,608,1,1,99,100).status == 0);
    var source = Source {};
    var first = fetch(c,b,source,2,false);
    assert(first.status == 0);
    let stale = first.handle;
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,first.handle) == 0);
    var second = fetch(c,b,source,3,false);
    assert(second.status == 0);
    var old = stale;
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,old) == 1016);
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,second.handle) == 0);
    // White-box boundary injection avoids 2^64 operations; subsequent behavior
    // is tested only through the consumer API.
    c.frames[0].generation = gs_page_cache::MAX;
    assert(fetch(c,b,source,4,false).status == 1011);
    var last = fetch(c,b,source,3,false);
    assert(last.status == 0 && last.hit);
    c.frames[0].pins = gs_page_cache::MAX;
    assert(fetch(c,b,source,3,false).status == 1011);
    c.frames[0].pins = 1;
    c.pins[last.handle.index].generation = gs_page_cache::MAX;
    last.handle.generation = gs_page_cache::MAX;
    assert(gs_page_cache::release(gs_page_cache::cache_view(c),b,last.handle) == 0);
    assert(fetch(c,b,source,3,false).status == 1011);
    assert(gs_page_cache::close_cache(c,b) == 0);
    assert(gs_memory::close(b,owner) == 0);
}
root struct CacheCollection {
    storage: gs_page_cache::Storage[>..] = [],
    index: gs_page_cache::Storage&[>..] = []
}
fn fetch_view(c: gs_page_cache::View, b: const gs_memory::Broker&, source: Source&,
    page_id: u64, scan: bool) -> gs_page_cache::Result {
    var meter = gs_work::unlimited();
    return gs_page_cache::acquire_metered(c,b,page_id,7,scan,meter,source,load,poll);
}
fn limited_storage_ownership() {
    var b = gs_memory::Broker {}; var owner = open(b,507);
    let shape = gs_page_cache::capacity(2,4); assert(shape.status == 0);
    var control = gs_page_cache::Control {};
    var limits = gs_memory::Limits { clean: shape.bytes - 1 };
    assert(gs_memory::set_limits(b,owner,limits) == 0);
    let before = b.retained;
    assert(gs_page_cache::admit(control,b,owner,609,2,4,11,22).status == 1011);
    assert(control.identity == 0 && !control.lease.active && b.retained == before && b.pending == 0);
    limits.clean = shape.bytes * 2; assert(gs_memory::set_limits(b,owner,limits) == 0);
    var receipts: gs_page_cache::Control[2] = [gs_page_cache::Control {};2];
    {
        var caches = CacheCollection {};
        for i in 2 {
            assert(gs_page_cache::admit(control,b,owner,610 + i as u64,2,4,11,22).status == 0);
            let storage: gs_page_cache::Storage& = caches.storage.push(gs_page_cache::create_storage(control,2,4,shape.slots));
            caches.index.push(storage);
            assert(control.identity == 0 && !control.lease.active);
        }
        assert(caches.storage.len == 2 && caches.index.len == 2);
        let a = gs_page_cache::view(caches.index[0]); let other = gs_page_cache::view(caches.index[1]);
        assert(a.bytes.len == 8192 && a.frames.len == 2 && a.slots.len == 4 && a.pins.len == 4);
        var source = Source {}; let high: u64 = 18446744073709550000;
        var first = fetch_view(a,b,source,high,false); assert(first.status == 0 && !first.hit);
        var wrong = first.handle;
        assert(gs_page_cache::release(other,b,wrong) == 1016);
        assert(gs_page_cache::close(a,b) == 1007 && a.control.ready);
        var reader = Reader { page_id: high };
        assert(gs_page_cache::with_page(a,b,first.handle,reader,inspect) == 0);
        assert(gs_page_cache::release(a,b,first.handle) == 0);
        assert(gs_page_cache::invalidate(a,b,high) == 0);
        source.mode = 2;
        assert(fetch_view(other,b,source,2,false).status == 1013 && other.control.count == 0);
        source.mode = 0;
        let retained = b.retained;
        for page in 100..120 {
            var result = fetch_view(a,b,source,page as u64,true);
            assert(result.status == 0 && !result.hit);
            assert(gs_page_cache::release(a,b,result.handle) == 0);
            assert(b.retained == retained && b.pending == 0);
        }
        assert(gs_page_cache::close(a,b) == 0 && gs_page_cache::close(a,b) == 0);
        assert(fetch_view(a,b,source,2,false).status == 1016);
        assert(gs_page_cache::close(other,b) == 0);
        assert(b.accounts[owner.index].counters[gs_memory::CLEAN].retained == 2 * shape.bytes);
        assert(gs_memory::release_live(b,owner,gs_memory::CLEAN,2 * shape.bytes) == 0);
        receipts[0] = a.control; receipts[1] = other.control;
        assert(gs_memory::close(b,owner) == 0);
    }
    // Neither a live root nor a current connection generation is needed.
    for &receipt in receipts {
        assert(gs_page_cache::finish(receipt,b) == 0 && !receipt.lease.active);
        assert(gs_page_cache::finish(receipt,b) == 0);
    }
    for account in b.accounts { assert(account.counters[gs_memory::CLEAN].retained == 0 && account.counters[gs_memory::CLEAN].live == 0); }
}
fn limited_storage_reuse() {
    var b = gs_memory::Broker {}; var original_owner = open(b,508);
    let shape = gs_page_cache::capacity(2,4); assert(shape.status == 0);
    let initial_index = original_owner.index;
    var target = gs_memory::open(b,gs_memory::Limits { clean: shape.bytes }); assert(target.status == 0);
    var denied = gs_memory::open(b,gs_memory::Limits { clean: shape.bytes - 1 }); assert(denied.status == 0);
    var control = gs_page_cache::Control {}; var receipt = gs_page_cache::Control {};
    {
        var caches = CacheCollection {};
        assert(gs_page_cache::admit(control,b,original_owner,620,2,4,11,22).status == 0);
        let storage: gs_page_cache::Storage& = caches.storage.push(gs_page_cache::create_storage(control,2,4,shape.slots));
        caches.index.push(storage);
        let c = gs_page_cache::view(caches.index[0]); var source = Source {};
        var first = fetch_view(c,b,source,2,false); assert(first.status == 0);
        let stale = first.handle; var reader = Reader { page_id: 2 };
        assert(gs_page_cache::release(c,b,first.handle) == 0);
        assert(gs_page_cache::reuse(c,b,target.handle,621,33,44).status == 1016);
        assert(gs_page_cache::close(c,b) == 0);
        assert(gs_memory::release_live(b,original_owner,gs_memory::CLEAN,shape.bytes) == 0);
        assert(gs_memory::close(b,original_owner) == 0);
        let retained = b.retained;
        assert(gs_page_cache::reuse(c,b,denied.handle,621,33,44).status == 1011);
        assert(c.control.closed && c.control.identity == 620 && c.control.lease.owner.index == initial_index);
        assert(b.retained == retained && b.pending == 0);
        assert(gs_memory::close(b,denied.handle) == 0);
        for iteration in 8 {
            let identity = 621 + iteration as u64;
            assert(gs_page_cache::reuse(c,b,target.handle,identity,33,44).status == 0);
            assert(b.retained == retained && b.pending == 0 && caches.storage.len == 1 && caches.index.len == 1);
            assert(c.control.identity == identity && c.control.ready && !c.control.closed && c.control.count == 0);
            assert(c.control.pin_count == 0 && c.control.free_frame == 0 && c.control.free_pin == 0);
            assert(c.bytes[4095] == 0xa5);
            for frame in c.frames { assert(!frame.valid && frame.generation == 0 && frame.pins == 0); }
            for pin in c.pins { assert(!pin.active && pin.generation == 1); }
            for slot in c.slots { assert(slot.frame == -1); }
            assert(gs_page_cache::with_page(c,b,stale,reader,inspect) == 1016);
            let calls = source.calls;
            var result = fetch_view(c,b,source,2,false);
            assert(result.status == 0 && !result.hit && source.calls == calls + 1);
            assert(gs_page_cache::release(c,b,result.handle) == 0);
            assert(gs_page_cache::close(c,b) == 0);
            assert(gs_memory::release_live(b,target.handle,gs_memory::CLEAN,shape.bytes) == 0);
            assert(gs_memory::close(b,target.handle) == 0);
            if iteration != 7 {
                target = gs_memory::open(b,gs_memory::Limits { clean: shape.bytes }); assert(target.status == 0);
            }
        }
        receipt = c.control;
    }
    assert(gs_page_cache::finish(receipt,b) == 0);
    for account in b.accounts { assert(account.counters[gs_memory::CLEAN].retained == 0 && account.counters[gs_memory::CLEAN].live == 0); }
}
fn metered_partial_storage() {
    // Stop in payload, frame, directory and pin construction, plus exact success.
    let budgets: u64[7] = [0,512,8192,8193,8198,8201,8202];
    for scenario in 8 {
        var b = gs_memory::Broker {}; var original = open(b,509 + scenario as u64);
        let shape = gs_page_cache::capacity(2,4); assert(shape.status == 0);
        var target = gs_memory::open(b,gs_memory::Limits { clean: shape.bytes }); assert(target.status == 0);
        var denied = gs_memory::open(b,gs_memory::Limits { clean: shape.bytes - 1 }); assert(denied.status == 0);
        var control = gs_page_cache::Control {}; var receipt = gs_page_cache::Control {};
        assert(gs_page_cache::admit(control,b,original,700,2,4,11,22).status == 0);
        let retained = b.retained;
        {
            var caches = CacheCollection {}; var source = Source {};
            var meter = gs_work::Meter { remaining: if scenario == 7 { gs_page_cache::MAX } else { budgets[scenario] }, interval: 512 };
            if scenario == 7 { source.cancel_at = 2; }
            let storage: gs_page_cache::Storage& = caches.storage.push(
                gs_page_cache::create_storage_metered(control,2,4,shape.slots,meter,source,poll));
            caches.index.push(storage);
            assert(control.identity == 0 && !control.lease.active);
            assert(storage.bytes.cap == 8192 && storage.frames.cap == 2 && storage.slots.cap == 4 && storage.pins.cap == 4);
            let complete = scenario == 6;
            assert(meter.status == (if complete { 0 } else if scenario == 7 { 1010 } else { 1011 }));
            assert(storage.control.ready == complete && !storage.control.closed && storage.control.lease.active);
            if scenario == 0 { assert(storage.bytes.len == 0); }
            if scenario == 1 || scenario == 7 { assert(storage.bytes.len == 512 && storage.frames.len == 0); }
            if scenario == 2 { assert(storage.bytes.len == 8192 && storage.frames.len == 0); }
            if scenario == 3 { assert(storage.frames.len == 1 && storage.slots.len == 0); }
            if scenario == 4 { assert(storage.slots.len == 4 && storage.pins.len == 0); }
            if scenario == 5 { assert(storage.pins.len == 3); }
            source.cancel_at = 0;
            var stale = gs_page_cache::Handle {};
            if complete {
                var old = fetch_view(gs_page_cache::view(storage),b,source,2,false); assert(old.status == 0);
                stale = old.handle; assert(gs_page_cache::release(gs_page_cache::view(storage),b,old.handle) == 0);
            } else { assert(fetch_view(gs_page_cache::view(storage),b,source,2,false).status == 1016); }
            let prefix = storage.bytes.len;
            if prefix != 0 { storage.bytes[0] = 0x69; }
            assert(gs_page_cache::close(gs_page_cache::view(storage),b) == 0);
            assert(gs_memory::release_live(b,original,gs_memory::CLEAN,shape.bytes) == 0);
            assert(gs_memory::close(b,original) == 0);
            meter = gs_work::unlimited(); let polls = source.polls;
            let rejected = gs_page_cache::reuse_storage_metered(storage,b,denied.handle,701,33,44,meter,source,poll);
            assert(rejected.status == 1011 && storage.control.closed && storage.control.identity == 700);
            assert(storage.bytes.len == prefix && source.polls == polls && b.retained == retained);
            assert(gs_memory::close(b,denied.handle) == 0);
            // Transfer succeeds before work fails: the partial owner must be
            // closed/released under the new connection, not the old generation.
            meter = gs_work::Meter { remaining: 0 };
            let limited = gs_page_cache::reuse_storage_metered(storage,b,target.handle,701,33,44,meter,source,poll);
            assert(limited.status == 1011 && meter.status == 1011);
            assert(!storage.control.ready && !storage.control.closed && storage.control.identity == 701);
            assert(storage.control.lease.owner.index == target.handle.index && storage.control.lease.owner.generation == target.handle.generation);
            assert(storage.control.frame_count == 2 && storage.control.pin_capacity == 4 && storage.control.slot_count == 4);
            assert(storage.bytes.len == prefix && storage.control.lease.active && b.retained == retained);
            assert(gs_page_cache::close(gs_page_cache::view(storage),b) == 0);
            assert(gs_memory::release_live(b,target.handle,gs_memory::CLEAN,shape.bytes) == 0);
            assert(gs_memory::close(b,target.handle) == 0);
            target = gs_memory::open(b,gs_memory::Limits { clean: shape.bytes }); assert(target.status == 0);
            source.cancel_at = source.polls + 2;
            meter = gs_work::Meter { remaining: gs_page_cache::MAX, interval: 1 };
            let cancelled = gs_page_cache::reuse_storage_metered(storage,b,target.handle,702,33,44,meter,source,poll);
            assert(cancelled.status == 1010 && meter.status == 1010 && !storage.control.ready && !storage.control.closed);
            assert(storage.control.lease.owner.index == target.handle.index && storage.control.lease.active && b.retained == retained);
            if prefix != 0 { assert(storage.bytes[0] == 0x69); }
            assert(gs_page_cache::close(gs_page_cache::view(storage),b) == 0);
            assert(gs_memory::release_live(b,target.handle,gs_memory::CLEAN,shape.bytes) == 0);
            assert(gs_memory::close(b,target.handle) == 0);
            target = gs_memory::open(b,gs_memory::Limits { clean: shape.bytes }); assert(target.status == 0);
            source.cancel_at = 0; meter = gs_work::unlimited();
            let resumed = gs_page_cache::reuse_storage_metered(storage,b,target.handle,703,33,44,meter,source,poll);
            assert(resumed.status == 0 && meter.status == 0 && storage.control.ready && !storage.control.closed);
            assert(storage.bytes.len == 8192 && storage.frames.len == 2 && storage.slots.len == 4 && storage.pins.len == 4);
            assert(caches.storage.len == 1 && caches.index.len == 1 && b.retained == retained && b.pending == 0);
            if prefix != 0 { assert(storage.bytes[0] == 0x69); }
            var reader = Reader { page_id: 2 };
            assert(gs_page_cache::with_page(gs_page_cache::view(storage),b,stale,reader,inspect) == 1016);
            let calls = source.calls;
            var result = fetch_view(gs_page_cache::view(storage),b,source,2,false);
            assert(result.status == 0 && !result.hit && source.calls == calls + 1);
            assert(gs_page_cache::with_page(gs_page_cache::view(storage),b,result.handle,reader,inspect) == 0);
            assert(gs_page_cache::release(gs_page_cache::view(storage),b,result.handle) == 0);
            assert(gs_page_cache::close(gs_page_cache::view(storage),b) == 0);
            assert(gs_memory::release_live(b,target.handle,gs_memory::CLEAN,shape.bytes) == 0);
            assert(gs_memory::close(b,target.handle) == 0);
            receipt = storage.control;
        }
        assert(gs_page_cache::finish(receipt,b) == 0);
        for account in b.accounts { assert(account.counters[gs_memory::CLEAN].live == 0 && account.counters[gs_memory::CLEAN].retained == 0); }
    }
}
fn inspect_tree(reader: Reader&, bytes: const u8[:], header: gs_page::Header) -> i32 {
    assert(bytes.len == 4096 && header.page_id == reader.page_id && header.owner_id == 16);
    reader.visits += 1; return 0;
}
fn immutable_tree_validation() {
    var b = gs_memory::Broker {}; let owner = open(b,509);
    var c = gs_page_cache::Cache {};
    assert(gs_page_cache::init(c,b,owner,630,1,2,11,22).status == 0);
    let retained = b.retained; let cache = gs_page_cache::cache_view(c);
    var source = Source { mode: 6 }; var reader = Reader { page_id: 20 };
    var first = fetch(c,b,source,20,false); assert(first.status == 0 && !c.frames[0].tree_validated);
    var meter = gs_work::Meter { remaining: 1 };
    assert(gs_page_cache::with_tree_page(cache,b,first.handle,gs_page::TREE_TABLE,16,reader,meter,source,inspect_tree,poll) == 1011);
    assert(!c.frames[0].tree_validated && reader.visits == 0);
    meter = gs_work::Meter { remaining: 1000 };
    assert(gs_page_cache::with_tree_page(cache,b,first.handle,gs_page::TREE_TABLE,16,reader,meter,source,inspect_tree,poll) == 0);
    assert(c.frames[0].tree_validated && meter.remaining == 998 && reader.visits == 1);
    meter = gs_work::Meter { remaining: 1 };
    assert(gs_page_cache::with_tree_page(cache,b,first.handle,gs_page::TREE_TABLE,16,reader,meter,source,inspect_tree,poll) == 0);
    assert(meter.remaining == 0 && reader.visits == 2);
    meter = gs_work::unlimited();
    assert(gs_page_cache::with_tree_page(cache,b,first.handle,gs_page::TREE_TABLE,17,reader,meter,source,inspect_tree,poll) == 1013);
    assert(gs_page_cache::with_tree_page(cache,b,first.handle,gs_page::TREE_INDEX,16,reader,meter,source,inspect_tree,poll) == 1013);
    assert(reader.visits == 2);
    source.cancel_at = source.polls + 1; meter = gs_work::unlimited();
    assert(gs_page_cache::with_tree_page(cache,b,first.handle,gs_page::TREE_TABLE,16,reader,meter,source,inspect_tree,poll) == 1010);
    source.cancel_at = 0; meter = gs_work::unlimited();
    assert(gs_page_cache::acquire_metered(cache,b,20,6,false,meter,source,load,poll).status == 1013);
    assert(gs_page_cache::release(cache,b,first.handle) == 0);
    assert(gs_page_cache::invalidate(cache,b,20) == 0 && !c.frames[0].tree_validated);
    source.mode = 7;
    var replacement = fetch(c,b,source,20,false); assert(replacement.status == 0 && !replacement.hit);
    meter = gs_work::unlimited();
    assert(gs_page_cache::with_tree_page(cache,b,replacement.handle,gs_page::TREE_TABLE,16,reader,meter,source,inspect_tree,poll) == 1013);
    assert(!c.frames[0].tree_validated && reader.visits == 2);
    assert(gs_page_cache::release(cache,b,replacement.handle) == 0);
    source.mode = 6;
    var other = fetch(c,b,source,21,false); assert(other.status == 0 && !c.frames[0].tree_validated);
    reader.page_id = 21; meter = gs_work::unlimited();
    assert(gs_page_cache::with_tree_page(cache,b,other.handle,gs_page::TREE_TABLE,16,reader,meter,source,inspect_tree,poll) == 0);
    assert(gs_page_cache::release(cache,b,other.handle) == 0);
    assert(b.retained == retained && gs_page_cache::close_cache(c,b) == 0);
    assert(gs_memory::close(b,owner) == 0);
}
fn main() {
    sparse_and_pin_lifetimes();
    scan_admission();
    bad_fills_and_limits();
    accounting();
    probe_chain_deletion();
    exhaustion_boundaries();
    limited_storage_ownership(); limited_storage_reuse();
    metered_partial_storage();
    immutable_tree_validation();
    print("clean page cache checks passed");
}
