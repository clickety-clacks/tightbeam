#!/usr/bin/env python3
"""One-shot counts-only Discord daily FYI. Nothing runs until explicitly invoked."""
import argparse
from datetime import datetime, time, timedelta, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
from zoneinfo import ZoneInfo

ZONE = ZoneInfo("America/Los_Angeles")
EVENT = "sentinels/discord/message"


class ReportError(Exception):
    pass


def instant(value):
    try:
        result = datetime.fromisoformat(value.replace("Z", "+00:00"))
        if result.tzinfo is None:
            raise ValueError()
        return result.astimezone(timezone.utc)
    except ValueError:
        raise ReportError("observed start must be an RFC3339 timestamp with timezone") from None


def save(path, state):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    with temporary.open("w") as stream:
        json.dump(state, stream, sort_keys=True)
        stream.write("\n")
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, path)
    directory = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def call(args):
    result = subprocess.run(["tightbeam"] + args, capture_output=True, text=True)
    try:
        if result.stdout.strip():
            value = json.loads(result.stdout)
        else:
            # Native CLI errors print a prose diagnostic and one JSON envelope
            # on stderr. Keep the operation identity, never print that envelope.
            value = next(json.loads(line) for line in reversed(result.stderr.splitlines())
                         if line.lstrip().startswith("{"))
        if not isinstance(value, dict):
            raise ValueError()
        if isinstance(value.get("error"), dict):
            value = value["error"]
    except (ValueError, StopIteration):
        raise ReportError("native command returned no JSON result; reconcile any send in progress") from None
    return value, result.returncode


def field(value, snake, camel):
    return value.get(snake) or value.get(camel)


def aggregate(guild, start, end):
    value, status = call(["sentinel", "activity", "--guild", guild,
                          "--from", str(start), "--until", str(end)])
    if status != 0:
        raise ReportError("aggregate read failed; window remains pending")
    try:
        assert set(value) == {"event", "window", "scope", "total", "channels"}
        assert value["event"] == EVENT
        assert value["window"] == {"from": start, "until": end}
        assert value["scope"] == {"guild": guild, "channels": []}
        assert type(value["total"]) is int and value["total"] >= 0
        assert isinstance(value["channels"], list)
        for channel in value["channels"]:
            assert set(channel) == {"channel", "count"}
            assert isinstance(channel["channel"], str)
            assert type(channel["count"]) is int and channel["count"] >= 0
        assert sum(c["count"] for c in value["channels"]) == value["total"]
    except (AssertionError, KeyError, TypeError):
        raise ReportError("aggregate result does not match the counts-only contract") from None
    return {"total": value["total"], "channels": value["channels"]}


def body(day, entry, observed_start):
    text = f"Discord activity for {day} (America/Los_Angeles): {entry['total']} messages observed by Tightbeam."
    if entry["partial"]:
        text += " Partial first day, from " + observed_start.astimezone(ZONE).isoformat() + "."
    for channel in entry["channels"]:
        text += f"\nChannel {channel['channel']}: {channel['count']}"
    return text + "\nCounts reflect watcher availability."


def deliver(args, journal, state, day, entry, observed_start):
    settling = entry["status"] in ("sending", "uncertain")
    if settling:
        operation = entry.get("op_id")
        if not operation:
            raise ReportError(f"{day}: delivery uncertain without operation ID; reconcile before another send")
        command = ["harklight-settle", "--op-id", operation]
    else:
        entry["status"] = "sending"
        save(journal, state)  # A crash from this point must never cause a blind second send.
        command = ["harklight-send", "--session", "new", "--type", "fyi",
                   "--sender-id", args.sender_id, "--title", f"Discord activity — {day}",
                   "--body", body(day, entry, observed_start)]
    if args.account:
        command += ["--account", args.account]
    result, status = call(command)
    for snake, camel in [("op_id", "opId"), ("message_id", "messageId"), ("handle", "handle")]:
        if value := field(result, snake, camel):
            entry[snake] = value
    outcome = result.get("outcome")
    already_committed = (settling and result.get("code") == "harklight_already_settled"
                         and result.get("reason") == "The send is already settled as committed; no operation was run."
                         and field(result, "op_id", "opId") == operation)
    if (outcome == "committed" and status == 0) or already_committed:
        entry["status"] = "committed"
    elif outcome == "refused" and not settling:
        entry["status"] = "prepared"
        entry.pop("op_id", None)
    else:
        entry["status"] = "uncertain"
    save(journal, state)
    if entry["status"] != "committed":
        raise ReportError(f"{day}: native FYI {entry['status']}; window is not complete")


def main(argv=None, *, now=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--journal", type=Path, required=True)
    parser.add_argument("--guild", required=True)
    parser.add_argument("--observed-start", required=True)
    parser.add_argument("--sender-id", required=True)
    parser.add_argument("--account")
    parser.add_argument("--reconcile", metavar="DAY", help="attach an independently recovered native send operation")
    parser.add_argument("--operation-id")
    parser.add_argument("--confirm-unsent", metavar="DAY", help="after reconciliation proves no send occurred, allow its retry")
    args = parser.parse_args(argv)
    try:
        observed_start = instant(args.observed_start)
        config = {"guild": args.guild, "observed_start": observed_start.isoformat(),
                  "sender_id": args.sender_id, "account": args.account, "timezone": ZONE.key}
        if args.journal.exists():
            try:
                state = json.loads(args.journal.read_text())
                if state["version"] != 1 or state["config"] != config or not isinstance(state["windows"], dict):
                    raise ValueError()
            except (ValueError, KeyError, TypeError):
                raise ReportError("journal is malformed or belongs to different report configuration") from None
        else:
            state = {"version": 1, "config": config, "windows": {}}
        if bool(args.reconcile) != bool(args.operation_id):
            raise ReportError("--reconcile requires --operation-id")
        for day in [args.reconcile, args.confirm_unsent]:
            if day and (day not in state["windows"] or state["windows"][day]["status"] not in ("sending", "uncertain")):
                raise ReportError("reconciliation must name an uncertain journaled window")
        if args.reconcile:
            state["windows"][args.reconcile]["op_id"] = args.operation_id
            save(args.journal, state)
        if args.confirm_unsent:
            entry = state["windows"][args.confirm_unsent]
            entry["status"] = "prepared"
            entry.pop("op_id", None)
            save(args.journal, state)
        current = (now or datetime.now(timezone.utc)).astimezone(ZONE)
        if current.hour < 8:
            print(json.dumps({"state": "not_due", "sent": 0, "zero": 0}))
            return 0
        last = current.date() - timedelta(days=1)
        day = observed_start.astimezone(ZONE).date()
        sent = zero = 0
        while day <= last:
            key = day.isoformat()
            entry = state["windows"].get(key)
            if entry is None:
                midnight = datetime.combine(day, time.min, ZONE)
                next_midnight = datetime.combine(day + timedelta(days=1), time.min, ZONE)
                start = max(midnight, observed_start)
                entry = {"from": int(start.timestamp() * 1000),
                         "until": int(next_midnight.timestamp() * 1000),
                         "partial": start > midnight, "status": "pending"}
                state["windows"][key] = entry
                save(args.journal, state)
            if entry["status"] == "pending":
                entry.update(aggregate(args.guild, entry["from"], entry["until"]))
                entry["status"] = "prepared" if entry["total"] else "zero"
                save(args.journal, state)
                if entry["status"] == "zero":
                    zero += 1
            if entry["status"] not in ("committed", "zero"):
                deliver(args, args.journal, state, key, entry, observed_start)
                sent += 1
            day += timedelta(days=1)
        print(json.dumps({"state": "complete", "sent": sent, "zero": zero}))
        return 0
    except (ReportError, OSError) as error:
        print(f"discord daily report: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
