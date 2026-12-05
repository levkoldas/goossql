#!/usr/bin/env python3
"""Decode actual prepared EXPLAIN/catalog bytes with independent Python JSON."""
import json
import subprocess
import sys


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise AssertionError(f"duplicate JSON member {key!r}")
        result[key] = value
    return result


def decode_records(executable):
    result = subprocess.run([executable], check=True, capture_output=True)
    records = {}
    for line in result.stdout.splitlines():
        if not line.startswith(b"ADMIN_"):
            continue
        label, encoded = line.split(maxsplit=1)
        name = label.decode("ascii")
        assert name not in records, name
        payload = bytes.fromhex(encoded.decode("ascii"))
        text = payload.decode("utf-8", errors="strict")
        for secret in ("EXPLAIN_PRIVATE_LITERAL_72941", "INSPECTION_PRIVATE_VALUE_62853", "SELECT ", "CREATE ", "ANALYZE t"):
            assert secret not in text, (name, secret)
        records[name] = json.loads(text, object_pairs_hook=unique_object)
    assert set(records) == {"ADMIN_EXPLAIN_ABSENT", "ADMIN_EXPLAIN_STALE", "ADMIN_EXPLAIN_GRAPH", "ADMIN_INSPECTION", "ADMIN_ESCAPING"}
    return records


def check_plan(plan, generation, warnings):
    assert plan["version"] == 1 and plan["schema_epoch"] == 9 and plan["function_epoch"] == 4
    assert plan["statistics_generation"] == generation and plan["warnings"] == warnings
    operators = {op["id"]: op for op in plan["operators"]}
    expressions = {expr["id"]: expr for expr in plan["expressions"]}
    fields = {field["id"]: field for field in plan["fields"]}
    operands = {operand["id"]: operand for operand in plan["operands"]}
    assert len(operators) == len(plan["operators"]) and plan["root"] in operators
    assert len(expressions) == len(plan["expressions"]) and len(fields) == len(plan["fields"])
    spillable = {"JOIN", "GROUP", "DISTINCT", "SORT", "SET", "WINDOW", "CTE_READ", "RECURSIVE_READ", "PROVIDER"}
    for op in operators.values():
        assert op["left"] == -1 or op["left"] in operators
        assert op["right"] == -1 or op["right"] in operators
        assert all(field in fields for field in op["projected_fields"] + op["required_fields"])
        assert isinstance(op["estimated_rows"], int) and op["estimated_rows"] >= 0
        assert isinstance(op["estimated_output_data_bytes"], int) and op["estimated_output_data_bytes"] >= 0
        predicate = op["predicate_expression_id"]
        assert predicate == -1 or predicate in expressions
        for term in op["ordering"]:
            assert term["expression_id"] in expressions
            assert type(term["descending"]) is bool and type(term["nulls_first"]) is bool
        memory = op["memory"]
        assert memory["configured_run_memory_bytes"] == 8192
        assert memory["conservative_estimated_operator_bytes"] > 0
        assert memory["spill_capable"] == (op["operator"] in spillable and op["access_path"] != "index_order")
        if op["access_path"] == "index_order":
            assert op["operator"] == "SORT" and op["ordering"]
            assert memory["estimated_materialization_data_bytes"] == memory["estimated_spill_data_bytes"] == 0
        assert memory["spill_authorized"] is False
        if "index_projection_field_ids" in op:
            assert op["operator"] == "PROJECT"
            cached = op["index_projection_field_ids"]
            assert len(cached) == len(op["projection_expression_ids"])
            assert all(field == -1 or field in operators[op["left"]]["required_fields"] and
                       fields[field]["column_id"] == 0 for field in cached)
        if op["operator"] == "SCAN":
            assert op["object_id"] == 16 and op["object_name"] == "t"
            if op["index_id"]:
                assert type(op["index_reverse"]) is bool
                assert op["index_name"] in {"ix", "uq_a", "fk_p"}
                if op["access_path"] == "covering_index_scan":
                    assert not op["index_bounds"] and not op["argument_expression_ids"]
                else:
                    assert op["access_path"] in {"index_interval", "covering_index_interval"} and op["index_bounds"]
    for expr in expressions.values():
        assert all(operand in operands for operand in expr["input_operand_ids"])
        for pc, instruction in enumerate(expr["instructions"]):
            assert instruction["pc"] == pc
            assert set(instruction) == {"pc", "opcode", "destination", "a", "b", "c", "pool_index", "target", "builtin_id"}
            for register in (instruction[k] for k in ("destination", "a", "b", "c")):
                assert register == -1 or 0 <= register < expr["register_count"]
    assert any(field["column_name"] == "a" and field["object_id"] == 16 and field["column_id"] == 1 for field in fields.values())
    assert all("name" not in field for field in fields.values())  # inferred SQL labels are private
    for cte in plan["ctes"]:
        for key in ("root", "recursive_root", "scope_root"):
            assert cte[key] == -1 or cte[key] in operators
    for subquery in plan["subqueries"]:
        assert subquery["root"] in operators
    return operators


def main():
    records = decode_records(sys.argv[1])
    assert records["ADMIN_ESCAPING"] == 'café"\\\n\t'
    absent = check_plan(records["ADMIN_EXPLAIN_ABSENT"], 76, ["statistics_absent"])
    assert any(op["operator"] == "SCAN" and op["index_id"] == 21 and op["estimated_rows"] == 1
               and op["access_path"] == "covering_index_interval" for op in absent.values())
    check_plan(records["ADMIN_EXPLAIN_STALE"], 77, ["statistics_stale"])
    graph = check_plan(records["ADMIN_EXPLAIN_GRAPH"], 77, ["statistics_stale"])
    assert {"JOIN", "GROUP", "CTE_READ"}.issubset({op["operator"] for op in graph.values()})
    assert records["ADMIN_EXPLAIN_GRAPH"]["ctes"] and records["ADMIN_EXPLAIN_GRAPH"]["aggregates"]
    inspection = records["ADMIN_INSPECTION"]
    assert inspection["version"] == 1 and inspection["schema_epoch"] == 9 and inspection["statistics_generation"] == 77
    objects = {obj["id"]: obj for obj in inspection["objects"]}
    assert set(objects) == set(range(16, 25))
    assert objects[21]["hidden"] is True and objects[21]["constraint_id"] == 20 and objects[21]["unique"] is True
    assert objects[17]["partial"] is True and objects[17]["terms"][0]["expression"] is True
    assert objects[17]["include_column_ids"] == [2]
    assert len(objects[16]["columns"]) == 7 and objects[16]["columns"][0]["has_default"] is True
    assert objects[16]["columns"][5]["generated_kind"] == 1
    summary = objects[24]["summary"]
    assert summary["format_version"] == 2 and summary["sampling_version"] == 1
    assert summary["collection_sequence"] == 55 and summary["seed"] == 71
    assert summary["total_rows"] == summary["sampled_rows"] == 3 and summary["sample_capacity"] == 4
    assert summary["changes_since_analyze"] == 2 and summary["stale"] is True and summary["sampled_estimates"] is False
    assert len(summary["columns"]) == 7 and summary["average_width"]["numerator"] == summary["logical_bytes"]
    assert summary["average_width"]["denominator"] == 3
    prefix, = summary["index_prefixes"]
    assert prefix["index_id"] == 21 and prefix["terms"] == 1 and prefix["sample_distinct"] == 3
    assert prefix["population"] == prefix["sampled_rows"] == 3 and prefix["distinct_is_sampled"] is False
    print("administrative JSON: independent decode, operator/VM graph, access estimates, privacy and persisted statistics verified")


if __name__ == "__main__":
    main()
