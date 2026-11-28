#!/usr/bin/env bash
set -euo pipefail
umask 077

archive=$(realpath "$1")
smoke=$(realpath "$2")
driver=$(dirname "$(realpath "$0")")
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
cd "$sandbox"

export RELAY_FAULT_SCRIPT="$driver/tightbeam-fault"
export RELAY_ARCHIVE="$archive" RELAY_GATEWAY_SMOKE="$smoke" RELAY_ARCHIVE_DRIVER="$driver/named-archive-runtime.py"

server=harklight-server-0.2.34-linux-x86_64.tar.gz
agent=harklight-agent-0.2.11-x86_64-unknown-linux-gnu.tar.gz
gh release download v0.2.34 --repo clickety-clacks/harklight-server --dir server \
  --pattern "$server" --pattern SHA256SUMS
gh release download v0.2.11 --repo clickety-clacks/harklight-agent --dir agent \
  --pattern "$agent" --pattern SHA256SUMS
printf '%s  %s\n' \
  72650dbc9ddebaeb9e8410491d5c458400dcbe49f4a2ce9275c408a83bf5aad3 server/"$server" \
  6bd2092a35fedc5340d450c4fa88a8d813c709d79494765c7a8b542c939cde74 agent/"$agent" |
  sha256sum --strict --check
for disabled in 0 1; do
  run="$sandbox/run-$disabled"
  mkdir "$run"
  cp -R server agent "$run/"
  (
    cd "$run"
    export E2E_GROUPS_DISABLED=$disabled
    bash "$driver/setup-release.sh" bash "$driver/enroll-and-test.sh"
  )
done
echo "Disposable stock Server and archive group acceptance completed."
