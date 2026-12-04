#!/usr/bin/env python3
"""Decode actual durable model-create output with the independent format oracle."""
import hashlib
from pathlib import Path
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from validation.decoder import page as p
from validation.decoder.registry import registry_bytes


def main():
    try:
        result = subprocess.run(sys.argv[1:], check=True, capture_output=True, text=True)
    except subprocess.CalledProcessError as error:
        sys.stdout.write(error.output)
        sys.stderr.write(error.stderr)
        raise
    records = [line.split(maxsplit=1)[1] for line in result.stdout.splitlines()
               if line.startswith("CREATE_IMAGE ")]
    assert len(records) == 1, "missing or duplicate durable creation image"
    image = bytes.fromhex(records[0])
    assert len(image) == 3 * p.PAGE_BYTES
    pages = [image[offset:offset + p.PAGE_BYTES]
             for offset in range(0, len(image), p.PAGE_BYTES)]
    identity, state, catalog = pages
    headers = [p.decode_common_page(page, index, 0)
               for index, page in enumerate(pages)]
    assert headers == [p.Header(type_id=p.IDENTITY, page_id=0),
                       p.Header(type_id=p.STATE, page_id=1),
                       p.Header(type_id=p.LEAF, page_id=2, flags=p.CATALOG_TREE,
                                lower=64, upper=4096)]
    registry, fields = registry_bytes()
    revision = lambda name: int(fields[f"revision.{name}"])
    assert identity[64:72] == b"GOOSESQL"
    assert struct.unpack_from("<II", identity, 72) == (revision("format"), 4096)
    assert struct.unpack_from("<IIII", identity, 96) == tuple(
        revision(name) for name in ("sql", "catalog", "key", "checksum"))
    assert identity[112:128] == hashlib.sha256(registry).digest()[:16]
    assert identity[128:] == bytes(4096 - 128)
    # Independently reproduce the model's seeded entropy stream; this is NOT a
    # native secure-random or power-loss qualification.
    entropy = bytearray()
    random = 1
    mask = (1 << 64) - 1
    for _ in range(16):
        random ^= (random << 13) & mask
        random ^= random >> 7
        random ^= (random << 17) & mask
        entropy.append(random & 255)
    assert identity[80:96] == entropy != bytes(16)
    assert struct.unpack_from("<8Q", state, 64) == (0, 2, p.NULL_PAGE, 3, 16, 0, 0, 0)
    assert struct.unpack_from("<I", state, 128) == (revision("sql"),)
    assert state[132:] == bytes(4096 - 132)
    assert not p.decode_slotted_intervals(catalog)
    assert catalog[64:] == bytes(4096 - 64)
    print("initial creation: independent headers, CRC32C, registry, UUID, state and empty catalog verified")


if __name__ == "__main__":
    main()
