#!/usr/bin/env python3
"""Only omit native PR smoke when the full change set is known to be inert:
the listed documents and test files the smoke does not run."""

import re
import subprocess
import sys


INERT_PATHS = {
    b"docs/ASSIMILATION-E2E.md",
    b"docs/PATTERNS.md",
    b"reports/wi-a16-item-7-verification-0.1.16.md",
    b"reports/wi-a16-item-7-verification.md",
}


# The native smoke runs only these test files; a change to any other test file
# cannot change what the macOS smoke observes.
SMOKE_TESTS = {
    b"test/application_test.exs",
    b"test/containment_test.exs",
    b"test/known_models_package_test.exs",
}


def inert_path(path):
    if path in INERT_PATHS:
        return True
    return (
        path.startswith(b"test/")
        and not path.startswith((b"test/support/", b"test/fixtures/"))
        and re.fullmatch(rb"test/(?:.*/)?[^/]*_test\.(?:exs|py)", path) is not None
        and path not in SMOKE_TESTS
    )


def git(*args):
    return subprocess.check_output(["git", *args])


def inert_change(base, head):
    if not all(re.fullmatch(r"[0-9a-f]{40}", sha) for sha in (base, head)):
        return False
    if git("rev-parse", "HEAD").strip() != head.encode():
        return False
    if git("rev-parse", "--is-shallow-repository").strip() != b"false":
        return False
    ancestors = git("merge-base", "--all", base, head).splitlines()
    if len(ancestors) != 1:
        return False

    # Retain both paths of renames, and never exempt a file-type change.
    diff = ("diff", "--no-ext-diff", "--no-renames", ancestors[0].decode(), head)
    paths = git(*diff, "--name-only", "-z", "--").split(b"\0")[:-1]
    return bool(paths) and all(inert_path(path) for path in paths) and not git(
        *diff, "--diff-filter=T", "--name-only", "-z", "--"
    )


if __name__ == "__main__":
    try:
        inert = inert_change(*sys.argv[1:])
    except (TypeError, OSError, subprocess.CalledProcessError):
        inert = False
    print("inert" if inert else "smoke")
