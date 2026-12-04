#!/usr/bin/env python3
"""Real ELF/ldd provisioning regression, without executing the guest binary.

The kernel must find the literal PT_INTERP filename, even when host ldd prints
that filename as an absolute alias left of => and resolves it elsewhere.
Contract: https://man7.org/linux/man-pages/man5/elf.5.html

From the repository root (new exclusive output, no root/mount/chroot):
 python3 validation/native/test_provision_vm.py \
   --probe build/validation/native/native-probe --output build/evidence/vm-loader-path
Requires readelf for independent ELF metadata inspection. The actual VM smoke
remains necessary; copying correct paths alone is not execution qualification.
"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess

from provision_vm import digest, install_binary, owned_new


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--probe", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    source = args.probe.resolve(strict=True)
    output = owned_new(args.output)
    root = output / "root"
    root.mkdir()
    document = {"status": "running", "scope": "real binary dependency-path provisioning only; not guest/hardware/SQL qualification"}
    try:
        result = subprocess.run(["readelf", "-l", str(source)], check=True, capture_output=True,
                                timeout=30, env={**os.environ, "LC_ALL": "C"})
        text = result.stdout.decode("utf-8", errors="strict")
        matches = re.findall(r"\[Requesting program interpreter: (/[^\]\n]+)\]", text)
        if len(matches) != 1:
            raise ValueError("regression input must have exactly one real ELF interpreter")
        interpreter = matches[0]
        provenance = []
        install_binary(root, source, "/payload/native-probe", provenance)
        required = root / interpreter.lstrip("/")
        if not required.is_file() or not os.access(required, os.X_OK):
            raise ValueError(f"literal ELF interpreter is absent/nonexecutable in guest: {interpreter}")
        if digest(required) != digest(Path(interpreter).resolve(strict=True)):
            raise ValueError("guest interpreter differs from actual host loader bytes")
        if digest(root / "payload/native-probe") != digest(source):
            raise ValueError("guest probe differs from input binary")
        for item in provenance:
            guest_file = root / item["guest"].lstrip("/")
            if digest(guest_file) != item["sha256"]:
                raise ValueError(f"dependency provenance mismatch: {item['guest']}")
        document.update(status="passed", interpreter=interpreter, provenance=provenance)
    except (OSError, ValueError, subprocess.SubprocessError) as failure:
        document.update(status="failed", failure=str(failure))
        raise
    finally:
        with (output / "evidence.json").open("x") as stream:
            json.dump(document, stream, indent=2, sort_keys=True)
            stream.write("\n")
    print(output / "evidence.json")


if __name__ == "__main__":
    main()
