"""Current catalog golden records and mutation cases shared with the Goose probe."""

from pathlib import Path
from struct import pack, pack_into
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from validation.decoder import catalog
from validation.decoder.page import CORRUPT, FORMAT_UNSUPPORTED, DecodeError


_NULL_ID = (1 << 64) - 1
_BOOLEAN = bytes.fromhex("0100000000000000")
_BIGINT = bytes.fromhex("0200000000000000")
_TEXT = bytes.fromhex("0500000001000000")


def _varlist(*items):
    return pack("<I", len(items)) + b"".join(_sized(item) for item in items)


def _sized(payload):
    return pack("<I", len(payload)) + payload


def _idlist(*ids):
    return pack("<I", len(ids)) + b"".join(pack("<Q", value) for value in ids)


def _typed(descriptor, scalar):
    return descriptor + pack("<B7xQ", scalar is None, len(scalar or b"")) + (scalar or b"")


def _expression(opcode, dtype, atom):
    node = pack("<H2x8sH2xI", opcode, dtype, 0, len(atom)) + atom
    return pack("<II", 1, 0) + _sized(node)


def _literal(dtype, scalar):
    return _expression(1, dtype, _typed(dtype, scalar))


def _reference(dtype, table, identity, scope):
    return _expression(2, dtype, pack("<QQH6x", table, identity, scope))


def _column(identity, name, dtype=_BIGINT, *, flags=0, default=b"", kind=0,
            expression=b""):
    return (pack("<QI8s", identity, flags, dtype) + _sized(name) + _sized(default)
            + pack("<B3x", kind) + _sized(expression))


def _layout(version, *columns):
    return pack("<IH2x", version, len(columns)) + b"".join(pack("<Q", c) for c in columns)


def _term(kind, dtype, payload, descending=False):
    return pack("<BBB x 8s", kind, descending, descending, dtype) + _sized(payload)


def _binding(path, target, column, dtype):
    return (pack("<H2x", len(path)) + b"".join(pack("<I", step) for step in path)
            + pack("<QQ8s", target, column, dtype))


def _foreign(*columns, delete=2, update=0, deferral=1):
    return pack("<QQQ", 16, 20, 17) + _idlist(*columns) + pack("<BBB x", delete, update, deferral)


def _statistics(sampling=1):
    metadata = pack("<8sIIQQQQQII", b"GSSTAT02", sampling, 0, 256, 42, 0, 1, 0, 0, 0)
    return pack("<HHI5IBqqI", 4, 0, 84, 0, 8, 16, 20, 84, 0, 0, 0, 0) + metadata


def _fields(identity, name, sql, specific, *dependencies):
    return {1: name, 2: pack("<Q", identity - 15), 3: pack("<I", 1), 4: sql,
            5: _varlist(*(pack("<QQI4x", *dependency) for dependency in dependencies)),
            **specific}


def _record(kind, identity, fields):
    return (pack("<HHIQ", 1, kind, 0, identity)
            + b"".join(pack("<HHI", tag, 0, len(value)) + value
                       for tag, value in sorted(fields.items())))


def _goldens():
    table = _fields(16, b"t", b"CREATE TABLE t (a BIGINT, live BOOLEAN)", {
        100: pack("<Q", 3), 101: pack("<Q", 1), 102: pack("<I", 2),
        103: _varlist(_column(1, b"a", default=_typed(_BIGINT, None)),
                      _column(2, b"obsolete", flags=1),
                      _column(3, b"live", _BOOLEAN),
                      _column(4, b"stored", kind=1,
                              expression=_reference(_BIGINT, 16, 1, 0)),
                      _column(5, b"virtual", kind=2, expression=_literal(_BIGINT, pack("<q", 2)))),
        104: _varlist(_layout(1, 1, 2, 3), _layout(2, 1, 3, 4)),
        105: _idlist(20),
    })
    yield "table", 1, 16, table
    index = _fields(17, b"ix", b"CREATE INDEX ix ON t (a) INCLUDE (live)", {
        110: pack("<Q", 16), 111: pack("<Q", 4),
        112: _varlist(_term(0, _BIGINT, pack("<Q", 1)),
                      _term(1, _BIGINT, _reference(_BIGINT, 16, 4, 0), descending=True)),
        113: pack("<I", 0), 114: pack("<Q", _NULL_ID),
        115: _reference(_BOOLEAN, 16, 3, 0), 116: _idlist(3),
    }, (16, _NULL_ID, 4), (16, 1, 5), (16, 3, 5), (16, 4, 5))
    yield "index", 2, 17, index
    yield "full-index", 2, 17, {tag: value for tag, value in index.items() if tag not in (115, 116)} | {
        116: _idlist(),
    }
    for code, label, definition, ids in (
        (1, "not-null", b"", _idlist(1)),
        (2, "primary", pack("<Q", 17), _idlist(1)),
        (3, "unique", pack("<Q", 17), _idlist(1, 2)),
        (4, "check", _reference(_BOOLEAN, 16, 3, 0), _idlist(3)),
        (5, "foreign", _foreign(7), _idlist(1)),
    ):
        yield label, 3, 20, _fields(20, b"c", b"ALTER TABLE t ADD CONSTRAINT c CHECK (live)", {
            120: pack("<H", code), 121: pack("<Q", 16), 122: ids, 123: definition,
        }, (16, _NULL_ID, 4))
    yield "view", 4, 21, _fields(21, b"v", b"CREATE VIEW v AS SELECT a FROM t", {
        130: _varlist(_column(1, b"a")),
        131: _varlist(_binding((0, 2), 16, 1, _BIGINT), _binding((1,), 16, _NULL_ID, _TEXT)),
        132: b"SELECT a FROM t",
    }, (16, 1, 1), (16, _NULL_ID, 4))
    trigger = _fields(22, b"tr", b"CREATE TRIGGER tr AFTER INSERT ON t WHEN NEW.live BEGIN END", {
        140: pack("<Q", 16), 141: pack("<H", 1), 142: _reference(_BOOLEAN, 16, 3, 2),
        143: b"BEGIN END", 144: _varlist(_binding((1,), 16, 3, _BOOLEAN)),
    }, (16, 3, 4))
    yield "trigger", 5, 22, trigger
    yield "unconditional-trigger", 5, 22, {tag: v for tag, v in trigger.items() if tag != 142}
    yield "statistics", 6, 23, _fields(23, b"t_stats", b"ANALYZE t", {
        150: pack("<Q", 16), 151: pack("<I", 2), 152: pack("<Q", 42), 153: _statistics(),
    })

_GOLDENS = {label: (kind, identity, fields) for label, kind, identity, fields in _goldens()}


def _replace(label, tag, value):
    kind, identity, original = _GOLDENS[label]
    fields = original.copy()
    if value is None:
        del fields[tag]
    else:
        fields[tag] = value
    return _record(kind, identity, fields)


def _patched(data, offset, fmt, value):
    result = bytearray(data)
    pack_into(fmt, result, offset, value)
    return bytes(result)


def cases():
    """Yield (label, bytes, expected status) for shared wire-level comparisons."""
    for label, (kind, identity, fields) in _GOLDENS.items():
        yield label, _record(kind, identity, fields), 0
        for tag in fields:
            if tag not in (115, 142):
                yield f"{label} missing tag {tag}", _replace(label, tag, None), CORRUPT

    bad = CORRUPT
    unsupported = FORMAT_UNSUPPORTED
    kind, identity, fields = _GOLDENS["table"]
    table = _record(kind, identity, fields)
    first_field_end = 25  # 16-byte header, 8-byte TLV header, one-byte name
    second_field_end = first_field_end + 16  # 8-byte TLV header and u64 sequence
    yield "short header", table[:15], bad
    yield "short TLV header", table[:23], bad
    yield "short TLV value", table[:24], bad
    yield "truncated last value", table[:-1], bad
    yield "trailing byte", table + b"\x00", bad
    yield "duplicate TLV", table[:first_field_end] + table[16:], bad
    yield "out-of-order TLV", (table[:16] + table[first_field_end:second_field_end]
                            + table[16:first_field_end] + table[second_field_end:]), bad
    yield "wrong catalog revision", _patched(table, 0, "<H", 2), unsupported
    yield "unknown kind", _patched(table, 2, "<H", 7), unsupported
    yield "unknown header flag", _patched(table, 4, "<I", 1), unsupported
    yield "reserved object ID", _patched(table, 8, "<Q", 15), bad
    exhausted = _NULL_ID - 1
    yield "last issuable object ID", _record(kind, exhausted - 1, fields | {2: pack("<Q", exhausted - 16)}), 0
    yield "exhausted object ID", _record(kind, exhausted, fields | {2: pack("<Q", exhausted - 15)}), bad
    yield "noncanonical sequence", _replace("table", 2, pack("<Q", 2)), bad
    yield "unknown TLV tag", _patched(table, 16, "<H", 6), unsupported
    yield "unknown TLV flag", _patched(table, 18, "<H", 1), unsupported
    yield "overstated TLV length", _patched(table, 20, "<I", 0xffffffff), bad
    yield "kind-specific unknown TLV", _replace("table", 116, _idlist()), unsupported

    for label, kind, tag, value, status in (
        ("invalid name UTF-8", "table", 1, b"\xed\xa0\x80", bad),
        ("NUL in SQL", "table", 4, b"CREATE\0TABLE", bad),
        ("short sequence", "table", 2, b"\x01", bad),
        ("SQL revision", "table", 3, pack("<I", 2), unsupported),
        ("dependency width", "view", 5, _varlist(bytes(23)), bad),
        ("dependency reserved flags", "view", 5, _varlist(pack("<QQII", 16, 1, 1, 1)), unsupported),
        ("dependency access flag", "view", 5, _varlist(pack("<QQII", 16, 1, 8, 0)), unsupported),
        ("empty dependency access", "view", 5, _varlist(pack("<QQII", 16, 1, 0, 0)), bad),
        ("reserved index root", "index", 111, pack("<Q", 2), bad),
        ("next row zero", "table", 101, pack("<Q", 0), bad),
        ("missing current layout", "table", 102, pack("<I", 3), bad),
        ("unknown column flag", "table", 103, _varlist(_column(1, b"a", flags=2)), unsupported),
        ("unknown column type", "table", 103, _varlist(_column(1, b"a", bytes(8))), unsupported),
        ("unsupported column precision", "table", 103,
         _varlist(_column(1, b"a", _patched(_BIGINT, 2, "<B", 1))), unsupported),
        ("unknown generation kind", "table", 103, _varlist(_column(1, b"a", kind=3)), unsupported),
        ("default type mismatch", "table", 103,
         _varlist(_column(1, b"a", default=_typed(_BOOLEAN, b"\1"))), bad),
        ("generated column with default", "table", 103, _varlist(_column(
            1, b"a", default=_typed(_BIGINT, None), kind=1,
            expression=_literal(_BIGINT, pack("<q", 2)))), bad),
        ("ordinary column with expression", "table", 103, _varlist(_column(
            1, b"a", expression=_literal(_BIGINT, pack("<q", 2)))), bad),
        ("column list trailing byte", "table", 103, _varlist(_column(1, b"a")) + b"\x00", bad),
        ("duplicate live column name", "table", 103, _varlist(_column(1, b"a"), _column(2, b"a")), bad),
        ("duplicate column identity", "table", 103, _varlist(_column(1, b"a"), _column(1, b"b")), bad),
        ("layout trailing byte", "table", 104, _varlist(_layout(2, 1, 3, 4) + b"\0"), bad),
        ("layout reserved flags", "table", 104, _varlist(_patched(_layout(2, 1, 3, 4), 6, "<H", 1)), unsupported),
        ("layout reserved version", "table", 104, _varlist(_layout(0, 1, 3, 4)), bad),
        ("layout duplicate version", "table", 104, _varlist(_layout(2, 1, 3, 4), _layout(2, 1, 3, 4)), bad),
        ("layout repeated column", "table", 104, _varlist(_layout(2, 1, 1, 3, 4)), bad),
        ("layout missing live column", "table", 104, _varlist(_layout(2, 1, 3)), bad),
        ("layout unknown column", "table", 104, _varlist(_layout(2, 1, 3, 4, 6)), bad),
        ("layout virtual column", "table", 104, _varlist(_layout(2, 1, 3, 4, 5)), bad),
        ("layout current tombstone", "table", 104, _varlist(_layout(2, 1, 2, 3, 4)), bad),
        ("constraint list length", "table", 105, _idlist(20) + b"\0", bad),
        ("empty term list", "index", 112, _varlist(), bad),
        ("short simple term", "index", 112, _varlist(_term(0, _BIGINT, bytes(7))), bad),
        ("term ordering contract", "index", 112,
         _varlist(_patched(_term(0, _BIGINT, pack("<Q", 1)), 2, "<B", 1)), unsupported),
        ("term type mismatch", "index", 112, _varlist(_term(1, _BIGINT, _literal(_BOOLEAN, b"\1"))), bad),
        ("uniqueness flag", "index", 113, pack("<I", 2), unsupported),
        ("index owner ID", "index", 114, pack("<Q", 0), bad),
        ("empty predicate is not absent", "index", 115, b"", bad),
        ("nonboolean predicate", "index", 115, _literal(_BIGINT, pack("<q", 2)), bad),
        ("duplicate INCLUDE ID", "index", 116, _idlist(3, 3), bad),
        ("invalid INCLUDE ID", "index", 116, _idlist(_NULL_ID), bad),
        ("too many INCLUDE IDs", "index", 116, _idlist(*range(2, 1027)), bad),
        ("constraint kind", "foreign", 120, pack("<H", 6), unsupported),
        ("NOT NULL definition", "not-null", 123, b"\0", bad),
        ("backing index width", "unique", 123, bytes(7), bad),
        ("foreign action", "foreign", 123, _foreign(7, delete=4), unsupported),
        ("foreign deferral", "foreign", 123, _foreign(7, deferral=2), unsupported),
        ("foreign local ID", "foreign", 123, _foreign(0), bad),
        ("foreign trailing byte", "foreign", 123, _foreign(7) + b"\0", bad),
        ("empty view output", "view", 130, _varlist(), bad),
        ("view output tombstone", "view", 130, _varlist(_column(1, b"a", flags=1)), bad),
        ("view output default", "view", 130, _varlist(_column(1, b"a", default=_typed(_BIGINT, None))), bad),
        ("duplicate binding path", "view", 131,
         _varlist(_binding((0,), 16, 1, _BIGINT), _binding((0,), 16, 3, _BOOLEAN)), bad),
        ("empty binding path", "view", 131, _varlist(_binding((), 16, 1, _BIGINT)), bad),
        ("overlong binding path", "view", 131, _varlist(_binding((0,) * 257, 16, 1, _BIGINT)), bad),
        ("unknown binding collation", "view", 131, _varlist(_binding((0,), 16, 1, _TEXT[:4] + bytes(4))), unsupported),
        ("empty view SQL", "view", 132, b"", bad),
        ("unknown trigger event", "trigger", 141, pack("<H", 0), unsupported),
        ("empty WHEN is not absent", "trigger", 142, b"", bad),
        ("unknown WHEN scope", "trigger", 142, _reference(_BOOLEAN, 16, 3, 3), unsupported),
        ("statistics revision", "statistics", 151, pack("<I", 1), unsupported),
        ("short statistics sequence", "statistics", 152, bytes(7), bad),
        ("short statistics row", "statistics", 153, _statistics()[:-1], bad),
        ("unknown sampling revision", "statistics", 153, _statistics(sampling=2), unsupported),
    ):
        yield label, _replace(kind, tag, value), status


class CatalogCodecTest(unittest.TestCase):
    def test_corpus(self):
        for label, data, status in cases():
            with self.subTest(label=label):
                if status:
                    with self.assertRaises(DecodeError) as caught:
                        catalog.decode(data)
                    self.assertEqual(caught.exception.status, status)
                else:
                    catalog.decode(data)

    def test_golden_spans(self):
        for label, (kind, identity, fields) in _GOLDENS.items():
            with self.subTest(label=label):
                data = _record(kind, identity, fields)
                record = catalog.decode(data)
                self.assertEqual((record.kind, record.object_id), (kind, identity))
                self.assertEqual(set(record.fields), set(fields))
                offset = 16
                for tag, body in sorted(fields.items()):
                    start, length = record.fields[tag]
                    self.assertEqual((start, length), (offset + 8, len(body)))
                    self.assertEqual(data[start:start + length], body)
                    offset = start + length
                self.assertEqual(offset, len(data))

    def test_when_scope_by_event(self):
        kind, identity, fields = _GOLDENS["trigger"]
        for event, scope in ((1, 2), (2, 1), (2, 2), (3, 1), (3, 2)):
            with self.subTest(event=event, scope=scope):
                data = _record(kind, identity, fields | {
                    141: pack("<H", event), 142: _reference(_BOOLEAN, 16, 3, scope),
                })
                if (event, scope) == (3, 2):
                    with self.assertRaises(DecodeError) as caught:
                        catalog.decode(data)
                    self.assertEqual(caught.exception.status, CORRUPT)
                else:
                    catalog.decode(data)

    def test_local_invariants_beyond_production_envelope_decoder(self):
        # The production catalog checks these when admitting a record to its
        # cache/reference graph. They are decidable from this record alone.
        for label, data in (
            ("include overlaps key", _replace("index", 116, _idlist(1))),
            ("foreign cardinalities", _replace("foreign", 123, _foreign(7, 8))),
            ("OLD in INSERT", _replace("trigger", 142, _reference(_BOOLEAN, 16, 3, 1))),
            ("ROW in WHEN", _replace("trigger", 142, _reference(_BOOLEAN, 16, 3, 0))),
            ("NEW in predicate", _replace("index", 115, _reference(_BOOLEAN, 16, 3, 2))),
            ("OLD in CHECK", _replace("check", 123, _reference(_BOOLEAN, 16, 3, 1))),
            ("NEW in generated column", _replace("table", 103, _varlist(
                _column(1, b"a", kind=1, expression=_reference(_BIGINT, 16, 1, 2))))),
        ):
            with self.subTest(label=label):
                with self.assertRaises(DecodeError) as caught:
                    catalog.decode(data)
                self.assertEqual(caught.exception.status, CORRUPT)


if __name__ == "__main__":
    unittest.main()
