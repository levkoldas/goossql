"""Run compiled query fixtures against independent private temporary parents."""

import argparse
from pathlib import Path
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("executables", nargs="+", type=Path)
arguments = parser.parse_args()
for executable in arguments.executables:
    with tempfile.TemporaryDirectory(prefix=f"goossql-{executable.name}-") as parent:
        subprocess.run([str(executable.resolve()), parent], check=True)
        remaining = list(Path(parent).iterdir())
        if remaining:
            raise AssertionError(f"{executable} retained temporary entries: {remaining}")
