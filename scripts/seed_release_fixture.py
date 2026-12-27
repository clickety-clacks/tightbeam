#!/usr/bin/env python3
"""Generate a public SQLite dump from a verified Linux release archive."""
import argparse
import os
from pathlib import Path
import re
import socket
import sqlite3
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LIMIT = 1_000_000
REQUIRED_TABLES = (
    "sessions", "assignments", "attests", "artifacts", "wakes",
    "decision_requests", "work_items", "users", "schema_stamp", "admin_projection_versions",
)
GENERATED_VALUE = re.compile(
    r"(?P<uuid>[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})"
    r"|(?P<short>(?:wi|art|dr|asg|att)_[0-9a-f]{8,32})(?![-0-9a-f])\b"
    r"|(?P<token>tb[a-z]*_[A-Za-z0-9_-]{24,})"
)


def canonical_dump(db, scratch):
    dump = subprocess.check_output(["sqlite3", "-batch", "-bail", db, ".dump"], text=True)
    values = {}
    derived_hash = re.compile(r"(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])")
    # These rows store opaque correlation keys derived from the random IDs.
    # Preserve every occurrence of each key, including embedded references.
    hashes = dict.fromkeys(
        match[0]
        for line in dump.splitlines()
        if line.startswith(("INSERT INTO row_reaction_actions ", "INSERT INTO decision_requests "))
        for match in derived_hash.finditer(line)
    )
    hashes = {digest: f"{index:064x}" for index, digest in enumerate(hashes, 1)}

    timestamps = re.compile(r"(?<![0-9a-f])[0-9]{13}(?![0-9a-f])")

    def canonical_time(match):
        value = int(match[0])
        # The clock is started at a fixed instant, but BEAM advances it using
        # monotonic time. Remove sub-run drift while keeping configured delays.
        if 1_735_689_600_000 <= value < 3_400_000_000_000:
            return str(value - value % 600_000)
        return match[0]

    def canonical_value(match):
        value = match[0]
        if value not in values:
            index = len(values) + 1
            if match.lastgroup == "uuid":
                replacement = f"00000000-0000-4000-8000-{index:012x}"
            elif match.lastgroup == "short":
                prefix, suffix = value.split("_")
                replacement = f"{prefix}_{index:0{len(suffix)}x}"
            else:
                replacement = f"fixture-token-{index}"
            values[value] = replacement
        return values[value]

    # Startup and command handlers create the rows. Normalize generated IDs and
    # the disposable environment in the export, retaining references between rows.
    lines = []
    for line in dump.splitlines(keepends=True):
        if not line.startswith((".restrict ", ".unrestrict ")):
            line = GENERATED_VALUE.sub(canonical_value, line.replace(str(scratch), "/fixture"))
            line = derived_hash.sub(lambda match: hashes.get(match[0], match[0]), line)
            lines.append(timestamps.sub(canonical_time, line))
    return "".join(lines)


def generate(archive, faketime, output):
    with tempfile.TemporaryDirectory(prefix="tightbeam-fixture-") as tmp:
        scratch = Path(tmp)
        for folder in ("home", "tools", "base"):
            (scratch / folder).mkdir()
        subprocess.run(
            ["tar", "-xzf", archive, "-C", scratch], check=True, timeout=60
        )
        claude = scratch / "tools/claude"
        claude.write_text('#!/bin/sh\n[ "${1-}" = --version ] || exit 64\necho "2.1.280"\n')
        claude.chmod(0o700)
        # Boot starts adapter provisioning asynchronously. This fixture only
        # seeds database rows and never launches a harness, so keep npm from
        # writing in scratch after the gateway exits.
        npm = scratch / "tools/npm"
        npm.write_text('#!/bin/sh\necho "Adapter installation is disabled for release fixture seeding." >&2\nexit 1\n')
        npm.chmod(0o700)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        env = {
            "PATH": f"{scratch / 'tools'}:{os.environ['PATH']}",
            "HOME": str(scratch / "home"),
            "TMPDIR": str(scratch),
            "LC_ALL": "C",
            "npm_config_offline": "true",
            "TZ": "UTC",
            "TIGHTBEAM_BASE_DIR": str(scratch / "base"),
            "TIGHTBEAM_PORT": str(port),
            # Never the real release feed.
            "TIGHTBEAM_UPDATE_FEED_URL": "http://127.0.0.1:9/",
            "TIGHTBEAM_DEFAULT_HARNESS": "claude",
            "TIGHTBEAM_LOCAL_HOST_NAME": "fixture",
            "TB_FIXTURE_SEED": str(ROOT / "scripts/seed_release_fixture.exs"),
            "ERL_FLAGS": "+S 2:2 +SDcpu 1 +SDio 1",
            "LD_PRELOAD": str(faketime),
            "FAKETIME": "2025-01-01 00:00:00",
            "FAKETIME_DONT_FAKE_MONOTONIC": "1",
        }
        subprocess.run(
            [scratch / "tightbeam/bin/tightbeam-gateway", "eval",
             'false = Node.alive?(); {:ok, _} = Application.ensure_all_started(:tightbeam); '
             'Code.require_file(System.fetch_env!("TB_FIXTURE_SEED")); '
             ':ok = Application.stop(:tightbeam)'],
            cwd=scratch, env=env, check=True, timeout=120,
        )
        db = scratch / "base/state.db"
        dump = canonical_dump(db, scratch)
        size = len(dump.encode())
        if size > LIMIT:
            raise SystemExit(f"Release fixture is {size} bytes (limit {LIMIT}). Stopped.")
        with sqlite3.connect(scratch / "restored.db") as restored:
            restored.executescript(dump)
            if restored.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
                raise ValueError("fixture failed integrity_check")
            if restored.execute("PRAGMA foreign_key_check").fetchall():
                raise ValueError("fixture failed foreign_key_check")
            for table in REQUIRED_TABLES:
                if restored.execute(f"SELECT 1 FROM {table} LIMIT 1").fetchone() is None:
                    raise ValueError(f"release seed left {table} empty")
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(dump, encoding="utf-8")
        print(f"Generated {output.name} ({size} bytes)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--faketime", type=Path, required=True)
    args = parser.parse_args()
    generate(args.archive.resolve(), args.faketime.resolve(), args.output.resolve())
