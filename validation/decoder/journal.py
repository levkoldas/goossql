"""Independent revision-3 PDF §18 journal oracle; never performs recovery.

Each frame is checked once. Hashing and CRCs take O(journal bytes) time and
O(1) scratch space beyond the input, with no before-image payload copies.
"""

from dataclasses import dataclass
import hashlib
import struct

from .page import DecodeError, PAGE_BYTES, crc32c

RECORD_BYTES = 16 + PAGE_BYTES
MAX_FILE_BYTES = (1 << 63) - 1
MAX_SHA256_BYTES = (1 << 61) - 1
_HEADER = struct.Struct("<5QII")
_RECORD = struct.Struct("<QII")
_SEAL = struct.Struct("<QQ32sI")
_MARKER = struct.Struct("<32sQQI")


@dataclass(frozen=True)
class Journal:
    original_bytes: int
    original_sequence: int
    proposed_sequence: int
    records: int
    final_bytes: int | None

    @property
    def committed(self):
        return self.final_bytes is not None


def require(condition, message):
    if not condition:
        raise DecodeError(message)


def frame_crc(frame, offset):
    work = bytearray(frame)
    struct.pack_into("<I", work, offset, 0)
    return crc32c(work)


def decode(data, uuid):
    view = memoryview(data)
    require(len(view) >= 2 * PAGE_BYTES and len(uuid) == 16, "truncated journal or invalid UUID length")
    header = view[:PAGE_BYTES]
    require(header[:8] == b"GSJOUR01" and header[8:24] == uuid, "journal identity mismatch")
    original, previous, proposed, count, body, page_size, checksum = _HEADER.unpack_from(header, 40)
    require(page_size == PAGE_BYTES and checksum == frame_crc(header, 84) and not any(header[88:]),
            "invalid journal header checksum, page size or reserved bytes")
    require(3 * PAGE_BYTES <= original <= MAX_FILE_BYTES and original % PAGE_BYTES == 0
            and 1 <= count < original // PAGE_BYTES and proposed == previous + 1,
            "invalid journal original length, record count or sequence")
    end = PAGE_BYTES + count * RECORD_BYTES
    require(body == ((end + PAGE_BYTES - 1) // PAGE_BYTES) * PAGE_BYTES
            and body <= MAX_SHA256_BYTES and PAGE_BYTES <= len(view) - body <= 2 * PAGE_BYTES,
            "invalid prepared body or extra marker payload")
    require(not any(view[end:body]), "nonzero prepared-body padding")

    seal = view[body:body + PAGE_BYTES]
    nonce = header[24:40]
    seal_body, seal_count, body_hash, seal_crc = _SEAL.unpack_from(seal, 24)
    require(seal[:8] == b"GSPREP01" and seal[8:24] == nonce and seal_body == body and seal_count == count
            and frame_crc(seal, 72) == seal_crc and not any(seal[76:]), "invalid prepared seal")
    require(hashlib.sha256(view[:body]).digest() == body_hash, "prepared body SHA-256 mismatch")
    last = 0
    for offset in range(PAGE_BYTES, end, RECORD_BYTES):
        page_id, image_crc, reserved = _RECORD.unpack_from(view, offset)
        require((last != 0 or page_id == 1) and last < page_id < original // PAGE_BYTES and reserved == 0
                and crc32c(view[offset + _RECORD.size:offset + RECORD_BYTES]) == image_crc,
                "invalid before-image order, page ID, checksum or reserved bytes")
        last = page_id

    final = None
    marker = view[body + PAGE_BYTES:]
    if len(marker) == PAGE_BYTES:
        marker_hash, sequence, length, marker_crc = _MARKER.unpack_from(marker, 24)
        if frame_crc(marker, 72) == marker_crc:
            require(marker[:8] == b"GSCOMT01" and marker[8:24] == nonce and marker_hash == body_hash
                    and sequence == proposed and original <= length <= MAX_FILE_BYTES and length % PAGE_BYTES == 0
                    and not any(marker[76:]), "contradictory checksum-valid commit marker")
            final = length
    return Journal(original, previous, proposed, count, final)
