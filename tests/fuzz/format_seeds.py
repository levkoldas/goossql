"""Wire fixtures produced independently of the fuzzed Goose decoders."""
import hashlib
from pathlib import Path
from struct import pack, pack_into
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "model"))
from test_schema_expression_codec import BOOL, INT, TEXT, column, leaf, node, tree
from validation.decoder import image, journal, page

PAGE = page.PAGE_BYTES
UUID = bytes([33]) * 16
SEQUENCE = 42


def seal_journal(state_sequence, record_ids):
    nonce = bytes([77]) * 16
    state = pack("<8QI", state_sequence, 2, page.NULL_PAGE, 3, 16, 1, 0, 0, 1)
    state_page = page.encode_common_page(page.Header(type_id=page.STATE, page_id=1, sequence=state_sequence),
                                        state.ljust(PAGE - 64, b"\0"))
    assert image._state(state_page, 3 * PAGE)[0] == state_sequence
    end = PAGE + len(record_ids) * journal.RECORD_BYTES
    body = bytearray((end + PAGE - 1) // PAGE * PAGE)
    pack_into("<8s16s16s5QII", body, 0, b"GSJOUR01", UUID, nonce, 3 * PAGE, SEQUENCE,
              SEQUENCE + 1, len(record_ids), len(body), PAGE, 0)
    pack_into("<I", body, 84, journal.frame_crc(body[:PAGE], 84))
    for i, record in enumerate(record_ids):
        old_page = state_page if i == 0 else page.encode_common_page(page.Header(
            type_id=page.LEAF, page_id=2, sequence=SEQUENCE, flags=page.CATALOG_TREE, lower=64, upper=PAGE))
        start = PAGE + i * journal.RECORD_BYTES
        pack_into("<QII", body, start, record, page.crc32c(old_page), 0)
        body[start + 16:start + journal.RECORD_BYTES] = old_page
    digest = hashlib.sha256(body).digest()
    seal = bytearray(PAGE)
    pack_into("<8s16sQQ32s", seal, 0, b"GSPREP01", nonce, len(body), len(record_ids), digest)
    pack_into("<I", seal, 72, journal.frame_crc(seal, 72))
    marker = bytearray(PAGE)
    pack_into("<8s16s32sQQ", marker, 0, b"GSCOMT01", nonce, digest, SEQUENCE + 1, 3 * PAGE)
    pack_into("<I", marker, 72, journal.frame_crc(marker, 72))
    return bytes(body + seal), marker


def journal_bytes():
    prepared, marker = seal_journal(SEQUENCE, (1,))
    committed = prepared + marker
    assert journal.decode(committed, UUID).committed
    marker[24] ^= 1
    torn = prepared + marker
    assert not journal.decode(torn, UUID).committed
    pack_into("<I", marker, 72, journal.frame_crc(marker, 72))
    return {"prepared": prepared, "committed": committed, "torn": torn,
            "partial_marker": committed[:-1], "partial_seal": prepared[:-1],
            "contradictory_marker": prepared + marker}


def recovery_bytes():
    seeds = journal_bytes()
    prepared, marker = seal_journal(SEQUENCE, (1, 2))
    seeds["two_records_committed"] = prepared + marker
    assert journal.decode(seeds["two_records_committed"], UUID).records == 2
    seeds["duplicate_record"], _ = seal_journal(SEQUENCE, (1, 1))
    try:
        journal.decode(seeds["duplicate_record"], UUID)
    except page.DecodeError as err:
        assert "before-image order" in str(err)
    else:
        raise AssertionError("independent journal decoder accepted duplicate PageIds")
    # The framing and seal are valid; only the embedded recovery state
    # contradicts the original sequence claimed by the journal header.
    seeds["wrong_old_state"], _ = seal_journal(SEQUENCE + 1, (1,))
    assert journal.decode(seeds["wrong_old_state"], UUID).original_sequence == SEQUENCE
    return seeds


def spill_block(kind, rows, payload):
    header = bytearray(96)
    pack_into("<8sHHI16s5Q", header, 0, b"GSSPILL1", 1, kind, 96, UUID, 17, 29, 0, rows, len(payload))
    pack_into("<I", header, 72, page.crc32c(header + payload))
    return bytes(header) + payload


def corpora():
    tags = (page.BIGINT, page.TEXT, page.BOOLEAN, page.DOUBLE, page.DECIMAL, page.DATE, page.TIMESTAMP, page.BLOB)
    types = [page.TypeDescriptor(tag, 18 if tag == page.DECIMAL else 0,
                                 2 if tag == page.DECIMAL else 0, int(tag == page.TEXT)) for tag in tags]
    row = page.encode_row((-9223372036854775808, "é\0", True, -1.25, -9001, 3652058,
                           -1, b"\0\xff"), types)
    null_row = page.encode_row((None, "", None, None, None, None, None, b""), types)
    overflow = page.encode_common_page(page.Header(type_id=page.OVERFLOW, page_id=2, owner_id=16,
                                       sequence=SEQUENCE, item_count=1, auxiliary_one=1), b"\xff" + bytes(PAGE - 65))
    cell = pack("<QIIQII", 1, len(row), len(row), page.NULL_PAGE, 1, 0) + row
    start = PAGE - len(cell)
    leaf_page = page.encode_common_page(page.Header(type_id=page.LEAF, page_id=2, owner_id=16,
                                        sequence=SEQUENCE, flags=page.TABLE_TREE, lower=68, upper=start,
                                        item_count=1), pack("<HH", start, len(cell)) + bytes(start - 68) + cell)
    # Invalid tail has a correct checksum; truncated and raw inputs retain their framing errors.
    bad_tail = page.seal_page(overflow[:-1] + b"\1")
    branch = tree(leaf(BOOL, b"\1"), node(2, INT, atom=column(0)), leaf(INT), node(6, INT, (0, 1, 2)))
    return {
        "row-format": {"typed": row, "null_empty": null_row, "truncated": row[:-1],
                       "invalid_text": row.replace(b"\xc3\xa9\0", b"\xed\xa0\0", 1)},
        "page-format": {"table_leaf": leaf_page, "overflow": overflow, "bad_padding": bad_tail,
                        "truncated": leaf_page[:-1], "bad_crc": overflow[:-1] + b"\1"},
        "journal-format": journal_bytes(),
        "journal-recovery": recovery_bytes(),
        "schema-expression": {"typed_case": branch, "literal": tree(leaf(TEXT, "é".encode())),
                              "truncated": branch[:-1], "unknown_opcode": branch[:12] + b"\xff" + branch[13:]},
        "spill-format": {"data": spill_block(1, 2, pack("<I", len(row)) + row + pack("<I", len(null_row)) + null_row),
                         "checksum_valid_bad_row": spill_block(1, 1, pack("<I", len(row)) + row[:-1]),
                         "end": spill_block(2, 0, b""),
                         "index": spill_block(3, 1, pack("<3Q", 0, 1, 96) + bytes(6144 - 24))},
    }
