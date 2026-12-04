import .work;
namespace gs_sha256;

// SHA-256 as specified in FIPS 180-4 and RFC 6234 sections 4-6.
// https://www.rfc-editor.org/rfc/rfc6234#section-6.2
// O(n) time, O(1) storage, no allocation; unsigned sums intentionally wrap.
const K: u32[64] = [
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,
    0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,
    0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,
    0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,
    0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,
    0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,
    0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,
    0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,
    0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
];
struct State {
    hash: u32[8] = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
                   0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19],
    pending: u8[64] = [0;64],
    used: i64 = 0,
    bytes: u64 = 0,
    finalized: bool = false
}
struct Digest { status: i32 = 0, bytes: u8[32] = [0;32] }

fn rotate(value: u32, bits: i32) -> u32 { return (value >> bits) | (value << (32 - bits)); }
fn compress(state: State&) {
    var words: u32[64] = [0;64];
    for i in 16 {
        let offset = i * 4;
        words[i] = (state.pending[offset] as u32 << 24) |
                   (state.pending[offset + 1] as u32 << 16) |
                   (state.pending[offset + 2] as u32 << 8) | state.pending[offset + 3] as u32;
    }
    for i in 16..64 {
        let x = words[i - 15];
        let y = words[i - 2];
        let small0 = rotate(x,7) ^ rotate(x,18) ^ (x >> 3);
        let small1 = rotate(y,17) ^ rotate(y,19) ^ (y >> 10);
        words[i] = words[i - 16] + small0 + words[i - 7] + small1;
    }
    var a = state.hash[0]; var b = state.hash[1];
    var c = state.hash[2]; var d = state.hash[3];
    var e = state.hash[4]; var f = state.hash[5];
    var g = state.hash[6]; var h = state.hash[7];
    for i in 64 {
        let big1 = rotate(e,6) ^ rotate(e,11) ^ rotate(e,25);
        let choose = (e & f) ^ (~e & g);
        let t1 = h + big1 + choose + K[i] + words[i];
        let big0 = rotate(a,2) ^ rotate(a,13) ^ rotate(a,22);
        let majority = (a & b) ^ (a & c) ^ (b & c);
        let t2 = big0 + majority;
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    state.hash[0] += a; state.hash[1] += b;
    state.hash[2] += c; state.hash[3] += d;
    state.hash[4] += e; state.hash[5] += f;
    state.hash[6] += g; state.hash[7] += h;
}
fn update_metered<C,Poll>(state: State&, bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if state.finalized { return 1016; }
    if bytes.len as u64 > 2305843009213693951 - state.bytes { return 1011; }
    if bytes.len == 0 && !gs_work::poll(meter,context,Poll) { return meter.status; }
    for byte in bytes {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        state.pending[state.used] = byte;
        state.used += 1;
        if state.used == 64 { compress(state); state.used = 0; }
        state.bytes += 1;
    }
    return 0;
}
fn finish_metered<C,Poll>(state: State&, meter: gs_work::Meter&, context: C&) -> Digest {
    if state.finalized { return Digest { status: 1016 }; }
    // At most two fixed 64-byte blocks, each with 64 compression rounds.
    if !gs_work::spend(meter,context,1,Poll) { return Digest { status: meter.status }; }
    state.pending[state.used] = 0x80;
    state.used += 1;
    if state.used > 56 {
        for i in state.used..64 { state.pending[i] = 0; }
        compress(state);
        state.used = 0;
    }
    for i in state.used..56 { state.pending[i] = 0; }
    let bit_length = state.bytes * 8;
    for i in 8 { state.pending[56 + i] = (bit_length >> ((7 - i) * 8)) as! u8; }
    compress(state);
    state.finalized = true;
    var result = Digest {};
    for i in 8 {
        for j in 4 { result.bytes[i * 4 + j] = (state.hash[i] >> ((3 - j) * 8)) as! u8; }
    }
    return result;
}
fn hash_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> Digest {
    var state = State {};
    let status = update_metered(state,bytes,meter,context,Poll);
    if status != 0 { return Digest { status: status }; }
    return finish_metered(state,meter,context,Poll);
}
fn update(state: State&, bytes: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return update_metered(state,bytes,meter,context,gs_work::uninterrupted);
}
fn finish(state: State&) -> Digest {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return finish_metered(state,meter,context,gs_work::uninterrupted);
}
fn hash(bytes: const u8[:]) -> Digest {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return hash_metered(bytes,meter,context,gs_work::uninterrupted);
}
