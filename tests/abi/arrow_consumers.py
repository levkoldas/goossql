#!/usr/bin/env python3
"""Two independent consumers of real Goose-converted Arrow C Data exports.

Requires the repository-local pinned tools and build/abi/libarrow_exports.so.
This proves the conversion/ownership boundary, not a complete SQL API.
"""
import ctypes as C
import datetime as dt
from decimal import Decimal
import gc
import math
from pathlib import Path
import sys
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "build/tools/python"))
sys.path.insert(0, str(ROOT / "build/tools/nanoarrow-fixed"))
import pyarrow as pa
import nanoarrow as na
from nanoarrow.c_array import allocate_c_array
from nanoarrow.iterator import iter_py

assert pa.__version__ == "26.0.1"
assert na.__version__ == "0.10.0.dev0"
assert Path(na.__file__).resolve().is_relative_to(ROOT / "build/tools/nanoarrow-fixed")


class Error(C.Structure):
    _fields_ = [("code", C.c_int32), ("platform", C.c_uint32),
                ("cleanup", C.c_uint32), ("reserved", C.c_uint32)]


class Schema(C.Structure):
    _fields_ = [("format", C.c_void_p), ("name", C.c_void_p), ("metadata", C.c_void_p),
                ("flags", C.c_int64), ("n_children", C.c_int64),
                ("children", C.c_void_p), ("dictionary", C.c_void_p),
                ("release", C.c_void_p), ("private_data", C.c_void_p)]


class Array(C.Structure):
    _fields_ = [("length", C.c_int64), ("null_count", C.c_int64), ("offset", C.c_int64),
                ("n_buffers", C.c_int64), ("n_children", C.c_int64),
                ("buffers", C.c_void_p), ("children", C.c_void_p),
                ("dictionary", C.c_void_p), ("release", C.c_void_p), ("private_data", C.c_void_p)]


class Stats(C.Structure):
    _fields_ = [("struct_size", C.c_uint32), ("abi_revision", C.c_uint32),
                ("retained_bytes", C.c_uint64), ("peak_bytes", C.c_uint64),
                ("cap_bytes", C.c_uint64), ("live_schema_nodes", C.c_uint64),
                ("live_array_nodes", C.c_uint64), ("export_count", C.c_uint64),
                ("reserved", C.c_uint64 * 2)]


lib = C.CDLL(str(ROOT / "build/abi/libarrow_exports.so"))
lib.goose_init.argtypes = [C.c_int, C.POINTER(C.c_char_p)]
lib.goose_init.restype = None
lib.goose_exit.argtypes = []
lib.goose_exit.restype = None
lib.gs_native_init.argtypes = [C.POINTER(Error)]
lib.gs_native_init.restype = C.c_int32
lib.gs_native_shutdown.argtypes = [C.POINTER(Error)]
lib.gs_native_shutdown.restype = C.c_int32
lib.gs_arrow_context_required.argtypes = []
lib.gs_arrow_context_required.restype = C.c_uint64
lib.gs_arrow_context_create.argtypes = [C.c_uint64, C.c_uint64, C.c_uint64, C.POINTER(C.c_uint64), C.POINTER(Error)]
lib.gs_arrow_context_create.restype = C.c_int32
lib.gs_arrow_context_destroy.argtypes = [C.POINTER(C.c_uint64), C.POINTER(Error)]
lib.gs_arrow_context_destroy.restype = C.c_int32
lib.gs_arrow_memory_stats.argtypes = [C.c_uint64, C.POINTER(Stats), C.POINTER(Error)]
lib.gs_arrow_memory_stats.restype = C.c_int32
lib.goose_sql_arrow_fixture.argtypes = [C.c_uint64, C.c_uint32, C.POINTER(Schema), C.POINTER(Array), C.POINTER(Error)]
lib.goose_sql_arrow_fixture.restype = C.c_int32

UTC = dt.timezone.utc
EXPECTED = [
    dict(flag=True, integer=-(1 << 63), real=-0.0, amount=Decimal("-9999999999999999.99"),
         text="a\0λ", blob=b"\xff\0", day=dt.date(1, 1, 1), instant=dt.datetime(1, 1, 1, tzinfo=UTC)),
    dict.fromkeys(["flag", "integer", "real", "amount", "text", "blob", "day", "instant"]),
    dict(flag=False, integer=(1 << 63) - 1, real=1.25, amount=Decimal("0.00"),
         text="", blob=b"", day=dt.date(9999, 12, 31), instant=dt.datetime(9999, 12, 31, 23, 59, 59, 999999, UTC)),
    dict(flag=True, integer=-1, real=0.0, amount=Decimal("0.01"),
         text="🙂", blob=b"\xff", day=dt.date(1970, 1, 1), instant=dt.datetime(1970, 1, 1, tzinfo=UTC)),
]
error = Error()


def checked(status, operation):
    assert status == 0, (operation, status, error.code, error.platform, error.cleanup)


def stats(context):
    result = Stats(struct_size=C.sizeof(Stats), abi_revision=2)
    checked(lib.gs_arrow_memory_stats(context, C.byref(result), C.byref(error)), "stats")
    return result


def release(schema, array):
    if array.release:
        C.CFUNCTYPE(None, C.POINTER(Array))(array.release)(C.byref(array))
    if schema.release:
        C.CFUNCTYPE(None, C.POINTER(Schema))(schema.release)(C.byref(schema))


def export(context, variant, schema, array):
    checked(lib.goose_sql_arrow_fixture(context, variant, schema, array, C.byref(error)), "Goose measure/pack/marshal/export")


def consumer(name):
    context = C.c_uint64()
    context_bytes = lib.gs_arrow_context_required()
    checked(lib.gs_arrow_context_create(32 << 20, context_bytes, 32 << 20, C.byref(context), C.byref(error)), "create")
    if name == "nanoarrow":
        owned = allocate_c_array()
        schema_pointer = C.cast(owned.schema._addr(), C.POINTER(Schema))
        array_pointer = C.cast(owned._addr(), C.POINTER(Array))
        assert not schema_pointer.contents.release and not array_pointer.contents.release
    else:
        schema, array = Schema(), Array()
        schema_pointer, array_pointer = C.pointer(schema), C.pointer(array)
    export(context.value, 0, schema_pointer, array_pointer)
    assert stats(context.value).live_array_nodes == 9
    # Reuse the producer's entire Goose frame with different values before any
    # consumer reads the first export. Borrowed data must already have been copied.
    other_schema, other_array = Schema(), Array()
    export(context.value, 1, C.byref(other_schema), C.byref(other_array))
    release(other_schema, other_array)
    assert lib.gs_arrow_context_destroy(C.byref(context), C.byref(error)) == 1007
    if name == "pyarrow":
        owned = pa.RecordBatch._import_from_c(C.addressof(array), C.addressof(schema))
        assert not array.release and not schema.release
        owned.validate(full=True)
        assert owned.schema.types == [pa.bool_(), pa.int64(), pa.float64(), pa.decimal128(18, 2),
                                      pa.string(), pa.binary(), pa.date32(), pa.timestamp("us", "UTC")]
        actual = owned.to_pylist()
        survivor = owned.column(4)
    else:
        actual = list(iter_py(owned))
        survivor = owned.child(4)
    assert actual == EXPECTED, (name, actual)
    assert math.copysign(1.0, actual[0]["real"]) == -1.0
    # A detached consumer child must retain the native export after its parent
    # is dropped; the final real consumer release runs on a foreign thread.
    del owned
    gc.collect()
    assert lib.gs_arrow_context_destroy(C.byref(context), C.byref(error)) == 1007
    holder = [survivor]
    del survivor
    thread = threading.Thread(target=lambda: holder.pop())
    thread.start()
    thread.join()
    gc.collect()
    final = stats(context.value)
    assert final.retained_bytes == context_bytes and final.live_array_nodes == 0 and final.live_schema_nodes == 0, (name, final.retained_bytes)
    assert final.export_count == 2
    checked(lib.gs_arrow_context_destroy(C.byref(context), C.byref(error)), "destroy")
    assert context.value == 0
    print(f"{name}: all eight types, NULL/empty, UTC boundaries, frame reuse and foreign release passed")


argv = (C.c_char_p * 2)(b"arrow-consumers", None)
lib.goose_init(1, argv)
checked(lib.gs_native_init(C.byref(error)), "native init")
consumer("pyarrow")
consumer("nanoarrow")
checked(lib.gs_native_shutdown(C.byref(error)), "native shutdown")
lib.goose_exit()
print(f"independent Arrow consumers: pyarrow {pa.__version__}; nanoarrow {na.__version__}")
