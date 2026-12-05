import goossql from "../../src";
import goossql.key;

fn integer_key(value: i64, expected: const u8[:]) {
    let terms = [gs_key::Term { value: gs_value::Value { is_null: false, integer: value } }];
    var output: u8[9] = [0;9];
    assert(gs_key::encode(terms,output) == 0);
    for i in 9 { assert(output[i] == expected[i]); }
    var scratch: u8[8] = [0;8];
    let decoded = gs_key::decode_term(output,0,gs_value::Type {},false,scratch);
    assert(decoded.status == 0 && decoded.value.integer == value && decoded.next == 9);
}
fn main() {
    integer_key(-9223372036854775808,[1,0,0,0,0,0,0,0,0]);
    integer_key(-1,[1,127,255,255,255,255,255,255,255]);
    integer_key(0,[1,128,0,0,0,0,0,0,0]);
    integer_key(9223372036854775807,[1,255,255,255,255,255,255,255,255]);
    let text_type = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let ascending = [gs_key::Term { value: gs_value::Value { descriptor: text_type, is_null: false, bytes: "a\0b" } }];
    let descending = [gs_key::Term { value: ascending[0].value, descending: true }];
    var asc: u8[7] = [0;7];
    var desc: u8[7] = [0;7];
    assert(gs_key::encode(ascending,asc) == 0);
    assert(gs_key::encode(descending,desc) == 0);
    let golden: u8[7] = [1,97,0,255,98,0,0];
    assert(asc == golden);
    for i in 7 { assert(desc[i] == ~asc[i]); }
    for length in 8 {
        var prefix: u8[7] = [1;7];
        let copied, complete = gs_key::encode_term_prefix(ascending[0],prefix[..length]);
        assert(copied == length && complete == (length == 7) && prefix[..copied] == golden[..copied]);
        let reverse, finished = gs_key::encode_term_prefix(descending[0],prefix[..length]);
        assert(reverse == length && finished == complete && prefix[..reverse] == desc[..reverse]);
    }
    var scratch: u8[1024] = [0;1024];
    let decoded = gs_key::decode_term(desc,0,text_type,true,scratch);
    assert(decoded.status == 0 && decoded.value.bytes.len == 3 && decoded.value.bytes[1] == 0);
    let malformed: u8[4] = [1,0,1,0];
    assert(gs_key::decode_term(malformed,0,text_type,false,scratch).status == 1013);
    let negative_zero: u8[9] = [1,127,255,255,255,255,255,255,255];
    assert(gs_key::decode_term(negative_zero,0,gs_value::Type { tag: gs_value::DOUBLE },false,scratch).status == 1013);
    let oversized: u8[1024] = [97;1024];
    let terms = [gs_key::Term { value: gs_value::Value { descriptor: text_type, is_null: false, bytes: oversized } }];
    assert(gs_key::size(terms).status == 1011);
    for direction in 2 {
        var previous: u8[9] = [0;9];
        for i in 1000 {
            let term = [gs_key::Term { value: gs_value::Value { is_null: false, integer: i - 500 }, descending: direction == 1 }];
            var current: u8[9] = [0;9];
            assert(gs_key::encode(term,current) == 0);
            if i > 0 { assert(gs_key::compare(previous,current) == (if direction == 0 { -1 } else { 1 })); }
            previous = current;
        }
    }
    print("ordered key golden and ordering scenarios passed");
}
