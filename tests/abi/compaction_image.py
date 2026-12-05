#!/usr/bin/env python3
"""Decode the pager's source bytes and the production compactor's published bytes."""
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from validation.decoder.image import decode
from validation.decoder.page import PAGE_BYTES


def main():
    result = subprocess.run([sys.argv[1], "--emit-images"], check=True, capture_output=True,
                            text=True, timeout=30)
    emitted = {"main": bytearray(), "dest": bytearray()}
    for line in result.stdout.splitlines():
        if line.startswith("COMPACTION_PAGE "):
            _, name, ordinal, raw = line.split()
            image = emitted[name]
            assert int(ordinal) == len(image) // PAGE_BYTES < 32, "missing or duplicate image page"
            page = bytes.fromhex(raw)
            assert len(page) == PAGE_BYTES
            image.extend(page)
    source, compact = (decode(emitted[name], max_bytes=32 * PAGE_BYTES) for name in ("main", "dest"))
    for report in (source, compact):
        assert (report.catalog_objects, report.tables, report.indexes) == (3, 1, 1)
        assert (report.table_rows, report.index_entries) == (8, 4)
        assert report.overflow_pages >= 8
    assert source.uuid == "3d" * 16 and compact.uuid != source.uuid
    assert compact.sequence == source.sequence and compact.registry_digest == source.registry_digest
    assert source.free_trunks > 0 and compact.free_trunks == compact.free_pages == 0
    assert compact.page_count < source.page_count
    print("independent image verifier: source and modeled compactor output preserve 8 rows, 4 index entries, both stored layouts, and overflow ownership")


if __name__ == "__main__":
    main()
