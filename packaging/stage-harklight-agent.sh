#!/bin/sh
# Put the pinned Harklight Agent release into the payload's libexec/,
# which is on no PATH. The archive is verified against that release's
# SHA256SUMS, and libexec/harklight-agent.json records what was taken. Any
# failed step fails the package build. A person's own harklight-agent is
# neither read nor changed.
set -eu

payload=$1
case "$2-$3" in
  linux-x86_64)
    target=x86_64-unknown-linux-gnu
    pinned=59f1a8caf34cf1ed78c225d664b246109b1c14987366016440d7e492a8721de8 ;;
  darwin-aarch64)
    target=aarch64-apple-darwin
    pinned=83aada473120cd181e728340e5eeaff15954083a81c6713931b661f576fabdba ;;
  *) echo "harklight agent: unsupported platform $2-$3" >&2; exit 1 ;;
esac
repository=https://github.com/clickety-clacks/harklight-agent
tag=v0.2.54
download=$(mktemp -d)
trap 'rm -rf "$download"' EXIT HUP INT TERM
fetch() {
  curl --fail --silent --show-error --location --retry 3 "$@"
}

version=${tag#v}
name="harklight-agent-$version-$target"
asset="$name.tar.gz"

fetch --output "$download/SHA256SUMS" "$repository/releases/download/$tag/SHA256SUMS"
fetch --output "$download/$asset" "$repository/releases/download/$tag/$asset"
expected=$(awk -v asset="$asset" '$2 == asset { print $1 }' "$download/SHA256SUMS")
actual=$(shasum -a 256 "$download/$asset" | cut -d ' ' -f 1)
if [ "$actual" != "$pinned" ]; then
  echo "harklight agent: SHA-256 mismatch for $asset: pinned '$pinned', got $actual" >&2
  exit 1
fi
if [ "$actual" != "$expected" ]; then
  echo "harklight agent: SHA-256 mismatch for $asset: SHA256SUMS says '$expected', got $actual" >&2
  exit 1
fi
fetch --output "$download/LICENSE" \
  "https://raw.githubusercontent.com/clickety-clacks/harklight-agent/$tag/LICENSE"
tar -xzf "$download/$asset" -C "$download" \
  "$name/harklight-agent" "$name/THIRD_PARTY_NOTICES.txt"

install -d -m 0755 "$payload/libexec"
install -m 0755 "$download/$name/harklight-agent" "$payload/libexec/harklight-agent"
install -m 0644 "$download/LICENSE" "$payload/libexec/harklight-agent-LICENSE"
install -m 0644 "$download/$name/THIRD_PARTY_NOTICES.txt" \
  "$payload/libexec/harklight-agent-THIRD_PARTY_NOTICES.txt"
printf '{"version":"%s","tag":"%s","asset":"%s","sha256":"%s"}\n' \
  "$version" "$tag" "$asset" "$actual" >"$payload/libexec/harklight-agent.json"
printf 'Harklight Agent %s sha256=%s\n' "$version" "$actual"
