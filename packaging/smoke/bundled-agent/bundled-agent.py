#!/usr/bin/env python3
"""A packaged Tightbeam runs its own Harklight Agent, not the one on PATH.

usage: bundled-agent.py <archive>

A different harklight-agent sits first on PATH throughout and records any use.
Run inside named-relay/setup-release.sh to also send through the default
connection and a named account against that disposable Harklight Server.
"""
import importlib.util
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time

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


def enroll(root, label, sender):
    """Enroll one disposable identity allowed to send only as `sender`."""
    sandbox = Path.cwd()
    server = next(sandbox.glob("harklight-server-*/bin/harklight"))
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
                    "--code", code, "--senders", sender],
                   input="APPROVE\n", check=True, text=True, capture_output=True, timeout=60)
    subprocess.run([server, "enroll", "status", *endpoint,
                    "--device-port", os.environ["ATTENTION_SERVER_PORT"]],
                   check=True, capture_output=True, timeout=60)
    return {"HARKLIGHT_IDENTITY_DIR": str(identity),
            "HARKLIGHT_AGENT_STATE_DIR": str(root / f"{label}-journal")}


def main(archive, root, configured):
    spec = importlib.util.spec_from_file_location("gateway_smoke", PACKAGING / "gateway-smoke.py")
    smoke = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(smoke)
    subprocess.run([sys.executable, PACKAGING / "extract-payload.py", archive, root],
                   check=True, timeout=60)
    package = root / "tightbeam"
    cli = package / "bin/tightbeam"
    gateway = package / "bin/tightbeam-gateway"
    agent = package / "libexec/harklight-agent"
    record = json.loads(agent.with_name("harklight-agent.json").read_text())
    version = "harklight-agent " + record["version"]
    assert "MIT License" in agent.with_name("harklight-agent-LICENSE").read_text()
    assert agent.is_file() and os.access(agent, os.X_OK), "package has no bundled Agent"
    assert not (package / "bin/harklight-agent").exists(), "bundled Agent is in a PATH directory"
    for name in ("home", "base", "tmp", "tools", "decoy"):
        (root / name).mkdir(mode=0o700)

    # The person's own, different harklight-agent.
    used = root / "decoy-used"
    decoy = root / "decoy/harklight-agent"
    decoy.write_text(f'#!/bin/sh\necho "$@" >>"{used}"\necho harklight-agent 9.9.9-decoy\n')
    decoy.chmod(0o700)
    decoy_bytes = decoy.read_bytes()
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
        "TIGHTBEAM_LOOPBACK_ONLY": "true", "TIGHTBEAM_HARKLIGHT_FOCUS_OPTIN": "true",
        "ERL_FLAGS": "+S 4:4 +SDcpu 2 +SDio 2", "npm_config_offline": "true",
        "BUNDLED_PROOF_ROOT": str(root), "BUNDLED_PROOF_URL": f"http://127.0.0.1:{port}",
        "BUNDLED_PROOF_SEED": str(Path(__file__).with_name("seed.exs").resolve()),
    }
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
    print(f"PASS tightbeam harklight-agent runs the bundled {version}")

    descriptor = root / "base/gateway.json"
    descriptor.touch(mode=0o600, exist_ok=False)
    descriptor.write_text(json.dumps({"cliToken": "tbc_" + secrets.token_urlsafe(24)}))
    seed = """
      {:ok, _} = Application.ensure_all_started(:tightbeam)
      Code.require_file(System.fetch_env!("BUNDLED_PROOF_SEED"))
      :ok = Application.stop(:tightbeam)
    """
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
        run([gateway, "eval", seed], env, root)
        with smoke.start_gateway(gateway, root, env, port, shutil.which("lsof"), log, expected):
            # Agent sessions run the copy of the CLI in the base directory.
            copied = root / "base/libexec/harklight-agent"
            assert copied.read_bytes() == agent.read_bytes(), "base directory Agent differs"
            output = run([root / "base/bin/tightbeam", "harklight-agent", "--version"], env, root)
            assert output.strip() == version, output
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
