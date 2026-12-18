#!/usr/bin/env bash
# Run a command (normally `tightbeam-gateway start`) next to the fake model
# server, without a network sandbox. Used for scripted legs where the package
# supports TIGHTBEAM_TEST_PROVIDER_BASE_URLS but Linux namespaces are not
# available (macOS): Tightbeam's own provider calls and the harnesses' model
# traffic go to the fake because of that setting and codex's config.toml, not
# because the network is sealed, so outside attempts are not recorded here.
#
#   with-fake.sh --dir DIR --fake-port PORT --fake-script RULES.json
#                --fake-log REQUESTS.jsonl -- COMMAND [ARGS...]
#
# SIGTERM stops the command and then the fake. Exit status is the command's.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
dir="" fake_port="" fake_script="" fake_log=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) dir="$2"; shift 2 ;;
    --fake-port) fake_port="$2"; shift 2 ;;
    --fake-script) fake_script="$2"; shift 2 ;;
    --fake-log) fake_log="$2"; shift 2 ;;
    --) shift; break ;;
    *) echo "with-fake: unknown argument $1" >&2; exit 64 ;;
  esac
done
if [ -z "$dir" ] || [ -z "$fake_port" ] || [ -z "$fake_script" ] || [ -z "$fake_log" ] || [ $# -eq 0 ]; then
  echo "usage: with-fake.sh --dir DIR --fake-port PORT --fake-script F --fake-log L -- COMMAND..." >&2
  exit 64
fi

mkdir -p "$dir"
python3 -I "$here/../fake_model/fake_model.py" --port "$fake_port" --script "$fake_script" --log "$fake_log" \
  > "$dir/fake_model.out" 2>&1 &
fake=$!
for _ in $(seq 1 50); do
  (exec 3<>"/dev/tcp/127.0.0.1/$fake_port") 2>/dev/null && break
  sleep 0.1
done
child=""
stop() {
  if [ -n "$child" ]; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  fi
  kill "$fake" 2>/dev/null || true
}
trap 'stop; exit 143' TERM INT
"$@" & child=$!
set +e; wait "$child"; status=$?; set -e
child=""
stop
exit "$status"
