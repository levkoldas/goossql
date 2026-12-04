import goossql from "../../src";
import goossql.lexer;

fn accepts(source: const u8[:], expected: i32[:]) {
    var tokens: gs_lexer::Token[>..] = [];
    let result = gs_lexer::lex(source, tokens, gs_lexer::LexLimits {});
    assert(result.status == 0);
    assert(tokens.len == expected.len);
    for i in expected.len { assert(tokens[i].kind == expected[i]); }
}
fn rejects(source: const u8[:], start: i64, end: i64) {
    var tokens: gs_lexer::Token[>..] = [];
    let result = gs_lexer::lex(source, tokens, gs_lexer::LexLimits {});
    assert(result.status == 1001);
    assert(result.start == start && result.end == end);
}
fn main() {
    accepts("SELECT :x, ?, 1, 1.25, 2e-3; --done", [256,264,44,263,44,260,44,261,44,262,59,0]);
    accepts("\"a\"\"b\",'it''s',X'00ff', <= >= <> != ||", [257,44,258,44,259,44,265,266,267,267,268,0]);
    accepts("/* non /* nesting */ SELECT .5,1. -- end", [256,261,44,261,0]);
    accepts("'🐦' /* UTF8 */", [258,0]);
    rejects("\"\"",0,2);
    rejects("'unfinished",0,11);
    rejects("/* open",0,7);
    rejects("X'0'",0,4);
    rejects("X'gg'",2,3);
    rejects("1e+",0,3);
    rejects("12abc",0,3);
    rejects(":0",0,1);
    rejects("!",0,1);
    rejects("'a\0b'",2,3);
    var invalid: u8[2] = [192,128];
    rejects(invalid,0,1);
    var tokens: gs_lexer::Token[>..] = [];
    let small = gs_lexer::LexLimits { identifier_bytes: 2 };
    assert(gs_lexer::lex("abc",tokens,small).status == 1011);
    var decoded: gs_lexer::Token[>..] = [];
    assert(gs_lexer::lex("'a''b' X'00ff01' \"a\"\"b\" '🐦'",decoded,gs_lexer::LexLimits {}).status == 0);
    assert(decoded[0].decoded_bytes == 3 && decoded[1].decoded_bytes == 3);
    assert(decoded[2].decoded_bytes == 3 && decoded[3].decoded_bytes == 4);
    assert(decoded[4].decoded_bytes == 0);
    print("SQL lexical scenarios passed");
}
