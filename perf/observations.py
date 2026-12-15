"""Extract retained write observations without extrapolating lost records."""
import csv
import hashlib
import json
import sys
from collections import Counter
from pathlib import Path


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8")) if path.is_file() else None


def diagnostics(out):
    root = out / "diagnostics"
    primary = root / "db-gateway-v1.log"
    paths = [Path(f"{primary}.{index}") for index in (3, 2, 1)] + [primary]
    window = read_json(out / "burst-window.json") or {}
    health = read_json(out / "diagnostics-health.json")
    since, until = window.get("since_ms"), window.get("until_ms")
    gaps = []
    if not primary.is_file():
        gaps.append("No primary diagnostics segment.")
    if paths[0].is_file():
        gaps.append("Oldest rotation slot occupied. Earlier observations may have been overwritten.")
    if not health:
        gaps.append("Diagnostic sink health unavailable.")
    elif any(health.get(key, 0) for key in ("writeFailures", "droppedRecords")):
        gaps.append("Diagnostic sink reported dropped records or failed writes.")
    if since is None or until is None:
        gaps.append("Incomplete burst timing window. Counts and samples may be partial.")

    counts = Counter()
    samples = []
    commit = "sql_" + hashlib.sha256(b"COMMIT").hexdigest()[:16]
    for path in paths:
        if not path.is_file():
            continue
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                counts["malformed_rows"] += 1
                continue
            timestamp = record.get("observed_at_ms")
            if not isinstance(timestamp, int) or (since is not None and timestamp < since):
                continue
            if until is not None and timestamp >= until:
                continue
            if record.get("effect_kind") != "write":
                continue
            event = record.get("event")
            if event == "db_server_completed":
                if isinstance(record.get("queue_ms"), (int, float)):
                    samples.append(("writer_queue", "ms", record["queue_ms"]))
                if record.get("result_class") == "deadline_exceeded":
                    counts["server_write_deadline"] += 1
            elif event == "db_call_abandoned":
                counts["write_caller_abandon"] += 1
            elif event == "db_sql_completed":
                duration = record.get("duration_ms")
                if isinstance(duration, (int, float)):
                    counts["observed_write_sql"] += 1
                    if duration >= 2_000:
                        counts["slow_write_sql"] += 1
                    if record.get("statement_id") == commit:
                        counts["observed_commit"] += 1
                        samples.append(("sqlite_commit", "ms", duration))

    if counts["malformed_rows"]:
        gaps.append("Malformed or torn diagnostic rows.")
    if not counts["observed_commit"]:
        gaps.append("No instrumented SQLite COMMIT retained.")
    if not any(metric == "writer_queue" for metric, _, _ in samples):
        gaps.append("No writer queue observations retained.")
    gaps.append(
        "Caller abandonment records do not identify deadline mode. "
        "They are separate from explicit server DeadlineExceeded observations and cannot be added."
    )
    gaps.append(
        "Counts cover retained effect_kind=write rows only. Unclassified operations and read-only "
        "activity are excluded. SQL COMMIT duration is an SQLite call span, regardless of result."
    )

    if counts["observed_write_sql"]:
        for metric in ("slow_write_sql", "server_write_deadline", "write_caller_abandon"):
            samples.append((f"observed_{metric}", "count", counts[metric]))

    with (out / "samples.tsv").open("a", encoding="utf-8", newline="") as file:
        writer = csv.writer(file, delimiter="\t", lineterminator="\n")
        writer.writerows(("burst", *sample) for sample in samples)
    (out / "observation-coverage.json").write_text(
        json.dumps({"commit_statement_id": commit, "counts": dict(counts), "gaps": gaps}, indent=2)
        + "\n",
        encoding="utf-8",
    )


if __name__ == "__main__":
    diagnostics(Path(sys.argv[1]))
