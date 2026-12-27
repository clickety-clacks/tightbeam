#!/usr/bin/env python3
"""Check the exact packaged gateway using only its ordinary HTTP listener."""
from pathlib import Path
import errno
import hashlib
import json
import os
import re
import secrets
import shutil
import signal
import sqlite3
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.request
from urllib.error import HTTPError
from urllib.parse import quote
from contextlib import closing, contextmanager
from http.server import BaseHTTPRequestHandler, HTTPServer

LOOPBACK = "127.0.0.1"


class SmokeError(Exception):
    pass


def observe(args):
    return subprocess.run(args, text=True, capture_output=True, timeout=10)


def linux_listener_ports(pid):
    sockets = set()
    for fd in Path(f"/proc/{pid}/fd").iterdir():
        try:
            target = os.readlink(fd)
        except FileNotFoundError:
            continue
        if target.startswith("socket:["):
            sockets.add(target[8:-1])
    ports = set()
    for family in ("tcp", "tcp6"):
        table = Path(f"/proc/{pid}/net/{family}")
        if family == "tcp6" and not table.exists():
            continue
        for line in table.read_text().splitlines()[1:]:
            fields = line.split()
            if fields[3] == "0A" and fields[9] in sockets:
                ports.add(int(fields[1].rsplit(":", 1)[-1], 16))
    return ports


_lsof_warnings_seen = set()


def lsof_errors(stderr):
    """Split lsof stderr into its own warnings and anything else.

    lsof reports file systems it cannot stat (for example a mount under
    another user's home) as "lsof: WARNING: ..." plus indented continuation
    lines. Those concern other files, not the sockets selected with -p and
    -i, so they are accepted. Only their number is logged, so a public log
    shows no host paths. Any other output is an error.
    """
    errors, in_warning = [], False
    for line in stderr.splitlines():
        if line.startswith("lsof: WARNING:"):
            in_warning = True
            if line not in _lsof_warnings_seen:
                _lsof_warnings_seen.add(line)
                print(f"gateway-smoke: accepted {len(_lsof_warnings_seen)} distinct lsof warning(s)",
                      file=sys.stderr)
        elif in_warning and line[:1].isspace():
            continue
        elif line.strip():
            in_warning = False
            errors.append(line)
    return errors


def redact_homes(text):
    return re.sub(r"/(Users|home)/[^/\s:;]+", r"/\1/<user>", text)


def listeners(pid, port, lsof):
    if sys.platform == "linux":
        ports = linux_listener_ports(pid)
    else:
        result = observe([lsof, "-nP", "-a", "-p", str(pid), "-iTCP", "-sTCP:LISTEN", "-Fn"])
        errors = lsof_errors(result.stderr)
        if result.returncode not in (0, 1) or errors:
            detail = redact_homes("; ".join(errors))[:500] or "no error output"
            raise SmokeError(
                f"cannot inspect test process listeners (lsof exit {result.returncode}: {detail})")
        ports = {int(line.rsplit(":", 1)[-1]) for line in result.stdout.splitlines()
                 if line.startswith("n")}
    if ports - {port}:
        raise SmokeError("test gateway owns an extra TCP listener")
    return port in ports


def check_epmd(package, gateway_pid, lsof):
    result = observe(["ps", "-axo", "pid=,ppid=,pgid=,comm="])
    if result.returncode != 0:
        raise SmokeError("cannot inspect test host processes")
    processes = {}
    for line in result.stdout.splitlines():
        pid, parent, group, command = line.strip().split(maxsplit=3)
        processes[int(pid)] = (int(parent), int(group), command)

    for pid, (parent, group, command) in processes.items():
        if Path(command).name != "epmd":
            continue
        ancestor = parent
        while ancestor > 1 and ancestor != gateway_pid and ancestor in processes:
            ancestor = processes[ancestor][0]
        if group == gateway_pid or ancestor == gateway_pid:
            raise SmokeError("test gateway started EPMD")
        if command.startswith(str(package) + "/"):
            raise SmokeError("test package started EPMD")
        if sys.platform == "linux":
            try:
                paths = [os.readlink(f"/proc/{pid}/exe")]
            except (FileNotFoundError, PermissionError):
                continue
        else:
            executable = observe([lsof, "-nP", "-a", "-p", str(pid), "-d", "txt", "-Fn"])
            paths = [line[1:] for line in executable.stdout.splitlines() if line.startswith("n")]
        if any(path.startswith(str(package) + "/") for path in paths):
            raise SmokeError("test package started EPMD")


def kill_group(process):
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.wait(timeout=5)


def epmd_attribution_control(root, lsof):
    # Exercise attribution only. These external processes never listen on a socket.
    standin = root / "tools/epmd"
    normal_binary = root / "tools/smoke-standby"
    subprocess.run(
        ["cc", "-x", "c", "-o", str(standin), "-"],
        input='#include <unistd.h>\nint main(void) { sleep(15); return 0; }\n',
        text=True, capture_output=True, timeout=20, check=True,
    )
    shutil.copyfile(standin, normal_binary)
    normal_binary.chmod(0o700)
    # The two synthetic instances have separate process groups, as on a shared host.
    unrelated = subprocess.Popen([standin], start_new_session=True)
    normal = subprocess.Popen([normal_binary], start_new_session=True)
    try:
        check_epmd(root / "tightbeam", normal.pid, lsof)
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline and unrelated.poll() is None:
            try:
                check_epmd(root / "tightbeam", unrelated.pid, lsof)
            except SmokeError as error:
                if str(error) == "test gateway started EPMD":
                    return
                raise
            time.sleep(0.05)
        raise SmokeError("attributable external EPMD control was accepted")
    finally:
        kill_group(normal)
        kill_group(unrelated)


def packaged_listener_control(gateway, root, env, origin, port, lsof, log, expected):
    # Start the packaged gateway and inject a harmless second loopback socket.
    # The control never enables distribution, starts EPMD or connects to that socket.
    marker = root / "listener-control-ready"
    expression = (
        'spawn(fun() -> {ok, S} = gen_tcp:listen(0, [{ip, {127,0,0,1}}]), '
        'ok = file:write_file(os:getenv("TB_SMOKE_MARKER"), <<>>), '
        'receive smoke_stop -> gen_tcp:close(S) end end).'
    )
    flags = "-eval '" + expression + "'"
    negative_env = dict(env, ERL_AFLAGS=flags, TB_SMOKE_MARKER=str(marker))
    process = subprocess.Popen([gateway, "start"], cwd=root, env=negative_env,
                               stdout=log, stderr=log, start_new_session=True)
    try:
        deadline = time.monotonic() + 75
        while time.monotonic() < deadline and process.poll() is None:
            check_epmd(root / "tightbeam", process.pid, lsof)
            if marker.is_file():
                try:
                    version = ordinary_http(origin, "/version")
                except OSError:
                    pass
                else:
                    if version.get("version") == expected:
                        try:
                            listeners(process.pid, port, lsof)
                        except SmokeError as error:
                            if str(error) == "test gateway owns an extra TCP listener":
                                return
                            raise
                        raise SmokeError("unsafe packaged startup was accepted")
            time.sleep(0.25)
        raise SmokeError("unsafe packaged startup did not reach the passive control")
    finally:
        kill_group(process)


def ordinary_http(origin, path, headers=None, body=None):
    headers = dict(headers or {})
    if body is not None:
        headers["Content-Type"] = "application/json"
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(origin + path, data=data, headers=headers)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(request, timeout=3) as response:
        if response.status != 200:
            raise SmokeError("ordinary HTTP request did not return HTTP 200")
        return json.load(response)


def inventory_control(root):
    archive = root / "forbidden-member.tgz"
    with tarfile.open(archive, "w:gz") as target:
        target.addfile(tarfile.TarInfo("tightbeam/release/releases/COOKIE"))
    result = observe([sys.executable, str(Path(__file__).with_name("extract-payload.py")),
                      "--inventory-only", str(archive)])
    if result.returncode != 1 or result.stderr.strip() != (
        "payload archive refused: forbidden distribution credential member"
    ):
        raise SmokeError("forbidden archive member control did not produce inventory refusal")


def prepare_provider(root, fixture):
    (root / "packaged-smoke-only").touch()
    provider = root / "base/adapters/node_modules"
    adapter = provider / "@agentclientprotocol/claude-agent-acp"
    home = root / "base/homes/packaged-smoke/claude"
    for path in (adapter / "dist/v1", provider / ".bin", home / ".tightbeam"):
        path.mkdir(parents=True, exist_ok=True)
    (adapter / "package.json").write_text(
        '{"name":"@agentclientprotocol/claude-agent-acp","version":"0.120.1"}'
    )
    (adapter / "dist/v1/acp-agent.js").write_text(
        'content: { type: "text", text: lastRefusalExplanation },\n'
        'const findUnsettledTurn = (uuid) => (session.turnQueue ?? []).find((t) => '
        't.promptUuid === uuid && !t.settled);\n'
        'const isAutonomousResult = startedByClaudeCode && '
        '!answersPrompt;\n'
        '// Turn-over is when a title may have landed or become\n'
    )
    # Executable selection resolves the shim and checks its enclosing package.
    executable = adapter / "dist/fixture-acp.js"
    shutil.copyfile(fixture / "fixture-acp.js", executable)
    executable.chmod(0o700)
    (provider / ".bin/claude-agent-acp").symlink_to(executable)


def onboard_provider(root, env, origin, headers):
    params = {
        "provider": "anthropic", "kind": "subscription", "machine": "packaged-smoke",
        "source": "nativeCli",
    }

    def onboard(phase, **extra):
        try:
            response = ordinary_http(origin, "/agent/dispatch", headers, {
                "verb": "onboard", "asProcess": "packaged-smoke",
                "params": dict(params, phase=phase, **extra),
            })
        except HTTPError as error:
            raise SmokeError(f"generated credential onboarding {phase} refused (HTTP {error.code})") from error
        result = response.get("result") if isinstance(response, dict) else None
        if not isinstance(result, dict):
            raise SmokeError(f"generated credential onboarding {phase} did not return a result")
        return result

    lease = onboard("begin")
    lease_id, raw_path = lease.get("leaseId"), lease.get("stagingPath")
    executable = root / "tools/claude"
    if (lease.get("status") != "ready" or not isinstance(lease_id, str) or not lease_id
            or not isinstance(raw_path, str) or lease.get("claudeExecutable") != str(executable)):
        raise SmokeError("generated credential onboarding did not select the smoke CLI and open a lease")
    staging = Path(raw_path)
    login_homes = root / "base/homes/packaged-smoke/claude/.tightbeam/login-homes"
    if (staging.parent != login_homes or staging.name != lease_id
            or staging.resolve(strict=True) != staging or not staging.is_dir()):
        raise SmokeError("generated login directory is outside the private smoke home")

    subprocess.run([executable, "auth", "login", "--claudeai"], cwd=root,
                   env=dict(env, CLAUDE_CONFIG_DIR=str(staging)), check=True, timeout=10)
    if onboard("finish", leaseId=lease_id).get("status") != "onboarded":
        raise SmokeError("generated credential onboarding did not commit")


@contextmanager
def start_gateway(gateway, root, env, port, lsof, log, expected, *, on_start=None):
    process = subprocess.Popen([gateway, "start"], cwd=root, env=env, stdout=log, stderr=log,
                               start_new_session=True)
    origin = f"http://{LOOPBACK}:{port}"
    try:
        if on_start is not None:
            on_start(process.pid)
        deadline = time.monotonic() + 75
        while time.monotonic() < deadline and process.poll() is None:
            check_epmd(root / "tightbeam", process.pid, lsof)
            if listeners(process.pid, port, lsof):
                try:
                    version = ordinary_http(origin, "/version")
                except OSError:
                    pass
                else:
                    break
            time.sleep(0.25)
        else:
            raise SmokeError("test gateway did not become ready")
        if version.get("version") != expected:
            raise SmokeError("test gateway version mismatch")
        pid = subprocess.check_output([gateway, "pid"], cwd=root, env=env,
                                      text=True, timeout=10).strip()
        if pid != str(process.pid):
            raise SmokeError("packaged gateway did not report the observed PID")
        yield origin
        if not listeners(process.pid, port, lsof):
            raise SmokeError("test gateway lost its HTTP listener")
        check_epmd(root / "tightbeam", process.pid, lsof)
        subprocess.run([gateway, "stop"], cwd=root, env=env, stdout=log, stderr=log,
                       timeout=10, check=True)
        if process.wait(timeout=30) != 0:
            raise SmokeError("test gateway did not shut down gracefully")
        check_epmd(root / "tightbeam", process.pid, lsof)
    finally:
        kill_group(process)


def packaged_chat(gateway, root, env, port, lsof, log, expected, org_token):
    fixture = Path(__file__).parent.resolve() / "smoke"
    env = dict(env, TB_PACKAGED_SMOKE_SEED=str(fixture / "seed-chat.exs"))
    prepare_provider(root, fixture)
    # Local eval seeds only the test session. Every Chat request and readback
    # below is against a separately started, normal packaged gateway.
    seed = """
      false = Node.alive?()
      {:ok, _} = Application.ensure_all_started(:tightbeam)
      Code.require_file(System.fetch_env!("TB_PACKAGED_SMOKE_SEED"))
      :ok = Application.stop(:tightbeam)
    """
    subprocess.run([gateway, "eval", seed], cwd=root, env=env, stdout=log, stderr=log,
                   timeout=75, check=True)
    tokenfile = root / "generated-session-token"
    token = tokenfile.read_text()
    tokenfile.unlink()
    chat_headers = {"Authorization": "Bearer " + token, "X-Tightbeam-CLI-Version": expected}
    org_headers = dict(chat_headers, Authorization="Bearer " + org_token)
    path = "/api/sessions/" + quote("agent:packaged-smoke", safe="")
    db = root / "base/state.db"

    def durable_delivery(label):
        with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True, timeout=3)) as connection:
            return connection.execute("""
                SELECT u.id, a.id, t.seq, t.status, u.content, a.content
                  FROM messages u JOIN turns t ON t.messageId = u.id
                  JOIN messages a ON a.replyToMessageId = u.id AND a.role = 'assistant'
                 WHERE u.sessionKey = ? AND u.clientMessageId = ? AND u.role = 'user'
            """, ("agent:packaged-smoke", "c_packaged_smoke_" + label.lower())).fetchone()

    def verify(origin, label, row):
        if row is None or row[3:] != (
            "delivered", f"Generated stock Chat request {label}", f"Generated stand-in response {label}"
        ):
            raise SmokeError("generated Chat was not durably delivered")
        for message_id, content in zip(row[:2], row[4:]):
            message = ordinary_http(origin, path + "/messages/" + quote(message_id, safe=""), chat_headers)
            if content not in json.dumps(message, ensure_ascii=False):
                raise SmokeError("ordinary Chat message readback differs from durable record")
        turn = ordinary_http(origin, f"/api/turns/{row[2]}", chat_headers)
        if "delivered" not in json.dumps(turn):
            raise SmokeError("ordinary Chat turn status was not delivered")

    saved = None
    for label in ("Alpha", "Bravo"):
        with start_gateway(gateway, root, env, port, lsof, log, expected) as origin:
            if saved is not None:
                previous = durable_delivery("Alpha")
                if previous != saved:
                    raise SmokeError("Chat receipt changed on packaged restart")
                verify(origin, "Alpha", previous)
            home = root / "base/homes/packaged-smoke/claude"
            try:
                onboard_provider(root, env, origin, org_headers)
                dispatch = ordinary_http(origin, "/agent/dispatch", org_headers, {
                    "verb": "post", "asUser": "packaged-smoke", "sessionKey": "agent:packaged-smoke",
                    "params": {"content": f"Generated stock Chat request {label}",
                               "clientMessageId": "c_packaged_smoke_" + label.lower(),
                               "deviceId": "packaged-smoke-synthetic"},
                })
                if not isinstance(dispatch, dict) or dispatch.get("error"):
                    raise SmokeError("authenticated Chat submit did not succeed")
                deadline = time.monotonic() + 30
                while time.monotonic() < deadline:
                    row = durable_delivery(label)
                    if row and row[3] == "delivered":
                        break
                    time.sleep(0.25)
                else:
                    raise SmokeError("packaged startup did not return a durable Chat answer")
                verify(origin, label, row)
                saved = row
            finally:
                (home / ".tightbeam/credential.json").unlink(missing_ok=True)
    if (root / "fixture-turns.log").read_text().splitlines() != ["Alpha", "Bravo"]:
        raise SmokeError("generated provider did not receive exactly the two Chat turns")


def packaged_updates(gateway, root, env, port, lsof, log, expected):
    """A fresh installation wakes Main about a newer release, once, by itself."""
    class Feed(BaseHTTPRequestHandler):
        polls = 0

        def do_GET(self):
            body = json.dumps({"tag_name": "v999.0.0+1", "html_url": "https://example.invalid/v999",
                               "draft": False, "prerelease": False}).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            Feed.polls += 1

        def log_message(self, *_args):
            pass

    # A Mac without the Command Line Tools has only stand-ins for git and python3.
    # These refuse the sentinel and pass every other caller through.
    tools, used = root / "updates-tools", root / "updates-tools-used"
    tools.mkdir()
    for name in ("git", "python3", "curl", "jq", "gh"):
        tool = tools / name
        tool.write_text(f"""#!/bin/sh
if [ "${{TIGHTBEAM_AS_PROCESS:-}}" = sentinel:tightbeam/updates ]; then
  echo {name} >> '{used}'
  exit 1
fi
exec '{shutil.which(name) or "/usr/bin/false"}' "$@"
""")
        tool.chmod(0o700)
    base = root / "updates-base"
    base.mkdir(mode=0o700)
    feed = HTTPServer((LOOPBACK, 0), Feed)
    threading.Thread(target=feed.serve_forever, daemon=True).start()
    env = dict(env, TIGHTBEAM_BASE_DIR=str(base), PATH=str(tools) + os.pathsep + env["PATH"],
               TIGHTBEAM_UPDATE_FEED_URL=f"http://{LOOPBACK}:{feed.server_port}/")

    def wait_for(label, ready):
        deadline = time.monotonic() + 30
        while not ready():
            if time.monotonic() >= deadline:
                raise SmokeError(f"update sentinel: {label}")
            time.sleep(0.25)

    def wakes():
        with closing(sqlite3.connect((base / "state.db").as_uri() + "?mode=ro", uri=True,
                                     timeout=3)) as connection:
            return connection.execute(
                "SELECT sessionKey FROM wakes WHERE prompt LIKE 'Tightbeam 999.0.0+1 is available.%'"
            ).fetchall()

    try:
        with start_gateway(gateway, root, env, port, lsof, log, expected) as origin:
            device = ordinary_http(origin, "/api/setup/device", {}, {
                "deviceId": "packaged-smoke-updates", "claimedName": "updates",
                "deviceInfo": {"platform": "smoke", "model": "smoke"}})
            main = ordinary_http(origin, "/api/setup/main-session",
                                 {"Authorization": "Bearer " + device["token"]}, {})["sessionKey"]
            wait_for("no wake for a newer release", wakes)
        polls = Feed.polls
        with start_gateway(gateway, root, env, port, lsof, log, expected):
            wait_for("no poll after a restart", lambda: Feed.polls > polls)
            time.sleep(2)
        if wakes() != [(main,)]:
            raise SmokeError("update sentinel did not wake Main exactly once")
        if used.exists():
            raise SmokeError("update sentinel used a tool an installation may lack")
    finally:
        feed.shutdown()
        feed.server_close()


def smoke_cleanup_details(root):
    # Print relative names only. Escape control characters in directory entries
    # and keep process command lines and absolute paths out of the CI log.
    entries = sorted(
        ascii(str((Path(parent) / name).relative_to(root)))
        for parent, dirs, files in os.walk(root)
        for name in dirs + files
    )
    try:
        result = observe(["ps", "-axo", "pid=,ppid=,state=,command="])
        result.check_returncode()
        processes = {}
        for line in result.stdout.splitlines():
            pid, parent, state, *args = line.split(maxsplit=3)
            processes[int(pid)] = (int(parent), state, args[0] if args else "")

        children = {os.getpid()}
        while True:
            descendants = {pid for pid, (parent, _, _) in processes.items() if parent in children}
            if descendants <= children:
                break
            children.update(descendants)
        children.remove(os.getpid())
        pids = sorted(
            pid for pid, (_, state, args) in processes.items()
            if not state.startswith("Z") and (pid in children or f"{root}/" in args)
        )
        process_detail = ", ".join(map(str, pids)) or "none observed"
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        process_detail = f"unavailable ({type(error).__name__})"
    return f"leftover entries: {', '.join(entries) or 'none observed'}; child/scratch PIDs: {process_detail}"


def remove_smoke_directory(directory):
    # An exiting helper can create an entry after rmtree enumerates a
    # directory. Give that writer time to exit, then remove the whole tree.
    timeout = 5
    deadline = time.monotonic() + timeout
    while True:
        try:
            directory.cleanup()
            return
        except OSError as error:
            if error.errno != errno.ENOTEMPTY:
                raise
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                detail = smoke_cleanup_details(Path(directory.name))
                raise SmokeError(
                    f"remove smoke scratch: OSError [Errno {error.errno}] "
                    f"{error.strerror} after {timeout} seconds ({detail})"
                ) from error
            time.sleep(min(0.25, remaining))


@contextmanager
def smoke_directory():
    directory = tempfile.TemporaryDirectory(prefix="tightbeam-packaged-smoke-")
    try:
        yield Path(directory.name).resolve()
    except BaseException:
        try:
            remove_smoke_directory(directory)
        except Exception as error:
            detail = str(error) if isinstance(error, SmokeError) else failure_message(error)
            print(f"package smoke: cleanup also failed: {detail}", file=sys.stderr)
        raise
    else:
        remove_smoke_directory(directory)


def smoke(archive, lsof):
    with smoke_directory() as root:
        subprocess.run([sys.executable, str(Path(__file__).with_name("extract-payload.py")),
                        archive, str(root)], check=True, timeout=60)
        inventory_control(root)
        package = root / "tightbeam"
        for name in ("home", "base", "tmp", "tools"):
            (root / name).mkdir(mode=0o700)
        epmd_attribution_control(root, lsof)
        executable = root / "tools/claude"
        shutil.copyfile(Path(__file__).resolve().with_name("smoke") / "fixture-claude.js", executable)
        executable.chmod(0o700)
        with socket.socket() as reservation:
            reservation.bind((LOOPBACK, 0))
            port = reservation.getsockname()[1]
        token = "tbc_" + secrets.token_urlsafe(24)
        descriptor = root / "base/gateway.json"
        descriptor.touch(mode=0o600, exist_ok=False)
        descriptor.write_text(json.dumps({"cliToken": token}))
        env = {"PATH": str(root / "tools") + os.pathsep + os.environ["PATH"],
               "HOME": str(root / "home"), "TMPDIR": str(root / "tmp"),
               "LC_ALL": "C", "npm_config_offline": "true", "TIGHTBEAM_DEFAULT_HARNESS": "claude",
               "TIGHTBEAM_BASE_DIR": str(root / "base"), "TIGHTBEAM_PORT": str(port),
               # Never the real release feed.
               "TIGHTBEAM_UPDATE_FEED_URL": f"http://{LOOPBACK}:9/",
               "ERL_FLAGS": "+S 4:4 +SDcpu 2 +SDio 2",
               "TIGHTBEAM_LOCAL_HOST_NAME": "packaged-smoke", "TB_PACKAGED_SMOKE_ROOT": str(root),
               # Bounds the CLI's .tightbeam-session walk to this smoke's own directory.
               "TIGHTBEAM_SESSION_DISCOVERY_ROOT": str(root)}
        gateway = package / "bin/tightbeam-gateway"
        origin = f"http://{LOOPBACK}:{port}"
        expected = json.loads((package / "package.json").read_text())["version"]
        with (root / "gateway.log").open("wb") as log:
            with start_gateway(gateway, root, env, port, lsof, log, expected) as listening:
                cli = package / "bin/tightbeam"
                for args in (("add-user", "packaged-smoke"), ("list", "--as-user", "packaged-smoke")):
                    subprocess.run([cli, *args], cwd=root, env=env, stdout=log, stderr=log,
                                   timeout=15, check=True)
                result = ordinary_http(listening, "/api/sessions?asUser=packaged-smoke", {
                    "Authorization": "Bearer " + token, "X-Tightbeam-CLI-Version": expected
                })
                if not isinstance(result, (dict, list)):
                    raise SmokeError("authenticated Chat session read was not JSON")
            packaged_chat(gateway, root, env, port, lsof, log, expected, token)
            packaged_updates(gateway, root, env, port, lsof, log, expected)
            packaged_listener_control(gateway, root, env, origin, port, lsof, log, expected)


def archive_sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as archive:
        for chunk in iter(lambda: archive.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main():
    if len(sys.argv) != 2:
        raise SmokeError("usage: gateway-smoke.py <archive>")
    lsof = shutil.which("lsof")
    if sys.platform != "linux" and not lsof:
        raise SmokeError("passive package smoke needs lsof")
    started = time.monotonic()
    digest = archive_sha256(sys.argv[1])
    smoke(sys.argv[1], lsof)
    if archive_sha256(sys.argv[1]) != digest:
        raise SmokeError("archive changed during package smoke")
    print(f"package smoke: OK sha256={digest} elapsed_s={time.monotonic() - started:.2f} "
          "archive inventory/control, packaged start/CLI/Chat/durable restart/stop, update sentinel, packaged listener control")


def failure_context(error):
    # Read only the known fields needed to identify a failed operation.
    # A socket timeout does not carry its request URL, and a failed exec
    # does not always carry argv on the exception.
    args = getattr(error, "cmd", None)
    trace = error.__traceback__
    step = "package smoke"
    while trace is not None:
        frame = trace.tb_frame
        if frame.f_code is ordinary_http.__code__:
            origin = frame.f_locals["origin"]
            path = frame.f_locals["path"].split("?", 1)[0]
            method = "POST" if frame.f_locals["body"] is not None else "GET"
            return f"{method} {origin}{path}"
        if frame.f_globals is globals():
            step = frame.f_code.co_name
        if args is None and frame.f_globals is vars(subprocess):
            args = frame.f_locals.get("args")
        trace = trace.tb_next

    if isinstance(args, (list, tuple)) and args:
        name = Path(args[0]).name
        if name == Path(sys.executable).name and len(args) > 1:
            if Path(args[1]).name == "extract-payload.py":
                return "python extract-payload.py"
        if len(args) > 1 and (
            (name == "tightbeam-gateway" and args[1] in ("start", "stop", "pid", "eval"))
            or (name == "tightbeam" and args[1] in ("add-user", "list"))
        ):
            return f"{name} {args[1]}"
        if name in ("ps", "lsof", "cc", "epmd", "smoke-standby"):
            return name
    return step


def failure_message(error):
    # Do not publish subprocess arguments or output, HTTP response text,
    # response bodies, or local filenames from OS exceptions.
    if isinstance(error, subprocess.CalledProcessError):
        if error.returncode < 0:
            return f"terminated by signal {-error.returncode}"
        return f"returned exit status {error.returncode}"
    if isinstance(error, subprocess.TimeoutExpired):
        return f"timed out after {error.timeout} seconds"
    if isinstance(error, HTTPError):
        return f"HTTP {error.code}"
    if isinstance(error, urllib.error.URLError):
        reason = error.reason
        if isinstance(reason, OSError):
            return f"{type(reason).__name__}: {failure_message(reason)}"
        return "HTTP transport failed"
    if isinstance(error, OSError) and error.strerror:
        return f"[Errno {error.errno}] {error.strerror}"
    if isinstance(error, json.JSONDecodeError):
        return f"{error.msg} (line {error.lineno}, column {error.colno})"
    message = redact_homes(str(error))
    if message.startswith("invalid literal for int()"):
        message = message.split(": ", 1)[0]
    return message.replace("\r", r"\r").replace("\n", r"\n")[:400]


if __name__ == "__main__":
    try:
        main()
    except SmokeError as error:
        sys.exit("package smoke: " + str(error))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"package smoke: {failure_context(error)}: "
                 f"{type(error).__name__}: {failure_message(error)}")
