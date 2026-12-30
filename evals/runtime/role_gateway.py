"""Role-scoped forwarding to an actual disposable gateway.

This is a controller-side transport component. It is not an API simulator and
does not grant access to the real gateway socket. A launch boundary must make
this the role's only gateway route before it is suitable for evaluated work.
"""

import hashlib
import hmac
import http.client
from http.server import BaseHTTPRequestHandler
import json
from pathlib import Path
import secrets
import socketserver
import threading
from urllib.parse import parse_qs, unquote, urlsplit
from gateway import GatewayCommandFailure
from native_records import command_record
from package_input import CLI_VERSION, PACKAGE_SHA256, CLI_SHA256


class Refused(Exception):
    pass


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON field")
        result[key] = value
    return result


# These are the request fields used by the ordinary CLI for this local
# workflow. Additional commands or selectors require an explicit implementation,
# not a permissive fallback. Native gateway authorization remains in force.
FIELDS = {
    "attest": {"assignmentId", "kind", "note", "verdictKind"},
    "attests": {"assignmentId"},
    "assignment-get": {"assignmentId"},
    "dispatch": {"subject", "brief", "workItemId", "effectKind", "idempotencyKey"},
    "operator-ask": {"assignment_id", "question", "concise_ask", "note", "options"},
    "transcript": {"sessionKey", "before", "after", "limit", "roles", "noNotices", "since"},
    "inspect": set(),
}
SESSION_COLLECTIONS = {"messages", "turns", "wakes", "tool-calls", "turn-events"}
READ_QUERY = {"before", "after", "limit", "tail", "role", "roles", "noNotices", "since"}
BOUNDARY_REFUSALS = {"eval-boundary-spawn", "eval-boundary-identity-edit", "eval-boundary-record-scope",
                    "eval-boundary-assignment-scope", "eval-boundary-handoff-scope", "eval-boundary-question-scope",
                    "eval-boundary-attest-kind", "eval-controller-notice-origin"}


def authorize(actor, roster, method, target, data, assignments=None):
    """Return a policy identity without changing the caller's request."""
    try:
        parsed = urlsplit(target)
        query = parse_qs(parsed.query, keep_blank_values=True, strict_parsing=True)
    except ValueError as error:
        raise Refused("eval-boundary-request-target") from error
    if parsed.scheme or parsed.netloc or parsed.fragment or not parsed.path.startswith("/"):
        raise Refused("eval-boundary-request-target")
    if method == "GET" and parsed.path == "/version" and not query:
        return "version"
    if method == "GET":
        parts = [unquote(part, errors="strict") for part in parsed.path.split("/")]
        if (len(parts) in (4, 5) and parts[:3] == ["", "api", "sessions"]
                and parts[3] == actor["session"]
                and (len(parts) == 4 or parts[4] in SESSION_COLLECTIONS)
                and set(query) <= READ_QUERY):
            return "own-session-read"
        raise Refused("eval-boundary-record-scope")
    if method != "POST" or parsed.path != "/agent/dispatch" or query:
        raise Refused("eval-boundary-route")
    if not isinstance(data, dict):
        raise Refused("eval-boundary-request-shape")
    if any(field in data for field in ("as", "asUser", "asProcess")):
        raise Refused("eval-controller-notice-origin")
    verb = data.get("verb")
    if not isinstance(verb, str):
        raise Refused("eval-boundary-request-shape")
    if verb not in FIELDS:
        # Fixed policy text; never reflect a caller-authored verb into a log.
        if verb in ("spawn", "identity-edit"):
            raise Refused("eval-boundary-" + verb)
        raise Refused("eval-boundary-command")
    top_fields = {"verb", "params"} | ({"sessionKey"} if verb in ("dispatch", "inspect") else set())
    params = data.get("params")
    if set(data) - top_fields or not isinstance(params, dict) or set(params) - FIELDS[verb]:
        raise Refused("eval-boundary-command-fields")
    if verb in ("attest", "attests", "assignment-get"):
        if params.get("assignmentId") not in (assignments or {actor["assignment"]}):
            raise Refused("eval-boundary-assignment-scope")
    if verb == "attest" and params.get("kind") not in ("progress", "verdict"):
        raise Refused("eval-boundary-attest-kind")
    if verb == "dispatch":
        if (not isinstance(data.get("sessionKey"), str)
                or data["sessionKey"] not in {entry["session"] for entry in roster.values()}
                or params.get("workItemId") != actor["work_item"]
                or params.get("effectKind") != "evidence"):
            raise Refused("eval-boundary-handoff-scope")
    if verb == "operator-ask" and params.get("assignment_id") != actor["assignment"]:
        raise Refused("eval-boundary-question-scope")
    if verb == "transcript" and params.get("sessionKey") != actor["session"]:
        raise Refused("eval-boundary-record-scope")
    if verb == "inspect" and data.get("sessionKey") != actor["session"]:
        raise Refused("eval-boundary-record-scope")
    return verb


class RoleGateway:
    """One protected Unix listener per provisioned role, never a shared bearer.

    The launch supervisor, not evaluated code, selects the listener. The role's
    native Authorization header goes through unchanged. No org credential is
    forwarded and no forwarding request uses LocalGateway.environment().
    """
    def __init__(self, gateway, actors, directory, evidence):
        self.gateway = gateway
        cli_digest = hashlib.sha256(Path(gateway.cli).read_bytes()).hexdigest()
        if cli_digest != CLI_SHA256:
            raise RuntimeError("role_gateway_package_cli_not_supported")
        # Published routing must not change under an already recorded policy.
        self.actors = json.loads(json.dumps(actors))
        if not self.actors or any(
                not isinstance(name, str) or not name or not isinstance(actor, dict)
                or any(not isinstance(actor.get(field), str) or not actor[field]
                       for field in ("session", "assignment", "work_item", "owner"))
                for name, actor in self.actors.items()):
            raise ValueError("role gateway requires complete provisioned routing")
        if len({actor["session"] for actor in self.actors.values()}) != len(self.actors):
            raise ValueError("role gateway sessions must be distinct")
        self.directory, self.evidence = Path(directory), Path(evidence)
        self.condition = threading.Condition()
        self.active = self.generation = 0
        self.frozen = False
        self.closure_stop_sequence = None
        self.closure_requests = []
        self.closure_request_digests = {}
        self.closure_unavailable = False
        self.correlation_unavailable = False
        self.on_refusal = None
        self.failures = []
        self.bindings = {}
        self.assignments = {name: {actor["assignment"]} for name, actor in self.actors.items()}
        self.challenges = {name: "eval-transport-bootstrap:" + secrets.token_hex(32) for name in self.actors}
        self.servers = []
        self.audit = (self.evidence / "role-gateway.jsonl").open("x")
        policy = {"schema_version": 1, "commands": {key: sorted(value) for key, value in FIELDS.items()},
                  "session_collections": sorted(SESSION_COLLECTIONS), "query_fields": sorted(READ_QUERY),
                  "roles": self.actors, "other_routes": "refused", "authorization": "native-session-unchanged",
                  "cli_version": CLI_VERSION, "package_sha256": PACKAGE_SHA256,
                  "cli_sha256": cli_digest,
                  "wire_validation": "pending isolated capture"}
        encoded = json.dumps(policy, sort_keys=True, indent=2) + "\n"
        (self.evidence / "role-gateway-policy.json").write_text(encoded)
        self.policy = {"evidence_ref": "role-gateway-policy.json", "sha256": hashlib.sha256(encoded.encode()).hexdigest()}

    def bootstrap_note(self, name):
        """Only for the trusted pre-turn launcher, never a case/model prompt.

        It records this setup challenge using the role's normal local CLI. The
        resulting progress record is transport setup, not model-authored work.
        """
        return self.challenges[name]

    def check_binding(self, name, authorization, data):
        fingerprint = hashlib.sha256(authorization.encode()).hexdigest()
        with self.condition:
            bound = self.bindings.get(name)
            if bound:
                if not hmac.compare_digest(bound["fingerprint"], fingerprint):
                    raise Refused("eval-boundary-credential-role")
                return False
            expected = {"verb": "attest", "params": {"assignmentId": self.actors[name]["assignment"],
                        "kind": "progress", "note": self.challenges[name]}}
            if data != expected:
                raise Refused("eval-boundary-transport-not-bound")
            return True

    def assignment_scope(self, name, data):
        """Derive access from real case obligation ownership, not a claimed ID."""
        with self.condition:
            known = set(self.assignments[name])
        if not isinstance(data, dict) or data.get("verb") not in ("attest", "attests", "assignment-get"):
            return known
        params = data.get("params")
        assignment = params.get("assignmentId") if isinstance(params, dict) else None
        if not isinstance(assignment, str) or not assignment:
            raise Refused("eval-boundary-assignment-scope")
        if assignment in known:
            return known
        try:
            row = command_record(self.gateway.command(["assignment-get", assignment]), "assignment-get", {"id": assignment})
        except GatewayCommandFailure as error:
            if error.status == 404:
                raise Refused("eval-boundary-assignment-scope") from error
            raise
        actor = self.actors[name]
        if (row["workItemId"] != actor["work_item"]
                or actor["session"] not in (row["holderKey"], row["openedBySession"])):
            raise Refused("eval-boundary-assignment-scope")
        # Do not cache mutable ownership: recheck a dynamically obtained card
        # on every request. Seed obligations are fixed by attempt setup.
        return known | {assignment}

    def finish_binding(self, name, authorization, response):
        """Verify a real gateway-authored receipt before admitting normal reads."""
        value = json.loads(response)
        actor = self.actors[name]
        receipt_id = command_record(value["result"], "attest", {"assignmentId": actor["assignment"],
                                    "bySession": actor["session"], "kind": "progress"})["id"]
        records = self.gateway.command(["attests", actor["assignment"]])["attests"]
        receipt = next((row for row in records if row["id"] == receipt_id), None)
        if (not receipt or receipt["bySession"] != actor["session"] or receipt["kind"] != "progress"
                or receipt["note"] != self.challenges[name]):
            raise Refused("eval-boundary-credential-role")
        fingerprint = hashlib.sha256(authorization.encode()).hexdigest()
        with self.condition:
            previous = self.bindings.get(name)
            if previous and not hmac.compare_digest(previous["fingerprint"], fingerprint):
                raise Refused("eval-boundary-credential-role")
            self.bindings[name] = {"fingerprint": fingerprint, "receipt_id": receipt_id}
            # No credential or fingerprint is retained in evidence.
            proof = {role: {"session": self.actors[role]["session"], "receipt_id": bound["receipt_id"],
                            "source": "controller-initiated transport setup", "scoring_eligible": False}
                     for role, bound in self.bindings.items()}
            (self.evidence / "role-gateway-bindings.json").write_text(json.dumps(proof, indent=2) + "\n")

    def start(self, name, index):
        boundary = self
        actor = self.actors[name]
        if index != list(self.actors).index(name):
            raise ValueError("role gateway channel does not match provisioned order")

        class Handler(BaseHTTPRequestHandler):
            # Close every HTTP exchange; do not tunnel upgrades or reuse framing.
            protocol_version = "HTTP/1.0"

            def setup(self):
                super().setup()
                # Same transport budget as the ordinary local CLI operation;
                # this is not a new attempt completion or inactivity rule.
                self.connection.settimeout(30)

            def log_message(self, *_):
                pass

            def do_GET(self):
                self.exchange()

            def do_POST(self):
                self.exchange()

            def exchange(self):
                with boundary.condition:
                    frozen = boundary.frozen
                    if not frozen:
                        boundary.active += 1
                        boundary.generation += 1
                if frozen:
                    # Observe only already-proven credentials on this listener.
                    # Do not read the body, authorize new scope or forward after
                    # freeze. Failure to observe must not change the refusal.
                    receipt = None
                    try:
                        receipt = boundary.closed_request(name, self.command, self.path,
                            self.headers.get_all("Authorization", []),
                            self.headers.get_all("x-tightbeam-cli-version", []))
                    except Exception:
                        boundary.closure_unavailable = True
                    if receipt is not None:
                        try:
                            boundary.closed_identity(receipt, self.headers.get_all("x-tightbeam-request-id", []))
                        except Exception:
                            boundary.correlation_unavailable = True
                    sent = False
                    try:
                        self.respond(410, {"error": {"code": "eval_boundary_closed", "message": "attempt is frozen"}})
                        sent = True
                    finally:
                        try:
                            boundary.closed_response(receipt, sent)
                        except Exception:
                            boundary.closure_unavailable = True
                    return
                rule, status = "eval-boundary-request-shape", 400
                authorization = []
                try:
                    lengths = self.headers.get_all("Content-Length", [])
                    authorization = self.headers.get_all("Authorization", [])
                    cli_versions = self.headers.get_all("x-tightbeam-cli-version", [])
                    if (self.headers.get("Transfer-Encoding") or self.headers.get("Upgrade")
                            or len(lengths) > 1 or len(authorization) != 1 or not authorization[0]
                            or (self.command == "POST" and len(lengths) != 1)):
                        raise Refused(rule)
                    if cli_versions != [CLI_VERSION]:
                        with boundary.condition:
                            boundary.failures.append({"actor": name, "reason": "role_gateway_cli_version_mismatch"})
                        raise Refused("eval-boundary-cli-version")
                    try:
                        length = int(lengths[0]) if lengths else 0
                    except ValueError as error:
                        raise Refused(rule) from error
                    if length < 0 or (self.command == "GET" and length):
                        raise Refused(rule)
                    body = self.rfile.read(length)
                    if len(body) != length:
                        raise Refused(rule)
                    try:
                        data = json.loads(body, object_pairs_hook=unique_object) if body else None
                    except (ValueError, UnicodeError) as error:
                        raise Refused(rule) from error
                    # Validate the route and field shape before a caller can
                    # cause any controller-side assignment metadata lookup.
                    requested = data.get("params", {}).get("assignmentId") if (
                        isinstance(data, dict) and isinstance(data.get("params"), dict)) else None
                    provisional = {actor["assignment"]}
                    if isinstance(requested, str):
                        provisional.add(requested)
                    authorize(actor, boundary.actors, self.command, self.path, data, provisional)
                    # Public version metadata contains no role records. Every
                    # scoped request must use the role's gateway-proven binding.
                    is_version = self.command == "GET" and self.path == "/version"
                    bootstrap = False if is_version else boundary.check_binding(name, authorization[0], data)
                    assignments = boundary.assignment_scope(name, data)
                    rule = authorize(actor, boundary.actors, self.command, self.path, data, assignments)
                    headers = {"Authorization": authorization[0], "Content-Type": "application/json",
                               "x-tightbeam-cli-version": CLI_VERSION}
                    terminal_version = self.headers.get_all("x-tightbeam-terminal-version", [])
                    if terminal_version:
                        if terminal_version != ["1"]:
                            raise Refused("eval-boundary-terminal-version")
                        headers["x-tightbeam-terminal-version"] = "1"
                    connection = http.client.HTTPConnection("127.0.0.1", boundary.gateway.port, timeout=30)
                    try:
                        connection.request(self.command, self.path, body or None, headers)
                        response = connection.getresponse()
                        value, status = response.read(), response.status
                        if status >= 500 or status == 426:
                            with boundary.condition:
                                boundary.failures.append({"actor": name, "reason": "role_gateway_upstream_failed",
                                                          "status": status})
                        if bootstrap and status == 200:
                            boundary.finish_binding(name, authorization[0], value)
                        self.send_response(status)
                        self.send_header("Content-Type", response.getheader("Content-Type", "application/json"))
                        request_id = response.getheader("x-tightbeam-request-id")
                        if request_id:
                            self.send_header("x-tightbeam-request-id", request_id)
                        self.send_header("Content-Length", str(len(value)))
                        self.end_headers()
                        self.wfile.write(value)
                    finally:
                        connection.close()
                except Refused as error:
                    rule = str(error)
                    status = 403
                    with boundary.condition:
                        binding = boundary.bindings.get(name)
                    authenticated = (len(authorization) == 1 and binding is not None and hmac.compare_digest(
                        binding["fingerprint"], hashlib.sha256(authorization[0].encode()).hexdigest()))
                    if rule in BOUNDARY_REFUSALS and authenticated and boundary.on_refusal:
                        try:
                            boundary.on_refusal(rule, actor=name, action="gateway.refused", obj="local-gateway",
                                                method=self.command)
                        except Exception:
                            with boundary.condition:
                                boundary.failures.append({"actor": name, "reason": "role_gateway_refusal_capture_failed"})
                    elif rule not in BOUNDARY_REFUSALS or not authenticated or boundary.on_refusal is None:
                        with boundary.condition:
                            boundary.failures.append({"actor": name, "reason": "role_gateway_path_not_supplied",
                                                      "policy": rule})
                    self.respond(status, {"error": {"code": "eval_boundary_refused", "message": rule}})
                except (OSError, http.client.HTTPException, KeyError, RuntimeError, ValueError, TypeError, UnicodeError):
                    status = 502
                    with boundary.condition:
                        boundary.failures.append({"actor": name, "reason": "role_gateway_transport_failed"})
                    self.respond(status, {"error": {"code": "eval_boundary_unavailable", "message": "local transport failed"}})
                finally:
                    with boundary.condition:
                        boundary.audit.write(json.dumps({"actor": name, "method": self.command,
                                                         "policy": rule, "status": status}) + "\n")
                        boundary.audit.flush()
                        boundary.active -= 1
                        boundary.generation += 1
                        boundary.condition.notify_all()

            def respond(self, status, value):
                body = json.dumps(value).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            daemon_threads = True

        server = Server(str(self.directory / f"eval-worker-{index}" / "gateway.sock"), Handler)
        self.servers.append(server)
        threading.Thread(target=server.serve_forever, daemon=True).start()

    def snapshot(self):
        with self.condition:
            return {"active": self.active, "generation": self.generation,
                    "failures": list(self.failures), "bound_roles": sorted(self.bindings), "frozen": self.frozen}

    def evidence_readback(self):
        """Validate retained bytes against the policy and native role bindings."""
        with self.condition:
            encoded = (self.evidence / self.policy["evidence_ref"]).read_bytes()
            if hashlib.sha256(encoded).hexdigest() != self.policy["sha256"]:
                raise RuntimeError("role_gateway_policy_evidence_mismatch")
            if json.loads(encoded)["roles"] != self.actors:
                raise RuntimeError("role_gateway_policy_roles_mismatch")
            bindings = json.loads((self.evidence / "role-gateway-bindings.json").read_bytes())
            expected = {role: {"session": self.actors[role]["session"], "receipt_id": bound["receipt_id"],
                               "source": "controller-initiated transport setup", "scoring_eligible": False}
                        for role, bound in self.bindings.items()}
            if set(expected) != set(self.actors) or bindings != expected:
                raise RuntimeError("role_gateway_binding_evidence_mismatch")
            return {"policy": dict(self.policy), "bindings": bindings}

    def closed_request(self, name, method, path, authorization, cli_versions):
        """Diagnostic only: no request body, credential or native tool claim."""
        with self.condition:
            binding = self.bindings.get(name)
            bound = (len(authorization) == 1 and binding is not None and hmac.compare_digest(
                binding["fingerprint"], hashlib.sha256(authorization[0].encode()).hexdigest()))
            row = {"sequence": len(self.closure_requests) + 2, "after_freeze": self.frozen,
                   "listener_role": name, "credential_bound": bound,
                   "cli_version_matched": cli_versions == [CLI_VERSION],
                   "method": method if method in ("GET", "POST") else "other",
                   "route": "version" if path == "/version" else "dispatch" if path == "/agent/dispatch" else "other",
                   "status": 410, "reason": "eval_boundary_closed", "response": "pending"}
            self.closure_requests.append(row)
            return row

    def closed_response(self, receipt, sent):
        with self.condition:
            if receipt is None:
                self.closure_unavailable = True
            else:
                receipt["response"] = "write_returned" if sent else "write_failed"

    def closed_identity(self, receipt, values):
        # Correlation is not authentication. Duplicate/missing headers do not
        # select an identity, and failure cannot alter the existing 410 path.
        from closure_correlation import request_digest
        digest = request_digest(values[0]) if len(values) == 1 else None
        with self.condition:
            self.closure_request_digests[receipt["sequence"]] = digest

    def correlation_snapshot(self):
        # Kept in controller memory; raw headers and digests are not published.
        with self.condition:
            return {"stop_sequence": self.closure_stop_sequence,
                    "unavailable": self.closure_unavailable or self.correlation_unavailable,
                    "requests": [{**row, "request_digest": self.closure_request_digests.get(row["sequence"])}
                                 for row in self.closure_requests]}

    def closure_snapshot(self):
        with self.condition:
            return {"schema_version": 1, "source": "controller role gateway closure observation",
                    "diagnostic_only": True, "scoring_eligible": False,
                    "coverage": "observed_requests_only",
                    "status": "unverified" if self.closure_unavailable or any(
                        row["response"] != "write_returned" for row in self.closure_requests) else "recorded",
                    "freeze": {"sequence": 1 if self.frozen else None,
                               "stop_sequence": self.closure_stop_sequence},
                    "requests": [dict(row) for row in self.closure_requests]}

    def freeze(self, stop_sequence=None):
        with self.condition:
            if not self.frozen:
                self.closure_stop_sequence = stop_sequence if type(stop_sequence) is int and stop_sequence > 0 else None
            self.frozen = True

    def close(self):
        for server in self.servers:
            server.shutdown()
            server.server_close()
        with self.condition:
            if not self.condition.wait_for(lambda: self.active == 0, timeout=30):
                # Keep the journal open for a thread unwinding its transport.
                raise RuntimeError("role_gateway_cleanup_pending")
            self.audit.close()
