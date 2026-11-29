#!/usr/bin/env bash
# Keep the sealed release assets immutable across staging and promotion.
set -euo pipefail

phase=${1:?usage: publish-release-assets.sh stage|verify|promote SEALED_PAYLOAD}
payload=${2:?sealed release payload}
case "$phase" in stage|verify|promote) ;; *) exit 64 ;; esac

release="$payload/release"
receipt="$payload/installer-stage.json"
tag=$(jq -er .tag "$receipt")
source_sha=$(jq -er .source_sha "$receipt")
previous=$(jq -er '.github_previous_latest | select(type == "string")' "$receipt")
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+$ && "$source_sha" =~ ^[0-9a-f]{40}$ ]]
[[ "$tag" != "$previous" ]]
repository=clickety-clacks/tightbeam
helpers=$(dirname -- "${BASH_SOURCE[0]}")
scratch=$(mktemp -d)
trap 'rm -r -- "$scratch"' EXIT
(cd "$payload" && sha256sum --strict --check payload.sha256 >&2)

latest_tag() {
  bash "$helpers/read-github-release-latest.sh"
}

check_release() {
  gh release view "$tag" --repo "$repository" \
    --json databaseId,isDraft,isPrerelease,tagName,targetCommitish,assets > "$scratch/release.json"
  jq -e --arg tag "$tag" '.tagName == $tag and .databaseId > 0' "$scratch/release.json" >/dev/null
  local ref
  ref=$(git ls-remote "https://github.com/$repository.git" "refs/tags/$tag")
  if jq -e '.isDraft' "$scratch/release.json" >/dev/null && [[ -z "$ref" ]]; then
    jq -e --arg source "$source_sha" '.targetCommitish == $source' "$scratch/release.json" >/dev/null
  else
    [[ "$ref" == "$source_sha"$'\t'"refs/tags/$tag" ]] || {
      echo "release: exact lightweight candidate tag does not match" >&2
      return 1
    }
  fi
  find "$release" -maxdepth 1 -type f -printf '%f\n' | LC_ALL=C sort > "$scratch/expected"
  jq -er '.assets[].name' "$scratch/release.json" | LC_ALL=C sort > "$scratch/actual"
  cmp "$scratch/expected" "$scratch/actual"
  mkdir "$scratch/assets"
  gh release download "$tag" --repo "$repository" --dir "$scratch/assets"
  while IFS= read -r asset; do
    cmp "$release/$asset" "$scratch/assets/$asset"
  done < "$scratch/expected"
  rm -r -- "$scratch/assets"
}

check_visibility() {
  local latest
  latest=$(latest_tag)
  if jq -e '.isDraft' "$scratch/release.json" >/dev/null; then
    echo "release: cannot verify installers while the assets are still a draft" >&2
    return 1
  fi
  if jq -e '.isPrerelease' "$scratch/release.json" >/dev/null; then
    [[ "$latest" == "$previous" ]] || {
      echo "release: another GitHub release moved latest during installer verification" >&2
      return 1
    }
  else
    [[ "$latest" == "$tag" ]] || {
      echo "release: unexpected stable release state" >&2
      return 1
    }
  fi
}

if [[ "$phase" == stage ]]; then
  latest=$(latest_tag)
  [[ "$latest" == "$previous" ]]
  # Only an HTTP 404 permits creation; authentication or network errors hold.
  status=$(curl -sS --retry 4 --output /dev/null --write-out '%{http_code}' \
    "https://api.github.com/repos/$repository/releases/tags/${tag/+/%2B}")
  if [[ "$status" == 404 ]]; then
    # The public endpoint also hides drafts, so check authenticated releases.
    draft=$(gh api --paginate "repos/$repository/releases" \
      --jq ".[] | select(.tag_name == \"$tag\") | .id")
    if [[ -z "$draft" ]]; then
      if git ls-remote --exit-code "https://github.com/$repository.git" "refs/tags/$tag" >/dev/null; then
        echo "release: candidate tag exists without the bound release" >&2
        exit 1
      else
        [[ "$?" == 2 ]]
      fi
      args=(--repo "$repository" --target "$source_sha" --title "Tightbeam $tag"
            --draft --prerelease --latest=false --generate-notes)
      if [[ -n "${UPGRADE_NOTES:-}" ]]; then
        args+=(--notes "$UPGRADE_NOTES")
      fi
      bash "$helpers/check-publication-window.sh"
      gh release create "$tag" "$release"/* "${args[@]}" >&2
    fi
  elif [[ "$status" != 200 ]]; then
    echo "release: GitHub release lookup failed (HTTP $status)" >&2
    exit 1
  fi
  check_release
  jq -e '.isPrerelease' "$scratch/release.json" >/dev/null
  if jq -e '.isDraft' "$scratch/release.json" >/dev/null; then
    bash "$helpers/check-publication-window.sh"
    gh release edit "$tag" --repo "$repository" --draft=false --prerelease --latest=false >&2
    check_release
  fi
  jq -e '.isPrerelease and (.isDraft | not)' "$scratch/release.json" >/dev/null
elif [[ "$phase" == promote ]]; then
  check_release
  check_visibility
  if jq -e '.isPrerelease' "$scratch/release.json" >/dev/null; then
    bash "$helpers/check-publication-window.sh"
    gh release edit "$tag" --repo "$repository" --prerelease=false --latest >&2
    check_release
  fi
  jq -e '(.isDraft | not) and (.isPrerelease | not)' "$scratch/release.json" >/dev/null
else
  check_release
fi
check_visibility
latest=$(latest_tag)
jq --arg latest "$latest" '{id: .databaseId, tag: .tagName, prerelease: .isPrerelease, latest: $latest}' \
  "$scratch/release.json"
