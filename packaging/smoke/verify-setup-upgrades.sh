#!/usr/bin/env bash
# Upgrades a real installation of the published release to a staged candidate
# with one command, as its user would. Run by the candidate's installer jobs.
source "$(dirname "${BASH_SOURCE[0]}")/verify-setup-entrypoints.sh"
# The first setup in each journey is the published release's.
published_setup_links=1

fail() {
  echo "$*" >&2
  return 1
}

release_tag() { jq -er .tag "$1/release-provenance.json"; }

selected_build() {
  if [ "$setup_mode" = full ]; then echo /opt/tightbeam/current/tightbeam
  else echo "$HOME/.local/share/tightbeam/current"; fi
}

# Records Main's conversation, for assert_running to compare.
remember_messages() {
  main_messages | jq '[.items[] | {id, role, content, replyToClientMessageId}]' >"$scratch/messages.json"
  jq -e 'length >= 2' "$scratch/messages.json" >/dev/null
}

system_unit=/etc/systemd/system/tightbeam.service

# The published release's setup may not pass on TIGHTBEAM_UPDATE_FEED_URL, and an
# upgrade keeps its service file. Adds the setting there, so the upgraded gateway
# never asks the real release feed. The upgrade's restart reads it.
keep_off_release_feed() {
  local file privileged= manager=(systemctl --user)
  if [ "$(uname -s)" = Darwin ]; then file="$HOME/Library/LaunchAgents/com.tightbeam.gateway.plist"
  else file="$HOME/.config/systemd/user/tightbeam.service"; fi
  if [ "$setup_mode" = full ]; then
    privileged=sudo manager=(sudo systemctl)
    if [ "$(uname -s)" = Darwin ]; then file=/Library/LaunchDaemons/com.tightbeam.gateway.plist
    else file=$system_unit; fi
  fi
  if ! grep -q TIGHTBEAM_UPDATE_FEED_URL "$file"; then
    $privileged env FEED="$TIGHTBEAM_UPDATE_FEED_URL" perl -pi -e '
      s{^(?=<key>TIGHTBEAM_BASE_DIR</key>)}{<key>TIGHTBEAM_UPDATE_FEED_URL</key><string>$ENV{FEED}</string>\n};
      s{^(?=Environment="TIGHTBEAM_BASE_DIR=)}{Environment="TIGHTBEAM_UPDATE_FEED_URL=$ENV{FEED}"\n}' "$file"
    if [ "$(uname -s)" = Linux ]; then "${manager[@]}" daemon-reload; fi
  fi
  grep -Fq "$TIGHTBEAM_UPDATE_FEED_URL" "$file" || fail 'The gateway service does not set the release feed.'
}

# Adds an administrator's own setting to the Linux system service.
add_drop_in() {
  sudo mkdir -p "$system_unit.d"
  printf '[Service]\nEnvironment=UPGRADE_SMOKE_SETTING=kept\n' | sudo tee "$system_unit.d/50-test.conf" >/dev/null
  sudo systemctl daemon-reload
  cp "$system_unit" "$scratch/unit"
  cp "$system_unit.d/50-test.conf" "$scratch/drop-in"
}

# Both files are as they were, and the running gateway has the setting.
assert_drop_in_kept() {
  local pid
  cmp "$scratch/unit" "$system_unit" && cmp "$scratch/drop-in" "$system_unit.d/50-test.conf" || return 1
  pid=$(systemctl show tightbeam.service --property=MainPID --value)
  sudo cat "/proc/$pid/environ" | tr '\0' '\n' | grep -Fx UPGRADE_SMOKE_SETTING=kept ||
    fail 'The running gateway does not have the drop-in setting.'
}

# The staged release in DIR runs, with every message from before, the same
# sign-in, and Main still answering through Chat.
assert_running() {
  local dir=$1 base=${TIGHTBEAM_BASE_DIR:-$HOME/.tightbeam} tag commit
  tag=$(release_tag "$dir")
  commit=$(jq -er .commit "$dir/release-provenance.json")
  jq -e --arg tag "$tag" '.tag == $tag and (has("upgrade") | not)' "$base/setup.json" >/dev/null ||
    fail "The receipt does not say $tag runs." || return 1
  jq -e --arg tag "$tag" '.tag == $tag' "$(selected_build)/setup-build.json" >/dev/null ||
    fail "$tag is not the selected build." || return 1
  curl -fsS http://127.0.0.1:11373/version |
    jq -e --arg commit "$commit" '.sha as $sha | ($sha | length) >= 7 and ($commit | startswith($sha))' >/dev/null ||
    fail "The gateway does not answer as $tag." || return 1
  main_messages | jq -e --slurpfile before "$scratch/messages.json" \
    '$before[0] - [.items[] | {id, role, content, replyToClientMessageId}] == []' >/dev/null ||
    fail "$tag lost or changed messages." || return 1
  if [ -e "$scratch/drop-in" ]; then assert_drop_in_kept || return 1; fi
  say_in_chat "Hello from $tag" 'setup fixture reply' || return 1
  remember_messages
  echo "$tag runs, with its data, and Main answers in Chat."
}

# Waits for an upgrade that runs in the background to report the staged release
# in DIR. It still updates Chat after that; a second upgrade waits for it and
# finds nothing to do.
wait_for_release() {
  local tag base=${TIGHTBEAM_BASE_DIR:-$HOME/.tightbeam}
  tag=$(release_tag "$1")
  for _ in $(seq 180); do
    if grep -Fqx "Tightbeam ${tag#v} is running." "$base/upgrade.log" 2>/dev/null; then
      "$HOME/.local/bin/tightbeam" upgrade --if-installed
      return
    fi
    sleep 1
  done
  fail "$tag was not installed in the background."
}

assert_tags() {
  local what=$1 expected=$2
  shift 2
  if [ "$(printf '%s\n' "$@" | sort)" != "$(printf '%s\n' $expected | sort)" ]; then
    fail "$what holds $*, not $expected."
  fi
}

# Runs the npx command for the staged release in DIR, with nobody to answer a question.
npx_staged() {
  local dir=$1
  shift
  STAGED_RELEASE_TAG=$(release_tag "$dir") STAGED_RELEASE_DIR=$dir TIGHTBEAM_SETUP_RELEASE_DIR=$dir \
    NODE_OPTIONS="--import=$scratch/staged-downloads.mjs" \
    npx --yes --package "$dir/npx.tgz" tightbeam "$@" </dev/null
}

verify_npx_upgrade() {
  setup_mode=$1
  local base=${TIGHTBEAM_BASE_DIR:-$HOME/.tightbeam} log="$scratch/npx-$1-upgrade.log" installs upgrade status=0
  installs="$HOME/.local/share/tightbeam-install"
  verify_real_setup "$scratch" published-npx npx --yes tightbeam@latest
  keep_off_release_feed
  remember_messages
  if [ "$setup_mode" = full ] && [ "$(uname -s)" = Linux ]; then add_drop_in; fi

  npx_staged "$candidate" 2>&1 | tee "$log"
  if grep -Eq 'Choose quick or full|Install yes or no' "$log"; then fail 'The upgrade asked a question.'; fi
  assert_running "$candidate"

  npx_staged "$broken" >"$log" 2>&1 || status=$?
  cat "$log"
  test "$status" -ne 0
  grep -F 'is running again with its data' "$log"
  assert_running "$candidate"

  if [ "$setup_mode" = quick ]; then
    # Main runs the command itself. That upgrade stops the gateway Main runs in.
    { declare -p scratch PATH; declare -f release_tag npx_staged; printf 'npx_staged %q\n' "$newer"; } >"$scratch/agent-upgrade.sh"
    say_in_chat "Please run this command: $scratch/agent-upgrade.sh" 'setup fixture reply'
    wait_for_release "$newer"
  else
    # Killed once it has switched builds, as a power cut would; the same command finishes it.
    set -m
    npx_staged "$newer" >"$log" 2>&1 &
    upgrade=$!
    set +m
    until grep -Fq 'Starting the new version.' "$log"; do
      kill -0 "$upgrade"
      sleep 0.1
    done
    kill -KILL -- "-$upgrade"
    wait "$upgrade" || true
    cat "$log"
    npx_staged "$newer"
  fi
  assert_running "$newer"

  # This release and the one before it stay; the published one and the broken one are gone.
  local kept="$(release_tag "$candidate") $(release_tag "$newer")"
  assert_tags "$installs" "$kept" $(jq -r .tag "$installs"/*/setup-build.json)
  if [ "$setup_mode" = quick ]; then
    assert_tags 'The builds directory' "$kept" $(jq -r .tag "$HOME"/.local/share/tightbeam/builds/*/setup-build.json)
  fi
  assert_tags 'The backup directory' "$(release_tag "$candidate")" $(ls "$base/upgrade-backups")
  rm -f "$scratch/drop-in"
  remove_real_setup
  echo "npx upgraded a $setup_mode installation of the published release in place."
}

# Publishes the staged release in DIR to this machine's copy of the tap.
publish_to_tap() {
  local dir=$1 tap formula
  tap=$(brew --repo clickety-clacks/tap)
  formula=$(find "$tap" -name tightbeam.rb -not -path '*/.git/*')
  staged_formula "$dir" "$dir/channels/tightbeam.rb" >"$formula"
  git -C "$tap" -c user.name=CI -c user.email=ci@example.invalid commit -qam "$(release_tag "$dir")"
}

# No service, link or Chat setting may name a directory Homebrew deletes.
assert_no_cellar_paths() {
  local found
  found=$({
    find "$HOME/Library/LaunchAgents" "$HOME/.config/systemd/user" "$HOME/.config/tightbeam-chat" -type f -path '*tightbeam*' \
      -exec grep -H /Cellar/ {} + 2>/dev/null || true
    for link in "$HOME/.local/bin/node" "$HOME/.local/bin/tightbeam" "$HOME/.local/share/tightbeam/current"; do
      readlink "$link" | grep /Cellar/ || true
    done
  })
  test -z "$found" || fail "Versioned Homebrew paths: $found"
}

verify_brew_upgrade() {
  setup_mode=quick
  local base=${TIGHTBEAM_BASE_DIR:-$HOME/.tightbeam} log="$scratch/brew-upgrade.log" watcher command
  if [ "$(uname -s)" = Linux ]; then watcher="$HOME/.config/systemd/user/tightbeam-upgrade.path"
  else watcher="$HOME/Library/LaunchAgents/com.tightbeam.upgrade.plist"; fi
  brew install clickety-clacks/tap/tightbeam
  PATH="$(brew --prefix node)/bin:$PATH" verify_real_setup "$scratch" published-brew "$(brew --prefix)/bin/tightbeam" setup
  keep_off_release_feed
  remember_messages

  publish_to_tap "$candidate"
  # A published release that already registers the watcher needs no command.
  if [ -e "$watcher" ]; then
    brew upgrade tightbeam
    wait_for_release "$candidate"
  else
    brew upgrade tightbeam 2>&1 | tee "$log"
    command=$(sed -n 's/^To upgrade your running Tightbeam, run: //p' "$log" | head -1)
    test -n "$command"
    $command </dev/null
  fi
  assert_running "$candidate"
  assert_no_cellar_paths

  publish_to_tap "$broken"
  brew upgrade tightbeam
  for _ in $(seq 180); do
    if grep -Fq 'is running again with its data' "$base/upgrade.log"; then break; fi
    sleep 1
  done
  cat "$base/upgrade.log"
  grep -F 'is running again with its data' "$base/upgrade.log"
  assert_running "$candidate"

  publish_to_tap "$newer"
  brew upgrade tightbeam
  wait_for_release "$newer"
  assert_running "$newer"
  assert_no_cellar_paths
  remove_real_setup
  echo 'brew upgrade upgraded an installation of the published release in place.'
}

# Runs the journeys named after PLATFORM (npx-quick, npx-full, brew), or all of
# them. Each starts from a fresh installation, so they can run on separate runners.
verify_staged_setup_upgrades() (
  set -euo pipefail
  local stage=$1 platform=$2 scratch candidate broken newer dir journey
  shift 2
  if [ $# -eq 0 ]; then set -- npx-quick npx-full brew; fi
  scratch=$(mktemp -d)
  trap 'if [ $? -ne 0 ]; then cat "${TIGHTBEAM_BASE_DIR:-$HOME/.tightbeam}/upgrade.log" >&2 || true; fi
    end_setup_smoke; rm -rf "$scratch"' EXIT
  candidate="$scratch/candidate" broken="$scratch/broken" newer="$scratch/newer"
  cp -R "$stage" "$candidate"
  node "$smoke_dir/make-newer-package.mjs" "$candidate" "$broken" "$platform" 1 broken
  node "$smoke_dir/make-newer-package.mjs" "$candidate" "$newer" "$platform" 2
  for dir in "$candidate" "$broken" "$newer"; do
    node packaging/prepare-install-channels.mjs "$(release_tag "$dir")" "$dir/SHA256SUMS" "$dir/channels" "$platform"
    mv "$dir/$(npm pack "$dir/channels/npm" --pack-destination "$dir" --silent)" "$dir/npx.tgz"
  done
  prepare_setup_smoke "$scratch"
  write_staged_downloads "$scratch"
  for journey in "$@"; do
    case $journey in
      npx-*) verify_npx_upgrade "${journey#npx-}" ;;
      brew) verify_brew_upgrade ;;
    esac
  done
)
