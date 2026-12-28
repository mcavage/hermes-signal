#!/bin/bash
# Start the Cloudflare Wrangler CLI bridge with credentials isolated inside
# /data (uid 1003, mode 0700, unreachable from hs-hermes).
#
# Supports either:
#   - Scoped read-only API token at /data/.token (recommended; never expires)
#     plus optional /data/.account-id
#   - OAuth credentials stored in /data/.config/.wrangler/config/default.toml
#     (created via `hermes-signal sidecar exec wrangler wrangler login`)
set -euo pipefail
export HOME="/data"
export XDG_CONFIG_HOME="/data/.config"
export TMPDIR="${TMPDIR:-/tmp}"
export WRANGLER_SEND_METRICS=false
export WRANGLER_LOG="${WRANGLER_LOG:-log}"
export WRANGLER_LOG_PATH="${WRANGLER_LOG_PATH:-/tmp/wrangler.log}"

mkdir -p "$XDG_CONFIG_HOME" 2>/dev/null || true
cd /tmp

if [ -z "${CLOUDFLARE_API_TOKEN:-}" ] && [ -s /data/.token ]; then
  CLOUDFLARE_API_TOKEN="$(tr -d '\r\n' < /data/.token)"
  export CLOUDFLARE_API_TOKEN
fi
if [ -z "${CLOUDFLARE_ACCOUNT_ID:-}" ] && [ -s /data/.account-id ]; then
  CLOUDFLARE_ACCOUNT_ID="$(tr -d '\r\n' < /data/.account-id)"
  export CLOUDFLARE_ACCOUNT_ID
fi

exec python3 -I /opt/cli-bridge/server.py
