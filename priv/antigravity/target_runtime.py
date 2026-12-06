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
    info = path.lstat()
    return stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o077


def regular_bytes(path):
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError("not a regular file")
    return path.read_bytes()


def replace(path, data):
    fd, temporary = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def profile(home):
    home = Path(home)
    config = home / ".gemini" / "antigravity-cli"
    if not home.is_absolute() or not all(map(private_directory, (home, config.parent, config))):
        raise ValueError("native profile unavailable")
    return config


def runtime(request):
    path = Path(request["binary"])
    config = profile(request["home"])
    info = path.lstat()
    if not path.is_absolute() or not stat.S_ISREG(info.st_mode) or not os.access(path, os.X_OK):
        raise ValueError("unverified binary")
    pin = request["pins"][file_digest(path, "sha256")]
    if pin["platform"] != target_platform():
        raise ValueError("binary platform mismatch")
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
        if not private_directory(directory):
            raise ValueError("invalid managed directory")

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


def same_settings(current, expected):
    return json.dumps(current, sort_keys=True) == json.dumps(expected, sort_keys=True)


def verified_settings(config, expected):
    path = config / "settings.json"
    try:
        with path.open("x", encoding="utf-8") as stream:
            json.dump(expected, stream)
    except FileExistsError:
        if not same_settings(json.loads(regular_bytes(path)), expected):
            raise ValueError("unexpected profile settings")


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


def main(action, request):
    if action == "provision":
        provision(request)
    elif action == "login":
        login(request)
    elif action == "discard_identity_hook":
        discard_identity_hook(request)
    elif action == "rail":
        profile(request["home"])
        result = subprocess.run(
            ["/bin/sh", "-c", request["command"]],
            input=request["input"].encode(),
            cwd=request["cwd"],
            env=request["environment"],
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
        if action == "launch":
            verified_settings(config, request["settings"])
            os.execve(request["binary"],
                      [request["binary"], *pin["args"], "--disable-telemetry"],
                      request["environment"])
        if action != "probe":
            raise ValueError("unsupported operation")
        try:
            current = json.loads(regular_bytes(config / "settings.json"))
            if not same_settings(current, request["settings"]):
                raise ValueError("unexpected profile settings")
        except FileNotFoundError:
            pass
        return {"version": pin["version"]}
    return {}


if __name__ == "__main__":
    try:
        os.umask(0o077)
        request = json.loads(sys.argv[2]) if len(sys.argv) == 3 else json.load(sys.stdin)
        print(json.dumps(main(sys.argv[1], request)))
    except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, subprocess.TimeoutExpired, tarfile.TarError):
        sys.exit(1)
