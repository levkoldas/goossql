#!/usr/bin/env python3
"""A header-only edit must change both linked and JIT native results."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile


compiler = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix="goose-native-dependencies-", dir=sys.argv[2]) as directory:
    root = Path(directory)
    env = {**os.environ, "GOOSE_HOME": str(root / "home")}
    (root / "sample.goose").write_text(
        'extern fn fixture_value() -> i32;\nfn main() { print(fixture_value()); }\n', encoding="ascii")
    (root / "sample.build").write_text(
        'c_sources = ["fixture.c"];\nc_dependencies = ["value.h"];\n', encoding="ascii")
    (root / "fixture.c").write_text(
        '#include <stdint.h>\n#include "value.h"\nint32_t fixture_value(void) { return VALUE; }\n', encoding="ascii")
    app = root / ("sample.exe" if os.name == "nt" else "sample")

    def command(*args):
        result = subprocess.run(args, cwd=root, env=env, capture_output=True, text=True, timeout=30)
        if result.returncode:
            raise RuntimeError(f"{args}: exit {result.returncode}\n{result.stdout}{result.stderr}")
        return result.stdout.strip()

    def linked():
        command(compiler, "build", "sample.goose", "-o", app)
        return command(app)

    def jit():
        return command(compiler, "run", "sample.goose")

    for value, modes in ((7, (linked, jit)), (12, (linked, jit)), (5, (jit, linked))):
        (root / "value.h").write_text(f"#define VALUE {value}\n", encoding="ascii")
        for build in modes:
            assert build() == str(value), (build.__name__, value)
print("native package cache invalidated by a header-only edit (JIT and linked)")
