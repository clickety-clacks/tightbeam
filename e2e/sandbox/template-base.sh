#!/usr/bin/env bash
# Prepare the template base for scripted legs, once per run. Linux only.
#
#   template-base.sh --package PKG_DIR --host HOST --out TEMPLATE_DIR [--port PORT]
#
# 1. Boots the package's gateway once, WITH network and WITHOUT credentials, in
#    a scratch base, so it installs its pinned ACP adapters with npm; then
#    stops it. No credential exists in that boot, so it makes no provider call.
#    Its GET /version answer is kept as TEMPLATE_DIR/version.json.
# 2. Writes TEMPLATE_DIR/base containing only:
#      adapters/                     copied from that boot
#      homes/HOST/claude/            dummy API key + onboarded metadata
#      homes/HOST/codex/             dummy API-key auth.json + onboarded metadata
#                                    + config.toml pointing codex at the fake
#                                    model server
#
# Each scripted test copies TEMPLATE_DIR/base to a fresh base dir and starts
# the gateway with loopback-ns.sh. The seeded keys are placeholders, never
# real credentials: the gateway must never reach a provider with them (a
# provider would reject them and Tightbeam would record a permanent credential
# incident), which is why scripted gateways only ever run in the sandbox.
#
# Codex: scripted legs must use a model id from codex's built-in model list
# (the adapter rejects reasoning-effort settings for unknown ids with
# "Invalid params"), so config.toml names $FAKE_CODEX_MODEL.
set -euo pipefail

FAKE_MODEL_PORT="${FAKE_MODEL_PORT:-18080}"
FAKE_CODEX_MODEL="${FAKE_CODEX_MODEL:-gpt-5.6-luna}"
FAKE_MODEL_KEY_ENV=FAKE_MODEL_API_KEY

pkg="" host="" out="" port="${TEMPLATE_BOOT_PORT:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --package) pkg="$2"; shift 2 ;;
    --host) host="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --port) port="$2"; shift 2 ;;
    *) echo "template-base: unknown argument $1" >&2; exit 64 ;;
  esac
done
if [ -z "$pkg" ] || [ -z "$host" ] || [ -z "$out" ] || [ -z "$port" ]; then
  echo "usage: template-base.sh --package PKG_DIR --host HOST --out TEMPLATE_DIR --port PORT" >&2
  exit 64
fi
if [ -e "$out/base" ]; then
  echo "template-base: $out/base already exists" >&2
  exit 73
fi

boot="$out/boot"
mkdir -p -m 700 "$boot/base" "$boot/home" "$boot/tmp"
python3 -I -c 'import json, secrets; print(json.dumps({"cliToken": "tbc_" + secrets.token_urlsafe(24)}))' \
  > "$boot/base/gateway.json"
chmod 600 "$boot/base/gateway.json"

gateway_env=(env -i PATH="$PATH" HOME="$boot/home" TMPDIR="$boot/tmp" LC_ALL=C
  TIGHTBEAM_BASE_DIR="$boot/base" TIGHTBEAM_PORT="$port" TIGHTBEAM_LOCAL_HOST_NAME="$host"
  TIGHTBEAM_UPDATE_FEED_URL=http://127.0.0.1:9/ # never the real release feed
  ${npm_config_cache:+npm_config_cache="$npm_config_cache"})
"${gateway_env[@]}" "$pkg/bin/tightbeam-gateway" start > "$boot/gateway.log" 2>&1 &
gw=$!
adapters_done() { grep -q "ACP adapter install into .* complete" "$boot/gateway.log"; }
for _ in $(seq 1 600); do
  adapters_done && break
  if ! kill -0 "$gw" 2>/dev/null; then
    echo "template-base: gateway exited before installing adapters; see $boot/gateway.log" >&2
    exit 70
  fi
  sleep 1
done
adapters_done || { echo "template-base: adapter install did not finish in 600s" >&2; kill -TERM "$gw"; exit 70; }
# What the package supports (GET /version "features"), for the scripted source
# to choose its route.
curl -fsS "http://127.0.0.1:$port/version" > "$out/version.json" || echo '{}' > "$out/version.json"
"${gateway_env[@]}" "$pkg/bin/tightbeam-gateway" stop > /dev/null 2>&1 || kill -TERM "$gw"
wait "$gw" || true

base="$out/base"
mkdir -p -m 700 "$base"
cp -a "$boot/base/adapters" "$base/adapters"
claude="$base/homes/$host/claude"
codex="$base/homes/$host/codex"
mkdir -p "$claude/.tightbeam" "$codex/.tightbeam"
umask 077
printf '%s' "sk-ant-e2e-scripted-placeholder" > "$claude/.credentials.json"
printf '%s\n' '{"provider":"anthropic","kind":"api_key","onboarded":true,"terminal":false,"last_health":"onboarded"}' \
  > "$claude/.tightbeam/credential.json"
printf '%s\n' '{"auth_mode":"apikey","OPENAI_API_KEY":"sk-e2e-scripted-placeholder"}' > "$codex/auth.json"
printf '%s\n' '{"provider":"openai","kind":"api_key","onboarded":true,"terminal":false,"last_health":"onboarded"}' \
  > "$codex/.tightbeam/credential.json"
cat > "$codex/config.toml" <<EOF
model = "$FAKE_CODEX_MODEL"
model_provider = "e2e-fake"
check_for_update_on_startup = false

[analytics]
enabled = false

[feedback]
enabled = false

# Without these, codex tries github.com and chatgpt.com in the background.
[features]
plugins = false
apps = false

[model_providers.e2e-fake]
name = "e2e-fake"
base_url = "http://127.0.0.1:$FAKE_MODEL_PORT/v1"
env_key = "$FAKE_MODEL_KEY_ENV"
wire_api = "responses"
EOF
rm -rf "$boot"
echo "template-base: ready at $base"
