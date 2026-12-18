#!/usr/bin/env bash
# Download published releases and verify each against its SHA256SUMS.
#   fetch.sh --tightbeam <latest|tag> DIR
#   fetch.sh --agent     <latest|X.Y.Z> DIR
#   fetch.sh --server    <latest|X.Y.Z> DIR
#   fetch.sh --legacy    DIR      (old releases used to create protocol-0.1 messages)
set -euo pipefail
org=https://github.com/clickety-clacks
latest() { basename "$(curl -fsSL -o /dev/null -w '%{url_effective}' "$org/$1/releases/latest")" | sed 's/%2B/+/g'; }
get() { # repo tag dir file-pattern-name
  local repo=$1 tag=${2//+/%2B} dir=$3 file=$4
  curl -fsSL -o "$dir/SHA256SUMS" "$org/$repo/releases/download/$tag/SHA256SUMS"
  if [[ $file == tightbeam ]]; then file=$(awk '/linux-x86_64.*\.tgz$/ {print $2}' "$dir/SHA256SUMS" | tr -d '*'); fi
  curl -fsSL -o "$dir/$file" "$org/$repo/releases/download/$tag/$file"
  (cd "$dir" && grep -E "[ *]$file\$" SHA256SUMS | sha256sum -c -)
  rm "$dir/SHA256SUMS"
}
what=$1; shift
case "$what" in
  --legacy)
    dir=$1; mkdir -p "$dir"
    get harklight-server v0.1.49 "$dir" harklight-server-0.1.49-linux-x86_64.tar.gz
    get harklight-server v0.2.16 "$dir" harklight-server-0.2.16-linux-x86_64.tar.gz
    get harklight-agent v0.1.16 "$dir" harklight-agent-0.1.16-x86_64-unknown-linux-gnu.tar.gz ;;
  --tightbeam)
    tag=$1 dir=$2; mkdir -p "$dir"; [[ $tag == latest ]] && tag=$(latest tightbeam)
    get tightbeam "$tag" "$dir" tightbeam ;;
  --agent)
    v=$1 dir=$2; mkdir -p "$dir"; [[ $v == latest ]] && v=$(latest harklight-agent); v=${v#v}
    get harklight-agent "v$v" "$dir" "harklight-agent-$v-x86_64-unknown-linux-gnu.tar.gz" ;;
  --server)
    v=$1 dir=$2; mkdir -p "$dir"; [[ $v == latest ]] && v=$(latest harklight-server); v=${v#v}
    get harklight-server "v$v" "$dir" "harklight-server-$v-linux-x86_64.tar.gz" ;;
  *) sed -n '2,7p' "$0" >&2; exit 2 ;;
esac
