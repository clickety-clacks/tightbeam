#!/usr/bin/env bash
# Append one line to a GitHub release's notes, once.
# usage: append-release-note.sh <tag> <line>
set -euo pipefail

tag=${1:?usage: append-release-note.sh <tag> <line>}
line=${2:?usage: append-release-note.sh <tag> <line>}
repository=${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}

body=$(gh release view "$tag" --repo "$repository" --json body --jq .body)
if grep -qxF -- "$line" <<< "$body"; then
  echo "release notes for $tag already carry: $line"
  exit 0
fi
notes=$(mktemp)
trap 'rm -f "$notes"' EXIT
if [[ -n "$body" ]]; then
  printf '%s\n\n%s\n' "$body" "$line" > "$notes"
else
  printf '%s\n' "$line" > "$notes"
fi
gh release edit "$tag" --repo "$repository" --notes-file "$notes" > /dev/null
gh release view "$tag" --repo "$repository" --json body --jq .body | grep -qxF -- "$line"
echo "added to the $tag release notes: $line"
