import goossql from "../../src";
import goossql.sha256;
import goossql.work;

struct Script { polls: u64 = 0, stop: u64 = 2, status: i32 = 1010 }
fn poll(script: Script&) -> i32 {
    script.polls += 1;
    return if script.polls == script.stop { script.status } else { 0 };
}
fn cancellation() {
    let input: u8[8192] = [97;8192];
    var state = gs_sha256::State {};
    var meter = gs_work::Meter { remaining: 100000 };
    var script = Script {};
    assert(gs_sha256::update_metered(state,input,meter,script,poll) == 1010);
    assert(script.polls == 2 && state.bytes == 1024 && meter.remaining == 98976);
    var prefix = state;
    assert(gs_sha256::finish(prefix).bytes == gs_sha256::hash(input[..1024]).bytes);
    assert(gs_sha256::update_metered(state,"x",meter,script,poll) == 1010);
    assert(state.bytes == 1024 && state.used == 0 && script.polls == 2);
    assert(gs_sha256::update(state,input[1024..]) == 0);
    assert(gs_sha256::finish(state).bytes == gs_sha256::hash(input).bytes);
    meter = gs_work::Meter { remaining: 100000 }; script = Script { status: 1012 };
    assert(gs_sha256::hash_metered(input,meter,script,poll).status == 1012);
    meter = gs_work::Meter { remaining: 1023 }; script = Script { stop: 100 };
    state = gs_sha256::State {};
    assert(gs_sha256::update_metered(state,input,meter,script,poll) == 1011);
    assert(state.bytes == 1023 && meter.remaining == 0);
    meter = gs_work::Meter { remaining: 8193 }; script = Script { stop: 100 };
    let result = gs_sha256::hash_metered(input,meter,script,poll);
    assert(result.status == 0 && result.bytes == gs_sha256::hash(input).bytes && meter.remaining == 0);
    meter = gs_work::Meter { remaining: 100 }; script = Script { stop: 1 };
    state = gs_sha256::State {};
    assert(gs_sha256::finish_metered(state,meter,script,poll).status == 1010 && !state.finalized && state.used == 0);
}

fn nibble(c: u8) -> u8 { return if c <= '9' { c - '0' } else { c - 'a' + 10 }; }
fn expect(digest: gs_sha256::Digest, expected: const u8[:]) {
    assert(digest.status == 0);
    assert(expected.len == 64);
    for i in 32 { assert(digest.bytes[i] == nibble(expected[i * 2]) * 16 + nibble(expected[i * 2 + 1])); }
}
fn main() {
    cancellation();
    expect(gs_sha256::hash(""),"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    expect(gs_sha256::hash("abc"),"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    expect(gs_sha256::hash("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),"248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1");
    var million = gs_sha256::State {};
    for i in 1000000 { assert(gs_sha256::update(million,"a") == 0); }
    expect(gs_sha256::finish(million),"cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0");
    assert(gs_sha256::update(million,"b") == 1016);
    assert(gs_sha256::finish(million).status == 1016);
    for length in 130 {
        var input: u8[130] = [0;130];
        for i in length { input[i] = i as u8; }
        let expected = gs_sha256::hash(input[..length]);
        for split in length + 1 {
            var state = gs_sha256::State {};
            assert(gs_sha256::update(state,input[..split]) == 0);
            assert(gs_sha256::update(state,input[split..length]) == 0);
            let actual = gs_sha256::finish(state);
            assert(actual.status == 0 && actual.bytes == expected.bytes);
        }
    }
    print("SHA-256 known-answer and streaming scenarios passed");
}
