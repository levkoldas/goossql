import goossql from "../../src";
import goossql.tree_page;
import goossql.journal_format;
import goossql.recovery;
import goossql.schema_expression;
import goossql.spill_format;

// Only the harness supplies sizes, layout and identity. No replacement parsers.
const ROW_TYPES = [gs_value::Type { tag: gs_value::BIGINT },
    gs_value::Type { tag: gs_value::TEXT, collation: 1 }, gs_value::Type { tag: gs_value::BOOLEAN },
    gs_value::Type { tag: gs_value::DOUBLE }, gs_value::Type { tag: gs_value::DECIMAL, precision: 18, scale: 2 },
    gs_value::Type { tag: gs_value::DATE }, gs_value::Type { tag: gs_value::TIMESTAMP },
    gs_value::Type { tag: gs_value::BLOB }];

export fn goossql_fuzz_row(bytes: const u8[:]) {
    var meter = gs_work::Meter { remaining: 32768 }; var context = gs_work::Pure {};
    let directory = gs_value::validate_directory_metered(bytes,meter,context,gs_work::uninterrupted);
    if directory.status != 0 { return; }
    for i in directory.fields {
        let field = gs_value::decode_field_metered(bytes,directory,i,ROW_TYPES[i % ROW_TYPES.len],meter,context,gs_work::uninterrupted);
        if field.status != 0 { return; }
    }
}

fn page(bytes: const u8[:]) -> i32 {
    let checked = gs_page::validate_common_page(bytes,2,42);
    if checked.status != 0 { return checked.status; }
    let h = checked.header;
    if h.type_id != gs_page::LEAF && h.type_id != gs_page::INTERNAL { return 0; }
    var meter = gs_work::Meter { remaining: 32768 }; var context = gs_work::Pure {};
    return gs_tree_page::validate_authenticated_metered(bytes,h,gs_page::TREE_TABLE,16,meter,context,gs_work::uninterrupted).status;
}

export fn goossql_fuzz_page(bytes: const u8[:]) {
    let status = page(bytes);
    if bytes.len == gs_page::PAGE_BYTES && status == gs_page::CORRUPT {
        // Keep raw checksum failures covered, then let mutations penetrate the
        // checksum in a separate copy. No repair of the structural fields.
        var repaired: u8[gs_page::PAGE_BYTES] = [0;gs_page::PAGE_BYTES];
        repaired[..].move_from(bytes);
        gs_page::seal_page(repaired);
        page(repaired);
    }
}

export fn goossql_fuzz_journal(bytes: const u8[:]) {
    let uuid: u8[16] = [33;16];
    let result = gs_journal::validate(bytes,uuid);
    if result.status == 0 {
        assert(result.committed == (result.final_bytes != 0));
        assert(!result.committed || bytes.len == result.header.body_bytes as i64 + 8192);
    }
}

// Supply only positioned reads and file metadata: the production recovery
// validator must not reach a write, truncation or publication operation.
struct JournalInput {
    bytes: const u8[:], links: u64 = 1, reads: i64 = 0, fault_at: i64 = 0, cancel: bool = false
}
fn file_info(input: JournalInput&, file: u64, info: gs_native::FileInfo&, error: gs_native::Error&) -> i32 {
    assert(file == 1);
    info = gs_native::FileInfo { link_count: input.links, size: input.bytes.len as u64 };
    return 0;
}
fn read(input: JournalInput&, file: u64, output: u8[:], offset: u64) -> gs_native::TransferResult {
    assert(file == 1 && offset <= input.bytes.len as u64);
    let start = offset as i64;
    assert(output.len > 0 && output.len <= input.bytes.len - start);
    input.reads += 1;
    let interrupted = input.reads == input.fault_at;
    if interrupted && input.cancel { return gs_native::TransferResult { cancelled: true }; }
    let count = output.len - (if interrupted { 1 } else { 0 });
    output[..count].move_from(input.bytes[start..start + count]);
    return gs_native::TransferResult { bytes: count as u64 };
}
export fn goossql_fuzz_recovery(bytes: const u8[:]) {
    let uuid: u8[16] = [33;16];
    let envelope = gs_journal::validate(bytes,uuid);
    var input = JournalInput { bytes: bytes };
    let streamed = gs_recovery::validate(input,1,uuid);
    var expected = envelope.status;
    if expected == 0 {
        let state_offset = (gs_journal::RECORD_BYTES - gs_journal::PAGE_BYTES) as i64 + gs_page::PAGE_BYTES;
        let state = gs_format::decode_state(bytes[state_offset..state_offset + gs_page::PAGE_BYTES],envelope.header.original_bytes);
        if state.status != 0 || state.state.sequence != envelope.header.original_sequence { expected = gs_recovery::CORRUPT; }
    }
    assert(streamed.result.status == expected);
    if expected != 0 {
        assert(streamed.result.phase == gs_recovery::VALIDATION);
        return;
    }
    let actual = streamed.envelope;
    assert(actual.committed == envelope.committed && actual.final_bytes == envelope.final_bytes);
    assert(actual.header.original_bytes == envelope.header.original_bytes &&
        actual.header.original_sequence == envelope.header.original_sequence &&
        actual.header.proposed_sequence == envelope.header.proposed_sequence &&
        actual.header.records == envelope.header.records && actual.header.body_bytes == envelope.header.body_bytes &&
        actual.body_hash == envelope.body_hash);

    // At the last read a short transfer is not an absent marker: stat still
    // reports the complete file. An interrupted full seal is not rollback.
    var short = JournalInput { bytes: bytes, fault_at: input.reads };
    let partial = gs_recovery::validate(short,1,uuid).result;
    assert(partial.status == gs_recovery::CORRUPT && partial.phase == gs_recovery::VALIDATION);
    var cancelled = JournalInput { bytes: bytes, fault_at: 2, cancel: true };
    let stopped = gs_recovery::validate(cancelled,1,uuid).result;
    assert(stopped.status == gs_work::CANCELLED && stopped.phase == gs_recovery::VALIDATION && cancelled.reads == 2);
    var aliased = JournalInput { bytes: bytes, links: 2 };
    let refused = gs_recovery::validate(aliased,1,uuid).result;
    assert(refused.status == gs_recovery::CORRUPT && refused.phase == gs_recovery::VALIDATION && aliased.reads == 0);
}

export fn goossql_fuzz_expression(bytes: const u8[:]) {
    var nodes: gs_schema_expression::Node[gs_schema_expression::MAX_NODES] = [gs_schema_expression::Node {};gs_schema_expression::MAX_NODES];
    var edges: u32[gs_schema_expression::MAX_NODES - 1] = [0;gs_schema_expression::MAX_NODES - 1];
    var meter = gs_work::Meter { remaining: 32768 }; var context = gs_work::Pure {};
    let decoded = gs_schema_expression::decode_metered(bytes,nodes,edges,meter,context,gs_work::uninterrupted);
    if decoded.status == 0 { assert(decoded.edges == decoded.nodes - 1); }
}

export fn goossql_fuzz_spill(bytes: const u8[:]) {
    if bytes.len < gs_spill_format::HEADER { return; }
    let identity = gs_spill_format::Identity { nonce: [33;16], operator_id: 17, schema: 29 };
    let envelope = bytes[..gs_spill_format::HEADER]; let body = bytes[gs_spill_format::HEADER..];
    var meter = gs_work::Meter { remaining: 32768 }; var context = gs_work::Pure {};
    let raw = gs_spill_format::validate_metered(envelope,body,identity,0,meter,context,gs_work::uninterrupted);
    if raw.status != gs_spill_format::CORRUPT { return; }
    let header = gs_spill_format::decode_header(envelope,identity,0);
    if header.status != 0 || header.header.payload != body.len as u64 { return; }
    var repaired: u8[gs_spill_format::HEADER] = [0;gs_spill_format::HEADER]; repaired[..].move_from(envelope);
    if gs_spill_format::seal_metered(repaired,body,meter,context,gs_work::uninterrupted) != 0 { return; }
    gs_spill_format::validate_metered(repaired,body,identity,0,meter,context,gs_work::uninterrupted);
}

fn main() {}
