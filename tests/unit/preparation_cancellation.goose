import goossql from "../../src";
import goossql.binder;

const NO_COLUMNS: gs_binder::ColumnBinding[0] = [];
const NO_MAPPINGS: gs_binder::NodeColumn[0] = [];
const ALLOWANCE: u64 = 10000000;
struct Script { calls: u64 = 0, stop_at: u64 = 18446744073709551615, status: i32 = 1010 }
fn poll(context: Script&) -> i32 {
    context.calls += 1;
    return if context.calls >= context.stop_at { context.status } else { 0 };
}
fn child(ast: gs_parser::Ast&, id: i64, ordinal: i64) -> i64 {
    var edge = ast.nodes[id].first;
    for i in ordinal { assert(edge >= 0); edge = ast.edges[edge].next; }
    assert(edge >= 0); return ast.edges[edge].child;
}
fn selected(ast: gs_parser::Ast&, ordinal: i64 = 0) -> i64 {
    let items = child(ast,child(ast,ast.statement,0),0);
    return child(ast,child(ast,items,ordinal),0);
}
fn lexical_scans() {
    // The first pass validates all UTF-8. Cancellation is deliberately later,
    // after SELECT has been emitted and the scanner has entered each payload.
    let prefixes: const u8[:][7] = ["SELECT --", "SELECT /*", "SELECT '", "SELECT \"", "SELECT ", "SELECT :", "SELECT X'"];
    let suffixes: const u8[:][7] = ["\n1", "*/1", "'", "\"", "", "", "'"];
    for mode in prefixes.len {
        var source: u8[>..] = [];
        source.append(prefixes[mode]);
        for i in 8192 { source.push(if mode == 6 { '0' } else { 'a' }); }
        source.append(suffixes[mode]);
        var ast = gs_parser::Ast {};
        var meter = gs_work::Meter { remaining: ALLOWANCE };
        var context = Script { stop_at: (source.len as u64 + 1023) / 1024 + 3,
            status: if mode == 1 { 1012 } else { 1010 } };
        let result = gs_parser::parse_metered(source,ast,gs_parser::ParseLimits {},meter,context,poll);
        assert(result.status == context.status && meter.status == context.status);
        assert(context.calls == context.stop_at && result.start > 7 && result.start < source.len);
        assert(ast.tokens.len == 1 && ast.nodes.len == 0 && ast.statement == -1 && result.statement == -1);
        assert(ALLOWANCE - meter.remaining > source.len as u64);
    }
    // Numeric digit scanning has no identifier cap to terminate it early.
    var numeric: u8[>..] = []; numeric.append("SELECT ");
    for i in 8192 { numeric.push('0'); } numeric.append("1e0");
    var ast = gs_parser::Ast {};
    var meter = gs_work::Meter { remaining: ALLOWANCE };
    var context = Script { stop_at: (numeric.len as u64 + 1023) / 1024 + 3 };
    let scanned = gs_parser::parse_metered(numeric,ast,gs_parser::ParseLimits {},meter,context,poll);
    assert(scanned.status == 1010 && scanned.start > 7 && scanned.start < numeric.len);
    assert(ast.tokens.len == 1 && ast.statement == -1);
    // UTF-8 validation itself must also be interruptible, not just scanning.
    var unicode: u8[8192] = [0;8192];
    for i in 4096 { unicode[2*i] = 0xc2; unicode[2*i+1] = 0xa2; }
    meter = gs_work::Meter { remaining: ALLOWANCE };
    context = Script { stop_at: 2 };
    let validated = gs_parser::parse_metered(unicode,ast,gs_parser::ParseLimits {},meter,context,poll);
    assert(validated.status == 1010 && validated.start == 1024);
    assert(ast.tokens.len == 0 && ast.statement == -1 && meter.remaining == ALLOWANCE - 1024);
}
fn parser_passes() {
    var source: u8[>..] = []; source.append("SELECT 1");
    for i in 512 { source.append(",1"); }
    var tokens: gs_lexer::Token[>..] = [];
    var pure = gs_work::Pure {};
    var measure = gs_work::Meter { remaining: ALLOWANCE, interval: 1 };
    assert(gs_lexer::lex_metered(source,tokens,gs_lexer::LexLimits {},measure,pure,gs_work::uninterrupted).status == 0);
    let lexical_work = ALLOWANCE - measure.remaining;
    var ast = gs_parser::Ast {};
    var meter = gs_work::Meter { remaining: ALLOWANCE, interval: 1 };
    var context = Script { stop_at: lexical_work + 10 };
    let classification = gs_parser::parse_metered(source,ast,gs_parser::ParseLimits {},meter,context,poll);
    assert(classification.status == 1010 && ast.statement == -1);
    assert(ast.query_heads.len > 0 && ast.query_heads.len < ast.tokens.len && ast.nodes.len == 0);
    measure = gs_work::Meter { remaining: ALLOWANCE, interval: 1 };
    assert(gs_parser::parse_metered(source,ast,gs_parser::ParseLimits {},measure,pure,gs_work::uninterrupted).status == 0);
    let parse_work = ALLOWANCE - measure.remaining;
    meter = gs_work::Meter { remaining: ALLOWANCE, interval: 1 };
    context = Script { stop_at: parse_work - 1 };
    let grammar = gs_parser::parse_metered(source,ast,gs_parser::ParseLimits {},meter,context,poll);
    assert(grammar.status == 1010 && ast.nodes.len > 0 && ast.statement == -1 && grammar.statement == -1);
}
fn numeric_decoding() {
    let endings: const u8[:][3] = ["1", "1.0", "1e0"];
    for ending in endings {
        var source: u8[>..] = []; source.append("SELECT ");
        for i in 8192 { source.push('0'); } source.append(ending);
        var ast = gs_parser::Ast {}; assert(gs_parser::parse(source,ast).status == 0);
        var bytes: u8[>..] = [];
        var meter = gs_work::Meter { remaining: ALLOWANCE };
        var context = Script { stop_at: 2, status: 1012 };
        let decoded = gs_literal::decode_metered(source,ast,selected(ast),bytes,null,false,meter,context,poll);
        assert(decoded.status == 1012 && meter.status == 1012 && context.calls == 2);
        assert(meter.remaining == ALLOWANCE - 1024 && bytes.len == 0);
    }
}
fn binding_name_scan() {
    let source = "SELECT x";
    var ast = gs_parser::Ast {}; assert(gs_parser::parse(source,ast).status == 0);
    let node = selected(ast);
    let requests = [gs_binder::Request { node: node }];
    var columns: gs_binder::ColumnBinding[>..] = [];
    for i in 4096 { columns.push(gs_binder::ColumnBinding { name: "y", index: 0 }); }
    columns.push(gs_binder::ColumnBinding { name: "x", index: 0 });
    var plan = gs_binder::Plan {};
    var meter = gs_work::Meter { remaining: ALLOWANCE, interval: 1 };
    var context = Script { stop_at: columns.len as u64 + 1024 };
    let result = gs_binder::prepare_metered(source,ast,requests,columns,NO_MAPPINGS,plan,gs_binder::Options {},meter,context,poll);
    assert(result.status == 1010 && context.calls == context.stop_at);
    assert(plan.bound[node].reached && plan.expressions.len == 0);
    assert(result.work_used > columns.len && result.work_used as u64 == ALLOWANCE - meter.remaining);
}
fn parameter_interning() {
    var source: u8[>..] = []; source.append("SELECT CAST(:");
    for i in 1024 { source.push('a'); } source.append(" AS BIGINT)");
    var ast = gs_parser::Ast {};
    assert(gs_parser::parse(source,ast,gs_parser::ParseLimits { identifier_bytes: 1024 }).status == 0);
    var parameter: i64 = -1;
    for i in ast.nodes.len { if ast.nodes[i].kind == gs_parser::PARAMETER { parameter = i; } }
    assert(parameter >= 0);
    let requests = [gs_binder::Request { node: selected(ast) }];
    // Bound initialization, lexical visit, occurrence scan and 16 controls
    // precede the first hash byte. Interrupt inside hashing, then name copying.
    let prefix = (2 * ast.nodes.len + parameter + 1 + 16) as u64;
    let stops: u64[2] = [prefix + 512, prefix + 1024 + 1 + 16 + 1 + 512];
    for phase in stops.len {
        var plan = gs_binder::Plan {};
        var meter = gs_work::Meter { remaining: ALLOWANCE, interval: 1 };
        var context = Script { stop_at: stops[phase] };
        let result = gs_binder::prepare_metered(source,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan,
            gs_binder::Options {},meter,context,poll);
        assert(result.status == 1010 && context.calls == context.stop_at);
        assert(plan.parameter_control.len == 16 && plan.parameters.len == 0 && plan.expressions.len == 0);
        assert(result.work_used as u64 == ALLOWANCE - meter.remaining);
        if phase == 0 { assert(plan.names.len == 0); }
        else { assert(plan.names.len > 0 && plan.names.len < 1024); }
    }
}
fn lowering_payload() {
    var source: u8[>..] = []; source.append("SELECT 7,'");
    for i in 8192 { source.push('a'); } source.push('\'');
    var ast = gs_parser::Ast {};
    var meter = gs_work::Meter { remaining: ALLOWANCE };
    var context = Script {};
    assert(gs_parser::parse_metered(source,ast,gs_parser::ParseLimits {},meter,context,poll).status == 0);
    let requests = [gs_binder::Request { node: selected(ast,0) }, gs_binder::Request { node: selected(ast,1) }];
    var plan = gs_binder::Plan {};
    let before_bind = meter.remaining;
    let bound = gs_binder::bind_metered(source,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan,gs_binder::Options {},meter,context,poll);
    assert(bound.status == 0 && bound.work_used as u64 == before_bind - meter.remaining);
    let before_lower = meter.remaining;
    // Retain the same meter/countdown and context; interrupt after real copies.
    context.stop_at = context.calls + 3;
    let compiled = gs_binder::compile_metered(source,ast,requests,plan,gs_binder::Options {},meter,context,poll);
    assert(compiled.status == 1010 && meter.status == 1010 && context.calls == context.stop_at);
    assert(plan.bytes.len > 0 && plan.bytes.len < 8192 && plan.instructions.len > 0);
    assert(plan.expressions.len == 0 && compiled.work_used as u64 == before_lower - meter.remaining);
    var constants: gs_value::Value[0] = [];
    let program, status = gs_binder::materialize(plan,0,constants);
    assert(status == 1016 && program.instructions.len == 0);
}
fn cumulative_budget() {
    let source = "SELECT :x,:x+1,CAST(:y AS TEXT)";
    var ast = gs_parser::Ast {};
    var meter = gs_work::Meter { remaining: ALLOWANCE };
    var context = Script {};
    assert(gs_parser::parse_metered(source,ast,gs_parser::ParseLimits {},meter,context,poll).status == 0);
    let parsing = ALLOWANCE - meter.remaining;
    let requests = [gs_binder::Request { node: selected(ast,0) }, gs_binder::Request { node: selected(ast,1) },
        gs_binder::Request { node: selected(ast,2) }];
    var plan = gs_binder::Plan {};
    let prepared = gs_binder::prepare_metered(source,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan,gs_binder::Options {},meter,context,poll);
    assert(prepared.status == 0 && plan.expressions.len == 3 && plan.parameters.len == 2);
    assert(plan.parameter_types[0].tag == gs_value::BIGINT && plan.parameter_types[1].tag == gs_value::TEXT);
    let total = ALLOWANCE - meter.remaining;
    assert(prepared.work_used as u64 == total - parsing);
    // Both parse and preparation fit separately, but not cumulatively.
    meter = gs_work::Meter { remaining: total - 1 };
    context = Script {};
    assert(gs_parser::parse_metered(source,ast,gs_parser::ParseLimits {},meter,context,poll).status == 0);
    let limited = gs_binder::prepare_metered(source,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan,gs_binder::Options {},meter,context,poll);
    assert(limited.status == 1011 && meter.status == 1011 && plan.expressions.len == 0);
    assert(limited.work_used as u64 <= total - 1 - parsing);
    meter = gs_work::Meter { remaining: total };
    context = Script {};
    assert(gs_parser::parse_metered(source,ast,gs_parser::ParseLimits {},meter,context,poll).status == 0);
    let exact = gs_binder::prepare_metered(source,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan,gs_binder::Options {},meter,context,poll);
    assert(exact.status == 0 && meter.remaining == 0 && exact.work_used == prepared.work_used);
    // Options.work remains a bind+lower hard cap even with a larger shared meter.
    meter = gs_work::Meter { remaining: ALLOWANCE };
    context = Script {};
    let capped = gs_binder::prepare_metered(source,ast,requests,NO_COLUMNS,NO_MAPPINGS,plan,
        gs_binder::Options { work: prepared.work_used - 1 },meter,context,poll);
    assert(capped.status == 1011 && capped.work_used <= prepared.work_used - 1 && plan.expressions.len == 0);
    assert(ALLOWANCE - meter.remaining == capped.work_used as u64);
}
fn main() {
    lexical_scans();
    parser_passes();
    numeric_decoding();
    binding_name_scan();
    parameter_interning();
    lowering_payload();
    cumulative_budget();
    print("preparation actual-loop cancellation and shared-ledger scenarios passed");
}
