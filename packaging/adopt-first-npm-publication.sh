#!/usr/bin/env bash
# Exact, read-only recovery for Tightbeam +5741. The workflow owns receipt issuance.
set -euo pipefail

payload=${1:?original sealed payload directory}
receipts=${2:?new receipt directory}
helpers=$(dirname -- "${BASH_SOURCE[0]}")
version=0.1.17-build.5741
plan="$payload/installer-stage.json"
sha256sum --strict --check <<SUMS
77379cf028f45198c5f8b6427a3c8dd9224ebfc6fb0b8b4641043f2f8c662501  $payload/payload.sha256
SUMS
(cd "$payload" && sha256sum --strict --check payload.sha256)
jq -e '
  .tag == "v0.1.17+5741" and .source_sha == "21858b93f1e9f6c6fdf22db06c2453afb5e92602"
  and .candidate_run_id == "46211334877" and .stage_run_id == "46521628814"
  and .workflow_sha == "d6105a22a3907937d739fa7bd8cc1e282437a113"
  and .npm_previous_latest == "" and .github_previous_latest == "v0.1.16+4304"
  and .npm_version == "0.1.17-build.5741" and .npm_tarball == "tightbeam-0.1.17-build.5741.tgz"
' "$plan" >/dev/null
find "$payload/release" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort |
  diff -u - <(printf '%s\n' SHA256SUMS release-candidate-manifest.json release-provenance.json \
    tightbeam-0.1.17-darwin-aarch64-21858b9.tgz tightbeam-0.1.17-linux-x86_64-21858b9.tgz)
scratch=$(mktemp -d)
trap 'rm -r -- "$scratch"' EXIT
bash "$helpers/publish-release-assets.sh" verify "$payload" > "$scratch/github.json"
jq -e '.id == 463994179 and .prerelease == true and .latest == "v0.1.16+4304"' "$scratch/github.json" >/dev/null
bash "$helpers/publish-npm-install-channel.sh" verify "$payload/tightbeam-$version.tgz" \
  "$version" "" first-publication-5741 > "$scratch/npm.json"
jq -e --slurpfile plan "$plan" '
  .previous_latest == "" and .integrity == $plan[0].npm_integrity
' "$scratch/npm.json" >/dev/null
mkdir -- "$receipts"
cp "$scratch/github.json" "$scratch/npm.json" "$receipts/"
cp "$plan" "$receipts/"
sha256sum "$payload/payload.sha256" "$payload/channels/tightbeam.rb" > "$receipts/publication-inputs.sha256"
