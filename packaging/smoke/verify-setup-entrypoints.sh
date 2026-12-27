#!/usr/bin/env bash
# Shared by the hosted candidate, installer smoke and public readback.
smoke_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# The fake model, started once prepare_setup_smoke has passed its hosted-runner check.
setup_model=
# Set just before the first real setup; only then may exit remove an install.
setup_armed=
# Set by a smoke of an already published release, which may predate setup's
# Tuner links; packages built from this checkout always get the Tuner checks.
published_setup_links=
# Set by the candidate and published-release smokes, whose package is built
# from this checkout. The PR installer smoke runs a published release that may
# predate what this checks, so it leaves it unset.
check_sign_in_interrupt=
# The mode verify_real_setup installs.
setup_mode=quick

# Setup installs Pi as Main's harness against the local fake model. Real setup
# changes this account's home and user service manager, so it runs only on a
# disposable hosted runner.
prepare_setup_smoke() {
  local scratch=$1
  if [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
    echo 'Setup smoke runs real setup and needs a disposable GitHub-hosted runner.' >&2
    return 1
  fi
  export TIGHTBEAM_LOCAL_OPENAI_ENDPOINT=http://127.0.0.1:25502/v1
  export TIGHTBEAM_DEFAULT_HARNESS=pi
  export TIGHTBEAM_DEFAULT_MODEL=local/compat-fixture
  export TIGHTBEAM_DEFAULT_EFFORT=off
  # The installed gateway does not ask the real release feed about updates.
  export TIGHTBEAM_UPDATE_FEED_URL=http://127.0.0.1:9/
  npm install --silent --prefix "$scratch/harness" @earendil-works/pi-coding-agent
  export PATH="$scratch/harness/node_modules/.bin:$PATH"
  node "$smoke_dir/setup-model.mjs" &
  setup_model=$!

  if [ "$(uname -s)" = Linux ]; then
    sudo loginctl enable-linger "$(id -un)"
    sudo systemctl start "user@$(id -u).service"
    export XDG_RUNTIME_DIR="/run/user/$(id -u)"
    export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
    systemctl --user show-environment >/dev/null
  fi
}

# Runs real setup (quick unless setup_mode says full) through the given command,
# then checks what a new user gets: the services run, Main exists, the Chat link setup prints opens,
# and Main answers a first message sent the way Chat sends it.
verify_real_setup() {
  local scratch=$1 name=$2
  shift 2
  local base=${TIGHTBEAM_BASE_DIR:-$HOME/.tightbeam} log="$scratch/$name-$setup_mode.log"
  local gateway=http://127.0.0.1:11373 chat=http://127.0.0.1:4178 main token link session config
  test -n "$setup_model"
  setup_armed=1
  "$@" --mode "$setup_mode" --yes | tee "$log"
  grep -q '^READY:' "$log"
  test -x "$HOME/.local/bin/tightbeam"
  if [ "$(uname -s)" = Linux ]; then
    systemctl --user is-active tightbeam-chat.service
    if [ "$setup_mode" = full ]; then systemctl is-active tightbeam.service; else systemctl --user is-active tightbeam.service; fi
  else
    if [ "$setup_mode" = full ]; then sudo launchctl print system/com.tightbeam.gateway >/dev/null
    else launchctl print "gui/$(id -u)/com.tightbeam.gateway" >/dev/null; fi
    launchctl print "gui/$(id -u)/com.tightbeam.chat" >/dev/null
  fi

  main=$(jq -er .main "$base/setup.json")
  token=$(cat "$base/setup-device-token")
  curl -fsS -H "Authorization: Bearer $token" "$gateway/api/streams" |
    jq -e --arg main "$main" 'any(.streams[]; .kind == "main" and .sessionKey == $main)' >/dev/null

  if [ -n "$published_setup_links" ] && grep -q '^Open Main in Chat' "$log"; then
    # A release from before setup's Tuner links prints Main's Chat link.
    link=$(grep '^Open Main in Chat' "$log" | grep -o 'http://[^ ]*$')
    node -e 'const url = new URL(process.argv[1]);
      process.exit(url.searchParams.get("session") === process.argv[2] ? 0 : 1)' "$link" "$main"
  else
    # Setup run without a terminal still welcomes a new person: it prints the
    # Tour Guide's Tuner link instead of Main's.
    link=$(grep -E '^Open Tightbeam (Chat \(Tour Guide\)|to get started): ' "$log" | grep -o 'http://[^ ]*$')
    session=$(node -e 'const url = new URL(process.argv[1]);
      if (url.pathname !== "/tuner" || !url.searchParams.get("session")) process.exit(1);
      console.log(url.searchParams.get("session"))' "$link")
    curl -fsS -H "Authorization: Bearer $token" "$gateway/api/streams" |
      jq -e --arg session "$session" 'any(.streams[]; .sessionKey == $session)' >/dev/null
    grep -qx "Bookmark $chat/tuner to find your agents again." "$log"
  fi
  curl -fsS "$link" >"$scratch/$name-chat.html"
  grep -qi '<!doctype html' "$scratch/$name-chat.html"
  config=$(curl -fsS "$chat/chat-config.json")
  jq -e --arg main "$main" '.sessionKey == $main' <<<"$config" >/dev/null

  say_in_chat 'Hello from setup smoke' 'setup fixture reply' || return 1
  echo "Real $name $setup_mode setup: services running, Main created, Chat link opens, first message answered."
}

# Prints Main's messages.
main_messages() {
  local base=${TIGHTBEAM_BASE_DIR:-$HOME/.tightbeam}
  curl -fsS -H "Authorization: Bearer $(cat "$base/setup-device-token")" \
    "http://127.0.0.1:11373/api/sessions/$(jq -r '.main | @uri' "$base/setup.json")/messages"
}

# Sends Main a message the way Chat does and waits for the expected answer.
say_in_chat() {
  local text=$1 answer=$2 chat=http://127.0.0.1:4178 config id body
  # Chat's browser client posts through its server, which adds the signed-in person.
  config=$(curl -fsS "$chat/chat-config.json")
  id="c_$(node -p 'crypto.randomUUID()')"
  body=$(jq -c --arg id "$id" --arg text "$text" \
    '{verb: "post", sessionKey: .sessionKey,
      params: {clientMessageId: $id, deviceId: .deviceId, content: $text, attachments: []}}' <<<"$config")
  curl -fsS -H "origin: $chat" -H 'content-type: application/json' --data "$body" "$chat/__chat/agent/dispatch" >/dev/null
  for _ in $(seq 180); do
    if main_messages | jq -e --arg id "$id" --arg answer "$answer" \
        'any(.items[]; .replyToClientMessageId == $id and (.content | tostring | contains($answer)))' >/dev/null; then
      return 0
    fi
    sleep 1
  done
  echo "Main did not answer \"$text\" sent through Chat." >&2
  main_messages >&2 || true
  return 1
}

# Starts real quick setup on a fresh account and interrupts it, as Ctrl-C
# would, once setup has recorded Main in its receipt. After checking that it
# stopped partway, runs the same command again through verify_real_setup.
# The rerun must finish as a new user's setup does while keeping what the
# interrupted run had created: the same pairing, administrator and Main, with
# no second pairing and no second Main.
verify_interrupted_setup() {
  local scratch=$1 name=$2
  shift 2
  local base=${TIGHTBEAM_BASE_DIR:-$HOME/.tightbeam} log="$scratch/$name-interrupted.log"
  local gateway=http://127.0.0.1:11373 pid status=0 main device admin token
  test -n "$setup_model"
  test ! -e "$base/setup.json"
  setup_armed=1
  # Job control gives setup its own process group, so the interrupt reaches
  # every process setup started, as a terminal's Ctrl-C does.
  set -m
  "$@" --mode quick --yes >"$log" 2>&1 &
  pid=$!
  set +m
  until jq -e '.main' "$base/setup.json" >/dev/null 2>&1; do
    if ! kill -0 "$pid" 2>/dev/null; then
      cat "$log"
      echo "$name setup exited before it recorded Main." >&2
      return 1
    fi
    sleep 0.1
  done
  kill -INT -- "-$pid"
  wait "$pid" || status=$?
  cat "$log"
  if [ "$status" -eq 0 ]; then
    echo "$name setup finished before it could be interrupted." >&2
    return 1
  fi
  if kill -0 -- "-$pid" 2>/dev/null; then
    echo "A process from the interrupted $name setup is still running." >&2
    return 1
  fi
  if grep -Eq '^READY:|^Open Main in Chat' "$log"; then
    echo "Interrupted $name setup reported a finished installation." >&2
    return 1
  fi
  grep -F 'Pair this computer' "$log"
  grep -F 'Create your main Tightbeam conversation' "$log"
  main=$(jq -er .main "$base/setup.json")
  device=$(jq -er .deviceId "$base/setup.json")
  admin=$(jq -er .admin "$base/setup.json")
  token=$(cat "$base/setup-device-token")

  verify_real_setup "$scratch" "$name" "$@"
  log="$scratch/$name-quick.log"
  if grep -Eq 'Pair this computer|Create your main Tightbeam conversation' "$log"; then
    echo "Rerun $name setup planned to pair again or create another Main." >&2
    return 1
  fi
  jq -e --arg main "$main" --arg device "$device" --arg admin "$admin" \
    '.main == $main and .deviceId == $device and .admin == $admin' "$base/setup.json" >/dev/null
  test "$(cat "$base/setup-device-token")" = "$token"
  curl -fsS -H "Authorization: Bearer $token" "$gateway/api/streams" |
    jq -e '[.streams[] | select(.kind == "main")] | length == 1' >/dev/null
  echo "Interrupted $name quick setup: the rerun kept its pairing and Main and finished."
}

# After verify_real_setup, runs setup again in a terminal with the real Claude
# and Codex CLIs on PATH and no credentials, as for someone with both CLIs but
# only one plan. Ctrl-C at each provider's sign-in must skip that provider,
# and setup must carry on in the foreground to its end. The setup before it
# already sent the Tour Guide's welcome, so this one ends with its closing line. The CLIs stay off PATH elsewhere, so the journey above still models
# a new user with no harness CLIs.
verify_sign_in_interrupt() {
  local scratch=$1 name=$2
  shift 2
  if [ ! -d "$scratch/sign-in-clis" ]; then
    npm install --silent --prefix "$scratch/sign-in-clis" @anthropic-ai/claude-code @openai/codex
  fi
  PATH="$scratch/sign-in-clis/node_modules/.bin:$PATH" \
    python3 "$smoke_dir/setup-sign-in-interrupt.py" "$@" --mode quick --yes | tee "$scratch/$name-sign-in.log"
  echo "Real $name setup in a terminal: Ctrl-C at each provider's sign-in skipped it, and setup carried on to its end."
}

# Removes an install as docs/OPERATING.md describes, so the next entry
# point starts fresh.
remove_real_setup() {
  local unit
  if [ "$(uname -s)" = Linux ]; then
    if [ -e /etc/systemd/system/tightbeam.service ]; then
      sudo systemctl disable --now tightbeam.service || true
      sudo rm -rf /etc/systemd/system/tightbeam.service /etc/systemd/system/tightbeam.service.d
      sudo systemctl daemon-reload
    fi
    for unit in tightbeam-upgrade.path tightbeam-upgrade.service tightbeam-chat-release-watch.timer tightbeam-chat.service tightbeam.service; do
      systemctl --user disable --now "$unit" 2>/dev/null || true
    done
    rm -f "$HOME"/.config/systemd/user/{tightbeam.service,tightbeam-upgrade.path,tightbeam-upgrade.service,tightbeam-chat.service,tightbeam-chat-release-watch.service,tightbeam-chat-release-watch.timer}
    # Setup links the Node that runs Chat here when the link is absent.
    rm -f "$HOME/.local/bin/node"
    systemctl --user daemon-reload
  else
    if [ -e /Library/LaunchDaemons/com.tightbeam.gateway.plist ]; then
      sudo launchctl bootout system/com.tightbeam.gateway || true
      sudo rm -f /Library/LaunchDaemons/com.tightbeam.gateway.plist
    fi
    for unit in upgrade gateway chat; do
      launchctl bootout "gui/$(id -u)/com.tightbeam.$unit" 2>/dev/null || true
      rm -f "$HOME/Library/LaunchAgents/com.tightbeam.$unit.plist"
    done
  fi
  if [ -e /opt/tightbeam ]; then sudo rm -rf /opt/tightbeam; fi
  rm -rf "${TIGHTBEAM_BASE_DIR:-$HOME/.tightbeam}" "$HOME/.local/share/tightbeam" "$HOME/.local/share/tightbeam-chat" \
    "$HOME/.config/tightbeam-chat" "$HOME/.local/share/tightbeam-install" "$HOME/.local/bin/tightbeam"
  for _ in $(seq 60); do
    if ! curl -s -o /dev/null http://127.0.0.1:11373/version && ! curl -s -o /dev/null http://127.0.0.1:4178/; then
      return 0
    fi
    sleep 1
  done
  echo 'A removed Tightbeam or Chat service is still listening.' >&2
  return 1
}

# Stops the fake model when a smoke exits, and removes the install only if
# this smoke ran real setup.
end_setup_smoke() {
  if [ -n "$setup_armed" ]; then remove_real_setup || true; fi
  if [ -n "$setup_model" ]; then kill "$setup_model" 2>/dev/null || true; fi
}

assert_setup_plan() {
  local log=$1 base=$2
  grep -F -- '- Start a local-only Tightbeam user service' "$log"
  if grep -Fxq 'Install yes or no' "$log"; then
    echo 'Setup dry-run prompted for installation.' >&2
    return 1
  fi
  test ! -e "$base"
}

verify_brew_setup() {
  local prefix=$1 scratch=$2 node_bin
  node_bin="$(brew --prefix node)/bin"
  PATH="$node_bin:$PATH" node --version
  PATH="$node_bin:$PATH" node -e 'process.exit(Number(process.versions.node.split(".")[0]) < 24 ? 1 : 0)'
  mkdir -p "$scratch/brew-home"
  HOME="$scratch/brew-home" TIGHTBEAM_BASE_DIR="$scratch/brew-state" PATH="$node_bin:$PATH" \
    "$prefix/bin/tightbeam" setup --mode quick --dry-run >"$scratch/brew-setup.log"
  assert_setup_plan "$scratch/brew-setup.log" "$scratch/brew-state"
  PATH="$node_bin:$PATH" verify_real_setup "$scratch" Homebrew "$prefix/bin/tightbeam" setup
  if [ -n "$check_sign_in_interrupt" ]; then
    PATH="$node_bin:$PATH" verify_sign_in_interrupt "$scratch" Homebrew "$prefix/bin/tightbeam" setup
  fi
  remove_real_setup
}

verify_setup_stamp() {
  local payload=$1 tag=$2 commit=$3
  jq -e --arg tag "$tag" --arg commit "$commit" \
    '.tag == $tag and .commit == $commit' "$payload/setup-build.json" >/dev/null
}

verify_npx_setup() {
  local package=$1 scratch=$2 tag=$3 commit=$4 binary
  mkdir -p "$scratch/npm-home"
  HOME="$scratch/npm-home" TIGHTBEAM_BASE_DIR="$scratch/npm-state" \
    npx --yes --package "$package" tightbeam --mode quick --dry-run >"$scratch/npm-setup.log"
  assert_setup_plan "$scratch/npm-setup.log" "$scratch/npm-state"
  binary=$(find "$scratch/npm-home/.local/share/tightbeam-install" -path '*/bin/tightbeam' -type f)
  verify_setup_stamp "$(dirname "$(dirname "$binary")")" "$tag" "$commit"
  verify_interrupted_setup "$scratch" npx npx --yes --package "$package" tightbeam
  if [ -n "$check_sign_in_interrupt" ]; then
    verify_sign_in_interrupt "$scratch" npx npx --yes --package "$package" tightbeam
  fi
  remove_real_setup
}

verify_public_setup_entrypoints() (
  set -euo pipefail
  local manifest=$1 commit=$2 scratch version tag formula=clickety-clacks/tap/tightbeam prefix
  scratch=$(mktemp -d)
  trap 'end_setup_smoke; rm -rf "$scratch"' EXIT
  jq -e '.engines.node == ">=24"' "$manifest" >/dev/null
  version=$(jq -er .version "$manifest")
  tag=$(jq -er .tightbeamRelease "$manifest")
  prepare_setup_smoke "$scratch"
  check_sign_in_interrupt=1
  verify_npx_setup "tightbeam@$version" "$scratch" "$tag" "$commit"
  brew install "$formula"
  prefix=$(brew --prefix --installed "$formula")
  verify_setup_stamp "$prefix/libexec" "$tag" "$commit"
  verify_brew_setup "$prefix" "$scratch"
)

# Serve staged bytes at the installer's expected URLs without a public release.
# The launcher still parses SHA256SUMS, verifies the archive and runs setup.
write_staged_downloads() {
  cat >"$1/staged-downloads.mjs" <<'JS'
import { openAsBlob } from 'node:fs';
import { join } from 'node:path';
const prefix = 'https://github.com/clickety-clacks/tightbeam/releases/download/' +
  encodeURIComponent(process.env.STAGED_RELEASE_TAG) + '/';
const request = globalThis.fetch;
globalThis.fetch = async (url, ...args) => {
  const address = String(url);
  if (!address.startsWith(prefix)) return request(url, ...args);
  const asset = address.slice(prefix.length);
  if (!/^(SHA256SUMS|tightbeam-[a-z0-9_.-]+\.tgz)$/.test(asset)) {
    throw new Error('Unexpected staged asset: ' + asset);
  }
  return new Response(await openAsBlob(join(process.env.STAGED_RELEASE_DIR, asset)));
};
JS
}

# Keeps the generated formula and archive hashes, replacing only asset URLs.
staged_formula() {
  node --input-type=module - "$1" "$2" <<'JS'
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
const [stage, formula] = process.argv.slice(2);
process.stdout.write(readFileSync(formula, 'utf8').replace(
  /https:\/\/github\.com\/clickety-clacks\/tightbeam\/releases\/download\/[^/"]+\/([^/"]+)/g,
  (_, asset) => pathToFileURL(join(stage, asset)).href
));
JS
}

verify_staged_setup_entrypoints() (
  set -euo pipefail
  local stage=$1 platform=${2:-all} scratch tag commit tarball prefix tap=local/setup-candidate
  scratch=$(mktemp -d)
  trap 'end_setup_smoke; rm -rf "$scratch"' EXIT
  tag=$(jq -er .tag "$stage/release-provenance.json")
  commit=$(jq -er .commit "$stage/release-provenance.json")
  prepare_setup_smoke "$scratch"
  check_sign_in_interrupt=1
  node packaging/prepare-install-channels.mjs "$tag" "$stage/SHA256SUMS" "$scratch" "$platform"
  jq -e '.engines.node == ">=24"' "$scratch/npm/package.json" >/dev/null
  tarball=$(npm pack "$scratch/npm" --pack-destination "$scratch" --silent)

  write_staged_downloads "$scratch"
  STAGED_RELEASE_TAG="$tag" STAGED_RELEASE_DIR="$stage" NODE_OPTIONS="--import=$scratch/staged-downloads.mjs" \
    verify_npx_setup "$scratch/$tarball" "$scratch" "$tag" "$commit"

  mkdir -p "$scratch/tap/Formula"
  staged_formula "$stage" "$scratch/tightbeam.rb" >"$scratch/tap/Formula/tightbeam.rb"
  git init -q -b main "$scratch/tap"
  git -C "$scratch/tap" add Formula/tightbeam.rb
  git -C "$scratch/tap" -c user.name=CI -c user.email=ci@example.invalid commit -qm 'Stage candidate formula'
  brew tap --custom-remote "$tap" "$scratch/tap"
  brew install "$tap/tightbeam"
  prefix=$(brew --prefix --installed "$tap/tightbeam")
  verify_setup_stamp "$prefix/libexec" "$tag" "$commit"
  verify_brew_setup "$prefix" "$scratch"
  brew uninstall "$tap/tightbeam"
  brew untap "$tap"
)
