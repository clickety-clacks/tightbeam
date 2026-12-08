#!/usr/bin/env python3
"""Pass-through recorder for real legs.

A real leg's CLI is pointed at this server instead of its provider. Each
request is forwarded unchanged to the upstream origin and the response is
streamed back as it arrives, so the turn is a real signed-in turn. Each
exchange is saved as one JSON file in --out:

  {"method", "path", "request_headers": [names], "request": <JSON body>,
   "status", "response_headers": [names], "events": [{"event", "data"}] | "response": <JSON body>}

Header VALUES are never stored, so no credential reaches disk. The server
exits when its standard input closes (its owner, the test process, ended).

Usage: recorder.py --port PORT --upstream https://api.anthropic.com --out DIR
"""
import argparse
import gzip
import http.client
import json
import os
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOP = {"host", "connection", "keep-alive", "transfer-encoding", "te", "upgrade", "proxy-connection",
       "content-length", "accept-encoding"}
COUNTER = iter(range(1 << 30))
COUNTER_LOCK = threading.Lock()


def decoded(raw, encoding):
    if not raw:
        return None
    if encoding == "gzip":
        raw = gzip.decompress(raw)
    elif encoding == "zstd":
        try:
            from compression import zstd
        except ImportError:
            return {"undecoded": "zstd", "bytes": len(raw)}
        raw = zstd.decompress(raw)
    elif encoding:
        return {"undecoded": encoding, "bytes": len(raw)}
    try:
        return json.loads(raw)
    except ValueError:
        return {"undecoded": "not-json", "bytes": len(raw)}


def sse_events(raw):
    events = []
    for block in raw.decode("utf-8", "replace").split("\n\n"):
        name, data = None, []
        for line in block.split("\n"):
            if line.startswith("event:"):
                name = line[6:].strip()
            elif line.startswith("data:"):
                data.append(line[5:].strip())
        if not data:
            continue
        text = "\n".join(data)
        try:
            value = json.loads(text)
        except ValueError:
            value = text
        events.append({"event": name, "data": value})
    return events


class Recorder(BaseHTTPRequestHandler):
    upstream = None
    out = None

    def log_message(self, *args):
        pass

    def _forward(self):
        length = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(length) if length else b""
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
        headers["accept-encoding"] = "identity"
        cls = http.client.HTTPSConnection if self.upstream.scheme == "https" else http.client.HTTPConnection
        conn = cls(self.upstream.netloc, timeout=600)
        conn.request(self.command, self.path, body=body or None, headers=headers)
        resp = conn.getresponse()

        self.send_response(resp.status, resp.reason)
        for k, v in resp.getheaders():
            if k.lower() not in HOP:
                self.send_header(k, v)
        self.send_header("connection", "close")
        self.end_headers()
        chunks = []
        while True:
            chunk = resp.read1(65536)
            if not chunk:
                break
            chunks.append(chunk)
            self.wfile.write(chunk)
            self.wfile.flush()
        conn.close()
        raw = b"".join(chunks)

        record = {
            "method": self.command,
            "path": self.path,
            "request_headers": sorted(k.lower() for k in self.headers.keys()),
            "request": decoded(body, (self.headers.get("content-encoding") or "").lower()),
            "status": resp.status,
            "response_headers": sorted(k.lower() for k, _ in resp.getheaders()),
        }
        if "text/event-stream" in (resp.getheader("content-type") or ""):
            record["events"] = sse_events(raw)
        else:
            record["response"] = decoded(raw, (resp.getheader("content-encoding") or "").lower())
        with COUNTER_LOCK:
            n = next(COUNTER)
        with open(os.path.join(self.out, "%04d.json" % n), "w") as f:
            json.dump(record, f)

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = _forward


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--upstream", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)
    os.makedirs(args.out, exist_ok=True)
    Recorder.upstream = urllib.parse.urlsplit(args.upstream)
    Recorder.out = args.out
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Recorder)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    print("recorder: ready", flush=True)
    sys.stdin.read()


if __name__ == "__main__":
    main(sys.argv[1:])
