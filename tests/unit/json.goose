import goossql from "../../src";
import goossql.json;
import goossql.work;

fn expect_bytes(actual: const u8[:], expected: const u8[:]) {
    assert(actual.len == expected.len);
    for i in expected.len { assert(actual[i] == expected[i]); }
}
fn accepts(source: const u8[:]) {
    var w = gs_json::JsonWorkspace {};
    let result = gs_json::json_valid(source, w);
    assert(result.status == 0 && result.boolean && !result.is_null);
}
fn rejects(source: const u8[:]) {
    var w = gs_json::JsonWorkspace {};
    let valid = gs_json::json_valid(source, w);
    assert(valid.status == 0 && !valid.boolean && !valid.is_null);
    let query = gs_json::json_query(source, "", w);
    assert(query.status == gs_json::TYPE && query.subcode == gs_json::INVALID_JSON);
}
fn bigint(source: const u8[:], expected: i64) {
    var w = gs_json::JsonWorkspace {};
    let result = gs_json::json_value_bigint(source, "", w);
    assert(result.status == 0 && !result.is_null && result.integer == expected);
}
fn range_error(source: const u8[:]) {
    var w = gs_json::JsonWorkspace {};
    assert(gs_json::json_value_bigint(source, "", w).status == gs_json::RANGE);
}
fn missing(source: const u8[:], pointer: const u8[:]) {
    var w = gs_json::JsonWorkspace {};
    let query = gs_json::json_query(source, pointer, w);
    assert(query.status == 0 && query.is_null);
    let exists = gs_json::json_exists(source, pointer, w);
    assert(exists.status == 0 && !exists.boolean && !exists.is_null);
}
fn bad_pointer(pointer: const u8[:]) {
    var w = gs_json::JsonWorkspace {};
    let result = gs_json::json_query("{}", pointer, w);
    assert(result.status == gs_json::TYPE && result.subcode == gs_json::INVALID_POINTER);
}
fn syntax_corpus() {
    accepts("null");
    accepts(" \r\n\t{\"a\": [true, false, null, -0, 12.30e+2, \"🐦\"]} \n");
    accepts("{\"a\":1,\"A\":2,\"é\":3,\"é\":4}");
    accepts("{\"a\":{\"a\":1},\"b\":{\"a\":2}}");
    accepts("[\"\\u0000\",\"\\uD83D\\uDC26\",\"\\/\\\\\\\"\\b\\f\\n\\r\\t\"]");
    accepts("[0,-0,1,-1,1.0,1e2,1E-2,1e+02]");
    rejects("");
    rejects(" \t\r\n");
    rejects("true false");
    rejects("nullx");
    rejects("[truefalse]");
    rejects("[null,]");
    rejects("{\"a\":1,}");
    rejects("{\"a\" 1}");
    rejects("{\"a\":}");
    rejects("{\"a\":1 \"b\":2}");
    rejects("[1 2]");
    rejects("[[}");
    rejects("{]");
    rejects("[");
    rejects("{");
    rejects("tru");
    rejects("nulL");
    rejects("+1");
    rejects("01");
    rejects("-01");
    rejects(".1");
    rejects("1.");
    rejects("1e");
    rejects("1e+");
    rejects("--1");
    rejects("NaN");
    rejects("Infinity");
    rejects("[0x10]");
    rejects("/*comment*/null");
    rejects("[1,//comment\n2]");
    let vertical_tab: u8[5] = [11,'n','u','l','l'];
    let form_feed: u8[5] = ['n','u','l','l',12];
    rejects(vertical_tab);
    rejects(form_feed);
    rejects("\"unfinished");
    rejects("\"line\nbreak\"");
    rejects("\"\\x00\"");
    rejects("\"\\u0g00\"");
    rejects("\"\\u000\"");
    rejects("\"\\uD800\"");
    rejects("\"\\uDC00\"");
    rejects("\"\\uD800\\u0041\"");
    rejects("\"\\uD800\\uD800\"");
    rejects("\"\\uDC00\\uD800\"");
    rejects("{\"a\":1,\"a\":2}");
    rejects("{\"a\":1,\"\\u0061\":2}");
    rejects("{\"a/b\":1,\"a\\/b\":2}");
    rejects("{\"🐦\":1,\"\\ud83d\\udc26\":2}");
    rejects("{\"\":1,\"\":2}");
    rejects("{\"\\u0000\":1,\"\\u0000\":2}");
    let invalid_utf8: u8[4] = [34,192,128,34];
    rejects(invalid_utf8);
    let surrogate_utf8: u8[5] = [34,237,160,128,34];
    rejects(surrogate_utf8);
    let beyond_unicode: u8[6] = [34,244,144,128,128,34];
    rejects(beyond_unicode);
    let bom: u8[7] = [239,187,191,110,117,108,108];
    rejects(bom);
    let embedded_nul: u8[5] = [34,97,0,98,34];
    rejects(embedded_nul);
    let lone_continuation: u8[3] = [34,128,34];
    rejects(lone_continuation);
}
fn pointer_and_values() {
    var w = gs_json::JsonWorkspace {};
    let source = " \n{\"a/b\":{\"~key\":[null,\"\\uD83D\\uDC26\\n\",true]},\"\":42,\"~1\":7} \t";
    let root = gs_json::json_query(source, "", w);
    assert(root.status == 0 && !root.is_null && root.kind == gs_json::OBJECT);
    expect_bytes(source[root.start..root.end], "{\"a/b\":{\"~key\":[null,\"\\uD83D\\uDC26\\n\",true]},\"\":42,\"~1\":7}");
    let fragment = gs_json::json_query(source, "/a~1b/~0key", w);
    assert(fragment.status == 0 && fragment.kind == gs_json::ARRAY);
    expect_bytes(source[fragment.start..fragment.end], "[null,\"\\uD83D\\uDC26\\n\",true]");
    let string_fragment = gs_json::json_query(source, "/a~1b/~0key/1", w);
    expect_bytes(source[string_fragment.start..string_fragment.end], "\"\\uD83D\\uDC26\\n\"");
    let text = gs_json::json_value_text(source, "/a~1b/~0key/1", w);
    assert(text.status == 0 && !text.is_null);
    expect_bytes(w.text[text.start..text.end], "🐦\n");
    let present_null = gs_json::json_query(source, "/a~1b/~0key/0", w);
    assert(present_null.status == 0 && !present_null.is_null && present_null.kind == gs_json::NULL);
    expect_bytes(source[present_null.start..present_null.end], "null");
    assert(gs_json::json_exists(source, "/a~1b/~0key/0", w).boolean);
    let null_type = gs_json::json_type(source, "/a~1b/~0key/0", w);
    assert(!null_type.is_null);
    expect_bytes(gs_json::type_name(null_type.kind), "null");
    assert(gs_json::json_value_text(source, "/a~1b/~0key/0", w).is_null);
    assert(gs_json::json_value_bigint(source, "/a~1b/~0key/0", w).is_null);
    assert(gs_json::json_number_token(source, "/a~1b/~0key/0", w).is_null);
    assert(gs_json::json_value_boolean(source, "/a~1b/~0key/0", w).is_null);
    let boolean = gs_json::json_value_boolean(source, "/a~1b/~0key/2", w);
    assert(boolean.status == 0 && boolean.boolean);
    assert(!gs_json::json_value_boolean("false", "", w).boolean);
    assert(gs_json::json_value_bigint(source, "/", w).integer == 42);
    assert(gs_json::json_value_bigint(source, "/~01", w).integer == 7);
    assert(gs_json::json_value_text(source, "/", w).subcode == gs_json::JSON_KIND);
    assert(gs_json::json_value_boolean("1", "", w).subcode == gs_json::JSON_KIND);
    assert(gs_json::json_value_bigint("\"123\"", "", w).subcode == gs_json::JSON_KIND);
    assert(gs_json::json_value_boolean("\"true\"", "", w).subcode == gs_json::JSON_KIND);
    missing(source, "/absent");
    missing(source, "/a~1b/~0key/3");
    missing(source, "/a~1b/~0key/01");
    missing(source, "/a~1b/~0key/+1");
    missing(source, "/a~1b/~0key/-1");
    missing(source, "/a~1b/~0key/-");
    missing(source, "/a~1b/~0key/1.0");
    missing(source, "/a~1b/~0key/");
    missing(source, "/a~1b/~0key/99999999999999999999999999999999");
    missing(source, "/a~1b/~0key/0/deeper");
    missing("[]", "/0");
    missing("[0]", "/00");
    missing("{}", "/a//b");
    bad_pointer("#");
    bad_pointer("#/a");
    bad_pointer("a");
    bad_pointer("/~");
    bad_pointer("/~2");
    bad_pointer("/absent/~x");
    let invalid_pointer: u8[2] = [47,255];
    bad_pointer(invalid_pointer);
    let all_validated = gs_json::json_query("{\"found\":1,\"bad\":[0,]}", "/found", w);
    assert(all_validated.status == gs_json::TYPE && all_validated.subcode == gs_json::INVALID_JSON);
    assert(gs_json::json_query("{\"found\":1,\"a\":2,\"\\u0061\":3}", "/found", w).status == gs_json::TYPE);
    assert(gs_json::json_query("1 trailing", "", w).status == gs_json::TYPE);
    let nul = gs_json::json_value_text("\"\\u0000\"", "", w);
    assert(nul.status == 0 && nul.end - nul.start == 1 && w.text[nul.start] == 0);
    assert(gs_json::json_value_bigint("{\"\\u0000\":9}", "/\0", w).integer == 9);
    assert(gs_json::json_value_bigint("{\"é\":9}", "/é", w).integer == 9);
    missing("{\"é\":9}", "/é");
    let whitespace_source = "[ \n {\"x\": 1e+02, \"s\": \"\\u0061\"} \t ]";
    let original = gs_json::json_query(whitespace_source, "/0", w);
    expect_bytes(whitespace_source[original.start..original.end], "{\"x\": 1e+02, \"s\": \"\\u0061\"}");
}
fn retained_workspace_reuse() {
    var w = gs_json::JsonWorkspace {};
    let source = "{\"long_key\":{\"value\":\"abc\"},\"z\":7}";
    let first = gs_json::json_value_text(source,"/long_key/value",w);
    assert(first.status == 0 && !first.is_null);
    expect_bytes(w.text[first.start..first.end],"abc");
    let nodes = w.nodes.len; let text = w.text.len; let token = w.token.len;
    for iteration in 64 {
        assert(gs_json::json_valid("null",w).boolean);
        assert(w.node_count == 1 && w.text_count == 0 && w.token_count == 0);
        let selected = gs_json::json_value_bigint(source,"/z",w);
        assert(selected.status == 0 && selected.integer == 7 && w.token_count == 1);
        let string = gs_json::json_value_text(source,"/long_key/value",w);
        assert(string.status == 0 && !string.is_null);
        expect_bytes(w.text[string.start..string.end],"abc");
        assert(w.nodes.len == nodes && w.text.len == text && w.token.len == token);
    }
    assert(gs_json::json_query("[]","/0",w).is_null);
}
fn exact_numbers() {
    bigint("9007199254740993", 9007199254740993);
    bigint("9007199254740993.0", 9007199254740993);
    bigint("900719925474099300e-2", 9007199254740993);
    bigint("9223372036854775807", 9223372036854775807);
    bigint("-9223372036854775808", -9223372036854775808);
    bigint("9223372036854775807.000", 9223372036854775807);
    bigint("-9223372036854775808e0", -9223372036854775808);
    bigint("1.0", 1);
    bigint("1e2", 100);
    bigint("1000e-3", 1);
    bigint("0.00100e3", 1);
    bigint("-0", 0);
    bigint("-0.000e999999999999999999999999999", 0);
    bigint("0e-999999999999999999999999999", 0);
    bigint("1e0000000000000000000000000000000000000000000000000", 1);
    range_error("9223372036854775808");
    range_error("-9223372036854775809");
    range_error("1.1");
    range_error("1e-1");
    range_error("9007199254740993.1");
    range_error("92233720368547758070");
    range_error("-92233720368547758090");
    range_error("1e9999999999999999999999999999999");
    range_error("1e-9999999999999999999999999999999");
    var w = gs_json::JsonWorkspace {};
    let source = "[-001]";
    assert(gs_json::json_number_token(source, "/0", w).status == gs_json::TYPE);
    let decimal_source = " [ -001.2300e+5 ] ";
    assert(gs_json::json_valid(decimal_source, w).boolean == false);
    let valid_decimal = " [ -0.0012300e+5 ] ";
    let number = gs_json::json_number_token(valid_decimal, "/0", w);
    assert(number.status == 0 && !number.is_null);
    expect_bytes(valid_decimal[number.start..number.end], "-0.0012300e+5");
    assert(number.number.negative && number.number.digits == 3 && number.number.exponent == 0);
    expect_bytes(valid_decimal[number.number.first..number.number.last], "123");
    let across_point = gs_json::json_number_token("12.0300", "", w);
    assert(across_point.number.digits == 4 && across_point.number.exponent == -2);
    expect_bytes("12.0300"[across_point.number.first..across_point.number.last], "12.03");
    let huge = gs_json::json_number_token("1e999999999999999999999999", "", w);
    assert(huge.status == 0 && huge.number.exponent_clamped && huge.number.exponent > 18);
    let tiny = gs_json::json_number_token("1e-999999999999999999999999", "", w);
    assert(tiny.status == 0 && tiny.number.exponent_clamped && tiny.number.exponent < -18);
    accepts("1e9999999999999999999999999999999");
}
fn resource_limits_and_depth() {
    var w = gs_json::JsonWorkspace {};
    var deep: u8[>..] = [];
    for i in 256 { deep.push('['); }
    deep.push('0');
    for i in 256 { deep.push(']'); }
    assert(gs_json::json_valid(deep, w).boolean);
    var pointer: u8[>..] = [];
    for i in 256 { pointer.append("/0"); }
    let leaf = gs_json::json_value_bigint(deep, pointer, w);
    assert(leaf.status == 0 && leaf.integer == 0 && !leaf.is_null);
    var too_deep: u8[>..] = [];
    too_deep.push('[');
    too_deep.append(deep);
    too_deep.push(']');
    assert(gs_json::json_valid(too_deep, w).status == gs_json::LIMIT);
    deep.pop();
    assert(!gs_json::json_valid(deep, w).boolean);
    assert(gs_json::json_valid("[]", w, gs_json::JsonLimits { nesting: 0 }).status == gs_json::LIMIT);
    assert(gs_json::json_valid("0", w, gs_json::JsonLimits { nesting: 0 }).boolean);
    assert(gs_json::json_valid("null", w, gs_json::JsonLimits { document_bytes: 3 }).status == gs_json::LIMIT);
    assert(gs_json::json_valid("[0]", w, gs_json::JsonLimits { nodes: 1 }).status == gs_json::LIMIT);
    assert(gs_json::json_valid("\"ab\"", w, gs_json::JsonLimits { decoded_bytes: 1 }).status == gs_json::LIMIT);
    assert(gs_json::json_valid("0", w, gs_json::JsonLimits { work: 0 }).status == gs_json::LIMIT);
    assert(gs_json::json_valid("0", w, gs_json::JsonLimits { storage_bytes: 8192 }).status == gs_json::LIMIT);
    assert(gs_json::json_valid("null", w, gs_json::JsonLimits { nesting: 257 }).status == gs_json::MISUSE);
    assert(gs_json::json_query("{}", "/long", w, gs_json::JsonLimits { decoded_bytes: 1 }).status == gs_json::LIMIT);
    assert(gs_json::json_query("0", "/a", w, gs_json::JsonLimits { work: 2 }).status == gs_json::LIMIT);
    var wide: u8[>..] = [];
    wide.append("{");
    for i in 16 {
        if i > 0 { wide.push(','); }
        wide.push('"');
        for j in i + 1 { wide.push('a'); }
        wide.append("\":0");
    }
    wide.push('}');
    assert(gs_json::json_valid(wide, w).boolean);
    assert(gs_json::json_valid(wide, w, gs_json::JsonLimits { work: 100 }).status == gs_json::LIMIT);
}
fn sql_nulls() {
    var w = gs_json::JsonWorkspace {};
    let limits = gs_json::JsonLimits {};
    assert(gs_json::json_valid("not JSON", w, limits, true).is_null);
    assert(gs_json::json_query("not JSON", "bad pointer", w, limits, true).is_null);
    assert(gs_json::json_query("not JSON", "bad pointer", w, limits, false, true).is_null);
    assert(gs_json::json_exists("null", "", w, limits, false, true).is_null);
    assert(gs_json::json_type("null", "", w, limits, true).is_null);
    assert(gs_json::json_value_text("null", "", w, limits, true).is_null);
    assert(gs_json::json_value_boolean("null", "", w, limits, true).is_null);
    assert(gs_json::json_value_bigint("null", "", w, limits, true).is_null);
    assert(gs_json::json_number_token("null", "", w, limits, true).is_null);
}
struct CancelScript { polls: i64 = 0, stop: i64 = 2, status: i32 = 1010 }
fn cancel_script(context: CancelScript&) -> i32 {
    context.polls += 1;
    return if context.polls == context.stop { context.status } else { 0 };
}
fn live_cancellation() {
    var w = gs_json::JsonWorkspace {};
    let limits = gs_json::JsonLimits {};
    var source: u8[>..] = [];
    source.push('"');
    for i in 4096 { source.push('a'); }
    source.push('"');
    var meter = gs_work::unlimited();
    var script = CancelScript {};
    assert(gs_json::json_valid_metered(source,w,limits,false,meter,script,cancel_script).status == 1010);
    assert(script.polls == 2 && meter.remaining < 18446744073709551615);
    var pointer: u8[>..] = [];
    pointer.push('/');
    for i in 4096 { pointer.push('a'); }
    assert(gs_json::parse("{}",w).status == 0);
    meter = gs_work::unlimited(); script = CancelScript { status: 1018 };
    assert(gs_json::select_metered("{}",pointer,w,limits,meter,script,cancel_script).status == 1018);
    // Isolate the exact duplicate-name comparison from parsing the long names.
    w.node_count = 2; w.text_count = 8192; w.work_left = limits.work;
    w.nodes[0] = gs_json::JsonNode { kind: gs_json::OBJECT, first: 1 };
    if w.nodes.len < 2 { w.nodes.push(gs_json::JsonNode {}); }
    w.nodes[1] = gs_json::JsonNode { name_start: 0, name_end: 4096 };
    for i in 8192 {
        if i < w.text.len { w.text[i] = 'a'; } else { w.text.push('a'); }
    }
    meter = gs_work::unlimited(); script = CancelScript {};
    assert(gs_json::duplicate_metered(w,0,4096,8192,0,meter,script,cancel_script).status == 1010);
    assert(script.polls == 2);
}
fn main() {
    syntax_corpus();
    pointer_and_values();
    retained_workspace_reuse();
    exact_numbers();
    resource_limits_and_depth();
    sql_nulls();
    live_cancellation();
    print("Strict JSON and pointer regressions passed");
}
