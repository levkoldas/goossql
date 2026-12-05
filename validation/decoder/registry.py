"""Current registry generator/verifier (not a historical-format reader).

python3 validation/decoder/registry.py --emit prints the exact generated Goose
block to apply between the markers in src/registry.goose. The default --check
verifies that block, canonical byte grammar, and live persisted ID assignments.
No digest is independently maintained here. Golden pins live in unit tests.
SHA-256: https://www.rfc-editor.org/rfc/rfc6234#section-6.2
Generation is O(registry bytes + source bytes), O(registry bytes) storage.
"""

import argparse
import hashlib
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BEGIN = "// BEGIN GENERATED REGISTRY CONSTANTS\n"
END = "// END GENERATED REGISTRY CONSTANTS\n"


def registry_bytes() -> tuple[bytes, dict[str, str]]:
    data = (ROOT / "src/contract.registry").read_bytes()
    if not data.endswith(b"\n") or data.endswith(b"\n\n"):
        raise ValueError("registry requires exactly one terminal LF")
    if any(byte != 10 and not 32 <= byte <= 126 for byte in data):
        raise ValueError("registry requires printable ASCII UTF-8 and LF only")
    records = {}
    previous = ""
    for line in data.decode("ascii").splitlines():
        key, separator, value = line.partition("=")
        if not separator or not value or not re.fullmatch(r"[A-Za-z0-9_.]+", key):
            raise ValueError(f"invalid registry line: {line!r}")
        if key <= previous:
            raise ValueError(f"registry key not strictly ordered: {key}")
        previous = key
        records[key] = value
    return data, records


def declarations(data: bytes, records: dict[str, str]) -> str:
    result = BEGIN
    for name in ("format", "sql", "catalog", "key", "checksum", "schema_expression", "statistics"):
        revision = records[f"revision.{name}"]
        if not revision.isdecimal() or not 0 < int(revision) <= 0xFFFFFFFF:
            raise ValueError(f"invalid {name} revision")
        result += f"const {name.upper()}_REVISION: u32 = {revision};\n"
    result += f"const CANONICAL_LENGTH: i64 = {len(data)};\n"
    digest = hashlib.sha256(data).digest()
    result += "const SHA256: u8[32] = [\n"
    for offset in range(0, 32, 8):
        result += "    " + ",".join(f"0x{byte:02x}" for byte in digest[offset:offset + 8])
        result += ",\n" if offset < 24 else "\n"
    return result + "];\n" + END


def constants(module: str) -> dict[str, int]:
    source = (ROOT / f"src/{module}.goose").read_text(encoding="utf-8")
    return {name: int(value, 0) for name, value in re.findall(
        r"^const ([A-Z][A-Z0-9_]*)(?::\s*\w+)?\s*=\s*(0x[0-9a-fA-F]+|[0-9]+);", source, re.M)}


def check_assignments(records: dict[str, str]) -> None:
    expression = constants("expression")
    persisted_functions = {int(key[8:]): value.split(";", 1)[0]
                           for key, value in records.items() if re.fullmatch(r"builtin\.\d+", key)}
    actual_functions = {value: name[3:] for name, value in expression.items() if name.startswith("FN_")}
    expected_functions = {key: value for key, value in persisted_functions.items() if value != "unassigned"}
    if actual_functions != expected_functions:
        raise ValueError("scalar function IDs differ from registry")
    operators = {int(key[9:]): value.split(";", 1)[0]
                 for key, value in records.items() if re.fullmatch(r"operator\.\d+", key)}
    for number, name in operators.items():
        symbol = f"BOOLEAN_{name}" if name in ("NOT", "AND", "OR") else name
        if expression[symbol] != number:
            raise ValueError(f"operator mismatch: {name}")
    schema = constants("schema_expression")
    for key, value in records.items():
        if re.fullmatch(r"schema\.opcode\.\d+", key):
            name = value.split(";", 1)[0]
            symbol = {"literal": "LITERAL", "column": "COLUMN", "cast": "CAST", "unary": "UNARY",
                      "binary": "BINARY", "searched-CASE": "CASE", "builtin": "CALL"}.get(name, name)
            if schema[symbol] != int(key.rsplit(".", 1)[1]):
                raise ValueError(f"schema opcode mismatch: {name}")
    for module, key, symbols in (
        ("page", "page.type", ("IDENTITY", "STATE", "INTERNAL", "LEAF", "OVERFLOW", "FREE_TRUNK", "FREE")),
        ("page", "page.tree_kind", ("TREE_TABLE", "TREE_INDEX", "TREE_CATALOG")),
        ("value", "type.id", ("BOOLEAN", "BIGINT", "DOUBLE", "DECIMAL", "TEXT", "BLOB", "DATE", "TIMESTAMP")),
        ("catalog", None, ("TABLE", "INDEX", "CONSTRAINT_OBJECT", "VIEW", "TRIGGER", "STATISTICS")),
    ):
        actual = constants(module)
        assigned = {int(number): name for number, name in re.findall(r"(?:^|,)(\d+):([A-Za-z-]+)", records[key])} if key else None
        for number, symbol in enumerate(symbols, 1):
            if actual[symbol] != number or (assigned is not None and number not in assigned):
                raise ValueError(f"persisted enum mismatch: {module}.{symbol}")
    if schema["REVISION"] != int(records["revision.schema_expression"]):
        raise ValueError("schema expression revision mismatch")
    if constants("catalog")["REVISION"] != int(records["revision.catalog"]):
        raise ValueError("catalog revision mismatch")
    if constants("page")["SYSTEM_OWNER"] != 1:
        raise ValueError("system owner must remain 1")
    exhausted = re.search(r"(?:^|;)next-id=(\d+):exhausted-never-issued(?:;|$)", records["ids.object"])
    if exhausted is None or constants("page")["OBJECT_ID_EXHAUSTED"] != int(exhausted[1]):
        raise ValueError("exhausted ObjectId mismatch")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--emit", action="store_true")
    group.add_argument("--check", action="store_true")
    options = parser.parse_args()
    data, records = registry_bytes()
    generated = declarations(data, records)
    if options.emit:
        print(generated, end="")
        return
    source = (ROOT / "src/registry.goose").read_text(encoding="utf-8")
    start = source.index(BEGIN)
    stop = source.index(END, start) + len(END)
    if source[start:stop] != generated:
        raise ValueError("registry constants stale; regenerate with --emit")
    check_assignments(records)
    print(f"current registry: {len(data)} bytes; SHA256={hashlib.sha256(data).hexdigest()}")


if __name__ == "__main__":
    main()
