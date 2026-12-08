import goossql from "../../src";
import goossql.value;

fn wide_execution_row() {
    var fields: gs_value::Value[2049] = [gs_value::Value {};2049];
    fields[1024] = gs_value::Value { is_null: false, integer: 41 };
    fields[2048] = gs_value::Value { is_null: false, integer: -17 };
    let measured = gs_value::row_size(fields);
    assert(measured.status == 0);
    var bytes: u8[>..] = [];
    for i in measured.bytes { bytes.push(0); }
    assert(gs_value::encode_row(fields,bytes) == 0);
    let directory = gs_value::validate_directory(bytes);
    assert(directory.status == 0 && directory.fields == 2049);
    let middle = gs_value::decode_field(bytes,directory,1024,gs_value::Type {});
    let last = gs_value::decode_field(bytes,directory,2048,gs_value::Type {});
    assert(middle.status == 0 && !middle.value.is_null && middle.value.integer == 41);
    assert(last.status == 0 && !last.value.is_null && last.value.integer == -17);
    assert(gs_value::decode_field(bytes,directory,2047,gs_value::Type {}).value.is_null);
    bytes[2] = 1;
    assert(gs_value::validate_directory(bytes).status == gs_value::CORRUPT);
    assert(gs_value::row_prefix_size(65536) == -1);
}
fn main() {
    wide_execution_row();
    let int_type = gs_value::Type {};
    let text_type = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let blob_type = gs_value::Type { tag: gs_value::BLOB };
    let values = [
        gs_value::Value { descriptor: int_type, is_null: false, integer: 7 },
        gs_value::Value { descriptor: text_type, is_null: false, bytes: "" },
        gs_value::Value { descriptor: blob_type }
    ];
    assert(gs_value::row_size(values).bytes == 33);
    var row: u8[33] = [255;33];
    assert(gs_value::encode_row(values,row) == 0);
    let expected: u8[33] = [3,0,0,0,8,0,0,0,0,0,0,0,8,0,0,0,8,0,0,0,8,0,0,0,4,7,0,0,0,0,0,0,0];
    assert(row == expected);
    let directory = gs_value::validate_directory(row);
    assert(directory.status == 0 && directory.fields == 3);
    let integer = gs_value::decode_field(row,directory,0,int_type);
    let text = gs_value::decode_field(row,directory,1,text_type);
    let blob = gs_value::decode_field(row,directory,2,blob_type);
    assert(integer.status == 0 && integer.value.integer == 7 && !integer.value.is_null);
    assert(text.status == 0 && !text.value.is_null && text.value.bytes.len == 0);
    assert(blob.status == 0 && blob.value.is_null);
    row[24] = 0x84;
    assert(gs_value::validate_directory(row).status == 1013);
    row[24] = 4;
    row[20] = 7;
    assert(gs_value::validate_directory(row).status == 1013);
    row[20] = 8;
    var trailing: u8[34] = [0;34];
    for i in 33 { trailing[i] = row[i]; }
    assert(gs_value::validate_directory(trailing).status == 1013);
    let malformed: u8[2] = [0xc0,0x80];
    assert(gs_value::decode_scalar(text_type,false,malformed).status == 1013);
    let float_type = gs_value::Type { tag: gs_value::DOUBLE };
    let infinity = binary::f64_of_bits(0x7ff0000000000000);
    assert(gs_value::validate(gs_value::Value { descriptor: float_type, is_null: false, real: infinity }) == 1005);
    var raw: u8[8] = [255;8];
    assert(gs_value::encode_scalar(gs_value::Value { descriptor: float_type, is_null: false, real: -0.0 },raw) == 0);
    for byte in raw { assert(byte == 0); }
    assert(gs_value::decode_scalar(int_type,false,raw[..7]).status == 1013);
    let forged = gs_value::RowDirectory { fields: 9223372036854775807 };
    assert(gs_value::decode_field(row,forged,0,int_type).status == 1013);
    let truncated = gs_value::RowDirectory { fields: 3, bitmap: 24, values: 25 };
    assert(gs_value::decode_field(raw,truncated,0,int_type).status == 1013);
    print("typed row wire codec scenarios passed");
}
