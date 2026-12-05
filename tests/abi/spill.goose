import os;
import goossql from "../../src";
import goossql.spool;

// Host invocation: spill PARENT [leave | recover RUN_NAME]. PARENT is an
// existing private fixture directory, never a SQL-derived path. No mock IO.
// The fixture's fixed helper frames (Values, names, identities and budgets)
// have one conservative 16KiB METADATA admission. All variable byte storage is
// slab-backed; Run/Spool/file metadata and native constructors admit themselves.
const TEXT = "materialized UTF-8: café / spill rows cross both data blocks and 256-row index pages";
const BLOB = "\0binary\0payload";
const ROWS: i64 = 600;

fn values(number: i64) -> gs_value::Value[4] {
    return [gs_value::Value { is_null: false, integer: number },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 }, is_null: false, bytes: TEXT },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::BLOB }, is_null: false, bytes: BLOB },
        gs_value::Value { descriptor: gs_value::Type { tag: gs_value::DATE } }];
}
fn check_row(row: gs_spool::Row, number: i64, meter: gs_work::Meter&, context: gs_work::Pure&) {
    assert(row.status == 0 && !row.end);
    let directory = gs_value::validate_directory_metered(row.bytes,meter,context,gs_work::uninterrupted);
    assert(directory.status == 0 && directory.fields == 4);
    let expected = values(number);
    for i in expected.len {
        let field = gs_value::decode_field_metered(row.bytes,directory,i,expected[i].descriptor,meter,context,gs_work::uninterrupted);
        assert(field.status == 0 && field.value.is_null == expected[i].is_null);
        if i == 0 { assert(field.value.integer == number); }
        if i == 1 { assert(field.value.bytes == TEXT); }
        if i == 2 { assert(field.value.bytes == BLOB); }
    }
}
fn make(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, p: gs_slab::Pool&, r: gs_temporary::Run&,
        q: gs_temporary::Quota&, s: gs_spool::Spool&, seekable: bool,
        meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    assert(gs_spool::create(b,t,p,r,q,s,17,29,seekable,4096,8192,gs_memory::Handle {},meter,context,io,gs_work::uninterrupted).status == 0);
}
fn append_rows(b: gs_memory::Broker&, p: gs_slab::Pool&, r: gs_temporary::Run&, q: gs_temporary::Quota&,
               s: gs_spool::Spool&, count: i64, meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    var row = values(0);
    for i in count {
        row[0].integer = i;
        assert(gs_spool::append(b,p,r,q,s,row,meter,context,io,gs_work::uninterrupted).status == 0);
    }
}
fn absent(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, parent: u64, name: const u8[:]) {
    var handle: u64 = 0;
    let opened = gs_temporary_native::open(b,t,parent,name,false,handle);
    assert(opened.status == gs_native::NOT_FOUND && handle == 0 && opened.secondary_status == 0);
}
fn accounting(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, p: const gs_slab::Pool&, owner: gs_memory::Handle) {
    assert(gs_native_budget::valid_owner(b,t) && !t.in_flight && t.admitted_peak == 0);
    var stats = gs_native::MemoryStats {}; var error = gs_native::Error {};
    assert(gs_native::memory_stats(stats,error) == 0);
    assert(stats.retained_bytes == t.retained && stats.live_bytes == t.live && stats.ceiling_bytes == t.retained);
    var capacity: u64 = 0;
    for slot in p.slots { capacity += slot.capacity as u64 + gs_slab::SLOT_CHARGE; }
    assert(b.accounts[owner.index].counters[gs_memory::QUERY].retained == capacity);
    assert(b.pending == 0 && b.grants == 0);
}

fn roundtrip(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, p: gs_slab::Pool&, r: gs_temporary::Run&,
             q: gs_temporary::Quota&, s: gs_spool::Spool&, meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    make(b,t,p,r,q,s,true,meter,context,io);
    append_rows(b,p,r,q,s,ROWS,meter,context,io);
    assert(gs_spool::seal(b,p,r,q,s,meter,context,io,gs_work::uninterrupted).status == 0);
    let charged = q.used;
    assert(gs_spool::seal(b,p,r,q,s,meter,context,io,gs_work::uninterrupted).status == 0 && q.used == charged);
    assert(s.rows == ROWS as u64 && s.blocks > 2 && s.index_blocks == 3);
    for i in ROWS { check_row(gs_spool::next(b,p,r,s,meter,context,io,gs_work::uninterrupted),i,meter,context); }
    let eof = gs_spool::next(b,p,r,s,meter,context,io,gs_work::uninterrupted);
    assert(eof.status == 0 && eof.end);
    let calls = io.calls_left;
    assert(gs_spool::next(b,p,r,s,meter,context,io,gs_work::uninterrupted).end && io.calls_left == calls);
    // Alternating ends, exact index-page boundaries, and rows spanning many
    // data blocks. Each seek is followed by sequential continuation.
    let positions: u64[12] = [599,0,256,255,257,511,512,513,31,32,300,1];
    for position in positions {
        check_row(gs_spool::seek(b,p,r,s,position,meter,context,io,gs_work::uninterrupted),position as i64,meter,context);
        let following = gs_spool::next(b,p,r,s,meter,context,io,gs_work::uninterrupted);
        if position == ROWS as u64 - 1 { assert(following.status == 0 && following.end); }
        else { check_row(following,position as i64 + 1,meter,context); }
    }
    assert(gs_spool::seek(b,p,r,s,ROWS as u64,meter,context,io,gs_work::uninterrupted).status == gs_temporary::MISUSE);
    assert(gs_spool::rewind(s) == 0);
    check_row(gs_spool::next(b,p,r,s,meter,context,io,gs_work::uninterrupted),0,meter,context);
    // The first two rows share a checked data block and index page. Neither
    // seek can perform native I/O once both blocks are warm.
    check_row(gs_spool::seek(b,p,r,s,0,meter,context,io,gs_work::uninterrupted),0,meter,context);
    var no_io = gs_native::IOBudget { calls_left: 0 };
    check_row(gs_spool::seek(b,p,r,s,1,meter,context,no_io,gs_work::uninterrupted),1,meter,context);
    check_row(gs_spool::seek(b,p,r,s,0,meter,context,no_io,gs_work::uninterrupted),0,meter,context);
    assert(gs_spool::rewind(s) == 0);
    let cold = gs_spool::seek(b,p,r,s,0,meter,context,no_io,gs_work::uninterrupted);
    assert(cold.status == gs_temporary::LIMIT && cold.native_status == gs_native::EXHAUSTED);
}

fn corruptions(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, p: gs_slab::Pool&, r: gs_temporary::Run&,
               q: gs_temporary::Quota&, meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    var scratch = gs_slab::allocate(p,b,r.owner,gs_memory::QUERY,gs_slab::BYTES,gs_spill_format::INDEX_BYTES).handle;
    assert(scratch.pool != 0);
    var s = gs_spool::Spool {};
    for scenario in 11 {
        let before = q.used;
        make(b,t,p,r,q,s,scenario >= 9,meter,context,io);
        append_rows(b,p,r,q,s,2,meter,context,io);
        assert(gs_spool::seal(b,p,r,q,s,meter,context,io,gs_work::uninterrupted).status == 0);
        let file = r.files[s.data_file.index].handle;
        let view = gs_slab::view(p,b,scratch); assert(view.status == 0);
        let bytes = view.bytes;
        let loaded = gs_native::read_all(file,bytes[..96],0,io);
        assert(loaded.status == 0 && loaded.bytes == 96);
        let payload = gs_page::read_u64(bytes,64) as i64;
        assert(payload + 96 <= bytes.len);
        assert(gs_native::read_all(file,bytes[96..96 + payload],96,io).bytes == payload as u64);
        var error = gs_native::Error {};
        if scenario <= 5 {
            if scenario == 0 { bytes[72] ^= 1; } // checksum only
            if scenario == 1 { bytes[16] ^= 1; } // wrong run nonce, valid CRC
            if scenario == 2 { gs_page::write_u64(bytes,48,1); } // wrong block ordinal
            if scenario == 3 { gs_page::write_u64(bytes,64,s.hard_buffer as u64); } // impossible payload bound
            if scenario == 4 { gs_page::write_u32(bytes,96,4294967295); } // framed row length
            if scenario == 5 { bytes[102] = 1; } // malformed row directory, valid framing/CRC
            if scenario != 0 { assert(gs_spill_format::seal_metered(bytes[..96],bytes[96..96 + payload],meter,context,gs_work::uninterrupted) == 0); }
            assert(gs_native::write_all(file,bytes[..96 + payload],0,io).status == 0);
            assert(gs_spool::next(b,p,r,s,meter,context,io,gs_work::uninterrupted).status == gs_temporary::CORRUPT);
        } else if scenario == 6 {
            // A correctly checksummed END is still invalid at the wrong ordinal.
            assert(gs_native::read_all(file,bytes[..96],s.data_offset,io).bytes == 96);
            gs_page::write_u64(bytes,48,s.blocks + 1);
            assert(gs_spill_format::seal_metered(bytes[..96],bytes[96..96],meter,context,gs_work::uninterrupted) == 0);
            assert(gs_native::write_all(file,bytes[..96],s.data_offset,io).status == 0);
            for i in 2 { check_row(gs_spool::next(b,p,r,s,meter,context,io,gs_work::uninterrupted),i,meter,context); }
            assert(gs_spool::next(b,p,r,s,meter,context,io,gs_work::uninterrupted).status == gs_temporary::CORRUPT);
        } else if scenario == 7 || scenario == 8 {
            let length = if scenario == 7 { r.files[s.data_file.index].bytes - 1 } else { 48 as u64 };
            assert(gs_native::truncate(file,length,error) == 0);
            if scenario == 8 {
                let short = gs_native::read_all(file,bytes[..96],0,io);
                assert(short.status == 0 && short.bytes == 48); // actual native EOF
            }
            assert(gs_spool::next(b,p,r,s,meter,context,io,gs_work::uninterrupted).status == gs_temporary::CORRUPT);
        } else {
            check_row(gs_spool::seek(b,p,r,s,0,meter,context,io,gs_work::uninterrupted),0,meter,context);
            let index = r.files[s.index_file.index].handle;
            assert(gs_native::read_all(index,bytes,0,io).bytes == gs_spill_format::INDEX_BYTES as u64);
            if scenario == 9 {
                gs_page::write_u32(bytes,116,1); // index length disagrees with real row
                assert(gs_spill_format::seal_metered(bytes[..96],bytes[96..],meter,context,gs_work::uninterrupted) == 0);
            } else { bytes[72] ^= 1; }
            assert(gs_native::write_all(index,bytes,0,io).status == 0);
            assert(gs_spool::rewind(s) == 0);
            assert(gs_spool::seek(b,p,r,s,0,meter,context,io,gs_work::uninterrupted).status == gs_temporary::CORRUPT);
        }
        // Even corrupted or physically shortened owned files release the full
        // original charge only after exact-identity unlink succeeds.
        let manifest_entries = if scenario >= 9 { 2 as u64 } else { 1 as u64 };
        let retained = before + manifest_entries * gs_temporary::ENTRY_BYTES as u64;
        assert(gs_spool::close(b,t,p,r,q,s).status == 0 && q.used == retained);
        assert(gs_spool::close(b,t,p,r,q,s).status == 0 && q.used == retained);
    }
    assert(gs_slab::release(p,b,scratch) == 0);
}

fn concurrent_quota(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, p: gs_slab::Pool&, old: gs_temporary::Run&,
                    temporary_pool: gs_temporary::RunPool&, temporary_accounting: gs_temporary::RunAccounting&,
                    q: gs_temporary::Quota&, s: gs_spool::Spool&, meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    let old_bytes = q.used; let limit = q.limit;
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,old.owner); assert(temporary_lease.status == 0);
    let output_run: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var output = gs_spool::Spool {};
    // The output alone fits this quota, but it must coexist with the old run.
    q.limit = old_bytes + gs_temporary::MANIFEST_BYTES as u64 + gs_temporary::ENTRY_BYTES as u64;
    assert(gs_temporary::create(b,t,output_run,old.owner,q,old.parent,meter,context,io,gs_work::uninterrupted).status == 0);
    make(b,t,p,output_run,q,output,false,meter,context,io);
    assert(gs_temporary::lookup(old,output.data_file) < 0 && gs_temporary::lookup(output_run,s.data_file) < 0);
    append_rows(b,p,output_run,q,output,1,meter,context,io);
    let full = q.used;
    assert(full == q.limit);
    assert(gs_spool::seal(b,p,output_run,q,output,meter,context,io,gs_work::uninterrupted).status == gs_temporary::LIMIT);
    assert(q.used == full && old_bytes > 4096);
    check_row(gs_spool::seek(b,p,old,s,256,meter,context,io,gs_work::uninterrupted),256,meter,context);
    assert(gs_spool::close(b,t,p,output_run,q,output).status == 0);
    assert(gs_temporary::cleanup(b,t,output_run,q).status == 0 && q.used == old_bytes);
    let row = values(0); let size = gs_value::row_size_metered(row,meter,context,gs_work::uninterrupted);
    assert(size.status == 0);
    q.limit = old_bytes + gs_temporary::MANIFEST_BYTES as u64 + gs_temporary::ENTRY_BYTES as u64 + 192 + size.bytes as u64 + 4;
    assert(gs_temporary::create(b,t,output_run,old.owner,q,old.parent,meter,context,io,gs_work::uninterrupted).status == 0);
    make(b,t,p,output_run,q,output,false,meter,context,io);
    append_rows(b,p,output_run,q,output,1,meter,context,io);
    assert(gs_spool::seal(b,p,output_run,q,output,meter,context,io,gs_work::uninterrupted).status == 0 && q.used == q.limit);
    check_row(gs_spool::next(b,p,output_run,output,meter,context,io,gs_work::uninterrupted),0,meter,context);
    check_row(gs_spool::seek(b,p,old,s,512,meter,context,io,gs_work::uninterrupted),512,meter,context);
    assert(gs_spool::close(b,t,p,output_run,q,output).status == 0);
    assert(gs_temporary::cleanup(b,t,output_run,q).status == 0 && q.used == old_bytes);
    q.limit = limit;
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
}

fn descriptor_quota(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: gs_temporary::Run&, q: gs_temporary::Quota&,
                    temporary_pool: gs_temporary::RunPool&, temporary_accounting: gs_temporary::RunAccounting&,
                    meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    let limit = q.descriptor_limit; let used = q.descriptor_used;
    let next_id = r.next_id; let native_live = t.live; let calls = io.calls_left;
    q.descriptor_limit = used;
    assert(gs_temporary::create_file(b,t,r,q,meter,context,io,gs_work::uninterrupted).status == gs_temporary::LIMIT);
    assert(q.descriptor_used == used && r.next_id == next_id && t.live == native_live && io.calls_left == calls);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,r.owner); assert(temporary_lease.status == 0);
    let other: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    assert(gs_temporary::create(b,t,other,r.owner,q,r.parent,meter,context,io,gs_work::uninterrupted).status == gs_temporary::LIMIT);
    assert(!other.active && other.directory == 0 && q.descriptor_used == used);
    q.descriptor_limit = used + gs_temporary::RUN_DESCRIPTORS;
    assert(gs_temporary::create(b,t,other,r.owner,q,r.parent,meter,context,io,gs_work::uninterrupted).status == 0);
    assert(q.descriptor_used == q.descriptor_limit);
    assert(gs_temporary::create_file(b,t,other,q,meter,context,io,gs_work::uninterrupted).status == gs_temporary::LIMIT);
    // Identity probes and enumeration still work with every credit reserved.
    assert(gs_temporary::cleanup(b,t,other,q).status == 0 && q.descriptor_used == used);
    q.descriptor_limit = used + 1;
    let file = gs_temporary::create_file(b,t,r,q,meter,context,io,gs_work::uninterrupted);
    assert(file.status == 0 && q.descriptor_used == used + 1);
    assert(gs_temporary::create_file(b,t,r,q,meter,context,io,gs_work::uninterrupted).status == gs_temporary::LIMIT);
    assert(gs_temporary::remove_file(b,t,r,q,file.file).status == 0 && q.descriptor_used == used);
    q.descriptor_limit = limit;
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
}

struct Cancellation { token: u64 = 0, polls: u64 = 0 }
fn poll(context: Cancellation&) -> i32 {
    context.polls += 1;
    var requested: u32 = 0; var error = gs_native::Error {};
    let status = gs_native::cancel_poll(context.token,requested,error);
    if status != 0 { return gs_temporary::IO; }
    return if requested != 0 { gs_work::CANCELLED } else { 0 };
}
fn cancellation(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, p: gs_slab::Pool&, r: gs_temporary::Run&,
                q: gs_temporary::Quota&, s: gs_spool::Spool&, meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    var token: u64 = 0; var error = gs_native::Error {}; var generation: u64 = 0;
    assert(gs_native_budget::cancel_create(b,t,token).status == 0);
    assert(gs_native::cancel_generation(token,generation,error) == 0);
    gs_native::cancel_request(token,generation);
    var cancelled = Cancellation { token: token };
    var work = gs_work::unlimited(); let calls = io.calls_left;
    assert(gs_spool::rewind(s) == 0);
    assert(gs_spool::next(b,p,r,s,work,cancelled,io,poll).status == gs_work::CANCELLED);
    assert(cancelled.polls == 1 && work.status == gs_work::CANCELLED && io.calls_left == calls);
    var exhausted = gs_work::Meter {};
    assert(gs_spool::next(b,p,r,s,exhausted,context,io,gs_work::uninterrupted).status == gs_work::LIMIT && io.calls_left == calls);
    var native_io = gs_native::IOBudget { cancel_token: token };
    let interrupted = gs_spool::seek(b,p,r,s,255,meter,context,native_io,gs_work::uninterrupted);
    assert(interrupted.status == gs_work::CANCELLED && interrupted.native_status == gs_native::INTERRUPTED);
    assert(native_io.calls_left == 99999999);
    var no_io = gs_native::IOBudget { calls_left: 0 };
    let depleted = gs_spool::seek(b,p,r,s,256,meter,context,no_io,gs_work::uninterrupted);
    assert(depleted.status == gs_temporary::LIMIT && depleted.native_status == gs_native::EXHAUSTED);
    // Cancellation in the real data-write path keeps the entire attempted
    // write charged and poisoned until cleanup proves its unlink.
    let before = q.used; var output = gs_spool::Spool {};
    make(b,t,p,r,q,output,false,meter,context,io);
    append_rows(b,p,r,q,output,1,meter,context,io);
    let pending = q.used; let attempted = 96 + output.data_used as u64;
    let failed = gs_spool::seal(b,p,r,q,output,meter,context,native_io,gs_work::uninterrupted);
    assert(failed.status == gs_work::CANCELLED && failed.native_status == gs_native::INTERRUPTED);
    assert(output.failed && r.files[output.data_file.index].poisoned && q.used == pending + attempted);
    assert(gs_spool::close(b,t,p,r,q,output).status == 0 && q.used == before + gs_temporary::ENTRY_BYTES as u64);
    // The trusted row copy can consume one full work chunk and then fail.
    // Its partial bytes must not count as a row or a native write.
    let previous = q.used;
    make(b,t,p,r,q,output,false,meter,context,io);
    let payload: u8[2050] = ['x';2050];
    let decoded = [gs_value::Value { descriptor: gs_value::Type { tag: gs_value::TEXT, collation: 1 },
        is_null: false, bytes: payload }];
    var encoded: u8[4096] = [0;4096]; let size = gs_value::row_size(decoded);
    assert(size.status == 0 && gs_value::encode_row(decoded,encoded[..size.bytes]) == 0);
    var limited = gs_work::Meter { remaining: 1024 };
    let refused = gs_spool::append_owned_row(b,p,r,q,output,encoded[..size.bytes],limited,context,io,gs_work::uninterrupted);
    assert(refused.status == gs_work::LIMIT && limited.remaining == 0 && output.failed && output.rows == 0 &&
        output.data_rows == 0 && r.files[output.data_file.index].bytes == 0 && limited.physical.spill_bytes_written == 0);
    assert(gs_spool::close(b,t,p,r,q,output).status == 0 && q.used == previous + gs_temporary::ENTRY_BYTES as u64);
    assert(gs_native::cancel_reset(token,generation,error) == 0);
    check_row(gs_spool::seek(b,p,r,s,257,meter,context,io,gs_work::uninterrupted),257,meter,context);
    assert(gs_native_budget::cancel_destroy(b,t,token).status == 0);
}

fn ownership(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, r: gs_temporary::Run&, q: gs_temporary::Quota&,
             temporary_pool: gs_temporary::RunPool&, temporary_accounting: gs_temporary::RunAccounting&,
             meter: gs_work::Meter&, context: gs_work::Pure&, io: gs_native::IOBudget&) {
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,r.owner); assert(temporary_lease.status == 0);
    let probe: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    let before = q.used;
    assert(gs_temporary::recover(b,t,probe,r.owner,q,r.parent,r.name,meter,context,io,gs_work::uninterrupted).status == gs_temporary::BUSY);
    assert(q.used == before && r.active);
    assert(gs_temporary::abandon_probe(b,t,probe,q).status == 0 && q.used == before);
    var foreign: u64 = 0;
    assert(gs_native_budget::create_exclusive(b,t,r.directory,"foreign",foreign).status == 0);
    assert(gs_native::write_all(foreign,"do not remove",0,io).status == 0);
    var original = gs_native::FileInfo {}; var observed = gs_native::FileInfo {}; var error = gs_native::Error {};
    assert(gs_native::file_identity(foreign,original,error) == 0);
    assert(gs_temporary::cleanup(b,t,r,q).status == gs_temporary::BUSY && q.used == before && r.active);
    assert(gs_native::file_identity(foreign,observed,error) == 0 && gs_temporary::same_file(original,observed) && observed.size == 13);
    assert(gs_native_budget::close(b,t,foreign).status == 0);
    assert(gs_native_budget::open_existing(b,t,r.directory,"foreign",false,foreign).status == 0);
    assert(gs_native::file_identity(foreign,observed,error) == 0 && gs_temporary::same_file(original,observed));
    assert(gs_native_budget::close(b,t,foreign).status == 0);
    // Only the fixture, which created this exact unowned entry, removes it.
    assert(gs_native::unlink(r.directory,"foreign",error) == 0);

    var name = r.name; name[4] = if name[4] == '0' { '1' } else { '0' };
    var unowned: u64 = 0;
    assert(gs_temporary_native::open(b,t,r.parent,name,true,unowned).status == 0);
    assert(gs_native_budget::create_exclusive(b,t,unowned,"foreign",foreign).status == 0);
    assert(gs_native::write_all(foreign,"unowned",0,io).status == 0);
    assert(gs_native::file_identity(foreign,original,error) == 0);
    assert(gs_temporary::recover(b,t,probe,r.owner,q,r.parent,name,meter,context,io,gs_work::uninterrupted).status != 0);
    assert(q.used == before);
    assert(gs_temporary::abandon_probe(b,t,probe,q).status == 0);
    assert(gs_native::file_identity(foreign,observed,error) == 0 && gs_temporary::same_file(original,observed) && observed.size == 7);
    assert(gs_native_budget::close(b,t,foreign).status == 0);
    assert(gs_native_budget::open_existing(b,t,unowned,"foreign",false,foreign).status == 0);
    assert(gs_native::file_identity(foreign,observed,error) == 0 && gs_temporary::same_file(original,observed));
    assert(gs_native_budget::close(b,t,foreign).status == 0);
    assert(gs_native::unlink(unowned,"foreign",error) == 0);
    assert(gs_native_budget::close(b,t,unowned).status == 0);
    assert(gs_temporary_native::remove(r.parent,name,error) == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
}

fn main() {
    let arguments = args(); assert(arguments.len >= 2 && arguments.len <= 4);
    let leave = arguments.len == 3 && arguments[2] == "leave";
    let recover = arguments.len == 4 && arguments[2] == "recover";
    assert(arguments.len == 2 || leave || recover);
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,2201,0) == 0);
    var native_owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    var owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    assert(native_owner.broker != 0 && owner.broker != 0);
    var t = gs_native_budget::Tracker {}; var error = gs_native::Error {};
    assert(gs_native::init(error) == 0 && gs_native_budget::attach(b,t,native_owner).status == 0);
    assert(gs_temporary::admit(b,owner,16384) == 0);
    var parent: u64 = 0; assert(gs_native_budget::open_directory(b,t,arguments[1],parent).status == 0);
    var p = gs_slab::Pool {}; assert(gs_slab::init(p,b,2202) == 0);
    var q = gs_temporary::Quota {}; assert(gs_temporary::init_quota(b,owner,q,2203,1048576) == 0);
    var temporary_accounting = gs_temporary::RunAccounting {};
    {
    var temporary_pool = gs_temporary::RunPool {};
    assert(gs_temporary::init_pool(temporary_pool,temporary_accounting,b,owner,2204) == 0);
    var temporary_lease = gs_temporary::allocate_run(temporary_pool,temporary_accounting,b,owner); assert(temporary_lease.status == 0);
    let r: gs_temporary::Run& = temporary_pool.runs[temporary_lease.handle.index];
    var s = gs_spool::Spool {};
    var meter = gs_work::unlimited(); var context = gs_work::Pure {}; var io = gs_native::IOBudget {};
    if recover {
        assert(gs_temporary::recover(b,t,r,owner,q,parent,arguments[3],meter,context,io,gs_work::uninterrupted).status == 0);
        assert(q.used == 0 && !r.active);
        absent(b,t,parent,arguments[3]);
        assert(gs_temporary::cleanup(b,t,r,q).status == 0 && q.used == 0);
    } else {
        assert(gs_temporary::create(b,t,r,owner,q,parent,meter,context,io,gs_work::uninterrupted).status == 0);
        roundtrip(b,t,p,r,q,s,meter,context,io);
        if leave {
            // Intentionally retain all handles and owned files until process
            // exit; the next process must prove the creator is stale.
            accounting(b,t,p,owner);
            print(r.name[..]);
            return;
        }
        concurrent_quota(b,t,p,r,temporary_pool,temporary_accounting,q,s,meter,context,io);
        descriptor_quota(b,t,r,q,temporary_pool,temporary_accounting,meter,context,io);
        corruptions(b,t,p,r,q,meter,context,io);
        cancellation(b,t,p,r,q,s,meter,context,io);
        ownership(b,t,r,q,temporary_pool,temporary_accounting,meter,context,io);
        assert(gs_spool::close(b,t,p,r,q,s).status == 0);
        assert(gs_spool::close(b,t,p,r,q,s).status == 0);
        let name = r.name;
        assert(gs_temporary::cleanup(b,t,r,q).status == 0 && q.used == 0 && q.descriptor_used == 0);
        assert(gs_temporary::cleanup(b,t,r,q).status == 0 && q.used == 0 && q.descriptor_used == 0);
        absent(b,t,parent,name);
    }
    accounting(b,t,p,owner);
    assert(gs_native_budget::close(b,t,parent).status == 0);
    assert(t.live == 0 && gs_native_budget::shutdown(b,t).status == 0);
    assert(gs_temporary::release_run(temporary_pool,b,temporary_lease.handle) == 0);
    assert(gs_temporary::close_quota(b,owner,q) == 0);
    // Helper frames are no longer used. Cached slabs and reusable metadata
    // backing stay retained/admitted after their final live leases end.
    assert(gs_memory::release_live(b,owner,gs_memory::METADATA,16384) == 0);
    assert(gs_memory::live_total(b.accounts[owner.index]) == 0);
    assert(gs_memory::close(b,owner) == 0);
    assert(gs_memory::close(b,native_owner) == 0);
    assert(gs_temporary::retire_pool(temporary_pool,temporary_accounting,b) == 0);
    }
    assert(gs_temporary::finish_pool_after_scope(temporary_accounting,b) == 0);
    print("real spill filesystem: rows, seek, corruption, shared quota, cancellation and ownership passed");
}
