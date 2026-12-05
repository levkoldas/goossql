import goossql from "../../src";
import goossql.arrow_native;
import arrow_fixture from "../fixtures";

export fn goose_sql_arrow_fixture(native_context: u64, variant: u32,
    schema: gs_arrow_native::Schema&, array: gs_arrow_native::Array&, error: gs_native::Error&) -> i32 {
    var fields: gs_arrow::Field[8] = [gs_arrow::Field { descriptor: gs_value::Type {}, name: "" };8];
    var cells: gs_arrow::Cell[32] = [gs_arrow::Cell {};32];
    let original: u8[10] = [97,0,206,187,240,159,153,130,255,0];
    let changed: u8[13] = [99,104,97,110,103,101,100,240,159,153,130,7,0];
    let input = gs_arrow::Input { cells: cells, data: if variant == 0 { original[..] } else { changed[..] } };
    gs_arrow_fixture::fill(fields,cells,input.data.len - 6);
    if variant != 0 { cells[1].integer = 11; }
    var columns: gs_arrow::Column[8] = [gs_arrow::Column {};8];
    var meter = gs_work::Meter { remaining: 1000000 };
    var context = gs_work::Pure {};
    let layout = gs_arrow::measure(fields,input,4,columns,1024,meter,context,gs_work::uninterrupted);
    if layout.status != 0 { return layout.status; }
    var payload: u8[1024] = [0;1024];
    let packed = gs_arrow::pack(layout,columns,input,payload[..layout.bytes],gs_ffi::little_endian() != 0,meter,context,gs_work::uninterrupted);
    if packed != 0 { return packed; }
    var raw: gs_arrow_native::Column[8] = [gs_arrow_native::Column {};8];
    let marshalled = gs_arrow_native::marshal(fields,layout,columns,payload[..layout.bytes],raw,meter,context,gs_work::uninterrupted);
    if marshalled != 0 { return marshalled; }
    let batch = gs_arrow_native::batch(4,raw);
    var required = gs_arrow_native::Capacity {};
    let status = gs_arrow_native::required(batch,required,error);
    if status != 0 { return status; }
    return gs_arrow_native::export_reserved(native_context,batch,required.total_bytes,33554432,schema,array,error);
}
