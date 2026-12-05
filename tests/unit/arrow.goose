import binary;
import goossql from "../../src";
import goossql.arrow;
import arrow_fixture from "../fixtures";

struct Stop { polls: i64 = 0 }
fn stop(context: Stop&) -> i32 {
    context.polls += 1;
    return if context.polls == 3 { 1010 } else { 0 };
}
fn formats(little: bool) {
    var fields: gs_arrow::Field[8] = [gs_arrow::Field { descriptor: gs_value::Type {}, name: "" };8];
    var cells: gs_arrow::Cell[32] = [gs_arrow::Cell {};32];
    let data: u8[10] = [97,0,206,187,240,159,153,130,255,0];
    gs_arrow_fixture::fill(fields,cells,4);
    let input = gs_arrow::Input { cells: cells, data: data };
    var columns: gs_arrow::Column[8] = [gs_arrow::Column {};8];
    var meter = gs_work::Meter { remaining: 1000000 };
    var context = gs_work::Pure {};
    let layout = gs_arrow::measure(fields,input,4,columns,1024,meter,context,gs_work::uninterrupted);
    assert(layout.status == 0 && layout.rows == 4 && layout.fields == 8);
    var buffer: u8[1024] = [170;1024];
    assert(gs_arrow::pack(layout,columns,input,buffer[..layout.bytes],little,meter,context,gs_work::uninterrupted) == 0);
    for column in columns { assert(column.null_count == 1 && buffer[column.validity.offset] == 13); }
    assert(buffer[columns[0].data.offset] == 9);
    let ints = buffer[columns[1].data.offset..];
    assert((if little { binary::u64le(ints,0) } else { binary::u64be(ints,0) }) == 0x8000000000000000);
    assert((if little { binary::u64le(ints,8) } else { binary::u64be(ints,8) }) == 0);
    assert((if little { binary::u64le(ints,16) } else { binary::u64be(ints,16) }) == 0x7fffffffffffffff);
    let reals = buffer[columns[2].data.offset..];
    assert((if little { binary::u64le(reals,0) } else { binary::u64be(reals,0) }) == 0x8000000000000000);
    let decimals = buffer[columns[3].data.offset..];
    for i in 8 { assert(decimals[if little { 8 + i } else { i }] == 255); }
    for i in 16 { assert(decimals[16 + i] == 0); }
    assert(decimals[48 + (if little { 0 } else { 15 })] == 1);
    let text_offsets = buffer[columns[4].offsets.offset..];
    let expected = [0 as u32,4,4,4,8];
    for i in 5 { assert((if little { binary::u32le(text_offsets,i * 4) } else { binary::u32be(text_offsets,i * 4) }) == expected[i]); }
    let text = buffer[columns[4].data.offset..columns[4].data.offset + columns[4].data.length];
    assert(text == "a\0λ🙂");
    let dates = buffer[columns[6].data.offset..];
    assert((if little { binary::u32le(dates,0) } else { binary::u32be(dates,0) }) as! i32 == -719162);
    assert((if little { binary::u32le(dates,8) } else { binary::u32be(dates,8) }) == 2932896);
    assert((if little { binary::u32le(dates,12) } else { binary::u32be(dates,12) }) == 0);
    let timestamps = buffer[columns[7].data.offset..];
    assert((if little { binary::u64le(timestamps,0) } else { binary::u64be(timestamps,0) }) as! i64 == -62135596800000000);
    assert((if little { binary::u64le(timestamps,16) } else { binary::u64be(timestamps,16) }) == 253402300799999999);
    fields[0].nullable = false;
    assert(gs_arrow::measure(fields,input,4,columns,1024,meter,context,gs_work::uninterrupted).status == 1016);
    fields[0].nullable = true;
    assert(gs_arrow::measure(fields,input,4,columns,1,meter,context,gs_work::uninterrupted).status == 1011);
    cells[0].integer = 2;
    assert(gs_arrow::measure(fields,gs_arrow::Input { cells: cells, data: data },4,columns,1024,meter,context,gs_work::uninterrupted).status == 1005);
}
fn cancellation() {
    let descriptor = gs_value::Type { tag: gs_value::BLOB };
    let fields = [gs_arrow::Field { descriptor: descriptor, name: "payload" }];
    let bytes: u8[8193] = [42;8193];
    let cells = [gs_arrow::Cell { descriptor: descriptor, is_null: false, count: bytes.len }];
    let input = gs_arrow::Input { cells: cells, data: bytes };
    var columns: gs_arrow::Column[1] = [gs_arrow::Column {};1];
    var meter = gs_work::Meter { remaining: 1000000 };
    var pure = gs_work::Pure {};
    let layout = gs_arrow::measure(fields,input,1,columns,10000,meter,pure,gs_work::uninterrupted);
    assert(layout.status == 0);
    var buffer: u8[10000] = [170;10000];
    meter = gs_work::Meter { remaining: 1000000 };
    var context = Stop {};
    assert(gs_arrow::pack(layout,columns,input,buffer[..layout.bytes],true,meter,context,stop) == 1010);
    assert(context.polls == 3 && meter.remaining > 0);
    assert(buffer[columns[0].data.offset] == 42 && buffer[columns[0].data.offset + 1024] == 170);
}
fn main() {
    formats(true); formats(false); cancellation();
    print("Arrow scalar conversion, native endian, NULL and bounded cancellation scenarios passed");
}
