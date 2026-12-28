#!/usr/bin/env python3
"""Released Tightbeam x harklight-agent x Harklight Server, end to end.

Everything is real except the language model: a published (or candidate) Tightbeam package runs a
scratch gateway, a published Server runs with throwaway accounts, and a session on Tightbeam's
local-model provider is answered by a tiny fake model, so no login is needed. Every harklight-agent
call the gateway makes passes through a recording shim, which runs the Agent named by --agent-binary.
A package that ships its own Agent (libexec/harklight-agent) runs only that file, so in this scratch
copy of the package that file is replaced by a hand-off to the shim.

Exit 0 only when every operation passed. An operation that could not be run is "not_run" and fails
the run.
"""
import argparse
import asyncio
import json
import os
import pwd
import re
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tarfile
import threading
import time
import traceback
import uuid
import http.server

PI_PACKAGE = "@earendil-works/pi-coding-agent@1.8.0"
SENDER = "compat"
LEGACY_SENDER = "app:compat"
CHOICES = '["Proceed","Defer"]'
BIG = "x " * 20000
# Scenarios whose Server allows browser sign-in, for setup and harklight-connect approved in the browser.
BROWSER_SCENARIOS = ("setup-naming", "mementos", "mementos-progress", "accounts", "decision-relay")

# The operations every run must prove. Names are stable: CI reports them.
REQUIRED = [
    "setup",
    "send.fyi", "send.request_choices", "send.reply", "send.progress", "send.all_options", "send.answer_ui",
    "progress.update", "capabilities.local",
    "listen.snapshot", "listen.after", "listen.expired_cursor", "listen.restart_catchup",
    "listen.reply_wake", "listen.answer_wake", "listen.chat_wake", "listen.seen_wake",
    "pending.version_probe", "pending.read_prepare_resume", "pending.listen_on_expired_exit",
    "ack", "reply", "result", "receipt", "receipt.rerouted",
    "revise", "revise.choices", "retract",
    "settle", "journal_id", "retry.unrecorded", "reply.retry",
    "session.end",
    "message_get.item", "message_get.sender_message", "message_get.sender_message_item_id_matching",
    "messages.list", "advisory_ack", "bounce.full", "bounce.soft",
    "focus", "focus.follow",
    "files", "supersedes", "account.named",
]
UPGRADE_REQUIRED = ["upgrade.hot_swap", "upgrade.restart", "upgrade.journaled_ops", "upgrade.rollback"]


def reseal_manifest(root, relative):
    """The gateway refuses to start unless every package file matches release/lib/tightbeam-*/build-manifest.json.
    After replacing one file in this scratch copy, record its new hash the way the package build does."""
    import glob
    import hashlib
    manifests = glob.glob(f"{root}/release/lib/tightbeam-*/build-manifest.json")
    if not manifests:
        return
    manifest = json.load(open(manifests[0]))
    sha = lambda b: hashlib.sha256(b).hexdigest()
    for entry in manifest["files"]:
        if entry["path"] == relative:
            entry["sha256"] = sha(open(f"{root}/{relative}", "rb").read())
    encoded = "".join(f"{len(e['path'].encode())}:{e['path']}:{e['sha256']}\n" for e in manifest["files"])
    manifest["buildIdentity"] = sha(f"{manifest['format']}\n{encoded}".encode())
    with open(manifests[0], "w") as f:
        json.dump(manifest, f, separators=(",", ":"))


# ---------------------------------------------------------------- results
class Results:
    def __init__(self, out, required):
        self.out, self.required, self.checks = out, required, {}
        self.skipped = {}
        self.versions = {}
        self.scope = ""

    def check(self, op, ok, detail):
        detail = f"[{self.scope}] {detail}" if self.scope else detail
        self.checks.setdefault(op, []).append((bool(ok), detail))
        print(f"COMPAT {op} {'PASS' if ok else 'FAIL'} {detail[:400]}", flush=True)
        self.write()
        return bool(ok)

    def skip(self, op, reason):
        """Records why an attempt at an operation could not be made; its row is not_run and fails the run,
        even when other checks of the same operation passed."""
        reason = f"[{self.scope}] {reason}" if self.scope else reason
        self.skipped.setdefault(op, reason)
        print(f"COMPAT {op} NOT_RUN {reason[:400]}", flush=True)
        self.write()

    def operations(self):
        # A row passes only when it has checks, all of them passed, and no attempt at it was skipped: an
        # operation partly never attempted must not pass on the strength of its other checks.
        rows = []
        for name in self.required + sorted((set(self.checks) | set(self.skipped)) - set(self.required)):
            c = self.checks.get(name, [])
            bad = [d for ok, d in c if not ok]
            status = "fail" if bad else "not_run" if not c or name in self.skipped else "pass"
            detail = bad[0] if bad else self.skipped.get(name, "no check ran") if status == "not_run" else ""
            rows.append({"name": name, "status": status, "detail": detail, "checks": [{"pass": ok, "detail": d} for ok, d in c]})
        return rows

    def passed(self):
        return all(r["status"] == "pass" for r in self.operations())

    def write(self):
        with open(f"{self.out}/result.json", "w") as f:
            json.dump({"versions": self.versions, "operations": self.operations(), "passed": self.passed()}, f, indent=1)


# ---------------------------------------------------------------- small servers
def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def listening(port):
    s = socket.socket()
    s.settimeout(0.5)
    try:
        s.connect(("127.0.0.1", port))
        return True
    except OSError:
        return False
    finally:
        s.close()


def start_fake_model(port, logpath):
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def j(self, o):
            b = json.dumps(o).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)

        def do_GET(self):
            self.j({"object": "list", "data": [{"id": "echo", "object": "model", "context_length": 128000}]})

        def do_POST(self):
            req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            with open(logpath, "a") as f:
                f.write(json.dumps({"at": time.time(), "last": req.get("messages", [])[-1:]}) + "\n")
            base = {"id": "x", "created": int(time.time()), "model": "echo"}
            if not req.get("stream"):
                return self.j(dict(base, object="chat.completion", choices=[{"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": "ok"}}], usage={"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}))
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for d, fin in (({"role": "assistant", "content": "ok"}, None), ({}, "stop")):
                c = dict(base, object="chat.completion.chunk", choices=[{"index": 0, "delta": d, "finish_reason": fin}])
                self.wfile.write(("data: " + json.dumps(c) + "\n\n").encode())
            self.wfile.write(b"data: [DONE]\n\n")

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()


class LossyProxy:
    """TCP pass-through. While .drop is set, a connection that carried a large request upstream gets
    no further bytes back: the Server commits and the client never hears."""

    def __init__(self, port, target):
        self.drop = False
        ready = threading.Event()

        async def handle(cr, cw):
            try:
                sr, sw = await asyncio.open_connection("127.0.0.1", target)
            except OSError:
                cw.close()
                return
            sent = [0]

            async def up():
                while d := await cr.read(65536):
                    sent[0] += len(d)
                    sw.write(d)
                    await sw.drain()

            async def down():
                while d := await sr.read(65536):
                    if self.drop and sent[0] > 15000:
                        await asyncio.sleep(2)
                        return
                    cw.write(d)
                    await cw.drain()

            tasks = [asyncio.create_task(up()), asyncio.create_task(down())]
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for t in tasks:
                t.cancel()
            cw.close()
            sw.close()

        async def main():
            async with await asyncio.start_server(handle, "127.0.0.1", port) as s:
                ready.set()
                await s.serve_forever()

        threading.Thread(target=lambda: asyncio.run(main()), daemon=True).start()
        ready.wait(10)

    def __enter__(self):
        self.drop = True

    def __exit__(self, *a):
        self.drop = False


def parse(s):
    try:
        return json.loads(s)
    except Exception:
        return None


def json_lines(s):
    return [j for j in (parse(x) for x in s.splitlines()) if isinstance(j, dict)]


def untar(archive, dest):
    os.makedirs(dest)
    with tarfile.open(archive) as t:
        t.extractall(dest, filter="tar")
    entries = os.listdir(dest)
    assert len(entries) == 1, f"unexpected archive layout in {archive}: {entries}"
    return f"{dest}/{entries[0]}"


# ---------------------------------------------------------------- the world
class World:
    def __init__(self, a):
        self.a = a
        self.out = os.path.abspath(a.out)
        self.work, self.logs = f"{self.out}/work", f"{self.out}/logs"
        os.makedirs(self.logs)
        os.makedirs(f"{self.work}/home")
        self.trace = open(f"{self.logs}/trace.log", "a")
        self.R = Results(self.out, REQUIRED + (UPGRADE_REQUIRED if a.baseline_agent_binary else []))
        self.agent = os.path.abspath(a.agent_binary)
        self.person_bin = os.path.abspath(a.person_binary or a.agent_binary)
        self.baseline = a.baseline_agent_binary and os.path.abspath(a.baseline_agent_binary)
        # The person's own harklight-agent beside Tightbeam (the accounts scenario).
        self.standalone = os.path.abspath(a.standalone_agent_binary or a.agent_binary)
        self.server_proc = None
        self.legacy = None
        # Harklight's shared e2e stack fixture (fixtures/e2e-stack/stack in a Server release), when given.
        self.fixture = a.stack_fixture and os.path.abspath(a.stack_fixture)
        self.stack_root = f"{self.work}/stack"
        self.n = 0

    def log(self, *x):
        self.trace.write(time.strftime("%H:%M:%S ") + " ".join(str(v) for v in x) + "\n")
        self.trace.flush()

    def run(self, argv, env=None, cwd=None, input=None, timeout=240, *, private=False):
        if None in argv:
            raise NotSent(f"{os.path.basename(str(argv[0]))} {' '.join(str(a) for a in argv[1:2])} needs a message or value that an earlier step did not produce")
        try:
            p = subprocess.run(argv, env=env, cwd=cwd or self.work, input=input, capture_output=True, text=True, timeout=timeout,
                               stdin=None if input is not None else subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            if private:
                raise RuntimeError("private fixture command timed out") from None
            raise
        if private:
            self.log("private fixture command exit", p.returncode)
        else:
            self.log("$", " ".join(argv)[:700], "\n rc", p.returncode, "\n out", p.stdout[:5000], "\n err", p.stderr[:2000])
        return p.returncode, p.stdout, p.stderr

    def base_env(self, **extra):
        # The run's own directory bounds the CLI's .tightbeam-session walk, so a --out inside an agent
        # workdir never reaches that agent's gateway; the scratch sessions' markers sit below it.
        return dict({"HOME": f"{self.work}/home", "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8",
                     "TIGHTBEAM_SESSION_DISCOVERY_ROOT": os.path.realpath(self.out)}, **extra)

    # ---- setup
    def prepare(self):
        w = self.work
        self.tb_dir = untar(os.path.abspath(self.a.tightbeam_package), f"{w}/tightbeam")
        self.srv_dir = untar(os.path.abspath(self.a.server_tarball), f"{w}/server")
        self.TB = f"{self.tb_dir}/bin/tightbeam"
        bundled = f"{self.tb_dir}/libexec/harklight-agent"
        bundled_version = None
        if os.path.exists(bundled):
            bundled_version = self.run([bundled, "--version"], env=self.base_env())[1].split()[-1]
        if os.path.exists(bundled) and self.a.scenario not in ("setup-naming", "mementos", "mementos-progress"):
            # A packaged gateway runs only this file, never PATH. Hand it to the recording shim on the
            # gateway's PATH, which runs --agent-binary, so the cell tests the Agent it names.
            os.remove(bundled)
            with open(bundled, "w") as f:
                f.write("""#!/bin/bash
self=$(readlink -f "$0")
IFS=: read -ra dirs <<<"$PATH"
for d in "${dirs[@]}"; do
  f="$d/harklight-agent"
  if [[ -x "$f" && "$(readlink -f "$f")" != "$self" ]]; then exec "$f" "$@"; fi
done
echo "compat: no recording shim for harklight-agent on PATH" >&2
exit 127
""")
            os.chmod(bundled, 0o755)
            reseal_manifest(self.tb_dir, "libexec/harklight-agent")
        prov = parse(open(f"{self.tb_dir}/release-provenance.json").read()) if os.path.exists(f"{self.tb_dir}/release-provenance.json") else None
        if not prov:
            prov = parse(open(f"{self.tb_dir}/setup-build.json").read())
        info = dict(line.split("=", 1) for line in open(f"{self.srv_dir}/BUILD_INFO").read().splitlines() if "=" in line)
        v = lambda b: self.run([b, "--version"], env=self.base_env())[1].split()[-1]
        self.R.versions = {"tightbeam": prov.get("tag", "?").lstrip("v"), "agent": v(self.agent), "server": info["version"]}
        extra = {"tightbeam_commit": prov.get("commit")}
        if self.baseline:
            extra["baseline_agent"] = v(self.baseline)
        extra["person_side_agent"] = v(self.person_bin)
        if self.a.scenario == "accounts":
            extra["standalone_agent"] = v(self.standalone)
        if bundled_version:
            extra["bundled_agent"] = bundled_version
        for k, val in list(self.R.versions.items()) + list(extra.items()):
            print(f"COMPAT VERSION {k} {val}", flush=True)
        self.R.versions.update(extra)
        # A Server that has the Chat window test setting runs the shared-feed scenario with a short window.
        settable = tuple(int(x) for x in re.findall(r"\d+", info["version"])[:3]) >= (0, 2, 47)
        self.chat_window_s = SHORT_CHAT_WINDOW_S if self.a.scenario == "shared-feed" and settable else CHAT_WINDOW_S

        pi = self.a.pi_prefix and os.path.abspath(self.a.pi_prefix)
        if not pi:
            pi = f"{w}/pi"
            rc, out, err = self.run(["npm", "install", "--prefix", pi, PI_PACKAGE], env=dict(os.environ, HOME=f"{w}/home"))
            assert rc == 0, "npm install of the pi CLI failed: " + err[-500:]
        self.pi_bin = f"{pi}/node_modules/.bin"

        self.ports = {k: free_port() for k in ("device", "enroll", "owner", "proxy", "gateway", "model", "origin")}
        self.model_log = f"{self.logs}/model-requests.log"
        open(self.model_log, "w").close()
        start_fake_model(self.ports["model"], self.model_log)
        self.state = f"{w}/hl"
        self.ca = f"{self.state}/tls/ca.pem"
        if self.a.legacy_dir:
            try:
                self.make_legacy(os.path.abspath(self.a.legacy_dir))
            except Exception as e:
                self.log(traceback.format_exc())
                self.R.check("message_get.sender_message", False, f"could not create a protocol-0.1 message: {e}")
                if self.fixture:
                    self.stack("down")
                shutil.rmtree(self.state, ignore_errors=True)
        if self.fixture:
            if not os.path.exists(self.stack_root):
                self.stack_up(os.path.abspath(self.a.server_tarball))
            srv = self.stack_server()
            fixture_versions = {"server_bring_up": "stack fixture", "server_package_sha256": srv.get("package_sha256")}
            for k, val in fixture_versions.items():
                print(f"COMPAT VERSION {k} {val}", flush=True)
            self.R.versions.update(fixture_versions)
        else:
            if not os.path.exists(self.state):
                self.bootstrap(self.srv_dir)
            self.server_start(self.srv_dir)
        self.proxy = LossyProxy(self.ports["proxy"], self.ports["device"])
        self.person_identity = f"{w}/person/identity"
        if self.a.scenario != "setup-naming":
            self.enroll(self.person_identity, "compat person")
        self.penv = self.hl_env(self.person_identity, f"{w}/person/state", self.ports["device"])

    # ---- Server bring-up through the stack fixture (--stack-fixture)
    def stack(self, verb, *args, private=False):
        rc, out, err = self.run(["python3", "-I", self.fixture, verb, "--root", self.stack_root, *args], env=self.base_env(PATH=os.environ.get("PATH", "/usr/bin:/bin")), timeout=600, private=private)
        assert rc == 0, f"stack {verb} failed" + ("" if private else ": " + (out + err)[-600:])
        return out

    def stack_server(self):
        return json.load(open(f"{self.stack_root}/stack.json"))["servers"]["main"]

    def stack_up(self, package):
        window = [] if self.chat_window_s == CHAT_WINDOW_S else ["--chat-window-ms", str(self.chat_window_s * 1000)]
        sign_in = ["--env", "ATTENTION_SERVER_SIGN_IN_S1=1"] if self.a.scenario in BROWSER_SCENARIOS else []
        reminders = ["--env", f"ATTENTION_SERVER_TEST_PROGRESS_REMINDER_MS={PROGRESS_REMINDER_MS}"] if self.a.scenario == "pending-answer" else []
        self.stack("up", "--server-package", package, *window, *sign_in, *reminders)
        srv = self.stack_server()
        if window and not srv.get("settings_read", {}).get("ATTENTION_SERVER_CHAT_WINDOW_MS"):
            self.log("the fixture-started Server does not read ATTENTION_SERVER_CHAT_WINDOW_MS; using the real Chat window")
            self.chat_window_s = CHAT_WINDOW_S
        for key in ("device", "enroll", "owner", "origin"):
            self.ports[key] = srv["ports"][key]
        self.ca, self.state = srv["ca_file"], srv["state_dir"]

    def stack_enroll(self, directory, label, senders=None, agent=None, *, private=False, person=None):
        """Enrolls through the fixture and links `directory` to the identity it made."""
        name = re.sub(r"[^a-z0-9]+", "-", os.path.relpath(directory, self.work).lower()).strip("-")
        args = ["agent", name, "--sender-grant", senders] if senders else ["device", name]
        args += ["--person", person] if person else []
        self.stack("enroll", *args, "--agent", agent or self.agent, "--label", label, private=private)
        made = self.stack_server()["people"]
        ident = next(p["identities"][name] for p in made.values() if name in p["identities"])
        os.makedirs(os.path.dirname(directory), exist_ok=True)
        os.symlink(ident["env"]["HARKLIGHT_IDENTITY_DIR"], directory)
        return ident

    def bootstrap(self, srv):
        rc, out, err = self.run([f"{srv}/bin/harklight-bootstrap", self.state, "localhost"], env=self.base_env())
        assert rc == 0, "Server bootstrap failed: " + err[-500:]
        env = open(f"{self.state}/server.env").read()
        for var, key in (("PORT", "device"), ("ENROLL_PORT", "enroll"), ("OWNER_PORT", "owner")):
            env = re.sub(rf"ATTENTION_SERVER_{var}=\d+", f"ATTENTION_SERVER_{var}={self.ports[key]}", env)
        open(f"{self.state}/server.env", "w").write(env + "export RELEASE_DISTRIBUTION=none\n")

    def server_start(self, srv, extra=""):
        if self.fixture:
            self.stack("start")
            return
        log = open(f"{self.logs}/server.log", "a")
        window = "" if self.chat_window_s == CHAT_WINDOW_S else f"ATTENTION_SERVER_CHAT_WINDOW_MS={self.chat_window_s * 1000};"
        if self.a.scenario == "pending-answer":
            window += f"ATTENTION_SERVER_TEST_PROGRESS_REMINDER_MS={PROGRESS_REMINDER_MS};"
        self.server_proc = subprocess.Popen(
            ["bash", "-c", f'set -a; . "{self.state}/server.env"; {window} {extra} exec "{srv}/bin/attention_server" start'],
            env=self.base_env(), stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
        for _ in range(90):
            if listening(self.ports["device"]):
                time.sleep(3)
                return
            if self.server_proc.poll() is not None:
                break
            time.sleep(1)
        raise RuntimeError("Harklight Server did not start; see logs/server.log")

    def server_stop(self):
        if self.fixture:
            if os.path.exists(f"{self.stack_root}/stack.json") and self.stack_server().get("running"):
                self.stack("stop")
            return
        p = self.server_proc
        if p and p.poll() is None:
            os.killpg(p.pid, signal.SIGTERM)
            try:
                p.wait(40)
            except subprocess.TimeoutExpired:
                os.killpg(p.pid, signal.SIGKILL)
        for _ in range(40):
            if not listening(self.ports["device"]):
                return
            time.sleep(1)

    def enroll(self, directory, label, srv=None, senders=None):
        if self.fixture:
            self.stack_enroll(directory, label, senders)
            return
        srv = srv or self.srv_dir
        tool, env = f"{srv}/bin/harklight", self.base_env()
        os.makedirs(os.path.dirname(directory), exist_ok=True)
        conn = ["--connect", "127.0.0.1", "--name", "localhost"]
        rc, out, err = self.run([tool, "enroll", "start", "--directory", directory, *conn, "--port", str(self.ports["enroll"]), "--ca", self.ca, "--label", label], env=env)
        code = re.search(r"approval code: (\w+)", out + err).group(1)
        person = open(f"{self.state}/person-id").read().strip()
        approve = [tool, "owner", "approve", *conn, "--port", str(self.ports["owner"]), "--ca", self.ca, "--cert", f"{self.state}/owner/identity.pem",
                   "--key", f"{self.state}/owner/identity.key", "--person", person, "--code", code]
        if senders:
            approve += ["--senders", senders]
        self.run(approve, env=env, input="APPROVE\n")
        portflag = "--relay-port" if senders else "--device-port"
        rc, out, err = self.run([tool, "enroll", "status", "--directory", directory, *conn, "--port", str(self.ports["enroll"]), portflag, str(self.ports["device"]), "--ca", self.ca], env=env)
        assert "approved" in out, "enrollment was not approved: " + (out + err)[-300:]

    def hl_env(self, identity, state, port):
        return self.base_env(HARKLIGHT_IDENTITY_DIR=identity, HARKLIGHT_CA_FILE=self.ca,
                             HARKLIGHT_DEVICE_PORT=str(port), HARKLIGHT_AGENT_STATE_DIR=state)

    def make_legacy(self, d):
        """Real protocol-0.1 messages: old Server + old Agent, then the documented upgrade to the target Server."""
        w = f"{self.work}/legacy"
        files = os.listdir(d)
        pick = lambda pat: f"{d}/" + next(f for f in files if re.fullmatch(pat, f))
        old = untar(pick(r"harklight-server-0\.1\..*\.tar\.gz"), f"{w}/s-old")
        oa = untar(pick(r"harklight-agent-0\.1\..*\.tar\.gz"), f"{w}/a-old") + "/harklight-agent"
        bridge = untar(pick(r"harklight-server-0\.2\.16-.*\.tar\.gz"), f"{w}/s-bridge")
        if self.fixture:
            return self.make_legacy_stack(pick, oa)
        self.bootstrap(old)
        origin = f"export ATTENTION_SERVER_ORIGIN_PORT={self.ports['origin']} ATTENTION_SERVER_ORIGIN_BIND=127.0.0.1;"
        self.server_start(old, origin)
        identity = f"{w}/identity"
        self.enroll(identity, "compat legacy", srv=old, senders=LEGACY_SENDER)
        env = self.hl_env(identity, f"{w}/old-state", self.ports["device"])
        env["HARKLIGHT_ORIGIN_PORT"] = str(self.ports["origin"])
        msgs = []
        for i in range(4):
            rc, out, err = self.run([oa, "send", "--session", "new", "--route", "other", "--sender-id", LEGACY_SENDER, "--title", f"legacy {i}", "--body", "protocol 0.1", "--type", "fyi"], env=env)
            j = json_lines(out)[-1]
            msgs.append({"message_id": j["request"], "session": j["session"]})
        self.server_stop()
        self.server_start(bridge)
        self.server_stop()
        rc, out, err = self.run([f"{self.srv_dir}/bin/harklight", "store", "convert-stopped", f"{self.state}/relay.sqlite3"], env=self.base_env(ATTENTION_SERVER_ENABLE="0"))
        assert rc == 0, "store conversion failed: " + (out + err)[-400:]
        self.legacy = {"identity": identity, "messages": msgs}

    def make_legacy_stack(self, pick, oa):
        """The same protocol-0.1 messages, with the fixture: old Server, old Agent, then its documented upgrade."""
        w = f"{self.work}/legacy"
        self.stack_up(pick(r"harklight-server-0\.1\..*\.tar\.gz"))
        identity = f"{w}/identity"
        ident = self.stack_enroll(identity, "compat legacy", senders=LEGACY_SENDER, agent=oa)
        env = self.base_env(**ident["env"])
        env["HARKLIGHT_AGENT_STATE_DIR"] = f"{w}/old-state"
        msgs = []
        for i in range(4):
            rc, out, err = self.run([oa, "send", "--session", "new", "--route", "other", "--sender-id", LEGACY_SENDER, "--title", f"legacy {i}", "--body", "protocol 0.1", "--type", "fyi"], env=env)
            j = json_lines(out)[-1]
            msgs.append({"message_id": j["request"], "session": j["session"]})
        self.stack("upgrade", "--server-package", os.path.abspath(self.a.server_tarball), "--via", pick(r"harklight-server-0\.2\.16-.*\.tar\.gz"))
        srv = self.stack_server()
        self.ports["device"], self.ca = srv["ports"]["device"], srv["ca_file"]
        self.legacy = {"identity": identity, "messages": msgs}

    def cleanup(self):
        if self.fixture and os.path.exists(f"{self.stack_root}/stack.json"):
            fixture_logs = [f"{self.stack_root}/main/logs/server.log"]
            if self.a.scenario != "setup-naming":
                fixture_logs.append(f"{self.stack_root}/fixture.log")
            for src in fixture_logs:
                if os.path.exists(src):
                    shutil.copy(src, f"{self.logs}/{os.path.basename(src)}")
        try:
            self.server_stop()
        finally:
            me = {os.getpid(), os.getppid()}
            for sig in (signal.SIGTERM, signal.SIGKILL):
                for pid in subprocess.run(["pgrep", "-f", self.work], capture_output=True, text=True).stdout.split():
                    if int(pid) not in me:
                        try:
                            os.kill(int(pid), sig)
                        except OSError:
                            pass
                time.sleep(3)


# ---------------------------------------------------------------- one gateway with its own account state
class Gateway:
    def __init__(self, w, name, flags=(), identity=None, accounts=False):
        self.w, self.R, self.name = w, w.R, name
        w.R.scope = name
        w.n += 1
        d = self.d = f"{w.work}/gw/{name}"
        os.makedirs(f"{d}/shim")
        self.base = f"{d}/tb-base"
        self.calls_log = f"{w.logs}/{name}-agent-calls.log"
        open(self.calls_log, "w").close()
        self.identity = identity or f"{d}/identity"
        if not identity:
            w.enroll(self.identity, f"compat {name}")
        self.state = f"{d}/state"
        self.hlenv = w.hl_env(self.identity, self.state, w.ports["proxy"])
        self.flags = list(flags)
        if accounts:
            w.enroll(f"{d}/identity2", f"compat {name} second")
            acct = {"second": {"HARKLIGHT_IDENTITY_DIR": f"{d}/identity2", "HARKLIGHT_CA_FILE": w.ca,
                               "HARKLIGHT_DEVICE_PORT": str(w.ports["device"]), "HARKLIGHT_AGENT_STATE_DIR": f"{d}/state2"}}
            self.flags.append("TIGHTBEAM_HARKLIGHT_ACCOUNTS=" + json.dumps(acct, separators=(",", ":")))
        self.proc = None
        self.session_dir = self.key = None
        self.shim = f"{d}/shim/harklight-agent"
        self.agent = None
        self.use(w.agent)

    # The shim stands where an installed binary would; replacing it is replacing the installed binary.
    def use(self, binary):
        self.agent = binary
        text = f"""#!/bin/bash
real='{binary}'
line="$*"; line=${{line//$'\\n'/ }}; line=${{line:0:400}}
case " $* " in *" --follow "*) echo "start - $line" >>'{self.calls_log}'; exec "$real" "$@";; esac
"$real" "$@"; rc=$?
echo "done $rc $line" >>'{self.calls_log}'
exit $rc
"""
        tmp = self.shim + ".new"
        open(tmp, "w").write(text)
        os.chmod(tmp, 0o755)
        os.replace(tmp, self.shim)

    def calls(self, pattern):
        """(exit status or '-', argv) for recorded Agent calls matching the regex."""
        out = []
        for line in open(self.calls_log):
            kind, rc, args = line.rstrip("\n").split(" ", 2)
            if re.search(pattern, args):
                out.append((rc, args))
        return out

    def env(self):
        node = os.path.dirname(shutil.which("node"))
        path = ":".join([f"{self.w.tb_dir}/bin", f"{self.d}/shim", self.w.pi_bin, node, "/usr/local/bin", "/usr/bin", "/bin"])
        env = dict(self.hlenv, PATH=path, TIGHTBEAM_BASE_DIR=self.base, TIGHTBEAM_PORT=str(self.w.ports["gateway"]),
                   TIGHTBEAM_LOOPBACK_ONLY="1", TIGHTBEAM_LOCAL_HOST_NAME="compat",
                   TIGHTBEAM_ADVERTISED_URL=f"ws://127.0.0.1:{self.w.ports['gateway']}")
        env.update(f.split("=", 1) for f in self.flags)
        return env

    def start(self):
        log = open(f"{self.w.logs}/{self.name}-gateway.log", "a")
        self.proc = subprocess.Popen([f"{self.w.tb_dir}/bin/tightbeam-gateway"], env=self.env(), cwd=self.d,
                                     stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
        for _ in range(120):
            if listening(self.w.ports["gateway"]):
                time.sleep(4)
                return
            if self.proc.poll() is not None:
                break
            time.sleep(1)
        raise RuntimeError(f"gateway did not start; see logs/{self.name}-gateway.log")

    def stop(self):
        p = self.proc
        if p and p.poll() is None:
            p.send_signal(signal.SIGTERM)
            try:
                p.wait(90)
            except subprocess.TimeoutExpired:
                os.killpg(p.pid, signal.SIGKILL)
        for _ in range(60):
            if not listening(self.w.ports["gateway"]):
                break
            time.sleep(1)
        time.sleep(3)

    def admin(self, *args):
        env = self.w.base_env(TIGHTBEAM_BASE_DIR=self.base)
        return self.w.run([self.w.TB, *args, "--as-user", "compat"], env=env)

    def setup_org(self):
        self.w.run([self.w.TB, "add-user", "compat", "--admin"], env=self.w.base_env(TIGHTBEAM_BASE_DIR=self.base))
        self.admin("onboard", "local-openai", "--name", "fake", "--endpoint", f"http://127.0.0.1:{self.w.ports['model']}/v1", "--owner", "compat")
        self.key, self.session_dir = self.spawn("compat receiver", "compat-receiver")

    def workdirs(self):
        root = f"{self.base}/work"
        return {f"{root}/{d}" for d in os.listdir(root) if os.path.exists(f"{root}/{d}/.tightbeam-session")} if os.path.isdir(root) else set()

    def spawn(self, display, name):
        before = self.workdirs()
        for _ in range(48):
            rc, out, err = self.admin("spawn", "--display", display, "--name", name, "--harness", "pi", "--model", "fake/echo")
            if rc == 0:
                break
            time.sleep(5)
        assert rc == 0, "could not create a session: " + err[-600:]
        key = parse(out)["sessionKey"]
        self.admin("wake", "--session", key, "--prompt", "start")
        for _ in range(90):
            new = self.workdirs() - before
            if new:
                time.sleep(3)
                return key, new.pop()
            time.sleep(2)
        raise RuntimeError("session workdir did not appear")

    def tb(self, *args, session_dir=None):
        """A Tightbeam command run by the scratch session itself."""
        env = self.w.base_env(TIGHTBEAM_BASE_DIR=self.base, PATH=f"{self.d}/shim:/usr/bin:/bin")
        rc, out, err = self.w.run([self.w.TB, *args], env=env, cwd=session_dir or self.session_dir)
        d = parse(out)
        if d is None:  # refusals and unresolved outcomes are a JSON line on stderr
            d = next((j["error"] for j in json_lines(err) if "error" in j), {})
        return rc, d, " ".join((out + err).split())[:300]

    def cli(self, *args):
        """The Agent under test, called directly the way the session's wake prompt tells it to."""
        return self.w.run([self.agent, *args], env=self.hlenv)

    def person(self, *args):
        rc, out, err = self.w.run([self.w.person_bin, *args], env=self.w.penv)
        return rc, parse(out) or {}, " ".join((out + err).split())[:300]

    def item(self, item):
        rc, d, raw = self.person("item-get", "--item-id", item, "--entries")
        return ((d.get("item") or {}).get("item")) or {}, ((d.get("entries") or {}).get("entries")) or []

    def events(self, handle=None, key=None):
        env = self.w.base_env(TIGHTBEAM_BASE_DIR=self.base)
        p = subprocess.run([self.w.TB, "transcript", "--session", key or self.key, "--limit", "500", "--format", "text", "--as-user", "compat"],
                           env=env, cwd=self.w.work, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60)
        out = []
        for line in p.stdout.splitlines():
            s = line.strip()
            if s.startswith("{") and '"event_id"' in s:
                e = parse(s)
                if e and (handle is None or e.get("session_handle") == handle):
                    out.append(e)
        return out

    def wait(self, fn, seconds=60, every=2):
        end = time.time() + seconds
        while True:
            v = fn()
            if v or time.time() > end:
                return v
            time.sleep(every)

    def wait_event(self, handle, pred, seconds=60, key=None):
        found = lambda: [e for e in self.events(handle, key) if pred(e)]
        if not self.wait(found, seconds):
            return []
        time.sleep(3)
        return found()

    def model_saw(self, text):
        return text in open(self.w.model_log).read()

    def listeners(self):
        out = subprocess.run(["ps", "-eo", "pid=,args="], capture_output=True, text=True).stdout
        res = []
        for line in out.splitlines():
            pid, _, args = line.strip().partition(" ")
            exe, _, rest = args.partition(" ")
            if rest.startswith("listen --follow") and "harklight-agent" in exe and "tightbeam" not in os.path.basename(exe):
                try:
                    real = os.readlink(f"/proc/{pid}/exe")
                    mine = f"={self.d}/".encode() in open(f"/proc/{pid}/environ", "rb").read()
                except OSError:
                    continue
                if mine:
                    res.append(real)
        return res

    def send(self, *args, session="new", session_dir=None):
        rc, d, raw = self.tb("harklight-send", "--session", session, "--sender-id", SENDER, *args, session_dir=session_dir)
        return rc == 0 and d.get("outcome") == "committed", d, raw

    def db(self, sql, args=(), write=False):
        c = sqlite3.connect(f"{self.base}/state.db", timeout=30)
        try:
            rows = c.execute(sql, args).fetchall()
            if write:
                c.commit()
            return rows
        finally:
            c.close()


# ---------------------------------------------------------------- steps
def is_chat(text):
    return lambda e: (e.get("entry") or {}).get("text") == text


def is_terminal(item):
    return lambda e: (e.get("entry") or {}).get("kind") == "terminal" and e.get("item_id") == item


class NotSent(Exception):
    """A step needs a message (or a value from one) that an earlier failed send did not produce."""


def step(R, op, fn):
    try:
        return fn()
    except NotSent as e:
        R.w_log(traceback.format_exc())
        R.skip(op, f"not attempted: {e}")
    except Exception as e:
        R.w_log(traceback.format_exc())
        R.check(op, False, f"harness step raised {type(e).__name__}: {e}")


def needs(R, ops, what, *values):
    if all(v is not None for v in values):
        return True
    for op in ops:
        R.skip(op, f"not attempted: {what} was not sent")
    return False


def chat_roundtrip(g, h, item, wake_op="listen.chat_wake"):
    R = g.R
    if not needs(R, [wake_op, "ack", "reply", "receipt"], "the message to chat on", h, item):
        return None
    text = f"chat-{uuid.uuid4().hex[:8]}"
    rc, d, raw = g.person("person-reply", "--item-id", item, "--text", text)
    got = g.wait_event(h, is_chat(text))
    if not R.check(wake_op, rc == 0 and len(got) == 1 and g.model_saw(got[0]["event_id"]),
                   f"person chat: person-reply rc={rc}, turns carrying it={len(got)}" + ("" if rc == 0 else " " + raw)):
        return None
    ev = got[0]["event_id"]
    rc, d, raw = g.tb("harklight-read", "--handle", h)
    R.check("ack", rc == 0 and text in d.get("output", ""), f"harklight-read of the delivered chat rc={rc}")
    rc, d, raw = g.tb("harklight-ack", "--handle", h, "--event", ev)
    R.check("ack", rc == 0 and d.get("outcome") == "acknowledged", f"harklight-ack chat rc={rc} {d.get('outcome')}")
    handed = g.wait(lambda: [e for e in g.item(item)[1] if e.get("text") == text and (e.get("delivery") or {}).get("outcome") == "handed"], 30)
    R.check("receipt", bool(handed) and bool(g.calls(r"^receipt --item-id \S+ --entry-id \S+ --agent ")),
            f"chat entry shows handed to the person={bool(handed)}")
    body = f"origin-reply-{uuid.uuid4().hex[:8]}"
    rc, d, raw = g.tb("harklight-reply", "--handle", h, "--request", item, "--in-reply-to", ev, "--body", body)
    seen = any(e.get("text") == body and e.get("author") == "origin" for e in g.item(item)[1])
    R.check("reply", rc == 0 and d.get("outcome") == "committed" and seen, f"rc={rc} outcome={d.get('outcome')} person sees it={seen}" + ("" if rc == 0 else " " + raw))
    return ev


def terminal_roundtrip(g, h, item, status, answer_args, wake_op):
    R = g.R
    if not needs(R, [wake_op, "ack", "result"], "the message to answer", h, item):
        return None
    rc, d, raw = g.person("answer", "--item-id", item, "--request-revision", "1", *answer_args)
    got = g.wait_event(h, is_terminal(item))
    if not R.check(wake_op, rc == 0 and len(got) == 1 and g.model_saw(got[0]["event_id"]),
                   f"person answer {answer_args}: rc={rc}, turns carrying it={len(got)}" + ("" if rc == 0 else " " + raw)):
        return None
    ev = got[0]["event_id"]
    rc, d, raw = g.tb("harklight-ack", "--handle", h, "--event", ev)
    R.check("ack", rc == 0 and d.get("outcome") == "acknowledged", f"harklight-ack answer rc={rc}")
    time.sleep(4)
    rc, d, raw = g.tb("harklight-result", "--handle", h, "--request", item, "--in-reply-to", ev, "--status", status)
    res = (g.item(item)[0].get("result") or {}).get("status")
    R.check("result", rc == 0 and d.get("outcome") == "committed" and res == status, f"{status}: rc={rc} outcome={d.get('outcome')} server result={res}" + ("" if rc == 0 else " " + raw))
    return ev


def sends(g):
    R, c = g.R, {}

    def one(key, op, args, verify):
        ok, d, raw = g.send(*args)
        c[key] = (d.get("handle"), d.get("messageId"))
        it = g.item(d.get("messageId"))[0] if ok else {}
        good, what = verify(it.get("message") or {})
        R.check(op, ok and good, f"outcome={d.get('outcome')} {what}" + ("" if ok else " " + raw))

    labels = lambda m: [a.get("label") for a in (m.get("answer_ui") or {}).get("actions", [])]
    one("fyi", "send.fyi", ["--type", "fyi", "--title", "fyi", "--body", "note"], lambda m: (m.get("message_type") == "fyi", f"server type={m.get('message_type')}"))
    one("choices", "send.request_choices", ["--type", "request", "--title", "choices", "--body", "pick", "--choices-json", CHOICES, "--reply"],
        lambda m: (labels(m)[:2] == ["Proceed", "Defer"], f"server choices={labels(m)}"))
    one("open", "send.reply", ["--type", "request", "--title", "open", "--body", "why?", "--reply"],
        lambda m: ([a.get("kind") for a in (m.get("answer_ui") or {}).get("actions", [])] == ["text"], "server action is a text reply"))
    one("progress", "send.progress", ["--type", "progress", "--title", "progress", "--progress", "10", "--progress-stage", "Build"],
        lambda m: ((m.get("progress") or {}).get("percent") == 10, f"server progress={(m.get('progress') or {}).get('percent')}"))
    R.check("capabilities.local", bool(g.calls(r"^capabilities --local")), f"calls={[rc for rc, _ in g.calls(r'^capabilities --local')]} (exit 2 means the Agent has no such command and Tightbeam sends an FYI carrier)")
    if needs(R, ["progress.update"], "the progress message (send.progress)", c["progress"][1]):
        progress_update(g, c["progress"][1], 50)
    return c


def progress_update(g, item, pct):
    rc, d, raw = g.tb("harklight-progress", "--message", item, "--percent", str(pct), "--stage", "Verification", "--note", "n")
    p = (g.item(item)[0].get("message") or {}).get("progress") or {}
    g.R.check("progress.update", rc == 0 and d.get("outcome") == "committed" and p.get("percent") == pct and p.get("note") == "n",
              f"rc={rc} outcome={d.get('outcome')} server percent={p.get('percent')} note={p.get('note')}" + ("" if rc == 0 else " " + raw))


def send_extras(g):
    R = g.R
    note = f"{g.d}/note.txt"
    open(note, "w").write("attachment bytes\n")
    ok, d, raw = g.send("--type", "request", "--title", "all options", "--body", "b", "--choices-json", CHOICES, "--reply", "--kind", "blocker",
                        "--importance", "high", "--stake", "money", "--by-when", "2030-01-01T00:00:00Z")
    m = (g.item(d.get("messageId"))[0].get("message") or {}) if ok else {}
    argv = g.calls(r"^send --prepare .*--kind blocker.*--importance high --stake money --by-when ")
    R.check("send.all_options", ok and bool(argv), f"kind/importance/stake/by-when: outcome={d.get('outcome')} stored stake={m.get('stake')}" + ("" if ok else " " + raw))
    ok, d, raw = g.send("--type", "progress", "--title", "progress with note", "--progress", "5", "--progress-stage", "S", "--progress-note", "why")
    p = ((g.item(d.get("messageId"))[0].get("message") or {}).get("progress") or {}) if ok else {}
    R.check("send.all_options", ok and p.get("note") == "why", f"--progress-note: outcome={d.get('outcome')} note={p.get('note')}" + ("" if ok else " " + raw))
    ui = f"{g.d}/answer-ui.json"
    json.dump({"schema": "attention-client.ui/1", "requires": ["scene/1", "result/1", "text/1"], "illustrations": [],
               "inputs": [{"kind": "text", "id": "reply", "label": "Reply"}], "open": {"kind": "input", "id": "reply", "layout": "editor"},
               "resolved": {"kind": "text", "text": "Done", "style": "body"},
               "submission": {"label": "Send", "result": {"kind": "input", "id": "reply"}}}, open(ui, "w"))
    ok, d, raw = g.send("--type", "request", "--title", "custom ui", "--answer-ui", ui)
    schema = (((g.item(d.get("messageId"))[0].get("message") or {}).get("answer_ui") or {}).get("schema")) if ok else None
    R.check("send.answer_ui", ok and schema == "attention-client.ui/1", f"outcome={d.get('outcome')} server schema={schema}" + ("" if ok else " " + raw))
    # supersedes + file out
    ok, d, raw = g.send("--type", "request", "--title", "to be superseded", "--choices-json", CHOICES)
    h, old = d.get("handle"), d.get("messageId")
    ok, d, raw = g.send("--type", "request", "--title", "replacement", "--choices-json", CHOICES, "--supersedes", old, "--files-json", json.dumps([note]), session=h)
    new = d.get("messageId")
    term = (g.item(old)[0].get("terminal") or {}).get("state") if ok else None
    R.check("supersedes", ok and term == "superseded", f"outcome={d.get('outcome')} old item state={term}" + ("" if ok else " " + raw))
    files = (g.item(new)[0].get("files") or []) if ok else []
    got = None
    if files:
        fid = files[0].get("file_id")
        rc, out, err = g.cli("file-get", "--file-id", fid, "--output", f"{g.d}/fetched-out.txt")
        got = rc == 0 and open(f"{g.d}/fetched-out.txt").read() == "attachment bytes\n"
    R.check("files", ok and got, f"file sent with the message and fetched back identical={got}")
    # file in: person attaches to chat; the session fetches it and reports use
    rc, d, raw = g.person("person-reply", "--item-id", new, "--text", "with a file", "--file", note)
    got = g.wait_event(h, is_chat("with a file"))
    f = ((got[0].get("data") or {}).get("files") or []) if got else []
    if not f:
        R.check("files", False, f"incoming chat file not delivered: person rc={rc} turns={len(got)} {raw}")
    else:
        fid, entry = f[0].get("file_id"), got[0]["data"]["entry_id"]
        rc1, out, err1 = g.cli("file-get", "--file-id", fid, "--output", f"{g.d}/fetched-in.txt")
        rc2, out, err2 = g.cli("file-use", "--item-id", new, "--entry-id", entry, "--file-id", fid, "--transferred", "--used")
        R.check("files", rc1 == 0 and rc2 == 0, f"incoming file: file-get rc={rc1}, file-use rc={rc2} {(err1 + err2)[-200:]}")
    return h, new


def revise_retract(g):
    R = g.R
    ok, d, raw = g.send("--type", "request", "--title", "revise me", "--body", "b", "--choices-json", CHOICES)
    h, item = d.get("handle"), d.get("messageId")
    rc, d2, raw = g.tb("harklight-revise", "--message", item, "--base-revision", "1", "--title", "revised")
    t = (g.item(item)[0].get("message") or {}).get("title")
    R.check("revise", rc == 0 and t == "revised", f"rc={rc} outcome={d2.get('outcome')} server title={t!r}" + ("" if rc == 0 else " " + raw))
    rc, d2, raw = g.tb("harklight-revise", "--message", item, "--base-revision", "2", "--title", "new choices", "--body", "b2", "--choices-json", '["Red","Blue"]')
    m = g.item(item)[0].get("message") or {}
    labels = [a.get("label") for a in (m.get("answer_ui") or {}).get("actions", [])]
    R.check("revise.choices", rc == 0 and labels[:2] == ["Red", "Blue"], f"--body/--choice: rc={rc} server choices={labels}" + ("" if rc == 0 else " " + raw))
    # The Agent refuses to leave a typed request with no way to answer, and Tightbeam cannot pass --reply on revise.
    # This refusal is the expected result of --clear-choices; every Agent that can still send requires a type.
    rc, d2, raw = g.tb("harklight-revise", "--message", item, "--base-revision", "3", "--title", "no choices", "--clear-choices")
    R.check("revise.choices", d2.get("outcome") == "refused" and "at least one choice or a reply" in (d2.get("reason") or ""),
            f"--clear-choices on a typed request is refused by the Agent: outcome={d2.get('outcome')} reason={d2.get('reason')}")
    # revise and retract naming the chat entry they answer
    ok, d, raw = g.send("--type", "request", "--title", "chat then change", "--choices-json", CHOICES)
    h, item = d.get("handle"), d.get("messageId")
    g.person("person-reply", "--item-id", item, "--text", "please change")
    got = g.wait_event(h, is_chat("please change"))
    entry = got[0]["data"]["entry_id"] if got else "e0"
    rc, d2, raw = g.tb("harklight-revise", "--message", item, "--base-revision", "1", "--title", "changed as asked", "--in-reply-to", entry)
    R.check("revise", rc == 0, f"--in-reply-to: rc={rc} outcome={d2.get('outcome')}" + ("" if rc == 0 else " " + raw))
    g.person("person-reply", "--item-id", item, "--text", "never mind")
    got = g.wait_event(h, is_chat("never mind"))
    entry = got[0]["data"]["entry_id"] if got else "e0"
    rc, d3, raw = g.tb("harklight-retract", "--message", item, "--in-reply-to", entry)
    term = (g.item(item)[0].get("terminal") or {}).get("state")
    R.check("retract", rc == 0 and term == "retracted", f"--in-reply-to: rc={rc} outcome={d3.get('outcome')} server state={term}" + ("" if rc == 0 else " " + raw))
    ok, d, raw = g.send("--type", "fyi", "--title", "retract me")
    item = d.get("messageId")
    rc, d3, raw = g.tb("harklight-retract", "--message", item)
    term = (g.item(item)[0].get("terminal") or {}).get("state")
    R.check("retract", rc == 0 and term == "retracted", f"rc={rc} outcome={d3.get('outcome')} server state={term}" + ("" if rc == 0 else " " + raw))
    R.check("journal_id", bool(g.calls(r"^journal-id")) and all(rc == "0" for rc, _ in g.calls(r"^journal-id")), f"journal-id calls={len(g.calls(r'^journal-id'))}")


def unrecorded(g):
    """A message Tightbeam has no record of: it must read it with message-get --item-id, and settle it by operation ID alone."""
    R = g.R
    ok, d, raw = g.send("--type", "fyi", "--title", "anchor")
    h = d.get("handle")
    rc, out, err = g.cli("send", "--session", h, "--sender-id", SENDER, "--type", "fyi", "--title", "unrecorded")
    item = next((j["item_id"] for j in json_lines(out) if j.get("item_id")), None)
    rc, d2, raw = g.tb("harklight-retract", "--message", item, "--session", h)
    term = (g.item(item)[0].get("terminal") or {}).get("state")
    called = [c for c, _ in g.calls(rf"^message-get --item-id {item}")]
    R.check("message_get.item", rc == 0 and term == "retracted" and "0" in called, f"retract of an unrecorded message: rc={rc} server state={term} message-get exit={called}" + ("" if rc == 0 else " " + raw))
    op = str(uuid.uuid4())
    with g.w.proxy:
        rc, out, err = g.cli("send", "--session", h, "--sender-id", SENDER, "--type", "fyi", "--title", "lost direct send", "--body", BIG, "--op-id", op)
    first = rc
    rc, d3, raw = g.tb("harklight-settle", "--message", "unknown-message", "--op-id", op)
    forms = g.calls(rf"^retry --op-id {op}$")
    R.check("retry.unrecorded", first != 0 and rc == 0 and d3.get("outcome") == "committed" and bool(forms),
            f"direct send lost its response (exit {first}); settle --op-id rc={rc} outcome={d3.get('outcome')}" + ("" if rc == 0 else " " + raw))


class Lost:
    """Operations whose responses are lost now and settled later, possibly by another Agent version."""

    def __init__(self, g):
        self.g = g
        ok, d, raw = g.send("--type", "request", "--title", "lost-revise anchor", "--choices-json", CHOICES)
        self.item = d.get("messageId")
        with g.w.proxy:
            rc, d2, raw = g.tb("harklight-revise", "--message", self.item, "--base-revision", "1", "--title", "lost revise", "--body", BIG)
        self.revise_outcome = d2.get("outcome")
        with g.w.proxy:
            ok, d3, raw = g.send("--type", "fyi", "--title", "lost send", "--body", BIG)
        self.send_op, self.send_outcome = d3.get("opId"), d3.get("outcome")
        ok, d, raw = g.send("--type", "request", "--title", "lost-reply anchor", "--choices-json", CHOICES)
        h, self.reply_item = d.get("handle"), d.get("messageId")
        text = f"for-lost-reply-{uuid.uuid4().hex[:6]}"
        g.person("person-reply", "--item-id", self.reply_item, "--text", text)
        ev = g.wait_event(h, is_chat(text))[0]["event_id"]
        g.tb("harklight-ack", "--handle", h, "--event", ev)
        self.body = ("lost reply " + BIG[:20000]).strip()
        self.args = ["harklight-reply", "--handle", h, "--request", self.reply_item, "--in-reply-to", ev, "--body", self.body]
        with g.w.proxy:
            rc, d4, raw = g.tb(*self.args)
        self.reply_op, self.reply_outcome = d4.get("opId"), d4.get("outcome")

    def settle(self, settle_op="settle", reply_op="reply.retry"):
        g, R = self.g, self.g.R
        rc, d, raw = g.tb("harklight-settle", "--message", self.item)
        t = (g.item(self.item)[0].get("message") or {}).get("title")
        R.check(settle_op, self.revise_outcome == "outcome_unknown" and rc == 0 and d.get("outcome") == "committed" and t == "lost revise",
                f"revise with lost response: first={self.revise_outcome}, settle rc={rc} outcome={d.get('outcome')} title={t!r}" + ("" if rc == 0 else " " + raw))
        rc, d, raw = g.tb("harklight-settle", "--op-id", self.send_op)
        # after a restart the gateway may already have settled it itself, with its own successful retry
        itself = d.get("code") == "harklight_already_settled" and any(c == "0" for c, _ in g.calls(rf"^retry --op-id {self.send_op}"))
        R.check(settle_op, self.send_outcome == "outcome_unknown" and (itself or (rc == 0 and d.get("outcome") == "committed")),
                f"send with lost response: first={self.send_outcome}, " + ("already settled by the gateway's own retry" if itself else f"settle rc={rc} outcome={d.get('outcome')}" + ("" if rc == 0 else " " + raw)))
        rc, d, raw = g.tb(*self.args, "--op-id", self.reply_op)
        n = sum((e.get("text") or "").strip() == self.body for e in g.item(self.reply_item)[1])
        R.check(reply_op, rc == 0 and d.get("outcome") == "committed" and n == 1,
                f"reply with lost response: first={self.reply_outcome}, retry rc={rc} outcome={d.get('outcome')} copies={n}" + ("" if rc == 0 else " " + raw))
        if settle_op == "settle":
            R.check("settle", bool(g.calls(r"^retry --op-id \S+ --journal-id ")), "retry --op-id --journal-id observed")


def restart_and_cursors(g, h, item):
    R = g.R
    g.stop()
    text = f"while-down-{uuid.uuid4().hex[:6]}"
    g.person("person-reply", "--item-id", item, "--text", text)
    g.start()
    got = g.wait_event(h, is_chat(text), 90)
    R.check("listen.restart_catchup", len(got) == 1, f"chat sent while the gateway was down: turns carrying it={len(got)}")
    after = g.calls(rf"^listen --follow --session {h} --after \d+$")
    R.check("listen.after", bool(after) and len(got) == 1, f"listen --after observed={bool(after)} and delivered={len(got)}")
    R.check("listen.snapshot", bool(g.calls(r"^listen --follow --session \S+ --snapshot")), "listen --snapshot observed on first open; its deliveries are the wake rows")
    # a position the Server cannot serve
    g.stop()
    g.db("UPDATE harklight_feed_checkpoints SET rev=999999999 WHERE handle=?", (h,), write=True)
    text = f"after-expiry-{uuid.uuid4().hex[:6]}"
    g.person("person-reply", "--item-id", item, "--text", text)
    g.start()
    got = g.wait_event(h, is_chat(text), 90)
    R.check("listen.expired_cursor", len(got) == 1, f"saved position unservable: chat delivered turns={len(got)}")
    ids = [e["event_id"] for e in g.events()]
    R.check("listen.restart_catchup", len(ids) == len(set(ids)), f"no redelivery: events={len(ids)} distinct={len(set(ids))}")


def settle_never_started(g):
    ok, d, raw = g.send("--type", "request", "--title", "server down anchor", "--choices-json", CHOICES)
    h, item = d.get("handle"), d.get("messageId")
    g.w.server_stop()
    try:
        ok, d, raw = g.send("--type", "fyi", "--title", "send while down")
        op, first = d.get("opId"), d.get("outcome")
        rc, d2, raw2 = g.tb("harklight-revise", "--message", item, "--base-revision", "1", "--title", "revise while down")
    finally:
        # Later steps need the Server whatever happened here.
        g.w.server_start(g.w.srv_dir)
    rc, d3, raw = g.tb("harklight-settle", "--op-id", op)
    g.R.check("settle", rc == 0 and d3.get("outcome") == "committed", f"send with Server down: first={first}, settle rc={rc} outcome={d3.get('outcome')}" + ("" if rc == 0 else " " + raw))
    rc, d4, raw = g.tb("harklight-settle", "--message", item)
    t = (g.item(item)[0].get("message") or {}).get("title")
    code = d4.get("code")
    g.R.check("settle", code == "harklight_operation_absent" and t == "server down anchor", f"revise with Server down never started: settle says {code or d4.get('outcome')}, title={t!r}")
    chat_roundtrip(g, h, item)


def rerouted_and_session_end(g):
    R = g.R
    key2, dir2 = g.spawn("compat follower", "compat-follower")
    ok, d, raw = g.send("--type", "request", "--title", "followed", "--choices-json", CHOICES)
    h, item = d.get("handle"), d.get("messageId")
    rc, d2, raw = g.tb("harklight-follow", "--handle", h, session_dir=dir2)
    text = "to-follower"
    g.person("person-reply", "--item-id", item, "--text", text)
    got = g.wait_event(h, is_chat(text), key=key2)
    calls = g.wait(lambda: g.calls(r"^receipt .*--agent compat follower --rerouted"), 40)
    R.check("receipt.rerouted", rc == 0 and len(got) == 1 and any(c == "0" for c, _ in calls or []),
            f"follower rc={rc} turns={len(got)} rerouted receipt exits={[c for c, _ in calls or []]}")
    # retiring a conversation's only session runs `session end`. Servers before the session-end refusal
    # mark the conversation gone (exit 0); Servers that refuse session end answer 403 session_end_disabled,
    # so the Agent exits 2 and the conversation stays available.
    key3, dir3 = g.spawn("compat retiree", "compat-retiree")
    ok, d, raw = g.send("--type", "request", "--title", "owner retires", "--choices-json", CHOICES, session_dir=dir3)
    h, item = d.get("handle"), d.get("messageId")
    g.db("SELECT 1")
    rc, out, err = g.admin("retire", "--session", key3)
    calls = g.wait(lambda: g.calls(rf"^session end --session {h}"), 45)
    row = g.item(item)[0]
    avail = (row.get("availability") or {}).get("state")
    exits = [c for c, _ in calls or []]
    ended = "0" in exits
    refused, probe = False, ""
    if not ended and "2" in exits:
        # confirm the exit 2 is the Server's intentional refusal, not another error
        prc, pout, perr = g.cli("session", "end", "--session", h)
        disabled = "session_end_disabled" in pout + perr
        refused = prc == 2 and disabled and bool(row) and avail == "not_listening"
        probe = f" refusal probe rc={prc} session_end_disabled={disabled} item readable={bool(row)}"
    R.check("session.end", rc == 0 and (ended or refused),
            f"retire rc={rc} session end exits={exits} server availability={avail}{probe}" + ("" if calls else " " + err[-250:]))


# The first line of each kind's section in the sender's bounce wake (lib/tightbeam/harklight_bounces.ex).
BOUNCE_HEADS = {
    "full": r"Harklight bounce: a version of (?:the message|each of the \d+ messages) below had not been opened when it bounced\.",
    "soft": r"Harklight soft bounce: a version of (?:the message|each of the \d+ messages) below had been opened but not acted on when it bounced\.",
    "progress_reminder": r"Harklight Progress reminder: the (?:Progress message below was|\d+ Progress messages below were) not updated by (?:its|their) due times?\.",
}


def bounce_woke(g, op, item, kind):
    """The sender got exactly one wake whose section for this kind names the item, its turn ran, and the gateway
    recorded the advisory as woken and acknowledged."""
    wakes = g.db("SELECT wakeId, prompt FROM wakes WHERE sessionKey=? AND origin='process:tightbeam' AND wakeId LIKE 'w_harklight_bounce_%'", (g.key,))
    carrying = [(wid, section) for wid, prompt in wakes for section in (prompt or "").split("\n\n")
                if re.match(BOUNCE_HEADS[kind], section) and f"message {item}," in section]
    rows = g.db("SELECT advisoryType, outcome, recipient, ackOutcome FROM harklight_bounces WHERE itemId=?", (item,))
    ran = bool(carrying) and g.model_saw(f"message {item},")
    return g.R.check(op, len(carrying) == 1 and ran and rows and all(r[1:] == ("woken", g.key, "acknowledged") for r in rows),
                     f"{item}: wakes with its {kind} section={len(carrying)}, turn ran={ran}, gateway records (type, outcome, to sender, ack)="
                     f"{[(r[0], r[1], r[2] == g.key, r[3]) for r in rows]}" + (f"; section: {carrying[0][1][:300]!r}" if carrying else ""))


def bounce(g):
    """Short bounce deadlines for the throwaway person, so the Server bounces one request nobody opens (a full bounce)
    and one the person opens but does not act on (a soft bounce). The gateway acknowledges each advisory and wakes
    the sender once with the text for its kind."""
    R, w = g.R, g.w
    curl = ["curl", "-sS", "-i", "--cacert", w.ca, "--cert", f"{w.person_identity}/identity.pem", "--key", f"{w.person_identity}/identity.key"]
    url = f"https://localhost:{w.ports['device']}/v2"

    def settings():
        rc, out, err = w.run(curl + [url + "/settings"], env=w.base_env())
        etag = re.search(r"(?im)^etag: *(.+?)\r?$", out).group(1)
        return etag, parse(out[out.index("\n{") + 1:] if "\n{" in out else out.split("\r\n\r\n", 1)[1])

    def put(levels):
        etag, _ = settings()
        rc, out, err = w.run(curl + ["-X", "PUT", url + "/settings/priority-levels", "-H", f"If-Match: {etag}", "-H", "Content-Type: application/json", "--data", json.dumps({"levels": levels})], env=w.base_env())
        assert re.search(r"HTTP/\S+ 200", out), "could not set priority levels: " + out[-300:]

    _, current = settings()
    original = (current.get("settings") or current).get("priority_levels") or [
        {"name": "Low", "lower_bound": 0, "bounce_after_days": 7}, {"name": "Normal", "lower_bound": 0.3, "bounce_after_days": 3},
        {"name": "High", "lower_bound": 0.6, "bounce_after_days": 1}, {"name": "Urgent", "lower_bound": 0.8, "bounce_after_days": 0.5}]
    original = [{k: v for k, v in x.items() if k in ("name", "lower_bound", "bounce_after_days")} for x in original]
    put([{"name": "Soon", "lower_bound": 0, "bounce_after_days": 0.0001}])
    try:
        ok, d, raw = g.send("--type", "request", "--title", "nobody opens this", "--choices-json", CHOICES)
        item = d.get("messageId")
        ok, d, raw = g.send("--type", "request", "--title", "opened and left", "--choices-json", CHOICES)
        opened = d.get("messageId")
        if opened:
            # The person opens it (Acknowledged, the Server's opened mark) and does not answer, before it bounces.
            rc, out, err = w.run(curl + ["-X", "POST", f"{url}/items/{opened}/acknowledge", "-H", "Content-Type: application/json",
                                         "-H", "Harklight-Api-Version: 2026-12-12", "-H", f"Idempotency-Key: {uuid.uuid4()}",
                                         "--data", "{}"], env=w.base_env())
            if not re.search(r"HTTP/\S+ 20[04]", out):
                R.check("bounce.soft", False, "the person could not open the message: " + out[-300:])
                opened = None
        acked = lambda: all(g.calls(rf"^advisory-ack --item-id {i} ") for i in (item, opened) if i)
        if not g.wait(acked, 90):  # the gateway also reads sent messages at start
            g.stop()
            g.start()
            g.wait(acked, 60)
        calls = {i: [c for c, _ in g.calls(rf"^advisory-ack --item-id {i} ")] for i in (item, opened) if i}
        R.check("advisory_ack", bool(calls) and all("0" in c for c in calls.values()), f"bounced items: advisory-ack exits={calls}")
        time.sleep(10)  # the bounce wakes' turns
        if needs(R, ["bounce.full"], "the request nobody opens", item):
            bounce_woke(g, "bounce.full", item, "full")
        if needs(R, ["bounce.soft"], "the request the person opens", opened):
            bounce_woke(g, "bounce.soft", opened, "soft")
    finally:
        put(original)


def paging(g):
    for i in range(55):
        g.cli("send", "--session", "new", "--sender-id", SENDER, "--type", "fyi", "--title", f"page filler {i}")
    g.stop()
    g.start()
    calls = g.wait(lambda: g.calls(r"^messages --page "), 90)
    first = g.calls(r"^messages$")
    g.R.check("messages.list", bool(calls) and all(c == "0" for c, _ in calls + first) and bool(first),
              f"messages exits={sorted({c for c, _ in first})} messages --page exits={sorted({c for c, _ in calls or []})}")


# ---------------------------------------------------------------- scenarios
def scenario_default(w):
    g = Gateway(w, "default")
    R = g.R
    g.start()
    try:
        g.setup_org()
        c = {}
        step(R, "send.fyi", lambda: c.update(sends(g)))
        h, item = c.get("choices", (None, None))
        step(R, "listen.chat_wake", lambda: chat_roundtrip(g, h, item))
        ls = g.listeners()
        R.check("listen.chat_wake", bool(ls) and set(ls) == {os.path.realpath(w.agent)}, f"listen processes={len(ls)}, all the Agent under test={set(ls) == {os.path.realpath(w.agent)}}")
        step(R, "listen.answer_wake", lambda: terminal_roundtrip(g, h, item, "applied", ["--choice", "choice-1"], "listen.answer_wake"))
        step(R, "listen.chat_wake", lambda: chat_roundtrip(g, h, item))  # chat after the answer
        step(R, "listen.reply_wake", lambda: terminal_roundtrip(g, *c.get("open", (None, None)), "received", ["--comment", "written"], "listen.reply_wake"))
        R.check("receipt", bool(g.calls(r"^receipt --item-id \S+ --agent ")), "receipt for an answer (no entry id) observed")
        step(R, "listen.seen_wake", lambda: terminal_roundtrip(g, *c.get("fyi", (None, None)), "received", ["--choice", "seen"], "listen.seen_wake"))
        saved = {}
        step(R, "files", lambda: saved.update(x=send_extras(g)))
        step(R, "revise", lambda: revise_retract(g))
        step(R, "message_get.item", lambda: unrecorded(g))
        step(R, "settle", lambda: Lost(g).settle())
        step(R, "settle", lambda: settle_never_started(g))
        if needs(R, ["listen.restart_catchup", "listen.snapshot", "listen.after", "listen.expired_cursor"], "the message from the files step", *saved.get("x", (None, None))):
            step(R, "listen.restart_catchup", lambda: restart_and_cursors(g, *saved["x"]))
        step(R, "receipt.rerouted", lambda: rerouted_and_session_end(g))
        step(R, "advisory_ack", lambda: bounce(g))
        step(R, "messages.list", lambda: paging(g))
    finally:
        g.stop()


OPTIN = ["TIGHTBEAM_HARKLIGHT_ITEM_ID_CAPTURE=true", "TIGHTBEAM_HARKLIGHT_ITEM_ID_MATCHING=true"]


def scenario_optin(w):
    g = Gateway(w, "optin", OPTIN, accounts=True)
    R = g.R
    g.start()
    try:
        g.setup_org()
        c = {}
        step(R, "send.fyi", lambda: c.update(sends(g)))
        h, item = c.get("choices", (None, None))
        step(R, "listen.chat_wake", lambda: chat_roundtrip(g, h, item))
        step(R, "listen.answer_wake", lambda: terminal_roundtrip(g, h, item, "applied", ["--choice", "choice-1"], "listen.answer_wake"))
        step(R, "listen.chat_wake", lambda: chat_roundtrip(g, h, item))
        step(R, "revise", lambda: revise_retract(g))

        def named():
            ok, d, raw = g.send("--type", "request", "--title", "second account", "--choices-json", CHOICES, "--account", "second")
            R.check("account.named", ok, f"send --account: outcome={d.get('outcome')}" + ("" if ok else " " + raw))
            h, item = d.get("handle"), d.get("messageId")
            a = chat_roundtrip(g, h, item, "account.named")
            b = terminal_roundtrip(g, h, item, "applied", ["--choice", "choice-2"], "account.named")
        step(R, "account.named", named)

        def focus():
            rc, d, raw = g.tb("harklight-focus")
            R.check("focus", rc == 0 and "focus" in d, f"harklight-focus rc={rc} {raw[:120]}")
            R.check("focus", bool(g.calls(r"^focus$|^focus --follow")), "agent focus call observed")
            rc, d, raw = g.tb("harklight-focus-subscribe")
            ls = g.calls(r"^focus --follow")
            R.check("focus.follow", rc == 0 and d.get("subscribed") is True and bool(ls), f"subscribe rc={rc}; focus --follow running={bool(ls)}")
            if needs(R, ["focus.follow"], "the request with choices (send.request_choices)", item):
                report_focus(g, item)
        step(R, "focus", focus)
    finally:
        g.stop()


def report_focus(g, item):
    """The person's client reports what it is looking at; the follower must deliver that change to the subscriber."""
    w = g.w
    def report(body):
        curl = ["curl", "-sS", "-i", "--cacert", w.ca, "--cert", f"{w.person_identity}/identity.pem", "--key", f"{w.person_identity}/identity.key",
                "-X", "PUT", f"https://localhost:{w.ports['device']}/v2/devices/me/focus", "-H", "Content-Type: application/json", "--data", json.dumps(body)]
        rc, out, err = w.run(curl, env=w.base_env())
        return (re.search(r"HTTP/\S+ (\d+)", out) or [None, "?"])[1]

    # The gateway treats the first value its follower sees as a baseline; the second report is the change.
    report({"screen": "fyi", "ttl_s": 600})
    time.sleep(8)
    status = report({"screen": "message", "item_id": item, "ttl_s": 600})

    def woke():
        env = w.base_env(TIGHTBEAM_BASE_DIR=g.base)
        p = subprocess.run([w.TB, "transcript", "--session", g.key, "--limit", "60", "--format", "text", "--as-user", "compat"],
                           env=env, cwd=w.work, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60)
        return [l for l in p.stdout.splitlines() if "focus" in l.lower() and item in l]

    got = g.wait(woke, 40) if status.startswith("2") else []
    g.R.check("focus.follow", bool(got), f"client focus report HTTP {status}; focus wake naming the item reached the session={bool(got)}")


def scenario_pending(w):
    g = Gateway(w, "pending", ["TIGHTBEAM_HARKLIGHT_PENDING_OPEN_ENABLED=true"])
    R = g.R
    g.start()
    try:
        g.setup_org()
        ok, d, raw = g.send("--type", "request", "--title", "pending open", "--choices-json", CHOICES)
        h, item = d.get("handle"), d.get("messageId")
        step(R, "listen.chat_wake", lambda: chat_roundtrip(g, h, item))
        step(R, "listen.answer_wake", lambda: terminal_roundtrip(g, h, item, "applied", ["--choice", "choice-1"], "listen.answer_wake"))
        ok, d, raw = g.send("--type", "request", "--title", "pending expiry", "--choices-json", CHOICES)
        h, item = d.get("handle"), d.get("messageId")
        if needs(R, ["listen.restart_catchup"], "the pending-expiry request", h, item):
            step(R, "listen.restart_catchup", lambda: restart_and_cursors_pending(g, h, item))
        v = [c for c, _ in g.calls(r"^--version")]
        R.check("pending.version_probe", "0" in v, f"--version exits={v}")
        modern = tuple(int(x) for x in R.versions["agent"].split(".")) >= (0, 2, 4)
        pr = [c for c, _ in g.calls(r"^read --session \S+ --pending --prepare")]
        rs = [c for c, _ in g.calls(r"^read --session \S+ --pending --resume ")]
        R.check("pending.read_prepare_resume", "0" in pr and "0" in rs, f"read --pending --prepare exits={sorted(set(pr))}, --resume exits={sorted(set(rs))}" + ("" if modern else " (this Agent predates the pending read)"))
        ox = g.calls(r"^listen --follow --session \S+ --after \d+ --on-expired exit")
        R.check("pending.listen_on_expired_exit", bool(ox) == modern, f"--on-expired exit used={bool(ox)} (Tightbeam passes it only to Agent 0.2.4+)")
    finally:
        g.stop()


def restart_and_cursors_pending(g, h, item):
    R = g.R
    first = f"before-{uuid.uuid4().hex[:6]}"
    g.person("person-reply", "--item-id", item, "--text", first)
    g.wait_event(h, is_chat(first))
    g.stop()
    g.db("UPDATE harklight_feed_checkpoints SET rev=999999999 WHERE handle=?", (h,), write=True)
    text = f"after-expiry-{uuid.uuid4().hex[:6]}"
    g.person("person-reply", "--item-id", item, "--text", text)
    g.start()
    got = g.wait_event(h, is_chat(text), 150)
    R.check("listen.expired_cursor", len(got) == 1, f"saved position unservable: chat delivered turns={len(got)}")


# Opt-in: a person's Chat and answer that wait while a conversation is not open
# must each reach the sending session once when the gateway opens it (the
# caller-owned pending read). The focus follower stays on, as by default, so a
# reader that marks the answer delivered before that read loses it.
PENDING_ANSWER_REQUIRED = ["pending_answer.first_open", "pending_answer.expired_position",
                           "pending_answer.explicit_retry", "pending_answer.listener_restore",
                           "pending_answer.progress_reminder", "pending_answer.briefings_catchup", "pending_answer.show",
                           "pending_answer.no_replay"]
# The Server's test setting for Progress reminders (first reminder no sooner than 20 seconds after an update instead of
# 30 minutes; the second an hour after the first), so the scenario sees one reminder.
PROGRESS_REMINDER_MS = "20000,3600000"


def scenario_pending_answer(w):
    g = Gateway(w, "pending-answer", ["TIGHTBEAM_HARKLIGHT_PENDING_OPEN_ENABLED=true"])
    R = g.R
    g.start()
    opened = []
    try:
        g.setup_org()
        for op, how in (("pending_answer.first_open", "first"), ("pending_answer.expired_position", "expired"),
                        ("pending_answer.explicit_retry", "earlier")):
            got = step(R, op, lambda: waiting_answer(g, op, how))
            if got:
                opened.append(got)
        step(R, "pending_answer.listener_restore", lambda: listener_restore(g))
        step(R, "pending_answer.progress_reminder", lambda: progress_reminder(g))
        step(R, "pending_answer.briefings_catchup", lambda: briefings_catchup(g))
        step(R, "pending_answer.show", lambda: show(g))
        step(R, "pending_answer.no_replay", lambda: no_replay(g, opened))
    finally:
        g.stop()


def waiting_answer(g, op, how):
    R = g.R
    ok, d, raw = g.send("--type", "request", "--title", f"pending answer {how}", "--choices-json", CHOICES)
    h, item = d.get("handle"), d.get("messageId")
    if not needs(R, [op], f"the {how} request", h, item):
        return None
    placed = g.wait(lambda: g.db("SELECT rev FROM harklight_feed_checkpoints WHERE handle=?", (h,)), 60)
    g.stop()
    # Only this conversation's stopped state is set back; the person's Chat and
    # answer below are real Server writes.
    if g.db("SELECT name FROM sqlite_master WHERE type='table' AND name='harklight_pending_opens'"):
        g.db("DELETE FROM harklight_pending_opens WHERE handle=?", (h,), write=True)
    if how == "expired":
        g.db("UPDATE harklight_feed_checkpoints SET rev=999999999 WHERE handle=?", (h,), write=True)
    else:
        g.db("DELETE FROM harklight_feed_checkpoints WHERE handle=?", (h,), write=True)
        g.db("UPDATE harklight_wake_handles SET lastCursor=0 WHERE handle=?", (h,), write=True)
    if how == "earlier":
        g.db("UPDATE harklight_send_operations SET payload=json_set(payload,'$.request.protocol',1) WHERE handle=?", (h,), write=True)
    text = f"waiting-{how}-{uuid.uuid4().hex[:6]}"
    rc_chat, _, raw_chat = g.person("person-reply", "--item-id", item, "--text", text)
    rc_answer, _, raw_answer = g.person("answer", "--item-id", item, "--request-revision", "1", "--choice", "choice-1")
    if rc_chat or rc_answer:
        R.check(op, False, f"person writes: person-reply rc={rc_chat} answer rc={rc_answer} {raw_chat} {raw_answer}")
        return None
    g.start()
    held = ""
    if how == "earlier":
        time.sleep(10)
        early = g.events(h)
        held = f", before retry turns={len(early)}"
        if early:
            R.check(op, False, f"an earlier conversation opened without explicit retry: turns={len(early)}")
            return None
        rc, d, raw = g.tb("harklight-retry", "--session", h)
        if rc != 0:
            R.check(op, False, f"harklight-retry rc={rc} {raw}")
            return None
    chat = g.wait_event(h, is_chat(text), 120)
    answer = g.wait_event(h, is_terminal(item), 60)
    R.check(op, len(chat) == 1 and len(answer) == 1,
            f"{how} position (checkpoint placed={bool(placed)}){held}: waiting Chat turns={len(chat)}, waiting answer turns={len(answer)}")
    return (h, item, text) if chat and answer else None


def listener_pids(g, h):
    """This run's listener processes for the conversation `h`."""
    out = subprocess.run(["ps", "-eo", "pid=,args="], capture_output=True, text=True).stdout
    pids = []
    for line in out.splitlines():
        pid, _, args = line.strip().partition(" ")
        if " listen " in f" {args} " and h in args:
            try:
                if f"={g.d}/".encode() in open(f"/proc/{pid}/environ", "rb").read():
                    pids.append(int(pid))
            except OSError:
                continue
    return pids


def listener_restore(g):
    """(a) With an answer waiting when the gateway restarts, the gateway's own startup recovery delivers it exactly
    once. (b) With the gateway running, a conversation whose listener cannot start is left unavailable with nothing
    listening; the person's answer then reaches nobody until the session runs harklight-listener-restore, after
    which it arrives exactly once."""
    R, op = g.R, "pending_answer.listener_restore"
    ok, d, raw = g.send("--type", "request", "--title", "pending answer startup", "--choices-json", CHOICES)
    h, item = d.get("handle"), d.get("messageId")
    if not needs(R, [op], "the request for startup recovery", h, item):
        return
    placed = g.wait(lambda: g.db("SELECT rev FROM harklight_feed_checkpoints WHERE handle=?", (h,)), 60)
    g.stop()
    rc, _, raw = g.person("answer", "--item-id", item, "--request-revision", "1", "--choice", "choice-1")
    if not R.check(op, rc == 0, f"person answer rc={rc} {raw}"):
        return
    g.start()
    g.wait_event(h, is_terminal(item), 90)
    time.sleep(15)
    answer = [e for e in g.events(h) if is_terminal(item)(e)]
    R.check(op, bool(placed) and len(answer) == 1, f"startup recovery: checkpoint placed={bool(placed)}, answer turns={len(answer)}")

    ok, d, raw = g.send("--type", "request", "--title", "pending answer restore", "--choices-json", CHOICES)
    h, item = d.get("handle"), d.get("messageId")
    if not needs(R, [op], "the request to restore", h, item):
        return
    g.wait(lambda: g.db("SELECT rev FROM harklight_feed_checkpoints WHERE handle=?", (h,)) and listener_pids(g, h), 60)
    # The conversation's listener cannot start: the Agent refuses `listen` for it, so the gateway's own retries
    # fail and back off. Everything else the gateway runs is unchanged.
    real, held = g.agent, f"{g.d}/listen-held-harklight-agent"
    with open(held, "w") as f:
        f.write(f"#!/bin/bash\ncase \" $* \" in *\" listen \"*'{h}'*) echo 'listen held for the restore check' >&2; exit 1;; esac\n"
                f"exec '{real}' \"$@\"\n")
    os.chmod(held, 0o755)
    attempts = lambda: sum(1 for line in open(g.calls_log) if line.startswith("start - listen ") and h in line)
    g.use(held)
    try:
        for pid in listener_pids(g, h):
            os.kill(pid, signal.SIGKILL)
        tried = attempts()
        # Long enough for the gateway's retry gap to grow past a minute.
        g.wait(lambda: attempts() - tried >= 7, 240, every=5)
        state = (g.db("SELECT state, COALESCE(lastError, '') FROM harklight_wake_handles WHERE handle=?", (h,)) or [("", "")])[0]
        failed = attempts() - tried
        if not R.check(op, failed >= 7 and not listener_pids(g, h),
                       f"listener held down with the gateway running: failed starts={failed}, state={state[0]}, listening={listener_pids(g, h)}"):
            return
        rc, _, raw = g.person("answer", "--item-id", item, "--request-revision", "1", "--choice", "choice-1")
        if not R.check(op, rc == 0, f"person answer rc={rc} {raw}"):
            return
        time.sleep(20)
        before = [e for e in g.events(h) if is_terminal(item)(e)]
    finally:
        g.use(real)
    starts = attempts()
    asked = time.time()
    rc, d, raw = g.tb("harklight-listener-restore", "--handle", h)
    restored = d.get("listenerState") or d.get("listener_state")
    got = g.wait_event(h, is_terminal(item), 30)
    took = time.time() - asked
    time.sleep(15)
    answer = [e for e in g.events(h) if is_terminal(item)(e)]
    R.check(op, not before and rc == 0 and d.get("outcome") == "requested" and attempts() > starts and bool(got) and len(answer) == 1,
            f"answer turns before the restore={len(before)}, restore rc={rc} outcome={d.get('outcome')} listener={restored}, "
            f"listener started by it={attempts() > starts}, answer arrived {took:.0f}s after it, answer turns={len(answer)}"
            + ("" if rc == 0 else " " + raw))


def progress_reminder(g):
    """A Progress message not updated by its due time gives its sender one reminder wake, and the gateway
    acknowledges the reminder."""
    R, op = g.R, "pending_answer.progress_reminder"
    due = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 30))
    ok, d, raw = g.send("--type", "progress", "--title", "pending answer progress", "--progress", "10", "--progress-stage", "Build",
                        "--next-update-due", due, "--reply")
    item = d.get("messageId")
    if not R.check(op, ok and item, f"Progress send due {due}: {raw}"):
        return
    acked = lambda: g.calls(rf"^advisory-ack --item-id {item} ")
    if not g.wait(acked, 150):  # the gateway also reads sent messages at start
        g.stop()
        g.start()
        g.wait(acked, 60)
    time.sleep(10)
    bounce_woke(g, op, item, "progress_reminder")
    wakes = [p for (p,) in g.db("SELECT prompt FROM wakes WHERE sessionKey=? AND wakeId LIKE 'w_harklight_bounce_%' AND prompt LIKE ?", (g.key, f"%message {item},%"))]
    R.check(op, len(wakes) == 1 and "reminder 1 of 2" in wakes[0], f"reminder wakes={len(wakes)}, first of two={bool(wakes) and 'reminder 1 of 2' in wakes[0]}")


def briefings_catchup(g):
    """With two open decision requests and no briefing for either, catch-up with --limit 1 admits one and stages the other."""
    R, op = g.R, "pending_answer.briefings_catchup"
    rc, d, raw = g.tb("work-item-create", "--title", "pending answer briefings")
    work = d.get("id") or d.get("workItemId") or (d.get("workItem") or {}).get("id")
    if not R.check(op, rc == 0 and work, f"work item rc={rc} {raw}"):
        return
    asked = [g.tb("operator-ask", "--question", f"Proceed with step {n}?", "--work-item", work)[0] for n in (1, 2)]
    # The owner then configures the briefing rule on the decision-request-filed hook (the shipped example, with
    # its consumer set to this session), so the two requests filed before it are uncovered.
    rule = "harklight-decision-request-briefing"
    g.stop()
    os.makedirs(f"{g.base}/identity/rules", exist_ok=True)
    with open(f"{g.base}/identity/rules/{rule}.toml", "w") as f:
        f.write(f"""[[rule]]
name = "{rule}"
archetypes = ["*"]
verb = "condition"
edges = ["row-commit"]
effect = "notice"
text = "send a filed decision request to its configured briefing consumer"
deny_when = [
  {{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }},
  {{ fact = "decision_request.addressed_principal", op = "eq", value = "user:compat" }},
  {{ fact = "condition_fact.matches", op = "eq", value = true }},
]

[rule.notice]
target_session = {json.dumps(g.key)}
prompt = "Brief decision request {{decision_request_id}}"
""")
    g.start()
    origin = "remedy:" + rule
    before = g.db("SELECT count(*) FROM wakes WHERE origin=?", (origin,))[0][0]
    rc, d, raw = g.tb("harklight-briefings-catchup", "--limit", "1")
    time.sleep(5)
    wakes = g.db("SELECT count(*) FROM wakes WHERE origin=?", (origin,))[0][0] - before
    R.check(op, asked == [0, 0] and rc == 0 and d.get("ok") is True and d.get("admitted") == 1 and d.get("staged", 0) >= 1 and wakes == 1,
            f"operator-ask rc={asked}, catch-up rc={rc} listed={d.get('listed')} limit={d.get('limit')} admitted={d.get('admitted')} "
            f"staged={d.get('staged')} briefing wakes made={wakes}" + ("" if rc == 0 else " " + raw))


BRIEFING_LIFECYCLE_REQUIRED = [
    "briefing.association", "briefing.origin", "briefing.revision",
    "briefing.ruled", "briefing.superseded", "briefing.pending", "briefing.pending_notice",
    "briefing.late_retract", "briefing.answer_origin",
]


def scenario_briefing_lifecycle(w):
    """Follow a filed request through the saved send and its eventual closure."""
    g = Gateway(w, "briefing-lifecycle", ["TIGHTBEAM_HARKLIGHT_MULTI_BINDING=true"])
    g.start()
    try:
        g.setup_org()
        step(g.R, "briefing.association", lambda: briefing_lifecycle(g))
    finally:
        g.stop()


def briefing_lifecycle(g):
    def session_call(*args, session_dir=None):
        rc, result, raw = g.tb(*args, session_dir=session_dir)
        assert rc == 0, raw
        return result

    created = session_call("work-item-create", "--title", "Briefing lifecycle")
    work = created.get("id") or created.get("workItemId") or (created.get("workItem") or {}).get("id")
    assert work, created
    other_key, other_dir = g.spawn("Other session", "other-session")
    rule = "briefing-filing"
    g.stop()
    os.makedirs(f"{g.base}/identity/rules", exist_ok=True)
    for name, target in [(rule, g.key), ("briefing-second", other_key)]:
        with open(f"{g.base}/identity/rules/{name}.toml", "w") as f:
            f.write(f"""[[rule]]
name = "{name}"
archetypes = ["*"]
verb = "condition"
edges = ["row-commit"]
effect = "notice"
text = "Route filed decisions"
deny_when = [
  {{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }},
  {{ fact = "condition_fact.matches", op = "eq", value = true }},
]

[rule.notice]
target_session = {json.dumps(target)}
prompt = "File {name} {{decision_request_id}}"
""")
    with open(f"{g.base}/identity/rules/briefing-sync.toml", "w") as f:
        f.write(f"""[[rule]]
name = "briefing-sync"
archetypes = ["*"]
verb = "condition"
edges = ["row-commit"]
effect = "notice"
text = "Synchronize an existing briefing"
deny_when = [
  {{ fact = "condition_fact.kind", op = "eq", value = "decision-request-lifecycle" }},
  {{ fact = "condition_fact.matches", op = "eq", value = true }},
]

[rule.notice]
target_session = {json.dumps(g.key)}
prompt = "Sync {{decision_request_id}} {{decision_request_transition}} {{decision_request_status}} {{decision_request_resolver_session}}"
""")
    # A rule that sends its notice to the resolver session: with no resolver session there is no recipient,
    # and the prompt's `none` must never become one.
    with open(f"{g.base}/identity/rules/briefing-resolver.toml", "w") as f:
        f.write(f"""[[rule]]
name = "briefing-resolver"
archetypes = ["*"]
verb = "condition"
edges = ["row-commit"]
effect = "notice"
text = "Tell the resolver session"
deny_when = [
  {{ fact = "condition_fact.kind", op = "eq", value = "decision-request-lifecycle" }},
  {{ fact = "condition_fact.matches", op = "eq", value = true }},
]

[rule.notice]
target_session = "{{decision_request_resolver_session}}"
prompt = "Resolver {{decision_request_id}} {{decision_request_transition}}"
""")
    g.start()

    def ask(question, *extra):
        return session_call("operator-ask", "--work-item", work, "--question", question, *extra)["id"]

    def send(request, title, *extra, second=False):
        filing_rule = "briefing-second" if second else rule
        prompt = f"File {filing_rule} {request}"
        assert g.wait(lambda: g.model_saw(prompt)), f"filing notice not delivered: {prompt}"
        [(filing_wake,)] = g.db("SELECT wakeId FROM wakes WHERE origin=? AND prompt=?",
                               ("remedy:" + filing_rule, prompt))
        return g.send("--type", "request", "--title", title, "--reply",
                      "--decision-request-id", request, "--filing-wake-id", filing_wake, *extra,
                      session_dir=other_dir if second else None)

    def lookup(request, session_dir=other_dir):
        return session_call("decision-request", "--request", request, "--harklight-briefings", session_dir=session_dir)

    def facts(request):
        return [(origin, json.loads(payload)) for origin, payload in g.db(
            "SELECT origin,payload FROM condition_facts WHERE kind='decision-request-lifecycle' AND scope=? ORDER BY id",
            (request,))]

    def retract(op, item, session_dir=None):
        session_call("harklight-retract", "--message", op, session_dir=session_dir)
        return (g.item(item)[0].get("terminal") or {}).get("state") == "retracted"

    request = ask("Approve the draft?")
    ok, sent, raw = send(request, "Draft approval")
    assert ok, raw
    op, item = sent["opId"], sent["messageId"]
    [binding] = lookup(request)["harklightBriefings"]
    g.R.check("briefing.association", binding["originatingSessionKey"] == g.key
              and binding["sendOpId"] == op and binding["messageId"] == item
              and binding["handle"] == sent["handle"] and binding["sendOutcome"] == "committed"
              and bool(binding["filingWakeId"]),
              f"lookup from another session returns the committed originating binding: {binding}")

    wrong_read, refusal, _ = g.tb("harklight-read", "--message", op, session_dir=other_dir)
    current = session_call("harklight-read", "--message", op)["item"]
    g.R.check("briefing.origin", wrong_read != 0 and refusal.get("code") == "harklight_send_not_found"
              and current["item_id"] == item and current["revision"] == 1,
              f"the originating session reads the item and revision, and the other session gets {refusal.get('code')}")

    session_call("harklight-revise", "--message", op, "--base-revision", str(current["revision"]), "--title", "Draft approval revised")
    revised = session_call("harklight-read", "--message", op)["item"]
    title = (g.item(item)[0].get("message") or {}).get("title")
    g.R.check("briefing.revision", revised["revision"] == 2 and title == "Draft approval revised",
              f"origin reads the next revision and the recipient sees the revised title: {title!r}")

    ruling = ("operator-rule", request, "--response", "Approved")
    for _ in range(2):
        rc, out, err = g.admin(*ruling)
        assert rc == 0, out + err
    [(origin, payload)] = facts(request)
    # A person's own ruling has no resolver session. The sync rule's prompt names that binding, so its notice
    # must still arrive, with the documented `none` in its place, rather than being dropped.
    ruled_notice = f"Sync {request} ruled ruled none"
    notified = bool(g.wait(lambda: g.model_saw(ruled_notice)))
    resolver_wakes = g.db("SELECT sessionKey FROM wakes WHERE origin='remedy:briefing-resolver' AND (prompt LIKE ? OR sessionKey='none')",
                          (f"Resolver {request} %",))
    closed = retract(op, item)
    g.R.check("briefing.ruled", origin == "process:tightbeam" and payload["transition"] == "ruled"
              and payload["resolverPrincipal"] == "user:compat" and payload["resolverSessionKey"] is None
              and lookup(request)["decisionRequest"]["status"] == "ruled" and notified and not resolver_wakes
              and closed,
              f"one lifecycle fact after ruling and replay; notice {ruled_notice!r} delivered={notified}; "
              f"resolver-targeted notices={resolver_wakes}; recipient item retracted={closed}: {payload}")

    old = ask("Use the first proposal?")
    replacement = session_call("operator-ask", "--work-item", work, "--question", "Use the second proposal?",
                               "--supersedes", old, session_dir=other_dir)["id"]
    [(origin, payload)] = facts(old)
    g.R.check("briefing.superseded", origin == "process:tightbeam" and payload["transition"] == "superseded"
              and payload["resolverSessionKey"] == other_key and payload["supersedingRequestId"] == replacement
              and not facts(replacement)
              and lookup(replacement)["decisionRequest"]["status"] == "open",
              f"old request names the replacement and its originating session: {payload}")

    late = ask("Wait for the receipt?")
    # Prepare in the real Agent journal, then stop execution before it reaches the Server.
    real_agent, held_agent = g.agent, f"{g.d}/hold-send"
    with open(held_agent, "w") as f:
        f.write(f"""#!/bin/bash
case "$1 $2" in
    "send --execute"|"retry --op-id") exit 1 ;;
esac
exec '{real_agent}' "$@"
""")
    os.chmod(held_agent, 0o755)
    g.use(held_agent)
    try:
        ok, pending, raw = send(late, "Pending briefing")
        assert not ok and pending.get("outcome") == "outcome_unknown" and pending.get("opId"), raw
        op = pending["opId"]
        [binding] = lookup(late)["harklightBriefings"]
        rc, unresolved, raw = g.tb("harklight-read", "--message", op)
        g.R.check("briefing.pending", binding["sendOutcome"] == "pending" and binding["sendOpId"] == op
                  and rc != 0 and unresolved.get("code") == "harklight_send_unresolved",
                  f"the pending operation remains discoverable while item read is refused: {raw}")

        withdraw = ("operator-withdraw", late, "--reason", "No longer needed")
        for _ in range(2):
            session_call(*withdraw)
        assert g.wait(lambda: g.model_saw(f"Sync {late} withdrawn withdrawn {g.key}")), "closing notice did not arrive"
        # With a resolver session, the resolver-targeted rule reaches that session.
        assert g.wait(lambda: g.db("SELECT sessionKey FROM wakes WHERE origin='remedy:briefing-resolver' AND prompt=?",
                                   (f"Resolver {late} withdrawn",)) == [(g.key,)]), "resolver-targeted notice not sent to the resolver"
        closed_request = lookup(late, session_dir=g.session_dir)
        [(origin, payload)] = facts(late)
        rc, retry, raw = g.tb("harklight-settle", "--op-id", op)
        [still_pending] = lookup(late, session_dir=g.session_dir)["harklightBriefings"]
        g.R.check("briefing.pending_notice", closed_request["decisionRequest"]["status"] == "withdrawn"
                  and rc != 0 and retry.get("outcome") == "outcome_unknown"
                  and still_pending["sendOpId"] == op and still_pending["sendOutcome"] == "pending"
                  and still_pending.get("messageId") is None,
                  f"the originating session handles the closing notice while settlement stays unresolved: {raw}")
        continuation = f"Resume briefing {late} using original send {op}"
        session_call("wake", "--session", g.key, "--after", "1s", "--prod-id", f"briefing:{late}:{op}",
                     "--wait-reason", "Original briefing send is unresolved", "--prompt", continuation)
    finally:
        g.use(real_agent)
    assert g.wait(lambda: g.model_saw(continuation)), "the originating session's continuation did not arrive"
    settled = session_call("harklight-settle", "--op-id", op)
    item = settled["messageId"]
    [binding] = lookup(late, session_dir=g.session_dir)["harklightBriefings"]
    late_item = session_call("harklight-read", "--message", op)["item"]
    closed = retract(op, item)
    g.R.check("briefing.late_retract", settled["outcome"] == "committed" and settled["opId"] == op
              and binding["sendOpId"] == op and binding["messageId"] == item and binding["sendOutcome"] == "committed"
              and late_item["item_id"] == item and not late_item.get("terminal")
              and lookup(late)["decisionRequest"] == closed_request["decisionRequest"]
              and facts(late) == [(origin, payload)] and origin == "process:tightbeam"
              and payload["resolverSessionKey"] == g.key and closed,
              f"the same operation commits late and its item is retracted without another request transition: {payload}")

    answered = ask("Use the proposed format?", "--options", "Red,Blue")
    ok, first, raw = send(answered, "Pick a format", "--choices-json", '["Red","Blue"]')
    assert ok, raw
    ok, second, raw = send(answered, "Pick a format (second briefing)", second=True)
    assert ok, raw
    first_item, second_item = first["messageId"], second["messageId"]
    action = next(a for a in g.item(first_item)[0]["message"]["answer_ui"]["actions"] if a["label"] == "Red")
    rc, _, raw = g.person("answer", "--item-id", first_item, "--request-revision", "1", "--choice", action["id"])
    assert rc == 0, raw
    [event] = g.wait_event(first["handle"], is_terminal(first_item))
    session_call("operator-rule", answered, "--decision", "Red",
                 "--rationale", f"Recorded Harklight answer from event {event['event_id']}")
    assert g.wait(lambda: g.model_saw(f"Sync {answered} ruled ruled {g.key}")), "ruling notice did not arrive"
    before_sync = lookup(answered)
    [(origin, payload)] = facts(answered)
    reads = {}
    for binding in before_sync["harklightBriefings"]:
        session_dir = g.session_dir if binding["originatingSessionKey"] == g.key else other_dir
        send_op = binding["sendOpId"]
        current = session_call("harklight-read", "--message", send_op, session_dir=session_dir)["item"]
        reads[current["item_id"]] = (current.get("terminal") or {}).get("state")
        if not current.get("terminal"):
            assert retract(send_op, current["item_id"], session_dir=session_dir)
    g.R.check("briefing.answer_origin", payload["resolverSessionKey"] == g.key
              and payload["resolverPrincipal"] == f"session:{g.key}"
              and before_sync["decisionRequest"]["decision"] == "Red"
              and reads == {first_item: "answered", second_item: None}
              and (g.item(first_item)[0].get("terminal") or {}).get("state") == "answered"
              and (g.item(second_item)[0].get("terminal") or {}).get("state") == "retracted"
              and facts(answered) == [(origin, payload)],
              f"the originating item stayed answered while the separate open item was retracted: {reads}")


def show(g):
    """harklight-show opens a sent message on the person's app and says whether it was sent to the app or is held for it."""
    R, op = g.R, "pending_answer.show"
    ok, d, raw = g.send("--type", "fyi", "--title", "pending answer show")
    item = d.get("messageId")
    if not needs(R, [op], "the message to show", item):
        return
    # The person's device reports what it shows, as the app does while open, so there is a device to show it on.
    w = g.w
    rc, out, err = w.run(["curl", "-sS", "-i", "--cacert", w.ca, "--cert", f"{w.person_identity}/identity.pem", "--key", f"{w.person_identity}/identity.key",
                          "-X", "PUT", f"https://localhost:{w.ports['device']}/v2/devices/me/focus", "-H", "Content-Type: application/json",
                          "-H", "Harklight-Api-Version: 2026-12-12", "--data", json.dumps({"screen": "inbox", "ttl_s": 600})], env=w.base_env())
    if not R.check(op, re.search(r"HTTP/\S+ 20[04]", out), "the person's device reports its focus: " + out.split("\r\n", 1)[0]):
        return
    rc, d, raw = g.tb("harklight-show", "--message", item)
    state = (d.get("result") or {}).get("state") or d.get("state")
    R.check(op, rc == 0 and state in ("sent", "held"), f"harklight-show rc={rc} state={state}: {raw}")


def no_replay(g, opened):
    R = g.R
    if not needs(R, ["pending_answer.no_replay"], "a delivered waiting answer", opened or None):
        return
    g.stop()
    g.start()
    time.sleep(15)
    counts = [(len([e for e in g.events(h) if is_chat(text)(e)]), len([e for e in g.events(h) if is_terminal(item)(e)]))
              for h, item, text in opened]
    rows = [n for h, _, _ in opened for (n,) in g.db("SELECT count(*) FROM harklight_wake_entries WHERE handle=?", (h,))]
    R.check("pending_answer.no_replay", all(c == (1, 1) for c in counts) and all(n == 2 for n in rows),
            f"after restart (Chat, answer) turns per conversation={counts}, captured events per conversation={rows}")


# Opt-in: a receipt Harklight refuses for good is tried once and ended; a refusal
# or failure that can clear still recovers. Every refusal is the real Server's.
REFUSED_RECEIPT_REQUIRED = ["refused_receipt.agent_frame", "refused_receipt.ended", "refused_receipt.ack",
                            "refused_receipt.own_connection", "refused_receipt.held",
                            "refused_receipt.left_looping", "refused_receipt.not_answered",
                            "refused_receipt.conflict_recovers", "refused_receipt.unknown_recovers"]


def scenario_refused_receipt(w):
    g = Gateway(w, "refused-receipt")
    R = g.R
    g.start()
    try:
        g.setup_org()
        made = step(R, "refused_receipt.ended", lambda: default_answered(g))
        if needs(R, REFUSED_RECEIPT_REQUIRED[:7], "an automatically answered request", made):
            own = step(R, "refused_receipt.own_connection", lambda: own_connection(g))
            if needs(R, ["refused_receipt.held"], "a request answered on its own connection", own):
                step(R, "refused_receipt.held", lambda: held_receipt(g, *own, made[1]))
            step(R, "refused_receipt.left_looping", lambda: left_looping(g, made[1]))
            step(R, "refused_receipt.not_answered", lambda: not_answered(g, made[1]))
        ok, d, raw = g.send("--type", "request", "--title", "handed", "--choices-json", CHOICES)
        h, item = d.get("handle"), d.get("messageId")
        if needs(R, REFUSED_RECEIPT_REQUIRED[7:], "the request to chat on", h, item) and chat_roundtrip(g, h, item, "refused_receipt.conflict_recovers"):
            step(R, "refused_receipt.conflict_recovers", lambda: conflict_recovers(g, item, made and made[1]))
            step(R, "refused_receipt.unknown_recovers", lambda: unknown_recovers(g, item))
    finally:
        g.stop()


def receipt_row(g, item):
    rows = g.db("SELECT opId,journalId,completedAt FROM harklight_handoff_receipts WHERE instr(argv,?)", (f'"{item}"',))
    return rows[0] if len(rows) == 1 else None


def reopen_receipt(g, item, op, argv=None):
    """With the gateway stopped, the row an earlier Tightbeam left behind: still owed, under a new key."""
    g.db("UPDATE harklight_handoff_receipts SET opId=?,journalId=NULL,completedAt=NULL,argv=COALESCE(?,argv) WHERE instr(argv,?)", (op, argv, f'"{item}"'), write=True)


def receipt_calls(g, item):
    return [rc for rc, _ in g.calls(rf"^receipt --item-id {item} ")]


def settled_calls(g, item, before=0):
    """Agent attempts for this item's receipt, watched well past the gateway's five-second retry."""
    g.wait(lambda: len(receipt_calls(g, item)) > before, 60)
    time.sleep(17)
    return receipt_calls(g, item)[before:]


def default_answered(g):
    R = g.R
    ok, d, raw = g.send("--type", "request", "--title", "automatic default", "--choices-json", CHOICES)
    h, item = d.get("handle"), d.get("messageId")
    # harklight-send has no default option; the sender can add one to its message with the Agent.
    at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 15))
    rc, out, err = g.cli("revise", "--item-id", item, "--base-revision", "1", "--title", "automatic default", "--default", "Proceed", "--default-at", at)
    got = g.wait_event(h, is_terminal(item), 90)
    terminal = g.item(item)[0].get("terminal") or {}
    # A receipt is owed once the turn is dispatched, not when the event is queued for it.
    if not got or not g.wait(lambda: g.model_saw(got[0]["event_id"]), 180):
        R.check("refused_receipt.ended", False, f"the default answer reached no turn: revise rc={rc} terminal={terminal} {err[-200:]}")
        return None
    rc, out, err = g.cli("receipt", "--item-id", item)
    frame = next(iter(json_lines(out)), {})
    R.check("refused_receipt.agent_frame", (rc, frame.get("kind"), frame.get("status"), frame.get("error")) == (5, "refused", 400, "unsupported"),
            f"receipt for an automatic default answer: exit={rc} frame={json.dumps({k: frame.get(k) for k in ('kind', 'operation', 'status', 'error')})} terminal={json.dumps(terminal)}")
    tries = settled_calls(g, item)
    row = receipt_row(g, item)
    R.check("refused_receipt.ended", tries == ["5"] and row and row[2] is not None, f"Agent attempts={tries} ended={bool(row and row[2])}")
    before = len(receipt_calls(g, item))
    rc, d, raw = g.tb("harklight-ack", "--handle", h, "--event", got[0]["event_id"])
    R.check("refused_receipt.ack", rc != 0 and d.get("code") == "harklight_receipt_refused" and d.get("outcome") == "refused" and len(receipt_calls(g, item)) == before,
            f"harklight-ack: rc={rc} code={d.get('code')} outcome={d.get('outcome')} reason={d.get('reason')}")
    return h, item


def own_connection(g):
    """The connection that sent a request can also answer it. The Server names the author `person`, gives the
    answer no delivery and refuses its receipt."""
    R = g.R
    ok, d, raw = g.send("--type", "request", "--title", "answered on its own connection", "--choices-json", CHOICES)
    h, item = d.get("handle"), d.get("messageId")
    rc, out, err = g.cli("answer", "--item-id", item, "--request-revision", "1", "--choice", "choice-1")
    got = g.wait_event(h, is_terminal(item), 90)
    if not got or not g.wait(lambda: g.model_saw(got[0]["event_id"]), 180):
        R.check("refused_receipt.own_connection", False, f"the answer reached no turn: answer rc={rc} {err[-200:]}")
        return None
    rc, out, err = g.cli("message-get", "--item-id", item)
    terminal = (next(iter(json_lines(out)), {}).get("message") or {}).get("terminal") or {}
    rc, out, err = g.cli("receipt", "--item-id", item)
    frame = next(iter(json_lines(out)), {})
    tries = settled_calls(g, item)
    row = receipt_row(g, item)
    R.check("refused_receipt.own_connection",
            terminal.get("answer_author") == "person" and "delivery" not in terminal
            and (rc, frame.get("status"), frame.get("error")) == (5, 400, "unsupported")
            and tries[-1:] == ["5"] and len(tries) == 1 and row and row[2] is not None,
            f"terminal={json.dumps(terminal)} exit={rc} status={frame.get('status')} error={frame.get('error')}; attempts={tries} ended={bool(row and row[2])}")
    return h, item, got[0]["event_id"]


def held_receipt(g, h, item, event, other):
    """A receipt whose attempt never reported back is held. It is not tried again until harklight-ack settles it."""
    g.stop()
    key = str(uuid.uuid4())
    reopen_receipt(g, item, key)
    g.db("INSERT INTO harklight_operation_guards(opId) VALUES(?)", (key,), write=True)
    # The other row is owed in the same pass, so its end shows that the pass ran.
    reopen_receipt(g, other, str(uuid.uuid4()))
    before, passed = len(receipt_calls(g, item)), len(receipt_calls(g, other))
    g.start()
    ran = g.wait(lambda: len(receipt_calls(g, other)) > passed, 90)
    held, row = receipt_calls(g, item)[before:], receipt_row(g, item)
    rc, d, raw = g.tb("harklight-ack", "--handle", h, "--event", event)
    tries, after = receipt_calls(g, item)[before:], receipt_row(g, item)
    g.R.check("refused_receipt.held", bool(ran) and not held and row[0] == key and row[2] is None and tries == ["5"]
              and d.get("code") == "harklight_receipt_refused" and after[2] is not None,
              f"held: attempts={held} still owed={row[2] is None}; harklight-ack: code={d.get('code')} attempts={tries} ended={after[2] is not None}")


def left_looping(g, item):
    g.stop()
    reopen_receipt(g, item, str(uuid.uuid4()))
    before = len(receipt_calls(g, item))
    g.start()
    tries = settled_calls(g, item, before)
    row = receipt_row(g, item)
    ended = tries == ["5"] and row and row[2] is not None
    g.stop()
    before = len(receipt_calls(g, item))
    g.start()
    time.sleep(25)
    again = receipt_calls(g, item)[before:]
    g.R.check("refused_receipt.left_looping", bool(ended) and not again, f"a row an earlier gateway kept retrying: attempts={tries} ended={bool(row and row[2])}; after another restart attempts={again}")


def not_answered(g, item):
    """The Server's other lasting refusal, drawn for real by pointing the row at an item with no answer."""
    ok, d, raw = g.send("--type", "request", "--title", "no answer", "--choices-json", CHOICES)
    other = d.get("messageId")
    rc, out, err = g.cli("receipt", "--item-id", other)
    frame = next(iter(json_lines(out)), {})
    g.stop()
    reopen_receipt(g, item, str(uuid.uuid4()), json.dumps(["receipt", "--item-id", other, "--agent", "compat"]))
    g.start()
    tries = settled_calls(g, other, 0)
    row = receipt_row(g, other)
    g.R.check("refused_receipt.not_answered", (rc, frame.get("status"), frame.get("error")) == (2, 409, "not_answered") and tries == ["2"] and row and row[2] is not None,
              f"exit={rc} status={frame.get('status')} error={frame.get('error')}; attempts={tries} ended={bool(row and row[2])}")


def conflict_recovers(g, item, other):
    """A key the Server already holds for another request is refused; a new key then succeeds."""
    entry = next(e["entry_id"] for e in g.item(item)[1] if e.get("author") == "person")
    key = str(uuid.uuid4())
    env = dict(g.hlenv, HARKLIGHT_AGENT_STATE_DIR=f"{g.d}/other-state")
    rc, out, err = g.w.run([g.agent, "receipt", "--item-id", item, "--entry-id", entry, "--agent", "another", "--op-id", key], env=env)
    g.stop()
    reopen_receipt(g, item, key)
    before = len(receipt_calls(g, item))
    g.start()
    g.wait(lambda: (receipt_row(g, item) or (0, 0, None))[2], 60)
    tries = receipt_calls(g, item)[before:]
    row = receipt_row(g, item)
    g.R.check("refused_receipt.conflict_recovers", rc == 0 and tries == ["2", "0"] and row[2] is not None and row[0] != key,
              f"key taken rc={rc}; attempts={tries} completed={bool(row[2])} new key={row[0] != key}")


def unknown_recovers(g, item):
    """No answer from the Server keeps the key and journal until it is back."""
    key = str(uuid.uuid4())
    g.stop()
    reopen_receipt(g, item, key)
    before = len(receipt_calls(g, item))
    g.w.server_stop()
    try:
        g.start()
        retried = lambda: [rc for rc, _ in g.calls(rf"^retry --op-id {key} --journal-id ")]
        g.wait(lambda: len(retried()) >= 3, 90)
        held, tries = receipt_row(g, item), receipt_calls(g, item)[before:]
    finally:
        g.w.server_start(g.w.srv_dir)
    g.wait(lambda: (receipt_row(g, item) or (0, 0, None))[2], 90)
    row = receipt_row(g, item)
    g.R.check("refused_receipt.unknown_recovers", held[0] == key and held[1] and held[2] is None and row[0] == key and row[1] == held[1] and row[2] is not None,
              f"Server down: attempts={tries} retries={retried()} key kept={held[0] == key} journal kept={bool(held[1])}; Server back: completed={bool(row[2])} under the same key={row[0] == key}")


def scenario_legacy(w, name, flags, op):
    if not w.legacy:
        return
    g = Gateway(w, name, flags, identity=w.legacy["identity"])
    R = g.R
    msgs = w.legacy["messages"][:2] if op == "message_get.sender_message" else w.legacy["messages"][2:]
    g.start()
    try:
        g.setup_org()
        records = []
        for m in msgs:
            ok, d, raw = g.send("--type", "fyi", "--title", "record to become legacy")
            records.append((m, d.get("messageId"), d.get("handle")))
        if not needs(R, [op], "the message to make legacy", *[item for _, item, _ in records]):
            return
        g.stop()
        c = sqlite3.connect(f"{g.base}/state.db")
        tables = [t for (t,) in c.execute("select name from sqlite_master where type='table' and name like 'harklight%'")]
        for m, item, handle in records:
            opid, payload = c.execute("select opId,payload from harklight_send_operations where messageId=?", (item,)).fetchone()
            p = json.loads(payload)
            p["request"].pop("protocol", None)
            p["request"]["message"].update(message_id=m["message_id"], sender_id=LEGACY_SENDER)
            c.execute("update harklight_send_operations set payload=?,messageId=?,senderId=? where opId=?", (json.dumps(p, separators=(",", ":")), m["message_id"], LEGACY_SENDER, opid))
            for t in tables:
                cols = [r[1] for r in c.execute(f"pragma table_info({t})")]
                if "messageId" in cols and t != "harklight_send_operations":
                    c.execute(f"update or replace {t} set messageId=? where messageId=?", (m["message_id"], item))
                    if "senderId" in cols:
                        c.execute(f"update or replace {t} set senderId=? where messageId=?", (LEGACY_SENDER, m["message_id"]))
                if "handle" in cols:
                    c.execute(f"update or replace {t} set handle=? where handle=?", (m["session"], handle))
        c.commit()
        c.close()
        g.start()
        time.sleep(10)
        for (m, _, _), verb in zip(records, ("revise", "retract")):
            mid = m["message_id"]
            if verb == "revise":
                rc, d, raw = g.tb("harklight-revise", "--message", mid, "--base-revision", "1", "--title", "legacy revised")
            else:
                rc, d, raw = g.tb("harklight-retract", "--message", mid)
            looked = g.calls(rf"^message-get .*{mid}")
            if op == "message_get.sender_message":
                form = f"message-get --sender-id {LEGACY_SENDER} --message-id" if any("--sender-id" in a for _, a in looked) else "other lookup"
            else:
                form = f"message-get by item id; calls={[a[:40] for _, a in g.calls(r'^message-get --item-id')][-1:]}"
            R.check(op, rc == 0 and d.get("outcome") == "committed", f"{verb} of a protocol-0.1 message: rc={rc} outcome={d.get('outcome')} code={d.get('code')} via {form}")
    finally:
        g.stop()


def scenario_upgrade(w):
    """Same identity, Agent state and Tightbeam base throughout: baseline -> hot swap -> restart -> back to baseline."""
    g = Gateway(w, "upgrade")
    R = g.R
    base_v = R.versions["baseline_agent"]
    g.use(w.baseline)
    g.start()
    try:
        g.setup_org()
        c = {}
        ok, d, raw = g.send("--type", "request", "--title", "open under baseline", "--reply")
        c["open"] = (d.get("handle"), d.get("messageId"))
        ok, d, raw = g.send("--type", "request", "--title", "chat under baseline", "--choices-json", CHOICES)
        ha, ia = d.get("handle"), d.get("messageId")
        ok, d, raw = g.send("--type", "progress", "--title", "progress under baseline", "--progress", "10", "--progress-stage", "Build")
        prog = d.get("messageId")
        g.person("person-reply", "--item-id", ia, "--text", "delivered under baseline")
        ev = g.wait_event(ha, is_chat("delivered under baseline"))[0]["event_id"]
        lost = Lost(g)
        old = os.path.realpath(w.baseline)
        new = os.path.realpath(w.agent)
        # hot swap: the installed binary is replaced, nothing is restarted
        g.use(w.agent)
        R.check("upgrade.hot_swap", set(g.listeners()) == {old}, f"running listeners stay on {base_v}")
        lost.settle("upgrade.journaled_ops", "upgrade.journaled_ops")
        rc, d, raw = g.tb("harklight-ack", "--handle", ha, "--event", ev)
        R.check("upgrade.hot_swap", rc == 0, f"new binary acks a chat the old listener delivered: rc={rc}")
        rc, d, raw = g.tb("harklight-reply", "--handle", ha, "--request", ia, "--in-reply-to", ev, "--body", "from new binary")
        R.check("upgrade.hot_swap", rc == 0 and d.get("outcome") == "committed", f"new binary replies: rc={rc}" + ("" if rc == 0 else " " + raw))
        chat_roundtrip(g, ha, ia, "upgrade.hot_swap")
        ok, d, raw = g.send("--type", "request", "--title", "opened after swap", "--choices-json", CHOICES)
        hn, it = d.get("handle"), d.get("messageId")
        chat_roundtrip(g, hn, it, "upgrade.hot_swap")
        R.check("upgrade.hot_swap", set(g.listeners()) == {old, new}, "old and new listeners run side by side")
        g.stop()
        g.person("person-reply", "--item-id", c["open"][1], "--text", "sent during restart")
        g.start()
        got = g.wait_event(c["open"][0], is_chat("sent during restart"), 90)
        R.check("upgrade.restart", len(got) == 1, f"chat sent during the restart reached a baseline-era conversation: turns={len(got)}")
        time.sleep(15)
        R.check("upgrade.restart", set(g.listeners()) == {new}, "every listener now runs the new binary")
        terminal_roundtrip(g, *c["open"], "applied", ["--comment", "answered after upgrade"], "upgrade.restart")
        chat_roundtrip(g, ha, ia, "upgrade.restart")
        progress_update(g, prog, 90)
        ok, d, raw = g.send("--type", "fyi", "--title", "follow-on", session=ha)
        R.check("upgrade.restart", ok, f"send into a baseline-era conversation: outcome={d.get('outcome')}")
        rc, d, raw = g.tb("harklight-revise", "--message", ia, "--base-revision", "1", "--title", "x")
        R.check("upgrade.restart", d.get("outcome") in ("committed", "refused"), f"revise of an answered baseline-era message gets a definite outcome: {d.get('outcome')} {d.get('code')}")
        revise_retract(g)
        later = Lost(g)  # operations left unresolved by the new binary, settled after going back
        g.stop()
        g.use(w.baseline)
        g.start()
        time.sleep(15)
        R.check("upgrade.rollback", set(g.listeners()) == {old}, f"listeners back on {base_v}")
        chat_roundtrip(g, hn, it, "upgrade.rollback")
        chat_roundtrip(g, ha, ia, "upgrade.rollback")
        later.settle("upgrade.rollback", "upgrade.rollback")
        ids = [e["event_id"] for e in g.events()]
        R.check("upgrade.rollback", len(ids) == len(set(ids)), f"no redelivery across both switches: events={len(ids)} distinct={len(set(ids))}")
        files = sorted({n for d_ in os.listdir(g.state) for n in os.listdir(f"{g.state}/{d_}") if n.endswith(".sqlite3")})
        R.check("upgrade.rollback", True, f"journal files in the carried-over state directory: {files}")
    finally:
        g.stop()


# ---------------------------------------------------------------- long scenarios, run only by name (--scenario)
# The gateway finishes a conversation this long after its last request ends.
QUIET_S = 15 * 60
QUIET_REQUIRED = ["open.listening", "answer.delivered", "chat.early", "chat.late", "window.listening",
                  "quiet.no_listeners", "quiet.finished", "server.chat_closed", "start.no_listeners",
                  "start.left_over_finished", "reopen.listening", "reopen.answer_delivered",
                  "down.chat_delivered", "down.finished"]


def scenario_quiet(w):
    """A conversation stops being listened to once nothing more can arrive in it, and never with part of its feed
    unread. Takes about thirty-five minutes."""
    g = Gateway(w, "quiet")
    R = g.R

    def request(title, session="new"):
        ok, d, raw = g.send("--type", "request", "--title", title, "--body", "pick", "--choices-json", CHOICES, "--reply", session=session)
        assert ok, f"send failed: {raw}"
        return d["handle"], d["messageId"]

    def chat(op, handle, item, label):
        text = f"{label}-{uuid.uuid4().hex[:8]}"
        rc, d, raw = g.person("person-reply", "--item-id", item, "--text", text)
        matches_chat = is_chat(text)
        got = g.wait_event(handle, matches_chat)
        model_saw_chat = False
        if rc == 0 and len(got) == 1:
            # Delivery is recorded before the model request reaches the test server.
            event_id = got[0]["event_id"]
            model_saw_chat = bool(g.wait(lambda: g.model_saw(event_id)))
            got = [event for event in g.events(handle) if matches_chat(event)]
        R.check(op, rc == 0 and len(got) == 1 and model_saw_chat,
                f"{label}: person-reply rc={rc}, turns of the sending session carrying it={len(got)}, "
                f"model saw Chat={model_saw_chat}" + ("" if rc == 0 else " " + raw))

    states = lambda: dict(g.db("SELECT state,count(*) FROM harklight_wake_handles GROUP BY state"))
    g.start()
    try:
        g.setup_org()
        convs = [request(f"quiet {i}") for i in range(4)]
        n = len(convs)
        g.wait(lambda: len(g.listeners()) == n, 90)
        R.check("open.listening", len(g.listeners()) == n, f"{n} conversations with an open request: listener processes={len(g.listeners())}")

        first_answer = time.time()
        delivered = 0
        for h, item in convs:
            rc, d, raw = g.person("answer", "--item-id", item, "--request-revision", "1", "--choice", "choice-1")
            delivered += rc == 0 and len(g.wait_event(h, is_terminal(item))) == 1
        last_answer = time.time()
        R.check("answer.delivered", delivered == n, f"answers delivered to the sending session={delivered} of {n}")

        chat("chat.early", *convs[0], "chat-right-after-answer")
        time.sleep(max(first_answer + 9 * 60 - time.time(), 0))
        chat("chat.late", *convs[1], "chat-nine-minutes-after-answer")
        R.check("window.listening", len(g.listeners()) == n,
                f"{time.time() - first_answer:.0f}s after the first answer: listener processes={len(g.listeners())} of {n}")

        g.wait(lambda: not g.listeners(), max(last_answer + QUIET_S + 120 - time.time(), 0), every=10)
        gone_after = time.time() - last_answer
        R.check("quiet.no_listeners", not g.listeners() and gone_after >= QUIET_S - 5,
                f"listener processes={len(g.listeners())}, {gone_after:.0f}s after the last answer")
        R.check("quiet.finished", states() == {"complete": n}, f"conversation states={states()}")

        h, item = convs[0]
        rc, d, raw = g.person("person-reply", "--item-id", item, "--text", "after-close")
        R.check("server.chat_closed", rc != 0, f"the Server refuses Chat in a closed conversation: rc={rc} {raw[:200]}")

        g.stop()
        g.start()
        time.sleep(30)
        R.check("start.no_listeners", not g.listeners(), f"after a gateway start: listener processes={len(g.listeners())}")

        # What a gateway from before this rule leaves behind: ended long ago, still marked active. Each is
        # started once, read to its end and finished.
        g.stop()
        g.db("UPDATE harklight_wake_handles SET state='active' WHERE state='complete'", write=True)
        before = states()
        g.start()
        g.wait(lambda: not g.listeners() and states() == {"complete": n}, 90, every=5)
        R.check("start.left_over_finished", before == {"active": n} and not g.listeners() and states() == {"complete": n},
                f"left-over active conversations={before.get('active')}; after a gateway start: listener processes={len(g.listeners())}, states={states()}")

        again = request("again", session=h)
        g.wait(lambda: len(g.listeners()) == 1, 90)
        R.check("reopen.listening", again[0] == h and len(g.listeners()) == 1,
                f"a new request in a finished conversation: same conversation={again[0] == h}, listener processes={len(g.listeners())}")
        rc, d, raw = g.person("answer", "--item-id", again[1], "--request-revision", "1", "--choice", "choice-1")
        got = g.wait_event(h, is_terminal(again[1]))
        R.check("reopen.answer_delivered", rc == 0 and len(got) == 1, f"its answer: rc={rc}, turns carrying it={len(got)}")

        # A conversation that passes the delay while the gateway is down is read to its end at the next start:
        # Chat sent inside the Server's window during the downtime arrives, and then the conversation finishes.
        answered = time.time()
        g.stop()
        text = f"chat-while-down-{uuid.uuid4().hex[:8]}"
        rc, d, raw = g.person("person-reply", "--item-id", again[1], "--text", text)
        time.sleep(max(answered + QUIET_S + 30 - time.time(), 0))
        down = time.time() - answered
        g.start()
        got = g.wait_event(h, is_chat(text), 120)
        R.check("down.chat_delivered", rc == 0 and len(got) == 1,
                f"Chat sent in the Server's window while the gateway was down for {down:.0f}s: person-reply rc={rc}, turns of the sending session carrying it after the start={len(got)}")
        g.wait(lambda: not g.listeners() and states() == {"complete": n}, 120, every=5)
        R.check("down.finished", not g.listeners() and states() == {"complete": n},
                f"after it was read: listener processes={len(g.listeners())}, states={states()}")
    finally:
        g.stop()


# The Server's Chat window, and the one the shared-feed scenario sets where the Server has the setting.
CHAT_WINDOW_S = 10 * 60
SHORT_CHAT_WINDOW_S = 3 * 60
SHARED_REQUIRED = ["one_stream.open", "one_stream.grows", "one_stream.answers", "one_stream.calls", "chat.in_window",
                   "owners.declared", "owners.own_delivered", "owners.other_pending", "owners.other_reads",
                   "owners.new_sender", "one_stream.accounts", "start.catch_up", "recovery.two_sessions", "server.chat_closed", "close.given",
                   "close.finished", "one_stream.end"]


def gateway_fds(g):
    """Open file handles of the gateway's runtime process."""
    most = 0
    for pid in os.listdir("/proc"):
        if pid.isdigit():
            try:
                if os.readlink(f"/proc/{pid}/exe").endswith("beam.smp") and f"={g.d}/".encode() in open(f"/proc/{pid}/environ", "rb").read():
                    most = max(most, len(os.listdir(f"/proc/{pid}/fd")))
            except OSError:
                pass
    return most


def listener_args(g):
    """Arguments of this gateway's Agent listener processes, from ps: it holds for an Agent the package carries too,
    which the call log does not see."""
    out = subprocess.run(["ps", "-eo", "pid=,args="], capture_output=True, text=True).stdout
    res = []
    for line in out.splitlines():
        pid, _, args = line.strip().partition(" ")
        exe, _, rest = args.partition(" ")
        if rest.startswith("listen --follow") and "harklight-agent" in exe and "tightbeam" not in os.path.basename(exe):
            try:
                if f"={g.d}/".encode() in open(f"/proc/{pid}/environ", "rb").read():
                    res.append(rest)
            except OSError:
                pass
    return res


def scenario_shared(w):
    """One Harklight stream per account: conversations of several sessions share one listener process, and its
    count and the gateway's open file handles stay flat as conversations are added. Takes about fifteen minutes,
    or about six with a Server whose Chat window the scenario can shorten."""
    g = Gateway(w, "shared", ["TIGHTBEAM_HARKLIGHT_SHARED_FEED=true"], accounts=True)
    R = g.R
    g.start()
    try:
        g.setup_org()
        sessions = [(g.key, g.session_dir)] + [g.spawn(f"compat sender {i}", f"compat-sender-{i}") for i in (2, 3)]

        def request(n, title):
            key, directory = sessions[n]
            ok, d, raw = g.send("--type", "request", "--title", title, "--body", "pick", "--choices-json", CHOICES, "--reply", session_dir=directory)
            assert ok, f"send failed: {raw}"
            return key, d["handle"], d["messageId"]

        def heard(conv, pred, seconds=60):
            key, handle, item = conv
            return g.wait_event(handle, pred, seconds, key=key)

        def chat(conv, label):
            text = f"{label}-{uuid.uuid4().hex[:8]}"
            rc, d, raw = g.person("person-reply", "--item-id", conv[2], "--text", text)
            return rc, text, raw

        streams = lambda: [a for a in listener_args(g) if a.startswith("listen --follow --all-sessions ")]
        scoped = lambda: [a for a in listener_args(g) if a.startswith("listen --follow --session ")]
        shape = lambda: f"listener processes={len(g.listeners())}, gateway open file handles={gateway_fds(g)}"

        convs = [request(n, f"shared {n}-{i}") for n in range(3) for i in range(2)]
        g.wait(lambda: len(g.listeners()) == 1, 90)
        time.sleep(10)
        listeners, fds = len(g.listeners()), gateway_fds(g)
        R.check("one_stream.open", listeners == 1 and fds > 0, f"{len(convs)} conversations from {len(sessions)} sessions: {shape()}")

        convs += [request(n, f"shared more {n}-{i}") for n in range(3) for i in range(4)]
        time.sleep(10)
        R.check("one_stream.grows", len(g.listeners()) == 1 and abs(gateway_fds(g) - fds) <= 3,
                f"{len(convs)} conversations: {shape()} (was {fds} with 6)")

        answered = time.time()
        got = 0
        for conv in (convs[0], convs[2], convs[4]):
            rc, d, raw = g.person("answer", "--item-id", conv[2], "--request-revision", "1", "--choice", "choice-1")
            got += rc == 0 and len(heard(conv, is_terminal(conv[2]))) == 1
        R.check("one_stream.answers", got == 3, f"answers that reached the session that sent the request={got} of 3")
        R.check("one_stream.calls", len(streams()) == 1 and not scoped(),
                f"all-sessions stream processes={len(streams())}, per-conversation listener processes={len(scoped())}")

        rc, text, raw = chat(convs[0], "chat-after-answer")
        got = heard(convs[0], is_chat(text))
        R.check("chat.in_window", rc == 0 and len(got) == 1 and g.model_saw(got[0]["event_id"]),
                f"Chat after an answer, inside the Server's window: rc={rc}, turns of the sending session carrying it={len(got)}")

        # The stream declares the senders its conversations were started under, and the Server marks delivered
        # only what they started. Another system sends on the same connection under its own sender, directly
        # through the Agent: the stream hears its Chat and leaves it waiting for that system's own reader.
        def delivered(item, text):
            entry = next((e for e in g.item(item)[1] if e.get("text") == text), {})
            return (entry.get("delivery") or {}).get("delivered") is True

        declares = lambda sender: bool(streams()) and all(sender in a.split(" --owner ")[1:] for a in streams())
        R.check("owners.declared", declares(SENDER), f"the stream's listen declares the sender of its conversations ({SENDER}): {declares(SENDER)}")
        other = f"{SENDER}-another-system"
        rc, out, err = g.cli("send", "--session", "new", "--sender-id", other, "--type", "request", "--title", "another system",
                             "--body", "pick", "--choice", "Yes", "--choice", "No", "--reply")
        theirs = next((j["item_id"] for j in json_lines(out) if j.get("item_id")), None)
        assert rc == 0 and theirs, f"direct send failed: {(out + err)[-300:]}"
        rc_o, text_o, raw = chat((None, None, theirs), "another-system")
        rc_m, text_m, raw = chat(convs[2], "owned")
        got = heard(convs[2], is_chat(text_m))
        g.wait(lambda: delivered(convs[2][2], text_m), 30)
        R.check("owners.own_delivered", rc_m == 0 and len(got) == 1 and delivered(convs[2][2], text_m),
                f"Chat on a conversation the gateway started: turns carrying it={len(got)}, marked delivered={delivered(convs[2][2], text_m)}")
        # Ours was sent after theirs, so the stream has read past theirs.
        R.check("owners.other_pending", rc_o == 0 and not delivered(theirs, text_o),
                f"Chat on another system's conversation on the same connection, read past by the stream: marked delivered={delivered(theirs, text_o)}")
        rc, out, err = g.cli("read", "--all-sessions", "--owner", other)
        mine = [r for r in json_lines(out) if r.get("owned") is True and (r.get("data") or {}).get("item_id") == theirs
                and (r.get("data") or {}).get("text") == text_o]
        R.check("owners.other_reads", rc == 0 and len(mine) == 1 and delivered(theirs, text_o),
                f"that system's own read: rc={rc}, its Chat served to it={len(mine)}, marked delivered={delivered(theirs, text_o)}")

        # A conversation started under a sender the stream has not declared: the stream starts again declaring it.
        added = f"{SENDER}-second-function"
        rc, d, raw = g.tb("harklight-send", "--session", "new", "--sender-id", added, "--type", "request", "--title", "shared new sender",
                          "--body", "pick", "--choices-json", CHOICES, "--reply")
        assert rc == 0 and d.get("outcome") == "committed", f"send under a new sender failed: {raw}"
        fresh = (g.key, d["handle"], d["messageId"])
        g.wait(lambda: declares(added), 90)
        rc, text, raw = chat(fresh, "new-sender")
        got = heard(fresh, is_chat(text))
        g.wait(lambda: delivered(fresh[2], text), 30)
        R.check("owners.new_sender", declares(added) and declares(SENDER) and len(streams()) == 1 and rc == 0 and len(got) == 1 and delivered(fresh[2], text),
                f"a conversation under a new sender ({added}): stream declares it={declares(added)}, stream processes={len(streams())}, "
                f"its Chat delivered={len(got)}, marked delivered={delivered(fresh[2], text)}")

        # A second account is a second connection, with a stream of its own.
        ok, d, raw = g.send("--type", "request", "--title", "shared second account", "--body", "pick", "--choices-json", CHOICES, "--reply",
                            "--account", "second")
        assert ok, f"send --account failed: {raw}"
        second = (g.key, d["handle"], d["messageId"])
        g.wait(lambda: len(streams()) == 2, 90)
        rc, text, raw = chat(second, "second-account")
        got = heard(second, is_chat(text))
        positions = g.db("SELECT account FROM harklight_account_feeds ORDER BY account")
        R.check("one_stream.accounts", rc == 0 and len(got) == 1 and len(streams()) == 2 and not scoped() and [p[0] for p in positions] == ["", "second"],
                f"two accounts: all-sessions stream processes={len(streams())}, per-conversation={len(scoped())}, "
                f"Chat on the second account delivered={len(got)}, saved positions for accounts={[p[0] for p in positions]}")

        # Chat sent while the gateway is down arrives once after its start.
        g.stop()
        rc, text, raw = chat(convs[7], "while-down")
        g.start()
        got = heard(convs[7], is_chat(text), 90)
        R.check("start.catch_up", rc == 0 and len(got) == 1 and len(g.listeners()) == 2 and not scoped(),
                f"Chat sent while the gateway was down: turns carrying it={len(got)}; {shape()}")

        # A position the Server cannot serve: what waits in two sessions' conversations is recovered in one read.
        # The Server refuses a position outside what it retains, ahead of it or aged out, the same way.
        g.stop()
        g.db("UPDATE harklight_account_feeds SET rev=999999999", write=True)
        rc1, text, raw = chat(convs[8], "while-expired")
        rc2, d, raw = g.person("answer", "--item-id", convs[13][2], "--request-revision", "1", "--choice", "choice-1")
        g.start()
        one = heard(convs[8], is_chat(text), 90)
        two = heard(convs[13], is_terminal(convs[13][2]), 90)
        g.wait(lambda: all(p[0] not in (None, 999999999) for p in g.db("SELECT rev FROM harklight_account_feeds")), 60)
        position = g.db("SELECT rev,recoveryToken FROM harklight_account_feeds ORDER BY account")
        recovered = len(position) == 2 and all(p[0] is not None and p[0] < 999999999 and p[1] is None for p in position)
        R.check("recovery.two_sessions", rc1 == 0 and rc2 == 0 and len(one) == 1 and len(two) == 1 and recovered and convs[8][0] != convs[13][0],
                f"after an unservable position: chat delivered={len(one)}, another session's answer delivered={len(two)}, position afterwards={position}")

        # Once the Server closes Chat on an answered message nothing more can arrive for it.
        time.sleep(max(answered + w.chat_window_s + 45 - time.time(), 0))
        rc, text, raw = chat(convs[0], "after-close")
        R.check("server.chat_closed", rc != 0, f"the Server refuses Chat after its window: rc={rc} {raw[:200]}")

        # The Server's close time reaches the gateway on each answer, and the gateway finishes a conversation by it:
        # the three answered first are past their window, the others have a request open or a window still running.
        given = g.db("SELECT count(*),count(json_extract(rawLine,'$.data.chat.closes_at_ms')) FROM harklight_wake_entries WHERE entryKind='terminal'")
        R.check("close.given", given[0][0] == 4 and given[0][1] == 4, f"answers captured={given[0][0]}, carrying the Server's Chat close time={given[0][1]}")
        closed = {c[1] for c in (convs[0], convs[2], convs[4])}
        finished = lambda: {r[0] for r in g.db("SELECT handle FROM harklight_wake_handles WHERE state='complete'")}
        g.wait(lambda: closed <= finished(), 60)
        # The answer given during the recovery step is later: its window may or may not have closed by now.
        done = finished()
        R.check("close.finished", closed <= done <= closed | {convs[13][1]},
                f"conversations past the Server's Chat window={len(closed)}, finished={len(done)}, "
                f"all of those={closed <= done}, none with a request open={done <= closed | {convs[13][1]}}")
        ids = [e["event_id"] for key, directory in sessions for e in g.events(key=key)]
        R.check("one_stream.end", len(g.listeners()) == 2 and not scoped() and len(ids) == len(set(ids)),
                f"{shape()}; events delivered={len(ids)}, distinct={len(set(ids))}")
    finally:
        g.stop()


# An upgraded Agent that cannot refresh its Harklight skill says so on stderr and carries on.
STDERR_NOTE = ("Could not refresh the Harklight skill at /compat/.claude/skills/harklight/SKILL.md after upgrading "
               "to harklight-agent 0.0.0: Permission denied (os error 13). Run `harklight-agent setup` to try again.")
STDERR_REQUIRED = ["stderr.send", "stderr.revise"]


def scenario_agent_stderr(w):
    """Tightbeam reads an Agent command's result from stdout alone: a note the Agent writes on stderr
    before its result does not change what Tightbeam decodes. The Agent under test runs behind a
    wrapper that writes the note an upgraded Agent writes when it cannot refresh its skill."""
    g = Gateway(w, "agent-stderr")
    R = g.R
    noisy = f"{g.d}/noisy-harklight-agent"
    with open(noisy, "w") as f:
        f.write(f"#!/bin/bash\necho '{STDERR_NOTE}' >&2\nexec '{w.agent}' \"$@\"\n")
    os.chmod(noisy, 0o755)
    g.use(noisy)
    g.start()
    try:
        g.setup_org()
        ok, d, raw = g.send("--type", "request", "--title", "stderr", "--body", "pick", "--choices-json", CHOICES, "--reply")
        item = d.get("messageId")
        message = (g.item(item)[0].get("message") or {}) if ok else {}
        R.check("stderr.send", ok and d.get("outcome") == "committed" and message.get("title") == "stderr",
                f"outcome={d.get('outcome')} server title={message.get('title')}" + ("" if ok else " " + raw))
        if not needs(R, ["stderr.revise"], "the message from stderr.send", item):
            return
        rc, d, raw = g.tb("harklight-revise", "--message", item, "--base-revision", "1", "--title", "stderr revised")
        title = (g.item(item)[0].get("message") or {}).get("title")
        R.check("stderr.revise", rc == 0 and title == "stderr revised",
                f"rc={rc} outcome={d.get('outcome')} server title={title}" + ("" if rc == 0 else " " + raw))
    finally:
        g.stop()


# ---------------------------------------------------------------- an agent's own harklight-agent
DIRECT_REQUIRED = ["direct.chat", "direct.answer", "direct.transport", "direct.upgrade", "direct.retry",
                   "direct.retired_before", "direct.retired_after", "direct.retired_lineage", "direct.retired_office",
                   "direct.retired_main", "direct.retired_main_child", "direct.service_restart", "direct.gateway_down", "direct.lost_send", "direct.no_listener",
                   "direct.tightbeam_send"]


def agent_version(w, binary):
    rc, out, err = w.run([binary, "--version"], env=w.base_env())
    return tuple(int(x) for x in re.findall(r"\d+", out)[:3])


class DirectAgent:
    """harklight-agent as a person installs it: its accounts and state in the home directory and its
    reply service running. Only the service manager's commands are stood in for, unless `service`
    is set: then setup installs and starts the reply service in the machine's real systemd user manager,
    or on macOS in launchd as a LaunchAgent of the user's desktop session."""

    def __init__(self, g, binary=None, name="home", service=False, discover_transport=False):
        self.g, self.name, self.systemd = g, name, service
        self.discover_transport = discover_transport
        # launchd loads LaunchAgents at login only from the user's own home, so on macOS the service runs
        # with the user's real home, as a person's setup does; the installed Agent stays in scratch.
        self.launchd = launchd = service and sys.platform == "darwin"
        self.home = pwd.getpwuid(os.getuid()).pw_dir if launchd else f"{g.d}/{name}"
        self.items, self.answers = [], []
        # How each conversation's events reach Tightbeam, decided by the Agent that started it.
        self.transports, self.devices = {}, {}
        self.bin_dir = f"{g.d}/{name}-bin" if launchd else f"{self.home}/bin"
        os.makedirs(self.bin_dir)
        for cmd, text in () if service else (("systemctl", "exit 0"), ("loginctl", "echo yes")):
            with open(f"{self.bin_dir}/{cmd}", "w") as f:
                f.write(f"#!/bin/sh\n{text}\n")
            os.chmod(f"{self.bin_dir}/{cmd}", 0o755)
        self.install(binary or g.w.agent)
        # systemctl --user reaches the user manager through these.
        manager = {k: os.environ[k] for k in ("XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS") if service and k in os.environ}
        self.env = g.w.base_env(HOME=self.home, TIGHTBEAM_BASE_DIR=g.base,
                                PATH=f"{self.bin_dir}:{g.w.tb_dir}/bin:/usr/bin:/bin", **manager)
        rc, out, err = g.w.run([g.w.TB, "gateway-version"], env=self.env, cwd=self.home)
        self.gateway_keyed = "wake-successor-v1" in ((parse(out) or {}).get("features") or [])
        data = f"{self.home}/Library/Application Support/Harklight/Agent" if launchd else f"{self.home}/.local/share/harklight-agent"
        self.data = data
        for account, directory in ((None, data), ("direct", f"{data}/accounts/direct")):
            enrolled = f"{g.d}/enrolled-{name}-{account or 'default'}"
            g.w.enroll(enrolled, f"compat {g.name} {name} {account or 'default'}")
            shutil.copytree(enrolled, f"{directory}/identity")
            shutil.copyfile(g.w.ca, f"{directory}/identity/invitation-ca.pem")
            server = f"{directory}/identity/server.json"
            saved = json.load(open(server)) if os.path.exists(server) else {"host": "localhost"}
            with open(server, "w") as f:
                json.dump(dict(saved, device_port=g.w.ports["proxy"]), f)
            for file in os.listdir(f"{directory}/identity"):
                if file.endswith(".json"):
                    found = re.search(r'"device_id"\s*:\s*"([^"]+)"', open(f"{directory}/identity/{file}").read())
                    if found:
                        self.devices[account or "default"] = found.group(1)
            rc, out, err = self.run(account, "setup")
            assert rc == 0, f"harklight-agent setup failed: {(out + err)[-600:]}"
        if not service:
            self.start()

    def install(self, binary):
        """Puts `binary` where the installed harklight-agent is, as an upgrade replaces it."""
        self.binary = os.path.realpath(binary)
        self.version = agent_version(self.g.w, self.binary)
        self.transport = None
        self.discovering = None
        tmp = f"{self.bin_dir}/harklight-agent.new"
        os.symlink(self.binary, tmp)
        os.replace(tmp, f"{self.bin_dir}/harklight-agent")

    def start(self):
        log = open(f"{self.g.w.logs}/{self.g.name}-{'' if self.name == 'home' else self.name + '-'}reply-service.log", "a")
        self.service = subprocess.Popen([f"{self.bin_dir}/harklight-agent", "service", "run"], env=self.env, cwd=self.home,
                                        stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)

    def stop(self):
        if self.systemd:
            self.run(None, "service", "uninstall")
            if self.launchd:
                # The accounts this run put in the user's real home.
                shutil.rmtree(self.data, ignore_errors=True)
            return
        self.service.terminate()
        self.service.wait(30)

    def upgrade(self, binary):
        self.stop()
        self.install(binary)
        self.start()

    def keyed(self):
        """Whether a conversation this Agent starts now is delivered by a keyed plain wake."""
        assert self.transport is not None, "delivery capability has not been observed"
        return self.transport == "keyed"

    def run(self, account, *args, key=None):
        env = dict(self.env, TIGHTBEAM_HARKLIGHT_SESSION=key) if key else self.env
        return self.g.w.run(["harklight-agent", *(["--account", account] if account else []), *args], env=env, cwd=self.home)

    def request(self, key, title, account="direct", session="new", body="pick"):
        """A request the session sends itself, without Tightbeam."""
        rc, out, err = self.run(account, "send", "--session", session, "--sender-id", SENDER, "--type", "request", "--title", title,
                                "--body", body, "--choice", "Proceed", "--choice", "Defer", key=key)
        d = parse(out) or next(iter(json_lines(out + err)), {})
        if d.get("item_id"):
            self.items.append((d["session_handle"], d["item_id"]))
            h = d["session_handle"]
            if not self.discover_transport:
                return rc, d
            if self.transport is None:
                # Calibrate once per installed binary on a live sender, before retirement or upgrade.
                # Only this first Chat may establish the expectation; every later event must match it.
                self.discovering = h
                try:
                    ev = direct_chat(self.g, "direct.transport", self, h, d["item_id"], key=key)
                    assert ev is not None, "no calibration Chat delivered"
                    self.transport = self.transports[h]
                    assert self.transport != "keyed" or self.gateway_keyed, "keyed wake without gateway support"
                finally:
                    self.discovering = None
            else:
                self.transports.setdefault(h, self.transport)
        return rc, d

    def told(self, event, verb, **values):
        """Runs the `verb` command the wake itself gave for this event, with its placeholders filled in."""
        prompt = next((json.dumps(x) for x in map(parse, open(self.g.w.model_log)) if x and event in json.dumps(x)), "")
        found = re.search(rf"`(harklight-agent [^`]*\b{verb} [^`]*)`", prompt)
        if not found:
            return None, f"the wake gives no {verb} command"
        argv = [values.get(word, word) for word in found.group(1).split(" ")]
        rc, out, err = self.g.w.run(argv, env=self.env, cwd=self.home)
        return rc, found.group(1) + ("" if rc == 0 else " " + (out + err)[-300:])

    def respond(self, ev, verb, value):
        """Answers a delivered event the way its delivery says to: a capture wake gives the command; a keyed wake
        carries the account, item and entry, and the Agent's Tightbeam skill gives the command."""
        if ev["transport"] == "capture":
            return self.told(ev["event_id"], verb, **({"<reply>": value} if verb == "reply" else {"applied|refused|received": value}))
        entry = ev["entry"]
        argv = ["harklight-agent", "--account", ev.get("account") or "default", verb, "--item-id", ev["item_id"],
                *(["--in-reply-to", entry.get("entry_id"), "--body", value] if verb == "reply" else ["--status", value])]
        rc, out, err = self.g.w.run(argv, env=self.env, cwd=self.home)
        return rc, " ".join(argv[1:6]) + ("" if rc == 0 else " " + (out + err)[-300:])


def direct_events(g, handle=None, key=None):
    """The turns of `key` (default: the main scratch session) that carried a direct conversation's events, read
    from either delivery's prompt into one shape: the capture prompt's delivered line, or the keyed wake's
    `Harklight update` JSON (its `event` is the Agent's event name, its `update` the Server's change)."""
    env = g.w.base_env(TIGHTBEAM_BASE_DIR=g.base)
    p = subprocess.run([g.w.TB, "transcript", "--session", key or g.key, "--limit", "500", "--format", "text", "--as-user", "compat"],
                       env=env, cwd=g.w.work, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60)
    out = []
    for line in p.stdout.splitlines():
        e = parse(line.strip()) if line.strip().startswith("{") else None
        if not isinstance(e, dict) or (handle and e.get("session_handle") != handle):
            continue
        if "event_id" in e:
            out.append(dict(e, transport="capture"))
        elif "event" in e and isinstance(e.get("update"), dict):
            update = e["update"]
            data = update.get("data") or {}
            answered = update.get("kind") != "entry" and (data.get("terminal") or {}).get("state") == "answered"
            out.append({"event_id": e["event"], "session_handle": e.get("session_handle"), "item_id": data.get("item_id"),
                        "entry": dict(data, kind="terminal") if answered else data, "account": e.get("account"),
                        "transport": "keyed"})
    return out


def direct_wait(g, handle, pred, seconds, key=None):
    found = lambda: [e for e in direct_events(g, handle, key) if pred(e)]
    if not g.wait(found, seconds):
        return []
    time.sleep(3)
    return found()


def keyed_wakes(g, handle):
    """(key, recipient, wake id, prompt, key as sent) of each keyed plain wake the gateway accepted for this conversation."""
    return [(json.loads(k), s, wid, prompt, k) for k, wid, s, prompt in g.db(
        "SELECT i.idempotencyKey, w.wakeId, w.sessionKey, w.prompt FROM wire_idempotency i JOIN wakes w ON w.wakeId=i.sessionKey "
        "WHERE i.operation='wake' AND i.idempotencyKey LIKE '[%' AND w.prompt LIKE ?", (f"%{handle}%",))]


def event_wakes(g, ev):
    """Every wake the gateway made for this event, to any session: (recipient, wake id) from the wakes whose prompt
    carries the conversation and the event, and from the capture delivery records."""
    h, e = ev["session_handle"], ev["event_id"]
    # A notice batch (w_nb_*) carries its source wakes' text to the same session; it is not another delivery.
    rows = g.db("SELECT sessionKey, wakeId FROM wakes WHERE prompt LIKE ? AND prompt LIKE ? AND wakeId NOT LIKE 'w\\_nb\\_%' ESCAPE '\\'",
                (f"%{h}%", f'%"{e}"%'))
    rows += g.db("SELECT w.sessionKey, w.wakeId FROM harklight_wake_deliveries d JOIN wakes w ON w.wakeId=d.wakeId "
                 "WHERE d.handle=? AND d.eventId=?", (h, e))
    return sorted(set(rows))


def one_wake(g, ev, recipient):
    wakes = event_wakes(g, ev)
    return len({wid for _, wid in wakes}) == 1 and {s for s, _ in wakes} == {recipient}, wakes


def direct_recheck(g):
    """At the end, each delivered event still has exactly one wake, to the session it was meant for: no late or
    second delivery to it or to any other session."""
    time.sleep(15)
    by_op = {}
    for op, ev, recipient in g.direct_delivered:
        ok, wakes = one_wake(g, ev, recipient)
        by_op.setdefault(op, []).append((ok, ev["event_id"], len(wakes), sorted({s == recipient for s, _ in wakes})))
    for op, results in by_op.items():
        bad = [r[1:] for r in results if not r[0]]
        g.R.check(op, not bad, f"at the end, events with exactly one wake to the intended session: {len(results) - len(bad)}/{len(results)}"
                               + (f"; not: {bad}" if bad else ""))


def delivered_as(g, op, direct, ev, recipient, case_op=None):
    """The gateway's own records say how this event arrived, and it is how the Agent that started the
    conversation delivers: a keyed plain wake keyed [device id, event] to the sender, or a capture. Either way the
    event has exactly one wake, to the intended session, and nothing went to any other session."""
    if not hasattr(g, "direct_delivered"):
        g.direct_delivered = []
    g.direct_delivered.append((case_op or op, ev, recipient))
    single, wakes = one_wake(g, ev, recipient)
    g.R.check(case_op or op, single, f"event {ev['event_id']}: wakes for it, by recipient={[(s == recipient, w) for s, w in wakes]}")
    h = ev["session_handle"]
    if h == direct.discovering and h not in direct.transports:
        direct.transports[h] = ev["transport"]
    expected = direct.transports[h]
    keyed = keyed_wakes(g, h)
    captured = [e for (e,) in g.db("SELECT eventId FROM harklight_wake_entries WHERE handle=?", (h,))]
    direct_row = bool(g.db("SELECT 1 FROM harklight_direct_conversations WHERE handle=?", (h,)))
    mine = [(k, s) for k, s, _, _, _ in keyed if k[1:] == [ev["event_id"]]]
    if expected == "keyed":
        ok = (ev["transport"] == "keyed" and len(mine) == 1 and mine[0][0][0] in direct.devices.values()
              and mine[0][1] == recipient and not captured and not direct_row)
    else:
        ok = ev["transport"] == "capture" and ev["event_id"] in captured and direct_row and not keyed
    return g.R.check(op, ok, f"Agent {'.'.join(map(str, direct.version))} conversation started {expected}: event {ev['event_id']} arrived "
                             f"{ev['transport']}, keyed wakes for it={[(k, s == recipient) for k, s in mine]}, "
                             f"keyed wakes in the conversation={len(keyed)}, captured events={len(captured)}, capture record={direct_row}")


def direct_chat(g, op, direct, handle, item, key=None, send=None, seconds=90, transport_op="direct.transport"):
    """The person chats on a direct message; the session holding `key` is woken once, by the delivery the
    conversation started on, and its reply, sent as that delivery says, reaches the person."""
    R, text = g.R, f"direct-chat-{uuid.uuid4().hex[:8]}"
    rc, d, raw = g.person("person-reply", "--item-id", item, "--text", text)
    if send:
        send()
    got = direct_wait(g, handle, is_chat(text), seconds, key=key)
    if not R.check(op, rc == 0 and len(got) == 1 and g.model_saw(got[0]["event_id"]),
                   f"person chat: rc={rc}, turns carrying it={len(got)}" + ("" if rc == 0 else " " + raw)):
        return None
    delivered_as(g, transport_op, direct, got[0], key or g.key, case_op=op)
    handed = g.wait(lambda: [e for e in g.item(item)[1] if e.get("text") == text and (e.get("delivery") or {}).get("outcome") == "handed"], 30)
    R.check(op, bool(handed), f"the person sees the chat handed={bool(handed)}")
    body = f"direct-reply-{uuid.uuid4().hex[:8]}"
    rc, how = direct.respond(got[0], "reply", body)
    seen = any(e.get("text") == body and e.get("author") == "origin" for e in g.item(item)[1])
    R.check(op, rc == 0 and seen, f"reply rc={rc} person sees it={seen}: {how}")
    return got[0]


def direct_answer(g, op, direct, h, item, transport_op="direct.transport"):
    """The person answers a direct request; the sender is woken once, by the conversation's delivery, sees the
    answer handed, and its result reaches the person."""
    R = g.R
    direct.answers.append(item)
    rc, _, raw = g.person("answer", "--item-id", item, "--request-revision", "1", "--choice", "choice-1")
    got = direct_wait(g, h, is_terminal(item), 90)
    if not R.check(op, rc == 0 and len(got) == 1 and g.model_saw(got[0]["event_id"]),
                   f"person answer: rc={rc}, turns carrying it={len(got)}" + ("" if rc == 0 else " " + raw)):
        return

    delivered_as(g, transport_op, direct, got[0], g.key, case_op=op)

    def outcome():
        message = (parse(direct.run("direct", "message-get", "--item-id", item)[1]) or {}).get("message") or {}
        return ((message.get("terminal") or {}).get("delivery") or {}).get("outcome")
    handed = g.wait(lambda: outcome() == "handed", 30)
    R.check(op, handed, f"the Server shows the answer handed={handed}")
    rc, how = direct.respond(got[0], "result", "applied")
    status = (g.item(item)[0].get("result") or {}).get("status")
    R.check(op, rc == 0 and status == "applied", f"result rc={rc} the person sees={status}: {how}")


def direct_child(g, name):
    """A session whose parent is the gateway's main scratch session."""
    rc, d, raw = g.tb("spawn", "--display", f"compat {name}", "--name", f"compat-{name}", "--harness", "pi", "--model", "fake/echo")
    assert rc == 0, "could not create a child session: " + raw
    return d["sessionKey"]


def direct_session(g, name, parent_dir=None, role=True):
    """A session spawned by the session working in `parent_dir` (default: the main scratch session), holding the
    office compat-<name> when `role`, and its work directory once it has run."""
    before = g.workdirs()
    rc, d, raw = g.tb("spawn", "--display", f"compat {name}", *(["--name", f"compat-{name}"] if role else []),
                      "--harness", "pi", "--model", "fake/echo", session_dir=parent_dir)
    assert rc == 0, "could not create a session: " + raw
    key = d["sessionKey"]
    g.admin("wake", "--session", key, "--prompt", "start")
    new = g.wait(lambda: g.workdirs() - before, 180)
    assert new, f"session {name} never ran"
    return key, new.pop()


def direct_post(g, path, body, token=None):
    import urllib.request
    req = urllib.request.Request(f"http://127.0.0.1:{g.w.ports['gateway']}{path}", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json", **({"Authorization": f"Bearer {token}"} if token else {})})
    with urllib.request.urlopen(req, timeout=60) as response:
        return json.loads(response.read())


def direct_main(g, token):
    """The owner's Main, made as `tightbeam setup` makes it: its device's setup call seeds Main on the gateway's
    default route (this scenario's gateway defaults to the fake model, once its provider is onboarded)."""
    return direct_post(g, "/api/setup/main-session", {}, token)["sessionKey"]


def direct_workdir(g, key):
    """The work directory of an existing session (its key's digest under the base's work/), once it has run."""
    import hashlib
    path = f"{g.base}/work/{hashlib.sha256(key.encode()).hexdigest()[:12]}"
    if path not in g.workdirs():
        g.admin("wake", "--session", key, "--prompt", "start")
    assert g.wait(lambda: path in g.workdirs(), 180), f"session {key} has no work directory"
    return path


def scenario_direct(w):
    """Sessions send with their own harklight-agent and Tightbeam never sees the send. The Agent's reply service
    delivers each answer and Chat, by a keyed plain wake or by `tightbeam
    harklight-capture`, as observed once for each installed binary, and the session is woken."""
    assert w.baseline, "direct-sends needs --baseline-agent-binary: the other Agent of the support window"
    # Unstamped target builds can report the same version as the published baseline.
    # Preserve baseline -> target on ties; a set would randomly turn that upgrade into a downgrade.
    binaries = dict.fromkeys((os.path.realpath(w.baseline), os.path.realpath(w.agent)))
    older, newer = sorted(binaries, key=lambda b: agent_version(w, b))
    for i, (name, flags) in enumerate((("direct-listeners", []), ("direct-shared-feed", ["TIGHTBEAM_HARKLIGHT_SHARED_FEED=true"]))):
        g = Gateway(w, name, flags + ["TIGHTBEAM_DEFAULT_HARNESS=pi", "TIGHTBEAM_DEFAULT_MODEL=fake/echo"])
        g.start()
        agents = []
        try:
            # The installation's first device is the owner's, as `tightbeam setup` enrolls it.
            token = step(g.R, "direct.retired_main", lambda: direct_post(
                g, "/api/setup/device", {"deviceId": str(uuid.uuid4()), "claimedName": "compat"})["token"])
            g.setup_org()
            main = token and step(g.R, "direct.retired_main", lambda: direct_main(g, token))
            direct = DirectAgent(g, discover_transport=True)
            agents.append(direct)
            direct_cases(g, direct)
            upgraded = DirectAgent(g, older, "upgraded", discover_transport=True)
            agents.append(upgraded)
            # The retirement cases run on the older Agent's delivery in the first gateway and the newer's in the second.
            direct_upgrade(g, upgraded, newer, main, retire_after=i == 1)
            direct_recheck(g)
        finally:
            for agent in agents:
                agent.stop()
            g.stop()


def direct_upgrade(g, up, newer, main, retire_after):
    """A conversation started on the older Agent keeps its delivery after the Agent is upgraded in place, and a
    conversation started on the newer Agent uses the newer's; a keyed wake sent again makes no second turn."""
    R = g.R
    rc, d = up.request(g.key, "direct before upgrade")
    h, item = d.get("session_handle"), d.get("item_id")
    if not needs(R, ["direct.upgrade"], "the request on the older Agent", item):
        return
    step(R, "direct.upgrade", lambda: direct_chat(g, "direct.upgrade", up, h, item, transport_op="direct.upgrade"))
    if not retire_after:
        direct_retirements(g, up, main)
    up.upgrade(newer)
    step(R, "direct.upgrade", lambda: direct_chat(g, "direct.upgrade", up, h, item, transport_op="direct.upgrade"))
    step(R, "direct.upgrade", lambda: direct_answer(g, "direct.upgrade", up, h, item, transport_op="direct.upgrade"))
    rc, d = up.request(g.key, "direct after upgrade")
    h2, item2 = d.get("session_handle"), d.get("item_id")
    if needs(R, ["direct.upgrade", "direct.retry"], "the request on the newer Agent", item2):
        ev = step(R, "direct.upgrade", lambda: direct_chat(g, "direct.upgrade", up, h2, item2, transport_op="direct.upgrade"))
        step(R, "direct.retry", lambda: direct_retry(g, up, h2, ev))
    if retire_after:
        direct_retirements(g, up, main)


def direct_retry(g, up, h, ev):
    """The Agent's keyed wake for an event, sent again with the same key, returns the first wake and makes no turn."""
    R = g.R
    if not needs(R, ["direct.retry"], "a delivered Chat on the newer Agent", ev):
        return
    if up.transports[h] != "keyed":
        R.skip("direct.retry", f"not attempted: Agent {'.'.join(map(str, up.version))} does not deliver by keyed wake")
        return
    wakes = [w for w in keyed_wakes(g, h) if w[0][1:] == [ev["event_id"]]]
    if not R.check("direct.retry", len(wakes) == 1, f"keyed wakes for {ev['event_id']}={len(wakes)}"):
        return
    _, recipient, wake, prompt, key = wakes[0]
    rc, out, err = g.w.run([g.w.TB, "wake", "--session", recipient, "--prompt-stdin", "--key", key,
                            "--as-process", "harklight-agent"], env=up.env, cwd=up.home, input=prompt)
    again = (parse(out) or {}).get("wakeId")
    time.sleep(15)
    turns = [e for e in direct_events(g, h) if e["event_id"] == ev["event_id"]]
    R.check("direct.retry", rc == 0 and again == wake and len(turns) == 1,
            f"the same keyed wake again: rc={rc} wake={again == wake}, turns carrying the event={len(turns)}" + ("" if rc == 0 else " " + err[-300:]))


def direct_retirements(g, direct, main):
    """A Chat on a conversation whose sender has retired wakes the session Tightbeam's routing names. For a capture:
    the sender's office's new holder, then its nearest living ancestor, then its owner's Main. For a keyed plain wake:
    its nearest living ancestor, then its owner's Main."""
    R = g.R
    transport = "keyed" if direct.keyed() else "capture"

    def state(key):
        return next(iter(g.db("SELECT state FROM sessions WHERE sessionKey=?", (key,))), ("?",))[0]

    def lineage():
        # grandparent -> parent -> sender; retiring the parent retires the sender below it too.
        grand, grand_dir = direct_session(g, "grandparent")
        parent, parent_dir = direct_session(g, "parent", grand_dir)
        sender, _ = direct_session(g, "sender", parent_dir, role=False)
        rc, d = direct.request(sender, f"direct sender and parent retired ({transport})")
        rc, out, err = g.admin("retire", "--session", parent)
        retired = (state(parent), state(sender))
        if R.check("direct.retired_lineage", rc == 0 and retired == ("retired", "retired"), f"retire parent rc={rc} parent, sender={retired}"):
            direct_chat(g, "direct.retired_lineage", direct, d.get("session_handle"), d.get("item_id"), key=grand)

    def office():
        # The sender holds an office, so retiring its parent is refused and left unfinished until the office has
        # another holder; the office passes to an heir and the parent's retirement then retires the sender too.
        parent, parent_dir = direct_session(g, "office-parent")
        sender, _ = direct_session(g, "office-holder", parent_dir)
        heir, _ = direct_session(g, "office-heir")
        rc, d = direct.request(sender, f"direct office holder retired ({transport})")
        refused = g.admin("retire", "--session", parent)
        steps = [g.admin("role-bind", "--role", "compat-office-holder", "--session", heir),
                 g.admin("retire", "--session", parent)]
        rcs = [rc for rc, _, _ in steps]
        retired = (state(parent), state(sender))
        held = "open_descendants" in refused[1] + refused[2]
        if R.check("direct.retired_office", held and rcs == [0, 0] and retired == ("retired", "retired"),
                   f"retire parent refused for the office holder={held}, rebind the office and retire the parent: rc={rcs} "
                   f"parent, sender={retired}" + "".join(" " + err[-200:] for rc, _, err in steps if rc)):
            # A capture goes to the office's new holder (harklight_wakes.ex). A keyed plain wake to a retired session
            # goes, as every direct notice does, to its nearest living ancestor, else its owner's Main (org.ex): here the
            # main scratch session, as the sender's parent has retired.
            direct_chat(g, "direct.retired_office", direct, d.get("session_handle"), d.get("item_id"),
                        key=g.key if transport == "keyed" else heir)

    def main_child():
        # A product owner, as an executive or product owner is: a child of Main holding its office. Nothing else
        # holds the office, so lineage routes it to Main.
        main_dir = direct_workdir(g, main)
        owner, _ = direct_session(g, "product-owner", main_dir)
        parent = g.db("SELECT spawnedBy FROM sessions WHERE sessionKey=?", (owner,))
        rc, d = direct.request(owner, f"direct product owner retired ({transport})")
        rc, out, err = g.admin("retire", "--session", owner)
        if R.check("direct.retired_main_child", rc == 0 and state(owner) == "retired" and parent == [(main,)],
                   f"retire rc={rc}, product owner's parent is Main={parent == [(main,)]}" + ("" if rc == 0 else " " + err[-300:])):
            direct_chat(g, "direct.retired_main_child", direct, d.get("session_handle"), d.get("item_id"), key=main)

    def owner_main():
        # A session no other session spawned has no living ancestor.
        sender, _ = g.spawn("compat orphan", "compat-orphan")
        parent = g.db("SELECT spawnedBy FROM sessions WHERE sessionKey=?", (sender,))
        rc, d = direct.request(sender, f"direct sender with no living ancestor retired ({transport})")
        rc, out, err = g.admin("retire", "--session", sender)
        if R.check(
                "direct.retired_main", rc == 0 and state(sender) == "retired" and parent == [(None,)] and state(main) == "active",
                   f"retire rc={rc}, sender's parent={parent}, owner's Main {main}={state(main)}"):
            direct_chat(g, "direct.retired_main", direct, d.get("session_handle"), d.get("item_id"), key=main)

    if not needs(R, ["direct.retired_main", "direct.retired_main_child"], "the owner's Main", main):
        main = None
    for op, case in (("direct.retired_lineage", lineage), ("direct.retired_office", office), ("direct.retired_main", owner_main),
                     ("direct.retired_main_child", main_child)):
        if main is None and op in ("direct.retired_main", "direct.retired_main_child"):
            continue
        step(R, op, case)


def direct_cases(g, direct):
    R, w = g.R, g.w

    # Open for the whole run, so that the shared stream is up and carries the direct conversations too.
    through = {}

    def tightbeam_open():
        ok, d, raw = g.send("--type", "request", "--title", "through Tightbeam", "--choices-json", CHOICES)
        through.update(h=d.get("handle"), item=d.get("messageId"))
        chat_roundtrip(g, through["h"], through["item"], "direct.tightbeam_send")

    def chat():
        for account in (None, "direct"):
            rc, d = direct.request(g.key, f"direct chat {account}", account)
            direct_chat(g, "direct.chat", direct, d.get("session_handle"), d.get("item_id"))
        h = d.get("session_handle")
        if direct.transports.get(h) == "keyed":
            # A keyed conversation is the session's own; it reads it back with the Agent, not Tightbeam. The reply service
            # already moved the saved position past the chat, so read a fresh baseline and leave that position alone.
            rc, out, err = direct.run("direct", "read", "--session", h, "--snapshot", key=g.key)
            R.check("direct.chat", rc == 0 and "direct-chat-" in out, f"harklight-agent read --snapshot of the chat rc={rc}"
                    + ("" if rc == 0 and "direct-chat-" in out else " " + (out + err)[-300:]))
        else:
            rc, out, raw = g.tb("harklight-read", "--handle", h)
            R.check("direct.chat", rc == 0 and "direct-chat-" in out.get("output", ""), f"harklight-read of the chat rc={rc}" + ("" if rc == 0 else " " + raw))
        rc, d = direct.request(g.key, "direct second message", session=h)
        R.check("direct.chat", d.get("session_handle") == h, f"a second message in the conversation rc={rc}")
        direct_chat(g, "direct.chat", direct, h, d.get("item_id"))

    def answer():
        rc, d = direct.request(g.key, "direct answer")
        direct_answer(g, "direct.answer", direct, d.get("session_handle"), d.get("item_id"))
        rc, d = direct.request(g.key, "direct answer after chat")
        h, item = d.get("session_handle"), d.get("item_id")
        direct_chat(g, "direct.answer", direct, h, item)
        direct_answer(g, "direct.answer", direct, h, item)

    def retired_before():
        child = direct_child(g, "early-retiree")
        rc, d = direct.request(child, "direct retired before")
        rc, out, err = g.admin("retire", "--session", child)
        R.check("direct.retired_before", rc == 0, f"retire rc={rc}" + ("" if rc == 0 else " " + err[-300:]))
        direct_chat(g, "direct.retired_before", direct, d.get("session_handle"), d.get("item_id"))

    def retired_after():
        child = direct_child(g, "late-retiree")
        rc, d = direct.request(child, "direct retired after")
        h, item = d.get("session_handle"), d.get("item_id")
        direct_chat(g, "direct.retired_after", direct, h, item, key=child)
        rc, out, err = g.admin("retire", "--session", child)
        R.check("direct.retired_after", rc == 0, f"retire rc={rc}" + ("" if rc == 0 else " " + err[-300:]))
        direct_chat(g, "direct.retired_after", direct, h, item)

    def gateway_down():
        rc, d = direct.request(g.key, "direct gateway down")
        if not needs(R, ["direct.gateway_down"], "the message to chat on", d.get("item_id")):
            return
        g.stop()

        def back():
            time.sleep(10)  # the reply service tries while the gateway is away
            g.start()
        direct_chat(g, "direct.gateway_down", direct, d.get("session_handle"), d.get("item_id"), send=back, seconds=180)

    def service_restart():
        # The reply service restarts (as at a reboot or an Agent upgrade); with nothing else done, an existing
        # conversation's Chat and a new message's Chat still reach the session.
        rc, d = direct.request(g.key, "direct before service restart")
        h, item = d.get("session_handle"), d.get("item_id")
        if not needs(R, ["direct.service_restart"], "the message to chat on", item):
            return
        direct.stop()
        direct.start()
        direct_chat(g, "direct.service_restart", direct, h, item)
        rc, d = direct.request(g.key, "direct after service restart")
        direct_chat(g, "direct.service_restart", direct, d.get("session_handle"), d.get("item_id"))

    def lost_send():
        with w.proxy:
            first, d = direct.request(g.key, "direct lost send", body=BIG)
        rc, out, err = direct.run("direct", "retry", "--op-id", d.get("op_id"))
        settled = parse(out) or {}
        h, item = settled.get("session_handle"), settled.get("item_id")
        if R.check("direct.lost_send", first == 7 and rc == 0 and item, f"send with lost response rc={first}, retry rc={rc} kind={settled.get('kind')}"):
            direct.items.append((h, item))
            direct.transports.setdefault(h, "keyed" if direct.keyed() else "capture")
            direct_chat(g, "direct.lost_send", direct, h, item)

    def no_listener():
        # Every direct conversation, after the retirements and the gateway start above. The shared stream
        # reads the message of an entry it does not know, to learn its conversation; that read is not counted.
        touched = [args for h, item in direct.items for _, args in g.calls(rf"{re.escape(h)}|--item-id {re.escape(item)}( |$)")
                   if not args.startswith("message-get ")]
        R.check("direct.no_listener", direct.items and not touched,
                f"Tightbeam's own Agent acted on {len(direct.items)} direct messages {len(touched)} times: {touched[:3]}")
        events = direct_events(g)
        ids = [e["event_id"] for e in events]
        R.check("direct.no_listener", len(ids) == len(set(ids)), f"events={len(ids)} distinct={len(set(ids))}")
        # counted again here, when anything the shared stream brought late has arrived
        turns = {item: sum(is_terminal(item)(e) for e in events) for item in direct.answers}
        R.check("direct.answer", turns and set(turns.values()) == {1}, f"turns carrying each answer={turns}")

    def tightbeam_answer():
        terminal_roundtrip(g, through.get("h"), through.get("item"), "applied", ["--choice", "choice-1"], "direct.tightbeam_send")

    for op, case in (("direct.tightbeam_send", tightbeam_open), ("direct.chat", chat), ("direct.answer", answer), ("direct.retired_before", retired_before),
                     ("direct.retired_after", retired_after), ("direct.gateway_down", gateway_down), ("direct.service_restart", service_restart),
                     ("direct.lost_send", lost_send), ("direct.no_listener", no_listener), ("direct.tightbeam_send", tightbeam_answer)):
        step(R, op, case)


# ---------------------------------------------------------------- the reply service under real systemd
DIRECT_SERVICE_REQUIRED = ["direct_service.setup", "direct_service.answer", "direct_service.restart"]
REPLY_UNIT = "harklight-agent-replies.service"
REPLY_AGENT = "net.harklight.agent-replies"
# How long the macOS run waits for the person to log the user in at the desktop again.
LOGIN_AGAIN_S = 1800


def scenario_direct_service(w):
    """The Agent's reply service as setup installs it beside Tightbeam, in the machine's real systemd
    user manager. Run it only on a disposable Linux machine with an SSH server, from a login session
    (not from a user service): it installs a user unit, restarts the user manager and logs in again
    over SSH to this machine with a throwaway key.

    On macOS the service is a LaunchAgent in the user's desktop session. Run it over SSH as a disposable
    user who is logged in at the Mac's desktop: it installs the LaunchAgent in that user's home, logs the
    desktop session out, and waits for a person to log the user in at the desktop again."""
    g = Gateway(w, "direct-service", ["TIGHTBEAM_DEFAULT_HARNESS=pi", "TIGHTBEAM_DEFAULT_MODEL=fake/echo"])
    g.start()
    direct = None
    try:
        g.setup_org()
        direct = DirectAgent(g, service=True)
        direct_service_cases(g, direct)
    finally:
        if direct:
            direct.stop()
        g.stop()


def direct_service_cases(g, direct):
    R, answered = g.R, []

    def sh(*argv):
        return g.w.run(list(argv), env=direct.env, cwd=direct.home)

    launchd = sys.platform == "darwin"
    desktop = f"gui/{os.getuid()}"
    job = f"{desktop}/{REPLY_AGENT}"

    def logged_in():
        """Whether the user has a desktop login session: launchd's gui domain for the user."""
        return subprocess.run(["launchctl", "print", desktop], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0

    def alive(pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            pass
        return True

    def manager():
        out = sh("systemctl", "show", f"user@{os.getuid()}.service", "--property=MainPID", "--value")[1].strip()
        return int(out or 0)

    def service_pid():
        if launchd:
            rc, out, _ = sh("launchctl", "print", job)
            found = re.search(r"^\s*pid = (\d+)$", out, re.M)
            return int(found.group(1)) if rc == 0 and found else 0
        rc, out, _ = sh("systemctl", "--user", "show", REPLY_UNIT, "--property=MainPID", "--value")
        return int(out.strip() or 0) if rc == 0 else 0

    def setup_launchd():
        # DirectAgent ran setup for both accounts with no input and required it to succeed.
        plist = f"{direct.home}/Library/LaunchAgents/{REPLY_AGENT}.plist"
        loaded = sh("launchctl", "print", job)[0] == 0
        R.check("direct_service.setup", os.path.isfile(plist) and loaded,
                f"setup installed the LaunchAgent plist={os.path.isfile(plist)} loaded in the desktop session={loaded}")
        pid = service_pid()
        parent = int(sh("ps", "-o", "ppid=", "-p", str(pid))[1].strip() or 0) if pid else 0
        R.check("direct_service.setup", pid != 0 and parent == 1,
                f"the reply service runs under launchd, apart from any shell: pid={pid} parent pid={parent}")

    def setup():
        if launchd:
            return setup_launchd()
        # DirectAgent ran setup for both accounts with no input and required it to succeed.
        unit = f"{direct.home}/.config/systemd/user/{REPLY_UNIT}"
        enabled = sh("systemctl", "--user", "is-enabled", REPLY_UNIT)[1].strip()
        R.check("direct_service.setup", os.path.isfile(unit) and enabled == "enabled",
                f"setup installed the systemd user unit={os.path.isfile(unit)} enabled={enabled}")
        pid = service_pid()
        cgroup = open(f"/proc/{pid}/cgroup").read() if pid else ""
        R.check("direct_service.setup", f"/user@{os.getuid()}.service/" in cgroup and os.getsid(pid) != os.getsid(0),
                f"the reply service runs under the user manager, apart from any shell: pid={pid} cgroup={cgroup.strip()}")

    def answer(op, label):
        """A message the session sends with its own harklight-agent; the person answers, and the session
        is woken exactly once."""
        rc, d = direct.request(g.key, f"direct service {label}")
        h, item = d.get("session_handle"), d.get("item_id")
        if not needs(R, [op], "the message to answer", item):
            return
        prc, _, raw = g.person("answer", "--item-id", item, "--request-revision", "1", "--choice", "choice-1")
        got = direct_wait(g, h, is_terminal(item), 90)
        answered.append((h, item))
        R.check(op, prc == 0 and len(got) == 1 and g.model_saw(got[0]["event_id"]),
                f"person answer {label}: rc={prc}, turns carrying it={len(got)}" + ("" if prc == 0 else " " + raw))

    def log_in_again():
        """A new login session for this user: SSH to this machine with a throwaway key."""
        import pwd
        home = pwd.getpwuid(os.getuid()).pw_dir
        key = f"{g.d}/login-key"
        g.w.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key])
        public = open(key + ".pub").read()
        os.makedirs(f"{home}/.ssh", mode=0o700, exist_ok=True)
        authorized = f"{home}/.ssh/authorized_keys"
        with open(authorized, "a") as f:
            f.write(public)
        os.chmod(authorized, 0o600)
        try:
            return g.w.run(["ssh", "-i", key, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
                            "-o", "UserKnownHostsFile=/dev/null", "localhost", "true"], env=dict(direct.env, HOME=home))[0]
        finally:
            kept = [line for line in open(authorized) if line != public]
            with open(authorized, "w") as f:
                f.writelines(kept)

    def restart_user_manager():
        # Restart the user session: the user manager exits, and a new login starts it again.
        before, pid = manager(), service_pid()
        sh("systemctl", "--user", "exit")
        stopped = g.wait(lambda: manager() != before and not os.path.exists(f"/proc/{pid}"), 60)
        rc = log_in_again()
        back = g.wait(lambda: manager() not in (0, before) and service_pid() not in (0, pid), 90)
        return R.check("direct_service.restart", stopped and rc == 0 and back,
                       f"user manager stopped={bool(stopped)} login again rc={rc} service back={bool(back)}")

    def log_out_and_in():
        # Log the user's desktop session out, then a person logs the user in at the Mac again, and launchd
        # starts the LaunchAgent from the plist as part of that login.
        pid = service_pid()
        rc = sh("launchctl", "bootout", desktop)[0]
        stopped = g.wait(lambda: not logged_in() and not alive(pid), 120)
        if stopped:
            print(f"COMPAT WAITING log this user in at the Mac's desktop again (up to {LOGIN_AGAIN_S // 60} minutes)", flush=True)
        back = stopped and g.wait(lambda: logged_in() and service_pid() not in (0, pid), LOGIN_AGAIN_S, every=5)
        return R.check("direct_service.restart", stopped and back,
                       f"desktop session logged out={bool(stopped)} (bootout rc={rc}) logged in again with the service back={bool(back)}")

    def restart():
        if not (log_out_and_in() if launchd else restart_user_manager()):
            return
        answer("direct_service.restart", "after the restart")
        turns = {item: sum(is_terminal(item)(e) for e in direct_events(g, h)) for h, item in answered}
        R.check("direct_service.restart", turns and set(turns.values()) == {1}, f"turns carrying each answer={turns}")

    for op, case in (("direct_service.setup", setup), ("direct_service.answer", lambda: answer("direct_service.answer", "before the restart")),
                     ("direct_service.restart", restart)):
        step(R, op, case)


class OwnerBrowser:
    """Use the fixture's verified HTTPS origin and an in-memory owner cookie."""

    def __init__(self, w, person=None):
        import ssl
        srv = w.stack_server()
        self.host, self.port = srv["name"], srv["ports"]["dashboard"]
        self.origin = f"https://{self.host}:{self.port}"
        self.context = ssl.create_default_context(cafile=srv["ca_file"])
        # The published fixture CA has the legacy X.509 profile without
        # AKI. Keep CA/hostname verification, matching the fixture tools,
        # without Python 3.13+'s additional strict-profile requirement.
        self.context.verify_flags &= ~ssl.VERIFY_X509_STRICT
        self.cookie = None
        owner = srv["people"][person] if person else next(iter(srv["people"].values()))
        # Invoke the released owner CLI privately. The generic stack
        # wrapper logs stdout, including its one-time code, to fixture.log.
        rc, out, _ = w.run([
            f"{srv['package_dir']}/bin/harklight", "owner", "sign-in-code",
            "--connect", srv["connect"], "--name", srv["name"],
            "--port", str(srv["ports"]["owner"]), "--ca", srv["ca_file"],
            "--cert", owner["owner_cert"], "--key", owner["owner_key"],
            "--person", owner["person_id"]], env=w.base_env(), private=True)
        code = re.search(r"One-time code: (\S+)", out) if rc == 0 else None
        assert code, "released owner CLI did not issue a browser sign-in code"
        status, _ = self.exchange("/sign-in/code", {"code": code.group(1)})
        assert status in (200, 204), f"owner browser sign-in HTTP {status}"
        assert self.cookie, "person browser sign-in did not establish its session"

    def exchange(self, path, body=None, *, html=False):
        import http.client
        from http.cookies import SimpleCookie
        headers = {"Origin": self.origin, "Harklight-Api-Version": "2026-12-12",
                   "Accept": "text/html" if html else "application/json"}
        if self.cookie:
            headers["Cookie"] = self.cookie
        if body is not None:
            headers["Content-Type"] = "application/x-www-form-urlencoded" if html else "application/json"
            if not html:
                body = json.dumps(body)
        conn = http.client.HTTPSConnection(self.host, self.port, context=self.context, timeout=60)
        try:
            conn.request("GET" if body is None else "POST", path,
                         body=None if body is None else body.encode(), headers=headers)
            response = conn.getresponse()
            data = response.read()
            # Session bytes stay only in memory, never in trace/results.
            for name, value in response.getheaders():
                if name.lower() == "set-cookie":
                    cookies = SimpleCookie(value)
                    if "__Host-harklight" in cookies:
                        self.cookie = cookies["__Host-harklight"].OutputString(attrs=[])
            return response.status, data
        finally:
            conn.close()


# Setup naming is opt-in: old compatibility cells keep their original operations.
SETUP_NAMING_REQUIRED = ["naming.default", "naming.explicit", "naming.routing"]


def scenario_setup_naming(w):
    """Real wrapper -> released Agent setup -> browser consent -> Server readback."""
    import hashlib
    from html.parser import HTMLParser

    class ConsentName(HTMLParser):
        def __init__(self, page):
            super().__init__()
            self.name = None
            self.legacy_name = None
            self.in_legacy_name = False
            self.feed(page)

        def handle_starttag(self, tag, attrs):
            attrs = dict(attrs)
            if tag == "input" and attrs.get("name") == "connection_name":
                self.name = attrs.get("value")
            if "code" in attrs.get("class", "").split():
                self.in_legacy_name = True
                self.legacy_name = ""

        def handle_data(self, data):
            if self.in_legacy_name:
                self.legacy_name += data

        def handle_endtag(self, _tag):
            self.in_legacy_name = False

        def rendered(self):
            return self.name if self.name is not None else self.legacy_name

    assert w.fixture, "setup-naming needs --stack-fixture from the Server release"
    R = w.R
    for key, path in (("setup_naming_cli_sha256", w.TB), ("agent_binary_sha256", w.agent)):
        with open(path, "rb") as f:
            R.versions[key] = hashlib.file_digest(f, "sha256").hexdigest()
    bundled = f"{w.tb_dir}/libexec/harklight-agent"
    with open(bundled, "rb") as f:
        R.versions["bundled_agent_sha256"] = hashlib.file_digest(f, "sha256").hexdigest()
    assert R.versions["bundled_agent_sha256"] == R.versions["agent_binary_sha256"], "setup-naming needs the actual matching bundled Agent"
    R.scope = "setup-naming"
    host = socket.gethostname().split(".")[0]
    expected_default = f"Tightbeam on {host}"
    browser = OwnerBrowser(w)
    devices = []
    for name, label in (("default", None), ("explicit", "Compat chosen connection")):
        d = f"{w.work}/naming-{name}"
        os.makedirs(d, mode=0o700)
        base = f"{d}/base"
        identity = f"{base}/harklight/identity"
        # The inherited harness conflicts deliberately. Only Tightbeam's real
        # wrapper supplies 'tightbeam'; the fixture never supplies it.
        env = w.base_env(PATH=f"{os.path.dirname(w.agent)}:/usr/bin:/bin",
                         TIGHTBEAM_BASE_DIR=base, HARKLIGHT_HARNESS="Other Harness",
                         CLAUDECODE="1", CODEX_THREAD_ID="compat-thread", CODEX_CI="1")
        args = [w.TB, "harklight-agent", "setup", "--server", browser.origin,
                "--ca-file", w.ca, "--account", "default",
                "--browser", "link", "--json"]
        if label:
            args += ["--label", label]
        output = f"{d}/setup-output"
        with os.fdopen(os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as log:
            proc = subprocess.Popen(args, env=env, cwd=d, stdin=subprocess.DEVNULL,
                                    stdout=log, stderr=log, start_new_session=True)
        def wait_for(find, what):
            deadline = time.monotonic() + 90
            while time.monotonic() < deadline:
                found = find()
                if found:
                    return found
                assert proc.poll() is None, f"setup ended before {what}"
                time.sleep(0.5)
            raise AssertionError(f"setup timed out waiting for {what}")
        try:
            def approval_url():
                for event in json_lines(open(output).read()):
                    if event.get("event") == "approval_required":
                        return event.get("url")
                return None

            url = wait_for(approval_url, "browser approval link")
            match = re.fullmatch(re.escape(browser.origin) + r"(/account/agents/connect/[A-Za-z0-9_-]+)", url)
            assert match, "approval link is outside the fixture consent endpoint"
            path = match.group(1)
            status, body = browser.exchange(path, html=True)
            page = body.decode()
            expected = label or expected_default
            assert status == 200 and ConsentName(page).rendered() == expected, "browser consent name differs"
            assert 'name="decision" value="approve"' in page, "explicit Connect action missing"
            assert proc.poll() is None and not os.path.isfile(f"{identity}/identity.pem"), "setup was not pending before Connect"
            status, body = browser.exchange(path, "decision=approve", html=True)
            assert status == 200 and b"Agent connected" in body, "browser Connect was not confirmed"

            # Browser setup normally completes directly. If a compatible Agent
            # sends the optional question, verify and answer it through the Server.
            wait_for(lambda: "Sent a test question" in open(output).read() or proc.poll() is not None,
                     "browser setup completion")
            question_sent = "Sent a test question" in open(output).read()
            if question_sent:
                if not os.path.exists(w.person_identity):
                    w.stack_enroll(w.person_identity, "compat person", agent=w.person_bin, private=True)
                def question():
                    rc, out, err = w.run([w.person_bin, "inbox", "--limit", "50"], env=w.penv, private=True)
                    assert rc == 0, "person inbox failed"
                    return next((i for i in (parse(out) or {}).get("items", [])
                                 if i.get("terminal") is None and i.get("message", {}).get("title") == "Harklight is connected"), None)
                item = wait_for(question, "test question in Server inbox")
                rc, out, err = w.run([w.person_bin, "answer", "--item-id", item["item_id"],
                                      "--request-revision", str(item["request_revision"]), "--comment", "Ready"], env=w.penv, private=True)
                assert rc == 0, "answer to setup question failed"
            assert proc.wait(timeout=90) == 0, "setup did not finish successfully"
            events = json_lines(open(output).read())
            assert any(event.get("event") == "enrollment" and event.get("state") == "approved"
                       for event in events), "Agent did not report approved enrollment"
            # Read the approved connection through the public device API; no DB
            # reads, fabricated replies or credential values enter the result.
            rc, out, err = w.run(["curl", "--silent", "--show-error", "--fail", "--noproxy", "*",
                                  "--cacert", w.ca, "--cert", f"{identity}/identity.pem",
                                  "--key", f"{identity}/identity.key",
                                  f"https://localhost:{w.ports['device']}/v2/me"], env=w.base_env(), private=True)
            assert rc == 0, "Server /v2/me readback failed"
            principal = (parse(out) or {}).get("principal", {})
            question_proof = "the test question was answered" if question_sent else "browser setup emitted no test question"
            R.check(f"naming.{name}", principal.get("connection_name") == expected,
                    f"browser consent and /v2/me agree with {'explicit --label' if label else 'Tightbeam on short runtime hostname'} ({question_proof})")
            devices.append(principal.get("device_id"))
            rc, out, err = w.run([w.TB, "harklight-agent", "accounts"], env=env, private=True)
            accounts = (parse(out) or {}).get("accounts", [])
            # Browser activation installs identity material. A journal command
            # exercises the wrapper's state path, which setup initializes lazily.
            journal_rc, _, _ = w.run([w.TB, "harklight-agent", "journal-id"], env=env, private=True)
            R.check("naming.routing", rc == 0 and journal_rc == 0 and [a.get("account") for a in accounts] == ["default"]
                    and os.path.isfile(f"{identity}/identity.pem")
                    and os.path.isdir(f"{base}/harklight/state"),
                    f"{name}: default account key and Tightbeam identity/state directories retained")
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=15)
            os.unlink(output)
    # Each case was enrolled separately, so an existing connection cannot hide
    # a default-name regression in the second case.
    R.check("naming.routing", all(devices) and len(set(devices)) == 2, "two distinct approved connection keys")


# ---------------------------------------------------------------- browser-approved connections
class Approval:
    """A command that waits for a person to approve a Harklight connection in the browser (`tightbeam harklight-agent
    setup --browser link` or `tightbeam harklight-connect`), run in the background with its output in a private file."""

    def __init__(self, w, argv, env, cwd):
        self.w = w
        w.n += 1
        self.out = f"{w.work}/approval-{w.n}-output"
        w.log("$ (waits for browser approval)", " ".join(argv)[:700])
        with os.fdopen(os.open(self.out, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as log:
            self.proc = subprocess.Popen(argv, env=env, cwd=cwd, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                         start_new_session=True)

    def text(self):
        return open(self.out).read()

    def url(self, seconds=120):
        """The approval link: the Agent's approval_required event, or the link harklight-connect prints."""
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            text = self.text()
            for event in json_lines(text):
                if event.get("event") == "approval_required":
                    return event.get("url")
            m = re.search(r"Open this link to approve your Harklight connection:\s*(\S+)", text)
            if m:
                return m.group(1)
            assert self.proc.poll() is None, f"ended before showing an approval link: {text[-400:]}"
            time.sleep(0.5)
        raise AssertionError("no approval link was shown")

    def approve(self, browser, person_env, expected=None, seconds=150):
        """The person opens the link, checks the connection name, and chooses Connect. A test question the Agent sends
        after Connect is answered in that person's inbox. Returns (exit status, the output's JSON lines)."""
        url = self.url()
        match = re.fullmatch(re.escape(browser.origin) + r"(/account/agents/connect/[A-Za-z0-9_-]+)", url or "")
        assert match, "approval link is outside the fixture consent endpoint"
        status, body = browser.exchange(match.group(1), html=True)
        page = body.decode()
        assert status == 200 and 'name="decision" value="approve"' in page, f"consent page HTTP {status} has no Connect action"
        assert expected is None or expected in page, f"consent page does not show the connection name {expected!r}"
        status, body = browser.exchange(match.group(1), "decision=approve", html=True)
        assert status == 200 and b"Agent connected" in body, "browser Connect was not confirmed"
        end = time.monotonic() + seconds
        while self.proc.poll() is None and time.monotonic() < end:
            answer_setup_question(self.w, person_env)
            time.sleep(1)
        if self.proc.poll() is None:
            os.killpg(self.proc.pid, signal.SIGTERM)
            self.proc.wait(15)
            raise AssertionError(f"did not finish after Connect: {self.text()[-400:]}")
        text = self.text()
        self.w.log("approval command exit", self.proc.returncode, "\n out", text[-3000:])
        os.unlink(self.out)
        return self.proc.returncode, json_lines(text)


def answer_setup_question(w, person_env):
    """Answers the Agent's optional 'Harklight is connected' test question, if it sent one."""
    rc, out, err = w.run([w.person_bin, "inbox", "--limit", "50"], env=person_env, private=True)
    for i in (parse(out) or {}).get("items", []) if rc == 0 else []:
        if i.get("terminal") is None and (i.get("message") or {}).get("title") == "Harklight is connected":
            w.run([w.person_bin, "answer", "--item-id", i["item_id"], "--request-revision", str(i["request_revision"]),
                   "--comment", "Ready"], env=person_env, private=True)


def documented_setup(w, g, browser, identity=None, state=None, label=None):
    """`tightbeam harklight-agent setup --server` for a self-hosted Server, approved by the gateway owner in the browser:
    for Tightbeam's own directories, or for the identity and state directories given."""
    where = ["--identity-dir", identity, "--state-dir", state] if identity else []
    argv = [w.TB, "harklight-agent", *where, "setup", "--server", browser.origin, "--ca-file", w.ca, "--browser", "link",
            "--json"] + (["--label", label] if label else []) + ([] if identity else ["--account", "default"])
    env = w.base_env(TIGHTBEAM_BASE_DIR=g.base, PATH=f"{g.d}/shim:/usr/bin:/bin")
    rc, lines = Approval(w, argv, env, g.d).approve(browser, w.penv, label)
    return rc, any(j.get("event") == "enrollment" and j.get("state") == "approved" for j in lines)


def device_id(w, identity, port=None):
    """The connection's device id, read back from the Server's /v2/me with that connection's own certificate."""
    rc, out, err = w.run(["curl", "--silent", "--show-error", "--fail", "--noproxy", "*", "--cacert", w.ca,
                          "--cert", f"{identity}/identity.pem", "--key", f"{identity}/identity.key",
                          f"https://localhost:{port or w.ports['device']}/v2/me"], env=w.base_env(), private=True)
    return ((parse(out) or {}).get("principal") or {}).get("device_id") if rc == 0 else None


def wakes_once(g, h, item, person, key, label):
    """The person Chats and then answers; each must reach the session `key` exactly once, as a turn the model saw.
    Returns (passed, detail)."""
    text = f"{label}-{uuid.uuid4().hex[:8]}"
    rc1, _, raw1 = person("person-reply", "--item-id", item, "--text", text)
    chat = g.wait_event(h, is_chat(text), 90, key=key)
    rc2, _, raw2 = person("answer", "--item-id", item, "--request-revision", "1", "--choice", "choice-1")
    answer = g.wait_event(h, is_terminal(item), 90, key=key)
    time.sleep(5)
    chat, answer = g.wait_event(h, is_chat(text), 5, key=key), g.wait_event(h, is_terminal(item), 5, key=key)
    seen = all(g.model_saw(e["event_id"]) for e in chat + answer)
    ok = rc1 == 0 and rc2 == 0 and len(chat) == 1 and len(answer) == 1 and seen
    return ok, (f"Chat rc={rc1} turns carrying it={len(chat)}; answer rc={rc2} turns carrying it={len(answer)}; "
                f"model saw each={seen}" + ("" if rc1 == rc2 == 0 else f" {raw1} {raw2}"))


# ---------------------------------------------------------------- the person's own harklight-agent beside Tightbeam
def footprint(paths, skip=()):
    """Every file, directory and link under `paths` but `skip`, with its mode and content hash; a missing path maps to None."""
    import hashlib
    import stat
    out = {}

    def add(path):
        if path in skip:
            return
        st = os.lstat(path)
        if stat.S_ISLNK(st.st_mode):
            out[path] = ("link", os.readlink(path))
        elif stat.S_ISDIR(st.st_mode):
            out[path] = ("dir", st.st_mode)
            for name in os.listdir(path):
                add(os.path.join(path, name))
        elif stat.S_ISREG(st.st_mode):
            with open(path, "rb") as f:
                out[path] = ("file", st.st_mode, hashlib.file_digest(f, "sha256").hexdigest())
        else:
            out[path] = ("other", st.st_mode)

    for root in paths:
        if os.path.lexists(root):
            add(root)
        else:
            out[root] = None
    return out


def changed(before, after):
    """The paths whose entry differs between two footprints."""
    return sorted(p for p in set(before) | set(after) if before.get(p) != after.get(p))


class DecoySession:
    """A `.tightbeam-session` in the person's home. Every open and read of the file is counted (inotify on the file
    itself), and so is every connection to the listener it names."""

    IN_ACCESS, IN_OPEN = 0x1, 0x20

    def __init__(self, directory):
        import ctypes
        self.hits, self.opened, self.read = 0, 0, 0
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        port = self.sock.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()
        self.path = f"{directory}/.tightbeam-session"
        with open(self.path, "w") as f:
            json.dump({"url": f"http://127.0.0.1:{port}", "token": "decoy-token", "sessionKey": "decoy-session"}, f)
        libc = ctypes.CDLL(None, use_errno=True)
        self.fd = libc.inotify_init1(0)
        assert self.fd >= 0 and libc.inotify_add_watch(self.fd, self.path.encode(), self.IN_ACCESS | self.IN_OPEN) >= 0, \
            "could not watch the decoy .tightbeam-session"
        threading.Thread(target=self.watch, daemon=True).start()

    def serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            self.hits += 1
            conn.close()

    def watch(self):
        import struct
        while True:
            data = os.read(self.fd, 4096)
            while data:
                _, mask, _, size = struct.unpack("iIII", data[:16])
                self.opened += bool(mask & self.IN_OPEN)
                self.read += bool(mask & self.IN_ACCESS)
                data = data[16 + size:]

    def untouched(self):
        return self.hits == self.opened == self.read == 0

    def detail(self):
        return f"opens of the decoy .tightbeam-session={self.opened}, reads={self.read}, connections to the listener it names={self.hits}"


class Standalone:
    """The person's own harklight-agent on the same machine and Harklight account as Tightbeam: installed in their home
    and set up with its own `harklight-agent setup --server`, approved in the browser, into its default directories.
    The person uses Claude Code and Codex (~/.claude and ~/.codex exist, so setup installs its skill for both; the real
    CLIs are on PATH when the machine has them), and Tightbeam's CLI is on PATH too. The service manager's commands are
    stood in for, as for DirectAgent, and the reply service setup would start runs in the foreground. With more than
    one harness in use, the Agent's setup asks for an account name; the person sets up the one its README gives for
    Claude Code, and every command uses it."""

    SENDER, ACCOUNT = "Claude Code", "claude-code"

    def __init__(self, w, home):
        self.w, self.home = w, home
        self.bin_dir, self.stand_in = f"{home}/.local/bin", f"{home}/.compat-service-manager"
        for d in (self.bin_dir, self.stand_in, f"{home}/.claude", f"{home}/.codex"):
            os.makedirs(d, exist_ok=True)
        shutil.copy2(w.standalone, f"{self.bin_dir}/harklight-agent")
        for cmd, text in (("systemctl", "exit 0"), ("loginctl", "echo yes")):
            with open(f"{self.stand_in}/{cmd}", "w") as f:
                f.write(f"#!/bin/sh\n{text}\n")
            os.chmod(f"{self.stand_in}/{cmd}", 0o755)
        self.clis = {name: shutil.which(name) for name in ("claude", "codex")}
        node = shutil.which("node")
        dirs = [self.bin_dir, self.stand_in, *(os.path.dirname(p) for p in self.clis.values() if p),
                *([os.path.dirname(node)] if node else []), f"{w.tb_dir}/bin", "/usr/bin", "/bin"]
        self.env = w.base_env(HOME=home, PATH=":".join(dict.fromkeys(dirs)))
        self.cli_versions = {name: " ".join(w.run([path, "--version"], env=self.env, cwd=home)[1].split()[:3]) if path else "absent"
                             for name, path in self.clis.items()}
        self.service = None
        self.paths = []

    def setup(self, browser, skip=()):
        """The documented setup, approved by the person in the browser. Returns (exit status, approved, what it changed
        in the home directory, apart from `skip`)."""
        before = footprint([self.home], skip)
        argv = [f"{self.bin_dir}/harklight-agent", "--account", self.ACCOUNT, "setup", "--server", browser.origin,
                "--ca-file", self.w.ca, "--browser", "link", "--json"]
        rc, lines = Approval(self.w, argv, self.env, self.home).approve(browser, self.w.penv)
        made = changed(before, footprint([self.home], skip))
        data, state = f"{self.home}/.local/share/harklight-agent", f"{self.home}/.local/state/harklight-agent"
        # Its directories and skills, and anything else its setup wrote in the home directory.
        self.paths = sorted(set(made) | {data, state, f"{self.home}/.claude/skills", f"{self.home}/.agents/skills",
                                         f"{self.home}/.config/systemd/user", f"{self.bin_dir}/harklight-agent"})
        return rc, any(j.get("event") == "enrollment" and j.get("state") == "approved" for j in lines), made

    def start(self):
        log = open(f"{self.w.logs}/standalone-reply-service.log", "a")
        self.service = subprocess.Popen([f"{self.bin_dir}/harklight-agent", "service", "run"], env=self.env, cwd=self.home,
                                        stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)

    def stop(self):
        if self.service and self.service.poll() is None:
            self.service.terminate()
            self.service.wait(30)

    def pause(self):
        """Freezes the reply service, so nothing of the person's own Agent writes until resume()."""
        os.killpg(self.service.pid, signal.SIGSTOP)

    def resume(self):
        os.killpg(self.service.pid, signal.SIGCONT)

    def run(self, *args):
        rc, out, err = self.w.run([f"{self.bin_dir}/harklight-agent", "--account", self.ACCOUNT, *args], env=self.env, cwd=self.home)
        return rc, out, " ".join((out + err).split())[-300:]

    def send(self, title):
        rc, out, raw = self.run("send", "--session", "new", "--sender-id", self.SENDER, "--type", "request", "--title", title,
                                "--body", "pick", "--choice", "Proceed", "--choice", "Defer", "--reply")
        d = parse(out) or next((j for j in json_lines(out) if j.get("item_id")), {})
        return rc == 0 and bool(d.get("item_id")), d.get("session_handle"), d.get("item_id"), raw

    def routed_send(self, g, key, title):
        """A Tightbeam session sending with the person's own Agent, as the Agent's Tightbeam skill says: the reply service
        delivers that conversation's Chat and answers to the session. Without a model call, this is the reply service's
        delivery the run can observe (delivery to a Codex thread needs a Codex conversation)."""
        env = dict(self.env, TIGHTBEAM_HARKLIGHT_SESSION=key, TIGHTBEAM_BASE_DIR=g.base)
        rc, out, err = self.w.run([f"{self.bin_dir}/harklight-agent", "--account", self.ACCOUNT, "send", "--session", "new",
                                   "--sender-id", SENDER, "--type", "request", "--title", title, "--body", "pick",
                                   "--choice", "Proceed", "--choice", "Defer"], env=env, cwd=self.home)
        d = parse(out) or next((j for j in json_lines(out) if j.get("item_id")), {})
        return rc == 0 and bool(d.get("item_id")), d.get("session_handle"), d.get("item_id"), " ".join((out + err).split())[-300:]

    def read(self, handle=None):
        """One catch-up read of its own conversation, or of every conversation it can see. Returns (exit status, the
        (item id, Chat text or None) pairs served)."""
        rc, out, raw = self.run("read", *(["--session", handle] if handle else ["--all-sessions"]))
        served = []
        for line in json_lines(out):
            data = line.get("data") or {}
            entry = data.get("entry") or {}
            if data.get("item_id"):
                served.append((data["item_id"], data.get("text") or entry.get("text")))
        return rc, served

    def identity(self):
        return f"{self.home}/.local/share/harklight-agent/accounts/{self.ACCOUNT}/identity"

    def device(self):
        return device_id(self.w, self.identity())



def tightbeam_listeners_stop(g):
    """Stops what this gateway leaves running after it stops: its Harklight children (`tightbeam harklight-child`) and the
    Agent followers they run (`listen --follow`, `focus --follow`). Returns whether none is left."""
    def mine():
        found = []
        for pid in filter(str.isdigit, os.listdir("/proc")):
            try:
                args = open(f"/proc/{pid}/cmdline", "rb").read().split(b"\0")
                ours = f"={g.d}/".encode() in open(f"/proc/{pid}/environ", "rb").read()
            except OSError:
                continue
            if ours and (b"harklight-child" in args or b"--follow" in args):
                found.append(int(pid))
        return found
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for pid in mine():
            try:
                os.kill(pid, sig)
            except OSError:
                pass
        if g.wait(lambda: not mine(), 15, 1):
            return True
    return not mine()


# ---------------------------------------------------------------- accounts: another person's account, and resets
ACCOUNTS_REQUIRED = ["accounts.user_connect", "accounts.other_person", "accounts.other_person_wakes", "accounts.user_default",
                     "side.setup", "side.conversations", "side.marks", "side.dirs", "side.decoy",
                     "restart.gateway", "restart.agent_service", "restart.server", "reset.base", "reset.identity"]


def scenario_accounts(w):
    """A second Harklight person connects their own account to a second Tightbeam user with harklight-connect and chooses
    it with harklight-default. A session of that user finds the account in `tightbeam user-accounts` and sends to it; the
    person's answer and Chat wake that session once each, and the installation default is untouched, with no gateway
    restart. Then the Tightbeam base is wiped with the Agent identity kept, and the Agent identity and state are wiped
    and the Server connection revoked: re-running the documented setup alone makes sends round-trip again.

    Throughout, the person's own harklight-agent runs beside Tightbeam on the same machine and Harklight account, set up
    first in its default directories with Claude Code and Codex in use. Each side gets only its own conversations' Chat
    and answers and marks only its own Chat delivered; neither side's setup, resets or restarts change the other's
    directories or skills; after a gateway, reply service or Server restart both work again with no other action; and a
    decoy .tightbeam-session in the home directory is never contacted."""
    assert w.fixture, "accounts needs --stack-fixture from the Server release"
    R = w.R
    R.scope = "accounts"
    # The second person: the fixture stops and starts the Server around this, before anything is connected.
    w.stack("enroll", "person", "other")
    other = w.stack_enroll(f"{w.work}/other/phone", "compat other person", agent=w.person_bin, person="other")
    other_env = w.base_env(**other["env"])
    owner_browser, other_browser = OwnerBrowser(w), OwnerBrowser(w, "other")

    def as_person(env):
        def run(*args):
            rc, out, err = w.run([w.person_bin, *args], env=env)
            return rc, parse(out) or {}, " ".join((out + err).split())[:300]
        return run

    other_person = as_person(other_env)

    def reads(env, item, title):
        """Whether that person's feed has the message. Item ids count per person, so the title must match too."""
        rc, out, err = w.run([w.person_bin, "item-get", "--item-id", item], env=env)
        return rc == 0 and (((parse(out) or {}).get("item") or {}).get("message") or {}).get("title") == title

    # The gateway's own connection is made by the documented browser setup, in directories outside the Tightbeam base
    # named by the gateway's environment, with no trust or port overrides: the Agent keeps the trust setup saved.
    g = Gateway(w, "accounts", identity="(set up below)")
    g.identity, g.state = f"{g.d}/identity", f"{g.d}/state"
    g.hlenv = w.base_env(HARKLIGHT_IDENTITY_DIR=g.identity, HARKLIGHT_AGENT_STATE_DIR=g.state)

    # The person's own Agent was there first: set up with its documented setup in its default directories in the home
    # directory Tightbeam also runs with, on the same Harklight account. A decoy Tightbeam session file sits in that home.
    home = w.base_env()["HOME"]
    decoy = DecoySession(home)
    side = Standalone(w, home)
    rc_s, approved_s, made = side.setup(owner_browser, skip={decoy.path})
    side.start()
    skills = {name: os.path.isfile(f"{home}/{d}/harklight/SKILL.md") for name, d in (("Claude Code", ".claude/skills"), ("Codex", ".agents/skills"))}
    in_default = os.path.isfile(f"{side.identity()}/identity.pem")
    # XJ-4 needs the person's real Claude Code and Codex: a run without them does not count.
    real = "Claude Code" in side.cli_versions["claude"] and side.cli_versions["codex"].startswith("codex-cli")
    R.check("side.setup", rc_s == 0 and approved_s and all(skills.values()) and in_default and real,
            f"the person's own Agent {w.R.versions.get('standalone_agent')}: setup rc={rc_s} approved={approved_s}, identity in its "
            f"default directory={in_default}, skill installed={skills}, real CLIs on PATH={real} {side.cli_versions}; "
            f"setup wrote {len(made)} paths in the home directory")
    tb_paths = [g.identity, g.state, g.base]

    def untouched(op, what, fn):
        """Runs `fn`, done by Tightbeam alone, and checks the person's own Agent's directories and skills, its journal
        included, are as they were. Its reply service is frozen meanwhile, so any change is Tightbeam's."""
        side.pause()
        try:
            before = footprint(side.paths)
            result = fn()
            diff = changed(before, footprint(side.paths))
        finally:
            side.resume()
        R.check(op, not diff, f"{what}: the person's own Agent's directories and skills unchanged; changed="
                f"{[os.path.relpath(p, home) for p in diff][:8]}")
        return result

    rc, approved = untouched("side.dirs", "Tightbeam's documented setup",
                             lambda: documented_setup(w, g, owner_browser, g.identity, g.state))
    assert rc == 0 and approved, f"documented setup of the gateway's connection did not approve: rc={rc}"
    R.check("side.setup", device_id(w, g.identity) not in (None, side.device()) and side.device() is not None,
            "Tightbeam's connection and the person's own Agent's are separate connections on the same account")
    g.start()
    try:
        g.setup_org()
        gateway_pid = g.proc.pid
        cli_env = w.base_env(TIGHTBEAM_BASE_DIR=g.base)
        as_b = lambda *args: w.run([w.TB, *args, "--as-user", "other"], env=cli_env)

        def user_connect():
            rc, out, err = g.admin("add-user", "other")
            assert rc == 0, f"add-user other: {err[-300:]}"
            connect = Approval(w, [w.TB, "harklight-connect", "personal", "--server", other_browser.origin, "--ca-file", w.ca,
                                   "--as-user", "other"], cli_env, g.d)
            rc, lines = connect.approve(other_browser, other_env)
            state = next((j.get("state") for j in lines if "state" in j), None)
            rc_d, out_d, err_d = as_b("harklight-default", "personal")
            chosen = (parse(out_d) or {}).get("account")
            rc_a, out_a, err_a = as_b("user-account-add", "harklight", "personal", "--default")
            R.check("accounts.user_connect", rc == 0 and state == "connected" and rc_d == 0 and chosen == "personal" and rc_a == 0,
                    f"harklight-connect rc={rc} state={state}; harklight-default rc={rc_d} account={chosen}; "
                    f"user-account-add rc={rc_a}" + ("" if rc_d == rc_a == 0 else f" {err_d[-200:]} {err_a[-200:]}"))
        step(R, "accounts.user_connect", user_connect)

        b = {}

        def spawn_b():
            before = g.workdirs()
            for _ in range(24):
                rc, out, err = as_b("spawn", "--display", "other person's sender", "--name", "other-sender", "--harness", "pi",
                                    "--model", "fake/echo")
                if rc == 0:
                    break
                time.sleep(5)
            assert rc == 0, f"could not create a session for the second user: {err[-400:]}"
            b["key"] = parse(out)["sessionKey"]
            as_b("wake", "--session", b["key"], "--prompt", "start")
            new = g.wait(lambda: g.workdirs() - before, 180)
            assert new, "the second user's session workdir did not appear"
            time.sleep(3)
            b["dir"] = new.pop()

        def other_person_send():
            spawn_b()
            # The session reads its own user's accounts, without naming the user, and sends to the Harklight one.
            rc, d, raw = g.tb("user-accounts", session_dir=b["dir"])
            account = next((a.get("account") for a in d.get("accounts", []) if a.get("service") == "harklight"), None)
            ok, sent, raw2 = g.send("--type", "request", "--title", "to the other person", "--body", "pick", "--choices-json", CHOICES,
                                    "--reply", "--account", account, session_dir=b["dir"])
            b["handle"], b["item"] = sent.get("handle"), sent.get("messageId")
            theirs, ours = ok and reads(other_env, b["item"], "to the other person"), ok and reads(w.penv, b["item"], "to the other person")
            R.check("accounts.other_person", ok and account == "personal" and theirs and not ours,
                    f"user-accounts rc={rc} harklight account={account}; send outcome={sent.get('outcome')}; "
                    f"in the other person's feed={theirs}, in the gateway owner's feed={ours}" + ("" if ok else " " + raw2))
        step(R, "accounts.other_person", other_person_send)

        def other_person_wakes():
            if not needs(R, ["accounts.other_person_wakes"], "the message to the other person", b.get("handle"), b.get("item")):
                return
            ok, detail = wakes_once(g, b["handle"], b["item"], other_person, b["key"], "other-person")
            stray = g.events(b["handle"], g.key)
            R.check("accounts.other_person_wakes", ok and not stray,
                    f"{detail}; events in the gateway owner's session for that conversation={len(stray)}")
        step(R, "accounts.other_person_wakes", other_person_wakes)

        def user_default():
            if not needs(R, ["accounts.user_default"], "the second user's session", b.get("dir")):
                return
            ok_b, sent_b, raw_b = g.send("--type", "fyi", "--title", "second user, no account named", session_dir=b["dir"])
            ok_a, sent_a, raw_a = g.send("--type", "fyi", "--title", "gateway owner, no account named")
            item_b, item_a = sent_b.get("messageId"), sent_a.get("messageId")
            tb, ta = "second user, no account named", "gateway owner, no account named"
            b_where = (ok_b and reads(other_env, item_b, tb), ok_b and reads(w.penv, item_b, tb))
            a_where = (ok_a and reads(w.penv, item_a, ta), ok_a and reads(other_env, item_a, ta))
            same = g.proc.pid == gateway_pid and g.proc.poll() is None
            R.check("accounts.user_default", ok_b and ok_a and b_where == (True, False) and a_where == (True, False) and same,
                    f"second user's send: in their feed, in the owner's feed={b_where}; owner's session send: in the owner's feed, "
                    f"in the other person's feed={a_where}; same gateway process throughout={same}"
                    + ("" if ok_a and ok_b else f" {raw_b} {raw_a}"))
        step(R, "accounts.user_default", user_default)

        def delivered(item, text):
            entry = next((e for e in g.item(item)[1] if e.get("text") == text), {})
            return (entry.get("delivery") or {}).get("delivered") is True

        s = {}

        def conversations():
            """Tightbeam and the person's own Agent each start a conversation; the person Chats and answers on both."""
            ok, sent, raw = g.send("--type", "request", "--title", "side by side: Tightbeam", "--body", "pick", "--choices-json", CHOICES, "--reply")
            ok_s, sh, sitem, raw_s = side.send("side by side: the person's own Agent")
            assert ok and ok_s, f"sends: Tightbeam {raw}; the person's own Agent {raw_s}"
            s.update(h=sent["handle"], item=sent["messageId"], sh=sh, sitem=sitem)
            ts, tt = f"own-agent-chat-{uuid.uuid4().hex[:8]}", f"tightbeam-chat-{uuid.uuid4().hex[:8]}"
            rc1, _, r1 = g.person("person-reply", "--item-id", sitem, "--text", ts)
            rc2, _, r2 = g.person("person-reply", "--item-id", s["item"], "--text", tt)
            chat = g.wait_event(s["h"], is_chat(tt), 90)
            g.wait(lambda: delivered(s["item"], tt), 30)
            time.sleep(5)
            waiting = not delivered(sitem, ts)
            rc_r, served = side.read(sh)
            own_chat, own_marked = (sitem, ts) in served, delivered(sitem, ts)
            rc3, _, r3 = g.person("answer", "--item-id", sitem, "--request-revision", "1", "--choice", "choice-1")
            rc4, _, r4 = g.person("answer", "--item-id", s["item"], "--request-revision", "1", "--choice", "choice-1")
            answer = g.wait_event(s["h"], is_terminal(s["item"]), 90)
            time.sleep(5)
            rc_a, served_a = side.read(sh)
            own_answer = any(i == sitem and t is None for i, t in served_a)
            foreign = [x for x in served + served_a if x[0] == s["item"]]
            stray = [e for e in g.events() if e.get("session_handle") == sh] + ([ts] if g.model_saw(ts) else [])
            chat, answer = g.wait_event(s["h"], is_chat(tt), 5), g.wait_event(s["h"], is_terminal(s["item"]), 5)
            R.check("side.conversations", rc1 == rc2 == rc3 == rc4 == rc_r == rc_a == 0 and len(chat) == 1 and len(answer) == 1
                    and own_chat and own_answer and not foreign and not stray,
                    f"Tightbeam's session: turns carrying its Chat={len(chat)}, its answer={len(answer)}, turns or prompts carrying the "
                    f"other conversation={len(stray)}; the person's own Agent's reads: its Chat served={own_chat}, its answer served="
                    f"{own_answer}, entries of Tightbeam's conversation served={len(foreign)}"
                    + ("" if rc1 == rc2 == rc3 == rc4 == 0 else f" {r1} {r2} {r3} {r4}"))
            R.check("side.marks", delivered(s["item"], tt) and waiting and own_marked,
                    f"Tightbeam's Chat marked delivered by Tightbeam={delivered(s['item'], tt)}; the person's own Agent's Chat, while "
                    f"Tightbeam listened: left waiting={waiting}, marked delivered after its own read={own_marked}")
        step(R, "side.conversations", conversations)

        def other_way():
            """The reverse: with Tightbeam wholly stopped (the gateway, and the conversation listeners that otherwise outlive
            it), the person Chats on Tightbeam's conversation, and the person's own Agent reads everything it can see and runs
            its setup again. The Chat stays waiting, unserved to that read; the gateway's start hands it to Tightbeam's session
            once; and nothing of Tightbeam's directories changes."""
            if not needs(R, ["side.marks", "side.dirs"], "the side-by-side conversations", s.get("item")):
                return
            g.stop()
            stopped = tightbeam_listeners_stop(g)
            # The Server shows the conversation as listened to until its follower's connection is gone.
            idle = g.wait(lambda: (g.item(s["item"])[0].get("availability") or {}).get("state") != "listening", 120, 3)
            text = f"tightbeam-while-down-{uuid.uuid4().hex[:8]}"
            rc, _, raw = g.person("person-reply", "--item-id", s["item"], "--text", text)
            pending = not delivered(s["item"], text)
            before = footprint(tb_paths)
            rc_r, served = side.read()
            rc_set, _, raw_set = side.run("setup")
            diff = changed(before, footprint(tb_paths))
            foreign = [x for x in served if x[0] == s["item"]]
            still = not delivered(s["item"], text)
            g.start()
            got = g.wait_event(s["h"], is_chat(text), 120)

            def handed():
                entry = next((e for e in g.item(s["item"])[1] if e.get("text") == text), {})
                d = entry.get("delivery") or {}
                return d.get("delivered") is True and d.get("outcome") == "handed" and d.get("agent") == "compat receiver"
            g.wait(handed, 30)
            R.check("side.marks", rc == 0 and rc_r == 0 and stopped and idle and pending and still and not foreign and len(got) == 1 and handed(),
                    f"Chat on Tightbeam's conversation with Tightbeam stopped (its listeners stopped={stopped}, Server shows it not "
                    f"listened to={bool(idle)}): waiting before="
                    f"{pending} and after the person's own Agent's read of all it can see={still}, served to that read={len(foreign)}; "
                    f"after the gateway's start: turns carrying it={len(got)}, delivered and handed to Tightbeam's session={handed()}"
                    + ("" if rc == 0 else f" {raw}"))
            R.check("side.dirs", rc_set == 0 and not diff,
                    f"the person's own Agent's setup (rc={rc_set}) and reads: Tightbeam's identity, state and base directories unchanged; "
                    f"changed={[os.path.relpath(p, g.d) for p in diff][:8]}" + ("" if rc_set == 0 else f" {raw_set}"))
        step(R, "side.marks", other_way)

        def own_agent_works(op):
            """The person's own Agent sends, the person Chats, and its own read gets the Chat; Tightbeam never sees it."""
            ok, sh, sitem, raw = side.send(f"{op}: the person's own Agent")
            text = f"{op}-own-agent-{uuid.uuid4().hex[:8]}"
            rc = g.person("person-reply", "--item-id", sitem, "--text", text)[0] if ok else None
            rc_r, served = side.read(sh) if ok else (None, [])
            R.check(op, ok and rc == 0 and rc_r == 0 and (sitem, text) in served and delivered(sitem, text) and not g.model_saw(text),
                    f"the person's own Agent: send ok={ok}, its Chat served to its read={(sitem, text) in served}, marked delivered="
                    f"{ok and delivered(sitem, text)}, seen by Tightbeam={g.model_saw(text)}" + ("" if ok else f" {raw}"))

        def after_restart(op, restart):
            """After a restart and no other action: Chat on the conversation to the other person, opened before it, still
            reaches its session once; and new sends on the user's own connection and on the default connection round-trip."""
            if not needs(R, [op], "the second user's conversation", b.get("handle"), b.get("item")):
                return
            restart()
            text = f"{op}-{uuid.uuid4().hex[:8]}"
            rc, _, raw = other_person("person-reply", "--item-id", b["item"], "--text", text)
            old = g.wait_event(b["handle"], is_chat(text), 120, key=b["key"])
            R.check(op, rc == 0 and len(old) == 1, f"Chat on the earlier conversation: rc={rc} turns carrying it={len(old)}")
            ok, sent, raw = g.send("--type", "request", "--title", f"{op} user", "--body", "pick", "--choices-json", CHOICES,
                                   "--reply", session_dir=b["dir"])
            good, detail = wakes_once(g, sent.get("handle"), sent.get("messageId"), other_person, b["key"], f"{op}-user") if ok else (False, raw)
            R.check(op, ok and good, f"second user's own connection: {detail}")
            round_trip(op, f"{op}-default", "default connection: ")
            own_agent_works(op)

        def restart_server():
            w.server_stop()
            w.server_start(w.srv_dir)

        def round_trip(op, label, extra=""):
            ok, sent, raw = g.send("--type", "request", "--title", label, "--body", "pick", "--choices-json", CHOICES, "--reply")
            if not ok:
                return R.check(op, False, f"{extra}send outcome={sent.get('outcome')} {raw}")
            good, detail = wakes_once(g, sent["handle"], sent["messageId"], g.person, g.key, label)
            R.check(op, good, extra + detail)

        step(R, "restart.gateway", lambda: after_restart("restart.gateway", lambda: (g.stop(), g.start())))
        def routed_chat(op, h, item, label):
            """The person Chats on a conversation a Tightbeam session started with the person's own Agent; the reply
            service must deliver it to that session exactly once."""
            text = f"{label}-{uuid.uuid4().hex[:8]}"
            rc, _, raw = g.person("person-reply", "--item-id", item, "--text", text)
            got = direct_wait(g, h, is_chat(text), 90)
            return rc == 0 and len(got) == 1, f"{label}: rc={rc} turns carrying it={len(got)}" + ("" if rc == 0 else f" {raw}")

        def agent_service():
            """The person's own Agent's reply service, stopped and started again as its service manager restarts it. Before
            and after, it delivers Chat on a conversation a Tightbeam session started with that Agent; after, with no other
            action, on the conversation started before the restart and on a new one."""
            ok, h, item, raw = side.routed_send(g, g.key, "through the person's own Agent, before its reply service restarts")
            good, before = routed_chat("restart.agent_service", h, item, "routed-before") if ok else (False, raw)
            R.check("restart.agent_service", ok and good, f"the reply service delivers before its restart: {before}")

            def restart():
                old = side.service.pid
                side.stop()
                side.start()
                time.sleep(10)
                s["service"] = (old, side.service.pid, side.service.poll() is None)
            after_restart("restart.agent_service", restart)
            old, new, alive = s["service"]
            good_old, d_old = routed_chat("restart.agent_service", h, item, "routed-earlier") if ok else (False, "no conversation")
            ok2, h2, item2, raw2 = side.routed_send(g, g.key, "through the person's own Agent, after its reply service restarted")
            good_new, d_new = routed_chat("restart.agent_service", h2, item2, "routed-new") if ok2 else (False, raw2)
            R.check("restart.agent_service", alive and new != old and good_old and good_new,
                    f"reply service restarted (pid {old} -> {new}, running={alive}); with no other action it delivers Chat on the "
                    f"conversation started before ({d_old}) and on a new one ({d_new})")
        step(R, "restart.agent_service", agent_service)
        step(R, "restart.server", lambda: after_restart("restart.server", restart_server))

        def reset_base():
            # Reset A: the Tightbeam base goes and the Agent identity stays; then the documented install steps only.
            def wipe():
                g.stop()
                shutil.rmtree(g.base)
                g.start()
                g.setup_org()
            untouched("side.dirs", "Reset A and the documented install steps", wipe)
            round_trip("reset.base", "after-base-reset",
                       f"base wiped, Agent identity kept={os.path.isfile(f'{g.identity}/identity.pem')}: ")
            own_agent_works("reset.base")
        step(R, "reset.base", reset_base)

        def reset_identity():
            # Reset B: Tightbeam's Agent identity and state go, and the Server owner revokes that connection.
            old = device_id(w, g.identity)

            def wipe():
                g.stop()
                shutil.rmtree(g.identity)
                shutil.rmtree(g.state)
                w.stack("owner", "revoke-device", "--device", old)
                # The same documented setup as at the start, then a gateway start.
                result = documented_setup(w, g, owner_browser, g.identity, g.state)
                g.start()
                return result
            rc, approved = untouched("side.dirs", "Reset B, the revocation and the documented setup", wipe)
            new = device_id(w, g.identity)
            round_trip("reset.identity", "after-identity-reset",
                       f"setup rc={rc} approved={approved}; new connection differs from the revoked one={bool(new) and new != old}: ")
            own_agent_works("reset.identity")
            R.check("reset.identity", rc == 0 and approved and bool(new) and new != old and old is not None,
                    f"revoked connection={old is not None}, setup rc={rc}, approved={approved}, new connection={bool(new)}")
        step(R, "reset.identity", reset_identity)
        R.check("side.decoy", decoy.untouched(), decoy.detail())
    finally:
        side.stop()
        g.stop()


# ---------------------------------------------------------------- the decision-request relay
RELAY_REQUIRED = ["relay.off_without_harklight", "relay.on_after_setup", "relay.one_request", "relay.ruling_once",
                  "relay.restarts", "relay.moved", "relay.named_account", "relay.retry_started", "relay.retry_resumed"]
RELAY_SENDER = "app:tightbeam/decision-request-relay"
RELAY_TITLE = "Tightbeam is waiting for your decision"
HOLD_RAISER = "process:tightbeam/coordinator-hold"
# Tightbeam offers "retry now" only on Codex and Claude routes, so the coordinators run on Codex against the e2e
# scripted model server, which answers a used-up plan the way OpenAI does. The model is one Codex knows built in.
RELAY_CODEX_MODEL = "gpt-5.6-luna"
RETRY_LABEL = "Capacity is restored, retry now"
FAKE_MODEL_PY = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "e2e", "fake_model", "fake_model.py")


def relay_codex_home(base, port):
    """A placeholder API-key Codex account for host compat, its model traffic pointed at the scripted model server, as
    the e2e scripted sandbox writes it (e2e/sandbox/template-base.sh). No real credential is involved."""
    home = f"{base}/homes/compat/codex"
    os.makedirs(f"{home}/.tightbeam", exist_ok=True)
    files = {
        "auth.json": '{"auth_mode":"apikey","OPENAI_API_KEY":"sk-compat-placeholder"}\n',
        ".tightbeam/credential.json": '{"provider":"openai","kind":"api_key","onboarded":true,"terminal":false,'
                                      '"last_health":"onboarded"}\n',
        "config.toml": f"""model = "{RELAY_CODEX_MODEL}"
model_provider = "compat-fake"
check_for_update_on_startup = false

[analytics]
enabled = false

[feedback]
enabled = false

[features]
plugins = false
apps = false

[model_providers.compat-fake]
name = "compat-fake"
base_url = "http://127.0.0.1:{port}/v1"
env_key = "FAKE_MODEL_API_KEY"
wire_api = "responses"
"""}
    for name, text in files.items():
        with open(os.open(f"{home}/{name}", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            f.write(text)


def relay_codex_engine(g):
    """Tightbeam's recovery check runs Codex with --ignore-user-config, which would also drop the scripted model server
    from config.toml. This engine is the gateway's own installed Codex with that one option removed, pinned with
    CODEX_PATH the way e2e/codex_recovery_engine_test.exs does it."""
    real = f"{g.base}/adapters/node_modules/@openai/codex/bin/codex.js"
    assert g.wait(lambda: os.path.exists(real), 600, 5), "the gateway did not install its Codex adapter"
    engine = f"{g.d}/codex-engine/codex.mjs"
    os.makedirs(os.path.dirname(engine), exist_ok=True)
    open(engine, "w").write(f"""#!/usr/bin/env node
import {{appendFileSync}} from "node:fs";
if (process.argv.includes("--ignore-user-config")) {{
  appendFileSync({json.dumps(engine + ".checks")}, "check\\n");
  process.argv = process.argv.filter(arg => arg !== "--ignore-user-config");
  process.env.FAKE_MODEL_API_KEY = "placeholder";
}}
await import({json.dumps(real)});
""")
    os.chmod(engine, 0o755)
    return engine


def relay_choice_id(rid, index):
    """The value the relay gives a request's choice (cli/src/decision_relay.rs stable_id with purpose choice/<index>)."""
    import hashlib
    b = bytearray(hashlib.sha256(f"organization-decision-relay/v1/choice/{index}/{rid}".encode()).digest()[:16])
    b[6], b[8] = (b[6] & 0x0F) | 0x40, (b[8] & 0x3F) | 0x80
    h = b.hex()
    return f"{h[0:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:32]}"


def scenario_decision_relay(w):
    """The decision requests Tightbeam files while every coordinator is held reach the owner's Harklight through the
    bundled relay. With no Harklight connection nothing is sent. After the documented setup and a gateway restart the
    relay is on by itself, sends one Harklight request per decision, and records the owner's tapped choice once as the
    ruling. Moved to a named account, it sends from there and takes the earlier connection's message down. The owner's
    "retry now" there starts the recovery check at once, and the held coordinators' turns then run once."""
    assert w.fixture, "decision-relay needs --stack-fixture from the Server release"
    assert os.path.exists(FAKE_MODEL_PY), "decision-relay needs this checkout's e2e/fake_model/fake_model.py"
    R = w.R
    browser = OwnerBrowser(w)
    # The gateway starts with no Harklight connection of its own: its default connection is Tightbeam's own
    # <base>/harklight directory, which only `tightbeam harklight-agent setup` fills.
    g = Gateway(w, "relay", identity="(set up later)")
    g.hlenv = w.base_env()
    g.identity, g.state = f"{g.base}/harklight/identity", f"{g.base}/harklight/state"
    # The scripted model server. Its script is read on every request: while the plan is used up every request is
    # refused, and afterwards the held prompt gets an answer the coordinators' transcripts show.
    mport, script = free_port(), f"{g.d}/model-script.json"

    def model(used_up):
        rules = [] if used_up else [{"id": "resumed", "when": {"text": "RELAY-HOLD"}, "reply": {"text": "RELAY-RESUMED"}}]
        tmp = script + ".new"
        json.dump({"models": {"openai": [RELAY_CODEX_MODEL, "gpt-5.6-terra"]}, "rules": rules,
                   "default": {"usage_limit": True} if used_up else {"text": "OK"}}, open(tmp, "w"))
        os.replace(tmp, script)

    model(False)
    model_out = open(f"{w.logs}/relay-model.out", "w")
    fake = subprocess.Popen([sys.executable, "-I", FAKE_MODEL_PY, "--port", str(mport), "--script", script,
                             "--log", f"{w.logs}/relay-model.jsonl"], stdout=model_out, stderr=model_out,
                            stdin=subprocess.DEVNULL, start_new_session=True)
    relay_codex_home(g.base, mport)
    # Tightbeam's own OpenAI calls (model list, key check) go to the scripted server too, never to OpenAI.
    g.flags += [f"TIGHTBEAM_TEST_PROVIDER_BASE_URLS=openai=http://127.0.0.1:{mport}", "FAKE_MODEL_API_KEY=placeholder"]

    def requests():
        return g.db("SELECT id,ownerUserId,status,decision,ruledBy,ruledViaPrincipal,rulingFactId FROM decision_requests "
                    "WHERE raiserId=? ORDER BY raisedAt,id", (HOLD_RAISER,))

    def relayed(rid=None):
        """Items in the owner's inbox the relay sent, for one request when `rid` is given (its choices carry the relay's
        values for that request)."""
        rc, out, err = w.run([w.person_bin, "inbox", "--limit", "100"], env=w.penv)
        items = [i for i in (parse(out) or {}).get("items", []) if (i.get("message") or {}).get("title") == RELAY_TITLE
                 and g.item(i["item_id"])[0].get("sender") == RELAY_SENDER]
        if rid:
            items = [i for i in items if relay_choice_id(rid, 0) in json.dumps(i)]
        return items

    # The relay runs the Agent with its own state directory under <base>/decision-relay/.
    relay_sends = lambda: [a for rc, a in g.calls(r"/decision-relay/\S+ send --prepare ")]

    def setup(label, *dirs):
        # The default connection is Tightbeam's own directories; a named one gets its own, as the setup docs show.
        rc, approved = documented_setup(w, g, browser, *dirs, label=label)
        assert rc == 0 and approved, f"documented setup did not approve: rc={rc}"

    g.start()
    try:
        g.setup_org()
        engine = relay_codex_engine(g)
        rc, out, err = g.admin("host-env-set", "--host", "compat", "--harness", "codex", f"CODEX_PATH={engine}")
        assert rc == 0, f"host-env-set CODEX_PATH: {err[-300:]}"
        # Coordinators: a session of the deliverator archetype for each of two admin users, each admin's held
        # coordinators getting their own decision request. Both run on Codex; when their turns meet a used-up plan,
        # Tightbeam holds the Codex route.
        rc, out, err = g.admin("add-user", "boss", "--admin")
        assert rc == 0, f"add-user boss: {err[-300:]}"
        manifest = f"{g.d}/deliverator.toml"
        open(manifest, "w").write('name = "deliverator"\n\n[guidance]\ntext = """\nCoordinate the work.\n"""\n')
        rc, out, err = g.admin("identity", "edit", "deliverator", "--manifest", "--file", manifest)
        assert rc == 0, f"identity edit deliverator: {err[-300:]}"
        as_user = lambda user, *args: w.run([w.TB, *args, "--as-user", user], env=w.base_env(TIGHTBEAM_BASE_DIR=g.base))
        coordinators = []
        for user in ("compat", "boss"):
            rc, out, err = as_user(user, "spawn", "--display", f"{user} coordinator", "--name", f"{user}-coordinator",
                                   "--harness", "codex", "--model", RELAY_CODEX_MODEL, "--archetype", "deliverator")
            assert rc == 0, f"spawn a coordinator for {user}: {err[-300:]}"
            coordinators.append((parse(out)["sessionKey"], user))
        time.sleep(10)
        model(True)
        for key, user in coordinators:
            as_user(user, "wake", "--session", key, "--prompt", "Say RELAY-HOLD")
        first = g.wait(lambda: [r for r in requests() if r[1] == "compat"], 240)
        w.log("coordinator-hold requests", requests())
        time.sleep(30)
        log = open(f"{w.logs}/relay-gateway.log").read()
        R.check("relay.off_without_harklight", bool(first) and not relay_sends() and not relayed()
                and "Decision-request relay is off" in log,
                f"decision request filed={bool(first)}; relay sends={len(relay_sends())}; relay messages in the owner's inbox="
                f"{len(relayed())}; gateway says the relay is off={'Decision-request relay is off' in log}")
        if not first:
            for op in RELAY_REQUIRED[1:]:
                R.skip(op, "not attempted: no decision request was filed")
            return
        rid = first[0][0]
        w.log("first request options", g.db("SELECT options FROM decision_requests WHERE id=?", (rid,)))

        # The documented setup, then the restart that connecting Harklight ends with.
        setup("Compat relay default")
        g.stop()
        g.start()
        items = g.wait(lambda: relayed(rid), 120)
        R.check("relay.on_after_setup", bool(items), f"the open request {rid} reached the owner's inbox after setup and a restart: "
                f"{len(items or [])} message(s)")
        g.stop()
        g.start()
        time.sleep(30)
        items = relayed(rid)
        R.check("relay.one_request", len(items) == 1 and len(relay_sends()) == 1,
                f"after another restart: messages for {rid} in the owner's inbox={len(items)}; relay send operations={len(relay_sends())}")
        if not items:
            for op in RELAY_REQUIRED[3:]:
                R.skip(op, "not attempted: the request was not relayed")
            return

        def tap(item, label):
            """Taps the choice with that label, by the action id the person's client sees."""
            actions = ((g.item(item)[0].get("message") or {}).get("answer_ui") or {}).get("actions", [])
            w.log("relay message actions", actions)
            action = next((a for a in actions if a.get("label") == label), None)
            if action is None:
                return 1, {}, f"no choice labelled {label!r} among {[a.get('label') for a in actions]}"
            return g.person("answer", "--item-id", item, "--request-revision", "1", "--choice", action.get("id"))

        def ruled(r):
            row = next((x for x in requests() if x[0] == r), None)
            return row if row and row[2] != "open" else None

        def ruling_check(op, r, item, extra="", label="Wait"):
            rc, d, raw = tap(item, label)
            row = g.wait(lambda: ruled(r), 120)
            time.sleep(10)
            # The ruling is one escalation-ruled fact. A coordinator-hold request's raiser is a Tightbeam process, not a
            # session, so no session is woken for it.
            facts = g.db("SELECT COUNT(*) FROM condition_facts WHERE kind='escalation-ruled' AND scope=?", (r,))[0][0]
            woken = g.db("SELECT COUNT(*) FROM wakes WHERE prompt LIKE ?", (f"%{r}%",))[0][0]
            # The relay reports the ruling back to Harklight as the answer's result.
            applied = lambda: (g.item(item)[0].get("result") or {}).get("status") == "applied"
            g.wait(applied, 120)
            result = (g.item(item)[0].get("result") or {}).get("status")
            row = ruled(r)
            R.check(op, rc == 0 and row is not None and row[2] == "ruled" and row[3] == label
                    and "decision-request-relay" in f"{row[4]} {row[5]}" and facts == 1 and woken == 0
                    and result == "applied",
                    f"{extra}tap rc={rc}; request status={row and row[2]} decision={row and row[3]} ruled by={row and row[4]} "
                    f"via={row and row[5]}; ruling facts={facts}; session wakes naming it={woken}; Harklight result={result}"
                    + ("" if rc == 0 else " " + raw))

        def engine_checks():
            """How many times Tightbeam has run the Codex recovery check through the pinned engine."""
            return open(engine + ".checks").read().count("check\n") if os.path.exists(engine + ".checks") else 0

        def retry_started(r, hold, schedule, tapped, ran_before):
            """The tapped "retry now" starts the hold's recovery cycle now, once: the request names that cycle, and its
            one check starts after the tap, ahead of the time the schedule had set, runs Codex once and succeeds."""
            retries = g.db("SELECT holdId,cycleId FROM coordinator_outage_retries WHERE requestId=?", (r,))
            hid = hold[0][0] if hold else None
            resolved = g.wait(lambda: g.db("SELECT state FROM harness_health_incidents WHERE id=?", (hid,))[0][0] == "resolved", 300, 5) if hid else False
            checks = g.db("SELECT cycleId,startedAt,outcome FROM harness_health_recovery_checks WHERE holdId=? ORDER BY startedAt", (hid,))
            after = [c for c in checks if c[1] >= tapped]
            cycle, due = (schedule[0][0], schedule[0][2]) if schedule else (None, None)
            ran = engine_checks() - ran_before
            R.check("relay.retry_started", len(retries) == 1 and retries[0] == (hid, cycle) and len(after) == 1
                    and after[0][0] == cycle and after[0][2] == "succeeded" and due is not None and after[0][1] < due
                    and ran == 1 and bool(resolved),
                    f"hold {hid}: retries recorded for {r}={retries}; cycle={cycle}; due before the tap in "
                    f"{None if due is None else round((due - tapped) / 1000)} s; checks after the tap={after}; Codex check runs "
                    f"since the tap={ran}; "
                    f"hold resolved={bool(resolved)}")

        def resumed(key, since):
            """(turns started for the session since the tap and their status, its answers to the held prompt)."""
            turns = [r[0] for r in g.db("SELECT status FROM turns WHERE sessionKey=? AND createdAt>=? ORDER BY seq", (key, since))]
            answers = g.db("SELECT COUNT(*) FROM messages WHERE sessionKey=? AND role='assistant' AND content='RELAY-RESUMED'", (key,))[0][0]
            return turns, answers

        def retry_resumed(tapped, ran_before):
            """Each held coordinator's turn runs once when the hold ends, and the hold was checked only the once."""
            g.wait(lambda: all(resumed(k, tapped)[1] for k, u in coordinators), 240, 5)
            time.sleep(30)
            seen = {u: resumed(k, tapped) for k, u in coordinators}
            ran = engine_checks() - ran_before
            R.check("relay.retry_resumed", all(t == ["delivered"] and n == 1 for t, n in seen.values()) and ran == 1,
                    "since the tap, per coordinator: (turns and their status, answers to the held prompt)=" + str(seen)
                    + f"; Codex check runs since the tap={ran}")

        step(R, "relay.ruling_once", lambda: ruling_check("relay.ruling_once", rid, items[0]["item_id"]))

        # A Server restart, with no other action. The second admin's request comes once the filing interval has passed,
        # after the gateway and Server restarts above, and must still go out on the default connection.
        w.server_stop()
        w.server_start(w.srv_dir)
        second = g.wait(lambda: [r for r in requests() if r[1] == "boss"], 420, 10)
        if not second:
            for op in RELAY_REQUIRED[4:]:
                R.skip(op, "not attempted: the second admin's decision request was not filed")
            return
        rid2 = second[0][0]
        before = g.wait(lambda: relayed(rid2), 180)
        R.check("relay.restarts", bool(before) and len(before) == 1,
                f"after gateway restarts and a Server restart, the next request {rid2} reached the owner's inbox: "
                f"{len(before or [])} message(s)")
        named = (f"{g.base}/harklight/named/identity", f"{g.base}/harklight/named/state")
        setup("Compat relay named", *named)
        account = {"named": {"HARKLIGHT_IDENTITY_DIR": named[0], "HARKLIGHT_AGENT_STATE_DIR": named[1],
                             "HARKLIGHT_CA_FILE": None, "HARKLIGHT_DEVICE_PORT": None}}
        g.flags += ["TIGHTBEAM_HARKLIGHT_ACCOUNTS=" + json.dumps(account, separators=(",", ":")),
                    "TIGHTBEAM_DECISION_RELAY_HARKLIGHT_ACCOUNT=named"]
        g.stop()
        g.start()
        old = before[0]["item_id"] if before else None
        after = g.wait(lambda: [i for i in relayed(rid2) if i["item_id"] != old], 120)
        taken_down = g.wait(lambda: (g.item(old)[0].get("terminal") or {}).get("state") == "retracted", 120) if old else False
        new = after[0]["item_id"] if after else None
        R.check("relay.moved", bool(before) and bool(after) and bool(taken_down),
                f"request {rid2}: sent on the default connection={bool(before)}; after the move, sent again={bool(after)}; "
                f"the default connection's message taken down={bool(taken_down)}")
        if new:
            # A relay on a connection other than the default keeps its state under connections/<key>.
            named_sends = [a for a in relay_sends() if "/connections/" in a]
            R.check("relay.named_account", len(named_sends) == 1, f"send operations by the named connection's relay={len(named_sends)}")
            # The owner chooses "retry now" there, once the plan has usage again. Tightbeam checks a held route every
            # two minutes by itself, so the tap comes when its next check is still at least a minute away.
            hold = g.db("SELECT id FROM harness_health_incidents WHERE failureClass='rate-limit-dead' AND state='open'")
            if hold:
                g.wait(lambda: g.db("SELECT 1 FROM harness_health_recovery_schedules WHERE holdId=? AND status='pending' "
                                    "AND dueAt>=?", (hold[0][0], int(time.time() * 1000) + 60000)), 180, 2)
            schedule = g.db("SELECT cycleId,status,dueAt FROM harness_health_recovery_schedules WHERE holdId=?",
                            (hold[0][0],)) if hold else []
            w.log("hold before retry now", hold, schedule)
            model(False)
            ran_before = engine_checks()
            tapped = int(time.time() * 1000)
            step(R, "relay.named_account", lambda: ruling_check("relay.named_account", rid2, new, label=RETRY_LABEL))
            step(R, "relay.retry_started", lambda: retry_started(rid2, hold, schedule, tapped, ran_before))
            step(R, "relay.retry_resumed", lambda: retry_resumed(tapped, ran_before))
        else:
            for op in RELAY_REQUIRED[6:]:
                R.skip(op, "not attempted: nothing was sent on the named account")
    finally:
        g.stop()
        fake.terminate()


# A thread value no part of the route may trim, parse as a flag or change.
THREAD = "--Thread  a=b ☃\nline two "
THREADS_REQUIRED = ["send.thread", "revise.thread", "progress.thread", "answer.thread", "settle.thread"]


def threads(g):
    """--thread reaches the Server as given, and no revise, Progress update or answer drops it. A send
    without --thread reports the thread the Server assigned, and the Agent's reminder to pass it on, at
    the top level of its result; a send with --thread reports neither."""
    R = g.R

    def kept(op, item, changed, what):
        got = (g.item(item)[0].get("message") or {}).get("thread")
        R.check(op, changed and got == THREAD, f"{what}: changed={changed} server thread={got!r}")

    def assigned(op, d, changed, what):
        # Tightbeam copies the Agent's thread and thread_reminder unchanged. A Server that assigns no
        # thread (before 0.2.95) stores none, and then the result carries neither; an Agent before 0.2.52
        # does not report the assigned thread, so the result misses the one the Server stored.
        # The person's read hides a thread while its message is alone in it, so read it as the sender.
        got = ((parse(g.cli("message-get", "--item-id", d.get("messageId"))[1]) or {}).get("message") or {}).get("thread") if changed else None
        out, reminder = d.get("thread"), d.get("thread_reminder")
        ok = changed and out == got and (reminder is None if got is None else isinstance(reminder, str) and got in reminder)
        R.check(op, ok, f"{what}: changed={changed} server thread={got!r} result thread={out!r} thread_reminder={reminder!r}"
                        f" (Server {R.versions.get('server')}, Agent {R.versions.get('agent')})")

    ok, d, raw = g.send("--type", "request", "--title", "threaded", "--choices-json", CHOICES, "--thread", THREAD)
    item = d.get("messageId")
    kept("send.thread", item, ok, "request" + ("" if ok else " " + raw))
    R.check("send.thread", ok and "thread" not in d and "thread_reminder" not in d,
            f"request with --thread: result keys thread={'thread' in d} thread_reminder={'thread_reminder' in d}")
    ok, d, raw = g.send("--type", "fyi", "--title", "unthreaded")
    assigned("send.thread", d, ok, "fyi without --thread" + ("" if ok else " " + raw))
    if needs(R, ["revise.thread"], "the request with a thread", item):
        rc, d, raw = g.tb("harklight-revise", "--message", item, "--base-revision", "1", "--title", "threaded, revised")
        title = (g.item(item)[0].get("message") or {}).get("title")
        kept("revise.thread", item, rc == 0 and title == "threaded, revised", f"revise rc={rc}" + ("" if rc == 0 else " " + raw))
    if needs(R, ["answer.thread"], "the request with a thread", item):
        rc, d, raw = g.person("answer", "--item-id", item, "--request-revision", "2", "--choice", "choice-1")
        state = (g.item(item)[0].get("terminal") or {}).get("state")
        kept("answer.thread", item, rc == 0 and state == "answered", f"answer rc={rc} state={state}" + ("" if rc == 0 else " " + raw))
    ok, d, raw = g.send("--type", "progress", "--title", "threaded progress", "--progress", "10", "--progress-stage", "Build", "--thread", THREAD)
    item = d.get("messageId")
    kept("send.thread", item, ok, "progress" + ("" if ok else " " + raw))
    if needs(R, ["progress.thread"], "the Progress message with a thread", item):
        rc, d, raw = g.tb("harklight-progress", "--message", item, "--percent", "50", "--stage", "Verification")
        pct = ((g.item(item)[0].get("message") or {}).get("progress") or {}).get("percent")
        kept("progress.thread", item, rc == 0 and pct == 50, f"update rc={rc}" + ("" if rc == 0 else " " + raw))
    with g.w.proxy:
        ok, d, raw = g.send("--type", "fyi", "--title", "lost threaded send", "--body", BIG, "--thread", THREAD)
    first, op = d.get("outcome"), d.get("opId")
    if needs(R, ["settle.thread"], "the send with a lost response", op):
        rc, d, raw = g.tb("harklight-settle", "--op-id", op)
        kept("settle.thread", d.get("messageId"), first == "outcome_unknown" and rc == 0 and d.get("outcome") == "committed",
             f"send with lost response: first={first}, settle rc={rc} outcome={d.get('outcome')}" + ("" if rc == 0 else " " + raw))
    with g.w.proxy:
        ok, d, raw = g.send("--type", "fyi", "--title", "lost unthreaded send", "--body", BIG)
    first, op = d.get("outcome"), d.get("opId")
    if needs(R, ["settle.thread"], "the send without --thread with a lost response", op):
        rc, d, raw = g.tb("harklight-settle", "--op-id", op)
        assigned("settle.thread", d, first == "outcome_unknown" and rc == 0 and d.get("outcome") == "committed",
                 f"send without --thread with lost response: first={first}, settle rc={rc} outcome={d.get('outcome')}" + ("" if rc == 0 else " " + raw))


def scenario_threads(w):
    g = Gateway(w, "threads")
    g.start()
    try:
        g.setup_org()
        step(g.R, "send.thread", lambda: threads(g))
    finally:
        g.stop()


DISPLAY_NAMES_REQUIRED = ["display_name.sessions", "display_name.override", "display_name.unnamed",
                          "display_name.settle"]


def scenario_display_names(w):
    g = Gateway(w, "display-names")
    g.start()
    try:
        g.setup_org()
        second_name = "Release Coordinator"
        second_key, second_dir = g.spawn(second_name, "release-coordinator")

        def readback(item):
            row, _ = g.item(item)
            assert row, "the recipient could not read the item"
            return row.get("sender"), (row.get("message") or {}).get("display_name")

        def send(title, *args, session_dir=None):
            ok, result, raw = g.send("--type", "fyi", "--title", title, *args, session_dir=session_dir)
            assert ok and result.get("messageId"), raw
            return result["messageId"]

        first = readback(send("First message"))
        second = readback(send("Second message", session_dir=second_dir))
        g.R.check("display_name.sessions", first == (SENDER, "compat receiver") and second == (SENDER, second_name),
                  f"recipient (sender, message.display_name): {first!r}, {second!r}")

        overridden = readback(send("One-off message", "--display-name", "Release Desk"))
        g.R.check("display_name.override", overridden == (SENDER, "Release Desk"),
                  f"recipient (sender, message.display_name): {overridden!r}")

        rc, out, err = g.cli("send", "--session", "new", "--sender-id", SENDER, "--type", "fyi",
                             "--title", "Historical message without a display name")
        item = next((frame["item_id"] for frame in json_lines(out) if frame.get("item_id")), None)
        assert rc == 0 and item, err[-300:]
        unnamed = readback(item)
        g.R.check("display_name.unnamed", unnamed == (SENDER, None),
                  f"recipient (sender, message.display_name): {unnamed!r}")

        with g.w.proxy:
            ok, pending, raw = g.send("--type", "fyi", "--title", "Send before rename", "--body", BIG,
                                      session_dir=second_dir)
        op = pending.get("opId")
        assert not ok and pending.get("outcome") == "outcome_unknown" and op, raw
        rc, _, err = g.admin("session-rename", "--session", second_key, "--display-name", "Renamed Coordinator")
        assert rc == 0, err[-300:]
        rc, settled, raw = g.tb("harklight-settle", "--op-id", op, session_dir=second_dir)
        assert rc == 0 and settled.get("outcome") == "committed", raw
        after_rename = readback(settled["messageId"])
        prepared = g.db("SELECT json_extract(payload, '$.request.prepared.message.display_name') "
                        "FROM harklight_send_operations WHERE opId=?", (op,))
        g.R.check("display_name.settle", after_rename == (SENDER, second_name) and prepared == [(second_name,)],
                  f"prepared display name: {prepared!r}, settled recipient fields: {after_rename!r}")
    finally:
        g.stop()


# Opt-in released-package qualification. Do not substitute a development Agent
# or infer support from a version number; the input provenance is recorded by World.
MEMENTOS_REQUIRED = ["mementos.send", "mementos.progress_send", "mementos.legacy",
                     "mementos.revise.keep", "mementos.revise.replace", "mementos.revise.clear",
                     "mementos.progress.keep", "mementos.progress.replace", "mementos.progress.clear",
                     "mementos.account", "mementos.agent_read", "mementos.person_hidden",
                     "mementos.revise.metadata_replace", "mementos.revise.metadata_empty",
                     "mementos.revise.metadata_clear", "mementos.progress.metadata_replace",
                     "mementos.progress.metadata_empty", "mementos.progress.metadata_clear",
                     "mementos.person_unchanged", "mementos.seen", "mementos.conversation_entries",
                     "mementos.person_browser", "mementos.person_feed", "mementos.person_feed_live",
                     "mementos.bundled_agent"]


def scenario_mementos(w, updates=("revise", "progress")):
    assert w.fixture, "mementos requires the released Server --stack-fixture for browser sign-in"
    g = Gateway(w, "mementos", accounts=True)
    R = g.R
    import hashlib
    bundled = f"{w.tb_dir}/libexec/harklight-agent"
    with open(bundled, "rb") as f:
        bundled_hash = hashlib.file_digest(f, "sha256").hexdigest()
    with open(w.agent, "rb") as f:
        supplied_hash = hashlib.file_digest(f, "sha256").hexdigest()
    R.versions["bundled_agent_sha256"] = bundled_hash
    R.versions["agent_binary_sha256"] = supplied_hash
    R.check("mementos.bundled_agent", bundled_hash == supplied_hash,
            "actual untouched bundled Agent matches the verified released input")
    assert bundled_hash == supplied_hash, "mementos needs the actual matching bundled Agent"
    initial = [" topline:example ", "Case", "Case", "", "snow ☃", "line\nbreak"]

    # Agent-classified enrollment cannot observe the person feed.
    class PersonBrowser(OwnerBrowser):
        def request(self, path, body=None):
            status, data = self.exchange(path, body)
            assert status in (200, 204), f"person browser HTTP {status}"
            return json.loads(data) if data else {}

        def item(self, item):
            return self.request(f"/v2/items/{item}")

        def entries(self, item):
            return self.request(f"/v2/items/{item}/entries")

        def head(self):
            # A seeded person's log need not retain revision zero. The public
            # snapshot contract starts the feed at the first inbox page's rev,
            # after consuming every page of that snapshot.
            from urllib.parse import quote
            page = self.request("/v2/inbox")
            position = page["rev"]
            while page.get("next_page"):
                page = self.request("/v2/inbox?page=" + quote(page["next_page"], safe=""))
            return position

        def changes(self, position):
            changes = []
            while True:
                batch = self.request(f"/v2/changes?after={position}")
                changes.extend(batch["changes"])
                position = batch["rev"]
                if not batch["more"]:
                    return position, changes

    def hidden(value):
        if isinstance(value, dict):
            return "mementos" not in value and all(hidden(v) for v in value.values())
        return not isinstance(value, list) or all(hidden(v) for v in value)

    def read(item, account):
        env = g.hlenv if account is None else w.hl_env(f"{g.d}/identity2", f"{g.d}/state2", w.ports["proxy"])
        rc, out, err = w.run([g.agent, "message-get", "--item-id", item], env=env)
        data = parse(out)
        R.check("mementos.agent_read", rc == 0 and isinstance(data, dict), f"agent read rc={rc}")
        return data or {}

    def check(item, account, expected, operation):
        data = read(item, account)
        actual = (data.get("message") or {}).get("message", {}).get("mementos")
        R.check(operation, actual == expected, f"agent-visible exact ordered strings match={actual == expected}")
        person, entries = person_browser.item(item), person_browser.entries(item)
        R.check("mementos.person_hidden", hidden(person) and hidden(entries), "browser person item/entries omit mementos")
        return data

    g.start()
    try:
        g.setup_org()
        person_browser = PersonBrowser(w)
        R.check("mementos.person_browser", bool(person_browser.cookie), "genuine browser session established")
        for account in [None, "second"]:
            select = [] if account is None else ["--account", account]
            flags = [part for value in initial for part in ["--memento", value]]
            for update in updates:
                send = ["--type", "fyi"] if update == "revise" else ["--progress", "10", "--progress-stage", "Build"]
                ok, sent, raw = g.send(*send, "--title", "Memento tracking", "--body", "", *select, *flags)
                op = "mementos.send" if update == "revise" else "mementos.progress_send"
                R.check(op, ok, f"send account={account!r}: {raw}")
                if not ok:
                    continue
                item = sent["messageId"]
                saved = g.db("SELECT json_extract(payload,'$.account') FROM harklight_send_operations WHERE opId=?", (sent["opId"],))
                R.check("mementos.account", saved == [(account,)], f"saved account={saved}")
                current = check(item, account, initial, op)
                for mode, extra, expected in [("keep", [], initial), ("replace", ["--memento", "replacement", "--memento", "replacement"], ["replacement", "replacement"]), ("clear", ["--clear-mementos"], [])]:
                    required = ["--base-revision", str((current.get("message") or {}).get("revision")), "--title", "Memento revision"] if update == "revise" else ["--percent", "20", "--stage", "Build"]
                    rc, changed, raw = g.tb(f"harklight-{update}", "--message", item, *select, *required, *extra)
                    label = f"mementos.{update}.{mode}"
                    R.check(label, rc == 0, f"update rc={rc}: {raw}")
                    current = check(item, account, expected, label)
                # Metadata-only updates keep the person's title/report, revision,
                # Seen and conversation entries while advancing the agent revision.
                head_before_seen = person_browser.head()
                person_revision = person_browser.item(item)["item"]["request_revision"]
                person_browser.request(f"/v2/items/{item}/seen", {"request_revision": person_revision})
                head_after_seen, seen_changes = person_browser.changes(head_before_seen)
                seen_item = any(change["kind"] == "item" and change["data"]["item_id"] == item
                                and change["data"].get("seen") is True for change in seen_changes)
                R.check("mementos.person_feed_live", head_after_seen > head_before_seen and seen_item,
                        "same person feed carries the test item's known viewed event")
                before, entries_before = person_browser.item(item), person_browser.entries(item)
                R.check("mementos.seen", before["item"].get("seen") is True,
                        "person Seen established through the pinned viewed endpoint")
                head = head_after_seen
                for mode, extra, expected in [
                        ("metadata_replace", ["--memento", "metadata", "--memento", "metadata"], ["metadata", "metadata"]),
                        ("metadata_empty", ["--memento", ""], [""]),
                        ("metadata_clear", ["--clear-mementos"], [])]:
                    old_revision = (current.get("message") or {}).get("revision")
                    required = ["--base-revision", str(old_revision)] if update == "revise" else []
                    rc, changed, raw = g.tb(f"harklight-{update}", "--message", item, *select, *required, *extra)
                    label = f"mementos.{update}.{mode}"
                    R.check(label, rc == 0, f"metadata-only rc={rc}: {raw}")
                    current = check(item, account, expected, label)
                    R.check(label, (current.get("message") or {}).get("revision") == old_revision + 1,
                            "agent revision advanced once")
                    after, entries_after = person_browser.item(item), person_browser.entries(item)
                    context = f"account={account!r} update={update} mode={mode}"
                    R.check("mementos.person_unchanged", after == before,
                            "person item fields including request_revision/title/report unchanged; " + context +
                            ("" if after == before else " diff=" + json.dumps({"before": before, "after": after}, ensure_ascii=False)))
                    R.check("mementos.seen", after["item"].get("seen") is True, "metadata edit preserves Seen")
                    R.check("mementos.conversation_entries", entries_after == entries_before,
                            "no conversation entry added by metadata edit; " + context +
                            ("" if entries_after == entries_before else " diff=" + json.dumps({"before": entries_before, "after": entries_after}, ensure_ascii=False)))
                    batch = person_browser.request(f"/v2/changes?after={head}")
                    quiet = batch["rev"] == head and batch["changes"] == [] and not batch["more"]
                    R.check("mementos.person_feed", quiet,
                            "person feed head unchanged and no change emitted; " + context +
                            ("" if quiet else " diff=" + json.dumps({"before_head": head, "after": batch}, ensure_ascii=False)))
            if "revise" in updates:
                ok, sent, raw = g.send("--type", "fyi", "--title", "Legacy omission", *select)
                data = read(sent["messageId"], account) if ok else {}
                R.check("mementos.legacy", ok and (data.get("message") or {}).get("message", {}).get("mementos") in (None, []), f"legacy omission sent={ok}")
    finally:
        g.stop()



ASK_REQUIRED = ["ask.send", "ask.revise", "ask.answer", "ask.progress", "ask.close", "ask.settle"]


def asks(g):
    R = g.R
    ask = "--Summarize the request  ☃\nInclude the second step "

    def check(op, item, changed, detail):
        message = (g.item(item)[0].get("message") or {}) if item else {}
        R.check(op, changed and message.get("ask") == ask, f"{detail}: server ask={message.get('ask')!r}")

    ok, sent, raw = g.send("--type", "request", "--title", "Request", "--choices-json", CHOICES, "--ask", ask)
    item = sent.get("messageId")
    check("ask.send", item, ok, raw)
    if needs(R, ["ask.revise", "ask.answer"], "the request with an ask", item):
        rc, _, raw = g.tb("harklight-revise", "--message", item, "--base-revision", "1", "--title", "Revised request")
        title = (g.item(item)[0].get("message") or {}).get("title")
        check("ask.revise", item, rc == 0 and title == "Revised request", raw)
        rc, _, raw = g.person("answer", "--item-id", item, "--request-revision", "2", "--choice", "choice-1")
        state = (g.item(item)[0].get("terminal") or {}).get("state")
        check("ask.answer", item, rc == 0 and state == "answered", raw)

    ok, sent, raw = g.send("--type", "progress", "--title", "Progress", "--progress", "10", "--progress-stage", "Build", "--ask", ask)
    item = sent.get("messageId")
    if needs(R, ["ask.progress", "ask.close"], "the Progress message with an ask", item):
        rc, _, raw = g.tb("harklight-progress", "--message", item, "--percent", "50", "--stage", "Verification")
        progress = (g.item(item)[0].get("message") or {}).get("progress") or {}
        check("ask.progress", item, rc == 0 and progress.get("percent") == 50, raw)
        rc, _, raw = g.tb("harklight-retract", "--message", item)
        state = (g.item(item)[0].get("terminal") or {}).get("state")
        check("ask.close", item, rc == 0 and state == "retracted", raw)

    with g.w.proxy:
        _, sent, raw = g.send("--type", "fyi", "--title", "Lost send response", "--body", BIG, "--ask", ask)
    outcome, op_id = sent.get("outcome"), sent.get("opId")
    if needs(R, ["ask.settle"], f"the send with a lost response ({raw})", op_id):
        rc, settled, raw = g.tb("harklight-settle", "--op-id", op_id)
        check("ask.settle", settled.get("messageId"),
              outcome == "outcome_unknown" and rc == 0 and settled.get("outcome") == "committed", raw)


def scenario_asks(w):
    g = Gateway(w, "asks")
    g.start()
    try:
        g.setup_org()
        step(g.R, "ask.send", lambda: asks(g))
    finally:
        g.stop()

LONG = {"quiet-conversations": (QUIET_REQUIRED, scenario_quiet), "shared-feed": (SHARED_REQUIRED, scenario_shared),
        "agent-stderr": (STDERR_REQUIRED, scenario_agent_stderr),
        "setup-naming": (SETUP_NAMING_REQUIRED, scenario_setup_naming)}
LONG["direct-sends"] = (DIRECT_REQUIRED, scenario_direct)
LONG["direct-service"] = (DIRECT_SERVICE_REQUIRED, scenario_direct_service)
LONG["pending-answer"] = (PENDING_ANSWER_REQUIRED, scenario_pending_answer)
LONG["briefing-lifecycle"] = (BRIEFING_LIFECYCLE_REQUIRED, scenario_briefing_lifecycle)
LONG["refused-receipt"] = (REFUSED_RECEIPT_REQUIRED, scenario_refused_receipt)
LONG["threads"] = (THREADS_REQUIRED, scenario_threads)
LONG["asks"] = (ASK_REQUIRED, scenario_asks)
LONG["display-names"] = (DISPLAY_NAMES_REQUIRED, scenario_display_names)
LONG["accounts"] = (ACCOUNTS_REQUIRED, scenario_accounts)
LONG["decision-relay"] = (RELAY_REQUIRED, scenario_decision_relay)
LONG["mementos"] = (MEMENTOS_REQUIRED, scenario_mementos)
LONG["mementos-progress"] = (
    [op for op in MEMENTOS_REQUIRED if not op.startswith("mementos.revise.")
     and op not in ("mementos.send", "mementos.legacy")],
    lambda w: scenario_mementos(w, ("progress",)))


# ---------------------------------------------------------------- Agent upgrade as its own scenario
def scenario_agent_upgrade(w):
    """The in-place upgrade from --baseline-agent-binary to --agent-binary and back, run on its own so a
    cell testing the previous Agent can run it with the current Agent as the upgrade target."""
    if not w.baseline:
        for op in UPGRADE_REQUIRED:
            w.R.skip(op, "not attempted: no --baseline-agent-binary to upgrade from")
        return
    scenario_upgrade(w)


LONG["agent-upgrade"] = (UPGRADE_REQUIRED, scenario_agent_upgrade)


# ---------------------------------------------------------------- incompatibility reporting
# A version no Tightbeam release names in its compatibility statement. It is above 0.2.4, the oldest
# Agent the listener passes --on-expired to, so the gateway listens exactly as it does for the real one.
UNTESTED_AGENT_VERSION = "9.9.9"
UNTESTED_NOTICE = "Harklight Agent compatibility heads-up"
INCOMPATIBILITY_REPORT = "Harklight incompatibility report"
# A stopped listener is reported to the conversation's receiver this long after it stopped.
OUTAGE_NOTICE_S = 10 * 60
# Shown if the default listener's untested-Agent notice is missing again.
DEFAULT_LISTENER_GAP = ("the default per-conversation listener did not ask the Agent its version, so it could not tell Main "
                        "the Agent is untested; the fix (PR #1655, work item wi_121753a8) is on main, so a Tightbeam "
                        "release without it fails here until a release contains it")
REFUSAL = re.compile(r"unexpected argument '--[\w-]+' found")
INCOMPATIBILITY_REQUIRED = ["incompat.untested_notice", "incompat.untested_notice_default", "incompat.untested_unblocked",
                            "incompat.mismatch_report", "incompat.mismatch_refusal"]


def seed_main(g):
    """Both reports go to the organization's Main, which a scratch org has only once a device seeds it, as
    `tightbeam setup` does. Pairs a device as the user "compat" before any user exists, so that user is
    the first, admin user; call it after start() and before setup_org(). Returns a function that seeds
    Main once the org has a model to give it, and returns Main's session key."""
    import urllib.error
    import urllib.request
    base = f"http://127.0.0.1:{g.w.ports['gateway']}"

    def post(path, token=None, **body):
        headers = {"Content-Type": "application/json", **({"Authorization": f"Bearer {token}"} if token else {})}
        request = urllib.request.Request(base + path, data=json.dumps(body).encode(), method="POST", headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return response.status, json.loads(response.read() or b"{}")
        except urllib.error.HTTPError as e:
            return e.code, parse(e.read().decode()) or {}

    status, paired = post("/api/setup/device", deviceId=f"compat-{g.name}", claimedName="compat")
    if status != 200 or paired.get("userId") != "compat":
        raise RuntimeError(f"pairing the Main device returned HTTP {status} {(paired.get('error') or {}).get('code')} user={paired.get('userId')}")

    def main_session():
        status, seeded = post("/api/setup/main-session", paired["token"])
        if status != 200 or not seeded.get("sessionKey"):
            raise RuntimeError(f"seeding Main returned HTTP {status} {(seeded.get('error') or {}).get('code')}")
        return seeded["sessionKey"]
    return main_session


def report_wakes(g, prefix):
    """(sessionKey, class, prompt) of every wake whose id starts with prefix."""
    return g.db("SELECT sessionKey, class, prompt FROM wakes WHERE wakeId LIKE ?1 ORDER BY createdAt", (prefix + "%",))


def transcript_text(g, key):
    env = g.w.base_env(TIGHTBEAM_BASE_DIR=g.base)
    rc, out, err = g.w.run([g.w.TB, "transcript", "--session", key, "--limit", "200", "--format", "text", "--as-user", "compat"], env=env)
    return out


def incompatibility_gateway(w, name, wrapper, flags=()):
    """A gateway whose installed Agent is the wrapper, with a pi Main on the fake model to receive reports."""
    g = Gateway(w, name, flags=["TIGHTBEAM_DEFAULT_HARNESS=pi", "TIGHTBEAM_DEFAULT_MODEL=fake/echo", *flags])
    path = f"{g.d}/{name}-harklight-agent"
    with open(path, "w") as f:
        f.write(wrapper)
    os.chmod(path, 0o755)
    return g, path


def untested_agent(w, name, notice_op, flags=()):
    """The installed Agent reports a version outside the compatibility statement. The real Agent under test
    does all the work; only its answer to --version differs. Main hears of it once, as an FYI, and the
    conversation works throughout, across a gateway restart that asks the Agent its version again.
    Run once with the listener's defaults and once with the shared feed, each with its own notice row."""
    g, untested = incompatibility_gateway(w, name, f"""#!/bin/bash
if [[ "$*" == --version ]]; then echo 'harklight-agent {UNTESTED_AGENT_VERSION}'; exit 0; fi
exec '{w.agent}' "$@"
""", flags)
    R = g.R
    g.use(untested)
    g.start()
    try:
        main_session = seed_main(g)
        g.setup_org()
        main = main_session()
        ok, d, raw = g.send("--type", "request", "--title", "untested agent", "--body", "pick", "--choices-json", CHOICES, "--reply")
        h, item = d.get("handle"), d.get("messageId")
        R.check("incompat.untested_unblocked", ok, f"request sent through the untested Agent: outcome={d.get('outcome')}" + ("" if ok else " " + raw))
        g.wait(lambda: report_wakes(g, "w_harklight_agent_untested_"), 120)
        chat_roundtrip(g, h, item, "incompat.untested_unblocked")
        g.stop()
        g.start()
        chat_roundtrip(g, h, item, "incompat.untested_unblocked")
        terminal_roundtrip(g, h, item, "applied", ["--choice", "choice-1"], "incompat.untested_unblocked")
        time.sleep(10)
        probes = len(g.calls(r"^--version$"))
        notices = report_wakes(g, "w_harklight_agent_untested_")
        # The restart asks the Agent its version again, so one notice means one per Agent, not one per probe.
        R.check(notice_op, probes >= 2 and len(notices) == 1 and notices[0][0] == main and notices[0][1] == "fyi"
                and f"harklight-agent {UNTESTED_AGENT_VERSION}" in (notices[0][2] or "") and "nothing was stopped" in (notices[0][2] or ""),
                f"untested Agent notices={len(notices)}, to Main={[n[0] == main for n in notices]}, classes={[n[1] for n in notices]}, "
                f"version probes={probes}, first={(notices[0][2] or '')[:300] if notices else None}"
                + (f"; {DEFAULT_LISTENER_GAP}" if notice_op == "incompat.untested_notice_default" and not notices else ""))
        reports = report_wakes(g, "w_harklight_incompatible_")
        R.check(notice_op, not reports, f"no incompatibility report for an Agent that works: reports={len(reports)}")
    finally:
        g.stop()


def listener_mismatch(w):
    """The installed Agent is replaced by one whose listen command does not speak the protocol this
    Tightbeam uses: listen runs the real Agent 0.1.16 (--mismatch-agent-binary), which refuses the
    listener's flags, while every other command and --version still run the Agent under test. A
    conversation opened before the swap stops listening when the gateway restarts. Main gets one
    incompatibility report naming the refusal, and the conversation's receiver gets the Agent's own
    refusal text in its stopped-listening notice."""
    R = w.R
    old = w.a.mismatch_agent_binary and os.path.abspath(w.a.mismatch_agent_binary)
    if not old:
        for op in ("incompat.mismatch_report", "incompat.mismatch_refusal"):
            R.skip(op, "not attempted: no --mismatch-agent-binary")
        return
    g, mismatched = incompatibility_gateway(w, "incompat-mismatch", f"""#!/bin/bash
if [[ "$1" == listen ]]; then exec '{old}' "$@"; fi
exec '{w.agent}' "$@"
""")
    g.start()
    try:
        main_session = seed_main(g)
        g.setup_org()
        main = main_session()
        ok, d, raw = g.send("--type", "request", "--title", "mismatched listener", "--body", "pick", "--reply")
        h, item = d.get("handle"), d.get("messageId")
        if not needs(R, ["incompat.mismatch_report", "incompat.mismatch_refusal"], "the request to listen on", h, item):
            return
        R.check("incompat.mismatch_report", ok and bool(g.wait(lambda: g.listeners(), 60)), f"listening before the swap: outcome={d.get('outcome')}")
        g.stop()
        g.use(mismatched)
        started = time.time()
        g.start()
        reports = g.wait(lambda: report_wakes(g, "w_harklight_incompatible_"), 240, 5)
        time.sleep(60)  # the listener keeps retrying; each attempt is the same outage
        reports = report_wakes(g, "w_harklight_incompatible_")
        prompt = (reports[0][2] or "") if reports else ""
        agent_line = f"Agent: harklight-agent {R.versions['agent']} at "  # the version, not "version unknown"
        R.check("incompat.mismatch_report",
                len(reports) == 1 and reports[0][0] == main and reports[0][1] == "blocker" and prompt.startswith(INCOMPATIBILITY_REPORT)
                and "the Agent did not recognize a command or flag" in prompt and bool(REFUSAL.search(prompt)) and h in prompt
                and agent_line in prompt,
                f"incompatibility reports={len(reports)}, to Main={[r[0] == main for r in reports]}, classes={[r[1] for r in reports]}, "
                f"names Agent {R.versions['agent']}={agent_line in prompt}, first={prompt[:400]}")
        notice = f"w_harklight_notice_recovery_{h}"
        wait_s = max(0, started + OUTAGE_NOTICE_S - time.time()) + 180
        notices = g.wait(lambda: report_wakes(g, notice), wait_s, 15)
        text = (notices[0][2] or "") if notices else ""
        R.check("incompat.mismatch_refusal", len(notices) == 1 and notices[0][0] == g.key and bool(REFUSAL.search(text)),
                f"stopped-listening notices to the receiver={len(notices)}, to the receiver={[n[0] == g.key for n in notices]}, text={text[:400]}")
        seen = g.wait(lambda: REFUSAL.search(transcript_text(g, g.key)), 120, 10)
        R.check("incompat.mismatch_refusal", bool(seen), f"the Agent's refusal reached the receiving session's transcript: {seen.group(0) if seen else None}")
    finally:
        g.stop()


def scenario_incompatibility(w):
    step(w.R, "incompat.untested_notice_default", lambda: untested_agent(w, "incompat-untested", "incompat.untested_notice_default"))
    step(w.R, "incompat.untested_notice", lambda: untested_agent(w, "incompat-untested-shared", "incompat.untested_notice",
                                                                 ["TIGHTBEAM_HARKLIGHT_SHARED_FEED=true"]))
    step(w.R, "incompat.mismatch_report", lambda: listener_mismatch(w))


LONG["incompatibility"] = (INCOMPATIBILITY_REQUIRED, scenario_incompatibility)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tightbeam-package", required=True, help="tightbeam-*-linux-x86_64-*.tgz")
    ap.add_argument("--agent-binary", required=True, help="harklight-agent under test")
    ap.add_argument("--server-tarball", required=True, help="harklight-server-*-linux-x86_64.tar.gz")
    ap.add_argument("--out", required=True)
    ap.add_argument("--legacy-dir", help="old releases (fetch.sh --legacy) used to create protocol-0.1 messages")
    ap.add_argument("--baseline-agent-binary", help="also run the in-place upgrade from this Agent, and back")
    ap.add_argument("--standalone-agent-binary", help="the person's own harklight-agent that the accounts scenario sets up beside Tightbeam (default: --agent-binary)")
    ap.add_argument("--person-binary", help="Agent used to act as the person (default: the one under test; needs the person commands)")
    ap.add_argument("--pi-prefix", help="existing npm prefix that already has the pi CLI")
    ap.add_argument("--sender-prefix", default="", help="prefix for the sender ids the run uses, e.g. app:tightbeam-e2e/<run-id>/ (senders become <prefix>compat and <prefix>legacy)")
    ap.add_argument("--stack-fixture", help="Harklight's e2e stack fixture (fixtures/e2e-stack/stack from a Server release) to bring the Server up with, instead of this harness's own bring-up")
    ap.add_argument("--mismatch-agent-binary", help="an old Agent (0.1.x) whose listen command refuses the flags this Tightbeam passes; the incompatibility scenario runs listen with it")
    ap.add_argument("--only", help="comma-separated scenarios (debugging; the run then cannot pass)")
    ap.add_argument("--scenario", choices=sorted(LONG), help="run only this opt-in scenario (setup-naming, mementos, accounts and decision-relay require --stack-fixture)")
    a = ap.parse_args()
    if a.sender_prefix:
        global SENDER, LEGACY_SENDER
        SENDER, LEGACY_SENDER = f"{a.sender_prefix}compat", f"{a.sender_prefix}legacy"
    if os.path.exists(a.out) and os.listdir(a.out):
        sys.exit("--out must be a new or empty directory")
    os.makedirs(a.out, exist_ok=True)
    w = World(a)
    w.R.w_log = w.log
    scenarios = [("default", lambda: scenario_default(w)), ("optin", lambda: scenario_optin(w)), ("pending", lambda: scenario_pending(w)),
                 ("legacy-default", lambda: scenario_legacy(w, "legacy-default", [], "message_get.sender_message")),
                 ("legacy-matching", lambda: scenario_legacy(w, "legacy-matching", OPTIN[:2], "message_get.sender_message_item_id_matching"))]
    if w.baseline:
        scenarios.append(("upgrade", lambda: scenario_upgrade(w)))
    if a.only:
        scenarios = [s for s in scenarios if s[0] in a.only.split(",")]
    if a.scenario:
        required, long_scenario = LONG[a.scenario]
        w.R.required = ["setup"] + required
        scenarios = [(a.scenario, lambda: long_scenario(w))]
    signal.signal(signal.SIGTERM, lambda *x: sys.exit(143))
    try:
        try:
            w.prepare()
            w.R.check("setup", True, "Server, accounts, fake model and pi CLI ready")
        except Exception as e:
            w.log(traceback.format_exc())
            w.R.check("setup", False, f"{type(e).__name__}: {e}")
        else:
            for name, fn in scenarios:
                print(f"COMPAT SCENARIO {name}", flush=True)
                try:
                    fn()
                except Exception as e:
                    w.log(traceback.format_exc())
                    w.R.scope = name
                    w.R.check("setup", False, f"scenario aborted: {type(e).__name__}: {e}")
    finally:
        w.cleanup()
        w.R.write()
    rows = w.R.operations()
    bad = [r for r in rows if r["status"] != "pass"]
    print(f"COMPAT SUMMARY operations={len(rows)} passed={len(rows) - len(bad)} failed={sum(r['status'] == 'fail' for r in rows)} not_run={sum(r['status'] == 'not_run' for r in rows)}")
    for r in bad:
        print(f"COMPAT RESULT {r['name']} {r['status'].upper()} {r['detail'][:400]}")
    sys.exit(0 if w.R.passed() else 1)


if __name__ == "__main__":
    main()
