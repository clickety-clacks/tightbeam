#!/usr/bin/env bash
# Exercise the renderer and its one-off maintenance unit on a disposable systemd host.
set -euo pipefail
test "${RUNNER_ENVIRONMENT:-}" = github-hosted
test "$(uname -sm)" = 'Linux x86_64'

root=/opt/tightbeam
test ! -e "$root"
scratch=$(mktemp -d)
src=$PWD
cd "$scratch"
repo=clickety-clacks/tightbeam
old_tag=v0.1.9+2908
new_tag=v0.1.11+3390
old_archive=tightbeam-0.1.9-linux-x86_64-8433d22.tgz
new_archive=tightbeam-0.1.11-linux-x86_64-306f423.tgz
old_sha=e1af45213d14cbf37a256e72c8fa371027375ce7fb82dd70b5987564c521ee39
new_sha=9361f8b65b8f213941845da2481dc6aa3ca8ca9ad57afdc08cfbd47d4d07d7bd

fetch_release() {
  local tag=$1 archive=$2 digest=$3
  gh release download "$tag" -R "$repo" -D "$tag" -p "$archive" -p SHA256SUMS -p release-provenance.json
  (cd "$tag" && echo "$digest  $archive" | sha256sum -c - && sha256sum -c SHA256SUMS --ignore-missing)
}
fetch_release "$old_tag" "$old_archive" "$old_sha"
fetch_release "$new_tag" "$new_archive" "$new_sha"

# Bootstrap the real predecessor as a system service with a small synthetic store.
tar -xzf "$old_tag/$old_archive" tightbeam/bin/tightbeam-select
node=$(command -v node)
sudo "$node" tightbeam/bin/tightbeam-select stage --root "$root" --package "$old_tag/$old_archive" \
  --checksums "$old_tag/SHA256SUMS" --provenance "$old_tag/release-provenance.json"
sudo "$node" tightbeam/bin/tightbeam-select select --root "$root" --build "sha256-$old_sha"

base=/var/lib/tightbeam
account=$(id -un)
group=$(id -gn)
sudo install -d -o "$account" -g "$group" "$base"
sudo install -d /var/log/tightbeam /var/backups/tightbeam
mkdir -p "$base"/{identity,homes,adapters,state/users/fixture} "$scratch/tools"
echo 'Installer fixture' > "$base/state/users/fixture/user.md"
install -m 0755 "$src/packaging/smoke/fixture-claude.js" "$scratch/tools/claude"
sudo tee /etc/systemd/system/tightbeam.service >/dev/null <<UNIT
[Unit]
StartLimitIntervalSec=10s
StartLimitBurst=5
[Service]
User=$account
Group=$group
WorkingDirectory=$base
Environment=PATH=$scratch/tools:$(dirname "$node"):/usr/local/bin:/usr/bin:/bin
Environment=TIGHTBEAM_BASE_DIR=$base
Environment=TB_PACKAGED_SMOKE_ROOT=$scratch
Environment=TIGHTBEAM_DEFAULT_HARNESS=claude
Environment=TIGHTBEAM_LOCAL_HOST_NAME=install-fixture
ExecStart=$root/current/tightbeam/bin/tightbeam-gateway start
KillMode=control-group
Restart=on-failure
RestartSec=5s
TimeoutStopSec=120s
TimeoutStartSec=90s
UNIT
sudo systemctl daemon-reload
sudo systemctl start tightbeam.service
curl -fsS --retry 30 --retry-connrefused --retry-delay 1 http://127.0.0.1:11373/version |
  jq -e '.version == "0.1.9" and (.build|tostring) == "2908" and (.sha|startswith("8433d22"))'
test "$(sqlite3 -readonly "$base/state.db" 'SELECT shape FROM schema_stamp')" = decision-request-row-schema-v2-019

sha() { sha256sum "$1" | cut -d' ' -f1; }
jq --arg old "$old_sha" --arg new "$new_sha" --arg archive "$new_archive" \
   --arg source "$(jq -er .commit "$new_tag/release-provenance.json")" \
   --arg sums "$(sha "$new_tag/SHA256SUMS")" --arg provenance "$(sha "$new_tag/release-provenance.json")" \
   --arg account "$account" --arg group "$group" --arg node "$node" '
  .purpose = "release-install" |
  .predecessor = {version:"0.1.9", build:2908, source_prefix:"8433d22", build_id:("sha256-"+$old),
                  schema:"decision-request-row-schema-v2-019"} |
  .release = {version:"0.1.11", build:3390, tag:"v0.1.11+3390", source_commit:$source,
              package:$archive, package_sha256:$new, build_id:("sha256-"+$new),
              checksums_sha256:$sums, provenance_sha256:$provenance,
              schema:"launch-preparation-boot-v1-0110", schema_effect:"Migrate the fixture database.",
              startup_effects:"Restart the disposable gateway."} |
  .service.user=$account | .service.group=$group | .paths.node=$node
' "$src/packaging/release-install/example-release.json" > release.json

python3 "$src/packaging/release-install/render_release.py" release.json "$new_tag" bundle
# The shipped installer attaches a terminal to the transient maintenance service.
sudo script -qefc "$scratch/bundle/install.sh" /dev/null </dev/null
log=$(jq -er .paths.log release.json)
sudo grep -F 'RESULT: SUCCESS' "$log"
test "$(readlink -f "$root/current")" = "$root/builds/sha256-$new_sha"
curl -fsS http://127.0.0.1:11373/version |
  jq -e '.version == "0.1.11" and (.build|tostring) == "3390" and (.sha|startswith("306f423"))'
backup=$(jq -er .paths.backup release.json)
(cd "$backup" && sha256sum -c SHA256SUMS)
echo "Rendered release-install passed on $(uname -sm) from $old_tag ($old_sha) to $new_tag ($new_sha)."
