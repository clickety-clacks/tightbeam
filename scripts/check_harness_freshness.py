#!/usr/bin/env python3
"""Compare each harness version Tightbeam pins with the newest upstream release.

  check_harness_freshness.py check [--root DIR] [--output FILE]
  check_harness_freshness.py bump HARNESS [--root DIR]

`check` prints one JSON line per harness and writes the full report to
--output. It exits 0 when every gated pin equals upstream newest, 1 when a
gated pin is behind, and 2 when an upstream check could not run. A check
that cannot run is reported as `unchecked`, never as fresh.

`bump` rewrites one harness's pin sites to upstream newest and prints the old
and new versions as JSON. It changes only the quoted pin string in the
harness's declared pin files; other references, patch anchors and fixtures are
left for the bump PR's author, and CI shows what they break.

To add a harness or bundled binary, add one HARNESSES entry: its pin files
(the first holds the authoritative quoted pin, read by `pin_pattern`) and a
`latest` function that returns the newest upstream version or raises.
"""

import argparse
import json
import pathlib
import re
import sys
import urllib.parse
import urllib.request

TIMEOUT = 60


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "tightbeam-harness-freshness"})
    with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
        return response.read().decode()


def npm_latest(package):
    def latest():
        quoted = urllib.parse.quote(package, safe="@")
        version = json.loads(fetch(f"https://registry.npmjs.org/{quoted}/latest")).get("version")
        if not version:
            raise RuntimeError(f"npm registry returned no latest version for {package}")
        return version

    return latest


def cursor_latest():
    found = set(re.findall(r"downloads\.cursor\.com/lab/([^/\s\"']+)/", fetch("https://cursor.com/install")))
    if len(found) != 1:
        raise RuntimeError(f"cursor install script names {len(found)} versions, expected 1")
    return found.pop()


HARNESSES = [
    {
        "harness": "claude",
        "upstream": "npm @agentclientprotocol/claude-agent-acp",
        "pin_files": ["lib/tightbeam/harness/claude.ex", "lib/tightbeam/harness/claude_folded_prompt.ex"],
        "pin_pattern": r'@adapter_version\s+"([^"]+)"',
        "latest": npm_latest("@agentclientprotocol/claude-agent-acp"),
    },
    {
        "harness": "codex",
        "upstream": "npm @agentclientprotocol/codex-acp",
        "pin_files": ["lib/tightbeam/harness/codex.ex"],
        "pin_pattern": r'@adapter_version\s+"([^"]+)"',
        "latest": npm_latest("@agentclientprotocol/codex-acp"),
    },
    {
        "harness": "pi",
        "upstream": "npm pi-acp",
        "pin_files": ["lib/tightbeam/harness/pi.ex"],
        "pin_pattern": r'@adapter_version\s+"([^"]+)"',
        "latest": npm_latest("pi-acp"),
    },
    {
        "harness": "cursor",
        "upstream": "https://cursor.com/install",
        "pin_files": [
            "lib/tightbeam/harness/cursor.ex",
            "lib/tightbeam/harness/support.ex",
            "cli/src/cursor_execution_identity.rs",
        ],
        "pin_pattern": r'@adapter_version\s+"([^"]+)"',
        "latest": cursor_latest,
    },
]


def pinned(root, entry):
    source = (root / entry["pin_files"][0]).read_text()
    match = re.search(entry["pin_pattern"], source)
    if not match:
        raise RuntimeError(f"{entry['pin_files'][0]} has no pin matching {entry['pin_pattern']}")
    return match.group(1)


def antigravity_row(root):
    # Antigravity publishes no newest-version feed, so it is exempt from the
    # gate and the bump job. Each release instead names the version it was
    # tested with, taken from the hand-curated manifest.
    manifest = json.loads((root / "priv/antigravity/releases.json").read_text())
    platforms = {}
    for row in manifest:
        if "url" in row:
            platforms.setdefault(row["version"], []).append(row["platform"])
    if not platforms:
        raise RuntimeError("priv/antigravity/releases.json names no managed release")
    tested = "; ".join(
        f"{version} ({', '.join(sorted(names))})"
        for version, names in sorted(platforms.items(), reverse=True)
    )
    return {
        "harness": "antigravity",
        "upstream": "no upstream feed; newer versions can't be checked automatically",
        "pinned": tested,
        "gated": False,
        "status": "hand-curated",
        "release_note": f"Antigravity (agy): tested with {tested}. Antigravity publishes no "
        "version feed, so newer Antigravity versions can't be checked automatically.",
    }


def check(root):
    rows = []
    for entry in HARNESSES:
        row = {"harness": entry["harness"], "upstream": entry["upstream"], "gated": True}
        try:
            row["pinned"] = pinned(root, entry)
            row["latest"] = entry["latest"]()
            row["status"] = "fresh" if row["pinned"] == row["latest"] else "stale"
        except Exception as error:  # every failure is reported; none counts as fresh
            row["status"] = "unchecked"
            row["error"] = f"{type(error).__name__}: {error}"
        rows.append(row)
    try:
        rows.append(antigravity_row(root))
    except Exception as error:
        rows.append({"harness": "antigravity", "gated": False, "status": "unchecked",
                     "error": f"{type(error).__name__}: {error}"})
    gated = [row for row in rows if row["gated"]]
    summary = {
        "stale": sorted(row["harness"] for row in gated if row["status"] == "stale"),
        "unchecked": sorted(row["harness"] for row in gated if row["status"] == "unchecked"),
    }
    summary["result"] = "unchecked" if summary["unchecked"] else "stale" if summary["stale"] else "fresh"
    return {"schema": "tightbeam-harness-freshness/v1", "harnesses": rows, "summary": summary}


def bump(root, name):
    entry = next((e for e in HARNESSES if e["harness"] == name), None)
    if entry is None:
        raise SystemExit(f"unknown harness {name!r}")
    old, new = pinned(root, entry), entry["latest"]()
    changed = []
    if old != new:
        for relative in entry["pin_files"]:
            path = root / relative
            text = path.read_text()
            updated = text.replace(f'"{old}"', f'"{new}"')
            if updated == text:
                raise SystemExit(f"{relative} does not contain the pin \"{old}\"")
            path.write_text(updated)
            changed.append(relative)
    return {"harness": name, "from": old, "to": new, "files": changed}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["check", "bump"])
    parser.add_argument("harness", nargs="?")
    parser.add_argument("--root", type=pathlib.Path, default=pathlib.Path(__file__).resolve().parent.parent)
    parser.add_argument("--output", type=pathlib.Path)
    args = parser.parse_args()

    if args.command == "bump":
        if not args.harness:
            parser.error("bump needs a harness name")
        print(json.dumps(bump(args.root, args.harness), sort_keys=True))
        return 0

    report = check(args.root)
    for row in report["harnesses"]:
        print(json.dumps(row, sort_keys=True))
    print(json.dumps(report["summary"], sort_keys=True))
    if args.output:
        args.output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    return {"fresh": 0, "stale": 1, "unchecked": 2}[report["summary"]["result"]]


if __name__ == "__main__":
    sys.exit(main())
