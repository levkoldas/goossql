#!/usr/bin/env python3
"""Repo-local Linux/ext4 KVM guest provisioning; no host mount/root/package install.

Primary sources:
 https://docs.kernel.org/filesystems/ramfs-rootfs-initramfs.html
 https://docs.kernel.org/driver-api/early-userspace/buffer-format.html
 https://www.qemu.org/docs/master/system/invocation.html
 https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/
 https://busybox.net/downloads/BusyBox.html

fetch downloads the Alpine index, linux-virt and busybox-static into a NEW repo
output directory. HTTPS origin, package sizes, versions and SHA256 are recorded;
this tool does NOT claim APK signature verification. image reads those packages,
loads the exact modules.dep closure for ext4/virtio_blk, copies trusted binaries
and their ldd-resolved shared libraries, and creates a newc initramfs as uid 0
without privileged host operations. Output directories are always exclusive.

Default commands exercise native-probe init/mutate/verify. --scenario accepts a
JSON object with init/mutate/verify argv arrays; --binary NAME=HOST_FILE installs
an additional executable as /payload/NAME. {root} in argv becomes /data/db.
The verify command is the scenario's actual recovery oracle, not fabricated SQL
results. Custom scenarios are never automatically labeled SQL qualification.
Use --inventory and --inventory-report together for the fixed inventory SQL
scenario with typed pre-replay and post-replay checks in powercut.py.

Examples (from repo root):
 python3 validation/native/provision_vm.py fetch --output build/tools/native-vm-assets
 python3 validation/native/provision_vm.py image --packages build/tools/native-vm-assets \
   --output build/tools/native-vm-image --probe build/validation/native/native-probe \
   --interposer build/validation/native/interrupt.so --gate build/validation/native/powercut-gate.so
"""

import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import subprocess
import tarfile
import urllib.request

from campaign import CRASH_UUID

REPO = Path(__file__).resolve().parents[2]
BASE = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/"
PACKAGES = ("linux-virt", "busybox-static")


def owned_new(path):
    path = path.absolute()
    parent = path.parent.resolve(strict=True)
    if not parent.is_relative_to(REPO) or path.name in ("", ".", ".."):
        raise ValueError("output must have an existing parent inside the repository")
    result = parent / path.name
    result.mkdir(mode=0o700)
    return result


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def save(path, document):
    with path.open("x", encoding="utf-8") as stream:
        json.dump(document, stream, indent=2, sort_keys=True)
        stream.write("\n")


def index_records(path):
    with tarfile.open(path) as archive:
        member = archive.getmember("APKINDEX")
        if member.size > 16 * 1024 * 1024:
            raise ValueError("excessive package index")
        text = archive.extractfile(member).read().decode("utf-8")
    result = {}
    for record in text.split("\n\n"):
        fields = dict(line.split(":", 1) for line in record.splitlines() if ":" in line)
        if fields.get("P") in PACKAGES:
            if fields["P"] in result or fields.get("A") != "x86_64":
                raise ValueError("ambiguous or wrong-architecture package index")
            if not re.fullmatch(r"[0-9A-Za-z.+_-]+", fields["V"]):
                raise ValueError("unsafe package version")
            result[fields["P"]] = fields
    if set(result) != set(PACKAGES):
        raise ValueError("required packages missing from index")
    return result


def download(url, path, limit):
    total = 0
    with urllib.request.urlopen(url, timeout=60) as response, path.open("xb") as target:
        while True:
            block = response.read(65536)
            if not block:
                break
            total += len(block)
            if total > limit:
                raise ValueError("download exceeds byte limit")
            target.write(block)
    return total


def fetch(args):
    output = owned_new(args.output)
    index = output / "APKINDEX.tar.gz"
    download(BASE + index.name, index, 4 * 1024 * 1024)
    records = index_records(index)
    provenance = {"base_url": BASE, "index_sha256": digest(index), "packages": [],
                  "authentication": "HTTPS origin; no APK signature verification claimed"}
    for name in PACKAGES:
        record = records[name]
        filename = f"{name}-{record['V']}.apk"
        expected = int(record["S"])
        if expected < 1 or expected > 256 * 1024 * 1024:
            raise ValueError("package size outside download bound")
        actual = download(BASE + filename, output / filename, expected)
        if actual != expected:
            raise ValueError(f"package size mismatch: {filename}")
        provenance["packages"].append({"name": name, "version": record["V"],
                                       "url": BASE + filename, "bytes": actual,
                                       "sha256": digest(output / filename)})
    save(output / "downloads.json", provenance)
    print(output)


def package_files(directory):
    directory = directory.resolve(strict=True)
    records = index_records(directory / "APKINDEX.tar.gz")
    result = {}
    provenance = []
    for name in PACKAGES:
        record = records[name]
        path = directory / f"{name}-{record['V']}.apk"
        if path.stat().st_size != int(record["S"]):
            raise ValueError(f"package size disagrees with index: {path}")
        # APK v2 has concatenated gzip/tar streams. ignore_zeros traverses the
        # signed control and payload archives without extracting archive paths.
        result[name] = path
        provenance.append({"url": BASE + path.name, "sha256": digest(path),
                           "bytes": path.stat().st_size, "version": record["V"]})
    return result, provenance


def member_bytes(archive, name, maximum):
    member = archive.getmember(name)
    if not member.isfile() or member.size > maximum:
        raise ValueError(f"unsafe or excessive package member: {name}")
    return archive.extractfile(member).read()


def put(root, name, data, mode=0o644):
    relative = PurePosixPath(name.lstrip("/"))
    if ".." in relative.parts or not relative.parts:
        raise ValueError(f"unsafe guest path: {name}")
    target = root.joinpath(*relative.parts)
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists():
        if not target.is_file() or target.read_bytes() != data:
            raise ValueError(f"conflicting guest file: {target}")
        return
    with target.open("xb") as stream:
        stream.write(data)
    target.chmod(mode)


def install_binary(root, source, guest, provenance):
    source = source.resolve(strict=True)
    if not source.is_file():
        raise ValueError(f"not a binary file: {source}")
    put(root, guest, source.read_bytes(), 0o755)
    provenance.append({"host": str(source), "guest": guest, "sha256": digest(source)})
    command = ["ldd", str(source)]
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=30, check=False, env={**os.environ, "LC_ALL": "C"})
    text = (result.stdout + result.stderr).decode("utf-8", errors="strict")
    if "not found" in text:
        raise ValueError(f"unresolved ldd dependency: {source}: {text}")
    if result.returncode and not ("not a dynamic executable" in text or "statically linked" in text):
        raise ValueError(f"ldd failed: {source}: {text}")
    for line in text.splitlines():
        match = re.match(r"\s*(?:(\S+)\s+=>\s+)?(/\S+)\s+\(", line)
        if match:
            library = Path(match.group(2)).resolve(strict=True)
            guest_paths = [match.group(2)]
            # ldd can print an absolute loader alias on the LEFT of =>.
            # The kernel opens the literal ELF PT_INTERP path, not the
            # host-resolved right-hand name. Preserve both guest paths:
            # https://man7.org/linux/man-pages/man5/elf.5.html
            if match.group(1) is not None and match.group(1).startswith("/"):
                guest_paths.append(match.group(1))
            data = library.read_bytes()
            checksum = digest(library)
            for guest_library in guest_paths:
                put(root, guest_library, data, 0o755)
                provenance.append({"host": str(library), "guest": guest_library,
                                   "sha256": checksum})


def modules(kernel_archive, root):
    names = kernel_archive.getnames()
    dependencies = [name for name in names if name.endswith("/modules.dep")]
    if len(dependencies) != 1:
        raise ValueError("kernel package must contain one modules.dep")
    dependency_path = dependencies[0]
    prefix = dependency_path.rsplit("/", 1)[0]
    text = member_bytes(kernel_archive, dependency_path, 2 * 1024 * 1024).decode()
    graph = {}
    for line in text.splitlines():
        name, dependencies = line.split(":", 1)
        graph[name] = dependencies.split()
    order, active = [], set()

    def visit(name):
        if name in order:
            return
        if name in active or name not in graph:
            raise ValueError(f"invalid kernel module dependency: {name}")
        active.add(name)
        for dependency in graph[name]:
            visit(dependency)
        active.remove(name)
        order.append(name)

    for wanted in ("ext4", "virtio_blk"):
        matching = [name for name in graph if Path(name).name in (wanted + ".ko", wanted + ".ko.gz")]
        if len(matching) != 1:
            raise ValueError(f"required kernel module missing or ambiguous: {wanted}")
        visit(matching[0])
    commands = []
    for name in order:
        data = member_bytes(kernel_archive, prefix + "/" + name, 16 * 1024 * 1024)
        guest = "/modules/" + name.removesuffix(".gz")
        if name.endswith(".gz"):
            data = gzip.decompress(data)
        put(root, guest, data)
        commands.append("/bin/busybox insmod " + shlex.quote(guest))
    return prefix.split("/")[-1], commands


def archive_newc(root, output):
    # GNU cpio handles the documented newc layout. --owner makes root-owned
    # guest files without any host chown/mknod/mount or privilege escalation.
    paths = ["."] + [str(path.relative_to(root)) for path in sorted(root.rglob("*"))]
    with (output / "initramfs.cpio").open("xb") as stream:
        subprocess.run(["cpio", "--null", "-o", "-H", "newc", "--owner=0:0"],
                       cwd=root, input=b"\0".join(os.fsencode(path) for path in paths) + b"\0",
                       stdout=stream, stderr=subprocess.PIPE, timeout=120, check=True)


def image(args):
    if bool(args.inventory) != bool(args.inventory_report) or (args.inventory and args.scenario):
        raise ValueError("--inventory and --inventory-report must be supplied together and without --scenario")
    packages, package_provenance = package_files(args.packages)
    output = owned_new(args.output)
    root = output / "root"
    root.mkdir()
    for name in ("dev", "proc", "sys", "run", "data", "bin", "payload", "etc"):
        (root / name).mkdir()
    with tarfile.open(packages["busybox-static"], ignore_zeros=True) as archive:
        put(root, "/bin/busybox", member_bytes(archive, "bin/busybox.static", 8 * 1024 * 1024), 0o755)
    (root / "bin/sh").symlink_to("busybox")
    with tarfile.open(packages["linux-virt"], ignore_zeros=True) as archive:
        kernel = member_bytes(archive, "boot/vmlinuz-virt", 64 * 1024 * 1024)
        with (output / "vmlinuz").open("xb") as stream:
            stream.write(kernel)
        release, module_commands = modules(archive, root)
    binaries = {"native-probe": args.probe, "interrupt.so": args.interposer,
                "powercut-gate.so": args.gate}
    if args.inventory:
        binaries.update({"inventory": args.inventory, "inventory-report": args.inventory_report})
    for item in args.binary:
        name, separator, host = item.partition("=")
        if not separator or not re.fullmatch(r"[A-Za-z0-9_.-]+", name) or name in binaries:
            raise ValueError("--binary must be a distinct NAME=HOST_FILE")
        binaries[name] = Path(host)
    binary_provenance = []
    for name, host in binaries.items():
        install_binary(root, host, "/payload/" + name, binary_provenance)
    scenario = {operation: ["/payload/native-probe", operation, "{root}"]
                for operation in ("init", "mutate", "verify")}
    mode = "native-probe"
    if args.inventory:
        database = "{root}/inventory.gs"
        scenario = {"init": ["/payload/inventory", "create", database],
                    "mutate": ["/payload/inventory", "place", database, CRASH_UUID, "1", "1", "2"],
                    "verify": ["/payload/inventory", "reconcile", database],
                    "report": ["/payload/inventory-report"]}
        mode = "inventory-sql"
    elif args.scenario:
        scenario = json.loads(args.scenario.read_text())
        mode = "custom-argv"
    required = {"init", "mutate", "verify"}
    if mode == "inventory-sql":
        required.add("report")
    if not isinstance(scenario, dict) or set(scenario) != required:
        raise ValueError(f"scenario must have these argv arrays: {', '.join(sorted(required))}")
    branches = []
    for operation, argv in scenario.items():
        if (not isinstance(argv, list) or not argv or len(argv) > 128 or
                any(not isinstance(value, str) or "\0" in value or len(value) > 4096 for value in argv) or
                argv[0] not in {"/payload/" + name for name in binaries}):
            raise ValueError(f"invalid scenario argv: {operation}")
        command = shlex.join([value.replace("{root}", "/data/db") for value in argv])
        branches.append(f"    {operation}) set -- {command} ;;")
    runner = """#!/bin/sh
set -eu
export PATH=/bin
B=/bin/busybox
$B mount -t proc proc /proc
$B mount -t sysfs sysfs /sys
$B mount -t devtmpfs devtmpfs /dev
exec </dev/console >/dev/console 2>&1
$B stty -F /dev/ttyS1 115200 raw -echo
exec 3>/dev/ttyS1
failed() {
    printf '{"guest_error":"init-or-mount-or-runner"}\\n' >&3
    while :; do $B sleep 60; done
}
emit_hex() {
    key=$1 file=$2
    bytes=$($B stat -c %s "$file")
    [ "$bytes" -le 262144 ] || failed
    printf '{"%s_hex":"' "$key" >&3
    $B od -An -v -tx1 "$file" | $B tr -d ' \\n' >&3
    printf '"}\\n' >&3
}
trap failed EXIT
""" + "\n".join(module_commands) + """
operation= cut= edge= observe=
for argument in $($B cat /proc/cmdline); do
    case "$argument" in
        gs_operation=*) operation=${argument#gs_operation=} ;;
        gs_cut=*) cut=${argument#gs_cut=} ;;
        gs_edge=*) edge=${argument#gs_edge=} ;;
        gs_observe=*) observe=${argument#gs_observe=} ;;
    esac
done
$B mount -t ext4 -o rw,data=ordered /dev/vda /data
if [ "$operation" = init ]; then
    $B mkdir /data/db
fi
[ -d /data/db ] || failed
printf '{"mounted":"ext4","operation":"%s"}\\n' "$operation" >&3
case "$operation" in
""" + "\n".join(branches) + """
    *) failed ;;
esac
if [ "$operation" = report ]; then
    export INVENTORY_DATABASE=/data/db/inventory.gs
fi
if [ -n "$observe" ]; then
    [ "$observe" = journal ] && [ "$operation" = verify ] && [ -z "$cut" ] || failed
    $B dd if=/data/db/inventory.gs of=/run/identity bs=4096 count=1 2>/dev/null
    emit_hex identity /run/identity
    emit_hex journal /data/db/inventory.gs.gsjournal
fi
if [ "$operation" = mutate ] || [ "$operation" = verify ]; then
    export GS_BOUNDARY_FD=3 GS_BOUNDARY_ROOT=/data/db
    export LD_PRELOAD=/payload/powercut-gate.so:/payload/interrupt.so
    export GS_VM_GATE=1
    if [ -n "$cut" ]; then
        export GS_BOUNDARY_CUT="$cut" GS_BOUNDARY_EDGE="$edge"
    fi
fi
set +e
$B setsid "$@" >/run/stdout 2>/run/stderr
status=$?
set -e
# A selected cut must hold the target forever. Even a broken gate/early error
# must not let the guest drain caches and destroy the intended cut evidence.
[ -z "$cut" ] || failed
unset LD_PRELOAD GS_VM_GATE GS_BOUNDARY_FD GS_BOUNDARY_ROOT GS_BOUNDARY_CUT GS_BOUNDARY_EDGE
emit_hex stdout /run/stdout
emit_hex stderr /run/stderr
printf '{"result":%s}\\n' "$status" >&3
# A cut target never returns from the preload gate, so no sync/unmount follows
# a selected boundary. Only completed no-cut commands cleanly drain the disk.
$B sync
$B umount /data
printf '{"clean_shutdown":true}\\n' >&3
trap - EXIT
$B poweroff -f
while :; do $B sleep 60; done
"""
    put(root, "/init", runner.encode(), 0o755)
    archive_newc(root, output)
    save(output / "guest.json", {"version": 1, "mode": mode, "scenario": scenario,
                                "kernel_release": release, "packages": package_provenance,
                                "binaries": binary_provenance,
                                "kernel_sha256": digest(output / "vmlinuz"),
                                "initramfs_sha256": digest(output / "initramfs.cpio"),
                                "module_commands": module_commands,
                                "scope": "Linux/ext4 guest on emulated flush-honoring NBD; not physical hardware or SQL qualification"})
    print(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    downloader = commands.add_parser("fetch")
    downloader.add_argument("--output", type=Path, required=True)
    builder = commands.add_parser("image")
    builder.add_argument("--packages", type=Path, required=True)
    builder.add_argument("--output", type=Path, required=True)
    builder.add_argument("--probe", type=Path, required=True)
    builder.add_argument("--interposer", type=Path, required=True)
    builder.add_argument("--gate", type=Path, required=True)
    builder.add_argument("--binary", action="append", default=[])
    builder.add_argument("--scenario", type=Path)
    builder.add_argument("--inventory", type=Path)
    builder.add_argument("--inventory-report", type=Path)
    args = parser.parse_args()
    if args.command == "fetch":
        fetch(args)
    else:
        image(args)


if __name__ == "__main__":
    main()
