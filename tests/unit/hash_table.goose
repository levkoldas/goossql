import goossql from "../../src";
import goossql.hash_table;
import goossql.siphash;
import goossql.work;
import goossql.equivalence;

struct Script { polls: u64 = 0, stop: u64 = 2, status: i32 = 1010 }
fn poll(script: Script&) -> i32 {
    script.polls += 1;
    return if script.polls == script.stop { script.status } else { 0 };
}
struct ByteKeys { value: gs_value::Value }
fn equal_bytes<P,Poll>(keys: const ByteKeys&, key: gs_value::Value, payload: u64, meter: gs_work::Meter&, context: P&) -> bool {
    assert(payload == 0);
    let result = gs_equivalence::equal_metered(keys.value,key,gs_equivalence::GROUPING,meter,context,Poll);
    if result.status != 0 { meter.status = result.status; }
    return result.status == 0 && result.truth == gs_equivalence::TRUE;
}

struct Keys { values: const u64[:] }
fn equal_key(keys: const Keys&, key: u64, payload: u64) -> bool {
    assert(payload < keys.values.len as u64);
    return keys.values[payload as i64] == key;
}
fn unexpected_equal(keys: const Keys&, key: u64, payload: u64) -> bool {
    assert(false);
    return false;
}
fn keyed(key: u64) -> u64 {
    var bytes: u8[8] = [0;8];
    for i in 8 { bytes[i] = ((key >> (i * 8)) & 255) as u8; }
    return gs_siphash::hash(bytes,0x0706050403020100,0x0f0e0d0c0b0a0908);
}
fn assert_unchanged(d: const gs_hash_table::Directory&, controls: const u8[:], hashes: const u64[:], payloads: const u64[:], count: i64, tombstones: i64) {
    assert(d.count == count && d.tombstones == tombstones);
    assert(d.control == controls && d.hashes == hashes && d.payloads == payloads);
}
fn boundaries() {
    assert(gs_hash_table::capacity_bytes(0).status == 1016);
    assert(gs_hash_table::capacity_bytes(8).status == 1016);
    assert(gs_hash_table::capacity_bytes(24).status == 1016);
    assert(gs_hash_table::capacity_bytes(16).bytes == 272);
    assert(gs_hash_table::capacity_bytes(4611686018427387904).status == 1011);
    var controls: u8[16] = [99;16];
    var hashes: u64[16] = [7;16];
    var payloads: u64[16] = [8;16];
    var d = gs_hash_table::Directory { control: controls, hashes: hashes, payloads: payloads };
    var remaining: u64 = 15;
    assert(gs_hash_table::initialize(d,remaining) == 1011);
    for i in 16 { assert(controls[i] == 99 && hashes[i] == 7 && payloads[i] == 8); }
    remaining = 100000;
    assert(gs_hash_table::initialize(d,remaining) == 0);
    var mismatched = gs_hash_table::Directory { control: controls, hashes: hashes[..15], payloads: payloads };
    assert(gs_hash_table::initialize(mismatched,remaining) == 1016);
    var values: u64[32] = [0;32];
    for i in 32 { values[i] = (i % 16) as u64; }
    let keys = Keys { values: values };
    // This is an adversarial supplied hash fixture, not an SQL hash function.
    let collision: u64 = 0xffffffffffffffff;
    for i in 12 {
        let result = gs_hash_table::insert(d,collision,i as u64,i as u64,keys,remaining,equal_key);
        assert(result.status == 0 && result.inserted && !result.found);
    }
    assert(d.count == 12);
    let before_controls = controls;
    let before_hashes = hashes;
    let before_payloads = payloads;
    let duplicate = gs_hash_table::insert(d,collision,3 as u64,19,keys,remaining,equal_key);
    assert(duplicate.status == 0 && duplicate.found && !duplicate.inserted && duplicate.payload == 3);
    assert(gs_hash_table::insert(d,collision,12 as u64,12,keys,remaining,equal_key).status == 1011);
    assert_unchanged(d,before_controls,before_hashes,before_payloads,12,0);
    let replacement = gs_hash_table::replace(d,collision,3 as u64,19,keys,remaining,equal_key);
    assert(replacement.status == 0 && replacement.found && replacement.payload == 3);
    assert(gs_hash_table::find(d,collision,3 as u64,keys,remaining,equal_key).payload == 19);
    assert(gs_hash_table::remove(d,collision,3 as u64,keys,remaining,equal_key).payload == 19);
    assert(!gs_hash_table::find(d,collision,3 as u64,keys,remaining,equal_key).found);
    assert(d.count == 11 && d.tombstones == 1);
    assert(gs_hash_table::insert(d,collision,12 as u64,12,keys,remaining,equal_key).inserted);
    assert(d.count == 12 && d.tombstones == 0);
    assert(gs_hash_table::clear(d,remaining) == 0);
    assert(d.count == 0 && d.tombstones == 0);
    // Equal fingerprints and different full hashes must not call equality.
    assert(gs_hash_table::insert(d,1,0 as u64,0,keys,remaining,equal_key).inserted);
    assert(!gs_hash_table::find(d,129,0 as u64,keys,remaining,unexpected_equal).found);
}
fn tombstone_chains() {
    var controls: u8[32] = [0;32];
    var hashes: u64[32] = [0;32];
    var payloads: u64[32] = [0;32];
    var values: u64[24] = [0;24];
    for i in 24 { values[i] = i as u64; }
    let keys = Keys { values: values };
    var d = gs_hash_table::Directory { control: controls, hashes: hashes, payloads: payloads };
    var remaining: u64 = 100000;
    assert(gs_hash_table::initialize(d,remaining) == 0);
    // Start at slot 31: two groups wrap, and identical full hashes still need
    // typed equality to distinguish every payload.
    let hash: u64 = 31 * 128 + 17;
    for i in 24 { assert(gs_hash_table::insert(d,hash,i as u64,i as u64,keys,remaining,equal_key).inserted); }
    for i in 16 { assert(gs_hash_table::remove(d,hash,i as u64,keys,remaining,equal_key).found); }
    for i in 16..24 {
        let result = gs_hash_table::find(d,hash,i as u64,keys,remaining,equal_key);
        assert(result.status == 0 && result.found && result.payload == i as u64);
    }
    assert(!gs_hash_table::find(d,hash,999 as u64,keys,remaining,equal_key).found);
    assert(d.count == 8 && d.tombstones == 16);
    let absent = gs_hash_table::remove(d,hash,999 as u64,keys,remaining,equal_key);
    assert(absent.status == 0 && !absent.found && d.tombstones == 16);
    for i in 16 { assert(gs_hash_table::insert(d,hash,i as u64,i as u64,keys,remaining,equal_key).inserted); }
    assert(d.count == 24 && d.tombstones == 0);
    // Tombstones elsewhere cannot silently raise occupied load above 3/4.
    assert(gs_hash_table::clear(d,remaining) == 0);
    for i in 24 { assert(gs_hash_table::insert(d,hash,i as u64,i as u64,keys,remaining,equal_key).inserted); }
    for i in 8 { assert(gs_hash_table::remove(d,hash,i as u64,keys,remaining,equal_key).found); }
    // Home 23 starts in the untouched empty tail, not the deleted prefix.
    assert(gs_hash_table::insert(d,23 * 128,0 as u64,0,keys,remaining,equal_key).status == 1011);
    assert(d.count == 16 && d.tombstones == 8);
}
fn work_atomicity() {
    var controls: u8[32] = [0;32];
    var hashes: u64[32] = [0;32];
    var payloads: u64[32] = [0;32];
    var values: u64[48] = [0;48];
    for i in 48 { values[i] = (i % 24) as u64; }
    let keys = Keys { values: values };
    var d = gs_hash_table::Directory { control: controls, hashes: hashes, payloads: payloads };
    var remaining: u64 = 100000;
    assert(gs_hash_table::initialize(d,remaining) == 0);
    for i in 20 { assert(gs_hash_table::insert(d,0,i as u64,i as u64,keys,remaining,equal_key).inserted); }
    // Exhaust every work boundary through the second group and its equality
    // calls, then assert *all* backing bytes and view counters are unchanged.
    for operation in 4 {
        let before_controls = controls;
        let before_hashes = hashes;
        let before_payloads = payloads;
        var completed = false;
        for budget in 100 {
            remaining = budget as u64;
            let result = if operation == 0 {
                gs_hash_table::find(d,0,19 as u64,keys,remaining,equal_key)
            } else if operation == 1 {
                gs_hash_table::insert(d,0,20 as u64,20,keys,remaining,equal_key)
            } else if operation == 2 {
                gs_hash_table::replace(d,0,19 as u64,43,keys,remaining,equal_key)
            } else {
                gs_hash_table::remove(d,0,19 as u64,keys,remaining,equal_key)
            };
            if result.status == 0 { completed = true; break; }
            assert(result.status == 1011);
            assert_unchanged(d,before_controls,before_hashes,before_payloads,20,0);
        }
        assert(completed);
        // Restore using normal operations, not mutation of the view's state.
        remaining = 100000;
        if operation == 1 { assert(gs_hash_table::remove(d,0,20 as u64,keys,remaining,equal_key).found); }
        if operation == 2 { assert(gs_hash_table::replace(d,0,19 as u64,19,keys,remaining,equal_key).found); }
        if operation >= 1 {
            assert(gs_hash_table::clear(d,remaining) == 0);
            for i in 20 { assert(gs_hash_table::insert(d,0,i as u64,i as u64,keys,remaining,equal_key).inserted); }
        }
    }
    let before_controls = controls;
    let before_hashes = hashes;
    let before_payloads = payloads;
    remaining = 31;
    assert(gs_hash_table::clear(d,remaining) == 1011);
    assert_unchanged(d,before_controls,before_hashes,before_payloads,20,0);
    // One fully scanned first group without enough work for group two.
    remaining = 32;
    assert(gs_hash_table::find(d,0,19 as u64,keys,remaining,equal_key).status == 1011);
}
fn resizing() {
    var controls: u8[32] = [0;32];
    var hashes: u64[32] = [0;32];
    var payloads: u64[32] = [0;32];
    var next_controls: u8[64] = [0;64];
    var next_hashes: u64[64] = [7;64];
    var next_payloads: u64[64] = [8;64];
    var values: u64[24] = [0;24];
    for i in 24 { values[i] = i as u64; }
    let keys = Keys { values: values };
    var source = gs_hash_table::Directory { control: controls, hashes: hashes, payloads: payloads };
    var target = gs_hash_table::Directory { control: next_controls, hashes: next_hashes, payloads: next_payloads };
    var remaining: u64 = 100000;
    assert(gs_hash_table::initialize(source,remaining) == 0);
    assert(gs_hash_table::initialize(target,remaining) == 0);
    for i in 24 { assert(gs_hash_table::insert(source,0,i as u64,i as u64,keys,remaining,equal_key).inserted); }
    for i in 7 { assert(gs_hash_table::remove(source,0,i as u64,keys,remaining,equal_key).found); }
    let old_controls = controls;
    let old_hashes = hashes;
    let old_payloads = payloads;
    // Actual collision work: source controls, 1+...+17 target controls, 17 writes.
    let required: u64 = 32 + 17 * 18 / 2 + 17;
    for budget in required as i64 {
        remaining = 100000;
        assert(gs_hash_table::clear(target,remaining) == 0);
        remaining = budget as u64;
        assert(gs_hash_table::resize_into(source,target,remaining) == 1011);
        assert_unchanged(source,old_controls,old_hashes,old_payloads,17,7);
        assert(gs_hash_table::valid(target) && target.tombstones == 0);
        var copied: i64 = 0;
        remaining = 100000;
        for i in 24 {
            let found = gs_hash_table::find(target,0,i as u64,keys,remaining,equal_key);
            assert(found.status == 0);
            if found.found { assert(i >= 7 && found.payload == i as u64); copied += 1; }
        }
        assert(copied == target.count);
    }
    // Every cancellation boundary retains a valid unpublished target and the
    // exact source contents; unlike a reservation, work tracks actual probes.
    for boundary in required as i64 {
        remaining = 100000;
        assert(gs_hash_table::clear(target,remaining) == 0);
        var meter = gs_work::Meter { remaining: 100000, interval: 1 };
        var script = Script { stop: boundary as u64 + 1 };
        assert(gs_hash_table::resize_into_metered(source,target,meter,script,poll) == 1010);
        assert(script.polls == boundary as u64 + 1 && meter.remaining == 100000 - boundary as u64);
        assert_unchanged(source,old_controls,old_hashes,old_payloads,17,7);
        assert(gs_hash_table::valid(target) && target.tombstones == 0);
        var copied: i64 = 0;
        remaining = 100000;
        for i in 24 {
            let found = gs_hash_table::find(target,0,i as u64,keys,remaining,equal_key);
            assert(found.status == 0);
            if found.found { assert(i >= 7 && found.payload == i as u64); copied += 1; }
        }
        assert(copied == target.count);
    }
    remaining = 100000;
    assert(gs_hash_table::clear(target,remaining) == 0);
    remaining = required;
    assert(gs_hash_table::resize_into(source,target,remaining) == 0 && remaining == 0);
    assert_unchanged(source,old_controls,old_hashes,old_payloads,17,7);
    assert(target.count == 17 && target.tombstones == 0);
    remaining = 100000;
    for i in 24 {
        let result = gs_hash_table::find(target,0,i as u64,keys,remaining,equal_key);
        assert(result.status == 0 && result.found == (i >= 7));
        if result.found { assert(result.payload == i as u64); }
    }
    // Reject a too-small destination without clearing or partly rebuilding it.
    var small_controls: u8[16] = [0;16];
    var small_hashes: u64[16] = [0;16];
    var small_payloads: u64[16] = [0;16];
    var small = gs_hash_table::Directory { control: small_controls, hashes: small_hashes, payloads: small_payloads };
    assert(gs_hash_table::initialize(small,remaining) == 0);
    let small_before = small_controls;
    assert(gs_hash_table::resize_into(source,small,remaining) == 1011);
    assert(small.count == 0 && small_controls == small_before);
    assert(gs_hash_table::resize_into(source,target,remaining) == 1016);
    // Same-size rebuild purges tombstones without retaining any old slot IDs.
    assert(gs_hash_table::clear(source,remaining) == 0);
    assert(gs_hash_table::resize_into(target,source,remaining) == 0);
    assert(source.count == 17 && source.tombstones == 0);
}
fn realistic_resize_budget() {
    var controls: u8[32768] = [0;32768];
    var hashes: u64[32768] = [0;32768];
    var payloads: u64[32768] = [0;32768];
    var next_controls: u8[65536] = [0;65536];
    var next_hashes: u64[65536] = [0;65536];
    var next_payloads: u64[65536] = [0;65536];
    var values: u64[18000] = [0;18000];
    for i in values.len { values[i] = i as u64; }
    let keys = Keys { values: values };
    var source = gs_hash_table::Directory { control: controls, hashes: hashes, payloads: payloads };
    var target = gs_hash_table::Directory { control: next_controls, hashes: next_hashes, payloads: next_payloads };
    var remaining: u64 = 10000000;
    assert(gs_hash_table::initialize(source,remaining) == 0);
    assert(gs_hash_table::initialize(target,remaining) == 0);
    for i in values.len {
        assert(gs_hash_table::insert(source,keyed(i as u64),i as u64,i as u64,keys,remaining,equal_key).inserted);
    }
    // A normal keyed resize must fit far below the 16 Mi-work query quota.
    // The former count*capacity pre-reservation rejected this with >1 Gi-work.
    remaining = 262144;
    assert(gs_hash_table::resize_into(source,target,remaining) == 0);
    assert(source.count == values.len && target.count == values.len);
    remaining = 10000000;
    for i in values.len {
        let found = gs_hash_table::find(target,keyed(i as u64),i as u64,keys,remaining,equal_key);
        assert(found.status == 0 && found.found && found.payload == i as u64);
    }
}
fn modeled_sequences() {
    var values: u64[128] = [0;128];
    for i in 128 { values[i] = (i % 64) as u64; }
    let keys = Keys { values: values };
    for seed in 8 {
        var controls: u8[128] = [0;128];
        var hashes: u64[128] = [0;128];
        var payloads: u64[128] = [0;128];
        var d = gs_hash_table::Directory { control: controls, hashes: hashes, payloads: payloads };
        var spare_controls: u8[128] = [0;128];
        var spare_hashes: u64[128] = [0;128];
        var spare_payloads: u64[128] = [0;128];
        var spare = gs_hash_table::Directory { control: spare_controls, hashes: spare_hashes, payloads: spare_payloads };
        // Independent direct-address map: no production probing or control
        // metadata is used to derive membership, payloads or cardinality.
        var present: bool[64] = [false;64];
        var expected: u64[64] = [0;64];
        var count: i64 = 0;
        var remaining: u64 = 10000000;
        assert(gs_hash_table::initialize(d,remaining) == 0);
        assert(gs_hash_table::initialize(spare,remaining) == 0);
        var random: u64 = seed as u64 + 0x4753483232303236;
        for step in 2000 {
            random ^= random << 13;
            random ^= random >> 7;
            random ^= random << 17;
            let key = ((random >> 8) & 63) as i64;
            let operation = (random & 7) as i64;
            let payload = key as u64 + (if (random & 128) == 0 { 0 as u64 } else { 64 as u64 });
            // Alternate real SipHash and forced full-hash collisions.
            let hash = if seed % 2 == 0 { keyed(key as u64) } else { 0 as u64 };
            if operation <= 2 {
                var result = gs_hash_table::insert(d,hash,key as u64,payload,keys,remaining,equal_key);
                if result.status == 1011 {
                    assert(!present[key] && count < 64);
                    assert(gs_hash_table::clear(spare,remaining) == 0);
                    assert(gs_hash_table::resize_into(d,spare,remaining) == 0);
                    assert(gs_hash_table::clear(d,remaining) == 0);
                    assert(gs_hash_table::resize_into(spare,d,remaining) == 0);
                    result = gs_hash_table::insert(d,hash,key as u64,payload,keys,remaining,equal_key);
                }
                assert(result.status == 0 && result.found == present[key] && result.inserted == !present[key]);
                if present[key] { assert(result.payload == expected[key]); }
                else { present[key] = true; expected[key] = payload; count += 1; }
            } else if operation <= 4 {
                let result = gs_hash_table::remove(d,hash,key as u64,keys,remaining,equal_key);
                assert(result.status == 0 && result.found == present[key]);
                if present[key] { assert(result.payload == expected[key]); present[key] = false; count -= 1; }
            } else if operation == 5 {
                let result = gs_hash_table::replace(d,hash,key as u64,payload,keys,remaining,equal_key);
                assert(result.status == 0 && result.found == present[key]);
                if present[key] { assert(result.payload == expected[key]); expected[key] = payload; }
            } else {
                let result = gs_hash_table::find(d,hash,key as u64,keys,remaining,equal_key);
                assert(result.status == 0 && result.found == present[key]);
                if present[key] { assert(result.payload == expected[key]); }
            }
            assert(d.count == count && d.count + d.tombstones <= 96);
            if step % 31 == 0 {
                for i in 64 {
                    let probe_hash = if seed % 2 == 0 { keyed(i as u64) } else { 0 as u64 };
                    let result = gs_hash_table::find(d,probe_hash,i as u64,keys,remaining,equal_key);
                    assert(result.status == 0 && result.found == present[i]);
                    if result.found { assert(result.payload == expected[i]); }
                }
            }
            if step % 251 == 250 {
                assert(gs_hash_table::clear(d,remaining) == 0);
                for i in 64 { present[i] = false; }
                count = 0;
            }
        }
    }
}
fn live_cancellation() {
    var controls: u8[32] = [0;32];
    var hashes: u64[32] = [0;32];
    var payloads: u64[32] = [0;32];
    var values: u64[24] = [0;24];
    for i in 24 { values[i] = i as u64; }
    let keys = Keys { values: values };
    var d = gs_hash_table::Directory { control: controls, hashes: hashes, payloads: payloads };
    var remaining: u64 = 100000;
    assert(gs_hash_table::initialize(d,remaining) == 0);
    assert(gs_hash_table::insert(d,0,0 as u64,0,keys,remaining,equal_key).inserted);
    let input: u8[8192] = [97;8192];
    let blob = gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: input };
    let byte_keys = ByteKeys { value: blob };
    let old_controls = controls; let old_hashes = hashes; let old_payloads = payloads;
    for operation in 4 {
        var meter = gs_work::Meter { remaining: 100000 }; var script = Script {};
        let result = if operation == 0 {
            gs_hash_table::find_metered(d,0,blob,byte_keys,meter,script,equal_bytes,poll)
        } else if operation == 1 {
            gs_hash_table::insert_metered(d,0,blob,0,byte_keys,meter,script,equal_bytes,poll)
        } else if operation == 2 {
            gs_hash_table::replace_metered(d,0,blob,0,byte_keys,meter,script,equal_bytes,poll)
        } else {
            gs_hash_table::remove_metered(d,0,blob,byte_keys,meter,script,equal_bytes,poll)
        };
        assert(result.status == 1010 && !result.found && script.polls == 2);
        assert_unchanged(d,old_controls,old_hashes,old_payloads,1,0);
    }
    var failed = gs_work::Meter { remaining: 100000 }; var native = Script { status: 1012 };
    assert(gs_hash_table::find_metered(d,0,blob,byte_keys,failed,native,equal_bytes,poll).status == 1012);
    // Clearing may stop midway, but tombstones preserve every surviving chain.
    for stop in 1..66 {
        remaining = 100000;
        assert(gs_hash_table::clear(d,remaining) == 0);
        let hash: u64 = 31 * 128 + 17;
        for i in 24 { assert(gs_hash_table::insert(d,hash,i as u64,i as u64,keys,remaining,equal_key).inserted); }
        var meter = gs_work::Meter { remaining: 100000, interval: 1 };
        var script = Script { stop: stop as u64 };
        let status = gs_hash_table::clear_metered(d,meter,script,poll);
        assert(status == (if stop <= 64 { 1010 } else { 0 }));
        assert(gs_hash_table::valid(d));
        var live: i64 = 0;
        for i in 24 {
            let expected = controls[(31 + i) & 31] < gs_hash_table::EMPTY;
            let found = gs_hash_table::find(d,hash,i as u64,keys,remaining,equal_key);
            assert(found.status == 0 && found.found == expected);
            if expected { live += 1; }
        }
        assert(live == d.count);
        if status == 0 { assert(d.count == 0 && d.tombstones == 0); }
    }
    // Initial construction is unpublished until success; it can be restarted
    // after cancellation without retaining inconsistent metadata.
    var meter = gs_work::Meter { remaining: 100000, interval: 1 };
    var script = Script { stop: 2 };
    assert(gs_hash_table::initialize_metered(d,meter,script,poll) == 1010 && meter.remaining == 99999);
    remaining = 100000;
    assert(gs_hash_table::initialize(d,remaining) == 0 && gs_hash_table::valid(d));
}
fn main() {
    live_cancellation();
    boundaries();
    tombstone_chains();
    work_atomicity();
    resizing();
    realistic_resize_budget();
    modeled_sequences();
    print("flat hash directory collision, work-atomicity, resize and seeded map scenarios passed");
}
