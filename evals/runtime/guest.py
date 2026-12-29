"""Disposable Linux filesystem/network boundary for a packaged gateway.

Only use on an isolated test allocation. No host home, case directory, result
history or live gateway descriptor is passed to the guest process tree.
"""

import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import time

from diagnostics import retain_adapter_stderr
from teardown import NamespaceWitness


class BoundaryUnavailable(Exception):
    pass


def stage_visible(case_dir, packet, destination):
    """Copy exactly the declared visible regular files, without following links."""
    case_dir, destination = Path(case_dir).resolve(), Path(destination)
    visible = case_dir / "visible"
    destination.mkdir(parents=True, exist_ok=False)
    used = set()
    for item in packet.get("files", []):
        source, target = Path(item["source"]), Path(item["path"])
        if source.is_absolute() or target.is_absolute() or ".." in source.parts or ".." in target.parts:
            raise ValueError("visible file paths must be relative without parent traversal")
        candidate = case_dir / source
        if not candidate.resolve().is_relative_to(visible) or any(
            parent.is_symlink() for parent in (candidate, *candidate.parents) if parent != case_dir.parent
        ):
            raise ValueError("only regular files beneath visible/ can be staged")
        if not candidate.is_file() or str(target) in used or str(target) == ".":
            raise ValueError("visible file is missing or has a duplicate destination")
        used.add(str(target))
        dest = destination / target
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(candidate, dest)
        dest.chmod(0o644)


class Guest:
    def __init__(self, root, package, template, runtime_dir, channels, model, witness=None):
        self.witness = witness if witness is not None else NamespaceWitness('gateway')
        self.root = Path(root)
        self.package = Path(package).resolve()
        runtime_source = Path(runtime_dir).resolve()
        self.channels = Path(channels).resolve()
        self.root.mkdir(parents=True, exist_ok=False)
        self.work = self.root / "work"
        self.base = self.work / "base"
        self.base.mkdir(parents=True)
        self.runtime_dir = self.root / "runtime"
        (self.runtime_dir / "bin").mkdir(parents=True)
        for relative in ("inside.py", "worker_inside.py", "bin/eval-service", "native_records.py"):
            shutil.copy2(runtime_source / relative, self.runtime_dir / relative)
        self.tools = self.root / "tools"
        self.tools.mkdir()
        # Prepared user-space toolchains can live outside /usr in the pool guest.
        # Copy only the executables needed at runtime, never their host homes.
        # sandbox-runtime's Node dependency check invokes `which`, even for
        # the packaged CLI's absolute /bin/true lookup. Resolve and copy it:
        # a system symlink may depend on /etc/alternatives, which this guest's
        # deliberately minimal /etc does not expose.
        for tool in ("node", "bwrap", "which"):
            source = shutil.which(tool)
            if tool == "which" and not source:
                raise BoundaryUnavailable("sandbox dependency lookup requires which")
            if source:
                shutil.copy2(Path(source).resolve(), self.tools / tool)
        self.process = None
        self.log = None
        self.retain_startup_failure = False
        if not (self.package / "bin/tightbeam-gateway").is_file():
            raise ValueError("runtime.package must be an extracted gateway package")
        # Copy only prepared adapter code, never a template's homes or database.
        shutil.copytree(Path(template) / "adapters", self.base / "adapters", symlinks=True)
        codex = self.base / "homes/eval/codex"
        (codex / ".tightbeam").mkdir(parents=True)
        (codex / "auth.json").write_text(json.dumps({
            "auth_mode": "apikey", "OPENAI_API_KEY": "eval-placeholder"
        }))
        (codex / ".tightbeam/credential.json").write_text(json.dumps({
            "provider": "openai", "kind": "api_key", "onboarded": True,
            "terminal": False, "last_health": "onboarded"
        }))
        # TOML string quoting uses JSON-compatible basic strings.
        (codex / "config.toml").write_text('''model = %s
model_provider = "eval-local"
check_for_update_on_startup = false
[analytics]
enabled = false
[feedback]
enabled = false
[features]
plugins = false
apps = false
[model_providers.eval-local]
name = "eval-local"
base_url = "http://127.0.0.1:18080/v1"
wire_api = "responses"
env_key = "FAKE_MODEL_API_KEY"
requires_openai_auth = false
supports_websockets = false
''' % json.dumps(model))
        # A recognizable prefix lets the isolated journey detect accidental
        # exposure without recording the randomly generated control credential.
        self.cli_token = "tbc_eval_control_" + secrets.token_urlsafe(24)
        (self.base / "gateway.json").write_text(json.dumps({"cliToken": self.cli_token}))
        (self.base / "gateway.json").chmod(0o600)
        (self.work / "home").mkdir()
        (self.work / "tmp").mkdir()
        self.etc = self.root / "etc"
        self.etc.mkdir()
        (self.etc / "passwd").write_text(f"eval:x:{os.getuid()}:{os.getgid()}:Eval:/work/home:/bin/sh\n")
        (self.etc / "group").write_text(f"eval:x:{os.getgid()}:\n")
        (self.etc / "hosts").write_text("127.0.0.1 localhost eval\n")
        (self.etc / "resolv.conf").write_text("nameserver 127.0.0.1\n")
        (self.etc / "nsswitch.conf").write_text("hosts: files dns\npasswd: files\ngroup: files\n")

    def command(self):
        bwrap = shutil.which("bwrap")
        if not bwrap:
            raise BoundaryUnavailable("bubblewrap is unavailable; no unisolated fallback")
        args = [bwrap, "--die-with-parent", "--new-session", "--unshare-all",
                "--hostname", "eval", "--clearenv"]
        for directory in ("/usr", "/bin", "/sbin", "/lib", "/lib64"):
            if Path(directory).exists():
                args += ["--ro-bind", directory, directory]
        args += ["--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp",
                 "--ro-bind", str(self.etc), "/etc",
                 "--ro-bind", str(self.package), "/opt/package",
                 "--ro-bind", str(self.runtime_dir), "/opt/runtime",
                 "--ro-bind", str(self.tools), "/opt/tools",
                 "--bind", str(self.work), "/work",
                 "--bind", str(self.channels), "/run/eval",
                 "--chdir", "/work"]
        env = {
            "PATH": "/opt/runtime/bin:/opt/package/bin:/opt/tools:/work/base/adapters/node_modules/.bin:/usr/bin:/bin",
            "HOME": "/work/home", "TMPDIR": "/work/tmp", "LANG": "C.UTF-8",
            "TIGHTBEAM_BASE_DIR": "/work/base", "TIGHTBEAM_PORT": "18081",
            "TIGHTBEAM_ADVERTISED_URL": "http://127.0.0.1:18081",
            "TIGHTBEAM_LOCAL_HOST_NAME": "eval", "TIGHTBEAM_DEFAULT_HARNESS": "codex",
            "TIGHTBEAM_UPDATE_FEED_URL": "http://127.0.0.1:9/",
            "TIGHTBEAM_TEST_PROVIDER_BASE_URLS": "openai=http://127.0.0.1:18080,anthropic=http://127.0.0.1:18080,gemini=http://127.0.0.1:18080",
            "FAKE_MODEL_API_KEY": "eval-placeholder", "npm_config_offline": "true",
            "TIGHTBEAM_ARCHETYPE_SANDBOX": "true",
            "ERL_FLAGS": "+S 2:2 +SDcpu 1 +SDio 1",
        }
        for key, value in env.items():
            args += ["--setenv", key, value]
        return args + ["/usr/bin/python3", "/opt/runtime/inside.py"]

    def start(self):
        self.log = (self.root / "gateway.log").open("wb")
        inherited = ()
        try:
            command, inherited = self.witness.prepare(self.command())
            self.witness.calling()
            try:
                self.process = subprocess.Popen(command, stdin=subprocess.DEVNULL,
                                                stdout=self.log, stderr=subprocess.STDOUT,
                                                start_new_session=True, pass_fds=inherited,
                                                env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"})
            except BaseException as error:
                self.witness.spawn_failed(error)
                raise
        except BaseException:
            self.log.close()
            raise
        finally:
            for fd in inherited:
                self.witness.close_descriptor(fd)
        # Failure to observe the binding affects only the results custody leg.
        self.witness.bind(self.process)

    def close(self):
        deadline = time.monotonic() + 15
        # A late info record may still be bound, but only before termination.
        self.witness.bind(self.process)
        self.witness.stop_binding()
        try:
            if self.process and self.process.poll() is None:
                self.witness.data.setdefault('termination_started_ns', time.monotonic_ns())
                self.process.terminate()
                try:
                    self.process.wait(timeout=max(0, deadline - time.monotonic()))
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    # Do not add an unbounded wait after the existing deadline.
                    self.process.wait(timeout=max(0, deadline - time.monotonic()))
        finally:
            self.witness.finish(self.process, deadline)
            if self.log:
                self.log.close()
            if self.retain_startup_failure:
                retain_adapter_stderr(self.base, self.root / "adapter-startup.log", self.cli_token)
