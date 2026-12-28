#!/bin/sh
# Tightbeam end-to-end harness. Runs the e2e/ suite against one package build
# in throwaway sandboxes on this host. See docs/E2E.md.
#
#   sh scripts/e2e.sh --package <candidate:RUN_ID | tag:vX.Y.Z+N | file:PATH.tgz | build:GIT_SHA> \
#     --select <full | major | flag:NAME | targeted | real:codex:steer-current-turn | real:claude:smoke | real:claude:first-run | real:claude:current-models | real:opencode-anthropic:restart> [--change BASE..HEAD] [--area a,b] \
#     [--jobs N] [--out DIR]
#
# Writes OUT/e2e-result.json and OUT/summary.md. Exit: 0 passed, 1 a test
# failed, 2 refused (arguments or package intake), 3 not a pass with nothing
# failed (nothing ran, or a full run was incomplete).
set -eu

# Test hosts may keep their toolchain PATH here for non-interactive shells.
if [ -f "$HOME/.config/tightbeam-test/env.sh" ]; then
  . "$HOME/.config/tightbeam-test/env.sh"
fi

cd "$(dirname "$0")/.."

# No inherited Tightbeam or release variable may reach the harness or any
# sandbox gateway (the same hygiene as scripts/verify_mix.sh).
for name in $(env | awk -F= '/^(TIGHTBEAM|RELEASE)_[A-Za-z0-9_]*=/ {print $1}'); do
  unset "$name"
done

mix deps.get >/dev/null

# The run's scratch directory. Each sandbox gateway runs in its own session,
# so it would outlive a harness that is interrupted (a cancelled workflow, a
# timeout) or dies on its own (a crash, a kill). Whenever the harness ends,
# this script stops every sandbox gateway still recorded under the run
# directory with its packaged stop, ends anything still running from there,
# and removes it. After a clean run there is nothing left to stop.
scratch="${TB_E2E_SCRATCH:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}}"
mkdir -p "$scratch"
TB_E2E_RUN_ROOT=$(mktemp -d "$scratch/e2e-XXXXXX")
export TB_E2E_RUN_ROOT
# Every CLI the run starts looks for .tightbeam-session only inside the run
# directory, so a scratch directory inside an agent workdir never reaches that
# agent's gateway. The CLI compares against its physical working directory.
TIGHTBEAM_SESSION_DISCOVERY_ROOT=$(cd "$TB_E2E_RUN_ROOT" && pwd -P)
export TIGHTBEAM_SESSION_DISCOVERY_ROOT
child=

stop_leftovers() {
  gateway="$TB_E2E_RUN_ROOT/package/tightbeam/bin/tightbeam-gateway"
  for state in "$TB_E2E_RUN_ROOT"/tests/*/base/gateway.json; do
    [ -f "$state" ] && [ -x "$gateway" ] || continue
    TIGHTBEAM_BASE_DIR=$(dirname "$state") "$gateway" stop >/dev/null 2>&1 || true
  done
  if pkill -TERM -f "$TB_E2E_RUN_ROOT/" 2>/dev/null; then
    sleep 5
    pkill -KILL -f "$TB_E2E_RUN_ROOT/" 2>/dev/null || true
  fi
}

interrupted() {
  trap '' INT TERM HUP
  echo "e2e: interrupted; stopping the sandbox gateways" >&2
  if [ -n "$child" ]; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  fi
  stop_leftovers
  rm -rf "$TB_E2E_RUN_ROOT"
  exit "$1"
}

trap 'interrupted 130' INT
trap 'interrupted 143' TERM
trap 'interrupted 129' HUP

set +e
mix run --no-start e2e/run.exs "$@" &
child=$!
wait "$child"
status=$?
trap '' INT TERM HUP
stop_leftovers
rm -rf "$TB_E2E_RUN_ROOT"
exit "$status"
