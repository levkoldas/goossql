import goossql from "../../src";
import goossql.database_format;
import goossql.journal_format;

fn main() {
    let contract = gs_format::Contract { digest: [17;16] };
    let identity = gs_format::Identity { uuid: [33;16] };
    var page: u8[4096] = [0;4096];
    assert(gs_format::encode_identity(page,identity,contract) == 0);
    assert(gs_format::decode_identity(page,contract).status == 0);
    page[112] ^= 1;
    assert(gs_page::seal_page(page) == 0);
    assert(gs_format::decode_identity(page,contract).status == 1014);
    page[112] ^= 1;
    page[4095] = 1;
    assert(gs_page::seal_page(page) == 0);
    assert(gs_format::decode_identity(page,contract).status == 1013);
    let state = gs_format::State { sequence: 7, application_version: 42 };
    assert(gs_format::encode_state(page,state) == 0);
    let decoded = gs_format::decode_state(page,12288);
    assert(decoded.status == 0 && decoded.state.sequence == 7 && decoded.state.application_version == 42);
    assert(gs_format::decode_state(page,12289).status == 1013);
    assert(gs_format::decode_state(page,8192).status == 1013);
    let header = gs_journal::Header { uuid: [33;16], nonce: [77;16], original_sequence: 7, proposed_sequence: 8 };
    var journal: u8[20480] = [0;20480];
    assert(gs_journal::encode_header(journal[..4096],header) == 0);
    assert(gs_journal::encode_record(journal[4096..8208],1,page) == 0);
    let hash = gs_sha256::hash(journal[..12288]);
    assert(gs_journal::encode_seal(journal[12288..16384],header,hash.bytes) == 0);
    let prepared = gs_journal::validate(journal[..16384],identity.uuid);
    assert(prepared.status == 0 && !prepared.committed && prepared.header.records == 1);
    assert(gs_journal::encode_marker(journal[16384..],header,hash.bytes,16384) == 0);
    for prefix in 4097 {
        let result = gs_journal::validate(journal[..16384 + prefix],identity.uuid);
        assert(result.status == 0 && result.committed == (prefix == 4096));
    }
    let committed = gs_journal::validate(journal,identity.uuid);
    assert(committed.status == 0 && committed.committed && committed.final_bytes == 16384);
    journal[16400] ^= 1;
    assert(gs_journal::validate(journal,identity.uuid).status == 0);
    assert(!gs_journal::validate(journal,identity.uuid).committed);
    journal[16400] ^= 1;
    let wrong_identity: u8[16] = [34;16];
    assert(gs_journal::validate(journal,wrong_identity).status == 1013);
    journal[8192] ^= 1;
    assert(gs_journal::validate(journal,identity.uuid).status == 1013);
    journal[8192] ^= 1;
    journal[12290] ^= 1;
    assert(gs_journal::validate(journal,identity.uuid).status == 1013);
    journal[12290] ^= 1;
    let contradictory = gs_journal::Header { uuid: [33;16], nonce: [78;16], original_sequence: 7, proposed_sequence: 8 };
    assert(gs_journal::encode_marker(journal[16384..],contradictory,hash.bytes,16384) == 0);
    assert(gs_journal::validate(journal,identity.uuid).status == 1013);
    assert(gs_journal::body_size(18446744073709551615).status == 1011);
    print("database envelope and sealed journal format scenarios passed");
}
