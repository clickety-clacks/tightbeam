"""Remove private runner identity and paths before publishing a perf result tree."""
import os
from pathlib import Path
import pwd
import re
import socket
import sys
import tempfile


def replacements():
    account = pwd.getpwuid(os.getuid())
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

    for name in {socket.gethostname(), socket.gethostname().split(".")[0]} - {""}:
        yield re.compile(rf"(?<![\w.-]){re.escape(name)}(?![\w.-])", re.IGNORECASE), "<host>"
    for user in {account.pw_name, Path(account.pw_dir).name} - {""}:
        yield re.compile(rf"(?<![\w.-]){re.escape(user)}(?![\w.-])"), "<account>"


def redact(root):
    rules = tuple(replacements())
    for path in root.rglob("*"):
        if any(pattern.search(str(path.relative_to(root))) for pattern, _ in rules):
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
