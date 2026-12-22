#!/bin/bash
# Rotate a long-running hermes-signal cloud sandbox when its root workload image
# (sbx/shell DHI base) moves forward.
#
# Designed to run OUTSIDE the Hermes sandbox — either in a dedicated scheduled
# `shell` sandbox (`sbx --cloud schedule create shell ...`) in your own Docker
# Sandboxes account, or from your own machine/cron — so the Hermes sandbox
# itself never holds Docker Cloud credentials.
#
# Safety invariants:
#   1. Never conflates auth/network/exec errors with "not found" or "no update"
#      (fails loudly with exit 1 instead of silently returning exit 0).
#   2. Refuses to rotate without a persistent cloud volume unless
#      ALLOW_EPHEMERAL_ROTATE=1 is explicitly set.
#   3. Requires `hermes-signal save` to succeed BEFORE stopping or deleting the
#      old sandbox, and verifies the recreated sandbox comes up healthy.
#
# Configuration via environment variables (all optional except DOCKER_* in CI):
#   SANDBOX_NAME            Name of the cloud sandbox to rotate (default: hermes-signal)
#   SANDBOX_VOLUME          Cloud volume mounted at /var/lib/hermes-signal (default: hermes-data)
#   SANDBOX_KIT             Kit reference to launch (default: mcavage/hermes-signal:latest)
#   SANDBOX_TYPE            Cloud shape (default: included; or micro/small/medium/large/xl)
#   SANDBOX_TTL             Sandbox TTL (default: none)
#   SANDBOX_KIT_ARGS        Optional comma- or space-separated kit args
#   SANDBOX_ALLOW_NETWORK   Optional comma- or space-separated extra hosts
#   DOCKER_USERNAME         Docker Hub username (needed for non-interactive login)
#   DOCKER_PAT              Docker Personal Access Token (needed for non-interactive login)
#   FORCE_ROTATE            Set to 1 to rotate even if the root image digest is unchanged
#   ALLOW_EPHEMERAL_ROTATE  Set to 1 to permit rotating a sandbox with SANDBOX_VOLUME=none
set -euo pipefail

SANDBOX_NAME="${SANDBOX_NAME:-hermes-signal}"
SANDBOX_VOLUME="${SANDBOX_VOLUME:-hermes-data}"
SANDBOX_KIT="${SANDBOX_KIT:-mcavage/hermes-signal:latest}"
SANDBOX_TYPE="${SANDBOX_TYPE:-included}"
SANDBOX_TTL="${SANDBOX_TTL:-none}"
SANDBOX_KIT_ARGS="${SANDBOX_KIT_ARGS:-}"
SANDBOX_ALLOW_NETWORK="${SANDBOX_ALLOW_NETWORK:-}"
SANDBOX_STATIC_MCP="${SANDBOX_STATIC_MCP:-}"
FORCE_ROTATE="${FORCE_ROTATE:-0}"
ALLOW_EPHEMERAL_ROTATE="${ALLOW_EPHEMERAL_ROTATE:-0}"

log() { printf '%s rotate: %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { echo "rotate: ERROR: $*" >&2; exit 1; }

ensure_sbx() {
  if command -v sbx >/dev/null 2>&1; then
    return 0
  fi
  local arch base_url tarball url csum_url tmp bin expected actual
  case "$(uname -m)" in
    x86_64|amd64)  arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "unsupported architecture: $(uname -m)" ;;
  esac
  tmp="$(mktemp -d /tmp/sbx-install.XXXXXX)"
  base_url="https://github.com/docker/sbx-releases/releases/latest/download"
  tarball="DockerSandboxes-linux-${arch}.tar.gz"
  url="${base_url}/${tarball}"
  csum_url="${base_url}/checksums.txt"
  log "downloading sbx CLI (${arch}) from $url"
  curl -fsSL --retry 3 -o "$tmp/$tarball" "$url"
  if curl -fsSL --retry 2 -o "$tmp/checksums.txt" "$csum_url" 2>/dev/null; then
    expected="$(awk -v f="$tarball" '$2 == f || $2 == ("*" f) { print $1; exit }' "$tmp/checksums.txt")"
    if [ -n "$expected" ]; then
      actual="$(sha256sum "$tmp/$tarball" | awk '{print $1}')"
      [ "$actual" = "$expected" ] || { rm -rf "$tmp"; die "sbx tarball checksum mismatch (expected $expected, got $actual)"; }
      log "verified sbx CLI SHA-256 ($expected)"
    elif [ "${ALLOW_UNVERIFIED_SBX:-0}" != "1" ]; then
      rm -rf "$tmp"
      die "sbx tarball '$tarball' missing from checksums.txt (set ALLOW_UNVERIFIED_SBX=1 to override)"
    fi
  elif [ "${ALLOW_UNVERIFIED_SBX:-0}" != "1" ]; then
    rm -rf "$tmp"
    die "could not fetch sbx checksums.txt from $csum_url (set ALLOW_UNVERIFIED_SBX=1 to override)"
  fi
  tar -xzf "$tmp/$tarball" -C "$tmp"
  bin="$(find "$tmp" -type f -name sbx -perm -u+x | head -n 1)"
  [ -n "$bin" ] || { rm -rf "$tmp"; die "sbx binary not found in release archive"; }
  mkdir -p /tmp/sbx-bin
  cp "$bin" /tmp/sbx-bin/sbx
  chmod 0755 /tmp/sbx-bin/sbx
  rm -rf "$tmp"
  export PATH="/tmp/sbx-bin:$PATH"
  log "installed $(sbx --version 2>&1 | head -n1)"
}

remote_digest() {
  local repo="$1" tag="$2" r tok
  r="${repo#docker.io/}"
  [[ "$r" == */* ]] || r="library/$r"
  tok="$(curl -fsSL --max-time 15 \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${r}:pull" \
    | python3 -I -c 'import json, sys; print(json.load(sys.stdin).get("token", ""))')"
  [ -n "$tok" ] || return 1
  curl -fsSI --max-time 15 \
    -H "Authorization: Bearer $tok" \
    -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
    "https://registry-1.docker.io/v2/${r}/manifests/${tag}" \
    | awk 'tolower($1) == "docker-content-digest:" { gsub("\r", "", $2); print $2; exit }'
}

# Emit comma- or whitespace-delimited items one per line without globbing or eval.
split_list() {
  local raw="${1//,/ }" item
  local -a parsed=()
  set -f
  # shellcheck disable=SC2206
  parsed=($raw)
  set +f
  for item in "${parsed[@]}"; do
    [ -n "$item" ] && printf '%s\n' "$item"
  done
}

ensure_sbx

if [ -n "${DOCKER_USERNAME:-}" ] && [ -n "${DOCKER_PAT:-}" ]; then
  printf '%s\n' "$DOCKER_PAT" | sbx login --username "$DOCKER_USERNAME" --password-stdin >/dev/null \
    || die "sbx login failed for ${DOCKER_USERNAME}"
fi

if [ "$SANDBOX_VOLUME" = "none" ] || [ -z "$SANDBOX_VOLUME" ]; then
  if [ "$ALLOW_EPHEMERAL_ROTATE" != "1" ]; then
    die "refusing to rotate '$SANDBOX_NAME' without a persistent volume (SANDBOX_VOLUME=none would wipe state; set ALLOW_EPHEMERAL_ROTATE=1 to override)"
  fi
fi

# Distinguish genuine "not found" from auth/network/policy errors.
inspect_err=""
if ! inspect_err="$(sbx --cloud inspect "$SANDBOX_NAME" 2>&1 >/dev/null)"; then
  if printf '%s' "$inspect_err" | grep -qiE 'not found|does not exist|no such sandbox'; then
    log "sandbox '$SANDBOX_NAME' does not exist in cloud account; nothing to rotate."
    exit 0
  fi
  die "sbx --cloud inspect '$SANDBOX_NAME' failed: $inspect_err"
fi

# Determine whether rotation is needed (never swallow exec failures as "no update").
if [ "$FORCE_ROTATE" != "1" ]; then
  wref_out=""
  if ! wref_out="$(sbx --cloud exec "$SANDBOX_NAME" sh -c 'sed -n "s/^WORKLOAD_IMAGE=//p" /etc/hermes-signal/images 2>/dev/null | head -n1' 2>&1)"; then
    die "could not query WORKLOAD_IMAGE inside '$SANDBOX_NAME': $wref_out"
  fi
  wref="$(printf '%s\n' "$wref_out" | tail -n1 | tr -d '\r')"
  if [ -n "$wref" ] && [[ "$wref" == *@sha256:* ]]; then
    cur_d="${wref#*@}"
    repo="${wref%%@*}"; repo="${repo%:*}"
    new_d="$(remote_digest "$repo" latest)" || die "could not query latest digest for $repo:latest"
    [ -n "$new_d" ] || die "empty digest returned for $repo:latest"
    if [ "$new_d" = "$cur_d" ]; then
      log "$SANDBOX_NAME is already on the latest root image (${cur_d:0:19}); nothing to rotate."
      exit 0
    fi
    log "root workload image moved forward: ${cur_d:0:19} -> ${new_d:0:19}"
  else
    # Fallback: check marker written by hermes-autoupdate; distinguish exec error from missing file.
    marker_state=""
    if ! marker_state="$(sbx --cloud exec "$SANDBOX_NAME" sh -c '[ -s /var/lib/hermes-signal-state/root-update-available ] && echo YES || echo NO' 2>&1)"; then
      die "could not check root-update-available inside '$SANDBOX_NAME': $marker_state"
    fi
    if [ "$(printf '%s\n' "$marker_state" | tail -n1 | tr -d '\r')" != "YES" ]; then
      log "no root update pending for $SANDBOX_NAME; nothing to rotate."
      exit 0
    fi
    log "root-update-available marker present on $SANDBOX_NAME"
  fi
else
  log "FORCE_ROTATE=1 set; rotating $SANDBOX_NAME unconditionally"
fi

# 1. Flush compact Hermes state + workspace onto /var/lib/hermes-signal before stopping.
#    Use --strict (when supported) and abort cleanly if save fails so we NEVER delete an unsaved sandbox.
log "saving Hermes state inside $SANDBOX_NAME ..."
if [ "$SANDBOX_VOLUME" != "none" ] && [ -n "$SANDBOX_VOLUME" ]; then
  sbx --cloud exec "$SANDBOX_NAME" /opt/hermes-signal/bin/hermes-signal save --strict \
    || die "hermes-signal save --strict failed inside '$SANDBOX_NAME'; aborting rotation before stop/rm to protect state"
else
  sbx --cloud exec "$SANDBOX_NAME" /opt/hermes-signal/bin/hermes-signal save \
    || die "hermes-signal save failed inside '$SANDBOX_NAME'; aborting rotation"
fi

# 2. Stop cleanly and wait until stopped so the cloud volume snapshots cleanly.
log "stopping $SANDBOX_NAME ..."
sbx --cloud stop "$SANDBOX_NAME"
stopped=0
status=""
for _ in $(seq 1 60); do
  status="$(sbx --cloud inspect "$SANDBOX_NAME" --json 2>/dev/null \
    | python3 -I -c 'import json, sys; d=json.load(sys.stdin); print((d.get("status") or d.get("state") or "").lower())' 2>/dev/null || true)"
  if [ "$status" = "stopped" ]; then
    stopped=1
    break
  fi
  sleep 3
done
[ "$stopped" = 1 ] || die "$SANDBOX_NAME did not reach stopped state within 3 minutes (last status: ${status:-unknown}); aborting before rm to protect volume snapshot"

# 3. Remove the old sandbox.
log "removing stopped sandbox $SANDBOX_NAME ..."
sbx --cloud rm --force "$SANDBOX_NAME"

# 4. Recreate detached on the latest kit with the same volume, shape, TTL, and kit args.
args=(--cloud run --detach --type "$SANDBOX_TYPE" --ttl "$SANDBOX_TTL" --name "$SANDBOX_NAME")
[ -n "$SANDBOX_VOLUME" ] && [ "$SANDBOX_VOLUME" != "none" ] && args+=(-v "${SANDBOX_VOLUME}:/var/lib/hermes-signal")
if [ -n "$SANDBOX_KIT_ARGS" ]; then
  while IFS= read -r kv; do
    [ -n "$kv" ] && args+=(--kit-arg "$kv")
  done < <(split_list "$SANDBOX_KIT_ARGS")
fi
if [ -n "$SANDBOX_ALLOW_NETWORK" ]; then
  while IFS= read -r host; do
    [ -n "$host" ] && args+=(--allow-network "$host")
  done < <(split_list "$SANDBOX_ALLOW_NETWORK")
fi
if [ -n "$SANDBOX_STATIC_MCP" ]; then
  while IFS= read -r srv; do
    [ -n "$srv" ] && args+=(--static-mcp "$srv")
  done < <(split_list "$SANDBOX_STATIC_MCP")
fi
args+=("$SANDBOX_KIT")

log "creating fresh sandbox: sbx ${args[*]}"
sbx "${args[@]}"

# 5. Wait for containers to come up and verify the new sandbox is reachable and updated.
log "waiting for containers inside recreated $SANDBOX_NAME ..."
sbx --cloud exec "$SANDBOX_NAME" /opt/hermes-signal/bin/hermes-containers ensure \
  || die "recreated sandbox '$SANDBOX_NAME' failed container startup"
new_wref="$(sbx --cloud exec "$SANDBOX_NAME" sh -c 'sed -n "s/^WORKLOAD_IMAGE=//p" /etc/hermes-signal/images 2>/dev/null | head -n1' 2>/dev/null || true)"
[ -n "$new_wref" ] || die "could not verify WORKLOAD_IMAGE on recreated sandbox '$SANDBOX_NAME'"
if [ "$FORCE_ROTATE" != "1" ] && [ -n "${cur_d:-}" ] && [[ "$new_wref" == *"$cur_d" ]]; then
  die "recreated sandbox '$SANDBOX_NAME' still reports old WORKLOAD_IMAGE ($new_wref)"
fi
log "rotation complete: $SANDBOX_NAME is up ($new_wref)"
