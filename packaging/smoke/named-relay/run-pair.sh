#!/usr/bin/env bash
# Run the packaged people relay against one Harklight Server release and check that every process it
# started is gone, then do the same for a run that fails part-way.
#
#   run-pair.sh <tightbeam Linux package> <harklight-server Linux tarball> <out dir>
#
# Both files are already checked against their SHA256SUMS by the caller. Prints one PASS line per
# scenario; <out>/relay-pair.log and <out>/relay-pair-failure.log hold the two runs.
set -euo pipefail
archive=$(realpath "$1")
server=$(realpath "$2")
mkdir -p "$3"
out=$(realpath "$3")
here=$(dirname "$(realpath "$0")")
smoke="$here/../../gateway-smoke.py"
driver="$here/run-named-archive-evidence.sh"
archive_sha=$(sha256sum <"$archive" | cut -d ' ' -f 1)
server_sha=$(sha256sum <"$server" | cut -d ' ' -f 1)
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT

verify_teardown() {
  local pair_log=$1 scenario_exit=$2
  test "$(grep '^archive SHA-256 ' "$pair_log")" = "archive SHA-256 $archive_sha"
  grep -Fxq "Server archive $(basename "$server") SHA-256 $server_sha" "$pair_log"
  grep -q '^Disposable self-hosted Server listening on loopback ports ' "$pair_log"
  grep -q '^packaged gateway .*: verified owned process and sole loopback listener$' "$pair_log"
  grep -Fxq 'PASS bounded authenticated packaged people-wait' "$pair_log"
  awk '
    /^PAIR_TEARDOWN / {
      split($4, groups, "=")
      split($5, ports, "=")
      if (NF == 5 && $2 == "processes=absent" && $3 == "listeners=absent" &&
          groups[1] == "groups_checked" && groups[2] ~ /^[0-9]+$/ && groups[2] >= 3 &&
          ports[1] == "ports_checked" && ports[2] ~ /^[0-9]+$/ && ports[2] >= 4) pass++
      total++
    }
    END { exit !(total == 1 && pass == 1) }
  ' "$pair_log"
  test "$(grep '^PAIR_CLEANUP ' "$pair_log")" = \
    "PAIR_CLEANUP scenario_exit=$scenario_exit cleanup_exit=0 scratch=absent"
}

# The two runs share nothing, so the one that fails on purpose goes at the same time.
timeout --kill-after=10s 180s bash "$driver" "$archive" "$smoke" "$server" --fail-after-watcher-ready \
  >"$logs/failure" 2>&1 &
failure=$!
pair=0
bash "$driver" "$archive" "$smoke" "$server" 2>&1 | tee "$out/relay-pair.log" || pair=$?
status=0
wait "$failure" || status=$?
{
  printf 'Failure fixture observed exit=%s\n' "$status"
  sed -nE '/^(archive SHA-256 |Server archive |Disposable self-hosted Server listening |packaged gateway .*: verified owned process and sole loopback listener$|PASS bounded authenticated packaged people-wait$|PAIR_(FAULT|TEARDOWN|TEARDOWN_SCOPE|CLEANUP) )/p' "$logs/failure"
} >"$out/relay-pair-failure.log"
test "$pair" -eq 0
verify_teardown "$out/relay-pair.log" 0
if [[ "$status" == 124 || "$status" == 137 ]]; then
  echo "Failure fixture was timed out or killed. Detached-process cleanup is unverified." >&2
  exit 1
fi
test "$status" -eq 47
grep -Fxq 'PAIR_FAULT authenticated gateway ready and watcher active' "$logs/failure"
verify_teardown "$logs/failure" 47
echo "PASS a run that fails part-way leaves no process or listener behind"
