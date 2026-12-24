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
#   SANDBOX_MIXINS          Optional comma- or space-separated extra mixin kits (--kit)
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
SANDBOX_MIXINS="${SANDBOX_MIXINS:-}"
SANDBOX_ALLOW_NETWORK="${SANDBOX_ALLOW_NETWORK:-}"
SANDBOX_STATIC_MCP="${SANDBOX_STATIC_MCP:-}"
FORCE_ROTATE="${FORCE_ROTATE:-0}"
ALLOW_EPHEMERAL_ROTATE="${ALLOW_EPHEMERAL_ROTATE:-0}"

# Checksum-pinned sbx CLI release (auto-bumped by scripts/bump-deps.py).
SBX_VERSION="${SBX_VERSION:-v0.57.0}"
SBX_AMD64_SHA256="115ff8ba8d12d5fab74e82191ca21219acb34f203674c11f6eef71ed745c6089"
SBX_ARM64_SHA256="1de54a3b0beb65ab00305b995ac11255e50f9b761a23ee542f18e97319575e1c"

log() { printf '%s rotate: %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { echo "rotate: ERROR: $*" >&2; exit 1; }

ensure_sbx() {
  if command -v sbx >/dev/null 2>&1; then
    return 0
  fi
  local arch tarball url tmp bin expected actual
  case "$(uname -m)" in
    x86_64|amd64)  arch=amd64; expected="$SBX_AMD64_SHA256" ;;
    aarch64|arm64) arch=arm64; expected="$SBX_ARM64_SHA256" ;;
    *) die "unsupported architecture: $(uname -m)" ;;
  esac
  tmp="$(mktemp -d /tmp/sbx-install.XXXXXX)"
  tarball="DockerSandboxes-linux-${arch}.tar.gz"
  url="https://github.com/docker/sbx-releases/releases/download/${SBX_VERSION}/${tarball}"
  log "downloading sbx CLI ${SBX_VERSION} (${arch}) from $url"
  curl -fsSL --retry 3 -o "$tmp/$tarball" "$url"
  actual="$(sha256sum "$tmp/$tarball" | awk '{print $1}')"
  [ "$actual" = "$expected" ] || { rm -rf "$tmp"; die "sbx tarball checksum mismatch (expected $expected, got $actual)"; }
  log "verified sbx CLI SHA-256 ($expected)"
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

# Verify we can actually fetch a kit blob through the egress proxy (following
# registry 307 redirects to Docker Hub's CDN) BEFORE stopping or removing the
# live sandbox. Prevents a blocked CDN host from leaving the sandbox deleted.
preflight_kit_pull() {
  local repo="$1" tag="$2" r tok man sub blob_d
  r="${repo#docker.io/}"
  [[ "$r" == */* ]] || r="library/$r"
  tok="$(curl -fsSL --max-time 15 \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${r}:pull" \
    | python3 -I -B -c 'import json, sys; print(json.load(sys.stdin).get("token", ""))')"
  [ -n "$tok" ] || return 1
  man="$(curl -fsSL --max-time 15 \
    -H "Authorization: Bearer $tok" \
    -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
    "https://registry-1.docker.io/v2/${r}/manifests/${tag}")" || return 1
  sub="$(printf '%s' "$man" | python3 -I -B -c '
import json, sys
d = json.load(sys.stdin)
ms = d.get("manifests") or []
for m in ms:
    dig = m.get("digest") or ""
    if dig.startswith("sha256:"):
        print(dig); break
')"
  if [ -n "$sub" ]; then
    man="$(curl -fsSL --max-time 15 \
      -H "Authorization: Bearer $tok" \
      -H "Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
      "https://registry-1.docker.io/v2/${r}/manifests/${sub}")" || return 1
  fi
  blob_d="$(printf '%s' "$man" | python3 -I -B -c '
import json, sys
d = json.load(sys.stdin)
c = (d.get("config") or {}).get("digest") or ""
if c.startswith("sha256:"):
    print(c)
else:
    for l in d.get("layers") or []:
        dig = l.get("digest") or ""
        if dig.startswith("sha256:"):
            print(dig); break
')"
  [ -n "$blob_d" ] || return 1
  curl -fsSL --max-time 30 -o /dev/null \
    -H "Authorization: Bearer $tok" \
    "https://registry-1.docker.io/v2/${r}/blobs/${blob_d}"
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

# Distinguish genuine "not found" from auth/network/policy errors, and capture
# inspect JSON in one plain-HTTPS RPC (no WebSocket exec needed to check updates).
inspect_err_f="$(mktemp /tmp/rot-insp-err.XXXXXX)"
inspect_json=""
if ! inspect_json="$(sbx --cloud inspect "$SANDBOX_NAME" --json </dev/null 2>"$inspect_err_f")"; then
  inspect_err="$(cat "$inspect_err_f" 2>/dev/null || true)"
  rm -f "$inspect_err_f"
  if printf '%s' "$inspect_err" | grep -qiE 'not found|does not exist|no such sandbox'; then
    log "sandbox '$SANDBOX_NAME' does not exist in cloud account; nothing to rotate."
    exit 0
  fi
  die "sbx --cloud inspect '$SANDBOX_NAME' failed: $inspect_err"
fi
rm -f "$inspect_err_f"

cur_img="$(printf '%s' "$inspect_json" | python3 -I -B -c 'import json, sys; print((json.load(sys.stdin).get("image") or "").strip())')"
cur_d=""
[[ "$cur_img" == *@sha256:* ]] && cur_d="${cur_img#*@}"

# Determine whether rotation is needed by comparing the sandbox's running kit
# digest (from `sbx --cloud inspect --json`) against Docker Hub's current tag.
kit_repo="${SANDBOX_KIT%%@*}"
kit_tag="latest"
if [[ "${kit_repo##*/}" == *:* ]]; then
  kit_tag="${kit_repo##*:}"
  kit_repo="${kit_repo%:*}"
fi

if [ "$FORCE_ROTATE" != "1" ]; then
  [ -n "$cur_d" ] || die "could not determine running image digest from inspect JSON (image='${cur_img:-empty}')"
  new_d="$(remote_digest "$kit_repo" "$kit_tag")" || die "could not query latest digest for ${kit_repo}:${kit_tag}"
  [ -n "$new_d" ] || die "empty digest returned for ${kit_repo}:${kit_tag}"
  if [ "$new_d" = "$cur_d" ]; then
    log "$SANDBOX_NAME is already on the latest kit image (${cur_d:0:19}); nothing to rotate."
    exit 0
  fi
  log "kit image moved forward: ${cur_d:0:19} -> ${new_d:0:19}"
else
  log "FORCE_ROTATE=1 set; rotating $SANDBOX_NAME unconditionally"
fi

# 0. Preflight: verify this runner's egress proxy can pull kit blobs (including
#    Docker Hub CDN redirects) BEFORE stopping or deleting the running sandbox.
log "preflighting kit blob fetch for ${kit_repo}:${kit_tag} ..."
preflight_kit_pull "$kit_repo" "$kit_tag" \
  || die "cannot fetch kit blobs for ${kit_repo}:${kit_tag} through egress proxy; aborting BEFORE stop/rm (check ALLOWED_HOSTS for production.cloudflare.docker.com / production.cloudfront.docker.com)"

# 1. Flush compact Hermes state + workspace onto /var/lib/hermes-signal before stopping.
#    When running from a host/CI where WebSocket `sbx --cloud exec` works, require
#    `save --strict`. When running inside a Docker Cloud schedule sandbox, the
#    cloud egress proxy currently returns 502 Bad Gateway on sandbox-to-sandbox
#    WebSocket exec; in that case rely on hermes-autoupdate's 30m + SIGTERM
#    sync-flushed save on stop (still aborting on any real save error).
log "saving Hermes state inside $SANDBOX_NAME ..."
save_err_f="$(mktemp /tmp/rot-save-err.XXXXXX)"
if [ "$SANDBOX_VOLUME" != "none" ] && [ -n "$SANDBOX_VOLUME" ]; then
  if ! sbx --cloud exec "$SANDBOX_NAME" /opt/hermes-signal/bin/hermes-signal save --strict </dev/null 2>"$save_err_f"; then
    save_err="$(cat "$save_err_f" 2>/dev/null || true)"
    rm -f "$save_err_f"
    if printf '%s' "$save_err" | grep -qiE 'Bad Gateway|API unreachable'; then
      log "note: sandbox-to-sandbox WebSocket exec unavailable through cloud proxy; relying on hermes-autoupdate 30m + SIGTERM sync save on stop"
    else
      die "hermes-signal save --strict failed inside '$SANDBOX_NAME' ($save_err); aborting rotation before stop/rm to protect state"
    fi
  else
    rm -f "$save_err_f"
  fi
else
  if ! sbx --cloud exec "$SANDBOX_NAME" /opt/hermes-signal/bin/hermes-signal save </dev/null 2>"$save_err_f"; then
    save_err="$(cat "$save_err_f" 2>/dev/null || true)"
    rm -f "$save_err_f"
    die "hermes-signal save failed inside '$SANDBOX_NAME': $save_err"
  fi
  rm -f "$save_err_f"
fi

# 2. Stop cleanly and wait until stopped so the cloud volume snapshots cleanly.
log "stopping $SANDBOX_NAME ..."
sbx --cloud stop "$SANDBOX_NAME" </dev/null
stopped=0
status=""
for _ in $(seq 1 60); do
  status="$(sbx --cloud inspect "$SANDBOX_NAME" --json </dev/null 2>/dev/null \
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
sbx --cloud rm --force "$SANDBOX_NAME" </dev/null

# 4. Recreate detached on the latest kit with the same volume, shape, TTL, and kit args.
build_run_args() {
  local include_mcp="${1:-1}"
  run_args=(--cloud run --detach --type "$SANDBOX_TYPE" --ttl "$SANDBOX_TTL" --name "$SANDBOX_NAME")
  [ -n "$SANDBOX_VOLUME" ] && [ "$SANDBOX_VOLUME" != "none" ] && run_args+=(-v "${SANDBOX_VOLUME}:/var/lib/hermes-signal")
  if [ -n "$SANDBOX_KIT_ARGS" ]; then
    while IFS= read -r kv; do
      [ -n "$kv" ] && run_args+=(--kit-arg "$kv")
    done < <(split_list "$SANDBOX_KIT_ARGS")
  fi
  if [ -n "$SANDBOX_ALLOW_NETWORK" ]; then
    while IFS= read -r host; do
      [ -n "$host" ] && run_args+=(--allow-network "$host")
    done < <(split_list "$SANDBOX_ALLOW_NETWORK")
  fi
  if [ "$include_mcp" = "1" ] && [ -n "$SANDBOX_STATIC_MCP" ]; then
    while IFS= read -r srv; do
      [ -n "$srv" ] && run_args+=(--static-mcp "$srv")
    done < <(split_list "$SANDBOX_STATIC_MCP")
  fi
  if [ -n "$SANDBOX_MIXINS" ]; then
    while IFS= read -r mx; do
      [ -n "$mx" ] && run_args+=(--kit "$mx")
    done < <(split_list "$SANDBOX_MIXINS")
  fi
  run_args+=("$SANDBOX_KIT")
}

# Retry creation with brief backoff: cloud volume detach / Included-shape slot
# release can lag a few seconds behind `sbx --cloud rm --force`. If --static-mcp
# fails (e.g. a broken upstream catalog server), fall back to recreating without
# --static-mcp so the sandbox is NEVER left deleted overnight.
created=0
mcp_degraded=0
run_err=""
build_run_args 1
for attempt in 1 2 3; do
  log "creating fresh sandbox (attempt $attempt/3): sbx ${run_args[*]}"
  err_f="$(mktemp /tmp/rot-run-err.XXXXXX)"
  if sbx "${run_args[@]}" </dev/null 2>"$err_f"; then
    rm -f "$err_f"
    created=1
    break
  fi
  run_err="$(cat "$err_f" 2>/dev/null || true)"
  rm -f "$err_f"
  log "attempt $attempt/3 failed: $run_err"
  [ "$attempt" -lt 3 ] && sleep $((attempt * 5))
done

if [ "$created" != "1" ] && [ -n "$SANDBOX_STATIC_MCP" ]; then
  log "WARNING: recreating '$SANDBOX_NAME' without --static-mcp after MCP-enabled creation failed"
  build_run_args 0
  err_f="$(mktemp /tmp/rot-run-err.XXXXXX)"
  if sbx "${run_args[@]}" </dev/null 2>"$err_f"; then
    rm -f "$err_f"
    created=1
    mcp_degraded=1
  else
    run_err="$(cat "$err_f" 2>/dev/null || true)"
    rm -f "$err_f"
  fi
fi

[ "$created" = "1" ] || die "could not recreate sandbox '$SANDBOX_NAME': $run_err"

# 5. Verify the recreated sandbox is running and moved to the new kit digest
#    via plain-HTTPS `sbx --cloud inspect --json` (no WebSocket exec required).
new_state=""
new_img=""
for _ in $(seq 1 20); do
  new_json="$(sbx --cloud inspect "$SANDBOX_NAME" --json </dev/null 2>/dev/null || true)"
  if [ -n "$new_json" ]; then
    new_state="$(printf '%s' "$new_json" | python3 -I -B -c 'import json, sys; d=json.load(sys.stdin); print((d.get("status") or d.get("state") or "").lower())' 2>/dev/null || true)"
    new_img="$(printf '%s' "$new_json" | python3 -I -B -c 'import json, sys; print((json.load(sys.stdin).get("image") or "").strip())' 2>/dev/null || true)"
    [ "$new_state" = "running" ] && [ -n "$new_img" ] && break
  fi
  sleep 3
done
[ "$new_state" = "running" ] || die "recreated sandbox '$SANDBOX_NAME' is not running (state: ${new_state:-unknown})"
[ -n "$new_img" ] || die "could not verify image on recreated sandbox '$SANDBOX_NAME'"
if [ "$FORCE_ROTATE" != "1" ] && [ -n "${cur_d:-}" ] && [[ "$new_img" == *"$cur_d" ]]; then
  die "recreated sandbox '$SANDBOX_NAME' still reports old kit digest ($new_img)"
fi
if [ "$mcp_degraded" = "1" ]; then
  log "WARNING: $SANDBOX_NAME is up ($new_img) WITHOUT --static-mcp ($SANDBOX_STATIC_MCP)"
  exit 1
fi
log "rotation complete: $SANDBOX_NAME is up ($new_img)"
