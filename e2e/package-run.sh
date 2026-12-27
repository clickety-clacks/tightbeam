#!/bin/sh
# Submit one built component to the fleet. The runner admits the job and
# returns the native command's result. Install-channel jobs use their hosted CI.
set -eu
here=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
component=${1:?Select gateway, cli, satellite, selector, toplines-unicode, an adapter, known-models, or gateway-smoke}
platform=${2:?Select linux or macos}
shift 2
case "$component" in
  gateway|cli) area=core ;;
  satellite) area=satellite-cli ;;
  selector) area=select-cjs ;;
  claude|codex|antigravity|cursor) area=converse ;;
  pi) area=pi-launch ;;
  opencode|toplines-unicode) area=$component ;;
  known-models|gateway-smoke) area=$component ;;
  *) echo "Unknown component: $component" >&2; exit 2 ;;
esac
runner=${ORG_E2E_RUNNER:-$(command -v org-e2e || :)}
: "${runner:?Set ORG_E2E_RUNNER or add org-e2e to PATH}"
project=$(mktemp -d)
trap 'rm -rf "$project"' EXIT
trap 'exit 1' HUP INT TERM
python3 "$runner" init "$project"
harness=$project/org-e2e
# Each manifest names one input. A valid source checksum must not mask an
# absent or malformed package checksum (or vice versa).
write_checksum() {
  digest=$(cat "$here/$1") || return 1
  case "$digest" in
    *[!0123456789abcdefABCDEF]*) echo "Invalid digest in $1" >&2; return 1 ;;
  esac
  if [ "${#digest}" -ne 64 ]; then echo "Invalid digest in $1" >&2; return 1; fi
  printf '%s  %s\n' "$digest" "$2"
}
write_checksum source-sha256 source.tar.gz > "$project/source.sum"
if [ "$area" = known-models ]; then
  (cd "$here" && shasum -a 256 -c "$project/source.sum")
  tar -xzf "$here/source.tar.gz" -C "$harness/inputs" \
    packaging/known-models-site-pull/pull.sh test/known_models_site_pull_test.py
  cat > "$harness/journey.sh" <<'MODEL_LIST'
#!/bin/bash
set -eu
cd "$ORG_E2E_INPUTS"
exec python3 -I test/known_models_site_pull_test.py -v SitePullTest.test_pull_cases
MODEL_LIST
  python3 "$runner" run "$project" "$platform" "$@"
  exit
fi
package=$(cat "$here/package-name")
cp "$here/../$package" "$here/source.tar.gz" "$here/package-name" "$harness/inputs/"
write_checksum package-sha256 "$package" > "$harness/inputs/SHA256SUMS"
cp "$project/source.sum" "$harness/inputs/source.sum"
printf '%s\n' "$area" > "$harness/inputs/area"
printf '%s\n' "$component" > "$harness/inputs/component"
cat > "$harness/journey.sh" <<'JOURNEY'
#!/bin/bash
set -eu
cd "$ORG_E2E_INPUTS"
shasum -a 256 -c SHA256SUMS
shasum -a 256 -c source.sum
package="$ORG_E2E_INPUTS/$(cat package-name)"
area=$(cat area)
component=$(cat component)
cd "$ORG_E2E_WORK"
mkdir source
tar -xzf "$ORG_E2E_INPUTS/source.tar.gz" -C source
cd source
if [ "$area" = core ]; then
  # Source-distribution builds can have no release identity. Their packaged
  # restart journey works without selecting a predecessor for an upgrade.
  tar -tzf "$package" > "$ORG_E2E_WORK/package-members"
  if ! grep -Eq '^tightbeam/(release-provenance|setup-build)\.json$' "$ORG_E2E_WORK/package-members"; then
    area=gateway-smoke
  fi
fi
if [ "$area" = gateway-smoke ]; then exec python3 packaging/gateway-smoke.py "$package"; fi
out="$ORG_E2E_WORK/results"
status=0
sh scripts/e2e.sh --package "file:$package" --select targeted --area "$area" --out "$out" || status=$?
if [ -f "$out/summary.md" ]; then cat "$out/summary.md"; fi
if [ "$status" -ne 0 ]; then exit "$status"; fi
case "$component" in
  claude|codex|cursor|antigravity|pi|opencode)
    exec python3 e2e/require-adapter-fixture.py "$component" "$out/e2e-result.json" ;;
esac
JOURNEY
python3 "$runner" run "$project" "$platform" "$@"
