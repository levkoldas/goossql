"""Independent format-1 oracle, specified by PDF sections 15, 30 and 31.

This is validation code, not an engine or a production parser. Its CRC32C table
is derived independently from the polynomial in RFC 3720 Appendix B.4:
https://www.rfc-editor.org/rfc/rfc3720#appendix-B.4
It costs O(n) time and O(256) table space. Explicit-endian struct operations
(https://docs.python.org/3/library/struct.html) occur only after bounds checks.
Slotted coverage uses sorted intervals: O(s log s) time, O(s) space, no bitmap.
Row directory validation is O(fields), field location O(1); full scalar decoding
and ordered-key encoding/decoding are O(payload bytes + fields) time/space.
"""

from dataclasses import dataclass
import math
import struct

PAGE_BYTES = 4096
HEADER_BYTES = 64
NULL_PAGE = (1 << 64) - 1
OBJECT_ID_EXHAUSTED = (1 << 64) - 2
BIGINT_MIN = -(1 << 63)
BIGINT_MAX = (1 << 63) - 1
TIMESTAMP_MIN = -62135596800000000
TIMESTAMP_MAX = 253402300799999999
MAX_ROW_FIELDS = 1024
MAX_ROW_BYTES = 32 * 1024 * 1024
MAX_SCALAR_BYTES = 16 * 1024 * 1024
CORRUPT = 1013
FORMAT_UNSUPPORTED = 1014
BOOLEAN, BIGINT, DOUBLE, DECIMAL, TEXT, BLOB, DATE, TIMESTAMP = range(1, 9)
IDENTITY, STATE, INTERNAL, LEAF, OVERFLOW, FREE_TRUNK, FREE = range(1, 8)
TABLE_TREE, INDEX_TREE, CATALOG_TREE = range(1, 4)
_HEADER = struct.Struct("<4sHHQQQIIHHHHQQ")


class DecodeError(ValueError):
    def __init__(self, message, status=CORRUPT):
        super().__init__(message)
        self.status = status


def _require(condition, message, status=CORRUPT):
    if not condition:
        raise DecodeError(message, status)


def valid_object_id(value):
    return 16 <= value < OBJECT_ID_EXHAUSTED


def _span(data, offset, width):
    _require(0 <= offset <= len(data) and 0 <= width <= len(data) - offset,
             "truncated or invalid span")
    return memoryview(data)[offset:offset + width]


def _unpack(fmt, data, offset=0):
    codec = struct.Struct(fmt)
    return codec.unpack(_span(data, offset, codec.size))


def _crc_table():
    table = []
    for byte in range(256):
        remainder = byte
        for _ in range(8):
            remainder = (remainder >> 1) ^ (0x82F63B78 if remainder & 1 else 0)
        table.append(remainder)
    return tuple(table)


_CRC_TABLE = _crc_table()


def crc32c(data):
    state = 0xFFFFFFFF
    for byte in data:
        state = _CRC_TABLE[(state ^ byte) & 255] ^ (state >> 8)
    return state ^ 0xFFFFFFFF


def page_checksum(data):
    _require(len(data) == PAGE_BYTES, "page size")
    # Deliberately construct the logical checksum input rather than duplicating
    # the production streaming implementation.
    return crc32c(bytes(data[:32]) + bytes(4) + bytes(data[36:]))


def seal_page(data):
    result = bytearray(data)
    struct.pack_into("<I", result, 32, page_checksum(result))
    return bytes(result)


@dataclass(frozen=True)
class Header:
    type_id: int = FREE
    page_id: int = 2
    owner_id: int = 1
    sequence: int = 0
    flags: int = 0
    lower: int = 0
    upper: int = 0
    item_count: int = 0
    level: int = 0
    auxiliary_zero: int = NULL_PAGE
    auxiliary_one: int = NULL_PAGE


def decode_common_page(data, physical_page_id, committed_sequence):
    """Validate the common header, not identity digest, cells or graph reachability."""
    _require(len(data) == PAGE_BYTES, "page size")
    (magic, kind, header_size, page_id, owner, sequence, checksum, flags,
     lower, upper, count, level, aux0, aux1) = _HEADER.unpack_from(data)
    _require(magic == b"GSPG", "page magic")
    _require(checksum == page_checksum(data), "page checksum")
    _require(header_size == HEADER_BYTES, "header revision", FORMAT_UNSUPPORTED)
    _require(kind in range(1, 8), "page kind", FORMAT_UNSUPPORTED)
    tree = kind in (INTERNAL, LEAF)
    _require(flags in (TABLE_TREE, INDEX_TREE, CATALOG_TREE) if tree else flags == 0,
             "page flags", FORMAT_UNSUPPORTED)
    _require(page_id != NULL_PAGE and page_id == physical_page_id, "physical page ID")
    _require(sequence <= committed_sequence, "future page sequence")
    _require((page_id == 0 and sequence == 0) if kind == IDENTITY else
             page_id == 1 if kind == STATE else page_id >= 2, "reserved page ID")
    pointer = lambda value: value == NULL_PAGE or (value >= 2 and value != page_id)
    if tree:
        _require(owner == 1 if flags == CATALOG_TREE else valid_object_id(owner),
                 "tree owner")
        _require(lower == 64 + count * 4 and lower <= upper <= PAGE_BYTES,
                 "slot boundaries")
        if kind == LEAF:
            _require(level == 0 and pointer(aux0) and pointer(aux1), "leaf metadata")
        else:
            _require(level > 0 and aux0 != NULL_PAGE and pointer(aux0) and
                     aux1 == NULL_PAGE, "internal metadata")
    else:
        _require(lower == upper == level == 0, "non-tree boundaries")
        if kind == OVERFLOW:
            _require(owner == 1 or valid_object_id(owner), "overflow owner")
            _require(count <= 4032 and pointer(aux0), "overflow metadata")
            _require(valid_object_id(aux1) if owner == 1 else 1 <= aux1 <= BIGINT_MAX,
                     "overflow owning identity")
        else:
            _require(owner == 1 and aux1 == NULL_PAGE, "system metadata")
            if kind == FREE_TRUNK:
                _require(count <= 504 and pointer(aux0), "free trunk metadata")
            else:
                _require(count == 0 and aux0 == NULL_PAGE, "unused metadata")
    return Header(kind, page_id, owner, sequence, flags, lower, upper, count,
                  level, aux0, aux1)


def encode_common_page(header, payload=None):
    """Reference fixture encoder; payload is the complete 4032-byte page body."""
    if payload is None:
        payload = bytes(PAGE_BYTES - HEADER_BYTES)
    _require(len(payload) == PAGE_BYTES - HEADER_BYTES, "page body size")
    result = _HEADER.pack(b"GSPG", header.type_id, HEADER_BYTES, header.page_id,
                          header.owner_id, header.sequence, 0, header.flags,
                          header.lower, header.upper, header.item_count,
                          header.level, header.auxiliary_zero, header.auxiliary_one) + bytes(payload)
    result = seal_page(result)
    decode_common_page(result, header.page_id, header.sequence)
    return result


def decode_slotted_intervals(data):
    """Return slot-order (offset,length) pairs after exact packed-range coverage.

    This intentionally does not validate checksums or semantic cell contents.
    """
    _require(len(data) == PAGE_BYTES, "page size")
    kind, = _unpack("<H", data, 4)
    flags, = _unpack("<I", data, 36)
    lower, upper, count = _unpack("<HHH", data, 40)
    _require(kind in (INTERNAL, LEAF), "slotted page kind")
    _require(flags in (TABLE_TREE, INDEX_TREE, CATALOG_TREE), "tree flags", FORMAT_UNSUPPORTED)
    _require(lower == 64 + 4 * count and lower <= upper <= PAGE_BYTES, "slot boundaries")
    minimum = 12 if kind == INTERNAL else 16 if flags == INDEX_TREE else 32
    slots = tuple(struct.iter_unpack("<HH", _span(data, 64, count * 4)))
    ranges = []
    for start, length in slots:
        _require(length >= minimum and upper <= start <= PAGE_BYTES and
                 length <= PAGE_BYTES - start, "cell span")
        ranges.append((start, start + length))
    cursor = upper
    for start, end in sorted(ranges):
        _require(start == cursor, "overlapping cells or packed-region gap")
        cursor = end
    _require(cursor == PAGE_BYTES, "incomplete packed region")
    return slots


@dataclass(frozen=True)
class TypeDescriptor:
    type_id: int
    precision: int = 0
    scale: int = 0
    collation_id: int = 0

    def __post_init__(self):
        _require(self.type_id in range(1, 9), "type ID", FORMAT_UNSUPPORTED)
        if self.type_id == DECIMAL:
            _require(1 <= self.precision <= 18 and 0 <= self.scale <= self.precision,
                     "decimal metadata")
        else:
            _require(self.precision == self.scale == 0, "nondecimal metadata")
        _require(self.collation_id == (1 if self.type_id == TEXT else 0),
                 "collation ID", FORMAT_UNSUPPORTED)

    def encode(self):
        return struct.pack("<HBBI", self.type_id, self.precision, self.scale, self.collation_id)


def decode_type_descriptor(data):
    _require(len(data) == 8, "type descriptor width")
    return TypeDescriptor(*_unpack("<HBBI", data))


def decode_scalar(data, descriptor):
    """Decimal values are exact signed coefficients, not binary floats."""
    kind = descriptor.type_id
    widths = {BOOLEAN: 1, BIGINT: 8, DOUBLE: 8, DECIMAL: 8, DATE: 4, TIMESTAMP: 8}
    if kind in widths:
        _require(len(data) == widths[kind], "scalar width")
    if kind == BOOLEAN:
        _require(data[0] in (0, 1), "boolean domain")
        return bool(data[0])
    if kind in (BIGINT, DECIMAL, TIMESTAMP):
        value, = _unpack("<q", data)
        if kind == DECIMAL:
            _require(abs(value) < 10 ** descriptor.precision, "decimal domain")
        if kind == TIMESTAMP:
            _require(TIMESTAMP_MIN <= value <= TIMESTAMP_MAX, "timestamp domain")
        return value
    if kind == DOUBLE:
        value, = _unpack("<d", data)
        _require(math.isfinite(value), "nonfinite double")
        # Scalar storage boundaries normalize zero (§10/registry scalar.DOUBLE).
        # Ordered keys additionally require exact re-encoding in decode_key.
        return 0.0 if value == 0 else value
    if kind == DATE:
        value, = _unpack("<I", data)
        _require(value <= 3652058, "date domain")
        return value
    _require(len(data) <= MAX_SCALAR_BYTES, "scalar length")
    if kind == TEXT:
        try:
            return bytes(data).decode("utf-8", "strict")
        except UnicodeDecodeError as error:
            raise DecodeError("invalid UTF-8") from error
    return bytes(data)


def encode_scalar(value, descriptor):
    kind = descriptor.type_id
    if kind == TEXT:
        _require(isinstance(value, str), "TEXT requires str")
        try:
            encoded = value.encode("utf-8", "strict")
        except UnicodeEncodeError as error:
            raise DecodeError("invalid Unicode scalar") from error
    elif kind == BLOB:
        _require(isinstance(value, (bytes, bytearray, memoryview)), "BLOB requires bytes")
        encoded = bytes(value)
    elif kind == DOUBLE:
        _require(isinstance(value, (int, float)) and math.isfinite(value), "double domain")
        encoded = struct.pack("<d", 0.0 if value == 0 else value)
    else:
        _require(isinstance(value, int), "integer scalar required")
        if kind == BOOLEAN:
            _require(value in (0, 1), "boolean domain")
        elif kind == DATE:
            _require(0 <= value <= 3652058, "date domain")
        else:
            _require(BIGINT_MIN <= value <= BIGINT_MAX, "signed integer domain")
        encoded = struct.pack("<B" if kind == BOOLEAN else "<I" if kind == DATE else "<q", value)
    decode_scalar(encoded, descriptor)
    return encoded


@dataclass(frozen=True)
class RowDirectory:
    offsets: tuple
    nulls: tuple
    values: bytes

    def field(self, index):
        if self.nulls[index]:
            return None
        return self.values[self.offsets[index]:self.offsets[index + 1]]


def decode_row_directory(data):
    _require(len(data) <= MAX_ROW_BYTES, "row length limit")
    count, reserved, value_bytes = _unpack("<HHI", data)
    _require(reserved == 0, "row reserved word")
    _require(count <= MAX_ROW_FIELDS, "row field count limit")
    directory_bytes = 4 * (count + 1)
    bitmap_bytes = (count + 7) // 8
    values_start = 8 + directory_bytes + bitmap_bytes
    _require(values_start <= len(data) and value_bytes == len(data) - values_start,
             "row length")
    offsets = tuple(item[0] for item in struct.iter_unpack("<I", _span(data, 8, directory_bytes)))
    _require(offsets[0] == 0 and offsets[-1] == value_bytes, "terminal row offsets")
    _require(all(a <= b for a, b in zip(offsets, offsets[1:])), "decreasing row offsets")
    bitmap = _span(data, 8 + directory_bytes, bitmap_bytes)
    if count % 8:
        _require(bitmap[-1] >> (count % 8) == 0, "unused null bits")
    nulls = tuple(bool(bitmap[i // 8] & (1 << (i % 8))) for i in range(count))
    _require(all(not null or offsets[i] == offsets[i + 1] for i, null in enumerate(nulls)),
             "nonempty NULL span")
    return RowDirectory(offsets, nulls, bytes(data[values_start:]))


def decode_row(data, descriptors):
    directory = decode_row_directory(data)
    _require(len(directory.nulls) == len(descriptors), "layout field count")
    return tuple(None if directory.nulls[i] else decode_scalar(directory.field(i), descriptor)
                 for i, descriptor in enumerate(descriptors))


def encode_row(values, descriptors):
    _require(len(values) == len(descriptors) <= 65535, "layout field count")
    offsets = [0]
    bitmap = bytearray((len(values) + 7) // 8)
    payload = bytearray()
    for i, (value, descriptor) in enumerate(zip(values, descriptors)):
        if value is None:
            bitmap[i // 8] |= 1 << (i % 8)
        else:
            payload.extend(encode_scalar(value, descriptor))
        offsets.append(len(payload))
    return (struct.pack("<HHI", len(values), 0, len(payload)) +
            b"".join(struct.pack("<I", offset) for offset in offsets) + bitmap + payload)


@dataclass(frozen=True)
class KeyTerm:
    descriptor: TypeDescriptor
    descending: bool = False


def _complement(data):
    return bytes(byte ^ 255 for byte in data)


def encode_key(values, terms, row_id=None):
    _require(len(values) == len(terms), "key term count")
    result = bytearray()
    for value, term in zip(values, terms):
        if value is None:
            encoded = b"\x02"
        else:
            descriptor = term.descriptor
            kind = descriptor.type_id
            scalar = encode_scalar(value, descriptor)
            if kind in (TEXT, BLOB):
                payload = scalar.replace(b"\0", b"\0\xff") + b"\0\0"
            elif kind == DOUBLE:
                bits = int.from_bytes(scalar, "little")
                bits = bits ^ ((1 << 64) - 1 if bits >> 63 else 1 << 63)
                payload = bits.to_bytes(8, "big")
            elif kind in (BIGINT, DECIMAL, TIMESTAMP):
                payload = (int.from_bytes(scalar, "little") ^ (1 << 63)).to_bytes(8, "big")
            else:
                payload = scalar[::-1]
            encoded = b"\x01" + payload
        result.extend(_complement(encoded) if term.descending else encoded)
    _require(len(result) <= 1024, "logical key too long")
    if row_id is not None:
        _require(1 <= row_id <= BIGINT_MAX, "row ID domain")
        result.extend(struct.pack(">Q", row_id))
    return bytes(result)


def decode_key(data, terms, with_row_id=False):
    _require(len(data) <= 1024 + (8 if with_row_id else 0), "key too long")
    position = 0
    values = []
    for term in terms:
        mask = 255 if term.descending else 0
        def take():
            nonlocal position
            _require(position < len(data), "truncated key")
            value = data[position] ^ mask
            position += 1
            return value
        marker = take()
        _require(marker in (1, 2), "key null marker")
        if marker == 2:
            values.append(None)
            continue
        kind = term.descriptor.type_id
        if kind in (TEXT, BLOB):
            payload = bytearray()
            while True:
                byte = take()
                if byte:
                    payload.append(byte)
                    continue
                escape = take()
                _require(escape in (0, 255), "noncanonical key escape")
                if escape == 0:
                    break
                payload.append(0)
            scalar = bytes(payload)
        else:
            width = 1 if kind == BOOLEAN else 4 if kind == DATE else 8
            payload = bytes(take() for _ in range(width))
            bits = int.from_bytes(payload, "big")
            if kind == DOUBLE:
                bits ^= (1 << 63) if bits >> 63 else (1 << 64) - 1
            elif kind in (BIGINT, DECIMAL, TIMESTAMP):
                bits ^= 1 << 63
            scalar = bits.to_bytes(width, "little")
        values.append(decode_scalar(scalar, term.descriptor))
    row_id = None
    if with_row_id:
        row_id, = _unpack(">Q", data, position)
        position += 8
        _require(1 <= row_id <= BIGINT_MAX, "row ID domain")
    _require(position == len(data), "trailing key bytes")
    _require(encode_key(values, terms, row_id) == bytes(data), "noncanonical key")
    return (tuple(values), row_id) if with_row_id else tuple(values)
