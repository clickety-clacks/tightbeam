#!/usr/bin/env bash
# Check the exact installer bytes before updating either channel's latest pointer.
set -euo pipefail

channels=${1:?usage: verify-public-install-channels.sh CHANNELS NPM_TARBALL TAP_COMMIT}
tarball=${2:?expected npm tarball}
tap_commit=${3:?public tap commit}
[[ "$tap_commit" =~ ^[0-9a-f]{40}$ ]] || {
  echo "release: expected an exact public tap commit" >&2
  exit 1
}

manifest="$channels/npm/package.json"
version=$(jq -er 'select(.name == "tightbeam") | .version' "$manifest")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+-build\.[0-9]+$ ]] || {
  echo "release: invalid generated npm version" >&2
  exit 1
}

registry=https://registry.npmjs.org
tap=https://github.com/clickety-clacks/homebrew-tap.git
formula_url="https://raw.githubusercontent.com/clickety-clacks/homebrew-tap/$tap_commit/Formula/tightbeam.rb"
tarball_url="$registry/tightbeam/-/tightbeam-$version.tgz"
integrity="sha512-$(openssl dgst -sha512 -binary "$tarball" | openssl base64 -A)"

# The tap ref check is repeated after reading the registry and formula.
# Reading a file at a commit does not prove that the tap currently serves it.
check_tap_ref() {
  local ref
  ref=$(git ls-remote --exit-code "$tap" refs/heads/main)
  [[ "$ref" == "$tap_commit"$'\t'refs/heads/main ]] || {
    echo "release: public tap main differs from the bound commit" >&2
    return 1
  }
}

check_tap_ref
curl -fsS --retry 5 --retry-all-errors "$registry/tightbeam/$version" |
  jq -e --arg version "$version" --arg integrity "$integrity" --arg tarball "$tarball_url" '
    .name == "tightbeam" and .version == $version
    and .dist.integrity == $integrity and .dist.tarball == $tarball
  ' >/dev/null
curl -fsS --retry 5 --retry-all-errors "$tarball_url" | cmp "$tarball" -
curl -fsS --retry 5 --retry-all-errors "$formula_url" | cmp "$channels/tightbeam.rb" -
check_tap_ref

formula_sha=$(sha256sum "$channels/tightbeam.rb")
jq -n --arg version "$version" --arg integrity "$integrity" \
  --arg tap_commit "$tap_commit" --arg formula_sha256 "${formula_sha%% *}" '
    {npm: {version: $version, integrity: $integrity},
     homebrew: {commit: $tap_commit, formula_sha256: $formula_sha256}}
  '
