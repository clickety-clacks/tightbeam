#!/usr/bin/env bash
# Linux: the packaged Agent against a disposable released Harklight Server.
#   run-named-account.sh <tightbeam Linux package> <harklight-server Linux tarball>
set -euo pipefail
umask 077
archive=$(realpath "$1")
server_archive=$(realpath "$2")
driver=$(dirname "$(realpath "$0")")
sandbox=$(mktemp -d)
trap 'cd /; rm -rf -- "$sandbox"' EXIT
cd "$sandbox"
mkdir server
cp "$server_archive" server/
bash "$driver/../named-relay/setup-release.sh" python3 "$driver/bundled-agent.py" "$archive"
