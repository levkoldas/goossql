import goossql from "../../src";
import goossql.arrow;
namespace gs_arrow_fixture;

fn name(column: i64) -> const u8[:] {
    if column == 0 { return "flag"; }
    if column == 1 { return "integer"; }
    if column == 2 { return "real"; }
    if column == 3 { return "amount"; }
    if column == 4 { return "text"; }
    if column == 5 { return "blob"; }
    if column == 6 { return "day"; }
    return "instant";
}
// Slab layout is [first text][second text][first BLOB], reusing the first
// BLOB byte for the final row. Exercise spans that aren't in cell order.
fn fill(fields: gs_arrow::Field[:], values: gs_arrow::Cell[:], first_text: i64) {
    assert(fields.len == 8 && values.len == 32);
    for c in 8 {
        let descriptor = gs_value::Type { tag: (c + 1) as u16,
            precision: if c == 3 { 18 } else { 0 }, scale: if c == 3 { 2 } else { 0 },
            collation: if c == 4 { 1 } else { 0 } };
        fields[c] = gs_arrow::Field { descriptor: descriptor, name: name(c) };
        for r in 4 { values[r * 8 + c] = gs_arrow::Cell { descriptor: descriptor, is_null: r == 1 }; }
    }
    values[0].integer = 1; values[1].integer = -9223372036854775808;
    values[2].real = -0.0; values[3].integer = -999999999999999999;
    values[4].count = first_text; values[5].start = first_text + 4; values[5].count = 2;
    values[6].integer = 0; values[7].integer = -62135596800000000;
    values[17].integer = 9223372036854775807; values[18].real = 1.25;
    values[22].integer = 3652058; values[23].integer = 253402300799999999;
    values[24].integer = 1; values[25].integer = -1; values[27].integer = 1;
    values[28].start = first_text; values[28].count = 4;
    values[29].start = first_text + 4; values[29].count = 1; values[30].integer = 719162;
}
