#!/usr/bin/env python3
"""Deterministic real-file/socket cases for the emulated NBD model (not hardware).

Run from repo root, after edits have landed:
 python3 validation/native/test_virtualblock.py --output build/evidence/native-vbd-cases

Every output is new/exclusive and retained. Tests cover RAM overlay/drop,
FLUSH/FUA actual host fsync, overwrite ordering, unaligned sector overlay,
bounded atomic admission, fixed-newstyle GO/EXPORT_NAME negotiation, simple
replies/opaque cookies, unsupported options/commands/flags, DISC without flush,
and the freeze-vs-in-flight-flush boundary. No QEMU/root/mount is required.
"""

import argparse
import errno
import json
import os
from pathlib import Path
import socket
import struct
import threading
import unittest
from unittest.mock import patch

from provision_vm import owned_new
from virtualblock import (EXPORT_FLAGS, MAX_REQUEST, NBD_MAGIC, OPTION_MAGIC,
                          REPLY_MAGIC, REQUEST_MAGIC, SIMPLE_MAGIC, NBDServer,
                          VolatileDisk, receive)

OUTPUT = None


class Client:
    def __init__(self, endpoint, *, no_zeroes=True):
        self.connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.connection.settimeout(5)
        self.connection.connect(str(endpoint))
        magic, option, flags = struct.unpack(">QQH", receive(self.connection, 18))
        if (magic, option, flags) != (NBD_MAGIC, OPTION_MAGIC, 3):
            raise AssertionError("incorrect server handshake")
        self.connection.sendall(struct.pack(">I", 3 if no_zeroes else 1))
        self.cookie = 0xFEDCBA9800000000

    def option(self, option, data=b""):
        self.connection.sendall(struct.pack(">QII", OPTION_MAGIC, option, len(data)) + data)

    def reply(self, option):
        magic, actual_option, kind, length = struct.unpack(">QIII", receive(self.connection, 20))
        if magic != REPLY_MAGIC or actual_option != option:
            raise AssertionError("incorrect option reply framing")
        return kind, receive(self.connection, length)

    def export(self, *, zeroes=False):
        self.option(1)
        size, flags = struct.unpack(">QH", receive(self.connection, 10))
        if zeroes and receive(self.connection, 124) != bytes(124):
            raise AssertionError("incorrect EXPORT_NAME reserved bytes")
        return size, flags

    def request(self, command, offset=0, length=0, data=b"", flags=0):
        self.cookie += 1
        self.connection.sendall(struct.pack(">IHHQQI", REQUEST_MAGIC, flags, command,
                                            self.cookie, offset, length) + data)
        magic, error, cookie = struct.unpack(">IIQ", receive(self.connection, 16))
        if magic != SIMPLE_MAGIC or cookie != self.cookie:
            raise AssertionError("incorrect simple reply/cookie")
        payload = receive(self.connection, length) if command == 0 and not error else b""
        return error, payload

    def close(self):
        self.connection.close()


class BlockCases(unittest.TestCase):
    next_case = 0

    def setUp(self):
        self.directory = OUTPUT / f"t{BlockCases.next_case:03d}"
        BlockCases.next_case += 1
        self.directory.mkdir()
        with (self.directory / "case.json").open("x") as stream:
            json.dump({"test": self._testMethodName}, stream)
        self.image = self.directory / "disk.raw"
        with self.image.open("xb") as stream:
            stream.write(b"A" * 65536)
            stream.flush()
            os.fsync(stream.fileno())
        self.disk = None
        self.server = None
        self.client = None

    def tearDown(self):
        if self.server is not None:
            result = self.server.close()
            with (self.directory / "nbd.json").open("x") as stream:
                json.dump({"close": result, "requests": self.server.records,
                           "error": str(self.server.error) if self.server.error else None}, stream, indent=2)
        if self.client is not None:
            self.client.close()
        if self.disk is not None:
            self.disk.close()

    def open_disk(self, **kwargs):
        self.disk = VolatileDisk(self.image, **kwargs)
        return self.disk

    def connect(self, **kwargs):
        self.server = NBDServer(self.image, self.directory / "nbd.sock", timeout=5, **kwargs)
        self.client = Client(self.directory / "nbd.sock")
        return self.client

    def test_overlay_read_and_crash_drop(self):
        disk = self.open_disk()
        disk.write(512, b"B" * 512)
        self.assertEqual(disk.read(0, 1536), b"A" * 512 + b"B" * 512 + b"A" * 512)
        self.assertEqual(self.image.read_bytes(), b"A" * 65536)
        self.assertEqual(disk.discard(), 1)
        self.assertEqual(disk.read(0, 1536), b"A" * 1536)
        self.assertEqual(self.image.read_bytes(), b"A" * 65536)

    def test_flush_and_fua_actual_fsync(self):
        disk = self.open_disk()
        actual_fsync = os.fsync
        snapshots = []

        def observe(fd):
            actual_fsync(fd)
            snapshots.append(os.pread(fd, 1536, 0))

        with patch("virtualblock.os.fsync", side_effect=observe):
            disk.write(0, b"B" * 512)
            self.assertEqual(snapshots, [])
            disk.persist()
            disk.write(512, b"C" * 512)
            disk.write(1024, b"D" * 512, fua=True)
            disk.persist()  # Empty FLUSH must not be a fake acknowledgement.
        self.assertEqual(len(snapshots), 3)
        self.assertEqual(snapshots[0], b"B" * 512 + b"A" * 1024)
        self.assertEqual(snapshots[1], b"B" * 512 + b"C" * 512 + b"D" * 512)
        self.assertEqual(snapshots[2], snapshots[1])
        self.assertEqual(disk.flushes, 2)
        self.assertEqual(disk.fuas, 1)
        self.assertEqual(disk.discard(), 0)
        self.assertEqual(self.image.read_bytes()[:1536], snapshots[1])

    def test_last_sector_version_order_and_unaligned_overlay(self):
        disk = self.open_disk()
        disk.write(512, b"B" * 512)
        disk.write(0, b"C" * 512)
        disk.write(511, b"xyz")
        expected = b"C" * 511 + b"xyz" + b"B" * 510
        self.assertEqual(disk.read(0, 1024), expected)
        actual_pwrite = os.pwrite
        offsets = []

        def observe(fd, data, offset):
            offsets.append(offset)
            return actual_pwrite(fd, data, offset)

        with patch("virtualblock.os.pwrite", side_effect=observe):
            disk.persist()
        self.assertEqual(offsets, [0, 512])
        self.assertEqual(self.image.read_bytes()[:1024], expected)

    def test_budget_and_bounds_reject_without_partial_staging(self):
        disk = self.open_disk(pending_limit=512)
        disk.write(0, b"B" * 512)
        with self.assertRaises(OSError) as raised:
            disk.write(511, b"xy")
        self.assertEqual(raised.exception.errno, errno.ENOSPC)
        self.assertEqual(disk.read(0, 1024), b"B" * 512 + b"A" * 512)
        with self.assertRaises(OSError):
            disk.write(65535, b"xx")
        self.assertEqual(len(disk.pending), 1)
        self.assertEqual(self.image.read_bytes(), b"A" * 65536)

    def test_failed_fsync_is_not_acknowledged_or_cleared(self):
        disk = self.open_disk()
        disk.write(0, b"B" * 512)
        with patch("virtualblock.os.fsync", side_effect=OSError(errno.EIO, "injected fsync failure")):
            with self.assertRaises(OSError):
                disk.persist()
        self.assertEqual(disk.flushes, 0)
        self.assertEqual(len(disk.pending), 1)
        self.assertIsNone(disk.last_persist_end_ns)

    def test_go_negotiation_and_simple_replies(self):
        client = self.connect()
        client.option(8)  # STRUCTURED_REPLY is intentionally unsupported.
        self.assertEqual(client.reply(8), (0x80000001, b""))
        client.option(7, struct.pack(">IHH", 0, 1, 3))
        self.assertEqual(client.reply(7), (3, struct.pack(">HQH", 0, 65536, EXPORT_FLAGS)))
        self.assertEqual(client.reply(7), (3, struct.pack(">HIII", 3, 1, 4096, MAX_REQUEST)))
        self.assertEqual(client.reply(7), (1, b""))
        self.assertEqual(client.request(1, 512, 512, b"B" * 512), (0, b""))
        self.assertEqual(client.request(0, 0, 1024), (0, b"A" * 512 + b"B" * 512))
        self.assertEqual(self.image.read_bytes(), b"A" * 65536)
        self.assertEqual(client.request(3), (0, b""))
        self.assertEqual(self.image.read_bytes()[:1024], b"A" * 512 + b"B" * 512)
        self.assertIsNone(self.server.error)

    def test_export_name_padding_and_fragmented_request(self):
        self.server = NBDServer(self.image, self.directory / "nbd.sock", timeout=5)
        self.client = Client(self.directory / "nbd.sock", no_zeroes=False)
        self.assertEqual(self.client.export(zeroes=True), (65536, EXPORT_FLAGS))
        header = struct.pack(">IHHQQI", REQUEST_MAGIC, 0, 0, 0x0123456789ABCDEF, 7, 5)
        for byte in header:
            self.client.connection.sendall(bytes([byte]))
        self.assertEqual(struct.unpack(">IIQ", receive(self.client.connection, 16)),
                         (SIMPLE_MAGIC, 0, 0x0123456789ABCDEF))
        self.assertEqual(receive(self.client.connection, 5), b"A" * 5)

    def test_fua_and_unsupported_commands_flags(self):
        client = self.connect()
        self.assertEqual(client.export(), (65536, EXPORT_FLAGS))
        self.assertEqual(client.request(1, 0, 512, b"B" * 512, flags=1), (0, b""))
        self.assertEqual(self.image.read_bytes()[:512], b"B" * 512)
        self.assertEqual(client.request(4, 0, 512), (errno.EINVAL, b""))  # TRIM not advertised.
        self.assertEqual(client.request(0, 0, 512, flags=1), (errno.EINVAL, b""))
        self.assertEqual(client.request(3, 1, 0), (errno.EINVAL, b""))
        self.assertIsNone(self.server.error)

    def test_disc_does_not_flush_volatile_writes(self):
        client = self.connect()
        client.export()
        self.assertEqual(client.request(1, 0, 512, b"B" * 512), (0, b""))
        client.connection.sendall(struct.pack(">IHHQQI", REQUEST_MAGIC, 0, 2, 123, 0, 0))
        self.assertEqual(client.connection.recv(1), b"")  # DISC gets no reply.
        self.assertEqual(self.image.read_bytes(), b"A" * 65536)
        self.assertEqual(self.server.freeze()["discarded_sectors"], 1)
        self.assertIsNone(self.server.error)

    def test_freeze_retains_inflight_flush_and_rejects_late_work(self):
        client = self.connect()
        client.export()
        self.assertEqual(client.request(1, 0, 512, b"B" * 512), (0, b""))
        entered, release = threading.Event(), threading.Event()
        actual_fsync = os.fsync
        freeze_result = {}

        def held_fsync(fd):
            entered.set()
            if not release.wait(5):
                raise RuntimeError("test flush release deadline exceeded")
            actual_fsync(fd)

        def freeze():
            freeze_result.update(self.server.freeze())

        with patch("virtualblock.os.fsync", side_effect=held_fsync):
            client.connection.sendall(struct.pack(">IHHQQI", REQUEST_MAGIC, 0, 3, 1, 0, 0))
            self.assertTrue(entered.wait(5))
            freezer = threading.Thread(target=freeze)
            freezer.start()
            self.assertTrue(self.server.frozen.wait(5))
            # This write is already queued on the transport, but must never be
            # processed after freeze, even though the prior flush may finish.
            client.connection.sendall(struct.pack(">IHHQQI", REQUEST_MAGIC, 0, 1, 2, 512, 512) + b"C" * 512)
            release.set()
            freezer.join(5)
            self.assertFalse(freezer.is_alive())
            self.assertEqual(struct.unpack(">IIQ", receive(client.connection, 16)), (SIMPLE_MAGIC, 0, 1))
        self.assertEqual(self.image.read_bytes()[:1024], b"B" * 512 + b"A" * 512)
        self.assertEqual(freeze_result["flushes"], 1)
        self.assertEqual(freeze_result["discarded_sectors"], 0)
        self.assertLessEqual(freeze_result["last_persist_start_ns"], freeze_result["freeze_requested_ns"])
        self.assertGreaterEqual(freeze_result["last_persist_end_ns"], freeze_result["freeze_requested_ns"])
        self.assertEqual(len(self.server.records), 2)


def main():
    global OUTPUT
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    OUTPUT = owned_new(args.output)
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(BlockCases)
    with (OUTPUT / "results.log").open("x") as log:
        result = unittest.TextTestRunner(stream=log, verbosity=2).run(suite)
    with (OUTPUT / "evidence.json").open("x") as stream:
        json.dump({"status": "passed" if result.wasSuccessful() else "failed",
                   "tests": result.testsRun, "failures": len(result.failures), "errors": len(result.errors),
                   "scope": "deterministic emulated NBD semantics on actual owned host files; not hardware/SQL qualification"},
                  stream, indent=2)
    print(OUTPUT / "evidence.json")
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
