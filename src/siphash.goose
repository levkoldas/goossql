import .work;
namespace gs_siphash;

// Aumasson/Bernstein, SipHash-2-4, section 2 (2012-09-18).
// https://cr.yp.to/siphash/siphash-20120918.pdf
// O(bytes) time, O(1) storage, no allocation; unsigned ARX sums wrap by design.
// The caller supplies an adapter-generated runtime secret, never an SQL seed.
struct State {
    v0: u64, v1: u64, v2: u64, v3: u64,
    pending: u64 = 0,
    used: i32 = 0,
    length: u64 = 0,
    finalized: bool = false
}
struct Result { status: i32 = 0, value: u64 = 0 }
fn create(key0: u64, key1: u64) -> State {
    return State { 0x736f6d6570736575 ^ key0, 0x646f72616e646f6d ^ key1,
                   0x6c7967656e657261 ^ key0, 0x7465646279746573 ^ key1 };
}
fn rotate(value: u64, count: i32) -> u64 { return (value << count) | (value >> (64 - count)); }
fn round(state: State&) {
    state.v0 += state.v1; state.v2 += state.v3;
    state.v1 = rotate(state.v1,13); state.v3 = rotate(state.v3,16);
    state.v1 ^= state.v0; state.v3 ^= state.v2;
    state.v0 = rotate(state.v0,32);
    state.v2 += state.v1; state.v0 += state.v3;
    state.v1 = rotate(state.v1,17); state.v3 = rotate(state.v3,21);
    state.v1 ^= state.v2; state.v3 ^= state.v0;
    state.v2 = rotate(state.v2,32);
}
fn compress(state: State&, word: u64) {
    state.v3 ^= word;
    round(state); round(state);
    state.v0 ^= word;
}
fn update_metered<C,Poll>(state: State&, bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if state.finalized { return 1016; }
    if bytes.len as u64 > 18446744073709551615 - state.length { return 1011; }
    if bytes.len == 0 && !gs_work::poll(meter,context,Poll) { return meter.status; }
    for byte in bytes {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        state.pending |= byte as u64 << (state.used * 8);
        state.used += 1;
        if state.used == 8 {
            compress(state,state.pending);
            state.pending = 0;
            state.used = 0;
        }
        state.length += 1;
    }
    return 0;
}
fn finish_metered<C,Poll>(state: State&, meter: gs_work::Meter&, context: C&) -> Result {
    if state.finalized { return Result { status: 1016 }; }
    // The final compression and four rounds form one fixed bounded step.
    if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
    compress(state,state.pending | (state.length << 56));
    state.v2 ^= 255;
    for i in 4 { round(state); }
    state.finalized = true;
    return Result { value: state.v0 ^ state.v1 ^ state.v2 ^ state.v3 };
}
fn hash_metered<C,Poll>(bytes: const u8[:], key0: u64, key1: u64, meter: gs_work::Meter&, context: C&) -> Result {
    var state = create(key0,key1);
    let status = update_metered(state,bytes,meter,context,Poll);
    if status != 0 { return Result { status: status }; }
    return finish_metered(state,meter,context,Poll);
}
fn update(state: State&, bytes: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return update_metered(state,bytes,meter,context,gs_work::uninterrupted);
}
fn finish(state: State&) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return finish_metered(state,meter,context,gs_work::uninterrupted);
}
fn hash(bytes: const u8[:], key0: u64, key1: u64) -> u64 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return hash_metered(bytes,key0,key1,meter,context,gs_work::uninterrupted).value;
}
