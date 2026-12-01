#!/usr/bin/env bash
# A confirmed 404 for this repository means the latest pointer is absent.
set -euo pipefail
repository=clickety-clacks/tightbeam
[[ -n "${GH_TOKEN:-}" ]] || {
  echo "release: authenticated GitHub readback is required" >&2
  exit 1
}

result=0
response=$(gh api --include "repos/$repository/releases/latest") || result=$?
IFS= read -r status_line <<< "$response"
[[ "$status_line" =~ ^HTTP/[0-9.]+[[:space:]]([0-9]{3})([[:space:]]|$) ]] || {
  echo "release: unable to read GitHub latest HTTP status" >&2
  exit 1
}
status=${BASH_REMATCH[1]}
case "$status" in
  200)
    [[ "$result" == 0 ]]
    printf '%s\n' "$response" | sed '1,/^\r\{0,1\}$/d' |
      jq -er 'select(.draft == false and .prerelease == false)
              | .tag_name | select(type == "string" and length > 0)'
    ;;
  404)
    [[ "$result" != 0 ]]
    [[ "$(gh api "repos/$repository" --jq .full_name)" == "$repository" ]]
    printf '\n'
    ;;
  *)
    echo "release: GitHub latest lookup failed (HTTP $status)" >&2
    exit 1
    ;;
esac
