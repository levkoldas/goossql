import .budget_io;
import .journal_format;
import .database_format;
import .sha256;
import .bytes;
import .page;
namespace gs_recovery;

const IO: i32 = 1012;
const CORRUPT: i32 = 1013;
const FORMAT_UNSUPPORTED: i32 = 1014;
const RECOVERY_REQUIRED: i32 = 1015;
const MISUSE: i32 = 1016;
const LIMIT: i32 = 1011;
const COMMIT_UNKNOWN: i32 = 1017;
const UNCHANGED: i32 = 0;
const STATEMENT_ROLLED_BACK: i32 = 1;
const TRANSACTION_ROLLED_BACK: i32 = 2;
const TRANSACTION_OPEN: i32 = 3;
const COMMITTED: i32 = 4;
const RETIRED: i32 = 5;
const UNKNOWN: i32 = 6;
const PREFLIGHT: i32 = 0;
const STAGING: i32 = 1;
const PUBLICATION: i32 = 2;
const MAIN_WRITE: i32 = 3;
const MAIN_SYNC: i32 = 4;
const MARKER_WRITE: i32 = 5;
const MARKER_SYNC: i32 = 6;
const RESTORE: i32 = 7;
const CLEANUP: i32 = 8;
const VALIDATION: i32 = 9;

struct PageWrite { page_id: u64, image: const u8[:] }
struct SourceResult { status: i32 = 0, page_id: u64 = gs_page::NULL_PAGE }
// Internal sequential adapter: each pass restarts at first=1, then advances by
// the previous id+1. Borrowed images remain owned by the commit caller.
struct WriteSource { writes: const PageWrite[:], position: i64 = 0 }
fn next_write(source: WriteSource&, first: u64, output: u8[:]) -> SourceResult {
    if first == 1 { source.position = 0; }
    if source.position == source.writes.len { return SourceResult {}; }
    let write = source.writes[source.position];
    if write.page_id < first || write.image.len != output.len { return SourceResult { status: MISUSE }; }
    output.move_from(write.image); source.position += 1;
    return SourceResult { page_id: write.page_id };
}
// Internal precondition: the caller owns the lifetime namespace/file locks,
// alias registry entry, directory/file handles and frozen write-frame lifetime.
// This module is not a SQL/open API and cannot establish those ownership facts.
struct Context {
    directory: u64, file: u64, journal_name: const u8[:],
    uuid: u8[16], original_sequence: u64, original_bytes: u64,
    contract: gs_format::Contract,
    explicit_transaction: bool = true, locks_held: bool = false,
    cleanup_pending: bool = false, retired: bool = false,
    cleanup_owned: bool = false, removal_pending: bool = false,
    pending_handle: u64 = 0
}
struct Result {
    status: i32 = 0, effect: i32 = UNCHANGED, phase: i32 = PREFLIGHT,
    native_status: i32 = 0, error: gs_native::Error = gs_native::Error {},
    secondary_status: i32 = 0, secondary_error: gs_native::Error = gs_native::Error {},
    cleanup_pending: bool = false, recovery_required: bool = false
}
struct Validation {
    result: Result = Result {}, envelope: gs_journal::Envelope = gs_journal::Envelope {}
}
fn failure(status: i32, error: gs_native::Error, phase: i32) -> Result {
    return Result { status: if status == gs_native::EXHAUSTED { LIMIT } else { IO }, phase: phase, native_status: status, error: error };
}
fn secondary(result: Result&, status: i32, error: gs_native::Error) {
    if status != 0 && result.secondary_status == 0 {
        result.secondary_status = status; result.secondary_error = error;
    }
}
fn retire(context: Context&, result: Result&, effect: i32) {
    context.retired = true; result.effect = effect; result.recovery_required = true;
}
fn read_exact<A>(adapter: A&, file: u64, output: u8[:], offset: u64, phase: i32) -> Result {
    let transfer = adapter.read(file,output,offset);
    if transfer.cancelled { return Result { status: 1010, phase: phase, native_status: transfer.status, error: transfer.error }; }
    if transfer.status != 0 { return failure(transfer.status,transfer.error,phase); }
    if transfer.bytes != output.len as u64 { return Result { status: CORRUPT, phase: phase }; }
    return Result {};
}
fn write_exact<A>(adapter: A&, file: u64, input: const u8[:], offset: u64, phase: i32) -> Result {
    let transfer = adapter.write(file,input,offset);
    if transfer.status != 0 { return failure(transfer.status,transfer.error,phase); }
    if transfer.bytes != input.len as u64 { return failure(gs_native::IO,transfer.error,phase); }
    return Result {};
}
// Only journal producers use this port; publication renames transfer no bytes.
// The adapter records the completed prefix even when the transfer fails.
fn write_journal_exact<A>(adapter: A&, file: u64, input: const u8[:], offset: u64, phase: i32) -> Result {
    let transfer = adapter.write_journal(file,input,offset);
    if transfer.status != 0 { return failure(transfer.status,transfer.error,phase); }
    if transfer.bytes != input.len as u64 { return failure(gs_native::IO,transfer.error,phase); }
    return Result {};
}
fn close_file<A>(adapter: A&, context: Context&, handle: u64&, result: Result&) {
    if handle == 0 { return; }
    var error = gs_native::Error {};
    let status = adapter.close(handle,error); secondary(result,status,error);
    if handle != 0 { context.pending_handle = handle; }
}
fn qualified<A>(adapter: A&) -> Result {
    var error = gs_native::Error {};
    let supported, status = adapter.qualified(error);
    if status != 0 { return failure(status,error,PREFLIGHT); }
    if !supported { return Result { status: 1002, native_status: gs_native::UNSUPPORTED }; }
    return Result {};
}
fn qualified_directory<A>(adapter: A&, directory: u64) -> Result {
    var error = gs_native::Error {};
    let supported, status = adapter.directory_qualified(directory,error);
    if status != 0 { return failure(status,error,PREFLIGHT); }
    if !supported { return Result { status: 1002, native_status: gs_native::UNSUPPORTED }; }
    return Result {};
}
fn identity_file<A>(adapter: A&, file: u64, uuid: const u8[:], contract: const gs_format::Contract&) -> Result {
    if uuid.len != 16 { return Result { status: MISUSE }; }
    var bytes: u8[4096] = [0;4096];
    let read = read_exact(adapter,file,bytes,0,VALIDATION);
    if read.status != 0 { return read; }
    let decoded = gs_format::decode_identity(bytes,contract);
    if decoded.status != 0 { return Result { status: decoded.status, phase: VALIDATION }; }
    if !gs_bytes::matches(decoded.identity.uuid,0,uuid) { return Result { status: CORRUPT, phase: VALIDATION }; }
    return Result {};
}
fn identity<A>(adapter: A&, context: Context&) -> Result {
    return identity_file(adapter,context.file,context.uuid,context.contract);
}
// A canonical name may be removed only after this connection published or fully
// validated it. After an unlink succeeds, retries synchronize only the directory;
// they never unlink a newly appearing name. Lifetime locks remain held throughout.
fn cleanup<A>(adapter: A&, context: Context&, result: Result&) {
    if !context.cleanup_owned { return; }
    if context.pending_handle != 0 || result.secondary_status != 0 {
        context.cleanup_pending = true; result.cleanup_pending = true; return;
    }
    var error = gs_native::Error {};
    var status: i32 = 0;
    if !context.removal_pending {
        status = adapter.unlink(context.directory,context.journal_name,error);
        if status == 0 || status == gs_native::NOT_FOUND { context.removal_pending = true; status = 0; }
    }
    if status == 0 { status = adapter.sync_directory(context.directory,error); }
    if status != 0 {
        secondary(result,status,error); context.cleanup_pending = true;
        result.cleanup_pending = true; return;
    }
    context.cleanup_owned = false; context.removal_pending = false;
    context.cleanup_pending = false;
}
fn retry_cleanup<A>(adapter: A&, context: Context&) -> Result {
    if !context.locks_held || (!context.cleanup_owned && context.pending_handle == 0) { return Result { status: MISUSE }; }
    var result = Result { phase: CLEANUP };
    if context.pending_handle != 0 {
        var error = gs_native::Error {};
        let status = adapter.close(context.pending_handle,error);
        if status != 0 { return failure(status,error,CLEANUP); }
    }
    // Retired connections can release retained handles, never authoritative
    // recovery artifacts. Reopen must decide their outcome.
    if context.retired { result.effect = RETIRED; result.recovery_required = true; return result; }
    if !context.cleanup_owned { return result; }
    result = qualified_directory(adapter,context.directory); if result.status != 0 { return result; }
    result.phase = CLEANUP; cleanup(adapter,context,result); return result;
}
// O(journal bytes) time, O(1) memory: one 4112-byte record and one 4096-byte
// page. The first pass authenticates *all* prepared bytes before any main write.
// Ordering follows §18 and SQLite's atomic-commit ordering discussion:
// https://www.sqlite.org/atomiccommit.html (our separate marker is not SQLite's).
fn validate<A>(adapter: A&, file: u64, uuid: const u8[:]) -> Validation {
    if uuid.len != 16 { return Validation { result: Result { status: CORRUPT, phase: VALIDATION } }; }
    var info = gs_native::FileInfo {}; var error = gs_native::Error {};
    let stat = adapter.file_info(file,info,error);
    if stat != 0 { return Validation { result: failure(stat,error,VALIDATION) }; }
    if info.size < 8192 || info.size > 9223372036854775807 || info.link_count != 1 {
        return Validation { result: Result { status: CORRUPT, phase: VALIDATION } };
    }
    var page: u8[4096] = [0;4096]; var record: u8[4112] = [0;4112];
    var result = read_exact(adapter,file,page,0,VALIDATION);
    if result.status != 0 { return Validation { result: result }; }
    if !gs_bytes::matches(page,0,"GSJOUR01") || !gs_bytes::matches(page,8,uuid) ||
       gs_page::read_u32(page,80) != 4096 || gs_journal::crc_zero(page,84) != gs_page::read_u32(page,84) ||
       !gs_format::zero(page[88..]) { return Validation { result: Result { status: CORRUPT, phase: VALIDATION } }; }
    var header = gs_journal::Header {
        original_bytes: gs_page::read_u64(page,40), original_sequence: gs_page::read_u64(page,48),
        proposed_sequence: gs_page::read_u64(page,56), records: gs_page::read_u64(page,64), body_bytes: gs_page::read_u64(page,72)
    };
    for i in 16 { header.uuid[i] = page[8 + i]; header.nonce[i] = page[24 + i]; }
    if !gs_journal::header_valid(header) || header.body_bytes > info.size - 4096 ||
       info.size - header.body_bytes > 8192 { return Validation { result: Result { status: CORRUPT, phase: VALIDATION } }; }
    var hash = gs_sha256::State {};
    let hashed_header = gs_sha256::update(hash,page);
    if hashed_header != 0 { return Validation { result: Result { status: hashed_header, phase: VALIDATION } }; }
    var offset: u64 = 4096; var previous: u64 = 0;
    for i in header.records {
        result = read_exact(adapter,file,record,offset,VALIDATION);
        if result.status != 0 { return Validation { result: result }; }
        let id = gs_page::read_u64(record,0);
        if id <= previous || id >= header.original_bytes / 4096 || (i == 0 && id != 1) ||
           gs_page::read_u32(record,12) != 0 || gs_page::read_u32(record,8) != gs_page::crc32c(record[16..]) {
            return Validation { result: Result { status: CORRUPT, phase: VALIDATION } };
        }
        if i == 0 {
            let old_state = gs_format::decode_state(record[16..],header.original_bytes);
            if old_state.status != 0 || old_state.state.sequence != header.original_sequence {
                return Validation { result: Result { status: CORRUPT, phase: VALIDATION } };
            }
        }
        let hashed = gs_sha256::update(hash,record);
        if hashed != 0 { return Validation { result: Result { status: hashed, phase: VALIDATION } }; }
        previous = id; offset += 4112;
    }
    if offset < header.body_bytes {
        let count = (header.body_bytes - offset) as i64;
        result = read_exact(adapter,file,page[..count],offset,VALIDATION);
        if result.status != 0 { return Validation { result: result }; }
        if !gs_format::zero(page[..count]) { return Validation { result: Result { status: CORRUPT, phase: VALIDATION } }; }
        let hashed = gs_sha256::update(hash,page[..count]);
        if hashed != 0 { return Validation { result: Result { status: hashed, phase: VALIDATION } }; }
    }
    let digest = gs_sha256::finish(hash);
    if digest.status != 0 { return Validation { result: Result { status: digest.status, phase: VALIDATION } }; }
    result = read_exact(adapter,file,page,header.body_bytes,VALIDATION);
    if result.status != 0 { return Validation { result: result }; }
    if !gs_bytes::matches(page,0,"GSPREP01") || !gs_bytes::matches(page,8,header.nonce) ||
       gs_page::read_u64(page,24) != header.body_bytes || gs_page::read_u64(page,32) != header.records ||
       !gs_bytes::matches(page,40,digest.bytes) || gs_journal::crc_zero(page,72) != gs_page::read_u32(page,72) ||
       !gs_format::zero(page[76..]) { return Validation { result: Result { status: CORRUPT, phase: VALIDATION } }; }
    var envelope = gs_journal::Envelope { header: header, body_hash: digest.bytes };
    let tail = info.size - header.body_bytes - 4096;
    if tail == 4096 {
        result = read_exact(adapter,file,page,header.body_bytes + 4096,VALIDATION);
        if result.status != 0 { return Validation { result: result }; }
        if gs_journal::crc_zero(page,72) == gs_page::read_u32(page,72) {
            let final_bytes = gs_page::read_u64(page,64);
            if !gs_bytes::matches(page,0,"GSCOMT01") || !gs_bytes::matches(page,8,header.nonce) ||
               !gs_bytes::matches(page,24,digest.bytes) || gs_page::read_u64(page,56) != header.proposed_sequence ||
               final_bytes < header.original_bytes || final_bytes > 9223372036854775807 || final_bytes % 4096 != 0 ||
               !gs_format::zero(page[76..]) { return Validation { result: Result { status: CORRUPT, phase: VALIDATION } }; }
            envelope.committed = true; envelope.final_bytes = final_bytes;
        }
    }
    return Validation { envelope: envelope };
}
// Second pass; all writes are repeatable, and journal retirement follows the
// restore/truncate sync barrier. O(records) I/O, one bounded record buffer.
fn restore<A>(adapter: A&, context: Context&, journal: u64, header: const gs_journal::Header&) -> Result {
    var record: u8[4112] = [0;4112]; var offset: u64 = 4096;
    for i in header.records {
        var result = read_exact(adapter,journal,record,offset,RESTORE);
        if result.status != 0 { return result; }
        let id = gs_page::read_u64(record,0);
        result = write_exact(adapter,context.file,record[16..],id * 4096,RESTORE);
        if result.status != 0 { return result; }
        offset += 4112;
    }
    var error = gs_native::Error {};
    var status = adapter.truncate(context.file,header.original_bytes,error);
    if status == 0 { status = adapter.sync_file(context.file,error); }
    if status != 0 { return failure(status,error,RESTORE); }
    return Result {};
}
fn state_matches<A>(adapter: A&, context: Context&, sequence: u64, length: u64) -> Result {
    var info = gs_native::FileInfo {}; var error = gs_native::Error {};
    let stat = adapter.file_info(context.file,info,error);
    if stat != 0 { return failure(stat,error,VALIDATION); }
    if info.size != length || info.link_count != 1 { return Result { status: CORRUPT, phase: VALIDATION }; }
    var page: u8[4096] = [0;4096];
    let result = read_exact(adapter,context.file,page,4096,VALIDATION);
    if result.status != 0 { return result; }
    let state = gs_format::decode_state(page,length);
    if state.status != 0 || state.state.sequence != sequence { return Result { status: CORRUPT, phase: VALIDATION }; }
    return Result {};
}
fn recover<A>(adapter: A&, context: Context&, writable: bool) -> Result {
    if !context.locks_held || context.retired || context.cleanup_pending || context.pending_handle != 0 { return Result { status: MISUSE }; }
    var result = identity(adapter,context); if result.status != 0 { return result; }
    let opened = adapter.open(context.directory,context.journal_name,writable);
    if opened.status == gs_native::NOT_FOUND {
        var info = gs_native::FileInfo {}; var error = gs_native::Error {};
        let status = adapter.file_info(context.file,info,error);
        if status != 0 { return failure(status,error,VALIDATION); }
        if info.link_count != 1 { return Result { status: CORRUPT, phase: VALIDATION }; }
        var page: u8[4096] = [0;4096];
        result = read_exact(adapter,context.file,page,4096,VALIDATION);
        if result.status != 0 { return result; }
        let decoded = gs_format::decode_state(page,info.size);
        if decoded.status != 0 { return Result { status: decoded.status, phase: VALIDATION }; }
        context.original_sequence = decoded.state.sequence; context.original_bytes = info.size;
        return result;
    }
    if opened.status != 0 { return failure(opened.status,opened.error,VALIDATION); }
    var journal = opened.handle;
    if !writable {
        result = Result { status: RECOVERY_REQUIRED, recovery_required: true, phase: VALIDATION };
        close_file(adapter,context,journal,result); return result;
    }
    result = qualified_directory(adapter,context.directory);
    if result.status != 0 { close_file(adapter,context,journal,result); return result; }
    let checked = validate(adapter,journal,context.uuid);
    result = checked.result;
    if result.status != 0 { close_file(adapter,context,journal,result); return result; }
    let envelope = checked.envelope;
    if envelope.committed {
        result = state_matches(adapter,context,envelope.header.proposed_sequence,envelope.final_bytes);
    }
    if result.status != 0 { close_file(adapter,context,journal,result); return result; }
    adapter.mask_cancellation(true);
    if !envelope.committed { result = restore(adapter,context,journal,envelope.header); }
    if result.status != 0 {
        retire(context,result,RETIRED); close_file(adapter,context,journal,result);
        adapter.mask_cancellation(false); return result;
    }
    context.original_sequence = (if envelope.committed { envelope.header.proposed_sequence } else { envelope.header.original_sequence });
    context.original_bytes = (if envelope.committed { envelope.final_bytes } else { envelope.header.original_bytes });
    context.cleanup_owned = true; context.removal_pending = false;
    result.effect = (if envelope.committed { COMMITTED } else { TRANSACTION_ROLLED_BACK });
    result.phase = CLEANUP;
    close_file(adapter,context,journal,result); cleanup(adapter,context,result);
    adapter.mask_cancellation(false); return result;
}
// Next(source,first,output) returns the least frozen page id >= first, copying
// exactly 4096 bytes, or NULL_PAGE. The immutable source and its ownership/locks
// must survive every replay through commit_source's return; errors are statuses,
// never an end-of-stream substitute. No borrowed image escapes a callback.
fn next_source<S,Next>(source: S&, first: u64, output: u8[:], final_bytes: u64) -> SourceResult {
    let next = Next(source,first,output);
    if next.status != 0 || next.page_id == gs_page::NULL_PAGE { return next; }
    if next.page_id < first || next.page_id >= final_bytes / 4096 { return SourceResult { status: MISUSE }; }
    return next;
}
// §18's frozen write-set preflight: O(changed pages) callbacks/page validation,
// O(1) scratch, independent of database size. Source seek cost is caller-owned.
fn validate_source<S,Next>(context: Context&, source: S&, final_bytes: u64) -> i32, u64, u64 {
    if context.original_sequence == 18446744073709551615 { return LIMIT, 0, 0; }
    if context.original_bytes < 12288 ||
       context.original_bytes % 4096 != 0 || context.original_bytes > 9223372036854775807 ||
       final_bytes < context.original_bytes || final_bytes > 9223372036854775807 || final_bytes % 4096 != 0 { return MISUSE, 0, 0; }
    var page: u8[4096] = [0;4096];
    var first: u64 = 1; var records: u64 = 0; var pages: u64 = 0;
    var appended = context.original_bytes / 4096;
    loop {
        let next = next_source(source,first,page,final_bytes,Next);
        if next.status != 0 { return next.status, 0, 0; }
        if next.page_id == gs_page::NULL_PAGE { break; }
        if pages == 0 && next.page_id != 1 { return MISUSE, 0, 0; }
        let decoded = gs_page::validate_common_page(page,next.page_id,context.original_sequence + 1);
        if decoded.status != 0 || decoded.header.sequence != context.original_sequence + 1 { return CORRUPT, 0, 0; }
        if pages == 0 {
            let state = gs_format::decode_state(page,final_bytes);
            if state.status != 0 || state.state.sequence != context.original_sequence + 1 { return CORRUPT, 0, 0; }
        }
        if next.page_id < context.original_bytes / 4096 { records += 1; }
        else {
            if next.page_id != appended { return MISUSE, 0, 0; }
            appended += 1;
        }
        pages += 1; first = next.page_id + 1;
    }
    if pages == 0 || appended != final_bytes / 4096 { return MISUSE, 0, 0; }
    let size = gs_journal::body_size(records); return size.status, records, pages;
}
fn validate_writes(context: Context&, writes: const PageWrite[:], final_bytes: u64) -> i32, u64 {
    var source = WriteSource { writes: writes };
    let status, records, pages = validate_source(context,source,final_bytes,next_write);
    return status, records;
}
fn stage<A,S,Next>(adapter: A&, context: Context&, journal: u64, source: S&, header: const gs_journal::Header&) -> Validation {
    var page: u8[4096] = [0;4096]; var record: u8[4112] = [0;4112];
    let encoded = gs_journal::encode_header(page,header);
    if encoded != 0 { return Validation { result: Result { status: encoded, phase: STAGING } }; }
    var result = write_journal_exact(adapter,journal,page,0,STAGING);
    if result.status != 0 { return Validation { result: result }; }
    var hash = gs_sha256::State {}; var status = gs_sha256::update(hash,page);
    if status != 0 { return Validation { result: Result { status: status, phase: STAGING } }; }
    var offset: u64 = 4096; var first: u64 = 1;
    for i in header.records {
        let next = next_source(source,first,page,header.original_bytes,Next);
        if next.status != 0 { return Validation { result: Result { status: next.status, phase: STAGING } }; }
        if next.page_id == gs_page::NULL_PAGE || (i == 0 && next.page_id != 1) {
            return Validation { result: Result { status: MISUSE, phase: STAGING } };
        }
        result = read_exact(adapter,context.file,record[16..],next.page_id * 4096,STAGING);
        if result.status != 0 { return Validation { result: result }; }
        let old = gs_page::validate_common_page(record[16..],next.page_id,header.original_sequence);
        if old.status != 0 { return Validation { result: Result { status: old.status, phase: STAGING } }; }
        gs_page::write_u64(record,0,next.page_id); first = next.page_id + 1;
        gs_page::write_u32(record,8,gs_page::crc32c(record[16..]));
        gs_page::write_u32(record,12,0);
        result = write_journal_exact(adapter,journal,record,offset,STAGING);
        if result.status != 0 { return Validation { result: result }; }
        status = gs_sha256::update(hash,record);
        if status != 0 { return Validation { result: Result { status: status, phase: STAGING } }; }
        offset += 4112;
    }
    if offset < header.body_bytes {
        for &byte in page { byte = 0; }
        let count = (header.body_bytes - offset) as i64;
        result = write_journal_exact(adapter,journal,page[..count],offset,STAGING);
        if result.status != 0 { return Validation { result: result }; }
        status = gs_sha256::update(hash,page[..count]);
        if status != 0 { return Validation { result: Result { status: status, phase: STAGING } }; }
    }
    let digest = gs_sha256::finish(hash);
    if digest.status != 0 { return Validation { result: Result { status: digest.status, phase: STAGING } }; }
    status = gs_journal::encode_seal(page,header,digest.bytes);
    if status != 0 { return Validation { result: Result { status: status, phase: STAGING } }; }
    result = write_journal_exact(adapter,journal,page,header.body_bytes,STAGING);
    if result.status != 0 { return Validation { result: result }; }
    var error = gs_native::Error {}; status = adapter.sync_file(journal,error);
    if status != 0 { return Validation { result: failure(status,error,STAGING) }; }
    return Validation { envelope: gs_journal::Envelope { header: header, body_hash: digest.bytes } };
}
fn finish_stage_failure<A>(adapter: A&, context: Context&, journal: u64&, name: const u8[:], result: Result&) {
    close_file(adapter,context,journal,result);
    var error = gs_native::Error {}; var status = adapter.unlink(context.directory,name,error);
    secondary(result,status,error);
    if status == 0 { status = adapter.sync_directory(context.directory,error); secondary(result,status,error); }
    if result.secondary_status != 0 { retire(context,result,RETIRED); }
    else { result.effect = (if context.explicit_transaction { TRANSACTION_OPEN } else { TRANSACTION_ROLLED_BACK }); }
}
fn owned_stage_name(name: const u8[:], length: i64) -> bool {
    if length <= 0 || length > name.len { return false; }
    let value = name[..length];
    if value == "." || value == ".." { return false; }
    for byte in value { if byte == 0 || byte == 47 || byte == 92 { return false; } }
    return true;
}
fn commit_started<A,S,Next>(adapter: A&, context: Context&, source: S&, final_bytes: u64, records: u64, pages: u64) -> Result {
    var name: u8[96] = [0;96]; var name_length: i64 = 0;
    let created = adapter.temp_create(context.directory,name,name_length);
    if created.status != 0 {
        var failed = failure(created.status,created.error,STAGING);
        var partial_handle = created.handle;
        if owned_stage_name(name,name_length) {
            finish_stage_failure(adapter,context,partial_handle,name[..name_length],failed);
        } else {
            close_file(adapter,context,partial_handle,failed);
            if failed.secondary_status != 0 { retire(context,failed,RETIRED); }
            else { failed.effect = (if context.explicit_transaction { TRANSACTION_OPEN } else { TRANSACTION_ROLLED_BACK }); }
        }
        return failed;
    }
    var journal = created.handle;
    var header = gs_journal::Header { uuid: context.uuid, original_bytes: context.original_bytes,
        original_sequence: context.original_sequence, proposed_sequence: context.original_sequence + 1,
        records: records, body_bytes: gs_journal::body_size(records).bytes };
    var error = gs_native::Error {};
    var status = adapter.random(header.nonce,error);
    var result = Result {};
    if status != 0 { result = failure(status,error,STAGING); }
    var envelope = gs_journal::Envelope {};
    if result.status == 0 {
        let staged = stage(adapter,context,journal,source,header,Next); result = staged.result; envelope = staged.envelope;
    }
    if result.status != 0 { finish_stage_failure(adapter,context,journal,name[..name_length],result); return result; }
    status = adapter.publish(context.directory,name[..name_length],context.journal_name,error);
    if status == 0 { status = adapter.sync_directory(context.directory,error); }
    if status != 0 {
        result = failure(status,error,PUBLICATION); retire(context,result,RETIRED);
        // Publication may have taken effect: preserve both names, never guess.
        close_file(adapter,context,journal,result); return result;
    }
    context.cleanup_owned = true; context.removal_pending = false;
    var page: u8[4096] = [0;4096]; var first: u64 = 1; var written: u64 = 0;
    loop {
        let next = next_source(source,first,page,final_bytes,Next);
        if next.status != 0 { result = Result { status: next.status, phase: MAIN_WRITE }; break; }
        if next.page_id == gs_page::NULL_PAGE {
            if written != pages { result = Result { status: MISUSE, phase: MAIN_WRITE }; }
            break;
        }
        if written == pages || (written == 0 && next.page_id != 1) { result = Result { status: MISUSE, phase: MAIN_WRITE }; break; }
        result = write_exact(adapter,context.file,page,next.page_id * 4096,MAIN_WRITE);
        if result.status != 0 { break; }
        written += 1; first = next.page_id + 1;
    }
    if result.status == 0 {
        status = adapter.truncate(context.file,final_bytes,error);
        if status != 0 { result = failure(status,error,MAIN_WRITE); }
    }
    if result.status == 0 {
        status = adapter.sync_file(context.file,error);
        if status != 0 { result = failure(status,error,MAIN_SYNC); }
    }
    if result.status != 0 {
        let restored = restore(adapter,context,journal,header);
        if restored.status != 0 {
            secondary(result,restored.native_status,restored.error);
            if result.secondary_status == 0 { result.secondary_status = restored.status; }
            retire(context,result,RETIRED); close_file(adapter,context,journal,result); return result;
        }
        result.effect = TRANSACTION_ROLLED_BACK; close_file(adapter,context,journal,result); cleanup(adapter,context,result);
        if result.secondary_status != 0 { retire(context,result,RETIRED); }
        return result;
    }
    var marker: u8[4096] = [0;4096];
    let encoded = gs_journal::encode_marker(marker,header,envelope.body_hash,final_bytes);
    if encoded != 0 { result = Result { status: encoded, phase: MARKER_WRITE }; }
    else { result = write_journal_exact(adapter,journal,marker,header.body_bytes + 4096,MARKER_WRITE); }
    if result.status == 0 {
        status = adapter.sync_file(journal,error);
        if status != 0 { result = failure(status,error,MARKER_SYNC); }
    }
    if result.status != 0 {
        result.status = COMMIT_UNKNOWN; retire(context,result,UNKNOWN);
        close_file(adapter,context,journal,result); return result;
    }
    context.original_sequence = header.proposed_sequence; context.original_bytes = final_bytes;
    result.effect = COMMITTED; result.phase = CLEANUP;
    close_file(adapter,context,journal,result); cleanup(adapter,context,result);
    return result;
}
// §18 / https://www.sqlite.org/atomiccommit.html: the same sealed rollback
// protocol serves both streamed and slice sources. O(changed pages + journal
// bytes) work/I/O, O(1) scratch; no database-sized scan or retained write array.
fn commit_source<A,S,Next>(adapter: A&, context: Context&, source: S&, final_bytes: u64) -> Result {
    if !context.locks_held || context.retired || context.cleanup_pending || context.cleanup_owned || context.pending_handle != 0 || context.journal_name.len == 0 {
        return Result { status: MISUSE };
    }
    var result = qualified_directory(adapter,context.directory); if result.status != 0 { return result; }
    result = identity(adapter,context); if result.status != 0 { return result; }
    let checked, records, pages = validate_source(context,source,final_bytes,Next);
    if checked != 0 { return Result { status: checked }; }
    result = state_matches(adapter,context,context.original_sequence,context.original_bytes);
    if result.status != 0 { return result; }
    let canonical = adapter.open(context.directory,context.journal_name,false);
    if canonical.status == 0 {
        var handle = canonical.handle;
        result = Result { status: RECOVERY_REQUIRED, recovery_required: true };
        close_file(adapter,context,handle,result); return result;
    }
    if canonical.status != gs_native::NOT_FOUND { return failure(canonical.status,canonical.error,PREFLIGHT); }
    // From here cancellation cannot substitute for the actual phase outcome.
    adapter.mask_cancellation(true);
    result = commit_started(adapter,context,source,final_bytes,records,pages,Next);
    adapter.mask_cancellation(false); return result;
}
fn commit<A>(adapter: A&, context: Context&, writes: const PageWrite[:], final_bytes: u64) -> Result {
    var source = WriteSource { writes: writes };
    return commit_source(adapter,context,source,final_bytes,next_write);
}
