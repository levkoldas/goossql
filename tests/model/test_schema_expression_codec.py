#!/usr/bin/env python3
"""Current schema-expression byte fixtures and focused wire-decoder tests."""

import math
from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from validation.decoder import schema_expression as codec
from validation.decoder.page import DecodeError, TypeDescriptor

LIMIT, CORRUPT, FORMAT_UNSUPPORTED = 1011, 1013, 1014
BOOL = bytes.fromhex("0100 0000 00000000")
INT = bytes.fromhex("0200 0000 00000000")
DOUBLE = bytes.fromhex("0300 0000 00000000")
TEXT = bytes.fromhex("0500 0000 01000000")
BLOB = bytes.fromhex("0600 0000 00000000")
DATE = bytes.fromhex("0700 0000 00000000")
TIMESTAMP = bytes.fromhex("0800 0000 00000000")
MAX_U64 = (1 << 64) - 1


def decimal(precision, scale):
    return bytes((4, 0, precision, scale, 0, 0, 0, 0))


def default(descriptor, payload=b"", *, null=False):
    return struct.pack("<8sB7xQ", descriptor, null, len(payload)) + payload


def node(opcode, descriptor, children=(), atom=b""):
    item = (struct.pack("<H2x8sH2xI", opcode, descriptor, len(children), len(atom)) +
            struct.pack(f"<{len(children)}I", *children) + atom)
    return struct.pack("<I", len(item)) + item


def tree(*nodes):
    return struct.pack("<II", len(nodes), len(nodes) - 1) + b"".join(nodes)


def leaf(descriptor, payload=None):
    return node(1, descriptor, atom=default(descriptor, payload or b"", null=payload is None))


def column(scope, object_id=16, column_id=1):
    return struct.pack("<QQH6x", object_id, column_id, scope)


def builtin(function, immediate=0):
    return struct.pack("<H2xIq", function, 1, immediate)


def apply(opcode, result, arguments, atom=b""):
    return tree(*(leaf(argument) for argument in arguments),
                node(opcode, result, range(len(arguments)), atom))


def operator(result, arguments, operator_id):
    return apply(3 + len(arguments), result, arguments, struct.pack("<H", operator_id))


def call(result, arguments, function, immediate=0):
    return apply(9, result, arguments, builtin(function, immediate))


def replace(data, offset, fmt, value):
    if offset < 0:
        offset += len(data)
    packed = struct.pack(fmt, value)
    return data[:offset] + packed + data[offset + len(packed):]


def chain(depth):
    first = leaf(INT, struct.pack("<q", 7))
    return tree(first, *(node(4, INT, (i,), b"\x0a\x00") for i in range(depth - 1)))


def cases():
    """Yield (label, independent wire bytes, expected status) for native differential checks."""
    scalar = tree(leaf(INT, struct.pack("<q", -7)))
    yield "literal", scalar, 0
    for scope in (0, 1, 2):
        yield f"column-scope-{scope}", tree(node(2, INT, atom=column(scope))), 0
    yield "column-high-identities", tree(node(2, TEXT, atom=column(2, MAX_U64 - 2, MAX_U64 - 1))), 0
    yield "cast", apply(3, TEXT, (INT,), TEXT), 0
    yield "cast-validation-not-evaluation", apply(3, DATE, (BLOB,), DATE), 0

    for operator_id in (5, 6, 7, 8, 9):
        for tag, descriptor in (("bigint", INT), ("double", DOUBLE)):
            yield f"arithmetic-{operator_id}-{tag}", operator(descriptor, (descriptor, descriptor), operator_id), 0
    left, right = decimal(8, 2), decimal(6, 4)
    for operator_id, result in ((5, decimal(11, 4)), (6, decimal(11, 4)), (7, decimal(14, 6))):
        yield f"decimal-arithmetic-{operator_id}", operator(result, (left, right), operator_id), 0
    yield "decimal-precision-cap", operator(decimal(18, 6), (decimal(15, 2), right), 7), 0
    yield "negate", operator(left, (left,), 10), 0
    for operator_id in (11, 12, 13, 14, 15, 16, 18):
        yield f"decimal-comparison-{operator_id}", operator(BOOL, (left, right), operator_id), 0
    yield "is-null", operator(BOOL, (TEXT,), 17), 0
    yield "not", operator(BOOL, (BOOL,), 19), 0
    yield "and", operator(BOOL, (BOOL, BOOL), 20), 0
    yield "or", operator(BOOL, (BOOL, BOOL), 21), 0

    branch = tree(leaf(INT, struct.pack("<q", 40)), leaf(BOOL, b"\x01"),
                  leaf(INT, struct.pack("<q", -5)), leaf(BOOL, b"\x00"),
                  leaf(INT, struct.pack("<q", 80)), node(6, INT, (1, 2, 3, 4, 0)))
    yield "case-wire-order", branch, 0
    yield "coalesce", apply(7, left, (left, left, left)), 0
    yield "nullif", apply(8, TIMESTAMP, (TIMESTAMP, TIMESTAMP)), 0

    for label, function, result, arguments, immediate in (
        ("abs", 1, left, (left,), 0),
        ("sign", 2, INT, (DOUBLE,), 0),
        ("round", 3, decimal(18, 0), (left,), 0),
        ("decimal-div", 4, decimal(18, 18), (left, right), 18),
        ("length-text", 5, INT, (TEXT,), 0),
        ("length-blob", 5, INT, (BLOB,), 0),
        ("octet-length-text", 6, INT, (TEXT,), 0),
        ("octet-length-blob", 6, INT, (BLOB,), 0),
        ("substring-text-two", 7, TEXT, (TEXT, INT), 0),
        ("substring-text-three", 7, TEXT, (TEXT, INT, INT), 0),
        ("substring-blob-two", 7, BLOB, (BLOB, INT), 0),
        ("substring-blob-three", 7, BLOB, (BLOB, INT, INT), 0),
        ("position-text", 8, INT, (TEXT, TEXT), 0),
        ("position-blob", 8, INT, (BLOB, BLOB), 0),
        ("lower", 9, TEXT, (TEXT,), 0),
        ("upper", 10, TEXT, (TEXT,), 0),
        ("trim", 11, TEXT, (TEXT,), 0),
        ("replace", 12, TEXT, (TEXT, TEXT, TEXT), 0),
        ("concat", 13, TEXT, (TEXT, TEXT), 0),
        ("hex", 14, TEXT, (BLOB,), 0),
        ("unhex", 15, BLOB, (TEXT,), 0),
        ("date-add", 16, DATE, (DATE, INT), 0),
        ("date-diff", 17, INT, (DATE, DATE), 0),
        ("timestamp-add", 18, TIMESTAMP, (TIMESTAMP, INT), 0),
        ("timestamp-diff", 19, INT, (TIMESTAMP, TIMESTAMP), 0),
        ("extract-date", 20, INT, (DATE,), 3),
        ("extract-timestamp", 20, INT, (TIMESTAMP,), 7),
        ("like", 22, BOOL, (TEXT, TEXT), 0),
        ("like-escape", 22, BOOL, (TEXT, TEXT, TEXT), 1),
        ("json-valid", 24, BOOL, (TEXT,), 0),
        ("json-exists", 25, BOOL, (TEXT, TEXT), 0),
        ("json-type", 26, TEXT, (TEXT, TEXT), 0),
        ("json-query", 27, TEXT, (TEXT, TEXT), 0),
        ("json-value-text", 28, TEXT, (TEXT, TEXT), 0),
        ("json-value-bigint", 29, INT, (TEXT, TEXT), 0),
        ("json-value-decimal", 30, decimal(9, 2), (TEXT, TEXT), 0),
        ("json-value-double", 31, DOUBLE, (TEXT, TEXT), 0),
        ("json-value-boolean", 32, BOOL, (TEXT, TEXT), 0),
    ):
        yield label, call(result, arguments, function, immediate), 0

    yield "max-depth", chain(256), 0
    yield "over-depth", chain(257), LIMIT
    leaf_int = leaf(INT)
    yield "max-nodes", tree(*([leaf_int] * 4095), node(7, INT, range(4095))), 0
    yield "over-nodes", tree(*([leaf_int] * 4096), node(7, INT, range(4096))), CORRUPT

    yield "zero-nodes", bytes(8), CORRUPT
    yield "root-not-last", replace(branch, 4, "<I", 1), CORRUPT
    yield "trailing-bytes", scalar + b"\x00", CORRUPT
    for offset in (0, 7, 8, 9, 31, 32, len(scalar) - 1):
        yield f"truncated-{offset}", scalar[:offset], CORRUPT
    yield "item-length-below-header", replace(scalar, 8, "<I", 19), CORRUPT
    yield "item-length-past-end", replace(scalar, 8, "<I", 0xFFFFFFFF), CORRUPT
    yield "atom-length-mismatch", replace(scalar, 28, "<I", 33), CORRUPT
    yield "child-count-mismatch", replace(scalar, 24, "<H", 1), CORRUPT
    yield "node-flags", replace(scalar, 14, "<H", 1), FORMAT_UNSUPPORTED
    yield "node-reserved", replace(scalar, 26, "<H", 0x100), FORMAT_UNSUPPORTED
    yield "foreign-opcode", replace(scalar, 12, "<H", 10), FORMAT_UNSUPPORTED
    yield "foreign-type", replace(scalar, 16, "<H", 9), FORMAT_UNSUPPORTED
    yield "foreign-type-metadata", replace(scalar, 18, "B", 1), FORMAT_UNSUPPORTED
    yield "foreign-collation", replace(scalar, 20, "<I", 1), FORMAT_UNSUPPORTED
    yield "foreign-decimal-metadata", tree(leaf(decimal(4, 5))), FORMAT_UNSUPPORTED

    binding = tree(node(2, INT, atom=column(2)))
    yield "foreign-scope", replace(binding, 48, "<H", 3), FORMAT_UNSUPPORTED
    yield "column-reserved", replace(binding, 55, "B", 1), FORMAT_UNSUPPORTED
    yield "column-width", tree(node(2, INT, atom=column(2)[:-1])), CORRUPT
    for label, obj, col in (("object-system", 15, 1), ("object-null", MAX_U64, 1),
                            ("column-zero", 16, 0), ("column-null", 16, MAX_U64)):
        yield label, tree(node(2, INT, atom=column(0, obj, col))), CORRUPT
    abs_wire = call(INT, (INT,), 1)

    for label, wire, status in (
        ("literal-type-mismatch", replace(scalar, 32, "<H", 3), CORRUPT),
        ("literal-invalid-type", replace(scalar, 32, "<H", 9), FORMAT_UNSUPPORTED),
        ("literal-invalid-null-flag", replace(scalar, 40, "B", 2), CORRUPT),
        ("literal-null-with-payload", replace(scalar, 40, "B", 1), CORRUPT),
        ("literal-reserved", replace(scalar, 47, "B", 1), CORRUPT),
        ("literal-overflow-length", replace(scalar, 48, "<Q", MAX_U64), CORRUPT),
        ("literal-short-header", tree(node(1, INT, atom=default(INT, null=True)[:-1])), CORRUPT),
        ("literal-short-scalar", tree(leaf(INT, bytes(7))), CORRUPT),
        ("literal-boolean-domain", tree(leaf(BOOL, b"\x02")), CORRUPT),
        ("literal-decimal-domain", tree(leaf(decimal(2, 1), struct.pack("<q", 100))), CORRUPT),
        ("literal-date-domain", tree(leaf(DATE, struct.pack("<I", 3652059))), CORRUPT),
        ("literal-timestamp-domain", tree(leaf(TIMESTAMP, struct.pack("<q", 253402300800000000))), CORRUPT),
        ("literal-nonfinite", tree(leaf(DOUBLE, struct.pack("<d", float("inf")))), CORRUPT),
        ("literal-utf8", tree(leaf(TEXT, b"\xed\xa0\x80")), CORRUPT),
        ("literal-with-child", apply(1, INT, (INT,), default(INT, null=True)), CORRUPT),
        ("last-object-last-column", tree(node(2, INT, atom=column(0, MAX_U64 - 2, MAX_U64 - 1))), 0),
        ("exhausted-object-not-column", tree(node(2, INT, atom=column(0, MAX_U64 - 1, 1))), CORRUPT),
        ("cast-short-atom", apply(3, TEXT, (INT,), TEXT[:-1]), CORRUPT),
        ("cast-long-atom", apply(3, TEXT, (INT,), TEXT + b"\x00"), CORRUPT),
        ("cast-no-child", tree(node(3, TEXT, atom=TEXT)), CORRUPT),
        ("cast-wrong-target", apply(3, TEXT, (INT,), BLOB), CORRUPT),
        ("cast-foreign-target", apply(3, TEXT, (INT,), bytes(8)), FORMAT_UNSUPPORTED),
        ("foreign-unary-operator", operator(INT, (INT,), 5), FORMAT_UNSUPPORTED),
        ("foreign-binary-operator", operator(INT, (INT, INT), 10), FORMAT_UNSUPPORTED),
        ("operator-width", apply(4, INT, (INT,), b"\x0a"), CORRUPT),
        ("operator-arity", apply(4, INT, (INT, INT), b"\x0a\x00"), CORRUPT),
        ("negate-text", operator(TEXT, (TEXT,), 10), CORRUPT),
        ("not-int", operator(BOOL, (INT,), 19), CORRUPT),
        ("is-null-result", operator(INT, (INT,), 17), CORRUPT),
        ("arithmetic-mixed", operator(DOUBLE, (INT, DOUBLE), 5), CORRUPT),
        ("decimal-sum-descriptor", operator(decimal(12, 4), (left, right), 5), CORRUPT),
        ("decimal-scale-overflow", operator(decimal(18, 18), (decimal(10, 10), decimal(9, 9)), 7), CORRUPT),
        ("decimal-divide-operator", operator(left, (left, left), 8), CORRUPT),
        ("decimal-remainder-operator", operator(left, (left, left), 9), CORRUPT),
        ("comparison-mixed", operator(BOOL, (INT, DOUBLE), 11), CORRUPT),
        ("comparison-result", operator(INT, (TEXT, TEXT), 18), CORRUPT),
        ("and-mixed", operator(BOOL, (BOOL, INT), 20), CORRUPT),
        ("case-pair-order", replace(replace(branch, -20, "<I", 2), -16, "<I", 1), CORRUPT),
        ("case-even-arity", apply(6, INT, (BOOL, INT, BOOL, INT)), CORRUPT),
        ("case-else-type", apply(6, INT, (BOOL, INT, BOOL)), CORRUPT),
        ("case-atom", apply(6, INT, (BOOL, INT, INT), b"\x00"), CORRUPT),
        ("coalesce-mixed-decimals", apply(7, left, (left, right)), CORRUPT),
        ("coalesce-arity", apply(7, left, (left,)), CORRUPT),
        ("nullif-mixed-decimals", apply(8, left, (left, right)), CORRUPT),
        ("nullif-arity", apply(8, left, (left, left, left)), CORRUPT),
        ("child-self", replace(chain(2), -6, "<I", 1), CORRUPT),
        ("child-forward", tree(node(4, INT, (1,), b"\x0a\x00"), leaf_int), CORRUPT),
        ("child-alias", replace(branch, -4, "<I", 2), CORRUPT),
        ("child-cross-parent-alias", tree(leaf_int, node(4, INT, (0,), b"\x0a\x00"),
                                          node(5, INT, (1, 0), b"\x05\x00")), CORRUPT),
        ("unreachable-node", tree(leaf_int, leaf_int), CORRUPT),
        ("builtin-short-atom", apply(9, INT, (INT,), builtin(1)[:-1]), CORRUPT),
        ("builtin-long-atom", apply(9, INT, (INT,), builtin(1) + b"\x00"), CORRUPT),
        ("builtin-reserved", replace(abs_wire, -14, "<H", 1), FORMAT_UNSUPPORTED),
        ("builtin-old-revision", replace(abs_wire, -12, "<I", 0), FORMAT_UNSUPPORTED),
        ("builtin-new-revision", replace(abs_wire, -12, "<I", 2), FORMAT_UNSUPPORTED),
        ("builtin-clock", call(TIMESTAMP, (), 21), FORMAT_UNSUPPORTED),
        ("builtin-gap", call(INT, (INT,), 23), FORMAT_UNSUPPORTED),
        ("builtin-host-id", call(INT, (INT,), 33), FORMAT_UNSUPPORTED),
        ("builtin-arity", call(TEXT, (TEXT, TEXT), 12), CORRUPT),
        ("builtin-over-three-children", call(TEXT, (TEXT, TEXT, TEXT, TEXT), 12), CORRUPT),
        ("abs-descriptor", call(right, (left,), 1), CORRUPT),
        ("round-negative-scale", call(decimal(18, 0), (left,), 3, -1), CORRUPT),
        ("round-too-large-scale", call(decimal(18, 18), (left,), 3, 19), CORRUPT),
        ("decimal-div-scale-mismatch", call(decimal(18, 18), (left, right), 4, 17), CORRUPT),
        ("substring-index-type", call(BLOB, (BLOB, INT, DOUBLE), 7), CORRUPT),
        ("position-mixed", call(INT, (TEXT, BLOB), 8), CORRUPT),
        ("nonzero-implicit-immediate", call(TEXT, (TEXT,), 11, 1), CORRUPT),
        ("date-add-argument-order", call(DATE, (INT, DATE), 16), CORRUPT),
        ("extract-date-time-field", call(INT, (DATE,), 20, 4), CORRUPT),
        ("extract-timestamp-field", call(INT, (TIMESTAMP,), 20, 8), CORRUPT),
        ("like-invalid-immediate", call(BOOL, (TEXT, TEXT), 22, -1), CORRUPT),
        ("like-missing-escape", call(BOOL, (TEXT, TEXT), 22, 1), CORRUPT),
        ("json-decimal-immediate", call(left, (TEXT, TEXT), 30, 2), CORRUPT),
        ("json-decimal-result", call(INT, (TEXT, TEXT), 30), CORRUPT),
        ("json-pointer-type", call(DOUBLE, (TEXT, BLOB), 31), CORRUPT),
    ):
        yield label, wire, status


def blob_tree(first_length, second_length):
    # Two literal BLOBs, followed by COALESCE. Preallocate zero-filled BLOB
    # payloads so the exact byte-boundary checks need no extra giant fixtures.
    root = node(7, BLOB, (0, 1))
    wire = bytearray(8 + 2 * 48 + first_length + second_length + len(root))
    struct.pack_into("<II", wire, 0, 3, 2)
    offset = 8
    for length in (first_length, second_length):
        struct.pack_into("<IH2x8sH2xI8s8xQ", wire, offset, 44 + length, 1, BLOB, 0,
                         24 + length, BLOB, length)
        offset += 48 + length
    wire[offset:] = root
    return wire


class SchemaExpressionCodec(unittest.TestCase):
    def assert_rejected(self, status, function, *arguments):
        with self.assertRaises(DecodeError) as caught:
            function(*arguments)
        self.assertEqual(caught.exception.status, status)

    def test_wire_corpus(self):
        for label, wire, status in cases():
            with self.subTest(case=label):
                if status:
                    self.assert_rejected(status, codec.decode, wire)
                else:
                    count, root = struct.unpack_from("<II", wire)
                    decoded = codec.decode(wire)
                    self.assertEqual((len(decoded.nodes), decoded.root_index), (count, root))

    def test_owned_result_and_ordered_bindings(self):
        source = bytearray(tree(node(2, INT, atom=column(1, 81, 7)),
                                node(2, INT, atom=column(2, 81, 7)),
                                leaf(INT, struct.pack("<q", -723)),
                                node(5, INT, (1, 0), b"\x06\x00"),
                                node(7, INT, (3, 2))))
        decoded = codec.decode(source)
        source[:] = b""
        self.assertEqual(decoded.result_type, TypeDescriptor(2))
        self.assertEqual(decoded.root_index, 4)
        self.assertEqual(decoded.nodes[4].children, (3, 2))
        self.assertEqual((decoded.nodes[3].children, decoded.nodes[3].operator_id), ((1, 0), 6))
        self.assertEqual([(n.object_id, n.column_id, n.column_scope) for n in decoded.nodes[:2]],
                         [(81, 7, 1), (81, 7, 2)])
        self.assertEqual(decoded.nodes[2].value, -723)
        self.assertIsNone(decoded.nodes[2].column_scope)

    def test_typed_scalar_defaults(self):
        for wire_type, descriptor, payload, value in (
            (BOOL, TypeDescriptor(1), b"\x01", True),
            (INT, TypeDescriptor(2), struct.pack("<q", -(1 << 63)), -(1 << 63)),
            (DOUBLE, TypeDescriptor(3), bytes.fromhex("0000000000000080"), 0.0),
            (decimal(6, 2), TypeDescriptor(4, 6, 2), struct.pack("<q", -105), -105),
            (TEXT, TypeDescriptor(5, collation_id=1), "雪\x00é".encode(), "雪\x00é"),
            (TEXT, TypeDescriptor(5, collation_id=1), b"", ""),
            (BLOB, TypeDescriptor(6), b"\xff\xc0\x00", b"\xff\xc0\x00"),
            (DATE, TypeDescriptor(7), struct.pack("<I", 3652058), 3652058),
            (TIMESTAMP, TypeDescriptor(8), struct.pack("<q", -62135596800000000), -62135596800000000),
        ):
            with self.subTest(descriptor=descriptor, payload=payload):
                self.assertEqual(codec.decode_default(default(wire_type, payload), descriptor), (descriptor, value))
                self.assertEqual(codec.decode_default(default(wire_type, null=True)), (descriptor, None))
                decoded = codec.decode(tree(leaf(wire_type, payload)))
                self.assertEqual((decoded.result_type, decoded.nodes[0].value), (descriptor, value))
                if wire_type == DOUBLE:
                    self.assertEqual(math.copysign(1.0, decoded.nodes[0].value), 1.0)
        self.assert_rejected(CORRUPT, codec.decode_default, default(INT, null=True), TypeDescriptor(3))
        self.assert_rejected(CORRUPT, codec.decode_descriptor, INT[:-1])
        self.assert_rejected(FORMAT_UNSUPPORTED, codec.decode_descriptor, decimal(19, 0))

    def test_byte_limits(self):
        scalar_limit = 16 * 1024 * 1024
        second_length = scalar_limit - 136
        decoded = codec.decode(blob_tree(scalar_limit, second_length))
        self.assertEqual((len(decoded.nodes[0].value), len(decoded.nodes[1].value)),
                         (scalar_limit, second_length))
        del decoded
        self.assert_rejected(CORRUPT, codec.decode, blob_tree(scalar_limit + 1, 0))
        self.assert_rejected(CORRUPT, codec.decode, blob_tree(scalar_limit, second_length + 1))


if __name__ == "__main__":
    unittest.main()
