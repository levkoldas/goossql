import goossql from "../../src";
import goossql.recovery;
import goossql.pager;
import goossql.btree;
import testfs from "../../validation/model";
import testfs.testfs;

fn encode_state(bytes: u8[:], state: gs_format::State) -> i32 {
    return gs_format::encode_state(bytes,state);
}
fn encode_header(bytes: u8[:], header: gs_page::Header) -> i32 {
    return gs_page::encode_common_header(bytes,header);
}

fn initial(bytes: u8[:]) {
    for &byte in bytes { byte = 0; }
    let identity = gs_format::Identity { uuid: [33;16] };
    let contract = gs_format::Contract { digest: [17;16] };
    assert(gs_format::encode_identity(bytes[..4096],identity,contract) == 0);
    assert(encode_state(bytes[4096..8192],gs_format::State {}) == 0);
    assert(encode_header(bytes[8192..12288],gs_page::Header {
        type_id: gs_page::LEAF, page_id: 2, owner_id: 1, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 }) == 0);
}
fn context(file: u64) -> gs_recovery::Context {
    return gs_recovery::Context { directory: gs_testfs::DIRECTORY, file: file, journal_name: "main.gsjournal",
        uuid: [33;16], original_sequence: 0, original_bytes: 12288,
        contract: gs_format::Contract { digest: [17;16] }, locks_held: true };
}
fn exact_file(fs: gs_testfs::VirtualFS&, file: u64, wanted: const u8[:]) {
    var info = gs_native::FileInfo {}; var error = gs_native::Error {};
    assert(gs_testfs::file_info(fs,file,info,error) == 0 && info.size == wanted.len as u64);
    var after: u8[4096] = [0;4096];
    var offset: i64 = 0;
    while offset < wanted.len {
        let count = min(after.len,wanted.len - offset);
        let read = gs_testfs::read(fs,file,after[..count],offset as u64);
        assert(read.status == 0 && read.bytes == count as u64 && gs_bytes::matches(wanted,offset,after[..count]));
        offset += count;
    }
}
fn journal(bytes: u8[:], old_state: const u8[:], committed: bool) {
    for &byte in bytes { byte = 0; }
    let header = gs_journal::Header { uuid: [33;16], nonce: [77;16] };
    assert(gs_journal::encode_header(bytes[..4096],header) == 0);
    assert(gs_journal::encode_record(bytes[4096..8208],1,old_state) == 0);
    let hash = gs_sha256::hash(bytes[..12288]); assert(hash.status == 0);
    assert(gs_journal::encode_seal(bytes[12288..16384],header,hash.bytes) == 0);
    if committed { assert(gs_journal::encode_marker(bytes[16384..20480],header,hash.bytes,16384) == 0); }
}
fn multi_journal(output: u8[:], before: const u8[:], second: u64) {
    let header = gs_journal::Header { uuid: [33;16], nonce: [77;16], records: 2, body_bytes: 16384 };
    assert(gs_journal::body_size(2).bytes == 16384);
    assert(gs_journal::encode_header(output[..4096],header) == 0);
    assert(gs_journal::encode_record(output[4096..8208],1,before[4096..8192]) == 0);
    let offset = second as i64 * 4096;
    assert(gs_journal::encode_record(output[8208..12320],second,before[offset..offset + 4096]) == 0);
    let hash = gs_sha256::hash(output[..16384]); assert(hash.status == 0);
    assert(gs_journal::encode_seal(output[16384..20480],header,hash.bytes) == 0);
}
// Replayable, generated frozen images: no PageWrite array or borrowed frame
// survives a callback. Counters inject producer failures at protocol boundaries.
struct FrozenSource {
    passes: i32 = 0, calls: i32 = 0, mode: i32 = 0,
    fail_pass: i32 = 0, fail_first: u64 = 0,
    include_existing: bool = false
}
fn frozen_next(source: FrozenSource&, first: u64, output: u8[:]) -> gs_recovery::SourceResult {
    assert(output.len == 4096); source.calls += 1;
    if first == 1 { source.passes += 1; }
    if source.passes == source.fail_pass && first == source.fail_first {
        return gs_recovery::SourceResult { status: gs_recovery::LIMIT };
    }
    if source.mode == 8 { return gs_recovery::SourceResult {}; }
    var id: u64 = gs_page::NULL_PAGE;
    if first <= 1 { id = (if source.mode == 5 { 3 } else { 1 }); }
    else if source.mode == 2 { id = 1; }
    else if source.include_existing && first <= 2 { id = 2; }
    else if first <= 3 { id = (if source.mode == 3 || source.mode == 6 { 4 } else { 3 }); }
    if id == gs_page::NULL_PAGE { return gs_recovery::SourceResult {}; }
    for &byte in output { byte = 0; }
    if id == 1 {
        assert(encode_state(output,gs_format::State {
            sequence: 1, page_count: if source.mode == 4 { 3 } else if source.mode == 3 { 5 } else { 4 },
            application_version: 123 }) == 0);
    } else {
        assert(encode_header(output,gs_page::Header {
            page_id: id, sequence: if source.mode == 7 { 0 } else { 1 } }) == 0);
    }
    if source.mode == 1 && id == 3 { output[100] ^= 1; }
    return gs_recovery::SourceResult { page_id: id };
}
fn streaming_success() -> u64 {
    var fs = gs_testfs::VirtualFS {};
    var bytes: u8[12288] = [0;12288]; initial(bytes);
    assert(gs_testfs::fixture(fs,bytes) == 0);
    let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
    var ctx = context(opened.handle); var source = FrozenSource {};
    let result = gs_recovery::commit_source(fs,ctx,source,16384,frozen_next);
    assert(result.status == 0 && result.effect == gs_recovery::COMMITTED && !result.cleanup_pending);
    assert(source.passes == 3 && source.calls == 7 && !fs.masked);
    assert(ctx.original_sequence == 1 && ctx.original_bytes == 16384);
    assert(fs.io.native_read_bytes == 12288 && fs.io.native_write_bytes == 28672);
    assert(fs.io.journal_bytes_written == 20480 && fs.io.sync_operations == 5);
    var last_write: u64 = 0; var main_reads: i64 = 0;
    for event in fs.trace[..fs.trace_length] {
        if event.operation == gs_testfs::OP_WRITE && event.file == opened.handle { last_write = event.ordinal; }
        if event.operation == gs_testfs::OP_READ && event.file == opened.handle {
            // Only immutable identity, committed state and its before-image;
            // untouched catalog page 2 is not scanned.
            assert(event.offset == 0 || event.offset == 4096); main_reads += 1;
        }
    }
    assert(last_write != 0 && main_reads == 3);
    assert(gs_testfs::crash(fs,0,false) == 0);
    let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(reopened.status == 0);
    var recovered = context(reopened.handle);
    assert(gs_recovery::recover(fs,recovered,true).status == 0);
    assert(recovered.original_sequence == 1 && recovered.original_bytes == 16384);
    var after: u8[4096] = [0;4096];
    assert(gs_testfs::read(fs,reopened.handle,after,4096).bytes == 4096);
    let state = gs_format::decode_state(after,16384);
    assert(state.status == 0 && state.state.application_version == 123);
    assert(gs_testfs::read(fs,reopened.handle,after,12288).bytes == 4096);
    assert(gs_page::validate_common_page(after,3,1).status == 0);
    return last_write;
}
fn streaming_preflight() {
    for scenario in 9 {
        var fs = gs_testfs::VirtualFS {};
        var bytes: u8[12288] = [0;12288]; initial(bytes);
        assert(gs_testfs::fixture(fs,bytes) == 0);
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
        var ctx = context(opened.handle); var source = FrozenSource { mode: scenario as i32 };
        if scenario == 0 { source.fail_pass = 1; source.fail_first = 4; }
        let final_bytes: u64 = (if scenario == 3 { 20480 } else { 16384 });
        let result = gs_recovery::commit_source(fs,ctx,source,final_bytes,frozen_next);
        let expected = (if scenario == 0 { gs_recovery::LIMIT }
            else if scenario == 1 || scenario == 4 || scenario == 7 { gs_recovery::CORRUPT }
            else { gs_recovery::MISUSE });
        assert(result.status == expected && result.phase == gs_recovery::PREFLIGHT);
        assert(result.effect == gs_recovery::UNCHANGED && !ctx.retired && !fs.masked);
        assert(ctx.original_sequence == 0 && ctx.original_bytes == 12288 && !ctx.cleanup_owned);
        for event in fs.trace[..fs.trace_length] {
            assert(event.operation != gs_testfs::OP_TEMP && event.operation != gs_testfs::OP_WRITE &&
                event.operation != gs_testfs::OP_PUBLISH && event.operation != gs_testfs::OP_MASK);
        }
        var after: u8[12288] = [0;12288];
        assert(gs_testfs::read(fs,opened.handle,after,0).bytes == 12288);
        assert(gs_bytes::matches(after,0,bytes));
    }
}
fn streaming_failure_effects(last_write: u64) {
    for scenario in 6 {
        var fs = gs_testfs::VirtualFS {};
        var bytes: u8[12288] = [0;12288]; initial(bytes);
        if scenario == 5 { bytes[8192 + 100] ^= 1; }
        assert(gs_testfs::fixture(fs,bytes) == 0);
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
        var ctx = context(opened.handle);
        var source = FrozenSource { fail_pass: if scenario < 3 { 2 } else { 3 },
            fail_first: if scenario < 3 { 1 } else { 4 } };
        if scenario == 1 { ctx.explicit_transaction = false; }
        if scenario == 2 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_UNLINK,gs_testfs::FAIL_BEFORE,0) == 0); }
        if scenario == 4 {
            // Trigger only the restoration write, after both new main writes.
            assert(gs_testfs::arm_file(fs,last_write - fs.operations,gs_testfs::OP_WRITE,
                opened.handle,gs_testfs::FAIL_BEFORE,0) == 0);
        }
        if scenario == 5 { source.fail_pass = 0; source.include_existing = true; }
        let result = gs_recovery::commit_source(fs,ctx,source,16384,frozen_next);
        assert(result.status == (if scenario == 5 { gs_recovery::CORRUPT } else { gs_recovery::LIMIT }));
        assert(result.phase == (if scenario < 3 || scenario == 5 { gs_recovery::STAGING } else { gs_recovery::MAIN_WRITE }));
        assert(!fs.masked && ctx.original_sequence == 0 && ctx.original_bytes == 12288);
        let retired = scenario == 2 || scenario == 4;
        assert(ctx.retired == retired && result.recovery_required == retired);
        let effect = (if retired { gs_recovery::RETIRED }
            else if scenario == 0 || scenario == 5 { gs_recovery::TRANSACTION_OPEN }
            else { gs_recovery::TRANSACTION_ROLLED_BACK });
        assert(result.effect == effect);
        if retired { assert(result.secondary_status == gs_native::IO); }
        assert(gs_testfs::exists(fs,"main.gsjournal",false) == (scenario == 4));
        if scenario < 3 || scenario == 5 {
            for event in fs.trace[..fs.trace_length] {
                assert(event.operation != gs_testfs::OP_PUBLISH);
                assert(event.operation != gs_testfs::OP_WRITE || event.file != opened.handle);
            }
        }
        if !retired {
            var after: u8[12288] = [0;12288];
            assert(gs_testfs::read(fs,opened.handle,after,0).bytes == 12288);
            assert(gs_bytes::matches(after,0,bytes));
            var info = gs_native::FileInfo {}; var error = gs_native::Error {};
            assert(gs_testfs::file_info(fs,opened.handle,info,error) == 0 && info.size == 12288);
        }
        if scenario == 3 || scenario == 4 {
            assert(gs_testfs::crash(fs,0,false) == 0);
            let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(reopened.status == 0);
            var recovered = context(reopened.handle);
            assert(gs_recovery::recover(fs,recovered,true).status == 0);
            assert(recovered.original_sequence == 0 && recovered.original_bytes == 12288);
            var after: u8[12288] = [0;12288];
            assert(gs_testfs::read(fs,reopened.handle,after,0).bytes == 12288);
            assert(gs_bytes::matches(after,0,bytes));
        }
    }
}
fn commit_success() {
    var fs = gs_testfs::VirtualFS {};
    var bytes: u8[12288] = [0;12288]; initial(bytes);
    assert(gs_testfs::fixture(fs,bytes) == 0);
    let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
    var ctx = context(opened.handle);
    var state: u8[4096] = [0;4096]; var extra: u8[4096] = [0;4096];
    assert(encode_state(state,gs_format::State { sequence: 1, page_count: 4, application_version: 123 }) == 0);
    assert(encode_header(extra,gs_page::Header { page_id: 3, sequence: 1 }) == 0);
    let writes: gs_recovery::PageWrite[2] = [
        gs_recovery::PageWrite { page_id: 1, image: state }, gs_recovery::PageWrite { page_id: 3, image: extra }
    ];
    let result = gs_recovery::commit(fs,ctx,writes,16384);
    assert(result.status == 0 && result.effect == gs_recovery::COMMITTED && !result.cleanup_pending);
    assert(ctx.original_sequence == 1 && ctx.original_bytes == 16384 && !ctx.retired);
    assert(gs_testfs::crash(fs,0,false) == 0);
    let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(reopened.status == 0);
    ctx.file = reopened.handle;
    assert(gs_recovery::recover(fs,ctx,true).status == 0);
    var recovered: u8[4096] = [0;4096];
    let read = gs_testfs::read(fs,ctx.file,recovered,4096); assert(read.status == 0 && read.bytes == 4096);
    let decoded = gs_format::decode_state(recovered,16384);
    assert(decoded.status == 0 && decoded.state.sequence == 1 && decoded.state.application_version == 123);
}
fn recovery_decisions() {
    for scenario in 5 {
        var fs = gs_testfs::VirtualFS {};
        var bytes: u8[16384] = [0;16384]; initial(bytes);
        var old_state: u8[4096] = [0;4096]; old_state[..].move_from(bytes[4096..8192]);
        assert(encode_state(bytes[4096..8192],gs_format::State { sequence: 1, page_count: 4, application_version: 91 }) == 0);
        var log: u8[20480] = [0;20480]; journal(log,old_state,true);
        let tail: i64 = (if scenario == 0 { 0 } else if scenario == 1 { 1 } else if scenario == 2 { 4095 } else { 4096 });
        if scenario == 4 { log[16384 + 100] ^= 1; }
        assert(gs_testfs::fixture(fs,bytes) == 0);
        assert(gs_testfs::seed(fs,"main.gsjournal",log[..16384 + tail]) == 0);
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
        var ctx = context(opened.handle);
        let result = gs_recovery::recover(fs,ctx,true);
        assert(result.status == 0 && !ctx.retired && !result.cleanup_pending);
        let committed = scenario == 3;
        assert(result.effect == (if committed { gs_recovery::COMMITTED } else { gs_recovery::TRANSACTION_ROLLED_BACK }));
        assert(ctx.original_sequence == (if committed { 1 } else { 0 }));
        assert(ctx.original_bytes == (if committed { 16384 } else { 12288 }));
        assert(gs_testfs::crash(fs,0,false) == 0);
        let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(reopened.status == 0);
        ctx.file = reopened.handle;
        assert(gs_recovery::recover(fs,ctx,true).status == 0);
        assert(gs_testfs::open(fs,gs_testfs::DIRECTORY,"main.gsjournal",false).status == gs_native::NOT_FOUND);
    }
}
fn refuses_journal(fs: gs_testfs::VirtualFS&, ctx: gs_recovery::Context&, main: const u8[:], journal: const u8[:]) -> i32 {
    let first = fs.trace_length;
    let refused = gs_recovery::recover(fs,ctx,true); assert(refused.status == gs_recovery::CORRUPT);
    for event in fs.trace[first..fs.trace_length] {
        assert(event.operation != gs_testfs::OP_WRITE && event.operation != gs_testfs::OP_TRUNCATE &&
            event.operation != gs_testfs::OP_UNLINK && event.operation != gs_testfs::OP_PUBLISH);
    }
    exact_file(fs,ctx.file,main);
    let retained = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main.gsjournal",false);
    assert(retained.status == 0); exact_file(fs,retained.handle,journal);
    return refused.phase;
}

fn corruption_preserves_files() {
    // Each malformed journal must fail before restoring even its valid first
    // record. Compare the still-new state page and retain canonical evidence.
    for scenario in 8 {
        var fs = gs_testfs::VirtualFS {};
        var bytes: u8[16384] = [0;16384]; initial(bytes);
        var old_state: u8[4096] = [0;4096]; old_state[..].move_from(bytes[4096..8192]);
        assert(encode_state(bytes[4096..8192],gs_format::State { sequence: 1, page_count: 4 }) == 0);
        var log: u8[20480] = [0;20480]; journal(log,old_state,true);
        if scenario == 0 { log[8] ^= 1; }
        if scenario == 1 { log[4096 + 20] ^= 1; }
        if scenario == 2 { log[9000] = 1; }
        if scenario == 3 { log[12288 + 40] ^= 1; }
        if scenario == 4 {
            let wrong = gs_journal::Header { uuid: [33;16], nonce: [78;16] };
            let hash = gs_sha256::hash(log[..12288]);
            assert(gs_journal::encode_marker(log[16384..],wrong,hash.bytes,16384) == 0);
        }
        if scenario == 5 {
            assert(encode_state(bytes[4096..8192],gs_format::State { sequence: 0, page_count: 4 }) == 0);
        }
        if scenario == 6 {
            assert(gs_page::write_u64(log,4096,2) == 0);
            let hash = gs_sha256::hash(log[..12288]);
            let header = gs_journal::Header { uuid: [33;16], nonce: [77;16] };
            assert(gs_journal::encode_seal(log[12288..16384],header,hash.bytes) == 0);
        }
        if scenario == 7 { log[12288 + 4095] = 1; }
        assert(gs_testfs::fixture(fs,bytes) == 0); assert(gs_testfs::seed(fs,"main.gsjournal",log) == 0);
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
        var ctx = context(opened.handle);
        refuses_journal(fs,ctx,bytes,log);
    }
}

fn foreign_and_duplicate_records() {
    for foreign in [true,false] {
        var fs = gs_testfs::VirtualFS {};
        var bytes: u8[12288] = [0;12288]; initial(bytes);
        var log: u8[20480] = [0;20480]; multi_journal(log,bytes,if foreign { 2 } else { 1 });
        let same_uuid: u8[16] = [33;16];
        if foreign { assert(gs_journal::validate(log,same_uuid).status == 0); }
        else { assert(gs_journal::validate(log,same_uuid).status == gs_recovery::CORRUPT); }
        if foreign {
            let identity = gs_format::Identity { uuid: [34;16] };
            let contract = gs_format::Contract { digest: [17;16] };
            assert(gs_format::encode_identity(bytes[..4096],identity,contract) == 0);
        }
        // Both records precede the new state; rejection must not restore page 1.
        assert(encode_state(bytes[4096..8192],gs_format::State { sequence: 1, application_version: 99 }) == 0);
        assert(gs_testfs::fixture(fs,bytes) == 0 && gs_testfs::seed(fs,"main.gsjournal",log) == 0);
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
        var ctx = context(opened.handle); if foreign { ctx.uuid = [34;16]; }
        assert(refuses_journal(fs,ctx,bytes,log) == gs_recovery::VALIDATION);
    }
}

fn repeated_restore_cuts() {
    var fs = gs_testfs::VirtualFS {};
    var before: u8[12288] = [0;12288]; initial(before);
    var bytes: u8[16384] = [0;16384]; bytes[..12288].move_from(before[..]);
    assert(encode_state(bytes[4096..8192],gs_format::State { sequence: 1, page_count: 4, application_version: 99 }) == 0);
    assert(encode_header(bytes[8192..12288],gs_page::Header {
        type_id: gs_page::LEAF, sequence: 1, page_id: 2, owner_id: 1, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 }) == 0);
    assert(encode_header(bytes[12288..],gs_page::Header { page_id: 3, sequence: 1 }) == 0);
    var log: u8[20480] = [0;20480]; multi_journal(log,before,2);
    assert(gs_testfs::fixture(fs,bytes) == 0 && gs_testfs::seed(fs,"main.gsjournal",log) == 0);
    // Find both write ordinals from the complete recovery; then cut each
    // successful write in a fresh generation of the same torn database.
    var control = gs_testfs::VirtualFS {};
    assert(gs_testfs::fixture(control,bytes) == 0 && gs_testfs::seed(control,"main.gsjournal",log) == 0);
    let baseline = gs_testfs::open(control,gs_testfs::DIRECTORY,"main",true);
    var full = context(baseline.handle);
    assert(baseline.status == 0 && gs_recovery::recover(control,full,true).effect == gs_recovery::TRANSACTION_ROLLED_BACK);
    var ordinals: u64[2] = [0;2]; var count: i64 = 0;
    for event in control.trace[..control.trace_length] {
        if event.operation == gs_testfs::OP_WRITE && event.file == baseline.handle {
            assert(count < 2 && event.offset == (count + 1) as u64 * 4096); ordinals[count] = event.ordinal; count += 1;
        }
    }
    assert(count == 2);
    for i in 2 {
        let start = fs.operations;
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
        var ctx = context(opened.handle);
        assert(gs_testfs::arm_file(fs,start + ordinals[i] - fs.operations - 1,
            gs_testfs::OP_WRITE,opened.handle,gs_testfs::FAIL_AFTER,0) == 0);
        let stopped = gs_recovery::recover(fs,ctx,true);
        assert(stopped.status == gs_recovery::IO && stopped.phase == gs_recovery::RESTORE && ctx.retired);
        assert(gs_testfs::exists(fs,"main.gsjournal",false) && gs_testfs::exists(fs,"main.gsjournal",true));
        let event = fs.trace[(start + ordinals[i] - 1) as i64];
        assert(event.file == opened.handle && event.offset == (i + 1) as u64 * 4096 && event.actual == 4096);
        assert(gs_testfs::crash(fs,if i == 0 { 6144 } else { 12288 },false) == 0);
    }
    let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(reopened.status == 0);
    var ctx = context(reopened.handle);
    let result = gs_recovery::recover(fs,ctx,true);
    assert(result.status == 0 && result.effect == gs_recovery::TRANSACTION_ROLLED_BACK);
    exact_file(fs,reopened.handle,before);
    assert(!gs_testfs::exists(fs,"main.gsjournal",false) && !gs_testfs::exists(fs,"main.gsjournal",true));
}

fn identity_and_readonly() {
    for scenario in 3 {
        var fs = gs_testfs::VirtualFS {};
        var bytes: u8[12288] = [0;12288]; initial(bytes);
        var log: u8[20480] = [0;20480]; journal(log,bytes[4096..8192],true);
        // Deliberately invalid journal: exact-contract rejection must precede it.
        if scenario == 0 { log[0] ^= 1; }
        assert(gs_testfs::fixture(fs,bytes) == 0); assert(gs_testfs::seed(fs,"main.gsjournal",log) == 0);
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",false); assert(opened.status == 0);
        var ctx = context(opened.handle);
        if scenario == 0 { ctx.contract.digest[0] ^= 1; }
        let result = gs_recovery::recover(fs,ctx,false);
        assert(result.status == (if scenario == 0 { gs_recovery::FORMAT_UNSUPPORTED } else { gs_recovery::RECOVERY_REQUIRED }));
        assert(!ctx.cleanup_owned && !ctx.retired);
        var after: u8[4096] = [0;4096]; assert(gs_testfs::read(fs,ctx.file,after,4096).bytes == 4096);
        assert(gs_bytes::matches(after,0,bytes[4096..8192]));
    }
}
fn write_set_preconditions() {
    var bytes: u8[12288] = [0;12288]; initial(bytes);
    var ctx = context(1); var state: u8[4096] = [0;4096];
    assert(encode_state(state,gs_format::State { sequence: 1 }) == 0);
    let valid: gs_recovery::PageWrite[1] = [gs_recovery::PageWrite { page_id: 1, image: state }];
    let status, records = gs_recovery::validate_writes(ctx,valid,12288); assert(status == 0 && records == 1);
    let duplicate: gs_recovery::PageWrite[2] = [valid[0],valid[0]];
    let duplicate_status, ignored = gs_recovery::validate_writes(ctx,duplicate,12288);
    assert(duplicate_status == gs_recovery::MISUSE);
    // Keep the final state valid so the missing appended page, rather than a
    // state/file-length mismatch, exercises the write-set precondition.
    assert(encode_state(state,gs_format::State { sequence: 1, page_count: 4 }) == 0);
    let missing_status, ignored_missing = gs_recovery::validate_writes(ctx,valid,16384);
    assert(missing_status == gs_recovery::MISUSE);
    ctx.original_sequence = 18446744073709551615;
    let exhausted, ignored_exhausted = gs_recovery::validate_writes(ctx,valid,12288);
    assert(exhausted == gs_recovery::LIMIT);
}
fn identity_work_exhaustion() {
    var fs = gs_testfs::VirtualFS {};
    var bytes: u8[12288] = [0;12288]; initial(bytes);
    assert(gs_testfs::fixture(fs,bytes) == 0);
    let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true);
    assert(opened.status == 0);
    var ctx = context(opened.handle);
    fs.trace_length = gs_testfs::MAX_TRACE;
    let result = gs_recovery::identity(fs,ctx);
    assert(result.status == gs_recovery::LIMIT);
    assert(result.native_status == gs_native::EXHAUSTED && result.phase == gs_recovery::VALIDATION);
    assert(!ctx.retired && !ctx.cleanup_owned && !ctx.cleanup_pending);
}
fn baseline(events: gs_testfs::Event[:]) -> i64 {
    var fs = gs_testfs::VirtualFS {};
    var bytes: u8[12288] = [0;12288]; initial(bytes);
    assert(gs_testfs::fixture(fs,bytes) == 0);
    let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
    var ctx = context(opened.handle); var state: u8[4096] = [0;4096];
    assert(encode_state(state,gs_format::State { sequence: 1 }) == 0);
    let writes: gs_recovery::PageWrite[1] = [gs_recovery::PageWrite { page_id: 1, image: state }];
    assert(gs_recovery::commit(fs,ctx,writes,12288).status == 0);
    assert(fs.trace_length <= events.len);
    for i in fs.trace_length { events[i] = fs.trace[i]; }
    return fs.trace_length;
}
fn failure_matrix() {
    var events: gs_testfs::Event[64] = [gs_testfs::Event {};64];
    let count = baseline(events);
    var published: u64 = 0; var marker: u64 = 0; var acknowledged: u64 = 0;
    var stage_synced = false; var directory_synced = false; var main_synced = false;
    var main_file: u64 = 0;
    for i in count {
        let e = events[i];
        if e.operation == gs_testfs::OP_READ && main_file == 0 { main_file = e.file; }
        if e.operation == gs_testfs::OP_SYNC_FILE && published == 0 { stage_synced = true; }
        if e.operation == gs_testfs::OP_PUBLISH { assert(stage_synced); published = e.ordinal; }
        if e.operation == gs_testfs::OP_SYNC_DIRECTORY && published != 0 { directory_synced = true; }
        if e.operation == gs_testfs::OP_WRITE && e.file == main_file { assert(directory_synced); }
        if e.operation == gs_testfs::OP_SYNC_FILE && e.file == main_file { main_synced = true; }
        if e.operation == gs_testfs::OP_WRITE && e.offset == 16384 {
            assert(main_synced && e.length == 4096 && e.offset % 4096 == 0); marker = e.ordinal;
        }
        if marker != 0 && e.operation == gs_testfs::OP_SYNC_FILE { acknowledged = e.ordinal; }
    }
    assert(published != 0 && marker != 0 && acknowledged > marker);
    for i in count {
        let target = events[i];
        if target.ordinal <= 1 || target.operation == gs_testfs::OP_MASK { continue; }
        for variant in 4 {
            if target.status != 0 && variant != 0 { continue; }
            var mode = gs_testfs::FAIL_BEFORE;
            if variant == 1 { mode = gs_testfs::FAIL_AFTER; }
            if variant == 2 {
                if target.operation == gs_testfs::OP_WRITE { mode = gs_testfs::PARTIAL_WRITE; }
                else if target.operation == gs_testfs::OP_SYNC_FILE { mode = gs_testfs::SYNC_PARTIAL; }
                else if target.operation == gs_testfs::OP_PUBLISH { mode = gs_testfs::PUBLISH_UNCERTAIN; }
                else if target.operation == gs_testfs::OP_SYNC_DIRECTORY { mode = gs_testfs::DIRECTORY_UNCERTAIN; }
                else { continue; }
            }
            if variant == 3 {
                if target.operation != gs_testfs::OP_WRITE || target.ordinal >= published || target.length <= 97 { continue; }
                mode = gs_testfs::SHORT_THEN_ENOSPC;
            }
            var fs = gs_testfs::VirtualFS {};
            var bytes: u8[12288] = [0;12288]; initial(bytes);
            assert(gs_testfs::fixture(fs,bytes) == 0);
            let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
            var ctx = context(opened.handle); var state: u8[4096] = [0;4096];
            assert(encode_state(state,gs_format::State { sequence: 1 }) == 0);
            let writes: gs_recovery::PageWrite[1] = [gs_recovery::PageWrite { page_id: 1, image: state }];
            assert(gs_testfs::arm(fs,target.ordinal - fs.operations - 1,target.operation,mode,97) == 0);
            let result = gs_recovery::commit(fs,ctx,writes,12288);
            assert(!fs.masked && fs.fault.at == 0);
            var read_bytes: u64 = 0; var write_bytes: u64 = 0; var journal_bytes: u64 = 0; var syncs: u64 = 0;
            for event in fs.trace[..fs.trace_length] {
                if event.operation == gs_testfs::OP_READ { read_bytes += event.actual; }
                if event.operation == gs_testfs::OP_WRITE {
                    write_bytes += event.actual;
                    if event.file != opened.handle { journal_bytes += event.actual; }
                }
                if event.operation == gs_testfs::OP_SYNC_FILE || event.operation == gs_testfs::OP_SYNC_DIRECTORY { syncs += 1; }
            }
            assert(fs.io.native_read_bytes == read_bytes && fs.io.native_write_bytes == write_bytes);
            assert(fs.io.journal_bytes_written == journal_bytes && fs.io.sync_operations == syncs);
            if mode == gs_testfs::SHORT_THEN_ENOSPC {
                assert(result.status == gs_recovery::IO && result.phase == gs_recovery::STAGING &&
                    result.effect == gs_recovery::TRANSACTION_OPEN && !ctx.retired && !result.cleanup_pending);
                assert(result.error.platform_code == gs_testfs::LINUX_ENOSPC);
                let failure = fs.trace[(target.ordinal - 1) as i64];
                assert(failure.actual == 97 && failure.file != opened.handle && failure.fault == mode);
                for event in fs.trace[..fs.trace_length] {
                    assert(event.operation != gs_testfs::OP_PUBLISH &&
                        (event.operation != gs_testfs::OP_WRITE || event.file != opened.handle));
                }
                exact_file(fs,opened.handle,bytes);
                assert(!gs_testfs::exists(fs,"main.gsjournal",false) && !gs_testfs::exists(fs,"main.gsjournal",true));
            }
            if target.ordinal < published {
                assert(result.status == gs_recovery::IO && !ctx.retired);
                if result.phase == gs_recovery::STAGING { assert(result.effect == gs_recovery::TRANSACTION_OPEN); }
            } else if target.ordinal < published + 2 {
                assert(result.status == gs_recovery::IO && result.effect == gs_recovery::RETIRED && ctx.retired);
                for j in fs.trace_length {
                    assert(fs.trace[j].operation != gs_testfs::OP_WRITE || fs.trace[j].file != opened.handle);
                }
            } else if target.ordinal < marker {
                assert(result.status == gs_recovery::IO && result.effect == gs_recovery::TRANSACTION_ROLLED_BACK && !ctx.retired);
            } else if target.ordinal <= acknowledged {
                assert(result.status == gs_recovery::COMMIT_UNKNOWN && result.effect == gs_recovery::UNKNOWN && ctx.retired);
            } else {
                assert(result.status == 0 && result.effect == gs_recovery::COMMITTED && result.cleanup_pending && ctx.cleanup_pending);
                assert(gs_recovery::retry_cleanup(fs,ctx).status == 0 && !ctx.cleanup_pending);
            }
            if target.ordinal >= published {
                // Discard unsynced writes. Only a failed-after marker sync can
                // have acknowledged-equivalent persistence without success.
                let new_state = target.ordinal > acknowledged ||
                    (target.ordinal == acknowledged && mode == gs_testfs::FAIL_AFTER);
                assert(gs_testfs::crash(fs,0,false) == 0);
                let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(reopened.status == 0);
                var recovery_ctx = context(reopened.handle);
                recovery_ctx.original_sequence = (if new_state { 1 } else { 0 });
                let recovered = gs_recovery::recover(fs,recovery_ctx,true); assert(recovered.status == 0);
                var after: u8[4096] = [0;4096];
                assert(gs_testfs::read(fs,reopened.handle,after,4096).bytes == 4096);
                assert(gs_format::decode_state(after,12288).state.sequence == (if new_state { 1 } else { 0 }));
            }
        }
    }
}
fn main_sync_rollback_and_unlink_crash() {
    var events: gs_testfs::Event[64] = [gs_testfs::Event {};64];
    let count = baseline(events);
    var unlinked = false; var cleanup: u64 = 0;
    for event in events[..count] {
        if event.operation == gs_testfs::OP_UNLINK { unlinked = true; }
        if unlinked && event.operation == gs_testfs::OP_SYNC_DIRECTORY { cleanup = event.ordinal; break; }
    }
    assert(cleanup != 0);
    for both_fail in [true,false] {
        var fs = gs_testfs::VirtualFS {};
        var bytes: u8[12288] = [0;12288]; initial(bytes);
        assert(gs_testfs::fixture(fs,bytes) == 0);
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
        var ctx = context(opened.handle);
        var state: u8[4096] = [0;4096]; assert(encode_state(state,gs_format::State { sequence: 1 }) == 0);
        let writes: gs_recovery::PageWrite[1] = [gs_recovery::PageWrite { page_id: 1, image: state }];
        if both_fail {
            assert(gs_testfs::arm_file(fs,0,gs_testfs::OP_SYNC_FILE,opened.handle,gs_testfs::FAIL_BEFORE,0,2) == 0);
        } else {
            assert(gs_testfs::arm(fs,cleanup - fs.operations - 1,gs_testfs::OP_SYNC_DIRECTORY,gs_testfs::FAIL_BEFORE,0) == 0);
        }
        let result = gs_recovery::commit(fs,ctx,writes,12288);
        assert(fs.fault.at == 0 && fs.fault.remaining == 0);
        if both_fail {
            assert(result.status == gs_recovery::IO && result.phase == gs_recovery::MAIN_SYNC && result.effect == gs_recovery::RETIRED &&
                result.native_status == gs_native::IO && result.secondary_status == gs_native::IO && ctx.retired && result.recovery_required);
        } else {
            assert(result.status == 0 && result.effect == gs_recovery::COMMITTED && result.cleanup_pending && !ctx.retired);
            bytes[4096..8192].move_from(state[..]);
        }
        assert(gs_testfs::exists(fs,"main",true) && gs_testfs::exists(fs,"main.gsjournal",true));
        assert(gs_testfs::exists(fs,"main.gsjournal",false) == both_fail);
        assert(gs_testfs::crash(fs,0,false) == 0 && gs_testfs::exists(fs,"main.gsjournal",false));
        let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(reopened.status == 0);
        var next = context(reopened.handle);
        let recovered = gs_recovery::recover(fs,next,true);
        assert(recovered.status == 0 && recovered.effect == (if both_fail { gs_recovery::TRANSACTION_ROLLED_BACK } else { gs_recovery::COMMITTED }));
        exact_file(fs,reopened.handle,bytes);
        assert(!gs_testfs::exists(fs,"main.gsjournal",false) && !gs_testfs::exists(fs,"main.gsjournal",true));
    }
}

fn marker_sync_cancellation() {
    var events: gs_testfs::Event[64] = [gs_testfs::Event {};64];
    let count = baseline(events);
    var journal_file: u64 = 0; var at: u64 = 0;
    for event in events[..count] {
        if event.operation == gs_testfs::OP_WRITE && event.offset == 16384 { journal_file = event.file; }
        if journal_file != 0 && event.operation == gs_testfs::OP_SYNC_FILE && event.file == journal_file {
            at = event.ordinal; break;
        }
    }
    assert(at != 0);
    var fs = gs_testfs::VirtualFS {};
    var before: u8[12288] = [0;12288]; initial(before);
    assert(gs_testfs::fixture(fs,before) == 0);
    let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
    var ctx = context(opened.handle);
    var state: u8[4096] = [0;4096]; assert(encode_state(state,gs_format::State { sequence: 1, application_version: 91 }) == 0);
    let writes: gs_recovery::PageWrite[1] = [gs_recovery::PageWrite { page_id: 1, image: state }];
    assert(gs_testfs::arm_file(fs,at - fs.operations - 1,gs_testfs::OP_SYNC_FILE,journal_file,gs_testfs::CANCEL_AT_SYNC,0) == 0);
    let committed = gs_recovery::commit(fs,ctx,writes,12288);
    let sync = fs.trace[(at - 1) as i64];
    assert(sync.fault == gs_testfs::CANCEL_AT_SYNC && sync.status == gs_native::OK);
    assert(committed.status == 0 && committed.effect == gs_recovery::COMMITTED && !committed.cleanup_pending && !ctx.retired);
    assert(fs.cancel_pending && !fs.masked && ctx.original_sequence == 1);
    var probe: u8[4096] = [0;4096];
    assert(gs_testfs::read(fs,opened.handle,probe,4096).cancelled);
    assert(gs_testfs::crash(fs,0,false) == 0 && !gs_testfs::exists(fs,"main.gsjournal",false));
    let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(reopened.status == 0);
    before[4096..8192].move_from(state[..]); exact_file(fs,reopened.handle,before);
}

fn recovery_interruption_and_cancellation() {
    for scenario in 5 {
        var fs = gs_testfs::VirtualFS {};
        var bytes: u8[16384] = [0;16384]; initial(bytes);
        var log: u8[20480] = [0;20480]; journal(log,bytes[4096..8192],false);
        assert(encode_state(bytes[4096..8192],gs_format::State { sequence: 1, page_count: 4 }) == 0);
        assert(gs_testfs::fixture(fs,bytes) == 0); assert(gs_testfs::seed(fs,"main.gsjournal",log[..16384]) == 0);
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
        var ctx = context(opened.handle);
        let operation = (if scenario == 0 { gs_testfs::OP_WRITE } else if scenario == 1 { gs_testfs::OP_TRUNCATE } else { gs_testfs::OP_SYNC_FILE });
        let mode = (if scenario == 3 { gs_testfs::FAIL_AFTER } else if scenario == 4 { gs_testfs::CANCEL } else { gs_testfs::FAIL_BEFORE });
        if scenario == 4 {
            assert(gs_testfs::arm_file(fs,0,gs_testfs::OP_WRITE,opened.handle,gs_testfs::CANCEL,0) == 0);
        } else { assert(gs_testfs::arm_file(fs,0,operation,opened.handle,mode,0) == 0); }
        let result = gs_recovery::recover(fs,ctx,true);
        if scenario == 4 { assert(result.status == 0 && result.effect == gs_recovery::TRANSACTION_ROLLED_BACK && fs.fault.at != 0); }
        else { assert(result.status == gs_recovery::IO && result.effect == gs_recovery::RETIRED && ctx.retired); }
        assert(!fs.masked);
        gs_testfs::disarm(fs);
        assert(gs_testfs::crash(fs,0,false) == 0);
        let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(reopened.status == 0);
        var again = context(reopened.handle);
        assert(gs_recovery::recover(fs,again,true).status == 0);
        assert(again.original_sequence == 0 && again.original_bytes == 12288);
    }
    // A request arriving after preflight remains pending during all commit IO;
    // neither acknowledged success nor restored failure becomes CANCELLED.
    for scenario in 2 {
        var fs = gs_testfs::VirtualFS {};
        var bytes: u8[12288] = [0;12288]; initial(bytes);
        assert(gs_testfs::fixture(fs,bytes) == 0);
        let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
        var ctx = context(opened.handle); var state: u8[4096] = [0;4096];
        assert(encode_state(state,gs_format::State { sequence: 1 }) == 0);
        let writes: gs_recovery::PageWrite[1] = [gs_recovery::PageWrite { page_id: 1, image: state }];
        assert(gs_testfs::arm(fs,0,if scenario == 0 { gs_testfs::OP_WRITE } else { gs_testfs::OP_READ },gs_testfs::CANCEL,0) == 0);
        let result = gs_recovery::commit(fs,ctx,writes,12288);
        if scenario == 0 { assert(result.status == 0 && result.effect == gs_recovery::COMMITTED && fs.fault.at != 0); }
        else { assert(result.status == 1010 && result.effect == gs_recovery::UNCHANGED); }
        assert(!fs.masked);
    }
}
fn cleanup_ownership_and_secondary() {
    var fs = gs_testfs::VirtualFS {};
    var bytes: u8[12288] = [0;12288]; initial(bytes);
    bytes[8192 + 100] ^= 1;
    assert(gs_testfs::fixture(fs,bytes) == 0);
    assert(gs_testfs::seed(fs,"unrelated-stage","not an engine-owned staging file") == 0);
    let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
    var ctx = context(opened.handle);
    assert(gs_recovery::retry_cleanup(fs,ctx).status == gs_recovery::MISUSE);
    var state: u8[4096] = [0;4096]; var catalog: u8[4096] = [0;4096];
    assert(encode_state(state,gs_format::State { sequence: 1 }) == 0);
    assert(encode_header(catalog,gs_page::Header { type_id: gs_page::LEAF,
        page_id: 2, sequence: 1, flags: gs_page::TREE_CATALOG, lower: 64, upper: 4096 }) == 0);
    let writes: gs_recovery::PageWrite[2] = [
        gs_recovery::PageWrite { page_id: 1, image: state }, gs_recovery::PageWrite { page_id: 2, image: catalog }
    ];
    assert(gs_testfs::arm(fs,0,gs_testfs::OP_UNLINK,gs_testfs::FAIL_BEFORE,0) == 0);
    let result = gs_recovery::commit(fs,ctx,writes,12288);
    assert(result.status == gs_recovery::CORRUPT && result.secondary_status == gs_native::IO);
    assert(result.effect == gs_recovery::RETIRED && ctx.retired && result.recovery_required);
    assert(gs_testfs::exists(fs,"unrelated-stage",false));
    assert(!gs_testfs::exists(fs,"main.gsjournal",false));
    var after: u8[4096] = [0;4096]; assert(gs_testfs::read(fs,opened.handle,after,4096).bytes == 4096);
    assert(gs_bytes::matches(after,0,bytes[4096..8192]));
    for e in fs.trace[..fs.trace_length] {
        assert(e.operation != gs_testfs::OP_WRITE || e.file != opened.handle);
    }
}
// Full replacement images need no speculative baseline load. Existing pages'
// before-images are authenticated by recovery before journal publication; the
// actual positioned-native cache-miss path is covered by pager_native.goose.
fn pager_commit_case(b: gs_memory::Broker&, owner: gs_memory::Handle, receipts: gs_pager::Receipts&,
    scenario: i64, marker_after: u64) -> u64 {
    var fs = gs_testfs::VirtualFS {}; var bytes: u8[12288] = [0;12288]; initial(bytes);
    assert(gs_testfs::fixture(fs,bytes) == 0);
    let opened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(opened.status == 0);
    var ctx = context(opened.handle); var store = gs_pager::Store {};
    var work = gs_work::unlimited(); var polling = gs_polling::Native {}; var io = gs_native::IOBudget {};
    let attached = gs_pager::attach_native(store,b,owner,fs,ctx,false,2,2,1048576,9201,17,23,work,polling,io);
    assert(attached.status == 0); let db = attached.index;
    assert(gs_pager::begin(store,b,db) == 0 && gs_pager::begin_statement(store,b,db) == 0);
    let catalog = gs_btree::create(store,b,db,1,gs_page::TREE_CATALOG); assert(catalog.status == 0);
    var st = gs_pager::state(store,b,db).state;
    st.catalog_root = catalog.tree.root; st.free_head = 2; st.application_version = 17;
    var free: u8[4096] = [0;4096];
    let free_header = gs_page::Header { type_id: gs_page::FREE_TRUNK, page_id: 2 };
    assert(gs_page::encode_common_header(free,free_header) == 0);
    assert(gs_pager::put_state(store,b,db,st) == 0 && gs_pager::write(store,b,db,2,free) == 0);
    assert(gs_pager::commit_statement(store,b,db) == 0 && gs_pager::savepoint(store,b,db,7) == 0);
    assert(gs_pager::begin_statement(store,b,db) == 0); st.application_version = 99;
    assert(gs_pager::put_state(store,b,db,st) == 0 && gs_pager::commit_statement(store,b,db) == 0);
    assert(gs_pager::rollback_to(store,b,db,7) == 0 && gs_pager::release(store,b,db,7) == 0);
    assert(gs_pager::state(store,b,db).state.application_version == 17);
    let start = fs.operations;
    if scenario == 1 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_TEMP,gs_testfs::FAIL_BEFORE,0) == 0); }
    if scenario == 2 { assert(gs_testfs::arm_file(fs,0,gs_testfs::OP_WRITE,opened.handle,gs_testfs::FAIL_BEFORE,0) == 0); }
    if scenario == 3 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_PUBLISH,gs_testfs::FAIL_BEFORE,0) == 0); }
    if scenario == 4 { assert(marker_after != 0 && gs_testfs::arm(fs,marker_after - 1,gs_testfs::OP_WRITE,gs_testfs::FAIL_BEFORE,0) == 0); }
    if scenario == 5 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_UNLINK,gs_testfs::FAIL_BEFORE,0) == 0); }
    if scenario == 6 { assert(gs_testfs::arm(fs,0,gs_testfs::OP_QUALIFIED,gs_testfs::FAIL_BEFORE,0) == 0); }
    if scenario >= 6 { ctx.explicit_transaction = false; }
    let prepared = gs_pager::operation(store,db); work = prepared.work; polling = prepared.polling; io = prepared.io;
    if scenario == 7 { work = gs_work::Meter { remaining: 100 }; }
    let committed = gs_pager::commit_native(store,b,db,fs,ctx,work,polling,io); var marker: u64 = 0;
    if scenario == 0 || scenario == 5 {
        assert(committed.status == 0 && committed.effect == gs_recovery::COMMITTED);
        assert(gs_pager::state(store,b,db).state.sequence == 1 && !store.databases[db].active);
        if scenario == 0 {
            for event in fs.trace[..fs.trace_length] {
                if event.ordinal > start && event.operation == gs_testfs::OP_WRITE &&
                    event.offset == gs_journal::body_size(2).bytes + 4096 { marker = event.ordinal - start; }
            }
            assert(marker != 0);
        } else {
            assert(committed.cleanup_pending && store.databases[db].cleanup_pending && !ctx.retired);
            assert(gs_pager::begin(store,b,db) == gs_pager::BUSY);
            let observed = gs_pager::operation(store,db); work = observed.work; polling = observed.polling; io = observed.io;
            let cleaned = gs_pager::retry_cleanup(store,b,db,fs,ctx,work,polling,io);
            assert(cleaned.status == 0 && !ctx.cleanup_pending && !store.databases[db].cleanup_pending);
            assert(gs_pager::begin(store,b,db) == 0 && gs_pager::rollback(store,b,db) == 0);
        }
    } else if scenario == 1 {
        assert(committed.status == gs_recovery::IO && committed.effect == gs_recovery::TRANSACTION_OPEN);
        assert(store.databases[db].active && !store.databases[db].frozen);
        assert(gs_pager::state(store,b,db).state.application_version == 17);
        assert(gs_pager::state(store,b,db).state.sequence == 0 && gs_pager::rollback(store,b,db) == 0);
    } else if scenario == 2 || scenario >= 6 {
        assert(committed.status == (if scenario == 7 { gs_pager::LIMIT } else { gs_recovery::IO }));
        assert(committed.effect == gs_recovery::TRANSACTION_ROLLED_BACK && !store.databases[db].active);
        if scenario == 7 {
            assert(work.status == gs_pager::LIMIT && work.remaining == 0);
            work = gs_work::unlimited();
            assert(gs_pager::set_operation(store,db,work,polling,io) == 0);
        }
        assert(gs_pager::state(store,b,db).state.page_count == 3);
    } else {
        assert(committed.status == (if scenario == 3 { gs_recovery::IO } else { gs_recovery::COMMIT_UNKNOWN }));
        assert(committed.effect == (if scenario == 3 { gs_recovery::RETIRED } else { gs_recovery::UNKNOWN }));
        assert(ctx.retired && !gs_pager::valid(store,db));
    }
    let remaining = gs_pager::operation(store,db); work = remaining.work; polling = remaining.polling; io = remaining.io;
    assert(gs_pager::close(store,b,db) == 0);
    assert(gs_testfs::crash(fs,0,false) == 0);
    let reopened = gs_testfs::open(fs,gs_testfs::DIRECTORY,"main",true); assert(reopened.status == 0);
    ctx = context(reopened.handle);
    let again = gs_pager::attach_native(store,b,owner,fs,ctx,false,2,2,1048576,9202,29,31,work,polling,io);
    assert(again.status == 0);
    let final_state = gs_pager::state(store,b,again.index);
    let durable = scenario == 0 || scenario == 5;
    assert(final_state.status == 0 && final_state.state.sequence == (if durable { 1 } else { 0 }));
    assert(final_state.state.page_count == (if durable { 4 } else { 3 }));
    assert(final_state.state.catalog_root == (if durable { 3 } else { 2 }));
    assert(final_state.state.application_version == (if durable { 17 } else { 0 }));
    assert(gs_pager::retire(store,b,receipts) == 0); return marker;
}
fn pager_durable_effects() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,9200,0) == 0);
    let owner = gs_memory::open(b,gs_memory::Limits {}); assert(owner.status == 0);
    var marker: u64 = 0;
    for scenario in 8 {
        var receipts = gs_pager::Receipts {};
        let observed = pager_commit_case(b,owner.handle,receipts,scenario,marker);
        if scenario == 0 { marker = observed; }
        assert(gs_pager::finish_after_scope(receipts,b) == 0);
    }
}
fn main() {
    let last_write = streaming_success(); streaming_preflight(); streaming_failure_effects(last_write);
    write_set_preconditions(); commit_success(); recovery_decisions(); corruption_preserves_files(); identity_and_readonly();
    identity_work_exhaustion();
    failure_matrix(); recovery_interruption_and_cancellation(); cleanup_ownership_and_secondary();
    pager_durable_effects();
    foreign_and_duplicate_records(); repeated_restore_cuts(); main_sync_rollback_and_unlink_crash();
    marker_sync_cancellation();
    print("streaming commit and recovery scenarios passed");
}
