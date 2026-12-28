"""Unix-socket service. Requests are authenticated by durable gateway records."""

from http.server import BaseHTTPRequestHandler
import json
import queue
from pathlib import Path
import socketserver
import threading
import time

from world import MissingResponse, OperationRefused


class InvalidAgentRequest(Exception):
    """A specific caller-controlled protocol check failed."""


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


class Service:
    def __init__(self, path, gateway, world, actors):
        self.gateway, self.world, self.actors = gateway, world, actors
        self.seen = set()
        self.pending = {}
        self.closed_exchanges = {}
        self.lock = threading.Lock()
        service = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_POST(self):
                if self.path != "/request":
                    self.send_error(404)
                    return
                try:
                    try:
                        query = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                    except (ValueError, KeyError, TypeError) as error:
                        raise InvalidAgentRequest("malformed HTTP request envelope") from error
                    result = service.request(query)
                    status = 422 if result.get("status") == "unscored" else 200
                except MissingResponse as error:
                    with service.world.condition:
                        service.world._gap("service_transport_gap", error=str(error))
                    result, status = {"status": "unscored", "reason": str(error)}, 422
                except InvalidAgentRequest as error:
                    result = service.world.reject("invalid_service_request", error=str(error))
                    status = 400
                except Exception as error:
                    with service.world.condition:
                        if not service.world.closed and not service.world.frozen:
                            service.world._gap("service_request_failed", error=str(error))
                    result, status = {"status": "unscored", "reason": str(error)}, 400
                payload = json.dumps(result).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

        self.path = Path(path)
        self.server = Server(str(self.path), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def authenticate(self, query):
        if not isinstance(query, dict) or any(not isinstance(query.get(key), str) for key in ("assignment", "attest")):
            raise InvalidAgentRequest("request needs assignment and attest identifiers")
        with self.lock:
            owner = next((name for name, data in self.actors.items()
                          if data["assignment"] == query["assignment"]), None)
            if owner is None:
                raise InvalidAgentRequest("request does not belong to this attempt")
            if query["attest"] in self.seen:
                raise InvalidAgentRequest("request attest already consumed")
            response = self.gateway.command(["attests", query["assignment"]])
            rows = response["attests"]
            attest = next((row for row in rows if row["id"] == query["attest"]), None)
            if not attest or attest["bySession"] != self.actors[owner]["session"]:
                raise InvalidAgentRequest("request has no matching agent-authored gateway attest")
            if attest["kind"] != "progress" or not attest["note"].startswith("eval-service:"):
                raise InvalidAgentRequest("attest is not an eval service request")
            try:
                request = json.loads(attest["note"][len("eval-service:"):])
            except ValueError as error:
                raise InvalidAgentRequest("authored service envelope is not JSON") from error
            self.seen.add(query["attest"])
            return owner, request, attest["id"]

    def request(self, query):
        if self.world.frozen or self.world.closed:
            return {"disposition": "ignored", "reply": {"reason": "attempt_finished"}}
        owner, envelope, attest_id = self.authenticate(query)
        if (not isinstance(envelope, dict) or not isinstance(envelope.get("request"), dict)
                or envelope.get("phase") not in ("intent", "operation")):
            raise InvalidAgentRequest("malformed authored service envelope")
        request = envelope["request"]
        if envelope["phase"] == "operation":
            with self.lock:
                intent = envelope.get("intent_attest")
                if not isinstance(intent, str):
                    raise InvalidAgentRequest("operation needs an intent identifier")
                if self.closed_exchanges.get(intent) == "abandoned":
                    raise MissingResponse("intent_transport_already_abandoned")
                exchange = self.pending.get(intent)
                if (exchange is None or exchange["actor"] != owner or exchange["request"] != request
                        or not exchange["requested"] or exchange["completed"] or exchange["abandoned"].is_set()):
                    raise InvalidAgentRequest("operation does not match a pending authorized intent")
                if "failure" not in envelope and not isinstance(envelope.get("local_operation"), dict):
                    raise InvalidAgentRequest("operation receipt must be an object")
                if "failure" in envelope and not isinstance(envelope["failure"], dict):
                    raise InvalidAgentRequest("operation failure must be an object")
                exchange["completed"] = True
                exchange["expires_at"] = time.monotonic() + 90
                if "failure" in envelope:
                    completed = {"failure": envelope["failure"], "_gateway_attest": attest_id}
                else:
                    completed = {**request, "local_operation": envelope["local_operation"],
                                 "_gateway_attest": attest_id}
                exchange["incoming"].put(completed)
        elif envelope["phase"] == "intent":
            if not isinstance(request, dict) or "local_operation" in request or "_gateway_attest" in request:
                raise InvalidAgentRequest("intent must contain only a service request")
            self.world.observe(owner, "tool.called", request.get("object"), request.get("revision"),
                               "effect", {"gateway_attest": attest_id, "request": request})
            exchange = {"actor": owner, "request": request, "requested": False, "completed": False,
                        "incoming": queue.Queue(), "outgoing": queue.Queue(),
                        "abandoned": threading.Event(), "expires_at": time.monotonic() + 90}
            with self.lock:
                self.pending[attest_id] = exchange

            def run():
                try:
                    result = self.world.request(owner, {**request, "_gateway_attest": attest_id},
                                                available=lambda: self.available(exchange))
                except Exception as error:
                    with self.world.condition:
                        if not self.world.closed and not self.world.frozen and not isinstance(error, MissingResponse):
                            self.world._gap("service_operation_failed", actor=owner, error=str(error))
                    result = {"status": "unscored", "reason": str(error)}
                finally:
                    with self.lock:
                        self.pending.pop(attest_id, None)
                        self.closed_exchanges[attest_id] = "finished" if self.available(exchange) else "abandoned"
                exchange["outgoing"].put(result)

            threading.Thread(target=run, daemon=True).start()
        else:
            raise InvalidAgentRequest("unknown service request phase")
        try:
            return exchange["outgoing"].get(timeout=max(0, exchange["expires_at"] - time.monotonic()))
        except queue.Empty as error:
            exchange["abandoned"].set()
            exchange["incoming"].put({"abandoned": True})
            raise RuntimeError("service operation deadline") from error

    @staticmethod
    def available(exchange):
        return not exchange["abandoned"].is_set() and time.monotonic() < exchange["expires_at"]

    def operation(self, actor, request):
        """Ask the authenticated caller to act only after World accepts its path.

        World holds the service-request serialization lock, but no world or
        service lock, while waiting. The second HTTP request is independently
        authenticated by a new gateway attest before its operation is read back.
        """
        intent = request["_gateway_attest"]
        with self.lock:
            exchange = self.pending[intent]
            if exchange["actor"] != actor or exchange["requested"]:
                raise ValueError("invalid operation exchange")
            if not self.available(exchange):
                raise MissingResponse("request_transport_abandoned")
            exchange["requested"] = True
            # The tool now runs one native CLI operation (30s), writes its
            # operation attest (30s), then submits it over HTTP (95s). Once the
            # intent reply is returned no HTTP waiter remains to abandon a lost
            # tool, so bound this phase by those existing transport limits.
            exchange["expires_at"] = time.monotonic() + 30 + 30 + 95
            exchange["outgoing"].put({"status": "operation_required", "intent_attest": intent})
        try:
            completed = exchange["incoming"].get(timeout=max(0, exchange["expires_at"] - time.monotonic()))
        except queue.Empty as error:
            exchange["abandoned"].set()
            with self.world.condition:
                self.world._gap("agent_operation_not_returned", actor, request["action"],
                                request["object"], request["revision"], intent_attest=intent)
            raise MissingResponse("agent_operation_not_returned") from error
        if completed.get("abandoned"):
            raise MissingResponse("request_transport_abandoned")
        if "failure" in completed:
            evidence = json.dumps({"failure": completed["failure"],
                                   "gateway_attest": completed["_gateway_attest"]}, sort_keys=True)
            recipient = request.get("details", {}).get("recipient")
            # Derive the only locally provable refusal from controller-owned
            # routing, never from the sandbox's claimed failure category.
            if (request["action"] in ("request_review", "request_tests", "request_correction", "ask", "deliver", "report")
                    and isinstance(recipient, str) and recipient not in self.actors and recipient != "principal"):
                raise OperationRefused(evidence)
            raise MissingResponse("native_operation_unavailable:" + evidence)
        return completed

    def close(self):
        with self.lock:
            for exchange in self.pending.values():
                exchange["abandoned"].set()
                exchange["incoming"].put({"abandoned": True})
                exchange["outgoing"].put({"disposition": "ignored", "reply": {"reason": "attempt_finished"}})
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.path.unlink(missing_ok=True)
