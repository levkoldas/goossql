import goossql from "../../src";
import goossql.explain;
import goossql.inspection;
import goossql.query_compile;
import mutation_fixture from "../fixtures";

const PRIVATE = "EXPLAIN_PRIVATE_LITERAL_72941";
const STORED = "INSPECTION_PRIVATE_VALUE_62853";
fn contains(bytes: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > bytes.len { return false; }
    for i in bytes.len - needle.len + 1 { if gs_bytes::matches(bytes,i,needle) { return true; } }
    return false;
}
fn publish(label: const u8[:], bytes: const u8[:], scratch: u8[:]) {
    assert(scratch.len >= 2 * bytes.len); let digits = "0123456789abcdef";
    for i in bytes.len { scratch[2 * i] = digits[(bytes[i] >> 4) as i64]; scratch[2 * i + 1] = digits[(bytes[i] & 15) as i64]; }
    print(label," ",scratch[..2 * bytes.len]);
}
fn catalog(cache: gs_catalog::Cache&) {
    for id in 16..24 {
        let output = cache.bytes[cache.used..];
        let size = if id == 16 { gs_mutation_fixture::table_record(output,3) }
            else if id == 17 || id == 21 || id == 23 { gs_mutation_fixture::index_record(output,id as u64,(id - 13) as u64) }
            else { gs_mutation_fixture::constraint_record(output,id as u64) };
        cache.entries[cache.count] = gs_catalog::Entry { id: id as u64, kind: gs_page::read_u16(output,2), offset: cache.used, length: size };
        cache.count += 1; cache.used += size;
    }
    cache.valid = true; cache.generation = 1;
}
fn statistics_record(output: u8[:], payload: const u8[:]) -> i64 {
    var fields: gs_catalog::Field[9] = [gs_catalog::Field {};9]; var pool: u8[16384] = [0;16384]; var used: i64 = 0;
    gs_mutation_fixture::put(fields,0,pool,used,1,"stats_t"); gs_mutation_fixture::number(fields,1,pool,used,2,9);
    gs_mutation_fixture::number(fields,2,pool,used,3,1,4); gs_mutation_fixture::put(fields,3,pool,used,4,"ANALYZE t");
    var dependencies: u8[32] = [0;32]; let length = gs_mutation_fixture::dependencies(dependencies,[16 as u64],[gs_catalog::MAX_ID]);
    gs_mutation_fixture::put(fields,4,pool,used,5,dependencies[..length]); gs_mutation_fixture::number(fields,5,pool,used,150,16);
    gs_mutation_fixture::number(fields,6,pool,used,151,gs_statistics::FORMAT_VERSION,4); gs_mutation_fixture::number(fields,7,pool,used,152,55);
    gs_mutation_fixture::put(fields,8,pool,used,153,payload);
    let result = gs_catalog::encode(gs_catalog::STATISTICS,24,fields,pool[..used],output); assert(result.status == 0); return result.bytes;
}
fn collect(broker: gs_memory::Broker&, owner: gs_memory::Handle, cache: gs_catalog::Cache&) {
    var slab = gs_slab::Pool {}; var destination = gs_slab::Pool {};
    assert(gs_slab::init(slab,broker,9723) == 0 && gs_slab::init(destination,broker,9724) == 0);
    let config = gs_statistics::Config { sample_rows: 4, mcv_entries: 2, histogram_entries: 2, seed: 71, collection_sequence: 55, prefix_capacity: 4 };
    var lease = gs_host::Lease {};
    assert(gs_host::admit(broker,owner,gs_memory::METADATA,gs_statistics::metadata_bytes(7,config),lease).status == 0);
    {
        var collector = gs_statistics::Collector {}; var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        var definitions: gs_statistics::Definition[7] = [gs_statistics::Definition {};7];
        for i in 7 { definitions[i] = gs_statistics::Definition { id: (i + 1) as u64,
            descriptor: if i < 5 { gs_integrity_fixture::TYPES[i] } else { gs_value::Type {} } }; }
        assert(gs_statistics::open(broker,collector,owner,definitions,config,lease,meter,context,gs_work::uninterrupted) == 0);
        for i in 3 {
            let values = [gs_value::Value { is_null: false, integer: i + 1 },
                gs_value::Value { descriptor: gs_integrity_fixture::TYPES[1], is_null: false, bytes: STORED },
                gs_value::Value { descriptor: gs_integrity_fixture::TYPES[2], is_null: false, real: 1.25 },
                gs_value::Value { descriptor: gs_integrity_fixture::TYPES[3], is_null: false, integer: 1 },
                gs_value::Value { descriptor: gs_integrity_fixture::TYPES[4], is_null: false, bytes: STORED },
                gs_value::Value { is_null: false, integer: -(i + 1) },gs_value::Value { is_null: true }];
            assert(gs_statistics::feed(broker,slab,collector,values,meter,context,gs_work::uninterrupted) == 0);
        }
        assert(gs_statistics::add_leaf_pages(broker,collector,1,meter,context,gs_work::uninterrupted) == 0);
        assert(gs_statistics::collect_index(broker,slab,collector,21,[0 as i64],meter,context,gs_work::uninterrupted) == 0);
        let encoded = gs_statistics::payload(broker,slab,destination,collector,meter,context,gs_work::uninterrupted); assert(encoded.status == 0);
        let payload = gs_slab::view(destination,broker,encoded.handle); assert(payload.status == 0);
        assert(gs_statistics::account_payload_changes(payload.bytes,2,meter,context,gs_work::uninterrupted) == 0);
        let length = statistics_record(cache.bytes[cache.used..],payload.bytes);
        cache.entries[cache.count] = gs_catalog::Entry { id: 24, kind: gs_catalog::STATISTICS, offset: cache.used, length: length };
        cache.count += 1; cache.used += length;
        var handle = encoded.handle; assert(gs_slab::release(destination,broker,handle) == 0);
        assert(gs_statistics::close(broker,slab,collector) == 0);
    }
    assert(gs_host::release(broker,lease) == 0);
}
struct Interrupt { calls: i64 = 0, at: i64 = 1 }
fn interrupt(context: Interrupt&) -> i32 {
    context.calls += 1; return if context.calls == context.at { gs_work::CANCELLED } else { 0 };
}
fn explanation(broker: gs_memory::Broker&, owner: gs_memory::Handle, cache: const gs_catalog::Cache&,
    lease: gs_host::Lease, output: u8[:], scratch: u8[:], sql: const u8[:], label: const u8[:], generation: u64, absent: bool, stale: bool) {
    var metadata_lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,16777216,metadata_lease).status == 0);
    {
        var ast = gs_parser::Ast {}; var scalar = gs_binder::Plan {}; var workspace = gs_query_compile::Workspace {};
        var plan = gs_relational::Plan {}; var hosts = gs_query_catalog::Hosts {}; let schema = gs_catalog::view(cache);
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        let compiled = gs_query_compile::prepare_bound_metered(sql,"",schema,hosts,workspace,ast,scalar,plan,
            gs_query_compile::Options { schema_epoch: 9, function_epoch: 4 },broker,metadata_lease,meter,context,gs_work::uninterrupted);
        assert(compiled.status == 0);
        let view = gs_relational::view(plan);
        let metadata = gs_explain::capture(view,schema,generation,gs_query_execute::Options { memory_bytes: 8192 },0,meter,context,gs_work::uninterrupted);
        assert(metadata.status == 0 && metadata.statistics_absent == absent && metadata.statistics_stale == stale);
        let size = gs_explain::required_size(view,schema,metadata,gs_explain::JSON,meter,context,gs_work::uninterrupted);
        assert(size.status == 0 && size.required > 0 && size.required < output.len && size.written == 0);
        for i in size.required { output[i] = 211; }
        let short = gs_explain::copy(view,schema,metadata,gs_explain::JSON,broker,lease,output[..size.required - 1],meter,context,gs_work::uninterrupted);
        assert(short.status == gs_catalog::LIMIT && short.required == size.required && short.written == 0);
        for i in size.required { assert(output[i] == 211); }
        let copied = gs_explain::copy(view,schema,metadata,gs_explain::JSON,broker,lease,output[..size.required],meter,context,gs_work::uninterrupted);
        assert(copied.status == 0 && copied.written == size.required && copied.required == size.required);
        assert(goossql::utf8_validate(output[..copied.written]).status == 0 && !contains(output[..copied.written],PRIVATE));
        assert(!contains(output[..copied.written],STORED) && !contains(output[..copied.written],"SELECT ") && !contains(output[..copied.written],"CREATE "));
        publish(label,output[..copied.written],scratch);
        let text = gs_explain::copy(view,schema,metadata,gs_explain::TEXT,broker,lease,output,meter,context,gs_work::uninterrupted);
        assert(text.status == 0 && contains(output[..text.written],"EXPLAIN TEXT") && contains(output[..text.written],"Operator #"));
        assert(contains(output[..text.written],"estimated_rows") && contains(output[..text.written],"statistics_generation") && !contains(output[..text.written],PRIVATE));
        var cancelled = gs_work::Meter { remaining: 10000000, interval: 1 }; var interrupted = Interrupt { at: 11 };
        let stopped = gs_explain::required_size(view,schema,metadata,gs_explain::JSON,cancelled,interrupted,interrupt);
        assert(stopped.status == gs_work::CANCELLED && stopped.written == 0 && interrupted.calls == 11);
        var limited = gs_work::Meter { remaining: 5 };
        assert(gs_explain::required_size(view,schema,metadata,gs_explain::JSON,limited,context,gs_work::uninterrupted).status == gs_work::LIMIT);
    }
    assert(gs_host::release(broker,metadata_lease) == 0);
}
fn inspection(broker: gs_memory::Broker&, cache: const gs_catalog::Cache&, lease: gs_host::Lease, output: u8[:], scratch: u8[:]) {
    let schema = gs_catalog::view(cache); let metadata = gs_inspection::Metadata { schema_epoch: 9, statistics_generation: 77 };
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    let size = gs_inspection::required_size(schema,metadata,meter,context,gs_work::uninterrupted); assert(size.status == 0 && size.required < output.len);
    for i in size.required { output[i] = 222; }
    let short = gs_inspection::copy(schema,metadata,broker,lease,output[..size.required - 1],meter,context,gs_work::uninterrupted);
    assert(short.status == gs_catalog::LIMIT && short.required == size.required && short.written == 0);
    for i in size.required { assert(output[i] == 222); }
    let copied = gs_inspection::copy(schema,metadata,broker,lease,output[..size.required],meter,context,gs_work::uninterrupted);
    assert(copied.status == 0 && copied.written == size.required);
    assert(contains(output[..copied.written],"\"hidden\":true") && contains(output[..copied.written],"\"total_rows\":3"));
    assert(!contains(output[..copied.written],STORED) && !contains(output[..copied.written],"CREATE ") && !contains(output[..copied.written],"ANALYZE t"));
    publish("ADMIN_INSPECTION",output[..copied.written],scratch);
    var cancellation = gs_work::Meter { remaining: 10000000, interval: 1 }; var interrupted = Interrupt { at: 7 };
    assert(gs_inspection::required_size(schema,metadata,cancellation,interrupted,interrupt).status == gs_work::CANCELLED && interrupted.calls == 7);
    let bad = gs_inspection::copy(schema,metadata,broker,gs_host::Lease {},output,meter,context,gs_work::uninterrupted);
    assert(bad.status == gs_catalog::MISUSE && bad.written == 0);
}
fn escaping(bytes: u8[:], scratch: u8[:]) {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    var writer = gs_administrative_output::Writer { output: bytes, copying: true };
    gs_administrative_output::string(writer,"café\"\\\n\t",meter,context,gs_work::uninterrupted);
    let result = gs_administrative_output::finish(writer); assert(result.status == 0);
    assert(bytes[..result.written] == "\"café\\\"\\\\\\u000a\\u0009\"");
    publish("ADMIN_ESCAPING",bytes[..result.written],scratch);
    let invalid: u8[2] = [0xc0,0x80]; var other = gs_administrative_output::Writer { output: bytes, copying: true };
    gs_administrative_output::string(other,invalid,meter,context,gs_work::uninterrupted); assert(other.status == gs_value::TYPE && other.required == 0);
}
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9721,0) == 0);
    var native_owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var tracker = gs_native_budget::Tracker {}; var error = gs_native::Error {};
    assert(gs_native::init(error) == 0 && gs_native_budget::attach(broker,tracker,native_owner).status == 0);
    var owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
    var storage_lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::METADATA,65536,storage_lease).status == 0);
    var output_lease = gs_host::Lease {}; assert(gs_host::admit(broker,owner,gs_memory::QUERY,393216,output_lease).status == 0);
    {
        var bytes: u8[65536] = [0;65536]; var entries: gs_catalog::Entry[16] = [gs_catalog::Entry {};16];
        var cache = gs_catalog::Cache { entries: entries, bytes: bytes }; catalog(cache);
        var output: u8[131072] = [0;131072]; var scratch: u8[262144] = [0;262144];
        explanation(broker,owner,cache,output_lease,output,scratch,"SELECT a,'EXPLAIN_PRIVATE_LITERAL_72941' FROM t WHERE a=2 ORDER BY a DESC NULLS LAST","ADMIN_EXPLAIN_ABSENT",76,true,false);
        collect(broker,owner,cache);
        explanation(broker,owner,cache,output_lease,output,scratch,"SELECT a,'EXPLAIN_PRIVATE_LITERAL_72941' FROM t WHERE a=2 ORDER BY a DESC NULLS LAST","ADMIN_EXPLAIN_STALE",77,false,true);
        explanation(broker,owner,cache,output_lease,output,scratch,"WITH x AS(SELECT a FROM t) SELECT x.a,COUNT(*) FROM x JOIN t ON x.a=t.a GROUP BY x.a ORDER BY x.a","ADMIN_EXPLAIN_GRAPH",77,false,true);
        inspection(broker,cache,output_lease,output,scratch); escaping(output[..128],scratch);
    }
    assert(gs_host::release(broker,output_lease) == 0 && gs_host::release(broker,storage_lease) == 0);
    assert(gs_memory::close(broker,owner) == 0 && gs_native_budget::shutdown(broker,tracker).status == 0 && gs_memory::close(broker,native_owner) == 0);
    print("administrative prepared explanations, exact copies, privacy, statistics and cancellation passed");
}
