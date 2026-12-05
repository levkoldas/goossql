#!/usr/bin/env python3
"""Compare current schema and catalog record fixtures against both decoders."""

import ctypes as C
import struct

from foundation import ROOT, Slice, buffer, equal
from validation.decoder import catalog, schema_expression as expression, statistics
from validation.decoder.page import BIGINT, BLOB, CORRUPT, FORMAT_UNSUPPORTED, DecodeError, TypeDescriptor, encode_row
from test_catalog_codec import cases as catalog_cases
from test_schema_expression_codec import cases as expression_cases


def check_cases(cases, decode, production, compare):
    count = 0
    for label, data, expected in cases:
        try:
            decoded = decode(data)
        except DecodeError as error:
            equal(error.status, expected, f"{label}: independent decoder")
        else:
            equal(0, expected, f"{label}: independent decoder")
        storage, view = buffer(data)
        status, observed = production(view)
        equal(status, expected, f"{label}: production decoder")
        if expected == 0:
            compare(decoded, observed, label)
        count += 1
    return count


def optional_statistics_bounds():
    bigint = TypeDescriptor(BIGINT)
    blob = TypeDescriptor(BLOB)
    bound = bigint.encode() + bytes(8) + struct.pack("<Qq", 8, -3)
    malformed = bytearray(bound)
    malformed[9] = 1
    metadata = struct.pack("<8sIIQQQQQII", b"GSSTAT02", 1, 0, 16, 7, 32, 1, 0, 0, 0)

    def payload(minimum, maximum, meta=metadata):
        fields = (minimum, maximum, bytes(4), bytes(4))
        column = (struct.pack("<Q", 1) + bigint.encode() + struct.pack("<QQQ", 0, 1, 1) +
                  b"".join(struct.pack("<I", len(field)) + field for field in fields))
        columns = struct.pack("<II", 1, len(column)) + column
        return encode_row([1, 1, columns, meta], [bigint, bigint, blob, blob])

    for minimum, maximum, wanted in ((b"", bound, (None, -3)), (bound, b"", (-3, None)), (b"", b"", (None, None))):
        decoded = statistics.decode_statistics(payload(minimum, maximum))["columns"][0]
        equal((decoded["minimum"], decoded["maximum"]), wanted, "optional statistics bounds")
    unknown = metadata[:8] + struct.pack("<I", 2) + metadata[12:]
    for data, expected in ((payload(malformed, b""), CORRUPT), (payload(b"", b"", unknown), FORMAT_UNSUPPORTED)):
        try:
            statistics.decode_statistics(data)
        except DecodeError as error:
            equal(error.status, expected, "statistics status")
        else:
            raise AssertionError("statistics accepted malformed metadata or bound")


def main():
    library = C.CDLL(str(ROOT / "build/model/libschema_codec.so"))
    library.goose_init.argtypes = [C.c_int, C.POINTER(C.c_char_p)]
    library.goose_init.restype = None
    library.goose_exit.argtypes = []
    library.goose_exit.restype = None
    catalog_fn = library.goose_sql_model_catalog
    catalog_fn.argtypes = [Slice, C.POINTER(C.c_uint16), C.POINTER(C.c_uint64), Slice]
    catalog_fn.restype = C.c_int32
    expression_fn = library.goose_sql_model_expression
    expression_fn.argtypes = [Slice, Slice, C.POINTER(C.c_int64)]
    expression_fn.restype = C.c_int32

    def production_catalog(view):
        kind, object_id = C.c_uint16(), C.c_uint64()
        spans, output = buffer(bytes(160))
        status = catalog_fn(view, C.byref(kind), C.byref(object_id), output)
        fields = {tag: (offset, length) for tag, offset, length in struct.iter_unpack("<HII", spans) if tag}
        return status, (kind.value, object_id.value, fields)

    def production_expression(view):
        count = C.c_int64()
        descriptor, output = buffer(bytes(8))
        status = expression_fn(view, output, C.byref(count))
        return status, (bytes(descriptor), count.value)

    def compare_catalog(decoded, observed, label):
        equal(observed, (decoded.kind, decoded.object_id, decoded.fields), f"{label}: kind, identity, TLV spans")

    def compare_expression(decoded, observed, label):
        equal(observed, (decoded.result_type.encode(), len(decoded.nodes)), f"{label}: root type and node count")

    library.goose_init(1, (C.c_char_p * 2)(b"schema-format", None))
    try:
        expressions = check_cases(expression_cases(), expression.decode, production_expression, compare_expression)
        records = check_cases(catalog_cases(), catalog.decode, production_catalog, compare_catalog)
    finally:
        library.goose_exit()
    optional_statistics_bounds()
    print(f"Current schema wire: {expressions} expression and {records} catalog cases agree with production; statistics bounds and status checks passed")


if __name__ == "__main__":
    main()
