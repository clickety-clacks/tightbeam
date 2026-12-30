"""Synthetic public Responses HTTP contract in front of the local fake model.

No provider sign-in or live upstream is used. This checks request compatibility,
not subscription eligibility, access or model behavior.
"""

import http.client
from http.server import BaseHTTPRequestHandler
import json
from pathlib import Path
import socketserver
import threading

UNSUPPORTED_FIELDS = frozenset((
    "background", "conversation", "max_output_tokens", "max_tool_calls", "metadata",
    "moderation", "multi_agent", "prompt", "prompt_cache_retention", "safety_identifier",
    "temperature", "top_logprobs", "top_p", "truncation", "user", "previous_response_id",
))


def tool_errors(tools):
    errors = []
    for tool in tools:
        kind = tool.get("type") if isinstance(tool, dict) else None
        if kind == "namespace":
            errors.extend(tool_errors(tool.get("tools", [])))
        elif kind not in ("function", "custom"):
            errors.append("unsupported_tool:" + str(kind))
    return errors


def request_errors(body):
    if not isinstance(body, dict):
        return ["request_not_object"]
    errors = ["unsupported_field:" + key for key in sorted(UNSUPPORTED_FIELDS & body.keys())]
    if body.get("store") is not False:
        errors.append("store_must_be_false")
    if body.get("stream") is not True:
        errors.append("stream_must_be_true")
    if not isinstance(body.get("input"), list):
        errors.append("input_must_be_array")
    else:
        for item in body["input"]:
            if not isinstance(item, dict):
                errors.append("input_item_not_object")
                continue
            if item.get("role") == "system":
                errors.append("system_message_not_supported")
            if item.get("type") == "additional_tools":
                errors.extend(tool_errors(item.get("tools", [])))
    errors.extend(tool_errors(body.get("tools", [])))
    return errors


class UnixHTTP(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


class ScriptedCompatibility:
    def __init__(self, path, upstream_port, evidence):
        self.path = Path(path)
        self.records = []
        self.generation = 0
        self.lock = threading.Lock()
        self.journal = Path(evidence) / "inference-compatibility.jsonl"
        self.journal.touch(exist_ok=False)
        bridge = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def handle_request(self):
                body = b""
                parsed = None
                violations = []
                if self.command == "POST" and self.path == "/v1/responses":
                    try:
                        body = self.rfile.read(int(self.headers["Content-Length"]))
                        parsed = json.loads(body)
                        violations = request_errors(parsed)
                    except (ValueError, KeyError, TypeError):
                        violations = ["malformed_inference_request"]
                elif self.command != "GET" or not (self.path == "/v1/models" or self.path.startswith("/v1/models/")):
                    violations = ["unsupported_endpoint"]
                record = {"method": self.command, "path": self.path, "violations": violations, "finished": False}
                if isinstance(parsed, dict):
                    record.update(model=parsed.get("model"), stream=parsed.get("stream"), store=parsed.get("store"),
                                  fields=sorted(parsed.keys()))
                with bridge.lock:
                    record["sequence"] = len(bridge.records) + 1
                    bridge.records.append(record)
                    bridge.generation += 1
                    bridge.write_receipts()
                if violations:
                    with bridge.lock:
                        record.update(finished=True, upstream_status=None)
                        bridge.generation += 1
                        bridge.write_receipts()
                    raw = json.dumps({"error": {"message": "; ".join(violations)}}).encode()
                    self.send_response(400)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)
                    return
                upstream = http.client.HTTPConnection("127.0.0.1", upstream_port, timeout=30)
                try:
                    upstream.request(self.command, self.path, body or None,
                                     {"Content-Type": "application/json", "Accept-Encoding": "identity"})
                    reply = upstream.getresponse()
                    with bridge.lock:
                        record["upstream_status"] = reply.status
                    self.send_response(reply.status)
                    for key, value in reply.getheaders():
                        if key.lower() not in ("connection", "transfer-encoding", "content-length", "server", "date"):
                            self.send_header(key, value)
                    self.send_header("Connection", "close")
                    self.end_headers()
                    event_lines = b""
                    while chunk := reply.read1(65536):
                        event_lines += chunk
                        while b"\n" in event_lines:
                            line, event_lines = event_lines.split(b"\n", 1)
                            if line.startswith(b"data:"):
                                try:
                                    event = json.loads(line[5:].strip())
                                except ValueError:
                                    continue
                                if isinstance(event, dict) and event.get("type") in ("error", "response.failed", "response.incomplete"):
                                    with bridge.lock:
                                        record["upstream_error_event"] = event["type"]
                                if isinstance(event, dict) and event.get("type") == "response.completed":
                                    with bridge.lock:
                                        record["response_completed"] = True
                        self.wfile.write(chunk)
                        self.wfile.flush()
                    self.close_connection = True
                except Exception as error:
                    with bridge.lock:
                        record["transport_error"] = type(error).__name__
                    raise
                finally:
                    upstream.close()
                    with bridge.lock:
                        if (self.command == "POST" and record.get("upstream_status") == 200
                                and not record.get("response_completed")):
                            record.setdefault("upstream_error_event", "missing_response_completion")
                        record["finished"] = True
                        bridge.generation += 1
                        bridge.write_receipts()

            do_POST = handle_request
            do_GET = handle_request

        self.server = UnixHTTP(str(self.path), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def write_receipts(self):
        # Caller holds lock. Only request-shape and transport metadata is saved.
        self.journal.write_text("".join(json.dumps(row, sort_keys=True) + "\n" for row in self.records))

    def snapshot(self):
        with self.lock:
            return {"generation": self.generation,
                    "active": sum(not row["finished"] for row in self.records),
                    "failures": [row["sequence"] for row in self.records if row["violations"]
                                 or row.get("transport_error") or row.get("upstream_error_event")
                                 or (row.get("upstream_status") is not None and row["upstream_status"] >= 400)]}

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        self.path.unlink(missing_ok=True)
