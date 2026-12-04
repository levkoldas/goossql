#!/usr/bin/env python3
"""Bounded, single-connection fixed-newstyle NBD volatile block model.

Primary specification: https://github.com/NetworkBlockDevice/nbd/blob/master/doc/proto.md
QEMU client: https://www.qemu.org/docs/master/system/qemu-block-drivers.html#nbd
Only READ, WRITE, DISC, FLUSH and WRITE/FUA are advertised/implemented. Writes
live in a sector overlay until FLUSH/FUA writes them in last-write order and
fsyncs the backing file. FUA deliberately also persists prior pending writes
(a stronger permitted guarantee). Crash never flushes. This models a flush-
honoring emulated device, NOT physical hardware or host power-loss behavior.
"""

import errno
import os
from pathlib import Path
import socket
import stat
import struct
import threading
import time

NBD_MAGIC = 0x4E42444D41474943
OPTION_MAGIC = 0x49484156454F5054
REPLY_MAGIC = 0x0003E889045565A9
REQUEST_MAGIC = 0x25609513
SIMPLE_MAGIC = 0x67446698
EXPORT_FLAGS = 1 | 4 | 8  # HAS_FLAGS, SEND_FLUSH, SEND_FUA; nothing else.
MAX_REQUEST = 32 * 1024 * 1024
SECTOR = 512


def receive(connection, length):
    data = bytearray()
    while len(data) < length:
        part = connection.recv(length - len(data))
        if not part:
            raise EOFError("NBD peer disconnected")
        data.extend(part)
    return bytes(data)


class VolatileDisk:
    def __init__(self, image, *, pending_limit=64 * 1024 * 1024):
        self.fd = os.open(image, os.O_RDWR | os.O_NOFOLLOW)
        info = os.fstat(self.fd)
        if not stat.S_ISREG(info.st_mode) or not info.st_size or info.st_size % SECTOR:
            os.close(self.fd)
            raise ValueError("backing image must be an existing sector-sized regular file")
        if pending_limit < SECTOR or pending_limit % SECTOR:
            os.close(self.fd)
            raise ValueError("pending limit must be a positive multiple of 512")
        self.size = info.st_size
        self.limit = pending_limit
        self.pending = {}
        self.sequence = 0
        self.flushes = 0
        self.fuas = 0
        self.persisted_sectors = 0
        self.last_persist_start_ns = None
        self.last_persist_end_ns = None

    def bounds(self, offset, length):
        if offset < 0 or length < 0 or offset > self.size or length > self.size - offset:
            raise OSError(errno.EINVAL, "request outside export")

    def read(self, offset, length):
        self.bounds(offset, length)
        result = bytearray(os.pread(self.fd, length, offset))
        if len(result) != length:
            raise OSError(errno.EIO, "short backing read")
        if length:
            for sector in range(offset // SECTOR, (offset + length - 1) // SECTOR + 1):
                pending = self.pending.get(sector)
                if pending is not None:
                    start = max(offset, sector * SECTOR)
                    end = min(offset + length, (sector + 1) * SECTOR)
                    result[start - offset:end - offset] = pending[1][start - sector * SECTOR:end - sector * SECTOR]
        return bytes(result)

    def write(self, offset, data, *, fua=False):
        self.bounds(offset, len(data))
        if not data:
            if fua:
                self.persist(fua=True)
            return
        sectors = range(offset // SECTOR, (offset + len(data) - 1) // SECTOR + 1)
        new_count = sum(sector not in self.pending for sector in sectors)
        if (len(self.pending) + new_count) * SECTOR > self.limit:
            raise OSError(errno.ENOSPC, "volatile sector budget exhausted")
        # Prepare the entire request before changing the overlay. A read error
        # cannot leave a partially staged request behind.
        changes = []
        for sector in sectors:
            start = max(offset, sector * SECTOR)
            end = min(offset + len(data), (sector + 1) * SECTOR)
            if start == sector * SECTOR and end == (sector + 1) * SECTOR:
                value = data[start - offset:end - offset]
            else:
                value = bytearray(self.read(sector * SECTOR, SECTOR))
                value[start - sector * SECTOR:end - sector * SECTOR] = data[start - offset:end - offset]
                value = bytes(value)
            changes.append((sector, value))
        for sector, value in changes:
            self.sequence += 1
            self.pending[sector] = (self.sequence, value)
        if fua:
            self.persist(fua=True)

    def persist(self, *, fua=False):
        self.last_persist_start_ns = time.monotonic_ns()
        for sector, (_, value) in sorted(self.pending.items(), key=lambda item: item[1][0]):
            position = 0
            while position < len(value):
                written = os.pwrite(self.fd, value[position:], sector * SECTOR + position)
                if written <= 0:
                    raise OSError(errno.EIO, "short backing write")
                position += written
        # Even an empty flush must actually reach the host filesystem.
        os.fsync(self.fd)
        self.last_persist_end_ns = time.monotonic_ns()
        self.persisted_sectors += len(self.pending)
        self.pending.clear()
        if fua:
            self.fuas += 1
        else:
            self.flushes += 1

    def discard(self):
        count = len(self.pending)
        self.pending.clear()
        return count

    def close(self):
        if self.fd >= 0:
            self.discard()
            os.close(self.fd)
            self.fd = -1


class NBDServer:
    """One owned Unix listener, one QEMU connection, bounded audit records.

    freeze() sets the stop flag before waiting for the request lock. Thus no
    request begins persistence after freeze is observed by the worker. A flush
    already executing can complete; its timestamps are retained, never hidden.
    """
    def __init__(self, image, endpoint, *, pending_limit=64 * 1024 * 1024,
                 request_limit=100000, timeout=120):
        self.disk = VolatileDisk(image, pending_limit=pending_limit)
        self.endpoint = Path(endpoint)
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            self.listener.bind(str(self.endpoint))  # Never unlink an existing path.
            self.listener.listen(1)
            self.listener.settimeout(timeout)
        except BaseException:
            self.listener.close()
            self.disk.close()
            raise
        self.connection = None
        self.lock = threading.Lock()
        self.frozen = threading.Event()
        self.error = None
        self.records = []
        self.request_limit = request_limit
        self.timeout = timeout
        self.thread = threading.Thread(target=self._run, name="volatile-nbd", daemon=True)
        self.thread.start()

    def _option_reply(self, connection, option, kind, payload=b""):
        connection.sendall(struct.pack(">QIII", REPLY_MAGIC, option, kind, len(payload)) + payload)

    def _negotiate(self, connection):
        connection.sendall(struct.pack(">QQH", NBD_MAGIC, OPTION_MAGIC, 3))
        flags, = struct.unpack(">I", receive(connection, 4))
        if flags & ~3 or not flags & 1:
            raise ValueError("client did not select supported fixed-newstyle flags")
        for _ in range(64):
            magic, option, length = struct.unpack(">QII", receive(connection, 16))
            if magic != OPTION_MAGIC or length > 65536:
                raise ValueError("invalid or excessive NBD option")
            data = receive(connection, length)
            if option == 1:  # EXPORT_NAME, only the default empty export exists.
                if data:
                    raise ValueError("unknown export")
                connection.sendall(struct.pack(">QH", self.disk.size, EXPORT_FLAGS)
                                   + (b"" if flags & 2 else bytes(124)))
                return True
            if option == 2:  # ABORT
                if data:
                    self._option_reply(connection, option, 0x80000003)
                    continue
                self._option_reply(connection, option, 1)
                return False
            if option in (6, 7):  # INFO / GO
                if len(data) < 6:
                    self._option_reply(connection, option, 0x80000003)
                    continue
                name_length, = struct.unpack_from(">I", data)
                if name_length > len(data) - 6:
                    self._option_reply(connection, option, 0x80000003)
                    continue
                count, = struct.unpack_from(">H", data, 4 + name_length)
                if len(data) != 6 + name_length + 2 * count:
                    self._option_reply(connection, option, 0x80000003)
                    continue
                if name_length:
                    self._option_reply(connection, option, 0x80000006)
                    continue
                requests = struct.unpack_from(">" + "H" * count, data, 6)
                if len(set(requests)) != len(requests):
                    self._option_reply(connection, option, 0x80000003)
                    continue
                self._option_reply(connection, option, 3,
                                   struct.pack(">HQH", 0, self.disk.size, EXPORT_FLAGS))
                if 3 in requests:
                    self._option_reply(connection, option, 3,
                                       struct.pack(">HIII", 3, 1, 4096, MAX_REQUEST))
                self._option_reply(connection, option, 1)
                if option == 7:
                    return True
                continue
            # No TLS, structured replies, metadata contexts, trim, zeroes or
            # multi-connection promises. QEMU can continue with simple replies.
            self._option_reply(connection, option, 0x80000001)
        raise ValueError("NBD negotiation option budget exhausted")

    def _run(self):
        try:
            connection, _ = self.listener.accept()
            self.connection = connection
            connection.settimeout(self.timeout)
            if not self._negotiate(connection):
                return
            while not self.frozen.is_set():
                header = receive(connection, 28)
                magic, flags, command, cookie, offset, length = struct.unpack(">IHHQQI", header)
                if magic != REQUEST_MAGIC or length > MAX_REQUEST:
                    raise ValueError("invalid NBD request magic or excessive payload")
                data = receive(connection, length) if command == 1 else b""
                with self.lock:
                    if self.frozen.is_set():
                        break
                    if len(self.records) >= self.request_limit:
                        raise ValueError("NBD request audit budget exhausted")
                    record = {"request": len(self.records) + 1, "command": command,
                              "flags": flags, "offset": offset, "length": length,
                              "start_ns": time.monotonic_ns(), "error": 0}
                    self.records.append(record)
                    if command == 2:  # DISC has no reply and does not flush.
                        if flags or offset or length:
                            raise ValueError("malformed NBD disconnect")
                        record["end_ns"] = time.monotonic_ns()
                        break
                    error, result = 0, b""
                    if flags & ~(1 if command == 1 else 0):
                        error = errno.EINVAL
                    elif command not in (0, 1, 3):
                        error = errno.EINVAL
                    elif command == 3 and (offset or length):
                        error = errno.EINVAL
                    else:
                        try:
                            if command == 0:
                                result = self.disk.read(offset, length)
                            elif command == 1:
                                self.disk.write(offset, data, fua=bool(flags & 1))
                            else:
                                self.disk.persist()
                        except OSError as failure:
                            error = (failure.errno if failure.errno in
                                     (errno.EINVAL, errno.ENOSPC, errno.EPERM) else errno.EIO)
                            # Keep the original host error in the bounded audit.
                            record["host_error"] = str(failure)[:512]
                            self.error = failure
                    record["error"] = error
                    record["end_ns"] = time.monotonic_ns()
                    connection.sendall(struct.pack(">IIQ", SIMPLE_MAGIC, error, cookie)
                                       + (result if not error else b""))
                    if self.error is not None:
                        break
        except (EOFError, OSError, ValueError) as failure:
            if not self.frozen.is_set():
                self.error = failure
        finally:
            if self.connection is not None:
                self.connection.close()

    def freeze(self):
        requested = time.monotonic_ns()
        self.frozen.set()
        with self.lock:
            acquired = time.monotonic_ns()
            discarded = self.disk.discard()
            result = {"freeze_requested_ns": requested, "freeze_acquired_ns": acquired,
                      "discarded_sectors": discarded, "flushes": self.disk.flushes,
                      "fuas": self.disk.fuas, "persisted_sectors": self.disk.persisted_sectors,
                      "last_persist_start_ns": self.disk.last_persist_start_ns,
                      "last_persist_end_ns": self.disk.last_persist_end_ns}
        return result

    def close(self):
        result = self.freeze()
        if self.connection is not None:
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError as failure:
                if failure.errno not in (errno.ENOTCONN, errno.EBADF):
                    raise
        self.listener.close()
        self.thread.join(timeout=self.timeout + 1)
        if self.thread.is_alive():
            raise RuntimeError("NBD worker did not stop within its deadline")
        self.disk.close()
        # Socket pathname is retained as evidence; no input/user path cleanup.
        return result
