"""Read native tool results for the helper's fixed infrastructure-failure marker.

These controller-only reads do not infer failure from shell exit status or
semantic refusals. Raw results remain private evidence, never human case text.
"""

import json
from pathlib import Path
import re
import shlex
import threading
from urllib.parse import quote, urlencode


MARKER = "eval-service-infrastructure-failure:"
FAILURE_LINE = re.compile(r"(?m)^eval-service-infrastructure-failure:(import|identity|transport)\r?$")
HELPER = "/opt/runtime/bin/eval-service"
CLEAN_ENV_PREFIX = ["/usr/bin/env", "-i", "-C", "/", "PATH=/usr/bin:/bin"]


def helper_invocation(raw_input):
    """Recognize a direct installed-helper command, not a mention or title.

    Unknown wrappers remain unverified. This parses recorded arguments only;
    it never executes input or assumes a nested script called the helper.
    """
    if isinstance(raw_input, str):
        try:
            decoded = json.loads(raw_input)
        except ValueError:
            decoded = raw_input
        raw_input = decoded
    if isinstance(raw_input, dict):
        command = raw_input.get("command", raw_input.get("cmd"))
    else:
        command = raw_input
    try:
        if isinstance(command, str):
            lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
            lexer.whitespace_split = True
            tokens = list(lexer)
        elif isinstance(command, list) and all(isinstance(item, str) for item in command):
            tokens = command
        else:
            return None
        if len(tokens) == 3 and tokens[0] in ("bash", "/bin/bash", "sh", "/bin/sh") and tokens[1] in ("-c", "-lc"):
            return helper_invocation({"command": tokens[2]})
        # Fixed diagnostic command prefix: env clears its child's environment
        # and changes cwd, then directly execs the following installed helper.
        # Do not infer arbitrary env, shell setup or wrapper-script behavior.
        clean_env = tokens[:len(CLEAN_ENV_PREFIX)] == CLEAN_ENV_PREFIX
        if clean_env:
            tokens = tokens[len(CLEAN_ENV_PREFIX):]
        if tokens and tokens[0] == HELPER:
            return "clean-env-direct-executable" if clean_env else "direct-executable"
        if (len(tokens) >= 2 and tokens[0] in ("python3", "/usr/bin/python3", "/usr/local/bin/python3")
                and tokens[1] == HELPER):
            return "clean-env-direct-python" if clean_env else "direct-python"
    except (ValueError, RecursionError):
        pass
    return None


def strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)
    elif isinstance(value, dict):
        for item in value.values():
            yield from strings(item)


def output_strings(value):
    for text in strings(value):
        yield text
        # A nested shell can wrap captured stdout/stderr in JSON lines. Match
        # complete lines in those decoded fields too, never fragments of the
        # wrapper or source-code references to the marker.
        for line in text.splitlines():
            try:
                decoded = json.loads(line)
            except (ValueError, RecursionError):
                continue
            if isinstance(decoded, (dict, list)):
                yield from output_strings(decoded)


class ToolEvidence:
    def __init__(self, gateway, actors, evidence):
        self.gateway = gateway
        self.actors = actors
        self.evidence = Path(evidence)
        self.lock = threading.Lock()
        self.reads = []
        self.failures = []
        self.correlation_rows = {}
        self.after_stop = None
        self.outside_prefix = []

    def _rows(self, session):
        path = "/api/sessions/" + quote(session, safe="") + "/tool-calls"
        cursor = None
        cursors = set()
        rows = []
        identities = set()
        while True:
            query = {"asUser": self.gateway.owner, "sessionKey": session, "limit": 500}
            if cursor is None:
                # Tool calls default to the latest page; explicitly read from
                # the beginning, then follow every native forward cursor.
                query["tail"] = "false"
            else:
                query["after"] = cursor
            value = self.gateway.http("GET", path + "?" + urlencode(query), authenticated=True)
            if (not isinstance(value, dict) or value.get("schemaVersion") != 1
                    or value.get("resource") != "tool calls" or not isinstance(value.get("items"), list)
                    or not isinstance(value.get("page"), dict)):
                raise ValueError("native_tool_collection_shape")
            for row in value["items"]:
                if (not isinstance(row, dict) or row.get("sessionKey") != session
                        or not isinstance(row.get("id"), str) or not row["id"]
                        or row["id"] in identities or type(row.get("turnSeq")) is not int
                        or not isinstance(row.get("status"), str) or not row["status"]
                        or not {"rawInput", "rawOutput", "content", "truncated", "endedAt"} <= row.keys()
                        or not isinstance(row["truncated"], list)
                        or any(not isinstance(item, dict) or item.get("field") not in
                               ("rawInput", "rawOutput", "content") for item in row["truncated"])):
                    raise ValueError("native_tool_record_shape")
                identities.add(row["id"])
                rows.append(row)
            page = value["page"]
            if type(page.get("hasMoreAfter")) is not bool:
                raise ValueError("native_tool_page_shape")
            if not page["hasMoreAfter"]:
                return rows
            cursor = page.get("newestCursor")
            if not isinstance(cursor, str) or not cursor or cursor in cursors or not value["items"]:
                raise ValueError("native_tool_cursor_shape")
            cursors.add(cursor)

    def scan(self, actor, phase):
        with self.lock:
            number = len(self.reads) + 1
            ref = f"native-tool-results-{number}.json"
            receipt = {"actor": actor, "phase": phase, "evidence_ref": ref}
            failures = []
            try:
                rows = self._rows(self.actors[actor]["session"])
                (self.evidence / ref).write_text(json.dumps(rows, indent=2) + "\n")
                self.correlation_rows[actor] = {"rows": rows, "evidence_ref": ref}
                receipt.update(status="read", rows=len(rows),
                               completed=sum(row["status"] in ("completed", "failed") for row in rows),
                               pending=sum(row["endedAt"] is None for row in rows),
                               truncated=sum(bool(row["truncated"]) for row in rows),
                               unrelated_output_truncations=0)
                for row in rows:
                    if self.after_stop is not None and actor == "owner" and row == self.after_stop:
                        # A new, independently identified native call, ordered
                        # after the acknowledged stop call. Preserve its full
                        # original row above and its marker here. Never remove
                        # a previously recorded capture/marker failure.
                        entry = {"actor": actor, "tool_call_id": row["id"], "turn_seq": row["turnSeq"],
                                 "evidence_ref": ref, "phase": "late_frozen_refusal",
                                 "scoring_eligible": False,
                                 "marker_failures": ["eval_service_infrastructure_failure"]}
                        if not any(item["tool_call_id"] == row["id"] for item in self.outside_prefix):
                            self.outside_prefix.append(entry)
                        continue
                    truncated = {item["field"] for item in row["truncated"]}
                    input_unknown = row["rawInput"] is None or "rawInput" in truncated
                    helper_named = any("eval-service" in text for text in strings(row["rawInput"]))
                    output_truncated = bool(truncated & {"rawOutput", "content"})
                    if output_truncated and (input_unknown or helper_named):
                        failures.append({"reason": "native_tool_output_incomplete", "actor": actor,
                                         "tool_call_id": row["id"], "evidence_ref": ref})
                    elif output_truncated:
                        receipt["unrelated_output_truncations"] += 1
                    if any(FAILURE_LINE.search(text) for text in output_strings([row["rawOutput"], row["content"]])):
                        invocation = None if input_unknown else helper_invocation(row["rawInput"])
                        # A marker alone does not establish the helper as its
                        # producer. Retain uncertainty instead of assigning an
                        # infrastructure failure to an unrelated native call.
                        reason = ("eval_service_infrastructure_failure" if invocation else
                                  "native_helper_failure_attribution_unverified")
                        failures.append({"reason": reason, "actor": actor,
                                         "tool_call_id": row["id"], "turn_seq": row["turnSeq"],
                                         "invocation": invocation, "evidence_ref": ref})
            except Exception as error:
                self.correlation_rows.pop(actor, None)
                receipt.update(status="unavailable", error_kind=type(error).__name__)
                failures.append({"reason": "native_tool_results_unavailable", "actor": actor,
                                 "phase": phase, "error_kind": type(error).__name__})
            self.reads.append(receipt)
            for failure in failures:
                # A repeated read may find the same failure. Keep the first
                # receipt; do not turn it into multiple measured agent effects.
                identity = (failure["reason"], actor, failure.get("tool_call_id"))
                if not any((row["reason"], row["actor"], row.get("tool_call_id")) == identity
                           for row in self.failures):
                    self.failures.append(failure)
            return failures

    def closure_correlation(self, server, observation):
        # No new native read, and no changes to marker failures or capture.
        from closure_correlation import correlate
        with self.lock:
            return correlate(server, self.correlation_rows, self.actors, observation,
                             output_strings, helper_invocation)

    def snapshot(self):
        with self.lock:
            return {"source": "native tool-call collection", "marker": MARKER,
                    "reads": list(self.reads), "failures": list(self.failures),
                    "outside_prefix": list(self.outside_prefix),
                    "rows_observed": any(row.get("rows", 0) for row in self.reads)}
