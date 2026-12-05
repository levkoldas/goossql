"""Independent current catalog record oracle (PDF §30 and docs/catalog-format.md).

This validates one payload, not a catalog tree, reference graph, canonical SQL
or binding manifest against a parser. Field spans are relative to the input.
"""

import codecs
from dataclasses import dataclass
import struct
from types import MappingProxyType
from typing import Mapping

from . import schema_expression
from .page import (BIGINT_MAX, BOOLEAN, FORMAT_UNSUPPORTED, NULL_PAGE, DecodeError,
                   KeyTerm, TypeDescriptor, _require, _span, _unpack, valid_object_id)
from .statistics import decode_statistics

TABLE, INDEX, CONSTRAINT, VIEW, TRIGGER, STATS = range(1, 7)
_MAX_RECORD_BYTES = 32 * 1024 * 1024
_MAX_SQL_BYTES = 1024 * 1024
_MAX_NAME_BYTES = 1024
_MAX_COLUMNS = 1024
_MAX_OBJECTS = 4096
_MAX_LAYOUTS = 4096
_MAX_BINDINGS = 4096
_MAX_PATH = 256
_MAX_TERMS = 32
_NO_ID = NULL_PAGE
_BOOLEAN_TYPE = TypeDescriptor(BOOLEAN)
_ROW_SCOPE = (schema_expression.ROW,)
_WHEN_SCOPES = {1: (schema_expression.NEW,),
                2: (schema_expression.OLD, schema_expression.NEW),
                3: (schema_expression.OLD,)}
_COMMON = frozenset(range(1, 6))
_REQUIRED = {
    TABLE: _COMMON | {100, 101, 102, 103, 104, 105},
    INDEX: _COMMON | {110, 111, 112, 113, 114, 116},
    CONSTRAINT: _COMMON | {120, 121, 122, 123},
    VIEW: _COMMON | {130, 131, 132},
    TRIGGER: _COMMON | {140, 141, 143, 144},
    STATS: _COMMON | {150, 151, 152, 153},
}
_OPTIONAL = {INDEX: frozenset({115}), TRIGGER: frozenset({142})}


@dataclass(frozen=True, slots=True)
class TableStorage:
    root: int
    next_row_id: int
    visible: Mapping[int, TypeDescriptor]
    layouts: Mapping[int, tuple[TypeDescriptor, ...]]


@dataclass(frozen=True, slots=True)
class IndexStorage:
    root: int
    table_id: int
    terms: tuple[tuple[int | None, KeyTerm], ...]
    included: tuple[int, ...]


@dataclass(frozen=True)
class Record:
    kind: int
    object_id: int
    fields: Mapping[int, tuple[int, int]]
    storage: TableStorage | IndexStorage | None


def _current(condition, message):
    _require(condition, message, FORMAT_UNSUPPORTED)


def _fixed(fmt, data):
    _require(len(data) == struct.calcsize(fmt), "fixed field width")
    value, = _unpack(fmt, data)
    return value


def _column_id(value):
    return 0 < value < _NO_ID


def _object_reference(data):
    identity = _fixed("<Q", data)
    _require(valid_object_id(identity), "referenced ObjectId")
    return identity


def _root(data):
    root = _fixed("<Q", data)
    _require(3 <= root < NULL_PAGE, "root PageId")
    return root


def _text(data, maximum):
    _require(0 < len(data) <= maximum, "text width")
    try:
        text = codecs.decode(data, "utf-8", "strict")
    except UnicodeDecodeError as error:
        raise DecodeError("invalid UTF-8") from error
    _require("\0" not in text, "NUL in catalog text")
    return text


def _length_prefixed(data, offset):
    length, = _unpack("<I", data, offset)
    offset += 4
    return _span(data, offset, length), offset + length


def _items(data, maximum, minimum=0):
    count, = _unpack("<I", data)
    _require(minimum <= count <= maximum and count <= (len(data) - 4) // 4,
             "variable list count")
    offset = 4
    for _ in range(count):
        item, offset = _length_prefixed(data, offset)
        yield item
    _require(offset == len(data), "variable list trailing bytes")


def _ids(data, count, valid):
    _require(len(data) == 8 * count, "ID list width")
    ids = {}
    for (identity,) in struct.iter_unpack("<Q", data):
        _require(valid(identity) and identity not in ids, "invalid or duplicate ID")
        ids[identity] = None
    return tuple(ids)


def _id_list(data, maximum, valid):
    count, = _unpack("<I", data)
    _require(count <= maximum, "ID list count")
    return _ids(data[4:], count, valid)


def _dependencies(data):
    for item in _items(data, _MAX_OBJECTS):
        _require(len(item) == 24, "dependency width")
        target, column, access, reserved = _unpack("<QQII", item)
        _require(valid_object_id(target) and (column == _NO_ID or _column_id(column))
                 and access != 0, "dependency identity or empty access")
        _current((access & ~7) == 0 and reserved == 0, "dependency flags")


def _expression(data, expected, scopes):
    expression = schema_expression.decode(data)
    _require(expression.result_type == expected, "expression result type")
    for node in expression.nodes:
        _require(node.column_scope is None or node.column_scope in scopes,
                 "column scope is not permitted in this expression")


def _columns(data, *, view=False):
    columns = {}
    live_names = set()
    for item in _items(data, _MAX_COLUMNS, minimum=int(view)):
        _require(len(item) >= 36, "column header")
        identity, flags = _unpack("<QI", item)
        _require(_column_id(identity), "column ID")
        _current(flags in (0, 1), "column flags")
        descriptor = schema_expression.decode_descriptor(item[12:20])
        name_bytes, offset = _length_prefixed(item, 20)
        name = _text(name_bytes, _MAX_NAME_BYTES)
        default, offset = _length_prefixed(item, offset)
        generated, reserved = _unpack("<B3s", item, offset)
        _current(generated in (0, 1, 2) and reserved == b"\0" * 3,
                 "generation kind or flags")
        expression, end = _length_prefixed(item, offset + 4)
        _require(end == len(item) and bool(generated) == bool(expression)
                 and not (generated and default), "column payload shape")
        if default:
            schema_expression.decode_default(default, expected=descriptor)
        if expression:
            _expression(expression, descriptor, _ROW_SCOPE)
        if view:
            _require(not (flags or generated or default), "view output column shape")
        _require(identity not in columns and (flags or name not in live_names),
                 "duplicate column ID or live name")
        if not flags:
            live_names.add(name)
        columns[identity] = (flags, generated, descriptor)
    return columns


def _layouts(data, columns, current):
    physical = {identity for identity, (_, generated, _) in columns.items() if generated != 2}
    current_fields = {identity for identity in physical if columns[identity][0] == 0}
    layouts = {}
    for item in _items(data, _MAX_LAYOUTS):
        version, count, reserved = _unpack("<IHH", item)
        _require(version != 0 and count <= _MAX_COLUMNS and len(item) == 8 + 8 * count,
                 "layout version or width")
        _current(reserved == 0, "layout flags")
        _require(version not in layouts, "duplicate layout version")
        fields = _ids(item[8:], count, physical.__contains__)
        if version == current:
            _require(set(fields) == current_fields, "current layout does not match live physical columns")
        layouts[version] = tuple(columns[identity][2] for identity in fields)
    _require(current in layouts, "current layout is absent")
    return MappingProxyType(layouts)


def _terms(data):
    terms = []
    for item in _items(data, _MAX_TERMS, minimum=1):
        _require(len(item) >= 16, "index term header")
        kind, direction, null_order, reserved = _unpack("<BBBB", item)
        _current(kind in (0, 1) and direction in (0, 1) and null_order == direction
                 and reserved == 0, "index term kind, ordering or flags")
        descriptor = schema_expression.decode_descriptor(item[4:12])
        payload, end = _length_prefixed(item, 12)
        _require(end == len(item), "index term trailing bytes")
        identity = None
        if kind == 0:
            identity = _fixed("<Q", payload)
            _require(_column_id(identity), "index term ColumnId")
        else:
            _expression(payload, descriptor, _ROW_SCOPE)
        terms.append((identity, KeyTerm(descriptor, bool(direction))))
    return tuple(terms)


def _constraint(data, kind, columns):
    if kind == 1:
        _require(not data, "NOT NULL definition must be empty")
    elif kind in (2, 3):
        _object_reference(data)
    elif kind == 4:
        _expression(data, _BOOLEAN_TYPE, _ROW_SCOPE)
    else:
        parent_table, parent_key, child_index = _unpack("<QQQ", data)
        _require(all(map(valid_object_id, (parent_table, parent_key, child_index))),
                 "foreign key ObjectIds")
        _require(len(data) >= 32, "foreign key definition width")
        parent_columns = _id_list(data[24:-4], _MAX_COLUMNS, _column_id)
        _require(parent_columns and len(parent_columns) == len(columns),
                 "foreign key column counts")
        delete, update, deferral, reserved = data[-4:]
        _current(delete <= 3 and update <= 3 and deferral <= 1 and reserved == 0,
                 "foreign key actions or flags")


def _manifest(data):
    paths = set()
    for item in _items(data, _MAX_BINDINGS):
        count, reserved = _unpack("<HH", item)
        _require(1 <= count <= _MAX_PATH and len(item) == 28 + 4 * count,
                 "binding path depth or item width")
        _current(reserved == 0, "binding flags")
        base = 4 + 4 * count
        target, column = _unpack("<QQ", item, base)
        _require(valid_object_id(target) and (column == _NO_ID or _column_id(column)),
                 "binding identity")
        schema_expression.decode_descriptor(item[base + 16:])
        path = bytes(item[4:base])
        _require(path not in paths, "duplicate binding path")
        paths.add(path)


def decode(data):
    """Check a current catalog payload and expose its spans and physical schema."""
    _require(16 <= len(data) <= _MAX_RECORD_BYTES, "catalog record width")
    data = memoryview(data)
    revision, kind, flags, identity = _unpack("<HHIQ", data)
    _current(revision == 1 and kind in _REQUIRED and flags == 0,
             "catalog revision, kind or flags")
    _require(valid_object_id(identity), "catalog ObjectId")
    required = _REQUIRED[kind]
    optional = _OPTIONAL.get(kind, ())
    spans = {}
    offset = 16
    previous = 0
    while offset < len(data):
        tag, flags, length = _unpack("<HHI", data, offset)
        _current((tag in required or tag in optional) and flags == 0,
                 "catalog field tag or flags")
        offset += 8
        _require(tag > previous and length <= len(data) - offset,
                 "catalog tag order or field width")
        spans[tag] = (offset, length)
        offset += length
        previous = tag
    _require(required <= spans.keys(), "missing required catalog field")

    def field(tag):
        start, length = spans[tag]
        return data[start:start + length]

    _text(field(1), _MAX_NAME_BYTES)
    _require(_fixed("<Q", field(2)) == identity - 15, "creation sequence")
    _current(_fixed("<I", field(3)) == 1, "SQL revision")
    _text(field(4), _MAX_SQL_BYTES)
    _dependencies(field(5))
    storage = None
    if kind == TABLE:
        root = _root(field(100))
        next_row_id = _fixed("<Q", field(101))
        _require(1 <= next_row_id <= BIGINT_MAX + 1, "next RowId")
        current = _fixed("<I", field(102))
        _require(current != 0, "current layout version")
        columns = _columns(field(103))
        layouts = _layouts(field(104), columns, current)
        visible = MappingProxyType({identity: descriptor for identity, (flags, _, descriptor)
                                   in columns.items() if flags == 0})
        storage = TableStorage(root, next_row_id, visible, layouts)
        _id_list(field(105), _MAX_OBJECTS, valid_object_id)
    elif kind == INDEX:
        table_id = _object_reference(field(110))
        root = _root(field(111))
        terms = _terms(field(112))
        _current(_fixed("<I", field(113)) in (0, 1), "uniqueness flags")
        owner = _fixed("<Q", field(114))
        _require(owner == _NO_ID or valid_object_id(owner), "owning constraint ObjectId")
        if 115 in spans:
            _expression(field(115), _BOOLEAN_TYPE, _ROW_SCOPE)
        included = _id_list(field(116), _MAX_COLUMNS, _column_id)
        _require({identity for identity, _ in terms}.isdisjoint(included),
                 "INCLUDE repeats a simple key column")
        storage = IndexStorage(root, table_id, terms, included)
    elif kind == CONSTRAINT:
        constraint = _fixed("<H", field(120))
        _current(constraint in range(1, 6), "constraint kind")
        _object_reference(field(121))
        columns = _id_list(field(122), _MAX_COLUMNS, _column_id)
        _constraint(field(123), constraint, columns)
    elif kind == VIEW:
        _columns(field(130), view=True)
        _manifest(field(131))
        _text(field(132), _MAX_SQL_BYTES)
    elif kind == TRIGGER:
        _object_reference(field(140))
        event = _fixed("<H", field(141))
        _current(event in _WHEN_SCOPES, "trigger event")
        if 142 in spans:
            _expression(field(142), _BOOLEAN_TYPE, _WHEN_SCOPES[event])
        _text(field(143), _MAX_SQL_BYTES)
        _manifest(field(144))
    else:
        _object_reference(field(150))
        _current(_fixed("<I", field(151)) == 2, "statistics revision")
        _fixed("<Q", field(152))
        decode_statistics(field(153))
    return Record(kind, identity, MappingProxyType(spans), storage)
