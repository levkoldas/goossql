"""Independent ordered, typed inventory reports for the integration and crash fixtures."""

from datetime import date, datetime, timedelta, timezone
from decimal import Decimal
from math import isfinite
from struct import pack

EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
MICROSECOND = timedelta(microseconds=1)

CRASH_UUID = "4d5aa000-0000-4000-8000-000000000001"

INVENTORY_COLUMNS = [
    [("id", 2), ("sku", 5), ("stock", 2), ("initial_stock", 2), ("price_cents", 2), ("active", 1), ("category", 5)],
    [("id", 2), ("operation_uuid", 5), ("product_id", 2), ("quantity", 2), ("unit_price_cents", 2), ("total", 2), ("note", 5), ("receipt", 6)],
    [("id", 2), ("order_id", 2), ("product_id", 2), ("delta", 2), ("operation_uuid", 5)],
    [("id", 2), ("sku", 5), ("total", 2), ("running_total", 2)],
]


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def typed_wire(results):
    """Encode typed results without conflating booleans, integers and bytes."""
    lines = []
    for q, (columns, rows) in enumerate(results):
        lines.append(f"Q\t{q}")
        for name, tag, precision, scale in columns:
            lines.append(f"C\t{tag}\t{precision}\t{scale}\t{name.encode('utf-8').hex()}")
        for row in rows:
            require(len(row) == len(columns), "row width")
            values = []
            for value, (_, tag, _, scale) in zip(row, columns, strict=True):
                if value is None:
                    values.append("N")
                elif tag in (1, 2):
                    require(type(value) is (bool if tag == 1 else int), "integer/boolean distinction")
                    values.append(f"I{int(value)}")
                elif tag == 3:
                    require(type(value) is float and isfinite(value), "finite DOUBLE type")
                    values.append("F" + pack(">d", value).hex())
                elif tag == 4:
                    require(type(value) is str, "DECIMAL type")
                    fixed = Decimal(value)
                    require(fixed.is_finite() and fixed.as_tuple().exponent == -scale, "DECIMAL scale")
                    values.append(f"I{int(fixed.scaleb(scale))}")
                elif tag == 5:
                    require(type(value) is str, "TEXT type")
                    values.append("X" + value.encode("utf-8").hex())
                elif tag == 6:
                    require(type(value) is str and value.startswith("0x"), "BLOB type")
                    values.append("X" + bytes.fromhex(value[2:]).hex())
                elif tag == 7:
                    require(type(value) is str, "DATE type")
                    values.append(f"I{date.fromisoformat(value).toordinal() - 1}")
                elif tag == 8:
                    require(type(value) is str, "TIMESTAMP type")
                    values.append(f"I{(datetime.fromisoformat(value) - EPOCH) // MICROSECOND}")
                else:
                    raise ValueError(f"unrecognized scalar tag {tag}")
            lines.append("R\t" + "\t".join(values))
    return "\n".join(lines) + "\n"


def expected_wire(rows):
    return typed_wire(([(name, tag, 0, 0) for name, tag in columns], values)
                      for columns, values in zip(INVENTORY_COLUMNS, rows, strict=True))


def crash_images():
    # Expected from the example schema seed and the campaign's single order:
    # order 1, product 1, quantity 2. Never learn expected output from the SDK.
    cable = [2, "cable", 50, 50, 200, False, "electrical"]
    old = [[[1, "widget", 100, 100, 1250, True, "hardware"], cable], [], [], []]
    new = [[[1, "widget", 98, 100, 1250, True, "hardware"], cable],
           [[1, CRASH_UUID, 1, 2, 1250, 2500, None, "0x00ff"]],
           [[1, 1, 1, -2, CRASH_UUID]], [[1, "widget", 2500, 2500]]]
    return {"old": expected_wire(old).encode("ascii"), "new": expected_wire(new).encode("ascii")}
