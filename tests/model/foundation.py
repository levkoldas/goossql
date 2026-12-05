#!/usr/bin/env python3
"""Independent foundation validation; not SQL, durability or engine verification.

Run from any directory: python3 tests/model/foundation.py [--seed 0x...].
Prerequisites (run by the main verifier, not by this script):
  make build/abi/libfoundation.so build/model/libcodec.so

The seed is printed before loading libraries, and every failure includes its
case label. ctypes definitions follow build/abi/foundation.h and the test export
root, never production Goose layouts. Foundation kernels, common pages and valid
row/key writers and projected decoders are differential. Malformed reference
cases remain separately identified; this is not full-engine verification.
"""

import argparse
import ctypes as C
from dataclasses import astuple, replace
from fractions import Fraction
import hashlib
import math
from pathlib import Path
import random
import struct
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from validation.decoder import page as p

SEED = 0x4753504732303236


class Slice(C.Structure):
    _pack_ = 1
    _fields_ = [("data", C.POINTER(C.c_uint8)), ("len", C.c_int64)]


def buffer(data):
    storage = (C.c_uint8 * len(data)).from_buffer_copy(data)
    return storage, Slice(storage, len(data))


def equal(actual, expected, case):
    if actual != expected:
        raise AssertionError(f"{case}: expected {expected!r}, got {actual!r}")


def rejects(function, *args, status=p.CORRUPT):
    try:
        function(*args)
    except p.DecodeError as error:
        equal(error.status, status, f"{function.__name__} rejection")
    else:
        raise AssertionError(f"{function.__name__}: accepted malformed encoding")


def decode_status(function, *args):
    try:
        function(*args)
    except p.DecodeError as error:
        return error.status
    return 0


class Native:
    def __init__(self, path, codec=False):
        self.lib = C.CDLL(str(path))
        self.lib.goose_init.argtypes = [C.c_int, C.POINTER(C.c_char_p)]
        self.lib.goose_init.restype = None
        self.lib.goose_exit.argtypes = []
        self.lib.goose_exit.restype = None
        if codec:
            descriptor = [C.c_uint16, C.c_uint8, C.c_uint8, C.c_uint32]
            projected = [C.POINTER(C.c_uint8), C.POINTER(C.c_int64),
                         C.POINTER(C.c_double), Slice, C.POINTER(C.c_int64)]
            functions = {
                "encode_page": ([Slice, C.c_uint16, C.c_uint64, C.c_uint64, C.c_uint64,
                                 C.c_uint32, C.c_uint16, C.c_uint16, C.c_uint16,
                                 C.c_uint16, C.c_uint64, C.c_uint64], C.c_int32),
                "decode_page": ([Slice, C.c_uint64, C.c_uint64], C.c_int32),
                "intervals": ([Slice], C.c_int32),
                "encode_row": ([Slice, Slice, Slice], C.c_int32),
                "encode_key": ([Slice, Slice, Slice], C.c_int32),
                "compare_pair": ([Slice, Slice, Slice, Slice, Slice], C.c_int32),
                "decode_row_field": ([Slice, C.c_int64] + descriptor + projected, C.c_int32),
                "decode_key_term": ([Slice, C.c_int64] + descriptor + [C.c_uint8] +
                                    projected + [C.POINTER(C.c_int64)], C.c_int32),
                "encode_separator": ([Slice, C.c_uint64, Slice], C.c_int32),
                "decode_separator": ([Slice, C.POINTER(C.c_uint64), C.POINTER(C.c_int64)], C.c_int32),
            }
        else:
            functions = {
                "add": ([C.c_int64, C.c_int64, C.POINTER(C.c_int64)], C.c_int32),
                "crc": ([Slice], C.c_uint32),
                "utf8": ([Slice], C.c_int32),
                "sha256": ([Slice, C.POINTER(C.c_uint8 * 32)], C.c_int32),
            }
        for name, (arguments, result) in functions.items():
            function = getattr(self.lib, ("goose_sql_model_" if codec else "goose_sql_probe_") + name)
            function.argtypes, function.restype = arguments, result
            setattr(self, name, function)
        self.argv = (C.c_char_p * 2)(b"foundation-model", None)

    def __enter__(self):
        self.lib.goose_init(1, self.argv)
        return self

    def __exit__(self, *_):
        self.lib.goose_exit()


def model_input(values, descriptors, descending=None):
    metadata, payload = bytearray(), bytearray()
    for i, (value, descriptor) in enumerate(zip(values, descriptors, strict=True)):
        kind = descriptor.type_id
        raw = (value.encode("utf-8") if kind == p.TEXT else value) if value is not None and kind in (p.TEXT, p.BLOB) else b""
        integer = int(value) if value is not None and kind not in (p.DOUBLE, p.TEXT, p.BLOB) else 0
        real = value if value is not None and kind == p.DOUBLE else 0.0
        metadata.extend(struct.pack("<HBBIBB6xqdII", *astuple(descriptor), value is None,
                                    descending[i] if descending is not None else False,
                                    integer, real, len(payload), len(raw)))
        payload.extend(raw)
    return metadata, payload


def encode_model(codec, values, descriptors, descending=None):
    metadata, payload = model_input(values, descriptors, descending)
    terms = [p.KeyTerm(descriptor, descending[i]) for i, descriptor in enumerate(descriptors)] if descending is not None else None
    expected = p.encode_key(values, terms) if terms is not None else p.encode_row(values, descriptors)
    metadata_storage, metadata_view = buffer(metadata)
    payload_storage, payload_view = buffer(payload)
    storage, output = buffer(bytes(len(expected)))
    status = (codec.encode_key if terms is not None else codec.encode_row)(metadata_view, payload_view, output)
    equal(status, 0, "production key/row encode status")
    equal(bytes(storage), expected, "production encoding vs independent bytes")
    return bytes(storage)


def reject_model_encoding(codec, values, descriptors, expected_status, descending=None):
    metadata, payload = model_input(values, descriptors, descending)
    metadata_storage, metadata_view = buffer(metadata)
    payload_storage, payload_view = buffer(payload)
    storage, output = buffer(b"")
    status = (codec.encode_key if descending is not None else codec.encode_row)(metadata_view, payload_view, output)
    equal(status, expected_status, "production invalid scalar/key input")


def decode_model(codec, encoded, descriptor, index, key=False, descending=False):
    storage, view = buffer(encoded)
    scratch, output = buffer(bytes(max(1, len(encoded))))
    is_null, integer, real, length, position = C.c_uint8(), C.c_int64(), C.c_double(), C.c_int64(), C.c_int64()
    arguments = [view, index, *astuple(descriptor)]
    if key:
        arguments.append(descending)
    arguments.extend((C.byref(is_null), C.byref(integer), C.byref(real), output, C.byref(length)))
    if key:
        arguments.append(C.byref(position))
    status = (codec.decode_key_term if key else codec.decode_row_field)(*arguments)
    if status:
        return status, None, position.value
    if not 0 <= length.value <= len(scratch) or is_null.value not in (0, 1):
        raise AssertionError("invalid projected scalar metadata")
    if is_null.value:
        value = None
    elif descriptor.type_id == p.DOUBLE:
        value = real.value
        if value == 0:
            equal(struct.pack("<d", value), bytes(8), "canonical projected DOUBLE zero")
    elif descriptor.type_id in (p.TEXT, p.BLOB):
        value = bytes(scratch[:length.value])
        if descriptor.type_id == p.TEXT:
            value = value.decode("utf-8")
    else:
        value = bool(integer.value) if descriptor.type_id == p.BOOLEAN else integer.value
    return status, value, position.value


def check_model_value(codec, encoded, descriptor, index, expected, key=False, descending=False):
    status, value, position = decode_model(codec, encoded, descriptor, index, key, descending)
    equal(status, 0, "production projected decode status")
    equal(value, expected, "production projected value vs independent value")
    return position


def check_kernels(native, rng):
    vectors = [(b"", 0), (b"123456789", 0xE3069283),
               (bytes(32), 0x8A9136AA), (bytes([255]) * 32, 0x62A8AB43),
               (bytes(range(32)), 0x46DD794E), (bytes(range(31, -1, -1)), 0x113FDB5C)]
    for data, checksum in vectors:
        equal(p.crc32c(data), checksum, "RFC CRC32C vector")
    lengths = [0, 1, 2, 3, 7, 8, 15, 16, 31, 32, 55, 56, 57, 63, 64, 65,
               119, 120, 127, 128, 129, 255, 256, 511, 512, 1023, 1024,
               4031, 4032, 4095, 4096, 4097, 65535]
    messages = [data for data, _ in vectors]
    messages += [bytes(rng.getrandbits(8) for _ in range(length)) for length in lengths]
    messages += [bytes(rng.getrandbits(8) for _ in range(rng.randrange(8193))) for _ in range(128)]
    for i, data in enumerate(messages):
        storage, view = buffer(data)
        equal(native.crc(view), p.crc32c(data), f"CRC case {i}, length {len(data)}")
        digest = (C.c_uint8 * 32)()
        equal(native.sha256(view, C.byref(digest)), 0, f"SHA256 status {i}")
        equal(bytes(digest), hashlib.sha256(data).digest(), f"SHA256 case {i}")

    utf8 = [b"", bytes(range(128)), b"\0", b"\x80", b"\xc0\x80", b"\xc1\xbf",
            b"\xed\xa0\x80", b"\xed\xbf\xbf", b"\xf4\x90\x80\x80",
            b"\xf5\x80\x80\x80", b"\xfe", b"\xff", b"\xe0\x80\x80",
            b"\xf0\x80\x80\x80", b"\xe2\x82", b"\xf0\x9f\xa6",
            b"\xc2A", b"\xe1A\x80", b"\xf1\x80A\x80"]
    scalars = [0, 0x7F, 0x80, 0x7FF, 0x800, 0xD7FF, 0xE000, 0xFFFF, 0x10000, 0x10FFFF]
    for scalar in scalars:
        encoded = chr(scalar).encode("utf-8")
        utf8.append(encoded)
        utf8.extend(encoded[:cut] for cut in range(1, len(encoded)))
    for _ in range(512):
        text = "".join(chr(value) for value in (rng.randrange(0x110000) for _ in range(16))
                       if not 0xD800 <= value <= 0xDFFF)
        utf8.append(text.encode("utf-8"))
        utf8.append(bytes(rng.getrandbits(8) for _ in range(rng.randrange(32))))
    utf8.extend(bytes([byte]) for byte in range(256))
    for i, data in enumerate(utf8):
        try:
            data.decode("utf-8", "strict")
        except UnicodeDecodeError:
            expected = 1004
        else:
            expected = 0
        storage, view = buffer(data)
        equal(native.utf8(view), expected, f"UTF8 case {i}: {data.hex()}")

    integers = [p.BIGINT_MIN, p.BIGINT_MIN + 1, -(1 << 62), -2, -1, 0, 1, 2,
                (1 << 62), p.BIGINT_MAX - 1, p.BIGINT_MAX]
    pairs = [(a, b) for a in integers for b in integers]
    pairs += [(rng.randint(p.BIGINT_MIN, p.BIGINT_MAX), rng.randint(p.BIGINT_MIN, p.BIGINT_MAX))
              for _ in range(4096)]
    for i, (a, b) in enumerate(pairs):
        output = C.c_int64(0x12345678)
        expected = a + b  # Python's unbounded integer, not native checked arithmetic.
        status = 0 if p.BIGINT_MIN <= expected <= p.BIGINT_MAX else 1005
        equal(native.add(a, b, C.byref(output)), status, f"add status {i}: {a},{b}")
        equal(output.value, expected if status == 0 else 0x12345678,
              f"add output {i}: {a},{b}")
    return {"hash_crc_messages": len(messages), "utf8": len(utf8), "add": len(pairs)}


def slotted_fixture(rng, kind, flags, count):
    minimum = 12 if kind == p.INTERNAL else 16 if flags == p.INDEX_TREE else 32
    lengths = [rng.randrange(minimum, minimum + 48) for _ in range(count)]
    upper = 4096 - sum(lengths)
    ranges = []
    position = upper
    for length in lengths:
        ranges.append((position, length))
        position += length
    rng.shuffle(ranges)
    body = bytearray(4032)
    for i, (offset, length) in enumerate(ranges):
        struct.pack_into("<HH", body, 4 * i, offset, length)
        body[offset - 64:offset - 64 + length] = bytes([i % 256]) * length
    header = p.Header(kind, 17, 1 if flags == p.CATALOG_TREE else 16,
                      7, flags, 64 + 4 * count, upper, count,
                      1 if kind == p.INTERNAL else 0,
                      18 if kind == p.INTERNAL else p.NULL_PAGE, p.NULL_PAGE)
    return header, bytes(body)


def check_pages(codec, rng):
    headers = [p.Header(), p.Header(p.IDENTITY, 0), p.Header(p.STATE, 1, sequence=9),
               p.Header(p.OVERFLOW, 8, 16, 9, item_count=4032, auxiliary_one=p.BIGINT_MAX),
               p.Header(p.OVERFLOW, 8, 1, 9, item_count=1, auxiliary_one=p.OBJECT_ID_EXHAUSTED - 1),
               p.Header(p.FREE_TRUNK, 9, sequence=9, item_count=504, auxiliary_zero=10)]
    fixtures = [(header, bytes(4032)) for header in headers]
    for kind in (p.INTERNAL, p.LEAF):
        for flags in (p.TABLE_TREE, p.INDEX_TREE, p.CATALOG_TREE):
            for count in (0, 1, 2, 7, 32):
                fixtures.append(slotted_fixture(rng, kind, flags, count))
    cases = 0
    for index, (header, body) in enumerate(fixtures):
        page = p.encode_common_page(header, body)
        equal(p.decode_common_page(page, header.page_id, header.sequence), header, "header reference")
        storage, view = buffer(bytes(64) + body)
        equal(codec.encode_page(view, *astuple(header)), 0, f"native page encode {index}")
        equal(bytes(storage), page, f"page encode interoperability {index}")
        equal(codec.decode_page(view, header.page_id, header.sequence), 0, "native header acceptance")
        for offset, fmt, values in [
                (4, "<H", (0, 8, 65535)), (6, "<H", (0, 63, 65)),
                (8, "<Q", (0, 1, 2, p.NULL_PAGE)),
                (16, "<Q", (0, 1, 15, 16, p.OBJECT_ID_EXHAUSTED - 1, p.OBJECT_ID_EXHAUSTED, p.NULL_PAGE)),
                (24, "<Q", (0, header.sequence, header.sequence + 1, p.NULL_PAGE)),
                (36, "<I", (0, 1, 2, 3, 4, 0xFFFFFFFF)),
                (40, "<H", (0, 63, 64, 4096, 65535)),
                (42, "<H", (0, 64, 4096, 4097)),
                (44, "<H", (0, 1, 504, 505, 4032, 4033, 65535)),
                (46, "<H", (0, 1, 65535)),
                (48, "<Q", (0, 1, header.page_id, 18, p.NULL_PAGE)),
                (56, "<Q", (0, 1, header.page_id, 15, 16, p.BIGINT_MAX, p.BIGINT_MAX + 1, p.OBJECT_ID_EXHAUSTED, p.NULL_PAGE))]:
            for value in values:
                mutated = bytearray(page)
                struct.pack_into(fmt, mutated, offset, value)
                mutated = p.seal_page(mutated)
                data, candidate = buffer(mutated)
                expected = decode_status(p.decode_common_page, mutated, header.page_id, header.sequence)
                equal(codec.decode_page(candidate, header.page_id, header.sequence), expected,
                      f"header mutation fixture={index} offset={offset} value={value}")
                cases += 1
        for length in (0, 1, 63, 64, 4095):
            storage, view = buffer(page[:length])
            equal(codec.decode_page(view, header.page_id, header.sequence), p.CORRUPT, "truncated page")
            rejects(p.decode_common_page, page[:length], header.page_id, header.sequence)
        for offset in (0, 32, 63, 64, 2048, 4095):
            mutated = bytearray(page)
            mutated[offset] ^= 1
            rejects(p.decode_common_page, mutated, header.page_id, header.sequence)
            storage, view = buffer(mutated)
            equal(codec.decode_page(view, header.page_id, header.sequence), p.CORRUPT, "checksum damage")
        if header.type_id not in (p.INTERNAL, p.LEAF):
            continue
        storage, view = buffer(page)
        equal(codec.intervals(view), 0, "valid native intervals")
        p.decode_slotted_intervals(page)
        if header.item_count:
            for _ in range(64):
                mutated = bytearray(page)
                slot = rng.randrange(header.item_count)
                offset = 64 + slot * 4 + 2 * rng.randrange(2)
                struct.pack_into("<H", mutated, offset, rng.choice([0, 1, 11, 12, 15, 16, 31, 32,
                                                               header.upper, 4095, 4096, 65535]))
                data, candidate = buffer(mutated)
                equal(codec.intervals(candidate), decode_status(p.decode_slotted_intervals, mutated),
                      f"interval mutation {index}:{slot}")
                cases += 1
            if header.item_count > 1:
                overlap = bytearray(page)
                overlap[68:72] = overlap[64:68]
                rejects(p.decode_slotted_intervals, overlap)
                data, candidate = buffer(overlap)
                equal(codec.intervals(candidate), p.CORRUPT, "duplicate interval")
    return {"page_fixtures": len(fixtures), "page_differential_mutations": cases}


def domains():
    return [
        (p.TypeDescriptor(p.BOOLEAN), [False, True]),
        (p.TypeDescriptor(p.BIGINT), [p.BIGINT_MIN, -1, 0, 1, p.BIGINT_MAX]),
        (p.TypeDescriptor(p.DOUBLE), [-sys.float_info.max, -1.0, -math.ulp(0.0),
                                      0.0, math.ulp(0.0), 1.0, sys.float_info.max]),
        (p.TypeDescriptor(p.DECIMAL, 18, 6), [-10**18 + 1, -1, 0, 1, 10**18 - 1]),
        (p.TypeDescriptor(p.TEXT, collation_id=1), ["", "\0", "a", "a\0b", "é", "🦆", "\U0010ffff"]),
        (p.TypeDescriptor(p.BLOB), [b"", b"\0", b"\0\xff", b"a", b"a\0b", b"\xff"]),
        (p.TypeDescriptor(p.DATE), [0, 1, 719162, 3652058]),
        (p.TypeDescriptor(p.TIMESTAMP), [p.TIMESTAMP_MIN, -1, 0, 1, p.TIMESTAMP_MAX]),
    ]


def compare_pair(codec, left, left_types, right, right_types, descending, nulls_first):
    left_meta, left_data = model_input(left, left_types, descending)
    right_meta, right_data = model_input(right, right_types, descending)
    for i, first in enumerate(nulls_first):
        left_meta[i * 40 + 10] = first
    left_words, lm = buffer(left_meta)
    left_payload, lp = buffer(left_data)
    right_words, rm = buffer(right_meta)
    right_payload, rp = buffer(right_data)
    output, result = buffer(bytes(24))
    equal(codec.compare_pair(lm, lp, rm, rp, result), 0, "production typed-pair comparison status")
    return struct.unpack("<iBBBBQQ", output)


def sign(a, b):
    return (a > b) - (a < b)


def logical_value(value, descriptor):
    if descriptor.type_id == p.TEXT:
        return value.encode("utf-8")
    if descriptor.type_id == p.DECIMAL:
        return Fraction(value, 10**descriptor.scale)
    return value


def check_equivalence(codec, rng):
    cases = 0

    def witness(a, ta, b, tb, descending, nulls_first):
        nonnull_equal, grouping_equal, ordered = True, True, 0
        has_a, has_b = None in a, None in b
        for x, tx, y, ty, desc, first in zip(a, ta, b, tb, descending, nulls_first, strict=True):
            if x is None or y is None:
                grouping_equal &= (x is None) == (y is None)
                cmp = 0 if x is y else (-1 if (x is None) == first else 1)
            else:
                cmp = sign(logical_value(x, tx), logical_value(y, ty))
                nonnull_equal &= cmp == 0
                grouping_equal &= cmp == 0
                if desc:
                    cmp = -cmp
            if not ordered:
                ordered = cmp
        nullable = has_a or has_b
        predicate = 0 if not nonnull_equal else 2 if nullable else 1
        unique = nonnull_equal and not nullable
        actual_order, pred, group, uniq, null_mask, h1, h2 = compare_pair(codec, a, ta, b, tb, descending, nulls_first)
        equal((actual_order, pred, group, uniq, null_mask),
              (ordered, predicate, grouping_equal, unique, has_a | (has_b << 1)),
              f"typed comparison a={a} b={b} declared={ta},{tb} descending={descending} nulls_first={nulls_first}")
        if grouping_equal:
            equal(h1, h2, "equal typed rows have the same hash")
        if nulls_first == descending:
            # Canonical key bytes always put NULL high on ASC and low on DESC.
            # Exact cross-scale values use one common declared index descriptor.
            shared = [p.TypeDescriptor(p.DECIMAL, 18, max(tx.scale, ty.scale))
                      if tx.type_id == p.DECIMAL else tx for tx, ty in zip(ta, tb, strict=True)]

            def normalize(values, source):
                return [value * 10**(key.scale - original.scale)
                        if value is not None and key.type_id == p.DECIMAL else value
                        for value, key, original in zip(values, shared, source, strict=True)]

            left = encode_model(codec, normalize(a, ta), shared, descending)
            right = encode_model(codec, normalize(b, tb), shared, descending)
            equal(sign(left, right), ordered, "same-domain encoded order equals typed order")
        nonlocal cases
        cases += 1

    domain = domains()
    domain[2][1].append(-0.0)
    for descriptor, values in domain:
        ty = [descriptor]
        for a in [None, *values]:
            for b in [None, *values]:
                for direction in [False, True]:
                    for first in [False, True]:
                        witness([a], ty, [b], ty, [direction], [first])
    from_type, to_type = [p.TypeDescriptor(p.DECIMAL, 6, 2)], [p.TypeDescriptor(p.DECIMAL, 8, 3)]
    for a, b in ((0, 0), (123, 1230), (-123, -1230), (-123, -1229), (None, None), (5, None)):
        witness([a], from_type, [b], to_type, [False], [False])
        witness([b], to_type, [a], from_type, [True], [True])
    for trial in range(192):
        selected = [rng.choice(domain) for _ in range(rng.randrange(2, 9))]
        descriptors = [descriptor for descriptor, _ in selected]
        directions = [bool(rng.getrandbits(1)) for _ in selected]
        a = [rng.choice([None, *values]) for _, values in selected]
        b = a.copy()
        if trial % 4 != 0:
            at = rng.randrange(len(b))
            b[at] = rng.choice([None, *selected[at][1]])
        witness(a, descriptors, b, descriptors, directions,
                [not direction for direction in directions] if trial % 3 == 0 else directions)
    return {"typed_equivalence_pairs": cases}


def check_reference_codecs(codec, rng):
    descriptors = [descriptor for descriptor, _ in domains()]
    domain_cases = domains()
    for descriptor, values in domain_cases:
        kind = descriptor.type_id
        for _ in range(128):
            if kind == p.BIGINT:
                values.append(rng.randint(p.BIGINT_MIN, p.BIGINT_MAX))
            elif kind == p.DOUBLE:
                value, = struct.unpack("<d", rng.getrandbits(64).to_bytes(8, "little"))
                if math.isfinite(value):
                    values.append(0.0 if value == 0 else value)
            elif kind == p.DECIMAL:
                values.append(rng.randrange(-10**18 + 1, 10**18))
            elif kind == p.DATE:
                values.append(rng.randrange(3652059))
            elif kind == p.TIMESTAMP:
                values.append(rng.randint(p.TIMESTAMP_MIN, p.TIMESTAMP_MAX))
            elif kind == p.BLOB:
                values.append(bytes(rng.getrandbits(8) for _ in range(rng.randrange(32))))
            elif kind == p.TEXT:
                values.append("".join(chr(value) for value in
                                     (rng.randrange(0x110000) for _ in range(rng.randrange(16)))
                                     if not 0xD800 <= value <= 0xDFFF))
        values[:] = sorted(set(values))
    for descriptor in descriptors:
        equal(p.decode_type_descriptor(descriptor.encode()), descriptor, "type descriptor round trip")
    for kind in (0, 9, 65535):
        rejects(p.decode_type_descriptor, struct.pack("<HBBI", kind, 0, 0, 0), status=p.FORMAT_UNSUPPORTED)
    for precision, scale in ((0, 0), (19, 0), (1, 2), (18, 19)):
        rejects(p.decode_type_descriptor, struct.pack("<HBBI", p.DECIMAL, precision, scale, 0))
    for descriptor in descriptors:
        for length in range(8):
            rejects(p.decode_type_descriptor, descriptor.encode()[:length])
        if descriptor.type_id != p.DECIMAL:
            bad = bytearray(descriptor.encode())
            bad[2] = 1
            rejects(p.decode_type_descriptor, bad)
        bad = bytearray(descriptor.encode())
        struct.pack_into("<I", bad, 4, 2)
        rejects(p.decode_type_descriptor, bad, status=p.FORMAT_UNSUPPORTED)

    golden_types = [p.TypeDescriptor(p.BIGINT), p.TypeDescriptor(p.TEXT, collation_id=1), p.TypeDescriptor(p.BLOB)]
    golden_row = bytes.fromhex("030000000800000000000000080000000800000008000000040700000000000000")
    equal(len(golden_row), 33, "PDF row length")
    equal(p.decode_row(golden_row, golden_types), (7, "", None), "PDF row decode")
    equal(p.encode_row([7, "", None], golden_types), golden_row, "PDF row encode")
    equal(encode_model(codec, [7, "", None], golden_types), golden_row, "production PDF row golden")
    for i, (descriptor, value) in enumerate(zip(golden_types, (7, "", None), strict=True)):
        check_model_value(codec, golden_row, descriptor, i, value)
    for cut in range(len(golden_row)):
        rejects(p.decode_row, golden_row[:cut], golden_types)
        equal(decode_model(codec, golden_row[:cut], golden_types[0], 0)[0], p.CORRUPT,
              "production truncated row")
    for offset, fmt, value in [(2, "<H", 1), (4, "<I", 7), (8, "<I", 1),
                               (12, "<I", 9), (20, "<I", 7), (24, "<B", 0x84),
                               (24, "<B", 1)]:
        bad = bytearray(golden_row)
        struct.pack_into(fmt, bad, offset, value)
        rejects(p.decode_row, bad, golden_types)
        equal(decode_model(codec, bad, golden_types[0], 0)[0], p.CORRUPT, "production malformed row directory")
    invalid_scalars = [(p.BOOLEAN, b"\2"), (p.DOUBLE, struct.pack("<d", float("inf"))),
                       (p.DOUBLE, struct.pack("<d", float("nan"))),
                       (p.DATE, struct.pack("<I", 3652059)),
                       (p.TIMESTAMP, struct.pack("<q", p.TIMESTAMP_MIN - 1)),
                       (p.TIMESTAMP, struct.pack("<q", p.TIMESTAMP_MAX + 1)),
                       (p.TEXT, b"\xed\xa0\x80"), (p.DECIMAL, struct.pack("<q", 10**18))]
    for kind, scalar in invalid_scalars:
        descriptor = descriptors[kind - 1]
        rejects(p.decode_scalar, scalar, descriptor)
        malformed_row = p.encode_row([scalar], [p.TypeDescriptor(p.BLOB)])
        equal(decode_model(codec, malformed_row, descriptor, 0)[0], p.CORRUPT,
              "production malformed projected scalar")
    for descriptor in descriptors:
        if descriptor.type_id not in (p.TEXT, p.BLOB):
            rejects(p.decode_scalar, b"", descriptor)
            empty_scalar_row = p.encode_row([b""], [p.TypeDescriptor(p.BLOB)])
            equal(decode_model(codec, empty_scalar_row, descriptor, 0)[0], p.CORRUPT,
                  "production wrong fixed scalar width")
    negative_zero = struct.pack("<d", -0.0)
    normalized = p.decode_scalar(negative_zero, descriptors[p.DOUBLE - 1])
    equal(struct.pack("<d", normalized), bytes(8), "reference scalar zero normalization")
    zero_row = p.encode_row([negative_zero], [p.TypeDescriptor(p.BLOB)])
    check_model_value(codec, zero_row, descriptors[p.DOUBLE - 1], 0, 0.0)
    encode_model(codec, [-0.0], [descriptors[p.DOUBLE - 1]])
    for invalid in (float("inf"), float("nan")):
        reject_model_encoding(codec, [invalid], [descriptors[p.DOUBLE - 1]], 1005)

    row_cases = 0
    for count in (0, 1, 7, 8, 9, 16, 31, 1023, 1024):
        for _ in range(32 if count < 1023 else 1):
            selected = [rng.choice(domain_cases) for _ in range(count)]
            layout = [descriptor for descriptor, _ in selected]
            values = [rng.choice(values + [None]) for _, values in selected]
            encoded = p.encode_row(values, layout)
            equal(p.decode_row(encoded, layout), tuple(values), f"row round trip {row_cases}")
            equal(encode_model(codec, values, layout), encoded, f"production row {row_cases}")
            for i, (descriptor, value) in enumerate(zip(layout, values, strict=True)):
                check_model_value(codec, encoded, descriptor, i, value)
            row_cases += 1

    int_term = [p.KeyTerm(descriptors[p.BIGINT - 1])]
    double_term = [p.KeyTerm(descriptors[p.DOUBLE - 1])]
    text_term = [p.KeyTerm(descriptors[p.TEXT - 1])]
    vectors = [(int_term, p.BIGINT_MIN, "010000000000000000"),
               (int_term, -1, "017fffffffffffffff"), (int_term, 0, "018000000000000000"),
               (int_term, p.BIGINT_MAX, "01ffffffffffffffff"),
               (double_term, -1.0, "01400fffffffffffff"),
               (double_term, 0.0, "018000000000000000"),
               (double_term, 1.0, "01bff0000000000000"),
               (text_term, "a\0b", "016100ff620000"),
               ([p.KeyTerm(text_term[0].descriptor, True)], "a\0b", "fe9eff009dffff"),
               (int_term, None, "02"), ([p.KeyTerm(int_term[0].descriptor, True)], None, "fd")]
    for terms, value, hexadecimal in vectors:
        equal(p.encode_key([value], terms).hex(), hexadecimal, "PDF ordered-key golden")
        equal(p.decode_key(bytes.fromhex(hexadecimal), terms), (value,), "PDF ordered-key decode")
        equal(encode_model(codec, [value], [terms[0].descriptor], [terms[0].descending]).hex(),
              hexadecimal, "production PDF ordered-key golden")
        equal(check_model_value(codec, bytes.fromhex(hexadecimal), terms[0].descriptor, 0,
                                value, key=True, descending=terms[0].descending),
              len(bytes.fromhex(hexadecimal)), "production golden key consumed")
    key_cases = 0
    for descriptor, values in domain_cases:
        for descending in (False, True):
            terms = [p.KeyTerm(descriptor, descending)]
            order = list(reversed(values + [None])) if descending else values + [None]
            encoded = [p.encode_key([value], terms) for value in order]
            equal(sorted(encoded), encoded, f"key ordering type {descriptor.type_id}, desc={descending}")
            for value, key in zip(order, encoded):
                equal(p.decode_key(key, terms), (value,), "all-domain key round trip")
                equal(encode_model(codec, [value], [descriptor], [descending]), key,
                      "production all-domain key bytes")
                equal(check_model_value(codec, key, descriptor, 0, value, key=True, descending=descending),
                      len(key), "production key term consumed")
                for cut in range(len(key)):
                    rejects(p.decode_key, key[:cut], terms)
                    equal(decode_model(codec, key[:cut], descriptor, 0, key=True, descending=descending)[0],
                          p.CORRUPT, "production truncated key term")
                rejects(p.decode_key, key + b"\0", terms)
                key_cases += 1
    for _ in range(512):
        selected = [rng.choice(domain_cases) for _ in range(rng.randrange(1, 9))]
        terms = [p.KeyTerm(descriptor, bool(rng.getrandbits(1))) for descriptor, _ in selected]
        values = tuple(rng.choice(values + [None]) for _, values in selected)
        row_id = rng.choice([1, 2, p.BIGINT_MAX, rng.randrange(1, p.BIGINT_MAX)])
        key = p.encode_key(values, terms, row_id)
        equal(p.decode_key(key, terms, True), (values, row_id), "composite key/suffix round trip")
        prefix = encode_model(codec, values, [term.descriptor for term in terms], [term.descending for term in terms])
        equal(prefix, key[:-8], "production composite prefix vs independent suffix-bearing key")
        position = 0
        for term, value in zip(terms, values, strict=True):
            position = check_model_value(codec, prefix, term.descriptor, position, value,
                                         key=True, descending=term.descending)
        equal(position, len(prefix), "production composite prefix consumed")
        prefix_storage, prefix_view = buffer(prefix)
        full_storage, full_view = buffer(bytes(len(key)))
        equal(codec.encode_separator(prefix_view, row_id, full_view), 0, "production separator encode status")
        equal(bytes(full_storage), key, "production separator suffix vs independent bytes")
        cell_storage, cell_view = buffer(struct.pack("<HHQ", len(key), 0, 3) + key)
        decoded_row, decoded_length = C.c_uint64(), C.c_int64()
        equal(codec.decode_separator(cell_view, C.byref(decoded_row), C.byref(decoded_length)), 0,
              "production internal separator decode status")
        equal((decoded_row.value, decoded_length.value), (row_id, len(prefix)),
              "production separator row-ID and logical-prefix length")
        key_cases += 1
    for malformed in (b"", b"\0", b"\3", b"\1\0\1", b"\1a\0\xfe"):
        rejects(p.decode_key, malformed, text_term)
        equal(decode_model(codec, malformed, text_term[0].descriptor, 0, key=True)[0], p.CORRUPT,
              "production malformed text key")
    # Noncanonical negative-zero key and invalid finite-value/domain encodings.
    rejects(p.decode_key, bytes.fromhex("017fffffffffffffff"), double_term)
    rejects(p.decode_key, bytes.fromhex("01fff0000000000000"), double_term)
    rejects(p.decode_key, b"\1\2", [p.KeyTerm(descriptors[0])])
    for malformed, descriptor in ((bytes.fromhex("017fffffffffffffff"), double_term[0].descriptor),
                                  (bytes.fromhex("01fff0000000000000"), double_term[0].descriptor),
                                  (b"\1\2", descriptors[0])):
        equal(decode_model(codec, malformed, descriptor, 0, key=True)[0], p.CORRUPT,
              "production noncanonical/domain-invalid key")
    rejects(p.decode_key, b"\2" + bytes(8), int_term, True)
    invalid_key = b"\2" + bytes(8)
    cell_storage, cell_view = buffer(struct.pack("<HHQ", len(invalid_key), 0, 3) + invalid_key)
    decoded_row, decoded_length = C.c_uint64(), C.c_int64()
    equal(codec.decode_separator(cell_view, C.byref(decoded_row), C.byref(decoded_length)), p.CORRUPT,
          "production separator rejects zero row ID")
    equal(len(p.encode_key(["x" * 1021], text_term)), 1024, "exact key limit")
    rejects(p.encode_key, ["x" * 1022], text_term)
    equal(p.encode_key([-0.0], double_term), p.encode_key([0.0], double_term), "canonical key zero")
    encode_model(codec, ["x" * 1021], [text_term[0].descriptor], [False])
    reject_model_encoding(codec, ["x" * 1022], [text_term[0].descriptor], 1011, [False])
    encode_model(codec, [-0.0], [double_term[0].descriptor], [False])
    for precision in range(1, 19):
        for scale in (0, precision):
            descriptor = p.TypeDescriptor(p.DECIMAL, precision, scale)
            for value in (-10**precision + 1, 0, 10**precision - 1):
                equal(p.decode_scalar(p.encode_scalar(value, descriptor), descriptor), value, "decimal boundaries")
                encode_model(codec, [value], [descriptor])
            rejects(p.encode_scalar, 10**precision, descriptor)
            rejects(p.encode_scalar, -10**precision, descriptor)
            reject_model_encoding(codec, [10**precision], [descriptor], 1005)
            reject_model_encoding(codec, [-10**precision], [descriptor], 1005)
    return {"production_rows": row_cases, "production_keys": key_cases, "production_key_suffixes": 512}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed", type=lambda value: int(value, 0), default=SEED)
    parser.add_argument("--foundation-library", type=Path, default=ROOT / "build/abi/libfoundation.so")
    parser.add_argument("--codec-library", type=Path, default=ROOT / "build/model/libcodec.so")
    arguments = parser.parse_args()
    print(f"foundation model seed={arguments.seed:#x}", flush=True)
    rng = random.Random(arguments.seed)
    counts = {}
    # Each generated library owns a separate Goose runtime, used serially here.
    with Native(arguments.foundation_library.resolve()) as native:
        counts.update(check_kernels(native, rng))
    with Native(arguments.codec_library.resolve(), codec=True) as codec:
        counts.update(check_pages(codec, rng))
        counts.update(check_reference_codecs(codec, rng))
        counts.update(check_equivalence(codec, rng))
    print("foundation-only validation passed: " + ", ".join(f"{key}={value}" for key, value in counts.items()))
    print("Production row/key/separator byte and value comparisons passed; other malformed reference cases remain separately scoped, not full-engine verification.")


if __name__ == "__main__":
    main()
