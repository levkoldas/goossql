// A component's concrete root type must survive an opaque alias class. The
// second root's component ordinal does not exist in the first root's layout.
root struct Short { values: u8[>..] = [] }
root struct Long {
    first: u64 = 0, second: u64 = 0, third: u64 = 0, fourth: u64 = 0, fifth: u64 = 0,
    values: u8[>..] = []
}
struct Both { short: Short&, long: Long& }
fn append(short: Short&, long: Long&, values: u8[>..]&) {
    values.push(42);
    assert(short.values.len == 0 && long.values.len == 1);
}
fn forward(owners: Both) { append(owners.short,owners.long,owners.long.values); }
fn main() {
    var short = Short {}; var long = Long {};
    forward(Both { short: short, long: long });
    assert(short.values.len == 0 && long.values.len == 1 && long.values[0] == 42);
    print("compiler concrete root component identity passed");
}
