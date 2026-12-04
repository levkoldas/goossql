import goossql from "../../src";
import goossql.bindings;

const TEXT = gs_value::Type { tag: gs_value::TEXT, collation: 1 };
const BLOB = gs_value::Type { tag: gs_value::BLOB };
const DECIMAL = gs_value::Type { tag: gs_value::DECIMAL, precision: 6, scale: 2 };
const BOOLEAN = gs_value::Type { tag: gs_value::BOOLEAN };
const TYPES = [TEXT,BLOB,DECIMAL,BOOLEAN];
fn string(bytes: const u8[:]) -> gs_value::Value { return gs_value::Value { descriptor: TEXT, is_null: false, bytes: bytes }; }
fn same(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; } for i in a.len { if a[i] != b[i] { return false; } } return true;
}
fn verify(pool: gs_bindings::Pool&, broker: gs_memory::Broker&, h: gs_bindings::Handle, expected: const u8[:]) {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    assert(gs_bindings::freeze_metered(pool,broker,h,meter,context,gs_work::uninterrupted) == 0);
    let values = gs_vector_pool::items(pool.contexts[h.index].values);
    assert(values.len == 4 && same(values[0].bytes,expected));
    assert(values[1].is_null && gs_cast::identical(values[1].descriptor,BLOB));
    assert(!values[2].is_null && values[2].integer == 4200 && gs_cast::identical(values[2].descriptor,DECIMAL));
    assert(!values[3].is_null && values[3].integer == 1 && gs_cast::identical(values[3].descriptor,BOOLEAN));
    assert(gs_bindings::clear(pool,broker,h) == gs_memory::BUSY);
    assert(gs_bindings::thaw(pool,broker,h) == 0);
}
fn main() {
    var broker = gs_memory::Broker {}; assert(gs_memory::init(broker,9901,0) == 0);
    let owner = gs_memory::open(broker,gs_memory::Limits {}).handle; var accounting = gs_bindings::Accounting {};
    {
        var pool = gs_bindings::Pool {}; assert(gs_bindings::init(pool,accounting,broker,owner,9902) == 0);
        var meter = gs_work::unlimited(); var context = gs_work::Pure {};
        let made = gs_bindings::create_metered(pool,accounting,broker,owner,TYPES,meter,context,gs_work::uninterrupted);
        assert(made.status == 0); var handle = made.handle; assert(!gs_bindings::ready(pool,broker,handle));
        assert(gs_bindings::freeze_metered(pool,broker,handle,meter,context,gs_work::uninterrupted) == gs_memory::MISUSE);
        {
            var bytes: u8[3] = ['o','l','d']; let value = string(bytes);
            assert(gs_bindings::bind_metered(pool,accounting,broker,handle,1,value,meter,context,gs_work::uninterrupted).status == 0);
            bytes[0] = 'X';
        }
        // A NULL of a different incoming type is assigned the declared type,
        // but still counts as explicitly bound.
        let null_value = gs_value::Value {};
        assert(gs_bindings::bind_metered(pool,accounting,broker,handle,2,null_value,meter,context,gs_work::uninterrupted).status == 0);
        let integer = gs_value::Value { is_null: false, integer: 42 };
        assert(gs_bindings::bind_metered(pool,accounting,broker,handle,3,integer,meter,context,gs_work::uninterrupted).status == 0);
        let boolean = gs_value::Value { descriptor: BOOLEAN, is_null: false, integer: 1 };
        assert(gs_bindings::bind_metered(pool,accounting,broker,handle,4,boolean,meter,context,gs_work::uninterrupted).status == 0);
        assert(gs_bindings::ready(pool,broker,handle)); verify(pool,broker,handle,"old");
        assert(gs_bindings::bind_metered(pool,accounting,broker,handle,0,boolean,meter,context,gs_work::uninterrupted).status == gs_memory::MISUSE);
        assert(gs_bindings::bind_metered(pool,accounting,broker,handle,3,string("42"),meter,context,gs_work::uninterrupted).status == gs_cast::TYPE);
        assert(gs_bindings::bind_metered(pool,accounting,broker,handle,4,integer,meter,context,gs_work::uninterrupted).status == gs_cast::TYPE);
        var invalid_utf8: u8[1] = [255];
        assert(gs_bindings::bind_metered(pool,accounting,broker,handle,1,string(invalid_utf8),meter,context,gs_work::uninterrupted).status != 0);
        verify(pool,broker,handle,"old");
        var replacement: u8[64] = ['z';64];
        var interrupted: i64 = 0; var completed: i64 = 0;
        for boundary in 256 {
            var limited = gs_work::Meter { remaining: boundary as u64, interval: 1 };
            let result = gs_bindings::bind_metered(pool,accounting,broker,handle,1,string(replacement),limited,context,gs_work::uninterrupted);
            assert(result.cleanup_status == 0);
            if result.status == 0 {
                completed += 1; verify(pool,broker,handle,replacement);
                assert(gs_bindings::bind_metered(pool,accounting,broker,handle,1,string("old"),meter,context,gs_work::uninterrupted).status == 0);
            } else {
                assert(result.status == gs_work::LIMIT); interrupted += 1; verify(pool,broker,handle,"old");
            }
            assert(broker.accounts[owner.index].pending_count == 0);
        }
        assert(interrupted > 0 && completed > 0);
        assert(gs_bindings::freeze_metered(pool,broker,handle,meter,context,gs_work::uninterrupted) == 0);
        assert(gs_bindings::bind_metered(pool,accounting,broker,handle,1,string("new"),meter,context,gs_work::uninterrupted).status == gs_memory::BUSY);
        assert(gs_bindings::release(pool,broker,handle) == gs_memory::BUSY && gs_bindings::thaw(pool,broker,handle) == 0);
        assert(gs_bindings::clear(pool,broker,handle) == 0 && !gs_bindings::ready(pool,broker,handle));
        let stale = handle; assert(gs_bindings::release(pool,broker,handle) == 0 && gs_bindings::index(pool,broker,stale) < 0);
        assert(gs_memory::close(broker,owner) == 0);
        let next_owner = gs_memory::open(broker,gs_memory::Limits {}).handle;
        let reused = gs_bindings::create_metered(pool,accounting,broker,next_owner,TYPES,meter,context,gs_work::uninterrupted);
        assert(reused.status == 0 && reused.handle.index == stale.index && reused.handle.generation != stale.generation);
        var next = reused.handle; assert(gs_bindings::release(pool,broker,next) == 0 && gs_memory::close(broker,next_owner) == 0);
        let low_owner = gs_memory::open(broker,gs_memory::Limits { metadata: 1024 }).handle;
        let denied = gs_bindings::create_metered(pool,accounting,broker,low_owner,TYPES,meter,context,gs_work::uninterrupted);
        assert(denied.status == gs_memory::LIMIT && denied.handle.pool == 0 && denied.cleanup_status == 0);
        assert(gs_memory::close(broker,low_owner) == 0 && gs_bindings::retire(pool,accounting,broker) == 0);
    }
    assert(gs_bindings::finish_after_scope(accounting,broker) == 0);
    for account in broker.accounts { assert(gs_memory::live_total(account) == 0 && gs_memory::retained_total(account) == account.metadata_floor); }
    print("owned bindings: copied bytes, typed NULL, assignment, frozen views, atomic interruption, stale handles and scope cleanup passed");
}
