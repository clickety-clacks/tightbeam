"""Apply calibrated Tightbeam regression bounds to a shared runner result."""

import argparse
from collections import defaultdict
import csv
import json
import math
from pathlib import Path
from statistics import median
import sys


MIB = 1024 * 1024
PREFIX = "Regression bounds: "


def read_samples(path):
    groups = defaultdict(list)
    with path.open(newline="", encoding="utf-8") as file:
        rows = csv.reader(file, delimiter="\t")
        if next(rows, None) != ["journey", "metric", "unit", "value"]:
            raise ValueError("invalid samples header")
        for row in rows:
            if len(row) != 4:
                raise ValueError("invalid sample row")
            value = float(row[3])
            if not math.isfinite(value):
                raise ValueError("invalid sample value")
            groups[tuple(row[:3])].append(value)
    return groups


def evaluate(groups):
    checks = []

    def check(name, keys, statistic, limit, unit):
        values = [groups.get(key, []) for key in keys]
        observed = statistic(*values) if all(values) else None
        checks.append({
            "name": name, "observed": observed, "limit": limit, "unit": unit,
            "status": "unavailable" if observed is None else
                      "failed" if observed > limit else "passed",
        })

    rss = [("burst", "gateway_rss", "bytes")]
    check("sampled gateway peak RSS", rss, max, 1024 * MIB, "bytes")
    check("sustained gateway RSS growth", rss,
          lambda values: median(values[-4:]) - median(values[:4])
          if len(values) >= 8 else None, 256 * MIB, "bytes")
    check("populated boot", [("startup", "populated_ready", "ms")], max, 30_000, "ms")
    for metric in (
        "wake_to_delivery", "fact_to_delivery", "condition_fact_to_delivery",
        "dispatch_to_delivery", "wake_to_turn_end", "fact_to_turn_end",
        "dispatch_to_turn_end",
    ):
        check(metric + " p95", [("burst", metric, "ms")],
              lambda values: sorted(values)[math.ceil(len(values) * .95) - 1],
              10_000, "ms")
    check("observed write timeouts and abandons", [
        ("burst", "observed_write_deadline_exceeded", "count"),
        ("burst", "observed_ordinary_write_caller_abandon", "count"),
    ], lambda deadlines, abandons: sum(deadlines) + sum(abandons), 1, "count")
    return checks


def apply(output):
    path = output / "result.json"
    try:
        result = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        # Do not replace missing/failed measurement artifacts with fabricated results.
        print(PREFIX + "no readable measurement result; see measurement logs.", file=sys.stderr)
        return 2

    previous = result.get("regression_bounds", {})
    measurement_status = previous.get("measurement_status", result["status"])
    errors = [error for error in result["errors"] if not error.startswith(PREFIX)]
    if measurement_status != "passed":
        result["regression_bounds"] = {
            "schema_version": 1,
            "measurement_status": measurement_status,
            "status": "not_evaluated",
            "checks": [],
        }
        result["errors"] = errors
        path.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n", encoding="utf-8")
        print(PREFIX + "not evaluated because measurement failed; see measurement logs.")
        return 0
    try:
        checks = evaluate(read_samples(output / "samples.tsv"))
        failures = [
            PREFIX + check["name"] + (
                "; required observations unavailable." if check["observed"] is None else
                f" = {check['observed']:.6g} {check['unit']} exceeds {check['limit']:.6g} {check['unit']}."
            )
            for check in checks if check["status"] != "passed"
        ]
    except (OSError, ValueError):
        checks = []
        failures = [PREFIX + "samples unavailable or invalid; see measurement logs."]

    unavailable = not checks or any(check["status"] == "unavailable" for check in checks)
    status = "unavailable" if unavailable else "failed" if failures else "passed"
    result["regression_bounds"] = {
        "schema_version": 1,
        "measurement_status": measurement_status,
        "status": status,
        "checks": checks,
    }
    result["errors"] = errors + failures
    result["status"] = "failed" if result["errors"] or measurement_status != "passed" else "passed"
    path.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    for failure in failures:
        print(failure, file=sys.stderr)
    return 2 if unavailable else int(bool(failures))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="Suite directory containing result.json and samples.tsv")
    sys.exit(apply(parser.parse_args().output))
