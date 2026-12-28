#!/bin/bash
# Start the gog CLI bridge with a persistent, sidecar-private keyring password
# stored only inside /data (uid 1002, mode 0700, unreachable from hs-hermes).
set -euo pipefail
export HOME="/data"
export XDG_CONFIG_HOME="/data/.config"
export GOG_HOME="/data"
export GOG_KEYRING_BACKEND="${GOG_KEYRING_BACKEND:-file}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-disabled:}"
mkdir -p "$XDG_CONFIG_HOME" 2>/dev/null || true
cd /tmp

pw_file="$GOG_HOME/.keyring-password"
if [ -z "${GOG_KEYRING_PASSWORD:-}" ]; then
  if [ ! -s "$pw_file" ]; then
    umask 077
    python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > "$pw_file"
    chmod 0600 "$pw_file"
  fi
  GOG_KEYRING_PASSWORD="$(cat "$pw_file")"
  export GOG_KEYRING_PASSWORD
fi

exec python3 -I /opt/cli-bridge/server.py
