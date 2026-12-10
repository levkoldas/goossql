import std;
import .work;
namespace gs_query_join_search;

// PDF §21. Connected-subset memo with startup/total paths for both unordered
// and requested ordering: https://raw.githubusercontent.com/postgres/postgres/master/src/backend/optimizer/README
// Exact slots: two or four * 2^n (n <= 10); larger graphs or budget
// exhaustion use width-32 left-deep beams. The caller admits all storage.
// DuckDB's bounded exact-to-approximate transition:
// https://github.com/duckdb/duckdb/blob/main/src/optimizer/join_order/plan_enumerator.cpp
const MAX_RELATIONS: i64 = 64;
const EXACT_RELATIONS: i64 = 10;
const BEAM: i64 = 32;
const NESTED: u8 = 1;
const HASH: u8 = 2;
const INDEXED: u8 = 3;
const MAX_ROWS: f64 = 1.0e38;

struct Cost {
    sequential_page: f64 = 32.0, random_page: f64 = 128.0, decoded_row: f64 = 32.0,
    compared_byte: f64 = 1.0, instruction_group: f64 = 64.0, hash_probe: f64 = 32.0,
    copied_byte: f64 = 1.0, spill_byte: f64 = 8.0
}
struct Options {
    cost: Cost = Cost {}, work: u64 = 4194304, memory_bytes: u64 = 134217728,
    // Zero requests the complete result; a nonzero value emphasizes early rows.
    goal_rows: u64 = 0, order_terms: i64 = 0
}
struct Scan {
    rows: f64 = 0.0, pages: f64 = 0.0, width: f64 = 0.0,
    ordered_startup: f64 = 0.0, ordered_total: f64 = 0.0
}
struct Edge {
    first: u64, second: u64, selectivity: f64, key_bytes: f64,
    // Zero means this direction has no usable index; positive counts include
    // tree/leaf/table reads per outer row in the same relative units as Cost.
    into_first: f64 = 0.0, into_second: f64 = 0.0
}
struct Path {
    mask: u64 = 0, neighbors: u64 = 0, left: i64 = -1, right: i64 = -1,
    algorithm: u8 = NESTED, index_edge: i64 = -1, relation: i64 = -1,
    rows: f64 = 0.0, width: f64 = 0.0, total: f64 = 0.0, startup: f64 = 0.0, ordered: bool = false
}
struct Result { root: i64 = -1, exact: bool = false }
struct Shape { relation: i64 = -1, left: i64 = -1, right: i64 = -1 }
struct Choices { paths: Path[4] = [Path {};4] }

fn classes(order: bool) -> i64 { return if order { 4 } else { 2 }; }
fn slots(n: i64, order: bool = false) -> i64 {
    if n < 2 || n > MAX_RELATIONS { return 0; }
    let beams = if order { 2 } else { 1 };
    let approximate = n + beams + (n - 1) * beams * BEAM;
    return if n <= EXACT_RELATIONS { max(approximate,classes(order) * (1 << n)) } else { approximate };
}
fn bit(i: i64) -> u64 { return (1 as u64) << i; }
fn all(n: i64) -> u64 { return if n == MAX_RELATIONS { 18446744073709551615 } else { bit(n) - 1 }; }
fn tick<C,Poll>(budget: u64&, meter: gs_work::Meter&, context: C&) -> bool {
    if budget == 0 || meter.status != 0 { return false; }
    budget -= 1;
    return gs_work::spend(meter,context,1,Poll);
}
fn prefer(a: const Path&, b: const Path&, startup: bool) -> bool {
    if a.mask == 0 { return false; }
    if b.mask == 0 { return true; }
    if startup && a.startup != b.startup { return a.startup < b.startup; }
    if a.total != b.total { return a.total < b.total; }
    if a.startup != b.startup { return a.startup < b.startup; }
    if a.mask != b.mask { return a.mask < b.mask; }
    if a.left != b.left { return a.left < b.left; }
    if a.right != b.right { return a.right < b.right; }
    return a.algorithm < b.algorithm;
}
fn consider(paths: Choices&, candidate: const Path&) {
    let offset = if candidate.ordered { 2 } else { 0 };
    if prefer(candidate,paths.paths[offset],false) { paths.paths[offset] = candidate; }
    if prefer(candidate,paths.paths[offset + 1],true) { paths.paths[offset + 1] = candidate; }
}
fn leaf(scan: Scan, i: i64, adjacent: u64, cost: Cost) -> Path {
    let decode = cost.decoded_row + scan.width * cost.copied_byte;
    let total = scan.pages * cost.sequential_page + scan.rows * decode;
    return Path { mask: bit(i), neighbors: adjacent, relation: i, rows: scan.rows, width: scan.width,
        total: total, startup: min(total,cost.sequential_page + decode) };
}
fn ordered_leaf(item: Path, scan: Scan) -> Path {
    if scan.ordered_total <= 0.0 { return Path {}; }
    var result = item; result.ordered = true;
    result.total = scan.ordered_total; result.startup = scan.ordered_startup;
    return result;
}
fn score(path: const Path&, row_goal: u64) -> f64 {
    if row_goal == 0 || path.rows <= row_goal { return path.total; }
    return path.startup + (path.total - path.startup) * row_goal / path.rows;
}
fn root_score(path: const Path&, opts: Options) -> f64 {
    if path.mask == 0 { return 1.0e300; }
    if path.ordered || opts.order_terms == 0 { return score(path,opts.goal_rows); }
    // An unordered LIMIT still consumes the entire child. Approximate Top-K
    // only when the requested heap fits; otherwise cost comparison and merge
    // traffic for the full run. The executor independently admits its buffers.
    let bytes = path.rows * path.width;
    var comparisons = path.rows; var spill = 0.0;
    if opts.goal_rows != 0 && opts.goal_rows < path.rows && opts.goal_rows * path.width <= opts.memory_bytes {
        comparisons = opts.goal_rows;
    } else if bytes > opts.memory_bytes {
        spill = 2.0 * bytes * opts.cost.spill_byte;
    }
    var levels = 0.0;
    while comparisons > 1.0 { levels += 1.0; comparisons /= 2.0; }
    let compare = opts.cost.instruction_group * 0.125 + opts.order_terms * 4.0 * opts.cost.compared_byte;
    return path.total + path.rows * levels * compare + bytes * opts.cost.copied_byte + spill;
}
fn best_root(paths: const Path[:], opts: Options) -> i64 {
    var best: i64 = -1;
    for i in paths.len {
        if paths[i].mask != 0 && (best < 0 || root_score(paths[i],opts) < root_score(paths[best],opts)) { best = i; }
    }
    return best;
}

fn alternatives<C,Poll>(memo: const Path[:], l: i64, r: i64, edges: const Edge[:], opts: Options,
    budget: u64&, meter: gs_work::Meter&, context: C&) -> Choices {
    let left = memo[l]; let right = memo[r];
    var result = Choices {};
    if (left.neighbors & right.mask) == 0 { return result; }
    var rows = left.rows * right.rows; var key_bytes = 0.0; var index_cost = 0.0; var index_edge: i64 = -1;
    for i in edges.len {
        if !tick(budget,meter,context,Poll) { return Choices {}; }
        let edge = edges[i];
        let forward = (edge.first & left.mask) != 0 && (edge.second & right.mask) != 0;
        let backward = (edge.second & left.mask) != 0 && (edge.first & right.mask) != 0;
        if !forward && !backward { continue; }
        rows *= edge.selectivity; key_bytes += edge.key_bytes;
        if right.relation >= 0 {
            let probe = if forward { edge.into_second } else { edge.into_first };
            if probe > 0.0 && (index_edge < 0 || probe < index_cost) { index_cost = probe; index_edge = i; }
        }
    }
    let cost = opts.cost;
    let width = left.width + right.width;
    rows = min(rows,MAX_ROWS);
    let predicate = cost.instruction_group + key_bytes * cost.compared_byte;
    let output = rows * width * cost.copied_byte;
    let base = left.total + right.total + output;
    var p = Path { mask: left.mask | right.mask, neighbors: left.neighbors | right.neighbors,
        left: l, right: r, rows: rows, width: width, ordered: left.ordered };
    p.total = base + left.rows * right.rows * predicate;
    p.startup = min(p.total,left.startup + right.startup + predicate);
    consider(result,p);

    let directory = right.rows * 64.0;
    let spill = if directory > opts.memory_bytes as f64 {
        2.0 * cost.spill_byte * (left.rows * left.width + right.rows * right.width)
    } else { 0.0 };
    let hashing = cost.hash_probe + key_bytes * cost.compared_byte;
    let build = right.rows * right.width * cost.copied_byte;
    p.algorithm = HASH; p.ordered = false;
    p.total = base + (left.rows + right.rows) * hashing + build + rows * predicate + spill;
    p.startup = min(p.total,left.startup + right.total + (right.rows + 1.0) * hashing + build + spill);
    consider(result,p);

    if index_edge >= 0 {
        p.algorithm = INDEXED; p.index_edge = index_edge; p.ordered = left.ordered;
        p.total = left.total + left.rows * index_cost + rows * predicate + output;
        p.startup = min(p.total,left.startup + index_cost + predicate);
        consider(result,p);
    }
    return result;
}

fn exact<C,Poll>(scans: const Scan[:], adjacency: const u64[:], edges: const Edge[:], opts: Options,
    memo: Path[:], budget: u64&, meter: gs_work::Meter&, context: C&) -> Result {
    let limit = 1 << scans.len;
    let stride = classes(opts.order_terms != 0);
    // A mask index refers only to strictly smaller masks. Do not discard a
    // useful ordered or early path just because a full unordered run is cheap.
    for i in 1..limit {
        if !tick(budget,meter,context,Poll) { return Result {}; }
        let mask = i as u64;
        var picks = Choices {};
        if (mask & (mask - 1)) == 0 {
            var at: i64 = 0; while bit(at) != mask { at += 1; }
            let scan = leaf(scans[at],at,adjacency[at],opts.cost);
            consider(picks,scan);
            if stride == 4 {
                let ordered = ordered_leaf(scan,scans[at]); consider(picks,ordered);
            }
        } else {
            var part = (mask - 1) & mask;
            while part != 0 {
                if !tick(budget,meter,context,Poll) { return Result {}; }
                let l = stride * part as i64; let r = stride * (mask ^ part) as i64;
                if memo[l].mask != 0 && memo[r].mask != 0 && (memo[l].neighbors & memo[r].mask) != 0 {
                    for a in stride {
                        // Order of the inner input cannot provide an outer
                        // ordering, nor does it change any join cardinality.
                        if memo[l + a].mask == 0 { continue; }
                        for b in 2 {
                            let paths = alternatives(memo,l + a,r + b,edges,opts,budget,meter,context,Poll);
                            if budget == 0 || meter.status != 0 { return Result {}; }
                            for path in paths.paths[..stride] { consider(picks,path); }
                        }
                    }
                }
                part = (part - 1) & mask;
            }
        }
        for k in stride { memo[stride * i + k] = picks.paths[k]; }
    }
    let at = stride * (limit - 1);
    let best = best_root(memo[at..at + stride],opts);
    return if best < 0 { Result {} } else { Result { root: at + best, exact: true } };
}

fn beam_prefer(a: const Path&, b: const Path&, row_goal: u64) -> bool {
    let first = score(a,row_goal); let second = score(b,row_goal);
    return if first != second { first < second } else { prefer(a,b,false) };
}
fn retain(memo: Path[:], start: i64, used: i64&, candidate: const Path&, row_goal: u64) {
    // Group by subset before truncation; never spend the whole beam on just
    // permutations of the same attractive handful of relations.
    var position: i64 = 0;
    while position < used {
        if memo[start + position].mask == candidate.mask {
            if !beam_prefer(candidate,memo[start + position],row_goal) { return; }
            for j in position..used - 1 { memo[start + j] = memo[start + j + 1]; }
            used -= 1; break;
        }
        position += 1;
    }
    position = used;
    while position > 0 && beam_prefer(candidate,memo[start + position - 1],row_goal) { position -= 1; }
    if position == BEAM { return; }
    if used < BEAM { used += 1; }
    var at = used - 1;
    while at > position { memo[start + at] = memo[start + at - 1]; at -= 1; }
    memo[start + position] = candidate;
}

fn beam<C,Poll>(scans: const Scan[:], adjacency: const u64[:], edges: const Edge[:], opts: Options,
    memo: Path[:], budget: u64&, meter: gs_work::Meter&, context: C&) -> Result {
    let n = scans.len; let order = opts.order_terms != 0;
    let bands: i64 = if order { 2 } else { 1 };
    let unordered_goal = if order { 0 } else { opts.goal_rows };
    var start: i64 = 0; var ordered_start = n; var used = n; var ordered_used: i64 = 0;
    for i in n {
        memo[i] = leaf(scans[i],i,adjacency[i],opts.cost);
        if order {
            let indexed = ordered_leaf(memo[i],scans[i]);
            if indexed.mask != 0 && (ordered_used == 0 || beam_prefer(indexed,memo[n],opts.goal_rows)) {
                memo[n] = indexed; ordered_used = 1;
            }
        }
    }
    for level in 1..n {
        let out = n + bands + (level - 1) * bands * BEAM;
        var added: i64 = 0; var ordered_added: i64 = 0;
        for band in bands {
            let first = if band == 0 { start } else { ordered_start };
            let count = if band == 0 { used } else { ordered_used };
            for i in first..first + count {
                let neighbors = memo[i].neighbors & ~memo[i].mask & all(n);
                for j in n {
                    if (neighbors & bit(j)) == 0 { continue; }
                    if !tick(budget,meter,context,Poll) { return Result {}; }
                    let paths = alternatives(memo,i,j,edges,opts,budget,meter,context,Poll);
                    if budget == 0 || meter.status != 0 { return Result {}; }
                    for candidate in paths.paths[..2 * bands] {
                        if candidate.mask == 0 { continue; }
                        if candidate.ordered { retain(memo,out + BEAM,ordered_added,candidate,opts.goal_rows); }
                        else { retain(memo,out,added,candidate,unordered_goal); }
                    }
                }
            }
        }
        if added == 0 && ordered_added == 0 { return Result {}; }
        start = out; used = added; ordered_start = out + BEAM; ordered_used = ordered_added;
    }
    var best: i64 = -1;
    for i in start..start + used {
        if best < 0 || root_score(memo[i],opts) < root_score(memo[best],opts) { best = i; }
    }
    for i in ordered_start..ordered_start + ordered_used {
        if best < 0 || root_score(memo[i],opts) < root_score(memo[best],opts) { best = i; }
    }
    return Result { root: best };
}

// Cost the original tree using the same physical alternatives. A disconnected
// graph or exhausted optional budget never replaces the original ordering.
fn original<C,Poll>(scans: const Scan[:], shape: const Shape[:], edges: const Edge[:], opts: Options,
    memo: Path[:], meter: gs_work::Meter&, context: C&) -> Result {
    var budget = min(opts.work,meter.remaining / 8);
    for i in shape.len {
        if !tick(budget,meter,context,Poll) { return Result {}; }
        let form = shape[i];
        if form.relation >= 0 {
            let mask = bit(form.relation); var adjacent: u64 = 0;
            for edge in edges {
                if !tick(budget,meter,context,Poll) { return Result {}; }
                if (edge.first & mask) != 0 { adjacent |= edge.second; }
                if (edge.second & mask) != 0 { adjacent |= edge.first; }
            }
            memo[i] = leaf(scans[form.relation],form.relation,adjacent,opts.cost);
        } else {
            let choices = alternatives(memo,form.left,form.right,edges,opts,budget,meter,context,Poll);
            if meter.status != 0 || budget == 0 || choices.paths[0].mask == 0 { return Result {}; }
            let wanted = if opts.order_terms == 0 { opts.goal_rows } else { 0 };
            memo[i] = if score(choices.paths[1],wanted) < score(choices.paths[0],wanted) { choices.paths[1] } else { choices.paths[0] };
        }
    }
    return Result { root: shape.len - 1 };
}

fn search<C,Poll>(scans: const Scan[:], edges: const Edge[:], opts: Options, memo: Path[:],
    meter: gs_work::Meter&, context: C&) -> Result {
    let n = scans.len; let required = slots(n,opts.order_terms != 0);
    if required == 0 || memo.len < required || opts.work == 0 { return Result {}; }
    // A soft planning limit must not consume the statement's entire allowance.
    // Leave room for mandatory lowering and preserve the mandatory meter on
    // an interrupt; a soft exhaustion never installs a partial plan.
    var budget = min(opts.work,meter.remaining / 8);
    var adjacency: u64[MAX_RELATIONS] = [0;MAX_RELATIONS];
    for edge in edges {
        if !tick(budget,meter,context,Poll) { return Result {}; }
        for i in n {
            let relation = bit(i);
            if relation == edge.first { adjacency[i] |= edge.second; }
            if relation == edge.second { adjacency[i] |= edge.first; }
        }
    }
    if n <= EXACT_RELATIONS {
        let reserved = budget / 4;
        var exact_budget = budget - reserved;
        let result = exact(scans,adjacency[..n],edges,opts,memo,exact_budget,meter,context,Poll);
        if result.root >= 0 || meter.status != 0 { return result; }
        budget = reserved + exact_budget;
    }
    return beam(scans,adjacency[..n],edges,opts,memo,budget,meter,context,Poll);
}
