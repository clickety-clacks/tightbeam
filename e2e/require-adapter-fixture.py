"""Require the requested adapter's scripted fixture in a native targeted report."""
import json
from pathlib import Path
import sys


# Cursor and Antigravity fixtures run from a gateway booted on the Claude leg.
# Pi and OpenCode supply their own model and run independently of harness legs.
CONVERSE = "J1 converse, tool use, image and file"
FIXTURES = {
    "claude": ("converse", CONVERSE, "claude", "scripted"),
    "codex": ("converse", CONVERSE, "codex", "scripted"),
    "cursor": ("converse", "cursor's adapter reports that its sign-in has nothing to renew",
               "claude", "scripted"),
    "antigravity": ("converse", "a first sign-in with onboard antigravity runs a session that answers",
                    "claude", "scripted"),
    "pi": ("pi-launch", "a pi agent answers a turn from a base under a type:module package.json",
           None, None),
    "opencode": ("opencode", "a local provider named like a cloud one stays apart from it",
                 None, None),
}


def main(component, report):
    expected = FIXTURES[component]
    for row in json.loads(Path(report).read_text())["tests"]:
        fixture = (row["area"], row["name"], row["harness"], row["model_source"])
        if fixture == expected and row["status"] == "pass":
            print(f"{component} fixture passed: {row['name']}")
            return 0
    print(f"No passing {component} fixture: {expected[1]}", file=sys.stderr)
    return 3


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
