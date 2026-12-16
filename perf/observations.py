"""Extract write observations from captured primary diagnostic inodes."""
import csv
import hashlib
import json
import sys
from collections import Counter
from pathlib import Path


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8")) if path.is_file() else None


def diagnostics(out):
    window = read_json(out / "burst-window.json") or {}
    health = read_json(out / "diagnostics-health.json")
    capture = read_json(out / "diagnostic-capture.json") or {}
    since, until = window.get("since_ms"), window.get("until_ms")
    paths = sorted((out / "primary-diagnostics").glob("segment-*.jsonl"))
    gaps = []
    if not capture.get("armed") or not capture.get("stopped"):
        gaps.append("Diagnostic capture did not span the gateway lifecycle.")
    if capture.get("event_overflow") or capture.get("error"):
        gaps.append("Diagnostic capture reported a file-watch error or event overflow.")
    if not paths or len(paths) != capture.get("primary_generations") or len(paths) != capture.get("captured_inodes"):
        gaps.append("Captured inode count does not match primary segment creation events.")
    teardown = read_json(out / "populated-teardown.json") or {}
    if teardown.get("status") != ":ok":
        gaps.append("Populated gateway teardown was not verified.")
    if not health:
        gaps.append("Diagnostic sink health unavailable.")
    elif any(health.get(key, 0) for key in ("writeFailures", "droppedRecords")):
        gaps.append("Diagnostic sink reported dropped records or failed writes.")
    if since is None or until is None:
        gaps.append("Incomplete burst timing window.")

    counts = Counter()
    samples = []
    deadline_ids, ordinary_abandons = set(), set()
    first = last = None
    commit = "sql_" + hashlib.sha256(b"COMMIT").hexdigest()[:16]
    for path in paths:
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines(keepends=True):
            try:
                record = json.loads(line)
                timestamp = record.get("observed_at_ms")
                if not isinstance(timestamp, int) or not line.endswith("\n"):
                    raise ValueError("unusable diagnostic row")
            except (ValueError, AttributeError):
                counts["malformed_rows"] += 1
                continue
            first = timestamp if first is None else min(first, timestamp)
            last = timestamp if last is None else max(last, timestamp)
            if record.get("effect_kind") != "write":
                continue
            event = record.get("event")
            call_id = record.get("db_call_id")
            classified_deadline = record.get("result_class") == "deadline_exceeded"
            if event == "db_call_abandoned" and not classified_deadline and isinstance(call_id, str):
                ordinary_abandons.add(call_id)
            if (since is not None and timestamp < since) or (until is not None and timestamp >= until):
                continue
            if event in ("db_call_abandoned", "db_server_completed") and classified_deadline:
                if isinstance(call_id, str):
                    deadline_ids.add(call_id)
                else:
                    counts["missing_deadline_ids"] += 1
            if event == "db_server_completed":
                if isinstance(record.get("queue_ms"), (int, float)):
                    samples.append(("writer_queue", "ms", record["queue_ms"]))
            elif event == "db_call_abandoned" and not classified_deadline:
                counts["ordinary_write_caller_abandon"] += 1
            elif event == "db_sql_completed":
                duration = record.get("duration_ms")
                if isinstance(duration, (int, float)):
                    counts["observed_write_sql"] += 1
                    if duration >= 2_000:
                        counts["slow_write_sql"] += 1
                    if record.get("statement_id") == commit:
                        counts["observed_commit"] += 1
                        samples.append(("sqlite_commit", "ms", duration))

    counts["write_deadline_exceeded"] = len(deadline_ids - ordinary_abandons)
    if first is None or since is None or first > since or until is None or last < until:
        gaps.append("Captured diagnostics do not bracket the measured burst window.")
    if counts["malformed_rows"]:
        gaps.append("Malformed or torn diagnostic rows.")
    if counts["missing_deadline_ids"]:
        gaps.append("Some deadline events had no call ID for deduplication.")
    if not counts["observed_commit"]:
        gaps.append("No instrumented SQLite COMMIT captured.")
    if not any(metric == "writer_queue" for metric, _, _ in samples):
        gaps.append("No writer queue observations captured.")

    if counts["observed_write_sql"]:
        for metric in ("slow_write_sql", "write_deadline_exceeded", "ordinary_write_caller_abandon"):
            samples.append((f"observed_{metric}", "count", counts[metric]))

    with (out / "samples.tsv").open("a", encoding="utf-8", newline="") as file:
        writer = csv.writer(file, delimiter="\t", lineterminator="\n")
        writer.writerows(("burst", *sample) for sample in samples)
    (out / "observation-coverage.json").write_text(
        json.dumps({
            "complete": not gaps,
            "first_observation_ms": first,
            "last_observation_ms": last,
            "commit_statement_id": commit,
            "counts": dict(counts),
            "gaps": gaps,
        }, indent=2) + "\n",
        encoding="utf-8",
    )
    return not gaps


if __name__ == "__main__":
    sys.exit(0 if diagnostics(Path(sys.argv[1])) else 1)
