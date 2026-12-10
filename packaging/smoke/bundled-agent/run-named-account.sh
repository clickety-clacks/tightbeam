#!/usr/bin/env bash
# Linux: the packaged Agent against a disposable released Harklight Server.
set -euo pipefail
umask 077
archive=$(realpath "$1")
driver=$(dirname "$(realpath "$0")")
sandbox=$(mktemp -d)
trap 'cd /; rm -rf -- "$sandbox"' EXIT
cd "$sandbox"
server=harklight-server-0.2.34-linux-x86_64.tar.gz
gh release download v0.2.34 --repo clickety-clacks/harklight-server --dir server \
  --pattern "$server" --pattern SHA256SUMS
printf '%s  %s\n' 72650dbc9ddebaeb9e8410491d5c458400dcbe49f4a2ce9275c408a83bf5aad3 server/"$server" |
  sha256sum --strict --check
bash "$driver/../named-relay/setup-release.sh" python3 "$driver/bundled-agent.py" "$archive"
