import goossql from "../../src";
import goossql.siphash;
import goossql.work;

struct Script { polls: u64 = 0, stop: u64 = 2, status: i32 = 1010 }
fn poll(script: Script&) -> i32 {
    script.polls += 1;
    return if script.polls == script.stop { script.status } else { 0 };
}
fn cancellation() {
    let input: u8[8192] = [97;8192];
    var state = gs_siphash::create(1,2);
    var meter = gs_work::Meter { remaining: 100000 };
    var script = Script {};
    assert(gs_siphash::update_metered(state,input,meter,script,poll) == 1010);
    assert(script.polls == 2 && state.length == 1024 && meter.remaining == 98976);
    var prefix = state;
    assert(gs_siphash::finish(prefix).value == gs_siphash::hash(input[..1024],1,2));
    let stopped = state;
    assert(gs_siphash::update_metered(state,"x",meter,script,poll) == 1010);
    assert(state.length == stopped.length && state.pending == stopped.pending && script.polls == 2);
    assert(gs_siphash::update(state,input[1024..]) == 0);
    assert(gs_siphash::finish(state).value == gs_siphash::hash(input,1,2));
    meter = gs_work::Meter { remaining: 100000 }; script = Script { status: 1012 };
    assert(gs_siphash::hash_metered(input,1,2,meter,script,poll).status == 1012);
    meter = gs_work::Meter { remaining: 1023 }; script = Script { stop: 100 };
    state = gs_siphash::create(1,2);
    assert(gs_siphash::update_metered(state,input,meter,script,poll) == 1011);
    assert(state.length == 1023 && meter.remaining == 0);
    meter = gs_work::Meter { remaining: 8193 }; script = Script { stop: 100 };
    let result = gs_siphash::hash_metered(input,1,2,meter,script,poll);
    assert(result.status == 0 && result.value == gs_siphash::hash(input,1,2) && meter.remaining == 0);
    meter = gs_work::Meter { remaining: 100 }; script = Script { stop: 1 };
    state = gs_siphash::create(1,2);
    assert(gs_siphash::finish_metered(state,meter,script,poll).status == 1010 && !state.finalized);
}

fn main() {
    cancellation();
    // CC0 reference vectors, first sixteen messages, little-endian words:
    // antirez/siphash commit 75c6c6c3d99ba1824c4e93b7852c3f0b2e22134a.
    let expected: u64[16] = [
        0x726fdb47dd0e0e31,0x74f839c593dc67fd,0x0d6c8009d9a94f5a,0x85676696d7fb7e2d,
        0xcf2794e0277187b7,0x18765564cd99a68d,0xcbc9466e58fee3ce,0xab0200f58b01d137,
        0x93f5f5799a932462,0x9e0082df0ba9e4b0,0x7a5dbbc594ddb9f3,0xf4b32f46226bada7,
        0x751e8fbc860ee5fb,0x14ea5627c0843d90,0xf723ca908e7af2ee,0xa129ca6149be45e5
    ];
    var input: u8[16] = [0;16];
    for i in 16 { input[i] = i as u8; }
    for length in 16 {
        assert(gs_siphash::hash(input[..length],0x0706050403020100,0x0f0e0d0c0b0a0908) == expected[length]);
        for split in length + 1 {
            var state = gs_siphash::create(0x0706050403020100,0x0f0e0d0c0b0a0908);
            assert(gs_siphash::update(state,input[..split]) == 0);
            assert(gs_siphash::update(state,input[split..length]) == 0);
            let result = gs_siphash::finish(state);
            assert(result.status == 0 && result.value == expected[length]);
            assert(gs_siphash::finish(state).status == 1016);
            assert(gs_siphash::update(state,"") == 1016);
        }
    }
    print("SipHash-2-4 pinned vectors and streaming scenarios passed");
}
