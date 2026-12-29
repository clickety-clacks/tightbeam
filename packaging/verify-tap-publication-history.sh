#!/usr/bin/env bash
# Validate the exact tap revision before checking its public formula bytes.
set -euo pipefail
base=${1:?expected sealed tap base}
landed=${2:?expected landed tap commit}
[[ "$base" =~ ^[0-9a-f]{40}$ && "$landed" =~ ^[0-9a-f]{40}$ && "$base" != "$landed" ]]
repo=repos/clickety-clacks/homebrew-tap
comparison=$(gh api "$repo/compare/$base...$landed")
commit=$(gh api "$repo/commits/$landed")

# Other products' formulas share the tap, so commits that never touch
# Formula/tightbeam.rb may land between the sealed base and our commit.
jq -e --arg base "$base" --arg landed "$landed" --argjson commit "$commit" '
  def formula_only:
    (.files | length) == 1 and .files[0].filename == "Formula/tightbeam.rb"
    and (.files[0].previous_filename == null)
    and (.files[0].status == "added" or .files[0].status == "modified");
  ($commit.parents | length) as $n
  | (if $n == 2 then $commit.parents[1].sha else null end) as $topic
  | [.commits[].sha | select(. != $landed and . != $topic)] as $others
  | def on_main($sha): $sha == $base or ($others | index($sha)) != null;
  .status == "ahead" and .behind_by == 0
  and .base_commit.sha == $base and .merge_base_commit.sha == $base
  and .ahead_by == .total_commits and .ahead_by == (.commits | length)
  and $commit.sha == $landed and ($commit | formula_only)
  and .commits[-1].sha == $landed
  and [.commits[-1].parents[].sha] == [$commit.parents[].sha]
  and on_main($commit.parents[0].sha)
  and (($n == 1 and .ahead_by == ($others | length) + 1)
    or ($n == 2 and .ahead_by == ($others | length) + 2
      and ([.commits[] | select(.sha == $topic) | [.parents[].sha]] as $tp
        | ($tp | length) == 1 and ($tp[0] | length) == 1 and on_main($tp[0][0]))))
' <<< "$comparison" >/dev/null

for other in $(jq -r --arg landed "$landed" --arg topic "$(jq -r '.parents[1].sha // ""' <<< "$commit")" '
  .commits[].sha | select(. != $landed and . != $topic)' <<< "$comparison"); do
  # Every page of the changed-file list; GitHub stops listing at 3000 files.
  gh api --paginate --slurp "$repo/commits/$other" |
    jq -e --arg other "$other" '
      length > 0 and all(.[]; .sha == $other)
      and ([.[].files[]] | length) < 3000
      and all(.[].files[]; .filename != "Formula/tightbeam.rb"
        and .previous_filename != "Formula/tightbeam.rb")
    ' >/dev/null
done

if [[ "$(jq -r '.parents | length' <<< "$commit")" == 2 ]]; then
  topic=$(jq -er '.parents[1].sha | select(test("^[0-9a-f]{40}$"))' <<< "$commit")
  [[ "$topic" != "$landed" && "$topic" != "$base" ]]
  gh api "$repo/commits/$topic" |
    jq -e --arg topic "$topic" --arg base "$base" '
      .sha == $topic and (.parents | length) == 1
      and (.files | length) == 1 and .files[0].filename == "Formula/tightbeam.rb"
      and .files[0].previous_filename == null
      and (.files[0].status == "added" or .files[0].status == "modified")
    ' >/dev/null
fi
