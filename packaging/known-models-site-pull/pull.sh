#!/usr/bin/env bash
# Copy the latest release's known-model list to the served file. Run as root by
# known-models-site-pull.timer. On any failure the served file is left untouched.
set -uo pipefail

URL=${KNOWN_MODELS_URL:-https://github.com/clickety-clacks/tightbeam/releases/latest/download/known-models-v1.json}
DESTINATION=${KNOWN_MODELS_DESTINATION:-/var/www/tightbeam.ing/known-models/v1.json}
OWNER=${KNOWN_MODELS_OWNER:-www-data:www-data}
MODE=0644

log() { echo "known-models-site-pull: $*"; }

staged=$(mktemp "$DESTINATION.XXXXXX") || { log "cannot stage beside $DESTINATION; served file untouched"; exit 1; }
trap 'rm -f "$staged"' EXIT

status=$(curl -sS -L --max-time 60 -o "$staged" -w '%{http_code}' "$URL") || {
  log "download failed for $URL; served file untouched"
  exit 1
}
if [ "$status" != 200 ]; then
  log "HTTP $status from $URL; served file untouched"
  exit 1
fi
if ! jq -e 'type == "object" and .version == 1' "$staged" >/dev/null 2>&1; then
  log "download is not a JSON object with version 1; served file untouched"
  exit 1
fi
if cmp -s "$staged" "$DESTINATION"; then
  log "already current; nothing to do"
  exit 0
fi
chown "$OWNER" "$staged" && chmod "$MODE" "$staged" && mv -f "$staged" "$DESTINATION" || {
  log "could not install the new file; served file untouched"
  exit 1
}
log "updated $DESTINATION"
