"""In-memory DuckDB witness using the same verified wheel as the benchmarks."""
from contextlib import closing, contextmanager
import json
from pathlib import Path
import sys

# The benchmark modules also run as scripts and import their sibling modules.
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench"))
try:
    from peers import load_duckdb
finally:
    sys.path.pop(0)


class _DuckDBOracle:
    def __init__(self, module, provenance):
        self._module = module
        self._config = {
            "threads": "1",
            "enable_external_access": "false",
            "autoinstall_known_extensions": "false",
            "autoload_known_extensions": "false",
            "temp_directory": "",
            "default_collation": "BINARY",
            "default_null_order": "NULLS_FIRST_ON_ASC_LAST_ON_DESC",
        }
        self.identity = {**provenance, "database": ":memory:", "config": dict(self._config)}

    def query(self, directory, setup, queries):
        # The harness supplies the explicitly reduced setup (no SAVEPOINT).
        # Preserve exactly what was executed, including the ordered queries.
        with (directory / "duckdb.input.sql").open("x", encoding="utf-8") as script:
            for statement in setup:
                script.write(statement + ";\n")
            for sql, _ in queries:
                script.write(sql + ";\n")

        results = []
        with (
            (directory / "duckdb.native.jsonl").open("x", encoding="utf-8") as evidence,
            closing(self._module.connect(database=":memory:", config=self._config)) as connection,
        ):
            for statement in setup:
                connection.execute(statement)
            for index, (sql, _) in enumerate(queries):
                cursor = connection.execute(sql)
                columns = [{"name": column[0], "type": str(column[1])} for column in cursor.description]
                rows = [list(row) for row in cursor.fetchall()]
                record = {"query_index": index, "columns": columns, "rows": rows}
                evidence.write(json.dumps(record, ensure_ascii=False, allow_nan=False) + "\n")
                results.append(rows)
        return results


@contextmanager
def duckdb_oracle(tools):
    """Verify the binding once, then open a fresh connection for each replay."""
    yield _DuckDBOracle(*load_duckdb(tools))
