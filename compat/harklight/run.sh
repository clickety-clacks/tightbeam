#!/usr/bin/env bash
# Tightbeam x harklight-agent compatibility check. See README.md.
set -euo pipefail
here="$(cd -- "$(dirname -- "$0")" && pwd)"
args=() version="" tarball="" out=""
while (($#)); do
  case "$1" in
    --server-version) version="$2"; shift 2 ;;
    --server-tarball) tarball="$2"; shift 2 ;;
    --out) out="$2"; args+=("$1" "$2"); shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
if [[ -z "$tarball" ]]; then
  [[ -n "$version" ]] || { echo "give --server-tarball or --server-version" >&2; exit 2; }
  dl="$(mktemp -d)"
  "$here/fetch.sh" --server "$version" "$dl"
  tarball="$(echo "$dl"/harklight-server-*.tar.gz)"
fi
exec python3 -I "$here/harness.py" --server-tarball "$tarball" "${args[@]}"
