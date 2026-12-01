#!/usr/bin/env bash
# Validate the exact tap revision before checking its public formula bytes.
set -euo pipefail
base=${1:?expected sealed tap base}
landed=${2:?expected landed tap commit}
[[ "$base" =~ ^[0-9a-f]{40}$ && "$landed" =~ ^[0-9a-f]{40}$ && "$base" != "$landed" ]]
repo=repos/clickety-clacks/homebrew-tap
comparison=$(gh api "$repo/compare/$base...$landed")
commit=$(gh api "$repo/commits/$landed")

jq -e --arg base "$base" --arg landed "$landed" --argjson commit "$commit" '
  def formula_only:
    (.files | length) == 1 and .files[0].filename == "Formula/tightbeam.rb"
    and (.files[0].previous_filename == null)
    and (.files[0].status == "added" or .files[0].status == "modified");
  .status == "ahead" and .behind_by == 0
  and .base_commit.sha == $base and .merge_base_commit.sha == $base
  and .ahead_by == .total_commits and .ahead_by == (.commits | length)
  and formula_only
  and $commit.sha == $landed and ($commit | formula_only)
  and .commits[-1].sha == $landed
  and [.commits[-1].parents[].sha] == [$commit.parents[].sha]
  and $commit.parents[0].sha == $base
  and ((.ahead_by == 1 and ($commit.parents | length) == 1)
    or (.ahead_by == 2 and ($commit.parents | length) == 2
      and .commits[0].sha == $commit.parents[1].sha
      and [.commits[0].parents[].sha] == [$base]))
' <<< "$comparison" >/dev/null

if [[ "$(jq -r '.parents | length' <<< "$commit")" == 2 ]]; then
  topic=$(jq -er '.parents[1].sha | select(test("^[0-9a-f]{40}$"))' <<< "$commit")
  [[ "$topic" != "$landed" && "$topic" != "$base" ]]
  gh api "$repo/commits/$topic" |
    jq -e --arg topic "$topic" --arg base "$base" '
      .sha == $topic and [.parents[].sha] == [$base]
      and (.files | length) == 1 and .files[0].filename == "Formula/tightbeam.rb"
      and .files[0].previous_filename == null
      and (.files[0].status == "added" or .files[0].status == "modified")
    ' >/dev/null
fi
