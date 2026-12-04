import goossql from "../../src";
import goossql.schema_program;

const TEXT = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
const EMPTY: gs_value::Value[0] = [];
fn encode(literal: const u8[:], wire: u8[:]) -> i64 {
    var atoms: u8[512] = [0;512];
    gs_page::write_u64(atoms,0,16); gs_page::write_u64(atoms,8,7); gs_page::write_u16(atoms,16,0);
    let value = gs_value::Value { descriptor: TEXT, is_null: false, bytes: literal };
    let size = gs_schema_expression::default_size(value); assert(size.status == 0 && size.bytes <= atoms.len - 24);
    assert(gs_schema_expression::encode_default(value,atoms[24..24 + size.bytes]) == 0);
    let nodes = [gs_schema_expression::Node { opcode: gs_schema_expression::COLUMN, descriptor: TEXT, atom: 0, atom_length: 24 },
        gs_schema_expression::Node { opcode: gs_schema_expression::LITERAL, descriptor: TEXT, atom: 24, atom_length: size.bytes },
        gs_schema_expression::Node { opcode: gs_schema_expression::COALESCE, descriptor: TEXT, children: 0, child_count: 2 }];
    let edges = [0 as u32,1]; let tree = gs_schema_expression::Tree { nodes: nodes, edges: edges, atoms: atoms[..24 + size.bytes], root_index: 2 };
    let encoded = gs_schema_expression::encode(tree,wire); assert(encoded.status == 0); return encoded.bytes;
}
fn install(p: gs_schema_program::Pool&, a: gs_schema_program::Accounting&, b: gs_memory::Broker&,
    owner: gs_memory::Handle, literal: const u8[:]) -> gs_schema_program::Handle {
    var wire: u8[1024] = [0;1024]; let length = encode(literal,wire);
    let bindings = [gs_schema_compile::Binding { object_id: 16, column_id: 7, descriptor: TEXT }];
    let need = gs_schema_compile::requirements(wire[..length],bindings.len); assert(need.status == 0);
    var lease = gs_host::Lease {}; assert(gs_host::admit(b,owner,gs_memory::METADATA,need.bytes,lease).status == 0);
    var handle = gs_schema_program::Handle {};
    {
        var w = gs_schema_compile::Workspace {}; var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        assert(gs_schema_compile::prepare_metered(wire[..length],bindings,w,ast,plan,b,lease,
            gs_binder::Options { mode: gs_binder::SCHEMA },meter,context,gs_work::uninterrupted).status == 0);
        let installed = gs_schema_program::install_metered(p,a,b,owner,plan,meter,context,gs_work::uninterrupted);
        assert(installed.status == 0 && installed.cleanup_status == 0); handle = installed.handle;
        for &byte in wire[..length] { byte = 0; }
    }
    assert(gs_host::release(b,lease) == 0); return handle;
}
fn check(p: gs_schema_program::Pool&, b: gs_memory::Broker&, h: gs_schema_program::Handle, input: gs_value::Value, expected: const u8[:]) {
    let i = gs_schema_program::index(p,b,h); assert(i >= 0);
    var registers: gs_value::Value[16] = [gs_value::Value {};16]; var defined: bool[16] = [false;16]; var arena: u8[32] = [0;32];
    var json = gs_json::JsonWorkspace {}; let clock = gs_builtin::StatementClock { initialized: true };
    var meter = gs_work::unlimited(); var context = gs_work::Pure {}; let inputs = [input];
    let program = p.contexts[i].program; assert(program.register_types.len <= registers.len);
    let result = gs_expression::execute_metered(program,inputs,EMPTY,registers[..program.register_types.len],defined[..program.register_types.len],
        arena,meter,context,json,clock,gs_work::uninterrupted);
    assert(result.status == 0 && !result.value.is_null && result.value.bytes == expected);
}
struct Script { stop: i64 = 0, calls: i64 = 0 }
fn cancel(script: Script&) -> i32 {
    script.calls += 1; return if script.calls == script.stop { gs_work::CANCELLED } else { 0 };
}
fn failures(p: gs_schema_program::Pool&, a: gs_schema_program::Accounting&, b: gs_memory::Broker&,
    owner: gs_memory::Handle, held: gs_schema_program::Handle) {
    var wire: u8[1024] = [0;1024]; let length = encode("a substantially longer replacement literal used to interrupt copying inside its owned byte region",wire);
    let bindings = [gs_schema_compile::Binding { object_id: 16, column_id: 7, descriptor: TEXT }];
    let need = gs_schema_compile::requirements(wire[..length],bindings.len); assert(need.status == 0);
    var lease = gs_host::Lease {}; assert(gs_host::admit(b,owner,gs_memory::METADATA,need.bytes,lease).status == 0);
    {
        var w = gs_schema_compile::Workspace {}; var ast = gs_parser::Ast {}; var plan = gs_binder::Plan {};
        assert(gs_schema_compile::prepare(wire[..length],bindings,w,ast,plan,b,lease).status == 0);
        let live = gs_memory::runtime_live(b); var saw_cancelled = false; var saw_success = false;
        for stop in 1..256 {
            var meter = gs_work::Meter { remaining: 100000, interval: 1 }; var script = Script { stop: stop };
            var result = gs_schema_program::install_metered(p,a,b,owner,plan,meter,script,cancel);
            assert(result.cleanup_status == 0);
            if result.status == gs_work::CANCELLED { saw_cancelled = true; assert(result.handle.pool == 0); }
            else { assert(result.status == 0); saw_success = true; assert(gs_schema_program::release(p,b,result.handle) == 0); }
            assert(gs_memory::runtime_live(b) == live && b.pending == 0);
            check(p,b,held,gs_value::Value { descriptor: TEXT },"owned schema bytes");
        }
        assert(saw_cancelled && saw_success);
        let limited = gs_memory::open(b,gs_memory::Limits { metadata: 1024 }); assert(limited.status == 0);
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        let denied = gs_schema_program::install_metered(p,a,b,limited.handle,plan,meter,context,gs_work::uninterrupted);
        assert(denied.status == gs_memory::LIMIT && denied.cleanup_status == 0 && denied.handle.pool == 0);
        assert(gs_memory::runtime_live(b) == live && gs_memory::close(b,limited.handle) == 0);
        let retained = b.retained;
        for retry in 32 {
            var work = gs_work::Meter { remaining: 100000, interval: 1 }; var script = Script { stop: 50 };
            let result = gs_schema_program::install_metered(p,a,b,owner,plan,work,script,cancel);
            assert(result.status == gs_work::CANCELLED && result.cleanup_status == 0 && result.handle.pool == 0);
            assert(b.retained == retained && gs_memory::runtime_live(b) == live && b.pending == 0);
            check(p,b,held,gs_value::Value { descriptor: TEXT },"owned schema bytes");
        }
    }
    assert(gs_host::release(b,lease) == 0);
}
fn main() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,9601,0) == 0);
    let metadata = gs_memory::open(b,gs_memory::Limits {}).handle;
    var first = gs_memory::open(b,gs_memory::Limits {}).handle; var second = gs_memory::open(b,gs_memory::Limits {}).handle;
    var accounting = gs_schema_program::Accounting {};
    {
        var pool = gs_schema_program::Pool {}; assert(gs_schema_program::init(pool,accounting,b,metadata,9602) == 0);
        var a = install(pool,accounting,b,first,"owned schema bytes");
        check(pool,b,a,gs_value::Value { descriptor: TEXT },"owned schema bytes");
        var z = install(pool,accounting,b,second,"another independently owned, longer schema literal");
        failures(pool,accounting,b,second,a);
        check(pool,b,a,gs_value::Value { descriptor: TEXT },"owned schema bytes");
        check(pool,b,z,gs_value::Value { descriptor: TEXT },"another independently owned, longer schema literal");
        check(pool,b,a,gs_value::Value { descriptor: TEXT, is_null: false, bytes: "live input" },"live input");
        let stale = a; assert(gs_schema_program::release(pool,b,a) == 0 && gs_memory::close(b,first) == 0);
        a = install(pool,accounting,b,second,"replacement after source owner closes");
        assert(a.index == stale.index && gs_schema_program::index(pool,b,stale) < 0);
        check(pool,b,z,gs_value::Value { descriptor: TEXT },"another independently owned, longer schema literal");
        check(pool,b,a,gs_value::Value { descriptor: TEXT },"replacement after source owner closes");
        assert(gs_schema_program::retire(pool,accounting,b) == gs_memory::BUSY);
        assert(gs_schema_program::release(pool,b,a) == 0 && gs_schema_program::release(pool,b,z) == 0);
        assert(gs_schema_program::retire(pool,accounting,b) == 0);
    }
    assert(gs_schema_program::finish_after_scope(accounting,b) == 0);
    assert(gs_memory::close(b,second) == 0 && gs_memory::close(b,metadata) == 0);
    for account in b.accounts {
        assert(gs_memory::live_total(account) == 0 && account.counters[gs_memory::METADATA].retained == account.metadata_floor);
    }
    print("owned schema programs: source destruction, independent literals, closed-owner reuse, stale handles and teardown passed");
}
