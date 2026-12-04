import goossql from "../../src";
import goossql.arrow_native;
import arrow_fixture from "../fixtures";

export fn goose_sql_arrow_fixture(native_context: u64, variant: u32,
    schema: gs_arrow_native::Schema&, array: gs_arrow_native::Array&, error: gs_native::Error&) -> i32 {
    var fields: gs_arrow::Field[8] = [gs_arrow::Field { descriptor: gs_value::Type {}, name: "" };8];
    var values: gs_value::Value[32] = [gs_value::Value {};32];
    var blob: u8[2] = [255,0];
    gs_arrow_fixture::fill(fields,values,blob);
    if variant != 0 { values[4].bytes = "changed"; values[1].integer = 11; blob[0] = 7; }
    var columns: gs_arrow::Column[8] = [gs_arrow::Column {};8];
    var meter = gs_work::Meter { remaining: 1000000 };
    var context = gs_work::Pure {};
    let layout = gs_arrow::measure(fields,values,4,columns,1024,meter,context,gs_work::uninterrupted);
    if layout.status != 0 { return layout.status; }
    var payload: u8[1024] = [0;1024];
    let packed = gs_arrow::pack(layout,columns,values,payload[..layout.bytes],gs_ffi::little_endian() != 0,meter,context,gs_work::uninterrupted);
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
