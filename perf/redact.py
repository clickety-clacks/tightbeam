"""Remove private runner identity and paths before publishing a perf result tree."""
import os
from pathlib import Path
import pwd
import re
import socket
import sys
import tempfile


def path_replacements(account):
    paths = {
        account.pw_dir: "<home>",
        str(Path.home()): "<home>",
    }
    for key, label in (
        ("GITHUB_WORKSPACE", "<workspace>"),
        ("RUNNER_TEMP", "<runner-temp>"),
        ("PERF_OUTPUT", "<artifacts>"),
    ):
        if value := os.environ.get(key):
            paths[value] = label
    for original, label in sorted(paths.items(), key=lambda pair: -len(pair[0])):
        if original.startswith("/") and original != "/":
            yield re.compile(re.escape(original)), label
    yield re.compile(r"/(?:home|Users)/[^/\s\"'\\]+"), "<home>"


def identities(account):
    hostname = socket.gethostname()
    for name in {hostname, hostname.split(".")[0]} - {""}:
        yield name, re.IGNORECASE, "<host>"
    for name in {account.pw_name, Path(account.pw_dir).name} - {""}:
        yield name, 0, "<account>"


def redact(root):
    account = pwd.getpwuid(os.getuid())
    rules = list(path_replacements(account))
    filename_patterns = []
    for name, flags, label in identities(account):
        escaped = re.escape(name)
        rules.append((re.compile(rf"(?<![\w.-]){escaped}(?![\w.-])", flags), label))
        # Extensions and filename separators delimit names, including in directory entries.
        filename_patterns.append(re.compile(rf"(?<![^\W_]){escaped}(?![^\W_])", flags))

    for path in root.rglob("*"):
        if any(pattern.search(path.name) for pattern in filename_patterns):
            raise ValueError("private name in artifact path")
        if path.is_symlink():
            raise ValueError("symlink in artifact tree")
        if path.is_dir():
            continue
        if not path.is_file():
            raise ValueError("non-regular artifact")
        content = path.read_bytes().decode("utf-8")
        revised = content
        for pattern, label in rules:
            revised = pattern.sub(label, revised)
        if revised != content:
            with tempfile.NamedTemporaryFile(
                mode="w", encoding="utf-8", dir=path.parent, delete=False
            ) as file:
                temp = Path(file.name)
                try:
                    file.write(revised)
                    file.flush()
                    temp.replace(path)
                finally:
                    temp.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        root = Path(sys.argv[1])
        if not root.is_absolute() or not root.is_dir() or root.is_symlink():
            raise ValueError("invalid artifact tree")
        redact(root)
    except (OSError, ValueError, IndexError, KeyError):
        # A traceback can include the private paths this step is protecting.
        sys.exit(1)
