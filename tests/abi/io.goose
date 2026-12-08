import os;
import goossql from "../../src";
import goossql.native;
import goossql.budget_io;
import goossql.statement_metrics;

struct PackedNative {
    tag: u8 = 194, result: u64 = 0, stats: gs_native::MemoryStats = gs_native::MemoryStats {},
    error: gs_native::Error = gs_native::Error {}
}

fn packed_native_fields(fields: PackedNative&) {
    assert(gs_native::runtime_identity(fields.result,fields.error) == 0 && fields.result != 0);
    assert(gs_native::memory_stats(fields.stats,fields.error) == 0 && fields.stats.ceiling_bytes == gs_native::DEFAULT_METADATA_CEILING);
    let original = fields.result;
    assert(gs_native::cancel_generation(0,fields.result,fields.error) == gs_native::INVALID);
    assert(fields.result == original && fields.tag == 194 && fields.error.code == gs_native::INVALID);
}

fn main() {
    let arguments = args();
    assert(arguments.len == 2);
    var error = gs_native::Error {};
    assert(gs_native::init(error) == 0);
    // The 105-byte stride puts the second carrier at a different residue mod 8.
    // At least one call supplies deliberately unaligned outputs.
    var packed: PackedNative[2] = [PackedNative {};2];
    packed_native_fields(packed[0]);
    packed_native_fields(packed[1]);
    var capabilities = gs_native::Capabilities {};
    assert(gs_native::capabilities(capabilities,error) == 0);
    assert(capabilities.abi_revision == 1 && capabilities.qualified_durable == 1);
    assert(capabilities.qualified_primitives == capabilities.implemented_primitives);
    var directory = gs_native::open_directory(arguments[1]);
    assert(directory.status == 0);
    var name: u8[41] = [0;41];
    var length: i64 = 0;
    var file = gs_native::create_temp(directory.handle,name,length);
    assert(file.status == 0 && length == 41);
    let content = "Goose native positioned I/O";
    var broker = gs_memory::Broker {}; var tracker = gs_native_budget::Tracker {};
    var budget = gs_native::IOBudget {};
    var adapter = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: budget };
    let written = adapter.write(file.handle,content,4096);
    assert(written.status == 0 && written.bytes == content.len);
    assert(budget.native_write_bytes == content.len as u64 && budget.journal_bytes_written == 0);
    assert(adapter.sync_file(file.handle,error) == 0 && budget.sync_operations == 1);
    var read: u8[64] = [255;64];
    let loaded = adapter.read(file.handle,read,4096);
    assert(loaded.status == 0 && loaded.bytes == content.len);
    for i in content.len { assert(read[i] == content[i]); }
    assert(budget.native_read_bytes == content.len as u64);
    let staged = adapter.write_journal(file.handle,content,4096);
    assert(staged.status == 0 && staged.bytes == content.len);
    assert(budget.native_write_bytes == 2 * content.len as u64 && budget.journal_bytes_written == content.len as u64);
    var partial = gs_native::IOBudget { calls_left: 1 };
    let exhausted = gs_native::read_all(file.handle,read,4096,partial);
    assert(exhausted.status == gs_native::EXHAUSTED && exhausted.bytes == content.len as u64);
    assert(partial.native_read_bytes == content.len as u64 && partial.calls_left == 0);
    var metrics = gs_statement_metrics::Carrier {};
    gs_statement_metrics::drain_io(metrics,partial); gs_statement_metrics::drain_io(metrics,partial);
    assert(metrics.value.counters.native_read_bytes == content.len as u64);
    var identity = gs_native::FileInfo {};
    assert(gs_native::file_identity(file.handle,identity,error) == 0);
    assert(identity.size == 4096 + content.len as u64 && identity.link_count == 1);
    var token: u64 = 0;
    var generation: u64 = 0;
    var requested: u32 = 0;
    assert(gs_native::cancel_create(token,error) == 0);
    assert(gs_native::cancel_generation(token,generation,error) == 0 && generation == 1);
    gs_native::cancel_request(token,generation);
    assert(gs_native::cancel_poll(token,requested,error) == 0 && requested == 1);
    var cancelled_budget = gs_native::IOBudget { cancel_token: token };
    let cancelled = gs_native::read_all(file.handle,read,4096,cancelled_budget);
    assert(cancelled.cancelled && cancelled.status == gs_native::INTERRUPTED && cancelled.bytes == 0);
    assert(cancelled_budget.native_read_bytes == 0 && cancelled_budget.native_write_bytes == 0);
    var no_work = gs_native::IOBudget { calls_left: 0 };
    assert(gs_native::write_all(file.handle,"x",0,no_work).status == gs_native::EXHAUSTED);
    assert(no_work.native_write_bytes == 0);
    assert(gs_native::cancel_reset(token,generation,error) == 0 && generation == 2);
    gs_native::cancel_request(token,1);
    assert(gs_native::cancel_poll(token,requested,error) == 0 && requested == 0);
    assert(gs_native::cancel_destroy(token,error) == 0 && token == 0);
    var utc: i64 = 0;
    assert(gs_native::utc_clock(utc,error) == 0 && utc > 0);
    assert(gs_native::close(file.handle,error) == 0);
    assert(gs_native::unlink(directory.handle,name,error) == 0);
    assert(adapter.sync_directory(directory.handle,error) == 0 && budget.sync_operations == 2);
    assert(gs_native::close(directory.handle,error) == 0);
    assert(gs_native::shutdown(error) == 0);
    let sync_ns = budget.sync_ns;
    assert(adapter.sync_directory(directory.handle,error) == gs_native::INVALID);
    assert(budget.sync_operations == 2 && budget.sync_ns == sync_ns);
    print("Goose/native FFI, positioned loops and cancellation passed");
}
