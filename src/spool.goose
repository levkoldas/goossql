import .temporary;
import .slab;
namespace gs_spool;

// PDF §22: materialized gs_value rows, never expression/callback recipes.
// Sequential runs buffer up to 64KiB/1024 rows by default. Seekable spools add
// fixed 6240-byte checked index blocks: 256 entries of (data block file offset,
// block ordinal, row-relative offset, encoded length). Last-block padding is
// zero and checked. No in-memory row-offset directory grows with row count.
// Append/read O(encoded bytes); seek O(index block + data block) bounded by the
// admitted hard block cap, O(1) blocks of memory, O(rows) disk index space.
// Buffers come exclusively from the shared slab/broker, optionally an actual
// operator grant. Oversize single rows grow only to the host-configured hard
// cap with old+new slab capacity charged concurrently before replacement.
// create() admits this fixed record once; close() ends its live lease while
// retaining its backing charge for reuse by the same owner. Caller keeps the
// record alive until that owner/runtime is retired. Reads require seal().
// Encoded row maximum is gs_value::MAX_ROW_BYTES; framing/header add 100 bytes.
// No encryption or power-loss durability qualification is provided here.
const DEFAULT_BUFFER: i64 = 65536;
const MIN_BUFFER: i64 = 4096;
const SOFT_ROWS: u64 = 1024;
const METADATA_CHARGE: u64 = 1024;
const UNLOADED: u64 = 18446744073709551615;
struct Cursor {
    next_offset: u64 = 0, next_ordinal: u64 = 0, row_offset: i64 = 0,
    remaining: u64 = 0, returned: u64 = 0, ended: bool = false
}
struct Spool {
    charged: bool = false, active: bool = false, sealed: bool = false, failed: bool = false,
    seekable: bool = false, owner: gs_memory::Handle = gs_memory::Handle {},
    identity: gs_spill_format::Identity = gs_spill_format::Identity {},
    data_file: gs_temporary::Handle = gs_temporary::Handle {},
    index_file: gs_temporary::Handle = gs_temporary::Handle {},
    data_buffer: gs_slab::Handle = gs_slab::Handle {}, index_buffer: gs_slab::Handle = gs_slab::Handle {},
    growth_buffer: gs_slab::Handle = gs_slab::Handle {},
    hard_buffer: i64 = DEFAULT_BUFFER, soft_buffer: i64 = DEFAULT_BUFFER,
    data_used: i64 = 0, data_rows: u64 = 0, index_rows: u64 = 0,
    data_offset: u64 = 0, blocks: u64 = 0, index_blocks: u64 = 0, rows: u64 = 0,
    loaded_offset: u64 = UNLOADED, loaded_ordinal: u64 = 0, loaded_rows: u64 = 0,
    loaded_payload: i64 = 0, loaded_index: u64 = UNLOADED, cursor: Cursor = Cursor {}
}
struct Row {
    status: i32 = 0, native_status: i32 = 0, error: gs_native::Error = gs_native::Error {},
    end: bool = false, bytes: const u8[:] = ""
}
struct Loaded {
    status: i32 = 0, native_status: i32 = 0, error: gs_native::Error = gs_native::Error {},
    header: gs_spill_format::Header = gs_spill_format::Header {}
}
fn loaded(decoded: gs_spill_format::Decoded) -> Loaded { return Loaded { status: decoded.status, header: decoded.header }; }
fn native_row(status: i32, error: gs_native::Error) -> Row {
    let result = gs_temporary::native(status,error);
    return Row { status: result.status, native_status: status, error: error };
}
fn native_loaded(status: i32, error: gs_native::Error) -> Loaded {
    let result = gs_temporary::native(status,error);
    return Loaded { status: result.status, native_status: status, error: error };
}
fn fail(s: Spool&, status: i32, subcode: u32 = 0) -> gs_temporary::Result {
    s.failed = true; return gs_temporary::Result { status: status, subcode: subcode };
}
fn allocate(p: gs_slab::Pool&, b: gs_memory::Broker&, owner: gs_memory::Handle, grant: gs_memory::Handle, bytes: i64) -> gs_slab::Result {
    return if grant.broker == 0 { gs_slab::allocate(p,b,owner,gs_memory::QUERY,gs_slab::BYTES,bytes) }
        else { gs_slab::allocate_operator(p,b,grant,gs_slab::BYTES,bytes) };
}

// Growth admits the destination while source capacity stays charged, but does
// not copy unused block capacity. A reader preserves only its checked header;
// a flushed writer preserves nothing. Failed cleanup retains both handles.
fn grow<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, s: Spool&, bytes: i64, preserve_header: bool,
                meter: gs_work::Meter&, context: C&) -> i32 {
    let old_index = gs_slab::index(p,b,s.data_buffer);
    if old_index < 0 || s.growth_buffer.pool != 0 || bytes > s.hard_buffer { return gs_temporary::MISUSE; }
    let old_grant = p.slots[old_index].operator_handle;
    let grant = if gs_memory::operator_index(b,old_grant) >= 0 { old_grant } else { gs_memory::Handle {} };
    let allocation = gs_slab::allocate_checked(p,b,s.owner,gs_memory::QUERY,gs_slab::BYTES,bytes,grant,false);
    if allocation.status != 0 { return allocation.status; }
    s.growth_buffer = allocation.handle;
    if preserve_header {
        let source = gs_slab::view(p,b,s.data_buffer);
        let destination = gs_slab::view(p,b,s.growth_buffer);
        if source.status != 0 { return source.status; }
        if destination.status != 0 { return destination.status; }
        for i in 96 {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            destination.bytes[i] = source.bytes[i];
        }
    }
    let released = gs_slab::release(p,b,s.data_buffer);
    if released != 0 { return released; }
    s.data_buffer = s.growth_buffer; s.growth_buffer = gs_slab::Handle {};
    return 0;
}
fn create<C,Poll>(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, p: gs_slab::Pool&, r: gs_temporary::Run&,
                  q: gs_temporary::Quota&, s: Spool&, operator_id: u64, schema: u64, seekable: bool,
                  buffer_bytes: i64, hard_buffer_bytes: i64, grant: gs_memory::Handle,
                  meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if s.active || !gs_temporary::check(r,q) || buffer_bytes < MIN_BUFFER || hard_buffer_bytes < buffer_bytes ||
       hard_buffer_bytes > gs_spill_format::HEADER + gs_spill_format::MAX_PAYLOAD ||
       (grant.broker != 0 && (gs_memory::operator_index(b,grant) < 0 || !gs_memory::same(b.operators[grant.index].owner,r.owner))) {
        return gs_temporary::Result { status: gs_temporary::MISUSE };
    }
    if s.charged && !gs_memory::same(s.owner,r.owner) { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    if !s.charged {
        let status = gs_temporary::admit(b,r.owner,METADATA_CHARGE);
        if status != 0 { return gs_temporary::Result { status: status }; }
    } else {
        let status = gs_memory::reuse_live(b,r.owner,gs_memory::METADATA,METADATA_CHARGE);
        if status != 0 { return gs_temporary::Result { status: status }; }
    }
    s = Spool { charged: true, active: true, seekable: seekable, owner: r.owner,
        identity: gs_spill_format::Identity { nonce: r.nonce, operator_id: operator_id, schema: schema },
        hard_buffer: hard_buffer_bytes, soft_buffer: buffer_bytes };
    let data = allocate(p,b,r.owner,grant,buffer_bytes);
    if data.status != 0 { return fail(s,data.status,data.subcode); }
    s.data_buffer = data.handle;
    if seekable {
        let index = allocate(p,b,r.owner,grant,gs_spill_format::INDEX_BYTES);
        if index.status != 0 { return fail(s,index.status,index.subcode); }
        s.index_buffer = index.handle;
    }
    let data_file = gs_temporary::create_file(b,t,r,q,meter,context,io,Poll);
    if data_file.status != 0 { s.failed = true; return data_file; }
    s.data_file = data_file.file;
    if seekable {
        let index_file = gs_temporary::create_file(b,t,r,q,meter,context,io,Poll);
        if index_file.status != 0 { s.failed = true; return index_file; }
        s.index_file = index_file.file;
    }
    return gs_temporary::Result {};
}
fn write_block(r: gs_temporary::Run&, q: gs_temporary::Quota&, s: Spool&, file: gs_temporary::Handle,
               bytes: const u8[:], offset: u64, meter: gs_work::Meter&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let i = gs_temporary::lookup(r,file);
    if i < 0 || offset != r.files[i].bytes { return fail(s,gs_temporary::MISUSE); }
    let admitted = gs_temporary::charge_file(r,q,file,bytes.len as u64);
    if admitted.status != 0 { return fail(s,admitted.status,admitted.subcode); }
    let written = gs_native::write_all(r.files[i].handle,bytes,offset,io);
    gs_work::count(meter.physical.spill_bytes_written,written.bytes);
    if written.status != 0 {
        r.files[i].poisoned = true; s.failed = true;
        return gs_temporary::native(written.status,written.error);
    }
    return gs_temporary::Result {};
}
fn flush_data<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, r: gs_temporary::Run&, q: gs_temporary::Quota&,
                      s: Spool&, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if s.data_rows == 0 { return gs_temporary::Result {}; }
    let view = gs_slab::view(p,b,s.data_buffer);
    if view.status != 0 { return fail(s,view.status); }
    let buffer = view.bytes;
    let header = gs_spill_format::Header {
        identity: s.identity, ordinal: s.blocks, rows: s.data_rows, payload: s.data_used as u64 };
    var status = gs_spill_format::encode_header(buffer[..96],header);
    if status == 0 { status = gs_spill_format::seal_metered(buffer[..96],buffer[96..96 + s.data_used],meter,context,Poll); }
    if status != 0 { return fail(s,status); }
    let result = write_block(r,q,s,s.data_file,buffer[..96 + s.data_used],s.data_offset,meter,io);
    if result.status != 0 { return result; }
    s.data_offset += (96 + s.data_used) as u64; s.blocks += 1; s.data_used = 0; s.data_rows = 0;
    return gs_temporary::Result {};
}
fn flush_index<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, r: gs_temporary::Run&, q: gs_temporary::Quota&,
                       s: Spool&, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if !s.seekable || s.index_rows == 0 { return gs_temporary::Result {}; }
    let view = gs_slab::view(p,b,s.index_buffer);
    if view.status != 0 { return fail(s,view.status); }
    let buffer = view.bytes;
    let padding = 96 + (s.index_rows * 24) as i64;
    for i in padding..buffer.len {
        if !gs_work::spend(meter,context,1,Poll) { return fail(s,meter.status); }
        buffer[i] = 0;
    }
    let header = gs_spill_format::Header {
        identity: s.identity, kind: gs_spill_format::INDEX, ordinal: s.index_blocks,
        rows: s.index_rows, payload: gs_spill_format::INDEX_PAYLOAD as u64 };
    var status = gs_spill_format::encode_header(buffer[..96],header);
    if status == 0 { status = gs_spill_format::seal_metered(buffer[..96],buffer[96..],meter,context,Poll); }
    if status != 0 { return fail(s,status); }
    let result = write_block(r,q,s,s.index_file,buffer,s.index_blocks * gs_spill_format::INDEX_BYTES as u64,meter,io);
    if result.status != 0 { return result; }
    s.index_blocks += 1; s.index_rows = 0;
    return gs_temporary::Result {};
}
fn append_ready(r: const gs_temporary::Run&, s: const Spool&) -> bool {
    return s.active && !s.failed && !s.sealed && s.rows < 9223372036854775807 && r.nonce == s.identity.nonce;
}
fn append_row<C,Poll,Encode>(b: gs_memory::Broker&, p: gs_slab::Pool&, r: gs_temporary::Run&, q: gs_temporary::Quota&, s: Spool&,
                  bytes: i64, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    let framed = bytes + 4;
    if framed > s.hard_buffer - 96 { return fail(s,gs_temporary::LIMIT); }
    if s.data_rows != 0 && (s.data_rows == SOFT_ROWS || framed > s.soft_buffer - 96 - s.data_used) {
        let flushed = flush_data(b,p,r,q,s,meter,context,io,Poll);
        if flushed.status != 0 { return flushed; }
    }
    let current = gs_slab::view(p,b,s.data_buffer);
    if current.status != 0 { return fail(s,current.status); }
    if framed > current.bytes.len - 96 {
        let grown = grow(b,p,s,96 + framed,false,meter,context,Poll);
        if grown != 0 { return fail(s,grown); }
    }
    let view = gs_slab::view(p,b,s.data_buffer);
    if view.status != 0 { return fail(s,view.status); }
    let buffer = view.bytes;
    let start = 96 + s.data_used;
    gs_page::write_u32(buffer,start,bytes as u32);
    let encoded = Encode(buffer[start + 4..start + framed],meter,context);
    if encoded != 0 { return fail(s,encoded); }
    if s.seekable {
        let index = gs_slab::view(p,b,s.index_buffer);
        if index.status != 0 { return fail(s,index.status); }
        let entry = 96 + (s.index_rows * 24) as i64;
        gs_page::write_u64(index.bytes,entry,s.data_offset); gs_page::write_u64(index.bytes,entry + 8,s.blocks);
        gs_page::write_u32(index.bytes,entry + 16,s.data_used as u32); gs_page::write_u32(index.bytes,entry + 20,bytes as u32);
        s.index_rows += 1;
        if s.index_rows == gs_spill_format::INDEX_ROWS {
            let flushed = flush_index(b,p,r,q,s,meter,context,io,Poll);
            if flushed.status != 0 { return flushed; }
        }
    }
    s.data_used += framed; s.data_rows += 1; s.rows += 1;
    return gs_temporary::Result {};
}
fn append<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, r: gs_temporary::Run&, q: gs_temporary::Quota&, s: Spool&,
                  values: const gs_value::Value[:], meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if !append_ready(r,s) { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    let size = gs_value::row_size_metered(values,meter,context,Poll);
    if size.status != 0 { return fail(s,size.status); }
    fn encode(output: u8[:], work: gs_work::Meter&, ctx: C&) -> i32 {
        return gs_value::encode_validated_row_metered(values,output,work,ctx,Poll);
    }
    return append_row(b,p,r,q,s,size.bytes,meter,context,io,Poll,encode);
}
// Only for bytes produced by the canonical encoder in a live engine-owned
// slab. Bytes read from temporary files still take the typed checking path.
fn append_owned_row<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, r: gs_temporary::Run&, q: gs_temporary::Quota&, s: Spool&,
                  row: const u8[:], meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if !append_ready(r,s) { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    if row.len < 12 || row.len > gs_value::MAX_ROW_BYTES { return fail(s,gs_temporary::MISUSE); }
    fn copy(output: u8[:], work: gs_work::Meter&, ctx: C&) -> i32 {
        var at: i64 = 0;
        while at < row.len {
            let count = min(work.interval,(row.len - at) as u64);
            if !gs_work::spend(work,ctx,count,Poll) { return work.status; }
            let end = at + count as i64;
            output[at..end].move_from(row[at..end]); at = end;
        }
        return 0;
    }
    return append_row(b,p,r,q,s,row.len,meter,context,io,Poll,copy);
}
fn seal<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, r: gs_temporary::Run&, q: gs_temporary::Quota&,
                s: Spool&, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> gs_temporary::Result {
    if !s.active || s.failed { return gs_temporary::Result { status: gs_temporary::MISUSE }; }
    if s.sealed { return gs_temporary::Result {}; }
    let data = flush_data(b,p,r,q,s,meter,context,io,Poll);
    if data.status != 0 { return data; }
    let index = flush_index(b,p,r,q,s,meter,context,io,Poll);
    if index.status != 0 { return index; }
    let view = gs_slab::view(p,b,s.data_buffer);
    if view.status != 0 { return fail(s,view.status); }
    let buffer = view.bytes;
    let header = gs_spill_format::Header { identity: s.identity, kind: gs_spill_format::END, ordinal: s.blocks };
    var status = gs_spill_format::encode_header(buffer[..96],header);
    if status == 0 { status = gs_spill_format::seal_metered(buffer[..96],buffer[96..96],meter,context,Poll); }
    if status != 0 { return fail(s,status); }
    let end = write_block(r,q,s,s.data_file,buffer[..96],s.data_offset,meter,io);
    if end.status != 0 { return end; }
    r.files[s.data_file.index].sealed = true;
    if s.seekable { r.files[s.index_file.index].sealed = true; }
    s.sealed = true; s.cursor = Cursor {};
    return gs_temporary::Result {};
}
// Only checked bytes resident in these slabs may be reused. The row store
// drops the reader state whenever it detaches or releases either slab.
fn discard_read(s: Spool&) {
    s.loaded_offset = UNLOADED; s.loaded_index = UNLOADED; s.cursor = Cursor {};
}
fn rewind(s: Spool&) -> i32 {
    if !s.active || !s.sealed || s.failed { return gs_temporary::MISUSE; }
    discard_read(s); return 0;
}
fn load<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, r: gs_temporary::Run&, s: Spool&,
                offset: u64, ordinal: u64, meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Loaded {
    let i = gs_temporary::lookup(r,s.data_file);
    if i < 0 || offset > r.files[i].bytes || r.files[i].bytes - offset < 96 { return Loaded { status: gs_temporary::CORRUPT }; }
    if s.loaded_offset == offset && s.loaded_ordinal == ordinal {
        return Loaded { header: gs_spill_format::Header { identity: s.identity, ordinal: ordinal,
            rows: s.loaded_rows, payload: s.loaded_payload as u64 } };
    }
    // A failed read may have overwritten bytes from the previous block.
    s.loaded_offset = UNLOADED;
    var info = gs_native::FileInfo {}; var error = gs_native::Error {};
    let identified = gs_native::file_identity(r.files[i].handle,info,error);
    if identified != 0 { return native_loaded(identified,error); }
    if info.size != r.files[i].bytes { return Loaded { status: gs_temporary::CORRUPT }; }
    let initial = gs_slab::view(p,b,s.data_buffer);
    if initial.status != 0 { return Loaded { status: initial.status }; }
    let head = gs_native::read_all(r.files[i].handle,initial.bytes[..96],offset,io);
    gs_work::count(meter.physical.spill_bytes_read,head.bytes);
    if head.status != 0 { return native_loaded(head.status,head.error); }
    if head.bytes != 96 { return Loaded { status: gs_temporary::CORRUPT }; }
    let decoded = gs_spill_format::decode_header(initial.bytes[..96],s.identity,ordinal);
    if decoded.status != 0 { return loaded(decoded); }
    if decoded.header.payload > (s.hard_buffer - 96) as u64 || decoded.header.payload > r.files[i].bytes - offset - 96 ||
       (decoded.header.kind != gs_spill_format::DATA && decoded.header.kind != gs_spill_format::END) {
        return Loaded { status: gs_temporary::CORRUPT };
    }
    let needed = 96 + decoded.header.payload as i64;
    if initial.bytes.len < needed {
        let grown = grow(b,p,s,needed,true,meter,context,Poll);
        if grown != 0 { return Loaded { status: grown }; }
    }
    let view = gs_slab::view(p,b,s.data_buffer);
    if view.status != 0 { return Loaded { status: view.status }; }
    let body = gs_native::read_all(r.files[i].handle,view.bytes[96..needed],offset + 96,io);
    gs_work::count(meter.physical.spill_bytes_read,body.bytes);
    if body.status != 0 { return native_loaded(body.status,body.error); }
    if body.bytes != decoded.header.payload { return Loaded { status: gs_temporary::CORRUPT }; }
    let validated = gs_spill_format::validate_metered(view.bytes[..96],view.bytes[96..needed],s.identity,ordinal,meter,context,Poll);
    if validated.status == 0 && validated.header.kind == gs_spill_format::DATA {
        s.loaded_offset = offset; s.loaded_ordinal = ordinal;
        s.loaded_rows = validated.header.rows; s.loaded_payload = validated.header.payload as i64;
    }
    return loaded(validated);
}
// Returned bytes borrow the slab until the next append/read/seek/close on this
// Spool. Project with gs_value::decode_field_metered and the prepared schema;
// its checked decoder validates scalar domains/UTF8 and never follows pointers.
fn next<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, r: gs_temporary::Run&, s: Spool&,
                meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Row {
    if !s.active || !s.sealed || s.failed || r.nonce != s.identity.nonce || gs_temporary::lookup(r,s.data_file) < 0 { return Row { status: gs_temporary::MISUSE }; }
    if s.cursor.ended { return Row { end: true }; }
    if !gs_work::spend(meter,context,1,Poll) { return Row { status: meter.status }; }
    if s.cursor.remaining == 0 {
        let loaded = load(b,p,r,s,s.cursor.next_offset,s.cursor.next_ordinal,meter,context,io,Poll);
        if loaded.status != 0 { s.failed = true; return Row { status: loaded.status, native_status: loaded.native_status, error: loaded.error }; }
        s.cursor.next_offset += 96 + loaded.header.payload; s.cursor.next_ordinal += 1; s.cursor.row_offset = 0;
        if loaded.header.kind == gs_spill_format::END {
            if s.cursor.returned != s.rows || s.cursor.next_offset != r.files[s.data_file.index].bytes || s.cursor.next_ordinal != s.blocks + 1 {
                s.failed = true; return Row { status: gs_temporary::CORRUPT };
            }
            s.cursor.ended = true; return Row { end: true };
        }
        if s.cursor.next_ordinal > s.blocks || s.cursor.returned > s.rows || loaded.header.rows > s.rows - s.cursor.returned { s.failed = true; return Row { status: gs_temporary::CORRUPT }; }
        s.cursor.remaining = loaded.header.rows;
    }
    let view = gs_slab::view(p,b,s.data_buffer);
    if view.status != 0 { return Row { status: view.status }; }
    let row = gs_spill_format::row_at(view.bytes[96..96 + s.loaded_payload],s.cursor.row_offset);
    if row.status != 0 { s.failed = true; return Row { status: row.status }; }
    s.cursor.row_offset = row.offset + row.length; s.cursor.remaining -= 1; s.cursor.returned += 1;
    return Row { bytes: view.bytes[96 + row.offset..96 + row.offset + row.length] };
}
fn seek<C,Poll>(b: gs_memory::Broker&, p: gs_slab::Pool&, r: gs_temporary::Run&, s: Spool&, row_number: u64,
                meter: gs_work::Meter&, context: C&, io: gs_native::IOBudget&) -> Row {
    if !s.active || !s.sealed || s.failed || !s.seekable || row_number >= s.rows || r.nonce != s.identity.nonce { return Row { status: gs_temporary::MISUSE }; }
    let i = gs_temporary::lookup(r,s.index_file);
    if i < 0 { return Row { status: gs_temporary::MISUSE }; }
    if !gs_work::spend(meter,context,1,Poll) { return Row { status: meter.status }; }
    s.cursor = Cursor {};
    let index = gs_slab::view(p,b,s.index_buffer);
    if index.status != 0 { return Row { status: index.status }; }
    let ordinal = row_number / gs_spill_format::INDEX_ROWS;
    if s.loaded_index != ordinal {
        s.loaded_index = UNLOADED;
        var info = gs_native::FileInfo {}; var error = gs_native::Error {};
        let identified = gs_native::file_identity(r.files[i].handle,info,error);
        if identified != 0 { return native_row(identified,error); }
        let expected_size = s.index_blocks * gs_spill_format::INDEX_BYTES as u64;
        if info.size != r.files[i].bytes || info.size != expected_size { return Row { status: gs_temporary::CORRUPT }; }
        let read = gs_native::read_all(r.files[i].handle,index.bytes,ordinal * gs_spill_format::INDEX_BYTES as u64,io);
        gs_work::count(meter.physical.spill_bytes_read,read.bytes);
        if read.status != 0 { return native_row(read.status,read.error); }
        if read.bytes != gs_spill_format::INDEX_BYTES as u64 { return Row { status: gs_temporary::CORRUPT }; }
        let checked = gs_spill_format::validate_metered(index.bytes[..96],index.bytes[96..],s.identity,ordinal,meter,context,Poll);
        if checked.status != 0 { return Row { status: checked.status }; }
        let expected_rows = min(gs_spill_format::INDEX_ROWS,s.rows - ordinal * gs_spill_format::INDEX_ROWS);
        if checked.header.kind != gs_spill_format::INDEX || checked.header.rows != expected_rows { return Row { status: gs_temporary::CORRUPT }; }
        s.loaded_index = ordinal;
    }
    let entry = gs_spill_format::HEADER + (row_number % gs_spill_format::INDEX_ROWS) as i64 * gs_spill_format::INDEX_ENTRY;
    let offset = gs_page::read_u64(index.bytes,entry);
    let block_ordinal = gs_page::read_u64(index.bytes,entry + 8);
    let row_offset: i64 = gs_page::read_u32(index.bytes,entry + 16);
    let row_length: i64 = gs_page::read_u32(index.bytes,entry + 20);
    if block_ordinal >= s.blocks { return Row { status: gs_temporary::CORRUPT }; }
    let loaded = load(b,p,r,s,offset,block_ordinal,meter,context,io,Poll);
    if loaded.status != 0 { return Row { status: loaded.status, native_status: loaded.native_status, error: loaded.error }; }
    if loaded.header.kind != gs_spill_format::DATA { return Row { status: gs_temporary::CORRUPT }; }
    let view = gs_slab::view(p,b,s.data_buffer);
    if view.status != 0 { return Row { status: view.status }; }
    let payload = view.bytes[96..96 + s.loaded_payload];
    var position: i64 = 0; var preceding: u64 = 0;
    while position < row_offset && preceding < loaded.header.rows {
        if !gs_work::spend(meter,context,1,Poll) { return Row { status: meter.status }; }
        let previous = gs_spill_format::row_at(payload,position);
        if previous.status != 0 { return Row { status: previous.status }; }
        position = previous.offset + previous.length; preceding += 1;
    }
    if position != row_offset || preceding >= loaded.header.rows { return Row { status: gs_temporary::CORRUPT }; }
    let row = gs_spill_format::row_at(payload,position);
    if row.status != 0 || row.length != row_length { return Row { status: gs_temporary::CORRUPT }; }
    s.cursor = Cursor { next_offset: offset + 96 + loaded.header.payload, next_ordinal: block_ordinal + 1,
        row_offset: row.offset + row.length, remaining: loaded.header.rows - preceding - 1, returned: row_number + 1 };
    return Row { bytes: payload[row.offset..row.offset + row.length] };
}
fn close(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, p: gs_slab::Pool&, r: gs_temporary::Run&,
         q: gs_temporary::Quota&, s: Spool&) -> gs_temporary::Result {
    if !s.active { return gs_temporary::Result {}; }
    if gs_temporary::lookup(r,s.data_file) >= 0 {
        let removed = gs_temporary::remove_file(b,t,r,q,s.data_file);
        if removed.status != 0 { return removed; }
    }
    if gs_temporary::lookup(r,s.index_file) >= 0 {
        let removed = gs_temporary::remove_file(b,t,r,q,s.index_file);
        if removed.status != 0 { return removed; }
    }
    if s.data_buffer.pool != 0 {
        let status = gs_slab::release(p,b,s.data_buffer);
        if status != 0 { return gs_temporary::Result { status: status }; }
    }
    if s.index_buffer.pool != 0 {
        let status = gs_slab::release(p,b,s.index_buffer);
        if status != 0 { return gs_temporary::Result { status: status }; }
    }
    if s.growth_buffer.pool != 0 {
        let status = gs_slab::release(p,b,s.growth_buffer);
        if status != 0 { return gs_temporary::Result { status: status }; }
    }
    let released = gs_memory::release_live(b,s.owner,gs_memory::METADATA,METADATA_CHARGE);
    if released != 0 { return gs_temporary::Result { status: released }; }
    s.active = false; return gs_temporary::Result {};
}
