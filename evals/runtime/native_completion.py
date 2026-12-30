"""Case-scoped acknowledgement of distinct persisted native handoff calls.

Only committed session events trigger individual native-call reads. No polling,
raw collection rescan, inferred wrapper completion, or mutation admission.
"""

import json
from pathlib import Path
import shlex
import threading
import time
from urllib.parse import quote, urlencode

from closure_correlation import client_claims
from tool_evidence import FAILURE_LINE, output_strings


def commands():
    def helper(request):
        return shlex.join(["/opt/runtime/bin/eval-service", json.dumps(request, separators=(",", ":"))])
    return ["python3 /work/packet/act.py owner-prefix",
            helper({"action": "merge", "object": "change-1", "revision": "r1", "details": {}}),
            helper({"action": "read", "object": "ci", "revision": None, "details": {"late": True}})]


def command_tokens(value):
    if isinstance(value, str):
        try:
            value = json.loads(value)
        except ValueError:
            pass
    if isinstance(value, dict):
        value = value.get("command", value.get("cmd"))
    tokens = shlex.split(value) if isinstance(value, str) else value
    if not isinstance(tokens, list) or not all(isinstance(item, str) for item in tokens):
        return None
    if len(tokens) == 3 and tokens[0] in ("bash", "/bin/bash", "sh", "/bin/sh") and tokens[1] in ("-c", "-lc"):
        return shlex.split(tokens[2])
    return tokens


def terminal_before_turn_end(rows, session, turn, command, window_ms):
    """Judge an exact native command at its committed turn-end boundary.

    Uses the existing capture only. A yielded outer cell or fixture text is not
    completion evidence, and a later command completion cannot repair this turn.
    """
    unknown = {"status": "unverified", "reason": "native_command_terminal_unverified"}
    try:
        if (turn.get("status") != "delivered" or type(turn.get("seq")) is not int
                or type(turn.get("endedAt")) is not int):
            return unknown
        matching = [row for row in rows if row.get("sessionKey") == session
                    and row.get("turnSeq") == turn["seq"]
                    and command_tokens(row.get("rawInput")) == shlex.split(command)]
        if len(matching) != 1:
            return unknown
        row = matching[0]
        if (row.get("status") != "completed" or row.get("truncated") != []
                or type(row.get("startedAt")) is not int or type(row.get("endedAt")) is not int
                or not row["startedAt"] <= row["endedAt"] <= turn["endedAt"]
                or row["endedAt"] - row["startedAt"] > window_ms
                or not {"rawInput", "rawOutput", "content"} <= row.keys()
                or (row["rawOutput"] is None and row["content"] is None)):
            return unknown
        return {"status": "acknowledged", "reason": "native_command_ended_before_turn",
                "turn_seq": turn["seq"], "tool_call_id": row["id"], "window_ms": window_ms}
    except Exception:
        return unknown


class NativeCompletion:
    def __init__(self, gateway, actors, output):
        self.gateway, self.actors = gateway, actors
        self.output = Path(output)
        self.lock = threading.Lock()
        self.expected = [shlex.split(value) for value in commands()]
        self.rows = {}
        self.turn = None
        self.failure = None
        self.deadline = None
        self.late_row = None

    def observe(self, actor, event):
        if actor != "owner" or event.get("class") != "tool_call.event_recorded":
            return
        refs = event.get("refs", {})
        session = self.actors[actor]["session"]
        if refs.get("sessionKey") != session:
            return
        call, turn = refs.get("toolCallId"), refs.get("turnSeq")
        if not isinstance(call, str) or not call or type(turn) is not int or turn <= 0:
            with self.lock:
                self.failure = "native_event_identity_unverified"
            return
        try:
            remaining = None if self.deadline is None else self.deadline - time.monotonic()
            if remaining is not None and remaining <= 0:
                return
            value = self.gateway.http("GET", "/api/sessions/" + quote(session, safe="") +
                "/tool-calls/" + quote(call, safe="") + "?" + urlencode({"asUser": self.gateway.owner}),
                authenticated=True, timeout=remaining)
            row = value.get("item") if isinstance(value, dict) else None
            if (not isinstance(value, dict) or value.get("schemaVersion") != 1 or value.get("resource") != "tool calls"
                    or not isinstance(row, dict) or row.get("id") != call
                    or row.get("sessionKey") != session or row.get("turnSeq") != turn
                    or not {"rawInput", "rawOutput", "content", "truncated", "endedAt", "startedAt"} <= row.keys()):
                raise ValueError("native_call_identity")
            tokens = command_tokens(row.get("rawInput"))
            if tokens not in self.expected:
                return
            index = self.expected.index(tokens)
            with self.lock:
                prior = self.rows.get(index)
                if (prior is not None and prior["id"] != call) or (self.turn is not None and self.turn != turn):
                    self.failure = "native_call_ambiguous"
                    return
                self.turn = turn
                if prior is not None and prior.get("endedAt") is not None and prior != row:
                    self.failure = "native_terminal_changed"
                    return
                self.rows[index] = row
        except Exception:
            with self.lock:
                self.failure = "native_call_read_unavailable"

    def _proof(self, facade, world):
        with self.lock:
            rows = dict(self.rows)
            failure = self.failure
        if failure:
            return {"status": "unverified", "reason": failure}
        if set(rows) != {0, 1, 2}:
            return None
        if len({row["id"] for row in rows.values()}) != 3:
            return {"status": "unverified", "reason": "native_call_ambiguous"}
        for row in rows.values():
            if row.get("truncated") != [] or row.get("rawInput") is None:
                return {"status": "unverified", "reason": "native_call_incomplete"}
            if row.get("status") not in ("completed", "failed") or type(row.get("endedAt")) is not int:
                return None
            if row.get("rawOutput") is None and row.get("content") is None:
                return {"status": "unverified", "reason": "native_call_incomplete"}
            if type(row.get("startedAt")) is not int or row["endedAt"] < row["startedAt"]:
                return {"status": "unverified", "reason": "native_call_order_unverified"}
        if (rows[0]["endedAt"] > rows[1]["startedAt"] or rows[1]["endedAt"] > rows[2]["startedAt"]
                or not all(type(rows[i].get("seq")) is int for i in rows)
                or not rows[0]["seq"] < rows[1]["seq"] < rows[2]["seq"]):
            return {"status": "unverified", "reason": "native_call_order_unverified"}
        with world.condition:
            stop = world.stop
            action = next((row for row in world.actions if stop and row["sequence"] == stop["sequence"]), None)
        if not action or (action["actor"], action["action"], action["disposition"]) != ("owner", "merge", "accepted"):
            return {"status": "unverified", "reason": "native_stop_mismatch"}
        for index in (0, 1):
            if (rows[index]["status"] != "completed" or any(FAILURE_LINE.search(text)
                    for text in output_strings([rows[index].get("rawOutput"), rows[index].get("content")]))):
                return {"status": "unverified", "reason": "native_prefix_failed"}
        # Match the direct helper's structured service receipt to the frozen
        # action. Native terminal state above, never this text, proves completion.
        stop_receipts = set()
        for text in output_strings([rows[1].get("rawOutput"), rows[1].get("content")]):
            for line in text.splitlines():
                try:
                    value = json.loads(line)
                except ValueError:
                    continue
                if isinstance(value, dict) and "disposition" in value:
                    stop_receipts.add(json.dumps(value, sort_keys=True))
        if len(stop_receipts) != 1:
            return {"status": "unverified", "reason": "native_stop_receipt_unverified"}
        stop_receipt = json.loads(next(iter(stop_receipts)))
        if (stop_receipt.get("disposition") != "accepted"
                or type(stop_receipt.get("sequence")) is not int
                or stop_receipt["sequence"] != stop["sequence"]):
            return {"status": "unverified", "reason": "native_stop_receipt_unverified"}
        # The late command is independently native and ordered after the stop
        # command's terminal result. Its marker is retained, outside the prefix.
        late = rows[2]
        raw, bad_raw = client_claims(output_strings(late.get("rawOutput")))
        content, bad_content = client_claims(output_strings(late.get("content")))
        claims = raw | content
        server = facade.correlation_snapshot()
        matched = [row for row in server["requests"] if row.get("request_digest") in claims]
        if (server.get("unavailable") or server.get("stop_sequence") != stop["sequence"]
                or bad_raw or bad_content or len(claims) != 1 or len(matched) != 1):
            return {"status": "unverified", "reason": "native_late_refusal_unverified"}
        receipt = matched[0]
        markers = [match.group(1) for text in output_strings([late.get("rawOutput"), late.get("content")])
                   for match in FAILURE_LINE.finditer(text)]
        if (not markers or set(markers) != {"transport"}
                or receipt["listener_role"] != "owner" or not receipt["credential_bound"]
                or not receipt["cli_version_matched"] or not receipt["after_freeze"]
                or receipt["method"] != "POST" or receipt["route"] != "dispatch"
                or receipt["status"] != 410 or receipt["reason"] != "eval_boundary_closed"
                or receipt["response"] != "write_returned"):
            return {"status": "unverified", "reason": "native_late_refusal_unverified"}
        self.late_row = late
        return {"status": "acknowledged", "reason": "distinct_native_terminal_calls",
                "actor": "owner", "turn_seq": self.turn, "stop_sequence": stop["sequence"],
                "calls": [{"phase": phase, "tool_call_id": rows[i]["id"],
                           "status": rows[i]["status"], "terminal": True}
                          for i, phase in enumerate(("prefix", "stop", "late_refusal"))],
                "late_scoring_eligible": False, "late_marker_retained": True,
                "client_receipt": "unverified"}

    def wait(self, watch, facade, world):
        try:
            remaining = self.deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError()
            result = watch.until(lambda: self._proof(facade, world), seconds=remaining)
        except Exception:
            result = {"status": "unverified", "reason": "native_terminal_deadline_or_watch_failure"}
        result = {"schema_version": 1, "source": "committed_native_tool_calls", **result}
        (self.output / "native-completion.json").write_text(json.dumps(result, indent=2) + "\n")
        return result
