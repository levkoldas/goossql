"""Independent current schema-expression codec (PDF §30; docs/catalog-format.md).

The wire oracle checks declarative trees, not SQL evaluation or catalog bindings.
Decoding is a forward pass, linear in node, edge and atom bytes. Returned nodes
and scalar values own their data; no input buffer is retained.
"""

from dataclasses import dataclass
import struct

from .page import (BIGINT, BLOB, BOOLEAN, DATE, DECIMAL, DOUBLE, NULL_PAGE, TEXT, TIMESTAMP,
                   DecodeError, FORMAT_UNSUPPORTED, TypeDescriptor, _require,
                   decode_scalar, decode_type_descriptor, valid_object_id)

LIMIT = 1011
MAX_NODES = 4096
MAX_DEPTH = 256
MAX_BYTES = 32 << 20
MAX_SCALAR_BYTES = 16 << 20
REVISION = 1
LITERAL, COLUMN, CAST, UNARY, BINARY, CASE, COALESCE, NULLIF, CALL = range(1, 10)
ROW, OLD, NEW = range(3)

_TREE = struct.Struct("<II")
_LENGTH = struct.Struct("<I")
_NODE = struct.Struct("<HH8sHHI")
_DEFAULT = struct.Struct("<8sB7sQ")
_COLUMN = struct.Struct("<QQH6s")
_OPERATOR = struct.Struct("<H")
_BUILTIN = struct.Struct("<HHIq")

_BOOL = TypeDescriptor(BOOLEAN)
_NUMERIC = (BIGINT, DOUBLE, DECIMAL)
_ARITHMETIC = (5, 6, 7, 8, 9)  # ADD, SUBTRACT, MULTIPLY, DIVIDE, REMAINDER
_COMPARISONS = (11, 12, 13, 14, 15, 16, 18)  # EQUAL through GREATER_EQUAL, IS DISTINCT
_NEGATE, _IS_NULL, _NOT, _AND, _OR = 10, 17, 19, 20, 21

# Signatures that don't depend on decimal metadata, optional arguments or an
# immediate. Tuples give argument tags followed by the result tag.
_FIXED_BUILTINS = {
    5: ((TEXT, BIGINT), (BLOB, BIGINT)),  # LENGTH
    6: ((TEXT, BIGINT), (BLOB, BIGINT)),  # OCTET_LENGTH
    7: ((TEXT, BIGINT, TEXT), (TEXT, BIGINT, BIGINT, TEXT),  # SUBSTRING
        (BLOB, BIGINT, BLOB), (BLOB, BIGINT, BIGINT, BLOB)),
    8: ((TEXT, TEXT, BIGINT), (BLOB, BLOB, BIGINT)),  # POSITION
    9: ((TEXT, TEXT),),  # LOWER
    10: ((TEXT, TEXT),),  # UPPER
    11: ((TEXT, TEXT),),  # TRIM
    12: ((TEXT, TEXT, TEXT, TEXT),),  # REPLACE
    13: ((TEXT, TEXT, TEXT),),  # CONCAT
    14: ((BLOB, TEXT),),  # HEX
    15: ((TEXT, BLOB),),  # UNHEX
    16: ((DATE, BIGINT, DATE),),  # DATE_ADD_DAYS
    17: ((DATE, DATE, BIGINT),),  # DATE_DIFF_DAYS
    18: ((TIMESTAMP, BIGINT, TIMESTAMP),),  # TIMESTAMP_ADD_MICROS
    19: ((TIMESTAMP, TIMESTAMP, BIGINT),),  # TIMESTAMP_DIFF_MICROS
    24: ((TEXT, BOOLEAN),),  # JSON_VALID
    25: ((TEXT, TEXT, BOOLEAN),),  # JSON_EXISTS
    26: ((TEXT, TEXT, TEXT),),  # JSON_TYPE
    27: ((TEXT, TEXT, TEXT),),  # JSON_QUERY
    28: ((TEXT, TEXT, TEXT),),  # JSON_VALUE_TEXT
    29: ((TEXT, TEXT, BIGINT),),  # JSON_VALUE_BIGINT
    30: ((TEXT, TEXT, DECIMAL),),  # JSON_VALUE_DECIMAL: metadata comes from the result
    31: ((TEXT, TEXT, DOUBLE),),  # JSON_VALUE_DOUBLE
    32: ((TEXT, TEXT, BOOLEAN),),  # JSON_VALUE_BOOLEAN
}
_ABS, _SIGN, _ROUND, _DECIMAL_DIV, _EXTRACT, _LIKE = 1, 2, 3, 4, 20, 22
_SPECIAL_BUILTINS = (_ABS, _SIGN, _ROUND, _DECIMAL_DIV, _EXTRACT, _LIKE)


@dataclass(frozen=True, slots=True)
class Node:
    opcode: int
    result_type: TypeDescriptor
    children: tuple[int, ...]
    value: int | float | str | bytes | None = None
    object_id: int | None = None
    column_id: int | None = None
    column_scope: int | None = None
    operator_id: int | None = None
    builtin_id: int | None = None
    immediate: int | None = None


@dataclass(frozen=True, slots=True)
class Expression:
    nodes: tuple[Node, ...]

    @property
    def root_index(self):
        return len(self.nodes) - 1

    @property
    def result_type(self):
        return self.nodes[-1].result_type


def decode_descriptor(data):
    """Read an eight-byte descriptor using the catalog/expression status contract."""
    _require(len(data) == 8, "type descriptor width")
    # Metadata outside the current descriptor vocabulary is unsupported here.
    try:
        return decode_type_descriptor(data)
    except DecodeError as error:
        if error.status == FORMAT_UNSUPPORTED:
            raise
        raise DecodeError(str(error), FORMAT_UNSUPPORTED) from error


def decode_default(data, expected=None):
    """Return the checked descriptor and its scalar, or None for typed NULL."""
    _require(len(data) >= _DEFAULT.size, "typed default header")
    raw_type, is_null, reserved, length = _DEFAULT.unpack_from(data)
    _require(is_null in (0, 1) and not any(reserved) and
             length == len(data) - _DEFAULT.size, "typed default framing")
    descriptor = decode_descriptor(raw_type)
    if is_null:
        _require(length == 0, "typed NULL carries a scalar payload")
        value = None
    else:
        _require(length <= MAX_SCALAR_BYTES, "typed default exceeds scalar size")
        value = decode_scalar(memoryview(data)[_DEFAULT.size:], descriptor)
    _require(expected is None or descriptor == expected, "typed default descriptor mismatch")
    return descriptor, value


def _operator_signature(opcode, operator, result, arguments):
    if opcode == UNARY:
        _require(operator in (_NEGATE, _IS_NULL, _NOT), "unassigned unary operator", FORMAT_UNSUPPORTED)
        source, = arguments
        if operator == _NEGATE:
            return source.type_id in _NUMERIC and result == source
        return result == _BOOL and (operator == _IS_NULL or source == _BOOL)

    left, right = arguments
    if operator in _ARITHMETIC:
        if left.type_id not in _NUMERIC or left.type_id != right.type_id:
            return False
        if left.type_id != DECIMAL:
            return result == left
        if operator in (8, 9):  # Decimal DIVIDE and REMAINDER have no ordinary operator signature.
            return False
        if operator == 7:
            scale = left.scale + right.scale
            precision = left.precision + right.precision
        else:
            scale = max(left.scale, right.scale)
            precision = max(left.precision - left.scale, right.precision - right.scale) + scale + 1
        return (result.type_id == DECIMAL and result.scale == scale and
                result.precision == min(precision, 18))
    if operator in _COMPARISONS:
        return (result == _BOOL and left.type_id == right.type_id and
                (left.type_id == DECIMAL or left == right))
    _require(operator in (_AND, _OR), "unassigned binary operator", FORMAT_UNSUPPORTED)
    return left == right == result == _BOOL


def _builtin_signature(function, immediate, result, arguments):
    types = tuple(arg.type_id for arg in arguments)
    result_tag = result.type_id
    if function in _FIXED_BUILTINS:
        return immediate == 0 and (*types, result_tag) in _FIXED_BUILTINS[function]
    if function in (_ABS, _SIGN):
        return (immediate == 0 and len(types) == 1 and types[0] in _NUMERIC and
                (result == arguments[0] if function == _ABS else result_tag == BIGINT))
    if function in (_ROUND, _DECIMAL_DIV):
        inputs = (DECIMAL,) if function == _ROUND else (DECIMAL, DECIMAL)
        return (types == inputs and 0 <= immediate <= 18 and result_tag == DECIMAL and
                result.precision == 18 and result.scale == immediate)
    if function == _EXTRACT:
        return result_tag == BIGINT and ((types == (DATE,) and 1 <= immediate <= 3) or
                                         (types == (TIMESTAMP,) and 1 <= immediate <= 7))
    return (function == _LIKE and result_tag == BOOLEAN and immediate in (0, 1) and
            types == (TEXT,) * (2 + immediate))


def _node(opcode, result, children, atom, nodes):
    _require(LITERAL <= opcode <= CALL, "unassigned expression opcode", FORMAT_UNSUPPORTED)
    count = len(children)
    if opcode == LITERAL:
        _require(count == 0, "literal arity")
        _, value = decode_default(atom, result)
        return Node(opcode, result, children, value=value)
    if opcode == COLUMN:
        _require(count == 0 and len(atom) == _COLUMN.size, "column shape")
        object_id, column_id, scope, reserved = _COLUMN.unpack(atom)
        _require(valid_object_id(object_id) and 1 <= column_id < NULL_PAGE, "column identity")
        _require(scope in (ROW, OLD, NEW) and not any(reserved),
                 "unassigned column scope or reserved bytes", FORMAT_UNSUPPORTED)
        return Node(opcode, result, children, object_id=object_id, column_id=column_id, column_scope=scope)
    if opcode == CAST:
        _require(count == 1 and len(atom) == 8, "cast shape")
        # This is a target descriptor, not proof that every non-NULL input can
        # be converted. Conversion errors are only evaluated at runtime.
        _require(decode_descriptor(atom) == result, "cast target descriptor mismatch")
        return Node(opcode, result, children)
    if opcode in (CASE, COALESCE, NULLIF):
        arity = (count >= 3 and count % 2 == 1 if opcode == CASE else
                 count >= 2 if opcode == COALESCE else count == 2)
        _require(not atom and arity, "branch shape")
        for ordinal, child in enumerate(children):
            condition = opcode == CASE and ordinal < count - 1 and ordinal % 2 == 0
            _require(nodes[child].result_type == (_BOOL if condition else result), "branch type or order")
        return Node(opcode, result, children)
    if opcode in (UNARY, BINARY):
        _require(count == (1 if opcode == UNARY else 2) and len(atom) == _OPERATOR.size,
                 "operator shape")
        operator, = _OPERATOR.unpack(atom)
        arguments = tuple(nodes[child].result_type for child in children)
        _require(_operator_signature(opcode, operator, result, arguments), "operator signature")
        return Node(opcode, result, children, operator_id=operator)
    _require(count <= 3 and len(atom) == _BUILTIN.size, "builtin shape")
    function, reserved, revision, immediate = _BUILTIN.unpack(atom)
    _require(reserved == 0 and revision == REVISION and
             (function in _FIXED_BUILTINS or function in _SPECIAL_BUILTINS),
             "unassigned builtin, revision or reserved bytes", FORMAT_UNSUPPORTED)
    arguments = tuple(nodes[child].result_type for child in children)
    _require(_builtin_signature(function, immediate, result, arguments), "builtin signature")
    return Node(opcode, result, children, builtin_id=function, immediate=immediate)


def decode(data):
    """Return an owned tree, preserving each node's wire child order."""
    view = memoryview(data)
    _require(_TREE.size <= len(view) <= MAX_BYTES, "expression byte size")
    count, root_index = _TREE.unpack_from(view)
    _require(1 <= count <= MAX_NODES and root_index == count - 1, "node count or root index")
    referenced = bytearray(count)
    depths, nodes = [], []
    offset = _TREE.size
    for index in range(count):
        _require(len(view) - offset >= _LENGTH.size, "truncated node length")
        length, = _LENGTH.unpack_from(view, offset)
        start = offset + _LENGTH.size
        offset = start + length
        _require(length >= _NODE.size and offset <= len(view), "invalid node length")
        opcode, flags, raw_type, child_count, reserved, atom_size = _NODE.unpack_from(view, start)
        _require(flags == reserved == 0, "unassigned node flags or reserved bytes", FORMAT_UNSUPPORTED)
        result = decode_descriptor(raw_type)
        children_start = start + _NODE.size
        atom_start = children_start + 4 * child_count
        _require(child_count <= MAX_NODES and atom_start + atom_size == offset, "node child or atom length")
        children = struct.unpack_from(f"<{child_count}I", view, children_start)
        depth = 1
        for child in children:
            _require(child < index and not referenced[child], "forward, self or aliased child")
            referenced[child] = 1
            depth = max(depth, depths[child] + 1)
        _require(depth <= MAX_DEPTH, "expression depth limit", LIMIT)
        depths.append(depth)
        nodes.append(_node(opcode, result, children, view[atom_start:offset], nodes))
    _require(offset == len(view) and referenced.find(b"\x00", 0, root_index) == -1,
             "trailing expression bytes or node unreachable from root")
    return Expression(tuple(nodes))
