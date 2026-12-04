#!/usr/bin/env python3
"""Check exact deterministic published bytes using independent Python hashlib."""
import hashlib
import struct
import subprocess
import sys


def main():
    result = subprocess.run(sys.argv[1:], check=True, capture_output=True, text=True)
    records = {}
    for line in result.stdout.splitlines():
        if line.startswith(("BACKUP_IMAGE ", "BACKUP_MANIFEST ")):
            key, value = line.split(maxsplit=1)
            if key in records:
                raise AssertionError(f"duplicate {key}")
            records[key] = bytes.fromhex(value)
    image = records["BACKUP_IMAGE"]
    manifest = records["BACKUP_MANIFEST"]
    assert len(manifest) == 160 and manifest[:8] == b"GSBAK001"
    assert struct.unpack_from("<II", manifest, 8) == (1, 0)
    assert manifest[16:32] == bytes([33]) * 16
    assert manifest[32:48] == image[80:96] != manifest[16:32]
    assert struct.unpack_from("<Q", manifest, 48)[0] == struct.unpack_from("<Q", image, 4096 + 64)[0]
    assert manifest[56:80] == image[72:80] + image[96:112]
    assert manifest[80:96] == image[112:128]
    assert struct.unpack_from("<Q", manifest, 96)[0] == len(image) == 12288
    assert manifest[104:136] == hashlib.sha256(image).digest()
    assert manifest[136:] == bytes(24)
    # Independent physical checks: checksum polynomial/offset and physical IDs.
    for page_id in range(3):
        page = bytearray(image[page_id * 4096:(page_id + 1) * 4096])
        assert page[:4] == b"GSPG" and struct.unpack_from("<Q", page, 8)[0] == page_id
        expected = struct.unpack_from("<I", page, 32)[0]
        page[32:36] = bytes(4)
        crc = 0xFFFFFFFF
        for byte in page:
            crc ^= byte
            for _ in range(8):
                crc = (crc >> 1) ^ (0x82F63B78 if crc & 1 else 0)
        assert crc ^ 0xFFFFFFFF == expected
    print("backup manifest: independent SHA-256, identity, length, registry and CRC32C verified")


if __name__ == "__main__":
    main()
