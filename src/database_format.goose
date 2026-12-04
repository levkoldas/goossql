import .page;
import .registry;
namespace gs_format;

const FORMAT_REVISION: u32 = gs_registry::FORMAT_REVISION;
const SQL_REVISION: u32 = gs_registry::SQL_REVISION;
const CATALOG_REVISION: u32 = gs_registry::CATALOG_REVISION;
const KEY_REVISION: u32 = gs_registry::KEY_REVISION;
const CRC32C_ID: u32 = gs_registry::CHECKSUM_REVISION;
struct Contract { digest: u8[16] }
struct Identity { uuid: u8[16] = [0;16] }
struct IdentityResult { status: i32 = 0, identity: Identity = Identity {} }
struct State {
    sequence: u64 = 0,
    catalog_root: u64 = 2,
    free_head: u64 = gs_page::NULL_PAGE,
    page_count: u64 = 3,
    next_object_id: u64 = 16,
    catalog_generation: u64 = 0,
    statistics_generation: u64 = 0,
    application_version: u64 = 0
}
struct StateResult { status: i32 = 0, state: State = State {} }

// Production entry points bind every new file/open to the checked-in registry.
// Explicit-contract codecs below remain useful for deliberate foreign fixtures.
fn production_contract() -> Contract { return Contract { digest: gs_registry::digest() }; }
fn encode_current_identity(output: u8[:], identity: const Identity&) -> i32 {
    let contract = production_contract(); return encode_identity(output,identity,contract);
}
fn decode_current_identity(bytes: const u8[:]) -> IdentityResult {
    let contract = production_contract(); return decode_identity(bytes,contract);
}

fn zero(bytes: const u8[:]) -> bool {
    for byte in bytes { if byte != 0 { return false; } }
    return true;
}
fn encode_identity(output: u8[:], identity: const Identity&, contract: const Contract&) -> i32 {
    if output.len != 4096 { return 1016; }
    for &byte in output { byte = 0; }
    let magic = "GOOSESQL";
    for i in 8 { output[64 + i] = magic[i]; }
    gs_page::write_u32(output,72,FORMAT_REVISION);
    gs_page::write_u32(output,76,4096);
    for i in 16 { output[80 + i] = identity.uuid[i]; output[112 + i] = contract.digest[i]; }
    gs_page::write_u32(output,96,SQL_REVISION);
    gs_page::write_u32(output,100,CATALOG_REVISION);
    gs_page::write_u32(output,104,KEY_REVISION);
    gs_page::write_u32(output,108,CRC32C_ID);
    let header = gs_page::Header { type_id: gs_page::IDENTITY, page_id: 0 };
    return gs_page::encode_common_header(output,header);
}
// Only the immutable fixed envelope is inspected here. A mismatch returns
// before state/catalog/journal interpretation; no function in this module does IO.
fn decode_identity(bytes: const u8[:], contract: const Contract&) -> IdentityResult {
    let header = gs_page::validate_common_page(bytes,0,0);
    if header.status != 0 { return IdentityResult { status: header.status }; }
    if header.header.type_id != gs_page::IDENTITY { return IdentityResult { status: 1013 }; }
    let magic = "GOOSESQL";
    for i in 8 { if bytes[64 + i] != magic[i] { return IdentityResult { status: 1013 }; } }
    if !zero(bytes[128..]) { return IdentityResult { status: 1013 }; }
    if gs_page::read_u32(bytes,72) != FORMAT_REVISION || gs_page::read_u32(bytes,76) != 4096 ||
       gs_page::read_u32(bytes,96) != SQL_REVISION || gs_page::read_u32(bytes,100) != CATALOG_REVISION ||
       gs_page::read_u32(bytes,104) != KEY_REVISION || gs_page::read_u32(bytes,108) != CRC32C_ID {
        return IdentityResult { status: 1014 };
    }
    var identity = Identity {};
    for i in 16 {
        if bytes[112 + i] != contract.digest[i] { return IdentityResult { status: 1014 }; }
        identity.uuid[i] = bytes[80 + i];
    }
    return IdentityResult { identity: identity };
}
fn valid_state(state: const State&) -> bool {
    return state.page_count >= 3 && state.page_count <= 2251799813685247 &&
        state.catalog_root >= 2 && state.catalog_root < state.page_count &&
        (state.free_head == gs_page::NULL_PAGE || (state.free_head >= 2 && state.free_head < state.page_count)) &&
        state.next_object_id >= 16 && state.next_object_id != gs_page::NULL_PAGE;
}
fn encode_state(output: u8[:], state: const State&) -> i32 {
    if output.len != 4096 { return 1016; }
    if !valid_state(state) { return 1013; }
    for &byte in output { byte = 0; }
    gs_page::write_u64(output,64,state.sequence);
    gs_page::write_u64(output,72,state.catalog_root);
    gs_page::write_u64(output,80,state.free_head);
    gs_page::write_u64(output,88,state.page_count);
    gs_page::write_u64(output,96,state.next_object_id);
    gs_page::write_u64(output,104,state.catalog_generation);
    gs_page::write_u64(output,112,state.statistics_generation);
    gs_page::write_u64(output,120,state.application_version);
    gs_page::write_u32(output,128,SQL_REVISION);
    let header = gs_page::Header { type_id: gs_page::STATE, page_id: 1, sequence: state.sequence };
    return gs_page::encode_common_header(output,header);
}
fn decode_state(bytes: const u8[:], database_bytes: u64) -> StateResult {
    if bytes.len != 4096 { return StateResult { status: 1013 }; }
    let sequence = gs_page::read_u64(bytes,64);
    let header = gs_page::validate_common_page(bytes,1,sequence);
    if header.status != 0 { return StateResult { status: header.status }; }
    if header.header.type_id != gs_page::STATE || header.header.sequence != sequence || !zero(bytes[132..]) {
        return StateResult { status: 1013 };
    }
    if gs_page::read_u32(bytes,128) != SQL_REVISION { return StateResult { status: 1014 }; }
    let state = State { sequence,gs_page::read_u64(bytes,72),gs_page::read_u64(bytes,80),
        gs_page::read_u64(bytes,88),gs_page::read_u64(bytes,96),gs_page::read_u64(bytes,104),
        gs_page::read_u64(bytes,112),gs_page::read_u64(bytes,120) };
    if !valid_state(state) || database_bytes != state.page_count * 4096 { return StateResult { status: 1013 }; }
    return StateResult { state: state };
}
