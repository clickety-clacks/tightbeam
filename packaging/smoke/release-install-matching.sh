#!/usr/bin/env bash
# Run the maintenance job's own has()/matches() helpers, under the job's shell
# options, on journal-sized inputs larger than a pipe buffer. The monitor loop
# must see a completion marker early in a long journal, and must not see one
# that is absent.
set -uo pipefail

job=${1:-packaging/release-install/maintenance-job.seed.sh}
[[ -r $job ]] || { echo "maintenance job not readable: $job" >&2; exit 2; }

# Copy each helper exactly as written, whether it fits on one line or not.
defs=$(awk '
  /^(matches|has)\(\) *\{/ { grab = 1 }
  grab { print }
  grab && (/\}[[:space:]]*$/ && /^(matches|has)\(\)/ || /^\}[[:space:]]*$/) { grab = 0 }
' "$job")
eval "$defs"
declare -F has >/dev/null && declare -F matches >/dev/null ||
  { echo "has() and matches() were not found in $job" >&2; exit 2; }

finish='database migration call finish_schema: finished'
failed_re='database migration (call [^:]+: failed|[^:]+: failed)'
noise=$(for i in $(seq 1 6000); do
  printf '%s [info] gateway heartbeat %05d with enough text to fill the journal quickly\n' "16:00:00.000" "$i"
done)
early="$finish"$'\n'"$noise"
late="$noise"$'\n'"$finish"
early_failure="database migration call ensure_schema: failed"$'\n'"$noise"
printf 'long journal input: %d bytes\n' "${#noise}"
(( ${#noise} > 4 * 65536 )) || { echo "noise is not larger than a pipe buffer" >&2; exit 2; }

failures=0
expect() {
  local want=$1 label=$2; shift 2
  local round got
  for round in $(seq 1 25); do
    if "$@"; then got=true; else got=false; fi
    if [[ $got != "$want" ]]; then
      printf 'FAIL %s: expected %s, got %s on round %d\n' "$label" "$want" "$got" "$round"
      failures=$((failures + 1))
      return
    fi
  done
  printf 'PASS %s (%s, 25 rounds)\n' "$label" "$want"
}

expect true  'fixed marker first in a long journal'      has "$early" "$finish"
expect true  'fixed marker last in a long journal'       has "$late" "$finish"
expect false 'fixed marker absent from a long journal'   has "$noise" "$finish"
expect true  'fixed marker in a short journal'           has "$finish" "$finish"
expect false 'fixed match does not treat . as a pattern' has 'finish_schemaXfinished' 'finish_schema.finished'
expect true  'failure pattern first in a long journal'   matches "$early_failure" "$failed_re"
expect false 'failure pattern absent from a long journal' matches "$noise" "$failed_re"
expect true  'pattern match treats . as a pattern'       matches 'finish_schemaXfinished' 'finish_schema.finished'
expect false 'pattern match is anchored when asked'      matches 'v24.1.0' '^24\.'

if (( failures )); then
  printf 'release-install matching: %d case(s) failed in %s\n' "$failures" "$job"
  exit 1
fi
printf 'release-install matching: all cases passed in %s\n' "$job"
