#!/usr/bin/env python3
"""A packaged Tightbeam runs its own Harklight Agent, not the one on PATH.

usage: bundled-agent.py <archive>

A different harklight-agent sits first on PATH throughout and records any use.
Run inside setup-release.sh to also send through the default
connection and a named account against that disposable Harklight Server.
"""
from contextlib import closing
import importlib.util
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import uuid

PACKAGING = Path(__file__).resolve().parents[2]
SERVER_MODE = "ATTENTION_SERVER_PORT" in os.environ


def wait_for(check, seconds, label):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if value := check():
            return value
        time.sleep(0.1)
    raise RuntimeError(f"timed out waiting for {label}")


def run(args, env, cwd, expect=0):
    result = subprocess.run(args, env=env, cwd=cwd, text=True, capture_output=True, timeout=60)
    output = result.stdout + result.stderr
    if expect is not None and (result.returncode == 0) != (expect == 0):
        raise RuntimeError(f"{args[1:3]} exited {result.returncode}: {output}")
    return output


def inline_html_skill(cli, env, root):
    """Read the guidance agents receive from the actual bundled executable."""
    output = run([cli, "harklight-agent", "skill", "--harness", "tightbeam"], env, root)
    skill = " ".join(output.split())
    for instruction in (
        "Use inline HTML whenever a visual depiction communicates best",
        "Always keep `title` and `body` meaningful",
        "they stay the fallback for notifications, previews, search and clients that do not render HTML",
    ):
        assert instruction in skill, f"bundled Agent skill lacks: {instruction}"


def enroll(root, label, sender=None):
    """Enroll one disposable identity, allowed to send only as `sender`."""
    sandbox = Path.cwd()
    server = sandbox / "server-release/bin/harklight"
    state = sandbox / "server-state"
    identity = root / label
    endpoint = ["--directory", identity, "--connect", "127.0.0.1", "--name", "localhost",
                "--port", os.environ["ATTENTION_SERVER_ENROLL_PORT"],
                "--ca", state / "tls/ca.pem"]
    started = subprocess.run([server, "enroll", "start", *endpoint, "--label", label],
                             check=True, text=True, capture_output=True, timeout=60)
    code = (started.stdout + started.stderr).split("approval code: ", 1)[1].split(";", 1)[0]
    subprocess.run([server, "owner", "approve", "--connect", "127.0.0.1", "--name", "localhost",
                    "--port", os.environ["ATTENTION_SERVER_OWNER_PORT"],
                    "--ca", state / "tls/ca.pem", "--cert", state / "owner/identity.pem",
                    "--key", state / "owner/identity.key",
                    "--person", (state / "person-id").read_text().strip(),
                    "--code", code, *(["--senders", sender] if sender else [])],
                   input="APPROVE\n", check=True, text=True, capture_output=True, timeout=60)
    subprocess.run([server, "enroll", "status", *endpoint,
                    "--device-port", os.environ["ATTENTION_SERVER_PORT"]],
                   check=True, capture_output=True, timeout=60)
    return {"HARKLIGHT_IDENTITY_DIR": str(identity),
            "HARKLIGHT_AGENT_STATE_DIR": str(root / f"{label}-journal")}


def snapshot(root):
    """Every file under `root` with its bytes and mode."""
    return {str(path.relative_to(root)): (path.stat().st_mode & 0o777,
                                          path.read_bytes() if path.is_file() else None)
            for path in sorted(root.rglob("*"))}


def reply(identity, item):
    """The person answers from their own enrolled device."""
    port = os.environ["ATTENTION_SERVER_PORT"]
    subprocess.run(
        ["curl", "--silent", "--show-error", "--fail", "--max-time", "20",
         "--cacert", Path.cwd() / "server-state/tls/ca.pem",
         "--cert", identity / "identity.pem", "--key", identity / "identity.key",
         "-H", "Harklight-Features: shared_messages", "-H", f"Idempotency-Key: {uuid.uuid4()}",
         "-H", "Content-Type: application/json", "--data", json.dumps({"text": "After upgrade"}),
         f"https://localhost:{port}/v2/items/{item}/replies"],
        check=True, capture_output=True, timeout=30)


def default_directories(archive, root):
    """Upgrade an install that used the Agent's default directories, and a fresh one."""
    package, env, port, smoke = install(archive, root)
    env["HARKLIGHT_CA_FILE"] = str(Path.cwd() / "server-state/tls/ca.pem")
    env["HARKLIGHT_DEVICE_PORT"] = os.environ["ATTENTION_SERVER_PORT"]
    identity = root / "home/.local/share/harklight-agent/identity"
    state = root / "home/.local/state/harklight-agent"
    identity.parent.mkdir(parents=True)
    enroll(identity.parent, "identity", "app:default-e2e")
    receiver = Path(enroll(root, "receiver")["HARKLIGHT_IDENTITY_DIR"])
    gateway = package / "bin/tightbeam-gateway"
    cli = package / "bin/tightbeam"
    copied = root / "base/harklight/identity"
    expected = json.loads((package / "package.json").read_text())["version"]
    session = root / "session"

    def delivered():
        database = (root / "base/state.db").as_uri() + "?mode=ro"
        with closing(sqlite3.connect(database, uri=True)) as connection:
            return connection.execute("SELECT count(*) FROM harklight_wake_deliveries").fetchone()[0]

    def boot(extra, log):
        return smoke.start_gateway(gateway, root, dict(env, **extra), port,
                                   shutil.which("lsof"), log, expected)

    with (root / "gateway.private.log").open("wb") as log:
        seed_session(gateway, root, env)
        # A fresh install beside the person's own enrollment takes nothing.
        with boot({}, log):
            assert not copied.joinpath("enrollment.json").exists(), "a fresh install copied it"
            assert not (root / "base/harklight/state").exists(), "a fresh install copied it"
        print("PASS a fresh install copies nothing from the person's enrollment")

        # Before the upgrade the gateway used these same default directories.
        before = {"HARKLIGHT_IDENTITY_DIR": str(identity), "HARKLIGHT_AGENT_STATE_DIR": str(state)}
        with boot(before, log):
            sent = json.loads(run([cli, "harklight-send", "--session", "new",
                                   "--sender-id", "app:default-e2e", "--type", "request",
                                   "--reply", "--title", "Before upgrade", "--body", "synthetic"],
                                  dict(env, **before), session))
            assert "messageId" in json.dumps(sent), sent
            item = (sent if "messageId" in sent else sent["result"])["messageId"]
        originals = (snapshot(identity), snapshot(state))

        with boot({}, log):
            assert (copied / "enrollment.json").read_bytes() == \
                (identity / "enrollment.json").read_bytes()
            assert copied.stat().st_mode & 0o777 == identity.stat().st_mode & 0o777
            assert (copied / "identity.key").stat().st_mode & 0o777 == 0o600
            assert any((root / "base/harklight/state").iterdir()), "journal not copied"
            assert (snapshot(identity), snapshot(state)) == originals, "originals changed"
            already = delivered()
            reply(receiver, item)
            wait_for(lambda: delivered() > already, 60, "the existing conversation's reply")
        assert (snapshot(identity), snapshot(state)) == originals, "originals changed"
        print("PASS an upgraded install copies the connection and receives the reply")


def install(archive, root):
    """Extract the package beside a different harklight-agent on PATH."""
    spec = importlib.util.spec_from_file_location("gateway_smoke", PACKAGING / "gateway-smoke.py")
    smoke = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(smoke)
    subprocess.run([sys.executable, PACKAGING / "extract-payload.py", archive, root],
                   check=True, timeout=60)
    package = root / "tightbeam"
    for name in ("home", "base", "tmp", "tools", "decoy"):
        (root / name).mkdir(mode=0o700)

    # The person's own, different harklight-agent.
    used = root / "decoy-used"
    decoy = root / "decoy/harklight-agent"
    decoy.write_text(f'#!/bin/sh\necho "$@" >>"{used}"\necho harklight-agent 9.9.9-decoy\n')
    decoy.chmod(0o700)
    discovery = root / "tools/claude"
    discovery.write_text('#!/bin/sh\ncase "$1" in --version) echo "2.1.280";; *) exit 64;; esac\n')
    discovery.chmod(0o700)
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]

    path = os.pathsep.join([str(root / "decoy"), str(root / "tools"), str(package / "bin"),
                            os.environ["PATH"]])
    env = {
        "PATH": path, "HOME": str(root / "home"), "TMPDIR": str(root / "tmp"), "LC_ALL": "C",
        "TIGHTBEAM_BASE_DIR": str(root / "base"), "TIGHTBEAM_PORT": str(port),
        "TIGHTBEAM_LOCAL_HOST_NAME": "packaged-smoke", "TIGHTBEAM_DEFAULT_HARNESS": "claude",
        "TIGHTBEAM_LOOPBACK_ONLY": "true",
        # Never the real release feed.
        "TIGHTBEAM_UPDATE_FEED_URL": "http://127.0.0.1:9/",
        "ERL_FLAGS": "+S 4:4 +SDcpu 2 +SDio 2", "npm_config_offline": "true",
        "BUNDLED_PROOF_ROOT": str(root), "BUNDLED_PROOF_URL": f"http://127.0.0.1:{port}",
        "BUNDLED_PROOF_SEED": str(Path(__file__).with_name("seed.exs").resolve()),
    }
    return package, env, port, smoke


def seed_session(gateway, root, env):
    descriptor = root / "base/gateway.json"
    descriptor.touch(mode=0o600, exist_ok=False)
    descriptor.write_text(json.dumps({"cliToken": "tbc_" + secrets.token_urlsafe(24)}))
    run([gateway, "eval", """
      {:ok, _} = Application.ensure_all_started(:tightbeam)
      Code.require_file(System.fetch_env!("BUNDLED_PROOF_SEED"))
      :ok = Application.stop(:tightbeam)
    """], env, root)


def main(archive, root, configured):
    package, env, port, smoke = install(archive, root)
    cli = package / "bin/tightbeam"
    gateway = package / "bin/tightbeam-gateway"
    agent = package / "libexec/harklight-agent"
    record = json.loads(agent.with_name("harklight-agent.json").read_text())
    version = "harklight-agent " + record["version"]
    used = root / "decoy-used"
    decoy = root / "decoy/harklight-agent"
    decoy_bytes = decoy.read_bytes()
    assert agent.is_file() and os.access(agent, os.X_OK), "package has no bundled Agent"
    assert not (package / "bin/harklight-agent").exists(), "bundled Agent is in a PATH directory"
    assert "MIT License" in agent.with_name("harklight-agent-LICENSE").read_text()
    if SERVER_MODE:
        env["HARKLIGHT_CA_FILE"] = str(Path.cwd() / "server-state/tls/ca.pem")
        env["HARKLIGHT_DEVICE_PORT"] = os.environ["ATTENTION_SERVER_PORT"]
        if configured:
            env.update(enroll(root, "default", "app:default-e2e"))
        else:
            # No directories are configured, so Tightbeam's own are used.
            (root / "base/harklight").mkdir(mode=0o700)
            enroll(root / "base/harklight", "identity", "app:default-e2e")
        hosted = enroll(root, "hosted", "app:hosted-e2e")
        env["TIGHTBEAM_HARKLIGHT_ACCOUNTS"] = json.dumps({"hosted": hosted})

    # The CLI, directly and through a command link like the one setup installs.
    link = root / "tools/tightbeam-link"
    link.symlink_to(cli)
    for command in (cli, link):
        output = run([command, "harklight-agent", "--version"], env, root)
        assert output.strip() == version, output
        inline_html_skill(command, env, root)
    print(f"PASS tightbeam harklight-agent runs the bundled {version}")
    print("PASS bundled skill directs inline HTML with meaningful title/body fallback")

    session = root / "session"
    expected = json.loads((package / "package.json").read_text())["version"]

    def commands():
        return subprocess.check_output(["ps", "-ww", "-axo", "command="], text=True)

    def send(sender, *account):
        output = run([cli, "harklight-send", "--session", "new", "--sender-id", sender,
                      "--type", "fyi", "--title", "Bundled Agent", "--body", "synthetic",
                      *account], env, session)
        assert "messageId" in output, output
        return output

    with (root / "gateway.private.log").open("wb") as log:
        seed_session(gateway, root, env)
        with smoke.start_gateway(gateway, root, env, port, shutil.which("lsof"), log, expected):
            # Agent sessions run the copy of the CLI in the base directory.
            copied = root / "base/libexec/harklight-agent"
            assert copied.read_bytes() == agent.read_bytes(), "base directory Agent differs"
            output = run([root / "base/bin/tightbeam", "harklight-agent", "--version"], env, root)
            assert output.strip() == version, output
            inline_html_skill(root / "base/bin/tightbeam", env, root)
            print("PASS the CLI agent sessions use runs the bundled Agent")

            # A gateway command. Without a server the Agent refuses; either
            # way it must be the bundled one.
            focus = run([cli, "harklight-focus"], env, session, expect=None)
            assert "decoy" not in focus and "missing" not in focus, focus

            if SERVER_MODE:
                send("app:default-e2e")
                if configured:
                    assert any(Path(env["HARKLIGHT_AGENT_STATE_DIR"]).iterdir()), "no journal"
                    assert not (root / "base/harklight").exists()
                    print("PASS a configured identity directory is used unchanged")
                else:
                    assert any((root / "base/harklight/state").iterdir()), "no own journal"
                    # Neither CLI is given a directory.
                    for command in (cli, root / "base/bin/tightbeam"):
                        run([command, "harklight-agent", "capabilities"], env, root)
                    print("PASS default connection uses Tightbeam's own directories")
                send("app:hosted-e2e", "--account", "hosted")
                assert any(Path(hosted["HARKLIGHT_AGENT_STATE_DIR"]).iterdir()), "no hosted journal"
                run([cli, "harklight-agent", "capabilities"], dict(env, **hosted), root)
                print("PASS named account sends with its own identity and journal")
                for verb in (" listen ", " focus --follow"):
                    wait_for(lambda: any(str(agent) in line and verb in line + " "
                                         for line in commands().splitlines()),
                             30, f"bundled Agent running{verb}")
                print("PASS feed listener and focus follower run the bundled Agent")

            agent.rename(root / "removed-agent")
            output = run([cli, "harklight-agent", "--version"], env, root, expect=1)
            assert "bundled Harklight Agent is missing" in output, output
            output = run([cli, "harklight-send", "--session", "new", "--sender-id", "app:default-e2e",
                          "--type", "fyi", "--title", "Missing", "--body", "synthetic"],
                         env, session, expect=None)
            assert "bundled Harklight Agent is missing" in output, output
            print("PASS a missing bundled Agent is reported, with no PATH fallback")

    own = [path for path in (root / "home").rglob("*harklight*")]
    assert not own, f"the person's Harklight directories were touched: {own}"
    assert not used.exists(), "the PATH harklight-agent was run: " + used.read_text()
    assert decoy.read_bytes() == decoy_bytes
    print("PASS the harklight-agent on PATH was never run or changed")


if __name__ == "__main__":
    archive = Path(sys.argv[1]).resolve()
    for configured in (False, True) if SERVER_MODE else (False,):
        with tempfile.TemporaryDirectory() as scratch:
            main(archive, Path(scratch).resolve(), configured)
    if SERVER_MODE:
        with tempfile.TemporaryDirectory() as scratch:
            default_directories(archive, Path(scratch).resolve())
