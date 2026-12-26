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
if [ "$area" = known-models ]; then
  (cd "$here" && printf '%s  source.tar.gz\n' "$(cat source-sha256)" | shasum -a 256 -c -)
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
printf '%s  %s\n' "$(cat "$here/package-sha256")" "$package" > "$harness/inputs/SHA256SUMS"
printf '%s  source.tar.gz\n' "$(cat "$here/source-sha256")" >> "$harness/inputs/SHA256SUMS"
printf '%s\n' "$area" > "$harness/inputs/area"
cat > "$harness/journey.sh" <<'JOURNEY'
#!/bin/bash
set -eu
cd "$ORG_E2E_INPUTS"
shasum -a 256 -c SHA256SUMS
package="$ORG_E2E_INPUTS/$(cat package-name)"
area=$(cat area)
cd "$ORG_E2E_WORK"
mkdir source
tar -xzf "$ORG_E2E_INPUTS/source.tar.gz" -C source
cd source
if [ "$area" = gateway-smoke ]; then exec python3 packaging/gateway-smoke.py "$package"; fi
out="$ORG_E2E_WORK/results"
status=0
sh scripts/e2e.sh --package "file:$package" --select targeted --area "$area" --out "$out" || status=$?
if [ -f "$out/summary.md" ]; then cat "$out/summary.md"; fi
exit "$status"
JOURNEY
python3 "$runner" run "$project" "$platform" "$@"
