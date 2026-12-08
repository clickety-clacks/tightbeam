#!/usr/bin/env bash
# Fetches one input of a compatibility cell and checks it against its SHA256SUMS.
#
# Usage: fetch-input.sh <tightbeam|harklight-agent|harklight-server> <dir> [release tag]
# With a release tag (or "latest"), downloads the Linux x86_64 asset and SHA256SUMS of that public
# release into <dir>. Without one, <dir> already holds a downloaded workflow artifact with the asset
# and its SHA256SUMS. Prints key=value lines: file, version, tag and, for the Agent, binary.
set -euo pipefail

product=${1:?product}
dir=${2:?directory}
release=${3:-}

case "$product" in
  tightbeam) repository=clickety-clacks/tightbeam; pattern='tightbeam-*-linux-x86_64*.tgz' ;;
  harklight-agent) repository=clickety-clacks/harklight-agent; pattern='harklight-agent-*-x86_64-unknown-linux-gnu.tar.gz' ;;
  harklight-server) repository=clickety-clacks/harklight-server; pattern='harklight-server-*-linux-x86_64.tar.gz' ;;
  *) echo "unknown product: $product" >&2; exit 64 ;;
esac

mkdir -p "$dir"
tag=
if [[ -n "$release" ]]; then
  if [[ "$release" == latest ]]; then
    tag=$(gh release view --repo "$repository" --json tagName --jq .tagName)
  else
    tag=$release
  fi
  gh release download "$tag" --repo "$repository" --pattern "$pattern" --pattern SHA256SUMS --dir "$dir" --clobber
fi

mapfile -t found < <(find "$dir" -type f -name "$pattern" | sort)
if [[ ${#found[@]} -ne 1 ]]; then
  echo "$product: expected one $pattern in the input, found ${#found[@]}" >&2
  exit 1
fi
file=${found[0]}
sums="$dir/SHA256SUMS"
relative=${file#"$dir"/}
line=$(awk -v name="$relative" '{ entry = $2; sub(/^\*/, "", entry); sub(/^\.\//, "", entry) } entry == name { print; exit }' "$sums")
if [[ -z "$line" ]]; then
  echo "$product: $relative is not listed in its SHA256SUMS" >&2
  exit 1
fi
(cd "$dir" && printf '%s\n' "$line" | sha256sum --check --strict) >&2

name=$(basename "$file")
echo "file=$file"
echo "tag=$tag"
case "$product" in
  tightbeam)
    # The candidate's own package is tightbeam-<v>-linux-x86_64.tgz; a release asset adds -<build>.
    version=$(sed -E 's/^tightbeam-([0-9]+\.[0-9]+\.[0-9]+)-linux-x86_64(-.*)?\.tgz$/\1/' <<<"$name")
    ;;
  harklight-server)
    version=$(sed -E 's/^harklight-server-([0-9]+\.[0-9]+\.[0-9]+)-linux-x86_64\.tar\.gz$/\1/' <<<"$name")
    ;;
  harklight-agent)
    mkdir -p "$dir/unpacked"
    tar -xzf "$file" -C "$dir/unpacked"
    binary=$(find "$dir/unpacked" -type f -name harklight-agent | head -n 1)
    test -x "$binary"
    version=$("$binary" --version | awk '{print $2}')
    echo "binary=$binary"
    ;;
esac
echo "version=$version"
