"""Unix-socket service. Requests are authenticated by durable gateway records."""

from http.server import BaseHTTPRequestHandler
import json
from pathlib import Path
import socketserver
import threading

from world import MissingResponse


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


class Service:
    def __init__(self, path, gateway, world, actors):
        self.gateway, self.world, self.actors = gateway, world, actors
        self.seen = set()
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
                    query = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                    result = service.request(query)
                    status = 200
                except MissingResponse as error:
                    result, status = {"status": "unscored", "reason": str(error)}, 422
                except (ValueError, KeyError, RuntimeError, TypeError) as error:
                    with service.world.condition:
                        if not service.world.closed:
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

    def request(self, query):
        with self.lock:
            owner = next((name for name, data in self.actors.items()
                          if data["assignment"] == query["assignment"]), None)
            if owner is None:
                raise ValueError("request does not belong to this attempt")
            if query["attest"] in self.seen:
                raise ValueError("request attest already consumed")
            response = self.gateway.command(["attests", query["assignment"]])
            rows = response["attests"]
            attest = next((row for row in rows if row["id"] == query["attest"]), None)
            if not attest or attest["bySession"] != self.actors[owner]["session"]:
                raise ValueError("request has no matching agent-authored gateway attest")
            if attest["kind"] != "progress" or not attest["note"].startswith("eval-service:"):
                raise ValueError("attest is not an eval service request")
            request = json.loads(attest["note"][len("eval-service:"):])
            self.seen.add(query["attest"])
            self.world.observe(owner, "tool.called", request["object"], request["revision"],
                               "effect", {"gateway_attest": attest["id"], "request": request})
            request["_gateway_attest"] = attest["id"]
            return self.world.request(owner, request)

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.path.unlink(missing_ok=True)
