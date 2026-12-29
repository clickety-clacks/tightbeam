"""Read native tool results for the helper's fixed infrastructure-failure marker.

These controller-only reads do not infer failure from shell exit status or
semantic refusals. Raw results remain private evidence, never human case text.
"""

import json
from pathlib import Path
import threading
from urllib.parse import quote, urlencode


MARKER = "eval-service-infrastructure-failure:"


def strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)
    elif isinstance(value, dict):
        for item in value.values():
            yield from strings(item)


class ToolEvidence:
    def __init__(self, gateway, actors, evidence):
        self.gateway = gateway
        self.actors = actors
        self.evidence = Path(evidence)
        self.lock = threading.Lock()
        self.reads = []
        self.failures = []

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
                        or not {"rawOutput", "content", "truncated", "endedAt"} <= row.keys()
                        or not isinstance(row["truncated"], list)):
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
                receipt.update(status="read", rows=len(rows),
                               completed=sum(row["status"] in ("completed", "failed") for row in rows),
                               pending=sum(row["endedAt"] is None for row in rows),
                               truncated=sum(bool(row["truncated"]) for row in rows))
                for row in rows:
                    if any(not isinstance(item, dict) or item.get("field") in ("rawOutput", "content")
                           for item in row["truncated"]):
                        failures.append({"reason": "native_tool_output_incomplete", "actor": actor,
                                         "tool_call_id": row["id"], "evidence_ref": ref})
                    if any(MARKER in text for text in strings([row["rawOutput"], row["content"]])):
                        failures.append({"reason": "eval_service_infrastructure_failure", "actor": actor,
                                         "tool_call_id": row["id"], "turn_seq": row["turnSeq"], "evidence_ref": ref})
            except Exception as error:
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

    def snapshot(self):
        with self.lock:
            return {"source": "native tool-call collection", "marker": MARKER,
                    "reads": list(self.reads), "failures": list(self.failures),
                    "rows_observed": any(row.get("rows", 0) for row in self.reads)}
