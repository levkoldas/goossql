import .catalog;
import .host;
import .slab;
namespace gs_statistics;

// Algorithm R: Vitter (1985), https://doi.org/10.1145/3147.3165.
// O(rows) draws, O(sample rows + columns*(MCVs+histogram)) metadata. SipHash
// counter draws and rejection (not biased modulo reduction) specify the seed.
// Bottom-up merge sorting costs O(k log k) typed comparisons, O(k) scratch;
// bounded top-M insertion costs O(k*M). All variable work shares the meter.
// Revision 2 persists sample counts, typed column summaries, and independent
// per-index populations in GSSTAT02 metadata in the transactional catalog row.
const MAX_U64: u64 = 18446744073709551615;
const MAX_ROWS: u64 = 9223372036854775807;
const FORMAT_VERSION: u32 = 2;
const SAMPLING_VERSION: u32 = 1;
const COLUMN_CHARGE: u64 = 128;
const SAMPLE_CHARGE: u64 = 256;
const PREFIX_BYTES: i64 = 72;
const DEFAULT_MCV_ENTRIES: i64 = 32;
struct Config {
    sample_rows: i64 = 4096, mcv_entries: i64 = DEFAULT_MCV_ENTRIES, histogram_entries: i64 = 64,
    analysis_bytes: u64 = 33554432, seed: u64 = 0, collection_sequence: u64 = 0,
    prefix_capacity: i64 = 1024
}
struct Definition { id: u64 = 0, descriptor: gs_value::Type = gs_value::Type {} }
struct Column {
    definition: Definition = Definition {}, nulls: u64 = 0, distinct: u64 = 0, singletons: u64 = 0,
    minimum: i64 = -1, maximum: i64 = -1, mcv_count: i64 = 0, histogram_count: i64 = 0,
    encoded_bytes: i64 = 0
}
struct Sample {
    row: gs_slab::Handle = gs_slab::Handle {}, directory: gs_value::RowDirectory = gs_value::RowDirectory {},
    ordinal: u64 = 0
}
struct Group { row: i64 = 0, count: u64 = 0, end: i64 = 0 }
struct PrefixRecord {
    index: u64 = 0, terms: u32 = 0, population: u64 = 0, sampled: u64 = 0,
    distinct: u64 = 0, nulls: u64 = 0, singletons: u64 = 0, leaf_pages: u64 = 0, logical_bytes: u64 = 0
}
root struct Collector {
    active: bool = false, failed: i32 = 0, prepared: bool = false,
    owner: gs_memory::Handle = gs_memory::Handle {}, lease: gs_host::Lease = gs_host::Lease {},
    config: Config = Config {}, rows: u64 = 0, logical_bytes: u64 = 0, leaf_pages: u64 = 0,
    draws: u64 = 0, sampled: i64 = 0, sample_capacity_bytes: u64 = 0, changes_since_analyze: u64 = 0,
    columns: Column[>..] = [], sample: Sample[>..] = [], order: i64[>..] = [], scratch: i64[>..] = [],
    groups: Group[>..] = [], selections: i64[>..] = [], frequencies: u64[>..] = [],
    prefix_records: PrefixRecord[>..] = [], prefix_count: i64 = 0
}
struct Summary {
    status: i32 = 0, format_version: u32 = FORMAT_VERSION, sampling_version: u32 = SAMPLING_VERSION,
    seed: u64 = 0, collection_sequence: u64 = 0, total_rows: u64 = 0, sampled_rows: u64 = 0, sample_capacity: u64 = 0,
    logical_bytes: u64 = 0, leaf_pages: u64 = 0, average_width: f64 = 0.0,
    changes_since_analyze: u64 = 0, sampled_estimates: bool = false, absent: bool = false, stale: bool = false
}
struct ColumnResult {
    status: i32 = 0, sample_nulls: u64 = 0, sample_distinct_nonnull: u64 = 0, sample_singletons_nonnull: u64 = 0,
    null_fraction: f64 = 0.0, distinct_is_sampled: bool = false, estimated_distinct_nonnull: f64 = 0.0,
    minimum: gs_value::Value = gs_value::Value {}, maximum: gs_value::Value = gs_value::Value {},
    mcv_count: i64 = 0, histogram_count: i64 = 0
}
struct Frequency { status: i32 = 0, value: gs_value::Value = gs_value::Value {}, sample_occurrences: u64 = 0 }
struct Prefix {
    terms: i64 = 0, sample_distinct: u64 = 0, sample_null_tuples: u64 = 0, sample_singletons: u64 = 0,
    population: u64 = 0, sampled: u64 = 0, leaf_pages: u64 = 0, logical_bytes: u64 = 0,
    distinct_is_sampled: bool = false, estimated_distinct: f64 = 0.0, average_matching_rows: f64 = 0.0
}
fn metadata_bytes(fields: i64, config: Config) -> u64 {
    if fields < 0 || fields > 1024 || config.sample_rows < 1 || config.sample_rows > 1048576 ||
        config.mcv_entries < 0 || config.mcv_entries > 256 || config.histogram_entries < 0 || config.histogram_entries > 256 ||
        config.prefix_capacity < 0 || config.prefix_capacity > 32768 {
        return 0;
    }
    return 4096 + fields as u64 * (COLUMN_CHARGE + (config.mcv_entries * 16 + config.histogram_entries * 8) as u64) +
        config.sample_rows as u64 * SAMPLE_CHARGE + config.prefix_capacity as u64 * 96;
}
// Admit metadata_bytes through gs_host::admit(METADATA) BEFORE constructing the
// Collector. Keep that external lease until its root leaves scope, even after
// close; close releases slab rows, not the root's retained array capacity.
fn open<C,Poll>(b: gs_memory::Broker&, c: Collector&, owner: gs_memory::Handle,
    definitions: const Definition[:], config: Config, lease: gs_host::Lease, meter: gs_work::Meter&, context: C&) -> i32 {
    if c.active || c.columns.len != 0 || c.sample.len != 0 { return gs_catalog::MISUSE; }
    let charge = metadata_bytes(definitions.len,config);
    if charge == 0 || config.analysis_bytes > gs_memory::MAX_LIMIT || charge > config.analysis_bytes { return gs_catalog::LIMIT; }
    if !gs_memory::same(owner,lease.owner) || lease.category != gs_memory::METADATA || !gs_host::lease_valid(b,lease,charge) { return gs_catalog::MISUSE; }
    for i in definitions.len {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if !gs_catalog::column_id(definitions[i].id) || !gs_value::valid_type(definitions[i].descriptor) { return gs_value::TYPE; }
        for j in i {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if definitions[i].id == definitions[j].id { return gs_catalog::MISUSE; }
        }
    }
    c.owner = owner; c.lease = lease; c.config = config; c.active = true;
    for definition in definitions {
        if !gs_work::spend(meter,context,1,Poll) { c.failed = meter.status; return meter.status; }
        c.columns.push(Column { definition: definition });
    }
    for i in config.sample_rows {
        if !gs_work::spend(meter,context,1,Poll) { c.failed = meter.status; return meter.status; }
        c.sample.push(Sample {}); c.order.push(0); c.scratch.push(0); c.groups.push(Group {});
    }
    for i in definitions.len * (config.mcv_entries + config.histogram_entries) {
        if !gs_work::spend(meter,context,1,Poll) { c.failed = meter.status; return meter.status; }
        c.selections.push(-1);
    }
    for i in definitions.len * config.mcv_entries {
        if !gs_work::spend(meter,context,1,Poll) { c.failed = meter.status; return meter.status; }
        c.frequencies.push(0);
    }
    for i in config.prefix_capacity {
        if !gs_work::spend(meter,context,1,Poll) { c.failed = meter.status; return meter.status; }
        c.prefix_records.push(PrefixRecord {});
    }
    return 0;
}
fn check(b: const gs_memory::Broker&, c: const Collector&) -> i32 {
    if !c.active || !gs_host::lease_valid(b,c.lease,metadata_bytes(c.columns.len,c.config)) { return gs_catalog::MISUSE; }
    return c.failed;
}
fn failed(c: Collector&, status: i32) -> i32 { if status != 0 { c.failed = status; } return status; }
fn draw<C,Poll>(c: Collector&, bound: u64, meter: gs_work::Meter&, context: C&) -> gs_siphash::Result {
    let limit = MAX_U64 - MAX_U64 % bound;
    loop {
        if !gs_work::spend(meter,context,1,Poll) { return gs_siphash::Result { status: meter.status }; }
        if c.draws == MAX_U64 { return gs_siphash::Result { status: gs_catalog::LIMIT }; }
        var bytes: u8[8] = [0;8]; gs_page::write_u64(bytes,0,c.draws); c.draws += 1;
        let result = gs_siphash::hash_metered(bytes,c.config.seed,0x4753535441543031,meter,context,Poll);
        if result.status != 0 { return result; }
        if result.value < limit { return gs_siphash::Result { value: result.value % bound }; }
    }
}
// Feed each complete physical scan row exactly once, before filters. Logical
// bytes means the canonical ordinary-row byte length (including its directory).
// Borrowed input must not point into this collector's slab: growth invalidates it.
fn feed<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Collector&, values: const gs_value::Value[:],
    meter: gs_work::Meter&, context: C&) -> i32 {
    let checked = check(b,c); if checked != 0 { return checked; }
    if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
    if c.prepared || values.len != c.columns.len { return failed(c,gs_catalog::MISUSE); }
    let size = gs_value::row_size_metered(values,meter,context,Poll);
    if size.status != 0 { return failed(c,size.status); }
    for i in values.len {
        if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
        if !gs_schema_expression::same(values[i].descriptor,c.columns[i].definition.descriptor) { return failed(c,gs_value::TYPE); }
    }
    if c.rows == MAX_ROWS || size.bytes as u64 > MAX_U64 - c.logical_bytes { return failed(c,gs_catalog::LIMIT); }
    let ordinal = c.rows + 1;
    var slot = c.sampled;
    if c.sampled == c.config.sample_rows {
        let random = draw(c,ordinal,meter,context,Poll); if random.status != 0 { return failed(c,random.status); }
        slot = if random.value < c.sampled as u64 { random.value as i64 } else { -1 };
    }
    if slot >= 0 {
        let old = c.sample[slot].row;
        let old_capacity: u64 = if old.pool == 0 { 0 } else { slab.slots[old.index].capacity as u64 + gs_slab::SLOT_CHARGE };
        let capacity = gs_slab::class_capacity(gs_slab::size_class(size.bytes)) as u64 + gs_slab::SLOT_CHARGE;
        let growth = if old_capacity >= capacity { 0 } else { capacity };
        let metadata = metadata_bytes(c.columns.len,c.config);
        if growth > c.config.analysis_bytes - metadata - c.sample_capacity_bytes { return failed(c,gs_catalog::LIMIT); }
        if old.pool == 0 || old_capacity < capacity {
            // Replacement never preserves the discarded row. Free before
            // allocating a larger class; avoid resize's unnecessary old copy.
            if old.pool != 0 {
                let released = gs_slab::release(slab,b,c.sample[slot].row);
                if released != 0 { return failed(c,released); }
            }
            let allocated = gs_slab::allocate_checked(slab,b,c.owner,gs_memory::QUERY,gs_slab::ROW,size.bytes,gs_memory::Handle {},false);
            if allocated.status != 0 { return failed(c,allocated.status); }
            c.sample[slot].row = allocated.handle;
        } else {
            // The complete row is overwritten below; do not zero/copy bytes
            // merely because its logical length changed inside retained space.
            let previous = slab.slots[old.index].length;
            let adjusted = if size.bytes > previous {
                gs_memory::reuse_live(b,c.owner,gs_memory::QUERY,(size.bytes - previous) as u64)
            } else { gs_memory::release_live(b,c.owner,gs_memory::QUERY,(previous - size.bytes) as u64) };
            if adjusted != 0 { return failed(c,adjusted); }
            slab.slots[old.index].length = size.bytes;
        }
        let handle = c.sample[slot].row; let storage = slab.slots[handle.index];
        let actual = storage.capacity as u64 + gs_slab::SLOT_CHARGE;
        c.sample_capacity_bytes = c.sample_capacity_bytes - old_capacity + actual;
        if c.sample_capacity_bytes > c.config.analysis_bytes - metadata { return failed(c,gs_catalog::LIMIT); }
        let encoded = gs_value::encode_validated_row_metered(values,slab.bytes[storage.offset..storage.offset + size.bytes],meter,context,Poll);
        if encoded != 0 { return failed(c,encoded); }
        let directory = gs_value::validate_directory_metered(slab.bytes[storage.offset..storage.offset + size.bytes],meter,context,Poll);
        if directory.status != 0 { return failed(c,directory.status); }
        c.sample[slot].directory = directory; c.sample[slot].ordinal = ordinal;
        if c.sampled < c.config.sample_rows { c.sampled += 1; }
    }
    c.rows = ordinal; c.logical_bytes += size.bytes as u64; return 0;
}
// Count each physical leaf once, including an empty tree's root leaf.
fn add_leaf_pages<C,Poll>(b: gs_memory::Broker&, c: Collector&, count: u64, meter: gs_work::Meter&, context: C&) -> i32 {
    let checked = check(b,c); if checked != 0 { return checked; }
    if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
    if c.prepared { return failed(c,gs_catalog::MISUSE); }
    if count > MAX_U64 - c.leaf_pages { return failed(c,gs_catalog::LIMIT); }
    c.leaf_pages += count; return 0;
}
fn saturating_changes(previous: u64, changes: u64) -> u64 { return if changes > MAX_U64 - previous { MAX_U64 } else { previous + changes }; }
// Haas-Stokes Duj1, O(1), with exact census and [d,N] bounds. Retain n,d,f1
// rather than a rounded estimate so reopening uses precisely the same formula.
// https://raw.githubusercontent.com/postgres/postgres/REL_17_STABLE/src/backend/commands/analyze.c
fn estimate_distinct(n: u64, d: u64, singletons: u64, population: f64) -> f64 {
    if n == 0 { return 0.0; }
    let N = if population < n as f64 { n as f64 } else { population };
    if N <= n as f64 { return d as f64; }
    let estimate = n as f64 * d as f64 / ((n - singletons) as f64 + singletons as f64 * n as f64 / N);
    return if estimate < d as f64 { d as f64 } else if estimate > N { N } else { estimate };
}
fn summary(c: const Collector&, absent: bool = false) -> Summary {
    return Summary { status: if !c.active { gs_catalog::MISUSE } else { c.failed }, seed: c.config.seed,
        collection_sequence: c.config.collection_sequence, total_rows: c.rows, sampled_rows: c.sampled as u64, sample_capacity: c.config.sample_rows as u64,
        logical_bytes: c.logical_bytes, leaf_pages: c.leaf_pages,
        average_width: if c.rows == 0 { 0.0 } else { c.logical_bytes as f64 / c.rows as f64 },
        changes_since_analyze: c.changes_since_analyze, sampled_estimates: c.rows > c.sampled as u64,
        absent: absent, stale: absent || c.changes_since_analyze != 0 };
}
fn account_changes(c: Collector&, changes: u64) -> i32 {
    if !c.active { return gs_catalog::MISUSE; }
    c.changes_since_analyze = saturating_changes(c.changes_since_analyze,changes); return 0;
}
fn value<C,Poll>(b: const gs_memory::Broker&, slab: const gs_slab::Pool&, c: const Collector&, row: i64, field: i64,
    meter: gs_work::Meter&, context: C&) -> gs_value::ValueResult {
    if row < 0 || row >= c.sampled || field < 0 || field >= c.columns.len { return gs_value::ValueResult { status: gs_catalog::MISUSE }; }
    let index = gs_slab::index(slab,b,c.sample[row].row);
    if index < 0 { return gs_value::ValueResult { status: gs_catalog::MISUSE }; }
    let storage = slab.slots[index];
    return gs_value::decode_field_metered(slab.bytes[storage.offset..storage.offset + storage.length],
        c.sample[row].directory,field,c.columns[field].definition.descriptor,meter,context,Poll);
}
struct Ordinal { status: i32 = 0, ordinal: u64 = 0 }
fn sample_ordinal(b: const gs_memory::Broker&, c: const Collector&, row: i64) -> Ordinal {
    let status = check(b,c); if status != 0 { return Ordinal { status: status }; }
    if row < 0 || row >= c.sampled { return Ordinal { status: gs_catalog::MISUSE }; }
    return Ordinal { ordinal: c.sample[row].ordinal };
}
fn sample_value<C,Poll>(b: const gs_memory::Broker&, slab: const gs_slab::Pool&, c: const Collector&, row: i64, field: i64,
    meter: gs_work::Meter&, context: C&) -> gs_value::ValueResult {
    let status = check(b,c); if status != 0 { return gs_value::ValueResult { status: status }; }
    return value(b,slab,c,row,field,meter,context,Poll);
}
fn compare<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: const Collector&, a: i64, d: i64,
    keys: const i64[:], meter: gs_work::Meter&, context: C&) -> gs_equivalence::Comparison {
    for key in keys {
        let av = value(b,slab,c,a,key,meter,context,Poll); if av.status != 0 { return gs_equivalence::Comparison { status: av.status }; }
        let bv = value(b,slab,c,d,key,meter,context,Poll); if bv.status != 0 { return gs_equivalence::Comparison { status: bv.status }; }
        let compared = gs_equivalence::order_metered(av.value,bv.value,gs_equivalence::SortOrder {},meter,context,Poll);
        if compared.status != 0 || compared.order != 0 { return compared; }
    }
    return gs_equivalence::Comparison {};
}
fn sort<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Collector&, keys: const i64[:],
    meter: gs_work::Meter&, context: C&) -> i32 {
    for i in c.sampled {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        c.order[i] = i;
    }
    var width: i64 = 1;
    while width < c.sampled {
        var start: i64 = 0;
        while start < c.sampled {
            let mid = if start + width < c.sampled { start + width } else { c.sampled };
            let end = if mid + width < c.sampled { mid + width } else { c.sampled };
            var a = start; var d = mid;
            for output in start..end {
                if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                var left = d == end;
                if a < mid && d < end {
                    let compared = compare(b,slab,c,c.order[a],c.order[d],keys,meter,context,Poll);
                    if compared.status != 0 { return compared.status; }
                    left = compared.order <= 0;
                }
                if a == mid { left = false; }
                if left { c.scratch[output] = c.order[a]; a += 1; }
                else { c.scratch[output] = c.order[d]; d += 1; }
            }
            start = end;
        }
        for i in c.sampled {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            c.order[i] = c.scratch[i];
        }
        width *= 2;
    }
    return 0;
}
fn selection_base(c: const Collector&, field: i64) -> i64 { return field * (c.config.mcv_entries + c.config.histogram_entries); }
fn prepare_column<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Collector&, field: i64,
    meter: gs_work::Meter&, context: C&) -> i32 {
    let keys = [field]; let sorted = sort(b,slab,c,keys,meter,context,Poll); if sorted != 0 { return sorted; }
    var nonnull: i64 = 0; var groups: i64 = 0;
    for i in c.sampled {
        let v = value(b,slab,c,c.order[i],field,meter,context,Poll); if v.status != 0 { return v.status; }
        if v.value.is_null { break; }
        var same = false;
        if i > 0 {
            let compared = compare(b,slab,c,c.order[i - 1],c.order[i],keys,meter,context,Poll);
            if compared.status != 0 { return compared.status; } same = compared.order == 0;
        }
        if same { c.groups[groups - 1].count += 1; c.groups[groups - 1].end = i + 1; }
        else { c.groups[groups] = Group { row: c.order[i], count: 1, end: i + 1 }; groups += 1; }
        nonnull += 1;
    }
    c.columns[field].nulls = (c.sampled - nonnull) as u64; c.columns[field].distinct = groups as u64;
    for g in groups {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if c.groups[g].count == 1 { c.columns[field].singletons += 1; }
    }
    if nonnull == 0 { return 0; }
    c.columns[field].minimum = c.order[0]; c.columns[field].maximum = c.order[nonnull - 1];
    let base = selection_base(c,field); let frequency_base = field * c.config.mcv_entries;
    var selected: i64 = 0;
    for g in groups {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        var position = selected;
        for j in selected {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if c.groups[g].count > c.frequencies[frequency_base + j] { position = j; break; }
        }
        if position < c.config.mcv_entries {
            if selected < c.config.mcv_entries { selected += 1; }
            var j = selected - 1;
            while j > position {
                if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                c.selections[base + j] = c.selections[base + j - 1]; c.frequencies[frequency_base + j] = c.frequencies[frequency_base + j - 1]; j -= 1;
            }
            c.selections[base + position] = c.groups[g].row; c.frequencies[frequency_base + position] = c.groups[g].count;
        }
    }
    c.columns[field].mcv_count = selected;
    // Upper equi-depth quantiles over all sampled nonnull rows. Collapse equal
    // boundaries, preserving the current format's strictly increasing invariant.
    var histogram: i64 = 0; var previous: i64 = -1; var g: i64 = 0;
    for bucket in c.config.histogram_entries {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let rank = ((bucket + 1) * nonnull + c.config.histogram_entries - 1) / c.config.histogram_entries;
        while g + 1 < groups && c.groups[g].end < rank {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; } g += 1;
        }
        if g != previous {
            c.selections[base + c.config.mcv_entries + histogram] = c.groups[g].row; histogram += 1; previous = g;
        }
    }
    c.columns[field].histogram_count = histogram; return 0;
}
fn prepare<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Collector&, meter: gs_work::Meter&, context: C&) -> i32 {
    let checked = check(b,c); if checked != 0 { return checked; }
    if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
    if c.prepared { return 0; }
    for field in c.columns.len {
        let status = prepare_column(b,slab,c,field,meter,context,Poll); if status != 0 { return failed(c,status); }
    }
    c.prepared = true; return 0;
}
fn column<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Collector&, field: i64,
    meter: gs_work::Meter&, context: C&) -> ColumnResult {
    let status = prepare(b,slab,c,meter,context,Poll); if status != 0 { return ColumnResult { status: status }; }
    if field < 0 || field >= c.columns.len { return ColumnResult { status: gs_catalog::MISUSE }; }
    let item = c.columns[field]; var minimum = gs_value::Value { descriptor: item.definition.descriptor }; var maximum = minimum;
    if item.minimum >= 0 {
        let v = value(b,slab,c,item.minimum,field,meter,context,Poll); if v.status != 0 { return ColumnResult { status: v.status }; } minimum = v.value;
        let w = value(b,slab,c,item.maximum,field,meter,context,Poll); if w.status != 0 { return ColumnResult { status: w.status }; } maximum = w.value;
    }
    let n = c.sampled as u64 - item.nulls;
    let population = if c.sampled == 0 { 0.0 } else { c.rows as f64 * (n as f64 / c.sampled as f64) };
    return ColumnResult { sample_nulls: item.nulls, sample_distinct_nonnull: item.distinct, sample_singletons_nonnull: item.singletons,
        null_fraction: if c.sampled == 0 { 0.0 } else { item.nulls as f64 / c.sampled as f64 }, distinct_is_sampled: c.rows > c.sampled as u64,
        estimated_distinct_nonnull: estimate_distinct(n,item.distinct,item.singletons,population),
        minimum: minimum, maximum: maximum, mcv_count: item.mcv_count, histogram_count: item.histogram_count };
}
fn entry<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Collector&, field: i64, index: i64, histogram: bool,
    meter: gs_work::Meter&, context: C&) -> Frequency {
    let status = prepare(b,slab,c,meter,context,Poll); if status != 0 { return Frequency { status: status }; }
    if field < 0 || field >= c.columns.len || index < 0 { return Frequency { status: gs_catalog::MISUSE }; }
    let count = if histogram { c.columns[field].histogram_count } else { c.columns[field].mcv_count };
    if index >= count { return Frequency { status: gs_catalog::MISUSE }; }
    let selected = selection_base(c,field) + (if histogram { c.config.mcv_entries } else { 0 }) + index;
    let v = value(b,slab,c,c.selections[selected],field,meter,context,Poll);
    return Frequency { status: v.status, value: v.value,
        sample_occurrences: if histogram { 0 } else { c.frequencies[field * c.config.mcv_entries + index] } };
}
// keys are caller-projected index-key column ordinals, in leading-key order.
// NULLs participate using typed not-distinct equivalence, including all-NULL
// prefixes. Observed distinct counts remain explicit; Haas-Stokes estimates
// include NULL-containing tuples. Matching rows = total / estimated distinct.
fn prefixes<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Collector&, keys: const i64[:], output: Prefix[:],
    meter: gs_work::Meter&, context: C&) -> i32 {
    let checked = prepare(b,slab,c,meter,context,Poll); if checked != 0 { return checked; }
    if keys.len < 1 || keys.len > 32 || output.len != keys.len { return gs_catalog::MISUSE; }
    for key in keys {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if key < 0 || key >= c.columns.len { return gs_catalog::MISUSE; }
    }
    let sorted = sort(b,slab,c,keys,meter,context,Poll); if sorted != 0 { return failed(c,sorted); }
    for prefix in keys.len {
        if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
        var distinct: u64 = 0; var nulls: u64 = 0; var singletons: u64 = 0; var run: u64 = 0;
        for i in c.sampled {
            var same = false;
            if i > 0 {
                let compared = compare(b,slab,c,c.order[i - 1],c.order[i],keys[..prefix + 1],meter,context,Poll);
                if compared.status != 0 { return failed(c,compared.status); } same = compared.order == 0;
            }
            if same { run += 1; }
            else { if run == 1 { singletons += 1; } distinct += 1; run = 1; }
        }
        if run == 1 { singletons += 1; }
        for i in c.sampled {
            var has_null = false;
            for key in keys[..prefix + 1] {
                let v = value(b,slab,c,c.order[i],key,meter,context,Poll); if v.status != 0 { return failed(c,v.status); }
                if v.value.is_null { has_null = true; break; }
            }
            if has_null { nulls += 1; }
        }
        let estimated = estimate_distinct(c.sampled as u64,distinct,singletons,c.rows as f64);
        output[prefix] = Prefix { terms: prefix + 1, sample_distinct: distinct, sample_null_tuples: nulls,
            sample_singletons: singletons, population: c.rows, sampled: c.sampled as u64,
            distinct_is_sampled: c.rows > c.sampled as u64, estimated_distinct: estimated,
            average_matching_rows: if estimated == 0.0 { 0.0 } else { c.rows as f64 / estimated } };
    }
    return 0;
}
// Register one supplied composite index after feeding the table scan. Arbitrary
// registration order is canonicalized, but duplicate index IDs are misuse.
fn collect_index<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Collector&, index: u64, keys: const i64[:],
    meter: gs_work::Meter&, context: C&) -> i32 {
    let checked = check(b,c); if checked != 0 { return checked; }
    if !gs_page::valid_object_id(index) || keys.len < 1 || keys.len > 32 { return gs_memory::MISUSE; }
    if keys.len > c.config.prefix_capacity - c.prefix_count { return gs_catalog::LIMIT; }
    var position = c.prefix_count;
    for i in c.prefix_count {
        if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
        if c.prefix_records[i].index == index { return gs_catalog::MISUSE; }
        if position == c.prefix_count && c.prefix_records[i].index > index { position = i; }
    }
    var computed: Prefix[32] = [Prefix {};32];
    let status = prefixes(b,slab,c,keys,computed[..keys.len],meter,context,Poll); if status != 0 { return status; }
    var i = c.prefix_count;
    while i > position {
        if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
        i -= 1; c.prefix_records[i + keys.len] = c.prefix_records[i];
    }
    for term in keys.len {
        if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
        c.prefix_records[position + term] = PrefixRecord { index: index, terms: (term + 1) as u32,
            population: c.rows, sampled: c.sampled as u64, distinct: computed[term].sample_distinct,
            nulls: computed[term].sample_null_tuples, singletons: computed[term].sample_singletons };
    }
    c.prefix_count += keys.len; return 0;
}
// Import one real index census. Counts refer to the index population, including
// partial/expression keys, never to the table reservoir. Arbitrary index order
// is canonicalized in O(prefix capacity); no second collector is constructed.
fn import_index<C,Poll>(b: const gs_memory::Broker&, c: Collector&, records: const PrefixRecord[:],
    meter: gs_work::Meter&, context: C&) -> i32 {
    let checked = check(b,c); if checked != 0 { return checked; }
    if records.len < 1 || records.len > 32 { return gs_catalog::MISUSE; }
    if records.len > c.config.prefix_capacity - c.prefix_count { return gs_catalog::LIMIT; }
    let first = records[0];
    if !gs_page::valid_object_id(first.index) || first.population > MAX_ROWS || first.leaf_pages == 0 ||
       first.sampled != first.population { return gs_catalog::MISUSE; }
    for i in records.len {
        if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
        let record = records[i];
        if record.index != first.index || record.terms != (i + 1) as u32 || record.population != first.population ||
           record.sampled != first.sampled || record.leaf_pages != first.leaf_pages || record.logical_bytes != first.logical_bytes ||
           record.nulls > record.sampled || !gs_catalog::statistics_cardinality(record.sampled,record.distinct,record.singletons) ||
           (record.population == 0 && record.logical_bytes != 0) ||
           (i > 0 && (record.distinct < records[i - 1].distinct || record.nulls < records[i - 1].nulls)) {
            return gs_catalog::MISUSE;
        }
    }
    var position = c.prefix_count;
    for i in c.prefix_count {
        if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
        if c.prefix_records[i].index == first.index { return gs_catalog::MISUSE; }
        if position == c.prefix_count && c.prefix_records[i].index > first.index { position = i; }
    }
    var i = c.prefix_count;
    while i > position {
        if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
        i -= 1; c.prefix_records[i + records.len] = c.prefix_records[i];
    }
    for i in records.len {
        if !gs_work::spend(meter,context,1,Poll) { return failed(c,meter.status); }
        c.prefix_records[position + i] = records[i];
    }
    c.prefix_count += records.len; return 0;
}
// Size/encode one current-format column. A zero-length output is a sizing pass;
// no sort is repeated and no borrowed value is retained inside the owning root.
fn encode_column<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: const Collector&, field: i64, output: u8[:],
    meter: gs_work::Meter&, context: C&) -> gs_value::SizeResult {
    let item = c.columns[field]; var offset: i64 = 40;
    if output.len != 0 {
        if output.len < 40 { return gs_value::SizeResult { status: gs_catalog::MISUSE }; }
        gs_page::write_u64(output,0,item.definition.id); gs_value::encode_type(item.definition.descriptor,output[8..16]);
        gs_page::write_u64(output,16,item.nulls); gs_page::write_u64(output,24,item.distinct);
        gs_page::write_u64(output,32,item.singletons);
    }
    for part in 4 {
        if !gs_work::spend(meter,context,1,Poll) { return gs_value::SizeResult { status: meter.status }; }
        let length_offset = offset; offset += 4;
        let count = if part < 2 { if (if part == 0 { item.minimum } else { item.maximum }) >= 0 { 1 } else { 0 } }
            else if part == 2 { item.mcv_count } else { item.histogram_count };
        if part >= 2 {
            if output.len != 0 { gs_page::write_u32(output,offset,count as u32); } offset += 4;
        }
        for i in count {
            let row = if part == 0 { item.minimum } else if part == 1 { item.maximum }
                else { c.selections[selection_base(c,field) + (if part == 3 { c.config.mcv_entries } else { 0 }) + i] };
            let v = value(b,slab,c,row,field,meter,context,Poll); if v.status != 0 { return gs_value::SizeResult { status: v.status }; }
            let size = 24 + gs_value::payload_size(v.value); let extra: i64 = if part == 2 { 8 } else { 0 };
            if part >= 2 {
                if output.len != 0 { gs_page::write_u32(output,offset,(size + extra) as u32); } offset += 4;
            }
            if size + extra > gs_value::MAX_VALUE_BYTES - offset { return gs_value::SizeResult { status: gs_catalog::LIMIT }; }
            if output.len != 0 {
                if !gs_page::contains(output,offset,size + extra) { return gs_value::SizeResult { status: gs_catalog::MISUSE }; }
                let encoded = gs_schema_expression::encode_default_metered(v.value,output[offset..offset + size],meter,context,Poll);
                if encoded != 0 { return gs_value::SizeResult { status: encoded }; }
                if part == 2 { gs_page::write_u64(output,offset + size,c.frequencies[field * c.config.mcv_entries + i]); }
            }
            offset += size + extra;
        }
        if output.len != 0 { gs_page::write_u32(output,length_offset,(offset - length_offset - 4) as u32); }
    }
    return gs_value::SizeResult { bytes: offset };
}
fn payload_size<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Collector&,
    meter: gs_work::Meter&, context: C&) -> gs_value::SizeResult {
    let status = prepare(b,slab,c,meter,context,Poll); if status != 0 { return gs_value::SizeResult { status: status }; }
    var blob_size: i64 = 4; var empty: u8[0] = [];
    for field in c.columns.len {
        if c.columns[field].encoded_bytes == 0 {
            let size = encode_column(b,slab,c,field,empty,meter,context,Poll);
            if size.status != 0 { return gs_value::SizeResult { status: size.status }; }
            c.columns[field].encoded_bytes = size.bytes;
        }
        let size = c.columns[field].encoded_bytes;
        if size > gs_value::MAX_VALUE_BYTES - blob_size - 4 { return gs_value::SizeResult { status: gs_catalog::LIMIT }; }
        blob_size += 4 + size;
    }
    let row_size = gs_value::row_prefix_size(4) + 16 + blob_size + 64 + PREFIX_BYTES * c.prefix_count;
    if row_size > gs_value::MAX_ROW_BYTES { return gs_value::SizeResult { status: gs_catalog::LIMIT }; }
    return gs_value::SizeResult { bytes: row_size };
}
// destination is an independent slab owner, never nested in a context of refs.
// Release the returned handle from destination. Catalog tags 150/151/152 and
// transactional publication remain the caller's responsibility.
fn payload<C,Poll>(b: gs_memory::Broker&, slab: gs_slab::Pool&, destination: gs_slab::Pool&, c: Collector&,
    meter: gs_work::Meter&, context: C&) -> gs_slab::Result {
    let size = payload_size(b,slab,c,meter,context,Poll); if size.status != 0 { return gs_slab::Result { status: size.status }; }
    let capacity = gs_slab::class_capacity(gs_slab::size_class(size.bytes)) as u64 + gs_slab::SLOT_CHARGE;
    if capacity > c.config.analysis_bytes - metadata_bytes(c.columns.len,c.config) - c.sample_capacity_bytes { return gs_slab::Result { status: gs_catalog::LIMIT }; }
    let allocated = gs_slab::allocate_checked(destination,b,c.owner,gs_memory::QUERY,gs_slab::ROW,size.bytes,gs_memory::Handle {},false);
    if allocated.status != 0 { return allocated; }
    let storage = destination.slots[allocated.handle.index]; let start = storage.offset;
    let metadata_size = 64 + PREFIX_BYTES * c.prefix_count;
    let blob_size = size.bytes - gs_value::row_prefix_size(4) - 16 - metadata_size;
    let blob = start + gs_value::row_prefix_size(4) + 16; let metadata = blob + blob_size;
    gs_page::write_u16(destination.bytes,start,4); gs_page::write_u16(destination.bytes,start + 2,0);
    gs_page::write_u32(destination.bytes,start + 4,(16 + blob_size + metadata_size) as u32);
    gs_page::write_u32(destination.bytes,start + 8,0); gs_page::write_u32(destination.bytes,start + 12,8);
    gs_page::write_u32(destination.bytes,start + 16,16); gs_page::write_u32(destination.bytes,start + 20,(16 + blob_size) as u32);
    gs_page::write_u32(destination.bytes,start + 24,(16 + blob_size + metadata_size) as u32); destination.bytes[start + 28] = 0;
    gs_page::write_u64(destination.bytes,start + 29,c.rows); gs_page::write_u64(destination.bytes,start + 37,c.sampled as u64);
    gs_page::write_u32(destination.bytes,blob,c.columns.len as u32); var offset = blob + 4;
    for field in c.columns.len {
        let bytes = c.columns[field].encoded_bytes; gs_page::write_u32(destination.bytes,offset,bytes as u32); offset += 4;
        let encoded = encode_column(b,slab,c,field,destination.bytes[offset..offset + bytes],meter,context,Poll);
        if encoded.status != 0 {
            var h = allocated.handle; let released = gs_slab::release(destination,b,h);
            return gs_slab::Result { status: if released != 0 { released } else { encoded.status } };
        }
        offset += bytes;
    }
    let magic = "GSSTAT02";
    for i in magic.len { destination.bytes[metadata + i] = magic[i]; }
    gs_page::write_u32(destination.bytes,metadata + 8,SAMPLING_VERSION); gs_page::write_u32(destination.bytes,metadata + 12,0);
    gs_page::write_u64(destination.bytes,metadata + 16,c.config.sample_rows as u64); gs_page::write_u64(destination.bytes,metadata + 24,c.config.seed);
    gs_page::write_u64(destination.bytes,metadata + 32,c.logical_bytes); gs_page::write_u64(destination.bytes,metadata + 40,c.leaf_pages);
    gs_page::write_u64(destination.bytes,metadata + 48,c.changes_since_analyze); gs_page::write_u32(destination.bytes,metadata + 56,c.prefix_count as u32);
    gs_page::write_u32(destination.bytes,metadata + 60,0);
    for i in c.prefix_count {
        if !gs_work::spend(meter,context,1,Poll) {
            var h = allocated.handle; let released = gs_slab::release(destination,b,h);
            return gs_slab::Result { status: if released != 0 { released } else { meter.status } };
        }
        let record = c.prefix_records[i]; let at = metadata + 64 + i * PREFIX_BYTES;
        gs_page::write_u64(destination.bytes,at,record.index); gs_page::write_u32(destination.bytes,at + 8,record.terms);
        gs_page::write_u32(destination.bytes,at + 12,if record.population == record.sampled { 1 } else { 0 });
        gs_page::write_u64(destination.bytes,at + 16,record.population); gs_page::write_u64(destination.bytes,at + 24,record.sampled);
        gs_page::write_u64(destination.bytes,at + 32,record.distinct); gs_page::write_u64(destination.bytes,at + 40,record.nulls);
        gs_page::write_u64(destination.bytes,at + 48,record.singletons); gs_page::write_u64(destination.bytes,at + 56,record.leaf_pages);
        gs_page::write_u64(destination.bytes,at + 64,record.logical_bytes);
    }
    return allocated;
}
fn close(b: gs_memory::Broker&, slab: gs_slab::Pool&, c: Collector&) -> i32 {
    if !c.active { return gs_catalog::MISUSE; }
    // Cleanup must complete after cancellation/work exhaustion; bounded by the
    // admitted sample capacity and performs no allocation or external work.
    for i in c.sample.len {
        if c.sample[i].row.pool != 0 { let status = gs_slab::release(slab,b,c.sample[i].row); if status != 0 { return status; } }
    }
    c.active = false; return 0;
}

struct Stored {
    status: i32 = 0, summary: Summary = Summary {}, columns: const u8[:] = "", metadata: const u8[:] = ""
}
// Standalone decoder for a raw tag153 payload. Catalog loading validates
// the same record before exposing a View to the compiler or inspection.
fn decode<C,Poll>(bytes: const u8[:], collection_sequence: u64, meter: gs_work::Meter&, context: C&) -> Stored {
    let checked = gs_catalog::statistics_payload_metered(bytes,meter,context,Poll);
    if checked != 0 { return Stored { status: checked }; }
    return decode_view(bytes,collection_sequence,meter,context,Poll);
}
// The input must be the direct slice of an already validated catalog record.
// Borrow the distribution lists; do not verify every sampled key again.
fn decode_view<C,Poll>(bytes: const u8[:], collection_sequence: u64, meter: gs_work::Meter&, context: C&) -> Stored {
    let directory = gs_value::validate_directory_metered(bytes,meter,context,Poll);
    if directory.status != 0 { return Stored { status: directory.status }; }
    let total = gs_value::decode_field_metered(bytes,directory,0,gs_value::Type {},meter,context,Poll);
    let sampled = gs_value::decode_field_metered(bytes,directory,1,gs_value::Type {},meter,context,Poll);
    let columns = gs_value::decode_field_metered(bytes,directory,2,gs_value::Type { tag: gs_value::BLOB },meter,context,Poll);
    let metadata = gs_value::decode_field_metered(bytes,directory,3,gs_value::Type { tag: gs_value::BLOB },meter,context,Poll);
    if total.status != 0 { return Stored { status: total.status }; }
    if sampled.status != 0 { return Stored { status: sampled.status }; }
    if columns.status != 0 { return Stored { status: columns.status }; }
    if metadata.status != 0 { return Stored { status: metadata.status }; }
    let m = metadata.value.bytes; let rows = total.value.integer as u64; let count = sampled.value.integer as u64;
    let changes = gs_page::read_u64(m,48); let logical = gs_page::read_u64(m,32);
    return Stored { summary: Summary { seed: gs_page::read_u64(m,24), collection_sequence: collection_sequence,
        total_rows: rows, sampled_rows: count, sample_capacity: gs_page::read_u64(m,16),
        logical_bytes: logical, leaf_pages: gs_page::read_u64(m,40),
        average_width: if rows == 0 { 0.0 } else { logical as f64 / rows as f64 },
        changes_since_analyze: changes, sampled_estimates: rows > count, stale: changes != 0 },
        columns: columns.value.bytes, metadata: m };
}
struct PrefixResult { status: i32 = 0, index: u64 = 0, prefix: Prefix = Prefix {} }
fn stored_prefix<C,Poll>(stored: Stored, index: u64, terms: u32, meter: gs_work::Meter&, context: C&) -> PrefixResult {
    if stored.status != 0 { return PrefixResult { status: stored.status }; }
    if stored.metadata.len < 64 { return PrefixResult { status: gs_catalog::CORRUPT }; }
    let count: i64 = gs_page::read_u32(stored.metadata,56);
    if stored.metadata.len != 64 + count * PREFIX_BYTES { return PrefixResult { status: gs_catalog::CORRUPT }; }
    // The validated records are sorted: bounded binary search, O(log prefixes).
    var low: i64 = 0; var high = count;
    while low < high {
        if !gs_work::spend(meter,context,1,Poll) { return PrefixResult { status: meter.status }; }
        let mid = low + (high - low) / 2; let at = 64 + PREFIX_BYTES * mid;
        let id = gs_page::read_u64(stored.metadata,at); let term = gs_page::read_u32(stored.metadata,at + 8);
        if id < index || (id == index && term < terms) { low = mid + 1; }
        else { high = mid; }
    }
    if low == count { return PrefixResult { status: gs_catalog::NOT_FOUND }; }
    let at = 64 + PREFIX_BYTES * low; let id = gs_page::read_u64(stored.metadata,at); let term = gs_page::read_u32(stored.metadata,at + 8);
    if id != index || term != terms { return PrefixResult { status: gs_catalog::NOT_FOUND }; }
    let population = gs_page::read_u64(stored.metadata,at + 16); let sampled = gs_page::read_u64(stored.metadata,at + 24);
    let d = gs_page::read_u64(stored.metadata,at + 32); let singletons = gs_page::read_u64(stored.metadata,at + 48);
    if sampled > population || !gs_catalog::statistics_cardinality(sampled,d,singletons) {
        return PrefixResult { status: gs_catalog::CORRUPT };
    }
    let estimated = estimate_distinct(sampled,d,singletons,population as f64);
    return PrefixResult { index: id, prefix: Prefix { terms: term as i64, sample_distinct: d,
        sample_null_tuples: gs_page::read_u64(stored.metadata,at + 40), sample_singletons: singletons,
        population: population, sampled: sampled, leaf_pages: gs_page::read_u64(stored.metadata,at + 56),
        logical_bytes: gs_page::read_u64(stored.metadata,at + 64), distinct_is_sampled: population > sampled, estimated_distinct: estimated,
        average_matching_rows: if estimated == 0.0 { 0.0 } else { population as f64 / estimated } } };
}
struct StoredColumn {
    status: i32 = 0, column: ColumnResult = ColumnResult {}, mcv: const u8[:] = "", histogram: const u8[:] = ""
}
fn stored_column<C,Poll>(stored: Stored, id: u64, meter: gs_work::Meter&, context: C&) -> StoredColumn {
    if stored.status != 0 { return StoredColumn { status: stored.status }; }
    var columns = gs_catalog::list(stored.columns,1024); if columns.status != 0 { return StoredColumn { status: columns.status }; }
    for i in columns.count {
        if !gs_work::spend(meter,context,1,Poll) { return StoredColumn { status: meter.status }; }
        let span = gs_catalog::next(stored.columns,columns); if columns.status != 0 { return StoredColumn { status: columns.status }; }
        let bytes = stored.columns[span.offset..span.offset + span.length];
        if bytes.len < 64 { return StoredColumn { status: gs_catalog::CORRUPT }; }
        if gs_page::read_u64(bytes,0) != id { continue; }
        let descriptor, type_status = gs_value::decode_type(bytes[8..16]); if type_status != 0 { return StoredColumn { status: type_status }; }
        let nulls = gs_page::read_u64(bytes,16); let d = gs_page::read_u64(bytes,24); let singletons = gs_page::read_u64(bytes,32);
        if nulls > stored.summary.sampled_rows || d > stored.summary.sampled_rows - nulls || singletons > d {
            return StoredColumn { status: gs_catalog::CORRUPT };
        }
        var minimum = gs_value::Value { descriptor: descriptor, bytes: bytes[..0] }; var maximum = minimum;
        var mcv: const u8[:] = bytes[..0]; var histogram: const u8[:] = bytes[..0]; var offset: i64 = 40;
        for part in 4 {
            if !gs_work::spend(meter,context,1,Poll) { return StoredColumn { status: meter.status }; }
            if !gs_page::contains(bytes,offset,4) { return StoredColumn { status: gs_catalog::CORRUPT }; }
            let length: i64 = gs_page::read_u32(bytes,offset); offset += 4;
            if !gs_page::contains(bytes,offset,length) { return StoredColumn { status: gs_catalog::CORRUPT }; }
            let payload = bytes[offset..offset + length]; offset += length;
            if part < 2 && length != 0 {
                let decoded = gs_schema_expression::decode_default_metered(payload,meter,context,Poll);
                if decoded.status != 0 { return StoredColumn { status: decoded.status }; }
                if part == 0 { minimum = decoded.value; } else { maximum = decoded.value; }
            }
            if part == 2 { mcv = payload; } else if part == 3 { histogram = payload; }
        }
        let sampled = stored.summary.sampled_rows; let n = sampled - nulls;
        let population = if sampled == 0 { 0.0 } else { stored.summary.total_rows as f64 * (n as f64 / sampled as f64) };
        let m = gs_catalog::list(mcv,256); let h = gs_catalog::list(histogram,256);
        if m.status != 0 || h.status != 0 { return StoredColumn { status: gs_catalog::CORRUPT }; }
        return StoredColumn { column: ColumnResult { sample_nulls: nulls, sample_distinct_nonnull: d, sample_singletons_nonnull: singletons,
            null_fraction: if sampled == 0 { 0.0 } else { nulls as f64 / sampled as f64 },
            distinct_is_sampled: stored.summary.sampled_estimates, estimated_distinct_nonnull: estimate_distinct(n,d,singletons,population),
            minimum: minimum, maximum: maximum, mcv_count: m.count, histogram_count: h.count }, mcv: mcv, histogram: histogram };
    }
    return StoredColumn { status: gs_catalog::NOT_FOUND };
}

struct McvList { status: i32 = 0, ready: bool = false, occurrences: u64 = 0 }
fn estimate_mcv<C,Poll>(column: StoredColumn, values: Frequency[:], floor: u64,
    meter: gs_work::Meter&, context: C&) -> McvList {
    var list = gs_catalog::list(column.mcv,256);
    if list.status != 0 || list.count < values.len { return McvList { status: gs_catalog::CORRUPT }; }
    var total: u64 = 0;
    for i in values.len {
        if meter.remaining == floor { return McvList {}; }
        if !gs_work::spend(meter,context,1,Poll) { return McvList { status: meter.status }; }
        let span = gs_catalog::next(column.mcv,list);
        if list.status != 0 || span.length < 32 { return McvList { status: gs_catalog::CORRUPT }; }
        let end = span.offset + span.length - 8;
        // Scalar decoding spends three fixed units and at most one per
        // payload byte, including strict UTF-8. Admit the entire comparison
        // step against the soft estimate allowance, not the mandatory meter.
        if span.length as u64 > meter.remaining - floor { return McvList {}; }
        let decoded = gs_schema_expression::decode_default_metered(column.mcv[span.offset..end],meter,context,Poll);
        if decoded.status != 0 { return McvList { status: decoded.status }; }
        let count = gs_page::read_u64(column.mcv,end);
        values[i] = Frequency { value: decoded.value, sample_occurrences: count }; total += count;
    }
    return McvList { ready: true, occurrences: total };
}

struct JoinEstimate { status: i32 = 0, ready: bool = false, selectivity: f64 = 0.0 }
// §21: frequency products for typed overlap, then uniform estimates only
// for the residual mass. PostgreSQL's eqjoinsel_inner takes the smaller
// estimate in both directions because uncovered key sets may differ:
// https://doxygen.postgresql.org/selfuncs_8c_source.html
// Work is O(M*N) typed comparisons, each metered including variable payload
// bytes. Space is O(M+N) borrowed values, capped at the default list size
// per side. An incomplete estimate is never used or reported as exact.
fn join_overlap<C,Poll>(a: StoredColumn, b: StoredColumn, samples_a: u64, samples_b: u64,
    distinct_a: f64, distinct_b: f64, allowance: u64&, meter: gs_work::Meter&, context: C&) -> JoinEstimate {
    let ac = min(a.column.mcv_count,DEFAULT_MCV_ENTRIES); let bc = min(b.column.mcv_count,DEFAULT_MCV_ENTRIES);
    if ac == 0 || bc == 0 || allowance == 0 { return JoinEstimate {}; }
    let budget: u64 = allowance;
    let start = meter.remaining; let floor = start - min(budget,start / 8);
    if start == floor { return JoinEstimate {}; }
    defer allowance -= start - meter.remaining;
    var left: Frequency[DEFAULT_MCV_ENTRIES] = [Frequency {};DEFAULT_MCV_ENTRIES];
    var right: Frequency[DEFAULT_MCV_ENTRIES] = [Frequency {};DEFAULT_MCV_ENTRIES];
    let al = estimate_mcv(a,left[..ac],floor,meter,context,Poll);
    if al.status != 0 || !al.ready { return JoinEstimate { status: al.status }; }
    let bl = estimate_mcv(b,right[..bc],floor,meter,context,Poll);
    if bl.status != 0 || !bl.ready { return JoinEstimate { status: bl.status }; }
    var matched_a: u64 = 0; var matched_b: u64 = 0; var matches: i64 = 0; var pairs: f64 = 0.0;
    for l in left[..ac] {
        for r in right[..bc] {
            // compare_metered charges 64 base units, two validations
            // and at most the payload sum for TEXT validation plus
            // the common prefix for TEXT/BLOB ordering.
            let ap = l.value.bytes.len as u64; let bp = r.value.bytes.len as u64;
            if 66 + ap + bp + min(ap,bp) > meter.remaining - floor { return JoinEstimate {}; }
            let compared = gs_equivalence::compare_metered(l.value,r.value,meter,context,Poll);
            if compared.status != 0 { return JoinEstimate { status: compared.status }; }
            if compared.order != 0 { continue; }
            pairs += (l.sample_occurrences as f64) * r.sample_occurrences;
            matched_a += l.sample_occurrences; matched_b += r.sample_occurrences; matches += 1;
            break;
        }
    }
    let ua: f64 = al.occurrences - matched_a; let ub: f64 = bl.occurrences - matched_b;
    let ra: f64 = samples_a - a.column.sample_nulls - al.occurrences;
    let rb: f64 = samples_b - b.column.sample_nulls - bl.occurrences;
    let left_pairs = ua * rb / max(1.0,distinct_b - bc) + ra * (ub + rb) / max(1.0,distinct_b - matches);
    let right_pairs = ub * ra / max(1.0,distinct_a - ac) + rb * (ua + ra) / max(1.0,distinct_a - matches);
    return JoinEstimate { ready: true, selectivity: (pairs + min(left_pairs,right_pairs)) / ((samples_a as f64) * samples_b) };
}

// The counter's position within an already validated catalog payload.
fn change_counter_offset<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i64, i32 {
    let directory = gs_value::validate_directory_metered(bytes,meter,context,Poll);
    if directory.status != 0 { return -1,directory.status; }
    if directory.fields != 4 { return -1,gs_catalog::CORRUPT; }
    let metadata = directory.values + gs_page::read_u32(bytes,20) as i64;
    if !gs_page::contains(bytes,metadata,64) { return -1,gs_catalog::CORRUPT; }
    return metadata + 48,0;
}
fn account_payload_changes<C,Poll>(bytes: u8[:], changes: u64, meter: gs_work::Meter&, context: C&) -> i32 {
    let at,status = change_counter_offset(bytes,meter,context,Poll); if status != 0 { return status; }
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    gs_page::write_u64(bytes,at,saturating_changes(gs_page::read_u64(bytes,at),changes)); return 0;
}
