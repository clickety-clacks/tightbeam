#!/bin/sh
# Tightbeam end-to-end harness. Runs the e2e/ suite against one package build
# in throwaway sandboxes on this host. See docs/E2E.md.
#
#   sh scripts/e2e.sh --package <candidate:RUN_ID | tag:vX.Y.Z+N | file:PATH.tgz | build:GIT_SHA> \
#     --select <full | major | flag:NAME | targeted> [--change BASE..HEAD] [--area a,b] \
#     [--jobs N] [--out DIR]
#
# Writes OUT/e2e-result.json and OUT/summary.md. Exit: 0 passed, 1 a test
# failed, 2 refused (arguments or package intake), 3 nothing ran.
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
exec mix run --no-start e2e/run.exs "$@"
