"""Verify the physical format of a stable, clean, exact-current Goose SQL image.

This is a read-only structural verifier, not recovery or SQL integrity checking.
It checks typed record, row and key encodings, but does not rebind SQL, evaluate
expressions or constraints, or compare index contents to table contents.
"""

import argparse
from dataclasses import asdict, dataclass
import hashlib
import json
import os
from pathlib import Path
import stat
import struct
import sys

from . import catalog, registry
from .page import (BIGINT_MAX, CATALOG_TREE, FORMAT_UNSUPPORTED, FREE, FREE_TRUNK,
                   HEADER_BYTES, IDENTITY, INDEX_TREE, INTERNAL, LEAF, MAX_ROW_BYTES,
                   NULL_PAGE, OBJECT_ID_EXHAUSTED, OVERFLOW, PAGE_BYTES, STATE,
                   TABLE_TREE, DecodeError, _require, decode_common_page, decode_key,
                   decode_row, decode_slotted_intervals, valid_object_id)

DEFAULT_MAX_BYTES = 64 * 1024 * 1024
_MAX_FILE_BYTES = (1 << 63) - 1
_MAX_TREE_HEIGHT = 64
_MAX_CATALOG_OBJECTS = 4096
_PAYLOAD_BYTES = PAGE_BYTES - HEADER_BYTES
_IDENTITY = struct.Struct("<8sII16sIIII16s")
_STATE = struct.Struct("<8QI")
_NUMERIC_LEAF = struct.Struct("<QIIQII")
_INDEX_LEAF = struct.Struct("<HHQI")
_INTERNAL = struct.Struct("<HHQ")


@dataclass(frozen=True, slots=True)
class ImageReport:
    uuid: str
    registry_digest: str
    sequence: int
    page_count: int
    catalog_root: int
    catalog_objects: int
    tables: int
    indexes: int
    table_rows: int
    index_entries: int
    overflow_pages: int
    free_trunks: int
    free_pages: int


def _identity(data):
    header = decode_common_page(data, 0, 0)
    magic, fmt, size, uuid, sql, cat, key, checksum, digest = _IDENTITY.unpack_from(
        data, HEADER_BYTES)
    _require(header.type_id == IDENTITY and magic == b"GOOSESQL" and
             not any(data[HEADER_BYTES + _IDENTITY.size:]), "invalid identity page")
    _require((fmt, size, sql, cat, key, checksum) == (1, PAGE_BYTES, 1, 1, 1, 1),
             "identity revision or page-size mismatch", FORMAT_UNSUPPORTED)
    current = hashlib.sha256(registry.registry_bytes()[0]).digest()[:16]
    _require(digest == current, "identity registry digest mismatch", FORMAT_UNSUPPORTED)
    return uuid, digest


def _state(data, file_bytes):
    sequence, root, free, count, next_object, _, _, _, sql = _STATE.unpack_from(
        data, HEADER_BYTES)
    header = decode_common_page(data, 1, sequence)
    _require(header.type_id == STATE and header.sequence == sequence and
             not any(data[HEADER_BYTES + _STATE.size:]), "invalid state page or sequence")
    _require(sql == 1, "state SQL revision mismatch", FORMAT_UNSUPPORTED)
    _require(count * PAGE_BYTES == file_bytes and 2 <= root < count and
             (free == NULL_PAGE or 2 <= free < count) and
             16 <= next_object <= OBJECT_ID_EXHAUSTED, "invalid state bounds or file length")
    return sequence, root, free, count, next_object


def _numeric_key(kind, key):
    _require(valid_object_id(key) if kind == CATALOG_TREE else 1 <= key <= BIGINT_MAX,
             "numeric tree key domain")


def _internal_cell(cell, kind, terms):
    length, flags, child = _INTERNAL.unpack_from(cell)
    _require(flags == 0, "internal cell flags", FORMAT_UNSUPPORTED)
    key = cell[_INTERNAL.size:]
    _require(length == len(key), "internal cell length")
    if kind == INDEX_TREE:
        _require(9 <= length <= 1032, "index separator length")
        _, row_id = decode_key(key, terms, with_row_id=True)
        # Compare the logical key first, not a concatenated byte string.
        return (bytes(key[:-8]), row_id), child
    _require(length == 8, "numeric separator length")
    value, = struct.unpack_from("<Q", key)
    _numeric_key(kind, value)
    return value, child


class _Image:
    def __init__(self, read_page, sequence, page_count):
        self.read_page = read_page
        self.sequence = sequence
        self.claimed = bytearray(page_count)
        self.claimed[0] = self.claimed[1] = 1
        self.unclaimed = page_count - 2
        self.overflow_pages = 0

    def claim(self, page_id):
        _require(2 <= page_id < len(self.claimed), f"page reference outside image: {page_id}")
        _require(not self.claimed[page_id], f"duplicate page ownership or cycle: {page_id}")
        self.claimed[page_id] = 1
        self.unclaimed -= 1
        data = self.read_page(page_id)
        try:
            return data, decode_common_page(data, page_id, self.sequence)
        except DecodeError as error:
            raise DecodeError(f"page {page_id}: {error}", error.status) from error

    def numeric_cell(self, cell, kind, owner):
        key, inline, logical, next_page, layout, flags = _NUMERIC_LEAF.unpack_from(cell)
        _numeric_key(kind, key)
        _require(flags == 0, "numeric leaf flags", FORMAT_UNSUPPORTED)
        payload = cell[_NUMERIC_LEAF.size:]
        _require(len(payload) == inline <= min(1024, logical) and logical <= MAX_ROW_BYTES,
                 "numeric leaf lengths")
        _require(1 <= layout <= 6 if kind == CATALOG_TREE else layout != 0, "leaf layout ID")
        if inline == logical:
            _require(next_page == NULL_PAGE, "unexpected overflow pointer")
            return key, layout, payload

        needed = (logical - inline + _PAYLOAD_BYTES - 1) // _PAYLOAD_BYTES
        _require(needed <= self.unclaimed, "overflow length exceeds available pages")
        # Grow only after a fragment is read and authenticated. A forged logical
        # size alone cannot allocate the advertised payload.
        result = bytearray(payload)
        while len(result) < logical:
            data, header = self.claim(next_page)
            used = min(logical - len(result), _PAYLOAD_BYTES)
            _require(header.type_id == OVERFLOW and header.owner_id == owner and
                     header.auxiliary_one == key and header.item_count == used and
                     not any(data[HEADER_BYTES + used:]), "invalid overflow owner, length or padding")
            result.extend(data[HEADER_BYTES:HEADER_BYTES + used])
            next_page = header.auxiliary_zero
            self.overflow_pages += 1
        _require(next_page == NULL_PAGE, "overflow chain exceeds logical length")
        return key, layout, result

    def walk(self, root, kind, owner, consume, terms=()):
        previous_leaf = next_leaf = NULL_PAGE
        entries = 0

        # Each visit claims a page exactly once. Levels decrease and are capped
        # before descent; right-child minima propagate down their leftmost path.
        def visit(page_id, level=None, minimum=None, ceiling=None):
            nonlocal previous_leaf, next_leaf, entries
            data, header = self.claim(page_id)
            _require(header.type_id in (LEAF, INTERNAL) and header.flags == kind and
                     header.owner_id == owner, "tree page type, kind or owner mismatch")
            _require(header.level < _MAX_TREE_HEIGHT and (level is None or header.level == level),
                     "invalid tree level")
            slots = decode_slotted_intervals(data)
            _require(slots or (header.type_id == LEAF and page_id == root), "empty non-root or internal page")
            cells = (data[offset:offset + size] for offset, size in slots)
            if header.type_id == INTERNAL:
                child = header.auxiliary_zero
                lower = minimum
                for cell in cells:
                    separator, right = _internal_cell(cell, kind, terms)
                    _require((lower is None or lower < separator) and
                             (ceiling is None or separator < ceiling), "internal separator range or order")
                    visit(child, header.level - 1, lower, separator)
                    lower, child = separator, right
                visit(child, header.level - 1, lower, ceiling)
                return

            _require(header.auxiliary_zero == previous_leaf and
                     (previous_leaf == NULL_PAGE or next_leaf == page_id), "leaf sibling order")
            previous_leaf, next_leaf = page_id, header.auxiliary_one
            previous = None
            for cell in cells:
                if kind == INDEX_TREE:
                    length, flags, row_id, included = _INDEX_LEAF.unpack_from(cell)
                    _require(flags == 0, "index leaf flags", FORMAT_UNSUPPORTED)
                    start = _INDEX_LEAF.size + length
                    _require(1 <= length <= 1024 and 1 <= row_id <= BIGINT_MAX and
                             start + included == len(cell) <= 2000, "index leaf lengths or RowId")
                    logical_key = bytes(cell[_INDEX_LEAF.size:start])
                    decode_key(logical_key, terms)
                    key = (logical_key, row_id)
                    layout, payload = None, cell[start:]
                else:
                    key, layout, payload = self.numeric_cell(cell, kind, owner)
                _require(previous is not None or minimum is None or key == minimum,
                         "separator differs from right subtree minimum")
                _require((previous is None or previous < key) and (ceiling is None or key < ceiling),
                         "leaf key range or order")
                previous = key
                consume(key, layout, payload)
                entries += 1

        visit(root)
        _require(next_leaf == NULL_PAGE, "last leaf has a sibling successor")
        return entries

    def free_list(self, trunk):
        trunks = pages = 0
        while trunk != NULL_PAGE:
            data, header = self.claim(trunk)
            end = HEADER_BYTES + 8 * header.item_count
            _require(header.type_id == FREE_TRUNK and not any(data[end:]), "invalid free trunk or padding")
            previous = 0
            for (page_id,) in struct.iter_unpack("<Q", data[HEADER_BYTES:end]):
                _require(previous < page_id, "free trunk entries are not strictly increasing")
                free, entry = self.claim(page_id)
                _require(entry.type_id == FREE and not any(free[HEADER_BYTES:]), "invalid free page or padding")
                previous = page_id
                pages += 1
            trunks += 1
            trunk = header.auxiliary_zero
        return trunks, pages


def _verify(read_page, file_bytes, observe=None):
    uuid, digest = _identity(read_page(0))
    sequence, root, free_head, count, next_object = _state(read_page(1), file_bytes)
    image = _Image(read_page, sequence, count)
    tables, indexes = {}, {}
    objects = 0

    def catalog_entry(key, layout, payload):
        nonlocal objects
        _require(key < next_object and objects < _MAX_CATALOG_OBJECTS, "catalog ObjectId or object limit")
        record = catalog.decode(payload)
        _require((record.object_id, record.kind) == (key, layout), "catalog cell identity or kind mismatch")
        if record.kind == catalog.TABLE:
            tables[key] = record.storage
        elif record.kind == catalog.INDEX:
            indexes[key] = record.storage
        objects += 1
        if observe is not None:
            observe(CATALOG_TREE, key, key, record, payload)

    image.walk(root, CATALOG_TREE, 1, catalog_entry)
    rows = entries = 0

    for owner, table in tables.items():
        def table_entry(row_id, layout, payload):
            _require(row_id < table.next_row_id and layout in table.layouts, "table RowId or retained layout")
            values = decode_row(payload, table.layouts[layout])
            if observe is not None:
                observe(TABLE_TREE, owner, row_id, values, payload)

        rows += image.walk(table.root, TABLE_TREE, owner, table_entry)

    for owner, index in indexes.items():
        _require(index.table_id in tables, "index table is absent")
        table = tables[index.table_id]
        for column, term in index.terms:
            _require(column is None or table.visible.get(column) == term.descriptor,
                     "index column or descriptor mismatch")
        _require(all(column in table.visible for column in index.included), "INCLUDE column is not visible")
        included = tuple(table.visible[column] for column in index.included)

        def index_entry(key, _layout, payload):
            _require(key[1] < table.next_row_id, "index RowId exceeds table allocation")
            if included:
                decode_row(payload, included)
            else:
                _require(not payload, "unexpected INCLUDE payload")
            if observe is not None:
                observe(INDEX_TREE, owner, key, None, payload)

        entries += image.walk(index.root, INDEX_TREE, owner, index_entry,
                              tuple(term for _, term in index.terms))

    trunks, free_pages = image.free_list(free_head)
    _require(image.unclaimed == 0, f"unowned pages: {image.unclaimed}")
    return ImageReport(uuid.hex(), digest.hex(), sequence, count, root, objects, len(tables),
                       len(indexes), rows, entries, image.overflow_pages, trunks, free_pages)


def _check_size(size, max_bytes):
    _require(0 <= size <= min(max_bytes, _MAX_FILE_BYTES), "image exceeds byte budget")
    _require(size >= 3 * PAGE_BYTES and size % PAGE_BYTES == 0, "image file length or page alignment")


def decode(data, *, max_bytes=DEFAULT_MAX_BYTES):
    """Report on a stable, already-clean bytes-like image, or raise DecodeError."""
    view = memoryview(data).cast("B")
    _check_size(len(view), max_bytes)

    def read_page(page_id):
        offset = page_id * PAGE_BYTES
        return view[offset:offset + PAGE_BYTES]

    return _verify(read_page, len(view))


def verify_file(path, *, max_bytes=DEFAULT_MAX_BYTES, observe=None):
    """Verify a clean offline file; optionally visit validated leaf records in tree order.

    observe receives (tree kind, owner, key, decoded catalog record or table
    values, raw payload). Index entries have a (key bytes, RowId) key and no
    separate decoded value. The visitor does not alter structural validation.
    """
    path = Path(path)
    _require(stat.S_ISREG(path.lstat().st_mode), "image must be a regular file, not a symlink")
    journal = path.with_name(path.name + ".gsjournal")

    def require_no_journal():
        try:
            journal.lstat()
        except FileNotFoundError:
            return
        raise DecodeError("journal sidecar present; a clean image is required")

    require_no_journal()
    with path.open("rb", buffering=0) as file:
        info = os.fstat(file.fileno())
        _require(stat.S_ISREG(info.st_mode), "image must be a regular file")
        _check_size(info.st_size, max_bytes)

        def read_page(page_id):
            file.seek(page_id * PAGE_BYTES)
            data = file.read(PAGE_BYTES)
            _require(len(data) == PAGE_BYTES, f"short image read on page {page_id}")
            return memoryview(data)

        result = _verify(read_page, info.st_size, observe)
        after = os.fstat(file.fileno())
        _require((info.st_size, info.st_mtime_ns, info.st_ctime_ns) ==
                 (after.st_size, after.st_mtime_ns, after.st_ctime_ns), "image changed during verification")
        require_no_journal()
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("--max-bytes", type=int, default=DEFAULT_MAX_BYTES,
                        help="fail closed above this image size (default: %(default)s)")
    args = parser.parse_args()
    try:
        report = verify_file(args.image, max_bytes=args.max_bytes)
    except DecodeError as error:
        print(f"image rejected ({error.status}): {error}", file=sys.stderr)
        return 1
    except OSError as error:
        print(f"image unavailable: {error}", file=sys.stderr)
        return 1
    print(json.dumps(asdict(report), sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
