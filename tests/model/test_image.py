"""Standalone format-1 image fixtures; no engine or decoder encoders."""

import json
from pathlib import Path
from struct import pack, pack_into, unpack_from
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from test_catalog_codec import (_BIGINT, _BOOLEAN, _TEXT, _column, _fields, _idlist,
                                _layout, _record, _term, _varlist)
from validation.decoder import image
from validation.decoder.page import CORRUPT, FORMAT_UNSUPPORTED, DecodeError, TypeDescriptor, decode_scalar

SIZE = 4096
NULL = (1 << 64) - 1
BLOB = bytes.fromhex("0600000000000000")
DIGEST = bytes.fromhex("b90ab8c026079b00003395fa968a60f8")
UUID = bytes.fromhex("d75a980182b10ab7d54bfed3c964073a")
SEQUENCE = 42


def seal(page):
    """Independent bit-at-a-time Castagnoli CRC, with a zeroed checksum field."""
    page = bytearray(page)
    page[32:36] = b"\0" * 4
    crc = 0xffffffff
    for byte in page:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82f63b78 if crc & 1 else 0)
    pack_into("<I", page, 32, crc ^ 0xffffffff)
    return bytes(page)


def wire_page(id_, kind, *, owner=1, sequence=SEQUENCE, tree=0, level=0,
              a=NULL, b=NULL, cells=(), count=0, body=b""):
    result = bytearray(SIZE)
    lower = upper = 0
    if tree:
        count = len(cells)
        lower, upper = 64 + 4 * count, SIZE
        for number, cell in enumerate(cells):
            upper -= len(cell)
            result[upper:upper + len(cell)] = cell
            pack_into("<HH", result, 64 + 4 * number, upper, len(cell))
    else:
        result[64:64 + len(body)] = body
    pack_into("<4sHHQQQIIHHHHQQ", result, 0, b"GSPG", kind, 64, id_, owner,
              sequence, 0, tree, lower, upper, count, level, a, b)
    return seal(result)


def identity():
    return wire_page(0, 1, sequence=0, body=pack("<8sII16sIIII16s", b"GOOSESQL", 1, SIZE,
                                                UUID, 1, 1, 1, 1, DIGEST))


def state(count, *, free=NULL, next_object=16):
    return wire_page(1, 2, body=pack("<8QI", SEQUENCE, 2, free, count, next_object, 3, 0, 7, 1))


def row(*scalars):
    offsets = [0]
    bitmap = 0
    for field, value in enumerate(scalars):
        if value is None:
            bitmap |= 1 << field
        offsets.append(offsets[-1] + len(value or b""))
    return (pack("<HHI", len(scalars), 0, offsets[-1]) + pack(f"<{len(offsets)}I", *offsets)
            + bitmap.to_bytes((len(scalars) + 7) // 8, "little")
            + b"".join(value for value in scalars if value is not None))


def numeric(key, layout, payload, first=NULL):
    return pack("<QIIQII", key, min(len(payload), 1024), len(payload), first, layout, 0) + payload[:1024]


def separator(child, key):
    if isinstance(key, int):
        key = pack("<Q", key)
    return pack("<HHQ", len(key), 0, child) + key


def desc_bigint(number):
    return b"\xfe" + pack(">Q", ((1 << 63) + number) ^ NULL)


def index_entry(logical, row_id, payload):
    return pack("<HHQI", len(logical), 0, row_id, len(payload)) + logical + payload


def golden():
    # Long but valid identifier gives this table record an overflow tail. The
    # tombstoned BLOB exists only in layout 1. Layout 2 and INCLUDE deliberately
    # do not use ascending ColumnId order.
    label = b"label_" + b"x" * 512
    table = _record(1, 16, _fields(16, b"t", b"CREATE TABLE t (a BIGINT, " + label +
                                  b" TEXT, live BOOLEAN)", {
        100: pack("<Q", 5), 101: pack("<Q", 1025), 102: pack("<I", 2),
        103: _varlist(_column(1, b"a", _BIGINT), _column(2, b"gone", BLOB, flags=1),
                      _column(3, label, _TEXT), _column(4, b"live", _BOOLEAN)),
        104: _varlist(_layout(1, 2, 1, 3, 4), _layout(2, 4, 1, 3)), 105: _idlist(),
    }))
    index = _record(2, 17, _fields(17, b"i", b"CREATE INDEX i ON t(a DESC) INCLUDE(live, " +
                                  label + b")", {
        110: pack("<Q", 16), 111: pack("<Q", 12),
        112: _varlist(_term(0, _BIGINT, pack("<Q", 1), descending=True)), 113: pack("<I", 0),
        114: pack("<Q", NULL), 116: _idlist(4, 3),
    }, (16, NULL, 4)))
    old = row(b"\x00\x03" * 3100, pack("<q", 10), b"previous", b"\1")
    new = row(b"\0", pack("<q", 10), b"")
    newer = row(None, pack("<q", 5), "café".encode())
    newest = row(b"\1", pack("<q", 5), None)
    high, low = desc_bigint(10), desc_bigint(5)
    return b"".join((
        identity(), state(22, free=18, next_object=18),
        wire_page(2, 3, level=1, tree=3, a=3, cells=(separator(4, 17),)),
        wire_page(3, 4, tree=3, b=4, cells=(numeric(16, 1, table, 17),)),
        wire_page(4, 4, tree=3, a=3, cells=(numeric(17, 2, index),)),
        wire_page(5, 3, level=2, owner=16, tree=1, a=6, cells=(separator(7, 512),)),
        wire_page(6, 3, level=1, owner=16, tree=1, a=8, cells=(separator(9, 256),)),
        wire_page(7, 3, level=1, owner=16, tree=1, a=10, cells=(separator(11, 1024),)),
        wire_page(8, 4, owner=16, tree=1, b=9, cells=(numeric(1, 1, old, 15),)),
        wire_page(9, 4, owner=16, tree=1, a=8, b=10, cells=(numeric(256, 2, new),)),
        wire_page(10, 4, owner=16, tree=1, a=9, b=11, cells=(numeric(512, 2, newer),)),
        wire_page(11, 4, owner=16, tree=1, a=10, cells=(numeric(1024, 2, newest),)),
        wire_page(12, 3, level=1, owner=17, tree=2, a=13,
                  cells=(separator(14, low + pack(">Q", 512)),)),
        wire_page(13, 4, owner=17, tree=2, b=14, cells=(
            index_entry(high, 1, row(b"\1", b"previous")), index_entry(high, 256, row(b"\0", b"")),
        )),
        wire_page(14, 4, owner=17, tree=2, a=13, cells=(
            index_entry(low, 512, row(None, "café".encode())), index_entry(low, 1024, row(b"\1", None)),
        )),
        wire_page(15, 5, owner=16, a=16, b=1, count=4032, body=old[1024:5056]),
        wire_page(16, 5, owner=16, b=1, count=len(old) - 5056, body=old[5056:]),
        wire_page(17, 5, b=16, count=len(table) - 1024, body=table[1024:]),
        wire_page(18, 6, a=20, count=2, body=pack("<QQ", 19, 21)),
        wire_page(19, 7), wire_page(20, 6), wire_page(21, 7),
    ))


class ImageTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = golden()

    def mutate(self, page_id, offset, fmt, value, *, slot=None, source=None):
        data = self.data if source is None else source
        start = SIZE * page_id
        page = bytearray(data[start:start + SIZE])
        if slot is not None:
            offset += unpack_from("<H", page, 64 + 4 * slot)[0]
        pack_into(fmt, page, offset, value)
        return data[:start] + seal(page) + data[start + SIZE:]

    def reject(self, data, message, status=CORRUPT, **options):
        with self.assertRaisesRegex(DecodeError, message) as caught:
            image.decode(data, **options)
        self.assertEqual(caught.exception.status, status)

    def test_empty_and_multilevel(self):
        empty = identity() + state(3) + wire_page(2, 4, tree=3, sequence=0)
        self.assertEqual(image.decode(empty), image.ImageReport(UUID.hex(), DIGEST.hex(), SEQUENCE,
                         3, 2, 0, 0, 0, 0, 0, 0, 0, 0))
        self.assertEqual(image.decode(self.data), image.ImageReport(UUID.hex(), DIGEST.hex(), SEQUENCE,
                         22, 2, 2, 1, 1, 4, 4, 3, 2, 2))

    def test_identity_is_checked_before_state(self):
        bad_state = self.data[:SIZE] + bytes(SIZE) + self.data[2 * SIZE:]
        for offset, fmt, value, status, message in (
            (64, "<8s", b"FOREIGN!", CORRUPT, "identity"),
            (128, "<B", 1, CORRUPT, "identity"),
            (72, "<I", 2, FORMAT_UNSUPPORTED, "revision"),
            (76, "<I", 8192, FORMAT_UNSUPPORTED, "page-size"),
            (112, "<B", 0, FORMAT_UNSUPPORTED, "digest"),
        ):
            with self.subTest(message=message):
                self.reject(self.mutate(0, offset, fmt, value, source=bad_state), message, status)
        self.reject(b"X" + self.data[1:], "page magic")
        self.reject(self.data[:80] + b"X" + self.data[81:], "page checksum")

    def test_state_sequence_length_and_budget(self):
        self.reject(self.data[:-1], "page alignment")
        self.reject(self.data + bytes(SIZE), "file length")
        self.reject(self.data, "byte budget", max_bytes=len(self.data) - 1)
        self.assertEqual(image.decode(self.data, max_bytes=len(self.data)).page_count, 22)
        self.reject(self.mutate(1, 24, "<Q", SEQUENCE - 1), "state page or sequence")
        self.reject(self.mutate(9, 24, "<Q", SEQUENCE + 1), "future page sequence")
        self.reject(self.mutate(1, 96, "<Q", 17), "catalog ObjectId")
        self.reject(self.mutate(1, 128, "<I", 2), "state SQL revision", FORMAT_UNSUPPORTED)

    def test_tree_ranges_adjacency_and_height(self):
        for page, slot, offset, fmt, value, message in (
            (2, 0, 12, "<Q", 18, "right subtree minimum"),
            (5, 0, 12, "<Q", 513, "right subtree minimum"),
            (6, 0, 12, "<Q", 255, "right subtree minimum"),
            (12, 0, 21, ">Q", 513, "right subtree minimum"),
            (2, 0, 12, "<Q", 16, "leaf key range"),
            (13, 1, 4, "<Q", 1, "leaf key range or order"),
            (8, None, 56, "<Q", 10, "leaf sibling order"),
            (9, None, 48, "<Q", NULL, "leaf sibling order"),
            (11, None, 56, "<Q", 8, "sibling successor"),
            (6, None, 46, "<H", 2, "tree level"),
            (5, None, 46, "<H", 65535, "tree level"),
            (3, None, 64, "<H", 63, "cell span"),
        ):
            with self.subTest(page=page, offset=offset, value=value):
                self.reject(self.mutate(page, offset, fmt, value, slot=slot), message)

    def test_payload_schemas(self):
        self.reject(self.mutate(3, 24, "<I", 2, slot=0), "catalog cell identity or kind")
        self.reject(self.mutate(8, 24, "<I", 99, slot=0), "retained layout")
        self.reject(self.mutate(8, 24, "<I", 2, slot=0), "layout field count")
        self.reject(self.mutate(9, 32, "<H", 1025, slot=0), "row field count limit")
        self.reject(self.mutate(9, 57, "<B", 2, slot=0), "boolean domain")
        self.reject(self.mutate(13, 16, "<B", 0, slot=0), "key null marker")
        self.reject(self.mutate(13, 46, "<B", 2, slot=0), "boolean domain")
        self.reject(self.mutate(13, 47, "<B", 255, slot=0), "invalid UTF-8")
        # A different but well-typed INCLUDE value is not a structural failure.
        self.assertEqual(image.decode(self.mutate(13, 47, "<B", ord("P"), slot=0)).index_entries, 4)
        with self.assertRaisesRegex(DecodeError, "scalar length"):
            decode_scalar(bytes((16 << 20) + 1), TypeDescriptor(6))

    def test_overflow_freelist_and_total_ownership(self):
        for page, slot, offset, fmt, value, message in (
            (7, None, 48, "<Q", 5, "duplicate page ownership or cycle"),
            (7, None, 48, "<Q", 8, "duplicate page ownership or cycle"),
            (8, 0, 12, "<I", 32 << 20, "overflow length exceeds available"),
            (8, 0, 16, "<Q", NULL, "page reference outside"),
            (15, None, 44, "<H", 4031, "overflow owner, length or padding"),
            (16, None, 56, "<Q", 256, "overflow owner, length or padding"),
            (16, None, 48, "<Q", 15, "chain exceeds logical length"),
            (17, None, 16, "<Q", 16, "overflow owner, length or padding"),
            (17, None, 4095, "<B", 1, "overflow owner, length or padding"),
            (18, None, 64, "<Q", 8, "duplicate page ownership or cycle"),
            (18, None, 72, "<Q", 19, "strictly increasing"),
            (20, None, 48, "<Q", 18, "duplicate page ownership or cycle"),
            (19, None, 64, "<B", 1, "free page or padding"),
            (1, None, 80, "<Q", NULL, "unowned pages: 4"),
        ):
            with self.subTest(page=page, offset=offset, value=value):
                self.reject(self.mutate(page, offset, fmt, value, slot=slot), message)
        # Size remains plausible but the chain actually revisits a claimed page.
        longer = self.mutate(8, 12, "<I", 9089, slot=0)
        longer = self.mutate(16, 44, "<H", 4032, source=longer)
        longer = self.mutate(16, 48, "<Q", 15, source=longer)
        self.reject(longer, "duplicate page ownership or cycle")

    def test_cli_readonly_report_and_reject(self):
        tmp = ROOT / "build/tools/tmp"
        tmp.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=tmp) as directory:
            with self.assertRaisesRegex(DecodeError, "regular file"):
                image.verify_file(".")
            path = Path(directory) / "golden.db"
            path.write_bytes(self.data)
            path.chmod(0o444)
            command = [sys.executable, "-m", "validation.decoder.image", str(path)]
            result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)["overflow_pages"], 3)
            self.assertEqual(image.verify_file(path).uuid, UUID.hex())
            limited = subprocess.run([*command, "--max-bytes", "4096"], cwd=ROOT,
                                     capture_output=True, text=True, timeout=5)
            self.assertEqual(limited.returncode, 1)
            self.assertIn("byte budget", limited.stderr)
            journal = path.with_name(path.name + ".gsjournal")
            journal.write_bytes(b"must not be interpreted or removed")
            rejected = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=5)
            self.assertEqual(rejected.returncode, 1)
            self.assertIn("journal sidecar", rejected.stderr)
            self.assertEqual(rejected.stdout, "")
            self.assertEqual(journal.read_bytes(), b"must not be interpreted or removed")
            self.assertEqual(path.read_bytes(), self.data)
            foreign = Path(directory) / "foreign.db"
            foreign_bytes = self.mutate(0, 112, "<B", 0)
            foreign.write_bytes(foreign_bytes)
            rejected = subprocess.run([*command[:-1], str(foreign)], cwd=ROOT,
                                      capture_output=True, text=True, timeout=5)
            self.assertEqual(rejected.returncode, 1)
            self.assertIn("rejected (1014): identity registry digest mismatch", rejected.stderr)
            self.assertEqual(foreign.read_bytes(), foreign_bytes)


if __name__ == "__main__":
    unittest.main()
