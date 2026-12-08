#!/bin/sh
# Download the pinned Harklight Agent release, verify its checksum and place it
# in the payload's libexec/, which is on no PATH. A person's own
# harklight-agent is neither read nor changed.
set -eu

payload=$1
os=$2
arch=$3
. "$(dirname "$0")/harklight-agent.pin"

case "$os-$arch" in
  linux-x86_64)
    target=x86_64-unknown-linux-gnu
    expected=$HARKLIGHT_AGENT_SHA256_LINUX_X86_64 ;;
  darwin-aarch64)
    target=aarch64-apple-darwin
    expected=$HARKLIGHT_AGENT_SHA256_DARWIN_AARCH64 ;;
  *) echo "harklight agent: unsupported platform $os-$arch" >&2; exit 1 ;;
esac

name="harklight-agent-$HARKLIGHT_AGENT_VERSION-$target"
download=$(mktemp -d)
trap 'rm -rf "$download"' EXIT HUP INT TERM
curl --fail --silent --show-error --location --retry 3 \
  --output "$download/$name.tar.gz" \
  "https://github.com/clickety-clacks/harklight-agent/releases/download/v$HARKLIGHT_AGENT_VERSION/$name.tar.gz"
actual=$(shasum -a 256 "$download/$name.tar.gz" | cut -d ' ' -f 1)
if [ "$actual" != "$expected" ]; then
  echo "harklight agent: SHA-256 mismatch for $name.tar.gz: expected $expected, got $actual" >&2
  exit 1
fi

install -d -m 0755 "$payload/libexec"
tar -xzf "$download/$name.tar.gz" -C "$download" \
  "$name/harklight-agent" "$name/THIRD_PARTY_NOTICES.txt"
install -m 0755 "$download/$name/harklight-agent" "$payload/libexec/harklight-agent"
install -m 0644 "$download/$name/THIRD_PARTY_NOTICES.txt" \
  "$payload/libexec/harklight-agent-THIRD_PARTY_NOTICES.txt"
printf 'Harklight Agent %s sha256=%s\n' "$HARKLIGHT_AGENT_VERSION" "$expected"
