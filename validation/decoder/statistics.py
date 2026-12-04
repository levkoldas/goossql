"""Independent current statistics-revision-2 decoder.

Explicit-endian codecs: https://docs.python.org/3/library/struct.html .
O(payload bytes + MCV entries squared) validation, O(payload bytes) storage;
MCV entries are bounded at 256. No historical-format fallback is accepted.
Run the real storage fixture and decode its emitted persisted payload with:
python3 -m validation.decoder.statistics build/tests/administrative_analyze
"""

import json
import struct
import subprocess
import sys

from .page import (BIGINT, BLOB, BIGINT_MAX, TypeDescriptor, _require, _span,
                   _unpack, decode_row, decode_row_directory, decode_scalar,
                   decode_type_descriptor)


def items(data, maximum):
    count, = _unpack("<I", data)
    _require(count <= maximum, "list count")
    offset = 4
    result = []
    for _ in range(count):
        length, = _unpack("<I", data, offset)
        offset += 4
        result.append(bytes(_span(data, offset, length)))
        offset += length
    _require(offset == len(data), "list trailing bytes")
    return result


def cardinality(sample, distinct, singletons):
    return (0 <= singletons <= distinct <= sample and
            (sample == distinct if distinct == singletons else
             distinct - singletons <= sample - distinct))


def typed_default(data, expected):
    _require(len(data) >= 24, "typed default header")
    descriptor = decode_type_descriptor(data[:8])
    null = data[8]
    length, = _unpack("<Q", data, 16)
    _require(descriptor == expected and null == 0 and data[9:16] == bytes(7),
             "nonnull matching typed default")
    _require(length == len(data) - 24, "typed default length")
    return decode_scalar(data[24:], descriptor)


def column(data, sampled):
    _require(len(data) >= 64, "column statistics header")
    identity, = _unpack("<Q", data)
    descriptor = decode_type_descriptor(data[8:16])
    nulls, distinct, singletons = _unpack("<QQQ", data, 16)
    _require(0 < identity < (1 << 64) - 1 and nulls <= sampled and
             cardinality(sampled - nulls, distinct, singletons), "column counts")
    offset = 40
    parts = []
    for _ in range(4):
        length, = _unpack("<I", data, offset)
        offset += 4
        parts.append(bytes(_span(data, offset, length)))
        offset += length
    _require(offset == len(data), "column trailing bytes")
    minimum = typed_default(parts[0], descriptor) if parts[0] else None
    maximum = typed_default(parts[1], descriptor) if parts[1] else None
    _require((minimum is None) == (maximum is None), "paired bounds")
    _require((distinct == 0) == (minimum is None), "empty distinct bounds")
    if minimum is not None:
        _require(minimum <= maximum, "ordered bounds")
    common = []
    frequency_sum = 0
    for entry in items(parts[2], 256):
        _require(len(entry) >= 32, "MCV entry")
        frequency, = _unpack("<Q", entry, len(entry) - 8)
        value = typed_default(entry[:-8], descriptor)
        _require(value not in [old[0] for old in common] and frequency > 0,
                 "distinct positive MCV")
        frequency_sum += frequency
        common.append((value, frequency))
    histogram = [typed_default(entry, descriptor) for entry in items(parts[3], 256)]
    _require(len(common) <= distinct and len(histogram) <= distinct and
             frequency_sum <= sampled - nulls, "MCV/histogram counts")
    _require(all(a < b for a, b in zip(histogram, histogram[1:])), "histogram order")
    return {"id": identity, "descriptor": descriptor, "nulls": nulls,
            "distinct": distinct, "singletons": singletons, "minimum": minimum,
            "maximum": maximum, "mcv": common, "histogram": histogram}


def decode_statistics(data):
    total, sampled, columns_blob, metadata = decode_row(data, [
        TypeDescriptor(BIGINT), TypeDescriptor(BIGINT),
        TypeDescriptor(BLOB), TypeDescriptor(BLOB)])
    _require(all(value is not None for value in (total, sampled, columns_blob, metadata)),
             "nonnull statistics row")
    _require(0 <= sampled <= total, "table population")
    header = _unpack("<8sIIQQQQQII", metadata)
    magic, sampling, reserved, capacity, seed, logical, leaves, changes, count, zero = header
    _require(magic == b"GSSTAT02" and sampling == 1, "current statistics revision")
    _require(reserved == zero == 0 and capacity > 0 and sampled == min(total, capacity),
             "sampling metadata")
    _require(count <= 32768 and len(metadata) == 64 + count * 72 and
             (total != 0 or logical == 0), "metadata length/logical bytes")
    columns = [column(entry, sampled) for entry in items(columns_blob, 1024)]
    _require(len({entry["id"] for entry in columns}) == len(columns), "column identities")
    prefixes = []
    previous = None
    for index in range(count):
        (identity, terms, exact, population, sample, distinct, nulls, singletons,
         pages, byte_count) = _unpack("<QIIQQQQQQQ", metadata, 64 + index * 72)
        _require(16 <= identity < (1 << 64) - 1 and 1 <= terms <= 32 and exact in (0, 1),
                 "prefix identity/flags")
        _require(sample <= population <= BIGINT_MAX and exact == (sample == population) and
                 nulls <= sample and cardinality(sample, distinct, singletons) and
                 (population != 0 or byte_count == 0), "prefix population/counts")
        current = {"index": identity, "terms": terms, "exact": bool(exact),
                   "population": population, "sampled": sample, "distinct": distinct,
                   "nulls": nulls, "singletons": singletons, "leaf_pages": pages,
                   "logical_bytes": byte_count}
        if previous is None or previous["index"] != identity:
            _require(terms == 1 and (previous is None or previous["index"] < identity),
                     "sorted contiguous index prefixes")
        else:
            _require(terms == previous["terms"] + 1 and
                     all(current[key] == previous[key] for key in
                         ("population", "sampled", "leaf_pages", "logical_bytes")) and
                     distinct >= previous["distinct"] and nulls >= previous["nulls"],
                     "index prefix consistency")
        prefixes.append(current)
        previous = current
    return {"format_version": 2, "sampling_version": sampling, "total_rows": total,
            "sampled_rows": sampled, "capacity": capacity, "seed": seed,
            "logical_bytes": logical, "leaf_pages": leaves, "changes": changes,
            "columns": columns, "prefixes": prefixes}


def main():
    _require(len(sys.argv) == 2, "expected real fixture executable")
    output = subprocess.check_output([sys.argv[1]], text=True)
    lines = [line.partition("=")[2] for line in output.splitlines()
             if line.startswith("STATISTICS_HEX=")]
    _require(len(lines) == 1, "one persisted statistics payload")
    payload = bytes.fromhex(lines[0])
    result = decode_statistics(payload)
    _require(result["total_rows"] == 80 and result["sampled_rows"] == 8 and
             result["seed"] == 1999 and result["leaf_pages"] > 1, "physical scan summary")
    columns = {entry["id"]: entry for entry in result["columns"]}
    _require(len(columns) == 7 and columns[7]["minimum"] == columns[7]["maximum"] == 7 and
             columns[6]["maximum"] < 0, "production default/virtual decoder")
    partial, leading, composite = result["prefixes"]
    _require(partial["index"] == 17 and partial["population"] == partial["sampled"] == partial["distinct"] == 40,
             "independent partial index population")
    _require(leading["index"] == composite["index"] == 18 and leading["distinct"] == 2 and
             composite["distinct"] == 80 and all(entry["exact"] for entry in result["prefixes"]),
             "exact composite index census")
    directory = decode_row_directory(payload)
    metadata_start = len(payload) - len(directory.values) + directory.offsets[3]
    damaged = bytearray(payload)
    struct.pack_into("<I", damaged, metadata_start + 64 + 12, 0)
    try:
        decode_statistics(damaged)
    except ValueError:
        pass
    else:
        raise AssertionError("inconsistent exact label accepted")
    print(json.dumps({key: value for key, value in result.items() if key != "columns"},
                     sort_keys=True, separators=(",", ":")))


if __name__ == "__main__":
    main()
