#!/usr/bin/env bash
# Check the bounded window named by the separately recorded phase approval.
set -euo pipefail
[[ "${PUBLICATION_AUTHORITY_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "release: missing exact phase approval digest" >&2
  exit 1
}
[[ "${PUBLICATION_WINDOW:-}" =~ ^([1-9][0-9]{9}):([1-9][0-9]{9})$ ]] || {
  echo "release: phase window must be two UTC epoch seconds separated by a colon" >&2
  exit 1
}
starts=${BASH_REMATCH[1]}
expires=${BASH_REMATCH[2]}
now=$(date -u +%s)
if ! (( starts < expires && starts <= now && now < expires )); then
  echo "release: outside the approved phase window" >&2
  exit 1
fi
