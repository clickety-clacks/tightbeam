"""Run Antigravity placement and managed identity operations on the execution host."""
import hashlib
import json
import os
from pathlib import Path
import platform
import stat
import subprocess
import sys
import tarfile
import tempfile
from urllib.request import urlopen


def private_directory(path):
    try:
        info = path.lstat()
    except FileNotFoundError as exc:
        raise ValueError(f"profile directory {path} does not exist") from exc
    except OSError as exc:
        raise ValueError(f"could not stat profile directory {path}: {exc.strerror or exc}") from exc
    if stat.S_ISLNK(info.st_mode):
        raise ValueError(f"profile path {path} is symlink, expected directory")
    if not stat.S_ISDIR(info.st_mode):
        raise ValueError(f"profile path {path} is not a directory")
    if info.st_uid != os.getuid():
        raise ValueError(f"profile directory {path} is not owned by the current user")
    if info.st_mode & 0o077:
        mode = f"{stat.S_IMODE(info.st_mode):04o}"
        raise ValueError(
            f"profile directory {path} has non-private permissions {mode}; must not allow group/other access"
        )


def own_private(path):
    """Make one of Tightbeam's own managed directories private.

    Linking shared conversations can create these before the first sign-in, at
    the umask's mode.
    """
    info = path.lstat()
    if stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and info.st_mode & 0o077:
        path.chmod(stat.S_IMODE(info.st_mode) & 0o700)
    private_directory(path)


def regular_bytes(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        raise
    except OSError as exc:
        raise ValueError(f"could not stat {path}: {exc.strerror or exc}") from exc
    if stat.S_ISLNK(info.st_mode):
        raise ValueError(f"{path} is symlink, expected regular file")
    if not stat.S_ISREG(info.st_mode):
        raise ValueError(f"{path} is not a regular file")
    try:
        return path.read_bytes()
    except OSError as exc:
        raise ValueError(f"could not read {path}: {exc.strerror or exc}") from exc


def replace(path, data):
    fd, temporary = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def profile(home):
    if not isinstance(home, str) or not home:
        raise ValueError("native home path is not configured")
    home_path = Path(home)
    if not home_path.is_absolute():
        raise ValueError(f"native home path {home!r} must be absolute")
    config = home_path / ".gemini" / "antigravity-cli"
    for directory in (home_path, config.parent, config):
        private_directory(directory)
    return config


def runtime(request):
    path = Path(request["binary"])
    config = profile(request["home"])
    try:
        info = path.lstat()
    except OSError as exc:
        raise ValueError(f"could not stat binary {path}: {exc.strerror or exc}") from exc
    if not path.is_absolute() or not stat.S_ISREG(info.st_mode) or not os.access(path, os.X_OK):
        raise ValueError(f"unverified binary {path}")
    digest = file_digest(path, "sha256")
    pin = request["pins"].get(digest)
    if pin is None:
        raise ValueError(f"binary {path} checksum does not match any pinned release")
    if pin["platform"] != target_platform():
        raise ValueError(
            f"binary platform {pin['platform']} does not match host platform {target_platform()}"
        )
    return pin, config


def file_digest(path, algorithm):
    hasher = hashlib.new(algorithm)
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(65536), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def target_platform():
    machine = platform.machine().lower()
    cpu = {"aarch64": "arm64", "arm64": "arm64", "amd64": "x86_64"}.get(machine, machine)
    return f"{platform.system().lower()}_{cpu}"


def provision(request):
    binary = Path(request["binary"])
    home = Path(request["home"])
    root = binary.parent
    if not root.is_absolute() or home != root / "home" or binary.name != "agy":
        raise ValueError("invalid managed paths")
    release = request["releases"][target_platform()]
    for directory in (root, home, home / ".gemini", home / ".gemini" / "antigravity-cli"):
        directory.mkdir(mode=0o700, exist_ok=True)
        own_private(directory)

    try:
        pin, _ = runtime(request)
        if pin["version"] == release["version"]:
            return
    except (ValueError, KeyError, FileNotFoundError):
        pass

    with tempfile.TemporaryDirectory(dir=root) as scratch:
        archive = Path(scratch) / "release.tar.gz"
        executable = Path(scratch) / "agy"
        with urlopen(release["url"], timeout=20) as source, archive.open("wb") as output:
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                if output.tell() + len(chunk) > 160 * 1024 * 1024:
                    raise ValueError("download exceeded its bound")
                output.write(chunk)
        if file_digest(archive, "sha512") != release["sha512"]:
            raise ValueError("archive checksum mismatch")
        with tarfile.open(archive, "r:gz") as package:
            member = package.getmember("antigravity")
            if not member.isfile() or member.size > 400 * 1024 * 1024:
                raise ValueError("invalid executable member")
            with package.extractfile(member) as source, executable.open("xb") as output:
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    output.write(chunk)
        if file_digest(executable, "sha256") != release["sha256"]:
            raise ValueError("executable checksum mismatch")
        executable.chmod(0o700)
        os.replace(executable, binary)


def login(request):
    pin, _ = runtime(request)
    home = request["home"]
    environment = {
        "HOME": home,
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
        "LANG": "en_US.UTF-8",
        "TERM": "xterm-256color",
    }
    for key in ("CONFIG", "CACHE", "STATE", "DATA"):
        environment[f"XDG_{key}_HOME"] = str(Path(home) / key.lower())
    binary = request["binary"]
    os.chdir(home)
    os.execve(binary, [binary, *pin["args"], "--login", "--disable-telemetry"], environment)


def resolve_environment(environment):
    resolved = dict(environment)
    path = resolved.get("PATH")
    if isinstance(path, str):
        ambient = os.environ.get("PATH") or "/usr/bin:/bin:/usr/sbin:/sbin"
        parts = []
        for segment in path.split(":"):
            if segment == "$PATH":
                parts.extend(entry for entry in ambient.split(":") if entry)
            elif segment:
                parts.append(segment)
        resolved["PATH"] = ":".join(parts) if parts else ambient
    # An archetype sandbox has already reduced its environment to what is allowed,
    # and adds the proxy settings that are its only way out.
    if os.environ.get("TIGHTBEAM_SANDBOX"):
        resolved = {**os.environ, **resolved}
    return resolved


def verify_settings(path):
    raw = regular_bytes(path)
    try:
        current = json.loads(raw)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError(f"{path} contains invalid JSON: {exc}") from exc
    if not isinstance(current, dict):
        raise ValueError(f"{path} must contain a JSON object")

    if "toolPermission" not in current:
        raise ValueError(f'{path} is missing required setting "toolPermission" (expected "strict")')
    tool_permission = current["toolPermission"]
    if tool_permission != "strict":
        raise ValueError(
            f'{path} setting "toolPermission" must be "strict", got {json.dumps(tool_permission)}'
        )

    if "agentMode" in current:
        agent_mode = current["agentMode"]
        if agent_mode != "":
            raise ValueError(
                f'{path} setting "agentMode" must be "", got {json.dumps(agent_mode)}'
            )

    for key in ("allowNonWorkspaceAccess", "enableTerminalSandbox"):
        if key in current:
            value = current[key]
            if value is not False:
                raise ValueError(
                    f'{path} setting "{key}" must be false, got {json.dumps(value)}'
                )


def verified_settings(config, expected):
    path = config / "settings.json"
    try:
        with path.open("x", encoding="utf-8") as stream:
            json.dump(expected, stream)
    except FileExistsError:
        verify_settings(path)


def project_intent_hook(request):
    hooks_path = Path(request["cwd"]) / ".agents" / "hooks.json"
    try:
        hooks = json.loads(hooks_path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        hooks = {}
    hooks["tightbeam-intent"] = request["hook"]
    hooks_path.parent.mkdir(parents=True, exist_ok=True)
    replace(hooks_path, json.dumps(hooks).encode())
    return {}


def discard_identity_hook(request):
    cwd = Path(request["cwd"])
    if not cwd.is_absolute():
        raise ValueError("invalid workspace")
    hooks_path = cwd / ".agents" / "hooks.json"
    try:
        hooks = json.loads(regular_bytes(hooks_path))
    except FileNotFoundError:
        return
    if not isinstance(hooks, dict) or "tightbeam-identity" not in hooks:
        return
    del hooks["tightbeam-identity"]
    if hooks:
        replace(hooks_path, json.dumps(hooks).encode())
    else:
        hooks_path.unlink()


def read_usage(request):
    try:
        result = subprocess.run(
            [request["binary"], "usage", "--json"],
            env=resolve_environment(request["environment"]),
            cwd=request["home"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=20,
        )
    except subprocess.TimeoutExpired:
        return {"timeout": True}
    # A signed-out profile exits 1 with its sign-in message on stderr and
    # nothing on stdout, so both streams go back to be classified.
    return {
        "exit": result.returncode,
        "output": result.stdout.decode("utf-8", "replace"),
        "error": result.stderr.decode("utf-8", "replace"),
    }


def bounded_run(argv, request, cwd):
    # One agy run for the recovery check: no input, its own process group
    # killed at the check's deadline, both streams returned to be classified.
    process = subprocess.Popen(
        argv,
        env=resolve_environment(request["environment"]),
        cwd=cwd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        output, error = process.communicate(timeout=request["timeout_s"])
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, 9)
        process.communicate()
        return {"timeout": True}
    return {
        "exit": process.returncode,
        "output": output.decode("utf-8", "replace"),
        "error": error.decode("utf-8", "replace"),
    }


def recovery_help(request):
    return bounded_run([request["binary"], "--help"], request, request["home"])


def recovery_prompt(config, request):
    # One headless request to the held model, under the same verified settings
    # as a launch, in a throwaway workspace inside the check's private home.
    verified_settings(config, request["settings"])
    workspace = Path(tempfile.mkdtemp(prefix="catalog-recovery-", dir=request["home"]))
    try:
        return bounded_run(
            [request["binary"], "-p", request["prompt"], "--model", request["model"],
             "--output-format", "stream-json", "--disable-telemetry"],
            request,
            workspace,
        )
    finally:
        subprocess.run(["rm", "-rf", "--", str(workspace)], check=False)


def main(action, request):
    if action == "provision":
        provision(request)
    elif action == "login":
        login(request)
    elif action == "project_intent_hook":
        return project_intent_hook(request)
    elif action == "discard_identity_hook":
        discard_identity_hook(request)
    elif action == "rail":
        profile(request["home"])
        result = subprocess.run(
            ["/bin/sh", "-c", request["command"]],
            input=request["input"].encode(),
            cwd=request["cwd"],
            env=resolve_environment(request["environment"]),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
        )
        return {"allowed": result.returncode == 0}
    elif action in ("catalog_create", "catalog_remove"):
        profile(request["home"])
        workspace = Path(request["workspace"])
        if workspace.parent != Path(request["home"]) or not workspace.name.startswith("catalog-"):
            raise ValueError("invalid catalog workspace")
        if action == "catalog_create":
            workspace.mkdir(mode=0o700)
        else:
            workspace.rmdir()
    else:
        pin, config = runtime(request)
        if action == "prepare_login":
            verified_settings(config, request["settings"])
            return {}
        if action == "usage":
            return read_usage(request)
        if action == "recovery_help":
            return recovery_help(request)
        if action == "recovery_prompt":
            return recovery_prompt(config, request)
        if action == "launch":
            verified_settings(config, request["settings"])
            os.execve(request["binary"],
                      [request["binary"], *pin["args"], "--disable-telemetry"],
                      resolve_environment(request["environment"]))
        if action != "probe":
            raise ValueError("unsupported operation")
        settings_path = config / "settings.json"
        try:
            settings_path.lstat()
        except FileNotFoundError:
            pass
        else:
            verify_settings(settings_path)
        return {"version": pin["version"]}
    return {}


if __name__ == "__main__":
    action = sys.argv[1] if len(sys.argv) >= 2 else ""
    try:
        os.umask(0o077)
        request = json.loads(sys.argv[2]) if len(sys.argv) == 3 else json.load(sys.stdin)
        print(json.dumps(main(action, request)))
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, subprocess.TimeoutExpired, tarfile.TarError) as exc:
        detail = str(exc) or exc.__class__.__name__
        if action == "login":
            print(f"Antigravity sign-in failed: {detail}", file=sys.stderr)
        else:
            print(json.dumps({"error": detail}))
            if action == "launch":
                print(f"Antigravity launch failed: {detail}", file=sys.stderr)
        sys.exit(1)
