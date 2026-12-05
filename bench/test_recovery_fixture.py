#!/usr/bin/env python3
"""Independent envelope/state checks and native read-only refusal, not qualification."""
import ctypes
import errno
import hashlib
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from validation.decoder import journal as journal_codec, page, registry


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


def reject(log, uuid, reason):
    try:
        journal_codec.decode(log, uuid)
    except page.DecodeError as error:
        assert error.status == page.CORRUPT and reason in str(error)
    else:
        raise AssertionError("independent journal decoder accepted corrupt input")


def readonly_refuses(shell, main_file, journal, image, log):
    directory = main_file.parent
    names = set(directory.iterdir())
    inodes = [path.stat().st_ino for path in (main_file, journal)]
    result = subprocess.run([shell, "--read-only", "--json", main_file, "-"],
                            input=b"SELECT 1;\n", capture_output=True, timeout=15)
    assert result.returncode == 4 and result.stdout == b"", result
    assert result.stderr.startswith(b"shell: initialize/open: category=1015 "), result.stderr
    assert main_file.read_bytes() == image and journal.read_bytes() == log
    assert inodes == [path.stat().st_ino for path in (main_file, journal)]
    after = set(directory.iterdir())
    assert names <= after <= names | {main_file.with_name(main_file.name + ".gslock")}, after


def main():
    library = ctypes.CDLL(str(Path(sys.argv[1]).resolve()))
    shell = Path(sys.argv[2]).resolve()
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
            uuid = bytes(range(16))
            envelope = journal_codec.decode(log, uuid)
            assert envelope == journal_codec.Journal(len(original), sequence, sequence + 1, 1,
                                                     len(image) if committed else None)
            assert log[4112:8208] == original[4096:8192]
            readonly_refuses(shell, main_file, journal, image, log)
            reject(log, bytes(16), "identity mismatch")
            bad_body = bytearray(log)
            bad_body[4112] ^= 1
            reject(bad_body, uuid, "SHA-256 mismatch")
            if committed:
                marker_offset = len(log) - page.PAGE_BYTES
                for short in (1, 76, page.PAGE_BYTES - 1):
                    assert not journal_codec.decode(log[:marker_offset + short], uuid).committed
                torn = bytearray(log)
                torn[marker_offset + 8] ^= 1
                assert not journal_codec.decode(torn, uuid).committed
                struct.pack_into("<I", torn, marker_offset + 72, journal_codec.frame_crc(torn[marker_offset:], 72))
                reject(torn, uuid, "contradictory checksum-valid")
                reject(log + log[marker_offset:], uuid, "extra marker payload")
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
    print("Recovery fixture CRC/SHA, torn state, committed sequence and exclusive outputs passed.")
    print("Native read-only open returned RECOVERY_REQUIRED without changing either file for PREPARED and COMMITTED journals.")


if __name__ == "__main__":
    main()
