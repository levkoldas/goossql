#!/usr/bin/env python3
"""Independent envelope/state and exclusive-output checks, not native qualification."""
import ctypes
import errno
import hashlib
from pathlib import Path
import struct
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from validation.decoder import page, registry


class Result(ctypes.Structure):
    _fields_ = [("error", ctypes.c_int), ("cleanup_error", ctypes.c_int)]


def original_database(sequence=0):
    data, _ = registry.registry_bytes()
    revisions = registry.constants("registry")
    identity = bytearray(4032)
    identity[:8] = b"GOOSESQL"
    struct.pack_into("<II", identity, 8, revisions["FORMAT_REVISION"], 4096)
    identity[16:32] = bytes(range(16))
    struct.pack_into("<IIII", identity, 32, *(revisions[name] for name in
                     ("SQL_REVISION", "CATALOG_REVISION", "KEY_REVISION", "CHECKSUM_REVISION")))
    identity[48:64] = hashlib.sha256(data).digest()[:16]
    state = bytearray(4032)
    struct.pack_into("<8Q", state, 0, sequence, 2, page.NULL_PAGE, 3, 16, 0, 0, 0)
    struct.pack_into("<I", state, 64, revisions["SQL_REVISION"])
    return (page.encode_common_page(page.Header(type_id=page.IDENTITY, page_id=0), identity)
            + page.encode_common_page(page.Header(type_id=page.STATE, page_id=1, sequence=sequence), state)
            + page.encode_common_page(page.Header(type_id=page.LEAF, page_id=2,
                flags=page.CATALOG_TREE, lower=64, upper=4096)))


def crc_at(data, offset):
    return page.crc32c(data[:offset] + bytes(4) + data[offset + 4:])


def main():
    library = ctypes.CDLL(str(Path(sys.argv[1]).resolve()))
    construct = library.bench_recovery_fixture
    construct.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int]
    construct.restype = Result
    verify = library.bench_recovery_fixture_verify
    verify.argtypes, verify.restype = construct.argtypes, Result
    temporary = ROOT / "build/tools/tmp"
    temporary.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="bench-recovery-", dir=temporary) as name:
        root = Path(name)
        sequence = 91
        original = original_database(sequence)
        source = root / "source.db"
        source.write_bytes(original)
        for committed in (False, True):
            main_file = root / f"case-{committed}.db"
            journal = Path(str(main_file) + ".gsjournal")
            result = construct(bytes(source), bytes(main_file), bytes(journal), committed)
            assert (result.error, result.cleanup_error) == (0, 0)
            image, log = main_file.read_bytes(), journal.read_bytes()
            assert source.read_bytes() == original and image[:4096] == original[:4096] and image[8192:] == original[8192:]
            assert len(log) == (20480 if committed else 16384)
            header, seal = log[:4096], log[12288:16384]
            assert header[:8] == b"GSJOUR01" and header[8:24] == bytes(range(16))
            assert struct.unpack_from("<5Q", header, 40) == (12288, sequence, sequence + 1, 1, 12288)
            assert struct.unpack_from("<I", header, 80)[0] == 4096
            assert struct.unpack_from("<I", header, 84)[0] == crc_at(header, 84) and not any(header[88:])
            assert struct.unpack_from("<QII", log, 4096) == (1, page.crc32c(original[4096:8192]), 0)
            assert log[4112:8208] == original[4096:8192] and not any(log[8208:12288])
            digest = hashlib.sha256(log[:12288]).digest()
            assert seal[:8] == b"GSPREP01" and seal[8:24] == header[24:40]
            assert struct.unpack_from("<QQ", seal, 24) == (12288, 1) and seal[40:72] == digest
            assert struct.unpack_from("<I", seal, 72)[0] == crc_at(seal, 72) and not any(seal[76:])
            if committed:
                marker = log[16384:]
                assert marker[:8] == b"GSCOMT01" and marker[8:24] == header[24:40] and marker[24:56] == digest
                assert struct.unpack_from("<QQ", marker, 56) == (sequence + 1, 12288)
                assert struct.unpack_from("<I", marker, 72)[0] == crc_at(marker, 72) and not any(marker[76:])
                decoded = page.decode_common_page(image[4096:8192], 1, sequence + 1)
                assert decoded.sequence == sequence + 1 and struct.unpack_from("<Q", image, 4160)[0] == sequence + 1
            else:
                try:
                    page.decode_common_page(image[4096:8192], 1, sequence + 1)
                except page.DecodeError as error:
                    assert error.status == page.CORRUPT
                else:
                    raise AssertionError("prepared fixture must require state-page undo")
                restored = image[:4096] + log[4112:8208] + image[8192:]
                assert restored == original
            repeated = construct(bytes(source), bytes(main_file), bytes(journal), committed)
            assert repeated.error == errno.EEXIST and main_file.read_bytes() == image and journal.read_bytes() == log
            pending = verify(bytes(source), bytes(main_file), bytes(journal), committed)
            assert pending.error == (errno.EEXIST if committed else errno.EINVAL)
            if not committed:
                main_file.write_bytes(restored)
            journal.unlink()
            verified = verify(bytes(source), bytes(main_file), bytes(journal), committed)
            assert (verified.error, verified.cleanup_error) == (0, 0)
            if committed:
                main_file.write_bytes(original)
                wrong_undo = verify(bytes(source), bytes(main_file), bytes(journal), 1)
                assert wrong_undo.error == errno.EINVAL
        damaged = root / "damaged.db"
        damaged.write_bytes(original[:4200])
        output = root / "rejected.db"
        rejected = construct(bytes(damaged), bytes(output), bytes(output) + b".gsjournal", 0)
        assert rejected.error == errno.EINVAL and not output.exists()
        source.write_bytes(original_database((1 << 64) - 1))
        exhausted = construct(bytes(source), bytes(output), bytes(output) + b".gsjournal", 1)
        assert exhausted.error == errno.EINVAL and not output.exists()
    print("Recovery fixture CRC/SHA, real torn-state undo, committed sequence, source preservation and exclusive outputs passed; no native qualification claim.")


if __name__ == "__main__":
    main()
