#!/usr/bin/env bash
# Run only from the reviewed release workflow with its bound npm tarball.
set -euo pipefail

phase=${1:?usage: publish-npm-install-channel.sh stage|verify|promote NPM_TARBALL VERSION PREVIOUS_LATEST [GITHUB_STATE]}
tarball=${2:?expected npm tarball}
version=${3:?expected npm version}
previous_latest=${4?expected previous latest, or empty for no latest}
case "$phase" in stage|verify|promote) ;; *) exit 64 ;; esac
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+-build\.[0-9]+$ ]]
[[ "$phase" == verify || -n "${NODE_AUTH_TOKEN:-}" ]] || {
  echo "release: set NPM_TOKEN in GitHub Actions before npm publication" >&2
  exit 1
}
helpers=$(dirname -- "${BASH_SOURCE[0]}")
registry=https://registry.npmjs.org
tag="candidate-$version"
dist_url="$registry/tightbeam/-/tightbeam-$version.tgz"
tarball="$(realpath -- "$tarball")"
integrity="sha512-$(openssl dgst -sha512 -binary "$tarball" | openssl base64 -A)"
scratch=$(mktemp -d)
trap 'rm -r -- "$scratch"' EXIT

read_tags() {
  local status
  status=$(curl -sS --retry 4 -o "$scratch/packument.json" -w '%{http_code}' "$registry/tightbeam")
  case "$status" in
    200) jq -ec '.["dist-tags"] | select(type == "object")' "$scratch/packument.json" ;;
    404) echo '{}' ;;
    *) echo "release: npm package lookup failed (HTTP $status)" >&2; return 1 ;;
  esac
}

verify_version() {
  curl -fsS --retry 5 --retry-all-errors "$registry/tightbeam/$version" |
    jq -e --arg version "$version" --arg integrity "$integrity" --arg tarball "$dist_url" '
      .name == "tightbeam" and .version == $version
      and .dist.integrity == $integrity and .dist.tarball == $tarball
    ' >/dev/null
  curl -fsS --retry 5 --retry-all-errors "$dist_url" | cmp "$tarball" -
}

tags=$(read_tags)
latest=$(jq -r '.latest // ""' <<< "$tags")
staged=$(jq -r --arg tag "$tag" '.[$tag] // ""' <<< "$tags")
[[ -z "$staged" || "$staged" == "$version" ]] || {
  echo "release: npm candidate tag already names another version" >&2
  exit 1
}

if [[ "$phase" == stage ]]; then
  [[ "$latest" == "$previous_latest" && "$latest" != "$version" ]] || {
    echo "release: npm latest changed before staging" >&2
    exit 1
  }
  status=$(curl -sS --retry 4 -o /dev/null -w '%{http_code}' "$registry/tightbeam/$version")
  case "$status" in
    404)
      bash "$helpers/check-publication-window.sh"
      npm publish "$tarball" --registry "$registry" --access public --tag "$tag" >&2
      ;;
    200) ;;
    *) echo "release: npm version lookup failed (HTTP $status)" >&2; exit 1 ;;
  esac
  verify_version
  tags=$(read_tags)
  jq -e --arg latest "$previous_latest" --arg tag "$tag" --arg version "$version" '
    (.latest // "") == $latest and .[$tag] == $version
  ' <<< "$tags" >/dev/null
else
  [[ "$staged" == "$version" && ( "$latest" == "$previous_latest" || "$latest" == "$version" ) ]] || {
    echo "release: npm promotion requires the bound candidate tag and latest baseline" >&2
    exit 1
  }
  verify_version
  if [[ "$phase" == verify ]]; then
    case "${5:?verified GitHub state is prerelease or latest}" in
      prerelease) [[ "$latest" == "$previous_latest" && "$latest" != "$version" ]] ;;
      first-publication-5741)
        [[ "$version" == 0.1.17-build.5741 && -z "$previous_latest" ]]
        tags=$(read_tags)
        jq -e --arg version "$version" --arg tag "$tag" '
          . == {latest: $version, ($tag): $version}
        ' <<< "$tags" >/dev/null
        ;;
      latest) ;;
      *) exit 64 ;;
    esac
  else
    if [[ "$latest" != "$version" ]]; then
      bash "$helpers/check-publication-window.sh"
      npm dist-tag add "tightbeam@$version" latest --registry "$registry" >&2
    fi
    tags=$(read_tags)
    jq -e --arg tag "$tag" --arg version "$version" '.latest == $version and .[$tag] == $version' \
      <<< "$tags" >/dev/null
  fi
fi

jq -n --arg phase "$phase" --arg version "$version" --arg integrity "$integrity" \
  --arg tag "$tag" --arg previous "$previous_latest" --argjson tags "$tags" '
    {phase: $phase, version: $version, integrity: $integrity,
     candidate_tag: $tag, previous_latest: $previous, dist_tags: $tags}
  '
