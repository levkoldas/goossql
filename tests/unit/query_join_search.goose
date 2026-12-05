import std;
import math;
import goossql from "../../src";
import goossql.query_join_search;

struct Oracle { connected: bool = false, cost: f64 = 0.0, rows: f64 = 0.0, width: f64 = 0.0 }
// Enumerate connected trees recursively without the production memo or either
// of its retention policies. The tested cost model deliberately uses no page,
// tuple, spill or copy costs so each physical operation has an independent
// small formula: two units per tested pair, four per hash input row.
recursive fn exhaust(mask: u64, scans: const gs_query_join_search::Scan[:], edges: const gs_query_join_search::Edge[:]) -> Oracle {
    if (mask & (mask - 1)) == 0 {
        for i in scans.len { if mask == gs_query_join_search::bit(i) { return Oracle { true,0.0,scans[i].rows,1.0 }; } }
    }
    var best = Oracle {};
    for subset in 1..mask as i64 {
        let l = subset as u64;
        if (l & mask) != l { continue; }
        let r = mask ^ l; var crossing = false; var selectivity = 1.0; var lookup = 0.0;
        for edge in edges {
            if (l & edge.first) != 0 && (r & edge.second) != 0 {
                crossing = true; selectivity *= edge.selectivity;
                if edge.second == r { lookup = edge.into_second; }
            } else if (l & edge.second) != 0 && (r & edge.first) != 0 {
                crossing = true; selectivity *= edge.selectivity;
                if edge.first == r { lookup = edge.into_first; }
            }
        }
        if !crossing { continue; }
        let a = exhaust(l,scans,edges); let b = exhaust(r,scans,edges);
        if !a.connected || !b.connected { continue; }
        let matches = a.rows * b.rows * selectivity;
        let nested = a.cost + b.cost + 2.0 * a.rows * b.rows;
        let hash = a.cost + b.cost + 4.0 * (a.rows + b.rows) + 2.0 * matches;
        var lowest = min(nested,hash);
        if lookup > 0.0 { lowest = min(lowest,a.cost + a.rows * lookup + 2.0 * matches); }
        if !best.connected || lowest < best.cost { best = Oracle { true,lowest,matches,a.width + b.width }; }
    }
    return best;
}

recursive fn leaves(memo: const gs_query_join_search::Path[:], root: i64, edges: const gs_query_join_search::Edge[:]) -> u64 {
    let item = memo[root];
    if item.relation >= 0 { assert(item.mask == gs_query_join_search::bit(item.relation)); return item.mask; }
    let left = leaves(memo,item.left,edges); let right = leaves(memo,item.right,edges);
    assert((left & right) == 0 && (left | right) == item.mask);
    for edge in edges {
        if ((edge.first & left) != 0 && (edge.second & right) != 0) ||
           ((edge.second & left) != 0 && (edge.first & right) != 0) { return item.mask; }
    }
    assert(false); return 0;
}

fn exhaustive_cases() {
    let opts = gs_query_join_search::Options { cost: gs_query_join_search::Cost {
        sequential_page: 0.0, decoded_row: 0.0, compared_byte: 0.0, instruction_group: 2.0,
        hash_probe: 4.0, copied_byte: 0.0, spill_byte: 0.0 } };
    var memo: gs_query_join_search::Path[160] = [gs_query_join_search::Path {};160];
    let scans = [gs_query_join_search::Scan { rows: 1024.0, width: 1.0 }; 5];
    // Two very selective edges require comparing a bushy pair against all
    // left-deep permutations. The fifth input can use one directional probe.
    let edges = [gs_query_join_search::Edge { 1,2,1.0 / 1048576.0,0.0 },
        gs_query_join_search::Edge { 2,4,0.75,0.0 },
        gs_query_join_search::Edge { 4,8,1.0 / 1048576.0,0.0 },
        gs_query_join_search::Edge { 8,16,0.01,0.0,0.0,3.0 }];
    for n in 3..6 {
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        let actual = gs_query_join_search::search(scans[..n],edges[..n - 1],opts,memo,meter,context,gs_work::uninterrupted);
        let mask = gs_query_join_search::all(n);
        let expected = exhaust(mask,scans[..n],edges[..n - 1]);
        assert(actual.root >= 0 && actual.exact && expected.connected);
        assert(abs(memo[actual.root].total - expected.cost) < 0.000001);
        assert(leaves(memo,actual.root,edges[..n - 1]) == mask);
        if n == 4 { assert(memo[memo[actual.root].left].relation < 0 && memo[memo[actual.root].right].relation < 0); }
    }
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let disconnected = gs_query_join_search::search(scans,edges[..2],opts,memo,meter,context,gs_work::uninterrupted);
    assert(disconnected.root < 0 && meter.status == 0);
}

fn startup_case() {
    let scans = [gs_query_join_search::Scan { rows: 1024.0, pages: 4.0, width: 8.0 };3];
    let edges = [gs_query_join_search::Edge { 1,2,0.01,8.0 },gs_query_join_search::Edge { 2,4,0.01,8.0 }];
    var memo: gs_query_join_search::Path[80] = [gs_query_join_search::Path {};80];
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let all = gs_query_join_search::search(scans,edges,gs_query_join_search::Options {},memo,meter,context,gs_work::uninterrupted);
    assert(all.root >= 0); let full = memo[all.root];
    let prefix = gs_query_join_search::search(scans,edges,gs_query_join_search::Options { goal_rows: 1 },memo,meter,context,gs_work::uninterrupted);
    assert(prefix.root >= 0); let early = memo[prefix.root];
    assert(early.startup < full.startup && early.total > full.total);
    assert(gs_query_join_search::score(early,1) < gs_query_join_search::score(full,1));
}

struct Limit { calls: i64 = 0 }
fn cancelled(context: Limit&) -> i32 { context.calls += 1; return if context.calls >= 20 { gs_work::CANCELLED } else { 0 }; }

fn bounded_cases() {
    var memo: gs_query_join_search::Path[2048] = [gs_query_join_search::Path {};2048];
    var scans: gs_query_join_search::Scan[14] = [gs_query_join_search::Scan {};14];
    var edges: gs_query_join_search::Edge[13] = [gs_query_join_search::Edge { 0,0,0.0,0.0 };13];
    for i in scans.len { scans[i] = gs_query_join_search::Scan { rows: 100.0 + i, pages: 1.0, width: 8.0 }; }
    for i in edges.len { edges[i] = gs_query_join_search::Edge { gs_query_join_search::bit(i),gs_query_join_search::bit(i + 1),0.015,8.0 }; }
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let approximate = gs_query_join_search::search(scans,edges,gs_query_join_search::Options {},memo,meter,context,gs_work::uninterrupted);
    assert(approximate.root >= 0 && !approximate.exact && leaves(memo,approximate.root,edges) == gs_query_join_search::all(scans.len));
    let first = memo[approximate.root];
    let repeated = gs_query_join_search::search(scans,edges,gs_query_join_search::Options {},memo,meter,context,gs_work::uninterrupted);
    assert(repeated.root == approximate.root && memo[repeated.root].left == first.left && memo[repeated.root].right == first.right &&
        memo[repeated.root].total == first.total);
    let fallback = gs_query_join_search::search(scans[..10],edges[..9],gs_query_join_search::Options { work: 32768 },memo,meter,context,gs_work::uninterrupted);
    assert(fallback.root >= 0 && !fallback.exact && leaves(memo,fallback.root,edges[..9]) == gs_query_join_search::all(10));
    let tight = gs_query_join_search::search(scans,edges,gs_query_join_search::Options { work: 3 },memo,meter,context,gs_work::uninterrupted);
    assert(tight.root < 0 && meter.status == 0);
    var token = Limit {}; meter = gs_work::Meter { remaining: 1000000, interval: 1 };
    let stopped = gs_query_join_search::search(scans,edges,gs_query_join_search::Options {},memo,meter,token,cancelled);
    assert(stopped.root < 0 && meter.status == gs_work::CANCELLED);
}

fn ordered_cases() {
    var memo: gs_query_join_search::Path[4096] = [gs_query_join_search::Path {};4096];
    var scans: gs_query_join_search::Scan[12] = [gs_query_join_search::Scan { rows: 120.0, pages: 4.0, width: 24.0 };12];
    var edges: gs_query_join_search::Edge[11] = [gs_query_join_search::Edge { 0,0,0.0,0.0 };11];
    for i in edges.len {
        edges[i] = gs_query_join_search::Edge { gs_query_join_search::bit(i),gs_query_join_search::bit(i + 1),0.01,8.0,0.0,640.0 };
    }
    // Paid-up index startup loses for a full unsorted run; it pays for
    // itself if the alternative must consume all input before producing one.
    scans[0].ordered_startup = 440.0; scans[0].ordered_total = 8060.0;
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    for n in [3,12] {
        let opts = gs_query_join_search::Options { order_terms: 1, goal_rows: 1 };
        let result = gs_query_join_search::search(scans[..n],edges[..n - 1],opts,memo,meter,context,gs_work::uninterrupted);
        assert(result.root >= 0 && result.exact == (n == 3));
        let path = memo[result.root];
        assert(path.ordered && leaves(memo,result.root,edges[..n - 1]) == gs_query_join_search::all(n));
        var leading = path;
        while leading.relation < 0 {
            assert(leading.ordered && leading.algorithm != gs_query_join_search::HASH);
            leading = memo[leading.left];
        }
        assert(leading.relation == 0 && leading.ordered);
        let sorted = gs_query_join_search::root_score(path,opts);
        var no_index = scans[0]; no_index.ordered_total = 0.0;
        let indexed = scans[0]; scans[0] = no_index;
        let plain = gs_query_join_search::search(scans[..n],edges[..n - 1],opts,memo,meter,context,gs_work::uninterrupted);
        assert(plain.root >= 0 && !memo[plain.root].ordered && gs_query_join_search::root_score(memo[plain.root],opts) > sorted);
        scans[0] = indexed;
    }
}

fn main() {
    exhaustive_cases(); bounded_cases(); startup_case(); ordered_cases();
    print("connected join search: exhaustive oracle, deterministic beam, startup and ordering, budget fallback and cancellation passed");
}
