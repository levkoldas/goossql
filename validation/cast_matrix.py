"""The explicit SQL CAST table (§10), independent of the engine dispatcher."""


def cast_cases():
    fixed = "DECIMAL(5,2)"
    timestamp = "TIMESTAMP '1970-01-01T00:59:59.999999+01:00'"
    utc = "1969-12-31T23:59:59.999999Z"
    sources = {
        "BOOLEAN": ("TRUE", {"BOOLEAN": True, "BIGINT": 1, "DOUBLE": 1.0, fixed: "1.00", "TEXT": "true"}),
        "BIGINT": ("1", {"BOOLEAN": True, "BIGINT": 1, "DOUBLE": 1.0, fixed: "1.00", "TEXT": "1"}),
        "DOUBLE": ("-1.125e0", {"BIGINT": -1, "DOUBLE": -1.125, fixed: "-1.12", "TEXT": "-1.125"}),
        fixed: ("-1.265", {"BIGINT": -1, "DOUBLE": -1.265, fixed: "-1.26", "TEXT": "-1.265"}),
        "TEXT": ("'é'", {"BOOLEAN": ("'tRuE'", True), "BIGINT": ("'+17'", 17), "DOUBLE": ("'1.25e1'", 12.5),
                         fixed: ("'1.255'", "1.26"), "TEXT": "é", "BLOB": "0xc3a9",
                         "DATE": ("'2000-02-29'", "2000-02-29"),
                         "TIMESTAMP": ("'1970-01-01T01:00:00+01:00'", "1970-01-01T00:00:00.000000Z")}),
        "BLOB": ("X'c3a900'", {"TEXT": "é\0", "BLOB": "0xc3a900"}),
        "DATE": ("DATE '2000-02-29'", {"TEXT": "2000-02-29", "DATE": "2000-02-29",
                                      "TIMESTAMP": "2000-02-29T00:00:00.000000Z"}),
        "TIMESTAMP": (timestamp, {"TEXT": utc, "DATE": "1969-12-31", "TIMESTAMP": utc}),
    }
    permitted, nulls, rejected_pairs = [], [], []
    for source, (operand, conversions) in sources.items():
        allowed = []
        for target in sources:
            if target not in conversions:
                pair = f"{source.split('(')[0].lower()}-to-{target.split('(')[0].lower()}"
                rejected_pairs.append((pair, f"CAST({operand} AS {target})", 1004, 0))
            else:
                value = conversions[target]
                expr, expected = value if isinstance(value, tuple) else (operand, value)
                allowed.append((f"CAST({expr} AS {target})", target, expected))
        permitted.append(allowed)
        nulls.append([(f"CAST(CAST(NULL AS {source}) AS {target})", target, None) for target in sources])
    rejected_values = [
        ("bigint-to-boolean-domain", "CAST(2 AS BOOLEAN)", 1005, 0),
        ("text-to-boolean-domain", "CAST('1' AS BOOLEAN)", 1005, 0),
        ("text-to-bigint-whitespace", "CAST(' 1' AS BIGINT)", 1005, 0),
        ("text-to-decimal-exponent", "CAST('1e1' AS DECIMAL(5,2))", 1005, 0),
        ("text-to-double-overflow", "CAST('1e309' AS DOUBLE)", 1005, 0),
        ("text-to-date-not-leap", "CAST('1900-02-29' AS DATE)", 1005, 0),
        ("text-to-timestamp-no-zone", "CAST('1970-01-01T00:00:00' AS TIMESTAMP)", 1005, 0),
        ("bigint-to-decimal-overflow", "CAST(1000 AS DECIMAL(5,2))", 1005, 0),
        ("double-to-bigint-upper-bound", "CAST(9223372036854775808e0 AS BIGINT)", 1005, 0),
        ("blob-to-text-invalid-utf8", "CAST(X'ff' AS TEXT)", 1004, 4),
    ]
    return permitted, nulls, rejected_pairs, rejected_values
