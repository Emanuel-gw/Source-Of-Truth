#!/usr/bin/env bash
# searxng/start-searxng.sh
# Generates a local-only SearXNG settings.yml (with JSON API enabled) and
# starts the sot-searxng Docker container bound strictly to 127.0.0.1:8888.

set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETTINGS="$DIR/settings.yml"
PORT="${SOT_SEARXNG_PORT:-8888}"

if [ ! -f "$SETTINGS" ]; then
  SECRET="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
  cat > "$SETTINGS" <<EOF
use_default_settings: true

general:
  contact_url: "mailto:local-sot@localhost"

server:
  secret_key: "${SECRET}"
  limiter: false
  image_proxy: false

search:
  safe_search: 1
  autocomplete: ""
  formats:
    - html
    - json
EOF
  chmod 0644 "$SETTINGS" 2>/dev/null || true
  echo "[SearXNG] Generated local settings.yml with random secret_key."
fi

if docker ps --format '{{.Names}}' | grep -qx 'sot-searxng'; then
  echo "[SearXNG] Container sot-searxng is already running on 127.0.0.1:${PORT}."
else
  SOT_SEARXNG_PORT="$PORT" docker compose -f "$DIR/docker-compose.yml" up -d
  echo "[SearXNG] Waiting for http://127.0.0.1:${PORT} ..."
  for _ in $(seq 1 30); do
    if curl -sf "http://127.0.0.1:${PORT}/healthz" >/dev/null 2>&1 || \
       curl -sf "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
      echo "[SearXNG] Ready on http://127.0.0.1:${PORT}"
      exit 0
    fi
    sleep 1
  done
  echo "[SearXNG] Started (still warming up); check 'docker logs sot-searxng'."
fi
