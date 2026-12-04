import binary;
import goossql from "../../src";
import goossql.batch;
import goossql.equivalence;

struct Stop { polls: i64 = 0, stop_at: i64 = 3 }
fn stop(context: Stop&) -> i32 {
    context.polls += 1;
    return if context.polls == context.stop_at { 1010 } else { 0 };
}
fn same(a: gs_value::Value, b: gs_value::Value) {
    assert(gs_cast::identical(a.descriptor,b.descriptor));
    let result = gs_equivalence::equal(a,b,gs_equivalence::GROUPING);
    assert(result.status == 0 && result.truth == gs_equivalence::TRUE);
}
fn publish(batch: const gs_batch::Batch&) -> i32 {
    var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
    return gs_batch::publication_metered(batch,meter,pure,gs_work::uninterrupted);
}
fn vectors() {
    let types = [
        gs_value::Type { tag: gs_value::BOOLEAN }, gs_value::Type {},
        gs_value::Type { tag: gs_value::DOUBLE }, gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: 3 },
        gs_value::Type { tag: gs_value::TEXT, collation: 1 }, gs_value::Type { tag: gs_value::BLOB },
        gs_value::Type { tag: gs_value::DATE }, gs_value::Type { tag: gs_value::TIMESTAMP }
    ];
    let numbers: i64[3] = [1,0,1];
    let reals: f64[3] = [1.25,0.0,1.25];
    let spans = [gs_batch::Span { 0,4 },gs_batch::Span { -1,-1 },gs_batch::Span { 0,4 }];
    let valid: u8[1] = [5];
    let dictionary_valid: u8[1] = [1];
    let codes: i64[3] = [0,-9223372036854775808,0];
    let lifetime = [gs_batch::Lifetime { identity: 1 }];
    for descriptor in types {
        var dense = gs_batch::Vector { descriptor: descriptor, rows: 3, validity: valid };
        if descriptor.tag == gs_value::DOUBLE { dense.reals = reals; }
        else if descriptor.tag == gs_value::TEXT || descriptor.tag == gs_value::BLOB {
            dense.spans = spans; dense.bytes = "a\0λ";
        } else { dense.integers = numbers; }
        let columns = [dense];
        let batch = gs_batch::Batch { rows: 3, columns: columns };
        assert(gs_batch::validate(batch) == 0 && publish(batch) == 1);
        assert(gs_batch::value_at(batch,0,1).value.is_null);
        assert(gs_cast::identical(gs_batch::value_at(batch,0,1).value.descriptor,descriptor));
        let scalar = gs_batch::at(dense,0);
        assert(scalar.status == 0);
        let constant = gs_batch::Vector { descriptor: descriptor, rows: 3, encoding: gs_batch::CONSTANT, constant: scalar.value };
        same(gs_batch::at(constant,0).value,scalar.value);
        same(gs_batch::at(constant,2).value,gs_batch::at(dense,2).value);
        let constant_columns = [constant];
        let constant_batch = gs_batch::Batch { rows: 3, columns: constant_columns };
        assert(gs_batch::validate(constant_batch) == 0);
        let null_constant = gs_batch::Vector { descriptor: descriptor, rows: 3, encoding: gs_batch::CONSTANT,
            constant: gs_value::Value { descriptor: descriptor } };
        same(gs_batch::at(null_constant,2).value,gs_batch::at(dense,1).value);
        if descriptor.tag == gs_value::TEXT || descriptor.tag == gs_value::BLOB {
            let dictionary = gs_batch::Vector { descriptor: descriptor, rows: 3, encoding: gs_batch::DICTIONARY,
                validity: valid, spans: spans[..2], bytes: "a\0λ", codes: codes,
                dictionary_validity: dictionary_valid, lifetime: lifetime, identity: 1, generation: 1 };
            let dictionary_columns = [dictionary];
            let dictionary_batch = gs_batch::Batch { rows: 3, columns: dictionary_columns };
            assert(gs_batch::validate(dictionary_batch) == 0);
            for i in 3 { same(gs_batch::at(dictionary,i).value,gs_batch::at(dense,i).value); }
        }
        assert(gs_batch::at(dense,-1).status == 1016 && gs_batch::at(dense,3).status == 1016);
        assert(gs_batch::value_at(batch,1,0).status == 1016);
    }
}
fn selections() {
    let unselected = gs_batch::Selection {};
    let values: i64[4] = [10,20,30,40];
    let column = gs_batch::Vector { rows: 4, integers: values };
    let columns = [column];
    var indices: i64[5] = [3,1,3,0,2];
    let selection = gs_batch::Selection { active: true, indices: indices };
    let batch = gs_batch::Batch { rows: 4, columns: columns, selection: selection };
    assert(gs_batch::validate(batch) == 0);
    let expected: i64[5] = [40,20,40,10,30];
    for i in 5 { assert(gs_batch::value_at(batch,0,i).value.integer == expected[i]); }
    let keep: i64[5] = [1,0,1,1,1];
    let valid: u8[1] = [15];
    let predicate = gs_batch::Vector { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, rows: 5,
        validity: valid, integers: keep };
    let compacted = gs_batch::filter(4,selection,predicate,indices);
    assert(compacted.status == 0 && compacted.rows == 3);
    assert(indices[0] == 3 && indices[1] == 3 && indices[2] == 0);
    let selected = gs_batch::Batch { rows: 4, columns: columns,
        selection: gs_batch::Selection { active: true, indices: indices[..compacted.rows] } };
    assert(gs_batch::validate(selected) == 0 && publish(selected) == 1);
    assert(gs_batch::value_at(selected,0,0).value.integer == 40 && gs_batch::value_at(selected,0,1).value.integer == 40);
    let empty_selection = gs_batch::Selection { active: true };
    let empty = gs_batch::Batch { rows: 4, columns: columns, selection: empty_selection };
    assert(gs_batch::validate(empty) == 0 && publish(empty) == 0);
    assert(gs_batch::value_at(empty,0,0).status == 1016);
    assert(gs_batch::count(4,unselected) == 4 && gs_batch::count(4,empty_selection) == 0);
    let no_rows: i64[0] = [];
    let no_predicate = gs_batch::Vector { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, integers: no_rows };
    var no_output: i64[0] = [];
    assert(gs_batch::filter(4,empty_selection,no_predicate,no_output).rows == 0);
    var all_output: i64[4] = [99;4];
    let no_keep = gs_batch::Vector { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, rows: 4,
        encoding: gs_batch::CONSTANT, constant: gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, is_null: false } };
    let none = gs_batch::filter(4,unselected,no_keep,all_output);
    assert(none.status == 0 && none.rows == 0 && all_output[0] == 99);
    let bad: i64[1] = [4];
    let bad_selection = gs_batch::Selection { active: true, indices: bad };
    assert(gs_batch::physical_row(4,bad_selection,0).status == 1016);
    let bad_batch = gs_batch::Batch { rows: 4, columns: columns, selection: bad_selection };
    assert(gs_batch::validate(bad_batch) == 1016);
    let inactive_with_indices = gs_batch::Selection { indices: bad };
    assert(gs_batch::physical_row(4,inactive_with_indices,0).status == 1016);
    let all_true: i64[4] = [1;4];
    let true_predicate = gs_batch::Vector { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, rows: 4, integers: all_true };
    assert(gs_batch::filter(4,unselected,true_predicate,all_output[..3]).status == 1016);
    assert(gs_batch::filter(4,unselected,column,all_output).status == 1004);
}
fn invalid_shapes_and_domains() {
    let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    var lifetime = [gs_batch::Lifetime { identity: 7 }];
    var codes: i64[3] = [0,1,2];
    let spans = [gs_batch::Span { 0,0 },gs_batch::Span { -1,-1 },gs_batch::Span { 0,2 }];
    let dict_valid: u8[1] = [5];
    var vector = gs_batch::Vector { descriptor: text, rows: 3, encoding: gs_batch::DICTIONARY,
        spans: spans, bytes: "λ", codes: codes, dictionary_validity: dict_valid, lifetime: lifetime, identity: 7, generation: 1 };
    let columns = [vector];
    let dictionary_batch = gs_batch::Batch { rows: 3, columns: columns };
    assert(gs_batch::validate(dictionary_batch) == 0);
    assert(!gs_batch::at(vector,0).value.is_null && gs_batch::at(vector,0).value.bytes.len == 0);
    assert(gs_batch::at(vector,1).value.is_null && !gs_batch::at(vector,2).value.is_null);
    codes[0] = -1;
    assert(gs_batch::at(vector,0).status == 1016);
    var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
    assert(gs_batch::validate_vector_metered(vector,meter,pure,gs_work::uninterrupted) == 1016);
    codes[0] = 3;
    assert(gs_batch::at(vector,0).status == 1016);
    let null_row: u8[1] = [6];
    vector.validity = null_row;
    assert(gs_batch::at(vector,0).status == 0 && gs_batch::at(vector,0).value.is_null);
    assert(gs_batch::validate_vector_metered(vector,meter,pure,gs_work::uninterrupted) == 0);
    lifetime[0].generation = 2;
    assert(gs_batch::at(vector,0).status == 1016);
    vector.generation = 2;
    assert(gs_batch::at(vector,0).status == 0);
    lifetime[0].active = false;
    assert(gs_batch::shape(vector) == 1016);
    lifetime[0].active = true;
    let tail: u8[1] = [0x86];
    vector.validity = tail;
    assert(gs_batch::shape(vector) == 1016);
    vector.validity = null_row; vector.dictionary_validity = tail;
    assert(gs_batch::shape(vector) == 1016);
    let truncated: u8[2] = [0,0];
    assert(!gs_batch::bitmap_shape(truncated,3));
    assert(gs_batch::bitmap_shape("",0));
    let full: u8[1] = [255];
    assert(gs_batch::bitmap_shape(full,8) && !gs_batch::bitmap_shape(full,7));
    let numbers: i64[1] = [2];
    var numeric = gs_batch::Vector { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, rows: 1, integers: numbers };
    assert(gs_batch::validate_vector_metered(numeric,meter,pure,gs_work::uninterrupted) == 1005);
    numeric.rows = 2;
    assert(gs_batch::shape(numeric) == 1016);
    numeric.rows = 1025;
    assert(gs_batch::shape(numeric) == 1016);
    numeric.rows = 1; numeric.encoding = 3;
    assert(gs_batch::shape(numeric) == 1016);
    numeric.encoding = gs_batch::DICTIONARY;
    assert(gs_batch::shape(numeric) == 1004);
    let decimal = gs_value::Type { tag: gs_value::DECIMAL, precision: 2, scale: 1 };
    let hundred: i64[1] = [100];
    let decimal_vector = gs_batch::Vector { descriptor: decimal, rows: 1, integers: hundred };
    assert(gs_batch::validate_vector_metered(decimal_vector,meter,pure,gs_work::uninterrupted) == 1005);
    let bad_date: i64[1] = [3652059];
    let date_vector = gs_batch::Vector { descriptor: gs_value::Type { tag: gs_value::DATE }, rows: 1, integers: bad_date };
    assert(gs_batch::validate_vector_metered(date_vector,meter,pure,gs_work::uninterrupted) == 1005);
    let bad_time: i64[1] = [-62135596800000001];
    let time_vector = gs_batch::Vector { descriptor: gs_value::Type { tag: gs_value::TIMESTAMP }, rows: 1, integers: bad_time };
    assert(gs_batch::validate_vector_metered(time_vector,meter,pure,gs_work::uninterrupted) == 1005);
    let bad_real = [binary::f64_of_bits(0x7ff0000000000000)];
    let real_vector = gs_batch::Vector { descriptor: gs_value::Type { tag: gs_value::DOUBLE }, rows: 1, reals: bad_real };
    assert(gs_batch::validate_vector_metered(real_vector,meter,pure,gs_work::uninterrupted) == 1005);
    let bad_text: u8[2] = [0xc0,0x80];
    let one_span = [gs_batch::Span { 0,2 }];
    let text_vector = gs_batch::Vector { descriptor: text, rows: 1, spans: one_span, bytes: bad_text };
    assert(gs_batch::validate_vector_metered(text_vector,meter,pure,gs_work::uninterrupted) == 1004);
    let bad_span = [gs_batch::Span { 9223372036854775807,1 }];
    let out_of_bounds = gs_batch::Vector { descriptor: text, rows: 1, spans: bad_span };
    assert(gs_batch::at(out_of_bounds,0).status == 1016);
    let wrong_constant = gs_batch::Vector { descriptor: decimal, rows: 1, encoding: gs_batch::CONSTANT,
        constant: gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DECIMAL, precision: 2, scale: 0 } } };
    assert(gs_batch::shape(wrong_constant) == 1004);
    let extra = gs_batch::Vector { rows: 1, encoding: gs_batch::CONSTANT, integers: numbers };
    assert(gs_batch::shape(extra) == 1016);
    let mismatch = [gs_batch::Vector {}];
    let mismatched_batch = gs_batch::Batch { rows: 1, columns: mismatch };
    assert(gs_batch::validate(mismatched_batch) == 1016);
    let empty_batch = gs_batch::Batch { columns: mismatch[..0] };
    assert(publish(empty_batch) == 0);
}
fn lengths_and_memo() {
    let unselected = gs_batch::Selection {};
    let empty_selected = gs_batch::Selection { active: true };
    let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    var lifetime = [gs_batch::Lifetime { identity: 8 }];
    let spans = [gs_batch::Span { 0,7 },gs_batch::Span { 0,0 },gs_batch::Span { -1,-1 }];
    let codes: i64[10] = [0,0,1,2,0,-1,0,1,0,0];
    let row_valid: u8[2] = [223,3];
    let dict_valid: u8[1] = [3];
    var dictionary = gs_batch::Vector { descriptor: text, rows: 10, encoding: gs_batch::DICTIONARY,
        validity: row_valid, spans: spans, bytes: "aλ🙂", codes: codes, dictionary_validity: dict_valid, lifetime: lifetime, identity: 8, generation: 1 };
    var memo_lengths: i64[3] = [-1;3]; var ready: u8[3] = [255;3];
    var memo = gs_batch::LengthMemo { lengths: memo_lengths, ready: ready };
    var output: i64[10] = [-1;10]; var bitmap: u8[2] = [255;2];
    var meter = gs_work::Meter { remaining: 10000 }; var pure = gs_work::Pure {};
    let result = gs_batch::length_metered(dictionary,unselected,memo,output,bitmap,meter,pure,gs_work::uninterrupted);
    assert(result.status == 0 && result.rows == 10);
    let expected: i64[10] = [3,3,0,0,3,0,3,0,3,3];
    assert(output == expected && bitmap[0] == 215 && bitmap[1] == 3);
    assert(ready[0] == 1 && ready[1] == 1 && ready[2] == 0 && memo_lengths[0] == 3);
    // Exactly 3 reset steps + 2 bitmap bytes + 10 lanes + 7 decoded bytes.
    assert(meter.remaining == 9978);
    meter = gs_work::Meter { remaining: 12 };
    assert(gs_batch::length_metered(dictionary,unselected,memo,output,bitmap,meter,pure,gs_work::uninterrupted).status == 0);
    assert(meter.remaining == 0);
    lifetime[0].generation = 2;
    assert(gs_batch::length(dictionary,unselected,memo,output,bitmap).status == 1016);
    dictionary.generation = 2; dictionary.bytes = "abcdefg";
    assert(gs_batch::length(dictionary,unselected,memo,output,bitmap).status == 0 && output[0] == 7);
    gs_batch::invalidate(memo);
    assert(memo.identity == 0 && memo.generation == 0);
    meter = gs_work::Meter { remaining: 21 };
    assert(gs_batch::length_metered(dictionary,unselected,memo,output,bitmap,meter,pure,gs_work::uninterrupted).status == 1011);
    // A completed memo entry survives an interrupted output; no result is published.
    assert(memo.identity == 8 && ready[0] == 1);
    lifetime[0].active = false;
    assert(gs_batch::length(dictionary,unselected,memo,output,bitmap).status == 1016);
    lifetime[0].active = true; lifetime[0].identity = 9;
    assert(gs_batch::length(dictionary,unselected,memo,output,bitmap).status == 1016);
    dictionary.identity = 9;
    dictionary.bytes = "aλ🙂";
    assert(gs_batch::length(dictionary,unselected,memo,output,bitmap).status == 0 && output[0] == 3 && memo.identity == 9);
    let selected_indices: i64[3] = [8,2,3];
    let selection = gs_batch::Selection { active: true, indices: selected_indices };
    var three: i64[3] = [-1;3]; var valid_three: u8[1] = [255];
    assert(gs_batch::length(dictionary,selection,memo,three,valid_three).status == 0);
    assert(three[0] == 3 && three[1] == 0 && three[2] == 0 && valid_three[0] == 3);
    let dense_spans = [gs_batch::Span { 0,7 },gs_batch::Span { 0,7 },gs_batch::Span { 0,0 }];
    let dense = gs_batch::Vector { descriptor: text, rows: 3, spans: dense_spans, bytes: "aλ🙂" };
    assert(gs_batch::length(dense,unselected,memo,three,valid_three).status == 0);
    assert(three[0] == 3 && three[1] == 3 && three[2] == 0 && valid_three[0] == 7);
    let constant = gs_batch::Vector { descriptor: text, rows: 3, encoding: gs_batch::CONSTANT,
        constant: gs_value::Value { descriptor: text, is_null: false, bytes: "aλ🙂" } };
    meter = gs_work::Meter { remaining: 11 };
    assert(gs_batch::length_metered(constant,unselected,memo,three,valid_three,meter,pure,gs_work::uninterrupted).status == 0 && meter.remaining == 0);
    assert(three[0] == 3 && three[1] == 3 && three[2] == 3);
    let blob_type = gs_value::Type { tag: gs_value::BLOB };
    let blob = gs_batch::Vector { descriptor: blob_type, rows: 3, spans: dense_spans, bytes: "aλ🙂" };
    assert(gs_batch::length(blob,unselected,memo,three,valid_three).status == 0 && three[0] == 7 && three[2] == 0);
    var blob_dictionary = dictionary;
    blob_dictionary.descriptor = blob_type;
    assert(gs_batch::length(blob_dictionary,unselected,memo,output,bitmap).status == 0);
    assert(output[0] == 7 && output[2] == 0 && bitmap[0] == 215 && bitmap[1] == 3);
    let null_constant = gs_batch::Vector { descriptor: text, rows: 3, encoding: gs_batch::CONSTANT,
        constant: gs_value::Value { descriptor: text } };
    assert(gs_batch::length(null_constant,unselected,memo,three,valid_three).status == 0 && valid_three[0] == 0 && three[0] == 0);
    var empty_output: i64[0] = []; var empty_bitmap: u8[0] = [];
    assert(gs_batch::length(dictionary,empty_selected,memo,empty_output,empty_bitmap).status == 0);
    assert(gs_batch::length(dense,unselected,memo,three,empty_bitmap).status == 1016);
    var small_lengths: i64[1] = [0]; var small_ready: u8[1] = [0];
    var small_memo = gs_batch::LengthMemo { lengths: small_lengths, ready: small_ready };
    assert(gs_batch::length(dictionary,unselected,small_memo,output,bitmap).status == 1016);
    let mixed_bytes: u8[2] = ['a',255];
    let mixed_spans = [gs_batch::Span { 0,1 },gs_batch::Span { 1,1 }];
    let mixed = gs_batch::Vector { descriptor: text, rows: 2, spans: mixed_spans, bytes: mixed_bytes };
    let first: i64[1] = [0];
    let first_selection = gs_batch::Selection { active: true, indices: first };
    assert(gs_batch::length(mixed,first_selection,memo,three[..1],valid_three).status == 0);
    assert(three[0] == 1 && valid_three[0] == 1);
    assert(gs_batch::length(mixed,unselected,memo,three[..2],valid_three).status == 1004);
}
fn admission() {
    var fill = gs_batch::Fill {};
    let targets = gs_batch::Targets { rows: 3, bytes: 100, hard_rows: 4, capacity: 1000 };
    assert(gs_batch::admit(fill,targets,60,10).accepted);
    let full = gs_batch::admit(fill,targets,41,10);
    assert(full.status == 0 && full.full && !full.accepted && fill.rows == 1 && fill.bytes == 60 && fill.capacity == 10);
    assert(gs_batch::admit(fill,targets,40,990).accepted);
    assert(fill.rows == 2 && fill.bytes == 100 && fill.capacity == 1000);
    assert(gs_batch::admit(fill,targets,0,0).full);
    fill = gs_batch::Fill {};
    assert(gs_batch::admit(fill,targets,101,1000).accepted && fill.rows == 1 && fill.bytes == 101);
    assert(gs_batch::admit(fill,targets,0,0).full && fill.rows == 1);
    fill = gs_batch::Fill {};
    assert(gs_batch::admit(fill,targets,101,1001).status == 1011 && fill.rows == 0);
    assert(gs_batch::admit(fill,targets,gs_value::MAX_ROW_BYTES + 1,1).status == 1011);
    assert(gs_batch::admit(fill,targets,gs_value::MAX_ROW_BYTES,1000).accepted);
    fill = gs_batch::Fill {};
    let one = gs_batch::Targets { rows: 1, hard_rows: 1, bytes: 1, capacity: 0 };
    assert(gs_batch::admit(fill,one,2,0).accepted && gs_batch::admit(fill,one,0,0).full);
    fill = gs_batch::Fill {};
    let max_rows = gs_batch::Targets { bytes: 1000000, capacity: 0 };
    for i in 1024 { assert(gs_batch::admit(fill,max_rows,0,0).accepted); }
    assert(fill.rows == 1024 && gs_batch::admit(fill,max_rows,0,0).full);
    let too_many_rows = gs_batch::Targets { rows: gs_batch::MAX_ROWS + 1 };
    assert(gs_batch::admit(fill,too_many_rows,0,0).status == 1016);
    fill = gs_batch::Fill {};
    let zero_rows = gs_batch::Targets { rows: 0 };
    assert(gs_batch::admit(fill,zero_rows,0,0).status == 1016);
    assert(gs_batch::admit(fill,targets,-1,0).status == 1016);
}
fn cancellation() {
    let unselected = gs_batch::Selection {};
    let text = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
    let bytes: u8[8192] = ['x';8192];
    let spans = [gs_batch::Span { 0,8192 }];
    let codes: i64[2] = [0,0];
    var lifetime = [gs_batch::Lifetime { identity: 20 }];
    let dictionary = gs_batch::Vector { descriptor: text, rows: 2, encoding: gs_batch::DICTIONARY,
        spans: spans, bytes: bytes, codes: codes, lifetime: lifetime, identity: 20, generation: 1 };
    var lengths: i64[1] = [-1]; var ready: u8[1] = [255];
    var memo = gs_batch::LengthMemo { lengths: lengths, ready: ready };
    var output: i64[2] = [-1;2]; var bitmap: u8[1] = [255];
    var meter = gs_work::Meter { remaining: 1000000 }; var context = Stop {};
    let cancelled = gs_batch::length_metered(dictionary,unselected,memo,output,bitmap,meter,context,stop);
    assert(cancelled.status == 1010 && cancelled.rows == 0 && context.polls == 3);
    assert(meter.remaining < 1000000 && meter.remaining > 990000 && ready[0] == 0 && lengths[0] == -1);
    assert(output[1] == -1);
    assert(gs_batch::length(dictionary,unselected,memo,output,bitmap).status == 0 && output[0] == 8192 && output[1] == 8192);
    let columns = [dictionary];
    meter = gs_work::Meter { remaining: 1000000 }; context = Stop {};
    let batch = gs_batch::Batch { rows: 2, columns: columns };
    assert(gs_batch::validate_metered(batch,meter,context,stop) == 1010 && context.polls == 3);
    let keep: i64[1024] = [1;1024]; var indices: i64[1024] = [-1;1024];
    let predicate = gs_batch::Vector { descriptor: gs_value::Type { tag: gs_value::BOOLEAN }, rows: 1024, integers: keep };
    meter = gs_work::Meter { remaining: 1000000, interval: 128 }; context = Stop {};
    let filtered = gs_batch::filter_metered(1024,unselected,predicate,indices,meter,context,stop);
    assert(filtered.status == 1010 && filtered.rows == 0 && indices[0] == 0 && indices[1023] == -1 && context.polls == 3);
    meter = gs_work::Meter { remaining: 1000 }; context = Stop { stop_at: 1 };
    let empty_batch = gs_batch::Batch { columns: columns[..0] };
    assert(gs_batch::publication_metered(empty_batch,meter,context,stop) == 1010);
}
fn configurable_batch_rows() {
    let values: i64[2048] = [7;2048];
    let vector = gs_batch::Vector { rows: 2048, integers: values };
    let columns = [vector];
    let batch = gs_batch::Batch { rows: 2048, columns: columns };
    assert(gs_batch::validate(batch) == 0 && publish(batch) == 1);
    assert(gs_batch::value_at(batch,0,2047).value.integer == 7);
    var fill = gs_batch::Fill {};
    let targets = gs_batch::Targets { rows: 2048, hard_rows: 2048, bytes: 1000000, capacity: 0 };
    for i in 2048 { assert(gs_batch::admit(fill,targets,0,0).accepted); }
    assert(fill.rows == 2048 && gs_batch::admit(fill,targets,0,0).full);
}
fn main() {
    vectors(); selections(); invalid_shapes_and_domains(); lengths_and_memo(); admission(); cancellation(); configurable_batch_rows();
    print("bounded borrowed batches, encodings, selections, LENGTH memo, admission and live cancellation scenarios passed");
}
