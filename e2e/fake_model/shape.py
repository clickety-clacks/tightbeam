#!/usr/bin/env python3
"""Compare the SHAPE of recorded real exchanges with the scripted server's.

For every exchange recorder.py saved, the same request is replayed to a
private fake_model.py, scripted to give the same kind of reply (text, or a
tool call when the real reply was one). The two responses are reduced to
shapes and compared. Text content never matters; these do:

  - endpoints: a real request path the fake does not serve;
  - events: SSE event types (or response body) present on one side only;
  - fields: JSON field paths, per event type, present on one side only, with
    the value of every "type" field kept, so block, item and tool-call kinds
    (text, tool_use, function_call, custom_tool_call, ...) are compared too.

Usage: shape.py --recordings DIR [--recordings DIR ...] --out DRIFT.json
Prints a one-line summary; DRIFT.json holds the details. Exit 0 even when
there is drift: drift is reported, never a failure.
"""
import argparse
import glob
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
SERVED = {"/v1/messages", "/v1/responses", "/v1/models", "/v1/chat/completions"}
# Codex signed in with a subscription calls the Responses API under this
# prefix; the fake serves the same API under /v1.
CODEX_PREFIX = "/backend-api/codex/"
TOOL_TYPES = {"tool_use", "function_call", "custom_tool_call", "local_shell_call"}


def paths(value, prefix=""):
    """Field paths of a JSON value; "type" fields keep their value."""
    out = set()
    if isinstance(value, dict):
        for k, v in value.items():
            p = prefix + "." + k if prefix else k
            if k == "type" and isinstance(v, str):
                out.add(p + "=" + v)
            else:
                out.add(p)
                out |= paths(v, p)
    elif isinstance(value, list):
        for v in value:
            out |= paths(v, prefix + "[]")
    return out


def event_shape(events):
    shape = {}
    for e in events:
        data = e.get("data")
        name = e.get("event") or (data.get("type") if isinstance(data, dict) else None) or "?"
        shape.setdefault(name, set()).update(paths(data))
    return shape


def response_shape(record):
    if "events" in record:
        return event_shape(record["events"])
    return {"(body)": paths(record.get("response"))}


def has_tool_call(record):
    return any(p.endswith("=" + t) for fields in response_shape(record).values() for p in fields for t in TOOL_TYPES)


def fake_path(path):
    """The fake's path for a real request path."""
    return "/v1/" + path[len(CODEX_PREFIX):] if path.startswith(CODEX_PREFIX) else path


def endpoint(path):
    p = fake_path(path).split("?")[0]
    return "/v1/models" if p.startswith("/v1/models/") else p


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def replay(port, script_path, record):
    request = record.get("request")
    if not isinstance(request, dict) or "undecoded" in request:
        return None
    script = {"rules": [], "default": {"text": "scripted"}}
    if has_tool_call(record):
        script["default"] = {"shell": "true"}
    with open(script_path, "w") as f:
        json.dump(script, f)
    req = urllib.request.Request("http://127.0.0.1:%d%s" % (port, fake_path(record["path"])),
                                 data=json.dumps(request).encode(), method=record["method"],
                                 headers={"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read()
        if "text/event-stream" in (resp.headers.get("content-type") or ""):
            sys.path.insert(0, HERE)
            from recorder import sse_events
            return {"events": sse_events(raw)}
        return {"response": json.loads(raw)}


def compare(real, fake):
    rs, fs = response_shape(real), response_shape(fake)
    diff = {}
    only_real = sorted(set(rs) - set(fs))
    only_fake = sorted(set(fs) - set(rs))
    if only_real:
        diff["events_only_real"] = only_real
    if only_fake:
        diff["events_only_scripted"] = only_fake
    fields = {}
    for name in sorted(set(rs) & set(fs)):
        a, b = rs[name] - fs[name], fs[name] - rs[name]
        if a or b:
            fields[name] = {k: sorted(v) for k, v in (("only_real", a), ("only_scripted", b)) if v}
    if fields:
        diff["fields"] = fields
    return diff


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--recordings", action="append", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)

    work = tempfile.mkdtemp(prefix="shape-")
    script_path = os.path.join(work, "script.json")
    port = free_port()
    fake = subprocess.Popen([sys.executable, "-I", os.path.join(HERE, "fake_model.py"), "--port", str(port),
                             "--script", script_path, "--log", os.path.join(work, "requests.jsonl")])
    try:
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
                break
            except OSError:
                time.sleep(0.05)
        report = {"exchanges": 0, "endpoints_not_served": [], "drift": {}}
        for directory in args.recordings:
            for path in sorted(glob.glob(os.path.join(directory, "*.json"))):
                with open(path) as f:
                    real = json.load(f)
                report["exchanges"] += 1
                ep = endpoint(real["path"])
                if ep not in SERVED:
                    if ep not in report["endpoints_not_served"]:
                        report["endpoints_not_served"].append(ep)
                    continue
                if real.get("status") != 200:
                    continue
                fake_response = replay(port, script_path, real)
                if fake_response is None:
                    report.setdefault("not_replayable", []).append(os.path.relpath(path, directory))
                    continue
                diff = compare(real, fake_response)
                if diff:
                    kind = "tool_call" if has_tool_call(real) else "text"
                    key = "%s %s (%s reply)" % (real["method"], ep, kind)
                    merged = report["drift"].setdefault(key, {})
                    for k, v in diff.items():
                        if k == "fields":
                            for name, sides in v.items():
                                slot = merged.setdefault("fields", {}).setdefault(name, {})
                                for side, items in sides.items():
                                    slot[side] = sorted(set(slot.get(side, [])) | set(items))
                        else:
                            merged[k] = sorted(set(merged.get(k, [])) | set(v))
        report["drifted"] = bool(report["drift"] or report["endpoints_not_served"])
    finally:
        fake.terminate()
        fake.wait()
    with open(args.out, "w") as f:
        json.dump(report, f, indent=1, sort_keys=True)
    print(json.dumps({"exchanges": report["exchanges"], "drifted": report["drifted"],
                      "endpoints_not_served": report["endpoints_not_served"],
                      "drifted_endpoints": sorted(report["drift"])}))


if __name__ == "__main__":
    main(sys.argv[1:])
