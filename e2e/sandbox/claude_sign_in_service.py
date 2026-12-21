#!/usr/bin/env python3
"""Run the real Claude CLI against a stand-in for Claude's sign-in service.

Claude reaches its sign-in service over HTTPS. This answers as that service on
loopback, behind the HTTPS_PROXY it gives the command, with a certificate only
that command trusts, so Claude Code's own renewal runs with no outside network.

Usage: claude_sign_in_service.py --log REQUESTS.log [--refuse] -- CLAUDE ARGS...

A token request is answered with a new placeholder login, or with
--refuse as a login that is no longer valid. Anything else is a 404. Each
request is one "HOST METHOD PATH" line in the log. Exit status is the command's.
"""
import argparse
import json
import os
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading

HOSTS = ["api.anthropic.com", "platform.claude.com", "console.anthropic.com", "claude.ai"]
RENEWED = {
    "token_type": "Bearer",
    "access_token": "e2e-renewed",
    "refresh_token": "e2e-renewed",
    "expires_in": 28800,
    "scope": "user:inference user:profile",
}
REFUSED = {"error": "invalid_grant", "error_description": "Refresh token not found or invalid"}


def certificate(directory):
    cert, key = os.path.join(directory, "cert.pem"), os.path.join(directory, "key.pem")
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
         "-subj", "/CN=e2e", "-keyout", key, "-out", cert,
         "-addext", "subjectAltName=" + ",".join("DNS:" + host for host in HOSTS)],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return cert, key


def read_head(connection):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = connection.recv(65536)
        if not chunk:
            return None
        data += chunk
    return data


def handler(context, log, refuse):
    class Service(socketserver.BaseRequestHandler):
        def handle(self):
            try:
                self.answer()
            except OSError:
                pass

        def answer(self):
            head = read_head(self.request)
            if not head or not head.startswith(b"CONNECT "):
                return
            host = head.split()[1].decode("latin1").split(":")[0]
            self.request.sendall(b"HTTP/1.1 200 OK\r\n\r\n")
            with context.wrap_socket(self.request, server_side=True) as tls:
                head = read_head(tls)
                if not head:
                    return
                method, path = head.split()[:2]
                path = path.split(b"?")[0].decode("latin1")
                with open(log, "a") as out:
                    out.write("%s %s %s\n" % (host, method.decode("latin1"), path))
                status, body = "404 Not Found", {}
                if path.endswith("/oauth/token"):
                    status, body = ("400 Bad Request", REFUSED) if refuse else ("200 OK", RENEWED)
                body = json.dumps(body).encode()
                tls.sendall(("HTTP/1.1 %s\r\nContent-Type: application/json\r\n"
                             "Connection: close\r\nContent-Length: %d\r\n\r\n"
                             % (status, len(body))).encode() + body)

    return Service


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--log", required=True)
    parser.add_argument("--refuse", action="store_true")
    parser.add_argument("command", nargs="+")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory() as directory:
        cert, key = certificate(directory)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        service = handler(context, args.log, args.refuse)
        with socketserver.ThreadingTCPServer(("127.0.0.1", 0), service) as server:
            server.daemon_threads = True
            threading.Thread(target=server.serve_forever, daemon=True).start()
            proxy = "http://127.0.0.1:%d" % server.server_address[1]
            env = dict(os.environ, HTTPS_PROXY=proxy, https_proxy=proxy, NODE_EXTRA_CA_CERTS=cert)
            status = subprocess.run(args.command, env=env).returncode
            server.shutdown()
    return status


if __name__ == "__main__":
    sys.exit(main())
