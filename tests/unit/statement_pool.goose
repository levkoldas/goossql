import goossql from "../../src";
import goossql.statement_pool;

const TEXT = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
const BLOB = gs_value::Type { tag: gs_value::BLOB };
const DECIMAL = gs_value::Type { tag: gs_value::DECIMAL, precision: 6, scale: 2 };
const BOOLEAN = gs_value::Type { tag: gs_value::BOOLEAN };
const TYPES = [TEXT,BLOB,DECIMAL,BOOLEAN];
fn same(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; } for i in a.len { if a[i] != b[i] { return false; } } return true;
}
fn produce(p: gs_statement_pool::Pool&, a: gs_statement_pool::Accounting&, b: gs_memory::Broker&, h: gs_statement_pool::Handle, text: const u8[:]) {
    var payload: u8[3] = [0,255,1];
    var values = [gs_value::Value { descriptor: TEXT, is_null: false, bytes: text },
        gs_value::Value { descriptor: BLOB, is_null: false, bytes: payload },
        gs_value::Value { descriptor: DECIMAL, is_null: false, integer: 1234 },
        gs_value::Value { descriptor: BOOLEAN }];
    var meter = gs_work::unlimited(); var pure = gs_work::Pure {};
    assert(gs_statement_pool::output_metered(p,a,b,h,TYPES,values,meter,pure,gs_work::uninterrupted) == 0);
    payload[0] = 99;
}
fn verify(view: gs_statement_pool::View, text: const u8[:]) {
    let values = view.values;
    assert(values.len == 4 && same(values[0].bytes,text) && gs_cast::identical(values[0].descriptor,TEXT));
    assert(!values[1].is_null && values[1].bytes.len == 3 && values[1].bytes[0] == 0 && values[1].bytes[1] == 255 && values[1].bytes[2] == 1);
    assert(gs_cast::identical(values[1].descriptor,BLOB));
    assert(!values[2].is_null && values[2].integer == 1234 && gs_cast::identical(values[2].descriptor,DECIMAL));
    assert(values[3].is_null && gs_cast::identical(values[3].descriptor,BOOLEAN));
}
struct Cancellation { calls: i64 = 0, at: i64 = 1 }
fn cancel(c: Cancellation&) -> i32 { c.calls += 1; return if c.calls == c.at { gs_work::CANCELLED } else { 0 }; }
fn interruptions(p: gs_statement_pool::Pool&, a: gs_statement_pool::Accounting&, b: gs_memory::Broker&, h: gs_statement_pool::Handle) {
    var pure = gs_work::Pure {}; var meter = gs_work::unlimited();
    var values = [gs_value::Value { descriptor: TEXT, is_null: false, bytes: "new" },
        gs_value::Value { descriptor: BLOB, is_null: false, bytes: "blob" },
        gs_value::Value { descriptor: DECIMAL, is_null: false, integer: 5678 }, gs_value::Value { descriptor: BOOLEAN }];
    var failed: i64 = 0; var completed: i64 = 0;
    for boundary in 256 {
        assert(gs_statement_pool::reset(p,b,h) == 0);
        var poll = Cancellation { at: boundary + 1 }; var work = gs_work::Meter { remaining: 100000, interval: 1 };
        let status = gs_statement_pool::output_metered(p,a,b,h,TYPES,values,work,poll,cancel);
        if status == 0 { completed += 1; assert(p.contexts[h.index].state == gs_statement_pool::ROW); }
        else {
            failed += 1; assert(status == gs_work::CANCELLED && p.contexts[h.index].state == gs_statement_pool::ERROR);
            assert(p.slots[h.index].values.length == 0 && p.slots[h.index].bytes.length == 0 && !p.contexts[h.index].output_admitted);
            assert(p.contexts[h.index].diagnostic.query.status == gs_work::CANCELLED);
        }
        assert(b.accounts[h.owner.index].pending_count == 0);
    }
    assert(failed > 0 && completed > 0);
    // Work exhaustion follows the same cleanup path, independently of polling.
    assert(gs_statement_pool::reset(p,b,h) == 0);
    var exhausted = gs_work::Meter { remaining: 0 };
    assert(gs_statement_pool::output_metered(p,a,b,h,TYPES,values,exhausted,pure,gs_work::uninterrupted) == gs_work::LIMIT);
    assert(p.slots[h.index].values.length == 0 && p.slots[h.index].bytes.length == 0);
    assert(gs_statement_pool::reset(p,b,h) == 0);
    assert(gs_statement_pool::message_metered(p,a,b,h,"saved",meter,pure,gs_work::uninterrupted).status == 0);
    for boundary in 64 {
        var poll = Cancellation { at: boundary + 1 }; var work = gs_work::Meter { remaining: 100000, interval: 1 };
        let result = gs_statement_pool::message_metered(p,a,b,h,"replacement",work,poll,cancel);
        assert(result.cleanup_status == 0 && p.slots[h.index].staged.slot == -1);
        var copied: u8[11] = [0;11];
        if result.status == 0 {
            assert(gs_statement_pool::copy_message_metered(p,b,h,copied,meter,pure,gs_work::uninterrupted).status == 0 && same(copied,"replacement"));
            assert(gs_statement_pool::message_metered(p,a,b,h,"saved",meter,pure,gs_work::uninterrupted).status == 0);
        } else {
            assert(result.status == gs_work::CANCELLED);
            assert(gs_statement_pool::copy_message_metered(p,b,h,copied[..5],meter,pure,gs_work::uninterrupted).status == 0 && same(copied[..5],"saved"));
        }
        assert(b.accounts[h.owner.index].pending_count == 0);
    }
}
fn partial_init(b: gs_memory::Broker&) {
    let owner = gs_memory::open(b,gs_memory::Limits { metadata: gs_memory::ACCOUNT_CHARGE + gs_memory::RESERVATION_CHARGE + 2 * gs_vector_pool::ROOT_CHARGE }).handle;
    assert(owner.index >= 0); var a = gs_statement_pool::Accounting {};
    {
        var p = gs_statement_pool::Pool {};
        assert(gs_statement_pool::init(p,a,b,owner,9944) == gs_memory::LIMIT && !p.ready);
        assert(gs_statement_pool::retire(p,a,b) == 0);
    }
    assert(gs_statement_pool::finish_after_scope(a,b) == 0 && gs_memory::close(b,owner) == 0);
}
fn main() {
    var b = gs_memory::Broker {}; assert(gs_memory::init(b,9940,0) == 0);
    let owner = gs_memory::open(b,gs_memory::Limits {}).handle;
    let other = gs_memory::open(b,gs_memory::Limits {}).handle;
    let limited = gs_memory::open(b,gs_memory::Limits { query: 0 }).handle;
    partial_init(b);
    var a = gs_statement_pool::Accounting {}; var binding_a = gs_bindings::Accounting {};
    {
        var p = gs_statement_pool::Pool {}; var binding_p = gs_bindings::Pool {};
        assert(gs_statement_pool::init(p,a,b,owner,9941) == 0 && gs_bindings::init(binding_p,binding_a,b,owner,9942) == 0);
        var left = gs_statement_pool::allocate(p,a,b,owner); var right = gs_statement_pool::allocate(p,a,b,other);
        assert(left.status == 0 && right.status == 0 && left.handle.index != right.handle.index);
        assert(gs_statement_pool::retire(p,a,b) == gs_memory::BUSY);
        {
            var text: u8[3] = ['o','l','d']; produce(p,a,b,left.handle,text); text[0] = 'X';
        }
        {
            var row = gs_statement_pool::empty(p); assert(gs_statement_pool::row(p,b,left.handle,row) == 0); verify(row,"old");
            // Retain the borrowed first row while another statement grows and
            // repeatedly replaces its own independent output/message regions.
            var large: u8[8192] = ['r';8192];
            produce(p,a,b,right.handle,large); verify(row,"old");
            assert(gs_statement_pool::reset(p,b,right.handle) == 0); verify(row,"old");
            produce(p,a,b,right.handle,"two"); verify(row,"old");
            var foreign = left.handle; foreign.owner = other;
            assert(gs_statement_pool::row(p,b,foreign,row) == gs_memory::MISUSE); verify(row,"old");
            foreign = left.handle; foreign.pool += 1;
            assert(gs_statement_pool::row(p,b,foreign,row) == gs_memory::MISUSE);
            foreign = left.handle; foreign.generation += 1;
            assert(gs_statement_pool::row(p,b,foreign,row) == gs_memory::MISUSE);
        }
        var meter = gs_work::unlimited(); var pure = gs_work::Pure {}; var encoded: u8[128] = [0;128];
        let size = gs_statement_pool::copy_row_metered(p,b,left.handle,encoded[..0],meter,pure,gs_work::uninterrupted);
        assert(size.status == 0 && size.bytes == 43);
        encoded[0] = 77;
        let short = gs_statement_pool::copy_row_metered(p,b,left.handle,encoded[..size.bytes - 1],meter,pure,gs_work::uninterrupted);
        assert(short.status == gs_memory::MISUSE && short.bytes == size.bytes && encoded[0] == 77);
        assert(gs_statement_pool::copy_row_metered(p,b,left.handle,encoded[..size.bytes + 1],meter,pure,gs_work::uninterrupted).status == gs_memory::MISUSE && encoded[0] == 77);
        assert(gs_statement_pool::copy_row_metered(p,b,left.handle,encoded[..size.bytes],meter,pure,gs_work::uninterrupted).status == 0);
        assert(gs_statement_pool::encoded_output_metered(p,a,b,right.handle,TYPES,encoded[..size.bytes],meter,pure,gs_work::uninterrupted) == 0);
        encoded[0] = 0;
        { var row = gs_statement_pool::empty(p); assert(gs_statement_pool::row(p,b,right.handle,row) == 0); verify(row,"old"); }
        // Exact descriptor equality applies even to NULL; encoded input also
        // rejects field-count mismatch rather than dropping trailing columns.
        var mismatch = [gs_value::Value { descriptor: TEXT }];
        assert(gs_statement_pool::output_metered(p,a,b,right.handle,[BLOB],mismatch,meter,pure,gs_work::uninterrupted) == gs_value::TYPE);
        assert(gs_statement_pool::reset(p,b,right.handle) == 0);
        assert(gs_statement_pool::copy_row_metered(p,b,left.handle,encoded[..size.bytes],meter,pure,gs_work::uninterrupted).status == 0);
        assert(gs_statement_pool::encoded_output_metered(p,a,b,right.handle,TYPES[..3],encoded[..size.bytes],meter,pure,gs_work::uninterrupted) == gs_value::TYPE);
        {
            var text: u8[5] = ['e','r','r','o','r'];
            assert(gs_statement_pool::message_metered(p,a,b,left.handle,text,meter,pure,gs_work::uninterrupted).status == 0); text[0] = 'X';
        }
        var message: u8[6] = [77;6];
        assert(gs_statement_pool::copy_message_metered(p,b,left.handle,message[..0],meter,pure,gs_work::uninterrupted).bytes == 5);
        assert(gs_statement_pool::copy_message_metered(p,b,left.handle,message,meter,pure,gs_work::uninterrupted).status == gs_memory::MISUSE && message[0] == 77);
        assert(gs_statement_pool::copy_message_metered(p,b,left.handle,message[..4],meter,pure,gs_work::uninterrupted).status == gs_memory::MISUSE && message[0] == 77);
        assert(gs_statement_pool::copy_message_metered(p,b,left.handle,message[..5],meter,pure,gs_work::uninterrupted).status == 0 && same(message[..5],"error"));
        {
            let alias = gs_vector_pool::items(p.contexts[left.handle.index].message);
            assert(gs_statement_pool::message_metered(p,a,b,left.handle,alias,meter,pure,gs_work::uninterrupted).status == 0);
        }
        p.contexts[left.handle.index].diagnostic.query = gs_query_execute::Diagnostic { status: 1012, secondary: 1013, native_status: 3, secondary_native_status: 4 };
        p.contexts[left.handle.index].diagnostic.binder = gs_binder::Diagnostic { status: 1004, start: 7, end: 12 };
        var too_long: u8[65537] = [0;65537];
        assert(gs_statement_pool::message_metered(p,a,b,left.handle,too_long,meter,pure,gs_work::uninterrupted).status == gs_memory::LIMIT);
        assert(p.contexts[left.handle.index].diagnostic.query.status == 1012 && p.contexts[left.handle.index].diagnostic.query.secondary == 1013);
        assert(p.contexts[left.handle.index].diagnostic.query.native_status == 3 && p.contexts[left.handle.index].diagnostic.query.secondary_native_status == 4 && p.contexts[left.handle.index].diagnostic.binder.start == 7);
        assert(gs_statement_pool::copy_message_metered(p,b,left.handle,message[..5],meter,pure,gs_work::uninterrupted).status == 0 && same(message[..5],"error"));
        // Real child ownership, not a forged marker: release refuses to erase
        // the binding handle, while reset preserves prepared children.
        var child = gs_bindings::allocate(binding_p,binding_a,b,owner); assert(child.status == 0);
        p.contexts[left.handle.index].bindings = child.handle;
        assert(gs_statement_pool::release(p,b,left.handle) == gs_memory::BUSY);
        assert(gs_statement_pool::reset(p,b,left.handle) == 0 && p.contexts[left.handle.index].bindings.pool != 0);
        assert(gs_bindings::release(binding_p,b,child.handle) == 0); p.contexts[left.handle.index].bindings = child.handle;
        interruptions(p,a,b,left.handle);
        var denied = gs_statement_pool::allocate(p,a,b,limited); assert(denied.status == 0);
        var value = [gs_value::Value { is_null: false, integer: 1 }];
        assert(gs_statement_pool::output_metered(p,a,b,denied.handle,[gs_value::Type {}],value,meter,pure,gs_work::uninterrupted) == gs_memory::LIMIT);
        assert(p.slots[denied.handle.index].values.length == 0 && p.slots[denied.handle.index].bytes.length == 0 && b.accounts[limited.index].pending_count == 0);
        assert(gs_statement_pool::release(p,b,denied.handle) == 0);
        let stale = left.handle;
        assert(gs_statement_pool::release(p,b,left.handle) == 0 && gs_statement_pool::release(p,b,right.handle) == 0);
        assert(gs_statement_pool::index(p,b,stale) < 0);
        var old = stale; assert(gs_statement_pool::release(p,b,old) == gs_memory::MISUSE);
        // Warm both staged-message regions, then sequential reuse must retain
        // exactly the same slot/chunk high water, including across owners.
        for warmup in 3 {
            var made = gs_statement_pool::allocate(p,a,b,owner); assert(made.status == 0);
            produce(p,a,b,made.handle,"old");
            assert(gs_statement_pool::message_metered(p,a,b,made.handle,"error",meter,pure,gs_work::uninterrupted).status == 0);
            assert(gs_statement_pool::message_metered(p,a,b,made.handle,"again",meter,pure,gs_work::uninterrupted).status == 0);
            assert(gs_statement_pool::release(p,b,made.handle) == 0);
        }
        let retained = b.retained; let slots = p.slots.len; let bytes = p.byte_registry.allocations.len;
        let values = p.value_registry.allocations.len; let messages = p.message_registry.allocations.len;
        for attempt in 1000 {
            var made = gs_statement_pool::allocate(p,a,b,if attempt % 2 == 0 { owner } else { other }); assert(made.status == 0);
            assert(made.handle.generation != stale.generation);
            produce(p,a,b,made.handle,"old");
            assert(gs_statement_pool::message_metered(p,a,b,made.handle,"error",meter,pure,gs_work::uninterrupted).status == 0);
            assert(gs_statement_pool::message_metered(p,a,b,made.handle,"again",meter,pure,gs_work::uninterrupted).status == 0);
            assert(gs_statement_pool::release(p,b,made.handle) == 0);
            assert(b.retained == retained && p.slots.len == slots && p.byte_registry.allocations.len == bytes && p.value_registry.allocations.len == values && p.message_registry.allocations.len == messages);
        }
        assert(gs_bindings::retire(binding_p,binding_a,b) == 0 && gs_statement_pool::retire(p,a,b) == 0);
    }
    assert(gs_bindings::finish_after_scope(binding_a,b) == 0 && gs_statement_pool::finish_after_scope(a,b) == 0);
    for account in b.accounts { assert(gs_memory::live_total(account) == 0 && gs_memory::retained_total(account) == account.metadata_floor); }
    assert(gs_memory::close(b,owner) == 0 && gs_memory::close(b,other) == 0 && gs_memory::close(b,limited) == 0);
    print("statement state: detached rows/messages, interleaving, exact copies, cancellation, ownership and bounded reuse");
}
