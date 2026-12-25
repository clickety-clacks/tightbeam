#!/usr/bin/env bash
set -euo pipefail
umask 077

archive=$(realpath "$1")
smoke=$(realpath "$2")
server_archive=$(realpath "$3")
case "${4-}" in
  '') export E2E_FAIL_AFTER_WATCHER_READY=0 ;;
  --fail-after-watcher-ready) export E2E_FAIL_AFTER_WATCHER_READY=1 ;;
  *) exit 64 ;;
esac
archive_sha=$(sha256sum <"$archive" | cut -d ' ' -f 1)
printf 'archive SHA-256 %s\n' "$archive_sha"
driver=$(dirname "$(realpath "$0")")
sandbox=$(mktemp -d)
finish() {
  local scenario_status=$? cleanup_status=0 scratch=unverified
  trap - EXIT
  if ! cd / || ! python3 "$driver/pair-teardown.py" "$sandbox"; then
    cleanup_status=1
  fi
  if rm -rf -- "$sandbox" && [[ ! -e "$sandbox" && ! -L "$sandbox" ]]; then
    scratch=absent
  else
    cleanup_status=1
  fi
  printf 'PAIR_CLEANUP scenario_exit=%s cleanup_exit=%s scratch=%s\n' \
    "$scenario_status" "$cleanup_status" "$scratch"
  if (( scenario_status != 0 )); then
    exit "$scenario_status"
  fi
  exit "$cleanup_status"
}
trap finish EXIT
cd "$sandbox"
export E2E_CLEANUP_TARGETS="$sandbox/cleanup-targets"
: >"$E2E_CLEANUP_TARGETS"

export RELAY_FAULT_SCRIPT="$driver/tightbeam-fault"
export RELAY_ARCHIVE="$archive" RELAY_GATEWAY_SMOKE="$smoke" RELAY_ARCHIVE_DRIVER="$driver/named-archive-runtime.py"

mkdir server
cp "$server_archive" server/
printf 'Server archive %s SHA-256 %s\n' "$(basename "$server_archive")" \
  "$(sha256sum <"$server_archive" | cut -d ' ' -f 1)"
# The relay runs the Agent this package carries.
mkdir bundle
tar -xzf "$archive" -C bundle tightbeam/libexec/harklight-agent
run_variant() {
  local run="$sandbox/run-$1"
  mkdir "$run"
  cp -R server bundle "$run/"
  cd "$run"
  export E2E_GROUPS_DISABLED=$1
  bash "$driver/setup-release.sh" bash "$driver/enroll-and-test.sh"
}
# Groups on, and groups off until a restart: each has its own Server, gateway and state, so they run
# together. The failure fixture stops in the first and never needs the second.
variants=(0 1)
[[ $E2E_FAIL_AFTER_WATCHER_READY == 1 ]] && variants=(0)
pids=()
for disabled in "${variants[@]}"; do
  (run_variant "$disabled") >"$sandbox/variant-$disabled.log" 2>&1 &
  pids+=("$!")
done
result=0
for index in "${!variants[@]}"; do
  wait "${pids[$index]}" || result=$?
  cat "$sandbox/variant-${variants[$index]}.log"
done
(( result == 0 )) || exit "$result"
echo "Disposable stock Server and archive group acceptance completed."
